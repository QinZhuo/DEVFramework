@tool
@icon("res://addons/DEVFramework/Tween/icon.png")
class_name TweenAnimation extends Node

## 数据驱动的补间节点：直接子节点各是一条 tweener，父 = 串行、[member is_parallel] = 并行、嵌套 = 子序列。
##
## 方向由参数决定：[method play] 正向、[code]play(true)[/code] / [method playback] 反向。
## 反向时 from_value 与 final_value 互换、子节点逆序执行、每段用 playback_duration。
## 这与 DOTween 的 PlayForward/PlayBackward、AnimationPlayer.play_backwards() 是同一套语义。

## 一次播放结束时发。[param completed] 为 true 表示播完，false 表示被打断（又调了 play / playback / reset）。
##
## 为什么需要它：原生 [Tween] 被 [method Tween.kill] 之后**不发** finished，await 会永久挂起。
## 用 [code]await anim.await_end()[/code] 代替 [code]await tween.finished[/code] 即可避开这个坑。
signal ended(completed: bool)

@export_tool_button("Play") var play_button := play
@export_tool_button("Playback") var play_back_button := playback

@export_group("Child Tween")
## 直接子节点并行动画（false = 依次串行）
@export var is_parallel: bool

@export_group("Playback")
## 循环轮数：0 = 无限，1 = 只播一次。与 Animation.loop_mode 同理，配置在场景里而不是代码里。
@export var loop_count: int = 1
## 是否无视 [member Engine.time_scale]。默认 true：UI 动画在顿帧 / 慢动作 / 暂停里不该跟着变慢。
## 想让动画随游戏时间走（受顿帧影响的表现），在这里关掉。
@export var ignore_time_scale: bool = true
## 播放速度倍率（1 = 原速）。设置在根补间上；子序列挂在根的时间线上，跟着一起快慢。
@export_range(0.0, 10.0, 0.05) var speed_scale: float = 1.0

var cur_tween: Tween

var _backwards: bool

## 本次播放的方向（只读）。方向只能由 [method play] 的实参决定，外部写入无效 ——
## 曾经它是可写字段，谁都能改，改错一半就会播成反向。
var is_playback: bool:
	get:
		return _backwards

func _ready() -> void:
	## 只有编辑器里需要 _process 手动推帧做预览；运行时交给引擎，别让每个补间节点每帧空转。
	set_process(Engine.is_editor_hint())

func _process(delta: float) -> void:
	if cur_tween and cur_tween.is_running():
		cur_tween.custom_step(delta)

## 正向播放；[param backwards] 为 true 时反向。
func play(backwards: bool = false) -> Tween:
	stop()
	_backwards = backwards
	cur_tween = create_tween()
	_configure(cur_tween)
	cur_tween.finished.connect(_on_tween_finished, CONNECT_ONE_SHOT)
	_create_tweenr(cur_tween)
	return cur_tween

## 反向播放（= [code]play(true)[/code]）。
func playback() -> Tween:
	return play(true)

func _configure(tween: Tween) -> void:
	tween.set_ignore_time_scale(ignore_time_scale)
	if not is_equal_approx(speed_scale, 1.0):
		tween.set_speed_scale(speed_scale)
	if loop_count != 1:
		tween.set_loops(loop_count)

func _on_tween_finished() -> void:
	ended.emit(true)

## 停掉在播的补间。打断会发 [signal ended]（completed = false），让等着的一方不会挂死。
## 比直接 [code]cur_tween.kill()[/code] 更安全 —— 直接 kill 不会发信号，await 的一方会挂死。
func stop() -> void:
	if cur_tween and cur_tween.is_running():
		cur_tween.kill()
		ended.emit(false)
	cur_tween = null

## 等本次播放结束：true = 播完，false = 被打断。
##
## 与 [method TweenViewTool.await_done] 的分工：这里靠信号，不轮询；但节点若在播放中被
## [code]queue_free[/code]，信号不会再来，那种场景用轮询版。
func await_end() -> bool:
	if cur_tween == null or not cur_tween.is_running():
		return false
	## 单参数信号的 await 直接返回该参数本身（不是数组）
	var completed: bool = await ended
	return completed

## 暂停在播的补间（停在当前值，不归位）。
func pause() -> void:
	if cur_tween and cur_tween.is_valid():
		cur_tween.pause()

## 继续被 [method pause] 暂停的补间。
func unpause() -> void:
	if cur_tween and cur_tween.is_valid():
		cur_tween.play()

## 归位：停掉在播的补间（[param stop] 为 false 时不停），把属性写回 from_value，递归子节点。
##
## 原来它不停播，于是"reset 之后下一帧又被在播的补间覆盖回去"，看起来像 reset 没用。
func reset(stop: bool = true) -> void:
	if stop:
		stop()
	_reset_values()

## 只写值、不碰补间；供 [method reset] 与池归位复用。
func _reset_values() -> void:
	for child: Node in get_children():
		if child is TweenAnimation:
			(child as TweenAnimation)._reset_values()

## 循环播放 [param loops] 轮（0 = 无限）。
func play_loops(loops: int = 0) -> Tween:
	loop_count = loops
	return play()

## 先归位再播。[param backwards] 为 true 时反向。
func play_reset(backwards: bool = false) -> Tween:
	reset()
	return play(backwards)

## 归位：停掉在播的补间，把目标属性写回 [member from_value]。
## 与 [method reset] 的区别是**不递归子节点** —— 池回收时每个节点各自收到一次 [method on_pool_return]。
func rewind() -> void:
	stop()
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
	play()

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
	return play(not not_playback)

func _create_tweenr(tween: Tween) -> void:
	_create_child_subtween(tween)

func _create_child_subtween(tween: Tween) -> void:
	var child_count := get_child_count()
	if child_count == 0:
		return
	var index_array := range(0, child_count) if not _backwards else range(child_count - 1, -1, -1)
	var subtween := create_tween()
	subtween.set_ignore_time_scale(ignore_time_scale)
	tween.tween_subtween(subtween)
	subtween.set_parallel(is_parallel)
	for index in index_array:
		var child := get_child(index)
		if not child is TweenAnimation:
			continue
		var child_tween: TweenAnimation = child
		child_tween._backwards = _backwards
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
