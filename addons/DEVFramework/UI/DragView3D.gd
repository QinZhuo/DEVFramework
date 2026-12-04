## 通用 3D 拖拽视图基类，提供完整的拖拽生命周期管理。
class_name DragView3D extends ButtonView3D

## 拖拽时产生缩放动画的节点, 为空则用自身。
@export var drag_visual_node: Node3D

## 沿相机前方的 Z 偏移, 避免与其它物体重叠。
@export var drag_z_offset: float = -0.04

@export var drag_pickup_scale: float = 1.1

## 归位动画时长(秒)。
@export var drag_return_duration: float = 0.2

## 相对相邻项间距的比例, 超过才触发换位。
@export var drag_snap_threshold_ratio: float = 0.1

## 拖拽时把物品沿视线拉到相机前的固定距离(世界单位), 0 = 关闭。展示架上的物品离相机远,
## 只微移 0.04 会被台面上更近的挡板/卡座/返回键面板盖住(穿模), 拉到相机前才稳定渲在最前。
@export var drag_hold_distance: float = 1.5

## 相对原位大小的屏幕放大倍数(1 = 保持原样)。拉近本身不改变屏幕大小(按距离同比缩小补偿),
## 远处小物件想拖起来看清就调大它(子节点如售价显示会一起变大)。
@export var drag_hold_enlarge: float = 1.0

## 拖起时物品至少占视口高度的比例(0 = 关闭); 与 drag_hold_enlarge 取较大者, 只放大不缩小。
@export var drag_hold_screen_height: float = 0.0

## ---------------------------------------------------- 信号
signal drag_started()
signal drag_ended()
signal drag_cancelled()

## ---------------------------------------------------- 拖拽状态
var is_dragging: bool:
	get: return PointerTool.dragging == self
var drag_offset: Vector3 = Vector3.ZERO
var drag_start_global_pos: Vector3 = Vector3.ZERO
var drag_plane: Plane
## 拖拽的逻辑位置(始终在拾起深度的平面上; 出售区/排序判定都用它), 与渲染位置分离 ⇒ 判定手感不变。
var drag_world_position: Vector3 = Vector3.ZERO
## 拉近多少倍就缩小多少倍, 屏幕大小因此不变。
var _drag_hold_scale: float = 1.0
var _drag_hold_length: float = 0.0
## 补偿以它为基准, 归位恢复成它而不是写死 1。
var _drag_base_scale: Vector3 = Vector3.ONE
## 排序时用它重新排列数据。
var drag_container: SlotArrayView3D = null
## 起手/归位动画共用: 连点时不杀旧 tween, 两个动画会互相拉扯到各自终点。
var _pos_tween: Tween
var _scale_tween: Tween

## ---------------------------------------------------- 输入事件衔接

func _mouse_down():
	super._mouse_down()
	_start_drag()

func _mouse_up():
	super._mouse_up()
	if is_dragging:
		_end_drag()

func _unhandled_input(event: InputEvent):
	if not is_dragging:
		return
	if event is InputEventMouseMotion:
		_drag(event)
	elif event is InputEventMouseButton:
		if event.button_index == MOUSE_BUTTON_LEFT and not event.pressed:
			_end_drag()
		elif event.button_index == MOUSE_BUTTON_RIGHT and event.pressed:
			_cancel_drag()

## ---------------------------------------------------- 拖拽核心流程

func _start_drag():
	if not _can_drag():
		return
	if get_viewport().get_camera_3d() == null:
		return   # 没有相机就投影不出拖拽平面; 提前返回, 不要留下"已登记 dragging"的半状态
	PointerTool.begin_drag(self)
	drag_start_global_pos = global_position
	_drag_base_scale = scale

	var camera: Camera3D = get_viewport().get_camera_3d()
	var camera_forward: Vector3 = -camera.global_basis.z.normalized()

	drag_world_position = drag_start_global_pos + camera_forward * drag_z_offset

	drag_plane = Plane(camera_forward, drag_world_position)
	_prepare_drag_hold(camera, camera_forward)

	var mouse_pos: Vector2 = get_viewport().get_mouse_position()
	var ray_origin: Vector3 = camera.project_ray_origin(mouse_pos)
	var ray_dir: Vector3 = camera.project_ray_normal(mouse_pos)
	var intersection: Variant = drag_plane.intersects_ray(ray_origin, ray_dir)
	drag_offset = drag_world_position - intersection if intersection else Vector3.ZERO

	_apply_drag_hold()

	_play_pickup_animation()

	drag_started.emit()
	_on_drag_started()

