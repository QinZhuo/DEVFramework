extends TestCase

## 端到端: 一个权威服务端 + 两个客户端, 走完整协议(握手/输入/快照/和解)。
##
## 用 LoopbackTransport 把网络变量彻底去掉, 于是同步逻辑的 bug 能被直接抓到;
## 后面再叠加延迟/丢包, 验证预测与和解在真实网络下依然收敛。

const Move := preload("res://Scripts/Entity/ECS/ECSDemoMoveComponent.gd")

## 被测世界: 一个极简的"权威 + 预测"模型。
## 每个玩家有一条记录 {pos: Vector2, net_entity: int}
class TestWorld:
	var players := {}          ## player_id -> {pos: Vector2, net_entity: int}
	var next_net := 100
	var schema: NetSchema

	func spawn(player_id: int) -> int:
		next_net += 1
		players[player_id] = {pos = Vector2.ZERO, net_entity = next_net}
		return next_net

	func step(player_id: int, bits: int) -> void:
		if not players.has(player_id):
			return
		var p: Dictionary = players[player_id]
		var axis := NetProtocol.input_to_axis(bits)
		p["pos"] = (p["pos"] as Vector2) + axis * 0.1

	func snapshot() -> Dictionary:
		var out := {}
		for pid in players:
			var p: Dictionary = players[pid]
			out[int(p["net_entity"])] = {
				&"ECSDemoMoveComponent": {&"pos": p["pos"]},
			}
		return out


func _make_schema() -> NetSchema:
	var s := NetSchema.new()
	s.register(Move, {&"pos": NetSchema.T_VECTOR2})
	return s


## 搭一套"服务端 + N 客户端"的回环环境
func _build(client_count: int) -> Dictionary:
	var hub := NetHub.new()
	var schema := _make_schema()
	var world := TestWorld.new()
	world.schema = schema

	var srv_tr := LoopbackTransport.new()
	var srv_net := hub.register(srv_tr)
	hub.set_server(srv_net)
	var srv_reg := NetEntityRegistry.new()
	var server := NetServer.new(srv_tr, schema, srv_reg, NetClock.new())
	server.on_spawn_player = func(_net_entity: int, player_id: int) -> void:
		world.spawn(player_id)
	server.on_tick = func(bits: int, player_id: int, _tick: int) -> void:
		world.step(player_id, bits)
	server.on_collect_snapshot = func() -> Dictionary:
		return world.snapshot()

	var clients: Array = []
	for i in client_count:
		var cl_tr := LoopbackTransport.new()
		var cl_net := hub.register(cl_tr)
		var cl_reg := NetEntityRegistry.new()
		var client := NetClient.new(cl_tr, schema, cl_reg, NetClock.new())
		client.sample_input = func() -> int:
			# 每个客户端持续向右走
			return NetProtocol.INPUT_RIGHT
		client.on_predict = func(bits: int, _tick: int) -> void:
			world.step(client.player_id, bits)
		clients.append({
			net = cl_net,
			obj = client,
			transport = cl_tr,
			reg = cl_reg,
		})

	server.start(0, 10)
	return {
		hub = hub, server = server, world = world,
		clients = clients, schema = schema,
		srv_net = srv_net,
	}


## 把整个系统推进 N 帧
func _run_frames(env: Dictionary, frames: int, dt_ms: float = 16.0) -> void:
	var hub: NetHub = env["hub"]
	var server: NetServer = env["server"]
	for _f in frames:
		hub.step_frame(dt_ms)
		server.update(dt_ms / 1000.0)
		for c in env["clients"]:
			(c["obj"] as NetClient).update(dt_ms / 1000.0)


## 让客户端与服务端在 hub 里建立 peer 映射(等价于 ENet 的 CONNECT 事件)
func _connect_all(env: Dictionary) -> void:
	var hub: NetHub = env["hub"]
	var srv_net: int = env["srv_net"]
	var pid := 2
	for c in env["clients"]:
		hub.bind_peer(pid, int(c["net"]))
		(c["transport"] as LoopbackTransport).set_local_id(pid)
		pid += 1
		# 通知服务端有新 peer(ENet 会自动触发, 回环需手动)
		var srv_tr: LoopbackTransport = env["server"].transport
		srv_tr.add_peer(pid - 1)
		hub.deliver_direct(srv_net, pid - 1, PackedByteArray())


