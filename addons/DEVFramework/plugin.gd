@tool
extends EditorPlugin

# MCP 服务器由两个开关协作管理:

const DEF_TABLE_SCENE := "res://addons/DEVFramework/Core/Editor/DefTable/DefTableView.tscn"
## 虚拟机位 3D 视图可视化(仅编辑器加载, 故用路径而非全局类)
const CAMERA_GIZMO_SCRIPT := "res://addons/DEVFramework/Camera/Editor/VirtualCameraGizmo.gd"
## 虚拟机位取景器(底部面板, 预览机位看到的画面)
const CAMERA_VIEWFINDER_SCRIPT := "res://addons/DEVFramework/Camera/Editor/CameraViewfinder.gd"

const ScriptEpoch := preload("res://addons/DEVFramework/Core/Tool/ScriptEpochTool.gd")
const AUTOLOAD_NAME := "DevMCP"
const AUTOLOAD_PATH := "res://addons/DEVFramework/MCP/MCPDevServer.gd"
## 导出血 DevMCP autoload 用的键（导出时临时移除，避免编辑器专用脚本进正式包）
const EXPORT_AUTOLOAD_KEY := "autoload/DevMCP"

var _mcp: MCPDevServer
var _debugger_plugin: MCPDebuggerPlugin
var _ecs_debugger: ECSDebuggerPlugin
var _def_table: Control
var _camera_gizmo: EditorNode3DGizmoPlugin
var _camera_viewfinder: Control
var _camera_viewfinder_button: Button
var _pack_mcp_filter: EditorExportPlugin
var _template_filter: ExportTemplatePresetFilter

func _enter_tree() -> void:
	_register("dev_framework/log/enabled", TYPE_BOOL, true)
	_register("dev_framework/log/show_timestamps", TYPE_BOOL, false)
	_register("dev_framework/log/ignored_tags", TYPE_PACKED_STRING_ARRAY, PackedStringArray())
	_register("dev_framework/save_tool/encrypt_salt", TYPE_STRING, ProjectSettings.get_setting("application/config/name", "GodotProject"))
	# 编辑器兜底扫描烘焙产物的根目录（*_lightmap_set.res）
	_register("dev_framework/lightmap/scan_dir", TYPE_STRING, "res://Scenes")
	_register("dev_framework/mcp/enabled", TYPE_BOOL, true)
	_register("dev_framework/test/freshness", TYPE_STRING, "strict")
	# 旧的项目级端口。
	_register("dev_framework/mcp/port", TYPE_INT, 8931)
	_register("dev_framework/mcp/token", TYPE_STRING, "")
	_register("dev_framework/mcp/max_output_chars", TYPE_INT, MCPDevServer.DEFAULT_MAX_OUTPUT_CHARS)
	# get_scene_tree 默认展开深度(UI 层级深的项目可调小, 避免一次拉平整片子树)
	_register("dev_framework/mcp/scene_tree_depth", TYPE_INT, 8)
	# 调试分支名(英文逗号分隔多个; 命中即视为 debug 环境, 空=正式分支)
	_register("dev_framework/debug/branch_names", TYPE_STRING, "")
	_register("dev_framework/mcp/log_tool_results", TYPE_BOOL, false)
	# 破坏性工具(delete/move/remove_node/eval_code/restart…)执行前是否要人在客户端确认。
	# 只有客户端声明支持 elicitation 时才会真的问人, 否则按直接执行处理。
	_register("dev_framework/mcp/confirm_destructive", TYPE_BOOL, true)
	# 游戏调用单次等待上限: 编辑器等游戏经调试线回包, 以及 run_tests(process=game) 的单次阻塞
	_register("dev_framework/mcp/game_call_timeout_ms", TYPE_INT, MCPDevServer.DEFAULT_GAME_CALL_TIMEOUT_MS)
	# 运行时服务器: 勾选后**导出包/独立运行**进程复用同一端口(mcp/port), 自动注册运行时
	_register("dev_framework/mcp/runtime_enabled", TYPE_BOOL, false)
	# 项目侧 provider: 列出项目自定义 MCP 工具域的 .gd 路径(每个提供 static register(add_tool…
	_register("dev_framework/mcp/providers", TYPE_PACKED_STRING_ARRAY, PackedStringArray())
	# 多实例中枢: 同时打开多个装了本框架的编辑器时, 只有一个能占住 hub_port 并成为"中枢"。
	_register("dev_framework/mcp/hub", TYPE_BOOL, true)
	# 中枢端口:**全机器唯一的通用端口**, 所有项目一律不写、统一走这个默认值。
	_register("dev_framework/mcp/hub_port", TYPE_INT, MCPDevServer.DEFAULT_HUB_PORT)
	# 加密导出模板一条设置都没有: 源码固定 <项目根>/../godot_source, 输出固定 export_templates,
	# 并行度/超时/Python 解释器自动探测, 密钥加固恒开 —— 全是"没有第二种合理选择"的东西
	# 先开启 MCP 调试服务器, 避免后续初始化(工具菜单/DefTable)出错时阻断调试链路
	_set_mcp_enabled(true)
	# 导出过滤: 未勾选 runtime_enabled 时, 正式包剔除 DevMCP autoload(零 MCP 入口)。
	_pack_mcp_filter = _PackMcpFilter.new(EXPORT_AUTOLOAD_KEY, "dev_framework/mcp/runtime_enabled")
	add_export_plugin(_pack_mcp_filter)
	# 加密模板: 编好后自动把 custom_template/release 指向它, 导出时再注入密钥
	_setup_export_template_filter()
	# 所有编辑器工具统一由 Tool 目录下 extends EditorScript 的脚本自动注册
	EditorScriptMenuTool.register(self)
	_setup_def_table()
	_setup_camera_gizmo()
	_setup_camera_viewfinder()
	# 编辑器保存/重扫后递增脚本代次；真正清缓存由 TestRunner/显式调用触发，避免误清。
	var fs := get_editor_interface().get_resource_filesystem()
	if fs != null and not fs.filesystem_changed.is_connected(_on_filesystem_changed):
		fs.filesystem_changed.connect(_on_filesystem_changed)
	## 清掉上一轮编辑器会话残留的静态状态（@tool 脚本 reload 后可能留住旧值）
	ResetTool.all()

