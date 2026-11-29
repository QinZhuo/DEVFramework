@tool
class_name GDExtensionProcessTool
extends RefCounted

## GDExtension 构建的"子进程与等待"切片: 起 cmake --build 子进程、读日志、磁盘/心跳进度、
## 卡死熔断。起进程/轮询/杀树这套壳在 BuildProcessTool, 这里只管 CMake 特有的部分:
## 命令行怎么拼、进度怎么从磁盘数出来、卡死判据用什么。

## 约束 1: 必须 extends RefCounted —— EditorScriptMenuTool 会把 extends EditorScript 的脚本当菜单项

var _host   # GDExtensionRebuild 实例

## 异步构建轮询节拍: 每 0.2s 一拍; 下面所有间隔都按"拍"从秒换算, 改节拍即整体缩放
const POLL_INTERVAL_SEC := 0.2
const TICKS_PER_SEC := 5                                      # = 1 / POLL_INTERVAL_SEC
const DISK_REPORT_SEC := 2                                    # 磁盘产物进度上报间隔(秒)
const HEARTBEAT_INTERVAL_SEC := 10                            # 输出静默后的心跳间隔(秒)
const DISK_REPORT_TICKS := DISK_REPORT_SEC * TICKS_PER_SEC     # 10 拍
const HEARTBEAT_SILENT_TICKS := HEARTBEAT_INTERVAL_SEC * TICKS_PER_SEC   # 50 拍
const STALL_TIMEOUT_SEC := 500                                # 无新目标累计 500s 且无编译器进程 → 判卡死
## 兜底硬超时: 不看进程表, 只要这么久零新目标就判死并终止。
const HARD_TIMEOUT_SEC := 600
const MIN_JOBS := 2                                           # 自动并行度下限
const MAX_JOBS := 16                                          # 自动并行度上限
## 判死时数"还有没有编译器在跑"要认的进程名(编译慢 vs 构建系统在等不存在的子进程)
## 必须含 clang 家族: 本机 PATH 上的 g++.exe 是 LLVM-MinGW 的 clang 包装, 真实子进程叫 clang-22.exe;
## 只认 gcc 的名字时"还有编译器在跑"永远判成 0, 于是正常编译会被当成卡死(实测踩过)。
const COMPILER_NAMES := ["cc1plus", "clang", "clang++", "g++.exe", "gcc.exe", "ld.exe", "ld.lld", "lld-link", "python"]

## 构建后自动重载当前项目(引擎只在启动时加载 GDExtension, 必须换进程才生效)。
## 2 秒延迟留给摘要/日志先落盘与回显; 非编辑器进程(CI/headless)直接跳过。
func _restart_editor() -> void:
	await (Engine.get_main_loop() as SceneTree).create_timer(2.0).timeout
	if not Engine.has_singleton(&"EditorInterface"):
		return
	var ei = Engine.get_singleton(&"EditorInterface")
	if ei != null:
		ei.restart_editor(true)

## 存活编译器子进程数(cc1plus/g++/python); 查询失败返回 -1
func _active_compile_procs() -> int:
	return BuildProcessTool.active_compilers(PackedStringArray(COMPILER_NAMES))

## 按插件/目标名过滤构建目标(纯函数, 便于测试): "all"/"" = 全部; 否则大小写不敏感匹配 target 名。
static func filter_targets(targets: Array, plugin: String) -> Array:
	var want := plugin.strip_edges().to_lower()
	if want == "" or want == "all":
		return targets
	var out: Array = []
	for tg in targets:
		if String(tg.get("target", "")).to_lower() == want:
			out.append(tg)
	return out

