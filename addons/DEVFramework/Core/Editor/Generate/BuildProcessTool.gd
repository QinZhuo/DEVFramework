@tool
class_name BuildProcessTool
extends RefCounted

## 编辑器内跑外部构建命令的公共壳 —— GDExtension 构建与加密导出模板构建共用一套。
##
## 流程: 拼 cmd(Windows 写 .cmd / 其余 sh -c) → OS.create_process → 轮询退出码 + 尾读日志
##       → 硬超时/卡死时杀整棵进程树 → 收尾补读。
##
## 为什么不用 OS.execute_with_pipe: 子进程链(cmd→cmake→make→cc1plus, 或 cmd→scons→g++)
## 会继承管道句柄, 只要有一个孙进程不退出, 读端就永远等不到 EOF, 编辑器跟着一起假死。
## create_process 不建立任何管道, 输出靠重定向进文件、本进程自己尾读。
##
## 两条构建链只在"命令行怎么拼"和"输出怎么解读"上不同, 那两件事由调用方通过 opts 传进来。

const TASKKILL := "C:/Windows/System32/taskkill.exe"

## 拼一条"以 work_dir 为 cwd、输出重定向进 log_path"的启动命令。
## opts: utf8_console(bool) / preamble(PackedStringArray) / bat_name(文件名)
## 返回 {ok, shell, args, bat?, reason?}
static func prepare(work_dir: String, cmd_line: String, log_path: String, bat_name: String, opts := {}) -> Dictionary:
	# 批处理里出现的路径必须是绝对路径: cmd.exe / sh 不认识 res:// user://
	log_path = to_abs(log_path)
	work_dir = to_abs(work_dir) if work_dir != "" else ""
	DirAccess.make_dir_recursive_absolute(log_path.get_base_dir())
	if FileAccess.file_exists(log_path):
		DirAccess.remove_absolute(log_path)
	if OS.get_name() != "Windows":
		var sh_cmd := "%s >> \"%s\" 2>&1" % [cmd_line, log_path]
		if work_dir != "":
			sh_cmd = "cd \"%s\" && %s" % [work_dir, sh_cmd]
		return {"ok": true, "shell": "sh", "args": PackedStringArray(["-c", sh_cmd]), "log": log_path}
	var bat := log_path.get_base_dir().path_join(bat_name)
	var bf := FileAccess.open(bat, FileAccess.WRITE)
	if bf == null:
		return {"ok": false, "reason": "无法写入批处理: %s" % bat}
	bf.store_line("@echo off")
	if bool(opts.get("utf8_console", false)):
		bf.store_line("chcp 65001 > nul")
	if work_dir != "":
		# 必须显式切目录: SCons 以当前目录定位 SConstruct, 编辑器进程的 cwd 不是源码树
		bf.store_line("cd /d \"%s\"" % work_dir.replace("/", "\\"))
	for line in opts.get("preamble", PackedStringArray()):
		bf.store_line(String(line))
	# 输出必须显式重定向: create_process 不建管道, 不重定向就什么都读不到
	bf.store_line("%s >> \"%s\" 2>&1" % [cmd_line, log_path])
	# 重定向之后 echo 会污染日志, 但 errorlevel 必须原样交给调用方
	bf.store_line("exit /b %errorlevel%")
	bf.close()
	return {"ok": true, "shell": "cmd.exe", "args": PackedStringArray(["/c", bat.replace("/", "\\")]), "bat": bat, "log": log_path}

## res:// 与 user:// 转绝对路径; 已经是绝对路径的原样返回
static func to_abs(path: String) -> String:
	return ProjectSettings.globalize_path(path)

## 结束判定: 退出码先到就用它; 只靠 is_process_running 会因 pid 残留
## (cmd.exe 已退出但句柄未回收)永远等下去, 所以两个信号都要看。返回 -1 表示还在跑。
static func stop_exit_code(pid: int) -> int:
	var code := OS.get_process_exit_code(pid)
	if code != -1:
		return code
	if not OS.is_process_running(pid):
		return OS.get_process_exit_code(pid)
	return -1

## 存活编译器子进程数; 查询失败返回 -1
static func active_compilers(patterns: PackedStringArray) -> int:
	var out: Array = []
	if OS.get_name() == "Windows":
		if OS.execute("C:/Windows/System32/tasklist.exe", PackedStringArray(), out, true) != 0:
			return -1
		return _count_matching(out, patterns)
	if OS.execute("ps", PackedStringArray(["-e", "-o", "comm="]), out, true) == 0:
		return _count_matching(out, patterns)
	return -1

