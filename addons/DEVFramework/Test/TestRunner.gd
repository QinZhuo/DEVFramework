class_name TestRunner extends RefCounted

## 扫描 TESTS_DIR 下的 TestCase, 执行 test_ 开头的方法

const TESTS_DIR := "res://Scripts/Test/"
## 编辑器新鲜度策略：strict=拒绝 / warn=继续但写进结果 / off=不检查。
const FRESHNESS_SETTING := "dev_framework/test/freshness"
static var _freshness_override := ""
## 用 preload 而非全局类名: 新增的全局类在编辑器脚本缓存里要重启才可见
const FreshnessTool := preload("res://addons/DEVFramework/Core/Tool/ScriptFreshnessTool.gd")
const EpochTool := preload("res://addons/DEVFramework/Core/Tool/ScriptEpochTool.gd")
## 报告目录/保留策略与子进程共用(user://mcp_test_runs/<pid>_<mode>/)
const TestProcessTool := preload("res://addons/DEVFramework/Test/TestProcess.gd")
## 内联源码长度上限(字符)
const MAX_INLINE_LEN := 8192
## 单次 run_all 的硬超时(秒): 到点不再启动新用例, 余下记"未执行"并中止本轮。
## 与 JobTool 的上限解耦: 这里答"这一轮最多跑多久", JobTool 答"job 多久没动静算挂死"。
const HARD_TIMEOUT_SETTING := "dev_framework/test/hard_timeout_sec"
const DEFAULT_HARD_TIMEOUT_SEC := 1800
## 设置 <=0 时退化为它(24 小时): 免得 deadline 落在过去, 一开跑就判中止。
const NO_LIMIT_MS := 86400000
## 选择器里的慢用例开关: fast(默认)=只跑快用例 / slow=只跑慢用例 / all=全跑。
## 别把 all 想成"快用例" —— all 就是字面意义的全部。
const SELECTOR_FAST := "fast"
const SELECTOR_SLOW := "slow"
const SELECTOR_ALL := "all"

static func hard_timeout_ms() -> int:
	var sec := int(ProjectSettings.get_setting(HARD_TIMEOUT_SETTING, DEFAULT_HARD_TIMEOUT_SEC))
	return NO_LIMIT_MS if sec <= 0 else sec * 1000

## 编辑器/进程无关: 跳过需要游戏进程的用例(列出但不算失败)
const MODE_EDITOR := "editor"
## 游戏进程: 只跑需要游戏进程的用例
const MODE_GAME := "game"
## 合并标签: 仅 MCP process=both 合并时使用, 不作为 run_all 的入参
const MODE_BOTH := "both"

## 心跳间隔: 单个方法可能跑几十秒到几分钟, 只打一行"开始"分不清在跑还是卡住
const HEARTBEAT_MS := 15000

## 防重入: 用例会改共享单例/存档/时间倍率, 两轮并发会互相污染
static var _running_mode := ""
## 首轮吃冷缓存(脚本/资源首次加载, 实测能慢一倍), 基线要跳过它
static var _runs_this_process := 0

static func run_all(script := "", mode := MODE_EDITOR, logger: Object = null) -> Dictionary:
	# 闸门放在唯一入口: 编辑器 MCP / 游戏进程 MCP / headless 共用同一道。
	if _running_mode != "":
		return _error_result("已有测试在运行(%s), 本轮拒绝执行: 并发的两轮测试会互相污染共享状态(单例/存档/时间倍率)。等它跑完再来。"
			% _mode_label(_running_mode), script, mode)
	_running_mode = mode
	var result := await _run_all(script, mode, logger)
	_running_mode = ""
	# 必须落盘: job 一旦超时, 原地跑(游戏进程 / in_process)的结果就只剩日志。
	var path := persist_report(result, mode)
	if path != "":
		result["report_path"] = path
		result["text"] = "%s
报告: %s" % [str(result.get("text", "")), path]
	return result

static func set_freshness_mode(policy: String) -> void:
	_freshness_override = policy.strip_edges().to_lower()

static func freshness_mode() -> String:
	if not _freshness_override.is_empty():
		return _freshness_override
	return str(ProjectSettings.get_setting(FRESHNESS_SETTING, "strict")).strip_edges().to_lower()

