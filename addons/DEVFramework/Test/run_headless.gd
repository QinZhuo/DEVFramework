extends SceneTree

## 约 4s@60fps: 游戏用例依赖场景树/单例/首帧逻辑都已就位
const GAME_READY_MAX_FRAMES := 240

## const 预加载而非 class_name: 文件名以 Test 开头, 全局类名易与"测试用例脚本"混淆。
const TestParallel = preload("res://addons/DEVFramework/Test/ParallelPlan.gd")

var _logger = null

## 在跑的并行子进程 pid。父进程被关/提前退出时 Windows 不级联杀子进程, 它们会继续跑
## 并往 MCP 中枢注册心跳 —— 必须自己收。登记与注销都走 _track_bin/_untrack_bin, 保证两处一致。
var _alive_bins := {}


## 本入口起跑时刻: 引擎启动 + autoload + 首次资源加载是大头(Northbound 空启动就有 15s),
## 混进用例时间里会让人误判"用例慢"。
var _process_started_at := 0

func _track_bin(pid: int) -> void:
	_alive_bins[pid] = true


## 停掉一个子进程并注销登记 —— "杀"与"忘"必须成对, 否则退出回收时会去杀已复用的 pid。
func _stop_bin(pid: int) -> void:
	if OS.is_process_running(pid):
		OS.kill(pid)
	_alive_bins.erase(pid)


## 退出前回收本进程派生的并行程: 不这么做, 父进程一关它们就成孤儿(还在注册心跳)。
func _reap_bins() -> void:
	for pid in _alive_bins.keys():
		if OS.is_process_running(int(pid)):
			OS.kill(int(pid))
	_alive_bins.clear()


func _initialize() -> void:
	_process_started_at = Time.get_ticks_msec()
	for a in OS.get_cmdline_user_args():
		var arg := str(a)
		if arg == "--list":
			# 先看清楚"有哪些文件、各几例"，再决定跑哪个 —— 比盲跑全量省得多。
			_print_list()
			quit(0)
			return
		if arg.begins_with("--freshness="):
			TestRunner.set_freshness_mode(arg.trim_prefix("--freshness="))
		elif arg == "--profile" or arg.begins_with("--profile="):
			# 诊断模式: 每条用例开一个窗口(墙钟/游戏时间/帧数/物理步数), 并把
			# ScopeTool 的作用域计时打开 —— 跑完打印"最慢用例"与"最热函数"两张表。
			DiagnosticsTool.enabled = true
			ScopeTool.enabled = true
	# 报告由本入口写(带退出码/引擎版本), 告知 TestRunner 路径以免它再写第二份。
	TestRunner.set_report_path(_arg_value("--report="))
	# --parallel 只作用于 editor 段: game 段要主场景、要独占窗口。
	var par := _parallel_arg()
	if par > 1 and _process_arg() == "editor":
		_run_parallel(par)
		return
	match _process_arg():
		"both":
			_run_both()
		"game":
			_run_game()
		_:
			_run()

## `--process=editor|game|both`, 兼容旧的 `--game` 开关。
## 无法识别时回落到 editor: 静默只跑一段会让人以为"全部测试都过了"。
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
	# 到这一行为止都是"跑用例之前的固定开销"：引擎启动 + autoload + 资源导入缓存。
	# 把它单独报出来，否则单文件跑的墙钟会被误读成"用例慢" ——
	# 实测 Northbound 空启动就要 15s，而 13 个 road 用例合计才 9.9s。
	var startup_ms := Time.get_ticks_msec() - _process_started_at
	var summary: Dictionary = await TestRunner.run_all(_script_arg(), TestRunner.MODE_EDITOR, _logger)
	_detach_logger()
	summary["startup_ms"] = startup_ms
	# 早退（选择器无匹配/解析失败）是同步返回的：若在 _initialize 阶段直接 quit()，
	await process_frame
	_finish(summary)

