extends TestCase

## 零配置骨架的契约: 只要 addons/<插件>/Native/src 下有 .cpp, 构建脚本就能补齐
## .godot/gdextension_build/src/ 下的 CMakeLists 与 generated/*, 以及插件自己的 *.gdextension。
##
## 单独测渲染函数 + 临时目录落地(不碰真实工程), 因为这层一旦出错会写坏别人的仓库。

const SCAFFOLD := preload("res://addons/DEVFramework/Core/Editor/Generate/NativeScaffold.gd")
const PROBE_TOOL := preload("res://addons/DEVFramework/Core/Editor/Generate/GDExtensionProbeTool.gd")
const PROC := preload("res://addons/DEVFramework/Core/Editor/Generate/GDExtensionProcessTool.gd")
const PROBE := "user://scaffold_probe"
const REBUILD_GUARD := preload("res://addons/DEVFramework/Core/Editor/Generate/GDExtensionRebuild.gd")


## 自动注册: 扫到的类每个一条 GDREGISTER_CLASS, 入口符号 = <target>_library_init
func test_render_register_types() -> void:
	var classes := [
		{"name": "HelloNode", "header": "src/hello.h"},
		{"name": "OtherNode", "header": "src/hello.h"},   # 同一个头只 include 一次
	]
	var text: String = SCAFFOLD.render_register_types(classes, "probe", "4.7")
	assert_eq(text.count("#include \"src/hello.h\""), 1, "同一个头文件只 include 一次")
	assert_true(text.contains("GDREGISTER_CLASS(HelloNode);"), "应注册 HelloNode")
	assert_true(text.contains("GDREGISTER_CLASS(OtherNode);"), "应注册 OtherNode")
	assert_true(text.contains("probe_library_init"), "入口符号必须与 .gdextension 的 entry_symbol 对应")
	assert_true(text.contains("MODULE_INITIALIZATION_LEVEL_SCENE"), "初始化级别固定 SCENE")


## 生成的声明: entry_symbol 与产物键都要齐(否则引擎加载不到)
func test_render_gdextension() -> void:
	var text: String = SCAFFOLD.render_gdextension("probe")
	assert_true(text.contains("entry_symbol = \"probe_library_init\""), "入口符号")
	assert_true(text.contains("windows.release.x86_64"), "windows 键")
	assert_true(text.contains("macos.release"), "macos 键")
	assert_true(text.contains("linux.release.x86_64"), "linux 键")


## 扫描: 从源码里认出 GDCLASS 并找到它所在的头文件
func test_scan_gdclasses() -> void:
	_clean_probe()
	var abs := ProjectSettings.globalize_path(PROBE)
	DirAccess.make_dir_recursive_absolute(abs.path_join("src"))
	_write(abs.path_join("src/hello.h"), "class HelloNode : public Node {\n\tGDCLASS(HelloNode, Node)\n};\n")
	_write(abs.path_join("src/hello.cpp"), "#include \"hello.h\"\n")
	var sources: PackedStringArray = SCAFFOLD.scan_sources(abs)
	assert_eq(sources, PackedStringArray(["src/hello.cpp"]), "只收 .cpp/.cc")
	var classes: Array = SCAFFOLD.scan_gdclasses(abs, PackedStringArray(["src/hello.h"]))
	assert_eq(classes.size(), 1, "应认出 1 个类")
	assert_eq(String(classes[0]["name"]), "HelloNode", "类名")
	assert_eq(String(classes[0]["header"]), "src/hello.h", "头文件路径(供 include)")
	_clean_probe()