static func _run_all(script: String, mode: String, logger: Object) -> Dictionary:
	var started_at := Time.get_ticks_msec()
	var limit_ms := hard_timeout_ms()
	var deadline := started_at + limit_ms
	_runs_this_process += 1
	var acc := _new_acc()
	# 先确认"磁盘 == 已加载", 否则本轮结果不可信。游戏进程那侧尤其隐蔽:
	# GDScript.reload() 对已实例化的脚本返回 OK 却不换源码(source_code 仍是旧值),
	# 于是改了测试脚本重跑, 跑的其实是旧代码 —— 表现成"改了没用", 比报错难查得多。
	if mode == MODE_EDITOR or mode == MODE_GAME:
		var stale: Array = FreshnessTool.stale_cached_scripts()
		var policy := freshness_mode()
		var recovery := "请重启编辑器后重跑" if mode == MODE_EDITOR else "请重启游戏进程后重跑（control_game stop/start）"
		if not stale.is_empty() and policy == "strict":
			return _error_result("检测到 %d 个脚本的磁盘内容与已加载版本不一致，本轮拒绝执行（避免测旧代码）。\n%s\n%s，或改用 headless：\n  godot --headless --path . -s res://addons/DEVFramework/Test/run_headless.gd -- --script %s" % [
				stale.size(), FreshnessTool.describe(stale), recovery, script if not script.is_empty() else "all"], script, mode)
		if not stale.is_empty() and policy == "warn":
			acc["freshness_warnings"] = stale.duplicate()
	if mode == MODE_EDITOR:
		# 只在代次变化时清项目静态缓存(ScriptEpochTool.register_cache 注册的那些)
		EpochTool.begin_run("test_run")
	if is_inline_source(script):
		return await _run_inline(script, mode, logger, deadline)

	var lowered := script.strip_edges().to_lower()
	var whole_set := lowered == SELECTOR_FAST or lowered == SELECTOR_SLOW or lowered == SELECTOR_ALL
	var selector := "" if whole_set else script
	var slow_filter := slow_filter_of(script)
	var case_paths: Array = []
	_collect_cases(TESTS_DIR, case_paths)
	case_paths.sort()

	if selector != "":
		## 逗号分隔可多选(如 "cross,replay"): 复现跨用例污染时按需组合, 不必全量
		var keys := selector.split(",", false)
		var matched: Array = []
		for p in case_paths:
			var path := str(p)
			for k in keys:
				if path.contains(str(k).strip_edges()):
					matched.append(p)
					break
		if matched.is_empty():
			return _error_result("未找到匹配 '%s' 的测试脚本 (扫描 %s)" % [selector, TESTS_DIR], script, mode)
		case_paths = matched

	var plan := _build_plan(case_paths, mode, acc, slow_filter)
	var planned := 0
	for item in plan:
		planned += (item["methods"] as Array).size()
	if planned == 0:
		return _no_case_summary(acc, script, mode)
	var est := _estimate_ms(plan)
	if int(est["covered"]) > 0:
		_progress("预计总时长 %s（历史基线覆盖 %d/%d 个方法）" % [
			PerfTool.fmt_ms(float(est["ms"])), int(est["covered"]), int(est["count"])])
	for item in plan:
		await _run_one_case(item, acc, deadline, planned, logger)
		if bool(acc.get("aborted", false)):
			break
	# 文件级收尾: 共享夹具(惰性单例挂着的整个世界之类)要在这里释放。用例实例是逐条新建的,
	# cleanup() 抓不到这个时刻; 不在这里清, 残留节点会污染同一进程里后续文件的用例。
	await _run_cleanup_file(plan, deadline)
	var elapsed := Time.get_ticks_msec() - started_at
	PerfTool.flush_history()
	# 硬超时记"未执行"而非失败: 这些方法根本没跑过, 判失败等于把"没测"报成"测坏了"。
	var not_run: Array = []
	if bool(acc.get("aborted", false)) and not str(acc.get("aborted_reason", "")).is_empty():
		not_run.append({reason = str(acc["aborted_reason"]), count = maxi(planned - int(acc["total"]), 0)})
	var text := _format(int(acc["total"]), int(acc["failed"]), acc["failures"], acc["skipped"], acc["overruns"], mode, not_run)
	text += "\n用时 %s" % PerfTool.fmt_ms(float(elapsed))
	if _runs_this_process == 1:
		text += "（进程首轮: 冷缓存耗时不计入基线）"
	# 全覆盖时才给预估偏差: 只覆盖一半的预估拿来做对比会误导
	if int(est["count"]) > 0 and int(est["covered"]) == int(est["count"]):
		text += "（预估 %s, 偏差 %+.0f%%）" % [
			PerfTool.fmt_ms(float(est["ms"])),
			(float(elapsed) - float(est["ms"])) / maxf(float(est["ms"]), 1.0) * 100.0]
	if not (acc["slow"] as Array).is_empty():
		text += "\n[慢用例] 本轮跳过 %d 个慢用例(默认 fast 只跑快用例): 用 script=\"slow\" 只跑它们, 或 \"all\" 全跑。" % (acc["slow"] as Array).size()
		for s in acc["slow"]:
			text += "\n  SLOW %s" % str((s as Dictionary).get("case", ""))
	var summary := _summary(acc, script, mode, text)
	summary["elapsed_ms"] = elapsed
	summary["estimated_ms"] = int(est["ms"]) if int(est["covered"]) > 0 else 0
	summary["not_run"] = not_run
	summary["slow_skipped"] = acc["slow"]
	return summary