## 并行度: 默认按核数自动, `--parallel=N` 指定, `--parallel=1` 或 `--no-parallel` 关掉。
## 默认开: 全量 489 个用例里引擎启动+加载脚本占 9.6s、跑用例 12.8s, 串行等于把核晾着。
## 封顶 8: 再高瓶颈变成"等子进程启动"(每进程约 3s), 实测 12 路反而更慢。
## 退回串行: 文件少于 3 个, 或 game 段(要主场景/独占窗口); 要看逐用例实时输出用 --parallel=1。
func _parallel_arg() -> int:
	for a in OS.get_cmdline_user_args():
		if str(a) == "--no-parallel":
			return 1
	var v := _arg_value("--parallel=")
	if not v.is_empty():
		if not v.is_valid_int():
			printerr("[测试] --parallel=%s 不是整数，改按自动并行处理" % v)
		else:
			return maxi(1, int(v))
	return auto_parallelism()


## 按 CPU 核数给默认并行度。
## 取 逻辑核/2 而不是等于核数: 子进程自己还带 WorkerThreadPool, 开到核数会互相抢核, 实测更慢。
static func auto_parallelism() -> int:
	var cores := OS.get_processor_count()
	return clampi(cores / 2, 2, 6)


func _run_parallel(n: int) -> void:
	_attach_logger()
	await process_frame

	# 复用 TestRunner 的收集逻辑, 保证与串行口径一致
	var files: Array = []
	TestRunner.collect_test_scripts(TestRunner.TESTS_DIR, files)
	files.sort()

	# 选择器过滤须与 run_all 里的 key 匹配保持一致
	var selector := _script_arg().strip_edges()
	if selector != "" and selector.to_lower() != "all":
		var keys := selector.split(",", false)
		var matched: Array = []
		for p in files:
			for k in keys:
				if str(p).get_file().contains(str(k).strip_edges()):
					matched.append(p)
					break
		files = matched

	# 剔除本次模式下一个用例都跑不了的文件: 单独成批的子进程会以"0 个可执行用例"退出,
	# 并被记成失败 —— 那不是真失败。
	var runnable: Array = []
	for p in files:
		if _has_case_for_mode(str(p), TestRunner.MODE_EDITOR):
			runnable.append(p)
	var dropped := files.size() - runnable.size()
	files = runnable
	if dropped > 0:
		print("[测试] 并行分组前跳过 %d 个文件（本次模式无可用用例）" % dropped)

	# 子进程光启动就要约 3s, 文件太少时并行净亏
	if files.size() < 3:
		print("[测试] 只有 %d 个文件，并行无收益，改走串行" % files.size())
		var startup_before := Time.get_ticks_msec() - _process_started_at
		var s: Dictionary = await TestRunner.run_all(_script_arg(), TestRunner.MODE_EDITOR, _logger)
		_detach_logger()
		await process_frame
		s["startup_ms"] = startup_before
		_finish(s)
		return

	# **显式文件列表：一文件一进程**。LPT 合并会把多个文件塞进同一个进程，而项目侧的
	# 全静态工具（高亮槽位、缓动计数这类）在换文件时会残留 —— 实测同进程串行跑 8 个文件
	# 出 2~3 条假失败，每文件一个进程则全绿。既然用户点名了具体文件，隔离比装箱均衡重要。
	# `all` / `fast` / `slow` 这类全集选择器仍走 LPT：文件多、也拿不到"一文件一进程"的收益。
	var sel := _script_arg()
	var explicit := sel.contains(",")
	var bins: Array = TestParallel.build_bins(files, files.size() if explicit else n)
	print("[测试] 并行执行：%d 个文件分 %d 批（%s）" % [
		files.size(), bins.size(), "点名文件→每文件独立进程" if explicit else "全集选择器→按耗时装箱"])
	# 启动耗时必须在开跑之前定格, 否则会把用例时间算进去
	var startup_before := Time.get_ticks_msec() - _process_started_at
	var summaries: Array = await _run_bins(bins)
	_detach_logger()
	await process_frame
	var merged := _merge_many(summaries)
	# 并行口径的 startup_ms 只含本进程启动; batch_ms 是各批子进程耗时之和(各付一次启动),
	# 别把这当成"启动开销" —— 真正的并行墙钟由 _finish 自己算。
	merged["startup_ms"] = startup_before
	merged["batch_ms"] = _sum_batch_ms(summaries)
	merged["batch_count"] = bins.size()
	_finish(merged)


