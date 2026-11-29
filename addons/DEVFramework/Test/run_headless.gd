extends SceneTree

## 测试 headless 入口:

## 等待主场景就绪的最长帧数(约 4s@60fps): 游戏用例依赖场景树/单例/首帧逻辑都已就位
const GAME_READY_MAX_FRAMES := 240

var _logger = null

func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		var arg := str(a)
		if arg.begins_with("--freshness="):
			TestRunner.set_freshness_mode(arg.trim_prefix("--freshness="))
	# 报告路径交给 TestRunner: 它据此决定"自己写一份"还是"由本入口写"。
		# 子进程这条路由本入口写(带退出码/引擎版本), 所以这里必须告诉它别再写第二份。
	TestRunner.set_report_path(_arg_value("--report="))
	if _wants_game_mode():
		_run_game()
	else:
		_run()

## headless 也要像 GUT 一样把引擎/脚本报错算进失败（原来只有 MCP 注入 logger 才统计）。
func _attach_logger() -> void:
	for a in OS.get_cmdline_user_args():
		if str(a) == "--allow-errors":
			return
	var script = load("res://addons/DEVFramework/Core/Tool/LogCaptureTool.gd")
	if script == null:
		return
	_logger = script.new()
	OS.add_logger(_logger)

func _detach_logger() -> void:
	if _logger != null:
		OS.remove_logger(_logger)
		_logger = null

func _wants_game_mode() -> bool:
	for a in OS.get_cmdline_user_args():
		if str(a) == "--game":
			return true
	return false

func _run() -> void:
	_attach_logger()
	# 子集运行时（--script test_x）root 窗口还没进入场景树：全量跑时前面的用例往往先放过一帧，
	# 所以只有子集才会露出来。用例里大量「add_child 之后立刻读 global_position」的写法一旦遇到
	# 未入树的节点，读到的永远是原点（node_3d.cpp:649 会刷 !is_inside_tree()），断言就莫名其妙地失败。
	# 统一在这里等一帧，让 root 入树，用例不再依赖执行顺序。
	await process_frame
	var summary: Dictionary = await TestRunner.run_all(_script_arg(), TestRunner.MODE_EDITOR, _logger)
	_detach_logger()
	# 早退（选择器无匹配/解析失败）是同步返回的：若在 _initialize 阶段直接 quit()，
	await process_frame
	_finish(summary)

## 打印结果并退出: 码 0=全通过 / 1=有失败 / 2=一个用例都没跑, 供 CI 与父进程判定。
func _finish(summary: Dictionary) -> void:
	print(str(summary.get("text", "")))
	# 0 个用例绝不能算成功：CI 里"没跑"和"跑了全过"必须是两种结局。
	var total := int(summary.get("total", 0))
	var code := 1
	if total <= 0:
		printerr("[测试] 本轮执行了 0 个用例（选择器/进程模式/脚本解析/目录扫描），按失败处理。")
		code = 2
	else:
		code = 0 if int(summary.get("failed", 1)) == 0 else 1
	_write_report(summary, code)
	quit(code)

## `--report=<绝对路径>`: 把结构化结果落成 JSON。
## 父进程(编辑器的 run_tests)据此直接拿数字, 不必解析 stdout(还要对付引擎杂讯和本地化文案)。
func _write_report(summary: Dictionary, code: int) -> void:
	var path := _arg_value("--report=")
	if path.is_empty():
		return
	var payload := {
		"exit_code": code,
		"total": int(summary.get("total", 0)),
		"passed": int(summary.get("passed", 0)),
		"failed": int(summary.get("failed", 0)),
		"process": "game" if _wants_game_mode() else "editor",
		"text": str(summary.get("text", "")),
		"summary": summary,
		"headless": true,
		"engine": str(Engine.get_version_info().get("string", "")),
		"finished_at": int(Time.get_unix_time_from_system()),
	}
	var json := JSON.stringify(payload, "  ")
	if json.is_empty():
		# summary 里可能混进非 JSON 安全值(Variant 引用等): 退化为只报数字与文案, 别让报告整个丢掉。
		json = JSON.stringify({
			"exit_code": code, "total": payload["total"], "passed": payload["passed"],
			"failed": payload["failed"], "process": payload["process"], "text": payload["text"],
			"headless": true,
		}, "  ")
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		printerr("[测试] 无法写报告文件: %s" % path)
		return
	f.store_string(json)
	f.close()

## 取 `--key=value` 形式的用户参数值; 没有则空串。
func _arg_value(prefix: String) -> String:
	for a in OS.get_cmdline_user_args():
		var s := str(a)
		if s.begins_with(prefix):
			return s.trim_prefix(prefix)
	return ""

## `-- --script <名字>`: 只跑指定用例; 缺省 = 全量(空串)。
## `-- --inline-file=<绝对路径>`: 内联源码从文件读 —— 8K 源码塞进命令行会被长度/引号搞坏。
func _script_arg() -> String:
	var inline_path := _arg_value("--inline-file=")
	if not inline_path.is_empty():
		if FileAccess.file_exists(inline_path):
			return FileAccess.get_file_as_string(inline_path)
		printerr("[测试] 内联源码文件不存在: %s" % inline_path)
		return ""
	var args := OS.get_cmdline_user_args()
	var i := args.find("--script")
	return str(args[i + 1]) if i >= 0 and i + 1 < args.size() else ""

## 游戏进程模式: 先起主场景, 等它就绪, 再跑游戏用例。
func _run_game() -> void:
	var main_scene := str(ProjectSettings.get_setting("application/run/main_scene", ""))
	if main_scene.is_empty():
		printerr("[测试] 项目未配置 application/run/main_scene, 无法以游戏进程模式运行")
		quit(1)
		return
	print("[测试] 游戏进程模式: 先加载主场景 %s" % main_scene)
	var err := change_scene_to_file(main_scene)
	if err != OK:
		printerr("[测试] 主场景加载失败: %s (err=%d)" % [main_scene, err])
		quit(1)
		return
	await _await_scene_ready()
	_attach_logger()
	var summary: Dictionary = await TestRunner.run_all(_script_arg(), TestRunner.MODE_GAME, _logger)
	_detach_logger()
	_finish(summary)

func _await_scene_ready() -> void:
	for _i in GAME_READY_MAX_FRAMES:
		await process_frame
		if current_scene != null and current_scene.is_node_ready():
			## 再多等两帧: 让 _ready/_enter_* 里的首个 await 段有机会跑完
			await process_frame
			await process_frame
			return
	printerr("[测试] 等待主场景就绪超时(%d 帧), 继续执行用例(环境可能不完整)" % GAME_READY_MAX_FRAMES)
