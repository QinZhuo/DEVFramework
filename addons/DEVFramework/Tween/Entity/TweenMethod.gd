@tool
class_name TweenMethod extends TweenValue

signal tween_method(value)

func _create_tweenr(tween: Tween):
	_set_tweener_curve(tween.tween_method(tween_method.emit, _get_tween_from_value(), _get_tween_final_value(), _get_tween_duration()))
	super._create_tweenr(tween)

func reset():
	tween_method.emit(from_value)
	super.reset()

## 方法类补间没有可写的属性：发一次 from_value，让订阅方自己回位
func _rewind_value() -> void:
	tween_method.emit(from_value)