func _build(build_dir: String, type: String, tgt := "") -> bool:
	_host._log("开始编译 (%s%s)…… 编辑器保持可用, 输出实时回显。" % [type, "" if tgt == "" else ", " + tgt])
	var jobs := clampi(OS.get_processor_count(), MIN_JOBS, MAX_JOBS)
	# 子进程输出重定向到文件, 本进程定时尾读回显 —— 不经过 Godot execute_with_pipe 管道。
	var raw := _raw_log_path()
	# 指定插件时用 --target 只编那一个库(省时间); all 时一次调用编全部目标
	var tgt_arg := "" if tgt == "" else " --target %s" % tgt
	var cmd_line := "cmake --build \"%s\" --config %s --parallel %d%s" % [build_dir, type.capitalize(), jobs, tgt_arg]
	var prep: Dictionary = BuildProcessTool.prepare(build_dir, cmd_line, raw, "run_build.cmd")
	if not bool(prep.get("ok", false)):
		_host._log("无法准备构建命令: ", String(prep.get("reason", "")))
		return false
	_host._raw_log_pos = 0
	# 用 create_process 启动, 完全不建立管道: 子进程链若继承管道句柄会导致其等待 EOF 而死锁
	_host._build_started_unix = Time.get_unix_time_from_system()
	var pid := OS.create_process(String(prep["shell"]), prep["args"])
	if pid <= 0:
		_host._log("异步执行不可用, 退化为阻塞执行(编辑器会卡住直到完成)。")
		var out: Array = []
		var code := OS.execute(String(prep["shell"]), prep["args"], out, true)
		_host._print_out(out)
		return code == 0
	_host._total_targets = -1   # 每次构建重新解析 Makefile(目录可能重建/缓存残留)
	_host._stall_checked = false
	_host._stall_killed = false
	_host._prev_done_count = -1
	_host._no_advance = 0
	_host._hb_last_silent = -1
	_host._state_write("编译中: 启动…")
	# 每拍回调: 磁盘进度(独立于输出, 兜底可量化) + 静默心跳 + 卡死熔断。
	# 三个计时语义不同: 磁盘进度按拍数, 心跳按"静默多少秒", 卡死按"目标数多久没增长"。
	var on_tick: Callable = func(tick: int, _had: bool, silent_sec: int, _elapsed_sec: int) -> bool:
		if tick % DISK_REPORT_TICKS == 0:
			_report_disk_progress(build_dir)
		# 节流必须按"距上次心跳过了多久", 不能只判"静默已超过间隔":
		# silent_sec 每秒都在涨, 用后者写等于**每秒都放行一次**, 于是下面按固定
		# HEARTBEAT_INTERVAL_SEC 累加的"无推进时长"会比真实时间快 10 倍 ——
		# 500 秒的卡死阈值实际 50 秒就撞线, 一次正常的链接就能被误杀(实测踩过)。
		if silent_sec < HEARTBEAT_INTERVAL_SEC:
			return false
		var last_beat: int = _host._hb_last_silent
		if last_beat >= 0 and silent_sec - last_beat < HEARTBEAT_INTERVAL_SEC:
			return false
		# 累加用真实经过的秒数, 而不是假定"恰好了这么久"
		var beat_sec: int = HEARTBEAT_INTERVAL_SEC if last_beat < 0 else silent_sec - last_beat
		_host._hb_last_silent = silent_sec
		var d := _count_build_objects(build_dir)
		var t := _total_compile_units(build_dir)
		if t > 0:
			_host._log_raw("[心跳] 编译仍在进行(已静默 %d 秒)… 已生成 %d/%d 目标文件" % [silent_sec, d, t])
		else:
			_host._log_raw("[心跳] 编译仍在进行(已静默 %d 秒)… 已生成 %d 个目标(总数未知)" % [silent_sec, d])
		# 目标长期不增长 → 累计"无推进"时长
		if d == _host._prev_done_count:
			_host._no_advance += beat_sec
		else:
			_host._no_advance = 0
			_host._prev_done_count = d
		# 兜底硬超时: 无论进程表怎么说, 只要这么久一个目标都没新增就判死 ——
		# 编译器卡在某个超大文件时进程表是"健康"的, 只有磁盘进度能揭穿它。
		if _host._no_advance >= HARD_TIMEOUT_SEC and not _host._stall_killed:
			_host._stall_checked = true
			_host._log_raw("硬超时: %d 秒内没有任何新目标, 判定构建卡死。" % _host._no_advance)
			# 卡死一律终止: 留一个「不要终止」的开关只会让人卡在不会结束的构建里
			_host._stall_killed = true
			_host._log_raw("已终止进程树, 可直接重跑(从已编译部分继续)。")
			return true
		# 卡死熔断: 目标长期不增长 + 无编译器子进程存活 → 构建系统在等不存在的子进程(非编译慢)
		if _host._no_advance >= STALL_TIMEOUT_SEC and not _host._stall_checked and not _host._stall_killed:
			var active := _active_compile_procs()
			if active == 0:
				_host._stall_checked = true
				_host._log_raw("异常检测: %d 秒无新目标且无任何编译器进程 —— 构建疑似卡死, 尝试终止进程树。" % _host._no_advance)
				_host._stall_killed = true
				_host._log_raw("已终止卡死进程树, 可直接重跑(从已编译部分继续); 反复出现请排查杀软实时扫描/编译器异常。")
				return true
			else:
				_host._log_raw("%d 秒无新目标, 仍有 %d 个编译器进程在跑(可能正在编译超大文件), 继续等待。" % [_host._no_advance, active])
		return false
	var res: Dictionary = await BuildProcessTool.run(pid, raw, {
		"poll_sec": POLL_INTERVAL_SEC,
		"compiler_patterns": PackedStringArray(COMPILER_NAMES),
		"emitter": func(lines: PackedStringArray) -> void:
			for line in lines:
				_host._log_raw(String(line)),
		"on_tick": on_tick,
		"tail_rounds": 1,
	})
	if bool(res.get("killed", false)):
		_host._log("构建已被工具终止(疑似卡死)。")
		_host._state_write("编译失败: 疑似卡死(已终止进程树)")
		return false
	var exit_code := int(res.get("exit_code", -1))
	# 失败状态**立即**落盘: 否则调用方(build_native / 人)只能看到一个永远停在"编译中"的 state
	if exit_code != 0:
		_host._log("编译失败(退出码 %d), 请按上方报错定位。" % exit_code)
		_host._state_write("编译失败(退出码 %d)" % exit_code)
		return false
	_host._log("编译成功。")
	_host._state_write("编译完成: %s" % type)
	return true