## 库名规则(与 godot-cpp 官方模板一致): 全平台统一 lib 前缀 + <名>.<平台>.<类型>.<架构>.<ext>。
## 这样 CMake/MinGW 的默认 SHLIBPREFIX 与规范名同前缀, 不需要 PREFIX "" 平台特例;
## 唯一硬约束是 规范名 与 .gdextension 的 [libraries] 一字不差(否则扩展静默加载失败)。
func test_library_name_prefix_per_platform() -> void:
	# EditorScript 只能在编辑器进程实例化；headless CI 跳过这一条（其余用例仍跑）。
	if not Engine.is_editor_hint():
		return
	var probe = PROBE_TOOL.new()
	var name: String = probe._canonical_file("probe", "release", "x86_64")
	assert_true(name.begins_with("lib"), "规范名应带 lib 前缀: %s" % name)
	assert_true(name.contains(".release.x86_64"), "应含 类型+架构: %s" % name)
	match probe._os_label():
		"windows":
			assert_true(name.ends_with(".dll"), "Windows 后缀: %s" % name)
		"macos":
			assert_true(name.ends_with(".dylib"), "macOS 后缀: %s" % name)
		"linux":
			assert_true(name.ends_with(".so"), "Linux 后缀: %s" % name)
	# 直出名(CMake 默认)与规范名同前缀, 部署才不需要靠改名兜底
	assert_true(probe._default_out_file("probe").begins_with("lib"), "CMake 直出名也应带 lib")
	# macOS universal 名字与平台无关
	var uni: String = probe._universal_file("probe", "release")
	assert_true(uni.begins_with("lib") and uni.contains(".macos."), "universal 名: %s" % uni)


## CMakeLists 多 target 解析: 每个 add_library 之后的 *_OUTPUT_DIRECTORY 归到它名下。
## 这是多插件部署的地基 —— 解析错就会把产物部署/清理到别的插件目录。
func test_parse_target_outputs_multi() -> void:
	var text := """
project(plugins LANGUAGES CXX)
add_library(alpha SHARED ${ALPHA_SOURCES})
target_link_libraries(alpha PRIVATE godot-cpp)
set_target_properties(alpha PROPERTIES
    LIBRARY_OUTPUT_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}/../addons/A/Native
    RUNTIME_OUTPUT_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}/../addons/A/Native)

add_library(beta SHARED ${BETA_SOURCES})
set_target_properties(beta PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}/../addons/B/Native)
"""
	var base := "C:/proj/gdextension"
	var out: Dictionary = PROBE_TOOL.parse_target_outputs(text, base)
	assert_eq(out.size(), 2, "应解析出两个 target 的输出目录")
	assert_eq(String(out.get("alpha", "")), "C:/proj/addons/A/Native", "alpha 的目录")
	assert_eq(String(out.get("beta", "")), "C:/proj/addons/B/Native", "beta 的目录(不能串到 alpha)")


## build 的插件选择: "all" 全建; 指定名字只留该 target(大小写不敏感); 名字不存在则空。
func test_filter_targets_by_plugin() -> void:
	var targets := [{"target": "dev"}, {"target": "voxelnative"}]
	assert_eq(PROC.filter_targets(targets, "all").size(), 2, "all = 全部")
	assert_eq(PROC.filter_targets(targets, "").size(), 2, "空串 = 全部")
	var one: Array = PROC.filter_targets(targets, "VOXELNATIVE")
	assert_eq(one.size(), 1, "按名字只留一个(大小写不敏感)")
	assert_eq(String(one[0]["target"]), "voxelnative", "留下的是被点名的那个")
	assert_eq(PROC.filter_targets(targets, "nope").size(), 0, "不存在的名字 → 空(调用方据此报错)")


## 单插件源清单: CMakeLists 不在项目资源树里, 所以必须用项目根绝对路径拼。
func test_render_plugin_sources() -> void:
	var text: String = SCAFFOLD.render_plugin_sources("probe", PackedStringArray(["a.cpp", "sub/b.cpp"]), "/addons/A/Native/src")
	assert_true(text.contains("set(PROBE_SOURCES"), "变量名必须是 <TARGET>_SOURCES")
	assert_true(text.contains("${DEV_PROJECT_ROOT}/addons/A/Native/src/a.cpp"), "用项目根绝对路径拼")
	assert_true(text.contains("sub/b.cpp"), "子目录也要覆盖")


## 自带入口(手写 register_types.cpp)时不能再挂生成的入口文件, 否则符号定义两次。
func test_render_cmake_multi_entry_switch() -> void:
	var p_own := [{"target": "own", "src_res": "/addons/O/Native/src", "native_res": "/addons/O/Native", "with_entry": false}]
	var text: String = SCAFFOLD.render_cmake_multi(p_own, "4.7", "D:/P")
	assert_false(text.contains("own_register_types.cpp"), "自带入口时不得引用生成的入口")
	assert_true(text.contains("add_library(own SHARED ${OWN_SOURCES})"), "只用源清单")
	var p_gen := [{"target": "gen", "src_res": "/addons/G/Native/src", "native_res": "/addons/G/Native"}]
	assert_true(SCAFFOLD.render_cmake_multi(p_gen, "4.7", "D:/P").contains("gen_register_types.cpp"), "默认应挂生成的入口")


