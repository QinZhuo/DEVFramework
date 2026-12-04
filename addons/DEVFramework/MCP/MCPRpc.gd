@tool
extends RefCounted

## ======= JSON-RPC 分派与协议语义 =======
## 服务器只留: 生命周期 / 注册装配 / 路由转发 / 运行时桥接。
## "一个方法该怎么应答"全在这里 —— 方法表、结果装饰、分页、人机确认、资源与提示的分发。
## 跨层引用一律走 server 实例(域脚本也都是这个约定), 本模块不持任何服务器状态。

const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")
const MCPFormat := preload("res://addons/DEVFramework/MCP/MCPFormat.gd")
const MCPToolContract := preload("res://addons/DEVFramework/MCP/MCPToolContract.gd")
const MCPToolMeta := preload("res://addons/DEVFramework/MCP/MCPToolMeta.gd")
const MCPRouter := preload("res://addons/DEVFramework/MCP/MCPRouter.gd")
const MCPTransport := preload("res://addons/DEVFramework/MCP/MCPTransport.gd")

const ERR_METHOD_NOT_FOUND := MCPTransport.ERR_METHOD_NOT_FOUND
const ERR_INVALID_PARAMS := MCPTransport.ERR_INVALID_PARAMS
const ERR_INTERNAL := -32603

## 协议版本: 与传输层同一个来源, 不在协议层另抄一份。
const PROTOCOL_VERSION := MCPTransport.PROTOCOL_VERSION
const SUPPORTED_PROTOCOL_VERSIONS := MCPTransport.SUPPORTED_PROTOCOL_VERSIONS

## 服务器身份与可缓存结果的时长: 协议层事实, 与服务器实例无关。
const SERVER_NAME := "godot-dev-mcp"
const SERVER_VERSION := "0.4.0"
const META_SERVER_INFO_KEY := "io.modelcontextprotocol/serverInfo"
const LIST_TTL_MS := 600000
## 列表每页条数; 0 = 不分页。
const LIST_PAGE_SIZE := 100
## 扩展标识: 只声明**真实现了**的。skills 已实现(list/get + 与文档同源)。
const EXT_SKILLS := "io.modelcontextprotocol/skills"
## 服务器级使用说明(discover 的 instructions 字段), 面向模型。
const BASE_INSTRUCTIONS := "Godot 开发调试 MCP 服务器(编辑器/游戏双模式): 改场景节点前先 get_scene_tree/get_node_info; 不确定 Godot 原生 API 先 classdb_query; get_logs / clear_logs / eval_code 用**必填** process 参数选进程(editor|game; 游戏进程工具需游戏在跑、导出运行时=本进程); simulate_*/take_screenshot(game) 作用于游戏进程(编辑器里调用经调试线转发)。长任务(run_tests/build_native)用 job_wait 轮询; 工作流入口见 prompts/list。"

## MCPDevServer（Variant：跨编译代次不信任类型标注）
var server = null
## 已启用的工具集(见 MCPToolMeta.TOOLSETS)。空数组 = 全开。
var _enabled_toolsets := []


func _init(owner) -> void:
	server = owner

## ======= JSON-RPC 分派 =======
## 方法表是"有哪些方法"的**唯一**判据: 传输层据此回 404, 这里据此派发。
## 加一个方法只改这张表 + 一个分支, 不再有"支持多版本所以每条都要判"的分支链。
const RPC_METHODS := [
	"server/discover",
	## 单行别名: 老 SDK 仍会先握手。只回一份与 discover 同源的载荷, 不留任何状态。
	"initialize",
	"notifications/initialized",
	"tools/list",
	"tools/call",
	"prompts/list",
	"prompts/get",
	"resources/list",
	"resources/read",
	"resources/templates/list",
	"completion/complete",
	"skills/list",
	"skills/get",
	"subscriptions/listen",
]


func supports_rpc_method(method: String) -> bool:
	return RPC_METHODS.has(method)


