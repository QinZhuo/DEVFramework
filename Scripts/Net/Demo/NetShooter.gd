extends Node2D

## 联机射击小游戏 Demo —— 用于真实场景的同步验证。
##
## 这不是玩具: 它包含子弹(高频生成销毁)、敌人 AI、拾取物、伤害、计分、回溯命中,
## 基本覆盖了一个真实小游戏会遇到的全部网络同步难点。
##
## 操作: WASD 移动 / 空格冲刺 / 鼠标瞄准 / 左键或 J 开火
## 命令行:
##   godot --path . res://Scenes/Net/NetShooter.tscn -- --role=host --port=47900
##   godot --path . res://Scenes/Net/NetShooter.tscn -- --role=client --port=47900 --address=127.0.0.1

const Logic := preload("res://Scripts/Net/Demo/ShooterLogic.gd")
const MoveComp := preload("res://Scripts/Entity/ECS/ECSDemoMoveComponent.gd")
const CombatComp := preload("res://Scripts/Entity/ECS/CombatState.gd")

var _role := ""
var _port := 47900
var _address := "127.0.0.1"
var _seed := 12345
var _use_loopback := false

## 服务端: 权威世界; 客户端: 本地副本(远端来自快照, 自己走预测)
var _state: Logic.State = null
## 客户端自己的预测状态(与 _state 分离, 只预测自己的角色)
var _pred: Logic.State = null

var _schema := NetSchema.new()
var _my_net := 0
var _my_player_id := 0
var _elapsed := 0.0
var _hud: Label = null
var _kill_feed: Array[String] = []

## 网络质量统计
var _rtt_samples: Array[int] = []
var _last_rtt_mark := 0.0
var _recv_bytes := 0
var _packets_in := 0
var _packets_out := 0
var _stat_timer := 0.0
var _bytes_per_sec := 0.0

## 每帧的输入缓存(客户端预测与服务端权威用同一份)
var _input := 0


func _ready() -> void:
	_parse_args()
	randomize()
	_build_ui()
	_setup_schema()

	_state = Logic.new_state(_seed)
	NetTool.set_schema(_schema)

	NetTool.on_spawn_player = _on_spawn_player
	NetTool.on_collect_snapshot = _collect_snapshot
	NetTool.on_collect_positions = _collect_positions
	NetTool.tier_of = _tier_of
	NetTool.on_tick = _on_tick
	NetTool.on_world_tick = _on_world_tick
	NetTool.on_predict = _on_predict
	NetTool.on_apply_snapshot = _on_apply_snapshot
	NetTool.on_replay = _on_replay
	NetTool.sample_input = _sample_input

	if _role == "host":
		var kind := NetTool.Transport.LOOPBACK if _use_loopback else NetTool.Transport.ENET
		var err := NetTool.host(_port, 10, kind)
		if err != OK:
			_log_line("host 失败 err=%d" % err)
			return
		var srv := NetTool.get_server()
		if srv != null:
			# 服务端开启回溯命中判定
			srv.lag_compensation = NetLagCompensation.new()
			srv.lag_compensation.max_rewind_ticks = 12
		_my_player_id = srv.get_local_player_id() if srv != null else 1
		NetTool.start_lan_broadcast(_port + 1, {room_id = "shooter", name = "Net Shooter"})
		print("NETSHOOTER started role=host port=%d" % _port)
	else:
		var kind2 := NetTool.Transport.LOOPBACK if _use_loopback else NetTool.Transport.ENET
		var err2 := NetTool.join(_address, _port, "client", kind2)
		if err2 != OK:
			_log_line("join 失败 err=%d" % err2)
			return
		var c := NetTool.get_client()
		if c != null:
			c.entity_spawned.connect(_on_entity_spawned)
			c.entity_despawned.connect(_on_entity_despawned)
			c.custom_event.connect(_on_custom_event)
			c.connected.connect(func(pid: int) -> void:
				_my_player_id = pid
				_my_net = c.local_net_entity
				_pred = Logic.new_state(_seed)
				print("NETSHOOTER joined player=%d net=%d" % [pid, _my_net]))
		print("NETSHOOTER started role=client port=%d" % _port)


