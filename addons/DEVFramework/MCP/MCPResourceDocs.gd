@tool
extends RefCounted

## ======= MCP 资源(静态文档)注册表 =======
## 本文件**必须导出安全**(不得出现 EditorInterface 等编辑器引用): resources/list|read 在

const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")

## 已注册文档(provider 声明顺序 = 稳定顺序, 满足规范"确定性排序"要求)。
static var _docs: Array = []

## ---- 内置长文(见 register_builtin; 工具描述里按 uri 引用它们) ----
const BUILTIN_REFRESH := """# refresh_tools 的适用范围

## 它能做什么

把 MCP 目录下的**域脚本**重新从磁盘加载, 再按注册路径重建工具表, 然后跑一遍契约自检。
响应里的 `schema_fingerprint` 是"注册表内容"的哈希: **跨次对比指纹, 相同即工具表没变**——
这是判断"我改了代码到底生效没有"的唯一可靠依据(别拿响应文本判断, 它永远说成功)。

## 它做不到什么(一定会骗你的那种)

1. **声明了 `class_name` 的脚本不会被热替换**: MCPDevServer.gd / MCPDebuggerPlugin.gd / MCPTcpHttpServer.gd
   等基建文件改了之后 refresh 仍返回"成功", 但注册表原样不动。现在**不用你判断**: 这些文件不计入世代戳,
   一旦它们的磁盘内容变了, 响应里会出现 `requires_restart=[...]` 并在正文里明确写"磁盘改动没有生效"。
   改它们必须 `restart_editor`(或禁用再启用 DEVFramework 插件重建服务器实例)。
2. **客户端不会自动刷新工具表。** 本服务器是短连接 HTTP, capabilities 里如实报了
   `tools.listChanged = false`, 发不出变更通知。客户端(IDE/Agent)缓存的 tools/list 仍是旧的,
   要在 IDE 侧重连 MCP。排查时以直接请求 `tools/list` 的结果为准, 别信会话开始时的快照。

## 事务化重建(坏脚本时拒绝换表)

重建是**在临时表里建、建好再换**: 每个域在调用之前先确认它**真的可用**(有预期的 static 入口,
比如 `register()` / `tools()` / `build()`), 有一个域不可用就**整体回滚到上一代**, 并回 `error_category=validation`:

- `kept_registry=true`、`broken_scripts=[{path, error}]`、`generation`(仍在用的世代)/`disk_generation`。
- 为什么必须这样: GDScript 没有 try/catch, 坏脚本一旦进入注册流程, 会在 `域.register()` 那一刻
  中断当前函数 —— 表里只剩前半段注册的域, 后半段工具凭空消失, 而服务器还回"重建成功"。
- 判据看两件事: ①该域有没有预期的 static 入口(`register()` / `tools()` / `build()` ...);
  ②已加载版本的源码与磁盘是否一致。②专门抓最隐蔽的一种——磁盘那份编不过时 `_script_from_disk`
  会**静默回退到缓存里的旧版本**, 工具照常工作, 但跑的是旧代码, 报错也只落在日志里。
- 判据**不是"重新编译一遍源码"**: 那样会把声明了 `class_name` 的基础设施脚本(独立重编译会报
  `Class "X" hides a global script class`)和"警告即错误"下的域脚本误杀(本项目实测 4 个),
  好脚本被拒 → 改代码永远不生效。正确判据是"这个脚本有没有预期的入口方法"(坏脚本对象不是 null,
  但它一个方法都没有)。
- 换表过程中某域中途不可用(例如编译通过但 register 内部提前 return) → **整体回滚**到上一代。
- `generation`/`disk_generation` 是**可热换脚本**集合的内容摘要(名字+字节数+源码 sha256 前 8 位): 两者相同 =
  注册表与磁盘同一代; 不同 = 磁盘改了但还没成功换表。精确认代仍看 `schema_fingerprint` 与 `stale_leaves`。
  **写域脚本时注意**: refresh_tools 会清 _mod_cache 并按磁盘重编译域脚本, 每次都是全新的 GDScript 对象,
  域里自己的 `static var` 会随之归零, 而且与各域 `const preload` 的那一份互不相通。必须跨重建存活的
  状态(保存基线、游戏启动凭据)统一放 `MCPProcessState.gd`(只经 preload 加载, 全进程单一对象)。
  为什么不是"字节数+修改秒": 同一秒内做等长替换(agent 最常见的改法)两者都不变, 于是世代戳也不变 ——
  快路径会判定"磁盘没变"、静默跳过重建, 而响应仍是成功。读一遍源码(全部域脚本约 1~3ms)换掉这个假绿。声明 `class_name` 的基建脚本**不进世代戳**(它们永远换不掉,
  算进去只会制造"世代一致 = 已生效"的假信号), 单独由 `requires_restart` 报。

## 快路径(不重编译)

每次重建都要把 ~32 个域脚本从源码重编译一遍, 实测 500~750ms。所以磁盘世代没变时**直接回当前表**:
`rebuilt=false`、`fast_path=true`、指纹与上次相同, 耗时约 10ms, 契约自检也不再重跑。
要强制整表重建(比如怀疑自检结果过期)就传 `force=true`。快路径的判据与"是否真的换了表"同源(世代戳),
所以不存在"漏掉改动"的窗口。

## 典型误用

- 改了域脚本 → refresh → 看到"工具数没变"就以为改错了。**先看 fingerprint 有没有变**:
  没变说明注册路径没走到(比如新工具没被 register 函数调用), 变了但数量没变说明是替换而非新增。
- refresh 之后立刻发现客户端侧工具消失: 重连 MCP 即可(服务器本身是好的, 用 tools/list 直查可验)。
"""
const BUILTIN_EVAL := """# eval_code 的执行环境

## 两个进程

`process=editor`: 在**编辑器进程**里跑(读写编辑态、操作未运行的游戏场景、查编辑器服务)。
`process=game`: 在**正在运行的游戏进程**里跑(读运行期状态、改变量、触发业务逻辑)。

导出/独立运行时没有编辑器进程, 此时 `process=game` 指"本进程"。

## 新鲜度闸门(只在 process=game 生效)

引擎**不会热重载游戏进程里的脚本**。改过 .gd 之后:
1. 工具会先尝试把磁盘版本热重载进去;
2. 对"已有既存实例的脚本"和"全局类", 热重载是**不可靠**的, 于是直接拒绝执行并返回
   `error_category = stale_code`;
3. 此时正确做法是 `game_control(action=start)` 重启游戏再验, 而不是 `allow_stale=true`。
   `allow_stale` 只给"只读排查"用 —— 拿它验证改动是否生效会得到假结论。

## 代码形状

传的是**方法体**(缩进由服务器处理), 用 `return` 交回值。支持 `await`, 超时
`timeout_ms` 默认 8000、上限 15000。节点访问用 `/root/...` 或
`get_tree().current_scene.get_node(...)` —— eval 实例不是场景节点, 相对路径不指向你的场景。

## 副作用

这是**真执行**: 会改状态、触发信号、走进业务逻辑(扣血/存档/切场景)。重复调用会叠加副作用。
纯观测优先用专用只读工具(get_scene_tree / get_node_info / get_logs / perf / get_interactables),
它们不会因为"多看一眼"改变游戏状态。
"""
const BUILTIN_TESTS := """# run_tests: 默认在独立子进程里跑

## 两层: 子进程隔离 + job 轮询

- `process=editor`(默认)**不在编辑器进程里跑**: 起一个全新的 headless 子进程(同一个 project.godot),
  跑完经 `--report=<json>` 回传结构化结果。
  为什么必须这样: 编辑器进程内的 TestRunner 会 `ResetTool.all()` 复位静态态、挂自己的 logger
  抢走错误计数、整段占住主循环 —— 与用户/别的 agent 正在改的东西相撞, 而排队解决不了(同一个进程)。
- 只有需要断言**编辑器内存态**(打开的场景/选中节点)时才 `in_process=true`; 那会把编辑器静态态复位。
- 子进程读**磁盘**上的脚本与场景: 编辑器里未保存的改动不会被测到, 所以"边改边测"先 `save`。

## 为什么还是 job

全量测试可能跑几十秒到几分钟, 而 MCP 客户端有请求超时。所以:
- `wait_sec`(0..25) 是"我愿意在这个调用里等多久"; 窗口内跑完 → 直接返回完整汇总;
- 没跑完 → 返回 `{job_id, running: true, ...}`, 之后用 `job_wait(job_id)` 轮询 ——
  它**固定等 28 秒**且不会重跑任务, 完成即带完整结果返回; 别用 sleep 循环去猜。
- `timeout_sec`(默认 1800, 0=不限)是**子进程**硬超时: 到点杀进程并判失败(附输出尾部), 不会拖住编辑器。
- 进程内的运行器另有整轮硬超时 `dev_framework/test/hard_timeout_sec`(默认 1800, 0=不限): 到点不再启动新方法,
  余下的记进 `not_run`(**未执行, 不算失败**)并以 `aborted=true` 收尾。它不再复用 job 的判死常量。

## 慢用例

- 用例覆写 `is_slow() -> true` 标记分钟级用例(整场回放/实战对拍)。
- 选择器: `"fast"`(默认, 同不传)=只跑快用例, `"slow"`=只跑慢用例, `"all"`=快+慢全跑; 显式点名(`script="test_game_replay"`)一律照跑, 不受慢用例过滤影响。
- 被跳过的慢用例在结果里单独列出(`SLOW` 段), 不算跳过也不算失败。

## 报告

子进程由 `run_headless` 用 `--report` 写; 游戏进程 / `in_process` 由运行器自己写。两者都落在
`user://mcp_test_runs/<pid>_<mode>/report_<时间戳>.json`(每类保留 12 份) —— job 超时或客户端断线时,
这是唯一还能取回明细的地方。
- `job_cancel` 会**真的杀掉子进程**(不只是改标记): 结果 `cancelled=true`、`ok=false` —— 那是
  "没跑完", 不是"测试失败"。

## 结果字段

`mode=child_process` / `isolated=true` / `exit_code` / `total|passed|failed` / `text` /
`report_path` / `log_path` / `command`。报告缺失时带 `report_missing=true` 与 `log_tail`
(最常见原因: 子进程在跑用例之前就崩了)。

## 归属

job 记 `owner`(调用方标识, 用 `whoami` 查自己的)。`job_cancel` 只能取消自己的; 取消别人的会回
`error_category=conflict` 并给出对方 owner, 确认要打断才 `force=true`。
job 状态存在**启动它的进程**里, 进程重启即蒸发 —— 此时 `job_wait` 明确报找不到, 不会假装成功。

## 段落与跳过

`process=editor`: 只跑进程无关用例。`process=game`: 跑 need_game_process 用例(没有运行中的
游戏时会自动启动一个; 这段本来就在**游戏进程**里跑, 不碰编辑器)。`process=both`: 编辑器段(默认同样
子进程)+ 游戏段并合并。被跳过的用例在 `skipped` 里带原因(例如"需要游戏进程"), 别当成通过。
"""
const BUILTIN_SIM := """# UI 自动化: ref 语义与三类注入路径

## 先查后点

`get_interactables` 返回的 `ref`(e1/e2...)是**服务端解析的实时位置**, 不是坐标快照。
界面在查询后有动画/位移, 用 ref 点击仍然命中; 若报"未知 ref", 说明界面已变, 重新查一次。

## 三条注入路径(工具替你选, 但知道差别才不会误判)

1. **普通 2D 控件**: 按 window 坐标注入鼠标事件, 走完整 GUI 链路(悬停/焦点/按下/释放)。
2. **子视口里的 UI**(贴在 3D 显示器/平板上的那种): 事件**直接 push_input 进那个 SubViewport**。
   它不在窗口 GUI 层, 只按主窗口坐标点永远点不到 —— 这类元素只能靠 ref, x/y 无解。
3. **3D 物体**: 刻意**不给矩形/坐标**(3D 投影点随相机漂移, 算出来的坐标必然漂)。
   工具改为在物体自身激活一次(`activate()` 若存在, 否则 mouse_down + mouse_up)。

## 各类工具的边界

- `simulate_click` / `simulate_scroll`: 真注入输入事件, 走业务链路。重复调用 = 重复触发。
- `simulate_text`: **不注入按键**, 直接调控件的 `insert_text_at_caret` —— 否则中文进不去。
  所以它验证的是"输入之后的业务链路"(校验/提交/回填), 不是输入法本身。
- `simulate_key`: 只认工具内置的键名表(space/enter/escape/tab/方向键/修饰键/单字符)。
"""
## 多调用方总览: 哪些护住了、哪些没有(工具描述里只留关键约束, 长文在此)。
const BUILTIN_MULTI := """# 多个调用方同时操作一个项目

一个实例通常服务一个"人", 但可能同时连着多个 AI / 子代理。下面按"会不会丢东西"排序。

## 已经护住的

| 场景 | 机制 |
|---|---|
| 同时改同一个文件 | `write_file(if_match=...)`: 条件不满足**一个字节都不写**, 回 `conflict` + `current_hash` |
| 别人在我们读之后改了场景文件, 我们点保存 | **场景基线**: 保存前比对磁盘 hash, 不一致 → `conflict`, 整份覆盖不会发生(启动时给已打开场景补基线, 之后每个场景"第一次被看见"时再懒补一条) |
| 改一个项目设置把别人的设置写回去 | **project.godot 基线**: `project_setting` / `set_main_scene` 前比对(启动时就建立) |
| 别人 `open_scene` 换了当前场景, 我们的编辑/保存落错地方 | 写场景类工具与 `save` 的 `scene` / `path` 前置条件 |
| 同时跑两个长任务(全量测试/原生构建) | **单飞**: 第二个默认不启动(`started_now=false`), `queue=true` 排队 |
| 别人取消我跑到一半的测试/构建 | **job_token**(启动时返回的一次性凭据) + owner 归属: 凭据对得上才放行, 都对不上且不是自己的要 `force=true` |
| 我的测试把编辑器/别人的静态态复位了 | `run_tests` 默认在**独立 headless 子进程**里跑, 读磁盘代码 |
| 别人停掉我正在调试的游戏 | `game_control(action=start)` 返回 `game_token`; stop 与 start 的自动重启都按 token/owner 校验 |

## 身份: 默认是 shared(多代理必读)

身份有两条来源, 都不需要会话(2026-07-28 已取消 `Mcp-Session-Id`):

- **自动**: 客户端在每条请求的 `_meta["io.modelcontextprotocol/clientInfo"]` 里自报 `name`/`version`,
  服务器据此得到 `name@version` 的 actor。现代 SDK 都会发; 没发的客户端仍落到 `shared`。
- **显式**: 工具参数 `actor=(你的名字)`, 优先级高于自动身份。

`shared` 的语义是"未知身份, 不参与判定": 此时 `job_cancel` / `game_control(stop)` 的归属校验
**等于没开** —— 任何调用方都能掐掉别人的任务, 而且不报错。多代理场景请用下面三种办法之一:

1. **job_token / game_token(推荐)**: 启动长任务或游戏时, 结果里带一次性凭据。取消/停止时带上它,
   服务器比对的是凭据本身, 与客户端发不发会话头无关。别把它当秘密存到别人看得到的地方, 它等于所有权。
2. **显式传 actor**: 每次调用都带 `actor=(你的名字)`, 服务器据此判"是不是我起的"。依赖调用方自觉, 但查得快。
3. **谁也没证明 = 一律拒绝**: 归属证明不了时 `job_cancel`/`game_control(stop)` 会回 `conflict`, 要你按
   ①token ②actor ③claim ④force 的顺序补证明。这是刻意选的:**破坏性操作宁可要一次显式确认, 也不静默放行**。

## 忘了存 job_token 怎么办(认领)

`job_cancel(job_id, claim=true)` 是**恢复路径**, 只在"归属本来就不可能验证"(owner 为空或 shared)时生效:

- 先到先得: 第一个带 `claim=true` 的调用方取得该 job 的认领权, 结果回 `verified_by=claim` 与 `claimed_by`;
- 有记录: 认领会写进 job 的 `claimed_by` 与 `MCP.log`, 事后查得出是谁动的;
- 认领过的 job 再被别人认领会**拒绝**并报出当前认领者;同一个 actor 重复认领是幂等安全操作;
- **不绕过具名 owner**: 任务是 `actor=alice` 起的, 你 `claim=true` 也没用 —— 那不是"不可验证", 是明确属于别人。

另一条核对途径: `job_wait(job_id, job_token=...)` 会回 `token_matched`(匹配时回显 `job_token`), 用来确认
"手里的 id 与 token 是不是配套", 不会因此获得所有权。

`whoami` 会给出 `actor`、`identity_warning`(你是 shared 时出现)、以及 `registry`(工具数/世代/坏域/需重启文件);
`job_list` 的每一项也有 `owner_verified`, `job_cancel` 成功时会报 `verified_by`(token/actor/none)。

## 该怎么配合

1. 先 `whoami` 确认身份: `actor` 是不是 shared? 是就显式传 `actor` 或改用 token。
2. 启动长任务后**存下 `job_token`**; 取消时带上。启动游戏后存下 `game_token`, 停止时带上。
3. 读-改-写一律带 `if_match`; 收到 `conflict` 就重新读, **不要**用同一 hash 盲重试。
4. 长任务用 `wait_sec=0~5` 拿 `job_id` 再 `job_wait`; 要排队就 `queue=true`。
5. 场景类写操作带 `scene`; 保存带 `path`。
6. 边改边测: 先 `save`(子进程读磁盘), 别在全量测试里用 `in_process=true` 去碰别人的编辑器状态。

## 还没护住(必须知道的边界)

- **编辑器的"当前场景"本身没有锁**: 只能靠 `scene` 前置条件发现"已经变了", 不能阻止别人换。
- **撤销栈是共享的**: `undo_redo` 撤的是该场景根上的全局栈, 可能撤掉别人的编辑。
- **截图/预览产物按时间裁剪**(最多 32 个): 并发截图会挤掉旧文件, 别把路径当长期凭据。
- **同一项目的多个编辑器实例默认共享 user://**: 目录由 project.godot 的 `config/name` 决定(本项目 =
  `%APPDATA%/Godot/app_userdata/DEVFramework`), 同名副本会写到同一个目录。**这是引擎行为, 不必写代码**,
  在副本的 project.godot 里加两行即可(或用 `project_setting` 写两次):
  ```
  application/config/use_custom_user_dir=true
  application/config/custom_user_dir_name="DEVFramework_lane2"
  ```
  实测(Godot 4.7.2): 之后该副本的 `user://` = `%APPDATA%/DEVFramework_lane2`; 不设时仍是
  `%APPDATA%/Godot/app_userdata/DEVFramework`。4.7.2 **没有** `--user-data-dir` 之类命令行开关
  (`--help` 实测), 所以隔离只能走这两项设置。`.godot` 导入缓存本来就在工程目录内, 副本首次打开
  会自己重建(只是一次性慢, 不需要共享)。
- **写工具不得引入 await**: 写工具(MCPFileTools / MCPSceneTools / MCPProjectTools 的 handler)
  目前**一处 await 都没有**, 而 Godot 是单线程 —— 没有 await 的 handler 在同一帧内跑完,
  两个并发调用不可能交错, 也就不需要进程内锁。这条不变量一旦被破坏(有人在写 handler 里 await 一帧),
  就必须改成 job 模型或加显式队列, 否则会出现"读到一半被别人改掉"。
- **框架代码目录是共享的**: 一边改 `addons/` 一边用工具, 另一侧进程会处于"磁盘新、内存旧"的半新半旧
  状态(stale_code / 注册表半更新)。改完再 `restart_editor` / `refresh_tools`。
- **基线只覆盖"服务器看见过的"对象**: 场景基线在启动时给已打开场景补一次, 之后靠"第一次被看见"
  (open_scene / get_scene_tree / save / 各种场景工具)懒补。若某人从打开到保存全程没经过任何 MCP 调用,
  这条就还是证明不了冲突 —— 真要把这种情况也护住, 只能走独立副本(见下方 user:// 隔离)。
- **没有跨进程租约**: 不提供"抢占某个文件/场景"的租约。需要强隔离请用独立副本或独立实例
  (见 docs/instances)。
- **转发会带身份, 但只带得出"你传了什么"**: hub 转发到成员实例时会把 actor 写进请求的
  `_meta["devframework/actor"]`; actor 是 shared 时**不带**(带了等于伪造)。所以跨实例时,
  显式 `actor` 或 token 仍然是最可靠的。
- **token 不会出现在 `job_list`/`job_wait` 里**: 服务器只在启动那一刻回给你。丢了就只能靠 `force` 或等它跑完。
"""
const BUILTIN_CONV := """# 本 MCP 服务器的工具契约约定

## 命名

`get_*` 读、`set_*` 写、`list_*`/`search_*` 枚举、`simulate_*` 注入输入。
读写合一或多动作的工具用参数区分, 名字取动词(`save(scope=scene|all)`、
`crash_report(scope=exits|full)`、`resource_inspect(mode=tree|thumbnail|render)`)。

## 错误分类(error_category)

结果里的 `error_category` 决定调用方该"改参数"还是"等一等"还是"重启":

| 分类 | 含义 | 正确反应 |
|---|---|---|
| validation | 参数/前置条件不满足 | 按 message 改参数, 重试无意义 |
| transient | 临时失败 | 重试 |
| game_stopped | 游戏没跑 | `game_control(action=start)` |
| game_breaked | 游戏被断点/脚本错误暂停 | `game_control(action=continue)` |
| stale_code | 磁盘改了但进程还是旧代码 | `game_control(action=start)` 重启 |
| conflict | 你要写的东西在你读取之后已被别人改动 | 重新读, 合并后用新 hash 重试(别用同一 hash 盲重试) |
| internal | 服务器内部错误 | 看日志, 别盲目重试 |

## 并发写入(乐观并发)

多个调用方(多 AI / 多子代理)可能同时读写同一个工程, 而 `write_file` 是整份覆盖。
约定:

- `read_file` / `read_file(probe=true)` / `write_file` 的结果都带 `content_hash`(整文件 sha256,
  形如 `sha256:ab12...`)。
- `write_file(if_match=...)` 三种取值: 传旧 `content_hash`(仅当内容没被人改过才写)、`"*"`
  (仅当文件已存在)、`"absent"`(仅当文件不存在, 安全新建)。
- 条件不满足时**一个字节都不写**, 返回 `error_category=conflict`, 结果里带 `current_hash` 与
  `wrote_bytes=0`。拿 `current_hash` 重新读 → 合并 → 用新 hash 重写即可。
- 落盘是"同目录临时文件 + rename"的整份替换: 不会出现被清空或写了一半的文件, 故拿到
  `content_hash` 就确实对应一份完整内容。

## 共享编辑器: 一个实例只有一个"当前场景"

同一实例上可能同时连着多个调用方(多 AI / 多子代理), 而编辑器状态是**共享**的:

- `open_scene` 换掉的是全局"当前编辑场景", `save(scope=scene)` 存的也是它。别人一次
  `open_scene` 就能让你的后续改动/保存落到**另一个场景**上, 而且**不报错**。
- 所以写场景类工具(`add_node` / `remove_node` / `set_node_property` / `apply_scene_edits` /
  `call_node_method` / `undo_redo`)支持可选 `scene`: 声明"我以为当前是哪个场景", 不符就回
  `error_category=conflict` 且**一个改动都不做**; `save(scope=scene)` 同理用 `path`。
- 撤销历史按场景根取: 换了场景, Ctrl+Z 撤的是别人那个场景的栈。
- 要真正并行(各自开场景/各自跑测试), 用**不同项目实例** + `use_instance` 路由。一个编辑器实例
  不可能同时编辑两个场景, 这是引擎约束, 工具层绕不过去。

## 整份写: 磁盘被外部改过就拒绝

编辑器有两处是"把内存整份写回文件", 覆盖是**静默**的 —— 多调用方下这是最容易"不报错就丢改动"的路径:

- **场景保存**(`save`): 打开场景时记下磁盘 hash(基线), 保存前重算; 不一致 → `error_category=conflict`
  + 两边 hash + `saved=false`, **一个字节都不写**。`scope=all` 时任一场景冲突就整体不存(不会存一半)。
- **project.godot**(`set_main_scene` / `project_setting` / `save(scope=all)`): 它本来就是整份写, 改一个键
  会把别人的键一起写回旧值。基线不一致 → `conflict` + `wrote_bytes=0`。引擎没有"重新读取设置再合并"
  的接口, 所以这里**只能拒绝不能合并**: 让编辑器重启读到磁盘上的新设置后再改。
- 两者的逃生口都是 `force=true`, 也都支持显式 `if_match`(与 `write_file` 同一套三形态)。
- `write_file` 改了一个正被编辑器打开着的场景时, 结果带 `editor_copy_stale=true`: 编辑器内存里已是旧版,
  它下一次保存会被上面这道闸拦住。要让编辑器接受磁盘内容, 先 `open_scene` 重新加载。

## 长任务单飞

`run_tests` / `build_native` 同一时刻只跑一个(它们改的都是共享状态):

- 默认: 已有任务在跑时**不启动你的任务**, 结果里 `started_now=false`、`already_running=true`,
  附的是**别人**的 job 快照 —— 不要把它当成自己的结果。
- `queue=true`: 先排队等前一个结束(最多 20s)再启动。
- 只有 `started_now=true` 的返回才是你自己的任务; 不确定就 `job_list` 看 `active` 是谁。

每个 job 都记 `owner`(调用方标识, 见 `whoami`), 启动时还返回一次性 `job_token`, `job_list` 每条带 `mine`/`owner_verified`:

- `job_cancel` **只取消能证明是自己的**: 判据是 ①`job_token` 对得上, 或 ②`actor` 具名且与 owner 相同。
- 两者都证明不了(包括客户端不发会话头导致全叫 `shared` 的情况)时**拒绝**, 回 `conflict` +
  `token_matched=false` + 恢复顺序(①token ②actor ③claim ④force)。确实要打断别人的任务才 `force=true`。
- 忘存 token 的恢复路径: `claim=true` —— 仅当 owner 为空/shared 时先到先得认领(记入 `claimed_by` 与日志);
  具名 owner 的任务认领无效, 那种情况下才需要 `force=true`。
- 显式传了 token 却不匹配 → 直接拒绝(不会退化成 force 兜底): 那说明拿错了凭据。
- `game_control(action=stop)` 同一套: 停别人的调试游戏(及其 start 时的自动重启)要 `game_token` 或 `force=true`。
- 身份默认由客户端在 `_meta` 里自报的 clientInfo 推导(`name@version`); 没自报的客户端
  落到 `shared` —— 这就是为什么 token 是主渠道, actor 只是辅助。

## 多实例路由

每个工具都有可选 `instance`(实例 id / 唯一前缀 / 端口号), 省略则用 `use_instance`
设的默认目标、没设过就作用于本实例。**目标不在线时报错而不是就地执行**。
详见 resources: devframework://docs/instances。

## 注解语义

- `readOnlyHint`: 不改任何状态(纯观测)。
- `destructiveHint`: 改动不可轻易撤销/不可重建(删文件、删节点、启动进程)。
  未登记的写工具**默认按破坏性处理**, 由客户端决定要不要弹确认。
- `idempotentHint`: 重复调用结果等价(重放安全)。

## 长任务

可能超过客户端超时的动作(构建、全量测试)返回 `{job_id, running: true}`, 用 `job_wait` 轮询,
`job_cancel` 取消。job 状态在启动它的进程里, 进程重启即消失。
"""