static func _count_matching(lines: Array, patterns: PackedStringArray) -> int:
	var n := 0
	for line in lines:
		var l := String(line)
		for pat in patterns:
			if l.contains(pat):
				n += 1
				break
	return n

## 终止进程树: 构建是三层(cmake/scons → make/g++ → cc1plus), 只杀父进程会留下孤儿编译器
static func kill_tree(pid: int) -> void:
	if OS.get_name() == "Windows":
		OS.execute(TASKKILL, PackedStringArray(["/PID", str(pid), "/T", "/F"]), [], true)
	else:
		OS.execute("kill", PackedStringArray(["-KILL", str(pid)]), [], true)

## 轮询一个已在跑的 pid 直到它结束(或主动终止)。opts:
##   poll_sec          轮询节拍(秒), 默认 0.2
##   hard_timeout_sec  兜底硬超时(秒), 0=关
##   stall_timeout_sec 零输出判死(秒), 0=关; 需同时给 compiler_patterns
##   compiler_patterns 判死时用来数"还有没有编译器在跑"
##   emitter           Callable(PackedStringArray) 收到新日志行
##   on_tick           Callable(tick, had_output, silent_sec, elapsed_sec) -> bool(true=已主动终止)
##   start_offset      日志起始字节偏移, 默认 0
##   tail_rounds       收尾补读轮数, 默认 4
## 返回 {ok, exit_code, duration_sec, timeout, killed, reason?}
static func run(pid: int, log_path: String, opts := {}) -> Dictionary:
	var poll := float(opts.get("poll_sec", 0.2))
	var hard_sec := int(opts.get("hard_timeout_sec", 0))
	var stall_sec := int(opts.get("stall_timeout_sec", 0))
	var patterns: PackedStringArray = opts.get("compiler_patterns", PackedStringArray())
	var emitter: Callable = opts.get("emitter", Callable())
	var on_tick: Callable = opts.get("on_tick", Callable())
	var started := Time.get_ticks_msec()
	var last_output_ms := started
	var offset := int(opts.get("start_offset", 0))
	var tick := 0
	var killed := false
	var timeout := false
	var reason := ""
	var exit_code := -1
	var tree := Engine.get_main_loop() as SceneTree
	while true:
		var ended := stop_exit_code(pid)
		if ended != -1:
			exit_code = ended
			break
		var chunk := FileTool.read_new_lines(log_path, offset)
		var lines: PackedStringArray = chunk.get("lines", PackedStringArray())
		offset = int(chunk.get("offset", offset))
		var had := not lines.is_empty()
		if had:
			last_output_ms = Time.get_ticks_msec()
			if emitter.is_valid():
				emitter.call(lines)
		tick += 1
		var now := Time.get_ticks_msec()
		var elapsed_ms := now - started
		var silent_ms := now - last_output_ms
		if on_tick.is_valid() and bool(on_tick.call(tick, had, silent_ms / 1000, elapsed_ms / 1000)):
			killed = true
			reason = "构建已被工具终止(疑似卡死)"
			break
		if hard_sec > 0 and elapsed_ms > hard_sec * 1000:
			kill_tree(pid)
			killed = true
			timeout = true
			reason = "构建超过 %d 秒被终止" % hard_sec
			break
		if stall_sec > 0 and silent_ms > stall_sec * 1000 and not patterns.is_empty() and active_compilers(patterns) == 0:
			kill_tree(pid)
			killed = true
			timeout = true
			reason = "连续 %d 秒无输出且无编译器进程, 判定卡死并终止" % stall_sec
			break
		# 让编辑器保持响应: 等一拍再查(引擎计时器, 不用 OS 阻塞睡眠)
		if tree != null:
			await tree.create_timer(poll).timeout
	# 收尾: 进程退出码先到、文件刷盘后到, 单次读会漏最后几行
	for _i in int(opts.get("tail_rounds", 4)):
		var tail := FileTool.read_new_lines(log_path, offset)
		var tail_lines: PackedStringArray = tail.get("lines", PackedStringArray())
		offset = int(tail.get("offset", offset))
		if tail_lines.is_empty():
			if tree != null:
				await tree.create_timer(0.1).timeout
			continue
		if emitter.is_valid():
			emitter.call(tail_lines)
	var duration := (Time.get_ticks_msec() - started) / 1000.0
	if killed:
		return {"ok": false, "exit_code": -1, "timeout": timeout, "killed": true, "reason": reason, "duration_sec": duration}
	if exit_code == -1:
		exit_code = OS.get_process_exit_code(pid)
	return {"ok": exit_code == 0, "exit_code": exit_code, "duration_sec": duration, "killed": false}