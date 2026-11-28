@tool
class_name GDExtensionCmakeTool
extends RefCounted

## GDExtension 构建的"CMake/工具链"切片: 工具链探测与环境注入、构建缓存读写、godot-cpp 同步、

## 约束 1: 必须 extends RefCounted —— EditorScriptMenuTool 会把 extends…

var _host   # GDExtensionRebuild 实例
var _probe: GDExtensionProbeTool   # 目标名/架构/规范名等只读解析

## 路径归一: 正反斜杠、大小写(Windows)、简化路径都要抹平才能比较 ——
## CMake 缓存写的是 "D:/Work/..." 而 Godot 的 globalize_path 也可能带尾斜杠。
static func _norm_path(p: String) -> String:
	var s := p.replace("\\", "/").simplify_path()
	if OS.get_name() == "Windows":
		s = s.to_lower()
	return s.trim_suffix("/")

func _which(prog: String) -> bool:
	var out: Array = []
	return OS.execute(prog, ["--version"], out) == 0

## Windows: 确保 MinGW 工具链在本次构建的 PATH 中。
func _ensure_toolchain_env() -> void:
	if OS.get_name() != "Windows":
		return
	for _i in 4:
		var missing := _missing_toolchain_bins()
		if missing.is_empty():
			return
		var bin_dir := _toolchain_bin_dir()
		if bin_dir == "":
			_host._log("PATH 中缺少 ", ", ".join(missing), ", 也未发现常见 MinGW/w64devkit。可设环境变量 MINGW_HOME/W64DEVKIT_HOME 指向工具根目录, 或安装 w64devkit。")
			return
		if OS.get_environment("PATH").split(";", false).has(bin_dir):
			_host._log("工具链目录已在 PATH 中但仍缺少 ", ", ".join(missing), ", 请检查该目录内容: ", bin_dir)
			return
		OS.set_environment("PATH", "%s;%s" % [bin_dir, OS.get_environment("PATH")])
		_host._log("已把 MinGW 加入本次构建 PATH: ", bin_dir)

## 构建期必需的可执行文件 —— MinGW Makefiles 下 make 与编译器同等必需
func _missing_toolchain_bins() -> Array[String]:
	var missing: Array[String] = []
	if not _which("g++"):
		missing.append("g++")
	if not _which("make") and not _which("mingw32-make"):
		missing.append("make")
	return missing

## 工具链 bin 目录 —— 构建目录 CMakeCache 记录的编译器/构建器绝对路径最权威, 无缓存时按约定扫描
func _toolchain_bin_dir() -> String:
	for cache in _cache_files():
		for key in ["CMAKE_MAKE_PROGRAM", "CMAKE_CXX_COMPILER", "CMAKE_C_COMPILER"]:
			var dir := _cache_toolchain_dir(cache, key)
			if dir != "":
				return dir
	return GDExtensionProbeTool._find_exe_dir("g++.exe")

## 构建根目录下全部 CMakeCache.txt —— 缓存里的绝对路径是工具链最权威的线索
func _cache_files() -> Array[String]:
	var out: Array[String] = []
	var stack: Array[String] = [_host._abs("res://.godot/gdextension_build")]
	while not stack.is_empty():
		var dir_path: String = stack.pop_back()
		var d := DirAccess.open(dir_path)
		if d == null:
			continue
		d.list_dir_begin()
		var e := d.get_next()
		while e != "":
			var full := dir_path.path_join(e)
			if d.current_is_dir():
				stack.append(full)
			elif e.to_lower() == "cmakecache.txt":
				out.append(full)
			e = d.get_next()
		d.list_dir_end()
	return out

## 从 CMakeCache.txt 读某个路径项(前缀匹配 "<key>:<TYPE>=", 覆盖 FILEPATH/INTERNAL 等)。
func _cache_value(cache: String, key: String) -> String:
	var f := FileAccess.open(cache, FileAccess.READ)
	if f == null:
		return ""
	var prefix := key + ":"
	while not f.eof_reached():
		var line := f.get_line()
		if not line.begins_with(prefix):
			continue
		var val := line.substr(prefix.length()).strip_edges()
		var eq := val.find("=")          # 去掉 "FILEPATH=" / "STRING=" 等类型段
		if eq >= 0:
			val = val.substr(eq + 1).strip_edges()
		if val.is_empty() or val.find("NOTFOUND") >= 0:
			return ""
		return val
	return ""

