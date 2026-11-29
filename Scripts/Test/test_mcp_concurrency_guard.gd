extends TestCase

## P0 的三道并发闸门(① 场景保存基线 / ⑤ project.godot 守卫 / ③ 调用方归属)的契约回归。
##
## 为什么值得单独锁: 这三处防护都是"**没有报错, 只有丢改动**"的类型 ——
##   ① 编辑器 save 是把内存整份写回, 磁盘被别人改过时它不看也不问, 直接覆盖;
##   ⑤ project.godot 同样是整份写, 改一个键就把别人的键抹掉;
##   ③ 没有归属时长任务/游戏可以被任何人取消, 表现是"我的测试莫名消失了"。
## 三条都不会抛异常、也不会让测试变红, 只能靠用例钉住。

const MCPEditorEnv := preload("res://addons/DEVFramework/MCP/MCPEditorEnv.gd")
const MCPFileTools := preload("res://addons/DEVFramework/MCP/MCPFileTools.gd")
const MCPResourceTools := preload("res://addons/DEVFramework/MCP/MCPResourceTools.gd")
const ProcessState := preload("res://addons/DEVFramework/MCP/MCPProcessState.gd")

## project.godot 的真实哈希(守卫要拿它做基线对照)。
static var _project_hash := ""
static var _saved_project_baseline := ""


## TestCase 只有 cleanup 钩子(没有 setup): 项目文件哈希与"原基线"要按需取。
## 守卫的基线是本进程静态状态, 必须记原值并在 cleanup 还原, 否则会污染后续用例与真实服务器。
func _prepare_project_state() -> void:
	if _project_hash.is_empty():
		_project_hash = MCPFileTools.content_hash(MCPResourceTools.PROJECT_FILE)
	_saved_project_baseline = ProcessState.project_baseline


func cleanup() -> void:
	ProcessState.project_baseline = _saved_project_baseline
	MCPEditorEnv.clear_scene_baselines()


## -- ① 场景基线: 记 / 读 / 忘 --
func test_scene_baseline_remember_and_forget() -> void:
	assert_eq(MCPEditorEnv.scene_baseline("res://A.tscn"), "", "没记过时应为空(证明不了冲突)")
	MCPEditorEnv.remember_scene_baseline("res://A.tscn", "sha256:aaa")
	assert_eq(MCPEditorEnv.scene_baseline("res://A.tscn"), "sha256:aaa", "记下后应能读回")
	MCPEditorEnv.remember_scene_baseline("  res://A.tscn  ", "sha256:bbb")
	assert_eq(MCPEditorEnv.scene_baseline("res://A.tscn"), "sha256:bbb", "路径应 strip 后覆盖同一项")
	MCPEditorEnv.remember_scene_baseline("", "sha256:ccc")
	assert_eq(MCPEditorEnv.scene_baseline(""), "", "空路径不该建基线")
	MCPEditorEnv.forget_scene_baseline("res://A.tscn")
	assert_eq(MCPEditorEnv.scene_baseline("res://A.tscn"), "", "forget 后应消失")


## -- ① 保存校验: 没有基线 = 放行(重启后第一次保存必然走到这里) --
func test_scene_save_guard_without_baseline_allows() -> void:
	assert_eq(MCPEditorEnv.scene_save_guard("res://A.tscn", "sha256:any", false), {}, "无基线时不能拦(否则编辑器重启后存不了盘)")


## -- ① 保存校验: 磁盘 hash 与基线相同 = 放行 --
func test_scene_save_guard_same_hash_allows() -> void:
	MCPEditorEnv.remember_scene_baseline("res://A.tscn", "sha256:same")
	assert_eq(MCPEditorEnv.scene_save_guard("res://A.tscn", "sha256:same", false), {}, "磁盘没变时应放行")


## -- ① 保存校验: 别人改过磁盘 = conflict, 且 force 能过 --
func test_scene_save_guard_mismatch_is_conflict() -> void:
	MCPEditorEnv.remember_scene_baseline("res://A.tscn", "sha256:old")
	var guard := MCPEditorEnv.scene_save_guard("res://A.tscn", "sha256:new", false)
	assert_false(guard.is_empty(), "磁盘被别人改过时必须拦")
	assert_eq(str(guard.get("error_category", "")), "conflict", "应归为 conflict")
	var sc: Dictionary = guard.get("structuredContent", {})
	assert_eq(str(sc.get("path", "")), "res://A.tscn", "应回是哪个文件")
	assert_eq(str(sc.get("expected_hash", "")), "sha256:old", "应回编辑器基线")
	assert_eq(str(sc.get("current_hash", "")), "sha256:new", "应回磁盘当前哈希")
	assert_false(bool(sc.get("saved", true)), "冲突时不能声称已保存")
	assert_eq(MCPEditorEnv.scene_save_guard("res://A.tscn", "sha256:new", true), {}, "force=true 应放行")
	assert_eq(MCPEditorEnv.scene_save_guard("res://A.tscn", "", false), {}, "拿不到当前哈希时不拦")


