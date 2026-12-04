# Net — 局域网多玩家同步

面向 **4~10 人** 的通用联机同步层: 服务端权威 + 差分快照 + 客户端预测/和解 + 远端插值。
局域网走 ENet; 传输层已抽象, 接 Steam 只需新增一个 `NetTransport` 实现, 同步逻辑零改动。

## 30 秒上手

```gdscript
# 1. 声明"哪些组件的哪些字段要上网"
var schema := NetSchema.new()
schema.register(MoveComponent, {&"pos": NetSchema.T_VECTOR2, &"vel": NetSchema.T_VECTOR2})
schema.register(HealthComponent, {&"hp": NetSchema.T_INT})
NetTool.set_schema(schema)

# 2. 挂钩子
NetTool.on_spawn_player = func(_net_entity, player_id) -> int:
    return my_world.spawn_character(player_id)   # 必须返回 netId
NetTool.on_tick = func(bits, player_id, tick) -> void:
    my_world.step(player_id, bits)               # 服务端权威模拟
NetTool.on_collect_snapshot = func() -> Dictionary:
    return my_world.snapshot()                   # {net_id: {comp: {field: value}}}
NetTool.sample_input = func() -> int:
    return NetProtocol.pack_input(read_keys())   # 位压缩输入
NetTool.on_predict = func(bits, tick) -> void:
    my_client_world.step(NetTool.get_client().player_id, bits)

# 3. 开局
NetTool.host(47777, 10)              # 房主
NetTool.join("192.168.1.10", 47777)  # 加入

# 4. 每帧驱动
func _process(delta: float) -> void:
    NetTool.update(delta)
```

## 分层

`NetTool.gd`（唯一门面）之下：`Core/NetProtocol`（消息号、通道、输入位布局、量化）、`Core/NetClock`（固定步长 tick）、`Core/NetSchema`（声明同步字段与类型）、`Core/NetEntityRegistry`（netId ↔ 本地实体）、`Core/NetSnapshotCodec`（快照/差分编解码）、`Sync/NetServer` / `Sync/NetClient` / `Sync/NetLagCompensation`（权威、预测和解插值、命中回溯）、`Discovery/LanDiscovery`（UDP 广播找房间）、`Transport/*`（`NetTransport` 抽象 + ENet / Steam P2P / Loopback+`NetHub` 丢包延迟模拟）。

## 选传输

```gdscript
NetTool.host(47777, 10)                          # 自动: 有 Steam 用 Steam, 否则 ENet
NetTool.host(47777, 10, NetTool.Transport.ENET)  # 强制局域网
NetTool.join("192.168.1.10", 47777)              # 局域网按 IP
NetTool.join("76561197960287930", 0)             # Steam 按 SteamID64
```

自动选传输必须带降级: 开发机没有 Steam 时不该连开局都做不到。

## 几个必须知道的设计决策

**固定 tick 是硬性前提。** `ECSTick` 用变步长 `_process` 驱动, 同样输入在不同帧率下会算出不同结果。`NetClock` 把真实时间换算成确定的 tick 序号, 单次卡顿最多补 `MAX_CATCHUP_TICKS` 帧。

**网络只用 netId, 不用 ECS 实体 id。** 实体 id 由本地分配顺序决定, `snapshot_diff` 还用组件行号索引(行号会重排)。`NetEntityRegistry` 是两端对齐的唯一桥梁。

**每个客户端算自己的差分。** 各客户端 ack 的帧不同, 一份广播包满足不了所有人。ack 基线太旧或新客户端加入时自动发关键帧兜底, 否则差分行号会错位。

**客户端时钟要领先服务端几个 tick**(`input_lead_ticks`)。持平或落后的话, 输入总在服务端已过该 tick 之后才到, 预测退化成纯回放, 操作仍要等一个往返。

**只预测自己。** 预测别人(互相推挤/碰撞)会引入状态冲突, 4~10 人合作/对战不需要。

**回溯必须设上限。** 回滚不消除不公平, 只把延迟代价从射手转移给目标。超过 `max_rewind_rtt_ms` 就停止回溯、退回纯权威判定。

**握手必须幂等。** 客户端握手期会重发 HELLO 抗丢包, 服务端对同一 peer 只处理第一次, 否则每重发一次就多建一个角色。

## 冒烟场景

三个场景都可手动双开(一个 host 一个 client), 也可命令行驱动:

