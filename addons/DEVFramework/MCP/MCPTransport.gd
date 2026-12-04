@tool
extends RefCounted

## ======= HTTP 传输层(协议 2026-07-28, 无会话/无 GET 流) =======
## 本文件只做三件事: ①把一条 HTTP 请求变成(已校验的)JSON-RPC 请求上下文;
## ②把结果/错误写成 HTTP 响应; ③把 subscriptions/listen 的长流交给 MCPNotifications。
## 协议语义(方法表/结果形状)一律在 MCPDevServer, 这里不重复判定。

const MCPFormat := preload("res://addons/DEVFramework/MCP/MCPFormat.gd")

const SETTING_TOKEN := "dev_framework/mcp/token"

## 唯一支持的协议版本。2026-07-28 起协议无握手、无会话, 每个请求自带版本与客户端能力。
const PROTOCOL_VERSION := "2026-07-28"
const SUPPORTED_PROTOCOL_VERSIONS: Array[String] = [PROTOCOL_VERSION]

const META_VERSION_KEY := "io.modelcontextprotocol/protocolVersion"
const META_CLIENT_CAPS_KEY := "io.modelcontextprotocol/clientCapabilities"
const META_CLIENT_INFO_KEY := "io.modelcontextprotocol/clientInfo"

const HEADER_VERSION := "mcp-protocol-version"
const HEADER_METHOD := "mcp-method"
const HEADER_NAME := "mcp-name"

## 自定义头统一用这个前缀暴露给 CORS 预检。
const ALLOWED_HEADERS := "Authorization, Content-Type, Mcp-Protocol-Version, Mcp-Method, Mcp-Name"

const ERR_PARSE := -32700
const ERR_INVALID_PARAMS := -32602
const ERR_METHOD_NOT_FOUND := -32601
const ERR_TRANSPORT_REJECTED := -32000
const ERR_HEADER_MISMATCH := -32020
const ERR_UNSUPPORTED_VERSION := -32022

## MCPDevServer（Variant：跨编译代次不信任类型标注）
var server = null


func _init(owner) -> void:
	server = owner


## HTTP 入口：POST /mcp、OPTIONS、/server-card、/hub/*。
## GET/DELETE 一律 405 —— 2026-07-28 取消了 GET 流与 DELETE 会话。
func on_request(method: String, path: String, query: String, headers: Dictionary, body: PackedByteArray, stream) -> void:
	# 服务器已关闭时忽略请求（编辑器重启期间）
	if server._http == null:
		return
	if method == "OPTIONS":
		server._http.send_response(stream, 204, _cors_headers(headers), "")
		return
	if path == "/server-card":
		server._http.send_response(stream, 200, _card_headers(headers), server._server_card_json())
		return
	# 实例间内部端点(/hub/*): 不是 MCP 协议流量, 也不参与版本/头校验。
	if path.begins_with("/hub/"):
		server._serve_hub_path(method, path, headers, body, stream)
		return
	if method != "POST":
		server._send_rpc_error(stream, 405, headers, null, ERR_TRANSPORT_REJECTED, "Method Not Allowed", {},
			{"Allow": "POST, OPTIONS"})
		return
	# 鉴权: 可选 Bearer token(dev_framework/mcp/token, 非空时启用)
	var token: String = ProjectSettings.get_setting(SETTING_TOKEN, "")
	if not token.is_empty() and str(headers.get("authorization", "")) != "Bearer " + token:
		server._send_rpc_error(stream, 401, headers, null, ERR_TRANSPORT_REJECTED, "Unauthorized", {},
			{"WWW-Authenticate": "Bearer"})
		return
	# 校验 Origin: 拦截浏览器/外部站点的跨域调用(eval_code 可执行任意代码, 防本机 RCE)。
	var origin := str(headers.get("origin", "")).to_lower()
	if not origin.is_empty() and not (origin.begins_with("http://127.0.0.1") or origin.begins_with("http://localhost") or origin.begins_with("http://0.0.0.0")):
		server._send_rpc_error(stream, 403, headers, null, ERR_TRANSPORT_REJECTED, "Forbidden")
		return
	var parsed: Variant = JSON.parse_string(body.get_string_from_utf8())
	if parsed == null or not parsed is Dictionary:
		# 2025-06-18 起取消了 JSON-RPC 批处理, 数组体直接按解析失败处理。
		server._send_rpc_error(stream, 400, headers, null, ERR_PARSE, "Parse error: 请求体必须是单个 JSON-RPC 对象")
		return
	var req: Dictionary = parsed
	var rpc_method := str(req.get("method", ""))
	var ctx := _context(req, headers)
	if not str(ctx.get("error", "")).is_empty():
		server._send_rpc_error(stream, 400, headers, req.get("id", null), int(ctx["code"]), str(ctx["error"]), ctx.get("data", {}))
		return
	# 未知方法按规范回 404 + -32601(与旧式 HTTP+SSE 服务器的 404 靠响应体区分)。
	if not server.supports_rpc_method(rpc_method):
		server._send_rpc_error(stream, 404, headers, req.get("id", null), ERR_METHOD_NOT_FOUND, "Method not found: %s" % rpc_method)
		return
	# 订阅流: 响应本身就是长连 SSE, 由 MCPNotifications 接管(不走一次性响应)。
	if rpc_method == "subscriptions/listen":
		server._notifications().open(stream, headers, req, ctx)
		return
	# 归属先于派发写入: 之后所有工具(含跨 await 的)都能知道"这条请求是谁发的"。
	server._enter_request(ctx)
	var response: Dictionary = await server._handle_jsonrpc(req, ctx)
	# JSON-RPC 通知(无 id)按规范回 202 空响应
	if response.is_empty():
		server._http.send_response(stream, 202, {}, "")
		return
	server._http.send_response(stream, 200, _cors_headers(headers), MCPFormat.json_safe(JSON.stringify(response)))


