@tool
extends RefCounted

## ======= JSON-RPC 分派与协议语义 =======
## 服务器只留生命周期 / 注册装配 / 路由转发 / 运行时桥接; "一个方法该怎么应答"全在这里(方法表、结果装饰、分页、资源与提示分发)。
## 跨层引用一律走 server 实例(域脚本同此约定), 本模块不持任何服务器状态。

const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")
const MCPFormat := preload("res://addons/DEVFramework/MCP/MCPFormat.gd")
const MCPArgs := preload("res://addons/DEVFramework/MCP/MCPArgs.gd")
const MCPToolContract := preload("res://addons/DEVFramework/MCP/MCPToolContract.gd")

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
## 扩展标识: 只声明**真实现了**的(skills: list/get, 与文档同源; tasks: tasks/get|cancel + notifications/tasks)。
const EXT_SKILLS := "io.modelcontextprotocol/skills"
const EXT_TASKS := "io.modelcontextprotocol/tasks"
## 任务轮询建议间隔与结果保留时长: 与 JobTool.KEEP_FINISHED_MS 对齐, 否则客户端按 ttlMs 来取时会扑空。
const TASK_POLL_INTERVAL_MS := 1200
const TASK_TTL_MS := 1800000
## 服务器级使用说明(discover 的 instructions 字段), 面向模型。
const BASE_INSTRUCTIONS := "Godot 开发调试 MCP 服务器(编辑器/游戏双模式)。改场景前先 get_scene_tree/get_node_info; 不确定 Godot API 先 query_classdb; get_logs/clear_logs/eval_code 的 process 参数必填(editor|game)。长任务(run_tests/build_native/export_build)超窗后返回 job_id: 支持 Tasks 扩展的客户端自动收到 task 并自行轮询, 其余用 job_wait(job_id)。未列出的工具用 search_tools 发现。工程纪律见 devframework://docs/discipline。"

## MCPDevServer（Variant：跨编译代次不信任类型标注）
var server = null
## 默认启用的工具集(见 _meta().TOOLSETS)。常驻面只留 core, 但 core 里必须有 control_game ——
## 否则"让游戏跑起来"这个入口本身不可见, live 域里的东西就永远没机会被发现。
const DEFAULT_TOOLSETS := ["core"]
## 工具集按**调用方**分别记住(键 = MCPIdentity.key()): 面板探针、多个 agent 共用同一个编辑器进程,
## 一个人 set_toolsets 不该改掉另一个人看到的工具面。空数组 = 全开。
var _toolsets_by_actor := {}


func _init(owner) -> void:
	server = owner


## 本次请求的调用方当前启用的工具集。
## 热重载会留下"旧实例 + 新脚本"的组合: 本代新增的成员在那个实例上还没初始化(读到 null)。
## 那种实例必须退回默认集 —— 否则 tools/list 会因为一次热重载默默变成"全开", 58 份 schema 一次性推给客户端。
func _enabled_toolsets() -> Array:
	var map: Variant = _toolsets_by_actor
	if not (map is Dictionary):
		return DEFAULT_TOOLSETS
	return (map as Dictionary).get(str(server.actor({})), DEFAULT_TOOLSETS)

## ======= JSON-RPC 分派 =======
## 方法表是"有哪些方法"的**唯一**判据(传输层据此回 404, 这里据此派发); 加一个方法只改这张表 + 一个分支。
const RPC_METHODS := [
	"server/discover",
	## 老式客户端(面板探针用的 SDK 1.x)只会发这两条握手。它们无副作用, 且只回能力声明。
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
	## Tasks 扩展(2026-07-28): 长任务不再靠客户端反复调工具轮询, 由宿主按 taskId 拉状态。
	"tasks/get",
	"tasks/cancel",
]


func supports_rpc_method(method: String) -> bool:
	return RPC_METHODS.has(method)


## 握手结果: 只回能力声明, 不建会话、不发 Mcp-Session-Id。
## protocolVersion 回的是**客户端自己认识**的版本(由传输层按它请求的值挑选), 否则 SDK 会直接判失败。
func _legacy_initialize(ctx: Dictionary) -> Dictionary:
	var ver := str(ctx.get("negotiated_version", ""))
	if ver.is_empty():
		ver = MCPTransport.LEGACY_FALLBACK_VERSION
	var caps: Dictionary = _server_capabilities()
	var result := {
		"protocolVersion": ver,
		"capabilities": caps,
		"serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
		"instructions": _server_instructions(),
	}
	return result


