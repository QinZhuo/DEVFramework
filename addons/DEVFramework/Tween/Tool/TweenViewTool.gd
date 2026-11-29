## TweenViewTool 是 Tween 视图组件的通用工具类。
class_name TweenViewTool

## 控制 TweenAnimation 的显隐动画。
static func update_visible(tween: TweenAnimation, visible: bool, reset: bool):
	if not tween:
		return
	if visible:
		if reset:
			tween.play_reset()
		else:
			tween.play()
	else:
		tween.playback()

## 等待一次播放结束(播完或被 kill() 都算)，轮询版。
##
## [b]新代码优先用 [method TweenAnimation.await_end][/b]：它靠 [signal TweenAnimation.ended] 信号，不轮询。
## 这个轮询版留着，是为了 owner 可能在播放中被 queue_free 的场景 —— 那种情况下信号不会再来。
static func await_done(owner: Node, tw: Tween) -> void:
	if tw == null or not tw.is_valid():
		return
	while tw.is_running():
		if not is_instance_valid(owner):
			return
		var tree := owner.get_tree()
		if tree == null:
			return
		await tree.process_frame

## 播放退出动画，播完后释放节点。
static func finish_and_free(node: Node, tween: TweenAnimation) -> void:
	if tween and not tween.is_playback:
		tween.playback().finished.connect(node.queue_free, CONNECT_ONE_SHOT)
		return
	node.queue_free()
