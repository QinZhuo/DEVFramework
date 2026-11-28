@tool
class_name NativeScaffold
extends RefCounted

## 原生工程骨架自动生成 —— 目标是"项目里只要有 gdextension/src/*.cpp, 构建脚本就能跑起来"。

const GODOT_CPP_DIR_NAME := "godot-cpp"
const MARKER := "由 DEVFramework 生成"
const GEN_DIR := "generated"
## 构建中间产物的落点(相对项目根): .godot/ 下, 引擎与 git 都当缓存。
const BUILD_ZONE_REL := ".godot/gdextension_build/src"
const SRC_DIR := "src"

# 纯渲染函数(无副作用, 可单测)

static func render_register_types(classes: Array, target: String, api_hint := "") -> String:
	var out := "// %s: 扫描 src/** 里的 GDCLASS(...) 自动注册(构建时刷新, 请勿手改)\n" % MARKER
	if api_hint != "":
		out += "// godot-cpp API: %s\n" % api_hint
	out += "#include <godot_cpp/core/class_db.hpp>\n#include <godot_cpp/godot.hpp>\n\n"
	var included := {}
	for c in classes:
		var header := String(c.get("header", ""))
		if header != "" and not included.has(header):
			included[header] = true
			out += "#include \"%s\"\n" % header
	out += "\nusing namespace godot;\n\n"
	out += "static void %s_initialize(ModuleInitializationLevel p_level) {\n" % target
	out += "\tif (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {\n\t\treturn;\n\t}\n"
	if classes.is_empty():
		out += "\t// 没有扫描到任何 GDCLASS(...): 库可以构建, 但不会向引擎注册任何类\n"
	for c in classes:
		out += "\tGDREGISTER_CLASS(%s);\n" % String(c.get("name", ""))
	out += "}\n\n"
	out += "static void %s_uninitialize(ModuleInitializationLevel p_level) {\n" % target
	out += "\tif (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {\n\t\treturn;\n\t}\n}\n\n"
	out += "extern \"C\" {\n"
	out += "GDExtensionBool GDE_EXPORT %s_library_init(\n" % target
	out += "\t\tGDExtensionInterfaceGetProcAddress p_get_proc_address, GDExtensionClassLibraryPtr p_library,\n"
	out += "\t\tGDExtensionInitialization *r_initialization) {\n"
	out += "\tgodot::GDExtensionBinding::InitObject init_obj(p_get_proc_address, p_library, r_initialization);\n"
	out += "\tinit_obj.register_initializer(%s_initialize);\n" % target
	out += "\tinit_obj.register_terminator(%s_uninitialize);\n" % target
	out += "\tinit_obj.set_minimum_library_initialization_level(MODULE_INITIALIZATION_LEVEL_SCENE);\n"
	out += "\treturn init_obj.init();\n}\n}\n"
	return out

