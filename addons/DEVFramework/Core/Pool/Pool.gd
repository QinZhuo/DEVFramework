## 通用节点池: 只负责实例复用, 怎么造由 factory 决定。
## 复用语义 = **重新出生**: 归还时换到树外的空闲容器并 request_ready, 下次 add_child 入树时引擎重走
## _enter_tree/_ready ⇒ "复用"与"新建"共用同一条初始化路径(视图的出生代码就是复位代码)。
class_name Pool extends RefCounted

## 返回 null 视为无法创建(pool_get 返回 null)。
var factory: Callable

var idle_parent: Node

## 0 = 不限。
var max_idle: int = 0

## 池空导致的现场创建数(没命中复用)。
var created_count: int = 0

## 命中复用的借出次数(池化省下的 instantiate 次数)。
var reused_count: int = 0

var _idle: Array[Node] = []
## 借出中的实例 id → weakref(唯一记录"借出未还"的地方)。
var _in_use: Dictionary = {}

## 摊还清理: 每借出/归还这么多次顺手剪一遍失效条目。
const PRUNE_EVERY := 64
var _since_prune: int = 0

## 池空则调 factory 新建。
func pool_get() -> Node:
	_maybe_prune()
	var item := _pop_idle()
	if item != null:
		reused_count += 1
	elif factory.is_valid():
		item = factory.call()
		if item == null:
			return null
		created_count += 1
	else:
		return null
	_in_use[item.get_instance_id()] = weakref(item)
	_set_visible(item, true)
	# 这里**不**做复位: 入树时引擎会重跑 _enter_tree/_ready, 视图的出生代码会把状态摆正;
	# 池插手复位就必然要猜"干净态是什么"。
	return item

func pool_return(item: Node) -> void:
	if not is_instance_valid(item):
		return
	if not _in_use.erase(item.get_instance_id()):
		return
	_maybe_prune()
	if max_idle > 0 and _idle.size() >= max_idle:
		_discard(item)
		return
	_push_idle(item)

## 把创建成本从运行期挪到加载期。
func prewarm(count: int) -> void:
	if not factory.is_valid():
		return
	for i in count:
		if max_idle > 0 and _idle.size() >= max_idle:
			return
		var item = factory.call()
		if item == null:
			return
		created_count += 1
		_push_idle(item)

func in_use_count() -> int:
	return _in_use.size()

func idle_count() -> int:
	return _idle.size()

## 借出的不归池管, 等它归还。
func clear() -> void:
	for item in _idle:
		if is_instance_valid(item):
			item.free()
	_idle.clear()

## 场景卸载 / 外部 queue_free 都不会走 pool_return, 只能这样清。
func _prune() -> void:
	for id in _in_use.keys():
		if (_in_use[id] as WeakRef).get_ref() == null:
			_in_use.erase(id)

func _maybe_prune() -> void:
	_since_prune += 1
	if _since_prune >= PRUNE_EVERY:
		_since_prune = 0
		_prune()

func _pop_idle() -> Node:
	while not _idle.is_empty():
		# 必须用**无类型**变量接住: 空闲队列里可能残留已释放的节点。
		var raw: Variant = _idle.pop_back()
		if not is_instance_valid(raw):
			continue
		var item := raw as Node
		if item == null:
			continue
		_reparent(item, null)
		return item
	return null

func _push_idle(item: Node) -> void:
	# 归还 = 让它**离开场景树**(空闲容器不在树上, 换父即出树): _exit_tree 是引擎原生的收尾时机
	# (停粒子/断信号/清轨迹), 不需要自定义协议; 再 request_ready 让下次入树重跑 _ready。
	# 顺序: 先出树(_exit_tree 里要读全局变换), 再 request_ready, 最后隐藏。
	_reparent(item, idle_parent)
	item.request_ready()
	_set_visible(item, false)
	_idle.append(item)

## visible 也要落回去, 否则下次复用会带着上一轮的 visible=false 出现(_ready 可再覆盖)。
func _set_visible(item: Node, visible: bool) -> void:
	if item is Node3D:
		(item as Node3D).visible = visible
	elif item is CanvasItem:
		(item as CanvasItem).visible = visible

func _reparent(item: Node, parent: Node) -> void:
	if item.get_parent() == parent:
		return
	if item.get_parent() != null:
		item.get_parent().remove_child(item)
	if parent != null:
		parent.add_child(item)

## queue_free 是延迟的: 带父节点会多在槽位里留一帧, 先摘再放。
func _discard(item: Node) -> void:
	_reparent(item, null)
	item.queue_free()