```bash
# 最小演示(纯逻辑, 圆点移动)
godot --path . res://Scenes/Net/NetSmoke.tscn -- --role=host --port=47777
godot --path . res://Scenes/Net/NetSmoke.tscn -- --role=client --port=47777

# 真实 ECS 演示(WASD 移动, 走 ECSWorld + NetSchema)
godot --path . res://Scenes/Net/NetEcsDemo.tscn -- --role=host --port=47800
godot --path . res://Scenes/Net/NetEcsDemo.tscn -- --role=client --port=47800 --address=127.0.0.1

# 联机射击小游戏(子弹/敌人/拾取/伤害/计分/回溯) —— 真实场景验证
godot --path . res://Scenes/Net/NetShooter.tscn -- --role=host --port=47900
godot --path . res://Scenes/Net/NetShooter.tscn -- --role=client --port=47900 --address=127.0.0.1
```

`NetShooter` 覆盖真实小游戏的全部同步难点: 高频生灭的子弹、敌人 AI、拾取物、伤害与计分、回溯命中; HUD 直接显示 RTT、预测滞后 tick 数、待确认输入数、下行带宽。

## 用 MCP 做多客户端联机调试

`EditorInterface` 只有单实例 API 且 F5 不接受命令行参数, 联机调试要绕开编辑器自己 spawn 进程。
开发期游戏进程**总是**会开自己的 MCP 端口并注册到多实例中枢, 于是每个客户端都是可单独寻址的实例。`control_game(action="start", extra_args=...)` 直接拉起进程并传参:

```python
# 起 host 和 client, 各带一个 label
control_game(action="start", scene="res://Scenes/Net/NetShooter.tscn",
             extra_args="--role=host --port=48040 --mcp-label=hostY")
control_game(action="start", scene="res://Scenes/Net/NetShooter.tscn",
             extra_args="--role=client --port=48040 --address=127.0.0.1 --mcp-label=clientY")

# 之后按 label 直接寻址(不必手抄每次会变的 #pid)
eval_code(process="game", instance="hostY",   code="...")
eval_code(process="game", instance="clientY", code="...")
take_screenshot(instance="clientY")
```

- 这类进程**没有 EngineDebugger 调试线**, 只能用 `instance` 寻址; `process=game` 的隐式转发只对 F5 起的进程有效。
- 它们**只做成员不抢中枢**, 否则关掉游戏会让编辑器等心跳超时才拿回中枢。`control_game(action="stop")` 会回收所有 spawn 出来的进程。
- 同一项目多开时 `instance_id` 会重复, **必须用 label 或 uid(带 `#pid`)** 选中目标。
- spawn 出的进程带**看门狗**: 编辑器一退出(含崩溃/被强杀), 它们约 12 秒内自行结束, 不会留成孤儿占端口。实现见 `MCPDevServer._watchdog_tick`。

> 看门狗探的是「父进程的 MCP 端口」而不是 pid: Windows 上 `OS.is_process_running()`
> 只认**本进程树内**的进程, 对父进程恒返回 false, 拿它当判据会把刚起来的游戏进程立刻杀掉。

## 测试

```bash
run_tests process=editor script=test_net_     # 49 项联机用例
```

`test_net_*` 分片覆盖：编解码往返与差分、时钟收敛与回溯上限、握手与 60ms+2% 丢包下收敛、**真实双 ENet 端点**互连、4 人各自差分、局域网探测协议、无 Steam 时优雅降级、真实 `ECSWorld` 全链路移动同步，以及下面的 `test_net_shooter`。

### 射手小游戏的网络灾难测试

`test_net_shooter.gd` 验证的是"游戏在烂网络下还对不对", 而不只是"协议实现对不对":

| 用例 | 验证什么 |
|---|---|
| 长时间稳定运行 | 600 帧后实体不泄漏、子弹数量有界、tick 不漂移 |
| 子弹无幽灵 | 高频生灭的子弹不会在客户端留下永远不消失的实体 |
| 30% 丢包 | 连接不断、世界继续演进、客户端仍能收到状态 |
| 250ms 延迟 + 抖动 | 预测领先有界(< 120 tick), 自己的角色不被纠偏抹掉 |
| 带宽经济 | 实测: 全量 533 字节 vs 单实体差分 17 字节(**31 倍压缩**) |
| 4 客户端并发 | 每人拿到各自差分、netId 不冲突、各自角色都在服务端存在 |
| 中途加入 | 新玩家能看到完整世界(关键帧+生成事件兜底) |
| 击杀事件可靠 | 25% 丢包下客户端仍收到击杀播报 |
| 齐射后收敛 | 一次大量生成子弹后, 客户端实体集合收敛到服务端 |