## 处理一条 JSON-RPC 请求(MCP), 返回响应字典(通知返回空字典)。
## ctx 由传输层给出: 版本、客户端能力、客户端身份 —— 这三样都已逐请求校验过。
func handle(req: Dictionary, ctx: Dictionary = {}) -> Dictionary:
	var req_id: Variant = req.get("id", null)
	if req_id == null:
		return {}
	# JSON 数字经 JSON.parse_string 一律变 float, 回包会成 {"id":777.0}, 严格客户端认不出。
	# 整数值的 float 收回 int, 非整数 id 原样回。
	if req_id is float and float(int(req_id)) == float(req_id):
		req_id = int(req_id)
	var method: String = req.get("method", "")
	var params: Dictionary = _params(req)
	match method:
		"server/discover":
			return {"jsonrpc": "2.0", "id": req_id, "result": _discover_result()}
		"initialize":
			# 老 SDK 的握手: 它只认自己提出过的版本号, 回别的一律判"服务端版本不支持"并断开。
			# 这里只**回显**它提出的版本(请求处理不因此分叉), 让它能继续用新形状的响应。
			return {"jsonrpc": "2.0", "id": req_id, "result": _discover_result(str(params.get("protocolVersion", "")))}
		"notifications/initialized":
			return {}
		"tools/list":
			return _rpc_list(req_id, "tools", _enabled_tool_defs(), params)
		"prompts/list":
			return _rpc_list(req_id, "prompts", _prompts_domain().list_all(), params)
		"resources/list":
			return _rpc_list(req_id, "resources", _docs_items("list_all"), params)
		"resources/templates/list":
			return _rpc_list(req_id, "resourceTemplates", _docs_items("templates"), params)
		"resources/read":
			return await _rpc_resources_read(req_id, params)
		"prompts/get":
			return _rpc_prompts_get(req_id, params)
		"completion/complete":
			return _rpc_complete(req_id, params)
		"skills/list":
			return _rpc_list(req_id, "skills", _docs_items("skills_list"), params)
		"skills/get":
			return _rpc_skills_get(req_id, params)
		"tools/call":
			return await _rpc_tools_call(req_id, req, params, ctx)
		_:
			return _jsonrpc_error(req_id, ERR_METHOD_NOT_FOUND, "Method not found: %s" % method)


## ======= 结果形状的统一出口 =======
## 所有列表方法走这一条: 分页 + 缓存提示 + resultType, 不在每个分支里各写一遍。

func _rpc_list(req_id: Variant, key: String, items: Array, params: Dictionary) -> Dictionary:
	var page := _paginate(items, params)
	var result := {}
	result[key] = page["items"]
	if not str(page.get("next", "")).is_empty():
		result["nextCursor"] = page["next"]
	return {"jsonrpc": "2.0", "id": req_id, "result": _cacheable(result)}


## 可缓存结果(CacheableResult): 在普通结果之上再补 ttlMs + cacheScope。
## 清单在进程生命周期内静态, 故 ttl 给得较长; 工具集开关会主动发 list_changed 使其立即失效。
func _cacheable(result: Dictionary) -> Dictionary:
	result = _complete_result(result)
	result["ttlMs"] = LIST_TTL_MS
	result["cacheScope"] = "public"
	return result


## 普通结果(不可缓存): resultType + 服务端身份。可缓存结果见 _cacheable(它建在这之上)。
func _complete_result(result: Dictionary) -> Dictionary:
	result["resultType"] = "complete"
	result["_meta"] = {META_SERVER_INFO_KEY: _server_info()}
	return result


func _server_info() -> Dictionary:
	return {"name": SERVER_NAME, "version": SERVER_VERSION}


## 列表分页: cursor 即偏移量。列表本身必须是确定序(注册顺序), 否则分页会漏项。
func _paginate(items: Array, params: Dictionary) -> Dictionary:
	if LIST_PAGE_SIZE <= 0 or items.size() <= LIST_PAGE_SIZE:
		return {"items": items, "next": ""}
	var offset := maxi(0, str(params.get("cursor", "0")).to_int())
	var end := mini(offset + LIST_PAGE_SIZE, items.size())
	var next := "" if end >= items.size() else str(end)
	return {"items": items.slice(offset, end), "next": next}


func _params(req: Dictionary) -> Dictionary:
	var p: Variant = req.get("params", {})
	return p if p is Dictionary else {}


## 文档域的某个列表(域脚本可能是坏脚本: 降级成空表, 别让一个请求打断整条 JSON-RPC 路径)。
func _docs_items(method: String) -> Array:
	var docs: Variant = server._docs_domain()
	if docs == null:
		return []
	var out: Variant = docs.call(method)
	return out if out is Array else []


