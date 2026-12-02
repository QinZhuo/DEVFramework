@tool
extends RefCounted
## ======= 进程级共享状态(跨"域脚本重编译"存活) =======
##
## 为什么必须单独一个文件, 而不是留在各域脚本的 static var 里:
##   * MCPDevServer 用 _mod() 按磁盘**重编译**域脚本, _reset_tools() 还会清 _mod_cache ——
##     每次重建都得到全新的 GDScript 对象, 它自己的 static var 一并归零;
##   * 更隐蔽的是同一份逻辑会同时存在两份对象: 域里 const preload 的那份(ResourceLoader 缓存)
##     与 _mod() 重编译出来的那份, 两边的 static var 互不相通 —— 往 A 写、从 B 读, 看起来"没生效"。
## 所以"必须跨重建/跨副本存活"的状态只能放在**只经 preload/ResourceLoader 加载**的模块里:
## 无论谁重编译域, 拿到的都是同一个对象。
##
## 放什么: 保存基线(证明"磁盘在我读之后被改过")、游戏启动凭据(证明"是我起的")。
## 不放什么: 工具表、注册表世代、会话表 —— 那些属于 MCPDevServer 节点实例, 本来就不该跨实例共享。

## res://xxx.tscn -> "sha256:<hex>"(场景保存基线; 由各场景工具与 start_editor 补种)
static var scene_baselines := {}

## project.godot 的基线哈希(整份写的共享文件, 只能证明冲突不能合并)
static var project_baseline := ""

## 谁起的游戏进程 / 起它时签发的 token(证明"停止请求来自启动方")
static var game_owner := ""
static var game_token := ""

## 本会话 spawn 出来的独立游戏进程 pid(联机多客户端)。
## 与 F5 起的那个不同: 它们没有调试线, 停要靠 OS.kill(pid), 故必须记下来才能收尾。
static var spawned_game_pids: Array[int] = []
