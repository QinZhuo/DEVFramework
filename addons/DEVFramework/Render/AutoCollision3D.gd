@tool
class_name AutoCollision3D
extends StaticBody3D
## 挂在网格下的碰撞体：**形状从可见网格生成，变换跟着父节点自动走**。
##
## 解决的是一类反复出现的毛病：手写尺寸的碰撞盒和眼前看得见的模型无关，于是
## 「看着它却点不到」「看着别处却选中它」「模型转开了盒子还留在原地」。
## 共同根因是**碰撞体和网格不在同一条父链上** —— 网格绕铰链转，盒子留在世界原位。
##
## 用法：把它作为**目标网格的子节点**放进去（位置归零），填好 source。
## 之后 source 转多少度、移多远，碰撞体都跟着走。
##
##     HoodPivot
##     └── HoodPanel (MeshInstance3D)
##         └── AutoCollision3D   ← position (0,0,0)，source 指向 HoodPanel
##
## 形状一律由 Godot 内置 API 从网格算出（没有任何自研几何算法）：
##   · CONVEX  → `Mesh.create_convex_shape()`（Quickhull）
##   · TRIMESH → `Mesh.create_trimesh_shape()`
##   · BOX     → `BoxShape3D`，尺寸取 `MeshInstance3D.get_aabb()`
##
## 尺寸不手填。需要「只包住下半截」这类裁剪用 `fit_to()`，
## 那仍然是对几何取子区间，而不是另编一个数字。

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

## 总开关：关掉就完全不建碰撞形状（`_ready` 也不会补建）。
## 对应"这件道具只要看得见、不要挡人"的场景（纯装饰、可穿过的植被等）。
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

## 碰撞层 / 掩码：**直接用 StaticBody3D 自带的 collision_layer / collision_mask**
## （它们是 CollisionObject3D 的内置属性，不能在本类里重新声明，
## 否则 GDScript 会报 "Member redefined"）。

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


## **同步**构建形状（不依赖 _ready 时序）。
##
## 装配代码在 add_child() 之后往往立刻就要用碰撞体（测试断言、瞄准、距离判定），
## 而 `_ready` 要到帧末才跑。调一次它就能马上拿到形状。
func build() -> void:
	if source == null:
		source = _parent_mesh()
	_rebuild()


## 绑定来源网格并重建。
func setup(mesh_source: MeshInstance3D, mode: Shape = Shape.CONVEX, p_margin := 0.0) -> void:
	source = mesh_source
	shape_mode = mode
	margin = p_margin
	_rebuild()


## 只包住网格的一个子区间（几何自身坐标系）。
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


## 任意碰撞形状自身的局部包围盒（方盒 / 凸包 / 凹面 / 球 / 胶囊）。
##
## 读取方（瞄准点、视觉半径、替身尺寸）只该问"这块体积有多大、中心在哪"，
## 不该关心它是由哪种形状实现的。以前两处只认 BoxShape3D，凸包一律退回原点，
## 于是"命中体与模型对得上、准星却指不上"。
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


func _clipped_aabb(mi: MeshInstance3D) -> AABB:
	var bb := mi.get_aabb()
	if has_clip:
		var hit := bb.intersection(clip)
		bb = hit if hit.size != Vector3.ZERO else clip
	return bb


func _rebuild() -> void:
	if not collision_enabled:
		_clear()
		return
	if not is_inside_tree():
		# 还没入树：记一笔，等 _ready 再建。
		# （装配代码常见 add_child 之前就 setup，静默跳过会让形状永远不存在）
		_pending_build = true
		return
	_pending_build = false
	var mi := _resolve_source()
	if mi == null or mi.mesh == null:
		_clear()
		return
	if _shape_node == null:
		# 已经有同名形状节点就用它：Interactable 会先自己建一个 "Hitbox"（形状由
		# fit_hitbox_* 决定），这里再新建一个只会多出一个一模一样的兄弟节点。
		var existing := get_node_or_null(NodePath(shape_node_name)) as CollisionShape3D
		_shape_node = existing if existing != null else CollisionShape3D.new()
		if existing == null:
			_shape_node.name = shape_node_name
			add_child(_shape_node)

	var bb := _clipped_aabb(mi)
	var shape: Shape3D = null
	match shape_mode:
		Shape.BOX:
			shape = _box_shape(bb)
		Shape.CONVEX:
			shape = _convex_shape(mi, bb)
		Shape.TRIMESH:
			shape = _trimesh_shape(mi, bb)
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


func _convex_shape(mi: MeshInstance3D, bb: AABB) -> Shape3D:
	var cv := mi.mesh.create_convex_shape(true, true)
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


func _trimesh_shape(mi: MeshInstance3D, bb: AABB) -> Shape3D:
	if has_clip:
		# 三角网裁剪要逐三角形判断，成本高且容易切出洞 —— 裁剪场景一律退回 BOX
		return _box_shape(bb)
	var tri := mi.mesh.create_trimesh_shape()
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
