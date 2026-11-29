@tool
class_name ExportTemplateDeployTool
extends RefCounted

## 编译产物落地: 从源码 bin/ 找出模板文件, 按 Godot 官方命名复制到目标目录。
## 官方命名见 platform/windows/export/export_plugin.cpp:374-376(windows_<target>_<arch>.exe)
## 与 editor/export/export_template_manager.cpp:396-426 的 file_list 对照。

## 平台 → 官方模板名前缀与扩展名。
## arch_in_name 决定分隔符: Windows 用 "_x86_64", Linux 用 ".x86_64"(见 file_name)。
const PLATFORM_RULES := {
	"windows": {"prefix": "windows", "ext": ".exe", "arch_in_name": true},
	"linuxbsd": {"prefix": "linux", "ext": "", "arch_in_name": true},
}
## SCons 产物名 → 官方模板名的 target 段映射
const TARGET_SEGMENT := {"template_release": "release", "template_debug": "debug"}
## 官方模板名的架构段写法(注意 Windows 用 "_x86_64", Linux 用 ".x86_64"):
## editor/export/export_template_manager.cpp:403 windows_release_x86_64.exe
## editor/export/export_template_manager.cpp:425 linux_release.x86_64
## 模板体积下限(MB): 低于它基本等于链接失败或残留旧文件
const MIN_TEMPLATE_MB := 10.0

## macOS 自定义模板是**整包 zip**(platform/macos/export/export_plugin.cpp:1926-2050 逐条解包,
## 每条先去掉 "macos_template.app/" 前缀再写进 .app), 不是单个可执行文件。
## 外壳取自源码树的 misc/dist/macos_template.app; 里面的 Info.plist 全是 $binary/$name
## 占位符, 导出期由 _fix_plist 替换, 必须原样带进去。
const MACOS_APP_DIR := "misc/dist/macos_template.app"
const MACOS_TEMPLATE_PREFIX := "macos_template.app/"
const MACOS_BINARY_DIR := "Contents/MacOS/"
## universal 二进制由 lipo 合并; lipo 随 Xcode 命令行工具装在 /usr/bin
const LIPO := "/usr/bin/lipo"
## ZIPPacker.start_file 的 permissions 是 FileAccess.UnixPermissionFlags 位域, 不是 POSIX 八进制数。
## 本模块最初写成 0644 / 0755 —— GDScript 里那是**十进制** 644 / 755, 落到 zip 的 external_fa
## 就成了 0o1204 / 0o1363 这种乱权限(实测 zipinfo 显示 --w----r--), 手工解压后二进制不可读。
## 用枚举常量拼: READ_OWNER=0x100, WRITE_OWNER=0x080, EXECUTE_OWNER=0x040, READ_GROUP=0x020,
## EXECUTE_GROUP=0x008, READ_OTHER=0x004, EXECUTE_OTHER=0x001(core/io/file_access.h:65-78)。
## zip_packer.cpp:96-102 会再 |0100000 并 <<16 写进 external_fa, version-made-by 固定 0x0314(Unix),
## 所以 external_fa 高 16 位就是标准 st_mode, unzip / zipinfo / macOS Finder 都按 POSIX 解。
const PERM_FILE := (
	FileAccess.UNIX_READ_OWNER | FileAccess.UNIX_WRITE_OWNER
	| FileAccess.UNIX_READ_GROUP | FileAccess.UNIX_READ_OTHER
)
const PERM_EXEC := (
	PERM_FILE | FileAccess.UNIX_EXECUTE_OWNER
	| FileAccess.UNIX_EXECUTE_GROUP | FileAccess.UNIX_EXECUTE_OTHER
)

