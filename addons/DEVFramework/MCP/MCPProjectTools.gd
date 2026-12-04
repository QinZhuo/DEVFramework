@tool
extends RefCounted

## ======= 项目信息域 =======
## 只调用不复制实现。**必须带 @tool 且不声明 class_name**, 详见 MCPDevServer 顶部注释。
const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")
const MCPToolContract := preload("res://addons/DEVFramework/MCP/MCPToolContract.gd")
const MCPSearchTools := preload("res://addons/DEVFramework/MCP/MCPSearchTools.gd")

## 编辑根节点的读取走**跨域共享件**: 三个域都在用, 留私有副本等于埋一份会静默分叉的复制粘贴。
const MCPEditorEnv := preload("res://addons/DEVFramework/MCP/MCPEditorEnv.gd")

## 会话事实的提供器(无参 Callable)。与 dev 域的 _eval_ctx_provider 同构。
static var _session_facts_provider: Callable = Callable()

## 漏接缝只告警一次的闸。static 而非成员: 只有 static 能活过热重载。
static var _warned_no_provider := false


## 注入会话事实的提供器(以最后一次为准)。服务器须在**编辑器进程**注册时调一次。
## 本域选"注入 + 漏调可见"而非自建: 四个字段都无引擎级静态等价物, 且不能整体报错(这两个工具另有大量与状态无关的载荷)。
static func set_session_facts_provider(provider: Callable) -> void:
	_session_facts_provider = provider
	_warned_no_provider = false


## ======= 域注册入口 =======
static func register(add_tool: Callable) -> void:
	add_tool.call("get_project_info",
		"项目信息。section=basic 概览/settings 关键配置/classes 全局类清单。",
		{"type": "object", "properties": {
			"section": {"type": "string", "enum": ["basic", "settings", "classes"], "description": "信息分区, 默认 basic"},
			"filter": {"type": "string", "description": "settings 段: 只回名字含该子串的 input/autoload(如 'ui_')"},
		}},
		_handle_get_project_info)

	add_tool.call("get_editor_activity",
		"编辑器状态: 打开场景/选中节点/正在运行的游戏。",
		MCPToolContract.no_arg(),
		_handle_get_editor_activity)


## ======= 实现 =======

static func _handle_get_project_info(args: Dictionary) -> Dictionary:
	var section := VariantTool.get_string(args, "section", "basic")
	if section == "settings":
		return _project_settings_info(args)
	if section == "classes":
		return MCPSearchTools.global_classes_info()
	if section != "basic":
		return MCPResult.fail("未知 section: %s (可选 basic/settings/classes)" % section)
	var root := MCPEditorEnv.edited_root()
	var info := {
		"project_name": ProjectSettings.get_setting("application/config/name", ""),
		"godot_version": Engine.get_version_info(),
		"editor": Engine.is_editor_hint(),
		"debug_build": OS.is_debug_build(),
		"current_scene": root.get_scene_file_path() if root else null,
		"mode": _mode(),
		"mcp_port": _mcp_port(),
	}
	_apply_session_facts(info)
	return MCPResult.ok_json(info)


## 感知编辑器当前状态(打开场景/选中节点/是否在跑游戏), **只报"人此刻在做什么"**:
## 进程与会话事实(mcp_running / game_running / bridge_ready / 实例身份)统一由 get_project_info(basic) 给出, 同一份事实不容两个来源。
static func _handle_get_editor_activity(_args: Dictionary) -> Dictionary:
	if not Engine.is_editor_hint():
		return MCPResult.fail("仅在编辑器模式可用")
	var out := {}
	var root := MCPEditorEnv.edited_root()
	if root:
		out["open_scene"] = root.get_scene_file_path()
		out["scene_name"] = str(root.name)
	var selection := EditorInterface.get_selection()
	if selection != null:
		var selected: Array[Node] = []
		for n in selection.get_selected_nodes():
			selected.append(n)
		out["selected_nodes"] = selected.map(func(n: Node): return str(n.get_path()))
	# 这是"人在做什么": game_running 说"有没有游戏进程", 这里说"跑的是哪个场景"。
	var playing := EditorInterface.get_playing_scene()
	out["playing_scene"] = playing if not playing.is_empty() else null
	out["hint"] = "进程/会话事实(mcp_running、game_running、bridge_ready、实例身份)见 get_project_info(scope=basic)"
	return MCPResult.ok_json(out)


## input/ 动作名可能有几十上百条, 全量列出来只是把项目设置抄进上下文: 默认只给前 40 条, 要更多用 filter 收窄。
const MAX_INPUT_ACTIONS := 40