## 从 CMakeCache.txt 读某个路径项, 返回确实含工具链可执行文件的 bin 目录
func _cache_toolchain_dir(cache: String, key: String) -> String:
	var val := _cache_value(cache, key)
	if val == "":
		return ""
	var dir := val.get_base_dir().replace("\\", "/")
	for exe in ["g++.exe", "make.exe", "mingw32-make.exe"]:
		if FileAccess.file_exists(dir.path_join(exe)):
			return dir
	return ""

## 校验缓存里记录的工具链**绝对路径**是否仍指向真实存在的文件 —— 换机器 / 换工具链安装位置后
func _dead_toolchain_paths(build_dir: String) -> Array[String]:
	var cache := build_dir.path_join("CMakeCache.txt")
	var dead: Array[String] = []
	for key in ["CMAKE_MAKE_PROGRAM", "CMAKE_CXX_COMPILER", "CMAKE_C_COMPILER", "CMAKE_COMMAND"]:
		var v := _cache_value(cache, key).replace("\\", "/")
		if v == "" or not v.is_absolute_path():
			continue   # 裸程序名: 由 PATH 解析, 不判失效
		if not FileAccess.file_exists(v):
			dead.append("%s=%s" % [key, v.get_file()])
	return dead

## 零配置骨架: 只要 addons/<插件>/Native/src 下有 .cpp, 就把构建需要的一切补齐。
func _ensure_scaffold() -> void:
	# 多插件: 每个 addons/<Plugin>/Native/src 有 .cpp 就算一个插件, 各编一个库(共用 godot-cpp)。
	var scaf: GDScript = load(GDExtensionProbeTool.SCAFFOLD_PATH) as GDScript
	if scaf == null:
		_host._log("警告: NativeScaffold 脚本缺失, 跳过骨架生成。")
		return
	var root := ProjectSettings.globalize_path("res://").simplify_path()
	var res: Dictionary = scaf.ensure_project(root, GDExtensionProbeTool._engine_api_hint(), true,
			func(msg: String) -> void: _host._log(msg))
	var plugins: Array = res.get("plugins", [])
	if plugins.is_empty():
		return
	var names: Array[String] = []
	for p in plugins:
		names.append("%s(%s)" % [String(p["plugin"]), String(p["target"])])
	_host._log("原生插件 %d 个: %s" % [plugins.size(), ", ".join(names)])
	var created: Array = res.get("created", [])
	for item in created:
		_host._log("骨架自动生成: ", String(item))
	# 跨插件同名类会让引擎在加载时报难以定位的错, 提前判出
	var conflicts: Array = res.get("conflicts", [])
	for c in conflicts:
		_host._log("错误: 类名 %s 同时出现在插件 %s —— 同进程注册同名类会冲突, 请改名。" % [
			String(c["name"]), ", ".join(c["targets"])])

func _precheck(source_dir: String) -> bool:
	var abs: String = _host._abs(source_dir)
	if not FileAccess.file_exists(abs.path_join("CMakeLists.txt")):
		_host._log("该扩展暂仅支持 CMake 构建(未找到 CMakeLists.txt)。")
		return false
	var proj_abs := ProjectSettings.globalize_path("res://").simplify_path()
	if not GDExtensionProbeTool.godot_cpp_ready(proj_abs):
		_host._log("共享 godot-cpp 未就绪(约定位置: 项目同级的 godot-cpp), 请执行:")
		_host._log("    git clone --depth 1 https://github.com/godotengine/godot-cpp ../godot-cpp")
		return false
	var out: Array = []
	if OS.execute("cmake", ["--version"], out, true) != 0:
		_host._log("未找到 cmake, 请安装并加入 PATH(Windows 便携版可参考 w64devkit)。")
		return false
	var ver: String = (out[0] if not out.is_empty() else "").strip_edges().split("\n")[0]
	_host._log("cmake: ", ver)
	return true

