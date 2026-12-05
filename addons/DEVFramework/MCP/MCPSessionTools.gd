@tool
extends RefCounted

## ======= 会话域: 长任务 / 日志 / 性能 / 工具面 =======
const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")
const MCPToolContract := preload("res://addons/DEVFramework/MCP/MCPToolContract.gd")
const VariantTool := preload("res://addons/DEVFramework/Core/Tool/VariantTool.gd")

static var _runtime_provider: Callable = Callable()

static func bind(runtime: Callable) -> void:
	_runtime_provider = runtime


## 编辑器进程走 routed(可能转发给游戏进程), 游戏进程走 local —— 两个进程共用同一份 handler 表。
static func _dispatch(base: String, args: Dictionary) -> Dictionary:
	var rt: Variant = _rt()
	if rt == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表")
	return await rt.call("call_" + base + ("_routed" if Engine.is_editor_hint() else "_local"), args)


static func _rt() -> Variant:
	return _runtime_provider.call() if _runtime_provider.is_valid() else null


static func _server() -> Variant:
	var rt: Variant = _rt()
	return null if rt == null else rt.server


static func tools() -> Array:
	var logs_schema := MCPToolContract.logs("200(log)/100(warning|error)", "条目", {
		"process": MCPToolContract.process_arg("editor=编辑器; game=游戏(需在跑)"),
		"kind": {"type": "string", "enum": ["log", "warning", "error"], "description": "获取类别, 默认 log"},
	})
	logs_schema["required"] = ["process"]
	return [
		{
			"name": "whoami",
			"desc": "我是谁: actor、连着谁、进程角色、注册表健康与 schema 体积。",
			"schema": {"type": "object", "properties": {"actor": MCPToolContract.actor_arg()}},
			"handler": _handle_whoami,
		},
		{
			"name": "search_tools",
			"desc": "检索全部工具(含未列出的域)。detail=names|brief|full; 隐藏工具查到即可直接调用。",
			"schema": {"type": "object", "properties": {
				"query": {"type": "string", "description": "关键词, 空格分隔; 空=全部"},
				"detail": {"type": "string", "enum": ["names", "brief", "full"], "description": "names/brief(默认)/full 含 schema"},
				"limit": {"type": "integer", "description": "最多返回条数, 默认 8。"},
			}, "required": ["query"]},
			"handler": _handle_search_tools,
		},
		{
			"name": "set_toolsets",
			"desc": "切换本调用方的 tools/list 可见工具集: core|scene|live|verify|assets|project, all=全开。默认只有 core。只改清单且需客户端重连才看得到; 会话内调隐藏工具请直接用 search_tools 拿到的名字调用。",
			"schema": {"type": "object", "properties": {
				"toolset": {"type": "string", "description": "工具集名, 逗号分隔; all=全部。"},
			}, "required": ["toolset"]},
			"handler": _handle_set_toolsets,
		},
		{
			"name": "list_toolsets",
			"desc": "列出六个工具集与各自工具名、当前启用状态。",
			"schema": MCPToolContract.no_arg(),
			"handler": _handle_list_toolsets,
		},
		{
			"name": "session_digest",
			"desc": "一次调用复位上下文: 工程/场景/最近改动/工具面体积/测试基线。上下文压缩后用它。",
			"schema": {"type": "object", "properties": {
				"changes": {"type": "integer", "description": "回带最近几条改动, 默认 5, 0=不带。"},
			}},
			"handler": _handle_session_digest,
		},
		{
			"name": "changes_since",
			"desc": "自 since 以来改过什么(工具名+目标+时间), 省略 since=全部历史。",
			"schema": {"type": "object", "properties": {
				"since": {"type": "integer", "description": "上次返回的 rev; 省略=0(全部历史)。"},
			}},
			"handler": _handle_changes_since,
		},
		{
			"name": "get_logs",
			"desc": "读日志缓冲。since=上次返回的 next 做增量; 连续重复自动合并(repeat)。",
			"schema": logs_schema,
			"handler": _handle_get_logs,
		},
		{
			"name": "clear_logs",
			"desc": "清空日志缓冲(调试复位)。scope=all|logs|errors。",
			"schema": MCPToolContract.clear_logs(),
			"handler": _handle_clear_logs,
		},
		{
			"name": "run_tests",
			"desc": "跑单元测试(Scripts/Test 下 extends TestCase)。长任务回 job_id, 用 job_wait 轮询。",
			"schema": {"type": "object", "properties": {
				# enum 就地写: run_tests 支持 both, 而共用的 process_arg 只给 editor|game(其余工具确实不支持 both)。
				"process": {"type": "string", "enum": ["editor", "game", "both"], "description": "editor=子进程(默认); game=游戏段; both=两段合并"},
				"script": {"type": "string", "description": "必填: 名字子串/fast/slow/all/源码"},
				"wait_sec": {"type": "number", "minimum": 0, "maximum": 25, "description": "最多阻塞秒数; 默认按客户端是否支持 Tasks 选 0 或 25"},
				"queue": {"type": "boolean", "description": "true=排队等前一个任务(最多 20s)"},
				"in_process": {"type": "boolean", "description": "true=编辑器进程内跑; 默认子进程"},
				"keep_game": {"type": "boolean", "description": "game 时 true=跑完留着游戏"},
				"timeout_sec": {"type": "number", "minimum": 0, "description": "子进程硬超时秒数, 默认 1800, 0=不限。"},
				"actor": MCPToolContract.actor_arg(),
			}, "required": ["process", "script"]},
			"handler": _handle_run_tests,
		},
		{
			"name": "job_wait",
			"desc": "等长任务结束(不重跑), 每次等 28s; 直到 running=false。",
			"schema": {"type": "object", "properties": {
				"job_id": {"type": "string", "description": "job_id; 省略=最近启动的那个。"},
				"job_token": MCPToolContract.token_arg("启动这个 job"),
			}},
			"handler": _handle_job_wait,
		},
		{
			"name": "job_list",
			"desc": "列出本进程的 job(状态/进度/owner/mine), 确认哪个任务是自己的。",
			"schema": {"type": "object", "properties": {"actor": MCPToolContract.actor_arg()}},
			"handler": _handle_job_list,
		},
		{
			"name": "job_cancel",
			"desc": "取消长任务(下个检查点生效)。只能取消自己的, force 才能打断别人。",
			"schema": {"type": "object", "properties": {
				"job_id": {"type": "string", "description": "要取消的 job_id。"},
				"job_token": MCPToolContract.token_arg("启动这个 job"),
				"claim": {"type": "boolean", "description": "归属不可验时先到先得认领"},
				"actor": MCPToolContract.actor_arg(),
				"force": MCPToolContract.force_arg("打断别的调用方的任务"),
			}, "required": ["job_id"]},
			"handler": _handle_job_cancel,
		},
		{
			"name": "measure_perf",
			"desc": "性能采样(snapshot/fps/history/reset); history=历史基线。测帧率必须 game 进程。",
			"schema": {"type": "object", "properties": {
				"process": MCPToolContract.process_arg("采样进程; 测帧率必须 game"),
				"action": {"type": "string", "enum": ["snapshot", "fps", "history", "reset"], "description": "snapshot=即时; fps=采样; reset=清空"},
				"frames": {"type": "integer", "description": "fps 采样帧数, 默认 120, 上限 1200。"},
				"warmup": {"type": "integer", "description": "丢弃的预热帧, 默认 30。"},
				"key": {"type": "string", "description": "history 时 key 子串过滤"},
			}, "required": ["process", "action"]},
			"handler": _handle_measure_perf,
		},
	]