static func render_cmake_multi(plugins: Array, api_default: String, project_abs := "") -> String:
	var root := project_abs
	if root == "":
		root = ProjectSettings.globalize_path("res://").simplify_path()
	root = root.replace("\\", "/").trim_suffix("/")
	var out := "# %s: 每个原生插件一个 target, 共用一份 godot-cpp 构建\n" % MARKER
	out += "cmake_minimum_required(VERSION 3.17)\n\n"
	out += "project(dev_native LANGUAGES CXX)\n\n"
	# 本文件在 <项目>/.godot/gdextension_build/src/ —— 项目特有的构建中间产物都住在这里,
	# 不进版本库、不占项目目录。源码与最终产物仍在项目里, 所以项目根要写成绝对路径。
	out += "set(DEV_PROJECT_ROOT \"%s\" CACHE PATH \"Godot 项目根\")\n\n" % root
	out += "# 共享 godot-cpp 路径(项目外); 允许 -DGODOTCPP_SHARED_DIR 覆盖\n"
	out += "if(NOT DEFINED GODOTCPP_SHARED_DIR)\n\tset(GODOTCPP_SHARED_DIR \"%s\")\nendif()\n" % root.get_base_dir().path_join(GODOT_CPP_DIR_NAME)
	out += "get_filename_component(GODOTCPP_SHARED_DIR \"${GODOTCPP_SHARED_DIR}\" REALPATH)\n\n"
	out += "if(NOT DEFINED GODOTCPP_API_VERSION)\n\tset(GODOTCPP_API_VERSION \"%s\")\nendif()\n\n" % api_default
	# godot-cpp 的默认 target 是 template_debug(cmake/godotcpp.cmake:123), 它决定 DEBUG_FEATURES
	# (godotcpp.cmake:353) → 定义 DEBUG_ENABLED(common_compiler_flags.cmake:165) →
	# DEV_ASSERT 不做空操作(error_macros.hpp:784) 且每次调用的参数都走 VariantCasterAndValidate。
	# 产出的库要塞进 template_release 导出包, 必须与目标一致: 否则发布版里带 13 条
	# 'FATAL: DEV_ASSERT failed' 断言文本 + 每调用一次的类型校验。
	out += "if(NOT DEFINED GODOTCPP_TARGET)\n\tset(GODOTCPP_TARGET \"template_release\")\nendif()\n\n"
	out += "# 多扩展同进程加载: 必须隐藏非入口符号, 否则 godot-cpp 的 inline weak 符号会互相抢占\n"
	out += "# (interposing), 表现为某个扩展把另一个扩展的函数指针覆盖成空 → 崩在 _bind_methods。\n"
	out += "set(CMAKE_CXX_VISIBILITY_PRESET hidden)\nset(CMAKE_VISIBILITY_INLINES_HIDDEN ON)\n\n"
	out += "# CPU 基线: 与官方引擎保持一致(-msse4.2 -mpopcnt, 见 godot_source/SConstruct:805)。\n"
	out += "# **绝不用 -march=native**: 本机编本机时它会按主机 CPU 展开, 实测产物含 1600 条 ymm(AVX2);\n"
	out += "# 而官方引擎只要求 SSE4.2(注释写明 'AVX and AVX2 aren't enabled because they aren't available\n"
	out += "# on more recent low-end Intel CPUs')。只支持 SSE4.2 的机器上引擎跑得起来、扩展一加载就\n"
	out += "# illegal instruction —— 用户只会认为游戏坏了。\n"
	out += "# fp 融合关掉, 保证与 GDScript 结果 bit 级一致。\n"
	out += "# 去掉 .dll 里的绝对构建路径: __FILE__ 会把本机路径写进 .rdata;\n"
	out += "# -ffile-prefix-map 把源码目录改写成 /build 与 /godot-cpp, 泄漏面归零(GCC 8+ / Clang 10+)。\n"
	out += "if(NOT MSVC)\n"
	out += "\tadd_compile_options(-ffp-contract=off)\n"
	out += "\tget_filename_component(_dev_src_root \"${DEV_PROJECT_ROOT}\" REALPATH)\n"
	out += "\tadd_compile_options(-ffile-prefix-map=${_dev_src_root}=/build)\n"
	out += "\tadd_compile_options(-ffile-prefix-map=${GODOTCPP_SHARED_DIR}=/godot-cpp)\n"
	out += "\tset(_dev_archs \"${CMAKE_OSX_ARCHITECTURES}\")\n"
	out += "\tif(NOT _dev_archs)\n\t\tset(_dev_archs \"${CMAKE_HOST_SYSTEM_PROCESSOR}\")\n\tendif()\n"
	out += "\tif(_dev_archs MATCHES \"x86_64|AMD64|amd64\")\n"
	out += "\t\tadd_compile_options(-msse4.2 -mpopcnt)\n\tendif()\n"
	out += "endif()\n\n"
	# godot-cpp 放在**项目外**共享(与 ../godot_source 同一套约定), 用绝对路径引入:
	# 不进 git、不占项目目录、三份合成一份。
	out += "add_subdirectory(\"${GODOTCPP_SHARED_DIR}\" \"${CMAKE_CURRENT_BINARY_DIR}/godot-cpp\")\n\n"
	for p in plugins:
		var t := String(p.get("target", ""))
		if t == "":
			continue
		var src_res := String(p.get("src_res", ""))
		var native_res := String(p.get("native_res", ""))
		out += "# ---- %s ----\n" % t
		out += "include(${CMAKE_CURRENT_SOURCE_DIR}/%s/%s_sources.cmake)\n" % [GEN_DIR, t]
		if bool(p.get("with_entry", true)):
			out += "add_library(%s SHARED ${%s_SOURCES} ${CMAKE_CURRENT_SOURCE_DIR}/%s/%s_register_types.cpp)\n" % [t, t.to_upper(), GEN_DIR, t]
		else:
			out += "# 工程自带 register_types.cpp, 入口由它提供\n"
			out += "add_library(%s SHARED ${%s_SOURCES})\n" % [t, t.to_upper()]
		out += "target_link_libraries(%s PRIVATE godot-cpp)\n" % t
		out += "set_target_properties(%s PROPERTIES CXX_STANDARD 17 CXX_STANDARD_REQUIRED ON)\n" % t
		out += "if(NOT MSVC)\n\ttarget_compile_options(%s PRIVATE -ffp-contract=off)\n\ttarget_compile_options(%s PRIVATE -ffile-prefix-map=${_dev_src_root}=/build)\n\ttarget_compile_options(%s PRIVATE -ffile-prefix-map=${GODOTCPP_SHARED_DIR}=/godot-cpp)\nendif()\n" % [t, t, t]
		# 不设 PREFIX: 全平台统一 lib 前缀(官方模板/CMake 默认), 与规范名保持同前缀

		out += "# 产物直出到该插件自己的 Native 目录(声明就在旁边, 引擎直接加载)\n"
		out += "set_target_properties(%s PROPERTIES\n" % t
		for kind in ["LIBRARY", "RUNTIME", "ARCHIVE"]:
			out += "\t%s_OUTPUT_DIRECTORY ${DEV_PROJECT_ROOT}%s\n" % [kind, native_res]
		out += ")\n\n"
		if src_res == "":
			out += "# 警告: 该插件未提供源码目录\n\n"
	return out

