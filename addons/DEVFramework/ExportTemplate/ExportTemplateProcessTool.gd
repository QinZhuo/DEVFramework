@tool
class_name ExportTemplateProcessTool
extends RefCounted

## 导出模板构建的子进程切片: 写 .cmd → create_process → 轮询退出码 → 尾读日志。
## 与 GDExtensionProcessTool 同源(编辑器内跑外部构建), 独立一份是因为两者解析的输出协议不同:
## 这里读的是 SCons 的 "Compiling ... / Linking ... / [ NN%]" 行。

## 轮询节拍(秒): 日志尾读与退出码检查共用
const POLL_INTERVAL_SEC := 0.5
## 心跳上报间隔(秒): 编译静默期也要让面板看见"还活着"
const HEARTBEAT_INTERVAL_SEC := 15
## 硬超时(秒): 4.7 Release + LTO 单平台约 15-30 分钟, 留足余量
const HARD_TIMEOUT_SEC := 7200
## 零推进判死(秒): 无新输出且无编译器进程
const STALL_TIMEOUT_SEC := 900

## 硬超时不再做成设置项: 2 小时对任何机器都够, 摆出来只会让人以为要调

var _host   # ExportTemplateBuildTool 实例(提供 _log / _beat)

func _init(host = null) -> void:
	_host = host

## 跑一次 SCons: 返回 {ok, exit_code, duration_sec, timeout, reason}
## work_dir 必须是引擎源码根(SConstruct 所在目录), cmd_line 由调用方拼好。
func run_scons(work_dir: String, cmd_line: String, log_path: String, env: Dictionary) -> Dictionary:
	DirAccess.make_dir_recursive_absolute(log_path.get_base_dir())
	if FileAccess.file_exists(log_path):
		DirAccess.remove_absolute(log_path)
	var shell := "sh"
	var run_args := PackedStringArray()
	if OS.get_name() == "Windows":
		# 写临时 .cmd 再执行: 源码路径常含空格, cmd /c 内联引号转义极易出错
		var bat := log_path.get_base_dir().path_join("run_scons.cmd")
		var bf := FileAccess.open(bat, FileAccess.WRITE)
		if bf == null:
			return {"ok": false, "exit_code": -1, "reason": "无法写入批处理: %s" % bat}
		bf.store_line("@echo off")
		bf.store_line("chcp 65001 > nul")
		# 必须显式切工作目录: SCons 以当前目录定位 SConstruct, 编辑器进程的 cwd 不是源码树
		bf.store_line('cd /d "%s"' % work_dir.replace("/", "\\"))
		# 输出重定向到日志: create_process 不建管道, 不重定向就什么都读不到
		bf.store_line('%s >> "%s" 2>&1' % [cmd_line, log_path])
		# 重定向之后 echo on 会污染日志, 但 errorlevel 必须保留给调用方
		bf.store_line("exit /b %errorlevel%")
		bf.close()
		shell = "cmd.exe"
		run_args = PackedStringArray(["/c", bat.replace("/", "\\")])
	else:
		run_args = PackedStringArray(["-c", 'cd "%s" && %s >> "%s" 2>&1' % [work_dir, cmd_line, log_path]])

	# 环境变量按请求注入(密钥走这里, 绝不写进命令行/日志)
	for k in env:
		OS.set_environment(String(k), String(env[k]))

	# 用 create_process: 完全不建管道。子进程链继承管道句柄会等 EOF 而死锁。
	var pid := OS.create_process(shell, run_args)
	if pid <= 0:
		return {"ok": false, "exit_code": -1, "reason": "无法启动构建进程(pid<=0)"}

	var started := Time.get_ticks_msec()
	var hard_ms := HARD_TIMEOUT_SEC * 1000
	var offset := 0
	# 无输出时长按**真实时钟**算, 不是"轮询次数 x 0.5 秒":
	# 计时器可能提前返回(编辑器忙、场景树尚未开始跑帧、平台计时器粒度粗), 按次数累加会把
	# 一次正常编译在几秒内判成"卡死 900 秒"(实测过)。
	var last_output_ms := started
	var exit_code := -1
	var last_beat := 0
	var tree := Engine.get_main_loop() as SceneTree

	while true:
		exit_code = OS.get_process_exit_code(pid)
		if exit_code != -1:
			break
		if not OS.is_process_running(pid):
			exit_code = OS.get_process_exit_code(pid)
			break

		var chunk := FileTool.read_new_lines(log_path, offset)
		var lines: PackedStringArray = chunk.get("lines", PackedStringArray())
		offset = int(chunk.get("offset", offset))
		if not lines.is_empty():
			last_output_ms = Time.get_ticks_msec()
			_emit(lines)
		var silent_ms := Time.get_ticks_msec() - last_output_ms

		var elapsed_ms := Time.get_ticks_msec() - started
		if elapsed_ms - last_beat >= HEARTBEAT_INTERVAL_SEC * 1000:
			last_beat = elapsed_ms
			_beat(elapsed_ms, Time.get_ticks_msec() - last_output_ms)
		if hard_ms > 0 and elapsed_ms > hard_ms:
			_kill_tree(pid)
			return {
				"ok": false, "exit_code": -1, "timeout": true,
				"reason": "构建超过 %d 秒被终止" % (hard_ms / 1000),
				"duration_sec": elapsed_ms / 1000.0,
			}
		var silent := Time.get_ticks_msec() - last_output_ms
		if STALL_TIMEOUT_SEC > 0 and silent > STALL_TIMEOUT_SEC * 1000 and _active_compilers() == 0:
			_kill_tree(pid)
			return {
				"ok": false, "exit_code": -1, "timeout": true,
				"reason": "连续 %d 秒无输出且无编译器进程, 判定卡死并终止" % STALL_TIMEOUT_SEC,
				"duration_sec": elapsed_ms / 1000.0,
			}
		# 让编辑器保持响应: 等一拍再查(引擎计时器, 不用 OS 阻塞睡眠)
		if tree != null:
			await tree.create_timer(POLL_INTERVAL_SEC).timeout

	# 收尾: 进程退出码先到、文件刷盘后到, 单次读会漏最后几行 → 连续读到没有新行为止
	for i in 4:
		var tail := FileTool.read_new_lines(log_path, offset)
		var tail_lines: PackedStringArray = tail.get("lines", PackedStringArray())
		offset = int(tail.get("offset", offset))
		if tail_lines.is_empty():
			if tree != null:
				await tree.create_timer(0.1).timeout
			continue
		_emit(tail_lines)
	var duration := (Time.get_ticks_msec() - started) / 1000.0
	return {"ok": exit_code == 0, "exit_code": exit_code, "duration_sec": duration}

