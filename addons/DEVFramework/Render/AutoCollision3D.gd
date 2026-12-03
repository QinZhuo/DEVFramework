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
## 尺寸不手填：一律由 source 的网格算。需要「只包住下半截」这类裁剪，用 fit_to()，
## 那仍然是对几何取子区间，而不是另编一个数字。

enum Shape {
	BOX,      ## 单盒（AABB）：最快，适合整件就是个方块的交互体
	CONVEX,   ## 凸包（create_convex_shape）：跟随旋转，适合会被射线打中的中小件
	TRIMESH,  ## 三角网（create_trimesh_shape）：精确贴凹形，仅限不会移动的物体
}

## 生成形状的网格来源。留空则用父节点（要求父节点是 MeshInstance3D）。
@export var source: MeshInstance3D:
	set(value):
		source = value
		_rebuild.call_deferred()

@export var shape_mode: Shape = Shape.BOX:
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

## 只包住网格的一个子区间（**网格自身坐标系**的 AABB）。全零 = 整个网格。
@export var clip: AABB = AABB():
	set(value):
		clip = value
		has_clip = value.size != Vector3.ZERO
		_rebuild.call_deferred()

var has_clip := false

## 碰撞层 / 掩码：**直接用 StaticBody3D 自带的 collision_layer / collision_mask**
## （它们是 CollisionObject3D 的内置属性，不能在本类里重新声明，
## 否则 GDScript 会报 "Member redefined"）。需要改就在检查器里改本节点的这两项。

## 形状子节点的名字。Interactable 需要它叫 "Hitbox"（项目里多处按这个名字取盒），
## 纯物理件保持 "AutoShape"。
var shape_node_name := "AutoShape"

var _shape_node: CollisionShape3D


func _ready() -> void:
	if source == null:
		source = _parent_mesh()
	if collision_layer == 0:
		collision_layer = 1
	_rebuild()


## 绑定来源网格并重建。
func setup(mesh_source: MeshInstance3D, mode: Shape = Shape.BOX, p_margin := 0.0) -> void:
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
	if _shape_node.shape is BoxShape3D:
		var s := (_shape_node.shape as BoxShape3D).size
		return AABB(_shape_node.position - s * 0.5, s)
	if _shape_node.shape is ConvexPolygonShape3D:
		var pts := (_shape_node.shape as ConvexPolygonShape3D).get_points()
		if pts.is_empty():
			return AABB()
		var box := AABB(pts[0], Vector3.ZERO)
		for p in pts:
			box = box.expand(p)
		return AABB(box.position + _shape_node.position, box.size)
	return AABB()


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
		if hit.size != Vector3.ZERO:
			bb = hit
		else:
			bb = clip
	return bb


func _rebuild() -> void:
	if not is_inside_tree():
		return
	var mi := _resolve_source()
	if mi == null or mi.mesh == null:
		_clear()
		return
	if _shape_node == null:
		_shape_node = CollisionShape3D.new()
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
		return null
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
		return null
	_shape_node.position = Vector3.ZERO
	return tri


## 把形状按世界尺寸下限等比撑开（只放大）。形状无关：盒 / 凸包 / 三角网同一判据。
func _apply_min_world_size() -> void:
	if min_world_size <= 0.0 or _shape_node == null or _shape_node.shape == null:
		return
	var scl := global_transform.basis.get_scale() if is_inside_tree() else scale
	var cur := _shape_local_size() * scl
	var want := Vector3(maxf(cur.x, min_world_size), maxf(cur.y, min_world_size),
			maxf(cur.z, min_world_size))
	if want.is_equal_approx(cur):
		return
	var grow := want / cur.max(Vector3.ONE * 0.0001)
	_grow_shape(grow)


func _shape_local_size() -> Vector3:
	if _shape_node.shape is BoxShape3D:
		return (_shape_node.shape as BoxShape3D).size
	if _shape_node.shape is ConvexPolygonShape3D:
		var pts := (_shape_node.shape as ConvexPolygonShape3D).get_points()
		if pts.is_empty():
			return Vector3.ZERO
		var box := AABB(pts[0], Vector3.ZERO)
		for p in pts:
			box = box.expand(p)
		return box.size
	return Vector3.ZERO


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
