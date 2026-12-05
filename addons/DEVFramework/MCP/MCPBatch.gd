@tool
extends RefCounted

## ======= 批处理域: 一段脚本做完多步(读+改+验) =======
## run_batch 把"查 N 次 + 改 M 处 + 校验"压成一次调用, 中间结果留在进程里不进上下文 —— 这是 code-mode 的服务端形态: 保留扁平工具表, 但链式任务走一段脚本(链式与中间结果才是 token 大头)。
const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")
const MCPToolMeta := preload("res://addons/DEVFramework/MCP/MCPToolMeta.gd")
const VariantTool := preload("res://addons/DEVFramework/Core/Tool/VariantTool.gd")

const MAX_CALLS := 200

static var _root_provider: Callable = Callable()
static var _tool_caller: Callable = Callable()

static func bind(root_provider: Callable, tool_caller: Callable = Callable()) -> void:
	_root_provider = root_provider
	_tool_caller = tool_caller


static func tools() -> Array:
	return [
		{
			"name": "run_batch",
			"desc": "一段 GDScript 做完多步(读+改+验), 只回 return 的值。api: tool(名,参数)/find/props/add/set_props/remove_node/connect_node/node; 只读工具用 api.tool, 异步的要写 await(如 await api.tool(\"get_logs\", {}) )。",
			"schema": {"type": "object", "properties": {
				"code": {"type": "string", "description": "方法体 GDScript。用 return 交回结果, 例: var p = api.add(\"Node3D\", \"Enemy\", \"\", {}) 然后 return p"},
				"dry_run": {"type": "boolean", "description": "true=只把将执行的操作记进 log, 不真正改场景。"},
				"verify": {"type": "boolean", "description": "默认 true: 执行完做结构自检(重名兄弟/游离节点), 结果带 verified 字段, 省掉改完再查一次的往返。"},
			}, "required": ["code"]},
			"handler": _handle_run_batch,
		},
	]


static func _handle_run_batch(args: Dictionary) -> Dictionary:
	if not _root_provider.is_valid():
		return MCPResult.err_internal("批处理域未绑定宿主", "调用 refresh_tools 重建注册表")
	var root: Variant = _root_provider.call()
	if root == null:
		return MCPResult.err_validation("当前没有打开的编辑场景", "先 open_scene")
	var code := str(args.get("code", ""))
	if code.strip_edges().is_empty():
		return MCPResult.err_validation("code 为空", "传一段方法体 GDScript")
	var dry := bool(args.get("dry_run", false))
	var api := BatchApi.new(root, dry, _tool_caller)
	var src := "extends RefCounted\n\nfunc run(api, root, args):\n\tvar out = null\n"
	for line in code.split("\n"):
		src += "\t" + line + "\n"
	src += "\treturn out\n"
	var gd := GDScript.new()
	gd.source_code = src
	if gd.reload() != OK:
		return MCPResult.err_validation("code 编译失败(语法错误)", "检查括号/缩进/字符串; 本段会被包进 func run(api, root, args)")
	var inst: Variant = gd.new()
	if inst == null:
		return MCPResult.err_internal("code 无法实例化", "改用 eval_code")
	var out: Variant = await _run_script(inst, api, root, args)
	var payload := {
		"dry_run": dry,
		"applied": api.log.size(),
		"log": api.log,
		"result": _plain(out),
	}
	if api.calls > 0:
		payload["tool_calls"] = api.calls
	if not dry and VariantTool.get_bool(args, "verify", true):
		var touched: Array = []
		for item in api.log:
			var p := str((item as Dictionary).get("path", ""))
			if not p.is_empty():
				touched.append(p)
		payload["verified"] = verify_scene(root, touched)
	return MCPResult.ok_json(payload)


## 跑用户脚本。脚本里 await 过东西时 run() 是协程, 而"调异步函数却没 await"会被引擎判成运行期错误并丢掉返回值 ——
## 故统一放进 await_with_timeout 里驱动: 同步脚本立即返回, 异步脚本等待到上限为止。
## 上限必须远小于客户端 30s 窗口, 否则连"还在跑"都交不出去。
const BATCH_AWAIT_TIMEOUT_MS := 20000


static func _run_script(inst: Variant, api: Variant, root: Node, args: Dictionary) -> Variant:
	var box := {"done": false, "value": null}
	await AsyncTool.await_with_timeout(func() -> void:
		box["value"] = await inst.run(api, root, args)
		box["done"] = true, BATCH_AWAIT_TIMEOUT_MS, "run_batch")
	if bool(box["done"]):
		return box["value"]
	return {"error": "批处理超过 %d 秒仍在执行, 已放弃等待; 收敛查询范围或拆成多次调用" % (BATCH_AWAIT_TIMEOUT_MS / 1000)}


