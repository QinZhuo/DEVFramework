@tool
class_name ExportTemplatePresetTool
extends RefCounted

## 导出预设体检: 只读 export_presets.cfg, 报告"哪里不对、怎么修", **绝不改写**。
##
## 为什么只能体检不能代劳(4.7.2 实测):
## - encrypt_pck 没有 setter: EditorExportPreset 只绑了 get_encrypt_pck
##   (editor/export/editor_export_preset.cpp:116), 且它不在 _get_property_list 里,
##   Object::set 走不到(只落到 values 字典);
## - EditorExport 单例没注册给脚本(editor/register_editor_types.cpp:177-182), 拿不到 preset 列表;
## - 直接改 export_presets.cfg 也行不通: 只有 add/remove_export_platform 才置
##   should_reload_presets(editor_export.cpp:143-152), 否则改完必须重启编辑器才生效。
## 用户也明确要求不许自动改项目文件 —— 所以这里一律只报。
##
## 单独成文件而不是塞在 BuildTool 里: 它是纯只读诊断, 被构建前体检与导出插件同时使用,
## 与"编排一次 20 分钟的编译"没有关系。

const PRESET_FILE := "res://export_presets.cfg"
## 导出插件的 platform 名(EditorExportPlatform::get_name) → 本模块平台名
const PRESET_PLATFORM_OS := {"Windows Desktop": "windows", "Linux": "linuxbsd", "macOS": "macos"}
## 已支持编译的平台(其余平台的预设只做提示)
const BUILDABLE := ["windows", "linuxbsd", "macos"]

## 读 export_presets.cfg; 文件不存在或读不了返回 null
static func load_config() -> ConfigFile:
	var abs_path := ProjectSettings.globalize_path(PRESET_FILE)
	if not FileAccess.file_exists(abs_path):
		return null
	var cfg := ConfigFile.new()
	return cfg if cfg.load(abs_path) == OK else null

## 预设体检: 有问题返回一句可读说明, 没问题返回空串
static func problem() -> String:
	var cfg := load_config()
	if cfg == null:
		return ""   # 还没有预设不算问题
	var i := 0
	var issues: Array[String] = []
	while cfg.has_section("preset.%d" % i):
		var sec := "preset.%d" % i
		i += 1
		var plat := String(cfg.get_value(sec, "platform", ""))
		if not PRESET_PLATFORM_OS.has(plat):
			continue
		var name := String(cfg.get_value(sec, "name", sec))
		if not bool(cfg.get_value(sec, "encrypt_pck", false)):
			issues.append("%s 未勾选 Encrypt Exported PCK" % name)
		if String(cfg.get_value(sec, "encryption_include_filters", "")).strip_edges() == "":
			issues.append("%s 的加密过滤器为空(空的等于一个字节都不加密)" % name)
		var custom := String(cfg.get_value(sec + ".options", "custom_template/release", "")).strip_edges()
		if custom == "":
			continue
		# 预设里存的是**出包那台机器**的路径: Showdown 的 macOS 预设写的是
		# /Users/hyher/Documents/.../export_templates/godot.macos....zip —— 那是 Mac 上的绝对路径,
		# 在 Windows 上永远不存在。而工作流本来就是"Win 端一键导出 Win + Mac",
		# 所以跨平台预设该看的是**本机 export_templates 里那份**能不能用, 而不是预设里那条旧路径。
		# (导出时 ExportTemplatePresetFilter 会跨平台覆写这两个槽位, 预设值根本不参与导出。)
		if String(PRESET_PLATFORM_OS[plat]) != ExportTemplateBuildTool.host_platform():
			var local := local_template(String(PRESET_PLATFORM_OS[plat]))
			if local == "":
				issues.append("%s 需要 %s 模板, 本机 %s 里没有(须先在 %s 上编译并入库)" % [
					name, PRESET_PLATFORM_OS[plat], ExportTemplateBuildTool.OUTPUT_DIR, PRESET_PLATFORM_OS[plat]])
			else:
				var why_local := ExportTemplateMetaTool.mismatch(local)
				if why_local != "":
					issues.append("%s 的模板 %s" % [name, why_local])
			continue
		if not FileAccess.file_exists(custom):
			issues.append("%s 指向的 custom_template/release 已不存在(%s)" % [name, custom])
		else:
			# 模板里嵌的是哪把钥匙, 只能靠 sidecar 对账: 密钥换过之后旧模板必须重编
			var why := ExportTemplateMetaTool.mismatch(custom)
			if why != "":
				issues.append("%s 的模板 %s" % [name, why])
	return "" if issues.is_empty() else "导出预设有问题: " + "; ".join(issues) + "。在 项目→导出 里修正后重新导出。"

## 本机产物目录里该平台的模板绝对路径; 没有返回空串
static func local_template(platform: String) -> String:
	var name := ExportTemplateDeployTool.file_name(platform, ExportTemplateBuildTool.TARGET_LABEL, ExportTemplateBuildTool.template_arch(platform))
	if name == "":
		return ""
	var path := ProjectSettings.globalize_path("res://" + ExportTemplateBuildTool.OUTPUT_DIR + "/" + name)
	return path if FileAccess.file_exists(path) else ""

## 预设中登记的 custom_template/release 路径(用于发现旧模板)
static func template_paths() -> Array[String]:
	var cfg := load_config()
	var out: Array[String] = []
	if cfg == null:
		return out
	var i := 0
	while cfg.has_section("preset.%d.options" % i):
		var p := String(cfg.get_value("preset.%d.options" % i, "custom_template/release", "")).strip_edges()
		if p != "" and not out.has(p):
			out.append(p)
		i += 1
	return out

## 每个平台预设各自的模板情况(跨平台体检用): [{platform, name, template, exists, note}]
static func platforms() -> Array:
	var cfg := load_config()
	var out: Array = []
	if cfg == null:
		return out
	var i := 0
	while cfg.has_section("preset.%d" % i):
		var sec := "preset.%d" % i
		var opt := sec + ".options"
		i += 1
		var plat := String(cfg.get_value(sec, "platform", ""))
		if not PRESET_PLATFORM_OS.has(plat):
			continue
		var custom := String(cfg.get_value(opt, "custom_template/release", "")).strip_edges()
		var os_name := String(PRESET_PLATFORM_OS[plat])
		var note := ""
		var exists := false
		if os_name != ExportTemplateBuildTool.host_platform():
			# 跨平台预设看本机 export_templates 里那份(Win 端一键导 Win + Mac 的工作流)
			var local := local_template(os_name)
			exists = local != ""
			note = ExportTemplateMetaTool.mismatch(local) if exists else "本机 %s 里没有 %s 模板, 须先在 %s 上编译并入库" % [
				ExportTemplateBuildTool.OUTPUT_DIR, os_name, os_name]
		elif custom == "":
			note = "未指定 custom_template/release(会回落到官方模板, 不加密)"
		elif not FileAccess.file_exists(custom):
			note = "模板文件不存在"
		else:
			exists = true
			note = ExportTemplateMetaTool.mismatch(custom)
		out.append({
			"platform": plat,
			"name": String(cfg.get_value(sec, "name", sec)),
			"template": custom,
			"exists": exists,
			"note": note,
		})
	return out