## -- ⑤ project.godot: 没有基线 = 放行 --
func test_project_guard_without_baseline_allows() -> void:
	_prepare_project_state()
	ProcessState.project_baseline = ""
	assert_eq(MCPResourceTools._project_write_guard({}), {}, "还没写过时不能拦(证明不了冲突)")
	assert_eq(MCPResourceTools._project_write_guard({"if_match": "*"}), {}, "if_match=* 且文件存在应放行")


## -- ⑤ 基线漂移(被别人整份重写) = conflict, 且一个字节都不写 --
func test_project_guard_drift_is_conflict() -> void:
	_prepare_project_state()
	assert_false(_project_hash.is_empty(), "project.godot 应存在")
	ProcessState.project_baseline = "sha256:stale"
	var guard := MCPResourceTools._project_write_guard({})
	assert_false(guard.is_empty(), "磁盘已被别人改过时必须拦")
	assert_eq(str(guard.get("error_category", "")), "conflict", "应归为 conflict")
	var sc: Dictionary = guard.get("structuredContent", {})
	assert_eq(str(sc.get("expected_hash", "")), "sha256:stale", "应回基线")
	assert_eq(str(sc.get("current_hash", "")), _project_hash, "应回磁盘当前哈希")
	assert_eq(int(sc.get("wrote_bytes", -1)), 0, "冲突时写入字节数必须为 0")
	assert_eq(MCPResourceTools._project_write_guard({"force": true}), {}, "force=true 应放行")


## -- ⑤ 显式 if_match 不成立 = conflict(优先级高于基线) --
func test_project_guard_if_match_mismatch_is_conflict() -> void:
	_prepare_project_state()
	ProcessState.project_baseline = _project_hash
	var guard := MCPResourceTools._project_write_guard({"if_match": "sha256:not-the-current-one"})
	assert_false(guard.is_empty(), "if_match 不成立时必须拦")
	assert_eq(str(guard.get("error_category", "")), "conflict", "应归为 conflict")
	assert_eq(MCPResourceTools._project_write_guard({"if_match": _project_hash}), {}, "if_match 命中且基线一致应放行")


## -- ①/⑤ 基线必须跨"域脚本重编译"存活(refresh_tools 会清 _mod_cache 重编译域) --
## 这是实测抓到的真 bug: 基线原先放在 MCPEditorEnv/MCPResourceTools 的 static var 里, 而 refresh_tools
## 每次重建都会生成**全新的 GDScript 对象**, 域自己的 static 随之归零 —— 表现是"刷新一下工具表,
## 保存守卫就悄悄失效"(不报错, 只是不再拦)。所以基线迁到 MCPProcessState(只经 preload 加载, 单一对象)。
## 这里用"手工重编译出的副本"等价模拟重建后的新副本, 钉住"换副本仍读得到同一条基线"。
func test_baselines_survive_domain_recompile() -> void:
	MCPEditorEnv.clear_scene_baselines()
	MCPEditorEnv.remember_scene_baseline("res://Durability.tscn", "sha256:keep")
	var copy := GDScript.new()
	copy.source_code = FileAccess.get_file_as_string("res://addons/DEVFramework/MCP/MCPEditorEnv.gd")
	assert_eq(copy.reload(), OK, "域脚本应能独立重编译(不声明 class_name)")
	assert_eq(str(copy.scene_baseline("res://Durability.tscn")), "sha256:keep",
		"重编译出的新副本必须读到同一条场景基线, 否则 refresh 会静默清空保存守卫")
	assert_eq(str(ProcessState.scene_baselines.get("res://Durability.tscn", "")), "sha256:keep",
		"基线应落在进程级模块里")
	_prepare_project_state()
	MCPResourceTools.seed_project_baseline()
	assert_eq(ProcessState.project_baseline, _project_hash, "project.godot 基线也应落在进程级模块里且等于磁盘哈希")


## -- ③ 归属判定: shared/空 = 未知, 不参与判定(宁可少拦不可误拦) --
func test_owners_differ_semantics() -> void:
	assert_false(JobTool.owners_differ("alice", "alice"), "同一人不等")
	assert_true(JobTool.owners_differ("alice", "bob"), "不同人应算不同")
	assert_false(JobTool.owners_differ("", "bob"), "空 = 未知身份, 不拦")
	assert_false(JobTool.owners_differ("alice", "shared"), "shared = 未知身份, 不拦")
	assert_false(JobTool.owners_differ("shared", "shared"), "两边都未知, 不拦")


