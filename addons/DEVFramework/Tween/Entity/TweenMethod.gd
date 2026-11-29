@tool
class_name TweenMethod extends TweenValue

signal tween_method(value)

func _create_tweenr(tween: Tween) -> void:
	_apply_tweener(tween.tween_method(tween_method.emit, _get_tween_from_value(), _get_tween_final_value(), _get_tween_duration()))
	super._create_tweenr(tween)

func _reset_values() -> void:
	tween_method.emit(from_value)
	super._reset_values()

