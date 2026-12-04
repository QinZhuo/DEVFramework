@tool
class_name AutoCollision3D
extends StaticBody3D
## 挂在网格下的碰撞体: **形状从可见网格生成, 变换跟着父节点自动走**。要解决的是「看着它却点不到 / 看着别处
## 却选中它 / 模型转开了盒子还留在原地」, 共同根因是碰撞体与网格不在同一条父链上 —— 用法是把它作为目标
## 网格的子节点(位置归零)并填好 source。形状一律由引擎内置 API 从网格算出, 尺寸不手填(裁剪用 fit_to())。

enum Shape {
	CONVEX,   ## 凸包（create_convex_shape）：跟随旋转，适合会被射线打中的中小件
	TRIMESH,  ## 三角网（create_trimesh_shape）：精确贴凹形，仅限不会移动的物体
	BOX,      ## 单盒（AABB）：最快，适合整件就是个方块的交互体
}

## 生成形状的网格来源。留空则用父节点（要求父节点是 MeshInstance3D）。
@export var source: MeshInstance3D:
	set(value):
		source = value
		_rebuild.call_deferred()

## 显式指定"用来算形状"的网格（留空 = 用 source 的网格）。
##
## 什么时候需要它：视觉网格里如果**并进了别的几何**（典型是体素模型把各档 LOD 粗模
## 并进同一个网格的 LOD 槽），形状就不能再用它算 —— 包围盒、凸包、三角网都会多出那层
## 更胖更钝的面，玩家人会撞到看不见的东西。这时把"只含主模几何"的那一份传进来即可，
## 不用再挂一个隐藏的 MeshInstance3D 当替身。
@export var shape_mesh: Mesh:
	set(value):
		shape_mesh = value
		_rebuild.call_deferred()

@export var shape_mode: Shape = Shape.CONVEX:
	set(value):
		shape_mode = value
		_rebuild.call_deferred()

## 形状往外扩的余量（米）。
@export var margin: float = 0.0:
	set(value):
		margin = maxf(0.0, value)
		_rebuild.call_deferred()

## 命中体的**世界尺寸下限**（米）：太薄的小件（补胎液 6 cm）照样要能瞄准。
## 只放大不缩小，按比例撑开形状，所以仍然贴着模型轮廓。
@export var min_world_size: float = 0.0:
	set(value):
		min_world_size = maxf(0.0, value)
		_rebuild.call_deferred()

## 总开关: 关掉就完全不建碰撞形状(_ready 也不补建) —— 对应「只要看得见、不要挡人」的场景(纯装饰、可穿过的植被)。
@export var collision_enabled := true:
	set(value):
		collision_enabled = value
		if not value:
			_clear()
		else:
			_rebuild.call_deferred()

## 只包住网格的一个子区间（**网格自身坐标系**的 AABB）。全零 = 整个网格。
@export var clip: AABB = AABB():
	set(value):
		clip = value
		has_clip = value.size != Vector3.ZERO
		_rebuild.call_deferred()

var has_clip := false

## 碰撞层/掩码直接用 StaticBody3D 自带的 collision_layer / collision_mask: 它们是 CollisionObject3D 的内置属性,
## 在本类里重新声明会报 Member redefined。

## 形状子节点的名字。Interactable 需要它叫 "Hitbox"（项目里多处按这个名字取盒）。
var shape_node_name := "AutoShape"

## 未入树时请求过重建（_ready 会补上）。
var _pending_build := false

var _shape_node: CollisionShape3D


func _ready() -> void:
	if source == null:
		source = _parent_mesh()
	if collision_layer == 0:
		collision_layer = 1
	_rebuild()


## **同步**构建形状(不依赖 _ready 时序): 装配代码在 add_child() 之后往往立刻就要用碰撞体(测试断言、
## 瞄准、距离判定), 而 _ready 要到帧末才跑。
func build() -> void:
	if source == null:
		source = _parent_mesh()
	_rebuild()


func setup(mesh_source: MeshInstance3D, mode: Shape = Shape.CONVEX, p_margin := 0.0) -> void:
	source = mesh_source
	shape_mode = mode
	margin = p_margin
	_rebuild()


