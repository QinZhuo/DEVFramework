@tool
extends RefCounted

## ======= 订阅流(subscriptions/listen) =======
## 2026-07-28 取消了 GET 流与 resources/subscribe, 服务端主动通知只剩这一条通道: 客户端发 subscriptions/listen(带 notifications 过滤表) → 响应本身是长连 SSE。
## 本模块是唯一持流者; 其它模块只调 publish(), 不知道谁在听。

const MCPFormat := preload("res://addons/DEVFramework/MCP/MCPFormat.gd")
const MCPTransport := preload("res://addons/DEVFramework/MCP/MCPTransport.gd")

## 通知方法名 → 过滤表里的键。
## 只列**真会发**的类型: 声明了却永不触发的过滤项会让客户端一直等(工具集开关与 refresh_tools
## 会发 toolsListChanged, 而 prompts/resources 清单在进程内是静态的, 没有变更可推)。
const FILTER_KEYS := {
	"notifications/tools/list_changed": "toolsListChanged",
}
## MCPDevServer（Variant：跨编译代次不信任类型标注）
var server = null
## 活跃订阅: [{stream, id, filter}]
var _subs: Array = []


func _init(owner) -> void:
	server = owner


## 处理一条 subscriptions/listen: 开流 → 回 ack → 登记过滤表。
func open(stream, headers: Dictionary, req: Dictionary, ctx: Dictionary) -> void:
	var params: Variant = req.get("params", {})
	var pdict: Dictionary = params if params is Dictionary else {}
	var filter: Variant = pdict.get("notifications", {})
	var wanted: Dictionary = (filter if filter is Dictionary else {}).duplicate()
	# 只认服务端真能产生的类型: 声明了却发不出来的过滤项会让客户端一直等。
	var honored := {}
	for method in FILTER_KEYS:
		var key: String = FILTER_KEYS[method]
		if wanted.has(key) and bool(wanted[key]) is bool and bool(wanted[key]):
			honored[key] = true
	if not server._http.begin_stream(stream, server._cors_headers(headers)):
		server._send_rpc_error(stream, 503, headers, req.get("id", null), MCPTransport.ERR_TRANSPORT_REJECTED, "订阅流已达上限")
		return
	var sub_id: Variant = req.get("id", null)
	_subs.append({"stream": stream, "id": sub_id, "filter": honored, "task_ids": _task_ids(pdict)})
	LogTool.log("MCP", "订阅流已建立(id=%s, 类型=%s)" % [str(sub_id), str(honored.keys())])
	_send(stream, {
		"jsonrpc": "2.0",
		"method": "notifications/subscriptions/acknowledged",
		"params": {"_meta": {_sub_id_key(): sub_id}, "notifications": honored, "taskIds": _task_ids(pdict)},
	})


## 向所有匹配的订阅者投递一条通知。没有订阅者时是空操作(绝大多数会话都是这种)。
func publish(method: String, params: Dictionary = {}) -> void:
	if _subs.is_empty():
		return
	var key := str(FILTER_KEYS.get(method, ""))
	if key.is_empty():
		return
	var alive: Array = []
	for sub in _subs:
		if not bool((sub.get("filter", {}) as Dictionary).get(key, false)):
			alive.append(sub)
			continue
		var body := params.duplicate(true)
		var meta: Dictionary = body.get("_meta", {})
		meta[_sub_id_key()] = sub.get("id", null)
		body["_meta"] = meta
		var ok: bool = _send(sub.get("stream"), {"jsonrpc": "2.0", "method": method, "params": body})
		if ok:
			alive.append(sub)
		else:
			LogTool.log("MCP", "订阅流 id=%s 已断开, 注销" % str(sub.get("id")))
	_subs = alive


func _send(stream, message: Dictionary) -> bool:
	return server._http.send_event(stream, "event: message\ndata: %s\n\n" % MCPFormat.json_safe(JSON.stringify(message)))


## 一条订阅关心的 taskId 清单; 空 = 不过滤(全都推)。
static func _task_ids(params: Dictionary) -> Array:
	var raw: Variant = params.get("taskIds", null)
	return raw if raw is Array else []


## task 状态变更推送(Tasks 扩展): 客户端用 taskIds 订阅后不必轮询。
## 与 publish() 分开的理由: 每个订阅者的 taskIds 各不相同, 不能像 toolsListChanged 那样按类型一刀切。
func publish_task(task: Dictionary) -> void:
	if _subs.is_empty():
		return
	var id := str(task.get("taskId", ""))
	var alive: Array = []
	for sub in _subs:
		var ids: Array = sub.get("task_ids", []) if sub.get("task_ids") is Array else []
		if not ids.is_empty() and not ids.has(id):
			alive.append(sub)
			continue
		var body := {"task": task, "_meta": {_sub_id_key(): sub.get("id", null)}}
		if _send(sub.get("stream"), {"jsonrpc": "2.0", "method": "notifications/tasks", "params": body}):
			alive.append(sub)
		else:
			LogTool.log("MCP", "订阅流 id=%s 已断开, 注销" % str(sub.get("id")))
	_subs = alive


## 服务器停止时收尾: 给每条流回一个正常结束的响应, 再关流(规范要求的 graceful closure)。
func close_all() -> void:
	for sub in _subs:
		var stream = sub.get("stream")
		_send(stream, {"jsonrpc": "2.0", "id": sub.get("id", null), "result": {
			"resultType": "complete", "_meta": {_sub_id_key(): sub.get("id", null)}}})
		server._http.send_event(stream, ": closed\n\n")
	_subs.clear()


static func _sub_id_key() -> String:
	return "io.modelcontextprotocol/subscriptionId"