## 预建计划: 先问清本模式要跑哪些方法(跳过的不算)并记账
static func _build_plan(case_paths: Array, mode: String, acc: Dictionary, slow_filter := "exclude") -> Array:
	var plan: Array = []
	for p in case_paths:
		var path := str(p)
		var label := path.get_file()
		var script_res: Script = load(path)
		if script_res == null:
			if OS.has_feature("editor"):
				acc["failures"].append("%s: 用例脚本加载失败" % path)
				acc["failed"] = int(acc["failed"]) + 1
			else:
				acc["skipped"].append({case = label, reason = "用例脚本加载失败(导出包不可用, 可能依赖编辑器类)"})
			continue
		# 探针实例只用来问 needs_game_process, 随即丢弃
		var src: String = script_res.source_code if script_res is GDScript else ""
		if not src.contains("TestCase"):
			acc["skipped"].append({case = label, reason = "不是 TestCase 子类"})
			_progress("跳过 %s（非用例）" % label)
			continue
		# 解析失败的脚本 source_code 仍有文本(所以上面的 contains 会放它过去), 但 new() 会抛异常。
		if script_res is GDScript and script_res.reload() != OK:
			# 解析失败必须判失败: 只记 skipped 时 CI 会把"测试坏了"判成通过。
			acc["failures"].append("%s: 测试脚本解析失败（修好之前无法运行）" % path)
			acc["failed"] = int(acc["failed"]) + 1
			_progress("失败 %s（解析失败）" % label)
			continue
		var probe = script_res.new()
		if probe == null:
			acc["failures"].append("%s: 用例类无法实例化" % label)
			acc["failed"] = int(acc["failed"]) + 1
			continue
		if not (probe is TestCase):
			acc["skipped"].append({case = label, reason = "不是 TestCase 子类"})
			_progress("跳过 %s（非 TestCase）" % label)
			continue
		var slow: bool = probe.has_method("is_slow") and bool(probe.is_slow())
		var slow_skip := slow_skip_reason(slow, slow_filter)
		if slow_skip != "":
			acc["slow"].append({case = label, reason = slow_skip})
			_progress("跳过 %s（慢用例）" % label)
			continue
		# script="slow": 只跑慢用例, 快用例既不算跳过也不算失败(同选择器精确指定)
		if slow_filter == "only" and not slow:
			continue
		var wants_game: bool = probe.has_method("needs_game_process") and bool(probe.needs_game_process())
		var skip := _skip_reason(mode, wants_game)
		if skip != "":
			acc["skipped"].append({case = label, reason = skip})
			_progress("跳过 %s（%s）" % [label, skip])
			continue
		plan.append({label = label, script = script_res, methods = _test_methods(script_res)})
	return plan

## 历史基线预估: 各方法 EMA 耗时之和。
static func _estimate_ms(plan: Array) -> Dictionary:
	var total := 0.0
	var covered := 0
	var count := 0
	for item in plan:
		for mname in item["methods"]:
			count += 1
			var h: Dictionary = PerfTool.history(_perf_key(str(item["label"]), str(mname)))
			if not h.is_empty():
				total += float(h.get("ms", 0.0))
				covered += 1
	return {"ms": total, "covered": covered, "count": count}

static func _perf_key(label: String, method: String) -> String:
	return "test:%s::%s" % [label, method]

## 判别 script 是内联源码还是路径选择器
static func is_inline_source(script: String) -> bool:
	return script.contains("\n") or script.strip_edges().begins_with("extends ")

## 只编译不执行; 返回错误文案(含具体解析错行), "" 表示可编译
static func precheck_inline(source: String, logger: Object = null) -> String:
	var c := _compile_inline(source, logger)
	return "" if c.get("ok", false) else str(c.get("error", ""))

static func _compile_inline(source: String, logger: Object) -> Dictionary:
	if source.length() > MAX_INLINE_LEN:
		return {"ok": false, "error": "内联测试代码过长: %d 字符, 超过上限 %d。请精简后重试, 或写成文件放到 %s 下。" % [source.length(), MAX_INLINE_LEN, TESTS_DIR]}
	var cursor: int = logger.get_error_cursor() if logger != null else -1
	var gd := GDScript.new()
	gd.source_code = source
	if gd.reload() != OK:
		var detail: String = str(logger.describe_errors_since(cursor)) if logger != null else "(详细解析错见对应进程的 get_logs kind=error)"
		return {"ok": false, "error": "内联测试代码解析失败(需 `extends TestCase` 并定义 test_ 开头的断言方法)。\n%s" % detail}
	return {"ok": true, "script": gd}

## 内联源码不扫目录、不落盘
static func _run_inline(source: String, mode: String, logger: Object, deadline: int) -> Dictionary:
	var c := _compile_inline(source, logger)
	if not c.get("ok", false):
		return _error_result(str(c.get("error", "")), "<inline>", mode)
	var acc := _new_acc()
	var res: Script = c.get("script")
	var probe = res.new()
	if probe == null:
		acc["failures"].append("<inline>: 用例类无法实例化")
		acc["failed"] = 1
		return _summary(acc, "<inline>", mode, _format(0, 1, acc["failures"], [], [], mode))
	var methods := _test_methods(res)
	var wants_game: bool = probe.has_method("needs_game_process") and bool(probe.needs_game_process())
	var skip := _skip_reason(mode, wants_game)
	if skip != "":
		acc["skipped"].append({case = "<inline>", reason = skip})
		return _summary(acc, "<inline>", mode, _format(0, 0, [], acc["skipped"], [], mode))
	await _run_one_case({label = "<inline>", script = res, methods = methods}, acc, deadline, methods.size(), logger)
	PerfTool.flush_history()
	var text := _format(int(acc["total"]), int(acc["failed"]), acc["failures"], acc["skipped"], acc["overruns"], mode)
	return _summary(acc, "<inline>", mode, text)