## 骨架幂等 + 不覆盖手写文件。
func test_ensure_project_idempotent_and_respects_handwritten() -> void:
	_clean_probe()
	var abs := ProjectSettings.globalize_path(PROBE)
	var src := abs.path_join("addons/P/Native/src")
	DirAccess.make_dir_recursive_absolute(src)
	_write(src.path_join("p.h"), "class PNode : public Node {\n\tGDCLASS(PNode, Node)\n};\n")
	_write(src.path_join("p.cpp"), "#include \"p.h\"\n")
	_write(src.path_join("register_types.cpp"), "// 手写入口\n")
	var r1: Dictionary = SCAFFOLD.ensure_project(abs, "4.7", false)
	assert_true((r1.get("created", []) as Array).size() > 0, "首次应生成骨架")
	var r2: Dictionary = SCAFFOLD.ensure_project(abs, "4.7", false)
	assert_true((r2.get("created", []) as Array).is_empty(), "第二次运行不应再写任何文件(幂等)")
	assert_false(FileAccess.file_exists(abs.path_join(".godot/gdextension_build/src/generated/P_register_types.cpp")),
			"插件自带 register_types.cpp 时不应再生成入口")
	# 手写 CMakeLists(无生成标记) → **直接接管**(统一构建规则), 且**不再生成 .bak**
	var hand := "# my own build\nadd_library(P SHARED x)\n"
	_write(abs.path_join(".godot/gdextension_build/src/CMakeLists.txt"), hand)
	SCAFFOLD.ensure_project(abs, "4.7", false)
	assert_true(FileAccess.get_file_as_string(abs.path_join(".godot/gdextension_build/src/CMakeLists.txt")).contains("DEVFramework 生成"),
			"接管后应换成统一生成的构建文件")
	assert_false(FileAccess.file_exists(abs.path_join(".godot/gdextension_build/src/CMakeLists.handwritten.bak")),
			"不应再生成 .handwritten.bak 备份(版本库已有历史)")
	_clean_probe()


## 多插件: 一个 CMakeLists 里每插件一个 target, godot-cpp 只引入一次。
func test_render_cmake_multi() -> void:
	var plugins := [
		{"target": "alpha", "src_res": "/addons/A/Native/src", "native_res": "/addons/A/Native"},
		{"target": "beta", "src_res": "/addons/B/Native/src", "native_res": "/addons/B/Native"},
	]
	var text: String = SCAFFOLD.render_cmake_multi(plugins, "4.7", "D:/Proj")
	assert_eq(text.count("add_subdirectory"), 1, "godot-cpp 只能引入一次(共享构建树)")
	assert_true(text.contains("add_library(alpha SHARED"), "alpha 目标")
	assert_true(text.contains("add_library(beta SHARED"), "beta 目标")
	assert_true(text.contains("${DEV_PROJECT_ROOT}/addons/A/Native") and text.contains("${DEV_PROJECT_ROOT}/addons/B/Native"), "各插件产物目录")
	# 多扩展同进程: 必须隐藏非入口符号, 否则 godot-cpp 的 inline weak 符号互相抢占
	assert_true(text.contains("CMAKE_CXX_VISIBILITY_PRESET hidden"), "必须隐藏符号可见性")
	assert_true(text.contains("add_subdirectory"), "引入 godot-cpp")


## 跨插件同名 GDCLASS: 必须能提前判出(引擎报错很难定位)。
func test_find_class_conflicts() -> void:
	var plugins := [
		{"target": "alpha", "classes": [{"name": "SharedNode"}, {"name": "OnlyA"}]},
		{"target": "beta", "classes": [{"name": "SharedNode"}]},
	]
	var cs: Array = SCAFFOLD.find_class_conflicts(plugins)
	assert_eq(cs.size(), 1, "只应报出 1 个冲突类")
	assert_eq(String(cs[0]["name"]), "SharedNode", "冲突类名")
	assert_eq((cs[0]["targets"] as Array).size(), 2, "两个插件都声明了它")


