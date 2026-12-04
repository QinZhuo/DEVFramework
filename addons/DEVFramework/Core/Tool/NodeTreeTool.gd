class_name NodeTreeTool

## 通用节点树生命周期/存档编排工具:

## 未释放、在树内、父链可见。
static func is_alive(v: Variant) -> bool:
	if not is_instance_valid(v):
		return false
	if v is Node:
		var node: Node = v
		return node.is_inside_tree() and node.is_visible_in_tree()
	return true

static func call_on_children(node: Node, func_name: String):
	for child in node.get_children():
		if func_name in child:
			await child.call(func_name)

## 把 func_name 广播给 node 及其**全部子孙**(先父后子), 返回真正响应的节点数。
## 鸭子类型协议: 谁实现了这个方法谁响应, 没实现的安静跳过 ⇒ 依赖方向从"我认识你"变成"你认识我"。
## 与 call_on_children 的区别: 递归整棵子树 / 同步 / 可传参 / 有返回值。
## ⚠ 命中判定用 has_method, **引擎自带方法也会命中**(show/hide/free), 广播通用方法名等于对整棵树操作。
static func broadcast(node: Node, func_name: StringName, args: Array = []) -> int:
	if node == null:
		return 0
	var hits: int = 0
	if node.has_method(func_name):
		node.callv(func_name, args)
		hits += 1
	for child: Node in node.get_children():
		hits += broadcast(child, func_name, args)
	return hits

static func game_init(node: Node):
	await call_on_children(node, "game_init")

static func game_ready(node: Node):
	await call_on_children(node, "game_ready")

static func save_data(node: Node):
	var data = {}
	for child in node.get_children():
		if "save_data" in child:
			data[child.name] = await child.save_data()
	return data

## data 为 null 或缺少子节点 key 时传 null。
static func load_data(node: Node, data):
	if not data:
		return
	for child in node.get_children():
		if "load_data" in child and data.has(child.name):
			await child.load_data(data[child.name])
