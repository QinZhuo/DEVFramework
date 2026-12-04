@tool
extends RefCounted

## ======= 在独立 headless 子进程里跑测试 =======
## 为什么必须另开进程(而不是在编辑器进程里排队): TestRunner 跑之前会调 ResetTool.all() 复位静态态、
## 给自己挂一个 logger 去统计引擎报错、并且整段占住主循环 —— 这三件事都是"同一个进程"造成的,
## 排队只能决定谁先撞, 不能避免撞。子进程方案: 起一个全新的 Godot headless 实例, 按同一个
## project.godot 跑同一套用例, 结果经 --report=<json> 回传; 编辑器全程只等它退出(每帧一小步, 不卡)。
##
## 注意语义: 子进程读的是**磁盘上**的脚本与场景。编辑器里未保存的改动不会被测到 —— 这正是隔离的
## 本来含义(测试断言仓库态), 也意味着"边改边测"必须先保存。

const RUNNER_SCRIPT := "res://addons/DEVFramework/Test/run_headless.gd"
## 子进程退出检测间隔: 每次都要过一帧, 更密没有意义。
const POLL_SEC := 0.2
## 报告缺失时从日志里捞"为什么挂了"需要的行数(只给尾部)。
const LOG_TAIL_LINES := 60


## 项目根目录的**绝对**路径: 子进程的 cwd 与我们不同, --path 必须能给到 project.godot 所在目录。
static func project_dir() -> String:
	var dir := ProjectSettings.globalize_path("res://")
	while dir.ends_with("/") or dir.ends_with("\\"):
		dir = dir.substr(0, dir.length() - 1)
	return dir.replace("\\", "/")


## 每类产物保留多少份: 报告/日志/包装脚本每跑一次就多几份, 不设上限会堆成几百个没人看的临时文件。
const KEEP_PER_KIND := 12

## 报告/日志/包装脚本落在 user:// 下(不污染 res://, 也不进版本库)。
static func base_dir() -> String:
	return OS.get_user_data_dir().path_join("mcp_test_runs")


## 每个进程一个子目录。
## 为什么不能共用一个目录: 编辑器进程与游戏进程会同时各跑一次测试(各在自己的进程里, 互不排队),
## 而 prune() 是**按文件名前缀**删旧的 —— 共用目录时两个进程会互删对方的报告/日志,
## 表现为"job 跑完了, 报告却不见了"。子目录按 pid 分, 顺带能回收已死进程的残留。
static func work_dir() -> String:
	var base := base_dir()
	_cleanup_dead_process_dirs(base)
	var dir := base.path_join("%d_%s" % [OS.get_process_id(), "game" if not Engine.is_editor_hint() else "editor"])
	DirAccess.make_dir_recursive_absolute(dir)
	return dir


## 回收"进程已经不在"的旧子目录(只认本框架自己的 <pid>_editor / <pid>_game 命名),
## 顺带清掉旧版布局(直接堆在 base 下的产物)里超过一天的文件 —— 那批文件不再有人 prune。
const LEGACY_KINDS := ["report_", "log_", "code_", "inline_", "launch_"]
const LEGACY_MAX_AGE_SEC := 86400


static func _cleanup_dead_process_dirs(base: String) -> void:
	var now := int(Time.get_unix_time_from_system())
	for f in DirAccess.get_files_at(base):
		var fname := str(f)
		var is_legacy := false
		for k in LEGACY_KINDS:
			if fname.begins_with(k):
				is_legacy = true
				break
		if is_legacy and now - int(FileAccess.get_modified_time(base.path_join(fname))) > LEGACY_MAX_AGE_SEC:
			DirAccess.remove_absolute(base.path_join(fname))
	for d in DirAccess.get_directories_at(base):
		var name := str(d)
		if not name.ends_with("_editor") and not name.ends_with("_game"):
			continue
		var head := name.get_slice("_", 0)
		if not head.is_valid_int():
			continue
		var pid := int(head)
		if pid == OS.get_process_id() or OS.is_process_running(pid):
			continue
		var victim := base.path_join(name)
		for f in DirAccess.get_files_at(victim):
			DirAccess.remove_absolute(victim.path_join(str(f)))
		DirAccess.remove_absolute(victim)