static func _new_acc() -> Dictionary:
	return {"total": 0, "failed": 0, "failures": [], "cases": [], "methods": [], "skipped": [], "slow": [],
		"overruns": [], "aborted": false, "aborted_reason": ""}


# ── 时钟加速 ─────────────────────────────────────────────────────────────────
#
# 加速的**唯一施加点**。用例只在 `TestCase.speed_boost()` 里声明倍率，这里负责：
#   ① 三个值同乘 —— time_scale / physics_ticks_per_second / max_physics_steps_per_frame。
#      只提 time_scale 会让每帧推进的游戏时间变成 mult 倍，短动画只剩两三帧，
#      状态机追不上（实测："关完仍是 closing")。
#   ② 每例重新施加 —— 上一例收尾的 ResetTool.all() → TimeTool.reset() 会把三个值
#      全打回默认，只在文件开头设一次的话，**只有第一例真的快**。
#   ③ 用 DiagnosticsTool 校验它确实生效 —— 加速失败要报错，不能静默慢跑。
#
# physics_ticks 取 base×mult 保证每物理帧的 game delta 不变；max_steps 取 2×mult
# （60fps 下每帧只需 mult 步，留一倍余量）。压小是刻意的：给 ticks/5 那样的余量会让
# 每帧多跑十几步、帧率掉到 18fps，同一用例墙钟反而从 4.5s 涨到 6.2s。

## 加速期间自动打开诊断窗口：校验需要"游戏时间 ÷ 墙钟"这个比值，
## 而它只在 DiagnosticsTool 的窗口里有。关的状态记下来，跑完还原。
static var _diag_was_enabled := false

static func _apply_boost(mult: float) -> void:
	if mult <= 1.0:
		return
	var base_ticks := int(ProjectSettings.get_setting("physics/common/physics_ticks_per_second", 60))
	Engine.time_scale = mult
	Engine.physics_ticks_per_second = roundi(base_ticks * mult)
	# **不动 max_physics_steps_per_frame**（保持项目默认）。抬它曾让每帧多跑十几步：
	# 帧率掉到 18fps、墙钟反涨，还让门/旋钮这类跟着物理推进的动画出现竞态
	# （实测 test_car_interact 两轮各挂一条不同的动画断言）。
	# 加速的收益来自 time_scale 与节拍同乘，不需要这个每帧上限。
	_diag_was_enabled = DiagnosticsTool.enabled
	DiagnosticsTool.enabled = true


static func _restore_boost(mult: float) -> void:
	if mult <= 1.0:
		return
	Engine.time_scale = 1.0
	Engine.physics_ticks_per_second = int(
			ProjectSettings.get_setting("physics/common/physics_ticks_per_second", 60))
	DiagnosticsTool.enabled = _diag_was_enabled


## 加速到底还在不在：**查 Engine.time_scale 本身**，不查比例。
##
## 早先这里用"游戏时间 ÷ 墙钟"对比声明倍率，是错的：这个比值受帧成本和机器负载影响
## （同一份代码在空载机上是 3.9，满载上是 2.1），拿它做判据只会制造误报。
## 能确定性判定的是"声明值有没有被谁打回去"—— 那才是真出问题的形态：
## 用例中途建场景会走到 `TimeTool.reset()`，把 time_scale 直接写成 1.0。
## 比例只作为参考值打出来（`--profile`），不参与判定。
static func _check_boost_effective(mult: float, mname: String, acc: Dictionary) -> void:
	if mult <= 1.0:
		return
	if is_equal_approx(Engine.time_scale, mult):
		return
	acc["failures"].append("%s: 声明了 %.0fx 加速，但用例体结束时 time_scale=%.2f（有谁把它复位了）" % [
		mname, mult, Engine.time_scale])