## 当前启用的工具定义。工具集为空 = 全开(默认); 关闭的集在 tools/list 里不出现,
## 也不接受调用 —— 否则"隐藏"只是把上下文省了, 模型仍会照着旧记忆瞎调。
func _enabled_tool_defs() -> Array:
	var defs: Array = server._hub_tools_for_list()
	if _enabled_toolsets.is_empty():
		return defs
	var out: Array = []
	for d in defs:
		if d is Dictionary and _enabled_toolsets.has(MCPToolMeta.toolset_of(str((d as Dictionary).get("name", "")))):
			out.append(d)
	return out


## list_toolsets 的返回体: 每个集里"当前真注册了的"工具。
func toolsets_report() -> Dictionary:
	var sets := {}
	for name in MCPToolMeta.TOOLSET_NAMES:
		var items: Array = []
		for t in MCPToolMeta.TOOLSETS.get(name, []):
			if server._tool_handlers.has(t):
				items.append(t)
		sets[name] = items
	return {
		"enabled": "all" if _enabled_toolsets.is_empty() else ", ".join(_enabled_toolsets),
		"toolset_names": MCPToolMeta.TOOLSET_NAMES,
		"toolsets": sets,
		"visible_tool_count": _enabled_tool_defs().size(),
		"total_tool_count": server._tool_defs.size(),
	}


## enable_toolset 的实现: 改启用集 → 立刻推 list_changed(客户端据此重拉, 不靠 TTL 过期)。
## 返回体里额外带上**这次新可见**的工具定义: 订阅之外的客户端若从不重拉 tools/list,
## 也能从这一次调用里拿到它们的 schema(这是"推不动就推回去"的兜底, 不是第二份清单)。
func enable_toolset(spec: String) -> Dictionary:
	var before := _visible_names()
	var raw := spec.strip_edges()
	if raw.is_empty() or raw.to_lower() == "all":
		_enabled_toolsets = []
	else:
		var want: Array = []
		for part in raw.split(",", false):
			var name := part.strip_edges()
			if not MCPToolMeta.TOOLSET_NAMES.has(name):
				return MCPResult.err_validation("未知工具集: %s" % name,
					"可用: %s; 或传 all 全部启用" % ", ".join(MCPToolMeta.TOOLSET_NAMES))
			want.append(name)
		_enabled_toolsets = want
	var report := toolsets_report()
	var added: Array = []
	var removed: Array = []
	for d in _enabled_tool_defs():
		if d is Dictionary and not before.has(str((d as Dictionary).get("name", ""))):
			added.append(d)
	var after := _visible_names()
	for n in before:
		if not after.has(n):
			removed.append(n)
	report["added_tools"] = added
	report["removed_tool_names"] = removed
	notify_tools_changed()
	return MCPResult.ok_json(report)


## 当前可见工具名(判断"这次开关多了/少了哪些")。
func _visible_names() -> Dictionary:
	var out := {}
	for d in _enabled_tool_defs():
		if d is Dictionary:
			out[str((d as Dictionary).get("name", ""))] = true
	return out


## 工具清单变了(工具集开关 / refresh_tools 重建): 通知所有订阅者立即重拉。
## 没有订阅者时是空操作 —— 绝大多数会话都是这种。
func notify_tools_changed() -> void:
	server._notifications().publish("notifications/tools/list_changed")


## server/discover 的载荷。同时带新旧两套字段名: 新版字段名(supportedVersions / _meta.serverInfo)
## 是规范要求的, protocolVersion / 顶层 serverInfo 只给尚未跟进的老 SDK 读, 不构成第二套实现。
## echo_version: 老 SDK 走 initialize 时回显它自报的版本(否则它会判"版本不支持"直接断开)。
func _discover_result(echo_version := "") -> Dictionary:
	var result := {
		"supportedVersions": SUPPORTED_PROTOCOL_VERSIONS,
		"protocolVersion": echo_version if not echo_version.is_empty() else PROTOCOL_VERSION,
		"capabilities": _server_capabilities(),
		"serverInfo": _server_info(),
		"instructions": _server_instructions(),
	}
	return _cacheable(result)