## 单个插件的源清单: 全部用项目根绝对路径拼(本文件不在项目资源树里, 无法用相对路径)。
static func render_plugin_sources(target: String, rel_paths: PackedStringArray, src_res: String) -> String:
	var out := "# %s: %s 的源文件清单(每次构建刷新, 请勿手改)\n" % [MARKER, target]
	out += "set(%s_SOURCES\n" % target.to_upper()
	for p in rel_paths:
		out += "\t\"${DEV_PROJECT_ROOT}%s/%s\"\n" % [src_res, p]
	return out + ")\n"

## 跨插件类名冲突: 两个 GDCLASS 同名会让引擎在加载时报难以定位的错, 这里提前判出。
static func find_class_conflicts(plugins: Array) -> Array:
	var by_class := {}
	for p in plugins:
		for c in p.get("classes", []):
			var cn := String(c.get("name", ""))
			if cn == "":
				continue
			if not by_class.has(cn):
				by_class[cn] = []
			by_class[cn].append(String(p.get("target", "")))
	var out: Array = []
	for cn in by_class:
		var owners: Array = by_class[cn]
		if owners.size() > 1:
			out.append({"name": cn, "targets": owners})
	return out

## 生成的 .gdextension: 三个平台的 [libraries] 都按规范名写好, 没构建的平台键暂时指向不存在的文件。
static func render_gdextension(target: String) -> String:
	var out := "; %s\n\n[configuration]\n\n" % MARKER
	out += "entry_symbol = \"%s_library_init\"\n" % target
	out += "compatibility_minimum = \"4.3\"\n\n[libraries]\n\n"
	out += "macos.debug = \"res://addons/DEVFramework/Native/lib%s.macos.debug.universal.dylib\"\n" % target
	out += "macos.release = \"res://addons/DEVFramework/Native/lib%s.macos.release.universal.dylib\"\n" % target
	out += "windows.debug.x86_64 = \"res://addons/DEVFramework/Native/%s.windows.debug.x86_64.dll\"\n" % target
	out += "windows.release.x86_64 = \"res://addons/DEVFramework/Native/%s.windows.release.x86_64.dll\"\n" % target
	out += "linux.debug.x86_64 = \"res://addons/DEVFramework/Native/lib%s.linux.debug.x86_64.so\"\n" % target
	out += "linux.release.x86_64 = \"res://addons/DEVFramework/Native/lib%s.linux.release.x86_64.so\"\n" % target
	return out

