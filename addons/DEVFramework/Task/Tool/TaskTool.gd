class_name TaskTool

## 任务跟踪表(可选基建): 活动列表 / 按 Def 查找 / 聚合存读档。

static var _active: Array[Task] = []
static var _finished: Array[Task] = []

## 重复注册忽略; 终态时自动转入 finished。
static func track(task: Task) -> void:
	if task == null or _active.has(task) or _finished.has(task):
		return
	_active.append(task)
	task.completed.connect(_on_terminal.bind(task))
	task.failed.connect(_on_terminal.bind(task))
	task.cancelled.connect(_on_terminal.bind(task))

## 场景销毁/不再关心时调用, 释放强引用。
static func untrack(task: Task) -> void:
	if task == null:
		return
	_active.erase(task)
	_finished.erase(task)

## 含前置被拒而未激活的。
static func get_active() -> Array[Task]:
	return _active

static func get_finished() -> Array[Task]:
	return _finished

## 先活动表后已结束表; key 为 Def 相对路径, 内置 Def 退化为 resource_name。
static func find(def_key: String) -> Task:
	for t in _all():
		if _key_of(t) == def_key:
			return t
	return null

static func save_all() -> Dictionary:
	var out := {}
	for t in _all():
		var key := _key_of(t)
		if key.is_empty():
			continue
		out[key] = t.save_data()
	return out

static func load_all(saved: Dictionary, data = null) -> Array[Task]:
	var out: Array[Task] = []
	for key: String in saved:
		var task := Task.restore(saved[key], data)
		if task == null:
			continue
		track(task)
		out.append(task)
	return out

static func reset() -> void:
	clear()

## 不 touch 任务本身。
static func clear() -> void:
	_active.clear()
	_finished.clear()

static func _all() -> Array:
	var out: Array = []
	out.append_array(_active)
	out.append_array(_finished)
	return out

## 优先 Def 相对路径; 无路径的内置 Def 用 resource_name(仅运行期查找, 不可存档)。
static func _key_of(task: Task) -> String:
	if task.def == null:
		return ""
	if task.def.resource_path.is_empty():
		return task.def.name
	return task.def.save_data()

static func _on_terminal(task: Task) -> void:
	_active.erase(task)
	if not _finished.has(task):
		_finished.append(task)