## GDScript 陷阱: lambda 对局部变量是值捕获

用 `var n := 0` 配 `func(): n += 1` 是无效的 —— 闭包改的是副本, 外层永远读到 0。跨闭包累积必须用 `Array` / `Dictionary` 这类引用类型。

## 时钟漂移: 必须持续收敛, 不能只对齐一次

客户端只在 WELCOME 时对齐一次, 之后靠 `NetClock` 按固定步长推进。**两进程帧率的微小差异会持续累积** —— 几分钟就能超前服务端几百 tick、待确认输入堆到上百个, 看着像网络问题, 其实是时钟漂移。

修法在 `NetClock.steer_to()`: 让本地 tick 收敛到 `服务端最新 tick + input_lead_ticks`。

- 偏差 ≤ 1 tick: 不干预, `time_scale` 复位 1.0
- 偏差较小: 调 `time_scale`(上限 ±5%)慢慢追, 玩家察觉不到
- 偏差 > 30 tick: 直接 `set_tick` 对齐 —— 已经差出几秒, 再慢慢追等于一直玩"几秒前"的世界

**绝不倒退 `current_tick`**: 那会让已预测的状态凭空回退, 表现为角色瞬移。`test_net_core.gd` 有两条用例守着它。

> 写这类用例时注意: 快照必须用**真实组件**。空 schema 编码结果是空的, 客户端收不到快照, 时钟根本不会漂移 —— 用例会变成恒真。

## 和解必须"重放", 不能只"接受"

服务端快照里的"我"是 N 个 tick 之前的状态, 只把权威位置盖回本地, 角色就会从"现在"跳回 N tick 之前 —— 每收到一次快照哆嗦一下(demo 的 lerp 平滑容易把它掩盖掉)。

所以 `_reconcile` 在应用权威值之后, 还要把 `confirmed_tick` 之后的所有未确认输入依次重放, 把状态推回"现在"。上层通过 `on_replay(input_bits, tick)` 提供那一步推进逻辑; 不提供则退化为只接受权威值 —— 但**强烈建议实现**。

## 输入冗余: 丢包不再等于丢操作

输入走不可靠通道, **单帧输入丢一个包 = 那个 tick 的操作被吞掉**, 服务端只能用 `last_input` 顶替。

每个输入包额外携带最近 `INPUT_REDUNDANCY`(默认 3)个历史 tick 的输入: 连续丢 3 个包才真正丢一次操作, 20% 丢包下概率约 0.8%, 代价是每包多约 9 字节。服务端只补"还没执行过的" tick —— 走过的 tick 再改也没用, 还会和已发出的快照对不上。

## 插值延迟与回溯必须配对

`interp_delay_ticks` 默认 6(100ms)。2 tick 那档**只够局域网**: 公网 60~150ms 下快照到达间隔会超过它, 表现为远处玩家一顿一顿。

配对关系: 服务器回溯的距离必须等于客户端渲染别人时落后的距离, 否则命中判定会偏。

```
回溯距离 ≈ 客户端插值延迟 + RTT/2 + 1 tick
```

`rewind_tick_for()` 接受 `interp_delay_ticks` 参数。只按 `rtt/2` 回溯会少算插值缓冲, 命中点落在准星前方 —— 表现为"明明打中了却没伤害"。两个值统一由 `NetTool.interp_delay_ticks` 控制: `host()` 注入服务端, `join()` 注入客户端。

## 位置量化: 带宽再砍一半

`Vector2` 原样传是 2 × float32 = **8 字节**/实体/帧, 换成 `NetSchema.T_VECTOR2Q`(2 × uint16)后是 **4 字节**。

```gdscript
_schema.register(MoveComp, {
    &"pos": NetSchema.T_VECTOR2Q,   # 量化
    &"vel": NetSchema.T_VECTOR2Q,
})
```

量程由 `NetProtocol.WORLD_QUANT_RANGE` 控制(默认 ±4096), 1280×720 竞技场下分辨率约 0.125 单位。

**超出量程会被钳到边界, 不会溢出** —— 溢出会让实体"跑到地图另一端"。适合量化: 坐标、速度、角度这类连续量; **不适合**: 实体 id、血量这类离散量(已经是 varint), 以及需要精确比较的字段。

## 组件取值助手