# 扫描

## 递归列出指定后缀的文件(相对 root_abs 的路径, 用 / 分隔)。
## 扫描源码树时要跳过的顶层目录。构建区已挪到 .godot/gdextension_build/src/,
## 插件源码树里不会再有 godot-cpp/build/bin, 这里只留 generated(本工具自己写的中间件)。
const SKIP_TOP_DIRS := ["generated"]

static func scan_files(root_abs: String, exts: PackedStringArray) -> PackedStringArray:
	var out := PackedStringArray()
	var stack: Array[String] = [root_abs]
	while not stack.is_empty():
		var dir_path: String = stack.pop_back()
		var d := DirAccess.open(dir_path)
		if d == null:
			continue
		d.list_dir_begin()
		var name := d.get_next()
		while name != "":
			if name.begins_with(".") or (dir_path == root_abs and SKIP_TOP_DIRS.has(name)):
				name = d.get_next()
				continue
			var full := dir_path.path_join(name)
			if d.current_is_dir():
				stack.append(full)
			elif exts.has(name.get_extension()):
				out.append(full.substr(root_abs.length() + 1).replace("\\", "/"))
			name = d.get_next()
		d.list_dir_end()
	out.sort()
	return out

## 只列源文件(.cpp/.cc/.cxx) —— 参与编译的那些
static func scan_sources(root_abs: String) -> PackedStringArray:
	return scan_files(root_abs, PackedStringArray(["cpp", "cc", "cxx"]))

## 扫描文件里的 `GDCLASS(Name, Base)` -> [{name, header, file}]
static func scan_gdclasses(root_abs: String, rel_files: PackedStringArray) -> Array:
	var re := RegEx.new()
	re.compile("GDCLASS\\s*\\(\\s*([A-Za-z_][A-Za-z0-9_]*)")
	var out: Array = []
	var seen := {}
	for rel in rel_files:
		var text := FileAccess.get_file_as_string(root_abs.path_join(rel))
		if text.is_empty():
			continue
		for m in re.search_all(text):
			var cname := m.get_string(1)
			if seen.has(cname):
				continue
			seen[cname] = true
			out.append({"name": cname, "header": _header_for(root_abs, rel), "file": rel})
	return out

static func _header_for(root_abs: String, rel: String) -> String:
	var dir := rel.get_base_dir()
	var base := rel.get_file().get_basename()
	for ext: String in ["h", "hpp"]:
		var cand: String = rel.get_basename() + "." + ext
		if FileAccess.file_exists(root_abs.path_join(cand)):
			return cand
	# 类声明常在同名头文件里; 也接受同目录唯一的头
	var d := DirAccess.open(root_abs.path_join(dir))
	if d == null:
		return ""
	var headers := PackedStringArray()
	for f in d.get_files():
		if f.get_extension() in ["h", "hpp"]:
			headers.append(dir.path_join(f))
	if headers.size() == 1:
		return headers[0]
	return ""

# 落地(只补缺失项)

## 该目录是不是"共享过来的"(junction / symlink)。
## 用 DirAccess.is_link: 它对 Windows junction 同样返回 true(实测 4.7.2), 且不需要
## 起子进程探测 —— 旧实现走 `cmd /c dir /AL`, 传 globalize_path 给出的正斜杠路径时
## cmd 报「参数格式不正确 - Work」并返回 1, junction 全被判成普通目录, 归属过滤失效,
## 结果是每个项目都把 junction 进来的别人的插件重编一遍。
static func is_shared_dir(abs_path: String) -> bool:
	if abs_path == "":
		return false
	var d := DirAccess.open(abs_path)
	if d == null:
		return false
	return d.is_link(abs_path)

