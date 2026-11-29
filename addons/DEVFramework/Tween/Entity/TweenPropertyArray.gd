@tool
class_name TweenPropertyArray extends TweenProperty

@export var final_values: Array[Variant]

@export_tool_button("Add Final Value") var add_final_value := func():
	final_values.append(node.get_indexed(property))
	notify_property_list_changed()

func _create_tweenr(tween: Tween) -> void:
	if final_values.is_empty():
		return   # 没配终值: 下面按 size() 均分时长会除零
	var subtween := create_tween()
	subtween.set_ignore_time_scale(ignore_time_scale)
	tween.tween_subtween(subtween)
	## 延迟只加一次，加在每个分段上会变成 N 倍等待
	if delay > 0.0:
		subtween.tween_interval(delay)
	var value_indexs: Array = range(0, final_values.size()) if not is_playback else range(final_values.size() - 2, -1, -1)
	var tween_duration := _get_tween_duration() / final_values.size()
	for index in value_indexs:
		_set_tweener_curve(subtween.tween_property(node, property, final_values[index], tween_duration))
	if is_playback:
		_set_tweener_curve(subtween.tween_property(node, property, from_value, tween_duration))
	_create_child_subtween(tween)

func _validate_property(p: Dictionary) -> void:
	var p_name: String = p.name
	if p_name == "final_value":
		p.usage = PROPERTY_USAGE_NO_EDITOR
