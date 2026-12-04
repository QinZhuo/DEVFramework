@tool
extends RefCounted

## ======= 开发辅助域: 编辑器专属部分 =======

const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")
const MCPScriptSync := preload("res://addons/DEVFramework/MCP/MCPScriptSync.gd")


## 域注册入口。add_tool 是服务器 _add_tool 的 Callable, 签名 (name, desc, schema, handler)。
static func register(add_tool: Callable) -> void:
	add_tool.call("restart_editor",
		"重启编辑器(改框架脚本后)。先保存全部已打开场景; 断开数秒后重试即可。",
		{"type": "object", "properties": {
			"delay_sec": {"type": "number", "description": "延迟秒数, 默认 1.0, 上限 10"}
		}},
		_handle_restart_editor)

	add_tool.call("check_script_freshness",
		"比对脚本磁盘内容与编辑器已加载版本。state=in_sync/changed/not_loaded/missing。",
		{"type": "object", "properties": {
			"paths": {"type": "array", "description": "res:// 脚本路径数组", "items": {"type": "string"}},
			"path": {"type": "string", "description": "可选: 单个脚本路径(与 paths 二选一)"}
		}},
		_handle_check_script_freshness_freshness)


static func _tree() -> SceneTree:
	return Engine.get_main_loop() as SceneTree


## restart_editor: 重启编辑器(修改框架代码后重启以统一全局类脚本代次)
static func _handle_restart_editor(args: Dictionary) -> Dictionary:
	if not Engine.is_editor_hint():
		return MCPResult.fail("仅在编辑器模式可用")
	var delay_sec: float = clampf(VariantTool.get_float(args, "delay_sec", 1.0), 0.0, 10.0)
	# 场景清单必须在触发前取: 重启后这段代码不会再跑, 而"到底存了哪些场景"正是重启之后要交代的。
	var open_scenes := PackedStringArray(EditorInterface.get_open_scenes())
	var names := PackedStringArray()
	for p in open_scenes:
		names.append(String(p).get_file())
	_delayed_restart(delay_sec)
	return MCPResult.ok_with_meta(
		"编辑器将在 %.1f 秒后重启(已安排保存全部 %d 个打开的场景: %s)。重启期间 MCP 连接短暂断开(端口不变+插件自启自动恢复), 客户端等待数秒后重试调用即可继续。" % [delay_sec, open_scenes.size(), ", ".join(names)],
		{"open_scene_count": open_scenes.size(), "open_scenes": Array(names)})


## 延迟重启。保存**交给引擎**: restart_editor(true) 内部先走保存再重启。
static func _delayed_restart(delay_sec: float) -> void:
	var loop := _tree()
	if delay_sec > 0.0 and loop != null:
		await loop.create_timer(delay_sec).timeout
	EditorInterface.restart_editor(true)


## 编辑器进程: 比对脚本"磁盘内容"与"编辑器已加载版本"。只读比对, 不改任何状态。
static func _handle_check_script_freshness_freshness(args: Dictionary) -> Dictionary:
	var paths: Array = VariantTool.get_array(args, "paths").duplicate()
	var single := VariantTool.get_string(args, "path")
	if not single.is_empty():
		paths.append(single)
	if paths.is_empty():
		return MCPResult.fail("需提供 path 或 paths(要检查的 res:// 脚本路径)")
	var items: Array = []
	var changed_count := 0
	for p in paths:
		var path := str(p)
		# 转发给 MCPScriptSync —— 与 eval 的自动同步同一判据, 避免"本工具说一致"与"实际不一致"分叉。
		var item := MCPScriptSync.script_status_of(path)
		if item.get("state", "") == "changed":
			changed_count += 1
		items.append(item)
	var out := {"items": items, "changed": changed_count, "total": items.size()}
	if changed_count > 0:
		out.hint = "有 %d 个脚本与编辑器已加载版本不一致(编辑器跑的是旧代码)。eval_code 会自动热重载; 若仍出现此提示说明自动热重载未生效, 请用 restart_editor 重启编辑器。" % changed_count
	return MCPResult.ok_json(out)