func fit_to(sub_aabb: AABB) -> void:
	clip = sub_aabb
	has_clip = sub_aabb.size != Vector3.ZERO
	_rebuild()


func shape_node() -> CollisionShape3D:
	return _shape_node


## 当前碰撞形状的 AABB（本节点坐标系），给"瞄准点 / 高亮 / 距离"这类读取方用。
func local_bounds() -> AABB:
	if _shape_node == null or _shape_node.shape == null:
		return AABB()
	var bb := shape_local_bounds(_shape_node.shape)
	if bb.size == Vector3.ZERO:
		return AABB()
	return AABB(bb.position + _shape_node.position, bb.size)


## 任意碰撞形状自身的局部包围盒(方盒/凸包/凹面/球/胶囊): 读取方(瞄准点、视觉半径、替身尺寸)只该问
## 「这块体积有多大、中心在哪」, 不该关心它由哪种形状实现 —— 只认 BoxShape3D 会让凸包一律退回原点。
static func shape_local_bounds(shape: Shape3D) -> AABB:
	if shape == null:
		return AABB()
	if shape is BoxShape3D:
		var s := (shape as BoxShape3D).size
		return AABB(-s * 0.5, s)
	if shape is ConvexPolygonShape3D:
		return _points_bounds((shape as ConvexPolygonShape3D).get_points())
	if shape is ConcavePolygonShape3D:
		return _points_bounds((shape as ConcavePolygonShape3D).get_faces())
	if shape is SphereShape3D:
		var r := (shape as SphereShape3D).radius
		return AABB(Vector3(-r, -r, -r), Vector3(r * 2.0, r * 2.0, r * 2.0))
	if shape is CapsuleShape3D:
		var cap := shape as CapsuleShape3D
		return AABB(Vector3(-cap.radius, -cap.height * 0.5, -cap.radius),
				Vector3(cap.radius * 2.0, cap.height, cap.radius * 2.0))
	return AABB()


static func _points_bounds(points: PackedVector3Array) -> AABB:
	if points.is_empty():
		return AABB()
	var box := AABB(points[0], Vector3.ZERO)
	for p in points:
		box = box.expand(p)
	return box


# ---------------------------------------------------------------- 内部

func _parent_mesh() -> MeshInstance3D:
	return get_parent() as MeshInstance3D


func _resolve_source() -> MeshInstance3D:
	if source != null and is_instance_valid(source):
		return source
	return _parent_mesh()


func _clipped_aabb(mi: MeshInstance3D, geo: Mesh = null) -> AABB:
	var bb: AABB = geo.get_aabb() if geo != null else mi.get_aabb()
	if has_clip:
		var hit := bb.intersection(clip)
		bb = hit if hit.size != Vector3.ZERO else clip
	return bb


func _rebuild() -> void:
	if not collision_enabled:
		_clear()
		return
	if not is_inside_tree():
		# 还没入树: 记一笔等 _ready 再建 —— 装配代码常在 add_child 之前 setup, 静默跳过会让形状永远不存在
		_pending_build = true
		return
	_pending_build = false
	var mi := _resolve_source()
	if mi == null:
		_clear()
		return
	# 算形状的几何：优先用显式给的 shape_mesh（视觉网格并了别的东西时必须走这条）
	var geo: Mesh = shape_mesh if shape_mesh != null else mi.mesh
	if geo == null:
		_clear()
		return
	if _shape_node == null:
		# 已经有同名形状节点就用它: Interactable 会先自建一个 Hitbox(形状由 fit_hitbox_* 决定), 别再多建一个兄弟节点
		var existing := get_node_or_null(NodePath(shape_node_name)) as CollisionShape3D
		_shape_node = existing if existing != null else CollisionShape3D.new()
		if existing == null:
			_shape_node.name = shape_node_name
			add_child(_shape_node)

	var bb := _clipped_aabb(mi, geo)
	var shape: Shape3D = null
	match shape_mode:
		Shape.BOX:
			shape = _box_shape(bb)
		Shape.CONVEX:
			shape = _convex_shape(geo, bb)
		Shape.TRIMESH:
			shape = _trimesh_shape(geo, bb)
	if shape == null:
		_clear()
		return
	_shape_node.shape = shape
	_apply_min_world_size()


