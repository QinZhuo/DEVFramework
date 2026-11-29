# Tween 数据驱动补间动画

`TweenAnimation` 用节点树描述一段补间：每个直接子节点是一条 tweener，`play()` 正向、`playback()` 反向，
子节点可嵌套形成串行/并行序列。`TweenView` / `TweenView2D` / `TweenView3D` 把节点显隐接到这套动画上；
`TweenViewTool` 负责安全地等待结束与离场释放。

定位：**声明式、可逆、需要归位的状态动画**（显隐、数值、徽标缩放）。一次性的过程式效果、
需要在代码里即时算目标值的动画，直接用原生 `create_tween()` 更合适 —— 项目里两种用法并存是刻意的分工。

| 类 | 职责 |
|---|---|
| `TweenAnimation` | `play(backwards)` / `playback` / `play_reset` / `play_loops` / `reset(stop)` / `stop` / `pause` / `unpause` / `await_end`；信号 `ended(completed)`；`loop_count`、`ignore_time_scale`、`speed_scale` 为 @export；**离开场景树自动 `stop()`**（`_exit_tree`），不写属性 |
| `TweenValue` | 抽象基类：`from_value`、`final_value`、`duration`、`playback_duration`、`delay`、`transition_type`、`ease_type` |
| `TweenProperty` | 对 `node` 的 `property`（`set_indexed` 路径）补间；`node` 为空时向上找父节点 |
| `TweenPropertyArray` | 按 `final_values` 均分时长逐段补间，反向时补回 `from_value` |
| `TweenProperties` + `TweenTrack` | 多轨：一个节点挂 N 条数据轨道，对应原生一条链改多个属性 |
| `TweenMethod` | 每帧发 `tween_method(value)` 信号 |
| `TweenCallback` / `TweenInterval` | 触发一次 `tween_callback` / 等待 `time` 秒 |
| `TweenShake` | `Noise` + `scale_curve` 逐帧抖动，`offset_value` 即抖动幅度 |
| `TweenView` / `2D` / `3D` | `tween_visible` 控制显隐，`tween_free()` 播离场后释放 |
| `TweenViewTool` | `update_visible`、`await_done`、`finish_and_free` |

多轨（一条链改多个属性，替代"容器 + 三个子节点"）：

```gdscript
var anim := TweenProperties.new()
anim.node = $Panel
anim.is_parallel = true
anim.tracks = [
	TweenTrack.new(),  # property = "modulate:a", from 0, final 1
	TweenTrack.new(),  # property = "scale",      from Vector2.ONE * 0.8, final Vector2.ONE
]
add_child(anim)
anim.play()
```

```gdscript
@onready var anim: TweenAnimation = $TweenAnimation

func _ready() -> void:
	var fade := TweenProperty.new()
	fade.node = $Panel
	fade.property = "modulate:a"
	fade.from_value = 0.0
	fade.final_value = 1.0
	fade.duration = 0.3
	anim.add_child(fade)

	await anim.play()          # 正向
	await anim.playback()      # 反向（= play(true)）
	await anim.await_end()     # 等当前这次播完，返回 true/false

anim.play_reset()        # 先归位再正向播
anim.play_reset(true)    # 先归位再反向播
anim.play_loops(3)       # 循环 3 轮；0 = 无限
anim.reset()             # 停播 + 立即写回所有 from_value
anim.stop()              # 只停播，不动属性（会发 ended(false)）
anim.pause()             # 停在当前值
anim.unpause()
```

## 与原生 Tween 的差异（有意为之）

| 项目 | 这里 | 原生 |
|---|---|---|
| 反向播放 | `playback()`，from/final 互换、子节点逆序、用 `playback_duration` | 没有，需要手写镜像 |
| 方向 | `play(backwards)` 的实参；`is_playback` 只读记录 | — |
| 结束通知 | `ended(completed)` + `await anim.await_end()`，被打断也会返回 | `finished` 只在播完时发，被 kill 永不发 |
| 时间缩放 | `ignore_time_scale` 可配，默认 true（UI 动画不受顿帧影响） | 默认受 `Engine.time_scale` 影响 |
| 循环 | `loop_count` 在检视器里配 | 代码里 `set_loops()` |