## bin/ 里属于 <platform>/<target>/<arch> 的产物文件。返回 {main, console}, 找不到返回空字典。
## - 精确到段边界: 只认 bin/godot.<platform>.<target>.<arch> 开头、后面紧跟 "." 或结束的文件名。
##   否则同一平台带 .llvm / .double 后缀的另一套产物也会被当成本次的(实测本机 bin/ 里同时有
##   godot.windows.template_release.x86_64.llvm.exe 与去掉 .llvm 的 .exe)。
## - 取最新: 同名变体多条时按 mtime 取最新的一条。
## - console 两种写法都认: SCons 出 ".console.", 官方模板是 "_console"
##   (editor_export_platform_pc.cpp:177-184 的 wrapper_extensions 两种都收)。
##
## 早期版本还有个 start_ms 参数(只收本次构建之后修改的文件), 已删除: SCons 认为无需重链接时
## 不会碰产物, 那个过滤会把"其实好好的产物"判成不存在, 让一次成功构建变成失败。
static func find_output(source_dir: String, platform: String, target: String, arch: String) -> Dictionary:
	var bin_dir := source_dir.path_join("bin")
	var want := "godot.%s.%s" % [platform, target]
	if arch != "":
		want += ".%s" % arch
	var main := ""
	var console := ""
	var dir := DirAccess.open(bin_dir)
	if dir == null:
		return {}
	dir.include_hidden = true
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "":
		if not dir.current_is_dir():
			var full := bin_dir.path_join(entry)
			var low := entry.to_lower()
			if low.begins_with(want) and (low.length() == want.length() or low[want.length()] == "." or low.begins_with(want + "_console")):
				if low.contains(".console.") or low.contains("_console."):
					if console == "" or FileAccess.get_modified_time(full) > FileAccess.get_modified_time(console):
						console = full
				elif main == "" or FileAccess.get_modified_time(full) > FileAccess.get_modified_time(main):
					main = full
		entry = dir.get_next()
	dir.list_dir_end()
	if main == "":
		return {}
	return {"main": main, "console": console}

## 官方模板文件名。Windows: windows_release_x86_64.exe; Linux: linux_release.x86_64
## macOS 是整包: godot.macos.template_release.universal.zip —— 沿用旧工具的命名,
## 项目预设里的 custom_template/release 与已有 .tplmeta 都指向这个名字, 改名等于让它们全部失效。
static func file_name(platform: String, target: String, arch: String) -> String:
	if platform == "macos":
		return "godot.macos.%s.%s.zip" % [target, arch]
	var rule: Dictionary = PLATFORM_RULES.get(platform, {})
	if rule.is_empty():
		return ""
	var ext := String(rule["ext"])
	var arch_part := ""
	if bool(rule["arch_in_name"]) and arch != "":
		# 分隔符按平台不同, 见上方出处
		arch_part = ("_%s" % arch) if ext == ".exe" else (".%s" % arch)
	return "%s_%s%s%s" % [String(rule["prefix"]), String(TARGET_SEGMENT.get(target, target)), arch_part, ext]

## 复制到目标目录, 按官方名命名。返回 {ok, files: Array[{src,dst,mbytes}], name, reason}
## source_dir 只有 macOS 用得上(要去源码树找 misc/dist/macos_template.app 外壳), 其余平台不传也行。
static func deploy(copy_spec: Dictionary, out_dir: String, platform: String, target: String, arch: String, source_dir := "") -> Dictionary:
	if platform == "macos":
		return deploy_macos(String(copy_spec.get("main", "")), out_dir, source_dir, target, arch)
	if PLATFORM_RULES.get(platform, {}).is_empty():
		return {"ok": false, "reason": "暂不支持平台: %s" % platform}
	if copy_spec.is_empty():
		return {"ok": false, "reason": "没找到编译产物(bin/ 下没有 %s.%s 的文件)" % [platform, target]}
	var name := file_name(platform, target, arch)
	if name == "":
		return {"ok": false, "reason": "暂不支持平台: %s" % platform}
	DirAccess.make_dir_recursive_absolute(out_dir)
	# 输出目录必须带 .gdignore: 否则编辑器会把里面的 .exe/.zip 收进资源树,
	# 导出的 pck 里就会带上几十 MB 模板(官方模板目录自己也放了一份,
	# editor/export/export_template_manager.cpp:1453)。
	write_gdignore(out_dir)
	var ext := name.get_extension()
	var base := name.trim_suffix("." + ext) if ext != "" else name
	var files: Array = []
	var r := _copy(String(copy_spec["main"]), out_dir.path_join(name))
	if not r["ok"]:
		return {"ok": false, "reason": "复制主产物失败: %s" % r.get("reason", "")}
	files.append(r)
	var console_src := String(copy_spec.get("console", ""))
	if console_src != "":
		var rc := _copy(console_src, out_dir.path_join(base + "_console" + ("." + ext if ext != "" else "")))
		if rc["ok"]:
			files.append(rc)
	var mb := float(r["mbytes"])
	if mb < MIN_TEMPLATE_MB:
		return {
			"ok": false, "files": files,
			"reason": "产物仅 %.1f MB, 正常模板应 >= %.0f MB(链接失败或 SCons 缓存残留)" % [mb, MIN_TEMPLATE_MB],
		}
	return {"ok": true, "files": files, "name": name}

