class_name PointerTool

## 指针状态登记: 可点的 3D 物体在鼠标进入/离开时登记自己。

static var over: Node3D = null

## 拖拽期间抑制其它视图的悬停。
static var dragging: Node3D = null

## 离开树时兜底注销(回收的视图不残留登记)。
static func bind(area: Area3D, on_enter: Callable, on_exit: Callable) -> void:
	if area.mouse_entered.is_connected(on_enter):
		return
	area.mouse_entered.connect(on_enter)
	area.mouse_exited.connect(on_exit)
	area.tree_exiting.connect(func() -> void: PointerTool.exit(area))

static func enter(node: Node3D) -> void:
	over = node

static func exit(node: Node3D) -> void:
	if over == node:
		over = null

## 含对象已释放/已隐藏的陈旧登记。
static func is_blank() -> bool:
	return not NodeTreeTool.is_alive(over)

static func begin_drag(node: Node3D) -> void:
	dragging = node

static func end_drag() -> void:
	dragging = null

## 切场景: 避免持有已释放节点。
static func reset() -> void:
	over = null
	dragging = null

## 陈旧登记顺手清掉, 避免被回收的视图锁死全部悬停。
static func is_dragging() -> bool:
	if not is_instance_valid(dragging):
		dragging = null
		return false
	return true