## 坑

1. **等结束用 `await anim.await_end()`，不要 `await tween.finished`**：`play()` / `playback()` 会先 kill 上一个 tween，
   被 kill 的原生 Tween 永远不发 `finished`，协程会永久挂起。`await_end()` 靠 `ended` 信号，被打断返回 false。
   若节点可能在播放中被 `queue_free`，改用轮询版 `TweenViewTool.await_done(owner, tween)`。直接 `cur_tween.kill()` 同样不发信号，要用 `anim.stop()`。
2. `finish_and_free()` 用 `playback().finished.connect(queue_free, CONNECT_ONE_SHOT)` 而不是 `await`，
   原因同上；已在播放退场时直接 `queue_free()`。
3. `TweenAnimation` 只处理直接子节点里 `is TweenAnimation` 的节点，其他子节点被忽略。`playback()` 时子节点逆序执行并使用各自的
   `playback_duration`，`from_value` / `final_value` 互换。
4. `reset()` 默认会**停掉**在播的补间再归位。原来不停，于是"reset 之后下一帧又被覆盖回去"，看起来像 reset 没用。
   只想写值不停播时用 `reset(false)`。
5. `TweenProperty.reset()` 把 `from_value` 写回属性，所以 `from_value` 必须与动画开始前的状态一致，否则 `play_reset()` / `reset()`
   会把节点拉回错误值。`TweenPropertyArray` 的 `final_values` 为空时不生成 tween。
6. **离开场景树自动停播**（`_exit_tree` → `stop()`）：池归还、面板隐藏、场景卸载都走这条路，
   所以 `TweenView2D/3D` 放进对象池不再需要写任何钩子 —— 不停的话播放完成回调会释放还在池里的节点。
7. **池复用 = 重新出生，补间不参与复位**：池归还时把实例换到树外容器（触发 `_exit_tree`）并调
   `request_ready()`，取出后业务方 `add_child` 时引擎重跑 `_enter_tree` / `_ready`。
   视图的出生代码就是它的复位代码，池不广播钩子、不写属性。
   为什么不能由补间"按 `from_value` 归位"：`from_value` 是**动画开始前的样子**，对入场动画
   （`scale` 0.001 → 1）就是 0.001 —— 写回去且一次性补间不自动重播，视图会永久缩成一个点：
   整片装备 / 敌人 / 商店物品"看不见"，但碰撞盒没变，鼠标扫过时 `ButtonView3D._mouse_enter` 的
   `enter_tween` 又把它放大回来，表现为"移上去才刷新出来"。旧的 `rewind()` 与
   `rewind_on_pool_return` 就是因为这个被删掉的。
8. `reset()` 会把 `from_value` 写回**包括 `visible`** 在内的所有属性：常驻可见的子视图若 `from_value = false`，
   只 `reset()` 不播会把它一直藏着。显隐要跟数据走时用 `play_reset()`，或干脆别把显隐做成补间。
9. `delay` 是**起播前**的等待（对应 `Tweener.set_delay`）；要在序列中间插一段空白仍用 `TweenInterval` 节点。
10. `TweenProperties` 的轨道是 Resource，**不能导出 Node**（引擎限制），目标用 `target_path`（相对本节点）。
    空 `target_path` 时用 `TweenProperties.node`。

## 已知未做

- 没有 `from_current` / `as_relative`：`tween_property` 本来就**从当前值起播**，`from_value` 只是归位目标。
- 没有 `process_mode`（是否在暂停时推进），需要时直接在 `cur_tween` 上设置。
- `TweenPropertyArray` 的 `delay` 只加一次（不是每段加）。