static func _handle_whoami(args: Dictionary) -> Dictionary:
	var srv: Variant = _server()
	if srv == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表")
	var me: String = str(srv.actor(args))
	var payload := {
		"actor": me,
		"explicit": not str(args.get("actor", "")).strip_edges().is_empty(),
		"process": "editor" if Engine.is_editor_hint() else "game",
		"sessions": srv.sessions_snapshot(),
		"registry": srv.registry_health(),
	}
	if me.is_empty() or me == "shared":
		payload["identity_warning"] = "客户端没在 _meta.clientInfo 自报身份, 也没传 actor: 归属校验退化为人人可取消。多 agent 共用时每次传 actor=(名字) 或保存 job_token。"
	return MCPResult.ok_json(payload)


static func _handle_search_tools(args: Dictionary) -> Dictionary:
	var srv: Variant = _server()
	if srv == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表")
	return srv.search_tools(
		str(args.get("query", "")),
		str(args.get("detail", "brief")),
		int(args.get("limit", 8)))


static func _handle_list_toolsets(_args: Dictionary) -> Dictionary:
	var srv: Variant = _server()
	if srv == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表")
	return MCPResult.ok_json(srv.toolsets_snapshot())


static func _handle_set_toolsets(args: Dictionary) -> Dictionary:
	var srv: Variant = _server()
	if srv == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表")
	return srv.set_toolsets(str(args.get("toolset", "")))