## 处理一条 JSON-RPC 请求(MCP), 返回响应字典(通知返回空字典)。ctx 由传输层给出, 版本/客户端能力/身份都已逐请求校验过。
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
			return {"jsonrpc": "2.0", "id": req_id, "result": _legacy_initialize(ctx)}
		"notifications/initialized":
			return {}
		"tools/list":
			return _rpc_list(req_id, "tools", _enabled_tool_defs(), params)
		"prompts/list":
			return _rpc_list(req_id, "prompts", server._mod("MCPPrompts").list_all(), params)
		"resources/list":
			return _docs_list(req_id, "resources", "list_all", params)
		"resources/templates/list":
			return _docs_list(req_id, "resourceTemplates", "templates", params)
		"resources/read":
			return await _rpc_resources_read(req_id, params)
		"prompts/get":
			return _rpc_prompts_get(req_id, params)
		"completion/complete":
			return _rpc_complete(req_id, params)
		"skills/list":
			return _docs_list(req_id, "skills", "skills_list", params)
		"skills/get":
			return _rpc_skills_get(req_id, params)
		"tools/call":
			return await _rpc_tools_call(req_id, req, params, ctx)
		"tasks/get":
			return _rpc_tasks_get(req_id, params)
		"tasks/cancel":
			return _rpc_tasks_cancel(req_id, params)
		_:
			return _jsonrpc_error(req_id, ERR_METHOD_NOT_FOUND, "Method not found: %s" % method)


## 所有列表方法的统一出口: 分页 + 缓存提示 + resultType, 不在每个分支里各写一遍。

func _rpc_list(req_id: Variant, key: String, items: Array, params: Dictionary) -> Dictionary:
	var page := _paginate(items, params)
	var result := {}
	result[key] = page["items"]
	if not str(page.get("next", "")).is_empty():
		result["nextCursor"] = page["next"]
	return {"jsonrpc": "2.0", "id": req_id, "result": _cacheable(result)}


## 可缓存结果(CacheableResult): 补 ttlMs + cacheScope。清单在进程内静态故 ttl 给得较长, 工具集开关会主动发 list_changed 使其立即失效。
func _cacheable(result: Dictionary) -> Dictionary:
	result = _complete_result(result)
	result["ttlMs"] = LIST_TTL_MS
	result["cacheScope"] = "public"
	return result


## 普通结果(不可缓存): resultType。**不发 _meta.serverInfo**: 身份已在 discover/initialize 给过,
## 每次调用再带一份 115 字节是纯税; 且 _meta 要留给调用链上更具体的标记(_meta.target), 不能覆盖掉它。
func _complete_result(result: Dictionary) -> Dictionary:
	result["resultType"] = "complete"
	if not (result.get("_meta") is Dictionary):
		result["_meta"] = {}
	return result


## 工具表按磁盘版本取: 改 MCPToolMeta 与改域脚本一样只需 refresh_tools, 不必重启编辑器。
func _meta() -> Variant:
	return server._mod("MCPToolMeta")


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


## 文档域的列表出口: 域不可用要如实报错, 不能回空表 —— 空表会让调用方以为真的没有资源。
func _docs_list(req_id: Variant, key: String, method: String, params: Dictionary) -> Dictionary:
	var docs: Variant = server._mod("MCPDocs")
	if docs == null:
		return _jsonrpc_error(req_id, ERR_INTERNAL, "资源文档域不可用(MCPDocs.gd 编译失败或缺少入口); 修好后 refresh_tools 重试")
	var items: Variant = docs.call(method)
	if not (items is Array):
		return _jsonrpc_error(req_id, ERR_INTERNAL, "资源文档域缺少 %s() 或返回值不是数组" % method)
	return _rpc_list(req_id, key, items, params)


## 当前启用的工具定义。工具集为空 = 全开(默认); 关闭的集在 tools/list 里不出现。
## 注意"不出现"≠"不能调": 隐藏的工具仍可直接调用(见 search_tools 的 note) —— 这是有意的,
## 上下文预算省在清单上, 而不是把人已经记住的调用路径也一起堵死。
func _enabled_tool_defs() -> Array:
	var defs: Array = server.tools_for_list()
	var enabled: Array = _enabled_toolsets()
	if enabled.is_empty():
		return defs
	var out: Array = []
	for d in defs:
		if d is Dictionary and enabled.has(_meta().toolset_of(str((d as Dictionary).get("name", "")))):
			out.append(d)
	return out