## 定位 git: PATH 未必有 → 走通用探测(_find_exe_dir), 仍无则按 PATH 名兜底。
## godot-cpp 是**全机器共享**的一份(项目外 ../godot-cpp), 三个项目都在用它。
## 所以这里只做只读体检, 绝不 git fetch / git checkout —— 谁先构建谁改版本的话,
## 其余项目的 CMake 缓存(每个 280 MB 起)会立刻作废, 而且那种破坏是无声的。
## 缺快照时给出可执行的修复命令, 由人来决定升不升。
func _sync_godot_cpp(source_dir: String) -> void:
	var vi: Dictionary = Engine.get_version_info()
	var engine_api := "%d.%d" % [int(vi.get("major", 4)), int(vi.get("minor", 0))]
	var gcpp: String = GDExtensionProbeTool.godot_cpp_abs(ProjectSettings.globalize_path("res://").simplify_path())
	if not DirAccess.dir_exists_absolute(gcpp):
		_host._log("共享 godot-cpp 不存在: ", gcpp, " —— 首次构建会浅克隆一份。")
		return
	var def_api := _cmake_api_default(source_dir)
	if def_api != "" and _has_snapshot(source_dir, def_api):
		_host._log("godot-cpp 钉版快照已在本地(默认 ", def_api, "), 无需同步 —— 纯增量。")
		return
	var pass_api := _api_version_to_pass(source_dir, def_api)
	if pass_api != "":
		_host._log("godot-cpp 本地有可用回退快照(引擎 ", engine_api, " 无钉版), 无需同步 —— 纯增量。")
		return
	_host._log("警告: 共享 godot-cpp(", gcpp, ") 里没有能覆盖引擎 ", engine_api, " 的绑定快照。")
	_host._log("  这里不会自动切版本 —— 那会连带作废其它项目的构建缓存。请手工执行:")
	_host._log("    git -C \"", gcpp, "\" fetch --tags origin")
	_host._log("    git -C \"", gcpp, "\" checkout godot-", engine_api, "-stable")
	_host._log("  然后清掉各项目的 res://.godot/gdextension_build/ 重配。")


func _wipe_dir(dir_path: String) -> void:
	var d := DirAccess.open(dir_path)
	if d == null:
		return
	d.list_dir_begin()
	var entry := d.get_next()
	while entry != "":
		if entry != "." and entry != "..":
			if d.current_is_dir():
				_wipe_dir(dir_path.path_join(entry))
				d.remove(entry)
			else:
				d.remove(entry)
		entry = d.get_next()
	d.list_dir_end()

## 清掉源目录已不存在的构建缓存(改过目录名/挪过工程后会留下几百 MB 死缓存)。
## 判据只看 CMAKE_HOME_DIRECTORY: 那是 CMake 记下的 -S, 它没了这份缓存就永远不可能再被复用。
## 构建目录名固定: 构建中间产物已统一住 .godot/gdextension_build/src/, 缓存目录不再按源目录名区分。
const CACHE_NAME := "gdextension"

func _prune_orphan_caches() -> void:
	var root: String = _host._abs("res://.godot/gdextension_build")
	for cache in _cache_files():
		var src := _cache_value(cache, "CMAKE_HOME_DIRECTORY")
		if src == "" or DirAccess.dir_exists_absolute(src):
			continue
		var dir := cache.get_base_dir()
		if not dir.begins_with(root):
			continue
		_host._log("清理孤儿构建缓存(源目录已不存在): ", dir.get_file())
		_wipe_dir(dir)

## 构建缓存统一放 res://.godot/gdextension_build/(引擎自带全局忽略, 不入库、不污染工程)。
## 其中 src/ 是生成出来的 CMakeLists + generated/*.cmake —— 项目特有的构建中间产物, 同样不该进版本库。
func _pick_build_dir(type: String, arch: String) -> String:
	var cache_root: String = _host._abs("res://.godot/gdextension_build")
	var dir := cache_root.path_join("%s-%s-%s-%s" % [CACHE_NAME, _probe._os_label(), arch, type])
	if not FileAccess.file_exists(dir.path_join("CMakeCache.txt")):
		_host._log("未发现(%s.%s)已配置构建缓存, 将新建: " % [type, arch], dir)
	return dir