快照是 `{netId: {组件名: {字段名: 值}}}` 的嵌套字典。逐层 `get()` 很啰嗦, 而且字段名拼错时只会静默拿到默认值。用 `NetComponentReader`:

```gdscript
# 之前
var mv: Dictionary = comps.get(&"MoveComp", {})
e["pos"] = mv.get(&"pos", e.get("pos", Vector2.ZERO))

# 之后
e["pos"] = NetComponentReader.as_vec2(comps, &"MoveComp", &"pos", e.get("pos", Vector2.ZERO))
```

它**只是取值语法糖**, 入参就是普通 Dictionary, 不引入任何 ECS 概念。

## 为什么不把网络同步绑死在 ECS 上

`NetSchema.register(script, fields)` 的签名是 `Script` + 字段字典, 它不知道 ECS; `NetEntityRegistry` 只在 netId 与本地实体 id 之间做 int 映射。

- **ECS 实体 id 是本地分配顺序决定的**, 两端各不相同, 绑上去等于把它泄漏进协议。
- **不是所有要同步的东西都是 ECS 组件** —— 玩家名、房间状态、计分板没理由塞进 ECS。
- **ECS 内部存储布局会变**(本项目有 `test_ecs_aligned`、`test_ecs_rowmap` 这类布局优化测试), 网络层跟着变就是灾难。

所以便利封装只做 `NetComponentReader` 这样的薄糖, **不要**让 `NetSchema.register()` 直接接受 ECS 组件类型去自动反射。

## 输入量化: 模拟摇杆

数字键位图只能表达"满速朝某方向"。手柄/摇杆需要连续量, 用 `ax` / `ay`:

```gdscript
var bits := NetProtocol.pack_input({"ax": 0.7, "ay": -0.3, "aim": 1.57})
var inp := NetProtocol.unpack_input(bits)
# inp.ax ≈ 0.7, inp.ay ≈ -0.3
```

占 16 bit(轴 X、Y 各 8 bit), 精度 1/127 ≈ 0.008。**解码用 `(b-128)/127` 而不是 `b/255*2-1`**: 后者会让"没有输入"(编码为 128)解出 0.0039, 累积成角色缓慢漂移。位图和轴可以共存(键盘+手柄混用)。

## 分级发送: 让不重要的实体少发

10 人局里最贵的不是玩家, 是那几十个不常动的杂项实体。用 `tier_of` 声明优先级:

```gdscript
NetTool.tier_of = func(net_id: int) -> int:
    if net_id == my_net: return 0        # 自己: 每帧
    if far_away(net_id): return 2        # 远处: 每 3 帧
    return 0
```

`0` = 每帧都发(玩家、当前目标、子弹这类命中判定依赖精确位置的东西), `1` = 每 2 帧, `2` = 每 3 帧, 以此类推。

**只对"有变化"的字段降频**: 真有变化且轮到它时才发, 不会让远处实体永久停更; 用 `(tick + netId)` 取模错开, 避免低优先级实体挤在同一帧爆发。不给 `tier_of` 时行为不变(全量每帧)。

> 写测试时注意: 收益要量**发出去的字节数**, 不要量"客户端看到几次变化"。
> 快照是累积深合并的, 降频实体每次到达时位置已经跳得更远, 变化次数看起来一样多。

## netId 增量编码

升序排列后编码**相邻差值**而不是绝对值: id 连续时每个 netId 从 2 字节降到 1 字节, 跨 varint 127 边界时收益最明显。解码端累加还原, 编码/解码必须成对使用同一套逻辑 —— 这是最容易错位的地方, 有专门用例守着。

## 接 Steam 的现状

`SteamNetTransport` 已实现, 走 GodotSteam 的 `NetworkingSockets`(自带 NAT 穿透、加密、SDR 中继), 维护 `SteamID ↔ peer_id` 映射, 并全部经 `SteamTool.call_steam` 容错调用。

**尚未在真实 Steam 环境验证** —— 本机没有 GodotSteam 插件与 Steam 客户端。已验证: 无 Steam 时不崩、返回明确错误码、`NetTool` 自动回落 ENet、SteamID 解析正确。

首次接入真机时请重点核对两处参数顺序(按 GameNetworkingSockets 惯例写的): `sendMessageToConnection(conn, data, send_flags, lane)` 与 `connectP2P(identity_remote, remote_virtual_port, options)`。不要依赖 GodotSteam 的 `SteamMultiplayerPeer` —— 那个变体滞后于 Godot 版本。
