@tool
class_name ExportTemplateDeployTool
extends RefCounted

## 编译产物落地: 从源码 bin/ 找出模板文件, 按 Godot 官方命名复制到目标目录。
## 官方命名见 platform/windows/export/export_plugin.cpp:375(windows_release_x86_64.exe)
## 与 editor/export/export_template_manager.cpp:403 的 file_list 对照。

## 平台 → 官方模板名前缀与扩展名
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

## 在 bin/ 里找本次构建产物: godot.<platform>.<target>.<arch>[.console].exe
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
			if low.begins_with(want):
				if low.contains(".console."):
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
static func file_name(platform: String, target: String, arch: String) -> String:
	var rule: Dictionary = PLATFORM_RULES.get(platform, {})
	if rule.is_empty():
		return ""
	var ext := String(rule["ext"])
	var arch_part := ""
	if bool(rule["arch_in_name"]) and arch != "":
		# 分隔符按平台不同, 见上方出处
		arch_part = ("_%s" % arch) if ext == ".exe" else (".%s" % arch)
	return "%s_%s%s%s" % [String(rule["prefix"]), String(TARGET_SEGMENT.get(target, target)), arch_part, ext]

## 复制到目标目录, 按官方名命名。返回 {ok, files: Array[{src,dst,mbytes}], reason}
static func deploy(copy_spec: Dictionary, out_dir: String, platform: String, target: String, arch: String) -> Dictionary:
	if PLATFORM_RULES.get(platform, {}).is_empty():
		return {"ok": false, "reason": "暂不支持平台: %s" % platform}
	if copy_spec.is_empty():
		return {"ok": false, "reason": "没找到编译产物(bin/ 下没有 %s.%s 的文件)" % [platform, target]}
	DirAccess.make_dir_recursive_absolute(out_dir)
	var name := file_name(platform, target, arch)
	if name == "":
		return {"ok": false, "reason": "暂不支持平台: %s" % platform}
	var base := name.get_basename() if name.get_extension() != "" else name
	var ext := name.substr(base.length())
	var files: Array = []
	var main_src := String(copy_spec["main"])
	var main_dst := out_dir.path_join(name)
	var r := _copy(main_src, main_dst)
	if not r["ok"]:
		return {"ok": false, "reason": "复制主产物失败: %s" % r.get("reason", "")}
	files.append(r)
	var console_src := String(copy_spec.get("console", ""))
	if console_src != "":
		var rc := _copy(console_src, out_dir.path_join(base + "_console" + ext))
		if rc["ok"]:
			files.append(rc)
	var mb := float(r["mbytes"])
	if mb < MIN_TEMPLATE_MB:
		return {
			"ok": false, "files": files,
			"reason": "产物仅 %.1f MB, 正常模板应 ≥ %.0f MB(链接失败或 SCons 缓存残留)" % [mb, MIN_TEMPLATE_MB],
		}
	return {"ok": true, "files": files, "name": name}

## 单文件复制 + 体积校验
static func _copy(src: String, dst: String) -> Dictionary:
	var fsrc := FileAccess.open(src, FileAccess.READ)
	if fsrc == null:
		return {"ok": false, "reason": "打不开源文件: %s" % src}
	var bytes := fsrc.get_buffer(fsrc.get_length())
	fsrc.close()
	var fdst := FileAccess.open(dst, FileAccess.WRITE)
	if fdst == null:
		return {"ok": false, "reason": "写不了目标文件: %s" % dst}
	fdst.store_buffer(bytes)
	fdst.close()
	if not FileAccess.file_exists(dst):
		return {"ok": false, "reason": "写入后目标文件不存在: %s" % dst}
	var mb := bytes.size() / 1048576.0
	return {"ok": true, "src": src, "dst": dst, "mbytes": snappedf(mb, 0.1)}