func _parse_args() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--role="):
			_role = a.substr(7)
		elif a.begins_with("--port="):
			_port = int(a.substr(7))
		elif a.begins_with("--address="):
			_address = a.substr(10)
		elif a.begins_with("--seed="):
			_seed = int(a.substr(7))
		elif a == "--loopback":
			_use_loopback = true


func _setup_schema() -> void:
	_schema = NetSchema.new()
	_schema.register(MoveComp, {
		# 量化: Vector2 从 8 字节压到 4 字节, 带宽直接减半。
		# 竞技场 1280×720, 量程 ±4096 下分辨率约 0.125 单位 —— 远细于一个像素。
		&"pos": NetSchema.T_VECTOR2Q,
		&"vel": NetSchema.T_VECTOR2Q,
	})
	_schema.register(CombatComp, {
		&"kind": NetSchema.T_INT,
		&"hp": NetSchema.T_INT,
		&"owner": NetSchema.T_INT,
		&"ttl": NetSchema.T_FLOAT,
		&"aim": NetSchema.T_FLOAT,
	})


# ------------------------------------------------------------ 服务端钩子

func _on_spawn_player(_net_entity: int, player_id: int) -> int:
	var nid := Logic.add_player(_state, player_id)
	return nid


func _on_tick(input: int, player_id: int, _tick: int) -> void:
	# 只应用单个玩家的输入(on_tick 每玩家各调一次)
	var nid := _net_of_player(player_id)
	if nid != 0:
		Logic.step_player(_state, nid, input, NetProtocol.TICK_DELTA)


## 世界统一演化: 每 tick 恰好一次
func _on_world_tick(_tick: int) -> void:
	Logic.step_world(_state, NetProtocol.TICK_DELTA)
	_drain_events()


func _net_of_player(player_id: int) -> int:
	for nid in _state.players:
		if int(_state.players[nid]["player_id"]) == player_id:
			return int(nid)
	return 0


func _collect_snapshot() -> Dictionary:
	return Logic.to_snapshot(_state)


func _collect_positions() -> Dictionary:
	var out := {}
	for nid in _state.entities:
		out[int(nid)] = (_state.entities[nid] as Dictionary)["pos"]
	return out


## 分级发送: 玩家和子弹必须每帧跟手, 远处的拾取物/杂项可以慢一点。
## 10 人局里真正贵的是那几十个杂项实体, 降频能省掉大半带宽。
func _tier_of(net_id: int) -> int:
	var e: Dictionary = _state.entities.get(net_id, {})
	if e.is_empty():
		return 0
	var kind: int = int(e.get("kind", 0))
	# 玩家与子弹: 命中判定依赖精确位置, 一帧都不能省
	if kind == Logic.KIND_PLAYER or kind == Logic.KIND_BULLET:
		return 0
	# 敌人: 按距离分段 —— 近处每帧, 远处降到 1/3
	var local_pos: Variant = _local_view_pos()
	if local_pos != null:
		var d: float = (e["pos"] as Vector2).distance_to(local_pos as Vector2)
		if d > 900.0:
			return 2
		if d > 450.0:
			return 1
	return 0


## 本地视角位置(自己有预测就用预测值, 否则用权威值)
func _local_view_pos() -> Variant:
	if _my_net != 0 and _pred != null and _pred.entities.has(_my_net):
		return _pred.entities[_my_net]["pos"]
	if _my_net != 0 and _state.entities.has(_my_net):
		return _state.entities[_my_net]["pos"]
	return null


