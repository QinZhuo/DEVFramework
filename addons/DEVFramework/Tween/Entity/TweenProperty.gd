@tool
class_name TweenProperty extends TweenValue

@export var node: Node:
	get():
		if not node:
			var parent := get_parent()
			while parent is TweenAnimation:
				parent = parent.get_parent()
			node = parent
		return node

@export var property: String = "scale"

@export_tool_button("Select Property") var select_property := func():
	if Engine.is_editor_hint():
		popup_property_selector.node = node
		popup_property_selector.callback = func(property_path):
			if property_path:
				property = property_path
				final_value = node.get_indexed(property)
				from_value = node.get_indexed(property)
				notify_property_list_changed()
		popup_property_selector.run()

func _create_tweenr(tween: Tween) -> void:
	_apply_tweener(tween.tween_property(node, property, _get_tween_final_value(), _get_tween_duration()))
	super._create_tweenr(tween)

func _reset_values() -> void:
	if node != null:
		node.set_indexed(property, from_value)
	super._reset_values()

## 可见性不归位：显隐是「谁用谁负责」的语义，由使用者（TweenView.tween_visible、
## 数组视图的槽位显隐、各视图 data setter）显式驱动，补间只是它的表现手段。
## 池已经把根节点藏好，子节点的 visible 不影响渲染；若照着 from_value 写回，
## 反而会把「本该常驻可见」的子视图一起藏掉（如卡面概率、数字徽标、符号格）。
func _skip_rewind() -> bool:
	var name := String(property)
	return name == "visible" or name == ":visible"

func _rewind_value() -> void:
	if node != null:
		node.set_indexed(property, from_value)