const BUILTIN_INSTANCES := """# 多实例路由: instance 参数到底怎么填

## 为什么有这个参数

装了本框架的多个 Godot 编辑器**共用一个端口**(默认 9988), 请求先到 Hub, 再由 Hub 转给目标实例。
所以每个工具都有可选 `instance` —— 它不是业务参数, 是"这条命令发给谁"。

## 三种填法

1. 实例 id, 形如 `MyGame@a1b2c3d4`(项目名 + 进程短哈希)—— 最精确, 先 list_instances 拿。
2. 唯一前缀, 形如 `MyGame` 或 `a1b2c3` —— 只在该前缀能唯一命中一个实例时成立。
3. 端口号, 形如 `9988` —— 直连那个实例的端口。

**不知道怎么填就先 `list_instances`**, 它只列在线的。

## 省略时的行为

- 用 `use_instance` 设过的**默认目标**(跨重启保留);
- 没设过默认目标 → **本实例**(也就是 Hub 自己所在的编辑器)。

默认目标存在但**此刻离线** → 直接报错, **不会**悄悄就地执行。理由: 宁可这次失败,
也不要改错项目。错误正文里会给出恢复动作(看看 list_instances / 重设默认目标)。

## 歧义

唯一前缀命中多个实例时, 报"有歧义"并列出候选; 与"实例不存在"是**两种不同错误**,
不要用同一个 catch 一起处理。

## 不参与路由的工具

`list_instances` / `use_instance` 自己就在操作"实例"这个维度, 没有 instance 参数,
永远在收到请求的进程上执行。

## 成员进程

被转发的那个进程没有路由能力(它只是被转发的一端), 直连它的端口时 instance 无效。
"""