func _drag(_event: InputEventMouseMotion):
	if not is_dragging:
		return

	var camera: Camera3D = get_viewport().get_camera_3d()
	if camera == null:
		return
	var mouse_pos: Vector2 = get_viewport().get_mouse_position()

	var ray_origin: Vector3 = camera.project_ray_origin(mouse_pos)
	var ray_dir: Vector3 = camera.project_ray_normal(mouse_pos)

	var intersection: Variant = drag_plane.intersects_ray(ray_origin, ray_dir)
	if not intersection:
		return

	var new_position: Vector3 = intersection + drag_offset
	var up_dir: Vector3 = -camera.global_basis.y.normalized()
	var up_distance: float = (new_position - drag_start_global_pos).dot(up_dir)
	if up_distance > 0:
## 
		var horizontal_offset: Vector3 = new_position - drag_start_global_pos
		var horizontal_projection: Vector3 = horizontal_offset - horizontal_offset.dot(up_dir) * up_dir
		new_position = drag_start_global_pos + horizontal_projection

	drag_world_position = new_position
	_apply_drag_hold()
	_on_drag_move()

func _end_drag():
	if not is_dragging:
		return

	_on_drag_ended()

	if not is_instance_valid(self):
		return
	# 子类可能已通过 _cleanup_drag_state() 标记跳过清理（如拖出容器后节点即将移除）;
	if is_dragging:
		_restore_position()
		_restore_scale()
		_cleanup_drag_state()
	drag_ended.emit()

func _cancel_drag():
	if not is_dragging:
		return

	_on_drag_cancelled()

	if not is_instance_valid(self):
		return
	if is_dragging:
		global_position = drag_start_global_pos
		_restore_position()
		_restore_scale()
		_cleanup_drag_state()
	drag_cancelled.emit()

## ---------------------------------------------------- 工具方法

func _play_pickup_animation():
	var target: Node3D = _get_drag_visual_node()
	if not target or is_zero_approx(drag_pickup_scale - 1.0):
		return
	if _scale_tween != null and _scale_tween.is_valid():
		_scale_tween.kill()
	_scale_tween = create_tween()
	_scale_tween.set_ease(Tween.EASE_OUT).set_trans(Tween.TRANS_BACK)
	# 视觉节点就是自己时缩放已挂相机距离补偿, 拾起倍率要乘在它上面。
	var base: Vector3 = _drag_base_scale * _drag_hold_scale if target == self else Vector3.ONE
	_scale_tween.tween_property(target, "scale", base * drag_pickup_scale, drag_return_duration * 0.75)

func _restore_position():
	if _pos_tween != null and _pos_tween.is_valid():
		_pos_tween.kill()
	_pos_tween = create_tween()
	_pos_tween.set_ease(Tween.EASE_OUT).set_trans(Tween.TRANS_BACK)
	_pos_tween.tween_property(self, "position", _get_rest_position(), drag_return_duration)

func _restore_scale():
	if _scale_tween != null and _scale_tween.is_valid():
		_scale_tween.kill()
	_scale_tween = create_tween()
	_scale_tween.set_ease(Tween.EASE_OUT).set_trans(Tween.TRANS_BACK)
	var duration: float = drag_return_duration * 0.75
	var target: Node3D = _get_drag_visual_node()
	if target and target != self:
		_scale_tween.tween_property(target, "scale", Vector3.ONE, duration)
		_scale_tween.parallel().tween_property(self, "scale", _drag_base_scale, duration)
	else:
		_scale_tween.tween_property(self, "scale", _drag_base_scale, duration)

## 预计算渲染距离与缩放补偿: 记下"拉多近"与"缩放多少"。距离补偿把屏幕大小还原成原位大小,
## drag_hold_enlarge 再在此基础上放大。
func _prepare_drag_hold(camera: Camera3D, camera_forward: Vector3) -> void:
	_drag_hold_scale = 1.0
	_drag_hold_length = 0.0
	if drag_hold_distance <= 0.0:
		return
	var depth: float = (drag_world_position - camera.global_position).dot(camera_forward)
	if depth <= 0.01:
		return   # 物品在相机后方，无从谈起"拉近"，保持原样
	_drag_hold_length = minf(depth, drag_hold_distance)
	var enlarge: float = drag_hold_enlarge
	if drag_hold_screen_height > 0.0:
		var now_px: float = _drag_visual_px_height(camera)
		var target_px: float = drag_hold_screen_height * camera.get_viewport().get_visible_rect().size.y
		if now_px > 1.0:
			enlarge = maxf(enlarge, target_px / now_px)
	_drag_hold_scale = _drag_hold_length / depth * enlarge

