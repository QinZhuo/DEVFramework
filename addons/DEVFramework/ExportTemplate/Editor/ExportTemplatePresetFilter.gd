@tool
class_name ExportTemplatePresetFilter
extends EditorExportPlugin

## 导出时做三件事, 目标都是"用户不用去导出面板手填模板路径或密钥":
## 1. 把 custom_template/release 与 /debug 指向本模块编好的模板;
## 2. 把密钥临时注入进程环境变量 GODOT_SCRIPT_ENCRYPTION_KEY, 导出后撤回;
## 3. 模板缺失 / 预设不对 / 模板与密钥不一致时给出可读警告, 而不是让导出甩一句引擎原始错误。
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

## 覆写的两个选项: release 与 debug 都指到同一份加密模板。
## debug 导出没必要单独一份模板 —— prepare_template 只看 p_debug 选 custom_debug/custom_release
## (editor_export_platform_pc.cpp:161-170), 两者的差别仅在于"模板复制出来的名字",
## 用完即弃; 而 is_debug_features 决定的是 .pck 里放 .gdc 还是别的东西, 不影响模板。
## 所以 debug 槽位空着会让 项目→导出(Debug) 回落到官方模板(不加密), 这里一并接管。
const OPTION_RELEASE := "custom_template/release"
const OPTION_DEBUG := "custom_template/debug"

## 导出插件的 platform 名(get_os_name) → 本模块平台名。
## Windows Desktop 是 "Windows"(platform/windows/export/export.cpp:56)、 Linux 是 "Linux"(:46)、
## macOS 是 "macOS"(platform/macos/export/export_plugin.h:137-139)。
const OS_NAME_TO_PLATFORM := {"windows": "windows", "linux": "linuxbsd", "macos": "macos"}

var _dir := ExportTemplateBuildTool.OUTPUT_DIR

## 设置模板目录(相对项目根或绝对路径)
func set_dir(dir: String) -> void:
	_dir = dir if dir.strip_edges() != "" else ExportTemplateBuildTool.OUTPUT_DIR

## EditorExportPlugin 要求重写: 不重写时导出会报错
func _get_name() -> String:
	return "DEVFramework Encrypted Template"

## 不重写就恒为 false, 覆写永远不生效
func _supports_platform(p_platform):
	if p_platform == null:
		return false
	return OS_NAME_TO_PLATFORM.has(String(p_platform.get_os_name()).to_lower())

## 覆写值: { "custom_template/release": <绝对路径>, "custom_template/debug": <同一路径> }
## 只在"本机就是目标平台"且模板已存在时覆写 —— 跨平台导出(在 Windows 上导 macOS)拿不到
## 本机编译的模板, 也不该去猜, 交给预设里原有的路径(editor_export_platform_pc.cpp:113-118:
## custom 路径不存在会直接判失败, 所以不能硬塞)。
func _get_export_options_overrides(p_platform) -> Dictionary:
	if p_platform == null:
		return {}
	var plat := String(OS_NAME_TO_PLATFORM.get(String(p_platform.get_os_name()).to_lower(), ""))
	if plat == "" or plat != ExportTemplateBuildTool.host_platform():
		return {}
	var name := ExportTemplateDeployTool.file_name(plat, ExportTemplateBuildTool.TARGET_LABEL, ExportTemplateBuildTool.template_arch(plat))
	if name == "":
		return {}
	var path := _abs_dir().path_join(name)
	# 模板还没编出来就不要覆写: 否则导出直接失败
	# (editor_export_platform_pc.cpp:113-118 "Custom release template not found")
	if not FileAccess.file_exists(path):
		return {}
	return {OPTION_RELEASE: path, OPTION_DEBUG: path}

## 警告贴在 custom_template/release 与 /debug 上(编辑器 inspector 用 property warning 展示,
## editor_export_preset.cpp:140-162), 同时进 can_export 的错误串
## (editor_export_platform.cpp:2550-2580) —— 这是导出前唯一能说话的钩子。
func _get_export_option_warning(p_platform, p_option: String) -> String:
	if (p_option != OPTION_RELEASE and p_option != OPTION_DEBUG) or p_platform == null:
		return ""
	var plat := String(OS_NAME_TO_PLATFORM.get(String(p_platform.get_os_name()).to_lower(), ""))
	if plat == "":
		return ""
	var msgs: Array[String] = []
	var overriding := false
	if plat == ExportTemplateBuildTool.host_platform():
		var name := ExportTemplateDeployTool.file_name(plat, ExportTemplateBuildTool.TARGET_LABEL, ExportTemplateBuildTool.template_arch(plat))
		var path := _abs_dir().path_join(name)
		if not FileAccess.file_exists(path):
			msgs.append("加密导出模板尚未编译: 项目→工具→EditorScript→「编译加密导出模板」点一下, 否则这次导出用的是官方模板(未加密)。")
		else:
			overriding = true
			# 模板与当前密钥/引擎版本对不上: 导出会成功但游戏启动崩 MD5, 必须提前说
			var why := ExportTemplateMetaTool.mismatch(path)
			if why != "":
				msgs.append("加密导出模板 %s , 请重新编译后再导出。" % why)
	else:
		msgs.append("当前平台(%s)的模板需在 %s 本机用本模块编译; 本机是 %s, 无法代为校验。" % [plat, plat, ExportTemplateBuildTool.host_platform()])
	# 只在"我们没有接管"时才提预设里的旧路径: 接管之后预设值根本不参与导出,
	# 再报"旧模板失效"就是误报
	if not overriding:
		for p in ExportTemplatePresetTool.template_paths():
			if not FileAccess.file_exists(p):
				msgs.append("预设里的 custom_template/release 指向已失效的旧模板: %s" % p)
	var problem := ExportTemplatePresetTool.problem()
	if problem != "":
		msgs.append(problem)
	return "\n".join(msgs)

## 导出开始: 注入密钥。此时 preset 已绑定(editor_export_platform.cpp:806-816)
func _export_begin(p_features, p_is_debug: bool, p_path: String, p_flags: int) -> void:
	ExportTemplateKeyTool.push_to_env()

## 导出结束(含失败路径): 撤回注入, 把环境还原成用户原来的样子
func _export_end() -> void:
	ExportTemplateKeyTool.pop_env()

func _abs_dir() -> String:
	var d := _dir.strip_edges()
	if d.begins_with("res://"):
		return ProjectSettings.globalize_path(d)
	if d.is_absolute_path():
		return d
	return ProjectSettings.globalize_path("res://" + d.trim_prefix("/"))
