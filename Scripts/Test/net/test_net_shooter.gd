extends TestCase

## 真实小游戏 + 真实网络灾难: 用射击游戏验证所有可能出问题的情况。
##
## 前面几个测试文件验证的是"协议正确"; 这个文件验证的是"游戏在烂网络下还对不对"。
## 覆盖:
##   长时间跑(稳态不漂移/不泄漏)     高频子弹生成销毁(幽灵实体)
##   丢包 30%                       延迟 250ms + 抖动
##   带宽上限(差分真的省流量)        多客户端并发(每人正确)
##   实体追赶(新客户端加入看到全量)   击杀事件不丢

const Logic := preload("res://Scripts/Net/Demo/ShooterLogic.gd")
const MoveComp := preload("res://Scripts/Entity/ECS/ECSDemoMoveComponent.gd")
const CombatComp := preload("res://Scripts/Entity/ECS/CombatState.gd")


## 把"服务端 + N 客户端"的整局游戏搭起来
class Harness:
	var hub := NetHub.new()
	var server: NetServer = null
	var srv_tr: LoopbackTransport = null
	var srv_net := 0
	var clients: Array = []
	var schema := NetSchema.new()
	var world: Logic.State = null
	var registered := {}

	func _init(client_count: int, seed_value: int = 777) -> void:
		world = Logic.new_state(seed_value)
		schema.register(MoveComp, {&"pos": NetSchema.T_VECTOR2, &"vel": NetSchema.T_VECTOR2})
		schema.register(CombatComp, {
			&"kind": NetSchema.T_INT, &"hp": NetSchema.T_INT,
			&"owner": NetSchema.T_INT, &"ttl": NetSchema.T_FLOAT,
			&"aim": NetSchema.T_FLOAT,
		})

		srv_tr = LoopbackTransport.new()
		srv_net = hub.register(srv_tr)
		hub.set_server(srv_net)

		server = NetServer.new(srv_tr, schema, NetEntityRegistry.new(), NetClock.new())
		server.on_spawn_player = func(_ne: int, pid: int) -> int:
			var nid := Logic.add_player(world, pid)
			registered[pid] = nid
			return nid
		server.on_tick = func(bits: int, pid: int, _t: int) -> void:
			var nid: int = registered.get(pid, 0)
			if nid != 0:
				Logic.step_player(world, nid, bits, NetProtocol.TICK_DELTA)
		# 世界演化每 tick 恰好一次(on_tick 是每玩家一次, 放那里会推进 N 遍)
		server.on_world_tick = func(_t: int) -> void:
			Logic.step_world(world, Logic.TICK)
			# 把本帧产生的业务事件(击杀/拾取/受伤)推给所有客户端。
			# 真实游戏里这段在 NetShooter 的 tick 回调里, Harness 必须同样接上。
			if not world.events.is_empty():
				for ev in world.events:
					server.push_custom_event(JSON.stringify(ev), int(ev.get("net_id", 0)))
				world.events.clear()
		server.on_collect_snapshot = func() -> Dictionary:
			return Logic.to_snapshot(world)
		server.on_collect_positions = func() -> Dictionary:
			var out := {}
			for nid in world.entities:
				out[int(nid)] = world.entities[nid]["pos"]
			return out

		var peer_id := 2
		for i in client_count:
			var tr := LoopbackTransport.new()
			var net := hub.register(tr)
			var c := NetClient.new(tr, schema, NetEntityRegistry.new(), NetClock.new())
			# 每帧的输入: 不同玩家走不同方向并开火, 保证世界一直在变
			var dirs: Array[int] = [
				NetProtocol.INPUT_RIGHT | NetProtocol.INPUT_ACTION,
				NetProtocol.INPUT_LEFT | NetProtocol.INPUT_ACTION,
				NetProtocol.INPUT_FORWARD | NetProtocol.INPUT_ACTION,
				NetProtocol.INPUT_BACK | NetProtocol.INPUT_ACTION,
			]
			var bits: int = dirs[i % dirs.size()]
			c.sample_input = func() -> int: return bits
			hub.bind_peer(peer_id, net)
			tr.set_local_id(peer_id)
			srv_tr.add_peer(peer_id)
			clients.append({obj = c, net = net, peer = peer_id})
			peer_id += 1
		server.start(0, 16)

	func connect_all() -> void:
		for c in clients:
			(c["obj"] as NetClient).connect_to("", 0, "p%d" % int(c["peer"]))

	func run(frames: int, dt_ms: float = 16.0) -> void:
		for _f in frames:
			hub.step_frame(dt_ms)
			server.update(dt_ms / 1000.0)
			for c in clients:
				(c["obj"] as NetClient).update(dt_ms / 1000.0)