## 工具检索: 常驻面只留 core, 其余靠这里按需发现。隐藏的工具照样能被调用。
func search_tools(query: String, detail := "brief", limit := 8) -> Dictionary:
	var terms: Array = query.strip_edges().to_lower().split(" ", false)
	var hits: Array = []
	for d in server._tool_defs:
		if not (d is Dictionary):
			continue
		var def: Dictionary = d
		var score := _score_def(def, terms)
		if score > 0:
			hits.append({"score": score, "def": def})
	hits.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		if int(a["score"]) == int(b["score"]):
			return str((a["def"] as Dictionary)["name"]) < str((b["def"] as Dictionary)["name"])
		return int(a["score"]) > int(b["score"]))
	var out: Array = []
	for h in hits.slice(0, maxi(1, limit)):
		var def: Dictionary = h["def"]
		var name := str(def.get("name", ""))
		match detail:
			"names":
				out.append(name)
			"full":
				out.append(def)
			_:
				var item := {
					"name": name,
					"toolset": _meta().toolset_of(name),
					"read_only": bool((def.get("annotations", {}) as Dictionary).get("readOnlyHint", false)),
					"description": str(def.get("description", "")).left(90),
				}
				var sig := _arg_signature(def)
				if not sig.is_empty():
					item["args"] = sig
				out.append(item)
	return MCPResult.ok_json({
		"query": query,
		"matched": hits.size(),
		"returned": out.size(),
		"tools": out,
		"note": "隐藏的工具本次会话可直接调用; set_toolsets 只影响 tools/list 清单, 且要客户端收到 list_changed 后重拉 —— 不订阅长流的客户端(多数)要重连才看得到新清单。",
	})


## brief 里带参数签名(* = 必填), 让"搜一次就能直接调", 省掉再取一次 full 的往返(整份 schema 约 700~1500 字符)。
static func _arg_signature(def: Dictionary) -> String:
	var schema: Variant = def.get("inputSchema", null)
	if not (schema is Dictionary):
		return ""
	var props: Variant = (schema as Dictionary).get("properties", null)
	if not (props is Dictionary) or (props as Dictionary).is_empty():
		return ""
	var req: Variant = (schema as Dictionary).get("required", [])
	var required: Array = req if req is Array else []
	var parts := PackedStringArray()
	for key in (props as Dictionary).keys():
		parts.append("%s%s:%s" % [str(key), "*" if required.has(key) else "", _type_letter((props as Dictionary)[key])])
	return " ".join(parts).left(200)


static func _type_letter(spec: Variant) -> String:
	if not (spec is Dictionary):
		return "any"
	match str((spec as Dictionary).get("type", "")):
		"string":
			return "str"
		"integer":
			return "int"
		"number":
			return "num"
		"boolean":
			return "bool"
		"array":
			return "arr"
		"object":
			return "obj"
		_:
			return "any"


## 多词查询的匹配: **每个词各自找最佳匹配**, 命中就计分, 再用覆盖度做阻尼。
## 旧实现要求"每个词都命中"才给分, 于是 "game live screenshot" 这类自然多词查询直接 0 命中 ——
## 而 search_tools 是常驻面之外唯一的发现入口, 它失效等于"工具集收窄"变成了"能力丢失"。
const FUZZY_MIN := 0.55
## 参与模糊匹配的最短长度: 描述里像 "uid://xxx" 这种占位碎片, 与任意短串的相似度都能过线,
## 于是乱码查询也会"命中"。短于此长度只走精确/子串, 不做相似度。
const FUZZY_MIN_LEN := 4

static func _score_def(def: Dictionary, terms: Array) -> int:
	var name := str(def.get("name", ""))
	var desc := str(def.get("description", ""))
	var total := 0
	var hit := 0
	for term in terms:
		var s := _term_score(str(term), name, desc)
		if s > 0:
			hit += 1
			total += s
	if hit == 0:
		return 0
	return total * hit / maxi(1, terms.size())