func _on_filesystem_changed() -> void:
	ScriptEpoch.bump("editor_filesystem_changed")

func _exit_tree() -> void:
	_teardown_camera_viewfinder()
	_teardown_camera_gizmo()
	_teardown_def_table()
	EditorScriptMenuTool.unregister(self)
	_teardown_export_template_filter()
	if _pack_mcp_filter:
		remove_export_plugin(_pack_mcp_filter)
		_pack_mcp_filter = null
	# 停用插件: 最后关闭 MCP
	_set_mcp_enabled(false)
	ResetTool.all()

## DefTable: 顶部 Main Screen Tab, 查看/复制/粘贴 Def 静态数据
func _setup_def_table() -> void:
	if _def_table != null:
		return
	var scene: PackedScene = load(DEF_TABLE_SCENE)
	if scene == null:
		return
	_def_table = scene.instantiate()
	_def_table.editor_interface = get_editor_interface()
	_def_table.editor_plugin = self
	_def_table.visible = false
	get_editor_interface().get_editor_main_screen().add_child(_def_table)

func _teardown_def_table() -> void:
	if _def_table == null:
		return
	if is_instance_valid(_def_table):
		_def_table.queue_free()
	_def_table = null

## Camera 模块: 在 3D 视图中画出 VirtualCamera3D 的视锥, 方便直接摆机位
func _setup_camera_gizmo() -> void:
	if _camera_gizmo != null:
		return
	var script := load(CAMERA_GIZMO_SCRIPT) as Script
	if script == null:
		return
	_camera_gizmo = script.new()
	if _camera_gizmo != null:
		add_node_3d_gizmo_plugin(_camera_gizmo)

func _teardown_camera_gizmo() -> void:
	if _camera_gizmo == null:
		return
	remove_node_3d_gizmo_plugin(_camera_gizmo)
	_camera_gizmo = null

## Camera 模块: 底部面板取景器, 预览选中机位看到的画面
func _setup_camera_viewfinder() -> void:
	if _camera_viewfinder != null:
		return
	var script := load(CAMERA_VIEWFINDER_SCRIPT) as Script
	if script == null:
		return
	_camera_viewfinder = script.new()
	_camera_viewfinder_button = add_control_to_bottom_panel(_camera_viewfinder, "Camera Viewfinder")

func _teardown_camera_viewfinder() -> void:
	if _camera_viewfinder == null:
		return
	remove_control_from_bottom_panel(_camera_viewfinder)
	if is_instance_valid(_camera_viewfinder):
		_camera_viewfinder.queue_free()
	_camera_viewfinder = null
	_camera_viewfinder_button = null

