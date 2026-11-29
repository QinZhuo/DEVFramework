class_name NodeTreeTool

## 通用节点树生命周期/存档编排工具(原 ActorTool, 更名以反映通用定位):

## 节点是否仍可用于展示/交互：未释放、在树内、父链可见。
static func is_alive(v: Variant) -> bool:
	if not is_instance_valid(v):
		return false
	if v is Node:
		var node: Node = v
		return node.is_inside_tree() and node.is_visible_in_tree()
	return true

## 遍历指定节点的子节点，在所有子节点上调用同名函数
static func call_on_children(node: Node, func_name: String):
	for child in node.get_children():
		if func_name in child:
			await child.call(func_name)

## 把 [param func_name] 广播给 [param node] 及其**全部子孙**（先父后子），返回真正响应的节点数。
##
## 与 [method call_on_children] 的区别：① 递归整棵子树，不是只一层；② 同步、可传参、有返回值。
##
## 这是鸭子类型的广播协议：不要求共同基类，谁实现了这个方法谁就响应，没实现的节点安静跳过。
## 因此调用方不必知道树里有哪些类型，被通知的一方也不必被调用方认识 ——
## 用它取代「get_node 拿到具体类型再逐个调」，依赖方向就从"我认识你"变成"你认识我"。
##
## 典型用法：给整棵子树发一次自定义事件（[code]broadcast(root, &"refresh_tint")[/code]）。
## 对象池**不再**走广播：池靠出树 / 入树触发 _exit_tree / _ready（见 [method Pool._push_idle]），
## 那才是引擎原生的生命周期，不需要鸭子协议。
##
## 注意：命中判定用 [method Object.has_method]，**引擎自带方法也会命中**
## （如 [code]show[/code] / [code]hide[/code] / [code]free[/code]），广播通用方法名等于对整棵树操作，慎用。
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

## 只调用一次的初始化
static func game_init(node: Node):
	await call_on_children(node, "game_init")

## 游戏初始化，读档时也会调用
static func game_ready(node: Node):
	await call_on_children(node, "game_ready")

## 遍历子节点调用 save_data，返回收集的数据字典
static func save_data(node: Node):
	var data = {}
	for child in node.get_children():
		if "save_data" in child:
			data[child.name] = await child.save_data()
	return data

## 遍历子节点调用 load_data，data 为 null 或缺少子节点 key 时传 null
static func load_data(node: Node, data):
	if not data:
		return
	for child in node.get_children():
		if "load_data" in child and data.has(child.name):
			await child.load_data(data[child.name])
