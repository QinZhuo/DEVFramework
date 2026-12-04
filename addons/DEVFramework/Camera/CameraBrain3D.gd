@tool
## 相机大脑: 场景中唯一的真实相机, 每帧跟随当前生效的 [VirtualCamera3D], 切换机位时平滑混合。
class_name CameraBrain3D extends Camera3D

## from 可能为 null。
signal blend_started(from: VirtualCamera3D, to: VirtualCamera3D)
signal blend_finished(vcam: VirtualCamera3D)

## 最后进入场景树者。
static var main: CameraBrain3D

## 机位未指定时的默认时长(秒)。
@export_range(0, 5, 0.05, "or_greater") var default_blend_time: float = 1.0
## 非混合期的跟随平滑(秒), 0 = 严格贴住机位。
@export_range(0, 2, 0.01, "or_greater") var tracking_damping: float = 0.0
## true = 慢动作/暂停时相机仍按真实时间过渡。
@export var ignore_time_scale: bool = true
## 关闭则从场景中摆放的姿态混合过去。
@export var snap_on_ready: bool = true

@export_group("混合轨迹")
## 留空时优先用机位行为的瞄准点, 都没有则退化为直线。
@export var blend_pivot: Node3D
## 按 from/to 机位名匹配(留空 = 通配), 命中即覆盖机位自身配置。见 CameraBlendDef。
@export var blends: Array[CameraBlendDef] = []

@export_group("叠加偏移")
## 相机本地空间: 常态特效写这里, 不会被机位混合覆盖。
@export var position_offset: Vector3 = Vector3.ZERO
## 相机本地空间, 角度: 鼠标跟随等写这里。
@export var rotation_offset: Vector3 = Vector3.ZERO

## 不含叠加偏移。
var _pose: Transform3D = Transform3D.IDENTITY
var _pose_fov: float = 75.0
## 运行期改 Brain.fov 会被自动同步。
var _base_fov: float = 75.0
## 用于识别外部改动。
var _applied_fov: float = 75.0
var _current: VirtualCamera3D = null
var _blend_from: Transform3D = Transform3D.IDENTITY
var _blend_from_fov: float = 75.0
var _blend_pivot: Variant = null
var _blend_style: CameraTool.BlendStyle = CameraTool.BlendStyle.LINEAR
var _blend_time: float = 0.0
var _blend_elapsed: float = 0.0
var _blend_trans: Tween.TransitionType = Tween.TRANS_CUBIC
var _blend_ease: Tween.EaseType = Tween.EASE_IN_OUT
var _dirty: bool = true
## 硬暂停时 delta 被缩成 0, 只能靠它还原真实步长。
var _last_usec: int = 0
## 免得一次卡顿把过渡一步跳完。
const MAX_REAL_STEP := 0.25

func _enter_tree() -> void:
	main = self
	# 进场时对齐全局保持基准轴(规则见 DisplayTool)。
	if not Engine.is_editor_hint():
		DisplayTool.apply_to_window(get_window(), self)

func _exit_tree() -> void:
	if main == self:
		main = null

func _ready() -> void:
	_base_fov = fov
	_pose_fov = fov
	_applied_fov = fov
	_pose = global_transform.orthonormalized()
	set_process(not Engine.is_editor_hint())
	if Engine.is_editor_hint():
		return
	# 冲击是静态全局状态: 新场景接管时清掉残留, 免得开场就抖。
	CameraTool.clear_impulses()
	# 名字写错只会静默不命中, 故延迟一帧(等场景树就绪)校验一次并警告。
	if not blends.is_empty():
		_validate_blend_names.call_deferred()
	if snap_on_ready:
		snap_to_current()

func _process(delta: float) -> void:
	if Engine.is_editor_hint():
		return
	update_camera(delta)

# ── 对外 API ──

func _step(delta: float) -> float:
	var now := Time.get_ticks_usec()
	var real := float(now - _last_usec) / 1_000_000.0 if _last_usec > 0 else delta
	_last_usec = now
	if not ignore_time_scale:
		return delta
	if Engine.time_scale > 0.0:
		return delta / Engine.time_scale
	return clampf(real, 0.0, MAX_REAL_STEP)

func update_camera(delta: float) -> void:
	CameraTool._advance_round_robin()
	_sync_base_fov()
	if _dirty or VirtualCamera3D.current != _current:
		_solve(false)
	var vcam := _current
	# 没有机位时不接管相机, 交回场景控制。
	if vcam == null or not is_instance_valid(vcam):
		return
	var step := _step(delta)
	var target := vcam.get_pose()
	var target_fov := vcam.lens_fov if vcam.lens_fov > 0.0 else _base_fov
	if _blend_elapsed < _blend_time:
		_blend_elapsed = minf(_blend_elapsed + step, _blend_time)
		var weight: float = Tween.interpolate_value(0.0, 1.0, _blend_elapsed, _blend_time, _blend_trans, _blend_ease)
		_pose = CameraTool.interpolate_transform(_blend_from, target, _blend_pivot, weight, _blend_style)
		_pose_fov = lerpf(_blend_from_fov, target_fov, weight)
		if _blend_elapsed >= _blend_time:
			blend_finished.emit(vcam)
	else:
		var weight := CameraTool.damp_weight(tracking_damping, step)
		_pose = target if weight >= 1.0 else _pose.interpolate_with(target, weight)
		_pose_fov = target_fov if weight >= 1.0 else lerpf(_pose_fov, target_fov, weight)
	_apply()

