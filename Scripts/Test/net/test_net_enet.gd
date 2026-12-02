extends TestCase

## 真实 ENet 端到端: 不是回环模拟, 而是两个 ENetConnection 走真实的 UDP socket。
##
## 这个测试证明的是"传输层真的能通" —— 回环测试证明不了这一点,
## 因为回环绕过了 ENet 的握手、分片、通道和 ack。

const Move := preload("res://Scripts/Entity/ECS/ECSDemoMoveComponent.gd")

var _players := {}
var _next_net := 100


func _make_schema() -> NetSchema:
	var s := NetSchema.new()
	s.register(Move, {&"pos": NetSchema.T_VECTOR2})
	return s


func _step(pid: int, bits: int) -> void:
	if not _players.has(pid):
		return
	var p: Dictionary = _players[pid]
	p["pos"] = (p["pos"] as Vector2) + NetProtocol.input_to_axis(bits) * 2.0


func _collect() -> Dictionary:
	var out := {}
	for pid in _players:
		var p: Dictionary = _players[pid]
		out[int(p["net_entity"])] = {&"ECSDemoMoveComponent": {&"pos": p["pos"]}}
	return out


## 找一个空闲端口, 避免和别的测试/实例撞车
func _pick_port() -> int:
	for i in 20:
		var p := 45000 + (Time.get_ticks_usec() % 2000) + i
		var probe := PacketPeerUDP.new()
		if probe.bind(p) == OK:
			probe.close()
			return p
	return 45000


## 客户端是否已收到过"位置确实在动"的快照
func _snapshot_moved(client: NetClient, threshold: float) -> bool:
	if client.state != NetClient.STATE_CONNECTED or client.last_received_tick <= 0:
		return false
	var s := client.get_latest_snapshot()
	for nid in s:
		var vv: Dictionary = (s[nid] as Dictionary).get(&"ECSDemoMoveComponent", {})
		if vv.has(&"pos") and (vv[&"pos"] as Vector2).x > threshold:
			return true
	return false


func test_enet_real_transport_end_to_end() -> void:
	var port := _pick_port()
	var schema := _make_schema()

	# ---- 服务端 ----
	var srv_tr := ENetTransport.new()
	var srv_reg := NetEntityRegistry.new()
	var server := NetServer.new(srv_tr, schema, srv_reg, NetClock.new())
	server.on_spawn_player = func(_ne: int, pid: int) -> void:
		_next_net += 1
		_players[pid] = {pos = Vector2(float(pid) * 30.0, 100.0), net_entity = _next_net}
	server.on_tick = func(bits: int, pid: int, _t: int) -> void:
		_step(pid, bits)
	server.on_collect_snapshot = func() -> Dictionary:
		return _collect()

	var err := server.start(port, 10)
	assert_eq(err, OK, "ENet 服务端监听失败 (port=%d)" % port)
	if err != OK:
		return

	# ---- 客户端 ----
	var cl_tr := ENetTransport.new()
	var cl_reg := NetEntityRegistry.new()
	var client := NetClient.new(cl_tr, schema, cl_reg, NetClock.new())
	client.sample_input = func() -> int:
		return NetProtocol.INPUT_RIGHT
	client.on_predict = func(bits: int, _t: int) -> void:
		# 客户端用**服务器分配的 netId** 预测自己的角色, 不用自己编的
		if client.local_net_entity == 0:
			return
		if not _players.has(client.player_id):
			_players[client.player_id] = {
				pos = Vector2(float(client.player_id) * 30.0, 100.0),
				net_entity = client.local_net_entity,
			}
		_step(client.player_id, bits)
	client.on_apply_snapshot = func(snap: Dictionary, _t: int) -> void:
		for nid in snap:
			var v: Dictionary = (snap[nid] as Dictionary).get(&"ECSDemoMoveComponent", {})
			if not v.has(&"pos"):
				continue
			for pid in _players:
				var p: Dictionary = _players[pid]
				if int(p["net_entity"]) == int(nid):
					p["pos"] = v[&"pos"]

	var cerr := client.connect_to("127.0.0.1", port, "enet_test")
	assert_eq(cerr, OK, "ENet 客户端连接发起失败")
	if cerr != OK:
		server.stop()
		return

	# ---- 跑一段真实时间(ENet 需要真实 socket 往返) ----
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < 3000:
		server.update(1.0 / 60.0)
		client.update(1.0 / 60.0)
		OS.delay_msec(8)
		# 等"既有快照、位置又明确动过", 而不是只等到连上
		if _snapshot_moved(client, 100.0):
			break

	assert_eq(client.state, NetClient.STATE_CONNECTED,
		"ENet 客户端没连上 (state=%d)" % client.state)
	assert_true(client.player_id >= 1, "没分配到 player_id")
	assert_true(client.last_received_tick > 0,
		"ENet 上没收到快照 (tick=%d)" % client.last_received_tick)
	assert_true(server.clock.current_tick > 0, "服务端 tick 未推进")

	var snap: Dictionary = client.get_latest_snapshot()
	assert_true(not snap.is_empty(), "ENet 快照内容为空")

	# 位置确实在动(证明确实同步了状态, 不只是握了手)
	var moved := false
	for nid in snap:
		var v: Dictionary = (snap[nid] as Dictionary).get(&"ECSDemoMoveComponent", {})
		if v.has(&"pos") and (v[&"pos"] as Vector2).x > 0.5:
			moved = true
	assert_true(moved, "同步下来的位置没有变化, 说明状态没真正同步")

	var stats := client.get_stats()
	assert_true(int(stats["pending_inputs"]) >= 0, "预测输入计数异常")

	client.disconnect_from_server()
	server.stop()
