@tool
class_name ExportTemplateProcessTool
extends RefCounted

## 导出模板构建的子进程切片: 起 SCons、按 SCons 的输出协议过滤日志、卡死熔断。
## 起进程/轮询/杀树这套壳在 BuildProcessTool, 这里只管 SCons 特有的部分。
##
## 与 GDExtensionProcessTool 的差别只有两处: 命令行怎么拼(SCons 不用 --config)、
## 输出怎么解读(SCons 的 "Compiling X / [ NN%]" 是噪音, 不需要回显)。

## 轮询节拍(秒): 日志尾读与退出码检查共用
const POLL_INTERVAL_SEC := 0.5
## 心跳上报间隔(秒): 编译静默期也要让面板看见"还活着"
const HEARTBEAT_INTERVAL_SEC := 15
## 硬超时(秒): 4.7 Release + LTO 单平台约 15-30 分钟, 留足余量
const HARD_TIMEOUT_SEC := 7200
## 零推进判死(秒): 无新输出且无编译器进程
const STALL_TIMEOUT_SEC := 900

## 硬超时不再做成设置项: 2 小时对任何机器都够, 摆出来只会让人以为要调

## 判死时数"还有没有编译器在跑"要认的进程名
const COMPILER_NAMES := ["cc1plus", "g++.exe", "clang"]

var _host   # ExportTemplateBuildTool 实例(提供 _log / _beat)

## 上次心跳时的已耗时秒数。必须放成员变量而不是闭包局部变量 ——
## GDScript 的 lambda 按**值**捕获外部局部变量, 在里面赋值对外面不可见(实测心跳变成每秒一次)。
var _last_beat_sec := 0

func _init(host = null) -> void:
	_host = host

## 跑一次 SCons: 返回 {ok, exit_code, duration_sec, timeout, reason}
## work_dir 必须是引擎源码根(SConstruct 所在目录), cmd_line 由调用方拼好。
func run_scons(work_dir: String, cmd_line: String, log_path: String, env: Dictionary) -> Dictionary:
	# 写临时 .cmd 再执行: 源码路径常含空格, cmd /c 内联引号转义极易出错
	var prep: Dictionary = BuildProcessTool.prepare(work_dir, cmd_line, log_path, "run_scons.cmd", {"utf8_console": true})
	if not bool(prep.get("ok", false)):
		return {"ok": false, "exit_code": -1, "reason": String(prep.get("reason", "无法准备构建命令"))}

	# 环境变量按请求注入(密钥走这里, 绝不写进命令行/日志)
	for k in env:
		OS.set_environment(String(k), String(env[k]))

	var pid := OS.create_process(String(prep["shell"]), prep["args"])
	if pid <= 0:
		return {"ok": false, "exit_code": -1, "reason": "无法启动构建进程(pid<=0)"}

	var started := Time.get_ticks_msec()
	_last_beat_sec = 0
	var on_tick: Callable = func(_tick: int, _had: bool, _silent_sec: int, elapsed_sec: int) -> bool:
		if elapsed_sec - _last_beat_sec < HEARTBEAT_INTERVAL_SEC:
			return false
		_last_beat_sec = elapsed_sec
		_beat(elapsed_sec * 1000, _silent_sec * 1000)
		return false
	var res: Dictionary = await BuildProcessTool.run(pid, log_path, {
		"poll_sec": POLL_INTERVAL_SEC,
		"hard_timeout_sec": HARD_TIMEOUT_SEC,
		"stall_timeout_sec": STALL_TIMEOUT_SEC,
		"compiler_patterns": PackedStringArray(COMPILER_NAMES),
		"emitter": func(lines: PackedStringArray) -> void: _emit(lines),
		"on_tick": on_tick,
	})
	if bool(res.get("killed", false)):
		res["reason"] = String(res.get("reason", "构建已被终止"))
	res["duration_sec"] = (Time.get_ticks_msec() - started) / 1000.0
	return res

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