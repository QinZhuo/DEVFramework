class_name World
extends Node

## 场景里放本节点即自动创建 ECSWorld + 每帧 tick, 系统在 _setup_world() 里注册。

## 0 = 自动按硬件。
@export var parallel_threads := 0
@export var auto_init := true
## 关闭后需手动 tick(delta)(如由外部测耗时)。
@export var auto_tick := true
## 0 = 关闭自动推送。
@export var debug_push_interval := 30

var _debug_frame := 0

## 全局仅一个(重复注册会报错)。
static var _debug_owner: World = null

## 生成实体等初始化在这里做。
signal world_ready(ecs: ECSWorld)

var ecs: ECSWorld = null


func _ready() -> void:
	if auto_init:
		init_world()
		world_ready.emit(ecs)
	if EngineDebugger.is_active():
		_register_debug_capture()


func _exit_tree() -> void:
	# 切换/销毁世界时释放 capture, 避免残留失效回调。
	if _debug_owner == self and EngineDebugger.is_active() \
			and EngineDebugger.has_capture("ecs_debug"):
		EngineDebugger.unregister_message_capture("ecs_debug")
		_debug_owner = null


## 若被其他(可能正被销毁的)World 占用则接管。
func _register_debug_capture() -> void:
	if _debug_owner == null or not is_instance_valid(_debug_owner) \
			or _debug_owner == self or _debug_owner.is_queued_for_deletion():
		if _debug_owner != self and EngineDebugger.has_capture("ecs_debug"):
			EngineDebugger.unregister_message_capture("ecs_debug")
		EngineDebugger.register_message_capture("ecs_debug", Callable(self, "_on_debug_req"))
		_debug_owner = self


func _process(delta: float) -> void:
	if auto_tick and ecs != null:
		tick(delta)
	_debug_frame += 1
	if ecs != null and EngineDebugger.is_active() and debug_push_interval > 0 \
			and _debug_frame % debug_push_interval == 0:
		_push_debug_view()


func tick(delta: float) -> void:
	ecs.tick(delta)

func _push_debug_view() -> void:
	var data := {
		"systems": ecs.get_system_stats(),
		"topology": ecs.get_topology(),
	}
	# 每组组件名 + 前 100 实体 ID(供查看器分组点选)。
	var groups := ecs.get_archetype_groups()
	var glist: Array = []
	for g in groups:
		var ents: PackedInt32Array = g["entities"]
		var gd := {"comps": g["comps"], "count": ents.size(), "entities": []}
		for i in mini(ents.size(), 100):
			gd["entities"].append(ents[i])
		glist.append(gd)
	data["groups"] = glist
	EngineDebugger.send_message("ecs_debug:view", [data])

func _on_debug_req(msg: String, data: Array) -> void:
	if ecs == null or data.is_empty():
		return
	match data[0]:
		"entity":
			if data.size() >= 2:
				var e := int(data[1])
				EngineDebugger.send_message("ecs_debug:view", [{"entity": e, "view": ecs.get_entity_view(e)}])
		"set":
			if data.size() >= 5:
				ecs.set_field(int(data[1]), data[2], data[3], data[4])
				var e2 := int(data[1])
				EngineDebugger.send_message("ecs_debug:view", [{"entity": e2, "view": ecs.get_entity_view(e2)}])


## 重复调用幂等。
func init_world() -> ECSWorld:
	if ecs != null:
		return ecs
	# 每世界独立 C++ 核心: 共享核心会让旧世界的实体残留累积。
	ecs = ECSWorld.new(false)
	ecs.parallel_threads = parallel_threads
	_setup_world(ecs)
	return ecs


## 覆写点: ecs 已就绪, 在此注册系统/生成实体。
func _setup_world(_world: ECSWorld) -> void:
	pass


## 渲染开/关对比用; 场景内没有 ECSSyncSystem 则忽略。
func set_render_enabled(on: bool) -> void:
	if ecs == null:
		return
	for s in ecs.get_systems():
		if s is ECSSyncSystem:
			s.render_enabled = on
