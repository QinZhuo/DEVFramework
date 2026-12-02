class_name NetProtocol extends RefCounted

## 线格式与常量(服务端/客户端/测试共用一份, 改这里就是改协议)。
##
## 包结构: [u8 msg][u16 seq 或 payload] ...  统一用小端。
## 所有 tick 都是 s64(用 VarInt 压缩), 所有 id 都是 u16 —— 4~10 人场景下够用。

## 协议版本: 两端不一致直接拒绝握手(避免"能连上但字段错位"的诡异 bug)
const VERSION := 1

## 逻辑 tick 频率。60 是动作类的手感下限, 也是带宽上限的合理点。
const TICK_RATE := 60
const TICK_DELTA := 1.0 / 60.0
## 单个 tick 允许的最大补步数(卡顿后不要一次性追几百帧, 那会雪崩)
const MAX_CATCHUP_TICKS := 8

## 消息类型(客户端 -> 服务端)
const MSG_HELLO := 1            ## 握手: 协议版本 + 玩家名
const MSG_WELCOME := 2          ## 握手应答: 分配的 player_id + 初始 tick
const MSG_REJECT := 3           ## 握手拒绝: 原因码
const MSG_INPUT := 4            ## 输入帧: tick + 位压缩输入

## 消息类型(服务端 -> 客户端)
const MSG_SNAPSHOT := 10        ## 快照: 基于 acked 帧的差分(或关键帧全量)
const MSG_EVENT := 11           ## 可靠事件(生成/销毁/击杀播报这类必须到达的)
const MSG_PING := 12            ## 心跳/延迟探测
const MSG_PONG := 13

## 事件子类型(装在 MSG_EVENT 里, 走可靠通道)
## 为什么生命周期必须可靠: 差分包丢了下一帧会补上, 但"某个实体没了"丢一次,
## 客户端就会永远留一个幽灵实体 —— 子弹打出去不消失就是这么来的。
const EVT_SPAWN := 1            ## 实体生成: net_id + 完整初始字段
const EVT_DESPAWN := 2          ## 实体销毁: net_id
const EVT_CUSTOM := 3           ## 业务事件(击杀/得分/拾取), 载荷由上层定义

## 拒绝原因
const REJECT_VERSION := 1
const REJECT_FULL := 2
const REJECT_REFUSED := 3

## 通道划分(ENet 多通道: 不同通道的可靠性和队头阻塞互不影响)
const CHANNEL_CONTROL := 0      ## 握手/心跳: 可靠有序
const CHANNEL_STATE := 1        ## 快照: 不可靠无序(旧帧没到就丢掉, 别等)
const CHANNEL_EVENT := 2        ## 事件: 可靠有序
const CHANNEL_COUNT := 3

## 输入位布局(32 bit 全用满, 一帧一个 u32)
const INPUT_FORWARD := 1 << 0
const INPUT_BACK := 1 << 1
const INPUT_LEFT := 1 << 2
const INPUT_RIGHT := 1 << 3
const INPUT_JUMP := 1 << 4
const INPUT_SPRINT := 1 << 5
const INPUT_ACTION := 1 << 6     ## 主操作(射击/交互)
const INPUT_ALT := 1 << 7        ## 次操作
## 8..15: 视角/朝向, 用量化值(0..255 映射到 0..2π)
const INPUT_AIM_SHIFT := 8
const INPUT_AIM_MASK := 0xFF
## 16..23: 移动轴 X 的量化值; 24..31: 移动轴 Y。
## 数字键位图(forward/back/left/right)只能表达"满速朝某方向",
## 摇杆/手柄需要连续量 —— 这 16 bit 就是给它留的。
## 编码: 有符号 -1..1 映射到 0..255(0x80 = 正中)。
const INPUT_AXIS_X_SHIFT := 16
const INPUT_AXIS_Y_SHIFT := 24
## 轴量化: -1..1 映射到 0..255。1/127 ≈ 0.008, 对移动手感的精度远够。
static func encode_axis(v: float) -> int:
	return clampi(int(round((clampf(v, -1.0, 1.0) * 0.5 + 0.5) * 255.0)), 0, 255)


## 解码必须让 encode_axis(0.0)=128 精确还原成 0.0 —— 否则"没有输入"会解出 0.0039,
## 累积到移动上就是角色自己在缓慢漂移。故用 (b-128)/127 而不是 b/255*2-1。
static func decode_axis(b: int) -> float:
	return clampf(float(clampi(b, 0, 255) - 128) / 127.0, -1.0, 1.0)

## 快照标志
const SNAP_KEYFRAME := 1 << 0    ## 全量关键帧(新客户端加入、或 acked 基线丢失)
const SNAP_HAS_EVENTS := 1 << 1

## 服务端保留的历史 tick 数(用于回溯命中判定与丢包重传补偿)
const HISTORY_TICKS := 120

## 客户端缓存的快照数(插值缓冲 + 和解基线)
const CLIENT_SNAPSHOT_BUFFER := 64