const BUILTIN_PROTOCOL := """# 本服务器对外暴露的 MCP 能力面

协议版本 **2026-07-28**(无握手、无会话、无 GET 流)。每条请求自带版本与客户端能力。

## 四种"取信息"的方式, 按成本从低到高

| 方式 | 成本 | 用途 |
| --- | --- | --- |
| resources/read 固定 uri | 一次往返, 无工具调用 | 内置长文(本文这类) |
| resources/templates/list + 读模板 uri | 同上 | godot:// 活数据, 等价于一次只读工具调用 |
| prompts/get | 同上 | 整段工作流(见 prompts/list), 人也能点选 |
| tools/call | 有副作用时要确认 | 真正动手改东西 |

## prompts

prompts/list 里是**工作流入口**, 不是工具: 首次接入、诊断崩溃、加 System、跑测试、复查改动、
多实例排障、性能定位、导入资源、加 Def。每个 prompt 带参数(可省略), 正文就是该场景的标准步骤。
模型自己写步骤也能做, 但会漏掉"先取证再改"这类顺序约束 —— 这正是 prompt 存在的理由。

## skills

skills/list 把同一批内置文档以 skill 目录形式暴露(skill://<slug>/SKILL.md), 供声明了
io.modelcontextprotocol/skills 扩展的宿主按需加载。内容与 resources 完全同源。

## 工具集(渐进披露)

默认**全部工具可用**。上下文太挤时 enable_toolset(toolset="core,runtime") 可收窄,
服务器会立即发 notifications/tools/list_changed, 并在返回体里带 added_tools(这次新可见工具的完整定义)。
后者是给"从不重拉 tools/list"的客户端的兜底: 收窄可以只靠通知, 放开则建议直接用返回的 schema。

## 订阅(subscriptions/listen)

想被"清单变了"主动推醒就用它: 发一次 subscriptions/listen, 带 notifications 过滤表,
响应本身是长连 SSE。服务端只在客户端声明过的类型上推送。

## 长任务

run_tests / build_native 这类长任务返回 job_id, 用 job_wait 轮询、job_cancel 取消。
这是本服务器唯一的长任务面。刻意**不声明** io.modelcontextprotocol/tasks 扩展: 那要求
tools/call 直接回 CreateTaskResult 形状, 与 job_* 并存等于两套长任务表示; 而当前没有任何
宿主支持该扩展, 拿不到实际收益, 不如把状态面收敛成一套。

## 破坏性操作的人机确认

delete_file / move_file / remove_node / eval_code / restart_editor / launch_project / build_native
在客户端声明支持 elicitation 时会先回 resultType="input_required", 由宿主问人; 人同意后客户端带
inputResponses + requestState 重试原请求即可。不支持 elicitation 的客户端按直接执行处理
(annotations 里的 destructiveHint 仍会提示宿主)。开关: dev_framework/mcp/confirm_destructive(默认 true)。
"""