## 取出业务事件并广播给所有客户端(可靠通道)
func _drain_events() -> void:
	if _state.events.is_empty():
		return
	var srv := NetTool.get_server()
	for ev in _state.events:
		if srv != null:
			srv.push_custom_event(JSON.stringify(ev), int(ev.get("net_id", 0)))
	_state.events.clear()


# ------------------------------------------------------------ 客户端钩子

func _on_predict(input: int, _tick: int) -> void:
	if _pred == null or _my_net == 0:
		return
	var e: Variant = _pred.entities.get(_my_net, null)
	if e == null:
		return
	Logic.step_player(_pred, _my_net, input, NetProtocol.TICK_DELTA)


func _on_apply_snapshot(snapshot: Dictionary, _tick: int) -> void:
	# 远端实体直接以服务器为准
	for nid in snapshot:
		var n := int(nid)
		var comps: Dictionary = snapshot[nid]
		if not comps.has(&"ECSDemoMoveComponent"):
			continue
		var e: Dictionary = _state.entities.get(n, {})
		e["pos"] = NetComponentReader.as_vec2(comps, &"ECSDemoMoveComponent", &"pos",
			e.get("pos", Vector2.ZERO))
		e["vel"] = NetComponentReader.as_vec2(comps, &"ECSDemoMoveComponent", &"vel",
			e.get("vel", Vector2.ZERO))
		e["kind"] = NetComponentReader.as_int(comps, &"CombatState", &"kind", e.get("kind", 0))
		e["hp"] = NetComponentReader.as_int(comps, &"CombatState", &"hp", e.get("hp", 0))
		e["owner"] = NetComponentReader.as_int(comps, &"CombatState", &"owner", e.get("owner", 0))
		e["ttl"] = NetComponentReader.as_float(comps, &"CombatState", &"ttl", e.get("ttl", -1.0))
		e["aim"] = NetComponentReader.as_float(comps, &"CombatState", &"aim", e.get("aim", 0.0))
		_state.entities[n] = e

	# 自己: 接受服务器的权威值, 之后由 on_replay 把未确认输入重放回"现在"。
	# 这里不做 lerp 平滑 —— 平滑会掩盖真正的同步误差, 让问题一直藏着。
	if _my_net != 0 and _pred != null:
		var authoritative: Dictionary = _state.entities.get(_my_net, {})
		var pe: Dictionary = _pred.entities.get(_my_net, {})
		if not pe.is_empty() and not authoritative.is_empty():
			pe["pos"] = authoritative["pos"]
			pe["vel"] = authoritative.get("vel", Vector2.ZERO)
			pe["hp"] = int(authoritative.get("hp", 100))


## 和解重放: 把服务器还没确认的输入依次再走一遍, 把状态从"服务器那一刻"推回"现在"。
## 只动自己, 不产生事件 —— 它一帧内可能被连着调用好几次。
func _on_replay(input: int, _tick: int) -> void:
	if _pred == null or _my_net == 0:
		return
	if not _pred.entities.has(_my_net):
		return
	Logic.step_player(_pred, _my_net, input, Logic.TICK)


func _on_entity_spawned(net_id: int, comps: Dictionary) -> void:
	_state.entities[net_id] = {
		kind = NetComponentReader.as_int(comps, &"CombatState", &"kind"),
		pos = NetComponentReader.as_vec2(comps, &"ECSDemoMoveComponent", &"pos"),
		vel = NetComponentReader.as_vec2(comps, &"ECSDemoMoveComponent", &"vel"),
		hp = NetComponentReader.as_int(comps, &"CombatState", &"hp"),
		owner = NetComponentReader.as_int(comps, &"CombatState", &"owner"),
		ttl = NetComponentReader.as_float(comps, &"CombatState", &"ttl", -1.0),
		aim = NetComponentReader.as_float(comps, &"CombatState", &"aim", 0.0),
	}


func _on_entity_despawned(net_id: int) -> void:
	_state.entities.erase(net_id)
	if _pred != null and net_id != _my_net:
		_pred.entities.erase(net_id)


