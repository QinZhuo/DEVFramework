@abstract class_name Entity extends RefCounted


signal entity_changed()

## 懒创建: 只有用到 ecs 时才实例化。
var _ecs: ECSLink = null
var ecs: ECSLink:
	get:
		if _ecs == null:
			_ecs = ECSLink.new(self)
		return _ecs
	set(v):
		_ecs = v

func _init(init_def: Def = null):
	if init_def:
		if "def" in self:
			set("def", init_def)


## 懒创建 ECS 实体。
func add_component(comp: Script, values: Dictionary = {}) -> bool:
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

func _to_string():
	if "def" in self:
		return str(get("def"))
	return str(hash(self))

func register_to_ecs() -> bool:
	if ecs.world == null:
		push_warning("Entity(%s): 未设置 world, 无法注册到 ECS。" % to_string())
		return false
	return ecs.add_component(self)   # add_component 自动注册组件

## 组件 = 本实体脚本。
func sync_from_ecs(field: StringName, obj_prop: StringName = field) -> void:
	ecs.sync_from(field, obj_prop)

func sync_to_ecs(field: StringName, obj_prop: StringName = field) -> void:
	ecs.sync_to(field, obj_prop)

func get_desc(data):
	if "def" in self:
		return get("def").get_desc(data)
	return _to_string()