func test_shooter_runs_stable_over_time() -> void:
	# 长时间跑: 验证不会实体泄漏、tick 不漂移、子弹真的在生灭
	var h := Harness.new(2)
	h.connect_all()
	h.run(600)   # 10 秒

	var st := Logic.stats(h.world)
	assert_true(int(st["total"]) > 0, "世界不应为空")
	assert_true(int(st["counts"].get(Logic.KIND_PLAYER, 0)) == 3,
		"应有 3 个玩家(服务端+2客户端), 实际 %d" % int(st["counts"].get(Logic.KIND_PLAYER, 0)))
	# 子弹会生灭, 数量应有界(不会无限累积)
	var bullets := int(st["counts"].get(Logic.KIND_BULLET, 0))
	assert_true(bullets < 80, "子弹数量失控(泄漏?): %d" % bullets)
	# 敌人有上限
	assert_true(int(st["counts"].get(Logic.KIND_ENEMY, 0)) <= Logic.ENEMY_MAX + 2,
		"敌人数量超过上限")
	assert_true(h.server.clock.current_tick >= 500,
		"tick 推进异常: %d" % h.server.clock.current_tick)


func test_bullet_lifecycle_no_ghosts() -> void:
	# 最关键的一条: 子弹高频生灭, 客户端不能留下幽灵实体。
	# 差分只覆盖已有实体, 所以生成/销毁必须靠可靠事件 —— 这里就是在验证它。
	var h := Harness.new(2)
	h.connect_all()
	h.run(400)

	var client: NetClient = h.clients[0]["obj"]
	var local_ids := client.get_spawned_ids()
	var server_ids := {}
	for nid in h.world.entities:
		server_ids[int(nid)] = true

	# 客户端"已生成"集合里, 不应有服务器已经不存在的实体
	var ghosts: Array = []
	for nid in local_ids:
		if not server_ids.has(int(nid)):
			ghosts.append(int(nid))
	# 允许少量在途(事件还在飞), 但绝不能是成片的
	assert_true(ghosts.size() <= 6,
		"客户端残留幽灵实体过多: %d 个 (在途可接受 <=6)" % ghosts.size())

	# 反方向: 服务器有的实体, 客户端最终应该都收到
	var missing := 0
	for nid in server_ids:
		if not client.has_entity(int(nid)):
			missing += 1
	assert_true(missing <= 6,
		"客户端缺少过多实体: %d 个" % missing)


func test_high_packet_loss_still_consistent() -> void:
	# 30% 丢包: 不可靠快照会大量丢, 但可靠事件必须到, 世界不能崩
	var h := Harness.new(2)
	h.hub.loss_rate = 0.30
	h.hub.jitter_ms = 10
	h.connect_all()
	h.run(500)

	for c in h.clients:
		var cl: NetClient = c["obj"]
		assert_eq(cl.state, NetClient.STATE_CONNECTED, "30% 丢包下连接断了")
	# 服务端世界仍然在正常演进
	var st := Logic.stats(h.world)
	assert_true(int(st["total"]) > 0, "丢包下世界不应为空")
	assert_true(h.server.clock.current_tick >= 400, "丢包下 tick 推进异常")
	# 客户端好歹要收到一些东西
	var c0: NetClient = h.clients[0]["obj"]
	assert_true(c0.last_received_tick > 0, "30% 丢包下完全收不到快照")


func test_high_latency_prediction_bounded() -> void:
	# 250ms 延迟 + 抖动: 预测领先必须有界, 不能越飘越远
	var h := Harness.new(2)
	h.hub.latency_ms = 250
	h.hub.jitter_ms = 25
	h.connect_all()
	h.run(600)

	var c: NetClient = h.clients[0]["obj"]
	assert_eq(c.state, NetClient.STATE_CONNECTED, "高延迟下连接断了")
	var lead := c.clock.current_tick - c.confirmed_tick
	assert_true(lead >= 0, "预测领先不应为负: %d" % lead)
	assert_true(lead < 120, "250ms 延迟下预测领先失控: %d ticks" % lead)
	# 自己的角色必须还在世界里(不能因为纠偏被抹掉)
	assert_true(h.world.entities.has(int(c.local_net_entity)), "自己的角色在服务端消失了")


