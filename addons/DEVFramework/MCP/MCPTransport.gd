@tool
extends RefCounted

## ======= HTTP 传输层(协议 2026-07-28, 无会话/无 GET 流) =======
## 本文件只做三件事: ①把一条 HTTP 请求变成已校验的 JSON-RPC 上下文; ②把结果/错误写成 HTTP 响应; ③把 subscriptions/listen 的长流交给 MCPNotifications。
## 协议语义(方法表/结果形状)一律在 MCPRpc, 这里不重复判定。

const MCPFormat := preload("res://addons/DEVFramework/MCP/MCPFormat.gd")

const SETTING_TOKEN := "dev_framework/mcp/token"

## 唯一支持的协议版本。2026-07-28 起协议无握手、无会话, 每个请求自带版本与客户端能力。
const PROTOCOL_VERSION := "2026-07-28"
## 握手阶段可以回给老客户端的版本(SDK 1.x 认这些); 回别的会被它判为"服务器版本不支持"。
const LEGACY_VERSION := ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05", "2024-10-07"]
const LEGACY_FALLBACK_VERSION := "2025-11-25"


static var _reject_noted := {}

## 拒绝要留痕: 面板显示"连接异常"时, 唯一能定位的就是这里的方法名。
static func Note_reject(rpc_method: String, reason: String) -> void:
	var key := "%s|%s" % [rpc_method, reason]
	if _reject_noted.has(key):
		return
	_reject_noted[key] = true
	LogTool.log("MCP", "已拒绝一条不合规请求: method=%s 原因=%s(客户端补上 mcp-protocol-version 头与 _meta 即可)" % [rpc_method, reason])

const SUPPORTED_PROTOCOL_VERSIONS: Array[String] = [PROTOCOL_VERSION]

const META_VERSION_KEY := "io.modelcontextprotocol/protocolVersion"
const META_CLIENT_CAPS_KEY := "io.modelcontextprotocol/clientCapabilities"
const META_CLIENT_INFO_KEY := "io.modelcontextprotocol/clientInfo"

const HEADER_VERSION := "mcp-protocol-version"
## 老式客户端(如面板探针用的 SDK 1.x)只会发 initialize 握手, 且不带 2026-07-28 的逐请求头。
## 只对**握手这一条**放行: 它不读工程、不改任何东西, 放行不会让旧客户端拿到额外能力 ——
## 握手之后它发来的 tools/call 仍会被下面的严格校验拒掉。
const LEGACY_HANDSHAKE := ["initialize", "notifications/initialized"]
## 只读能力查询: 老客户端握手后紧接着就发这几条。它们不读工程状态、不改任何东西,
## 放行的后果只是"让旧探针能列出工具清单"; 一旦它要 tools/call, 仍会被严格校验拦下。
const LEGACY_READONLY := ["tools/list", "prompts/list", "resources/list", "resources/templates/list"]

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


## HTTP 入口: POST /mcp、OPTIONS、/server-card、/hub/*。GET/DELETE 一律 405 —— 2026-07-28 取消了 GET 流与 DELETE 会话。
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
		# 严格: 缺协议头一律拒绝(本服务器只服务 2026-07-28, 不为旧客户端做兜底)。
		Note_reject(rpc_method, str(ctx.get("error", "")))
		server._send_rpc_error(stream, 400, headers, req.get("id", null), int(ctx["code"]), str(ctx["error"]), ctx.get("data", {}))
		return
	# 未知方法按规范回 404 + -32601(与旧式 HTTP+SSE 服务器的 404 靠响应体区分)。
	if not server.supports_rpc_method(rpc_method):
		var not_found := "Method not found: %s" % rpc_method
		if rpc_method == "initialize" or rpc_method == "notifications/initialized":
			not_found = "initialize 已在 2026-07-28 移除(无握手/无会话): 直接发 tools/list, 或先 server/discover 取能力"
		server._send_rpc_error(stream, 404, headers, req.get("id", null), ERR_METHOD_NOT_FOUND, not_found)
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