func _ready_build_dir(build_dir: String, source_dir: String, info: Dictionary, type: String, arch: String) -> bool:
	if FileAccess.file_exists(build_dir.path_join("CMakeCache.txt")):
		# 源目录一致性: 构建区从 gdextension/ 挪到 .godot/gdextension_build/src/ 之后,
		# 老缓存里的 CMAKE_HOME_DIRECTORY 指向已不存在的路径 —— 复用它只会编出一堆错。
		var cached_src := _norm_path(_cache_value(build_dir.path_join("CMakeCache.txt"), "CMAKE_HOME_DIRECTORY"))
		if cached_src != "" and cached_src != _norm_path(_host._abs(source_dir)):
			_host._log("缓存指向的源目录已变(", cached_src, " ≠ ", _norm_path(_host._abs(source_dir)), "), 作废重新配置。")
			_wipe_dir(build_dir)
	if FileAccess.file_exists(build_dir.path_join("CMakeCache.txt")):
		# 后端一致性: 缓存必须是 CMake Makefiles, 否则 cmake --build 会按缓存里的其它生成器执行
		if _cache_is_makefiles(build_dir):
			# 构建类型一致性: 单配置生成器(Makefiles)忽略 --config, 缓存类型不符会把 release 跑成 debug
			var cached_type := _cache_build_type(build_dir)
			# 架构一致性(macOS): CMAKE_OSX_ARCHITECTURES 决定产物架构, 缓存不符即作废
			var cached_arch := _cache_osx_archs(build_dir) if _probe._os_label() == "macos" else arch
			# 工具链存活: 缓存里记的是绝对路径, 换机器/重装工具链后即失效, 必须作废重配
			var dead_tc := _dead_toolchain_paths(build_dir)
			if cached_type == type and cached_arch == arch and dead_tc.is_empty():
				_host._log("复用构建目录(以缓存配置为准): ", build_dir)
				_ensure_ccache(build_dir)
				return true
			if not dead_tc.is_empty():
				_host._log("缓存工具链已失效(", ", ".join(dead_tc), "), 作废重新配置。")
			else:
				_host._log("缓存配置(%s.%s)与目标(%s.%s)不符, 作废重新配置。" % [
					cached_type if cached_type != "" else "未设置",
					cached_arch if cached_arch != "" else "默认架构",
					type, arch])
		else:
			_host._log("缓存生成器不是 Makefiles, 作废重新配置。")
		_wipe_dir(build_dir)
	var src_abs: String = _host._abs(source_dir)
	DirAccess.make_dir_recursive_absolute(build_dir)
	var args: PackedStringArray = ["-S", src_abs, "-B", build_dir]
	# 只用 CMake 原生后端: Windows MinGW Makefiles / 其余 Unix Makefiles
	args.append_array(["-G", "MinGW Makefiles" if OS.get_name() == "Windows" else "Unix Makefiles"])
	# API 版本: CMakeLists 默认值对应的绑定快照存在则尊重(不传 -D);
	var api := _api_version_to_pass(source_dir, String(info.get("api_default", "")))
	if api != "":
		args.append("-DGODOTCPP_API_VERSION=%s" % api)
	# 钉死 target: cmake 里若没显式给, godot-cpp 默认 template_debug → 定义 DEBUG_ENABLED →
	# 断言与逐次参数校验都会编进发布库。显式传 -D 才能保证改了 CMakeLists 默认值也不漏。
	args.append("-DGODOTCPP_TARGET=template_release" if type == "release" else "-DGODOTCPP_TARGET=template_debug")
	args.append("-DCMAKE_BUILD_TYPE=%s" % type.capitalize())
	# ccache: godot-cpp 的绑定生成器是 custom target(每次都重写 gen/*, 内容通常不变),
	var cc := _ccache_exe()
	if cc != "":
		args.append("-DCMAKE_CXX_COMPILER_LAUNCHER=%s" % cc)
	# macOS 交叉构建: Apple 工具链原生支持 -arch 交叉, 按架构钉死目标(本机/交叉统一走此参数)
	if _probe._os_label() == "macos":
		args.append("-DCMAKE_OSX_ARCHITECTURES=%s" % arch)
	_host._log("配置 CMake: ", " ".join(args))
	var out: Array = []
	var code := OS.execute("cmake", args, out, true)
	_host._print_out(out)
	if code != 0:
		_host._log("cmake 配置失败(退出码 %d)。Windows 常见原因: MinGW 未在 PATH, 或用 MSVC 但编辑器非从 vcvars 环境启动。" % code)
		_wipe_dir(build_dir)   # 清掉失败残留缓存, 下次重新配置
		return false
	return true