## 在产物目录里找**该平台已有的模板文件名**; 没有返回空串。
##
## 为什么不直接用 file_name(platform, target, template_arch(platform)):
## template_arch 对非 macOS 返回的是**本机**架构。于是 Apple Silicon 上打开一个 Windows
## 预设时, 会去找 windows_release_arm64.exe —— 而项目里入库的是 windows_release_x86_64.exe
## (在 Windows 上编的), 结果"有模板却找不到", 导出回落到官方模板(未加密)。
## 项目里同一平台通常只有一份模板(架构由编译它的那台机器决定), 所以按平台前缀找即可,
## 不猜架构。
static func existing_template(dir_abs: String, platform: String, target: String) -> String:
	var seg := String(TARGET_SEGMENT.get(target, target))
	var prefix := ""
	var suffix := ""
	var skip := ""
	match platform:
		"macos":
			prefix = "godot.macos.%s." % target
			suffix = ".zip"
		"windows":
			prefix = "windows_%s_" % seg
			suffix = ".exe"
			skip = "_console"
		"linuxbsd":
			prefix = "linux_%s." % seg
			suffix = ""
			skip = "_console"
		_:
			return ""
	var best := ""
	var best_ms := -1.0
	var dir := DirAccess.open(dir_abs)
	if dir == null:
		return ""
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "":
		var low := entry.to_lower()
		var ok := not dir.current_is_dir() and low.begins_with(prefix) and low.ends_with(suffix)
		if ok and skip != "" and low.contains(skip):
			ok = false
		# Linux 模板名没有扩展名, suffix="" 会让 endswith 恒真 —— 必须单独挡住另外两类文件:
		# .tplmeta 是 sidecar(它不是模板), ".console." 是控制台版本(由 PC 导出的 wrapper 列表决定)
		if ok and low.ends_with(ExportTemplateMetaTool.SUFFIX):
			ok = false
		if ok and suffix == "" and (low.contains(".console.") or low.contains(".llvm") or low.contains(".double")):
			ok = false
		if ok:
			var ms := float(FileAccess.get_modified_time(dir_abs.path_join(entry)))
			if ms > best_ms:
				best_ms = ms
				best = entry
		entry = dir.get_next()
	dir.list_dir_end()
	return best

## 保证目录里有 .gdignore(内容为空即可)
static func write_gdignore(dir: String) -> void:
	var path := dir.path_join(".gdignore")
	if FileAccess.file_exists(path):
		return
	DirAccess.make_dir_recursive_absolute(dir)
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f != null:
		f.close()

## 单文件复制 + 体积校验。
## 体积直接问源文件, 不再 get_buffer(get_length()) 把 90 MB 读进 GDScript 内存只为换算 MB。
static func _copy(src: String, dst: String) -> Dictionary:
	var fsrc := FileAccess.open(src, FileAccess.READ)
	if fsrc == null:
		return {"ok": false, "reason": "打不开源文件: %s" % src}
	var size := fsrc.get_length()
	fsrc.close()
	# 用引擎自己的 DirAccess::copy_absolute: 逐字节走 GDScript buffer 会明显拖慢构建收尾
	var err := DirAccess.copy_absolute(src, dst)
	if err != OK:
		return {"ok": false, "reason": "复制失败(%d): %s -> %s" % [err, src, dst]}
	if not FileAccess.file_exists(dst):
		return {"ok": false, "reason": "写入后目标文件不存在: %s" % dst}
	return {"ok": true, "src": src, "dst": dst, "mbytes": snappedf(size / 1048576.0, 0.1)}