## 会话摘要: 只回"接着干"需要的极小事实集, 不复述工具表, 不重复读文件。
static func _handle_session_digest(args: Dictionary) -> Dictionary:
	var s: Variant = _server()
	if s == null:
		return MCPResult.err_internal("会话域未绑定运行时", "refresh_tools 重建注册表")
	var lines: Array = []
	lines.append("project: %s | main: %s | mode: %s" % [
		str(ProjectSettings.get_setting("application/config/name", "")),
		str(ProjectSettings.get_setting("application/run/main_scene", "")),
		"editor" if Engine.is_editor_hint() else "game",
	])
	if Engine.is_editor_hint():
		var env: Variant = s._mod("MCPEditorEnv")
		var root: Variant = env.edited_root() if env != null else null
		if root != null:
			lines.append("open_scene: %s | nodes: %d" % [str(root.name), _count_nodes(root)])
		else:
			lines.append("open_scene: (none)")
	var recent: Array = s.recent_changes(VariantTool.get_int(args, "changes", 5))
	for c in recent:
		lines.append("change: r%d %s %s" % [int(c.get("rev", 0)), str(c.get("tool", "")), str(c.get("target", ""))])
	lines.append("tools: %d 注册 | schema_bytes: %d | rev: %d" % [
		s._tool_handlers.size(), s.schema_bytes(), s.get_rev()])
	return MCPResult.ok_with_meta("\n".join(lines), {"changes": recent.size(), "rev": s.get_rev()})


static func _count_nodes(root: Node) -> int:
	var n := 0
	var stack: Array = [root]
	while not stack.is_empty():
		var cur: Node = stack.pop_back()
		n += 1
		for c in cur.get_children():
			stack.append(c)
	return n


static func _handle_changes_since(args: Dictionary) -> Dictionary:
	var srv: Variant = _server()
	if srv == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表")
	return MCPResult.ok_json(srv.changes_since(int(args.get("since", 0))))


static func _handle_run_tests(args: Dictionary) -> Dictionary:
	return await _dispatch("run_tests", args)


static func _handle_job_wait(args: Dictionary) -> Dictionary:
	return await _dispatch("job_wait", args)


static func _handle_job_list(args: Dictionary) -> Dictionary:
	return await _dispatch("job_list", args)


static func _handle_job_cancel(args: Dictionary) -> Dictionary:
	return await _dispatch("job_cancel", args)


static func _handle_measure_perf(args: Dictionary) -> Dictionary:
	return await _dispatch("measure_perf", args)


static func _handle_get_logs(args: Dictionary) -> Dictionary:
	return await _dispatch("get_logs", args)


static func _handle_clear_logs(args: Dictionary) -> Dictionary:
	return await _dispatch("clear_logs", args)