## 决定 GODOTCPP_API_VERSION 是否传 -D 及传什么:
## godot-cpp 的"最新版"快照没有版本后缀(godotcpp.cmake:267-273:
## API_VERSION == LATEST 时用 extension_api.json, 否则用 extension_api-<M>-<m>.json)。
## 旧实现只拼后一种名字, 于是 4.7 永远"找不到快照" → 一路降到 4.6, 等于用旧绑定编新引擎。
func _api_file(gext_dir: String, api: String) -> String:
	var latest := _latest_api_version(gext_dir.get_base_dir().path_join("cmake/godotcpp.cmake"))
	if latest != "" and api == latest:
		return gext_dir.path_join("extension_api.json")
	return gext_dir.path_join("extension_api-%s.json" % api.replace(".", "-"))

## 从 godot-cpp 的 cmake 里读出它认的最新 API 版本(""=读不到)。
func _latest_api_version(cmake_path: String) -> String:
	if not FileAccess.file_exists(cmake_path):
		return ""
	var re := RegEx.new()
	re.compile("set\\s*\\(\\s*GODOTCPP_LATEST_API_VERSION\\s+\"([0-9.]+)\"")
	var m := re.search(FileAccess.get_file_as_string(cmake_path))
	return m.get_string(1) if m != null else ""

func _api_version_to_pass(source_dir: String, api_default: String) -> String:
	var gext_dir: String = GDExtensionProbeTool.godot_cpp_abs(ProjectSettings.globalize_path("res://").simplify_path()).path_join("gdextension")
	if api_default != "" and FileAccess.file_exists(_api_file(gext_dir, api_default)):
		return ""
	var vi: Dictionary = Engine.get_version_info()
	var e_major := int(vi.get("major", 4))
	var e_minor := int(vi.get("minor", 0))
	var best := ""
	var best_key := Vector2i(-1, -1)
	# 先看无后缀的 extension_api.json(它代表 godot-cpp 自带的最新版), 再看带后缀的快照。
	var latest := _latest_api_version(gext_dir.get_base_dir().path_join("cmake/godotcpp.cmake"))
	if latest != "" and FileAccess.file_exists(gext_dir.path_join("extension_api.json")):
		var lp := latest.split(".")
		if lp.size() == 2 and int(lp[0]) == e_major and int(lp[1]) <= e_minor:
			best = latest
			best_key = Vector2i(int(lp[0]), int(lp[1]))
	var re := RegEx.new()
	re.compile("^extension_api-(\\d+)-(\\d+)\\.json$")
	var dir := DirAccess.open(gext_dir)
	if dir:
		dir.list_dir_begin()
		var entry := dir.get_next()
		while entry != "":
			var m := re.search(entry)
			if m:
				var mj := int(m.get_string(1))
				var mn := int(m.get_string(2))
				if mj == e_major and mn <= e_minor and Vector2i(mj, mn) > best_key:
					best_key = Vector2i(mj, mn)
					best = "%d.%d" % [mj, mn]
			entry = dir.get_next()
		dir.list_dir_end()
	return best

## CMakeLists 里钉的 GODOTCPP_API_VERSION 默认值(无则 "")
func _cmake_api_default(source_dir: String) -> String:
	var p: String = _host._abs(source_dir).path_join("CMakeLists.txt")
	if not FileAccess.file_exists(p):
		return ""
	var re := RegEx.new()
	re.compile("set\\s*\\(\\s*GODOTCPP_API_VERSION\\s+(?:\"([0-9.]+)\"|([0-9.]+))")
	var m := re.search(FileAccess.get_file_as_string(p))
	if m == null:
		return ""
	return m.get_string(1) if m.get_string(1) != "" else m.get_string(2)