## 多插件落地: 每个插件的源码留在自己目录, 构建区/生成物在项目根。
func test_ensure_project_multi_plugin() -> void:
	_clean_probe()
	var abs := ProjectSettings.globalize_path(PROBE)
	for side in [["A", "ANode"], ["B", "BNode"]]:
		var src := abs.path_join("addons").path_join(String(side[0])).path_join("Native").path_join("src")
		DirAccess.make_dir_recursive_absolute(src)
		_write(src.path_join("node.h"), "class %s : public Node {\n\tGDCLASS(%s, Node)\n};\n" % [side[1], side[1]])
		_write(src.path_join("node.cpp"), "#include \"node.h\"\n")

	var r: Dictionary = SCAFFOLD.ensure_project(abs, "4.7", false)
	var plugins: Array = r.get("plugins", [])
	assert_eq(plugins.size(), 2, "应发现 2 个原生插件")
	assert_eq((r.get("conflicts", []) as Array).size(), 0, "无同名类")

	var cmake := abs.path_join(".godot/gdextension_build/src/CMakeLists.txt")
	assert_true(FileAccess.file_exists(cmake), "项目级构建区应生成 CMakeLists")
	var text := FileAccess.get_file_as_string(cmake)
	assert_eq(text.count("add_subdirectory"), 1, "godot-cpp 只编一次")
	assert_eq(text.count("add_library("), 2, "两个插件两个 target")
	assert_true(FileAccess.file_exists(abs.path_join(".godot/gdextension_build/src/generated/A_sources.cmake")), "A 的源清单")
	assert_true(FileAccess.file_exists(abs.path_join(".godot/gdextension_build/src/generated/B_register_types.cpp")), "B 的注册表")
	assert_true(FileAccess.file_exists(abs.path_join("addons/A/Native/A.gdextension")), "A 的声明")
	# 插件源码不得被搬走
	assert_true(FileAccess.file_exists(abs.path_join("addons/A/Native/src/node.cpp")), "源码留在插件目录")

	# 再来一个重名类 → 冲突检测必须报出
	_write(abs.path_join("addons/B/Native/src/dup.h"), "class ANode : public Node {\n\tGDCLASS(ANode, Node)\n};\n")
	var r2: Dictionary = SCAFFOLD.ensure_project(abs, "4.7", false)
	assert_eq((r2.get("conflicts", []) as Array).size(), 1, "ANode 在两个插件里都有 → 冲突")
	_clean_probe()


## 构建互斥: 两道闸门(菜单 _run 与 build_now)必须看同一个 static 标志。
## 没有它时连点两次菜单会起两个 cmake 写同一个构建目录, 中途互相覆盖产物。
func test_build_guard_is_shared() -> void:
	assert_true("_running" in REBUILD_GUARD, "GDExtensionRebuild 必须有 _running 闸门")
	var prev: bool = REBUILD_GUARD._running
	REBUILD_GUARD._running = true
	var box: Dictionary = await REBUILD_GUARD.build_now(false, "devframework")
	REBUILD_GUARD._running = prev
	assert_false(bool(box.get("ok", true)), "闸门关着时 build_now 必须直接返回失败")
	assert_true(String(box.get("summary", "")).contains("已有"), "要说明已有构建在跑, 实际: %s" % box.get("summary", ""))


## 构建新鲜度必须看 generated/*_sources.cmake —— 增删一个 .cpp 只重写源清单,
## CMakeLists.txt 一个字节都不动, 只看它会漏判(删掉的代码会一直留在库里)。
## 新鲜度只看内容: 判据里不能出现任何时间戳/本项目缓存的存在性。
func test_freshness_is_content_based() -> void:
	var text: String = FileAccess.get_file_as_string("res://addons/DEVFramework/Core/Editor/Generate/GDExtensionDeployTool.gd")
	var fn_start := text.find("func _up_to_date")
	assert_true(fn_start >= 0, "必须存在 _up_to_date")
	var fn_end := text.find("\nfunc ", fn_start + 10)
	var body: String = text.substr(fn_start, fn_end - fn_start)
	assert_true(body.contains("GDExtensionStampTool.compute"), "_up_to_date 必须比内容指纹")
	assert_true(not body.contains("get_modified_time"), "_up_to_date 不能比 mtime: 拷贝/checkout 都会改它")
	assert_true(not body.contains("generated"), "_up_to_date 不该再枚举生成的配置(mtime 判据已废弃)")