static func discover_plugins(project_abs: String) -> Array:
	var out: Array = []
	var d := DirAccess.open(project_abs.path_join("addons"))
	if d == null:
		return out
	d.list_dir_begin()
	var name := d.get_next()
	while name != "":
		if d.current_is_dir() and not name.begins_with("."):
			var native_abs := project_abs.path_join("addons").path_join(name).path_join("Native")
			var src_abs := native_abs.path_join("src")
			if DirAccess.dir_exists_absolute(src_abs) and not scan_sources(src_abs).is_empty():
				# 归属过滤: junction 挂进来的插件只由宿主项目构建。
				if is_shared_dir(project_abs.path_join("addons").path_join(name)):
					name = d.get_next()
					continue
				out.append({
					"plugin": name,
					"target": _plugin_target(native_abs, name),
					"src_abs": src_abs,
					"native_abs": native_abs,
				})
		name = d.get_next()
	d.list_dir_end()
	return out

static func _plugin_target(native_abs: String, plugin: String) -> String:
	var d := DirAccess.open(native_abs)
	if d != null:
		d.list_dir_begin()
		var f := d.get_next()
		while f != "":
			if not d.current_is_dir() and f.get_extension() == "gdextension":
				var t := f.get_basename()
				d.list_dir_end()
				return t
			f = d.get_next()
		d.list_dir_end()
	var clean := ""
	for ch in plugin.to_lower():
		clean += ch if ch.is_valid_identifier() or ch.is_valid_int() else "_"
	return clean if clean != "" else "native"

## 多插件工程落地: gdextension/(godot-cpp + 生成的 CMakeLists) + 每插件一份 generated/*…
static func ensure_project(project_abs: String, api_default: String, fetch_deps := true,
		log_fn := Callable()) -> Dictionary:
	var plugins := discover_plugins(project_abs)
	var created: Array[String] = []
	if plugins.is_empty():
		return {"created": created, "plugins": [], "conflicts": []}
	# 构建中间产物(CMakeLists + generated/*.cmake)全部住 res://.godot/gdextension_build/src/:
	# 这些文件每个项目一份、且每次构建都会刷新 —— 属于缓存, 不该占项目目录、更不该进版本库。
	var build_abs := project_abs.path_join(".godot").path_join("gdextension_build").path_join(SRC_DIR)
	# godot-cpp 走**项目外共享**: 不再克隆进项目(gdextension/godot-cpp 会变成遗留副本)。
	if fetch_deps and not _cpp_ready(project_abs):
		_fetch_godot_cpp(project_abs, log_fn)
	# 构建规则统一: 所有项目的 CMakeLists 都由这里生成(带 MARKER), 手写的那份**直接接管**。
	var cmake_path := build_abs.path_join("CMakeLists.txt")
	var own := true
	if FileAccess.file_exists(cmake_path):
		var cur := FileAccess.get_file_as_string(cmake_path)
		if not cur.contains(MARKER) and log_fn.is_valid():
			log_fn.call("检测到手写 CMakeLists, 改由本工具统一生成(原内容见版本库历史)")
	var gen_abs := build_abs.path_join(GEN_DIR)
	if own:
		DirAccess.make_dir_recursive_absolute(gen_abs)

	var cmake_plugins: Array = []
	for p in plugins:
		var target := String(p["target"])
		var src_abs := String(p["src_abs"])
		var native_abs := String(p["native_abs"])
		var src_res := _res_rel(project_abs, src_abs)
		var native_res := _res_rel(project_abs, native_abs)
		var classes := scan_gdclasses(src_abs,
				scan_files(src_abs, PackedStringArray(["cpp", "cc", "cxx", "h", "hpp"])))
		p["classes"] = classes
		p["src_res"] = src_res
		p["native_res"] = native_res
		# 插件自带入口(手写 src/register_types.cpp)时不再生成入口文件, 否则同一符号定义两次
		var gen_entry := not FileAccess.file_exists(src_abs.path_join("register_types.cpp"))
		if own:
			if _write_if_changed(gen_abs.path_join("%s_sources.cmake" % target),
					render_plugin_sources(target, scan_sources(src_abs), src_res)):
				created.append("%s/%s/%s_sources.cmake" % [BUILD_ZONE_REL, GEN_DIR, target])
			if gen_entry and _write_if_changed(gen_abs.path_join("%s_register_types.cpp" % target),
					render_register_types(classes, target, api_default)):
				created.append("%s/%s/%s_register_types.cpp" % [BUILD_ZONE_REL, GEN_DIR, target])
		# src/ 加 .gdignore: 源码不必进编辑器面板(也不该被当资源扫)。
		var gi := src_abs.path_join(".gdignore")
		if not FileAccess.file_exists(gi):
			var gf := FileAccess.open(gi, FileAccess.WRITE)
			if gf != null:
				gf.close()
				created.append("%s/Native/src/.gdignore" % String(p["plugin"]))
		if ensure_gdextension(native_abs, target):
			created.append("%s/Native/%s.gdextension" % [String(p["plugin"]), target])
		cmake_plugins.append({"target": target, "src_res": src_res, "native_res": native_res,
				"with_entry": gen_entry})

	if own and _write_if_changed(cmake_path, render_cmake_multi(cmake_plugins, api_default, project_abs)):
		created.append("%s/CMakeLists.txt" % BUILD_ZONE_REL)
	return {"created": created, "plugins": plugins, "conflicts": find_class_conflicts(plugins)}