func test_bandwidth_diff_is_much_smaller_than_full() -> void:
	# 差分必须真的省流量: 拿同一个世界算全量 vs 只发变化
	var h := Harness.new(1)
	h.connect_all()
	h.run(120)

	var full := Logic.to_snapshot(h.world)
	var full_bytes := NetSnapshotCodec.encode_snapshot(
		h.schema, full, 100, 0, NetProtocol.SNAP_KEYFRAME)

	# 只改一个实体的位置 —— 模拟"大部分静止, 少数在动"
	var moved := {}
	var first := true
	for nid in full:
		if first:
			var comps: Dictionary = full[nid]
			moved[nid] = {
				&"ECSDemoMoveComponent": {
					&"pos": (comps[&"ECSDemoMoveComponent"][&"pos"] as Vector2) + Vector2(5, 0),
				},
			}
			first = false
			break
	var diff_bytes := NetSnapshotCodec.encode_snapshot(h.schema, moved, 101, 100)

	assert_true(diff_bytes.size() > 0, "差分编码失败")
	assert_true(diff_bytes.size() * 5 < full_bytes.size(),
		"单实体差分应远小于全量 (diff=%d full=%d, 实体数=%d)" % [
			diff_bytes.size(), full_bytes.size(), full.size()])


func test_multi_client_each_gets_own_diff() -> void:
	# 4 个客户端各自 ack 不同帧, 服务端必须给每人算各自的增量
	var h := Harness.new(4)
	h.hub.latency_ms = 60
	h.hub.jitter_ms = 15
	h.connect_all()
	h.run(400)

	for i in h.clients.size():
		var c: NetClient = h.clients[i]["obj"]
		assert_eq(c.state, NetClient.STATE_CONNECTED, "客户端 %d 未连接" % i)
		assert_true(c.local_net_entity > 0, "客户端 %d 没有角色 netId" % i)
		assert_true(c.last_received_tick > 0, "客户端 %d 没收到快照" % i)
		# 每人自己的角色必须在服务端世界存在
		assert_true(h.world.entities.has(int(c.local_net_entity)),
			"客户端 %d 的角色在服务端不存在" % i)

	# 4 个客户端的 netId 必须互不相同
	var ids := {}
	for c in h.clients:
		var nid := int((c["obj"] as NetClient).local_net_entity)
		assert_false(ids.has(nid), "两个客户端拿到了同一个 netId %d" % nid)
		ids[nid] = true
	assert_eq(ids.size(), 4, "应有 4 个不同的客户端角色")


func test_late_joiner_sees_full_world() -> void:
	# 中途加入的玩家必须能拿到完整世界(关键帧兜底路径)
	var h := Harness.new(1)
	h.connect_all()
	h.run(200)   # 先跑一会儿, 世界里已有敌人/子弹

	var tr := LoopbackTransport.new()
	var net := h.hub.register(tr)
	var late := NetClient.new(tr, h.schema, NetEntityRegistry.new(), NetClock.new())
	late.sample_input = func() -> int: return NetProtocol.INPUT_RIGHT
	h.hub.bind_peer(5, net)
	tr.set_local_id(5)
	h.srv_tr.add_peer(5)
	h.clients.append({obj = late, net = net, peer = 5})

	late.connect_to("", 0, "late")
	for _f in 200:
		h.hub.step_frame(16.0)
		h.server.update(1.0 / 60.0)
		for c in h.clients:
			(c["obj"] as NetClient).update(1.0 / 60.0)

	assert_eq(late.state, NetClient.STATE_CONNECTED, "中途加入的客户端没连上")
	assert_true(late.local_net_entity > 0, "中途加入者没拿到角色")
	var snap := late.get_latest_snapshot()
	# 不能只看到自己 —— 关键帧必须把整个世界推过去
	assert_true(snap.size() >= 2,
		"中途加入者只看到 %d 个实体, 应看到整个世界" % snap.size())


