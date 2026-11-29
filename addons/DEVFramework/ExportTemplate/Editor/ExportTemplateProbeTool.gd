@tool
class_name ExportTemplateProbeTool
extends RefCounted

## 导出模板构建的只读探测: 版本标签、源码树、Python/SCons、MinGW。
## 版本号取自 Engine.get_version_info(), 不解析 exe / PE 资源 / GDExtension 产物。

## 源码树可用的判据文件
const SOURCE_MARKERS := ["SConstruct", "version.py"]
## 按顺序尝试的 Python 解释器
const PYTHON_CANDIDATES := ["python", "python3"]
## SCons 最低版本(与 SConstruct 的 EnsureSConsVersion(4, 4) 对齐), 仅用于文案
const SCONS_MIN := "4.4"

## SCons 启动器源码。为什么不用 python -m SCons:
## Windows 应用商店版 Python 把 pip --user 的包装进 %LOCALAPPDATA%\Packages\PythonSoftwareFoundation.Python.*\
## LocalCache\local-packages\Python3xx\site-packages, 而这个目录里还带着陈旧的 pathlib.py 等标准库副本。
## 用 PYTHONPATH 前置会遮蔽 stdlib(ImportError: cannot import name 'Sequence' from 'collections'),
## 用 sys.path.append 只做追加则安全。启动器只做这一件事, 不引入任何依赖。
const SCONS_LAUNCHER := """import sys, runpy
site = sys.argv[1]
# "-" = 没有额外的 site 目录。必须用占位符而不是空串: 命令行是拼出来的字符串,
# 空串会在拼接处变成连续两个空格, 被 shell/cmd 折叠成一个分隔符 —— 于是
# sys.argv[1] 变成第一个 scons 参数(platform=windows), 而它随后被 sys.argv[2:] 丢掉,
# SCons 就在"没有 platform 参数"的状态下开编。实测会静默编错目标。
if site and site != "-":
    sys.path.append(site)
sys.argv = ["scons"] + sys.argv[2:]
runpy.run_module("SCons", run_name="__main__")
"""

## 启动器落在项目内 .godot/ 下: 与构建状态/日志同处一层, 且不污染 user://
const LAUNCHER_PATH := "res://.godot/export_template/scons_launcher.py"

## 探测结果缓存: 一次构建里 find_python / scons_site / mingw_bin 会被多处调用,
## 每次都起子进程会把"点一下按钮"拖成十几秒。
## Reset: 进程级 —— 纯缓存, 清了只是重新探测一遍, 不影响任何状态。
static var _python_cache := ""
static var _python_done := false
static var _site_cache := {}
static var _mingw_cache := ""
static var _mingw_done := false
static var _scons_ver_cache := {}
static var _compiler_cache := ""
static var _compiler_done := false

## 当前编辑器版本的官方源码标签(4.7.2 + stable → "4.7.2-stable")
static func version_tag() -> String:
	var v := Engine.get_version_info()
	var num := "%d.%d" % [int(v["major"]), int(v["minor"])]
	if int(v["patch"]) != 0:
		num += ".%d" % int(v["patch"])
	var status := str(v["status"])
	return "%s-%s" % [num, status] if status != "" else num

## 模板目录名: 与引擎 GODOT_VERSION_FULL_CONFIG 同格式(core/version.h:69), 形如 4.7.2.stable。
## 官方模板装在这个名字下面, find_export_template 就按它查找
## (editor/export/editor_export_platform.cpp:597-599)。
static func template_dir_name() -> String:
	var v := Engine.get_version_info()
	var num := "%d.%d" % [int(v["major"]), int(v["minor"])]
	if int(v["patch"]) != 0:
		num += ".%d" % int(v["patch"])
	var status := str(v["status"])
	return "%s.%s" % [num, status] if status != "" else num

## 源码树是否可用(SConstruct 与 version.py 同时存在)
static func source_ok(dir: String) -> bool:
	if dir == "" or not DirAccess.dir_exists_absolute(dir):
		return false
	for marker in SOURCE_MARKERS:
		if not FileAccess.file_exists(dir.path_join(marker)):
			return false
	return true

