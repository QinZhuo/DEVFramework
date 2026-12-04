@tool
extends RefCounted
## ======= 进程级共享状态(跨"域脚本重编译"存活) =======
## 域脚本由 _mod() 按磁盘重编译, 其 static var 每次归零; 且"const preload 的那份"与"重编译的那份"static 互不相通(往 A 写从 B 读 = 没生效)。
## 故必须跨重建存活的状态只能放在只经 preload 加载的模块里。放: 保存基线、游戏启动凭据; 不放: 工具表/注册表世代/会话表(属于服务器节点实例)。
## 放: 保存基线、游戏启动凭据。不放: 工具表/注册表世代/会话表(属于服务器节点实例)。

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