## 子进程原始输出落点(每次构建覆盖)
func _raw_log_path() -> String:
	return _host._abs("res://.godot/gdextension_build/raw_build.log")

## 定期把磁盘真实进度写入 state/日志(每 ~2s; 每前进 ≥30 个目标才刷一行日志, 避免刷屏)
func _report_disk_progress(build_dir: String) -> void:
	var total := _total_compile_units(build_dir)
	var done := _count_build_objects(build_dir)
	if total > 0:
		_host._state_write("编译中: 已生成 %d/%d 目标" % [done, total])
	else:
		_host._state_write("编译中: 已生成 %d 个目标" % done)
	if done - _host._objects_logged >= 30:
		_host._objects_logged = done
		if total > 0:
			_host._log_raw("编译进度: %d/%d 目标" % [done, total])
		else:
			_host._log_raw("编译进度: 已生成 %d 个目标" % done)

## 构建目录里已生成的编译单元(.o/.obj)数量 —— 独立于输出管道的真实进度
func _count_build_objects(build_dir: String) -> int:
	return _count_files(build_dir, func(n: String) -> bool: return n.ends_with(".o") or n.ends_with(".obj"))

## 编译目标总数: 统计整个构建树所有 build.make 里的"对象编译目标"(去重)。
func _total_compile_units(build_dir: String) -> int:
	if _host._total_targets >= 0:
		return _host._total_targets
	_host._total_targets = 0
	var seen := {}
	var stack: Array[String] = [build_dir]
	while not stack.is_empty():
		var dir := DirAccess.open(stack.pop_back())
		if dir == null:
			continue
		dir.list_dir_begin()
		var e := dir.get_next()
		while e != "":
			if e.begins_with("."):
				e = dir.get_next()
				continue
			var full := dir.get_current_dir().path_join(e)
			if dir.current_is_dir():
				stack.append(full)
			elif e == "build.make":
				for line in FileAccess.get_file_as_string(full).split("\n"):
					var target := line.split(":", 1)[0].strip_edges()
					if (target.ends_with(".o") or target.ends_with(".obj")) and not seen.has(target):
						seen[target] = true
						_host._total_targets += 1
			e = dir.get_next()
		dir.list_dir_end()
	return _host._total_targets

## 递归统计满足谓词的文件数
func _count_files(root: String, pred: Callable) -> int:
	var count := 0
	var stack: Array[String] = [root]
	while not stack.is_empty():
		var dir := DirAccess.open(stack.pop_back())
		if dir == null:
			continue
		dir.list_dir_begin()
		var e := dir.get_next()
		while e != "":
			if e.begins_with("."):
				e = dir.get_next()
				continue
			var full := dir.get_current_dir().path_join(e)
			if dir.current_is_dir():
				stack.append(full)
			elif bool(pred.call(e)):
				count += 1
			e = dir.get_next()
		dir.list_dir_end()
	return count