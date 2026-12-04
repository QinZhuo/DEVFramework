## 泛型数组视图（**流式布局**）：`data` 的每一项实例化一个 `view_scene`，
@tool
class_name ArrayView extends FlowContainer

signal view_finished

@export var view_scene: PackedScene:
	set(value):
		view_scene = value
		pool = ArrayViewTool.resolve_pool(pool_key, view_scene)
		_preview()
## 对象池 key（留空 = 每次现场实例化）
@export var pool_key: String = "":
	set(value):
		pool_key = value
		pool = ArrayViewTool.resolve_pool(pool_key, view_scene)
## 0 = 不预热、空闲不限: 首次使用前预建这么多个空闲实例, 同时作为空闲上限。
@export var pool_size: int = 0
## 每帧生成数量，0 表示全部立即生成（默认）。
@export var items_per_frame: int = 0
@export var preview_count: int = 3:
	set(value):
		preview_count = value
		_preview()

var data: Array:
	set(value):
		data = value
		refresh()

var views: Array[Node] = []

## pool_key 自动解析到这里; 也可直接注入。
var pool: Pool

## 当前生成批次；refresh / clear 都会 +1，用来作废进行中的分帧生成
var _generation_id := 0
## 已完成生成到的批次（== _generation_id 表示"没有待生成的内容"）
var _finished_generation := 0

func refresh() -> void:
	_generation_id += 1
	ArrayViewTool.ensure_pool(self)
	_clear_children()
	if not data or data.is_empty():
		_mark_finished()
		return
	if items_per_frame > 0:
		_generate_in_frames()
	else:
		for i in data.size():
			_insert_view(i, data[i])
		queue_sort()
		_mark_finished()

## 已建完 / data 为空 / 从未刷新过时立即返回。
func wait_finished() -> void:
	while _finished_generation != _generation_id:
		await view_finished

func _generate_in_frames() -> void:
	var gen := _generation_id
	await AsyncTool.call_in_frames(data, items_per_frame, add_item, func(): return _generation_id != gen)
	if _generation_id == gen:
		queue_sort()
		_mark_finished()

func _mark_finished() -> void:
	_finished_generation = _generation_id
	view_finished.emit()

## 清除所有子节点（并作废进行中的分帧生成）
func clear() -> void:
	_generation_id += 1
	_clear_children()
	_mark_finished()

func _clear_children() -> void:
	for view in get_children():
		ArrayViewTool.free_view(view, pool)
	views.clear()

func _insert_view(index: int, item) -> Node:
	if index < 0:
		return null
	while views.size() <= index:
		views.append(null)
	var view := ArrayViewTool.create_view(view_scene, pool, item, index)
	if not view:
		return null
	add_child(view)
	if view.get_index() != index:
		move_child(view, index)
	views[index] = view
	return view

func add_item(item) -> Node:
	return _insert_view(views.size(), item)

## ---- 索引接口（主实现）----

## 越界 / 空位返回 null。
func get_view(index: int) -> Node:
	return ArrayViewTool.get_view(views, index)

## 没有就补建, 并摆到它该在的位置。
func refresh_at(index: int) -> Node:
	var item = data[index] if (data and index < data.size()) else null
	if item == null:
		return null
	var view := get_view(index)
	if view == null:
		return _insert_view(index, item)
	ArrayViewTool.rebind(view, item, index)
	return view

## 不改 data。
func remove_at(index: int) -> void:
	ArrayViewTool.free_at(views, index, pool)

## ---- 数据项接口（便利重载：① ② ③ 骨架统一在 ArrayViewTool.refresh_item）----

func refresh_item(item) -> Node:
	return ArrayViewTool.refresh_item(self, item)

func remove_item(item) -> void:
	ArrayViewTool.remove_item(self, item)

func find_item_view(item) -> Node:
	return get_view(ArrayViewTool.index_of_view(views, item))

## 编辑器预览: 铺 preview_count 个空视图(owner 为空 ⇒ 不会存进场景)。
func _preview() -> void:
	if not Engine.is_editor_hint():
		return
	clear()
	if view_scene == null:
		return
	for i in preview_count:
		add_child(view_scene.instantiate())