## 服务端能力: 只声明真实实现的东西。
func _server_capabilities() -> Dictionary:
	return {
		# 工具集启停会发 notifications/tools/list_changed, 故 listChanged 为 true。
		"tools": {"listChanged": true},
		"prompts": {"listChanged": false},
		"resources": {"listChanged": false},
		"completions": {},
		"extensions": {
			# 约定文档同时以 skill 目录形式暴露(见 MCPResourceDocs.skills_list)。
			EXT_SKILLS: {"directoryRead": false},
		},
	}


## 服务器级 instructions(BASE + 项目 provider 追加)。discover 与 initialize 都发它。
func _server_instructions() -> String:
	var parts: Array[String] = []
	if not BASE_INSTRUCTIONS.is_empty():
		parts.append(BASE_INSTRUCTIONS)
	parts.append_array(server._provider_instructions)
	return "\n".join(parts)


# ======= server-card(SEP-2127) =======
## 连接前就能读到的静态卡片: 谁、哪个项目、支持哪个版本、端点在哪。
## 多实例下它顺手回答了"9988 现在是谁"—— 这是纯运行时查询给不出的信息。
func server_card_json() -> String:
	var port: int = server._http.get_port() if server._http else 0
	var card := {
		"name": SERVER_NAME,
		"version": SERVER_VERSION,
		"title": "Godot DEV Framework MCP",
		"description": "Godot 4 编辑器/游戏双模式调试服务器: 场景、脚本、资源、运行期输入与测试。",
		"supportedProtocolVersions": SUPPORTED_PROTOCOL_VERSIONS,
		"transports": [{"type": "streamable-http", "url": "http://127.0.0.1:%d/mcp" % port}],
		"_meta": {
			"devframework/project": {
				"name": str(ProjectSettings.get_setting("application/config/name", "")),
				"path": ProjectSettings.globalize_path("res://"),
				"mode": server._mode,
			"instance": str(server._hub.own_instance_id) if server._hub else "",
				"pid": OS.get_process_id(),
			},
		},
	}
	return MCPFormat.json_safe(JSON.stringify(card))


func _jsonrpc_error(req_id: Variant, code: int, message: String) -> Dictionary:
	return {"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}}


# ======= 各方法的具体实现 =======

## tools/call: 身份 → 人机确认(MRTR) → 忙碌闸门 → 路由 → 校验 → 执行 → 整形。
## 顺序是有代价的: 确认放在路由之前, 才不会出现"确认完才说实例不存在"。
func _rpc_tools_call(req_id: Variant, req: Dictionary, params: Dictionary, ctx: Dictionary) -> Dictionary:
	var tool_name := str(params.get("name", ""))
	var raw_args: Variant = params.get("arguments", {})
	if not (raw_args is Dictionary):
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Invalid params: 'arguments' must be an object: %s" % str(raw_args))
	var arguments: Dictionary = raw_args
	_log_tool_args(tool_name, arguments)
	if not server._tool_handlers.has(tool_name):
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS,
			"Unknown tool: %s\n%s" % [tool_name, _toolset_hint(tool_name)])
	var gate := _resolve_interaction(tool_name, arguments, params, ctx)
	if gate.has("declined"):
		return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(MCPResult.for_protocol(MCPResult.err_validation(
			"用户拒绝执行 %s, 未做任何改动。" % tool_name, "换一种做法或先说明为什么需要这一步, 再让用户确认。")))}
	if gate.has("input_required"):
		return {"jsonrpc": "2.0", "id": req_id, "result": gate["input_required"]}
	# 多实例路由: 目标不是本实例时, 把整条请求**原样转发**到目标实例的 MCP 端点。
	var route: Dictionary = server._resolve_route(tool_name, arguments)
	if not str(route.get("error", "")).is_empty():
		return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(MCPResult.for_protocol(
			server._err_validation(str(route.get("error", "")), str(route.get("recovery", "")))))}
	if int(route.get("port", 0)) > 0:
		return await server._forward_call(req, req_id, tool_name, route)
	# 本实例执行: 摘掉只在路由层有意义的 instance 参数, 不让它进 handler 与日志。
	if not MCPRouter.HUB_TOOLS.has(tool_name):
		arguments.erase("instance")
	# 入参校验: 拦在 handler **之前**(handler 内的 VariantTool 为健壮而非诚实)。
	var arg_issues := MCPToolContract.check(server._tool_schemas.get(tool_name, {}), arguments)
	if not arg_issues.is_empty():
		return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(MCPResult.for_protocol(server._err_validation(
			"参数校验未通过 (%d 项):\n- %s" % [arg_issues.size(), "\n- ".join(arg_issues)],
			"按上述提示修正后重试; 每个参数的合法取值见 tools/list 里该工具的 inputSchema(enum/required)与 description")))}
	var busy := _busy_gate(tool_name)
	if not busy.is_empty():
		return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(MCPResult.for_protocol(busy))}
	# 安全执行: 隔离 handler 运行期错误 —— GDScript 无 try/catch, 协程中止则响应永不发出。
	var result: Dictionary = await server._safe_call_handler(server._tool_handlers[tool_name], arguments)
	# 统一输出上限: 超限转明确错误提示, 避免巨型响应撑爆上下文。
	result = MCPFormat.enforce_output_cap(tool_name, result, server._output_cap())
	if result.is_empty():
		return _jsonrpc_error(req_id, ERR_INTERNAL, "Internal error: 工具执行未返回结果")
	# 记日志便于诊断"返回异常/空"; 必须在剥离 text/is_error **之前**记, 摘要读的就是这两个字段。
	server._log_tool_result(tool_name, result)
	# 盖章: 带上"本次在哪个项目执行"(多实例下最难查的是执行在了别的项目)。
	result = server._stamp_target(result)
	# 出协议边界: 剥掉仅供进程内使用的 text / is_error —— 它们与 content[0].text 重复。
	return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(MCPResult.for_protocol(result))}


