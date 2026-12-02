class_name NetClock extends RefCounted

## 固定步长逻辑时钟: 把"真实时间"换算成"确定的 tick 序号"。
##
## 为什么不能用 ECSTick 的 _process(delta) 直接驱动联机:
##   变步长下, 同样的输入在不同帧率/不同机器上会算出不同结果;
##   而且服务端与客户端的 tick 无法对齐, 预测与和解就无从谈起。
##
## 这里只负责"该跑第几 tick", 不碰游戏逻辑 —— 由 NetServer/NetClient 各自驱动。

var tick_rate: float = NetProtocol.TICK_RATE
var _accum: float = 0.0
## 已推进到的 tick(逻辑时间轴上的当前位置)
var current_tick: int = 0
## 累计被丢弃的补步(用于诊断"卡了多远")
var dropped_catchup: int = 0
## 真实时间累计(秒), 用于延迟统计
var elapsed: float = 0.0
## 时间缩放: 1.0 = 正常; 客户端可微调以对齐服务端(0.98~1.02)
var time_scale: float = 1.0
## 单次 advance 最多补几个 tick
var max_catchup: int = NetProtocol.MAX_CATCHUP_TICKS


func _init(p_tick_rate: float = -1.0) -> void:
	if p_tick_rate > 0.0:
		tick_rate = p_tick_rate


## 喂入一帧真实时间, 返回本帧应当执行的 tick 数(0..max_catchup)。
## 调用方按返回值循环执行 fixed_step(), 保证逻辑步长恒为 1/tick_rate。
func advance(delta: float) -> int:
	elapsed += delta
	_accum += delta * clampf(time_scale, 0.5, 2.0)
	var step := 1.0 / tick_rate
	var steps := 0
	while _accum >= step:
		_accum -= step
		steps += 1
		if steps >= max_catchup:
			# 落后太多: 丢弃剩余累积时间, 宁可让逻辑时间"跳一下"也不追帧雪崩
			var leftover := int(_accum / step)
			if leftover > 0:
				dropped_catchup += leftover
				_accum = fmod(_accum, step)
			break
	return steps


## 前进一个逻辑 tick(由调用方在 advance 返回的步数里逐个调用)
func fixed_step() -> int:
	current_tick += 1
	return current_tick


## 直接对齐到某个 tick(加入房间/强制重同步时用)
func set_tick(t: int) -> void:
	current_tick = t
	_accum = 0.0


## 当前累积但还没凑够一个 tick 的时间所占比例(0..1), 供渲染插值使用
func get_alpha() -> float:
	return clampf(_accum * tick_rate, 0.0, 1.0)


## 把逻辑时钟**平滑地**收敛到目标 tick, 靠调 time_scale 而不是直接 set_tick。
##
## 为什么需要它: 客户端只在 WELCOME 时对齐一次, 之后两个进程各按自己的帧率推进。
## 60Hz 与实际帧率之间那点差异会持续累积 —— 实测跑几分钟后客户端就超前服务端 348 tick,
## 待确认输入堆到 121 个, HUD 显示"预测滞后 120 tick"。这不是网络问题, 是时钟漂移。
##
## 策略(两条路径, 都必须有界):
##   · 小偏差: 调 time_scale 让它慢慢追上(玩家察觉不到);
##   · 大偏差: 直接跳。已经差出几秒了, 再慢慢追等于一直玩"几秒前"的世界。
## 绝不倒退 current_tick —— 那会让已预测的状态凭空回退, 表现为角色瞬移。
func steer_to(target_tick: int, max_scale_delta := 0.05) -> void:
	var diff := target_tick - current_tick
	var abs_diff := absi(diff)
	if abs_diff > 30:
		# 差太远了: 直接对齐。此时"平滑"已经没有意义, 追上去才是对的。
		set_tick(target_tick)
		time_scale = 1.0
		return
	if abs_diff <= 1:
		# 已经在容差内: 恢复正常速度, 避免长期偏离 1.0 导致节奏异常。
		time_scale = 1.0
		return
	# 落后(diff>0)要加速, 超前(diff<0)要减速; 幅度与偏差成正比, 但有上限。
	var want := 1.0 + clampf(float(diff) * 0.02, -max_scale_delta, max_scale_delta)
	time_scale = want


## tick 差换算成秒
func ticks_to_seconds(ticks: int) -> float:
	return float(ticks) / tick_rate


func reset() -> void:
	_accum = 0.0
	current_tick = 0
	dropped_catchup = 0
	elapsed = 0.0
	time_scale = 1.0