## item = {label, script, methods}; 结果累积进 acc(不返回)
static func _run_one_case(item: Dictionary, acc: Dictionary, deadline: int, planned: int, logger: Object) -> void:
	# 无类型标注(鸭子式): 规避跨编译代次时类型化赋值静默失败的坑
	var inst = (item["script"] as Script).new()
	var label := str(item["label"])
	if inst == null:
		acc["failures"].append("%s: 用例类无法实例化" % label)
		acc["failed"] = int(acc["failed"]) + 1
		return
	var case_started_at := Time.get_ticks_msec()
	# 用例级结论不能只看 inst._failures: 运行期错误不走 _fail, 只看它会让该用例显示 ok=true
	var case_failed := false
	for mname in item["methods"]:
		# 取消请求在用例边界生效: 协程无法中途掐断, 但至少不再启动新的用例方法
		if JobTool.is_cancelled():
			acc["failures"].append("%s: 已取消(用户请求)" % label)
			acc["failed"] = int(acc["failed"]) + 1
			acc["aborted"] = true
			return
		var remaining := deadline - Time.get_ticks_msec()
		if remaining <= 0:
			acc["aborted"] = true
			acc["aborted_reason"] = "本轮硬超时(%s)已到: 已完成 %d/%d 个方法, 其余未执行。调 %s 可放宽。" % [
				PerfTool.fmt_ms(float(hard_timeout_ms())), int(acc["total"]), planned, HARD_TIMEOUT_SETTING]
			return
		acc["total"] = int(acc["total"]) + 1
		_progress("→ %s › %s" % [label, mname])
		# 总数已知 ⇒ job 层的百分比进度与 ETA 才生效
		JobTool.report(int(acc["total"]), planned, "%s › %s" % [label, mname])
		inst._current_method = mname
		var before: int = inst._failures.size()
		var started_at := Time.get_ticks_msec()
		var started_us := PerfTool.now_us()
		var err_cursor: int = logger.get_error_cursor() if logger != null and logger.has_method("get_error_cursor") else -1
		# 时钟加速由运行器统一施加(用例只声明 `speed_boost()`)。**必须每例施加**:
		# 上一个用例收尾时的 ResetTool.all() → TimeTool.reset() 会把 time_scale /
		# physics_ticks_per_second / max_physics_steps_per_frame 全打回默认。
		var boost := float(inst.speed_boost_for(mname)) if inst.has_method("speed_boost_for") else 1.0
		_apply_boost(boost)
		# `--profile` 打开时给每条用例开一个诊断窗口: 墙钟 / 游戏时间 / 帧数 / 物理步数。
		var _diag := DiagnosticsTool.begin("%s › %s" % [label, mname])
		var err: String = await _run_one(inst, mname, remaining, _make_heartbeat("%s › %s" % [label, mname], started_at))
		DiagnosticsTool.end(_diag)
		_check_boost_effective(boost, mname, acc)
		_restore_boost(boost)
		# 用例体耗时单独留给基线: 基线要的是"这个方法有多重",
		# 混进收尾开销会让基线随"上一次积了多少垃圾"漂移。
		var body_ms := Time.get_ticks_msec() - started_at
		var perf_key := _perf_key(label, mname)
		# 基线用微秒: 大量用例是亚毫秒的, 取整到毫秒会全变成 0, 基线永远建不起来。
		#
		# 本进程首轮吃冷缓存所以不记; 但跑批子进程(带 --report=)永远只跑一轮,
		# 它那一轮就是唯一一轮, 必须记 —— 否则历史一条都留不下, 分箱只能拿文件
		# 字节数猜权重, 并行墙钟被最慢那批拖住。冷缓存的影响由 EMA(alpha 0.3) 自然衰减。
		var is_batch_child := not _external_report_path.is_empty()
		if _runs_this_process > 1 or is_batch_child:
			PerfTool.record(perf_key, PerfTool.to_ms(PerfTool.now_us() - started_us))
		## 兜底收尾：不论成败都跑。
		await _run_cleanup(inst, maxi(1000, remaining - body_ms))
		# elapsed 用墙钟且包含收尾: cleanup 里常干重活(释放场景/断线程/等资源),
		# 若在收尾前定格, max_duration_ms 与 overruns 都看不到收尾成本, 慢用例会漏报。
		var elapsed := Time.get_ticks_msec() - started_at
		## 用例体内的引擎报错(调错方法/空引用)只打一行日志、不进 _failures ⇒ 测试会"假通过"。
		var runtime_errors := _runtime_errors_since(logger, err_cursor)
		## 用例间复位会话级静态状态：漏清会让下一个用例读到上一个的残留
		ResetTool.all()
		var limit := int(inst.max_duration_ms())
		# 逐用例耗时进报告: 并行模式的子进程 stdout 不转发, 没有这条就只能退回"一个文件一个进程"跑。
		acc["methods"].append({"file": label, "method": mname, "elapsed_ms": elapsed, "body_ms": body_ms})
		if limit > 0 and elapsed > limit:
			## suggested_max_ms: 取"本次实测"与"历史基线×1.5"的较大者 —— 只看单次会被一次抖动带偏。
			acc["overruns"].append({
				case = label, method = mname,
				elapsed_ms = elapsed, max_ms = limit,
				suggested_max_ms = maxi(int(ceil(float(elapsed) / 1000.0)) * 1000, PerfTool.suggest_ms(perf_key)),
			})
		var new_failures: Array = inst._failures.slice(before)
		if err != "":
			new_failures.append("%s: %s" % [mname, err])
		for i in mini(runtime_errors.size(), 3):
			new_failures.append("%s: 运行期错误 %s" % [mname, str(runtime_errors[i])])
		if runtime_errors.size() > 3:
			new_failures.append("%s: 另有 %d 条运行期错误(见 get_logs kind=error)" % [mname, runtime_errors.size() - 3])
		if not new_failures.is_empty():
			case_failed = true
			acc["failed"] = int(acc["failed"]) + 1
			for f in new_failures:
				acc["failures"].append("%s | %s" % [label, str(f)])
		_progress("%s %s" % ["通过" if new_failures.is_empty() else "失败", _fmt_ms(elapsed)])
		# 硬超时: 该方法的协程仍在后台跑(引擎无法掐死), 继续跑后续只会互相污染 ⇒ 立即中止。
		if err != "":
			acc["aborted"] = true
			acc["cases"].append({"case": label, "ok": false, "elapsed_ms": Time.get_ticks_msec() - case_started_at, "failures": inst._failures.duplicate()})
			return
	var case_elapsed := Time.get_ticks_msec() - case_started_at
	if case_failed:
		acc["cases"].append({"case": label, "ok": false, "elapsed_ms": case_elapsed, "failures": inst._failures.duplicate()})
	else:
		acc["cases"].append({"case": label, "ok": true, "elapsed_ms": case_elapsed})