## 单个词对一条工具定义的最佳得分: 标识符(精确/前缀/子串/去下划线)优先, 其次描述子串, 最后拼写容错。
static func _term_score(term: String, name: String, desc: String) -> int:
	var t := term.to_lower()
	if t.is_empty():
		return 0
	var n := name.to_lower()
	if n == t:
		return 100
	if n.begins_with(t):
		return 60
	if n.contains(t):
		return 40
	# 下划线/空格抹平再比一次: "take screenshot" 要能命中 take_screenshot。
	var flat_t := t.replace("_", "").replace(" ", "")
	var flat_n := n.replace("_", "")
	if not flat_t.is_empty() and flat_n.contains(flat_t):
		return 35
	if desc.to_lower().contains(t):
		return 15
	# 中文没有词边界: "场景树" 在描述里写作"场景的节点树", 整串 contains 命不中。按单字覆盖率给分。
	if _has_cjk(t) and _cjk_ratio(t, desc.to_lower()) >= 0.6:
		return int(_cjk_ratio(t, desc.to_lower()) * 15.0)
	if flat_t.length() < FUZZY_MIN_LEN:
		return 0
	# 拼写容错: 引擎内置的 String.similarity(与编辑器模糊搜索同一类判据), 短词打错一两个字母仍能命中。
	var best := flat_n.similarity(flat_t)
	for w in _desc_words(desc):
		var sim := str(w).similarity(flat_t)
		if sim > best:
			best = sim
	return int(best * 30.0) if best >= FUZZY_MIN else 0


## 描述里参与模糊匹配的词: 只取前 24 个 >=FUZZY_MIN_LEN 字符的词 —— 整段描述与一个短词做相似度没有意义。
## (中文描述没有空格, 靠上面的 desc.contains 与 _cjk_ratio 命中, 不走这里。)
static func _desc_words(desc: String) -> Array:
	var cleaned := desc.to_lower()
	for sep in [",", "。", "，", "/", "(", ")", ":", ";", "\n", "=", "|"]:
		cleaned = cleaned.replace(sep, " ")
	var out: Array = []
	for w in cleaned.split(" ", false):
		var t := str(w).strip_edges()
		if t.length() >= FUZZY_MIN_LEN:
			out.append(t)
		if out.size() >= 24:
			break
	return out


## 含中日韩字符吗(这类文本没有空格分词, 不能指望整串子串匹配)。
static func _has_cjk(s: String) -> bool:
	for i in s.length():
		if s.unicode_at(i) > 0x2E7F:
			return true
	return false


## 单字覆盖率: 查询里有多少比例的字在 text 里出现过。
## 用单字而不用二元组: "场景树" 对 "…编辑场景的节点树…" 二元组只有 1/2, 而单字是 3/3 ——
## 后者能把 get_scene_tree 这种"字都在、顺序不同"的排到前面, 二元组不能。
static func _cjk_ratio(term: String, text: String) -> float:
	if term.length() < 2 or text.is_empty():
		return 0.0
	var hit := 0
	for i in term.length():
		if text.contains(term[i]):
			hit += 1
	return float(hit) / float(term.length())


## list_toolsets 的返回体: 每个集里"当前真注册了的"工具。
func toolsets_snapshot() -> Dictionary:
	var sets := {}
	for name in _meta().TOOLSET_NAMES:
		var items: Array = []
		for t in _meta().TOOLSETS.get(name, []):
			if server._tool_handlers.has(t):
				items.append(t)
		sets[name] = items
	var enabled: Array = _enabled_toolsets()
	return {
		"actor": str(server.actor({})),
		"enabled": "all" if enabled.is_empty() else ", ".join(enabled),
		"toolset_names": _meta().TOOLSET_NAMES,
		"toolsets": sets,
		"visible_tool_count": _enabled_tool_defs().size(),
		"total_tool_count": server._tool_defs.size(),
	}


