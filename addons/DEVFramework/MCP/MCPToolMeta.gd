@tool
extends RefCounted

## 工具的分类与域: 各一行, 是 annotations 与 tools/list 可见性的唯一来源。
## 未登记的工具按破坏性 + core 处理 —— 漏标只会多提示一次, 不会静默当安全操作。

const READ_ONLY := [
	"validate_script", "list_dir", "query_classdb", "get_logs",
	"get_scene_tree", "get_node_info", "get_interactables",
	"get_project_info", "get_editor_activity", "list_instances",
	"search_symbols", "search_resource_users", "check_script_freshness", "rescan_filesystem", "read_file",
	"crash_report", "whoami", "search_tools", "list_toolsets", "changes_since",
	"job_wait", "job_list", "wait_for_state", "session_digest",
]

const MUTATING := [
	"take_screenshot", "inspect_resource", "set_node_property", "add_node", "undo",
	"save_scene", "open_scene", "clear_logs", "refresh_tools", "measure_perf", "job_cancel",
	"set_toolsets", "export_build",
	"simulate_click", "simulate_drag", "simulate_key", "simulate_text", "simulate_scroll",
	"run_tests",
]

const DESTRUCTIVE := [
	"write_file", "delete_file", "move_file",
	"remove_node", "apply_scene_edits",
	"set_main_scene", "set_project_setting", "reimport", "create_resource",
	"restart_editor", "control_game", "launch_project", "build_native",
	"call_node_method", "eval_code", "run_batch",
]

## 默认可见的域: 覆盖日常 80% 动作。其余域靠 search_tools 直接调用 —— 隐藏不等于禁用
## (set_toolsets 只改清单, 且要客户端重连才看得到, 不能当"打开工具"用)。
## core 里必须留"入口工具"(control_game), 否则 live 域的东西永远没机会被发现。
const DEFAULT_TOOLSET := "core"

const TOOLSETS := {
	"core": [
		"get_project_info", "whoami", "search_tools", "set_toolsets",
		"read_file", "write_file", "search_symbols", "get_logs",
		"get_scene_tree", "get_node_info", "apply_scene_edits", "save_scene", "run_batch", "changes_since",
		"session_digest",
		# control_game 必须在常驻面: 它是"让游戏跑起来"的唯一入口, 藏在 live 域里就成了
		# "要用游戏侧工具, 先得有游戏; 要起游戏, 先得开 live" 的死循环。
		"control_game",
	],
	"scene": [
		"add_node", "set_node_property", "remove_node", "undo", "open_scene",
	"get_interactables", "call_node_method", "get_editor_activity",
	],
	"live": [
		"launch_project", "simulate_click", "simulate_drag", "simulate_key",
		"simulate_text", "simulate_scroll", "take_screenshot", "wait_for_state", "measure_perf", "eval_code",
		"crash_report",
	],
	"verify": [
		"run_tests", "job_wait", "job_list", "job_cancel", "validate_script", "check_script_freshness", "rescan_filesystem",
		"clear_logs", "refresh_tools", "list_toolsets",
	],
	"assets": [
		"list_dir", "query_classdb", "inspect_resource", "search_resource_users",
		"create_resource", "reimport", "export_build",
	],
	"project": [
		"delete_file", "move_file", "set_main_scene", "set_project_setting",
		"restart_editor", "build_native", "list_instances",
	],
}

const TOOLSET_NAMES := ["core", "scene", "live", "verify", "assets", "project"]


static func build(name: String, desc: String, input_schema: Dictionary, kind := "") -> Dictionary:
	var read_only := kind == "read_only" or (kind.is_empty() and READ_ONLY.has(name))
	var mutating := kind == "mutating" or (kind.is_empty() and MUTATING.has(name))
	# 只发"有信息量"的那一位: readOnlyHint 恒有; destructiveHint 只在真破坏时出现。
	# idempotentHint 与 read_only 完全重合、openWorldHint 恒 false —— 发出去只是四个布尔占位(约 90 字符/工具),
	# 协议里缺省即为未知, 宿主按 destructive 决定是否弹确认, 不需要它们。
	var annotations := {"readOnlyHint": read_only}
	if not read_only:
		annotations["destructiveHint"] = not mutating
	return {
		"name": name,
		"description": desc,
		"inputSchema": input_schema,
		"annotations": annotations,
	}


static func is_read_only(name: String) -> bool:
	return READ_ONLY.has(name)


static func toolset_of(name: String) -> String:
	for set_name in TOOLSETS:
		if (TOOLSETS[set_name] as Array).has(name):
			return set_name
	return DEFAULT_TOOLSET


## 注册表自检: 只查"登记了的名字是否真存在", 不查分类是否自洽(三张名单已互斥)。
static func audit_against(registered: Dictionary) -> Array[String]:
	var issues: Array[String] = []
	for entry in [["READ_ONLY", READ_ONLY], ["MUTATING", MUTATING], ["DESTRUCTIVE", DESTRUCTIVE]]:
		for n in entry[1]:
			if not registered.has(n):
				issues.append("%s 含未注册的工具名 '%s'" % [entry[0], n])
	for set_name in TOOLSETS:
		for n in TOOLSETS[set_name]:
			if not registered.has(n):
				issues.append("工具集 %s 含未注册的工具名 '%s'" % [set_name, n])
	# 反向: 注册了却没归域的工具会静默落进 core, 把常驻面撑大。
	for tool_name in registered.keys():
		if not TOOLSETS[DEFAULT_TOOLSET].has(tool_name) and toolset_of(tool_name) == DEFAULT_TOOLSET:
			issues.append("工具 %s 未归入任何域 —— 会落进 core" % tool_name)
	return issues
