class_name ECSSystem
extends RefCounted


## 大者先跑, 同优先级按注册顺序。
var priority: int = 0

var enabled: bool = true

## 频率控制(对齐 Flecs interval/rate、Bevy FixedUpdate)。
var interval: float = 0.0
var rate: int = 1
var fixed_step: float = 0.0

var _t_acc := 0.0     # interval 时间累积
var _frame_n := 0     # rate 帧计数
var _fix_acc := 0.0   # fixed_step 时间累积
var _frame_delta := -1.0  # 本帧系统应运行的 delta(-1 = 本帧不运行), ECSWorld 调度前设置


## 日志/调试用。
func get_system_name() -> String:
	var s: Script = get_script()
	return s.get_global_name() if s != null else "?"


## 频率调度(主线程, ECSWorld.tick 开头对每个系统调用一次)。
func _schedule(delta: float) -> float:
	if not enabled:
		_frame_delta = -1.0
		return -1.0
	if fixed_step > 0.0:
		_fix_acc += delta
		if _fix_acc < fixed_step:
			_frame_delta = -1.0
			return -1.0
		_fix_acc -= fixed_step
		_frame_delta = fixed_step
		return fixed_step
	if interval > 0.0:
		_t_acc += delta
		if _t_acc < interval:
			_frame_delta = -1.0
			return -1.0
		_t_acc -= interval
		_frame_delta = delta
		return delta
	_frame_n += 1
	# rate<=0 是"每帧都跑"的常见误写: 直接取模会除零, 每帧抛错并中断本系统调度。
	if _frame_n % maxi(rate, 1) != 0:
		_frame_delta = -1.0
		return -1.0
	_frame_delta = delta
	return delta


## 用于自动注册与查询。
func required_components() -> Array[Script]:
	return []


## 只读组件, 用于依赖图自动推断。
func read_components() -> Array[Script]:
	return required_components()


## 可写组件, 用于依赖图自动推断。
func write_components() -> Array[Script]:
	return []


func _run(_ctx: ECSSystemContext, _delta: float) -> void:
	pass


## 注册后调用一次; 需要世界引用时在此保存。
func _on_registered(_world: ECSWorld) -> void:
	pass


## 并行前提(必须全部满足, 否则覆写返回 false): 不访问场景树/节点/渲染等主线程独占资源;
## 不依赖帧内其他系统产生的瞬时状态; read_components/write_components 已准确声明全部组件。
func can_run_parallel() -> bool:
	return true