## set_toolsets 的实现: 只改**本调用方**的启用集 → 立刻推 list_changed。
## 不回传被放开工具的 schema —— 本服务器只对齐 2026-07-28, 要新清单就按通知重拉 tools/list。
func set_toolsets(spec: String) -> Dictionary:
	var raw := spec.strip_edges()
	var who := str(server.actor({}))
	# 同 _enabled_toolsets: 旧实例上这个字典可能还没初始化。
	if not (_toolsets_by_actor is Dictionary):
		_toolsets_by_actor = {}
	if raw.is_empty() or raw.to_lower() == "all":
		_toolsets_by_actor[who] = []
	else:
		var want: Array = []
		for part in raw.split(",", false):
			var name := part.strip_edges()
			if name.is_empty():
				continue
			if not _meta().TOOLSET_NAMES.has(name):
				return MCPResult.err_validation("未知工具集: %s" % name,
					"可用: %s; 或传 all 全部启用" % ", ".join(_meta().TOOLSET_NAMES))
			want.append(name)
		# 只有分隔符(如 "," 或 " , ")会解析出空表, 而空表在此处的语义是"全开" —— 与调用方意图相反。
		if want.is_empty():
			return MCPResult.err_validation("没解析出任何工具集: '%s'" % spec,
				"用逗号分隔的集名, 如 scene,live; 要全部启用传 all")
		_toolsets_by_actor[who] = want
	var report := toolsets_snapshot()
	notify_tools_changed()
	return MCPResult.ok_json(report)


## 工具清单变了(工具集开关 / refresh_tools 重建) → 通知所有订阅者立即重拉; 没有订阅者时是空操作。
func notify_tools_changed() -> void:
	server._notifications().publish("notifications/tools/list_changed")


## server/discover 的载荷: 规范形状(supportedVersions + _meta.serverInfo + 缓存提示), 不回填旧字段名 —— 只服务 2026-07-28 的客户端。
func _discover_result() -> Dictionary:
	var result := {
		"supportedVersions": SUPPORTED_PROTOCOL_VERSIONS,
		"capabilities": _server_capabilities(),
		"instructions": _server_instructions(),
		"_meta": {META_SERVER_INFO_KEY: _server_info()},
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
			# 约定文档同时以 skill 目录形式暴露(见 MCPDocs.skills_list)。
			EXT_SKILLS: {"directoryRead": false},
			# 长任务由 JobTool 承载: taskId 即 job_id, tasks/get 读状态, tasks/cancel 发协作式取消。
			EXT_TASKS: {},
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
## 连接前就能读到的静态卡片: 谁、哪个项目、支持哪个版本、端点在哪 —— 多实例下它顺手回答了"9988 现在是谁"。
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

## tools/call: 忙碌闸门 → 路由 → 校验 → 执行 → 整形。
## 不做人机确认: 是否拦截/确认由宿主决定(annotations.destructiveHint 就是给宿主看的信号), 服务器不替宿主再问一遍。
func _rpc_tools_call(req_id: Variant, req: Dictionary, params: Dictionary, ctx: Dictionary = {}) -> Dictionary:
	var tool_name := str(params.get("name", ""))
	var raw_args: Variant = params.get("arguments", {})
	if not (raw_args is Dictionary):
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Invalid params: 'arguments' must be an object: %s" % str(raw_args))
	var arguments: Dictionary = raw_args
	_log_tool_args(tool_name, arguments)
	if not server._tool_handlers.has(tool_name):
		# 改名后客户端缓存的清单可能还是旧名: 直接给最接近的现名, 并点明重连可刷新。
		var near := MCPArgs.nearest(tool_name, server._tool_handlers.keys())
		var lead := "" if near.is_empty() else "最接近的现有工具: %s(工具可能已改名, 重连 MCP 客户端可刷新清单)\n" % near
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS,
			"Unknown tool: %s\n%s%s" % [tool_name, lead, _toolset_hint(tool_name)])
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
	# fields / limit / max_chars: 任何工具都接受的通用裁剪参数, 在 schema 未声明同名参数时生效。
	var schema: Dictionary = server._tool_schemas.get(tool_name, {})
	var projection := MCPFormat.take_projection(arguments, schema)
	var arg_issues := MCPArgs.check(schema, arguments)
	if not arg_issues.is_empty():
		return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(MCPResult.for_protocol(server._err_validation(
			"参数校验未通过 (%d 项):\n- %s" % [arg_issues.size(), "\n- ".join(arg_issues)],
			"按上述提示修正后重试; 每个参数的合法取值见 tools/list 里该工具的 inputSchema(enum/required)与 description")))}
	var busy := _busy_gate(tool_name)
	if not busy.is_empty():
		return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(MCPResult.for_protocol(busy))}
	# 归属随请求走: MCPIdentity._now 是进程全局的, 并发请求(另一个 handler 正在 await)会把它们互相串掉。
	# 把本请求的 actor 钉进参数, handler 里的 server.actor(args) 读到的就永远是发起者,
	# 而不是"最后进来的那条请求"。注入必须在入参校验之后(否则会被当成未知参数报错)。
	arguments["_request_actor"] = server.actor({})
	# 安全执行: 隔离 handler 运行期错误 —— GDScript 无 try/catch, 协程中止则响应永不发出。
	var result: Dictionary = await server._safe_call_handler(server._tool_handlers[tool_name], arguments)
	result = MCPFormat.project(result, projection)
	result = MCPFormat.enforce_output_cap(tool_name, result, server._output_cap())
	if result.is_empty():
		return _jsonrpc_error(req_id, ERR_INTERNAL, "Internal error: 工具执行未返回结果")
	# 记日志便于诊断"返回异常/空"; 必须在剥离 text/is_error **之前**记, 摘要读的就是这两个字段。
	server._log_tool_result(tool_name, result)
	# 变更流水: 只有真的改了东西才记, 读操作不占位。
	if not bool(result.get("is_error", false)) and not _meta().is_read_only(tool_name):
		server.note_change(tool_name, _change_target(arguments))
	# 盖章: 带上"本次在哪个项目执行"(多实例下最难查的是执行在了别的项目)。
	result = server._stamp_target(result)
	# 出协议边界: 剥掉仅供进程内使用的 text / is_error —— 它们与 content[0].text 重复。
	var shaped := MCPResult.for_protocol(result)
	# 长任务: 客户端声明了 Tasks 扩展就直接给 task, 由宿主自己 tasks/get —— 不必让模型为每次轮询付一轮上下文。
	if client_supports_tasks(ctx) and _is_running_job(shaped):
		# 任务视图要墙上时钟(createdAt/updatedAt 是 ISO8601), 工具结果里那份快照没有。
		var view: Dictionary = JobTool.task_view(str(shaped.get("job_id", "")))
		return {"jsonrpc": "2.0", "id": req_id, "result": task_from_snapshot(view if not view.has("error") else shaped)}
	return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(shaped)}


