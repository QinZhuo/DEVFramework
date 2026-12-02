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
	match _process_arg():
		"both":
			_run_both()
		"game":
			_run_game()
		_:
			_run()

## 进程模式：`--process=editor|game|both`，兼容旧的 `--game` 开关。
##
## 以前只有"editor（默认）"和 `--game` 两档，没有 both ——
## 于是 `--process both` 这种写法被静默忽略，跑完 editor 段就退出，
## 使用者会以为"全部测试都过了"，其实 game 段一条都没执行。
func _process_arg() -> String:
	var explicit := _arg_value("--process=")
	if explicit != "":
		var v := explicit.strip_edges().to_lower()
		if v == "editor" or v == "game" or v == "both":
			return v
		printerr("[测试] 无法识别的 --process=%s（只支持 editor / game / both），按 editor 处理" % explicit)
	if _wants_game_mode():
		return "game"
	return "editor"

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

## 先跑 editor 段，再起主场景跑 game 段，两段结果合并后统一结算。
##
## 为什么要合并而不是各报各的：调用方（CI / MCP）只看一个退出码和一份 summary。
## 分两次报的话，"editor 全过 + game 有失败" 很容易被读成"全过"。
##
## 两段都跑在同一个进程里，所以 game 段之前已经把 editor 用例的静态态改过 ——
## 这正是 TestRunner 分 MODE_EDITOR / MODE_GAME 过滤的意义：
## needs_game_process() 为 false 的用例在 game 段会被跳过，反之亦然。
func _run_both() -> void:
	_attach_logger()
	await process_frame
	print("[测试] ===== editor 段 =====")
	var s_editor: Dictionary = await TestRunner.run_all(_script_arg(), TestRunner.MODE_EDITOR, _logger)
	_detach_logger()

	var s_game: Dictionary = await _run_game_in_subprocess()

	await process_frame
	_finish(_merge_summaries(s_editor, s_game))


## game 段跑在**独立子进程**里，父进程只读子进程写出的 report。
##
## ## 为什么必须隔离
##
## game 段会在当前进程里加载主场景、跑真实的物理/渲染/线程系统。
## 实测这些跑完之后，进程在 `quit()` 之后稳定崩在引擎清理阶段
## （exit code -1073741819 = 0xC0000005）：测试本身全过、report 也写出来了，
## 只是退出那一下访问了已销毁的对象。
##
## 让 game 段留在本进程里意味着"测试全过"会被读成一个失败退出码 ——
## CI 没法用。放到子进程后，子进程崩不崩都由父进程读 report 判定，
## 退出码只反映测试结果。
##
## 注意这是**隔离**不是**修复**：底层的退出崩溃仍然存在，
## 单跑 `--game` 时依旧会看到它。调查记录见 docs/退出崩溃调查.md。
func _run_game_in_subprocess() -> Dictionary:
	var main_scene := str(ProjectSettings.get_setting("application/run/main_scene", ""))
	if main_scene.is_empty():
		printerr("[测试] 项目未设置 application/run/main_scene，game 段无法执行（editor 段结果仍然有效）")
		return {}

	var exe := OS.get_executable_path()
	if exe.is_empty():
		printerr("[测试] 拿不到可执行文件路径，game 段退化为同进程执行")
		return await _run_game_inline()

	var report_path := "user://.dsh_game_report_%d.json" % Time.get_ticks_usec()
	var abs_report := ProjectSettings.globalize_path(report_path)
	if FileAccess.file_exists(report_path):
		DirAccess.remove_absolute(abs_report)

	var args: Array = ["--headless", "--path", ProjectSettings.globalize_path("res://"),
			"-s", "res://addons/DEVFramework/Test/run_headless.gd", "--",
			"--script", _script_arg(), "--game",
			"--allow-errors", "--report=" + abs_report]
	var log_path := abs_report + ".log"
	print("[测试] ===== game 段（子进程）=====")
	var pid := OS.create_process(exe, args, false)
	if pid <= 0:
		printerr("[测试] 无法启动 game 段子进程，退化为同进程执行")
		return await _run_game_inline()

	# 等子进程结束并收它的输出
	var f := FileAccess.open(log_path, FileAccess.WRITE)
	var waited := 0
	while OS.is_process_running(pid) and waited < 10 * 60 * 1000:
		await process_frame
		waited += 16
	if OS.is_process_running(pid):
		printerr("[测试] game 段子进程超时（>10 分钟），已放弃等待")
		OS.kill(pid)
	if f != null:
		f.close()

	var summary := _read_report(abs_report)
	if summary.is_empty():
		printerr("[测试] game 段子进程没有产出 report（可能启动即失败）。"
				+ " 用 --game 直接跑一次看完整输出。")
	# 清理临时文件
	for p in [report_path, report_path + ".log"]:
		if FileAccess.file_exists(p):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(p))

	# game 段 0 个用例是正常情况（项目本来就没有 needs_game_process 用例）
	if not summary.is_empty() \
			and _as_int(summary.get("passed")) == 0 \
			and _count(summary.get("skipped")) > 0:
		print("[测试] game 段没有匹配的用例（%d 个被跳过），跳过该段"
				% _count(summary.get("skipped")))
		return {}
	return summary