func _log_tool_args(tool_name: String, arguments: Dictionary) -> void:
	if not ProjectSettings.get_setting(server.SETTING_LOG_TOOL_RESULTS, false):
		return
	var arg_log := str(arguments)
	if arg_log.length() > 300:
		arg_log = arg_log.left(300) + ("…(已截断, 共 %d 字符)" % arg_log.length())
	LogTool.log("MCP", "工具调用(%s): %s, 参数: %s" % [server._mode, tool_name, arg_log])


## 工具不在当前启用的工具集里时的提示: 说清怎么开, 而不是只说 Unknown tool。
func _toolset_hint(tool_name: String) -> String:
	if _enabled_toolsets.is_empty():
		return ""
	var set_name := MCPToolMeta.toolset_of(tool_name)
	if set_name.is_empty() or _enabled_toolsets.has(set_name):
		return ""
	return "该工具属于未启用的工具集 '%s'; 先调 enable_toolset(toolset=\"%s\")。" % [set_name, set_name]


# ======= 人机确认(Multi Round-Trip Requests) =======
## 2026-07-28 取消了服务端主动发起的 elicitation, 改成: 服务端回 resultType=input_required,
## 客户端带着 inputResponses + requestState 重试原请求。这里只做一件事 —— 判断这条请求
## "还需要人说什么"或"人已经说了什么", 不维护任何跨请求状态。

const SETTING_CONFIRM := "dev_framework/mcp/confirm_destructive"
## requestState 有效期: 确认是"临门一脚", 过期就该重新问。
const REQUEST_STATE_TTL_MS := 300000

func _resolve_interaction(tool: String, args: Dictionary, params: Dictionary, ctx: Dictionary) -> Dictionary:
	if not MCPToolMeta.needs_confirm(tool):
		return {}
	if not bool(ProjectSettings.get_setting(SETTING_CONFIRM, true)):
		return {}
	var verdict := _read_approval(tool, args, params)
	if verdict == "accepted":
		return {}
	if verdict == "declined":
		return {"declined": true}
	# 客户端不支持 elicitation 时不做无意义的往返: 问不出人, 只会多一轮失败。
	if not _client_supports_elicitation(ctx):
		return {}
	return {"input_required": {
		"resultType": "input_required",
		"inputRequests": {"confirm": {
			"method": "elicitation/create",
			"params": {
				"mode": "form",
				"message": "确认执行 %s？\n参数: %s\n该操作不可撤销或影响运行中的进程。" % [tool, JSON.stringify(args).left(500)],
				"requestedSchema": {
					"type": "object",
					"properties": {"approve": {"type": "boolean", "title": "确认执行", "default": false}},
					"required": ["approve"],
				},
			},
		}},
		"requestState": _make_request_state(tool, args),
	}}