## SCons 输出协议: 只把有信息量的行交给面板, 其余丢弃。
func _emit(lines: PackedStringArray) -> void:
	if _host == null:
		return
	for raw in lines:
		var s := String(raw).strip_edges()
		if s.is_empty():
			continue
		if s.begins_with("[") and s.contains("%]"):
			continue
		if s.begins_with("Compiling ") or s.begins_with("Checking ") or s.begins_with("Install "):
			continue
		if s.begins_with("scons:") and not _has_error_word(s):
			continue
		_host._log(s)

func _has_error_word(s: String) -> bool:
	var low := s.to_lower()
	return low.contains("error") or low.contains("fail") or low.contains("abort")

func _beat(elapsed_ms: int, silent_ms: int) -> void:
	if _host == null:
		return
	var tail := ""
	if silent_ms > 20000:
		tail = "(输出静默 %d 秒, 仍在编译)" % (silent_ms / 1000)
	_host._beat("编译中… 已耗时 %d 分 %d 秒%s" % [elapsed_ms / 60000, (elapsed_ms / 1000) % 60, tail])

## 存活编译器进程数(cc1plus / g++ / clang); 查询失败返回 -1
func _active_compilers() -> int:
	var out: Array = []
	if OS.get_name() == "Windows":
		if OS.execute("C:/Windows/System32/tasklist.exe", PackedStringArray(), out, true) != 0:
			return -1
		var n := 0
		for line in out:
			var l := String(line)
			if l.contains("cc1plus") or l.contains("g++.exe") or l.contains("clang"):
				n += 1
		return n
	if OS.execute("ps", PackedStringArray(["-e", "-o", "comm="]), out, true) == 0:
		var n := 0
		for line in out:
			var l := String(line)
			if l.contains("cc1plus") or l.contains("g++") or l.contains("clang"):
				n += 1
		return n
	return -1

## 终止进程树: scons → g++ → cc1plus 是三层, 只杀父进程会留下孤儿编译器
func _kill_tree(pid: int) -> void:
	if OS.get_name() == "Windows":
		OS.execute("C:/Windows/System32/taskkill.exe",
				PackedStringArray(["/PID", str(pid), "/T", "/F"]), [], true)
	else:
		OS.execute("kill", PackedStringArray(["-KILL", str(pid)]), [], true)
