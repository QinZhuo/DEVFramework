extends Node2D

## 联机冒烟测试场景: 既能单独手动玩, 也能被自动化脚本用命令行参数驱动。
##
## 用法:
##   房主: godot --headless --path . res://Scenes/Net/NetSmoke.tscn -- --role=host --port=47777
##   加入: godot --headless --path . res://Scenes/Net/NetSmoke.tscn -- --role=client --port=47777
##
## 自动化脚本会解析 stdout 里的 "NETSMOKE" 行来判断成功与否。

const Move := preload("res://Scripts/Entity/ECS/ECSDemoMoveComponent.gd")

## 极简演示世界: 每个玩家一个圆圈, 一直往右走
var _players := {}          ## player_id -> {pos: Vector2, net_entity: int}
var _next_net := 100
var _role := ""
var _port := 47777
var _address := "127.0.0.1"

var _hud: Label = null
var _dots := {}             ## net_entity -> Node2D
var _elapsed := 0.0
var _joined := false
var _use_loopback := false


func _ready() -> void:
	_parse_args()
	_build_hud()
	NetTool.set_schema(_make_schema())
	NetTool.on_spawn_player = _on_spawn_player
	NetTool.on_tick = _on_tick
	NetTool.on_collect_snapshot = _collect_snapshot
	NetTool.on_predict = _on_predict
	NetTool.on_apply_snapshot = _on_apply_snapshot
	NetTool.on_interpolate = _on_interpolate
	NetTool.sample_input = _sample_input

	if _role == "host":
		_host()
	else:
		_join()


func _parse_args() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--role="):
			_role = a.substr(7)
		elif a.begins_with("--port="):
			_port = int(a.substr(7))
		elif a.begins_with("--address="):
			_address = a.substr(10)
		elif a == "--loopback":
			_use_loopback = true


func _make_schema() -> NetSchema:
	var s := NetSchema.new()
	s.register(Move, {&"pos": NetSchema.T_VECTOR2})
	return s


func _build_hud() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)
	_hud = Label.new()
	_hud.position = Vector2(16, 12)
	_hud.add_theme_font_size_override("font_size", 15)
	layer.add_child(_hud)


func _host() -> void:
	var err := NetTool.host(_port, 10, NetTool.Transport.LOOPBACK if _use_loopback else NetTool.Transport.ENET)
	if err != OK:
		print("NETSMOKE host_failed err=%d" % err)
		return
	# 同时开广播, 让局域网可发现
	NetTool.start_lan_broadcast(_port + 1, {room_id = "smoke", name = "NetSmoke", players = 1})
	Role_report("host", _port)


func _join() -> void:
	var err := NetTool.join(_address, _port, "client", NetTool.Transport.LOOPBACK if _use_loopback else NetTool.Transport.ENET)
	if err != OK:
		print("NETSMOKE join_failed err=%d" % err)
		return
	Role_report("client", _port)
	var c := NetTool.get_client()
	if c != null:
		c.connected.connect(func(pid: int) -> void:
			_joined = true
			print("NETSMOKE joined player_id=%d" % pid))


func Role_report(role: String, port: int) -> void:
	print("NETSMOKE started role=%s port=%d" % [role, port])


func _on_spawn_player(net_entity: int, player_id: int) -> int:
	_next_net += 1
	var ne := _next_net if net_entity == 0 else net_entity
	_players[player_id] = {pos = Vector2(float(player_id) * 40.0, 100.0), net_entity = ne}
	return ne


func _on_tick(bits: int, player_id: int, _tick: int) -> void:
	_step(_players, player_id, bits)


func _on_predict(bits: int, _tick: int) -> void:
	var c := NetTool.get_client()
	if c == null:
		return
	# 客户端只为"自己"预测; 别人的位置来自服务器快照。
	# netId 必须用服务器分配的那个 —— 自己编的 id 在服务端快照里根本不存在。
	if c.local_net_entity == 0:
		return
	if not _players.has(c.player_id):
		_players[c.player_id] = {
			pos = Vector2(float(c.player_id) * 40.0, 100.0),
			net_entity = c.local_net_entity,
		}
	_step(_players, c.player_id, bits)


func _step(players: Dictionary, player_id: int, bits: int) -> void:
	if not players.has(player_id):
		return
	var p: Dictionary = players[player_id]
	var axis := NetProtocol.input_to_axis(bits)
	p["pos"] = (p["pos"] as Vector2) + axis * 2.0


func _collect_snapshot() -> Dictionary:
	var out := {}
	for pid in _players:
		var p: Dictionary = _players[pid]
		var ne := int(p.get("net_entity", 0))
		if ne == 0:
			continue
		out[ne] = {&"ECSDemoMoveComponent": {&"pos": p["pos"]}}
	return out