static func _client_supports_elicitation(ctx: Dictionary) -> bool:
	var caps: Dictionary = ctx.get("client_caps", {})
	return caps.has("elicitation")


## 校验重试请求里的确认结果: accept → accepted, decline/cancel → declined, 其余返回空(继续问)。
func _read_approval(tool: String, args: Dictionary, params: Dictionary) -> String:
	var responses: Variant = params.get("inputResponses", null)
	if not (responses is Dictionary):
		return ""
	if not _verify_request_state(tool, args, str(params.get("requestState", ""))):
		# 状态串过期或被改动: 不采信, 重新问一次(规范允许重复回 input_required)。
		return ""
	var entry: Variant = (responses as Dictionary).get("confirm", null)
	if not (entry is Dictionary):
		return ""
	var action := str((entry as Dictionary).get("action", ""))
	if action == "decline" or action == "cancel":
		return "declined"
	if action != "accept":
		return ""
	var content: Variant = (entry as Dictionary).get("content", {})
	return "accepted" if content is Dictionary and bool((content as Dictionary).get("approve", false)) else "declined"


## requestState: 只证明"这次确认对应这条请求、且没过期"。用 HMAC 保护, 防客户端改写参数。
func _make_request_state(tool: String, args: Dictionary) -> String:
	var payload := {
		"tool": tool,
		"digest": _args_digest(tool, args),
		"exp": Time.get_unix_time_from_system() + REQUEST_STATE_TTL_MS / 1000.0,
	}
	var body := Marshalls.utf8_to_base64(JSON.stringify(payload))
	return "%s.%s" % [body, _sign(body)]


func _verify_request_state(tool: String, args: Dictionary, state: String) -> bool:
	var parts := state.split(".", false, 1)
	if parts.size() != 2 or parts[1] != _sign(parts[0]):
		return false
	var parsed: Variant = JSON.parse_string(Marshalls.base64_to_utf8(parts[0]))
	if not (parsed is Dictionary):
		return false
	var p: Dictionary = parsed
	if str(p.get("tool", "")) != tool or str(p.get("digest", "")) != _args_digest(tool, args):
		return false
	return float(p.get("exp", 0)) >= Time.get_unix_time_from_system()


func _sign(body: String) -> String:
	var key := str(ProjectSettings.get_setting(MCPTransport.SETTING_TOKEN, "devframework"))
	if key.is_empty():
		key = "devframework"
	var crypto := Crypto.new()
	return crypto.hmac_digest(HashingContext.HASH_SHA256, key.to_utf8_buffer(), body.to_utf8_buffer()).hex_encode()


func _args_digest(tool: String, args: Dictionary) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update((tool + JSON.stringify(args, "", true)).to_utf8_buffer())
	return ctx.finish().hex_encode()


# ======= 编辑器忙碌闸门 =======
## 编辑器重扫资源/导入期间改场景会得到"改了但没生效"的假成功, 也可能让命令排队到超时。
## 在派发**之前**就拒绝, 并给出一条可执行的恢复路径。
func _busy_gate(tool_name: String) -> Dictionary:
	if not server.is_editor_mode() or MCPToolMeta.is_read_only(tool_name):
		return {}
	# 编辑器引用只在 MCPEditorEnv 里(它不进导出包解析图), 这里只取判定结果。
	var env: Variant = server._mod("MCPEditorEnv")
	if env == null or not (env is GDScript) or not (env as GDScript).has_script_method("busy_reason"):
		return {}
	var why := str(env.busy_reason())
	if why.is_empty():
		return {}
	return MCPResult.err_transient(
		"%s, 此刻执行 %s 可能改到一半或排队到超时(EDITOR_BUSY)。" % [why, tool_name],
		"等重扫结束再重试; 只读工具现在仍可用。")


# ======= resources: 静态文档 + 活资源(模板展开) =======

func _rpc_resources_read(req_id: Variant, params: Dictionary) -> Dictionary:
	var uri := str(params.get("uri", ""))
	var contents: Array = await _read_resource(uri)
	if contents.is_empty():
		# SEP-2164: 资源不存在用 -32602(不再自造 -32002)。
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Resource not found: %s" % uri)
	return {"jsonrpc": "2.0", "id": req_id, "result": _cacheable({"contents": contents})}