func _on_custom_event(net_id: int, payload: String) -> void:
	var ev = JSON.parse_string(payload)
	if not (ev is Dictionary):
		return
	var t := str(ev.get("type", ""))
	match t:
		"kill":
			_log_line("击杀 #%d" % net_id)
		"heal":
			_log_line("拾取治疗 #%d" % net_id)
		"hurt":
			pass


# ------------------------------------------------------------ 输入

func _sample_input() -> int:
	var bits := 0
	if Input.is_physical_key_pressed(KEY_W): bits |= NetProtocol.INPUT_FORWARD
	if Input.is_physical_key_pressed(KEY_S): bits |= NetProtocol.INPUT_BACK
	if Input.is_physical_key_pressed(KEY_A): bits |= NetProtocol.INPUT_LEFT
	if Input.is_physical_key_pressed(KEY_D): bits |= NetProtocol.INPUT_RIGHT
	if Input.is_physical_key_pressed(KEY_SPACE): bits |= NetProtocol.INPUT_SPRINT
	if Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT) or Input.is_physical_key_pressed(KEY_J):
		bits |= NetProtocol.INPUT_ACTION
	# 瞄准: 鼠标相对屏幕中心的角度, 量化进 8 bit
	var aim := (get_global_mouse_position() - _my_pos()).angle()
	bits |= (NetProtocol.encode_angle(aim) << NetProtocol.INPUT_AIM_SHIFT)
	return bits


func _my_pos() -> Vector2:
	if _pred != null and _pred.entities.has(_my_net):
		return _pred.entities[_my_net]["pos"]
	if _state.entities.has(_my_net):
		return _state.entities[_my_net]["pos"]
	return Logic.ARENA.size * 0.5


# ------------------------------------------------------------ 主循环

func _process(delta: float) -> void:
	_elapsed += delta
	_input = _sample_input()

	NetTool.update(delta)

	if NetTool.get_role() == NetTool.Role.SERVER:
		NetTool.set_local_input(_input)

	# 客户端: 自己的角色用预测值覆盖显示
	if _pred != null and _my_net != 0 and _pred.entities.has(_my_net) \
			and _state.entities.has(_my_net):
		_state.entities[_my_net]["pos"] = _pred.entities[_my_net]["pos"]
		_state.entities[_my_net]["aim"] = _pred.entities[_my_net].get("aim", 0.0)

	_collect_net_stats(delta)
	queue_redraw()
	_update_hud()


func _collect_net_stats(delta: float) -> void:
	var c := NetTool.get_client()
	if c != null:
		var rtt := c.get_rtt_ms()
		if rtt >= 0:
			_rtt_samples.append(rtt)
			if _rtt_samples.size() > 60:
				_rtt_samples.pop_front()
	_stat_timer += delta
	if _stat_timer >= 1.0:
		_stat_timer = 0.0
		_bytes_per_sec = float(_recv_bytes)
		_recv_bytes = 0


func _avg_rtt() -> int:
	if _rtt_samples.is_empty():
		return -1
	var sum := 0
	for r in _rtt_samples:
		sum += r
	return sum / _rtt_samples.size()


# ------------------------------------------------------------ 渲染

