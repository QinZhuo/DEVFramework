@tool
@icon("res://addons/DEVFramework/Tween/icon.png")
class_name TweenAnimation extends Node

@export_tool_button("Play") var play_button := play

@export_tool_button("Playback") var play_back_button := playback

@export_group("Child Tween")
@export var is_parallel: bool

var cur_tween: Tween
var is_playback: bool

func _process(delta):
	if Engine.is_editor_hint():
		if cur_tween and cur_tween.is_running():
			cur_tween.custom_step(delta)

func reset():
	for child: TweenAnimation in get_children():
		child.reset()

func play(reset_tween: bool = false) -> Tween:
	if cur_tween and cur_tween.is_running():
		cur_tween.kill()
	if reset_tween:
		reset()
	cur_tween = create_tween()
	cur_tween.set_ignore_time_scale(true)
	is_playback = false
	_create_tweenr(cur_tween)
	return cur_tween

func playback() -> Tween:
	if cur_tween and cur_tween.is_running():
		cur_tween.kill()
	cur_tween = create_tween()
	cur_tween.set_ignore_time_scale(true)
	is_playback = true
	_create_tweenr(cur_tween)
	return cur_tween

## 循环播放的轮数（0 = 无限，1 = 不循环）。池回收会把它停掉，取出时按这个值重新起播。
var loop_count: int = 1

func play_loops(loops: int = 0) -> Tween:
	loop_count = loops
	play().set_loops(loops)
	return cur_tween

func play_reset() -> Tween:
	reset()
	return play()

## 归位：停掉在播的补间，把目标属性写回 [member from_value]。
## 与 [method reset] 的区别是**不递归子节点** —— 池回收时每个节点各自收到一次 [method on_pool_return]。
func rewind() -> void:
	if cur_tween and cur_tween.is_running():
		cur_tween.kill()
	if _skip_rewind():
		return
	_rewind_value()

## 是否放弃本次归位（由 [TweenValue] 按属性判定，如可见性）
func _skip_rewind() -> bool:
	return false

## 把属性写回基准值（由 [TweenValue] 实现；容器节点无属性可写）
func _rewind_value() -> void:
	pass

## 重新起播循环动画：池回收时被 [method rewind] 停掉了，取出时要接着循环。
## 场景里 "ready → play_loops" 那条连接一辈子只触发一次，不补这一步复用几次后视图就永远静止。
func resume() -> void:
	if loop_count == 1:
		return
	play().set_loops(loop_count)

## ---- 池钩子（广播协议见 NodeTreeTool.broadcast）----
## 补间是"发后不理"的表现：动画播到一半实例就被回收时，属性会停在半路，
## 谁也不知道该回到哪 —— 只有 from_value 知道。所以归位这件事由补间自己认领，
## 池只负责把钩子广播下来，不必认识 TweenAnimation 这个类型。

## 回池：停播并归位。
func on_pool_return() -> void:
	rewind()

## 借出：接着播循环动画。
func on_pool_get() -> void:
	resume()

func play_tween(not_playback: bool) -> Tween:
	if not_playback:
		return play()
	else:
		return playback()

func _create_tweenr(tween: Tween):
	_create_child_subtween(tween)

func _create_child_subtween(tween: Tween):
	var child_count = get_child_count()
	if child_count == 0: return
	var index_array = range(0, child_count) if not is_playback else range(child_count - 1, -1, -1)
	var subtween = create_tween()
	subtween.set_ignore_time_scale(true)
	tween.tween_subtween(subtween)
	subtween.set_parallel(is_parallel)
	for index in index_array:
		var child := get_child(index)
		if not child is TweenAnimation:
			continue
		var child_tween: TweenAnimation = get_child(index)
		child_tween.is_playback = is_playback
		child_tween._create_tweenr(subtween)

static var popup_property_selector: RefCounted:
	get():
		if not popup_property_selector:
			var script = GDScript.new()
			script.source_code = "
extends EditorScript
var node:Node
var callback:Callable
func run():
	EditorInterface.popup_property_selector(node, callback)
			"
			script.reload()
			popup_property_selector = script.new()
		return popup_property_selector