static func _project_settings_info(args: Dictionary = {}) -> Dictionary:
	var root := MCPEditorEnv.edited_root()
	var filter := VariantTool.get_string(args, "filter").strip_edges().to_lower()
	var all_actions := _input_actions()
	var actions: Array = all_actions
	if not filter.is_empty():
		actions = all_actions.filter(func(n: Variant) -> bool: return str(n).to_lower().contains(filter))
	elif all_actions.size() > MAX_INPUT_ACTIONS:
		actions = all_actions.slice(0, MAX_INPUT_ACTIONS)
	var info := {
		"main_scene": ProjectSettings.get_setting("application/run/main_scene", ""),
		"project_name": ProjectSettings.get_setting("application/config/name", ""),
		"autoloads": _autoloads(filter),
		"input_actions": actions,
		"input_action_count": all_actions.size(),
		"current_scene": root.get_scene_file_path() if root else null,
	}
	# 只回真正命名过的层: 空映射占位置却没信息。
	for entry in [["layers_2d", "layer_names/2d_physics"], ["layers_2d_render", "layer_names/2d_render"],
			["layers_3d", "layer_names/3d_physics"], ["layers_3d_render", "layer_names/3d_render"]]:
		var named := _named_layers(str(entry[1]))
		if not named.is_empty():
			info[str(entry[0])] = named
	if actions.size() < all_actions.size():
		info["input_actions_truncated"] = true
		info["hint"] = "input_actions 只回了 %d/%d 条; 传 filter(如 \"ui_\") 收窄" % [actions.size(), all_actions.size()]
	return MCPResult.ok_json(info)


## 收集 autoload 单例(名字 -> 路径); filter 非空时只留名字含该子串的。
## project.godot 里单例写成 "*res://..." —— 前缀是"启用为单例"的标记, 不是路径的一部分, 必须剥掉
## (旧实现把它当条件排除了, 于是真正的 autoload 一个都列不出来)。
static func _autoloads(filter := "") -> Dictionary:
	var out := {}
	for key in ProjectSettings.get_property_list():
		var name: String = str(key.get("name", ""))
		if name.begins_with("autoload/") and name.count("/") == 1:
			var keyname := name.trim_prefix("autoload/")
			if not filter.is_empty() and not keyname.to_lower().contains(filter):
				continue
			var val = ProjectSettings.get_setting(name)
			if val is String and not val.is_empty():
				out[keyname] = val.trim_prefix("*").trim_prefix("&")
	return out


static func _input_actions() -> Array:
	var out := []
	for key in ProjectSettings.get_property_list():
		var name: String = str(key.get("name", ""))
		if name.begins_with("input/"):
			out.append(name.trim_prefix("input/"))
	return out


static func _named_layers(setting_key: String) -> Dictionary:
	var out := {}
	for key in ProjectSettings.get_property_list():
		var name: String = str(key.get("name", ""))
		if name.begins_with(setting_key + "/"):
			var idx := name.trim_prefix(setting_key + "/")
			out[int(idx)] = ProjectSettings.get_setting(name)
	return out


## ======= 会话事实(本域唯一的接缝) =======

## 把宿主侧才知道的会话事实写进载荷。两个工具共用, 故两个工具永远给出同一组值。
static func _apply_session_facts(info: Dictionary) -> void:
	var facts := _facts()
	info["mcp_running"] = facts.get("mcp_running")
	info["game_running"] = facts.get("game_running")
	info["bridge_ready"] = facts.get("bridge_ready")
	# session_active 与 game_running 同源, 不由外部注入。
	info["session_active"] = facts.get("game_running")
	# 多实例身份: 只在宿主注入时才出现(旧宿主/运行时进程没有这几个键), 缺省不写 null。
	for key in ["instance_id", "instance_role", "mcp_port", "instance_note", "registry"]:
		if facts.has(key):
			info[key] = facts.get(key)
	if not facts.is_empty():
		return
	# 漏调的可见性依据: 载荷里显式标注 + 告警一次(缺任一条本域就静默失效)。
	info["session_facts"] = "unavailable"
	if not _warned_no_provider:
		_warned_no_provider = true
		push_warning("MCPProjectTools: 会话事实未注入 —— get_project_info 的 basic 段与 \
get_editor_activity 的 game_running/bridge_ready/mcp_running/session_active 恒为 null。\
宿主侧须在 _register_project_tools() 内调 set_session_facts_provider(...)")


## 现取现用一份会话事实。provider 缺失或返回非字典时返回空字典(由调用方转成 null + 告警)。
static func _facts() -> Dictionary:
	if not _session_facts_provider.is_valid():
		return {}
	var facts = _session_facts_provider.call()
	return facts if facts is Dictionary else {}


## ======= 本域辅助 =======

## 进程形态。本域只在编辑器进程注册, 故这是编译期可证的常量而非状态读取。
static func _mode() -> String:
	return "editor"


## MCP 中枢端口。设置键与默认值在此**重复**一次: 唯一定义处是 MCPDevServer.SETTING_HUB_PORT, 本域只读不写(默认 9988)。
static func _mcp_port() -> int:
	return int(ProjectSettings.get_setting("dev_framework/mcp/hub_port", 9988))


## ======= 唯一的状态缝: 这几个字段为何不自取、也不推导 =======
## 引擎层没有可替代的静态 API(如 EditorDebuggerPlugin.get_sessions() 必须有插件实例); 也不能推导 —— 编一个"看起来合理"的默认值恰好是闸门静默失效的经典形态。
## 主文件侧接线注意**别留同名函数**: audit 按函数名在全目录找第一个命中, 留了旧副本会切错。