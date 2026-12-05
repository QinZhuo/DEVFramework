# Test 用例运行与断言

> 第一次用：只读 §0。

## 0. 先挑范围，再跑

```bash
GODOT="godot --headless --path . -s res://addons/DEVFramework/Test/run_headless.gd --"
$GODOT --list                     # 有哪些文件、各几例（不执行）
$GODOT --script test_a,test_b     # 跑指定文件（并行，推荐）
$GODOT --script all               # 全量
```

| 跑什么 | 耗时 | 何时 |
| --- | --- | --- |
| 一个文件 | 3–10 s | 改一处 → 跑覆盖它的那 1–2 个 |
| 几个文件 | 10–25 s | 跨模块，或改到被多处引用的代码 |
| `all` | 60–90 s | 只在这三种：改公共层（`Scripts/Core`、`addons/`、测试框架）、提交前、怀疑别处被搞坏 |

**别每次跑 `all`**：它大部分用例与此无关，答案只有"绿/红"，而相关的两三个文件 10 秒就给。
**别 `foreach` 起进程**：一次传逗号列表即可（每文件独立子进程并行；8 个文件 27 s vs 循环 84 s）。

| 改动 | 跑 |
| --- | --- |
| `Scripts/Tools/Vox/**`、`Assets/Vox/**` | `test_voxkit,test_clutter` |
| `Scripts/Core/VoxTool.gd` | `test_voxkit,test_road,test_loot,test_cargo` |
| `Scripts/World/**` | `test_road,test_layout,test_site_stream,test_house,test_town` |
| `Scripts/Interaction/**` | `test_highlight,test_loot,test_interaction_key` |
| `Scripts/Vehicle/**` | `test_vehicle,test_car_interact,test_cargo,test_seat` |
| `Scripts/Player/**`、`Scripts/Life/**` | `test_life,test_stamina,test_seat` |
| `Scripts/Enemy/**`、`Scripts/Character/**` | `test_enemy,test_combat` |
| `Scripts/Item/**`、`Inventory/**`、`Loot/**` | `test_inventory,test_loot,test_cargo` |
| `Scripts/Hud/**` | `test_hud,test_hint` |
| `Scripts/Atmosphere/**`、雪 | `test_atmosphere,test_snow,test_snow_world` |
| `Scripts/Audio/**` | `test_audio` |
| 测试框架 / `Scripts/Game/**` | `all` |

退出码：`0` 全过、`1` 有失败、`2` 一个用例都没跑（不算成功）。
选择器是**前缀匹配**：`test_snow` 会连 `test_snow_world` 一起带上。`--parallel=N` 只是并发上限（不影响隔离性）。

框架只提供断言基建与运行器，用例写在项目 `Scripts/Test/` 下（`test_*.gd`，`extends TestCase`，`test_` 开头的方法自动发现）。
三种入口：编辑器进程、游戏进程、`run_headless.gd` 命令行（走退出码，可进 CI）。

`TestCase`（断言 + 钩子 `needs_game_process` / `cleanup` / `max_duration_ms` / `is_slow`）、`TestRunner`（`run_all`、`set_freshness_mode`、`merge_summaries`、`render_text`）、`run_headless.gd`（`extends SceneTree`，解析 `--script` / `--list` / `--game` / `--freshness=` / `--allow-errors` / `--parallel=`）。


## 用例之间共享重型夹具

**造一遍要几秒的夹具别每个用例重造。** 判据：初始化 >100 ms 且不止一个用例这么做。微秒级的纯函数夹具不用抽。

```gdscript
# 惰性单例 + cleanup 清空。TestCase 不需要 before_each 钩子，
# ResetTool.all() 每例复位静态态，已经保证了夹具间的隔离。
var _world = null

func _world() -> RoadWorldView:
	if _world != null and is_instance_valid(_world):
		return _world
	_world = RoadWorldViewScript.new()
	_world.build()
	return _world

func cleanup() -> void:
	if _world != null and is_instance_valid(_world):
		_world.queue_free()
		_world = null
```

## 关于 `elapsed` 的口径

`_run_one_case` 记的 `elapsed` 只算"方法执行期间不挂起的时间"，有 `await` 的用例会严重低估（自报 2.9s 的用例实际可能跑 5s+）。
它被三处消费：`max_duration_ms` 超时判定、`overruns` 报告、`PerfTool` 基线 —— 口径失真会让慢用例漏报。
**判断"哪个用例慢"看墙钟，别只信 `elapsed` 这一列。**