func snap_to_current() -> void:
	_solve(true)
	var vcam := _current
	if vcam != null and is_instance_valid(vcam):
		_pose = vcam.get_pose()
		_pose_fov = vcam.lens_fov if vcam.lens_fov > 0.0 else _base_fov
	_blend_time = 0.0
	_blend_elapsed = 0.0
	_apply()

## 机位激活/优先级变化时由机位调用, 下一帧生效。
func refresh() -> void:
	_dirty = true

func is_blending() -> bool:
	return _blend_elapsed < _blend_time

func get_current_camera() -> VirtualCamera3D:
	return _current

# ── 内部 ──

func _solve(instant: bool) -> void:
	_dirty = false
	var next := VirtualCamera3D.current
	# 机位可能在竞争中被释放而 current 还指着它: 先归一成 null, 否则 _set_current 会炸。
	if next != null and not is_instance_valid(next):
		next = null
	if next == _current:
		# 竞争关系没变: 消化掉残留的一次性过渡时长。
		if next != null and is_instance_valid(next):
			next.consume_blend_time()
		return
	var prev := _current
	_current = next
	if prev != null and is_instance_valid(prev):
		prev._set_current(false)
	if next == null:
		return
	next._set_current(true)
	# 冷机位先按当前目标对齐, 避免从旧姿态飘过来。
	next.snap_pose()
	var time := next.consume_blend_time()
	var blend_trans := next.blend_trans
	var blend_ease := next.blend_ease
	var blend_style := next.blend_style
	var rule := _match_blend(prev, next)
	if rule != null:
		# 命中即覆盖曲线与轨迹; 时长仅在 >= 0 时覆盖。
		if rule.time >= 0.0:
			time = rule.time
		blend_trans = rule.trans
		blend_ease = rule.ease
		blend_style = rule.style
	if time < 0.0:
		time = default_blend_time
	if instant or (prev == null and snap_on_ready):
		time = 0.0
	_blend_from = _pose
	_blend_from_fov = _pose_fov
	_blend_pivot = _resolve_pivot(next)
	_blend_style = blend_style
	_blend_time = maxf(time, 0.0)
	_blend_elapsed = 0.0
	_blend_trans = blend_trans
	_blend_ease = blend_ease
	blend_started.emit(prev, next)
	if _blend_time <= 0.0:
		_pose = next.get_pose()
		_pose_fov = next.lens_fov if next.lens_fov > 0.0 else _base_fov
		blend_finished.emit(next)

## 优先机位行为的瞄准点, 其次 blend_pivot; 都没有则返回 null(退化为直线)。
func _resolve_pivot(vcam: VirtualCamera3D) -> Variant:
	var point: Variant = vcam.get_aim_point()
	if point != null:
		return point
	if blend_pivot != null and is_instance_valid(blend_pivot):
		return blend_pivot.global_position
	return null

## 名字写错只会静默不命中, 很难排查, 所以启动时校验一次。
func _validate_blend_names() -> void:
	var scene := get_tree().current_scene if get_tree() != null else null
	if scene == null:
		return
	var names := {}
	if scene is VirtualCamera3D:
		names[scene.name] = true
	for node: Node in scene.find_children("*", "VirtualCamera3D", true, false):
		names[node.name] = true
	for rule: CameraBlendDef in blends:
		if rule == null:
			continue
		for key: StringName in [&"from", &"to"]:
			var target: StringName = rule.get(key)
			if target != &"" and not names.has(target):
				LogTool.warn("相机", "过渡规则引用的机位名 [%s] 在场景中不存在(规则 from=%s to=%s); 若机位为运行时动态创建可忽略" % [target, rule.from, rule.to])

## 取最精确的规则(见 CameraBlendDef.match_score)。
func _match_blend(from: VirtualCamera3D, to: VirtualCamera3D) -> CameraBlendDef:
	if blends.is_empty():
		return null
	var from_name: StringName = from.name if from != null and is_instance_valid(from) else &""
	var to_name: StringName = to.name
	var best: CameraBlendDef = null
	var best_score := -1
	for rule: CameraBlendDef in blends:
		if rule == null:
			continue
		var score := rule.match_score(from_name, to_name)
		if score > best_score:
			best_score = score
			best = rule
	return best

func _apply() -> void:
	var t := _pose * Transform3D(Basis.from_euler(rotation_offset * (PI / 180.0)), position_offset)
	var impulse: Dictionary = CameraTool.sample_impulse(t.origin)
	var impulse_position: Vector3 = impulse.get("position", Vector3.ZERO)
	var impulse_rotation: Vector3 = impulse.get("rotation", Vector3.ZERO)
	if impulse_position != Vector3.ZERO:
		t.origin += impulse_position
	if impulse_rotation != Vector3.ZERO:
		t.basis = Basis.from_euler(impulse_rotation) * t.basis
	global_transform = t
	fov = _pose_fov
	_applied_fov = _pose_fov

## 外部直接改 fov 时把新值认作基础 fov。
func _sync_base_fov() -> void:
	if absf(fov - _applied_fov) > 0.0001:
		_base_fov = fov