func _box_shape(bb: AABB) -> BoxShape3D:
	var box := BoxShape3D.new()
	box.size = (bb.size + Vector3.ONE * margin * 2.0).max(Vector3.ONE * 0.01)
	# BoxShape3D 以自身中心为原点：把中心放进 shape 节点位置
	_shape_node.position = bb.get_center()
	return box


func _convex_shape(mesh: Mesh, bb: AABB) -> Shape3D:
	# **第二个参数 simplify 必须是 false**：开着它走的是"凸包顶点再简化"那一步，
	# 实测单个模型 52–192 ms（car_wheel 192、car_sedan 95、car_hood 76、car_door 52），
	# 关掉只要 0–4 ms，点数几乎不变（14→12 / 30→26 / 56→32 / 8→8）。
	# 默认 shape_mode 就是 CONVEX，所以每个交互体都会走这里 —— 一项就能吃掉整关起关的一半。
	# clean=true 保留：去掉共面/重复顶点，便宜且显著减点（全关时车壳有 10706 点）。
	var cv := mesh.create_convex_shape(true, false)
	if cv == null or cv.get_points().is_empty():
		return _box_shape(bb)
	var pts := cv.get_points()
	if has_clip:
		# 剔除区间外的顶点，把凸包收进子区间（单凸包不能真的"切"）
		var kept := PackedVector3Array()
		for p in pts:
			if bb.has_point(p):
				kept.append(p)
		if kept.size() < 4:
			return _box_shape(bb)
		pts = kept
	# 居中：CollisionShape3D 的位置是读取方要的"体积中心"
	var box := AABB(pts[0], Vector3.ZERO)
	for p in pts:
		box = box.expand(p)
	var c := box.get_center()
	if c != Vector3.ZERO:
		var shifted := PackedVector3Array()
		for p in pts:
			shifted.append(p - c)
		cv.set_points(shifted)
	if margin > 0.0:
		return _box_shape(bb)
	_shape_node.position = c
	return cv


func _trimesh_shape(mesh: Mesh, bb: AABB) -> Shape3D:
	if has_clip:
		# 三角网裁剪要逐三角形判断，成本高且容易切出洞 —— 裁剪场景一律退回 BOX
		return _box_shape(bb)
	var tri := mesh.create_trimesh_shape()
	if tri == null:
		return _box_shape(bb)
	_shape_node.position = Vector3.ZERO
	return tri


## 把形状按世界尺寸下限等比撑开（只放大）。形状无关：盒 / 凸包同一判据。
func _apply_min_world_size() -> void:
	if min_world_size <= 0.0 or _shape_node == null or _shape_node.shape == null:
		return
	var scl := global_transform.basis.get_scale() if is_inside_tree() else scale
	var cur := _shape_local_size() * scl
	var want := Vector3(maxf(cur.x, min_world_size), maxf(cur.y, min_world_size),
			maxf(cur.z, min_world_size))
	if want.is_equal_approx(cur):
		return
	_grow_shape(want / cur.max(Vector3.ONE * 0.0001))


func _shape_local_size() -> Vector3:
	return shape_local_bounds(_shape_node.shape).size


func _grow_shape(grow: Vector3) -> void:
	if _shape_node.shape is BoxShape3D:
		var b := _shape_node.shape as BoxShape3D
		b.size = b.size * grow
	elif _shape_node.shape is ConvexPolygonShape3D:
		var cv := _shape_node.shape as ConvexPolygonShape3D
		var pts := cv.get_points()
		if pts.is_empty():
			return
		var box := AABB(pts[0], Vector3.ZERO)
		for p in pts:
			box = box.expand(p)
		var c := box.get_center()
		var out := PackedVector3Array()
		for p in pts:
			out.append(c + (p - c) * grow)
		cv.set_points(out)


func _clear() -> void:
	if _shape_node != null:
		_shape_node.shape = null
		# 空的 CollisionShape3D 留着没有意义，还会让"有没有碰撞"的判定变模糊
		_shape_node.queue_free()
		_shape_node = null