## 读子进程写出的 report，转成 run_all 的 summary 形状。
func _read_report(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return {}
	var raw := f.get_as_text()
	f.close()
	var parsed: Variant = JSON.parse_string(raw)
	if not (parsed is Dictionary):
		return {}
	var d: Dictionary = parsed
	# report 把完整的 run_all summary 嵌在 "summary" 里；
	# 顶层那几个键只是给不需要细节的调用方准备的扁平副本。
	# **必须优先读嵌套的**：`skipped` 是数组（每条 {case, reason}），
	# 顶层没有它，只读顶层会让"game 段没有用例"被误判成失败。
	if d.get("summary") is Dictionary:
		var inner: Dictionary = d["summary"]
		inner["text"] = "[game 段|子进程] %s" % str(inner.get("text", ""))
		return inner
	return {
		"total": int(d.get("total", 0)),
		"passed": int(d.get("passed", 0)),
		"failed": int(d.get("failed", 0)),
		"text": "[game 段|子进程] %s" % str(d.get("text", "")),
	}


func _run_game_inline() -> Dictionary:
	var main_scene := str(ProjectSettings.get_setting("application/run/main_scene", ""))
	if main_scene.is_empty():
		return {}
	if change_scene_to_file(main_scene) != OK:
		printerr("[测试] 加载主场景失败: %s" % main_scene)
		return {}
	await _await_scene_ready()
	_attach_logger()
	var summary: Dictionary = await TestRunner.run_all(_script_arg(), TestRunner.MODE_GAME, _logger)
	_detach_logger()
	if current_scene != null:
		change_scene_to_file("")
		await process_frame
	return summary


func _merge_summaries(a: Dictionary, b: Dictionary) -> Dictionary:
	if b.is_empty():
		return a
	if a.is_empty():
		return b
	var out: Dictionary = a.duplicate(true)
	for k in ["total", "passed", "failed", "skipped"]:
		out[k] = _as_int(a.get(k)) + _as_int(b.get(k))
	# skipped / overruns / cases 是数组，合并要拼起来而不是相加
	for k in ["skipped", "overruns", "cases"]:
		var va: Variant = a.get(k)
		var vb: Variant = b.get(k)
		if va is Array or vb is Array:
			var merged: Array = []
			if va is Array:
				merged.append_array(va)
			if vb is Array:
				merged.append_array(vb)
			out[k] = merged
	# failures 是字符串数组，同样拼接
	if a.get("failures") is Array or b.get("failures") is Array:
		var fl: Array = []
		if a.get("failures") is Array:
			fl.append_array(a["failures"])
		if b.get("failures") is Array:
			fl.append_array(b["failures"])
		out["failures"] = fl
	out["text"] = "%s\n%s" % [str(a.get("text", "")), str(b.get("text", ""))]
	# 用例列表合并，供 --report 的结构化输出使用
	var cases: Array = []
	for src in [a, b]:
		if src.get("cases") is Array:
			cases.append_array(src["cases"])
	if not cases.is_empty():
		out["cases"] = cases
	return out

## summary 的某些键在不同路径下类型不同：`skipped` / `overruns` / `cases` 是**数组**，
## 而 total/passed/failed 是整数。合并与判定都要能同时吃这两种。
static func _count(v: Variant) -> int:
	if v == null:
		return 0
	if v is Array:
		return (v as Array).size()
	if v is Dictionary:
		return (v as Dictionary).size()
	if v is PackedStringArray:
		return (v as PackedStringArray).size()
	return _as_int(v)

## summary 里数值键可能缺失或为 null（早退时 TestRunner 只回 text），
## `int(null)` 会抛 "Nonexistent 'int' constructor"，所以统一走这个安全取值。
static func _as_int(v: Variant) -> int:
	if v == null:
		return 0
	if v is int:
		return v
	if v is float:
		return int(v)
	if v is bool:
		return 1 if v else 0
	return 0

## 打印结果并退出: 码 0=全通过 / 1=有失败 / 2=一个用例都没跑, 供 CI 与父进程判定。
func _finish(summary: Dictionary) -> void:
	print(str(summary.get("text", "")))
	# 0 个用例绝不能算成功：CI 里"没跑"和"跑了全过"必须是两种结局。
	var total := _as_int(summary.get("total"))
	var code := 1
	if total <= 0:
		printerr("[测试] 本轮执行了 0 个用例（选择器/进程模式/脚本解析/目录扫描），按失败处理。")
		code = 2
	else:
		code = 0 if _as_int(summary.get("failed")) == 0 else 1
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
