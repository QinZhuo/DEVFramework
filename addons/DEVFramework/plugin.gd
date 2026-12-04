@tool
extends EditorPlugin

# MCP 由 mcp/enabled(编辑器侧) 与 mcp/runtime_enabled(包内运行时) 两个开关协作

const DEF_TABLE_SCENE := "res://addons/DEVFramework/Core/Editor/DefTable/DefTableView.tscn"
## 仅编辑器加载, 故用脚本路径而非全局类
const CAMERA_GIZMO_SCRIPT := "res://addons/DEVFramework/Camera/Editor/VirtualCameraGizmo.gd"
const CAMERA_VIEWFINDER_SCRIPT := "res://addons/DEVFramework/Camera/Editor/CameraViewfinder.gd"

const ScriptEpoch := preload("res://addons/DEVFramework/Core/Tool/ScriptEpochTool.gd")
const AUTOLOAD_NAME := "DevMCP"
const AUTOLOAD_PATH := "res://addons/DEVFramework/MCP/MCPDevServer.gd"
## 导出时临时移除的 autoload 键: 编辑器专用脚本不该进正式包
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
	# 烘焙产物兜底扫描根目录(*_lightmap_set.res)
	_register("dev_framework/lightmap/scan_dir", TYPE_STRING, "res://Scenes")
	_register("dev_framework/mcp/enabled", TYPE_BOOL, true)
	_register("dev_framework/test/freshness", TYPE_STRING, "strict")
	_register("dev_framework/mcp/port", TYPE_INT, 8931)
	_register("dev_framework/mcp/token", TYPE_STRING, "")
	_register("dev_framework/mcp/max_output_chars", TYPE_INT, MCPDevServer.DEFAULT_MAX_OUTPUT_CHARS)
	# get_scene_tree 默认展开深度(调小可避免一次拉平整片子树)
	_register("dev_framework/mcp/scene_tree_depth", TYPE_INT, 8)
	# 英文逗号分隔多个; 命中即视为 debug 环境, 空=正式分支
	_register("dev_framework/debug/branch_names", TYPE_STRING, "")
	_register("dev_framework/mcp/log_tool_results", TYPE_BOOL, false)
	# 游戏调用单次等待上限(等调试线回包 / run_tests(process=game) 单次阻塞)
	_register("dev_framework/mcp/game_call_timeout_ms", TYPE_INT, MCPDevServer.DEFAULT_GAME_CALL_TIMEOUT_MS)
	# 勾选后导出包/独立运行进程也起运行时服务器(复用 mcp/port)
	_register("dev_framework/mcp/runtime_enabled", TYPE_BOOL, false)
	# 项目自定义 MCP 工具域的 .gd 路径(每个须提供 static register(add_tool…)
	_register("dev_framework/mcp/providers", TYPE_PACKED_STRING_ARRAY, PackedStringArray())
	# 多实例: 同时开多个装了本框架的编辑器时只有一个能占住 hub_port 成为中枢
	_register("dev_framework/mcp/hub", TYPE_BOOL, true)
	# 全机器唯一的通用端口, 各项目一律不要改
	_register("dev_framework/mcp/hub_port", TYPE_INT, MCPDevServer.DEFAULT_HUB_PORT)
	# 加密导出模板不提供设置: 路径固定、并行度/超时/解释器自动探测、密钥加固恒开
	# 先起 MCP: 后续初始化(工具菜单/DefTable)出错时不至于断掉调试链路
	_set_mcp_enabled(true)
	_pack_mcp_filter = _PackMcpFilter.new(EXPORT_AUTOLOAD_KEY, "dev_framework/mcp/runtime_enabled")
	add_export_plugin(_pack_mcp_filter)
	_setup_export_template_filter()
	# 编辑器工具统一由 Tool 目录下 extends EditorScript 的脚本自动注册
	EditorScriptMenuTool.register(self)
	_setup_def_table()
	_setup_camera_gizmo()
	_setup_camera_viewfinder()
	# 保存/重扫只递增代次; 真正清缓存由 TestRunner 或显式调用触发, 避免误清
	var fs := get_editor_interface().get_resource_filesystem()
	if fs != null and not fs.filesystem_changed.is_connected(_on_filesystem_changed):
		fs.filesystem_changed.connect(_on_filesystem_changed)
	## 清掉 @tool 脚本 reload 后残留的静态状态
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

## 在 3D 视图中画 VirtualCamera3D 视锥, 便于直接摆机位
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

## 预设过滤器把 custom_template/release 与 /debug 指向本模块产物, 并在导出期注入密钥。
## 构建入口不是面板, 而是 项目→工具→EditorScript→ExportTemplateBuild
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

## 必须与 plugin.cfg 的 name 一致: 主屏幕标签与插件列表都取这里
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
	# 直接引用本地图标, 避免每次动态查找编辑器主题图标
	var tex := load("res://addons/DEVFramework/Core/Editor/DefTable/icon_table.png") as Texture2D
	if tex != null:
		return tex
	return get_editor_interface().get_base_control().get_theme_icon("Data", "EditorIcons")

