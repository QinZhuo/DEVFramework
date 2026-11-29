@tool
class_name TweenTrack extends Resource

## 多轨补间里的一条轨道：对一个节点的某个属性做 from → final。
##
## 与 [TweenProperty] 的区别是它是**纯数据**（Resource），可以数组化放进 [TweenProperties]，
## 于是"一条链改多个属性"不必再堆节点 —— 对应原生 [code]create_tween().tween_property(...)[/code] 的链式写法。
##
## 注意：Resource 不能导出 Node 引用（引擎限制），所以目标用 NodePath 表示，
## 在播放时相对 [TweenProperties] 解析。留空则用 [member TweenProperties.node]。

## 目标节点路径（相对 TweenProperties 节点）；留空用 [member TweenProperties.node]
@export var target_path: NodePath

## 属性路径，支持 [method Node.set_indexed] 的写法（如 [code]modulate:a[/code]、[code]position:y[/code]）
@export var property: String = "scale"

@export var from_value: Variant
@export var final_value: Variant

@export_group("Timing")
@export var duration: float = 0.3
@export var playback_duration: float = 0.2
## 本轨道的延迟（秒），错开入场用
@export var delay: float = 0.0

@export_group("Curve")
@export var transition_type: Tween.TransitionType = Tween.TRANS_LINEAR
@export var ease_type: Tween.EaseType = Tween.EaseType.EASE_OUT

## 解析本轨道的目标节点：[param owner] 是 TweenProperties 节点，[param fallback] 是它自己的 node。
func resolve_node(owner: Node, fallback: Node) -> Node:
	if target_path.is_empty():
		return fallback
	if owner == null:
		return null
	return owner.get_node_or_null(target_path)
