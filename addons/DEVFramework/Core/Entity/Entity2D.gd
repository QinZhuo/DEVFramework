class_name Entity2D extends Node2D


## 懒创建: 只有用到 ecs 时才实例化。
var _ecs: ECSLink = null
var ecs: ECSLink:
	get:
		if _ecs == null:
			_ecs = ECSLink.new(self)
		return _ecs
	set(v):
		_ecs = v

var ecs_world: ECSWorld:
	get:
		return ecs.world
	set(v):
		ecs.world = v

var entity_id: int:
	get:
		return ecs.entity_id
	set(v):
		ecs.entity_id = v

func _exit_tree() -> void:
	ecs.destroy()

## 节点入树后路径才有效。
func _ready() -> void:
	if _ecs != null:
		_ecs.refresh_node_link()


func add_component(comp, values: Dictionary = {}) -> bool:
	return ecs.add_component(comp, values)

func has_component(comp) -> bool:
	return ecs.has_component(comp)

func get_field(comp, field: StringName):
	return ecs.get_field(comp, field)

func set_field(comp, field: StringName, value) -> void:
	ecs.set_field(comp, field, value)

func is_bound() -> bool:
	return ecs.is_bound()

func destroy() -> void:
	ecs.destroy()


## 自动注册组件 + 附加 + 写入 @export 初值。
func register_to_ecs() -> bool:
	if ecs.world == null:
		push_warning("Entity2D(%s): 未设置 ecs_world, 无法注册到 ECS。" % name)
		return false
	return ecs.add_component(self)

## 组件 = 本节点脚本。
func sync_from_ecs(field: StringName, node_prop: StringName = field) -> void:
	ecs.sync_from(field, node_prop)

func sync_to_ecs(field: StringName, node_prop: StringName = field) -> void:
	ecs.sync_to(field, node_prop)
