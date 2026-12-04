@abstract
class_name Task extends Entity

var def: TaskDef:
	set(value):
		def = value
		entity_changed.emit()

signal completed()
signal failed()
## 与 stop 的区别: stop 不发任何终态信号。
signal cancelled()
## activate 被拒绝, 任务保持 INACTIVE。
signal blocked()
## 供 UI 刷新(进度条/"第 2/5 步")。
signal progress_changed()

var _data
var _handler: Callable
var _status = TaskDef.Status.INACTIVE  # TaskDef.Status(不注解枚举类型, 便于从存档 int 还原)

## 只读, 由 activate/complete/fail/cancel 驱动。
var status: TaskDef.Status:
	get:
		return _status

var is_active: bool:
	get:
		return _status == TaskDef.Status.ACTIVE

var is_completed: bool:
	get:
		return _status == TaskDef.Status.COMPLETED

var is_terminal: bool:
	get:
		return _status >= TaskDef.Status.COMPLETED

static func create(task_def: TaskDef) -> Task:
	return task_def.create_entity()

## 无需先 activate。
static func restore(dict: Dictionary, data = null) -> Task:
	var task_def := _def_from_data(dict)
	if task_def == null:
		LogTool.warn("任务", "存档中的 def 无法还原, 丢弃该任务: ", dict.get("def", ""))
		return null
	var task := create(task_def)
	task.load_data(dict, data)
	return task

func activate(data) -> void:
	if is_terminal:
		return
	if def and def.prerequisite and not def.prerequisite.is_met(data):
		blocked.emit()
		return
	if _status == TaskDef.Status.ACTIVE:
		_teardown()             # 重复激活: 先断旧监听
	_data = data
	_status = TaskDef.Status.ACTIVE
	_apply_skip_if(data)

## skip_if 门控: 条件已满足则视为"已达成"直接完成(GroupTask 覆写为整组语义)
func _apply_skip_if(data) -> void:
	if def and def.skip_if and def.skip_if.is_met(data):
		complete()

## 静默置为完成(不发信号/不执行 next) —— 供 GroupTask 整组跳过时标记子任务
func _mark_completed() -> void:
	if is_terminal:
		return
	_teardown()
	_status = TaskDef.Status.COMPLETED

## 终态任务不受影响。
func deactivate() -> void:
	if is_terminal:
		return
	_teardown()
	_status = TaskDef.Status.INACTIVE

## 子类覆写的纯机械清理(与状态无关)。
func _teardown() -> void:
	pass

## 先执行 next 再广播 completed。
func complete() -> void:
	if is_terminal:
		return
	_teardown()
	_status = TaskDef.Status.COMPLETED
	_apply_next()
	completed.emit()

func fail() -> void:
	if is_terminal:
		return
	_teardown()
	_status = TaskDef.Status.FAILED
	failed.emit()

func cancel() -> void:
	if is_terminal:
		return
	_teardown()
	_status = TaskDef.Status.CANCELLED
	cancelled.emit()

## 清空进度但不重放奖励。
func reset() -> void:
	_teardown()
	_status = TaskDef.Status.INACTIVE

func get_current_desc() -> String:
	return def.get_desc(null)

## 完成进度: x = 已完成数, y = 总数。
func get_progress() -> Vector2i:
	return Vector2i(1 if is_completed else 0, 1)

func save_data() -> Dictionary:
	return {def = _def_to_data(), status = _status, is_completed = is_completed}

## def 由 restore() 还原, 这里不动。
func load_data(dict: Dictionary, data = null) -> void:
	if data != null:
		_data = data
	if dict.has("status"):
		_status = clampi(int(dict.get("status")), 0, TaskDef.Status.CANCELLED)
	else:
		# 兼容只有 is_completed 的旧存档
		_status = TaskDef.Status.COMPLETED if dict.get("is_completed", false) else TaskDef.Status.INACTIVE
	_resume_from_save()
	entity_changed.emit()
	progress_changed.emit()

## 子类覆写。
func _resume_from_save() -> void:
	pass

# --- 内部 ---

func _apply_next() -> void:
	if def and def.next:
		def.next.apply(_data)

## 相对 res://Assets/Def/ 的短路径; 无路径的内置 Def 无法还原。
func _def_to_data():
	if def == null:
		return ""
	if def.resource_path.is_empty():
		# 运行时 new 出来 / 内嵌 SubResource 的 Def 没有资源路径, 存档后无法还原
		LogTool.warn("任务", "Def 无资源路径, 存档后无法还原: ", def)
		return ""
	return def.save_data()

static func _def_from_data(dict: Dictionary) -> TaskDef:
	var raw = dict.get("def")
	if raw is TaskDef:
		return raw
	if raw is String and not (raw as String).is_empty():
		return Def.load_data(raw) as TaskDef
	return null