## 并行墙钟远小于它, 差额就是并行赚到的
static func _sum_batch_ms(summaries: Array) -> int:
	var total := 0
	for s in summaries:
		if s is Dictionary:
			total += int(s.get("elapsed_ms", 0))
	return total


## 判据同 TestRunner: 至少一个 `test_` 方法, 且 needs_game_process() 与模式相符
func _has_case_for_mode(path: String, mode: String) -> bool:
	var s: Script = load(path)
	if s == null:
		return false
	var inst = s.new()
	if inst == null:
		return false
	var wants_game: bool = inst.has_method("needs_game_process") and inst.needs_game_process()
	return wants_game == (mode == TestRunner.MODE_GAME)


## 同时最多 `_parallel_arg()` 个子进程, 一批结束就递上下一个
func _run_bins(bins: Array) -> Array:
	var out: Array = []
	var running: Array = []      # Array[Dictionary]: {pid, report, selector, started}
	var next := 0
	var limit := mini(_parallel_arg(), bins.size())
	var tmp_dir := OS.get_cache_dir().path_join("dsh_test_par")
	DirAccess.make_dir_recursive_absolute(tmp_dir)

	while next < bins.size() or not running.is_empty():
		var still: Array = []
		var now := Time.get_ticks_msec()
		for job in running:
			var pid := int(job["pid"])
			var alive := OS.is_process_running(pid)
			# 超时兜底: 子进程卡住时父进程会无限等下去(以前就这样漏出过孤儿进程)。
			var overtime := alive and now - int(job.get("started", now)) > TestParallel.PROCESS_TIMEOUT_MS
			if alive and not overtime:
				still.append(job)
			elif overtime:
				_stop_bin(pid)
				printerr("[测试] 批次超时 %d 秒，已终止: %s" % [TestParallel.PROCESS_TIMEOUT_MS / 1000, str(job["selector"])])
				out.append(_timeout_batch(str(job["selector"])))
			else:
				_alive_bins.erase(pid)   # 已自行退出, 只需忘掉
				out.append(_read_batch_report(str(job["report"]), str(job["selector"])))
		running = still

		while running.size() < limit and next < bins.size():
			var sel := TestParallel.join_selector(bins[next])
			var report := tmp_dir.path_join("bin_%d_%d.json" % [OS.get_process_id(), next])
			DirAccess.remove_absolute(report)
			var pid := _spawn_batch(sel, report)
			if pid <= 0:
				printerr("[测试] 批次启动失败，该批改在主进程内跑：%s" % sel)
				out.append(await TestRunner.run_all(sel, TestRunner.MODE_EDITOR, null))
			else:
				_track_bin(pid)
				running.append({pid = pid, report = report, selector = sel, started = Time.get_ticks_msec()})
			next += 1

		if not running.is_empty():
			await process_frame

	return out


## 返回 pid, 失败返回 -1
func _spawn_batch(selector: String, report_path: String) -> int:
	var exe := OS.get_executable_path()
	var proj := ProjectSettings.globalize_path("res://")
	var args := PackedStringArray([
		"--headless", "--path", proj,
		"-s", "res://addons/DEVFramework/Test/run_headless.gd",
		"--",
		"--script", selector,
		"--allow-errors",
		# 必须显式关掉并行: 并行默认是开的, 不写这行子进程会继续派生子进程递归爆开;
		# 子进程自己只跑一批文件, 没有可再分的东西。
		"--parallel=1",
		"--report=" + report_path,
	])
	return OS.create_process(exe, args, false)


## 超时批次: 明确报失败并说明原因, 不要混进"子进程崩溃"那条路径(诊断完全不同)。
func _timeout_batch(selector: String) -> Dictionary:
	return {
		"total": 1, "passed": 0, "failed": 1, "skipped": [],
		"failures": ["批次超时被终止: %s" % selector],
	}