## 视觉节点当前屏幕高度(像素): 投影各网格 AABB 角点量出来, 才能反算要放大几倍。
func _drag_visual_px_height(camera: Camera3D) -> float:
	var node: Node3D = _get_drag_visual_node()
	if node == null:
		node = self
	var top: float = -1e20
	var bottom: float = 1e20
	var any := false
	for child in node.find_children("*", "MeshInstance3D", true, false):
		var mesh_inst := child as MeshInstance3D
		if mesh_inst == null or mesh_inst.mesh == null:
			continue
		var aabb: AABB = mesh_inst.mesh.get_aabb()
		for i in 8:
			var screen: Vector2 = camera.unproject_position(mesh_inst.global_transform * aabb.get_endpoint(i))
			top = maxf(top, screen.y)
			bottom = minf(bottom, screen.y)
			any = true
	return (top - bottom) if any else 0.0

## 沿视线拉到相机前渲染(drag_world_position 不变): 投影射线不变 ⇒ 屏幕位置不变, 缩放同比补偿 ⇒ 视觉大小不变。
func _apply_drag_hold() -> void:
	if _drag_hold_length <= 0.0 or is_equal_approx(_drag_hold_scale, 1.0):
		global_position = drag_world_position
		return
	var camera: Camera3D = get_viewport().get_camera_3d()
	if camera == null:
		global_position = drag_world_position
		return
	var eye: Vector3 = camera.global_position
	var to_item: Vector3 = drag_world_position - eye
	if to_item.length_squared() < 0.000001:
		return
	global_position = eye + to_item.normalized() * _drag_hold_length
	scale = _drag_base_scale * _drag_hold_scale

## 子类处理完自身逻辑后可主动调用, 以跳过基类清理。
func _cleanup_drag_state():
	PointerTool.end_drag()
	drag_offset = Vector3.ZERO
	drag_start_global_pos = Vector3.ZERO
	drag_container = null

## ---------------------------------------------------- 可重写的虚方法

func _get_drag_visual_node() -> Node3D:
	if drag_visual_node:
		return drag_visual_node
	return self

func _get_rest_position() -> Vector3:
	return Vector3.ZERO

## 子类重写以做权限控制(如仅特定状态/角色可拖)。
func _can_drag() -> bool:
	return true

## 自动发现父级 SlotArrayView3D(或其子类)容器。
func _on_drag_started():
	drag_container = null
	var p: Node = get_parent()
	if p and p.get_parent() is SlotArrayView3D:
		drag_container = p.get_parent()

## 每帧调用, 子类可在此检测碰撞区域。
func _on_drag_move():
	pass

## 默认执行 OffsetArrayView3D 排序逻辑。
func _on_drag_ended():
	if not drag_container:
		return
	var new_index: int = _calculate_sort_index()
	if new_index != -1:
		_apply_sort(new_index)

## 子类可在此重置额外状态。
func _on_drag_cancelled():
	pass

## ----------------------------------------------------…

## 返回 -1 表示位置未变化。
func _calculate_sort_index() -> int:
	var local_pos: Vector3 = drag_container.to_local(drag_world_position)
	var views: Array = drag_container.views
	var current_index: int = views.find(self)
	if current_index < 0:
		return -1

	var new_index: int = current_index

	# OffsetArrayView3D 可提供精确的排列方向与间距，普通 SlotArrayView3D 使用默认阈值
	var offset_vec: Vector3 = drag_container.offset if drag_container is OffsetArrayView3D else Vector3.ZERO
	var is_vertical: bool = abs(offset_vec.y) > abs(offset_vec.x)
	var half_spacing_x: float = abs(offset_vec.x) * drag_snap_threshold_ratio if offset_vec.x != 0 else 0.5
	var half_spacing_y: float = abs(offset_vec.y) * drag_snap_threshold_ratio if offset_vec.y != 0 else 0.5

	for i in range(views.size()):
		if i == current_index:
			continue
		var other_view: Node3D = views[i]
		if not is_instance_valid(other_view):
			continue
		var view_local_pos: Vector3 = drag_container.to_local(other_view.global_position)
		var delta: Vector3 = local_pos - view_local_pos
		if not is_vertical:
			if delta.x > half_spacing_x:
				new_index = max(new_index, i + 1)
			elif delta.x < -half_spacing_x:
				new_index = min(new_index, i)
		else:
			if delta.y > half_spacing_y:
				new_index = max(new_index, i + 1)
			elif delta.y < -half_spacing_y:
				new_index = min(new_index, i)

	return new_index if new_index != current_index else -1

func _apply_sort(new_index: int):
	var views: Array = drag_container.views
	var current_index: int = views.find(self)
	if current_index < 0:
		return
	if not drag_container.data or current_index >= drag_container.data.size():
		return

	var dragged_item = drag_container.data[current_index]
	drag_container.data.remove_at(current_index)
	new_index = clampi(new_index, 0, drag_container.data.size())
	drag_container.data.insert(new_index, dragged_item)

	## 必须走容器的 resync_views：它按 data 重新对齐**所有**槽位（views[i] ↔ data[i]）。
	drag_container.resync_views()
