class_name PoolTool

## key -> Pool
static var _pools: Dictionary = {}

static var _idle_roots: Dictionary = {}

static var _idle_root: Node

static var _monitored := false

static func ensure(key: String, factory: Callable) -> Pool:
	var pool: Pool = _pools.get(key)
	if not is_instance_valid(pool):
		pool = Pool.new()
		pool.idle_parent = _idle_parent_for(key)
		_pools[key] = pool
	elif _factory_owner(pool.factory) != _factory_owner(factory):
		# 同一 key 被两个视图场景共用: 池里已有的空闲实例属于另一个场景, 借出去就是错节点。
		LogTool.warn("对象池", "key=%s 被不同来源复用，池内实例可能与当前视图不匹配" % key)
	pool.factory = factory
	_add_monitors()
	return pool

static func find(key: String) -> Pool:
	var pool: Pool = _pools.get(key)
	return pool if is_instance_valid(pool) else null

## 池不存在返回 null, 调用方自行兜底。
static func pool_get(key: String) -> Node:
	var pool := find(key)
	return pool.pool_get() if pool else null

## 没有对应池时直接销毁。
static func pool_return(key: String, item: Node) -> void:
	if not is_instance_valid(item):
		return
	var pool := find(key)
	if pool:
		pool.pool_return(item)
		return
	if item.get_parent() != null:
		item.get_parent().remove_child(item)
	item.queue_free()

## 池与 key 保留: 场景切换 / 大世界卸载后收掉内存峰值。
static func trim() -> void:
	for pool in _pools.values():
		if is_instance_valid(pool):
			pool.clear()

static func remove(key: String) -> void:
	var pool := find(key)
	if pool:
		pool.clear()
	_pools.erase(key)

static func reset() -> void:
	clear()

## 借出的实例等它归还不受影响。
static func clear() -> void:
	for pool in _pools.values():
		if is_instance_valid(pool):
			pool.clear()
	_pools.clear()

## 空闲实例的根容器: **故意不加入场景树**。不在树上的父节点 = 换父即出树, 池成员立刻收到
## _exit_tree(归还时机), 复用入树又收到 _enter_tree/_ready。挂进树里则两者都不触发,
## 池就得自己发明一套复位协议 —— 那正是这套设计要摆脱的东西。
static func _ensure_idle_root() -> Node:
	if is_instance_valid(_idle_root):
		return _idle_root
	_idle_root = Node.new()
	_idle_root.name = "PoolIdle"
	return _idle_root

## 同名池重建时清掉上一轮残留的空闲实例。
static func _idle_parent_for(key: String) -> Node:
	var root := _ensure_idle_root()
	if root == null:
		return null
	var parent: Node = _idle_roots.get(key)
	if not is_instance_valid(parent):
		parent = Node.new()
		parent.name = key.validate_node_name()
		root.add_child(parent)
		_idle_roots[key] = parent
	for child in parent.get_children():
		parent.remove_child(child)
		child.queue_free()
	return parent

## view_scene.instantiate 的 Callable 挂在 PackedScene 上。
static func _factory_owner(factory: Callable) -> Object:
	return factory.get_object() if factory.is_valid() else null

## 池可能有上百个, 逐个加监控会刷爆 Monitors 面板, 这里只汇总。
static func _add_monitors() -> void:
	if _monitored or Engine.is_editor_hint():
		return
	_monitored = true
	Performance.add_custom_monitor("Pool/InUse", _total_in_use)
	Performance.add_custom_monitor("Pool/Idle", _total_idle)
	Performance.add_custom_monitor("Pool/Created", _total_created)
	Performance.add_custom_monitor("Pool/Reuse", _total_reused)

static func _total_in_use() -> float:
	var total := 0
	for pool in _pools.values():
		if is_instance_valid(pool):
			total += pool.in_use_count()
	return total

static func _total_idle() -> float:
	var total := 0
	for pool in _pools.values():
		if is_instance_valid(pool):
			total += pool.idle_count()
	return total

static func _total_created() -> float:
	var total := 0
	for pool in _pools.values():
		if is_instance_valid(pool):
			total += pool.created_count
	return total

static func _total_reused() -> float:
	var total := 0
	for pool in _pools.values():
		if is_instance_valid(pool):
			total += pool.reused_count
	return total
