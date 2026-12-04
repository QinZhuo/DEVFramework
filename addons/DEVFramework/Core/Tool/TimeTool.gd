@tool
## 时间缩放工具 — 基于 ModifierValue(×100)管理 Engine.time_scale。
## ⚠ 改 time_scale 的同时抬高物理 tick 频率, 使每 tick 的 game delta 不变。
class_name TimeTool

## = Godot 默认值。
const MIN_STEPS_PER_FRAME := 8

static var _mv: ModifierValue = null
static var _paused: bool = false
## 离散切换, 参与物理频率放大。
static var _rate_scale := 1.0


static func _ensure() -> void:
	if _mv != null:
		return
	_mv = ModifierValue.new()
	_mv.base_value = 100
	_mv.value_changed.connect(func(_m): _apply(_mv.value / 100.0))
	# 关掉物理时钟对真实时间的追赶/平滑: 默认值会按帧率抖动调整每帧物理步数,
	# 确定性场景下同样的时间片在不同帧率会跑出不同步数。
	if "physics_jitter_fix" in Engine:
		Engine.set("physics_jitter_fix", 0.0)


## 取项目设置, 不写死常量。
static func base_ticks() -> int:
	return int(ProjectSettings.get_setting("physics/common/physics_ticks_per_second", 60))


## time_scale 照常, 物理频率按**档位**同乘。
static func _apply(scale: float) -> void:
	if not is_equal_approx(Engine.time_scale, scale):
		Engine.time_scale = scale
	var ticks := roundi(base_ticks() * maxf(get_base_speed() * _rate_scale, 1.0))
	if Engine.physics_ticks_per_second != ticks:
		Engine.physics_ticks_per_second = ticks
	# 每帧物理步上限必须同乘: 否则低帧率下会变慢/漂移。
	var steps := maxi(MIN_STEPS_PER_FRAME * 2, ticks / 5)
	if Engine.max_physics_steps_per_frame != steps:
		Engine.max_physics_steps_per_frame = steps


## 进战 / 切倍速时设一次; 只有它参与物理频率放大。
static func set_rate_scale(scale: float) -> void:
	_ensure()
	_rate_scale = maxf(scale, 0.0)
	_apply(_mv.value / 100.0)


## 切场景 / 回标题: 暂停、慢放、动态倍速一并清掉。
static func reset() -> void:
	_mv = null
	_paused = false
	_rate_scale = 1.0
	Engine.time_scale = 1.0
	Engine.physics_ticks_per_second = base_ticks()
	Engine.max_physics_steps_per_frame = int(
			ProjectSettings.get_setting("physics/common/max_physics_steps_per_frame", MIN_STEPS_PER_FRAME))


# ── 基础速度（用户设置） ──

static func set_base_speed(speed: float) -> void:
	_ensure()
	_mv.base_value = roundi(speed * 100)


static func get_base_speed() -> float:
	return _mv.base_value / 100.0 if _mv else 1.0


static func get_current_scale() -> float:
	return _mv.value / 100.0 if _mv else 1.0


# ── 修改器管理 ──

## key 唯一; scale=1.0 等价于移除。
static func set_modifier(key: String, scale: float) -> void:
	_ensure()
	_mv.remove_modifiers(key)
	var pct := roundi(scale * 100)
	if pct != 100:
		_mv.add_modifier(Modifier.new(key, pct, Modifier.Mode.PERCENT))


static func remove_modifier(key: String) -> void:
	if _mv == null:
		return
	_mv.remove_modifiers(key)


## 保留 base 速度。
static func clear() -> void:
	if _mv == null:
		return
	_mv.clear_modifiers()
	_paused = false


# ── 暂停 ──

static func pause() -> void:
	if _paused:
		return
	set_modifier("pause", 0.0)
	_paused = true


static func resume() -> void:
	if not _paused:
		return
	remove_modifier("pause")
	_paused = false


static func is_paused() -> bool:
	return _paused
