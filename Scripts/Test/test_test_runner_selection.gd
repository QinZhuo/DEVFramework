extends TestCase

## 运行器「慢用例选择 + 硬超时中止」口径的回归。
##
## 为什么锁: ①慢用例能占掉一次全量八成时间, 默认(fast)必须跳过它们(否则又回到「跑不完」);
## ②硬超时到点时, 没跑过的方法要记 not_run 而不是 FAIL —— 判失败会让人去查从没执行过的代码。

const TestRunner := preload("res://addons/DEVFramework/Test/TestRunner.gd")
const JobTool := preload("res://addons/DEVFramework/Core/Tool/JobTool.gd")


## 选择器 → 过滤口径: 显式点名必须 include(早先默认 exclude 时, 跑 test_game_replay 实际跑的是
## 同名前缀的 *_env*, 3 项 698ms 就"全绿"—— 假通过比失败更难发现)。
func test_selector_maps_to_filter() -> void:
	assert_eq(TestRunner.slow_filter_of(""), "exclude", "不传选择器 = 默认 fast, 只跑快用例")
	assert_eq(TestRunner.slow_filter_of("fast"), "exclude", "fast 只跑快用例")
	assert_eq(TestRunner.slow_filter_of("FAST"), "exclude", "选择器大小写不敏感")
	assert_eq(TestRunner.slow_filter_of("slow"), "only", "slow 只跑慢用例")
	assert_eq(TestRunner.slow_filter_of("all"), "include", "all = 快+慢全跑(不是\"全部快用例\")")
	assert_eq(TestRunner.slow_filter_of("test_game_replay"), "include", "显式点名必须照跑, 不能被慢用例过滤拦掉")
	assert_eq(TestRunner.slow_filter_of("cross,test_replay_matches"), "include", "逗号多选同理")


func test_slow_filter_semantics() -> void:
	assert_ne(TestRunner.slow_skip_reason(true, "exclude"), "", "fast(exclude) 必须跳过慢用例")
	assert_eq(TestRunner.slow_skip_reason(false, "exclude"), "", "快用例不受慢用例过滤影响")
	assert_eq(TestRunner.slow_skip_reason(true, "only"), "", "script=slow 时慢用例照跑")
	assert_eq(TestRunner.slow_skip_reason(true, "include"), "", "script=all 时慢用例照跑")


## 整轮硬超时必须与 job 判死解耦: 复用同一条常量正是「12 分钟全量永远跑不完」的根因。
func test_hard_timeout_is_its_own_setting() -> void:
	assert_ne(TestRunner.HARD_TIMEOUT_SETTING, JobTool.MAX_JOB_SETTING, "整轮硬超时与 job 判死必须是两个设置项")
	var sec := int(ProjectSettings.get_setting(TestRunner.HARD_TIMEOUT_SETTING, TestRunner.DEFAULT_HARD_TIMEOUT_SEC))
	var want := TestRunner.NO_LIMIT_MS if sec <= 0 else sec * 1000
	assert_eq(TestRunner.hard_timeout_ms(), want, "硬超时应直接由设置项决定")
	assert_true(TestRunner.hard_timeout_ms() > 0, "退化成 0 会让 deadline 落在过去, 一开跑就中止")


## 中止的呈现: 未执行的方法单独列, 不进 FAIL, 也不许说「全部通过」。
func test_abort_records_not_run_without_failure() -> void:
	var not_run := [{reason = "本轮硬超时已到", count = 35}]
	var text: String = TestRunner._format(89, 0, [], [], [], "game", not_run)
	assert_false(text.contains("FAIL"), "中止不能产生 FAIL 行(那些方法一次都没跑过)")
	assert_true(text.contains("NOT RUN"), "中止必须单独列出未执行数量")
	assert_false(text.contains("全部通过"), "有未执行就不算全部通过")
	var clean: String = TestRunner._format(1, 0, [], [], [], "game", [])
	assert_true(clean.contains("全部通过"), "没有未执行时才允许报全部通过")


## 原地跑(游戏进程 / in_process)自己落报告: job 一旦超时, 这是唯一能取回明细的地方。
func test_in_process_report_is_persisted() -> void:
	var saved: String = TestRunner._external_report_path
	TestRunner.set_report_path("")
	var path: String = TestRunner.persist_report({
		"script": "probe", "mode": "game", "total": 1, "passed": 1, "failed": 0, "text": "ok"}, "game")
	TestRunner.set_report_path(saved)
	assert_true(path != "" and FileAccess.file_exists(path), "原地跑必须落一份报告: %s" % path)
	if not FileAccess.file_exists(path):
		return
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	assert_true(parsed is Dictionary, "报告必须是可解析的 JSON")
	if parsed is Dictionary:
		var summary: Dictionary = (parsed as Dictionary).get("summary", {})
		assert_eq(int(summary.get("total", -1)), 1, "报告里应带完整 summary")
	DirAccess.remove_absolute(path)