## 关闭时只停服务器, 不删 autoload 行
func _set_mcp_enabled(enable: bool) -> void:
	if enable:
		_add_autoload_row()
		if _mcp == null:
			_mcp = MCPDevServer.new()
			add_child(_mcp)
		# 运行时工具经 EngineDebugger wire 转发到游戏进程
		if _debugger_plugin == null:
			_debugger_plugin = MCPDebuggerPlugin.new()
			_debugger_plugin.server = _mcp
			add_debugger_plugin(_debugger_plugin)
		# ECS 运行时查看器(系统耗时/实体/改值), 独立于 MCP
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

func _add_autoload_row() -> void:
	ProjectSettings.set_setting("autoload/" + AUTOLOAD_NAME, "*" + AUTOLOAD_PATH)
	ProjectSettings.save()

func _register(name: String, type: int, default) -> void:
	if not ProjectSettings.has_setting(name):
		ProjectSettings.set_setting(name, default)
	ProjectSettings.add_property_info({"name": name, "type": type})
	ProjectSettings.set_initial_value(name, default)

## 正式包里不该留编辑器专用配置: 未开运行时服务器时移除 DevMCP autoload,
## 且无论开没开都移除 dev_framework/* 设置(进了包只是给逆向者递线索)。
## 必须用 clear(): set_setting(key, null) 只把值写成 null, 键仍留在 props 里,
## save_custom 照旧写进 project.binary(project_settings.cpp:1063-1067, :1254)。
class _PackMcpFilter extends EditorExportPlugin:
	const DEV_PREFIX := "dev_framework/"

	var _autoload_key: String
	var _runtime_key: String
	var _saved: Dictionary = {}

	func _init(autoload_key: String, runtime_key: String) -> void:
		_autoload_key = autoload_key
		_runtime_key = runtime_key

	## 未重写时导出会报错, EditorExportPlugin 强制要求
	func _get_name() -> String:
		return "DEVFramework Editor Settings Filter"

	func _export_begin(_features: PackedStringArray, _is_debug: bool, _path: String, _flags: int) -> void:
		_saved.clear()
		# 勾了运行时服务器但预设 exclude_filter 已把 MCP 目录排掉时, autoload 会指向
		# 不进包的 .gd, 启动报 "Failed to instantiate an autoload, can't load from path" —— 照样清掉
		var wants_mcp := bool(ProjectSettings.get_setting(_runtime_key, false))
		if not wants_mcp or _autoload_is_excluded():
			_save_and_clear(_autoload_key)
		for key in _dev_setting_keys():
			_save_and_clear(key)
		# 不能 save(): 包里的 project.binary 由 export_project_data() 现算
		# (editor_export_platform.cpp:1840-1843), 改内存 props 就够; 一旦 save(),
		# project.godot 会被就地改写(丢掉这些段), 用户的项目文件就变了。

	func _export_end() -> void:
		if _saved.is_empty():
			return
		for key in _saved:
			ProjectSettings.set_setting(key, _saved[key])
		_saved.clear()
		# 恢复阶段同样不 save(): 会把 _register 的默认值全部落盘, 改写 project.godot。

	## autoload 指向的脚本是否已被本预设的 exclude_filter 排除。
	## 用过滤器原文 + String.matchn 复算, 语义同 EditorExportPlatform::_edit_files_with_filter(:709)。
	func _autoload_is_excluded() -> bool:
		var preset := get_export_preset()
		if preset == null:
			return false
		var script_path := String(ProjectSettings.get_setting(_autoload_key, "")).trim_prefix("*")
		if script_path == "":
			return false
		var rel := script_path.trim_prefix("res://")
		# exclude_filter 是 C++ 成员, 不在 values 字典里, 走 Object.get() 只会拿到 null
		for f in String(preset.get_exclude_filter()).split(",", false):
			var pat := f.strip_edges()
			if pat != "" and (rel.matchn(pat) or script_path.matchn(pat)):
				return true
		return false

	## 记下原值再 clear; 键本不存在就跳过(clear 对不存在的键会报错)
	func _save_and_clear(key: String) -> void:
		if not ProjectSettings.has_setting(key):
			return
		_saved[key] = ProjectSettings.get_setting(key)
		ProjectSettings.clear(key)

	## 运行时不会读的键——全是编辑器工具的配置。
	## 其余(如 mcp/port、mcp/token、mcp/providers)运行时 MCP 服务器要读, 必须留着。
	const EDITOR_ONLY_PREFIXES := [
		"dev_framework/gdextension_build/",  # 原生构建产物清单
		"dev_framework/export_template/",    # 加密模板构建
		"dev_framework/test/",               # 测试运行器新鲜度策略
		"dev_framework/save_tool/",          # 存档加密盐(编辑器侧生成)
		"dev_framework/mcp/hub_port",        # 中枢端口(只有编辑器侧的多实例网关注册用)
		"dev_framework/mcp/hub_enabled",     # 中枢开关(同上)
	]

	## 用 get_property_list 遍历而非硬编码清单: 插件新增设置时自动覆盖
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
			# 不开运行时服务器时, 整个 mcp/ 段都是编辑器配置
			if not drop and not runtime_mcp and n.begins_with("dev_framework/mcp/"):
				drop = true
			if drop:
				out.append(n)
		return out