## 加密模板: 预设过滤器负责把 custom_template/release 与 /debug 指向本模块产物,
## 并在导出期注入密钥。构建入口不是面板, 而是 项目→工具→EditorScript→ExportTemplateBuild
## (ExportTemplate/Editor/ExportTemplateBuild.gd, 由 EditorScriptMenuTool 自动扫描注册)。
func _setup_export_template_filter() -> void:
	if _template_filter != null:
		return
	_template_filter = ExportTemplatePresetFilter.new()
	_template_filter.set_dir(ExportTemplateBuildTool.OUTPUT_DIR)
	add_export_plugin(_template_filter)

func _teardown_export_template_filter() -> void:
	if _template_filter == null:
		return
	remove_export_plugin(_template_filter)
	_template_filter = null

## 插件标识(与 plugin.cfg 的 name 一致): 主屏幕标签与插件列表都取这里。
func _get_plugin_name() -> String:
	return "DEVFramework"

func _has_main_screen() -> bool:
	return true

func _make_visible(visible: bool) -> void:
	if is_instance_valid(_def_table):
		_def_table.visible = visible
		if visible:
			_def_table.refresh()

func _get_plugin_icon() -> Texture2D:
	# 直接引用本地白色表格图标, 避免每次动态查找编辑器主题图标
	var tex := load("res://addons/DEVFramework/Core/Editor/DefTable/icon_table.png") as Texture2D
	if tex != null:
		return tex
	return get_editor_interface().get_base_control().get_theme_icon("Data", "EditorIcons")

## 插件开关: enable=true 写 autoload 单例行并启动编辑器服务器; false 只停止服务器。
func _set_mcp_enabled(enable: bool) -> void:
	if enable:
		# 只添加单例(enable=false 不删除, 见上方说明)
		_add_autoload_row()
		if _mcp == null:
			_mcp = MCPDevServer.new()
			add_child(_mcp)
		# 建立调试线桥接: 运行时工具经 EngineDebugger wire 转发到游戏进程
		if _debugger_plugin == null:
			_debugger_plugin = MCPDebuggerPlugin.new()
			_debugger_plugin.server = _mcp
			add_debugger_plugin(_debugger_plugin)
		# ECS 运行时查看器(系统耗时/实体查看/改值), 独立于 MCP
		if _ecs_debugger == null:
			_ecs_debugger = ECSDebuggerPlugin.new()
			add_debugger_plugin(_ecs_debugger)
		_mcp.debugger_plugin = _debugger_plugin
		_mcp.start_editor()
	else:
		if _debugger_plugin:
			remove_debugger_plugin(_debugger_plugin)
			_debugger_plugin = null
		if _ecs_debugger:
			remove_debugger_plugin(_ecs_debugger)
			_ecs_debugger = null
		if _mcp:
			_mcp.debugger_plugin = null
			_mcp.stop()
			_mcp.queue_free()
			_mcp = null

## 写入 project.godot 的 autoload 行(供游戏运行进程的运行时服务器使用)。
func _add_autoload_row() -> void:
	ProjectSettings.set_setting("autoload/" + AUTOLOAD_NAME, "*" + AUTOLOAD_PATH)
	ProjectSettings.save()

func _register(name: String, type: int, default) -> void:
	if not ProjectSettings.has_setting(name):
		ProjectSettings.set_setting(name, default)
	ProjectSettings.add_property_info({"name": name, "type": type})
	ProjectSettings.set_initial_value(name, default)