## godot-cpp 本地是否已有某 API 版本的绑定快照
func _has_snapshot(source_dir: String, api: String) -> bool:
	if api == "":
		return false
	return FileAccess.file_exists(_api_file(GDExtensionProbeTool.godot_cpp_abs(ProjectSettings.globalize_path("res://").simplify_path()).path_join("gdextension"), api))

## 编译缓存工具(ccache): 存在即用, 不存在就静默跳过 —— 纯加速选项, 不改变构建结果。
static func _ccache_exe() -> String:
	var out: Array = []
	return "ccache" if OS.execute("ccache", ["--version"], out) == 0 else ""

## 老缓存里没有 launcher 时补一条(只改缓存, 不重新配置整棵树):
func _ensure_ccache(build_dir: String) -> void:
	var cc := _ccache_exe()
	if cc == "":
		return
	if _cache_has_launcher(build_dir):
		return
	# 必须显式给 -S: 只写 cmake -B 时 CMake 会把**当前工作目录**当源目录, 而编辑器进程的
	# cwd 是项目根 —— 结果报 "does not appear to contain CMakeLists.txt", 缓存却没被作废。
	var src := _cache_value(build_dir.path_join("CMakeCache.txt"), "CMAKE_HOME_DIRECTORY")
	if src == "" or not FileAccess.file_exists(src.path_join("CMakeLists.txt")):
		return
	var out: Array = []
	if OS.execute("cmake", ["-S", src, "-B", build_dir, "-DCMAKE_CXX_COMPILER_LAUNCHER=" + cc], out, true) == 0:
		_host._log("已为现有构建缓存启用编译缓存(ccache): 下次构建起生效。")
	else:
		_host._print_out(out)

static func _cache_has_launcher(build_dir: String) -> bool:
	var f := FileAccess.open(build_dir.path_join("CMakeCache.txt"), FileAccess.READ)
	if f == null:
		return false
	while not f.eof_reached():
		var line := f.get_line()
		if line.begins_with("CMAKE_CXX_COMPILER_LAUNCHER:") and line.get_slice("=", 1).strip_edges() != "":
			f.close()
			return true
	f.close()
	return false

## 读取 CMakeCache 确认生成器是否为 Makefiles(后端一致性检查)
func _cache_is_makefiles(build_dir: String) -> bool:
	var f := FileAccess.open(build_dir.path_join("CMakeCache.txt"), FileAccess.READ)
	if f == null:
		return false
	while not f.eof_reached():
		var line := f.get_line()
		if line.begins_with("CMAKE_GENERATOR:INTERNAL="):
			f.close()
			return line.contains("Makefiles")
	f.close()
	return false

## 读取 CMakeCache 的 CMAKE_BUILD_TYPE(单配置生成器实际生效的构建类型); 无设置返回 ""
func _cache_build_type(build_dir: String) -> String:
	var f := FileAccess.open(build_dir.path_join("CMakeCache.txt"), FileAccess.READ)
	if f == null:
		return ""
	while not f.eof_reached():
		var line := f.get_line()
		if line.begins_with("CMAKE_BUILD_TYPE:STRING="):
			f.close()
			return line.substr("CMAKE_BUILD_TYPE:STRING=".length()).to_lower()
	f.close()
	return ""

## 读取 CMakeCache 的 CMAKE_OSX_ARCHITECTURES(macOS 交叉构建一致性); 未设置返回 ""
func _cache_osx_archs(build_dir: String) -> String:
	var f := FileAccess.open(build_dir.path_join("CMakeCache.txt"), FileAccess.READ)
	if f == null:
		return ""
	while not f.eof_reached():
		var line := f.get_line()
		if line.begins_with("CMAKE_OSX_ARCHITECTURES:STRING="):
			f.close()
			return line.substr("CMAKE_OSX_ARCHITECTURES:STRING=".length()).strip_edges().to_lower()
	f.close()
	return ""
