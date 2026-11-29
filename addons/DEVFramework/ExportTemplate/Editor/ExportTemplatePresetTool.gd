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
		# 一律看**本项目 export_templates 目录里那份**, 不看预设里那条路径。
		# 预设里存的是"当初出包那台机器"的绝对路径(Showdown 的 macOS 预设写的是
		# /Users/hyher/Documents/...), 换台机器就必然不存在; 而导出时
		# ExportTemplatePresetFilter 会把它覆写成项目目录里那份, 预设值根本不参与导出。
		# 用预设路径判"模板没了"是纯误报。
		var local := local_template(String(PRESET_PLATFORM_OS[plat]))
		if local == "":
			issues.append("%s 需要 %s 模板, 项目 %s 里没有(须先在 %s 上编译并入库; 否则导出会回落到官方模板, 不加密)" % [
				name, PRESET_PLATFORM_OS[plat], ExportTemplateBuildTool.OUTPUT_DIR, PRESET_PLATFORM_OS[plat]])
		elif custom == "":
			pass   # 预设没填但项目里有 —— 导出插件会接管, 不是问题
		else:
			# 模板里嵌的是哪把钥匙, 只能靠 sidecar 对账: 密钥换过之后旧模板必须重编
			var why := ExportTemplateMetaTool.mismatch(local)
			if why != "":
				issues.append("%s 的模板 %s" % [name, why])
	return "" if issues.is_empty() else "导出预设有问题: " + "; ".join(issues) + "。在 项目→导出 里修正后重新导出。"

## 项目产物目录里该平台已有的模板绝对路径; 没有返回空串。
## 用 existing_template 按平台前缀找, 不按本机架构拼名字: Apple Silicon 上打开 Windows 预设时,
## template_arch 会给出 arm64, 而项目里入库的往往是 x86_64(在 Windows/x86 机器上编的)。
static func local_template(platform: String) -> String:
	var dir := ProjectSettings.globalize_path("res://" + ExportTemplateBuildTool.OUTPUT_DIR)
	var found := ExportTemplateDeployTool.existing_template(dir, platform, ExportTemplateBuildTool.TARGET_LABEL)
	if found == "":
		return ""
	return dir.path_join(found)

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

## 每个平台预设各自的模板情况(体检用): [{platform, name, template, exists, note}]
## 与 problem() 同一口径: template 报项目目录里那份, 不报预设里的旧路径。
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
		var os_name := String(PRESET_PLATFORM_OS[plat])
		var recorded := String(cfg.get_value(opt, "custom_template/release", "")).strip_edges()
		var local := local_template(os_name)
		var note := ""
		if local == "":
			note = "项目 %s 里没有 %s 模板, 须先在 %s 上编译并入库" % [ExportTemplateBuildTool.OUTPUT_DIR, os_name, os_name]
		else:
			note = ExportTemplateMetaTool.mismatch(local)
		out.append({
			"platform": plat,
			"name": String(cfg.get_value(sec, "name", sec)),
			"template": local if local != "" else recorded,
			"exists": local != "",
			"note": note,
		})
	return out
