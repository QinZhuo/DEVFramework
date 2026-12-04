@tool
class_name ExportTemplatePresetFilter
extends EditorExportPlugin

## 导出时接管 custom_template/release 与 /debug 指向本模块编好的模板, 并临时注入 GODOT_SCRIPT_ENCRYPTION_KEY
## 后撤回; 模板缺失/预设不对/模板与密钥不一致时给可读警告; 脚本导出模式是 Text 时报错(那等于把明文源码打进包)。
## **不改项目文件**: export_presets.cfg 只读, 由人去 项目→导出 勾(引擎没给脚本打开它的接口, 见 Readme 坑 #9)。
## 引擎依据(4.7.2): _get_export_options_overrides 写 value_overrides, 而 _get 先查它(editor_export_preset.cpp:55-59,
## :226-254); 导出期密钥优先读环境变量(:1139-1145)而 OS.set_environment 只影响本进程; _export_begin 在
## prepare_template 与 export_project_data 之前触发(:141-153), 所以注入的密钥一定赶得上。

## release 与 debug 都指同一份加密模板: prepare_template 只看 p_debug 选槽位, 差别仅在模板复制出来的名字;
## debug 槽位空着会让 项目→导出(Debug) 回落到官方未加密模板, 所以一并接管。
const OPTION_RELEASE := "custom_template/release"
const OPTION_DEBUG := "custom_template/debug"

## 导出插件的 platform 名(get_os_name) → 本模块平台名: Windows Desktop 是「Windows」
## (platform/windows/export/export.cpp:56)、Linux 是「Linux」(:46)、macOS 是「macOS」(platform/macos/export/export_plugin.h:137-139)。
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

## 该平台在**本项目 export_templates 目录里**的那份模板, 没有返回空串 —— 查的是项目目录(已入库)而非
## 本机能不能编: macOS 模板在 Mac 上编好后提交, Windows 端拉下来就该能直接用它导出 macOS 包。
func _template_for(plat: String) -> String:
	var dir := _abs_dir()
	var found := ExportTemplateDeployTool.existing_template(dir, plat, ExportTemplateBuildTool.TARGET_LABEL)
	if found == "":
		return ""
	return dir.path_join(found)

## 覆写值: { custom_template/release: <绝对路径>, custom_template/debug: <同一路径> }
## **跨平台也要覆写**: 预设里存的是出包那台机器的绝对路径(如 /Users/hyher/Documents/.../export_templates),
## 在别的系统上永远不存在, 于是「Win 端一键导出 Win + Mac」直接死在「无法找到导出的模板应用」, 而那份 zip
## 就在本项目的 export_templates 里。判据只有一条: 本项目目录里有这个平台的模板就指过去, 与当前操作系统无关。
## 文件不存在就不覆写 —— 引擎对 custom 路径不存在直接判失败(editor_export_platform_pc.cpp:113-118), 硬塞只会让导出莫名其妙地失败。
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

## 警告贴在 custom_template/release 与 /debug 上(编辑器 inspector 以 property warning 展示,
## editor_export_preset.cpp:140-162)同时进 can_export 的错误串 —— 这是导出前唯一能说话的钩子。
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
		# 只在「我们没有接管」时才提预设里的旧路径: 接管之后预设值根本不参与导出, 再报就是误报
		var problem := ExportTemplatePresetTool.problem()
		if problem != "":
			msgs.append(problem)
	return "\n".join(msgs)

## 导出开始: 注入密钥。此时 preset 已绑定(editor_export_platform.cpp:806-816)
func _export_begin(p_features, p_is_debug: bool, p_path: String, p_flags: int) -> void:
	_warn_plain_text_scripts(p_is_debug)
	ExportTemplateKeyTool.push_to_env()

## 防呆: 脚本导出模式选了 Text 就等于把完整源码与注释打进包。
## 这一项在导出对话框里是普通下拉框(project_export.cpp:454-455 读取、:719-727 写回), **不在预设的 properties 里**,
## 所以 _get_export_option_warning 不会被问到(那条路只服务属性面板), 只能在 _export_begin 里喊一嗓子。
## 不替用户改预设: 改预设等于趁人之危动项目文件。这里只报, 不修。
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
