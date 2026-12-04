class_name MultiMeshSystem
extends ECSSystem

## 把 ECS 列批量写进 MultiMesh(3D) —— **显式选择**的多实例渲染后端(只做 3D, 2D 走 Node 够用)。
## 与 ECSSyncSystem 由调用方显式二选一: 自动切换会让实体在两后端间迁移(视觉抖动)、静默丢碰撞/拾取,
## 且出问题时看不出走的是哪条路径。规则: **没 bind 的 layer 就不画**, 由返回值 / last_unbound 暴露漏绑。
## 与逐帧写 Node3D position 相比快一个量级; 与 GDScript 逐实例写相比只是略快(引擎调用谁都要付)。

var _meshes := {}

## 最近一次 sync 中落在未绑定 layer 上被跳过的实例数(0 = 全部画出来了)。
var last_unbound := 0

## 默认关: 框架不制造告警噪音, 漏绑由 last_unbound / sync() 返回值暴露。
var diagnose := false

var _warned := false


## layer 与 MultiMeshComponent.layer 对应。
func bind(layer: int, mm: MultiMesh) -> void:
	if mm == null:
		_meshes.erase(layer)
		return
	_meshes[layer] = mm


func unbind(layer: int) -> void:
	_meshes.erase(layer)


func layer_count() -> int:
	return _meshes.size()


func required_components() -> Array[Script]:
	return [MultiMeshComponent]


func read_components() -> Array[Script]:
	return [MultiMeshComponent]


func can_run_parallel() -> bool:
	return false


func _run(ctx: ECSSystemContext, _delta: float) -> void:
	sync(ctx.world)


## 返回**实际写入**的实例数; 小于实体总数 ⇒ 有 layer 没 bind(只报告, 不做隐式回退)。
func sync(world: ECSWorld) -> int:
	last_unbound = 0
	if world == null or _meshes.is_empty():
		return 0
	world.register_component(MultiMeshComponent)
	var ents := world.query_entities(MultiMeshComponent)
	if ents.is_empty():
		return 0
	# 按 layer 升序拼成 Array(下标即 layer), 原生侧直接取。
	var max_layer := 0
	for k in _meshes:
		max_layer = maxi(max_layer, int(k))
	var meshes: Array = []
	meshes.resize(max_layer + 1)
	for k in _meshes:
		meshes[int(k)] = _meshes[k]
	var written := int(world.native().call(&"multimesh_sync", world.component_name(MultiMeshComponent),
			ents, &"layer", &"pos", &"rot", &"scale", &"color", meshes))
	if written < ents.size():
		last_unbound = ents.size() - written
		if diagnose and not _warned:
			_warned = true
			push_warning("MultiMeshSystem: %d 个实例的 layer 没有 bind 对应的 MultiMesh，已被跳过。\
已绑定 layer: %s。这是**显式配置**问题：请 bind() 缺失的 layer，或把这些实体改用 ECSSyncSystem。" % [
				last_unbound, str(_meshes.keys())])
	return written