func _on_apply_snapshot(snapshot: Dictionary, _tick: int) -> void:
	# 服务端状态为准: 覆盖本地对应实体
	var c := NetTool.get_client()
	for nid in snapshot:
		var comps: Dictionary = snapshot[nid]
		var vals: Dictionary = comps.get(&"ECSDemoMoveComponent", {})
		if not vals.has(&"pos"):
			continue
		# 找到拥有这个 net_entity 的玩家
		for pid in _players.keys():
			var p: Dictionary = _players[pid]
			if int(p.get("net_entity", 0)) == int(nid):
				p["pos"] = vals[&"pos"]
				if c != null and int(pid) == c.player_id:
					_client_self_pos = vals[&"pos"]
				break


var _client_self_pos := Vector2.ZERO


func _on_interpolate(_a: Dictionary, _ta: int, _b: Dictionary, _tb: int, _alpha: float) -> void:
	pass


func _sample_input() -> int:
	# 冒烟测试: 一直往右下走, 保证位置一定在变化(便于断言"同步确实发生了")
	return NetProtocol.INPUT_RIGHT | NetProtocol.INPUT_BACK


func _process(delta: float) -> void:
	_elapsed += delta
	NetTool.update(delta)
	# 服务端(host)本地玩家输入
	if NetTool.get_role() == NetTool.Role.SERVER:
		NetTool.set_local_input(_sample_input())
	_sync_dots()
	_update_hud()


func _sync_dots() -> void:
	var snap := {}
	if NetTool.get_role() == NetTool.Role.SERVER:
		snap = _collect_snapshot()
	else:
		var c := NetTool.get_client()
		if c != null:
			snap = c.get_latest_snapshot()

	for nid in snap:
		var vals: Dictionary = (snap[nid] as Dictionary).get(&"ECSDemoMoveComponent", {})
		if not vals.has(&"pos"):
			continue
		var dot: Node2D = _dots.get(int(nid), null)
		if dot == null:
			dot = _make_dot(int(nid))
		dot.position = vals[&"pos"]

	# 服务端自己也要显示本地玩家
	if NetTool.get_role() == NetTool.Role.SERVER:
		for pid in _players:
			var p: Dictionary = _players[pid]
			var ne := int(p.get("net_entity", 0))
			if ne == 0:
				continue
			var dot2: Node2D = _dots.get(ne, null)
			if dot2 == null:
				dot2 = _make_dot(ne)
			dot2.position = p["pos"]


func _make_dot(net_id: int) -> Node2D:
	var n := Node2D.new()
	var poly := Polygon2D.new()
	poly.polygon = PackedVector2Array([
		Vector2(-6, -6), Vector2(6, -6), Vector2(6, 6), Vector2(-6, 6),
	])
	# 用 netId 派生颜色, 两端同色便于肉眼比对
	poly.color = Color.from_hsv(fmod(float(net_id) * 0.13, 1.0), 0.75, 0.95)
	n.add_child(poly)
	add_child(n)
	_dots[net_id] = n
	return n


func _update_hud() -> void:
	var lines: Array[String] = []
	var stats := NetTool.get_stats()
	lines.append("Role: %s   elapsed: %.1fs" % [
		["NONE", "SERVER", "CLIENT"][int(stats.get("role", 0))], _elapsed])
	if stats.has("server"):
		var s: Dictionary = stats["server"]
		lines.append("tick=%d players=%d" % [int(s.get("tick", 0)), int(s.get("players", 0))])
		var cs: Dictionary = s.get("clients", {})
		for pid in cs:
			var c: Dictionary = cs[pid]
			lines.append("  peer %d: rtt=%dms ack=%d lag=%d" % [
				int(pid), int(c.get("rtt_ms", -1)),
				int(c.get("snapshot_ack", 0)), int(c.get("lag_ticks", 0))])
	if stats.has("client"):
		var c2: Dictionary = stats["client"]
		lines.append("player=%d rtt=%dms local_tick=%d confirmed=%d pending=%d lag=%d" % [
			int(c2.get("player_id", 0)), int(c2.get("rtt_ms", -1)),
			int(c2.get("local_tick", 0)), int(c2.get("confirmed_tick", 0)),
			int(c2.get("pending_inputs", 0)), int(c2.get("lag_ticks", 0))])
	_hud.text = "\n".join(lines)

	# 供自动化脚本解析进展
	if fmod(_elapsed, 2.0) < 0.02:
		print("NETSMOKE %s" % JSON.stringify(stats))