## 场景结构自检: 只报能确定的破损(重名兄弟 / 游离节点), 不假装验证了"能跑"。
## 只查**本次碰过的节点**: 场景里原有的问题不归这次改动负责, 否则模型会去追旧债。
static func verify_scene(root: Node, touched: Array = []) -> Dictionary:
	var issues: Array = []
	var parents := {}
	var nodes: Array = []
	for raw in touched:
		var n: Node = root.get_node_or_null(str(raw))
		if n == null:
			continue
		nodes.append(n)
		if n.get_parent() != null:
			parents[n.get_parent()] = true
	for parent in parents.keys():
		var seen := {}
		for c in (parent as Node).get_children():
			var cn := str(c.name)
			if seen.has(cn):
				issues.append("重名兄弟: %s/%s" % [str(root.get_path_to(parent as Node)), cn])
			seen[cn] = true
	for n in nodes:
		if n != root and (n as Node).owner == null and (n as Node).is_inside_tree():
			issues.append("游离节点(owner 为空, 不会被保存): %s" % str(root.get_path_to(n as Node)))
	return {"ok": issues.is_empty(), "issues": issues.slice(0, 10), "issue_count": issues.size(), "checked": nodes.size()}


## 交给模型操作的场景 API: 方法式调用(api.add(...)), 每次操作记一行 log。
class BatchApi extends RefCounted:
	var root: Node
	var dry_run: bool
	var log: Array = []
	var calls := 0
	var _caller: Callable

	func _init(r: Node, dry: bool, caller: Callable = Callable()) -> void:
		root = r
		dry_run = dry
		_caller = caller

	## 在脚本内调一个工具(只读), 拿回它的 structuredContent —— 用来"先查后改", 省掉一次往返。
	## 异步工具(get_logs/job_wait/run_tests 等)必须写成 `await api.tool(...)`, 否则拿到的是协程句柄。
	## 只读白名单限制: 写操作请用本 API 的 add/set_props/... 以便记录 log 与撤销。
	func tool(tool_name: String, args: Dictionary = {}) -> Variant:
		if not MCPToolMeta.is_read_only(tool_name):
			return {"error": "%s 不是只读工具; 写操作用 add/set_props/remove_node/connect_node" % tool_name}
		if not _caller.is_valid():
			return {"error": "宿主未绑定工具调用器"}
		calls += 1
		if calls > MAX_CALLS:
			return {"error": "api.tool 超过 %d 次上限, 收敛查询范围" % MAX_CALLS}
		var res: Variant = _caller.call(tool_name, args)
		# 调用器本身是协程(handler 里有 await) ⇒ 等它出结果, 让"跑测试→读日志"能在一次调用里完成。
		if AsyncTool.is_coroutine(res):
			res = await res
		if not (res is Dictionary) or (res as Dictionary).is_empty():
			return {"error": "%s 无返回(工具需要游戏进程或已超时)" % tool_name}
		var sc: Variant = res.get("structuredContent", null)
		if sc is Dictionary:
			return sc
		if bool(res.get("is_error", false)):
			return {"error": str(res.get("text", ""))}
		return str(res.get("text", ""))

	func find(type: String) -> Array:
		var out: Array = []
		var stack: Array = [root]
		while not stack.is_empty() and out.size() < 50:
			var n: Node = stack.pop_back()
			if n.is_class(type):
				out.append(str(root.get_path_to(n)))
			for c in n.get_children():
				stack.append(c)
		return out

	func path_of(path: String) -> String:
		var n: Node = node(path)
		return "" if n == null else str(root.get_path_to(n))

	func props(path: String) -> Variant:
		var n: Node = node(path)
		if n == null:
			return {}
		var out := {"path": str(root.get_path_to(n)), "type": n.get_class(), "children": n.get_child_count()}
		for key in ["name", "position", "rotation", "scale", "visible", "modulate", "text", "size"]:
			for p in n.get_property_list():
				if str(p.get("name", "")) == key:
					out[key] = _plain_val(n.get(key))
					break
		return out

	func add(type: String, name: String, parent: String, properties: Dictionary) -> Variant:
		if not ClassDB.class_exists(type) or not ClassDB.can_instantiate(type):
			return "无法实例化类型: %s" % type
		var parent_problem := _path_problem(parent)
		if not parent_problem.is_empty():
			return parent_problem
		var n: Node = ClassDB.instantiate(type)
		if n == null:
			return "实例化失败: %s" % type
		if not name.is_empty():
			n.name = name
		var nm := str(n.name)
		var parent_node: Node = root if parent.is_empty() else node(parent)
		if parent_node == null:
			n.free()
			return "父节点不存在: %s" % parent
		if dry_run:
			n.free()
			# 预演也要交代落点: 调用方与 verify 都靠 log 里的 path 认节点。
			log.append({"op": "add", "type": type, "name": nm, "parent": parent,
				"path": (parent + "/" + nm) if not parent.is_empty() else nm, "planned": true})
			return ""
		parent_node.add_child(n)
		n.owner = root
		var path := str(root.get_path_to(n))
		log.append({"op": "add", "type": type, "name": nm, "parent": parent, "path": path})
		if not properties.is_empty():
			set_props(path, properties)
		return path

	## 先校验再记 log: log 是"已应用"的凭据(applied 与 verify 都读它), 记在失败的操作前面会把失败算成成功。
	func set_props(path: String, properties: Dictionary) -> Variant:
		var problem := _path_problem(path)
		if not problem.is_empty():
			return problem
		var n: Node = node(path)
		if n == null:
			return "节点不存在: %s" % path
		log.append({"op": "set", "path": str(root.get_path_to(n)), "keys": properties.keys()})
		if dry_run:
			return path
		for k in properties.keys():
			n.set(str(k), properties[k])
		return path

	func remove_node(path: String) -> Variant:
		var problem := _path_problem(path)
		if not problem.is_empty():
			return problem
		var n: Node = node(path)
		if n == null:
			return "节点不存在: %s" % path
		if n == root:
			return "不能删除编辑场景根节点"
		log.append({"op": "remove", "path": str(root.get_path_to(n))})
		if dry_run:
			return path
		n.get_parent().remove_child(n)
		n.queue_free()
		return path

	func connect_node(from: String, signal_name: String, to: String, method: String) -> Variant:
		for p in [from, to]:
			var problem := _path_problem(str(p))
			if not problem.is_empty():
				return problem
		var a: Node = node(from)
		var b: Node = node(to)
		if a == null or b == null:
			return "节点不存在: %s / %s" % [from, to]
		log.append({"op": "connect", "from": str(root.get_path_to(a)), "signal": signal_name,
			"to": str(root.get_path_to(b)), "method": method})
		if dry_run:
			return true
		var cb := Callable(b, method)
		if a.is_connected(signal_name, cb):
			return true
		return a.connect(signal_name, cb)

	## 相对编辑场景根解析; 也接受 "Root/Child" 这种带根名的写法。
	## 边界与场景域同一条规则, 但刻意各写一份: MCPArgs 被各域 const preload 绑着, 不随 refresh 换代,
	## 往那里加新函数会让"新域 + 旧叶子"的进程在调用时直接抛错。
	static func _path_problem(p: String) -> String:
		for seg in p.replace("\\", "/").split("/", false):
			if str(seg) == "..":
				return "节点路径不能含 '..': %s(它会走出当前编辑场景, 打到编辑器自己的节点上)" % p
		return ""

	func node(path: String) -> Node:
		var p := path.strip_edges()
		if p.is_empty() or p == ".":
			return root
		if not _path_problem(p).is_empty():
			return null
		if p.begins_with(str(root.name)):
			p = p.substr(str(root.name).length()).lstrip("/")
		return root.get_node_or_null(p)

	func _plain_val(v: Variant) -> Variant:
		match typeof(v):
			TYPE_NIL, TYPE_BOOL, TYPE_INT, TYPE_FLOAT, TYPE_STRING:
				return v
			_:
				return str(v)


## 交回给模型的值必须 JSON 安全: Object/资源一律转字符串, 否则整个结果序列化失败。
static func _plain(v: Variant) -> Variant:
	match typeof(v):
		TYPE_NIL, TYPE_BOOL, TYPE_INT, TYPE_FLOAT, TYPE_STRING:
			return v
		TYPE_ARRAY:
			var out: Array = []
			for item in v:
				out.append(_plain(item))
			return out
		TYPE_DICTIONARY:
			var d: Dictionary = {}
			for k in (v as Dictionary).keys():
				d[str(k)] = _plain((v as Dictionary)[k])
			return d
		_:
			# 忘了 await 的异步调用: 明说, 不要把它 stringify 成一行没有意义的对象地址。
			if AsyncTool.is_coroutine(v):
				return "[协程未 await] 该调用是异步的, 写法应为 await api.tool(...)"
			return str(v)