## 没有报告时按"这一批失败了"返回, 而不是静默算通过(子进程可能崩溃)
func _read_batch_report(path: String, selector: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {
			"total": 1, "passed": 0, "failed": 1, "skipped": [],
			"failures": ["并行批次没有产出报告（子进程可能崩溃）：%s" % selector],
			"text": "并行批次失败：%s" % selector,
		}
	var txt := FileAccess.get_file_as_string(path)
	DirAccess.remove_absolute(path)
	var d: Variant = JSON.parse_string(txt)
	if not (d is Dictionary):
		return {
			"total": 1, "passed": 0, "failed": 1, "skipped": [],
			"failures": ["并行批次的报告无法解析：%s" % selector],
			"text": "并行批次报告损坏：%s" % selector,
		}
	# 嵌套的 summary 里才有 skipped 数组
	if d.get("summary") is Dictionary:
		return d["summary"]
	return d

## 两段结果合并成一份再结算: 调用方(CI / MCP)只看一个退出码和一份 summary,
## 分两次报时"editor 全过 + game 有失败"很容易被读成"全过"。
## 两段跑在同一进程里, game 段之前 editor 用例已改过静态态 —— 这正是 TestRunner
## 按 MODE_EDITOR / MODE_GAME 过滤 needs_game_process() 的意义。
func _run_both() -> void:
	_attach_logger()
	await process_frame
	print("[测试] ===== editor 段 =====")
	var s_editor: Dictionary = await TestRunner.run_all(_script_arg(), TestRunner.MODE_EDITOR, _logger)

	# game 段需要主场景; 没有时不能假装成功, 要显式说明这一段没跑
	var main_scene := str(ProjectSettings.get_setting("application/run/main_scene", ""))
	var s_game: Dictionary = {}
	if main_scene.is_empty():
		printerr("[测试] 项目未设置 application/run/main_scene，game 段无法执行（editor 段结果仍然有效）")
	elif change_scene_to_file(main_scene) != OK:
		printerr("[测试] 加载主场景失败: %s，game 段无法执行" % main_scene)
	else:
		await _await_scene_ready()
		print("[测试] ===== game 段 =====")
		s_game = await TestRunner.run_all(_script_arg(), TestRunner.MODE_GAME, _logger)
		print("[测试] game 段原始 summary: total=%s passed=%s failed=%s skipped=%s" % [
			str(s_game.get("total")), str(s_game.get("passed")),
			str(s_game.get("failed")), str(s_game.get("skipped"))])
		# game 段 0 个用例是正常情况: TestRunner 的 _no_case_summary 会包成一条失败用例
		# (那是给"单段运行"的判据), both 模式不能因此把整轮判成失败。
		# 判据不能用 total(被 maxi(total,1) 抬成 1), 也不能直接 _as_int(skipped) ——
		# summary 里的 skipped 是数组(每条 {case, reason}), 不是计数。
		if _as_int(s_game.get("passed")) == 0 and _count(s_game.get("skipped")) > 0:
			print("[测试] game 段没有匹配的用例（%d 个用例因 needs_game_process 被跳过），跳过该段"
					% _count(s_game.get("skipped")))
			s_game = {}

	_detach_logger()
	# 必须把主场景卸掉再退出: 那些节点持有物理体/线程任务/GPU 资源, 直接 quit()
	# 时清理顺序不确定, 实测稳定崩在退出阶段(exit code -1073741819 = 0xC0000005),
	# 把"全部通过"变成一个失败码。先切回空场景并等两帧, 让节点正常 _exit_tree。
	if current_scene != null:
		change_scene_to_file("")
		await process_frame
		await process_frame
	await process_frame
	_finish(_merge_summaries(s_editor, s_game))


## 任何一段没跑({} 空字典)时按"0 用例"处理, 不影响另一段的统计
func _merge_summaries(a: Dictionary, b: Dictionary) -> Dictionary:
	if b.is_empty():
		return a
	if a.is_empty():
		return b
	var out: Dictionary = a.duplicate(true)
	for k in ["total", "passed", "failed", "skipped"]:
		out[k] = _as_int(a.get(k)) + _as_int(b.get(k))
	# skipped / overruns / cases / methods 是数组, 合并要拼起来而不是相加
	for k in ["skipped", "overruns", "cases", "methods"]:
		var va: Variant = a.get(k)
		var vb: Variant = b.get(k)
		if va is Array or vb is Array:
			var merged: Array = []
			if va is Array:
				merged.append_array(va)
			if vb is Array:
				merged.append_array(vb)
			out[k] = merged
	# failures 是字符串数组, 同样拼接
	if a.get("failures") is Array or b.get("failures") is Array:
		var fl: Array = []
		if a.get("failures") is Array:
			fl.append_array(a["failures"])
		if b.get("failures") is Array:
			fl.append_array(b["failures"])
		out["failures"] = fl
	out["text"] = "%s\n%s" % [str(a.get("text", "")), str(b.get("text", ""))]
	# 合并后的用例列表供 --report 的结构化输出使用
	var cases: Array = []
	for src in [a, b]:
		if src.get("cases") is Array:
			cases.append_array(src["cases"])
	if not cases.is_empty():
		out["cases"] = cases
	return out

## 并行批次合并用
func _merge_many(summaries: Array) -> Dictionary:
	var out: Dictionary = {}
	for s in summaries:
		if s is Dictionary:
			out = _merge_summaries(out, s)
	return out

## skipped / overruns / cases 是数组而 total/passed/failed 是整数, 合并与判定都要能吃两种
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

## 数值键可能缺失或为 null(早退时只回 text), `int(null)` 会抛错, 统一走安全取值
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

## 退出码 0=全通过 / 1=有失败 / 2=一个用例都没跑, 供 CI 与父进程判定
func _finish(summary: Dictionary) -> void:
	print(str(summary.get("text", "")))
	_report_timing(summary)
	# 0 个用例绝不能算成功: CI 里"没跑"和"跑了全过"必须是两种结局
	var total := _as_int(summary.get("total"))
	var code := 1
	if total <= 0:
		printerr("[测试] 本轮执行了 0 个用例（选择器/进程模式/脚本解析/目录扫描），按失败处理。")
		code = 2
	else:
		code = 0 if _as_int(summary.get("failed")) == 0 else 1
	_write_report(summary, code)
	_reap_bins()
	quit(code)


## 把墙钟拆开报出来, 否则单文件跑的几十秒会被当成"用例慢"。
## 两个口径不能混: 串行是 启动+用例; 并行是 本进程启动+并行墙钟。
## 并行的子进程各自也在启动并跑用例, 相加得到的是"串行等价耗时",
## 拿它跟墙钟对比才能看出并行赚了多少。
func _report_timing(summary: Dictionary) -> void:
	if _process_started_at <= 0:
		return
	var wall := Time.get_ticks_msec() - _process_started_at
	var startup := int(summary.get("startup_ms", 0))
	var batches := int(summary.get("batch_count", 0))
	if batches > 0:
		var serial_equiv := int(summary.get("batch_ms", 0)) + startup
		print("[测试] 耗时：启动 %s + 并行墙钟 %s = %s（%d 批若串行约 %s，并行省 %s）" % [
			_fmt_sec(startup), _fmt_sec(maxi(wall - startup, 0)), _fmt_sec(wall),
			batches, _fmt_sec(serial_equiv),
			_fmt_sec(maxi(serial_equiv - wall, 0))])
	else:
		print("[测试] 耗时：启动 %s + 用例 %s = %s（退出清理另算，quit 之后测不到）" % [
			_fmt_sec(startup), _fmt_sec(maxi(wall - startup, 0)), _fmt_sec(wall)])
	_report_profile()


## `--profile` 打开时，跑完打印两张表：
##   ① 诊断窗口 —— 墙钟 / 游戏时间 / ratio / fps / 每帧物理步数。**先看 ratio**：
##      加速态下它不接近 time_scale，就说明加速没生效（而不是"这段代码慢"）。
##   ② 作用域热表 —— 按 self 时间倒序，直接指出钱花在哪个函数。
func _report_profile() -> void:
	if not DiagnosticsTool.enabled and not ScopeTool.enabled:
		return
	print("[profile] ===== 诊断窗口（按墙钟倒序）=====")
	print(DiagnosticsTool.report(20))
	if ScopeTool.enabled:
		print("[profile] ===== 热路径（按 self 时间倒序）=====")
		print(ScopeTool.report(1.0))

static func _fmt_sec(ms: int) -> String:
	return "%.1fs" % (float(ms) / 1000.0)

## 父进程(编辑器的 run_tests)据此直接拿数字, 不必解析 stdout(要对付引擎杂讯和本地化文案)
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
		# summary 可能混进非 JSON 安全值(Variant 引用等): 退化为只报数字与文案, 别把报告整个丢掉。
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

## 取 `--key=value` 形式的用户参数值; 没有则空串
func _arg_value(prefix: String) -> String:
	for a in OS.get_cmdline_user_args():
		var s := str(a)
		if s.begins_with(prefix):
			return s.trim_prefix(prefix)
	return ""

## 列出全部用例文件与各文件用例数（`-- --list`）。不执行任何用例。
##
## 用来替代"先跑一遍 all 看看有什么"：改一处时先看清单挑相关文件，再点跑。
func _print_list() -> void:
	var files: Array = []
	TestRunner.collect_test_scripts(TestRunner.TESTS_DIR, files)
	files.sort()
	print("[测试] 用例文件 %d 个（--script 支持逗号列表；all = 全量）:" % files.size())
	for p in files:
		var path := str(p)
		var n := 0
		var needs_game := false
		var s: GDScript = load(path)
		if s != null:
			for m in s.get_script_method_list():
				if String(m.get("name", "")).begins_with("test_"):
					n += 1
			if s.can_instantiate():
				var inst: Object = s.new()
				if inst != null and inst.has_method("needs_game_process"):
					needs_game = bool(inst.call("needs_game_process"))
				inst = null
		print("  %-26s %2d 例%s" % [path.get_file().trim_suffix(".gd"), n,
			"（需游戏进程，headless 默认跳过）" if needs_game else ""])
## `-- --script <名字>`: 只跑指定用例; 缺省 = 全量(空串)。
## `-- --inline-file=<绝对路径>`: 源码从文件读 —— 8K 源码塞进命令行会被长度/引号搞坏。
func _script_arg() -> String:
	var inline_path := _arg_value("--inline-file=")
	if not inline_path.is_empty():
		if FileAccess.file_exists(inline_path):
			return FileAccess.get_file_as_string(inline_path)
		printerr("[测试] 内联源码文件不存在: %s" % inline_path)
		return ""
	# **支持数组直传**：`--script a b c` / `--script a,b,c` / `--script=a --script=b`
	# 都归一成逗号选择器。PowerShell 里 `--script $tests`（数组）会被展开成多个 token，
	# 早先只取 args[i+1]，于是只跑了第一个文件、其余静默丢掉 —— 比报错更难发现。
	var args := OS.get_cmdline_user_args()
	var parts: Array[String] = []
	for i in args.size():
		var a := str(args[i])
		if a.begins_with("--script="):
			parts.append(a.trim_prefix("--script="))
		elif a == "--script":
			# 吞掉后面所有不以 -- 开头的 token（数组展开的每一项）
			var j := i + 1
			while j < args.size() and not str(args[j]).begins_with("--"):
				parts.append(str(args[j]))
				j += 1
	var out: Array[String] = []
	for p in parts:
		for piece in p.replace(";", ",").split(",", false):
			for one in piece.split(" ", false):
				var v := one.strip_edges()
				if v != "" and not out.has(v):
					out.append(v)
	return ",".join(out)

## 游戏进程模式: 先起主场景并等它就绪, 再跑 MODE_GAME 用例
func _run_game() -> void:
	var main_scene := str(ProjectSettings.get_setting("application/run/main_scene", ""))
	if main_scene.is_empty():
		printerr("[测试] 项目未配置 application/run/main_scene, 无法以游戏进程模式运行")
		_reap_bins()
		quit(1)
		return
	print("[测试] 游戏进程模式: 先加载主场景 %s" % main_scene)
	var err := change_scene_to_file(main_scene)
	if err != OK:
		printerr("[测试] 主场景加载失败: %s (err=%d)" % [main_scene, err])
		_reap_bins()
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
