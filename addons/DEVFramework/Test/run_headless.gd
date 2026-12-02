extends SceneTree

## 测试 headless 入口:

## 等待主场景就绪的最长帧数(约 4s@60fps): 游戏用例依赖场景树/单例/首帧逻辑都已就位
const GAME_READY_MAX_FRAMES := 240

## 并行执行器的分组算法。用 const 预加载而不是 class_name：
## 这个文件名以 Test 开头，注册全局类名容易和"测试用例脚本"混淆。
const TestParallel = preload("res://addons/DEVFramework/Test/ParallelPlan.gd")

var _logger = null

## 本入口开始跑的时刻。用来把"引擎启动 + autoload + 首次资源加载"这段固定开销
## 单独量出来 —— 它是墙钟的大头（Northbound 空启动就有 15s），
## 混在用例时间里会让人误判"用例慢"。
var _process_started_at := 0

func _initialize() -> void:
	_process_started_at = Time.get_ticks_msec()
	for a in OS.get_cmdline_user_args():
		var arg := str(a)
		if arg.begins_with("--freshness="):
			TestRunner.set_freshness_mode(arg.trim_prefix("--freshness="))
	# 报告路径交给 TestRunner: 它据此决定"自己写一份"还是"由本入口写"。
		# 子进程这条路由本入口写(带退出码/引擎版本), 所以这里必须告诉它别再写第二份。
	TestRunner.set_report_path(_arg_value("--report="))
	# --parallel 只作用于 editor 段：game 段要主场景、要独占窗口，多开没有意义。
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

## 并行度：**默认自动**（按核数选），`--parallel=N` 指定，`--parallel=1` 或 `--no-parallel` 关掉。
##
## 为什么默认开：全量 489 个用例里框架固有开销（引擎启动 + 加载脚本）就有 9.6s，
## 跑用例本身 12.8s。串行等于把核晾着，而并行只多花几个进程启动。
## 实测 48 个文件：串行 20.3s → 自动并行（8 批）12.6s。
##
## 为什么封顶 8：瓶颈会变成"等子进程启动"（每进程约 3s）。
## 实测 8 路 12.9s、12 路反而 15.2s —— 加过这个数只会更慢。
##
## 什么时候会自己退回串行：
##   · 文件少于 3 个（每进程约 3s 启动，用例太少时并行净亏）。
##   · `--process=game` / `both` 的 game 段（要主场景、要独占窗口）。
##
## 需要逐用例实时输出时用 `--parallel=1`：并行下各批输出交错，只在结束时汇总。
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


## 按 CPU 核数给出默认并行度。
##
## 取 `逻辑核/2` 而不是等于核数：每个子进程自己还有主线程 + WorkerThreadPool，
## 开到核数会让它们互相抢核，实测比取一半更慢。
static func auto_parallelism() -> int:
	var cores := OS.get_processor_count()
	return clampi(cores / 2, 2, 8)


func _run_parallel(n: int) -> void:
	_attach_logger()
	await process_frame

	# 先拿到要跑的文件清单（复用 TestRunner 的收集逻辑，保证与串行口径一致）
	var files: Array = []
	TestRunner.collect_test_scripts(TestRunner.TESTS_DIR, files)
	files.sort()

	# 选择器过滤：与 run_all 里那套 key 匹配保持一致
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

	# 去掉本次模式下一个用例都跑不了的文件。
	# 串行时它们只是贡献几条"跳过"；并行时若单独成批，子进程会以
	# "0 个可执行用例"退出并被记成失败 —— 那不是真失败。
	var runnable: Array = []
	for p in files:
		if _has_case_for_mode(str(p), TestRunner.MODE_EDITOR):
			runnable.append(p)
	var dropped := files.size() - runnable.size()
	files = runnable
	if dropped > 0:
		print("[测试] 并行分组前跳过 %d 个文件（本次模式无可用用例）" % dropped)

	# 文件太少就别开进程了：每个子进程光启动就要约 3s。
	if files.size() < 3:
		print("[测试] 只有 %d 个文件，并行无收益，改走串行" % files.size())
		# 启动耗时在开跑前定格，否则会把用例时间算进"启动"
		var startup_before := Time.get_ticks_msec() - _process_started_at
		var s: Dictionary = await TestRunner.run_all(_script_arg(), TestRunner.MODE_EDITOR, _logger)
		_detach_logger()
		await process_frame
		s["startup_ms"] = startup_before
		_finish(s)
		return

	var bins: Array = TestParallel.build_bins(files, n)
	print("[测试] 并行执行：%d 个文件分 %d 批" % [files.size(), bins.size()])
	# 启动耗时必须在开跑之前定格，否则会把用例时间也算进去
	var startup_before := Time.get_ticks_msec() - _process_started_at
	var summaries: Array = await _run_bins(bins)
	_detach_logger()
	await process_frame
	var merged := _merge_many(summaries)
	# 并行口径：本进程启动 + **子进程耗时之和**（各批是独立进程，串行地各付一次）。
	# 不要把这理解成"启动开销" —— 子进程内部既启动了也跑了用例。
	# 真正该看的是"并行总墙钟"，它由 _finish 自己算。
	merged["startup_ms"] = startup_before
	merged["batch_ms"] = _sum_batch_ms(summaries)
	merged["batch_count"] = bins.size()
	_finish(merged)


## 各批子进程的自报总耗时之和。并行时墙钟远小于它，差额就是并行赚到的。
static func _sum_batch_ms(summaries: Array) -> int:
	var total := 0
	for s in summaries:
		if s is Dictionary:
			total += int(s.get("elapsed_ms", 0))
	return total


