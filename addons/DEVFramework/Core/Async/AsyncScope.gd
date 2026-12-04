@tool
## 异步作用域 —— 一段异步流程「这一轮」拥有的、可撤销的异步任务集合。
class_name AsyncScope extends RefCounted

## 一项可撤销的异步任务。
class _Task extends RefCounted:
	signal done(completed: bool)

	var scope: AsyncScope
	var _callback: Callable
	var _settled := false

	func _init(p_scope: AsyncScope, sec: float, callback: Callable) -> void:
		scope = p_scope
		_callback = callback
		_run(sec)

	# true 时按物理 tick 计时(与项目主流延时同一套时钟)。
	func _run(sec: float) -> void:
		await Engine.get_main_loop().create_timer(sec, true, true).timeout
		_finish(true)

	func cancel() -> void:
		_finish(false)

	func _finish(completed: bool) -> void:
		if _settled:
			return
		_settled = true
		# 先摘除再通知: 回调可能重入(cancel_all / 再登记任务)。
		scope._forget(self)
		done.emit(completed)
		# 宿主已销毁时不回调: 调用方的闭包几乎都要直接访问宿主状态。
		if completed and scope._host_alive() and _callback.is_valid():
			_callback.call()

var _tasks: Array[_Task] = []
var _host: WeakRef
var generation := Generation.new()

func _init(host: Object = null) -> void:
	# 即使没有宿主, 外部换代也必须能撤销本作用域的等待。
	generation.advanced.connect(_on_generation_advanced)
	if host == null:
		return
	_host = weakref(host)
	# 宿主离开场景树时立即撤销全部任务。
	if host is Node:
		(host as Node).tree_exiting.connect(cancel_all)

func delay(sec: float) -> bool:
	var t := _Task.new(self, sec, Callable())
	# 必须先登记再等待: cancel_all() 只遍历集合, 不登记就永远撤不掉。
	_tasks.append(t)
	var completed: bool = await t.done
	return completed and _host_alive()

func call_after(sec: float, callback: Callable) -> void:
	_tasks.append(_Task.new(self, sec, callback))

## 等待中的 delay 立即恢复为 false。
func cancel_all() -> void:
	# 只换代, 撤销经信号回流处理 —— 外部直接换代也能生效。
	generation.next()

func _on_generation_advanced(_gen: int) -> void:
	# 先复制并清空集合再逐个撤销: cancel() 会**同步**唤醒等待中的 delay()。
	var pending := _tasks.duplicate()
	_tasks.clear()
	for t in pending:
		t.cancel()

## 调试 / 自检用。
func has_active_delays() -> bool:
	return not _tasks.is_empty()

func _host_alive() -> bool:
	return _host == null or _host.get_ref() != null

func _forget(task: _Task) -> void:
	_tasks.erase(task)