# ── macOS: 两片 → universal → 整包 zip ────────────────────────────────
## 把 per-arch 产物合并成 universal 二进制, 输出名与 SCons 的命名规则一致:
## bin/godot.macos.<target>.universal。调用前必须确认两片都编出来了。
##
## 为什么必须自己 lipo: 引擎 platform/macos/detect.py:97 的 supported_arches 只有
## ["x86_64", "arm64"], arch=universal 会被 platform_methods.py:51-57 的 validate_arch
## 直接 sys.exit(255) —— universal 不是 SCons 的合法取值, 只能各编一遍再合并。
static func assemble_macos(source_dir: String, target: String, arches: Array) -> Dictionary:
	var bin_dir := source_dir.path_join("bin")
	var out := bin_dir.path_join("godot.macos.%s.universal" % target)
	var args := PackedStringArray(["-create"])
	for a in arches:
		var slice := bin_dir.path_join("godot.macos.%s.%s" % [target, String(a)])
		if not FileAccess.file_exists(slice):
			return {"ok": false, "reason": "缺少 %s 的产物(SCons 没编出来?)" % slice.get_file()}
		args.append(slice)
	# 先删旧产物: lipo 失败时绝不能留下上一次的 universal 冒充本轮结果
	if FileAccess.file_exists(out):
		DirAccess.remove_absolute(out)
	args.append("-output")
	args.append(out)
	var lines: Array = []
	var code := OS.execute(LIPO, args, lines, true)
	if code != 0:
		return {"ok": false, "reason": "lipo 退出码 %d: %s" % [code, " ".join(PackedStringArray(lines)).strip_edges()]}
	if not FileAccess.file_exists(out):
		return {"ok": false, "reason": "lipo 没有产出 %s" % out}
	# 校验架构: lipo 拿到非 Mach-O 时也可能退 0, 只会把能认的那片装进去
	var got: Array = []
	OS.execute(LIPO, PackedStringArray(["-archs", out]), got, true)
	var archs := " ".join(PackedStringArray(got)).strip_edges()
	for a in arches:
		if not archs.split(" ").has(String(a)):
			return {"ok": false, "reason": "合并后的架构是 \"%s\", 缺少 %s" % [archs, String(a)]}
	var f := FileAccess.open(out, FileAccess.READ)
	if f == null:
		return {"ok": false, "reason": "读不到 %s" % out}
	var size := f.get_length()
	f.close()
	if size < MIN_TEMPLATE_MB * 1048576.0:
		return {"ok": false, "reason": "universal 产物仅 %.1f MB(链接失败?)" % (size / 1048576.0)}
	return {"ok": true, "path": out, "mbytes": snappedf(size / 1048576.0, 0.1)}

