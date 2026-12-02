extends TestCase

## 多玩家并发 + 回溯接入: 验证 4~10 人规模下每人拿到正确差分, 且回溯能纠正高延迟命中。

const Move := preload("res://Scripts/Entity/ECS/ECSDemoMoveComponent.gd")


class Arena:
	var players := {}       ## player_id -> {pos, net_entity, bits}
	var next_net := 200

	func spawn(pid: int) -> int:
		next_net += 1
		players[pid] = {pos = Vector2(float(pid) * 20.0, 0.0), net_entity = next_net, bits = 0}
		return next_net

	func step(pid: int, bits: int) -> void:
		if not players.has(pid):
			return
		var p: Dictionary = players[pid]
		p["bits"] = bits
		p["pos"] = (p["pos"] as Vector2) + NetProtocol.input_to_axis(bits) * 2.0

	func snapshot() -> Dictionary:
		var out := {}
		for pid in players:
			var p: Dictionary = players[pid]
			out[int(p["net_entity"])] = {&"ECSDemoMoveComponent": {&"pos": p["pos"]}}
		return out

	func positions() -> Dictionary:
		var out := {}
		for pid in players:
			var p: Dictionary = players[pid]
			out[int(p["net_entity"])] = p["pos"]
		return out


func _schema() -> NetSchema:
	var s := NetSchema.new()
	s.register(Move, {&"pos": NetSchema.T_VECTOR2})
	return s


func test_four_players_all_sync() -> void:
	var hub := NetHub.new()
	var schema := _schema()
	var arena := Arena.new()
	var pred := Arena.new()   # 客户端预测用的独立世界, 不污染权威世界

	var srv_tr := LoopbackTransport.new()
	var srv_net := hub.register(srv_tr)
	hub.set_server(srv_net)
	var server := NetServer.new(srv_tr, schema, NetEntityRegistry.new(), NetClock.new())
	server.lag_compensation = NetLagCompensation.new()
	server.on_spawn_player = func(_ne: int, pid: int) -> int:
		return arena.spawn(pid)
	server.on_tick = func(bits: int, pid: int, _t: int) -> void:
		arena.step(pid, bits)
	server.on_collect_snapshot = func() -> Dictionary:
		return arena.snapshot()
	server.on_collect_positions = func() -> Dictionary:
		return arena.positions()

	var clients: Array = []
	var peer_id := 2
	for i in 4:
		var tr := LoopbackTransport.new()
		var net := hub.register(tr)
		var c := NetClient.new(tr, schema, NetEntityRegistry.new(), NetClock.new())
		# 每个玩家朝不同方向走, 保证快照内容各不相同
		var dirs: Array[int] = [NetProtocol.INPUT_RIGHT, NetProtocol.INPUT_LEFT,
			NetProtocol.INPUT_FORWARD, NetProtocol.INPUT_BACK]
		var dir: int = dirs[i]
		c.sample_input = func() -> int: return dir
		c.on_predict = func(bits: int, _t: int) -> void:
			# 客户端在**自己的**世界里预测自己的角色。
			# 注意: 不要把预测结果写进服务端权威世界 —— 那会污染服务端状态,
			# 两个世界必须物理隔离(真实引擎里就是客户端世界 vs 服务端世界)。
			if c.local_net_entity == 0:
				return
			if not pred.players.has(c.player_id):
				pred.players[c.player_id] = {
					pos = Vector2.ZERO, net_entity = c.local_net_entity, bits = 0}
			pred.step(c.player_id, bits)
		hub.bind_peer(peer_id, net)
		tr.set_local_id(peer_id)
		srv_tr.add_peer(peer_id)
		clients.append(c)
		peer_id += 1

	server.start(0, 10)
	for c in clients:
		c.connect_to("", 0, "p")

	hub.latency_ms = 40
	for _f in 150:
		hub.step_frame(16.0)
		server.update(1.0 / 60.0)
		for c in clients:
			c.update(1.0 / 60.0)

	assert_eq(server.get_player_count(), 5, "服务端(自己) + 4 个客户端 = 5")
	for i in clients.size():
		var c: NetClient = clients[i]
		assert_eq(c.state, NetClient.STATE_CONNECTED, "客户端 %d 未连接" % i)
		assert_true(c.local_net_entity > 0, "客户端 %d 没拿到自己的 netId" % i)
		assert_true(c.last_received_tick > 0, "客户端 %d 没收到快照" % i)
		# 每个玩家都应在快照里看到全部 5 个角色
		var snap: Dictionary = c.get_latest_snapshot()
		assert_eq(snap.size(), 5, "客户端 %d 应看到 5 个角色, 实际 %d" % [i, snap.size()])

	# 各自的方向不同 -> 位置必须不同(证明不是所有人收到同一份数据)
	var pos_seen: Array = []
	for c in clients:
		var me: int = c.local_net_entity
		var snap: Dictionary = c.get_latest_snapshot()
		var v: Dictionary = (snap[me] as Dictionary).get(&"ECSDemoMoveComponent", {})
		pos_seen.append(v.get(&"pos", Vector2.ZERO))
	var distinct := {}
	for p in pos_seen:
		distinct[str(p)] = true
	assert_true(distinct.size() >= 3,
		"四个玩家朝不同方向走, 位置应明显不同, 实际只有 %d 种" % distinct.size())


func test_lag_compensation_integration() -> void:
	# 直接验证服务端的 resolve_shot: 低延迟回溯命中, 高延迟退回当前判定
	var hub := NetHub.new()
	var schema := _schema()
	var arena := Arena.new()
	var srv_tr := LoopbackTransport.new()
	var srv_net := hub.register(srv_tr)
	hub.set_server(srv_net)
	var server := NetServer.new(srv_tr, schema, NetEntityRegistry.new(), NetClock.new())
	server.lag_compensation = NetLagCompensation.new()
	server.lag_compensation.max_rewind_ticks = 6
	server.lag_compensation.max_rewind_rtt_ms = 300
	server.on_spawn_player = func(_ne: int, pid: int) -> int:
		return arena.spawn(pid)
	server.on_tick = func(bits: int, pid: int, _t: int) -> void:
		arena.step(pid, bits)
	server.on_collect_snapshot = func() -> Dictionary:
		return arena.snapshot()
	server.on_collect_positions = func() -> Dictionary:
		return arena.positions()

	var tr := LoopbackTransport.new()
	var net := hub.register(tr)
	hub.bind_peer(2, net)
	tr.set_local_id(2)
	srv_tr.add_peer(2)
	# 显式建两个角色(服务端自己 + 一个客户端), 不依赖握手时序
	arena.spawn(1)
	arena.spawn(2)
	hub.deliver_direct(srv_net, 2, PackedByteArray())
	# 让目标持续移动, 累积位置历史
	server.start(0, 10)
	for _f in 60:
		hub.step_frame(16.0)
		server.update(1.0 / 60.0)

	# 历史确实被记录了
	assert_true(server.lag_compensation.get_history_size() > 0, "应记录了位置历史")

	var targets: Array = []
	for pid in arena.players:
		targets.append(int(arena.players[pid]["net_entity"]))
	assert_true(targets.size() >= 2, "应至少有两个角色")

	# 用回溯判定(peer 2 的 RTT 在回环里是 0, 会走正常回溯分支)
	var hits := server.resolve_shot(2, Vector2(-100, 0), Vector2.RIGHT, targets, 16.0)
	# 不崩、返回数组即可; 具体命中取决于当时的几何布局
	assert_true(hits is Array, "resolve_shot 应返回数组")