## -- ③ job 归属: 起任务时记下 owner, 快照与列表都带出来 --
func test_job_owner_recorded_and_listed() -> void:
	var started: Dictionary = JobTool.start("owner:probe", _job_instant, "alice")
	if not bool(started.get("started_now", false)):
		# 单飞: 环境里已有一个 job 在跑 —— in_process=true 的 run_tests 就是这样(测试自己就在 job 里),
		# 此时不允许再起一个。仍然要验证"当前 job 的归属可读", 那正是取消校验的依据。
		assert_true(bool(started.get("already_running", false)), "忙碌快照应标记 already_running")
		assert_false(str(started.get("job_id", "")).is_empty(), "忙碌快照应带 job_id")
		assert_true(started.has("owner"), "忙碌快照也应带 owner 字段")
		return
	var id := str(started.get("job_id", ""))
	assert_eq(str(started.get("owner", "")), "alice", "启动快照应带 owner")
	assert_eq(str(JobTool.status(id).get("owner", "")), "alice", "状态查询应带 owner")
	assert_true(JobTool.owners_differ("bob", str(JobTool.status(id).get("owner", ""))), "别人应判定为不同归属")
	var listed := JobTool.list()
	var found := false
	for it in listed.get("items", []):
		var item: Dictionary = it
		if str(item.get("job_id", "")) == id:
			found = true
			assert_eq(str(item.get("owner", "")), "alice", "列表项也应带 owner")
	assert_true(found, "新 job 应出现在列表里")
	# 收尾: 这个 job 会占着"单飞"槽位, 不排空会挡住后面的用例。
	await JobTool.wait(id, 2000)


## -- ① 外部写盘后基线必须保持"旧": 否则闸门形同虚设 --
## 这是一条真踩过的坑: write_file 改了正被打开的场景后顺手把基线更新成了新 hash, 于是编辑器内存
## 明明是旧的, save 却认为"磁盘与内存一致", 照样整份覆盖 —— 闸门在最需要它的那一刻失效了。
func test_external_write_keeps_editor_baseline_stale() -> void:
	var path := "user://_test_guard_scene.tscn"
	var old_text := "[gd_scene format=3]\n\n[node name=\"A\" type=\"Node2D\"]\n"
	var new_text := "[gd_scene format=3]\n\n[node name=\"A\" type=\"Node2D\"]\n\n[node name=\"B\" type=\"Node2D\" parent=\".\"]\n"
	var first := MCPFileTools._handle_write_file({"path": path, "content": old_text})
	assert_false(bool(first.get("is_error", false)), "第一个写者应成功")
	var old_hash := str(first.get("structuredContent", {}).get("content_hash", ""))
	# 编辑器"打开"了它: 记下当时的磁盘 hash 作为基线
	MCPEditorEnv.remember_scene_baseline(path, old_hash)
	# 另一个调用方(或另一个工具)在编辑器不知情时改了磁盘
	var second := MCPFileTools._handle_write_file({"path": path, "content": new_text})
	assert_false(bool(second.get("is_error", false)), "第二个写者应成功")
	var sc: Dictionary = second.get("structuredContent", {})
	var new_hash := str(sc.get("content_hash", ""))
	assert_true(bool(sc.get("editor_copy_stale", true)), "改到被打开的场景时必须提示编辑器副本已旧")
	assert_eq(MCPEditorEnv.scene_baseline(path), old_hash, "基线不能跟着外部写入更新(它代表编辑器内存对应的磁盘内容)")
	var guard := MCPEditorEnv.scene_save_guard(path, new_hash, false)
	assert_false(guard.is_empty(), "此时编辑器保存必须被拦下")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))


## -- if_match 判定对外只有一个入口: 别的域(场景/设置)复用它, 不能各写一份 --
func test_if_match_satisfied_alias() -> void:
	assert_true(MCPFileTools.if_match_satisfied("*", "sha256:x"), "* 且存在 → 成立")
	assert_false(MCPFileTools.if_match_satisfied("*", ""), "* 且不存在 → 不成立")
	assert_true(MCPFileTools.if_match_satisfied("absent", ""), "absent 且不存在 → 成立")
	assert_true(MCPFileTools.if_match_satisfied("sha256:x", "sha256:x"), "同哈希 → 成立")
	assert_true(MCPFileTools.if_match_satisfied("x", "sha256:x"), "裸 hex 也应接受")
	assert_false(MCPFileTools.if_match_satisfied("sha256:y", "sha256:x"), "不同哈希 → 不成立")


## 立刻返回的 job 体(不需要 await: JobTool.start 刻意不是协程)。
func _job_instant() -> Dictionary:
	return {"done": true}
