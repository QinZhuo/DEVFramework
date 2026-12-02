extends Node2D

## 联机 Demo: 用**真实的 ECSWorld + ECS 组件**跑同步, 而不是测试里的假世界。
##
## 这验证的是"接进真项目"这条路: ECSWorld 存权威状态, NetSchema 声明同步字段,
## netId 通过 NetEntityRegistry 映射到 ECS 实体, 表现层只读不写。
##
## 操作: WASD/方向键移动, 空格加速。同时开两个实例(一个 host 一个 client)即可看到互相移动。
##
## 命令行:
##   godot --path . res://Scenes/Net/NetEcsDemo.tscn -- --role=host --port=47800
##   godot --path . res://Scenes/Net/NetEcsDemo.tscn -- --role=client --port=47800 --address=127.0.0.1

const MoveComp := preload("res://Scripts/Entity/ECS/ECSDemoMoveComponent.gd")
const SPEED := 240.0

var _world: ECSWorld = null
var _registry := NetEntityRegistry.new()
var _schema := NetSchema.new()

var _role := ""
var _port := 47800
var _address := "127.0.0.1"
var _elapsed := 0.0

## 客户端预测用的独立世界(权威世界在服务端; 客户端只预测自己)
var _pred_world: ECSWorld = null

## netId -> 表现节点
var _views := {}
var _hud: Label = null
var _my_net := 0


func _ready() -> void:
	_parse_args()
	_build_hud()
	_setup_schema()

	_world = _make_world()
	NetTool.set_schema(_schema)

	NetTool.on_spawn_player = _on_spawn_player
	NetTool.on_collect_snapshot = _collect_snapshot
	NetTool.on_tick = _on_tick
	NetTool.on_predict = _on_predict
	NetTool.on_apply_snapshot = _on_apply_snapshot
	NetTool.sample_input = _sample_input

	if _role == "host":
		var err := NetTool.host(_port, 10)
		if err != OK:
			print("NETECSDEMO host_failed err=%d" % err)
			return
		NetTool.start_lan_broadcast(_port + 1, {room_id = "ecsdemo", name = "ECS Demo"})
		print("NETECSDEMO started role=host port=%d" % _port)
	else:
		var err2 := NetTool.join(_address, _port, "client")
		if err2 != OK:
			print("NETECSDEMO join_failed err=%d" % err2)
			return
		var c := NetTool.get_client()
		if c != null:
			c.connected.connect(func(pid: int) -> void:
				_my_net = c.local_net_entity
				print("NETECSDEMO joined player_id=%d net=%d" % [pid, _my_net]))
		print("NETECSDEMO started role=client port=%d" % _port)


func _parse_args() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--role="):
			_role = a.substr(7)
		elif a.begins_with("--port="):
			_port = int(a.substr(7))
		elif a.begins_with("--address="):
			_address = a.substr(10)


## 声明同步字段: 只有位置和速度需要上网
func _setup_schema() -> void:
	_schema = NetSchema.new()
	_schema.register(MoveComp, {
		&"pos": NetSchema.T_VECTOR2,
		&"vel": NetSchema.T_VECTOR2,
	})


func _make_world() -> ECSWorld:
	var w := ECSWorld.new(false)
	w.register_component(MoveComp)
	return w


# ---------------------------------------------------------------- 服务端钩子

## 为新玩家在权威世界里建实体, 返回 netId
func _on_spawn_player(_net_entity: int, player_id: int) -> int:
	var e := _world.create_entity()
	_world.add_component(e, MoveComp)
	# 出生点按 player_id 错开, 避免叠在一起看不出谁是谁
	_world.set_field(e, MoveComp, &"pos", Vector2(120.0 + float(player_id - 1) * 90.0, 220.0))
	_world.set_field(e, MoveComp, &"vel", Vector2.ZERO)
	var nid := _registry.allocate(e)
	return nid


## 服务端权威模拟: 每 tick 按输入移动一步
func _on_tick(bits: int, player_id: int, _tick: int) -> void:
	var e := _entity_of_player(player_id)
	if e < 0:
		return
	_apply_move(_world, e, bits, NetProtocol.TICK_DELTA)


## 收集权威快照
func _collect_snapshot() -> Dictionary:
	var out := {}
	var rows := _world.query_rows(MoveComp)
	for i in rows.size():
		var e := _world.entity_of_row(MoveComp, rows[i])
		var nid := _registry.net_of(e)
		if nid == 0:
			continue
		out[nid] = {
			&"ECSDemoMoveComponent": {
				&"pos": _world.get_field(e, MoveComp, &"pos"),
				&"vel": _world.get_field(e, MoveComp, &"vel"),
			},
		}
	return out


func _entity_of_player(player_id: int) -> int:
	# 玩家 -> netId 的对应由服务端维护; 这里通过启动顺序推断
	# (demo 简化: player_id 与 netId 一一发放, 实际项目应显式存一张表)
	var ids := _registry.net_ids()
	var idx := player_id - 1
	if idx < 0 or idx >= ids.size():
		return -1
	return _registry.entity_of(ids[idx])


# ---------------------------------------------------------------- 客户端钩子

