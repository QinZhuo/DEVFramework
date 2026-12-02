# Net — 局域网多玩家同步

面向 **4~10 人** 的通用联机同步层: 服务端权威 + 差分快照 + 客户端预测/和解 + 远端插值。
局域网走 ENet; 传输层已抽象, 后续接 Steam 只需新增一个 `NetTransport` 实现, 同步逻辑零改动。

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

| 层 | 文件 | 职责 |
|---|---|---|
| 协议 | `Core/NetProtocol.gd` | 消息号、通道、输入位布局、量化 |
| 时钟 | `Core/NetClock.gd` | 固定步长 tick(联机的地基) |
| Schema | `Core/NetSchema.gd` | 声明同步字段与类型 |
| id 映射 | `Core/NetEntityRegistry.gd` | netId ↔ 本地 ECS 实体 |
| 编解码 | `Core/NetSnapshotCodec.gd` | 快照/差分压缩往返 |
| 传输 | `Transport/NetTransport.gd` | 抽象接口 |
| | `Transport/ENetTransport.gd` | 局域网 UDP |
| | `Transport/SteamNetTransport.gd` | Steam P2P(NetworkingSockets) |
| | `Transport/LoopbackTransport.gd` + `NetHub.gd` | 进程内回环 + 丢包/延迟模拟 |
| 同步 | `Sync/NetServer.gd` | 权威世界、按客户端差分、广播 |
| | `Sync/NetClient.gd` | 预测、和解、插值 |
| | `Sync/NetLagCompensation.gd` | 命中判定回溯(带上限) |
| 发现 | `Discovery/LanDiscovery.gd` | UDP 广播找房间 |
| 门面 | `NetTool.gd` | 唯一入口 |

## 选传输

```gdscript
NetTool.host(47777, 10)                          # 自动: 有 Steam 用 Steam, 否则 ENet
NetTool.host(47777, 10, NetTool.Transport.ENET)  # 强制局域网
NetTool.join("192.168.1.10", 47777)              # 局域网按 IP
NetTool.join("76561197960287930", 0)             # Steam 按 SteamID64
```

自动选传输的降级逻辑很重要: 开发机没有 Steam 时不该连开局都做不到。

## 几个必须知道的设计决策

**固定 tick 是硬性前提。** `ECSTick` 用 `_process(delta)` 变步长驱动, 直接拿来联机会让同样输入在不同帧率下算出不同结果。`NetClock` 负责把真实时间换算成确定的 tick 序号, 单次卡顿最多补 `MAX_CATCHUP_TICKS` 帧, 避免追帧雪崩。

**网络只用 netId, 不用 ECS 实体 id。** ECS 的实体 id 由本地分配顺序决定, 两端天然不同; `snapshot_diff` 更是用组件行号索引, 而行号会因结构变化重排。`NetEntityRegistry` 是两端对齐的唯一桥梁。

**每个客户端算自己的差分。** 各客户端 ack 的帧不同(延迟/丢包各异), 一份广播包满足不了所有人。ack 基线太旧或新客户端加入时自动发关键帧兜底, 否则差分行号会错位。

**客户端时钟要领先服务端几个 tick**(`input_lead_ticks`)。若持平或落后, 输入总是在服务端已过该 tick 之后才到, 预测就退化成纯回放, 操作仍要等一个往返 —— 低延迟无从谈起。

**只预测自己。** 预测别人(互相推挤/碰撞)会引入状态冲突, 4~10 人合作/对战不需要。

**回溯必须设上限。** 回滚不消除不公平, 只把延迟代价从射手转移给目标。超过 `max_rewind_rtt_ms` 就停止回溯、退回纯权威判定, 让高延迟玩家自己承担延迟。

**握手必须幂等。** 客户端在握手期会重发 HELLO 抗丢包, 服务端对同一 peer 只处理第一次, 否则每重发一次就多建一个角色。

## 冒烟场景

两个场景都可手动双开(一个 host 一个 client), 也可命令行驱动:

```bash
# 最小演示(纯逻辑, 圆点移动)
godot --path . res://Scenes/Net/NetSmoke.tscn -- --role=host --port=47777
godot --path . res://Scenes/Net/NetSmoke.tscn -- --role=client --port=47777

# 真实 ECS 演示(WASD 移动, 走 ECSWorld + NetSchema)
godot --path . res://Scenes/Net/NetEcsDemo.tscn -- --role=host --port=47800
godot --path . res://Scenes/Net/NetEcsDemo.tscn -- --role=client --port=47800 --address=127.0.0.1
```

`NetEcsDemo` 是"接进真项目"的参考实现: 权威状态存在 `ECSWorld` 里, `NetSchema` 声明
`ECSDemoMoveComponent` 的 `pos`/`vel` 上网, netId 通过 `NetEntityRegistry` 映射到 ECS 实体,
表现层只读不写。

## 测试

```bash
run_tests process=editor script=test_net_     # 40 项联机用例
```

| 文件 | 覆盖 |
|---|---|
| `test_net_snapshot.gd` | varint 往返/紧凑性、编解码往返与确定性、稀疏字段、差分只报变化 |
| `test_net_core.gd` | 固定时钟收敛与补步钳制、netId 注册表、回溯插值与上限 |
| `test_net_sync.gd` | 握手、预测领先有界、60ms 延迟 + 2% 丢包下收敛 |
| `test_net_enet.gd` | **真实双 ENet 端点**互连(RTT 35ms), 证明传输层真的能通 |
| `test_net_multiplayer.gd` | 4 人并发各自差分正确、回溯接入 |
| `test_net_discovery.gd` | 局域网探测/应答协议、房间去重与超时清理 |
| `test_net_steam.gd` | 无 Steam 时优雅降级、SteamID 解析、NetTool 自动回落 |
| `test_net_ecs.gd` | 真实 ECSWorld 快照收集、编解码、netId 稳定性、全链路移动同步 |

## 接 Steam 的现状

`SteamNetTransport` 已实现, 走 GodotSteam 的 `NetworkingSockets`(自带 NAT 穿透、加密、SDR 中继),
维护 `SteamID ↔ peer_id` 映射, 并全部经 `SteamTool.call_steam` 容错调用。

**尚未在真实 Steam 环境验证** —— 本机没有 GodotSteam 插件与 Steam 客户端。已验证的是:
无 Steam 时不崩、返回明确错误码、`NetTool` 自动回落 ENet、SteamID 解析正确。

首次接入真机时请重点核对两处参数顺序(按 GameNetworkingSockets 惯例写的):
- `sendMessageToConnection(conn, data, send_flags, lane)`
- `connectP2P(identity_remote, remote_virtual_port, options)`

不要依赖 GodotSteam 的 `SteamMultiplayerPeer` 构建 —— 那个变体滞后于 Godot 版本。