## 校验并提取每条请求自带的协议元信息(2026-07-28: 无握手, 版本与客户端能力逐请求声明)。
## 头与 _meta 的一致性检查也在这里收口 —— 两处各判一次会让"头说 A 体说 B"漏一边。
func _context(req: Dictionary, headers: Dictionary) -> Dictionary:
	var rparams: Variant = req.get("params", null)
	var meta: Dictionary = {}
	if rparams is Dictionary:
		var raw_meta: Variant = (rparams as Dictionary).get("_meta", null)
		if raw_meta is Dictionary:
			meta = raw_meta
	var header_version := str(headers.get(HEADER_VERSION, "")).strip_edges()
	var meta_version := str(meta.get(META_VERSION_KEY, "")).strip_edges()
	# 版本来源二选一: 头优先(网关可据此路由), 缺失时用体内声明, 都没有就按当前版本。
	var version := header_version if not header_version.is_empty() else meta_version
	# 旧版本: 响应形状不随版本分叉(新字段对旧客户端是无害的额外字段), 因此**接受并记一次日志**。
	# 新于本服务器的版本: 不知道它的形状, 必须拒绝, 否则会按错的语义解析。
	if not version.is_empty() and version > PROTOCOL_VERSION:
		return {"error": "Unsupported protocol version: %s" % version, "code": ERR_UNSUPPORTED_VERSION,
			"data": {"supported": SUPPORTED_PROTOCOL_VERSIONS, "requested": version}}
	if not version.is_empty() and version != PROTOCOL_VERSION:
		_note_old_version(version)
	if not header_version.is_empty() and not meta_version.is_empty() and header_version != meta_version:
		return {"error": "Header mismatch: %s 与 %s 声明的版本不一致" % [HEADER_VERSION, META_VERSION_KEY],
			"code": ERR_HEADER_MISMATCH, "data": {"header": header_version, "meta": meta_version}}
	# Mcp-Method / Mcp-Name: 规范要求必须带, 且必须与请求体一致。
	# 缺失时放行(部分客户端尚未跟上), 但带上时一定校验 —— 网关卡在头上、服务器按体执行是不一致的根源。
	var header_method := str(headers.get(HEADER_METHOD, "")).strip_edges()
	var method := str(req.get("method", ""))
	if not header_method.is_empty() and header_method != method:
		return {"error": "Header mismatch: %s='%s' 与请求体 method='%s' 不一致" % [HEADER_METHOD, header_method, method],
			"code": ERR_HEADER_MISMATCH, "data": {"header": header_method, "body": method}}
	var header_name := _decode_name_header(str(headers.get(HEADER_NAME, "")))
	var body_name := _rpc_name(req)
	if not header_name.is_empty() and not body_name.is_empty() and header_name != body_name:
		return {"error": "Header mismatch: %s='%s' 与请求体 '%s' 不一致" % [HEADER_NAME, header_name, body_name],
			"code": ERR_HEADER_MISMATCH, "data": {"header": header_name, "body": body_name}}
	var caps: Variant = meta.get(META_CLIENT_CAPS_KEY, {})
	var info: Variant = meta.get(META_CLIENT_INFO_KEY, {})
	return {
		"method": str(req.get("method", "")),
		"version": version if not version.is_empty() else PROTOCOL_VERSION,
		"client_caps": caps if caps is Dictionary else {},
		"client_info": info if info is Dictionary else {},
		"meta": meta,
	}


## 请求体里"名字"的来源: tools/call 与 prompts/get 看 params.name, 资源类看 params.uri。
static func _rpc_name(req: Dictionary) -> String:
	var params: Variant = req.get("params", null)
	if not (params is Dictionary):
		return ""
	var d: Dictionary = params
	var n := str(d.get("name", ""))
	return n if not n.is_empty() else str(d.get("uri", ""))


## 旧客户端提示只打一次: 每条请求都打会把日志刷满, 而这条信息只需要看到一次。
static var _old_version_seen := ""

static func _note_old_version(version: String) -> void:
	if _old_version_seen == version:
		return
	_old_version_seen = version
	LogTool.log("MCP", "客户端声明协议 %s(低于 %s): 按当前形状应答并继续工作; 升级客户端后会自动走上新形状。" % [version, PROTOCOL_VERSION])


## Mcp-Name 可能是 Base64 哨兵编码(`=?base64?...?=`, 值含非 ASCII 时客户端必须这么发)。
static func _decode_name_header(raw: String) -> String:
	var v := raw.strip_edges()
	if v.begins_with("=?base64?") and v.ends_with("?="):
		var b64 := v.substr(9, v.length() - 11)
		return Marshalls.base64_to_utf8(b64)
	return v


## CORS 响应头: 供浏览器内的 web 客户端与其它源的页面直接调本服务器。
func _cors_headers(headers: Dictionary) -> Dictionary:
	var h := {
		"Content-Type": "application/json",
		"Access-Control-Allow-Methods": "POST, OPTIONS",
		"Access-Control-Allow-Headers": ALLOWED_HEADERS,
	}
	var origin := str(headers.get("origin", ""))
	if not origin.is_empty():
		h["Access-Control-Allow-Origin"] = origin
	return h


## 服务卡(SEP-2127): 公开、可缓存的静态元数据, 让客户端/IDE 在建立连接前就能发现本实例。
func _card_headers(headers: Dictionary) -> Dictionary:
	var h := {
		"Content-Type": "application/json",
		"Cache-Control": "max-age=60",
		"Access-Control-Allow-Origin": "*",
	}
	return h