## 校验并提取每条请求自带的协议元信息(2026-07-28: 无握手, 版本与客户端能力逐请求声明)。这里**只接受**完整形状:
## 缺头/缺 _meta/版本不一致一律拒绝 —— "缺了就按当前版本猜"的兜底与客户端真实意图无关, 只会把错误推迟到工具执行。
func _context(req: Dictionary, headers: Dictionary) -> Dictionary:
	var method := str(req.get("method", ""))
	if LEGACY_HANDSHAKE.has(method) or LEGACY_READONLY.has(method):
		return _legacy_context(req, headers)
	var header_version := str(headers.get(HEADER_VERSION, "")).strip_edges()
	if header_version.is_empty():
		return {"error": "缺少 %s 请求头(协议 %s 要求每条请求都带)" % [HEADER_VERSION, PROTOCOL_VERSION],
			"code": ERR_HEADER_MISMATCH, "data": {"required": HEADER_VERSION, "supported": SUPPORTED_PROTOCOL_VERSIONS}}
	if header_version != PROTOCOL_VERSION:
		return {"error": "Unsupported protocol version: %s" % header_version, "code": ERR_UNSUPPORTED_VERSION,
			"data": {"supported": SUPPORTED_PROTOCOL_VERSIONS, "requested": header_version}}
	var rparams: Variant = req.get("params", null)
	var meta: Dictionary = {}
	if rparams is Dictionary:
		var raw_meta: Variant = (rparams as Dictionary).get("_meta", null)
		if raw_meta is Dictionary:
			meta = raw_meta
	if meta.is_empty():
		return {"error": "缺少 params._meta: 每条请求必须带 %s 与 %s" % [META_VERSION_KEY, META_CLIENT_CAPS_KEY],
			"code": ERR_INVALID_PARAMS, "data": {"required": [META_VERSION_KEY, META_CLIENT_CAPS_KEY]}}
	var meta_version := str(meta.get(META_VERSION_KEY, "")).strip_edges()
	if meta_version != header_version:
		return {"error": "Header mismatch: %s 与 %s 不一致" % [HEADER_VERSION, META_VERSION_KEY],
			"code": ERR_HEADER_MISMATCH, "data": {"header": header_version, "meta": meta_version}}
	if not meta.has(META_CLIENT_CAPS_KEY):
		return {"error": "缺少 %s: 客户端能力必须逐请求声明" % META_CLIENT_CAPS_KEY,
			"code": ERR_INVALID_PARAMS, "data": {"required": META_CLIENT_CAPS_KEY}}
	# Mcp-Method 必须存在且与请求体一致; Mcp-Name 在带名字的方法上必须存在且一致。
	var header_method := str(headers.get(HEADER_METHOD, "")).strip_edges()
	if header_method.is_empty():
		return {"error": "缺少 %s 请求头" % HEADER_METHOD, "code": ERR_HEADER_MISMATCH,
			"data": {"required": HEADER_METHOD, "method": method}}
	if header_method != method:
		return {"error": "Header mismatch: %s='%s' 与请求体 method='%s' 不一致" % [HEADER_METHOD, header_method, method],
			"code": ERR_HEADER_MISMATCH, "data": {"header": header_method, "body": method}}
	var body_name := _rpc_name(req)
	var header_name := _decode_name_header(str(headers.get(HEADER_NAME, "")))
	if not body_name.is_empty() and header_name.is_empty():
		return {"error": "缺少 %s 请求头(该方法必须带)" % HEADER_NAME,
			"code": ERR_HEADER_MISMATCH, "data": {"required": HEADER_NAME, "name": body_name}}
	if not header_name.is_empty() and header_name != body_name:
		return {"error": "Header mismatch: %s='%s' 与请求体 '%s' 不一致" % [HEADER_NAME, header_name, body_name],
			"code": ERR_HEADER_MISMATCH, "data": {"header": header_name, "body": body_name}}
	var info: Dictionary = meta[META_CLIENT_INFO_KEY] if meta.get(META_CLIENT_INFO_KEY) is Dictionary else {}
	return {
		"method": method,
		"version": header_version,
		"client_info": info,
		"meta": meta,
	}


## 握手请求的上下文: 老客户端不声明版本/能力, 这里按"最小权限"补齐 —— 没有 client_info,
## 也没有任何声明能力, 后续它若真的调工具, 仍走严格校验。
func _legacy_context(req: Dictionary, headers: Dictionary) -> Dictionary:
	var rparams: Variant = req.get("params", null)
	var info: Dictionary = {}
	var requested := ""
	if rparams is Dictionary:
		var p: Dictionary = rparams
		if p.get("clientInfo") is Dictionary:
			info = p["clientInfo"]
		requested = str(p.get("protocolVersion", "")).strip_edges()
	# 回它一个自己认识、且我们语义上最接近的版本, 否则 SDK 会以"服务器版本不支持"直接失败。
	var negotiated := requested if LEGACY_VERSION.has(requested) else LEGACY_FALLBACK_VERSION
	var hv := str(headers.get(HEADER_VERSION, "")).strip_edges()
	if LEGACY_VERSION.has(hv):
		requested = hv
	return {
		"method": str(req.get("method", "")),
		"version": PROTOCOL_VERSION,
		"legacy": true,
		"requested_version": requested,
		"negotiated_version": negotiated,
		"client_info": info,
		"meta": {},
	}

## 请求体里"名字"的来源: tools/call 与 prompts/get 看 params.name, 资源类看 params.uri, tasks/* 看 params.taskId。
## tasks 也要认: 客户端按规范把 taskId 填进 Mcp-Name 让负载均衡能路由, 不认就会被判成 header 不一致。
static func _rpc_name(req: Dictionary) -> String:
	var params: Variant = req.get("params", null)
	if not (params is Dictionary):
		return ""
	var d: Dictionary = params
	var n := str(d.get("name", ""))
	if not n.is_empty():
		return n
	var uri := str(d.get("uri", ""))
	return uri if not uri.is_empty() else str(d.get("taskId", ""))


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