# ======= Tasks 扩展(SEP-2663) =======
## 客户端是否声明了 Tasks 扩展: 能力逐请求携带(2026-07-28 无会话状态), 不能缓存成连接级开关。
static func client_supports_tasks(ctx: Dictionary) -> bool:
	var meta: Variant = ctx.get("meta", null)
	if not (meta is Dictionary):
		return false
	var caps: Variant = (meta as Dictionary).get(MCPTransport.META_CLIENT_CAPS_KEY, null)
	if not (caps is Dictionary):
		return false
	var exts: Variant = (caps as Dictionary).get("extensions", null)
	return exts is Dictionary and (exts as Dictionary).has(EXT_TASKS)


## 长任务快照的判据: job 三件套齐全且仍在跑(completed 的 job 直接回结果, 不必再给 task)。
## 快照住在 structuredContent 里(ok_json 的形状), 顶层只有 text/content —— 只看顶层会永远判 false。
static func _is_running_job(result: Dictionary) -> bool:
	var snap: Variant = result.get("structuredContent", null)
	if not (snap is Dictionary):
		snap = result
	var d: Dictionary = snap
	return bool(d.get("running", false)) and d.has("job_id") and d.has("status")


## job 快照 → task 对象。status 只取协议允许的值: 用例断言失败仍算 completed —— 协议把 failed 留给 JSON-RPC 级错误。
static func task_from_snapshot(snap: Dictionary) -> Dictionary:
	var state := _task_status(str(snap.get("status", "")))
	var task := {
		"resultType": "task",
		"taskId": str(snap.get("job_id", "")),
		"status": state,
		"createdAt": _iso_time(float(snap.get("started_wall", 0.0))),
		"lastUpdatedAt": _iso_time(float(snap.get("updated_wall", snap.get("started_wall", 0.0)))),
		"ttlMs": TASK_TTL_MS,
		"pollIntervalMs": TASK_POLL_INTERVAL_MS,
	}
	var msg := _task_message(snap)
	if not msg.is_empty():
		task["statusMessage"] = msg
	if state == "failed":
		task["error"] = {"code": ERR_INTERNAL, "message": str(snap.get("error", msg))}
	if state == "completed":
		task["result"] = _task_tool_result(snap)
	return task