## 源码树自身记录的版本(version.py 的 major/minor/patch/status), 读不出返回空。
## 模板是从**源码树**编出来的, 所以对账要用这个版本, 而不是编辑器版本 ——
## 两者不同(源码树落后一个补丁)时只比编辑器版本会得出错误结论。
static func source_version(dir: String) -> String:
	var text := FileTool.read_text(dir.path_join("version.py"))
	if text == "":
		return ""
	var parts := {}
	for line in text.split("\n"):
		var eq := line.find("=")
		if eq <= 0 or line.begins_with("#"):
			continue
		var k := line.substr(0, eq).strip_edges()
		var val := line.substr(eq + 1).strip_edges().trim_prefix("\"").trim_suffix("\"")
		parts[k] = val
	if not parts.has("major") or not parts.has("minor"):
		return ""
	return "%s.%s.%s-%s" % [
		str(parts.get("major", "0")), str(parts.get("minor", "0")),
		str(parts.get("patch", "0")), str(parts.get("status", "stable")),
	]

## 源码树的 git HEAD(用于构建指纹: 源码换了 commit 就必须重编)
static func source_head(dir: String) -> String:
	var out: Array = []
	if OS.execute("git", PackedStringArray(["-C", dir, "rev-parse", "HEAD"]), out, true) != 0:
		return ""
	for line in out:
		var s := String(line).strip_edges()
		if s != "":
			return s
	return ""

## 可用 Python 解释器; 找不到返回空串。结果缓存, 一次构建只探一遍。
static func find_python() -> String:
	if _python_done:
		return _python_cache
	_python_done = true
	for cand in PYTHON_CANDIDATES:
		var out: Array = []
		if OS.execute(cand, PackedStringArray(["--version"]), out, true) == 0:
			_python_cache = cand
			return cand
	_python_cache = ""
	return ""

## 让 SCons 能被导入所需的额外 sys.path 目录; 不需要时返回空串。按解释器缓存。
static func scons_site(python: String) -> String:
	if python == "":
		return ""
	if _site_cache.has(python):
		return String(_site_cache[python])
	var found := ""
	if _runs_scons(python, ""):
		found = ""
	else:
		for dir in _site_candidates(python):
			if DirAccess.dir_exists_absolute(dir) and _runs_scons(python, dir):
				found = dir
				break
	_site_cache[python] = found
	return found

## SCons 是否可用: 走与真实构建完全相同的启动器, 避免"探测通过但构建失败"。
static func scons_ok(python: String) -> bool:
	if python == "":
		return false
	return _runs_scons(python, scons_site(python))

## SCons 版本号(如 4.10.1); 取不到返回空串。按解释器缓存: 构建指纹要用它, 但每点一次菜单都起一次
## Python 会把"能不能跳过"这点收益吃光(冷启动解释器要几百毫秒到一秒)。
static func scons_version(python: String) -> String:
	if python == "":
		return ""
	if _scons_ver_cache.has(python):
		return String(_scons_ver_cache[python])
	var launcher := ProjectSettings.globalize_path(LAUNCHER_PATH)
	if not write_launcher(launcher):
		return ""
	var out: Array = []
	if OS.execute(python, PackedStringArray([launcher, scons_site(python), "--version"]), out, true) != 0:
		return ""
	var found := ""
	for line in out:
		found = _parse_scons_version(String(line))
		if found != "":
			break
	_scons_ver_cache[python] = found
	return found

## 从 --version 输出里取版本号。两种横幅都要认:
##   SCons 4.6+ : "SCons: v4.10.1.055b01f429..., 2025-..."
##   旧版本     : "script: v4.5.2.f29f8d5a..."
## 只留前三段(4.10.1): 版本串里的长哈希在不同安装里会变, 进指纹会让每次都判输入变了而重编。
static func _parse_scons_version(line: String) -> String:
	for mark in ["SCons: v", "script: v"]:
		var at := line.find(mark)
		if at < 0:
			continue
		var rest := line.substr(at + mark.length()).strip_edges()
		var raw := ""
		for ch in rest:
			if ch.is_valid_int() or ch == ".":
				raw += ch
			else:
				break
		var segs := Array(raw.trim_suffix(".").split("."))
		while segs.size() > 0 and String(segs[segs.size() - 1]) == "":
			segs.remove_at(segs.size() - 1)
		if segs.size() > 3:
			segs = segs.slice(0, 3)
		if segs.size() > 0:
			return ".".join(PackedStringArray(segs))
	return ""

