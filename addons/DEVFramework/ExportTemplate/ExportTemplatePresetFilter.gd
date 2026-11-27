@tool
class_name ExportTemplatePresetFilter
extends EditorExportPlugin

## 导出时做三件事, 目标都是"用户不用去导出面板手填模板路径或密钥":
## 1. 把 custom_template/release 指向本模块编好的模板;
## 2. 把密钥临时注入进程环境变量 GODOT_SCRIPT_ENCRYPTION_KEY, 导出后撤回;
## 3. 模板缺失 / 预设配置不对时给出可读警告, 而不是让导出甩一句引擎原始错误。
##
## **本插件不改项目文件**: export_presets.cfg 只读, 发现 encrypt_pck 没开或过滤器为空
## 只报警告, 由人去 项目→导出 勾(引擎没给脚本打开它的接口, 见 Readme 坑 #9)。
##
## 引擎侧依据(4.7.2):
## - EditorExportPreset::_get 先查 value_overrides(editor_export_preset.cpp:55-59),
##   value_overrides 来自 EditorExportPlugin::_get_export_options_overrides(:226-254);
## - 导出期密钥优先读环境变量(editor_export_platform.cpp:1139-1145, 常量在 editor_export_platform.h:49),
##   而 OS.set_environment 只影响本进程(platform/windows/os_windows.cpp:2081-2087);
## - _export_begin 在 prepare_template 与 export_project_data 之前触发
##   (editor_export_platform_pc.cpp:141-153), 所以注入的密钥一定赶得上;
## - 同一份 create_preset/export_pack 路径也一样(editor_export_platform.cpp:2464-2492)。

## 覆写目标: 只在 release 模板上生效
const OPTION_RELEASE := "custom_template/release"
## 本插件自己声明的开关, 会出现在预设的导出选项里
const OPTION_AUTO := "devframework/auto_template"
const DEFAULT_DIR := "export_templates"

var _dir := DEFAULT_DIR

## 设置模板目录(相对项目根或绝对路径)
func set_dir(dir: String) -> void:
	_dir = dir if dir.strip_edges() != "" else DEFAULT_DIR

## EditorExportPlugin 要求重写: 不重写时导出会报错
func _get_name() -> String:
	return "DEVFramework Encrypted Template"

## 不重写就恒为 false, 覆写永远不生效
func _supports_platform(p_platform):
	if p_platform == null:
		return false
	return ExportTemplateBuildTool.HOST_PLATFORM.values().has(String(p_platform.get_os_name()).to_lower())

## 声明一个用户可见的开关(导出面板的选项里会出现)
func _get_export_options(p_platform):
	if p_platform == null or not _supports_platform(p_platform):
		return []
	# 字典结构由引擎校验: "option"(PropertyInfo 字典) 与 "default_value" 必须同级
	# (editor/export/editor_export_plugin.cpp:288-299 缺一个就报 Missing required element 并丢弃该选项)
	return [{
		"option": {"name": OPTION_AUTO, "type": TYPE_BOOL},
		"default_value": true,
	}]

## 开关关掉时整个插件不参与覆写/注入。preset 未绑定时 get_option 会报错
## (editor_export_plugin.cpp:146-149 ERR_FAIL_COND_V(export_preset.is_null())), 故先查。
func _auto_enabled() -> bool:
	if get_export_preset() == null:
		return true
	var v = get_option(OPTION_AUTO)
	return true if v == null else bool(v)

## 覆写值: { "custom_template/release": <绝对路径> }
func _get_export_options_overrides(p_platform) -> Dictionary:
	if p_platform == null or not _auto_enabled():
		return {}
	var plat := String(p_platform.get_os_name()).to_lower()
	if not ExportTemplateBuildTool.HOST_PLATFORM.values().has(plat):
		return {}
	var arch := _arch()
	var name := ExportTemplateDeployTool.file_name(plat, "template_release", arch)
	if name == "":
		return {}
	var path := _abs_dir().path_join(name)
	# 模板还没编出来就不要覆写: 否则导出直接失败
	# (editor_export_platform_pc.cpp:113-118 "Custom release template not found")
	if not FileAccess.file_exists(path):
		return {}
	return {OPTION_RELEASE: path}

## 警告贴在选项上(编辑器 inspector 用 property warning 展示, editor_export_preset.cpp:140-162)。
## 这也进 can_export 的错误串(editor_export_platform.cpp:2550-2580), 所以是导出前唯一能说话的钩子。
func _get_export_option_warning(p_platform, p_option: String) -> String:
	if p_option != OPTION_AUTO or not _auto_enabled():
		return ""
	var msgs: Array[String] = []
	if not ExportTemplateBuildTool.template_ready():
		msgs.append("加密导出模板尚未编译: 底部面板 Template 里点「编译加密模板」, 否则这次导出用的是官方模板(未加密)。")
	# 预设里写死了 custom_template/release 且文件已不存在: 引擎会直接报
	# Custom release template not found(editor_export_platform_pc.cpp:113-118);
	# 本插件的覆写会盖掉它, 但要提醒用户那条路径是死的。
	for p in ExportTemplateBuildTool.preset_template_paths():
		if not FileAccess.file_exists(p):
			msgs.append("预设里的 custom_template/release 指向已失效的旧模板: %s (导出时本插件会改用 export_templates/ 下的新模板)" % p)
	var problem := ExportTemplateBuildTool.preset_problem()
	if problem != "":
		msgs.append(problem)
	return "\n".join(msgs)

## 导出开始: 注入密钥。此时 preset 已绑定(editor_export_platform.cpp:806-816)
func _export_begin(p_features, p_is_debug: bool, p_path: String, p_flags: int) -> void:
	if _auto_enabled() and bool(ProjectSettings.get_setting(ExportTemplateBuildTool.KEY_AUTO_KEY, true)):
		ExportTemplateKeyTool.push_to_env()

## 导出结束(含失败路径): 撤回注入, 把环境还原成用户原来的样子
func _export_end() -> void:
	ExportTemplateKeyTool.pop_env()

func _arch() -> String:
	var preset := get_export_preset()
	if preset != null and preset.has("binary_format/architecture"):
		var a := String(preset.get("binary_format/architecture")).strip_edges()
		if a != "":
			return a
	return "x86_64"

func _abs_dir() -> String:
	var d := _dir.strip_edges()
	if d.begins_with("res://"):
		return ProjectSettings.globalize_path(d)
	if d.is_absolute_path():
		return d
	return ProjectSettings.globalize_path("res://" + d.trim_prefix("/"))
