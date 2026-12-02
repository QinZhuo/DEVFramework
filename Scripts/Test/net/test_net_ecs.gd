extends TestCase

## 真实 ECSWorld 接入同步层: 验证"接进真项目"这条路是通的。
##
## 与 test_net_sync 的区别: 那边用假世界验证协议, 这边用真的 ECSWorld +
## ECSComponent 验证 netId 映射、字段读取和快照收集。

const MoveComp := preload("res://Scripts/Entity/ECS/ECSDemoMoveComponent.gd")


class EcsArena:
	var world: ECSWorld
	var registry := NetEntityRegistry.new()
	var schema := NetSchema.new()
	## player_id -> ECS 实体
	var player_entity := {}

	func _init() -> void:
		world = ECSWorld.new(false)
		world.register_component(MoveComp)
		schema.register(MoveComp, {
			&"pos": NetSchema.T_VECTOR2,
			&"vel": NetSchema.T_VECTOR2,
		})

	func spawn(player_id: int) -> int:
		var e := world.create_entity()
		world.add_component(e, MoveComp)
		world.set_field(e, MoveComp, &"pos", Vector2(float(player_id) * 100.0, 200.0))
		world.set_field(e, MoveComp, &"vel", Vector2.ZERO)
		player_entity[player_id] = e
		return registry.allocate(e)

	func step(player_id: int, bits: int, dt: float) -> void:
		var e: int = player_entity.get(player_id, -1)
		if e < 0 or not world.is_alive(e):
			return
		var axis := NetProtocol.input_to_axis(bits)
		var pos: Variant = world.get_field(e, MoveComp, &"pos")
		world.set_field(e, MoveComp, &"pos", (pos as Vector2) + axis * 240.0 * dt)
		world.set_field(e, MoveComp, &"vel", axis * 240.0)

	func snapshot() -> Dictionary:
		var out := {}
		var rows := world.query_rows(MoveComp)
		for i in rows.size():
			var e := world.entity_of_row(MoveComp, rows[i])
			var nid := registry.net_of(e)
			if nid == 0:
				continue
			out[nid] = {
				&"ECSDemoMoveComponent": {
					&"pos": world.get_field(e, MoveComp, &"pos"),
					&"vel": world.get_field(e, MoveComp, &"vel"),
				},
			}
		return out


func test_ecs_world_produces_valid_snapshot() -> void:
	var a := EcsArena.new()
	var nid1 := a.spawn(1)
	var nid2 := a.spawn(2)
	assert_ne(nid1, 0, "spawn 未返回 netId")
	assert_ne(nid1, nid2, "两个玩家 netId 应不同")

	var snap := a.snapshot()
	assert_eq(snap.size(), 2, "快照应含两个实体")
	assert_true(snap.has(nid1), "快照缺少 netId %d" % nid1)

	# 快照里的值必须与 ECS 里的值一致(这是"接了真项目"的核心断言)
	var e := a.registry.entity_of(nid1)
	var ecs_pos: Variant = a.world.get_field(e, MoveComp, &"pos")
	var snap_pos: Variant = (snap[nid1] as Dictionary)[&"ECSDemoMoveComponent"][&"pos"]
	assert_approx(snap_pos, ecs_pos, "快照位置与 ECS 不一致")


func test_ecs_snapshot_encodes_and_decodes() -> void:
	var a := EcsArena.new()
	var nid := a.spawn(1)
	a.step(1, NetProtocol.INPUT_RIGHT, 1.0 / 60.0)

	var snap := a.snapshot()
	var bytes := NetSnapshotCodec.encode_snapshot(a.schema, snap, 500, 0, NetProtocol.SNAP_KEYFRAME)
	assert_true(bytes.size() > 0, "编码失败")

	var dec := NetSnapshotCodec.decode_snapshot(a.schema, bytes)
	var ents: Dictionary = dec["entities"]
	assert_true(ents.has(nid), "解码后丢了 netId %d" % nid)
	var got: Dictionary = (ents[nid] as Dictionary)[&"ECSDemoMoveComponent"]
	var want: Variant = (snap[nid] as Dictionary)[&"ECSDemoMoveComponent"][&"pos"]
	assert_approx(got[&"pos"], want, "ECS 快照经编解码后位置失真")


func test_ecs_netid_survives_entity_churn() -> void:
	# 关键点: ECS 实体 id 会因为销毁/新建而复用, netId 必须保持稳定对应
	var a := EcsArena.new()
	var nid := a.spawn(1)
	a.spawn(2)
	var e1 := a.registry.entity_of(nid)
	assert_true(a.world.is_alive(e1), "实体应存活")

	# 销毁后新建, netId 与实体的映射要能正确更新
	a.world.destroy_entity(e1)
	a.registry.release_net(nid)
	assert_true(not a.world.is_alive(e1), "实体应已销毁")
	assert_eq(a.registry.entity_of(nid), -1, "释放后 netId 应查不到")

	# 新实体重新分配
	var e2 := a.world.create_entity()
	a.world.add_component(e2, MoveComp)
	var nid2 := a.registry.allocate(e2)
	assert_ne(nid2, 0, "新实体应能拿到 netId")
	assert_eq(a.registry.entity_of(nid2), e2, "新映射应正确")


func test_ecs_full_loop_client_sees_movement() -> void:
	# 服务端权威模拟 -> 快照 -> 客户端, 验证位置真的传过去了
	var hub := NetHub.new()
	var srv_arena := EcsArena.new()

	var srv_tr := LoopbackTransport.new()
	var srv_net := hub.register(srv_tr)
	hub.set_server(srv_net)
	var server := NetServer.new(srv_tr, srv_arena.schema, srv_arena.registry, NetClock.new())
	server.on_spawn_player = func(_ne: int, pid: int) -> int:
		return srv_arena.spawn(pid)
	server.on_tick = func(bits: int, pid: int, _t: int) -> void:
		srv_arena.step(pid, bits, NetProtocol.TICK_DELTA)
	server.on_collect_snapshot = func() -> Dictionary:
		return srv_arena.snapshot()

	var cl_tr := LoopbackTransport.new()
	var cl_net := hub.register(cl_tr)
	var client := NetClient.new(cl_tr, srv_arena.schema, NetEntityRegistry.new(), NetClock.new())
	client.sample_input = func() -> int: return NetProtocol.INPUT_RIGHT

	hub.bind_peer(2, cl_net)
	cl_tr.set_local_id(2)
	srv_tr.add_peer(2)

	server.start(0, 10)
	client.connect_to("", 0, "ecs")

	for _f in 90:
		hub.step_frame(16.0)
		server.update(1.0 / 60.0)
		client.update(1.0 / 60.0)

	assert_eq(client.state, NetClient.STATE_CONNECTED, "客户端未连接")
	assert_true(client.last_received_tick > 0, "没收到快照")

	var snap: Dictionary = client.get_latest_snapshot()
	assert_true(snap.size() >= 1, "快照为空")

	# 找到客户端的角色, 位置必须已经离开出生点
	var me := client.local_net_entity
	assert_true(me > 0, "客户端没拿到自己的 netId")
	assert_true(snap.has(me), "快照里没有自己的角色")
	var v: Dictionary = (snap[me] as Dictionary)[&"ECSDemoMoveComponent"]
	var pos: Variant = v[&"pos"]
	# 出生点是 x = player_id*100, 一直往右走应该更大
	assert_true((pos as Vector2).x > 100.0,
		"ECS 角色位置没有前进, 实际 %s" % str(pos))
