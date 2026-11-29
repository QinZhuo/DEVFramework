extends TestCase

## C 部分的契约回归: 场景游标前置条件 + 长任务单飞。
##
## 为什么值得单独锁: 同一实例可能同时连着多个调用方(多 AI / 多子代理), 而"当前编辑场景"与"正在跑的长任务"
## 都是**进程级共享状态**。这两条约定一旦退化, 表现是"把别人的场景存了""把别人的测试结果当成自己的",
## 两种都不报错, 只能靠用例锁住。


## MCPEditorEnv 没有 class_name(域脚本一律靠 preload), 故这里显式预载。
const MCPEditorEnv := preload("res://addons/DEVFramework/MCP/MCPEditorEnv.gd")


## -- 场景游标: 不传 = 不拦; 不符 = conflict 且带 scene_current --
func test_scene_guard_without_expectation_is_noop() -> void:
	assert_eq(MCPEditorEnv.scene_guard(""), {}, "不传前置条件时不应拦截")


func test_scene_guard_mismatch_is_conflict() -> void:
	# headless 没有"当前编辑场景", 任何非空期望都对不上 —— 正好验证失败路径。
	var guard := MCPEditorEnv.scene_guard("res://Scenes/NotOpen.tscn")
	assert_false(guard.is_empty(), "场景不符时必须拦截")
	assert_eq(str(guard.get("error_category", "")), "conflict", "应归为 conflict")
	var sc: Variant = guard.get("structuredContent", {})
	assert_eq(str((sc as Dictionary).get("scene_current", "?")), "", "应回当前场景(此刻为空)")


func test_normalize_scene_path() -> void:
	assert_eq(MCPEditorEnv.normalize_scene_path(""), "", "空串保持空串")
	assert_eq(MCPEditorEnv.normalize_scene_path("res://A.tscn"), "res://A.tscn", "res:// 原样返回")
	assert_eq(MCPEditorEnv.normalize_scene_path("Scenes/A.tscn"), "res://Scenes/A.tscn", "裸路径补前缀")
	assert_eq(MCPEditorEnv.normalize_scene_path("  Scenes/A.tscn  "), "res://Scenes/A.tscn", "两侧空白应忽略")


## -- 长任务单飞: 默认不抢; 排队要用 start_or_queue ---
func test_job_second_start_is_not_started() -> void:
	# start 刻意不是协程(老调用点不必改写), 所以这里不写 await。
	var first: Dictionary = JobTool.start("shared:first", _job_one_frame)
	assert_true(bool(first.get("started_now", false)), "首个任务应真的启动")
	var second: Dictionary = JobTool.start("shared:second", _job_instant)
	assert_false(bool(second.get("started_now", true)), "已有任务时默认不启动, started_now 必须为 false")
	assert_true(bool(second.get("already_running", false)), "应标 already_running")
	assert_eq(str(second.get("key", "")), "shared:first", "返回的应是别人任务的快照")
	await JobTool.wait(str(first.get("job_id", "")), 3000)


func test_job_queue_starts_after_previous() -> void:
	var first: Dictionary = JobTool.start("queue:first", _job_two_frames)
	assert_true(bool(first.get("started_now", false)), "首个任务应真的启动")
	var queued: Dictionary = await JobTool.start_or_queue("queue:second", _job_instant, 5000)
	assert_true(bool(queued.get("started_now", false)), "排队等到空闲后应真的启动")
	assert_eq(str(queued.get("key", "")), "queue:second", "启动的必须是自己的任务")
	await JobTool.wait(str(queued.get("job_id", "")), 3000)


## -- 假任务: 让出若干帧, 保证第二个调用发生时前一个还在 running --
static func _job_one_frame() -> Dictionary:
	await Engine.get_main_loop().process_frame
	return {"ok": 1}


static func _job_two_frames() -> Dictionary:
	await Engine.get_main_loop().process_frame
	await Engine.get_main_loop().process_frame
	return {"ok": 2}


static func _job_instant() -> Dictionary:
	return {"ok": 3}
