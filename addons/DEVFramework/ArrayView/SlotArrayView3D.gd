@tool
## 槽位数组视图：**Node3D 子节点 = 槽位**（其他类型子节点忽略），`data[i]` 的视图挂在槽位 i 下。
class_name SlotArrayView3D extends Node3D

@export var view_scene: PackedScene:
	set(value):
		view_scene = value
		pool = ArrayViewTool.resolve_pool(pool_key, view_scene)
		_preview_setup()

## 留空 = 每次现场实例化。
@export var pool_key: String = "":
	set(value):
		pool_key = value
		pool = ArrayViewTool.resolve_pool(pool_key, view_scene)
## 池容量（0 = 不预热、空闲不限）：首次使用前预建这么多个空闲实例，同时作为空闲上限
@export var pool_size: int = 0

## 赋值即刷新。
var data: Array:
	set(value):
		data = value
		refresh()

## 空槽位是否连槽位本身一起隐藏（只显示有视图的槽位）
@export var auto_hide_empty: bool = false:
	set(value):
		auto_hide_empty = value
		_update_slot_visibility()

## pool_key 自动解析到这里; 也可直接注入。
var pool: Pool

## 与 data 一一对应的视图列表（框架每次刷新都会把长度对齐到槽位数；业务侧只读）
var views: Array[Node3D] = []

func _ready():
	ArrayViewTool.ensure_pool(self)
	_resize_views()
	_preview_setup()

## 槽位 = 本节点的 Node3D 子节点（按顺序）。
func _get_slots() -> Array[Node3D]:
	var slots: Array[Node3D] = []
	for child in get_children():
		if child is Node3D:
			slots.append(child)
	return slots

## ---- 公开接口(实现见 ArrayViewTool.slot_*) ----

func refresh() -> void:
	ArrayViewTool.ensure_pool(self)
	ArrayViewTool.slot_refresh(self)

## 不改 data。
func clear() -> void:
	ArrayViewTool.slot_clear(self)

## 拖拽排序 / 删项后调用; 复用已有实例, 不重建节点。
func resync_views() -> void:
	ArrayViewTool.slot_resync(self)

## 含整体重排; 越界 / 空数据位返回 null。
func refresh_at(index: int) -> Node3D:
	return ArrayViewTool.slot_refresh_at(self, index) as Node3D

func refresh_item(item) -> Node3D:
	return ArrayViewTool.refresh_item(self, item) as Node3D

## 满槽则落到最后一格。
func add_item(item) -> Node3D:
	return ArrayViewTool.slot_add_item(self, item) as Node3D

## 把 item 放到指定槽位（不读 data，用于"这一格临时改显示别的"）；越界返回 null。
func set_item(index: int, item) -> Node3D:
	return ArrayViewTool.slot_set_item(self, index, item) as Node3D

## 按容器容量裁剪数据时用它。
func get_slot_count() -> int:
	return _get_slots().size()

## 之后补洞重排。
func remove_at(index: int) -> void:
	ArrayViewTool.slot_remove_at(self, index)

## item 为 null 时不动(null 是空槽位的合法值)。
func remove_item(item) -> void:
	ArrayViewTool.remove_item(self, item)

## 越界 / 空槽返回 null。
func get_view(index: int) -> Node3D:
	return ArrayViewTool.get_view(views, index) as Node3D

## 找不到时报错并返回原点。
func get_item_position(item) -> Vector3:
	_resize_views()
	var view := get_view(ArrayViewTool.index_of_item(data, views, item))
	if view:
		return view.global_position
	printerr(self, "  无法获取位置 ", item)
	return Vector3.ZERO

## ---- 宿主钩子（ArrayViewTool.slot_* 调用）----

func _resize_views() -> void:
	ArrayViewTool.resize_views(views, _get_slots().size(), pool)

func _update_slot_visibility() -> void:
	ArrayViewTool.update_slot_visibility(_get_slots(), views, auto_hide_empty)

func _preview_setup() -> void:
	ArrayViewTool.slot_preview_setup(self)