## 清空(每轮工具注册前由 MCPDevServer 调用, 与 _reset_tools 同节奏)。
static func clear() -> void:
	_docs = []


## 合并一批文档。uri 重复时后者覆盖前者(便于同一 provider 分多次声明)。
static func register(docs: Array) -> void:
	for d in docs:
		if not (d is Dictionary):
			continue
		var doc: Dictionary = d
		if str(doc.get("uri", "")).is_empty() or str(doc.get("content", "")).is_empty():
			continue
		var i := _index_of(str(doc["uri"]))
		if i >= 0:
			_docs[i] = doc
		else:
			_docs.append(doc)


## resources/list 的响应体。
static func list_all() -> Array:
	var out: Array = []
	for d in _docs:
		out.append({
			"uri": d["uri"],
			"name": str(d.get("name", d["uri"])),
			"description": str(d.get("description", "")),
			"mimeType": str(d.get("mimeType", "text/markdown")),
		})
	return out


## resources/read 的 result 体。成功 {contents:[...]}; uri 未知返回空字典(由服务器回 -32602)。
static func read(uri: String) -> Dictionary:
	var d := _doc_for(uri)
	if d.is_empty():
		return {}
	return {
		"contents": [{
			"uri": uri,
			"mimeType": str(d.get("mimeType", "text/markdown")),
			"text": str(d.get("content", "")),
		}],
	}


