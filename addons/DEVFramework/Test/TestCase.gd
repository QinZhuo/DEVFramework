class_name TestCase extends RefCounted

## 框架只提供断言基建, 具体用例由项目写在 Scripts/Test/ 下

var _failures: Array = []
var _current_method := ""

## 是否必须在游戏进程里跑(依赖项目单例/场景树/真实时间轴)
func needs_game_process() -> bool:
	return false


## 是否属于慢用例(分钟级: 整场回放/实战对拍这类)。默认(fast)只跑快用例, 慢的要显式点名:
## script="slow"(只跑慢) 或 "all"(快+慢全跑)。
## 慢用例能占掉一次全量八成时间, 撞上超时上限就变成"测试跑不完"的假故障。
func is_slow() -> bool:
	return false

func _fail(msg: String) -> void:
	_failures.append("%s: %s" % [_current_method, msg])

func assert_true(cond: bool, msg := "") -> void:
	if not cond:
		_fail(msg if msg != "" else "期望为 true")

func assert_false(cond: bool, msg := "") -> void:
	if cond:
		_fail(msg if msg != "" else "期望为 false")

func assert_eq(got, want, msg := "") -> void:
	if got != want:
		_fail("%s (got=%s want=%s)" % [msg if msg != "" else "值不相等", str(got), str(want)])

func assert_ne(got, not_want, msg := "") -> void:
	if got == not_want:
		_fail("%s (got=%s 不应等于 %s)" % [msg if msg != "" else "值不应相等", str(got), str(not_want)])

## 浮点/向量/Rect 的近似相等(引擎默认容差)
func assert_approx(got, want, msg := "") -> void:
	var ok: bool
	if got is float or got is int or want is float or want is int:
		ok = is_equal_approx(float(got), float(want))
	else:
		ok = got.is_equal_approx(want)
	if not ok:
		_fail("%s (got=%s want=%s)" % [msg if msg != "" else "值不近似相等", str(got), str(want)])

## 断言一段逻辑的耗时上限(毫秒)。
func assert_under_ms(limit_ms: float, action: Callable, msg := "") -> void:
	var ms := _measure_resolved(action)
	if ms > limit_ms:
		_fail("%s耗时 %s > 上限 %s" % [_prefix(msg), PerfTool.fmt_cost(ms), PerfTool.fmt_cost(limit_ms)])

## 测一段逻辑的耗时并写入历史基线(不判失败), 返回毫秒。
func measure_ms(key: String, action: Callable) -> float:
	var ms := _measure_resolved(action)
	PerfTool.record(key, ms)
	return ms

## 单次测量; 读数低于计时器分辨率时改用分组采样。
func _measure_resolved(action: Callable) -> float:
	var ms := PerfTool.measure(action)
	if ms >= PerfTool.to_ms(int(PerfTool.clock_resolution_us())) * 2.0:
		return ms
	return float(PerfTool.bench_auto(action, 20.0)["p50_ms"])

## 断言平均帧率下限(p50 反推的等效帧率, 比瞬时 fps 更能代表稳定性)。
func assert_fps_at_least(min_fps: float, frames := 120, warmup := 30, key := "") -> Dictionary:
	var r: Dictionary = await PerfTool.sample_frames(frames, warmup)
	if r.has("error"):
		_fail(str(r["error"]))
		return r
	if key != "":
		PerfTool.record(key, float(r.get("p50_ms", 0.0)))
	var fps := float(r.get("fps_p50", 0.0))
	if fps < min_fps:
		# 采样侧会带回 note(如在编辑器进程采样): 帧率低可能根本不是被测逻辑的问题
		var note := str(r.get("note", ""))
		_fail("帧率 %.1f < 下限 %.1f (1%% low %.1f, p95 帧时间 %.1fms, 卡顿 %d 次@%.1fms, 绘制 %d)%s" % [
			fps, min_fps, float(r.get("fps_1pct_low", 0.0)), float(r.get("p95_ms", 0.0)),
			int(r.get("stutter", 0)), float(r.get("stutter_ms", 0.0)), int(r.get("draw_calls", 0)),
			"" if note.is_empty() else " —— " + note])
	return r

func _prefix(msg: String) -> String:
	return "%s " % msg if msg != "" else ""

## 每条用例后都跑。
func cleanup() -> void:
	pass


## 文件级收尾钩子: 本脚本所有用例跑完后调一次(用例实例逐条新建, cleanup() 抓不到这一刻)。
## 用于"惰性单例"共享的重型夹具(如整个游戏场景, 起一次十几秒), 它不能放 cleanup() 里每条释放,
## 于是只能活到进程结束 —— 而同进程还要跑别的文件的用例, 残留世界会互相干扰。
## 约定: 共享夹具在这里释放; 默认空实现, 不共享东西的用例不用管。
func cleanup_file() -> void:
	pass

## 该用例**预期**的最长运行时间（毫秒）；<=0 表示不限。
func max_duration_ms() -> int:
	return 0


## 本文件要求的**时钟加速倍率**（1.0 = 不加速）。
##
## 声明在这里、由 `TestRunner` 施加并校验，而不是让用例自己 `Engine.time_scale = N`：
##   · 施加点只有一个，`ResetTool.all()`（每例后跑）把 time_scale 打回 1× 也不会再
##     出现"只有第一例被加速"这种哑巴亏（实测踩过：16 游戏秒的用例仍是 16.7 秒）；
##   · 三个值必须同乘（time_scale / physics_ticks_per_second / max_physics_steps_per_frame），
##     散在各处写必然漏一个；
##   · 运行器能用 DiagnosticsTool 量"游戏时间推进 ÷ 墙钟"，**加速没生效会直接报错**，
##     而不是让用例静默地慢跑。
##
## 谁不该返回 >1：断言真实帧率（`assert_fps_at_least`）、耗时上限（`assert_under_ms`）、
## 或依赖真实墙钟的音频用例 —— Godot 的 time_scale 不保证物理确定性，这类必须在 1×。
func speed_boost() -> float:
	return 1.0


## 单条用例的倍率覆盖。用例自己拨 `Engine.time_scale`（慢放抓中间态这类）时返回 1.0，
## 否则运行器的倍率会和它互相打架。
func speed_boost_for(_method: String) -> float:
	return speed_boost()
