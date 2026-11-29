extends TestCase

## ⑦ 事务化重建的纯函数契约: script_paths / domain_usable / generation。
##
## 为什么单独立文件: 这几条决定 refresh_tools 是"换表"还是"拒绝换表", 判错两个方向都难查:
##   判太松 → 坏脚本进注册流程, GDScript 无 try/catch, 中断后注册表只剩前半段(工具凭空消失);
##   判太严 → 好脚本被误杀, refresh 天天拒绝, 改代码永远不生效(已真实踩过: 用重编译源码当判据,
##   把声明 class_name 的 3 个脚本和"警告即错误"的 MCPUITools.gd 全部误判, 工具表直接空掉)。
## 所以这里锁的是"判据 = 有没有预期入口方法", 以及不依赖重编译。

const _BASE := "user://_test_registry_guard"
const MCPRegistryGuard := preload("res://addons/DEVFramework/MCP/MCPRegistryGuard.gd")


func cleanup() -> void:
	_remove_dir_recursive(_BASE)


## -- 清单: 只收 .gd, 额外路径去重后并入, 且排序稳定 --
func test_script_paths_only_gd_and_stable_order() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(_BASE + "/d"))
	_write(_BASE + "/d/b.gd", "extends RefCounted\n")
	_write(_BASE + "/d/a.gd", "extends RefCounted\n")
	_write(_BASE + "/d/notes.md", "# 不是脚本\n")
	var extra := [_BASE + "/d/a.gd", _BASE + "/outside.gd", "  "]
	var paths: Array = MCPRegistryGuard.script_paths(_BASE + "/d", extra)
	var names: Array = []
	for p in paths:
		names.append(str(p).get_file())
	assert_eq(names, ["a.gd", "b.gd", "outside.gd"], "只收 .gd, 额外路径并入选并去重; 空白项忽略")
	assert_eq(MCPRegistryGuard.script_paths(_BASE + "/d", extra), paths, "同一输入应给出同一顺序")


## -- 可用判据: 有预期 static 入口 = 可用; 缺方法 / 非脚本 / null 一律不可用 --
func test_domain_usable_by_entry_method() -> void:
	var ok := GDScript.new()
	ok.source_code = "static func register(add) -> void:\n\tpass\n\nstatic func tools() -> Array:\n\treturn []\n"
	assert_eq(ok.reload(), OK, "探针脚本应能编译")
	assert_true(MCPRegistryGuard.domain_usable(ok, "register"), "有 static register 应判可用")
	assert_true(MCPRegistryGuard.domain_usable(ok), "默认方法名就是 register")
	assert_true(MCPRegistryGuard.domain_usable(ok, "tools"), "tools 型域应判可用")
	assert_false(MCPRegistryGuard.domain_usable(ok, "spec"), "没有的方法必须判不可用(否则调用时会中断整轮注册)")
	assert_false(MCPRegistryGuard.domain_usable(null), "null 不可用")
	assert_false(MCPRegistryGuard.domain_usable({"a": 1}), "非脚本不可用")
	# 真实域脚本: 这条同时是"判据不会误伤好脚本"的回归(它声明了 class_name? 没有, 但会 preload 一堆)。
	var real: Variant = load("res://addons/DEVFramework/MCP/MCPFileTools.gd")
	assert_true(MCPRegistryGuard.domain_usable(real, "register"), "真实域脚本应判可用")
	assert_false(MCPRegistryGuard.domain_usable(real, "tools_really_missing"), "真实域脚本也不会凭空多出方法")


## -- 世代戳: 有前缀、稳定、内容变了会变 --
func test_generation_is_stable_and_changes() -> void:
	var a := _BASE + "/g1.gd"
	_write(a, "extends RefCounted\n")
	var gen1 := MCPRegistryGuard.generation([a])
	assert_true(gen1.begins_with(MCPRegistryGuard.GEN_PREFIX), "世代戳应带前缀, got=%s" % gen1)
	assert_eq(MCPRegistryGuard.generation([a]), gen1, "同一内容应给出同一世代戳")
	# 用"写更长内容"制造变化: 只靠 mtime 在同一秒内可能不变, 字节数一定会变。
	_write(a, "extends RefCounted\n\nstatic func noop() -> void:\n\tpass\n")
	assert_ne(MCPRegistryGuard.generation([a]), gen1, "内容变了世代戳必须变")
	assert_eq(MCPRegistryGuard.generation([]), "", "空清单不给世代戳(避免误报同一代)")


## -- 指纹: 同内容同值, 内容变则变(客户端判断"服务器侧到底换没换表"的唯一依据) --
func test_fingerprint_stable_and_changes() -> void:
	var defs := [{"name": "a", "schema": {"type": "object"}}, {"name": "b", "schema": {"type": "object"}}]
	var fp1 := MCPRegistryGuard.fingerprint(defs)
	assert_eq(fp1.length(), 8, "指纹是 8 位十六进制, got=%s" % fp1)
	assert_eq(MCPRegistryGuard.fingerprint(defs.duplicate(true)), fp1, "同内容必须同指纹")
	defs.append({"name": "c", "schema": {"type": "object"}})
	assert_ne(MCPRegistryGuard.fingerprint(defs), fp1, "工具表变了指纹必须变")
	assert_eq(MCPRegistryGuard.fingerprint([]), MCPRegistryGuard.fingerprint([]), "空表也要稳定")