## uri → 文档: 支持固定 uri 与 skill://<slug>/SKILL.md 两种形态。
static func _doc_for(uri: String) -> Dictionary:
	if uri.begins_with(SKILL_SCHEME):
		return _skill_doc(uri)
	var i := _index_of(uri)
	return {} if i < 0 else _docs[i]


## ======= 资源模板 =======
## 只列**带变量**的 URI: 固定 URI 已经在 resources/list 里, 再列一遍是重复。
## godot:// 的模板由服务器展开成活数据(转调对应工具), 这里只声明形状。
static func templates() -> Array:
	return [
		{"uriTemplate": "devframework://docs/{slug}", "name": "框架约定文档",
			"description": "按 slug 直取一份内置长文, 免去先 list 再 read", "mimeType": "text/markdown"},
		{"uriTemplate": "godot://scene/tree/{max_depth}", "name": "当前场景树",
			"description": "只读: 按深度取当前编辑场景的节点树(等价于一次 get_scene_tree)", "mimeType": "text/plain"},
		{"uriTemplate": "godot://node/{path}", "name": "节点详情",
			"description": "只读: 单个节点的属性快照(等价于一次 get_node_info)", "mimeType": "text/plain"},
		{"uriTemplate": "godot://script/{path}", "name": "脚本内容",
			"description": "只读: res:// 下脚本正文(等价于一次 read_file)", "mimeType": "text/plain"},
	]


