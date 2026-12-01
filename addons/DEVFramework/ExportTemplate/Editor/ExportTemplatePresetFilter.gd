@tool
class_name ExportTemplatePresetFilter
extends EditorExportPlugin

## 导出时做四件事, 目标都是"用户不用去导出面板手填模板路径或密钥、也不会把源码漏出去":
## 1. 把 custom_template/release 与 /debug 指向本模块编好的模板;
## 2. 把密钥临时注入进程环境变量 GODOT_SCRIPT_ENCRYPTION_KEY, 导出后撤回;
## 3. 模板缺失 / 预设不对 / 模板与密钥不一致时给出可读警告, 而不是让导出甩一句引擎原始错误;
## 4. 脚本导出模式被改成 Text 时报错(那等于把明文源码与注释打进包, 见 `_warn_plain_text_scripts`)。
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

## 该平台在**本项目 export_templates 目录里**的那份模板; 没有返回空串。
## 注意这里查的是项目自己的目录(已入库), 不是"本机能不能编":
## macOS 模板在 Mac 上编好后提交, Windows 端拉下来就应该能直接用它导出 macOS 包。
func _template_for(plat: String) -> String:
	var dir := _abs_dir()
	var found := ExportTemplateDeployTool.existing_template(dir, plat, ExportTemplateBuildTool.TARGET_LABEL)
	if found == "":
		return ""
	return dir.path_join(found)

## 覆写值: { "custom_template/release": <绝对路径>, "custom_template/debug": <同一路径> }
##
## **跨平台也要覆写**: 预设里存的是"当初出包那台机器"的绝对路径 —— Showdown 的 macOS 预设写的
## 是 /Users/hyher/Documents/.../export_templates/..., 在 Windows 上永远不存在, 于是
## "Win 端一键导出 Win + Mac"会直接死在
##   ERROR: 准备模板: 无法找到导出的模板应用 "…/Users/hyher/…zip"
## 而那份 zip 就在本项目的 export_templates 里(入库的, 45 MB)。
## 所以判据只有一条: **本项目目录里有这个平台的模板就指过去**, 与当前操作系统无关。
## 文件不存在就不覆写 —— 引擎对"custom 路径不存在"是直接判失败
## (editor_export_platform_pc.cpp:113-118 / platform/macos/export/export_plugin.cpp:2476-2481),
## 硬塞一个不存在的路径只会让导出莫名其妙地失败。
func _get_export_options_overrides(p_platform) -> Dictionary:
	if p_platform == null:
		return {}
	var plat := String(OS_NAME_TO_PLATFORM.get(String(p_platform.get_os_name()).to_lower(), ""))
	if plat == "":
		return {}
	var path := _template_for(plat)
	if path == "":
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
	var path := _template_for(plat)
	if path == "":
		if plat == ExportTemplateBuildTool.host_platform():
			msgs.append("加密导出模板尚未编译: 项目→工具→EditorScript→「编译加密导出模板」点一下, 否则这次导出用的是官方模板(未加密)。")
		else:
			msgs.append("项目里没有 %s 模板(%s), 须先在 %s 上编译并入库, 否则这次导出用的是官方模板(未加密)。" % [
				plat, ExportTemplateBuildTool.OUTPUT_DIR, plat])
	else:
		# 模板与当前密钥/引擎版本对不上: 导出会成功但游戏启动崩 MD5, 必须提前说
		var why := ExportTemplateMetaTool.mismatch(path)
		if why != "":
			msgs.append("加密导出模板 %s , 请重新编译后再导出。" % why)
		# 只在"我们没有接管"时才提预设里的旧路径: 接管之后预设值根本不参与导出,
		# 再报"旧模板失效"就是误报
		var problem := ExportTemplatePresetTool.problem()
		if problem != "":
			msgs.append(problem)
	return "\n".join(msgs)

## 导出开始: 注入密钥。此时 preset 已绑定(editor_export_platform.cpp:806-816)
func _export_begin(p_features, p_is_debug: bool, p_path: String, p_flags: int) -> void:
	_warn_plain_text_scripts(p_is_debug)
	ExportTemplateKeyTool.push_to_env()

## 防呆: 脚本导出模式选了 Text 就等于把完整源码与注释打进包。
##
## 引擎在导出对话框里把这一项做成了普通下拉框(editor/export/project_export.cpp:454-455 读取、
## :719-727 写回), 它**不在预设的 properties 里** ⇒ `_get_export_option_warning` 根本不会被问到
## (那条路只服务属性面板, 见 editor/export/editor_export_preset.cpp:139-166),
## 所以只能在 `_export_begin` 里喊一嗓子。
##
## 不替用户改预设: 改预设等于趁人之危动项目文件(和 `_PackMcpFilter` 改 ProjectSettings 不是一回事,
## 那个改的是内存里的导出期取值)。这里只报, 不修。
func _warn_plain_text_scripts(p_is_debug: bool) -> void:
	var preset := get_export_preset()
	if preset == null:
		return
	if preset.get_script_export_mode() != EditorExportPreset.MODE_SCRIPT_TEXT:
		return
	var msg := "脚本导出模式是 Text: 本次包里的 .gd 会以明文源码 + 全部注释的形式随包分发（含设计说明与注释里的数值线索）。" \
			+ "改回「Binary tokens (faster loading)」或「Compressed binary tokens (smaller files)」后重新导出。"
	if p_is_debug:
		push_warning("导出防呆 — " + msg)
	else:
		push_error("导出防呆 — " + msg)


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