## 本地预测: 只动自己, 在世界的一份预测副本上
func _on_predict(bits: int, _tick: int) -> void:
	var c := NetTool.get_client()
	if c == null or c.local_net_entity == 0:
		return
	if _pred_world == null:
		_pred_world = _make_world()
	var e := _pred_world.create_entity()
	# 预测世界每次从当前快照重建代价太高, demo 里只做"位置增量"近似
	var cur: Variant = _view_pos.get(c.local_net_entity, Vector2.ZERO)
	_view_pos[c.local_net_entity] = _move_vec(cur, bits, NetProtocol.TICK_DELTA)
	_pred_world.destroy_entity(e)


## 服务器快照到达: 以权威值为准写回表现层
func _on_apply_snapshot(snapshot: Dictionary, _tick: int) -> void:
	for nid in snapshot:
		var vals: Dictionary = (snapshot[nid] as Dictionary).get(&"ECSDemoMoveComponent", {})
		if vals.has(&"pos"):
			_view_pos[int(nid)] = vals[&"pos"]


## 表现层的 netId -> 位置(demo 里就是渲染用的那份)
var _view_pos := {}


func _move_vec(pos: Variant, bits: int, dt: float) -> Vector2:
	var axis := NetProtocol.input_to_axis(bits)
	var speed := SPEED * (1.6 if (bits & NetProtocol.INPUT_SPRINT) != 0 else 1.0)
	return (pos as Vector2) + axis * speed * dt


func _apply_move(world: ECSWorld, e: int, bits: int, dt: float) -> void:
	var pos: Variant = world.get_field(e, MoveComp, &"pos")
	var next := _move_vec(pos, bits, dt)
	world.set_field(e, MoveComp, &"pos", next)
	world.set_field(e, MoveComp, &"vel", NetProtocol.input_to_axis(bits) * SPEED)


# ---------------------------------------------------------------- 输入

func _sample_input() -> int:
	var bits := 0
	if Input.is_physical_key_pressed(KEY_W) or Input.is_physical_key_pressed(KEY_UP):
		bits |= NetProtocol.INPUT_FORWARD
	if Input.is_physical_key_pressed(KEY_S) or Input.is_physical_key_pressed(KEY_DOWN):
		bits |= NetProtocol.INPUT_BACK
	if Input.is_physical_key_pressed(KEY_A) or Input.is_physical_key_pressed(KEY_LEFT):
		bits |= NetProtocol.INPUT_LEFT
	if Input.is_physical_key_pressed(KEY_D) or Input.is_physical_key_pressed(KEY_RIGHT):
		bits |= NetProtocol.INPUT_RIGHT
	if Input.is_physical_key_pressed(KEY_SPACE):
		bits |= NetProtocol.INPUT_SPRINT
	return bits


# ---------------------------------------------------------------- 表现

func _process(delta: float) -> void:
	_elapsed += delta
	NetTool.update(delta)

	# 服务端的本地玩家也要喂输入
	if NetTool.get_role() == NetTool.Role.SERVER:
		NetTool.set_local_input(_sample_input())
		_sync_from_world()
	else:
		var c := NetTool.get_client()
		if c != null and c.local_net_entity != 0:
			_my_net = c.local_net_entity

	_sync_views()
	_update_hud()


func _sync_from_world() -> void:
	for nid in _registry.net_ids():
		var e := _registry.entity_of(nid)
		if e < 0 or not _world.is_alive(e):
			continue
		_view_pos[nid] = _world.get_field(e, MoveComp, &"pos")


func _sync_views() -> void:
	for nid in _view_pos:
		var v: Node2D = _views.get(int(nid), null)
		if v == null:
			v = _make_view(int(nid))
		v.position = _view_pos[nid]


func _make_view(nid: int) -> Node2D:
	var n := Node2D.new()
	var poly := Polygon2D.new()
	var r := 14.0
	poly.polygon = PackedVector2Array([
		Vector2(-r, -r), Vector2(r, -r), Vector2(r, r), Vector2(-r, r)])
	poly.color = Color.from_hsv(fmod(float(nid) * 0.137, 1.0), 0.72, 0.95)
	n.add_child(poly)
	# 标出"这是我"
	if nid == _my_net:
		var ring := Polygon2D.new()
		ring.polygon = PackedVector2Array([
			Vector2(-r - 5, -r - 5), Vector2(r + 5, -r - 5),
			Vector2(r + 5, r + 5), Vector2(-r - 5, r + 5)])
		ring.color = Color(1, 1, 1, 0.28)
		n.add_child(ring)
		n.move_child(ring, 0)
	add_child(n)
	_views[nid] = n
	return n


func _build_hud() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)
	_hud = Label.new()
	_hud.position = Vector2(16, 12)
	_hud.add_theme_font_size_override("font_size", 14)
	layer.add_child(_hud)


func _update_hud() -> void:
	var lines: Array[String] = []
	var stats := NetTool.get_stats()
	var role_name: String = ["NONE", "SERVER", "CLIENT"][int(stats.get("role", 0))]
	lines.append("Role: %s   my_net: %d   %.1fs" % [role_name, _my_net, _elapsed])
	if stats.has("server"):
		var s: Dictionary = stats["server"]
		lines.append("tick=%d players=%d entities=%d" % [
			int(s.get("tick", 0)), int(s.get("players", 0)), _view_pos.size()])
	if stats.has("client"):
		var c: Dictionary = stats["client"]
		lines.append("player=%d rtt=%dms lag=%d pending=%d" % [
			int(c.get("player_id", 0)), int(c.get("rtt_ms", -1)),
			int(c.get("lag_ticks", 0)), int(c.get("pending_inputs", 0))])
	_hud.text = "\n".join(lines)