## 0 个可执行用例: 选择器打错 / 全被跳过 / 全被解析失败
static func _no_case_summary(acc: Dictionary, script_label: String, mode: String) -> Dictionary:
	if int(acc["failed"]) == 0:
		var slow: Array = acc.get("slow", [])
		if not slow.is_empty():
			# 全被慢用例过滤掉 ≠ 选择器打错: 直接说该用什么选择器, 别让人去翻脚本名。
			acc["failures"].append("没有可执行的快用例（选择器 '%s'，模式 %s）—— 跳过 %d 个慢用例, 用 script=\"slow\" 或 \"all\" 运行" % [
				script_label, mode, slow.size()])
		else:
			acc["failures"].append("没有可执行的测试用例（选择器 '%s'，模式 %s）—— 检查脚本名/进程模式/解析错误" % [
				script_label, mode])
		acc["failed"] = 1
	acc["total"] = maxi(int(acc["total"]), 1)
	PerfTool.flush_history()
	var text := _format(int(acc["total"]), int(acc["failed"]), acc["failures"], acc["skipped"], acc["overruns"], mode)
	return _summary(acc, script_label, mode, text)

static func _summary(acc: Dictionary, script_label: String, mode: String, text: String) -> Dictionary:
	var total := int(acc["total"])
	var failed := int(acc["failed"])
	return {
		"total": total,
		"passed": total - failed,
		"failed": failed,
		"failures": acc["failures"],
		"cases": acc["cases"],
		"methods": acc.get("methods", []),
		"skipped": acc["skipped"],
		"slow_skipped": acc.get("slow", []),
		"aborted_reason": acc.get("aborted_reason", ""),
		"overruns": acc["overruns"],
		"aborted": bool(acc.get("aborted", false)),
		"freshness_warnings": acc.get("freshness_warnings", []),
		"mode": mode,
		"script": script_label,
		"text": text,
	}

## 供 MCP process=both 使用
static func merge_summaries(parts: Array, script_label: String) -> Dictionary:
	var total := 0
	var failed := 0
	var aborted := false
	var failures: Array = []
	var cases: Array = []
	var methods: Array = []
	var overruns: Array = []
	var ran := {}
	var skip_seen := {}
	var elapsed_ms := 0
	var estimated_ms := 0
	for p in parts:
		var d: Dictionary = p
		total += int(d.get("total", 0))
		failed += int(d.get("failed", 0))
		elapsed_ms += int(d.get("elapsed_ms", 0))
		estimated_ms += int(d.get("estimated_ms", 0))
		aborted = aborted or bool(d.get("aborted", false))
		failures.append_array(d.get("failures", []))
		overruns.append_array(d.get("overruns", []))
		methods.append_array(d.get("methods", []))
		for c in d.get("cases", []):
			cases.append(c)
			ran[str(c.get("case", ""))] = true
		for s in d.get("skipped", []):
			var key := str(s.get("case", ""))
			if not skip_seen.has(key):
				skip_seen[key] = {entry = s, hits = 0}
			skip_seen[key]["hits"] = int(skip_seen[key]["hits"]) + 1
	var skipped: Array = []
	for key in skip_seen:
		if not ran.has(key) and int(skip_seen[key]["hits"]) >= parts.size():
			skipped.append(skip_seen[key]["entry"])
	var merged := {
		"total": total, "passed": total - failed, "failed": failed,
		"failures": failures, "cases": cases, "methods": methods, "skipped": skipped,
		"overruns": overruns, "aborted": aborted,
		"elapsed_ms": elapsed_ms, "estimated_ms": estimated_ms,
		"mode": MODE_BOTH, "script": script_label,
	}
	merged["text"] = render_text(merged)
	return merged

static func render_text(summary: Dictionary) -> String:
	return _format(int(summary.get("total", 0)), int(summary.get("failed", 0)),
		summary.get("failures", []), summary.get("skipped", []), summary.get("overruns", []),
		str(summary.get("mode", MODE_EDITOR)), summary.get("not_run", []))

