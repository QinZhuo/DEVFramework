extends TestCase

## job 判死口径的纯契约回归。
##
## 为什么必须锁: 原来只有一条「总时长 10 分钟」的硬线, 而 TestRunner 又把它当整轮硬超时复用,
## 结果 12 分钟的全量永远跑不完(还被报成用例失败)。现在改成「无进展判死 + 绝对兜底」两条线,
## 判据抽成了纯函数 timeout_reason(), 所以可以直接构造「过去某刻」的 job 钉住语义, 不必真等 5 分钟。

const JobTool := preload("res://addons/DEVFramework/Core/Tool/JobTool.gd")

## 用例会改进程级静态 job 表, 收尾必须还原(只在真的改过时还原, 否则会误清别人的 job)。
static var _saved_jobs := {}
static var _saved_active := ""
static var _touching := false


func cleanup() -> void:
	if not _touching:
		return
	JobTool._jobs = _saved_jobs.duplicate(true)
	JobTool._active = _saved_active
	_touching = false


## 造一个 job 记录: age=已跑多久, idle=距上次进展多久。
func _job(age_ms: int, idle_ms: int, reported := true) -> Dictionary:
	var now := Time.get_ticks_msec()
	return {"started_at": now - age_ms, "last_activity_at": now - idle_ms, "reported": reported}


func test_fresh_job_is_alive() -> void:
	assert_eq(JobTool.timeout_reason(_job(1000, 500)), "", "刚上报过进展的任务不该被判死")


## 无进展判死: 判据是「还动不动」, 不是「跑了多久」—— 这正是 12 分钟回放与挂死的分界。
func test_stall_rule_kills_silent_job() -> void:
	var stall := JobTool.stall_ms()
	if stall <= 0:
		return   # 这条线被关掉了, 无从断言
	assert_ne(JobTool.timeout_reason(_job(stall + 5000, stall + 5000)), "", "上报过进度但静默超过阈值应判死")
	assert_eq(JobTool.timeout_reason(_job(stall + 5000, 0)), "", "总时长超阈值但刚有进展 ⇒ 不能判死(长用例就是这形态)")


func test_unreported_job_is_not_stall_killed() -> void:
	var stall := JobTool.stall_ms()
	if stall <= 0:
		return
	assert_eq(JobTool.timeout_reason(_job(stall + 5000, stall + 5000, false)), "",
		"从没上报过进度的任务(构建/导出)不吃无进展判死, 只受绝对上限约束")


func test_absolute_cap_kills_even_active_job() -> void:
	var cap := JobTool.max_job_ms()
	if cap <= 0:
		return
	assert_ne(JobTool.timeout_reason(_job(cap + 5000, 0)), "", "总时长超过绝对上限必须判死, 哪怕刚有进展")


## 心跳是长用例的命: 一个方法跑 9 分钟不会推进进度, 只有 touch() 能证明它没挂死。
func test_touch_keeps_the_running_job_alive() -> void:
	var stall := JobTool.stall_ms()
	if stall <= 0:
		return
	_saved_jobs = JobTool._jobs.duplicate(true)
	_saved_active = JobTool._active
	_touching = true
	var now := Time.get_ticks_msec()
	JobTool._jobs = {"probe_touch": {"job_id": "probe_touch", "status": "running", "reported": true,
		"started_at": now, "last_activity_at": now - (stall + 60000), "progress": 1, "total": 2}}
	JobTool._active = "probe_touch"
	assert_ne(JobTool.timeout_reason(JobTool._jobs["probe_touch"]), "", "前提: 这个 job 已经静默超过阈值")
	JobTool.touch()
	assert_eq(JobTool.timeout_reason(JobTool._jobs["probe_touch"]), "", "touch() 之后必须重新算活着(心跳续命)")
	cleanup()