| 断言 | 说明 |
|---|---|
| `assert_true(cond, msg := "")` / `assert_false` | 布尔判定 |
| `assert_eq(got, want, msg := "")` / `assert_ne` | 失败信息带 `got=` / `want=` |
| `assert_approx(got, want, msg := "")` | float/int 走 `is_equal_approx`，其它类型走 `got.is_equal_approx(want)` |
| `assert_under_ms(limit_ms, action: Callable, msg := "")` | 超限即失败 |
| `assert_fps_at_least(min_fps, frames := 120, warmup := 30, key := "")` | 采样帧率；失败信息含 1% low / p95 / 卡顿 / draw_calls |
| `measure_ms(key, action) -> float` | 只写 `PerfTool` 基线，不判失败 |

```gdscript
extends TestCase

func needs_game_process() -> bool:
	return true            # 只有 process=game 或 headless --game 才执行

func max_duration_ms() -> int:
	return 500             # 超了只记 SLOW，不算失败

func cleanup() -> void:
	pass                   # 每个 test_ 方法之后无条件调用，必须幂等

func test_framerate() -> void:
	var report := await assert_fps_at_least(60.0, 120, 30, "scene_load")
```

```bash
godot --headless --path . -s res://addons/DEVFramework/Test/run_headless.gd -- --script all
```

退出码：`0` 全通过、`1` 有失败、`2` 执行了 0 个用例。MCP `run_tests` 是这套运行器的包装：`wait_sec` 默认 5 秒，超时返回 `{job_id, running:true}`，用 `job_wait` 继续等（不会重跑）。

## 坑

1. `needs_game_process` 是"分进程"而不是"标记跳过"：`mode=editor` 不执行它，只记进 `skipped`；只有 game 模式或 headless `--game` 才真跑。
2. 硬超时只能拦住会 await 的用例（上限 `dev_framework/test/hard_timeout_sec`，默认 1800 秒）：纯死循环会把进程冻住；单进程也不允许并发跑。到点后**剩余方法记进 `not_run`（"未执行"，不算失败）并以 `aborted=true` 收尾** —— 没跑过的方法判失败只会让人去查没执行过的代码。
3. **引擎报错也计入失败**：区间内新出现的 error 会被去重、带 `file:line` 记进 `failures`（最多 3 条）。别顺手触发错误看行为；headless 可用 `--allow-errors` 关掉。
4. 每个 `test_` 方法之后运行器都会 `ResetTool.all()` 复位会话静态态并调 `cleanup()`：cleanup 必须幂等，用例之间不要依赖残留状态。
5. 判定从严：0 个可执行用例、用例脚本解析失败都算失败；文件名/类名错了会直接红。
6. **慢用例要用选择器点出来**：用例覆写 `is_slow() -> true`（分钟级：整场回放/实战对拍）。选择器 `"fast"`（默认，等同不传）只跑快用例，`"slow"` 只跑慢用例，`"all"` 快+慢全跑；显式点名某个脚本时一律照跑。慢用例能占掉一次全量八成时间，日常回归不需要每次回放六分钟；注意 `all` 是字面意义的全部，只要快用例请用默认/`fast`。
7. **报告一律落盘**：子进程由 `run_headless` 用 `--report` 写；游戏进程 / `in_process` 由运行器自己写 —— `user://mcp_test_runs/<pid>_<mode>/report_<时间戳>.json`（每类保留 12 份）。job 超时/断线时这是唯一能取回明细的地方。
8. **编辑器与游戏进程都开新鲜度闸门**（`dev_framework/test/freshness`，默认 `strict`）：磁盘脚本比进程里已加载的版本新时拒绝跑，`warn` 只警告，`off` 不检查；headless 子进程每次重新加载，不需要这层。游戏进程尤其要注意 —— `GDScript.reload()` 对**已实例化**的脚本返回 OK 却不换源码，以前会静默跑旧代码，表现成「改了没用」「探针没有输出」；现在直接拒绝并提示 `control_game stop/start`。用例目录写死 `res://Scripts/Test/`（递归扫 `test_*.gd`，跳过 `.` 开头目录）。