## 输入冗余: 每个输入包额外携带多少个历史 tick 的输入。
## 为什么不靠"丢了就丢了": 服务端对缺失 tick 只能用 last_input 顶替, 玩家会感到卡顿。
## 冗余 3 个意味着连续丢 3 个包才真正丢一次操作(20% 丢包下约 0.8%),
## 代价只是每包多约 9 字节。
const INPUT_REDUNDANCY := 3

## 位置量化: 世界坐标在 [0, WORLD_QUANT_RANGE] 内映射到 16 bit。
##
## 为什么值得: Vector2 原样传是 2×float32 = 8 字节/实体/帧, 量化后 2×uint16 = 4 字节,
## 直接砍一半。1 米 = 100 单位时, 65535 / 1280 像素 ≈ 51 单位/格 —— 对 1280×720 的
## 竞技场来说分辨率是 1280/65535 ≈ 0.02 像素, 远超人眼需要。
##
## 超出范围的值会被钳到边界(而不是溢出成噪音)。若你的世界大于这个范围,
## 调大 WORLD_QUANT_RANGE, 或用 NetSchema.register_ex() 给字段单独指定量程。
const WORLD_QUANT_RANGE := 4096.0

## acked 基线最多容忍"落后多少 tick 就放弃差分改发关键帧"。
## 太小会频繁发关键帧浪费带宽, 太大会让差分行号错位。
const MAX_DIFF_AGE_TICKS := 30

## 单包字节上限(超过要分片; 目前直接截断并告警, 由 NetConfig 调)
const MAX_PACKET_BYTES := 1200


## 量化角度 -> 字节
static func encode_angle(radians: float) -> int:
	var turns := fposmod(radians, TAU) / TAU
	return int(round(turns * 255.0)) & 0xFF


## 字节 -> 量化角度
static func decode_angle(byte: int) -> float:
	return (float(byte & 0xFF) / 255.0) * TAU


## 把输入字典压成 u32 位图
static func pack_input(inp: Dictionary) -> int:
	var bits := 0
	if bool(inp.get("forward", false)): bits |= INPUT_FORWARD
	if bool(inp.get("back", false)): bits |= INPUT_BACK
	if bool(inp.get("left", false)): bits |= INPUT_LEFT
	if bool(inp.get("right", false)): bits |= INPUT_RIGHT
	if bool(inp.get("jump", false)): bits |= INPUT_JUMP
	if bool(inp.get("sprint", false)): bits |= INPUT_SPRINT
	if bool(inp.get("action", false)): bits |= INPUT_ACTION
	if bool(inp.get("alt", false)): bits |= INPUT_ALT
	bits |= (encode_angle(float(inp.get("aim", 0.0))) << INPUT_AIM_SHIFT)
	# 模拟移动轴: 摇杆/手柄用 ax/ay 表达连续方向; 数字键仍走上面的位图。
	# 两者可以同时给(键盘+手柄混用), 由游戏层决定取哪个。
	if inp.has("ax") or inp.has("ay"):
		bits |= (encode_axis(float(inp.get("ax", 0.0))) << INPUT_AXIS_X_SHIFT)
		bits |= (encode_axis(float(inp.get("ay", 0.0))) << INPUT_AXIS_Y_SHIFT)
	else:
		# 没给轴时写"正中", 这样 unpack 出来的 ax/ay 是 0 而不是 0x80 解码后的诡异值
		bits |= (encode_axis(0.0) << INPUT_AXIS_X_SHIFT)
		bits |= (encode_axis(0.0) << INPUT_AXIS_Y_SHIFT)
	return bits


## u32 位图 -> 输入字典(与服务端回放用的格式一致)
static func unpack_input(bits: int) -> Dictionary:
	return {
		forward = (bits & INPUT_FORWARD) != 0,
		back = (bits & INPUT_BACK) != 0,
		left = (bits & INPUT_LEFT) != 0,
		right = (bits & INPUT_RIGHT) != 0,
		jump = (bits & INPUT_JUMP) != 0,
		sprint = (bits & INPUT_SPRINT) != 0,
		action = (bits & INPUT_ACTION) != 0,
		alt = (bits & INPUT_ALT) != 0,
		aim = decode_angle((bits >> INPUT_AIM_SHIFT) & INPUT_AIM_MASK),
		ax = decode_axis((bits >> INPUT_AXIS_X_SHIFT) & 0xFF),
		ay = decode_axis((bits >> INPUT_AXIS_Y_SHIFT) & 0xFF),
	}


## 输入位图 -> 2D 移动向量(归一化, 保证对角不比直线快)
static func input_to_axis(bits: int) -> Vector2:
	var v := Vector2.ZERO
	if (bits & INPUT_FORWARD) != 0: v.y -= 1.0
	if (bits & INPUT_BACK) != 0: v.y += 1.0
	if (bits & INPUT_LEFT) != 0: v.x -= 1.0
	if (bits & INPUT_RIGHT) != 0: v.x += 1.0
	return v.normalized() if v.length_squared() > 0.0 else Vector2.ZERO