## 资源读取的唯一入口: godot:// 走活数据(转调对应工具), 其余交给文档域(含 skill://)。
func _read_resource(uri: String) -> Array:
	if uri.begins_with("godot://"):
		var text: String = await _read_live_resource(uri)
		return [] if text.is_empty() else [{"uri": uri, "mimeType": "text/plain", "text": text}]
	var docs: Variant = server._docs_domain()
	if docs == null:
		return []
	var res: Variant = docs.read(uri)
	if not (res is Dictionary):
		return []
	var out: Variant = (res as Dictionary).get("contents", [])
	return out if out is Array else []


## 活资源表: 每条都是"某个已有工具的一次调用"。不复制业务逻辑, 只声明 URI 形状。
const LIVE_RESOURCES := [
	{"prefix": "godot://project/info", "tool": "get_project_info", "arg": "", "convert": "none"},
	{"prefix": "godot://editor/activity", "tool": "get_editor_activity", "arg": "", "convert": "none"},
	{"prefix": "godot://scene/tree/", "tool": "get_scene_tree", "arg": "max_depth", "convert": "int"},
	{"prefix": "godot://node/", "tool": "get_node_info", "arg": "path", "convert": "text"},
	{"prefix": "godot://script/", "tool": "read_file", "arg": "path", "convert": "res"},
	{"prefix": "godot://log/errors", "tool": "get_logs", "arg": "", "convert": "none", "extra": {"process": "editor", "kind": "error", "max": 50}},
]


func _read_live_resource(uri: String) -> String:
	for row in LIVE_RESOURCES:
		var prefix := str(row["prefix"])
		if not uri.begins_with(prefix):
			continue
		var tail := uri.substr(prefix.length()).uri_decode()
		var args: Dictionary = (row.get("extra", {}) as Dictionary).duplicate()
		var arg := str(row["arg"])
		if not arg.is_empty():
			match str(row["convert"]):
				"int":
					args[arg] = tail.to_int()
				"res":
					args[arg] = "res://" + tail
				_:
					args[arg] = tail
		var tool := str(row["tool"])
		if not server._tool_handlers.has(tool):
			return ""
		var result: Dictionary = await server._safe_call_handler(server._tool_handlers[tool], args)
		return str(result.get("text", ""))
	return ""


# ======= prompts / completion / skills =======

func _prompts_domain() -> Variant:
	return server._mod("MCPPrompts")


func _rpc_prompts_get(req_id: Variant, params: Dictionary) -> Dictionary:
	var name := str(params.get("name", ""))
	var args: Variant = params.get("arguments", {})
	var got: Variant = _prompts_domain().prompt(name, args if args is Dictionary else {})
	if not (got is Dictionary) or (got as Dictionary).is_empty():
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Unknown prompt: %s" % name)
	return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(got)}


## completion/complete: 参数补全。prompt 参数走 prompts 模块, 资源 URI 走文档清单。
func _rpc_complete(req_id: Variant, params: Dictionary) -> Dictionary:
	var refobj: Dictionary = params.get("ref", {}) if params.get("ref") is Dictionary else {}
	var argument: Dictionary = params.get("argument", {}) if params.get("argument") is Dictionary else {}
	var arg_name := str(argument.get("name", ""))
	var value := str(argument.get("value", ""))
	var values: Array = []
	match str(refobj.get("type", "")):
		"ref/prompt":
			values = _prompts_domain().complete(arg_name, value)
		"ref/resource":
			var docs: Variant = server._docs_domain()
			var uris: Array = [] if docs == null else docs.uris()
			for u in uris:
				if value.is_empty() or str(u).contains(value):
					values.append(u)
	var out := {"completion": {"values": values.slice(0, 100), "total": values.size(), "hasMore": values.size() > 100}}
	return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(out)}


func _rpc_skills_get(req_id: Variant, params: Dictionary) -> Dictionary:
	var docs: Variant = server._docs_domain()
	var entry: Variant = null if docs == null else docs.skill_entry(str(params.get("uri", "")))
	if not (entry is Dictionary) or (entry as Dictionary).is_empty():
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Unknown skill: %s" % str(params.get("uri", "")))
	return {"jsonrpc": "2.0", "id": req_id, "result": _cacheable({"skill": entry})}


