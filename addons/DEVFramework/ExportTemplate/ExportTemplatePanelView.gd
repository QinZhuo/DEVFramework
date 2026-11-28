@tool
class_name ExportTemplatePanelView
extends Control

## 模板构建的底部面板: 环境与密钥体检、构建按钮、一键自检与实时日志。
## UI 全部代码搭建(框架惯例: 编辑器面板不建 .tscn), 构建逻辑一律委托 ExportTemplateBuildTool。
## 本面板不自动改项目文件(用户明确要求): 预设有问题时只说清哪里不对、去哪里点。
##
## 面板不暴露任何设置: 源码目录、输出目录、并行度、超时全部由代码约定好。
## 能点的只有"编译一次"和"看看现在什么状态"。

const MAX_LOG_LINES := 400
const POLL_INTERVAL_SEC := 0.5

var _log_path := ExportTemplateBuildTool.LOG_PATH

var _env_label: Label
var _key_label: Label
var _build_btn: Button
var _check_btn: Button
var _reveal_btn: Button
var _log_view: RichTextLabel
var _status: Label
var _poll_timer := 0.0
var _log_offset := 0
var _building := false

func _ready() -> void:
	name = "ExportTemplatePanelView"
	_build_ui()
	set_process(true)
	_refresh_env()

func _process(delta: float) -> void:
	_poll_timer += delta
	if _poll_timer < POLL_INTERVAL_SEC:
		return
	_poll_timer = 0.0
	_drain_log()

func _build_ui() -> void:
	var root := VBoxContainer.new()
	root.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(root)

	var bar := HBoxContainer.new()
	root.add_child(bar)

	_env_label = Label.new()
	_env_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_env_label.clip_text = true
	bar.add_child(_env_label)

	_key_label = Label.new()
	bar.add_child(_key_label)

	_build_btn = Button.new()
	_build_btn.text = "编译加密模板"
	_build_btn.tooltip_text = "编译宿主的 template_release 模板, 并把当前密钥嵌进去(默认做密钥加固)"
	_build_btn.pressed.connect(_on_build)
	bar.add_child(_build_btn)

	_check_btn = Button.new()
	_check_btn.text = "自检"
	_check_btn.tooltip_text = "检查源码树/Python/SCons/密钥/导出预设, 只报告不修改任何文件"
	_check_btn.pressed.connect(_on_check)
	bar.add_child(_check_btn)

	_reveal_btn = Button.new()
	_reveal_btn.text = "打开产物目录"
	_reveal_btn.pressed.connect(_on_reveal)
	bar.add_child(_reveal_btn)

	_status = Label.new()
	_status.text = "就绪"
	root.add_child(_status)

	_log_view = RichTextLabel.new()
	_log_view.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_log_view.scroll_following = true
	_log_view.bbcode_enabled = false
	root.add_child(_log_view)

## 环境探测: 版本 / 源码 / Python / SCons / MinGW 一行显示
func _refresh_env() -> void:
	_env_label.text = ExportTemplateProbeTool.describe(ExportTemplateBuildTool.source_dir())
	var r := ExportTemplateKeyTool.resolve()
	var key := String(r.get("key", ""))
	var src := ExportTemplateKeyTool.describe_source(String(r.get("source", "")))
	_key_label.text = "密钥: " + (ExportTemplateKeyTool.mask(key) if key != "" else "不可用") + " (" + src + ")"
	# 预设有问题时把自检按钮标黄, 引导用户去 项目→导出
	var problem := ExportTemplateBuildTool.preset_problem()
	if problem != "":
		_check_btn.add_theme_color_override("font_color", Color(1.0, 0.72, 0.25))
		_status.text = problem
	else:
		_check_btn.remove_theme_color_override("font_color")
		_status.text = "就绪"

func _on_build() -> void:
	if _building:
		return
	_building = true
	_build_btn.disabled = true
	_status.text = "构建中…(可继续用编辑器, 日志实时回显)"
	_log_view.clear()
	_log_offset = 0
	var r := await ExportTemplateBuildTool.build_now("")
	_building = false
	_build_btn.disabled = false
	_status.text = "完成" if bool(r.get("ok", false)) else "失败 — 见下方日志"
	_refresh_env()
	_drain_log()

## 只读自检: 不改任何文件
func _on_check() -> void:
	var lines: Array[String] = []
	var src_dir := ExportTemplateBuildTool.source_dir()
	lines.append("源码树: %s (%s)" % ["OK" if ExportTemplateProbeTool.source_ok(src_dir) else "不可用", src_dir])
	var py := ExportTemplateProbeTool.find_python()
	lines.append("Python: " + (py if py != "" else "找不到"))
	lines.append("SCons: " + ("OK" if py != "" and ExportTemplateProbeTool.scons_ok(py) else "不可用, 需要 pip install scons>=%s" % ExportTemplateProbeTool.SCONS_MIN))
	lines.append("MinGW: " + (ExportTemplateProbeTool.mingw_bin() if ExportTemplateProbeTool.mingw_bin() != "" else "未找到 g++.exe"))
	var r := ExportTemplateKeyTool.resolve()
	lines.append("密钥: %s 来源=%s" % [ExportTemplateKeyTool.mask(String(r.get("key", ""))), ExportTemplateKeyTool.describe_source(String(r.get("source", "")))])
	var multi := ExportTemplateKeyTool.project_keys()
	if multi.size() > 1:
		lines.append("警告: 项目里有 %d 把不同密钥" % multi.size())
	lines.append("产物: " + ("已编好 (" + ExportTemplateBuildTool.host_arch() + ")" if ExportTemplateBuildTool.template_ready() else "尚未编译"))
	# 每个平台预设各自的模板情况: 跨平台时能一眼看出"macOS 那份是旧钥匙编的"
	for row in ExportTemplateBuildTool.preset_platforms():
		var d := row as Dictionary
		lines.append("预设 %s: %s %s" % [
			String(d.get("name", "")),
			String(d.get("template", "")) if String(d.get("template", "")) != "" else "(未指定)",
			("— " + String(d.get("note", ""))) if String(d.get("note", "")) != "" else "OK",
		])
	lines.append("密钥加固: " + ("已启用" if ExportTemplateHardenTool.enabled() else "已关闭"))
	_log_view.clear()
	_log_view.add_text("\n".join(lines) + "\n")
	_status.text = "自检完成"

func _on_reveal() -> void:
	var path := ExportTemplateBuildTool.output_dir()
	DirAccess.make_dir_recursive_absolute(path)
	ExportTemplateDeployTool.write_gdignore(path)
	OS.shell_open(path)

## 尾读 build.log 追加到面板: 与 ExportTemplateProcessTool 的轮询解耦, 面板只看文件
func _drain_log() -> void:
	if not FileAccess.file_exists(_log_path):
		return
	var chunk := FileTool.read_new_lines(_log_path, _log_offset)
	var lines: PackedStringArray = chunk.get("lines", PackedStringArray())
	if lines.is_empty():
		return
	_log_offset = int(chunk.get("offset", _log_offset))
	for line in lines:
		_log_view.add_text(String(line) + "\n")
	var overflow := _log_view.get_line_count() - MAX_LOG_LINES
	while overflow > 0:
		_log_view.remove_paragraph(0)
		overflow -= 1
