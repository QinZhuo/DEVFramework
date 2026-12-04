@tool
## ECS 运行时查看器(EditorDebuggerPlugin): 游戏运行时在 Debugger 面板新增 tab ——
## 左侧系统耗时/拓扑, 右侧实体组件树与改值。

class_name ECSDebuggerPlugin
extends EditorDebuggerPlugin

const PREFIX := "ecs_debug"

var _ui: Control = null
var _session: EditorDebuggerSession = null

var _sys_tree: Tree = null        # 系统耗时 3 列
var _topo_label: Label = null
var _auto_refresh: CheckBox = null
var _last_times := {}             # 系统耗时缓存(算占比)

var _entity_edit: LineEdit = null
var _entity_list: Tree = null
var _entity_tree: Tree = null
var _time_hist := {}   # 系统名 -> PerfTool.Rolling(最近 60 帧, 算 avg/max)


func _setup_session(session_id: int) -> void:
	var session := get_session(session_id)
	if session == null:
		return
	_session = session
	_build_ui()
	session.add_session_tab(_ui)
	session.started.connect(func() -> void:
		_request_view()
	)


func _has_capture(capture: String) -> bool:
	return capture.begins_with(PREFIX)


func _capture(message: String, data: Array, _session_id: int) -> bool:
	if not message.begins_with(PREFIX):
		return false
	if _ui == null or _sys_tree == null:
		_build_ui()
		if _ui != null and _session != null:
			_session.add_session_tab(_ui)
	if _ui != null:
		_apply_data(data)
	return true


## 场景文件里的布局/属性可在 Inspector 直接调。
func _build_ui() -> void:
	if _ui != null:
		_ui.queue_free()
	_ui = null
	_sys_tree = null
	_entity_list = null
	_entity_tree = null
	_topo_label = null
	# 历史窗口随 UI 重建: 跨会话残留会让 avg/max 混进上一个进程的数据。
	_time_hist.clear()
	_last_times.clear()

	_ui = (load("res://addons/DEVFramework/ECS/ECSDebuggerView.tscn") as PackedScene).instantiate()
	_ui.name = "ECS 查看器"
	_sys_tree = _ui.get_node("%SysTree")
	_entity_list = _ui.get_node("%EntityList")
	_entity_tree = _ui.get_node("%EntityTree")
	_topo_label = _ui.get_node("%TopoLabel")
	_entity_edit = _ui.get_node("%EntityEdit")

	_sys_tree.set_column_title(0, "系统")
	_sys_tree.set_column_title(1, "耗时")
	_sys_tree.set_column_title(2, "占比")
	_sys_tree.set_column_title(3, "avg")
	_sys_tree.set_column_title(4, "max")
	_sys_tree.set_column_title(5, "调用")
	_sys_tree.set_column_custom_minimum_width(0, 140)
	_sys_tree.set_column_custom_minimum_width(1, 55)
	_sys_tree.set_column_custom_minimum_width(2, 45)
	_sys_tree.set_column_custom_minimum_width(3, 55)
	_sys_tree.set_column_custom_minimum_width(4, 55)
	_sys_tree.set_column_custom_minimum_width(5, 45)

	_ui.get_node("%RefreshBtn").pressed.connect(func() -> void: _request_view())
	_ui.get_node("%ViewBtn").pressed.connect(func() -> void:
		if _session != null:
			_session.send_message(PREFIX, ["entity", int(_entity_edit.text)])
	)
	_entity_list.item_activated.connect(func() -> void:
		var it := _entity_list.get_selected()
		if it != null and it.has_meta("eid") and _session != null:
			_session.send_message(PREFIX, ["entity", it.get_meta("eid")])
	)


func _request_view() -> void:
	if _session != null:
		_session.send_message(PREFIX, ["refresh"])


func _apply_data(data: Array) -> void:
	if data.is_empty() or not (data[0] is Dictionary):
		return
	var payload: Dictionary = data[0]
	if payload.has("systems"):
		_last_times = payload["systems"]
		_update_systems()
	if payload.has("topology"):
		_update_topology(payload["topology"])
	if payload.has("view"):
		_fill_entity_tree(int(payload.get("entity", -1)), payload["view"])
	if payload.has("groups"):
		_fill_entity_groups(payload["groups"])


## 含占比与历史 avg/max; 值非数值时按 0 处理。
func _update_systems() -> void:
	if _time_hist == null:
		_time_hist = {}
	if _last_times == null:
		_last_times = {}
	var vals := {}
	var runs := {}
	for s in _last_times:
		var x: Variant = _last_times[s]
		if x is Dictionary:
			vals[s] = float(x.get("ms", 0.0))
			runs[s] = int(x.get("runs", 0))
		else:
			vals[s] = float(x) if (x is float or x is int) else 0.0
	for s in vals:
		var win: PerfTool.Rolling = _time_hist.get(s)
		if win == null:
			win = PerfTool.Rolling.new(60)
			_time_hist[s] = win
		win.push(float(vals[s]))
	_sys_tree.clear()
	var total := 0.0
	for s in vals:
		total += vals[s]
	var root := _sys_tree.create_item()
	root.set_text(0, "本帧系统耗时合计: %.3f ms" % total)
	for s in vals:
		var it := _sys_tree.create_item(root)
		it.set_text(0, str(s))
		it.set_text(1, "%.3f" % vals[s])
		it.set_text(2, "%.1f%%" % (vals[s] / total * 100.0 if total > 0.0 else 0.0))
		var win: PerfTool.Rolling = _time_hist.get(s)
		if win != null and win.size() > 1:
			it.set_text(3, "%.3f" % win.avg())
			it.set_text(4, "%.3f" % win.peak())
			it.set_text(5, "%d" % runs.get(s, 0))


## 空/类型异常时显示占位。
func _update_topology(topo: Variant) -> void:
	var txt := "拓扑(执行顺序):\n"
	var n := 0
	if topo != null and (topo is Dictionary):
		for i in topo.get("order", []):
			if not (i is Dictionary):
				continue
			n += 1
			txt += "  %d. %s%s\n" % [n, i.get("name", "?"), "  (可并行)" if i.get("parallel", false) else ""]
	_topo_label.text = txt


func _fill_entity_groups(groups: Array) -> void:
	_entity_list.clear()
	var root := _entity_list.create_item()
	root.set_text(0, "实体分组")
	for g in groups:
		var comps: PackedStringArray = g["comps"]
		var cnt: int = int(g.get("count", 0))
		var gi := root.create_child()
		gi.set_text(0, "%s  (%d)" % ["+".join(comps), cnt])
		for id in g.get("entities", []):
			var ei := gi.create_child()
			ei.set_text(0, "实体 %d" % int(id))
			ei.set_meta("eid", int(id))
	root.collapsed = false

func _fill_entity_tree(entity: int, view: Dictionary) -> void:
	_entity_tree.clear()
	var root := _entity_tree.create_item()
	root.set_text(0, "实体 %d" % entity)
	for cn in view:
		var ci := root.create_child()
		ci.set_text(0, str(cn))
		for f in view[cn]:
			var fi := ci.create_child()
			var v: Variant = view[cn][f]
			fi.set_text(0, "%s: %s = %s" % [f, _type_name(v), str(v)])
			fi.set_meta("entity", entity)
			fi.set_meta("comp", str(cn))
			fi.set_meta("field", str(f))
	root.collapsed = false



func _type_name(v: Variant) -> String:
	return type_string(typeof(v))


