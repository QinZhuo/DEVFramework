## 通用 3D 拖拽视图基类，提供完整的拖拽生命周期管理。
class_name DragView3D extends ButtonView3D

## 希望拖拽时产生缩放动画的节点，为空则使用自身
@export var drag_visual_node: Node3D

## 拖拽时沿相机前方的 Z 偏移量，避免与其它物体重叠
@export var drag_z_offset: float = -0.04

## 拾起时的目标缩放比例
@export var drag_pickup_scale: float = 1.1

## 归位动画时长（秒）
@export var drag_return_duration: float = 0.2

## 拖拽排序吸附阈值比例（与相邻项间距的比例，超过此比例才触发换位）
@export var drag_snap_threshold_ratio: float = 0.1

## 拖拽时物品被"拿到"相机前的固定距离（世界单位）。0 = 关闭。
## 展示架上的物品离相机很远，只沿视线微移 0.04 时会被台面上更近的物件（挡板、卡座、返回键面板）
## 直接盖住，看上去就是嵌进了模型里（穿模）。这里把物品沿视线拉到相机前这么近，
## 便一定渲染在所有场景物件之前。
@export var drag_hold_distance: float = 1.5

## 拖拽时物品在屏幕上的放大倍数（相对它原位时的大小，1 = 保持原样）。
## 拉近本身不改变屏幕大小（会按距离同比缩小以补偿），想让远处的小物件（展示架上的装备）
## 拖起来也看得清，就把它调大 —— 沿带的售价显示是它的子节点，会一起变大。
@export var drag_hold_enlarge: float = 1.0

## 拖拽时物品在屏幕上至少占视口高度的多少（0 = 关闭）。只放大不缩小：
## 各项模型/槽位大小不一，按"目标屏幕高度"兜底，小东西拖起来才不会看不清。
## 与 `drag_hold_enlarge` 取较大者，带的售价显示同样跟着变大。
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
## 拖拽的"逻辑位置"：始终在拾起深度的拖拽平面上（出售区判定、排序判定都用它）。
## 实际渲染位置由 `_apply_drag_hold()` 沿视线拉到相机前，两者分离 ⇒ 拖拽手感/判定完全不变。
var drag_world_position: Vector3 = Vector3.ZERO
## 相机距离补偿：拉近多少倍就把自身缩小多少倍，屏幕上的大小因此不变
var _drag_hold_scale: float = 1.0
var _drag_hold_length: float = 0.0
## 拖拽前的根节点缩放（补偿以它为基准，归位时恢复成它，而不是写死 1）
var _drag_base_scale: Vector3 = Vector3.ONE
## 拖拽容器（SlotArrayView3D 及其子类）用于排序时重新排列数据
var drag_container: SlotArrayView3D = null
## 起手/归位动画: 连点或快速连拖时不杀旧 tween, 两个动画会互相拉扯到各自终点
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

## 开始拖拽：保存起始位置，创建拖拽平面，计算偏移，播放拾起动画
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

	# 沿相机前方微移，避免与其它物品重叠
	drag_world_position = drag_start_global_pos + camera_forward * drag_z_offset

	# 创建与相机前方垂直的拖拽平面（逻辑平面，深度停在拾起处，判定手感不变）
	drag_plane = Plane(camera_forward, drag_world_position)
	_prepare_drag_hold(camera, camera_forward)

	# 计算鼠标位置与物体位置的初始偏移
	var mouse_pos: Vector2 = get_viewport().get_mouse_position()
	var ray_origin: Vector3 = camera.project_ray_origin(mouse_pos)
	var ray_dir: Vector3 = camera.project_ray_normal(mouse_pos)
	var intersection: Variant = drag_plane.intersects_ray(ray_origin, ray_dir)
	drag_offset = drag_world_position - intersection if intersection else Vector3.ZERO

	_apply_drag_hold()

	# 拾起动画
	_play_pickup_animation()

	drag_started.emit()
	_on_drag_started()

## 拖拽过程：射线与平面求交，更新全局位置，限制只能水平移动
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
		# 只保留水平分量，禁止向上拖出平面
		var horizontal_offset: Vector3 = new_position - drag_start_global_pos
		var horizontal_projection: Vector3 = horizontal_offset - horizontal_offset.dot(up_dir) * up_dir
		new_position = drag_start_global_pos + horizontal_projection

	drag_world_position = new_position
	_apply_drag_hold()
	_on_drag_move()

## 结束拖拽：通知子类处理下落逻辑，然后归位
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