## 这个脚本在本模式下有没有能跑的用例。
## 判据与 TestRunner 一致：脚本里至少一个 `test_` 方法，且 needs_game_process() 与模式相符。
func _has_case_for_mode(path: String, mode: String) -> bool:
	var s: Script = load(path)
	if s == null:
		return false
	var inst = s.new()
	if inst == null:
		return false
	var wants_game: bool = inst.has_method("needs_game_process") and inst.needs_game_process()
	return wants_game == (mode == TestRunner.MODE_GAME)


## 跑各批次：同时最多 `_parallel_arg()` 个子进程，一批结束就递上下一个。
func _run_bins(bins: Array) -> Array:
	var out: Array = []
	var running: Array = []      # Array[Dictionary]: {pid, report, selector}
	var next := 0
	var limit := mini(_parallel_arg(), bins.size())
	var tmp_dir := OS.get_cache_dir().path_join("dsh_test_par")
	DirAccess.make_dir_recursive_absolute(tmp_dir)

	while next < bins.size() or not running.is_empty():
		# 收掉已经结束的，读它的报告
		var still: Array = []
		for job in running:
			if OS.is_process_running(int(job["pid"])):
				still.append(job)
			else:
				out.append(_read_batch_report(str(job["report"]), str(job["selector"])))
		running = still

		# 有空位就再起一批
		while running.size() < limit and next < bins.size():
			var sel := TestParallel.join_selector(bins[next])
			var report := tmp_dir.path_join("bin_%d_%d.json" % [OS.get_process_id(), next])
			DirAccess.remove_absolute(report)
			var pid := _spawn_batch(sel, report)
			if pid <= 0:
				printerr("[测试] 批次启动失败，该批改在主进程内跑：%s" % sel)
				out.append(await TestRunner.run_all(sel, TestRunner.MODE_EDITOR, null))
			else:
				running.append({pid = pid, report = report, selector = sel})
			next += 1

		if not running.is_empty():
			await process_frame

	return out


## 起一个子进程跑一批选择器；返回 pid，失败返回 -1。
func _spawn_batch(selector: String, report_path: String) -> int:
	var exe := OS.get_executable_path()
	var proj := ProjectSettings.globalize_path("res://")
	var args := PackedStringArray([
		"--headless", "--path", proj,
		"-s", "res://addons/DEVFramework/Test/run_headless.gd",
		"--",
		"--script", selector,
		"--allow-errors",
		# **必须显式关掉并行**：并行默认是开的，不写这一行子进程会继续往下派生子进程，
		# 递归爆成一堆进程。子进程自己只跑一批文件，没有可再分的东西。
		"--parallel=1",
		"--report=" + report_path,
	])
	return OS.create_process(exe, args, false)


## 读一批子进程的报告；没有报告时按"这一批失败了"返回，而不是静默算通过。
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
	# 优先取嵌套的 summary：`skipped` 数组只在那里
	if d.get("summary") is Dictionary:
		return d["summary"]
	return d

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

	# game 段需要主场景。没有主场景时不能假装成功，要显式说明这一段没跑。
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
		# **game 段 0 个用例是正常情况**：这个项目本来就没有 needs_game_process() 的用例。
		# TestRunner 的 `_no_case_summary` 会把它包成一条失败用例（total=1, failed=1），
		# 那是给"单段运行"用的判据 —— 你明确要跑 game 段却一个都没跑，当然该报错。
		# 但 both 模式下不能因此把整轮判成失败，否则每个没有 game 用例的项目都会红。
		#
		# 判据不能用 total（被 maxi(total,1) 抬成 1），也不能直接 _as_int(skipped) ——
		# summary 里的 skipped 是**数组**（每条 {case, reason}），不是计数。
		if _as_int(s_game.get("passed")) == 0 and _count(s_game.get("skipped")) > 0:
			print("[测试] game 段没有匹配的用例（%d 个用例因 needs_game_process 被跳过），跳过该段"
					% _count(s_game.get("skipped")))
			s_game = {}

	_detach_logger()
	# **把主场景卸掉再退出。**
	# both 模式会把 main_scene 留在树里；那些节点持有物理体、线程任务、
	# GPU 资源，直接 quit() 时清理顺序不确定，实测稳定崩在退出阶段
	# （exit code -1073741819 = 0xC0000005 访问冲突），把"全部通过"变成一个失败码。
	# 先切回空场景并等两帧，让节点正常 _exit_tree。
	if current_scene != null:
		change_scene_to_file("")
		await process_frame
		await process_frame
	await process_frame
	_finish(_merge_summaries(s_editor, s_game))


## 把两段的 summary 合成一份（total/passed/failed/skipped 相加，text 拼接）。
## 任何一段没有跑（{} 空字典）时按"0 用例"处理，不影响另一段的统计。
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

## 合并任意多份 summary（并行跑各批次时用）。
func _merge_many(summaries: Array) -> Dictionary:
	var out: Dictionary = {}
	for s in summaries:
		if s is Dictionary:
			out = _merge_summaries(out, s)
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
	_report_timing(summary)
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


## 把墙钟拆开报出来，否则单文件跑的几十秒会被当成"用例慢"。
##
## 两个口径不能混：
##   · 串行：启动 + 用例 = 总
##   · 并行：本进程启动 + **并行墙钟**。子进程各自也在启动+跑用例，
##     把它们相加得到的是"串行等价耗时"，拿来跟墙钟对比才能看出并行赚了多少。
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

static func _fmt_sec(ms: int) -> String:
	return "%.1fs" % (float(ms) / 1000.0)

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