static func _task_status(job_status: String) -> String:
	match job_status:
		"running":
			return "working"
		"timeout":
			return "failed"
		_:
			return "completed"


## 一行进度: 宿主据此显示"跑到哪了", 也省掉为看进度而多调一次工具。
static func _task_message(snap: Dictionary) -> String:
	var parts := PackedStringArray()
	var total := int(snap.get("total", 0))
	if total > 0:
		parts.append("%d/%d" % [int(snap.get("progress", 0)), total])
	for key in ["current", "message"]:
		var text := str(snap.get(key, ""))
		if not text.is_empty():
			parts.append(text)
	if bool(snap.get("cancel_requested", false)):
		parts.append("已请求取消")
	if parts.is_empty() and str(snap.get("status", "")) == "running":
		# job key 可能很长(内联测试的源码就在里面)且带换行: 只取首行并截断, 状态行塞源码没有意义。
		parts.append(str(snap.get("key", "")).get_slice("\n", 0).left(48))
	return " · ".join(parts)


## task.result 必须与 tools/call 的结果同形: job 落终态时 JobTool.status 已把工具结果并进快照。
static func _task_tool_result(snap: Dictionary) -> Dictionary:
	if snap.get("content") is Array:
		var out := {"content": snap["content"], "isError": bool(snap.get("isError", snap.get("is_error", false)))}
		if snap.get("structuredContent") is Dictionary:
			out["structuredContent"] = snap["structuredContent"]
		return out
	# 看门狗裁决/无工具结果的情形: 用快照兜一个可读结果, 不能回空 content。
	return {"content": [{"type": "text", "text": JSON.stringify(_task_public(snap))}], "isError": true}


static func _task_public(snap: Dictionary) -> Dictionary:
	var out := {}
	for key in ["job_id", "key", "status", "elapsed_text", "progress", "total", "eta_text", "cancel_requested", "error"]:
		if snap.has(key):
			out[key] = snap[key]
	return out


static func _iso_time(unix_seconds: float) -> String:
	if unix_seconds <= 0.0:
		return "1970-01-01T00:00:00Z"
	# 第二参是 use_space(而非 utc): 传 true 会得到"YYYY-MM-DD HH:MM:SS", 不是 ISO8601。
	return Time.get_datetime_string_from_unix_time(int(unix_seconds)) + "Z"


## tasks/get: 读状态; 终态时把工具结果一并带回(客户端一次拿到, 不必再调工具)。
func _rpc_tasks_get(req_id: Variant, params: Dictionary) -> Dictionary:
	var snap: Dictionary = JobTool.task_view(str(params.get("taskId", "")).strip_edges())
	if snap.has("error"):
		# 未知/已过期的 taskId 按规范用 -32602, 不复用 Method not found。
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Failed to retrieve task: %s" % str(snap["error"]))
	return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(task_from_snapshot(snap))}


## tasks/cancel: 协作式取消。归属规则与 job_cancel 一致(别人的长任务不能被一句话掐掉), 但不要 job_token ——
## 这条由宿主的用户交互驱动, 显式带凭据的路径留在 job_cancel。
func _rpc_tasks_cancel(req_id: Variant, params: Dictionary) -> Dictionary:
	var id := str(params.get("taskId", "")).strip_edges()
	var st := JobTool.status(id)
	if st.has("error"):
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Failed to retrieve task: %s" % str(st["error"]))
	var me: String = str(server.actor({}))
	var owner := str(st.get("owner", ""))
	if JobTool.owners_differ(owner, me):
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "拒绝取消: 该任务属于 %s, 你是 %s" % [owner, me])
	JobTool.cancel(id)
	return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result({})}


## 变更流水的"目标": 取参数里第一个像路径/名字的字段, 没有就留空。
static func _change_target(arguments: Dictionary) -> String:
	for key in ["path", "node", "uri", "scene", "name", "preset", "script", "class_name"]:
		var v := str(arguments.get(key, "")).strip_edges()
		if not v.is_empty():
			return v
	return ""