## 只留最近 N 份(按修改时间), 免得调试目录无限增长。按文件名前缀分批, 不误删别的文件。
static func prune(dir: String, keep := KEEP_PER_KIND) -> void:
	var by_kind := {}
	for f in DirAccess.get_files_at(dir):
		var name := str(f)
		var kind := name.get_slice("_", 0)
		if kind.is_empty():
			continue
		var arr: Array = by_kind.get(kind, [])
		arr.append(name)
		by_kind[kind] = arr
	for kind in by_kind:
		var names: Array = by_kind[kind]
		# 文件名里带 unix 时间戳, 按名字倒序即新的在前(同一秒内的靠 _usec 前缀保证有序)。
		names.sort()
		names.reverse()
		for i in range(keep, names.size()):
			DirAccess.remove_absolute(dir.path_join(str(names[i])))


## 起一个子进程跑测试并等它结束。返回:
## {started, exit_code, timed_out, elapsed_ms, report(Dictionary), log_tail, command, report_path, log_path}
## started=false 时才带 error(根本没起来: 可执行文件/包装脚本/临时文件写不进去)。
## cancel_check: 取消探针(通常传 JobTool.is_cancelled)。取消时**杀掉子进程**: 否则 job_cancel 之后
## 还要陪它跑完整个测试套件, "取消"就只是改了个标记。
static func run(tree: SceneTree, selector: String, inline_source: String, game_mode: bool, timeout_sec: float, cancel_check := Callable()) -> Dictionary:
	var dir := work_dir()
	prune(dir)   # 开跑前清一清历史产物(不会碰到本次即将写入的文件)
	var stamp := "%d_%d" % [int(Time.get_unix_time_from_system()), Time.get_ticks_usec() % 1000000]
	var report_path := dir.path_join("report_%s.json" % stamp)
	var log_path := dir.path_join("log_%s.txt" % stamp)
	var code_path := dir.path_join("code_%s.txt" % stamp)
	var inline_path := ""
	if not inline_source.strip_edges().is_empty():
		inline_path = dir.path_join("inline_%s.gd" % stamp)
		var wf := FileAccess.open(inline_path, FileAccess.WRITE)
		if wf == null:
			return {"started": false, "error": "无法写入内联源码临时文件: %s" % inline_path}
		wf.store_string(inline_source)
		wf.close()
	var engine_args := _engine_args(selector, inline_path, report_path, game_mode)
	var launcher := _write_launcher(dir, stamp, engine_args, log_path, code_path)
	if launcher.is_empty():
		return {"started": false, "error": "无法生成子进程启动脚本(%s)" % dir}
	var pid := OS.create_process(_launcher_program(launcher), _launcher_args(launcher), false)
	if pid <= 0:
		return {"started": false, "error": "OS.create_process 未能启动子进程(可执行文件: %s)" % OS.get_executable_path()}
	var wait := await _wait(tree, pid, code_path, timeout_sec, cancel_check)
	var report := _read_json(report_path)
	return {
		"started": true,
		"exit_code": wait["exit_code"],
		"timed_out": wait["timed_out"],
		"cancelled": wait["cancelled"],
		"elapsed_ms": wait["elapsed_ms"],
		"report": report,
		"log_tail": _tail(log_path),
		"command": _describe(launcher),
		"report_path": report_path,
		"log_path": log_path,
		"game_mode": game_mode,
	}


## 通用 CLI 出口: 用同一套 headless 子进程机制跑任意引擎命令(导出/导入等), 只回日志尾部与退出码。
static func run_engine(tree: SceneTree, engine_args: PackedStringArray, timeout_sec: float, cancel_check := Callable()) -> Dictionary:
	var dir := work_dir()
	prune(dir)
	var stamp := "%d_%d" % [int(Time.get_unix_time_from_system()), Time.get_ticks_usec() % 1000000]
	var log_path := dir.path_join("cli_%s.log" % stamp)
	var code_path := dir.path_join("cli_%s.code" % stamp)
	var launcher := _write_launcher(dir, stamp, engine_args, log_path, code_path)
	if launcher.is_empty():
		return {"started": false, "error": "无法生成子进程启动脚本(%s)" % dir}
	var pid := OS.create_process(_launcher_program(launcher), _launcher_args(launcher), false)
	if pid <= 0:
		return {"started": false, "error": "OS.create_process 未能启动子进程(可执行文件: %s)" % OS.get_executable_path()}
	var wait := await _wait(tree, pid, code_path, timeout_sec, cancel_check)
	return {
		"started": true,
		"exit_code": wait["exit_code"],
		"timed_out": wait["timed_out"],
		"cancelled": wait["cancelled"],
		"elapsed_ms": wait["elapsed_ms"],
		"log_tail": _tail(log_path),
		"command": _describe(launcher),
		"log_path": log_path,
	}