## 导出过滤器: 正式包里不该出现任何编辑器专用配置。
## 两件事:
## 1. 未勾选运行时服务器时, 移除 DevMCP autoload;
## 2. 无论勾没勾, 移除全部 dev_framework/* 项目设置 —— 这些是编辑器工具自己的配置
##    (MCP providers、原生构建产物清单…), 进了包只是给逆向者递线索。
##
## 必须用 ProjectSettings.clear(): set_setting(key, null) 只是把值写成 null,
## 键仍留在 props 里, save_custom 照旧写进 project.binary
## (core/config/project_settings.cpp:1254 遍历 props, clear 才会真正 erase, :1063-1067)。
class _PackMcpFilter extends EditorExportPlugin:
	const DEV_PREFIX := "dev_framework/"

	var _autoload_key: String
	var _runtime_key: String
	## 导出期间被清掉的键 → 原值, 导出结束原样放回
	var _saved: Dictionary = {}

	func _init(autoload_key: String, runtime_key: String) -> void:
		_autoload_key = autoload_key
		_runtime_key = runtime_key

	## EditorExportPlugin 要求重写 _get_name(): 未重写时导出会报
	func _get_name() -> String:
		return "DEVFramework Editor Settings Filter"

	func _export_begin(_features: PackedStringArray, _is_debug: bool, _path: String, _flags: int) -> void:
		_saved.clear()
		# 勾了运行时服务器 = 想带 MCP 进包。但如果预设的 exclude_filter 已经把 MCP 目录
		# 排掉了, autoload 会指向一个不进包的 .gd → 启动时报
		# "Failed to instantiate an autoload, can't load from path"。这种情况照样清掉。
		var wants_mcp := bool(ProjectSettings.get_setting(_runtime_key, false))
		if not wants_mcp or _autoload_is_excluded():
			_save_and_clear(_autoload_key)
		for key in _dev_setting_keys():
			_save_and_clear(key)
		# 不调 ProjectSettings.save(): 导出包里那份 project.binary 是
		# export_project_data() 里 save_custom(内存文件) 现算的
		# (editor_export_platform.cpp:1840-1843), 改完内存中的 props 就够了。
		# 一旦 save(), project.godot 会被就地改写(丢掉这些段), 用户的项目文件就变了。

	func _export_end() -> void:
		if _saved.is_empty():
			return
		for key in _saved:
			ProjectSettings.set_setting(key, _saved[key])
		_saved.clear()
		# 恢复过程本身的 save 会把 _register 注册的默认值全部落盘(project.godot 被改写),
		# 所以恢复阶段一律不 save: 导出前的 project.godot 早已是用户想要的形态。

	## autoload 指向的脚本是否已被本预设的 exclude_filter 排除。
	## 用预设里的过滤器原文 + String.matchn 复算, 语义与
	## EditorExportPlatform::_edit_files_with_filter 一致(editor_export_platform.cpp:709)。
	func _autoload_is_excluded() -> bool:
		var preset := get_export_preset()
		if preset == null:
			return false
		var script_path := String(ProjectSettings.get_setting(_autoload_key, "")).trim_prefix("*")
		if script_path == "":
			return false
		var rel := script_path.trim_prefix("res://")
		# 必须用 get_exclude_filter(): exclude_filter 是 C++ 成员, 不在 values 字典里,
		# 走 Object.get() 会拿到 null(EditorExportPreset::_get 只查 values/value_overrides)
		for f in String(preset.get_exclude_filter()).split(",", false):
			var pat := f.strip_edges()
			if pat != "" and (rel.matchn(pat) or script_path.matchn(pat)):
				return true
		return false

	## 记下原值再 clear; 键本来就不存在就跳过(clear 对不存在的键会报错)
	func _save_and_clear(key: String) -> void:
		if not ProjectSettings.has_setting(key):
			return
		_saved[key] = ProjectSettings.get_setting(key)
		ProjectSettings.clear(key)

	## 运行时**不会读**的 dev_framework 键: 全是编辑器工具自己的配置。
	## 其余(尤其 mcp/port、mcp/token、mcp/providers 这些)运行时 MCP 服务器要读, 必须留着。
	const EDITOR_ONLY_PREFIXES := [
		"dev_framework/gdextension_build/",  # 原生构建产物清单
		"dev_framework/export_template/",    # 加密模板构建
		"dev_framework/test/",               # 测试运行器新鲜度策略
		"dev_framework/save_tool/",          # 存档加密盐(编辑器侧生成)
		"dev_framework/mcp/hub_port",        # 中枢端口(只有编辑器侧的多实例网关注册用)
		"dev_framework/mcp/hub_enabled",     # 中枢开关(同上)
	]

	## 该清的 dev_framework/* 键。用 get_property_list 遍历而不是硬编码清单:
	## 插件后续新增设置时自动覆盖, 不需要回来改这里。
	func _dev_setting_keys() -> Array:
		var out: Array = []
		var runtime_mcp := bool(ProjectSettings.get_setting(_runtime_key, false))
		for prop in ProjectSettings.get_property_list():
			var n := String(prop.get("name", ""))
			if not n.begins_with(DEV_PREFIX):
				continue
			var drop := false
			for pre in EDITOR_ONLY_PREFIXES:
				if n.begins_with(pre):
					drop = true
					break
			# 不开运行时服务器时, 整个 mcp/ 段都是编辑器配置, 一并清掉
			if not drop and not runtime_mcp and n.begins_with("dev_framework/mcp/"):
				drop = true
			if drop:
				out.append(n)
		return out