## -- 快路径判定: 只有"磁盘世代 == 当前世代 + 表非空 + 没强制"才跳过重编译 --
func test_fast_path_decision() -> void:
	assert_true(MCPRegistryGuard.should_use_fast_path("gen-aaa", "gen-aaa", 52, false), "同世代且表非空 ⇒ 快路径")
	assert_false(MCPRegistryGuard.should_use_fast_path("gen-bbb", "gen-aaa", 52, false), "磁盘世代变了 ⇒ 必须重建")
	assert_false(MCPRegistryGuard.should_use_fast_path("gen-aaa", "gen-aaa", 52, true), "force=true 必须重建")
	assert_false(MCPRegistryGuard.should_use_fast_path("", "", 52, false), "没有世代戳(取不到磁盘)时宁可重建")
	assert_false(MCPRegistryGuard.should_use_fast_path("gen-aaa", "gen-aaa", 0, false), "空表不能走快路径(那等于永远不建表)")


## -- 世代戳必须抓得住"同一秒内的等长替换"(agent 最常见的改法) --
## 旧的 (字节数 + 修改秒) 近似在这里会给出同一个戳 ⇒ 快路径判定"磁盘没变" ⇒ refresh 静默不重建,
## 而响应看起来是成功的 —— 这就是最不该有的假绿。
func test_generation_detects_same_second_same_size_change() -> void:
	var a := _BASE + "/same_size.gd"
	_write(a, "extends RefCounted\n# aaa\n")
	var gen1 := MCPRegistryGuard.generation([a])
	# 等长替换, 且紧接着就写(同一秒内): 字节数不变、修改秒可能不变, 只有内容变了。
	_write(a, "extends RefCounted\n# bbb\n")
	var gen2 := MCPRegistryGuard.generation([a])
	assert_ne(gen2, gen1, "同秒等长替换也必须让世代戳变化, 否则快路径会静默跳过重建")
	# 摘要本身也要能区分(便于只比较单个脚本)。
	assert_ne(MCPRegistryGuard.digest(a), "0|", "存在的脚本摘要不应是空标记")


## -- 一次读盘的 hot_generation 必须与"先过滤再算"的结果一致 --
func test_hot_generation_equals_filtered_generation() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(_BASE + "/d3"))
	var hot := _BASE + "/d3/hot.gd"
	var infra := _BASE + "/d3/infra.gd"
	_write(hot, "extends RefCounted\n")
	_write(infra, "extends RefCounted\n\nclass_name _TestInfraProbe2\n")
	var all := [hot, infra]
	assert_eq(MCPRegistryGuard.hot_generation(all), MCPRegistryGuard.generation(MCPRegistryGuard.hot_swappable(all)),
		"合成一趟的结果必须与旧两趟完全一致(否则快路径与真实世代会漂移)")


## -- 可热换清单: 声明 class_name 的基建脚本不算(改了它们只能 restart_editor) --
func test_hot_swappable_excludes_class_name_scripts() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(_BASE + "/d2"))
	var hot := _BASE + "/d2/hot.gd"
	var infra := _BASE + "/d2/infra.gd"
	_write(hot, "extends RefCounted\n")
	_write(infra, "@tool\nextends RefCounted\n\nclass_name _TestInfraProbe\n")
	assert_false(MCPRegistryGuard.declares_class_name(hot), "普通脚本没有全局类名")
	assert_true(MCPRegistryGuard.declares_class_name(infra), "class_name 行必须被识别")
	var all := [hot, infra]
	var swap: Array = MCPRegistryGuard.hot_swappable(all)
	assert_eq(swap, [hot], "可热换清单只保留普通脚本")
	assert_eq(MCPRegistryGuard.unswappable(all), [infra], "不可热换清单只保留基建脚本")
	# 真实目录: MCPDevServer.gd 声明了 class_name, 永远不能热换 —— 它进世代戳就会造出"假绿"。
	var real: Array = MCPRegistryGuard.script_paths("res://addons/DEVFramework/MCP", [])
	var real_swap: Array = MCPRegistryGuard.hot_swappable(real)
	var real_hot := {}
	for p in real_swap:
		real_hot[str(p).get_file()] = true
	assert_false(real_hot.has("MCPDevServer.gd"), "MCPDevServer.gd 不能算可热换")
	assert_true(real_swap.size() < real.size(), "真实目录里必然有不可热换的脚本(否则这条判据没生效)")


func _write(path: String, text: String) -> void:
	var abs := ProjectSettings.globalize_path(path)
	DirAccess.make_dir_recursive_absolute(abs.get_base_dir())
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(text)
	f.close()


func _remove_dir_recursive(path: String) -> void:
	var abs := ProjectSettings.globalize_path(path)
	if not DirAccess.dir_exists_absolute(abs):
		return
	for f in DirAccess.get_files_at(abs):
		DirAccess.remove_absolute(abs.path_join(str(f)))
	for d in DirAccess.get_directories_at(abs):
		_remove_dir_recursive(path.path_join(str(d)))
	DirAccess.remove_absolute(abs)