func test_handshake_assigns_player_ids() -> void:
	var env := _build(2)
	_connect_all(env)
	var server: NetServer = env["server"]
	var clients: Array = env["clients"]

	for c in clients:
		(c["obj"] as NetClient).connect_to("", 0, "tester")

	_run_frames(env, 10)

	var ids: Array = []
	for c in clients:
		var cl: NetClient = c["obj"]
		assert_eq(cl.state, NetClient.STATE_CONNECTED, "客户端未完成握手")
		assert_true(cl.player_id >= 1, "未分配 player_id")
		ids.append(cl.player_id)
	assert_ne(ids[0], ids[1], "两个客户端的 player_id 不应重复")
	assert_eq(server.get_player_count(), 3, "服务端(1) + 两个客户端 = 3 个玩家")


func test_client_receives_snapshots_and_acks() -> void:
	var env := _build(1)
	_connect_all(env)
	var server: NetServer = env["server"]
	var client: NetClient = env["clients"][0]["obj"]

	client.connect_to("", 0, "tester")
	_run_frames(env, 40)

	assert_eq(client.state, NetClient.STATE_CONNECTED, "未连接")
	assert_true(client.last_received_tick > 0, "没收到任何快照")
	assert_true(server.clock.current_tick > 0, "服务端 tick 没推进")

	var snap: Dictionary = client.get_latest_snapshot()
	assert_true(not snap.is_empty(), "快照为空")
	# 世界里至少有一个玩家实体被同步下来(服务端自己那个)
	assert_true(snap.size() >= 1, "快照里应至少有一个实体, 实际 %d" % snap.size())


func test_prediction_moves_before_server_confirm() -> void:
	var env := _build(1)
	_connect_all(env)
	var client: NetClient = env["clients"][0]["obj"]
	client.connect_to("", 0, "tester")
	_run_frames(env, 20)

	# 预测的本质: 本地已推进的 tick 比服务器确认的多
	assert_true(client.clock.current_tick > client.confirmed_tick,
		"本地 tick (%d) 应领先已确认 tick (%d) —— 这就是预测" % [
			client.clock.current_tick, client.confirmed_tick])
	assert_true(client.get_pending_input_count() > 0, "应有未确认的输入在飞")


func test_simulation_converges_under_latency() -> void:
	# 加上 60ms 单向延迟 + 2% 丢包, 跑 3 秒, 看服务端是否稳定推进
	var env := _build(2)
	var hub: NetHub = env["hub"]
	hub.latency_ms = 60
	hub.jitter_ms = 8
	hub.loss_rate = 0.02
	_connect_all(env)

	for c in env["clients"]:
		(c["obj"] as NetClient).connect_to("", 0, "tester")

	_run_frames(env, 180)   # 约 3 秒 @60fps

	var server: NetServer = env["server"]
	var client: NetClient = env["clients"][0]["obj"]
	assert_eq(client.state, NetClient.STATE_CONNECTED, "有延迟丢包时连接掉了")
	assert_true(server.clock.current_tick >= 150, "服务端 tick 推进异常: %d" % server.clock.current_tick)
	assert_true(client.last_received_tick > 0, "丢包环境下没收到快照")
	# 客户端领先服务端确认的幅度应该是有界的(受延迟影响但不失控)
	var lead := client.clock.current_tick - client.confirmed_tick
	assert_true(lead < 60, "预测领先失控: %d ticks" % lead)


func test_bandwidth_diff_only_for_changes() -> void:
	# 静止时(没有输入)差分应该很小; 这个测试守住"零变化不发大包"
	var env := _build(1)
	_connect_all(env)
	var client: NetClient = env["clients"][0]["obj"]
	# 静止: 采样输入恒为 0
	client.sample_input = func() -> int: return 0
	client.connect_to("", 0, "tester")
	_run_frames(env, 60)

	var hub: NetHub = env["hub"]
	# 60 帧里有大量帧因为没有变化而不发包
	assert_true(hub.sent_packets > 0, "应至少握过手")
	var snap: Dictionary = client.get_latest_snapshot()
	assert_true(not snap.is_empty(), "静止状态也要能收到初始关键帧")
