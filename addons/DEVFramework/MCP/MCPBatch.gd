@tool
extends RefCounted

## ======= 批处理域: 一段脚本做完多步编辑 =======
## run_batch 把"建 N 个节点 + 设 M 个属性 + 连信号"压成一次调用, 中间结果留在进程里不进上下文。
const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")

static var _root_provider: Callable = Callable()

static func bind(root_provider: Callable) -> void:
	_root_provider = root_provider


static func tools() -> Array:
	return [
		{
			"name": "run_batch",
			"desc": "执行一段 GDScript 完成多步场景编辑, 只回摘要与最后表达式的值。可用 api / root / args; dry_run=true 只记录不改场景。api: find/add/set_props/props/remove_node/connect_node/path_of。",
			"schema": {"type": "object", "properties": {
				"code": {"type": "string", "description": "方法体 GDScript(缩进自动处理)。用 return 交回结果; 例: var p = api.add(\"Node3D\", \"Enemy\", \"\", {}) 然后 return p。"},
				"dry_run": {"type": "boolean", "description": "true=只把将执行的操作记进 log, 不真正改场景。"},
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
	var api := BatchApi.new(root, dry)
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
	var out: Variant = inst.run(api, root, args)
	return MCPResult.ok_json({
		"dry_run": dry,
		"applied": api.log.size(),
		"log": api.log,
		"result": _plain(out),
	})


## 交给模型操作的场景 API: 方法式调用(api.add(...)), 每次操作记一行 log。
class BatchApi extends RefCounted:
	var root: Node
	var dry_run: bool
	var log: Array = []

	func _init(r: Node, dry: bool) -> void:
		root = r
		dry_run = dry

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
		var n: Node = ClassDB.instantiate(type)
		if n == null:
			return "实例化失败: %s" % type
		if not name.is_empty():
			n.name = name
		var parent_node: Node = root if parent.is_empty() else node(parent)
		if parent_node == null:
			return "父节点不存在: %s" % parent
		log.append({"op": "add", "type": type, "name": str(n.name), "parent": parent})
		if dry_run:
			n.free()
			return ""
		parent_node.add_child(n)
		n.owner = root
		var path := str(root.get_path_to(n))
		if not properties.is_empty():
			set_props(path, properties)
		return path

	func set_props(path: String, properties: Dictionary) -> Variant:
		log.append({"op": "set", "path": path, "keys": properties.keys()})
		if dry_run:
			return path
		var n: Node = node(path)
		if n == null:
			return "节点不存在: %s" % path
		for k in properties.keys():
			n.set(str(k), properties[k])
		return path

	func remove_node(path: String) -> Variant:
		log.append({"op": "remove", "path": path})
		if dry_run:
			return path
		var n: Node = node(path)
		if n == null:
			return "节点不存在: %s" % path
		if n == root:
			return "不能删除编辑场景根节点"
		n.get_parent().remove_child(n)
		n.queue_free()
		return path

	func connect_node(from: String, signal_name: String, to: String, method: String) -> Variant:
		log.append({"op": "connect", "from": from, "signal": signal_name, "to": to, "method": method})
		if dry_run:
			return true
		var a: Node = node(from)
		var b: Node = node(to)
		if a == null or b == null:
			return "节点不存在: %s / %s" % [from, to]
		var cb := Callable(b, method)
		if a.is_connected(signal_name, cb):
			return true
		return a.connect(signal_name, cb)

	## 相对编辑场景根解析; 也接受 "Root/Child" 这种带根名的写法。
	func node(path: String) -> Node:
		var p := path.strip_edges()
		if p.is_empty() or p == ".":
			return root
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
			return str(v)