func _draw() -> void:
	draw_rect(Logic.ARENA, Color(0.07, 0.08, 0.10))
	# 网格
	var step := 80.0
	var x := 0.0
	while x <= Logic.ARENA.size.x:
		draw_line(Vector2(x, 0), Vector2(x, Logic.ARENA.size.y), Color(1, 1, 1, 0.04))
		x += step
	var y := 0.0
	while y <= Logic.ARENA.size.y:
		draw_line(Vector2(0, y), Vector2(Logic.ARENA.size.x, y), Color(1, 1, 1, 0.04))
		y += step

	for nid in _state.entities:
		var e: Dictionary = _state.entities[nid]
		var pos: Vector2 = e.get("pos", Vector2.ZERO)
		var kind := int(e.get("kind", 0))
		match kind:
			Logic.KIND_PLAYER:
				var is_me := int(nid) == _my_net
				var col := Color(0.35, 0.85, 1.0) if is_me else Color(0.95, 0.55, 0.25)
				draw_circle(pos, Logic.PLAYER_RADIUS, col)
				if is_me:
					draw_arc(pos, Logic.PLAYER_RADIUS + 4, 0, TAU, 32, Color(1, 1, 1, 0.7), 2.0)
				# 炮口方向
				var aim := float(e.get("aim", 0.0))
				draw_line(pos, pos + Vector2(cos(aim), sin(aim)) * 26.0, Color.WHITE, 3.0)
				# 血条
				var hp := int(e.get("hp", 100))
				var w := 36.0
				draw_rect(Rect2(pos + Vector2(-w * 0.5, -Logic.PLAYER_RADIUS - 12), Vector2(w, 4)),
					Color(0, 0, 0, 0.6))
				draw_rect(Rect2(pos + Vector2(-w * 0.5, -Logic.PLAYER_RADIUS - 12),
					Vector2(w * clampf(float(hp) / float(Logic.PLAYER_MAX_HP), 0, 1), 4)),
					Color(0.3, 0.95, 0.4))
			Logic.KIND_BULLET:
				draw_circle(pos, Logic.BULLET_RADIUS, Color(1.0, 0.95, 0.4))
			Logic.KIND_ENEMY:
				draw_circle(pos, Logic.ENEMY_RADIUS, Color(0.9, 0.25, 0.35))
			Logic.KIND_PICKUP:
				draw_circle(pos, Logic.PICKUP_RADIUS, Color(0.3, 0.95, 0.55))

	# 只画玩家自己的准星(远端玩家的瞄准已含在炮口方向里)
	if _my_net != 0:
		var mp := get_global_mouse_position()
		draw_arc(mp, 10, 0, TAU, 20, Color(1, 1, 1, 0.5), 1.5)


func _build_ui() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)
	_hud = Label.new()
	_hud.position = Vector2(14, 10)
	_hud.add_theme_font_size_override("font_size", 13)
	_hud.add_theme_color_override("font_color", Color(0.9, 0.95, 1.0))
	layer.add_child(_hud)


func _update_hud() -> void:
	var role_name: String = ["NONE", "SERVER", "CLIENT"][int(NetTool.get_role())]
	var st := Logic.stats(_state)
	var counts: Dictionary = st["counts"]
	var lines: Array[String] = []
	lines.append("角色 %s   我=%d   %.0fs" % [role_name, _my_net, _elapsed])
	lines.append("实体 %d (玩家%d 子弹%d 敌人%d 拾取%d)" % [
		int(st["total"]), int(counts.get(Logic.KIND_PLAYER, 0)),
		int(counts.get(Logic.KIND_BULLET, 0)), int(counts.get(Logic.KIND_ENEMY, 0)),
		int(counts.get(Logic.KIND_PICKUP, 0))])

	var c := NetTool.get_client()
	if c != null:
		var cs := c.get_stats()
		lines.append("RTT %dms  预测滞后 %d tick  待确认输入 %d" % [
			_avg_rtt(), int(cs.get("lag_ticks", 0)), int(cs.get("pending_inputs", 0))])
	var srv := NetTool.get_server()
	if srv != null:
		var ss := srv.get_stats()
		lines.append("tick %d  玩家 %d  下行 %d B/s" % [
			int(ss.get("tick", 0)), int(ss.get("players", 0)), _bytes_per_sec])

	if not _kill_feed.is_empty():
		lines.append("— " + "  ".join(_kill_feed))
	_hud.text = "\n".join(lines)


func _log_line(s: String) -> void:
	_kill_feed.append(s)
	while _kill_feed.size() > 4:
		_kill_feed.pop_front()