## 指纹只由"内容"决定: 同一份源码 + 同一套编译参数, 在不同项目里必须算出同一个值。
## 这条用例的真实价值: 三个项目共用 junction 进来的同一份 C++ 时, 不该各编一遍。
func test_stamp_ignores_project_paths() -> void:
	var cmake_abs := "user://stamp_probe/CMakeLists.txt"
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("user://stamp_probe"))
	var proj := ProjectSettings.globalize_path("user://stamp_probe").replace("\\", "/").trim_suffix("/")
	var text := "".join([
		"cmake_minimum_required(VERSION 3.17)\n",
		"set(DEV_PROJECT_ROOT \"%s\" CACHE PATH \"r\")\n" % proj,
		"add_compile_options(-ffile-prefix-map=%s=/build)\n" % proj,
		"add_compile_options(-msse4.2 -mpopcnt)\n",
		"# ---- probe ----\n",
		"target_compile_options(probe PRIVATE -ffile-prefix-map=%s=/build)\n" % proj,
	])
	assert_true(FileTool.write_text(cmake_abs, text) == OK, "写测试用 CMakeLists")
	var flag: String = GDExtensionStampTool.flag_text(ProjectSettings.globalize_path(cmake_abs), "probe")
	assert_true(flag.contains("<PATH>"), "项目绝对路径必须被抹成占位符, 否则同一份代码在不同项目哈希不同")
	assert_true(not flag.contains(proj), "抹平后不应残留项目路径")
	assert_true(flag.contains("-msse4.2"), "真正的编译选项必须进指纹")
	assert_true(not flag.contains("DEV_PROJECT_ROOT"), "输出目录/项目根与产物内容无关, 不进指纹")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(cmake_abs))

## 增量正确性: 改一个字节就必须换指纹, 并据此触发重编。
func test_stamp_reacts_to_source_bytes() -> void:
	var dir := "user://stamp_src"
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
	var f := dir + "/a.cpp"
	FileTool.write_text(f, "int a() { return 1; }\n")
	var cmake_abs := "user://stamp_probe2/CMakeLists.txt"
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("user://stamp_probe2"))
	FileTool.write_text(cmake_abs, "add_compile_options(-O3)\n")
	var abs_src := ProjectSettings.globalize_path(dir)
	var abs_cmake := ProjectSettings.globalize_path(cmake_abs)
	var f1: String = GDExtensionStampTool.compute(abs_src, "t", abs_cmake)
	assert_true(f1 != "", "指纹必须算得出来")
	# 只改内容、不动文件名
	FileTool.write_text(f, "int a() { return 2; }\n")
	var f2: String = GDExtensionStampTool.compute(abs_src, "t", abs_cmake)
	assert_true(f1 != f2, "源码内容变化必须改变指纹")
	# 只改编译参数
	FileTool.write_text(cmake_abs, "add_compile_options(-O2)\n")
	var f3: String = GDExtensionStampTool.compute(abs_src, "t", abs_cmake)
	assert_true(f2 != f3, "编译参数变化必须改变指纹")
	DirAccess.remove_absolute(abs_src.path_join("a.cpp"))
	DirAccess.remove_absolute(abs_cmake)
	assert_true(GDExtensionStampTool.compute(abs_src, "t", abs_cmake) == "", "没有源码时算不出指纹(调用方据此重编)")


func _write(path: String, text: String) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f:
		f.store_string(text)
		f.close()


func _clean_probe() -> void:
	var abs := ProjectSettings.globalize_path(PROBE)
	_rm_tree(abs)


func _rm_tree(dir_path: String) -> void:
	var d := DirAccess.open(dir_path)
	if d == null:
		return
	d.list_dir_begin()
	var name := d.get_next()
	while name != "":
		var full := dir_path.path_join(name)
		if d.current_is_dir():
			_rm_tree(full)
			DirAccess.remove_absolute(full)
		else:
			DirAccess.remove_absolute(full)
		name = d.get_next()
	d.list_dir_end()