## 所有可读 URI(补全候选)。
static func uris() -> Array:
	var out: Array = []
	for d in _docs:
		out.append(str(d["uri"]))
	for t in templates():
		out.append(str(t["uriTemplate"]))
	return out


## ======= skills(同一份文档的第二种视图) =======
## 不另存一份内容: skill 目录就是内置文档本身, SKILL.md 的正文 = 文档正文, 清单里只有它一个文件。
## 这样"给人看的文档"和"给 agent 加载的 skill"不会漂移。

const SKILL_SCHEME := "skill://"
const SKILL_FILE := "SKILL.md"

static func skills_list() -> Array:
	var out: Array = []
	for d in _docs:
		var entry := _skill_entry_of(d)
		if not entry.is_empty():
			out.append(entry)
	return out


static func skill_entry(uri: String) -> Dictionary:
	var d := _skill_doc(uri)
	return {} if d.is_empty() else _skill_entry_of(d)


static func _skill_entry_of(doc: Dictionary) -> Dictionary:
	var slug := str(doc.get("uri", "")).get_file()
	if slug.is_empty():
		return {}
	var content := str(doc.get("content", ""))
	var skill_uri := "%s%s/%s" % [SKILL_SCHEME, slug, SKILL_FILE]
	return {
		"uri": skill_uri,
		"frontmatter": {"name": slug, "description": str(doc.get("description", doc.get("name", "")))},
		"resources": [{
			"uri": skill_uri,
			"digest": _digest(content),
			"size": content.to_utf8_buffer().size(),
		}],
	}