## 早退结果: 选择器无匹配 / 内联编译失败, 走失败摘要而不是执行流程
static func _error_result(msg: String, script_label: String, mode: String) -> Dictionary:
	return {
		"total": 0, "passed": 0, "failed": 1, "failures": [msg],
		"cases": [], "skipped": [], "overruns": [], "aborted": false,
		"elapsed_ms": 0, "estimated_ms": 0,
		"mode": mode, "script": script_label,
		"text": "测试结果[v2|%s]: %s" % [_mode_label(mode), msg],
	}

## 选择器 → 慢用例过滤口径(纯函数, 便于用例钉住): 空/fast→exclude / slow→only / 其它→include。
## 显式点名必须是 include: 默认 exclude 时 script="test_game_replay" 会被静默挡掉,
## 实际跑的是同名前缀的 *_env* 脚本 —— 最容易骗过人的假通过。
static func slow_filter_of(selector: String) -> String:
	var lowered := selector.strip_edges().to_lower()
	if lowered == "" or lowered == SELECTOR_FAST:
		return "exclude"
	if lowered == SELECTOR_SLOW:
		return "only"
	return "include"


## "" = 照跑, 否则返回"被慢用例过滤跳过"的原因(纯函数, 便于用例直接钉住)。
## filter: exclude = 只跑快用例 / only = 只跑慢用例 / include = 全跑。
static func slow_skip_reason(is_slow: bool, filter: String) -> String:
	if is_slow and filter == "exclude":
		return "慢用例(分钟级): 默认 fast 跳过, 用 script=\"slow\" 或 \"all\" 显式运行"
	return ""


## headless 子进程由 run_headless 用 --report 写(带退出码/引擎版本); 这里补游戏进程 /
## in_process 那份 JSON(user://mcp_test_runs/<pid>_<mode>/, 与子进程同一套目录与保留策略)。
static var _external_report_path := ""

static func set_report_path(path: String) -> void:
	_external_report_path = path


static func persist_report(summary: Dictionary, mode: String) -> String:
	if not _external_report_path.is_empty():
		return ""
	var dir: String = TestProcessTool.work_dir()
	TestProcessTool.prune(dir)
	var stamp := "%d_%d" % [int(Time.get_unix_time_from_system()), Time.get_ticks_usec() % 1000000]
	var path := dir.path_join("report_%s.json" % stamp)
	var payload := {
		"mode": mode, "in_process": true, "script": str(summary.get("script", "")),
		"finished_at": int(Time.get_unix_time_from_system()),
		"summary": summary,
	}
	var json := JSON.stringify(payload, "  ")
	if json.is_empty():
		# summary 里混进非 JSON 安全值时退化为只报文案, 别让报告整个丢掉
		json = JSON.stringify({"mode": mode, "text": str(summary.get("text", "")), "in_process": true}, "  ")
	var handle := FileAccess.open(path, FileAccess.WRITE)
	if handle == null:
		return ""
	handle.store_string(json)
	handle.close()
	return path


## 不该跑时返回原因(同一句话直接进结果文本), 否则空串
static func _skip_reason(mode: String, wants_game: bool) -> String:
	match mode:
		MODE_EDITOR:
			return "需要游戏进程" if wants_game else ""
		MODE_GAME:
			return "" if wants_game else "只在游戏进程模式运行"
		_:
			return ""

## 按名排序, 保证执行顺序稳定
static func _test_methods(script: Script) -> Array:
	var methods: Array = []
	for mi in script.get_script_method_list():
		var mname := str(mi.get("name", ""))
		if mname.begins_with("test_"):
			methods.append(mname)
	methods.sort()
	return methods

## 超时返回错误文案, 否则空串; 最多等 timeout_ms 毫秒
static func _run_one(inst: TestCase, method_name: String, timeout_ms: int, on_tick := Callable()) -> String:
	var done := await AsyncTool.await_coroutine(inst.call(method_name), timeout_ms, on_tick)
	return "" if done else "超过硬超时(该用例/方法未在剩余时限内结束)"

## 自 cursor 起新增的引擎报错(去重 + 带定位)。
static func _runtime_errors_since(logger: Object, cursor: int) -> Array:
	if logger == null or cursor < 0 or not logger.has_method("take_errors_since"):
		return []
	var entries: Array = logger.take_errors_since(cursor).get("entries", [])
	var out: Array = []
	var seen := {}
	for e in entries:
		if not (e is Dictionary):
			continue
		# warning 与 printerr 是噪音(用例常故意制造 warning), 只留真正的 error
		var etype := str((e as Dictionary).get("type", "error"))
		if etype == "warning" or etype == "stderr":
			continue
		var msg := str((e as Dictionary).get("message", "")).strip_edges()
		if msg.is_empty() or seen.has(msg):
			continue
		seen[msg] = true
		out.append("%s @%s:%s" % [msg, str(e.get("file", "?")), str(e.get("line", "?"))])
	return out