## 等子进程结束(不阻塞主线程); 取消与超时都会真的杀掉它。
static func _wait(tree: SceneTree, pid: int, code_path: String, timeout_sec: float, cancel_check: Callable) -> Dictionary:
	var started_at := Time.get_ticks_msec()
	var timed_out := false
	var cancelled := false
	while OS.is_process_running(pid):
		if cancel_check.is_valid() and bool(cancel_check.call()):
			cancelled = true
			OS.kill(pid)
			break
		if timeout_sec > 0.0 and float(Time.get_ticks_msec() - started_at) > timeout_sec * 1000.0:
			timed_out = true
			OS.kill(pid)
			break
		await tree.create_timer(POLL_SEC, true, false, true).timeout
	var code := OS.get_process_exit_code(pid)
	if code < 0:
		code = _read_int_file(code_path)
	return {
		"exit_code": code,
		"timed_out": timed_out,
		"cancelled": cancelled,
		"elapsed_ms": Time.get_ticks_msec() - started_at,
	}


## 引擎参数。绝对路径 + `--` 之后才是 run_headless.gd 自己的参数。
static func _engine_args(selector: String, inline_path: String, report_path: String, game_mode: bool) -> PackedStringArray:
	var args := PackedStringArray(["--headless", "--path", project_dir(), "-s", RUNNER_SCRIPT])
	args.append("--")
	if not inline_path.is_empty():
		args.append("--inline-file=" + inline_path)
	else:
		args.append("--script")
		args.append(selector)
	if game_mode:
		args.append("--game")
	if not report_path.is_empty():
		args.append("--report=" + report_path)
	return args


## 为什么要有包装脚本: OS.create_process 不给我们捕获 stdout/stderr 的管道, 而"退出码 1 且没生成
## 报告"这种最常见的情形, 唯一线索就是子进程自己打印的报错。包装脚本只做两件事: 重定向输出, 记退出码。
static func _write_launcher(dir: String, stamp: String, engine_args: PackedStringArray, log_path: String, code_path: String) -> String:
	var exe := OS.get_executable_path().replace("\\", "/")
	var quoted := PackedStringArray()
	quoted.append(_q(exe))
	for a in engine_args:
		quoted.append(_q(str(a)))
	var run_line := " ".join(quoted)
	if OS.get_name() == "Windows":
		var path := dir.path_join("run_%s.bat" % stamp)
		var f := FileAccess.open(path, FileAccess.WRITE)
		if f == null:
			return ""
		f.store_line("@echo off")
		f.store_line("chcp 65001 >nul 2>&1")
		f.store_line("%s > %s 2>&1" % [run_line, _q(log_path)])
		f.store_line("echo %%ERRORLEVEL%%> %s" % _q(code_path))
		f.close()
		return path
	var sh := dir.path_join("run_%s.sh" % stamp)
	var sf := FileAccess.open(sh, FileAccess.WRITE)
	if sf == null:
		return ""
	sf.store_line("#!/bin/sh")
	sf.store_line("%s > %s 2>&1" % [run_line, _q(log_path)])
	sf.store_line("echo $? > %s" % _q(code_path))
	sf.close()
	return sh


static func _launcher_program(launcher: String) -> String:
	if launcher.ends_with(".bat"):
		return "cmd.exe"
	return "/bin/sh"


static func _launcher_args(launcher: String) -> PackedStringArray:
	if launcher.ends_with(".bat"):
		return PackedStringArray(["/c", launcher])
	return PackedStringArray([launcher])


static func _q(path: String) -> String:
	return "\"%s\"" % path


static func _describe(launcher: String) -> String:
	return "%s %s" % [_launcher_program(launcher), launcher]


static func _read_json(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var txt := FileAccess.get_file_as_string(path)
	var parsed: Variant = JSON.parse_string(txt)
	return parsed if parsed is Dictionary else {}


static func _read_int_file(path: String) -> int:
	if not FileAccess.file_exists(path):
		return -1
	return int(FileAccess.get_file_as_string(path).strip_edges())


static func _tail(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var txt := FileAccess.get_file_as_string(path)
	var all := txt.split("\n", false)
	if all.size() <= LOG_TAIL_LINES:
		return txt
	return "\n".join(all.slice(all.size() - LOG_TAIL_LINES))