## 写 SCons 启动器到指定路径(已存在且内容一致就不重写), 返回写入是否成功
static func write_launcher(path: String) -> bool:
	if FileAccess.file_exists(path) and FileAccess.get_file_as_string(path) == SCONS_LAUNCHER:
		return true
	FileTool.ensure_dir(path)
	return FileTool.write_text(path, SCONS_LAUNCHER) == OK

## 依次尝试: 解释器自己的 user site → 应用商店包的 LocalCache 目录
static func _site_candidates(python: String) -> Array[String]:
	var out: Array[String] = []
	var got: Array = []
	if OS.execute(python, PackedStringArray(["-m", "site", "--user-site"]), got, true) == 0:
		for line in got:
			var s := String(line).strip_edges()
			if s != "" and not out.has(s):
				out.append(s)
	var local := OS.get_environment("LOCALAPPDATA")
	if local == "":
		return out
	var pkgs := local.path_join("Packages")
	var dir := DirAccess.open(pkgs)
	if dir == null:
		return out
	for entry in dir.get_directories():
		if not entry.begins_with("PythonSoftwareFoundation.Python."):
			continue
		var cache := pkgs.path_join(entry).path_join("LocalCache/local-packages")
		var cache_dir := DirAccess.open(cache)
		if cache_dir == null:
			continue
		for ver in cache_dir.get_directories():
			var full := cache.path_join(ver).path_join("site-packages")
			if not out.has(full):
				out.append(full)
	return out

## 用启动器在指定 site 目录下能否跑起 SCons
static func _runs_scons(python: String, site: String) -> bool:
	var launcher := ProjectSettings.globalize_path(LAUNCHER_PATH)
	if not write_launcher(launcher):
		return false
	var out: Array = []
	if OS.execute(python, PackedStringArray([launcher, site, "--version"]), out, true) != 0:
		return false
	# 光看退出码不够: 被 PATH 抢先命中的假解释器也可能返回 0, 必须看到 SCons 自己的版本标识
	for line in out:
		var s := String(line)
		if s.contains("SCons by") or s.contains("script: v") or s.contains("SCons: v"):
			return true
	return false

## Windows 下 MinGW 的 bin 目录; 非 Windows 或未找到返回空串。
## 复用 GDExtension 构建已实现的环境变量/常见路径探测, 避免两套工具链探测各自漂移。
static func mingw_bin() -> String:
	if OS.get_name() != "Windows":
		return ""
	if _mingw_done:
		return _mingw_cache
	_mingw_done = true
	_mingw_cache = GDExtensionProbeTool._find_exe_dir("g++.exe")
	return _mingw_cache

## PATH 上已有的 g++ 的版本横幅第一行; 没有可用的编译器返回空串。
## 进构建指纹: 换一套工具链(比如从 MinGW 切到 LLVM-MinGW)必须重编 —— 否则会拿着
## 上一套工具链的产物当成本次结果。
static func compiler_on_path() -> String:
	if _compiler_done:
		return _compiler_cache
	_compiler_done = true
	var out: Array = []
	if OS.execute("g++", PackedStringArray(["--version"]), out, true) == 0:
		for line in out:
			var s := String(line).strip_edges()
			if s != "":
				_compiler_cache = s
				break
	return _compiler_cache

## 构建用的 PATH。
## 规则: **PATH 上已经有能跑的 g++ 就一个字节都不动**。
## 曾经无条件把探测到的 MinGW bin 前置, 结果在本机把 PATH 里更好的工具链(LLVM-MinGW)挤掉,
## 换上的 w64devkit GCC 是关掉 LTO 编的 —— production=yes 会解析成 lto=full, 于是
## 'cc1plus.exe: error: LTO support has not been enabled in this configuration' 全军覆没。
## 只有当 PATH 上根本没有编译器时, 才把探测到的 bin 前置(并保留原 PATH, 免得挤掉 python/git)。
static func build_path() -> String:
	var cur := OS.get_environment("PATH")
	if OS.get_name() != "Windows":
		return cur
	if compiler_on_path() != "":
		return cur
	var bin := mingw_bin()
	if bin == "":
		return cur
	var sep := ";"
	if cur == "":
		return bin
	return bin + sep + cur

## 本次构建的并行度: 0=自动(核数, 限制在 [2,16])
static func resolve_jobs(want: int) -> int:
	if want > 0:
		return want
	return clampi(OS.get_processor_count(), 2, 16)
