class_name GameTimer extends RefCounted

## 可被外部推进的轻量计时器(由宿主物理 tick 驱动 ⇒ 基准是物理 tick, 与帧率无关)。

signal timeout(not_stop: bool)

var time: float
var cur_time := 0.0
## 幂等: 防止重复派发。
var emitted := false
## 供 stop() 复用, 保证"取消"与"到期"落在同一个顺序里。
var _order := 0

func _init(init_time := 0.0):
	time = init_time

func advance(delta: float, order_key := 0) -> void:
	_order = order_key
	if emitted or cur_time >= time:
		return
	cur_time += delta
	if cur_time >= time:
		emitted = true
		TickTool.defer(order_key, _emit_true)

## 未到期才生效; 同样进队列, 让"取消"落在同一个顺序里。
func stop() -> void:
	if emitted or cur_time >= time:
		return
	emitted = true
	TickTool.defer(_order, _emit_false)

func _emit_true() -> void:
	timeout.emit(true)

func _emit_false() -> void:
	timeout.emit(false)