## skill://<slug>/SKILL.md → 对应文档; 其余形态返回空。
static func _skill_doc(uri: String) -> Dictionary:
	if not uri.begins_with(SKILL_SCHEME):
		return {}
	var parts := uri.substr(SKILL_SCHEME.length()).split("/", false)
	if parts.size() != 2 or parts[1] != SKILL_FILE:
		return {}
	for d in _docs:
		if str((d as Dictionary).get("uri", "")).get_file() == parts[0]:
			return d
	return {}


static func _digest(content: String) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update(content.to_utf8_buffer())
	return "sha256:" + ctx.finish().hex_encode()


## ======= 内置文档(本框架自带的"长文档在此, 别塞进工具描述") =======
## 为什么要有它: tools/list 是**常驻**开销(每个会话开始都要交一次全部工具的 description+schema),
## 而 resources 是**按需**的 —— 只有真要按这份说明操作时才读。
## 所以凡是"背景/为什么/例外/踩坑"这类长文都放这里, 工具描述只留"什么时候用、关键约束"。
## 这些 uri 是稳定契约(工具描述里直接引用了它们), 改名等于改 API。
static func register_builtin() -> void:
	register([
		{
			"uri": "devframework://docs/refresh_tools",
			"name": "什么时候 refresh_tools 有用、什么时候必须重启",
			"description": "工具注册表热重建的适用范围与 schema_fingerprint 判据",
			"content": BUILTIN_REFRESH,
		},
		{
			"uri": "devframework://docs/eval_code",
			"name": "eval_code 的执行环境与新鲜度闸门",
			"description": "editor/game 双进程差异、stale_code、await 与副作用边界",
			"content": BUILTIN_EVAL,
		},
		{
			"uri": "devframework://docs/run_tests",
			"name": "run_tests: 子进程隔离 + job 模型",
			"description": "默认 headless 子进程(in_process 才原地跑)、wait_sec/timeout_sec、job_wait 固定 28 秒、取消会杀子进程",
			"content": BUILTIN_TESTS,
		},
		{
			"uri": "devframework://docs/simulate_ui",
			"name": "UI 自动化: ref 语义与三类注入路径",
			"description": "window/subviewport/3d 的差别, 为什么 3D 不给坐标",
			"content": BUILTIN_SIM,
		},
		{
			"uri": "devframework://docs/multi_caller",
			"name": "多个 AI / 子代理同时操作一个项目: 哪些已护住、哪些没有",
			"description": "归属(actor/owner)、整份写闸门、长任务单飞+排队、测试子进程隔离、尚未覆盖的边界",
			"content": BUILTIN_MULTI,
		},
		{
			"uri": "devframework://docs/conventions",
			"name": "本 MCP 服务器的工具契约约定",
			"description": "命名、错误分类 error_category、instance 路由、job 模型、只读/破坏性标注",
			"content": BUILTIN_CONV,
		},
		{
			"uri": "devframework://docs/instances",
			"name": "多实例: instance 参数怎么填、省略时打给谁、离线为何报错",
			"description": "实例 id / 前缀 / 端口三选一, 默认目标与歧义判定",
			"content": BUILTIN_INSTANCES,
		},
		{
			"uri": "devframework://docs/protocol",
			"name": "本服务器对外暴露的 MCP 能力面",
			"description": "协议版本、prompts、skills、资源模板、工具集、订阅、长任务 —— 各自是什么、什么时候用",
			"content": BUILTIN_PROTOCOL,
		},
	])


static func _index_of(uri: String) -> int:
	for i in _docs.size():
		if str((_docs[i] as Dictionary).get("uri", "")) == uri:
			return i
	return -1