func _log_tool_args(tool_name: String, arguments: Dictionary) -> void:
	if not ProjectSettings.get_setting(server.SETTING_LOG_TOOL_RESULTS, false):
		return
	var arg_log := str(arguments)
	if arg_log.length() > 300:
		arg_log = arg_log.left(300) + ("…(已截断, 共 %d 字符)" % arg_log.length())
	LogTool.log("MCP", "工具调用(%s): %s, 参数: %s" % [server._mode, tool_name, arg_log])


## 工具不在当前启用的工具集里时的提示: 说清怎么开, 而不是只说 Unknown tool。
func _toolset_hint(tool_name: String) -> String:
	var enabled: Array = _enabled_toolsets()
	if enabled.is_empty():
		return ""
	var set_name: String = _meta().toolset_of(tool_name)
	if set_name.is_empty() or enabled.has(set_name):
		return ""
	return "该工具属于未启用的工具集 '%s'; 先调 set_toolsets(toolset=\"%s\")。" % [set_name, set_name]


# ======= 编辑器忙碌闸门 =======
## 编辑器重扫资源/导入期间改场景会得到"改了但没生效"的假成功, 也可能让命令排队到超时; 故在派发**之前**拒绝并给出一条可执行的恢复路径。
func _busy_gate(tool_name: String) -> Dictionary:
	if not server.is_editor_mode() or _meta().is_read_only(tool_name):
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
	var docs: Variant = server._mod("MCPDocs")
	if docs == null:
		return []
	var res: Variant = docs.read(uri)
	if not (res is Dictionary):
		return []
	var out: Variant = (res as Dictionary).get("contents", [])
	return out if out is Array else []


## 活资源表: 每条都是"某个已有工具的一次调用"。不复制业务逻辑, 只声明 URI 形状。
const MCPPayload := preload("res://addons/DEVFramework/MCP/MCPPayload.gd")
const LIVE_RESOURCES := [
	{"prefix": "godot://project/info", "tool": "get_project_info", "arg": "", "convert": "none"},
	{"prefix": "godot://editor/activity", "tool": "get_editor_activity", "arg": "", "convert": "none"},
	{"prefix": "godot://scene/tree/", "tool": "get_scene_tree", "arg": "max_depth", "convert": "int"},
	{"prefix": "godot://node/", "tool": "get_node_info", "arg": "path", "convert": "text"},
	{"prefix": "godot://script/", "tool": "read_file", "arg": "path", "convert": "res"},
	{"prefix": "godot://session/changes/", "tool": "changes_since", "arg": "since", "convert": "int"},
	{"prefix": "godot://log/errors", "tool": "get_logs", "arg": "", "convert": "none", "extra": {"process": "editor", "kind": "error", "max": 50}},
]


func _read_live_resource(uri: String) -> String:
	# 被输出上限截断的完整内容: 直接取暂存全文, 不重跑工具。
	if uri.begins_with("godot://full/"):
		var body: String = MCPPayload.text_of(uri.substr("godot://full/".length()).uri_decode())
		if body.is_empty():
			return "该完整内容已过期或服务已重启(refresh_tools/重启编辑器都会清空暂存)。请重新调用产生它的工具; 若只是想要更短的结果, 直接用 fields/limit/max_chars 裁剪。"
		return body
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


func _rpc_prompts_get(req_id: Variant, params: Dictionary) -> Dictionary:
	var name := str(params.get("name", ""))
	var args: Variant = params.get("arguments", {})
	var got: Variant = server._mod("MCPPrompts").prompt(name, args if args is Dictionary else {})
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
			values = server._mod("MCPPrompts").complete(arg_name, value)
		"ref/resource":
			var docs: Variant = server._mod("MCPDocs")
			var uris: Array = [] if docs == null else docs.uris()
			for u in uris:
				if value.is_empty() or str(u).contains(value):
					values.append(u)
	var out := {"completion": {"values": values.slice(0, 100), "total": values.size(), "hasMore": values.size() > 100}}
	return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(out)}


func _rpc_skills_get(req_id: Variant, params: Dictionary) -> Dictionary:
	var docs: Variant = server._mod("MCPDocs")
	var entry: Variant = null if docs == null else docs.skill_entry(str(params.get("uri", "")))
	if not (entry is Dictionary) or (entry as Dictionary).is_empty():
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Unknown skill: %s" % str(params.get("uri", "")))
	return {"jsonrpc": "2.0", "id": req_id, "result": _cacheable({"skill": entry})}