## macOS 模板落地: misc/dist/macos_template.app 外壳 + universal 二进制 → 整包 zip。
## 用引擎自带的 ZIPPacker(modules/zip, 默认 deflate), 不依赖外部 zip 命令。
##
## 目录条目不用自己写: ZIPPacker.start_file 见到带父目录的条目会自动补 add_directory
## (modules/zip/zip_packer.cpp:73-75, 同一次 open 内按 HashSet 去重), 所以包里会多出
## ".../Contents/" 这类 0 字节条目 —— 导出插件对它们 make_dir_recursive 后跳过, 无害。
## 权限照 PERM_FILE / PERM_EXEC 传, 让手工解压出来也是 rw-r--r-- / rwxr-xr-x;
## 导出期其实不看 zip 里的权限位 —— 编辑器按 Mach-O/LipO 内容判定后 chmod 0755
## (export_plugin.cpp:1595-1597, :2034-2036)。
static func deploy_macos(binary: String, out_dir: String, source_dir: String, target: String, arch: String) -> Dictionary:
	if binary == "" or not FileAccess.file_exists(binary):
		return {"ok": false, "reason": "没找到编译产物: %s" % binary}
	if source_dir == "":
		return {"ok": false, "reason": "缺少源码树路径, 无法读取 %s" % MACOS_APP_DIR}
	var app_dir := source_dir.path_join(MACOS_APP_DIR)
	if not DirAccess.dir_exists_absolute(app_dir):
		return {"ok": false, "reason": "源码树里没有 %s(导出模板外壳)" % MACOS_APP_DIR}
	var bf := FileAccess.open(binary, FileAccess.READ)
	if bf == null:
		return {"ok": false, "reason": "打不开 universal 二进制: %s" % binary}
	var bin_size := bf.get_length()
	bf.close()
	if bin_size < MIN_TEMPLATE_MB * 1048576.0:
		return {"ok": false, "reason": "universal 二进制仅 %.1f MB, 正常模板应 >= %.0f MB" % [bin_size / 1048576.0, MIN_TEMPLATE_MB]}
	var name := file_name("macos", target, arch)
	DirAccess.make_dir_recursive_absolute(out_dir)
	write_gdignore(out_dir)
	var zip_path := out_dir.path_join(name)
	# 先删旧包: ZIPPacker 每次都是新建, 但失败时残留的旧包会被下一次误当成新鲜产物
	if FileAccess.file_exists(zip_path):
		DirAccess.remove_absolute(zip_path)
	# 可执行文件名必须与预设的 binary_format/architecture 对得上:
	# export_plugin.cpp:1673 拼的是 "godot_macos_" + release/debug + "." + architecture
	var bin_entry := MACOS_BINARY_DIR + "godot_macos_%s.%s" % [String(TARGET_SEGMENT.get(target, target)), arch]
	var paths := _walk_files(app_dir)
	paths.append(bin_entry)
	var pk := ZIPPacker.new()
	if pk.open(zip_path, ZIPPacker.APPEND_CREATE) != OK:
		return {"ok": false, "reason": "无法创建 zip: %s" % zip_path}
	var failed := ""
	for rel in paths:
		var src := binary
		var mode := PERM_EXEC
		if rel != bin_entry:
			src = app_dir.path_join(rel)
			mode = PERM_FILE
		if not FileAccess.file_exists(src):
			failed = "读不到 %s" % src
			break
		var bytes := FileAccess.get_file_as_bytes(src)
		if pk.start_file(MACOS_TEMPLATE_PREFIX + rel, mode, int(FileAccess.get_modified_time(src))) != OK:
			failed = "zip 里建条目失败: %s" % rel
			break
		if pk.write_file(bytes) != OK or pk.close_file() != OK:
			failed = "写 zip 条目失败: %s" % rel
			break
	pk.close()
	if failed != "":
		if FileAccess.file_exists(zip_path):
			DirAccess.remove_absolute(zip_path)
		return {"ok": false, "reason": failed}
	# 自检: 包里必须有导出插件要找的那条可执行文件, 否则导出时报
	# "Requested template binary ... not found"(export_plugin.cpp:1974-1984)
	var want := MACOS_TEMPLATE_PREFIX + bin_entry
	var zr := ZIPReader.new()
	if zr.open(zip_path) != OK:
		return {"ok": false, "reason": "读不开刚写出的 zip: %s" % zip_path}
	var has_binary := false
	for entry in zr.get_files():
		if String(entry) == want:
			has_binary = true
			break
	zr.close()
	if not has_binary:
		DirAccess.remove_absolute(zip_path)
		return {"ok": false, "reason": "zip 里缺少 %s" % want}
	var zf := FileAccess.open(zip_path, FileAccess.READ)
	if zf == null:
		return {"ok": false, "reason": "zip 写完后读不到: %s" % zip_path}
	var zip_size := zf.get_length()
	zf.close()
	if zip_size <= 0:
		return {"ok": false, "reason": "zip 是空文件: %s" % zip_path}
	return {
		"ok": true,
		"files": [{"src": binary, "dst": zip_path, "mbytes": snappedf(zip_size / 1048576.0, 0.1)}],
		"name": name,
	}

## 递归列出目录下的文件(相对 root, 用 / 分隔), 顺序稳定; 跳过 .DS_Store 这类隐藏文件
static func _walk_files(root: String) -> Array[String]:
	var out: Array[String] = []
	_walk_into(root, "", out)
	out.sort()
	return out

static func _walk_into(root: String, rel: String, out: Array[String]) -> void:
	var dir := DirAccess.open(root if rel == "" else root.path_join(rel))
	if dir == null:
		return
	dir.include_hidden = false
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "":
		var child := entry if rel == "" else rel.path_join(entry)
		if dir.current_is_dir():
			_walk_into(root, child, out)
		elif not entry.begins_with("."):
			out.append(child)
		entry = dir.get_next()
	dir.list_dir_end()