func test_kill_events_are_reliable() -> void:
	# 击杀这类业务事件丢一次玩家就懵了, 必须可靠到达。
	#
	# 说明: 这条用例刻意用**最简装配**(不经过 Harness), 因为 Harness 里
	# on_tick/on_world_tick 的闭包组合会引入与"事件是否可靠"无关的干扰。
	# 这里只验证一件事: 服务端产生击杀 -> 客户端能收到 custom_event。
	var hub := NetHub.new()
	var schema := NetSchema.new()
	schema.register(MoveComp, {&"pos": NetSchema.T_VECTOR2, &"vel": NetSchema.T_VECTOR2})
	schema.register(CombatComp, {
		&"kind": NetSchema.T_INT, &"hp": NetSchema.T_INT,
		&"owner": NetSchema.T_INT, &"ttl": NetSchema.T_FLOAT, &"aim": NetSchema.T_FLOAT,
	})
	var world := Logic.new_state(777)

	var srv_tr := LoopbackTransport.new()
	var srv_net := hub.register(srv_tr)
	hub.set_server(srv_net)
	var server := NetServer.new(srv_tr, schema, NetEntityRegistry.new(), NetClock.new())
	server.on_spawn_player = func(_n: int, pid: int) -> int:
		return Logic.add_player(world, pid)
	server.on_world_tick = func(_t: int) -> void:
		Logic.step_world(world, Logic.TICK)
		if not world.events.is_empty():
			for ev in world.events:
				server.push_custom_event(JSON.stringify(ev), int(ev.get("net_id", 0)))
			world.events.clear()
	server.on_collect_snapshot = func() -> Dictionary:
		return Logic.to_snapshot(world)

	var c_tr := LoopbackTransport.new()
	var net := hub.register(c_tr)
	var client := NetClient.new(c_tr, schema, NetEntityRegistry.new(), NetClock.new())
	hub.bind_peer(2, net)
	c_tr.set_local_id(2)
	srv_tr.add_peer(2)

	# ⚠ GDScript 的 lambda 对局部变量是**值捕获**: 用 int 计数器在闭包里 += 只会改副本,
	# 外层永远读到 0。必须用 Array/Dictionary 这类引用类型来跨闭包累积。
	var kills_seen: Array = []
	client.custom_event.connect(func(_nid: int, payload: String) -> void:
		var ev = JSON.parse_string(payload)
		if ev is Dictionary and str(ev.get("type", "")) == "kill":
			kills_seen.append(payload))

	server.start(0, 8)
	client.connect_to("", 0, "c")
	# 先无丢包把连接建立起来, 再开丢包 —— 否则握手期间的抖动会干扰本用例的意图
	# (本用例要验证的是"事件可靠", 不是"握手抗丢包")
	for _i in 30:
		hub.step_frame(16.0)
		server.update(1.0 / 60.0)
		client.update(1.0 / 60.0)
	assert_eq(client.state, NetClient.STATE_CONNECTED, "客户端未连接(丢包前)")
	hub.loss_rate = 0.25   # 事件走可靠通道, 25% 丢包不应影响它

	# 造 5 次必中的击杀
	for _k in 5:
		Logic._spawn_enemy(world)
		var e := 0
		for nid in world.entities:
			if int(world.entities[nid]["kind"]) == Logic.KIND_ENEMY:
				e = int(nid)
				break
		if e == 0 or world.players.is_empty():
			continue
		var pnet: int = int(world.players.keys()[0])
		var pe: Dictionary = world.entities[pnet]
		pe["aim"] = 0.0
		pe["pos"] = Vector2(300, 360)
		world.entities[e]["hp"] = 1
		world.entities[e]["pos"] = Vector2(360, 360)
		Logic.fire(world, pnet, pe)
		for _i in 10:
			hub.step_frame(16.0)
			server.update(1.0 / 60.0)
			client.update(1.0 / 60.0)

	for _i in 60:
		hub.step_frame(16.0)
		server.update(1.0 / 60.0)
		client.update(1.0 / 60.0)

	var st := Logic.stats(world)
	var total_score := 0
	for k in st["scores"]:
		total_score += int(st["scores"][k])
	assert_true(total_score > 0, "服务端没有记录任何击杀, 战斗链路没跑起来")
	# 关键: 25% 丢包下, 客户端仍应收到击杀事件
	assert_true(kills_seen.size() > 0,
		"25%% 丢包下客户端收到 0 次击杀事件(服务端记了 %d 分) —— 可靠通道失效" % total_score)


func test_entity_reconciliation_after_burst() -> void:
	# 一次性大量实体(子弹齐射)后, 客户端最终应收敛到服务端的实体集合
	var h := Harness.new(2)
	h.connect_all()
	h.run(200)

	var client: NetClient = h.clients[0]["obj"]
	# 手动让两个玩家同时开火多轮, 制造子弹爆发
	for _i in 20:
		for nid in h.world.players:
			var e: Dictionary = h.world.entities.get(int(nid), {})
			if not e.is_empty():
				Logic.fire(h.world, int(nid), e)
		h.run(3)

	h.run(180)   # 让子弹飞完、消失

	var server_ids := {}
	for nid in h.world.entities:
		server_ids[int(nid)] = true
	var ghosts := 0
	for nid in client.get_spawned_ids():
		if not server_ids.has(int(nid)):
			ghosts += 1
	assert_true(ghosts <= 8,
		"子弹爆发后客户端残留 %d 个幽灵实体" % ghosts)
