@tool
## 编辑器↔游戏 EngineDebugger wire 桥接插件。
class_name MCPDebuggerPlugin extends EditorDebuggerPlugin

const PREFIX := "dev_mcp"

## 编辑器侧 MCP 服务器引用(由 plugin.gd 注入)
var server: MCPDevServer


func _has_capture(capture: String) -> bool:
	return capture == PREFIX


func _capture(message: String, data: Array, _session_id: int) -> bool:
	if server == null:
		return false
	return server._on_debugger_capture(message, data)


func _setup_session(session_id: int) -> void:
	var session := get_session(session_id)
	if session == null:
		return
	session.started.connect(func() -> void:
		if server:
			server._on_session_started(session_id)
	)
	session.stopped.connect(func() -> void:
		if server:
			server._on_session_stopped(session_id)
	)
	# 游戏因脚本错误/断点进入断点暂停(break state)时, 调试线仍在但主循环不执行。
	session.breaked.connect(func(can_debug: bool) -> void:
		if server:
			server._on_session_breaked(session_id, can_debug)
	)
	session.continued.connect(func() -> void:
		if server:
			server._on_session_continued(session_id)
	)


func has_active_session() -> bool:
	return first_active_session() != null


## 当前激活的会话是否处于断点暂停状态(脚本错误/断点触发导致游戏主循环暂停)
func is_breaked() -> bool:
	var session := first_active_session()
	return session != null and session.is_breaked()


func debug_continue() -> bool:
	var session := first_active_session()
	if session == null or not session.is_breaked():
		return false
	# 游戏侧断点循环(RemoteDebugger::debug)监听 "continue" 指令并恢复执行。
	session.send_message("continue", [])
	return true


func first_active_session() -> EditorDebuggerSession:
	for session in get_sessions():
		if session.is_active():
			return session
	return null


func send_call(req_id: int, tool_name: String, args: Dictionary) -> bool:
	var session := first_active_session()
	if session == null:
		return false
	session.send_message(PREFIX + ":call", [req_id, tool_name, args])
	return true
