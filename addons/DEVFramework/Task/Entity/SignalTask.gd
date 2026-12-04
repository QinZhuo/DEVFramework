## 信号任务实体 — 由 SignalTaskDef 驱动，任一信号触发即完成。
class_name SignalTask extends Task

func activate(data) -> void:
	super(data)
	if is_active:
		_connect_signals(data)

func _teardown() -> void:
	if _handler.is_valid() and def is SignalTaskDef:
		for s in (def as SignalTaskDef).signals:
			if s:
				s.disconnect_signal(_data, _handler)
	_handler = Callable()

func _resume_from_save() -> void:
	if _status == TaskDef.Status.ACTIVE and _data != null:
		_connect_signals(_data)

func _connect_signals(data) -> void:
	var task_def := def as SignalTaskDef
	if not task_def or task_def.signals.is_empty():
		return
	# 必须用局部 handler: 连第一个信号就可能"状态兜底"立即回调→完成→_teardown 清空 _handler,
	var handler := _make_handler()
	_handler = handler
	for s in task_def.signals:
		if s == null:
			continue
		s.connect_signal(data, handler)
		if not is_active:
			break   # 连接期已触发完成, 剩余信号不必再连

func _make_handler() -> Callable:
	return func(_signal_data = null, ..._extra):
		if not is_active:
			return
		complete()