## 绝对路径 -> "/addons/X/Native/src" 形式(供 CMake 用…
static func _res_rel(project_abs: String, abs_path: String) -> String:
	return "/" + abs_path.replace(project_abs, "").replace("\\", "/").trim_prefix("/")

## 部署目录里的 *.gdextension: 缺失时按规范名生成(已有文件不碰, 由构建工具负责同步)
static func ensure_gdextension(native_abs: String, target: String) -> bool:
	var path := native_abs.path_join(target + ".gdextension")
	if FileAccess.file_exists(path):
		return false
	DirAccess.make_dir_recursive_absolute(native_abs)
	return _write_if_changed(path, render_gdextension(target))

static func _write_if_changed(path: String, text: String) -> bool:
	# FileTool.atomic_write_text 会保留编码, 避免中文注释被写坏
	if FileAccess.file_exists(path) and FileAccess.get_file_as_string(path) == text:
		return false
	FileTool.atomic_write_text(path, text)
	return true

## 共享 godot-cpp(项目同级)的绝对路径。
static func _cpp_abs(project_abs: String) -> String:
	return project_abs.replace("\\", "/").trim_suffix("/").get_base_dir().path_join(GODOT_CPP_DIR_NAME)

static func _cpp_ready(project_abs: String) -> bool:
	return FileAccess.file_exists(_cpp_abs(project_abs).path_join("SConstruct"))

## godot-cpp 获取: 浅克隆到**项目外**的共享位置(../godot-cpp), 与 ../godot_source 同一套约定。
static func _fetch_godot_cpp(project_abs: String, log_fn: Callable) -> bool:
	var gcpp := _cpp_abs(project_abs)
	if DirAccess.dir_exists_absolute(gcpp) and not FileAccess.file_exists(gcpp.path_join("SConstruct")):
		DirAccess.remove_absolute(gcpp)   # 空/半残目录挡路: 清掉再克隆
	_note(log_fn, "共享 godot-cpp 未就绪(%s), 浅克隆中(需要网络)…" % gcpp)
	var out: Array = []
	if OS.execute("git", ["clone", "--depth", "1", "https://github.com/godotengine/godot-cpp", gcpp], out) != 0:
		_note(log_fn, "自动获取失败: 请手动执行 `git clone --depth 1 https://github.com/godotengine/godot-cpp ../godot-cpp`。")
		for line in out:
			_note(log_fn, String(line))
		return false
	_note(log_fn, "已克隆共享 godot-cpp: %s" % gcpp)
	return true

static func _note(log_fn: Callable, msg: String) -> void:
	if log_fn.is_valid():
		log_fn.call(msg)
