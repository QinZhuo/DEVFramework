@tool
class_name TweenCallback extends TweenAnimation

signal tween_callback

## 触发前额外等待的秒数（等同于 CallbackTweener.set_delay）
@export var delay: float = 0.0

func _create_tweenr(root_tween: Tween) -> void:
	var tweener := root_tween.tween_callback(tween_callback.emit)
	if delay > 0.0:
		tweener.set_delay(delay)
	super._create_tweenr(root_tween)