## 取消拖拽（右键）：回到起始位置并归位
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

## 播放拾起缩放动画
func _play_pickup_animation():
	var target: Node3D = _get_drag_visual_node()
	if not target or is_zero_approx(drag_pickup_scale - 1.0):
		return
	if _scale_tween != null and _scale_tween.is_valid():
		_scale_tween.kill()
	_scale_tween = create_tween()
	_scale_tween.set_ease(Tween.EASE_OUT).set_trans(Tween.TRANS_BACK)
	## 视觉节点就是自己时，缩放上已经挂了相机距离补偿，拾起倍率要乘在它上面
	var base: Vector3 = _drag_base_scale * _drag_hold_scale if target == self else Vector3.ONE
	_scale_tween.tween_property(target, "scale", base * drag_pickup_scale, drag_return_duration * 0.75)

## 播放归位位置动画（回到插槽本地原点）
func _restore_position():
	if _pos_tween != null and _pos_tween.is_valid():
		_pos_tween.kill()
	_pos_tween = create_tween()
	_pos_tween.set_ease(Tween.EASE_OUT).set_trans(Tween.TRANS_BACK)
	_pos_tween.tween_property(self, "position", _get_rest_position(), drag_return_duration)

## 播放恢复缩放动画（视觉节点与相机距离补偿一起收回）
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

## 预计算拖拽的渲染距离与缩放补偿：物品离相机太远时会被台面上更近的物件盖住（穿模），
## 这里记下「拉多近（_drag_hold_length）」与「缩放多少（_drag_hold_scale）」。
## 距离补偿默认把屏幕大小还原成原位大小，`drag_hold_enlarge` 再在这个基础上放大。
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

## 视觉节点当前在屏幕上的高度（像素）：把各网格 AABB 的角点投到相机平面上量。
## 拍照式地量"现在多大"，才能反算"要放大几倍才够目标高度"。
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

## 把物品沿视线拉到相机前固定距离渲染（逻辑位置 drag_world_position 不变）：
## 投影射线不变 ⇒ 屏幕位置不变；缩放同比补偿 ⇒ 视觉大小不变。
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

## 统一重置拖拽状态（子类处理完自身逻辑后可主动调用以跳过基类清理）
func _cleanup_drag_state():
	PointerTool.end_drag()
	drag_offset = Vector3.ZERO
	drag_start_global_pos = Vector3.ZERO
	drag_container = null

## ---------------------------------------------------- 可重写的虚方法

## 返回拖拽视觉节点（用于缩放动画），默认返回 drag_visual_node 或 self
func _get_drag_visual_node() -> Node3D:
	if drag_visual_node:
		return drag_visual_node
	return self

## 返回归位时的目标本地位置，默认 (0, 0, 0)
func _get_rest_position() -> Vector3:
	return Vector3.ZERO

## 是否允许拖拽 —— 子类重写以实现权限控制（如仅特定状态/角色可拖）
func _can_drag() -> bool:
	return true

## 拖拽开始回调 —— 自动发现父级 SlotArrayView3D（或其子类）容器
func _on_drag_started():
	drag_container = null
	var p: Node = get_parent()
	if p and p.get_parent() is SlotArrayView3D:
		drag_container = p.get_parent()

## 拖拽移动回调 —— 每帧调用，子类可在此检测碰撞区域等
func _on_drag_move():
	pass

## 拖拽结束回调 —— 默认执行 OffsetArrayView3D 排序逻辑
func _on_drag_ended():
	if not drag_container:
		return
	var new_index: int = _calculate_sort_index()
	if new_index != -1:
		_apply_sort(new_index)

## 拖拽取消回调 —— 子类可在此重置额外状态
func _on_drag_cancelled():
	pass

## ----------------------------------------------------…

## 计算拖拽后的排序索引，返回 -1 表示位置未变化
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
			# 水平排列：delta.x > 0 表示当前物品在目标物品右侧
			if delta.x > half_spacing_x:
				new_index = max(new_index, i + 1)
			elif delta.x < -half_spacing_x:
				new_index = min(new_index, i)
		else:
			# 垂直排列：delta.y > 0 表示当前物品在目标物品下方
			if delta.y > half_spacing_y:
				new_index = max(new_index, i + 1)
			elif delta.y < -half_spacing_y:
				new_index = min(new_index, i)

	return new_index if new_index != current_index else -1

## 执行数组排序：移动 data 中的元素，并交给容器按 data 重新对齐槽位视图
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
