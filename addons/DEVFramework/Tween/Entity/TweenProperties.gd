@tool
class_name TweenProperties extends TweenAnimation

## 多轨补间：一个节点挂 N 条轨道，覆盖"同一时刻改多个属性"这种最常见的需求。
##
## 为什么要它：TweenProperty 一条只补一个属性，三个属性就得"容器 + 三个子节点"，
## 而原生 [code]create_tween()[/code] 一条链就写完 —— 项目里那 44 处原生调用大多是这个原因。
## 数据模型照搬 Godot [Animation] 的 track：一个资源描述一个通道，节点只负责编排。
##
## 子节点仍可继续嵌套（与 [TweenAnimation] 一致）；[member is_parallel] 为 false 时轨道依次串行。

## 轨道没指定 node 时用这个
@export var node: Node

@export var tracks: Array[TweenTrack] = []

func _create_tweenr(tween: Tween) -> void:
	if tracks.is_empty():
		return
	var subtween := create_tween()
	subtween.set_ignore_time_scale(ignore_time_scale)
	tween.tween_subtween(subtween)
	subtween.set_parallel(is_parallel)
	var order: Array = range(tracks.size()) if not _backwards else range(tracks.size() - 1, -1, -1)
	for index in order:
		var track: TweenTrack = tracks[index]
		if track == null:
			continue
		var target: Node = track.resolve_node(self, node)
		if target == null or track.property.is_empty():
			continue
		var to_value: Variant = track.final_value if not _backwards else track.from_value
		var track_duration: float = track.playback_duration if _backwards else track.duration
		var tweener := subtween.tween_property(target, track.property, to_value, track_duration)
		tweener.set_trans(track.transition_type)
		tweener.set_ease(track.ease_type)
		if track.delay > 0.0:
			tweener.set_delay(track.delay)
	_create_child_subtween(tween)

func _reset_values() -> void:
	_write_tracks(false)
	super._reset_values()

func _rewind_value() -> void:
	_write_tracks(true)

## 把每条轨道写回 from_value。[param skip_visible] 与 [method TweenProperty._skip_rewind] 同规则。
func _write_tracks(skip_visible: bool) -> void:
	for track in tracks:
		if track == null:
			continue
		var target: Node = track.resolve_node(self, node)
		if target == null or track.property.is_empty():
			continue
		if skip_visible and (track.property == "visible" or track.property == ":visible"):
			continue
		target.set_indexed(track.property, track.from_value)