## 等待内核每帧调一次, 这里按 HEARTBEAT_MS 节流成"每 15s 一行"
static func _make_heartbeat(label: String, started_at: int) -> Callable:
	var box := {last = started_at}
	return func() -> void:
		var now := Time.get_ticks_msec()
		# 心跳顺带喂 job 层"还活着": 一个方法跑 9 分钟不推进度, 只有心跳能证明它没挂死。
		JobTool.touch()
		if now - int(box.last) < HEARTBEAT_MS:
			return
		box.last = now
		## 心跳顺带报 ETA: 长用例最需要的不是"还在跑", 而是"还要多久"
		var eta := str(JobTool.status().get("eta_text", ""))
		var tail := "" if eta.is_empty() or eta == "未知" else ", 预计还需 %s" % eta
		_progress("… %s 仍在运行 (%s%s)" % [label, _fmt_ms(now - started_at), tail])

## 必须带时限: 钩子漏写 await 或自身卡住会挂住整个 run_all
static func _run_cleanup(inst: TestCase, timeout_ms: int) -> void:
	await AsyncTool.await_coroutine(inst.call("cleanup"), timeout_ms)


## 文件级收尾: 用哪个实例调 cleanup_file() 都一样(它只碰脚本级/场景级的共享夹具)。
## 释放后必须推一帧: queue_free 只排队, 不推帧节点还挂在树上,
## 下一个文件启动时会看到一个"已经没人认领的世界"。
static func _run_cleanup_file(plan: Array, deadline: int) -> void:
	if plan.is_empty():
		return
	var inst = null
	for item in plan:
		inst = (item["script"] as Script).new()
		break
	if inst == null:
		return
	var remain := maxi(3000, deadline - Time.get_ticks_msec())
	await AsyncTool.await_coroutine(inst.call("cleanup_file"), remain)
	var tree := Engine.get_main_loop() as SceneTree
	if tree != null:
		await tree.process_frame

static func _collect_cases(base: String, out: Array) -> void:
	var dir := DirAccess.open(base)
	if dir == null:
		return
	dir.list_dir_begin()
	var name := dir.get_next()
	while name != "":
		var full := base.path_join(name)
		if dir.current_is_dir() and not name.begins_with("."):
			_collect_cases(full, out)
		elif name.ends_with(".gd") and name.begins_with("test_"):
			out.append(full)
		name = dir.get_next()
	dir.list_dir_end()

## 供并行执行器用: 目录遍历口径必须与 run_all 一致
static func collect_test_scripts(base: String, out: Array) -> void:
	_collect_cases(base, out)

## 没有进度就分不清"还在跑"还是"卡死"
static func _progress(msg: String) -> void:
	print("[测试] %s" % msg)

static func _fmt_ms(ms: int) -> String:
	return PerfTool.fmt_ms(float(ms))

static func _mode_label(mode: String) -> String:
	match mode:
		MODE_EDITOR:
			return "编辑器/进程无关"
		MODE_GAME:
			return "游戏进程"
		MODE_BOTH:
			return "全量(编辑器+游戏)"
		_:
			return mode

static func _format(total: int, failed: int, failures: Array, skipped: Array, overruns: Array, mode: String, not_run: Array = []) -> String:
	var lines: Array = []
	lines.append("测试结果[v2|%s]: %d 项, 通过 %d, 失败 %d, 跳过 %d" % [
		_mode_label(mode), total, total - failed, failed, skipped.size()])
	if not failures.is_empty():
		lines.append("--- 失败明细 ---")
		for f in failures:
			lines.append("  FAIL %s" % str(f))
	if not not_run.is_empty():
		## 中止不是失败: 那些方法一次都没执行过, 混进 FAIL 会让人去查没跑过的代码。
		lines.append("--- 本轮中止(未执行, 不算失败) ---")
		for n in not_run:
			lines.append("  NOT RUN %d 个方法 —— %s" % [int((n as Dictionary).get("count", 0)), str((n as Dictionary).get("reason", ""))])
	if not overruns.is_empty():
		lines.append("--- 超过声明上限(仅提示, 不算失败) ---")
		for o in overruns:
			lines.append("  SLOW %s::%s 用时 %dms > max_duration_ms %dms —— 建议把该脚本的 max_duration_ms 调到 >= %dms" % [
				str(o.get("case", "")), str(o.get("method", "")), int(o.get("elapsed_ms", 0)),
				int(o.get("max_ms", 0)), int(o.get("suggested_max_ms", 0))])
	if not skipped.is_empty():
		lines.append("--- 跳过(需在对应进程运行) ---")
		for s in skipped:
			lines.append("  SKIP %s (%s) —— 改用 %s" % [
				str(s.get("case", "")), str(s.get("reason", "")), _next_tool(mode)])
	if failures.is_empty() and skipped.is_empty() and overruns.is_empty() and not_run.is_empty():
		lines.append("全部通过" if total > 0 else "未发现 test_ 用例(检查脚本是否定义了 test_ 开头的方法)")
	return "\n".join(lines)

## 被跳过的用例该去哪儿跑
static func _next_tool(mode: String) -> String:
	if mode == MODE_GAME:
		return "run_tests(process=editor)"
	if mode == MODE_BOTH:
		# 两段都跳过了它 ⇒ 不是进程归属问题(两边都不认), 得看该脚本自己
		return "检查该脚本 needs_game_process() 与依赖环境"
	return "run_tests(process=game)"
