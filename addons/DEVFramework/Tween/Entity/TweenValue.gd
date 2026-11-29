@tool
@abstract
class_name TweenValue extends TweenAnimation

@export var from_value: Variant

@export var final_value: Variant

@export_group("Timing")
## 正向时长
@export var duration: float = 0.3
## 反向时长（playback），通常比正向短
@export var playback_duration: float = 0.2
## 起播前额外等待的秒数。串行子节点里用它做"错开入场"（stagger），不必再塞 TweenInterval 节点。
@export var delay: float = 0.0

@export_group("Curve")
@export var transition_type: Tween.TransitionType = Tween.TRANS_LINEAR
@export var ease_type: Tween.EaseType = Tween.EaseType.EASE_OUT

func _get_tween_from_value() -> Variant:
	return from_value if not is_playback else final_value

func _get_tween_final_value() -> Variant:
	return final_value if not is_playback else from_value

func _get_tween_duration() -> float:
	return duration if not is_playback else playback_duration

## 曲线统一挂在这里。原来 [code]if not transition_type: return[/code] 会在 TRANS_LINEAR（= 0）时
## 连 ease 一起跳过，于是"线性 + EASE_IN_OUT"这类组合被静默忽略。
func _set_tweener_curve(tweener: Tweener) -> void:
	tweener.set_trans(transition_type)
	tweener.set_ease(ease_type)

## 子类创建 tweener 后统一过一遍：延迟 + 曲线。
func _apply_tweener(tweener: Tweener) -> Tweener:
	if delay > 0.0:
		tweener.set_delay(delay)
	_set_tweener_curve(tweener)
	return tweener

func play_from(new_from_value: Variant = null) -> Tween:
	if new_from_value != null:
		from_value = new_from_value
	reset()
	return play()

## 把值写到本节点的导出属性上再播放（TweenShake 的 intensity 即此用法）。
func play_value(value: Variant, var_name: String = "intensity") -> Tween:
	set(var_name, value)
	return play()
