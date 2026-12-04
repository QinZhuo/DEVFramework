@tool
extends RefCounted
## ======= 跨域共享的编辑器环境辅助 =======
## 编辑器专属 API 收口在此: 各域文件禁止反向引用 MCPDevServer, 但又都要取编辑根节点/起停场景。
## 场景游标守卫也放这里: 场景域与资源域(save)都要用, 各自拷一份必然漂移。

const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")
## 保存基线必须放在**跨域重编译存活**的进程级模块里: 域脚本的 static var 会在每次 refresh_tools
## 重建时归零, 而且与 const preload 的那份互不相通(详见 MCPProcessState.gd 的说明)。
const ProcessState := preload("res://addons/DEVFramework/MCP/MCPProcessState.gd")

## 编辑器是否处在"暂时不适合改工程"的状态。返回非空即理由(直接进错误文案), 空 = 可以改。
## 只在编辑器进程里被调用: 这里有 EditorInterface 引用, 故整份脚本只经 _mod() 取用。
static func busy_reason() -> String:
	var fs := EditorInterface.get_resource_filesystem()
	if fs != null and fs.is_scanning():
		return "编辑器正在重扫/导入资源"
	return ""


## 当前正在编辑的场景根节点(编辑器模式)或运行中场景(运行时模式)。
## 编辑器侧域只需编辑器分支; 运行期分支是给同一段代码在游戏进程里复用。
static func edited_root() -> Node:
	if Engine.is_editor_hint():
		var root := EditorInterface.get_edited_scene_root()
		# 懒补场景基线: 编辑器重启后"打开的场景"往往比插件启动更晚恢复(实测 Showdown 项目启动时
		# get_open_scenes() 为空), 单靠 start_editor 的种子会漏。这里几乎每个场景工具都会经过,
		# 且已有基线时只是字典查询, 没有额外 I/O。
		if root != null:
			ensure_scene_baseline(str(root.scene_file_path))
		return root
	var tree := Engine.get_main_loop() as SceneTree
	return tree.current_scene if tree else null


## 以调试模式启动指定场景(等效 F5)。编辑器专属 API 收口于此, 主服务器文件因导出需零编辑器引用。
static func play_custom_scene(path: String) -> void:
	EditorInterface.play_custom_scene(path)


static func is_playing_scene() -> bool:
	return EditorInterface.is_playing_scene()


static func stop_playing_scene() -> void:
	EditorInterface.stop_playing_scene()

## ======= 场景游标: 全局资源的前置条件 =======
## 同一个编辑器实例只有一个"当前编辑场景": open_scene 会换掉它, save(scope=scene) 存的就是它。
## 多个调用方共用一个编辑器时, 后开场景的那次会悄悄改掉前一个人的目标 —— 前一个人随后改/存的是
## 别人的场景, 而且**不报错**。
## 为什么不用锁: 这些 handler 之间没有 await, 单线程下本来就整段原子, 加锁没有意义;
## 真正会丢的是"跨调用的意图"。所以让调用方声明"我以为当前是哪个场景", 不符就拒绝(conflict) ——
## 与 write_file 的 if_match 同一个思路, 只是把前置条件的对象从文件内容换成了编辑器游标。

## 当前编辑场景的 res:// 路径; 没有打开场景时为空串。
static func edited_scene_path() -> String:
	var root := edited_root()
	if root == null:
		return ""
	var path := str(root.scene_file_path)
	# 顺手补保存基线: 这是"第一次看见这个场景"的自然时机, 之后磁盘再变就能对比出来。
	ensure_scene_baseline(path)
	return path


## 把调用方给的场景引用规范化成 res:// 路径(容忍 uid:// 与项目内裸路径)。
static func normalize_scene_path(ref: String) -> String:
	var s := ref.strip_edges()
	if s.is_empty():
		return ""
	if s.begins_with("uid://"):
		return ResourceUID.uid_to_path(s)
	if s.begins_with("res://"):
		return s
	return "res://" + s.trim_prefix("./")


## 场景游标前置条件: expect_raw 为空 = 不加条件(返回 {})。
## 非空且与当前编辑场景不符时返回 conflict 结果, 调用方**直接 return 它**, 不要继续改任何东西。
static func scene_guard(expect_raw: String) -> Dictionary:
	if expect_raw.strip_edges().is_empty():
		return {}
	var expect := normalize_scene_path(expect_raw)
	var current := edited_scene_path()
	if current == expect:
		return {}
	var want := expect if not expect.is_empty() else expect_raw
	return MCPResult.err_conflict(
		"编辑器当前场景与你以为的不一致: 你以为是 %s, 实际是 %s。本次没有做任何改动。" % [
			want, current if not current.is_empty() else "(没有打开任何场景)"],
		"先 open_scene(path=\"%s\") 把场景切回来再重试; 确认就是要作用于当前这个场景时, 省略 scene 参数。" % want,
		{"scene_expected": expect, "scene_current": current})

## ======= 场景文件基线: 编辑器内存 vs 磁盘 =======
## 编辑器里的 save 是"把内存里的场景整份写回", 它不会问磁盘有没有被别人改过 —— 这是多调用方共用
## 一个编辑器时唯一能**不报错就丢掉一整场改动**的路径, 而文件域的 if_match 完全看不见它(那只管
## 文件域自己的读-写)。做法: 打开/保存/写盘时记下当时的磁盘 hash, 保存前再算一次, 不等就拒绝。
## 没有基线时不拦(证明不了冲突): 编辑器刚重启、还没经过本工具打开过的场景就是这种情况, 只能是尽力而为。
## 实际存放在 MCPProcessState.scene_baselines: 域脚本的 static var 会在每次重建时归零,
## 而基线必须跨 refresh_tools 存活, 否则"刷新一下工具表, 保存守卫就悄悄失效了"。


## 记下某个场景文件的磁盘内容 hash(打开/保存/外部写盘后调)。
## 懒补基线: 用户自己在 UI 里打开(没走过 open_scene)的场景原本没有基线, 而 scene_save_guard
## 在没基线时**不拦**(证明不了冲突)。这里在"第一次看见它"时按当前磁盘内容记一条 —— 之后任何外部
## 改动都能被比对出来。已有基线时立即返回, 所以稳态下没有额外 I/O。
## 刻意不 preload MCPFileTools(它会 preload 本文件, 循环预加载会被引擎拒绝), 故这里用
## 同格式的 "sha256:" + 小写十六进制, 与 MCPFileTools.content_hash 完全一致。
static func ensure_scene_baseline(path: String) -> void:
	if not Engine.is_editor_hint():
		return
	var key := path.strip_edges()
	if key.is_empty() or not scene_baseline(key).is_empty():
		return
	if not FileAccess.file_exists(key):
		return
	var raw := FileAccess.get_sha256(key)
	if raw.is_empty():
		return
	ProcessState.scene_baselines[key] = "sha256:" + raw.to_lower()


static func remember_scene_baseline(path: String, hash: String) -> void:
	var key := path.strip_edges()
	if key.is_empty():
		return
	ProcessState.scene_baselines[key] = hash


## 已知基线; 没有则空串。
static func scene_baseline(path: String) -> String:
	return str(ProcessState.scene_baselines.get(path.strip_edges(), ""))


static func forget_scene_baseline(path: String) -> void:
	ProcessState.scene_baselines.erase(path.strip_edges())


## 测试/复位用: 丢掉全部基线。
static func clear_scene_baselines() -> void:
	ProcessState.scene_baselines.clear()


## 保存前校验: 磁盘当前 hash 与基线不一致 ⇒ 别人改过这个文件, 此时保存等于把他那份整份覆盖。
## 返回 {} = 放行; 否则返回现成的 conflict 结果。force=true 跳过(调用方明确知道自己在覆盖)。
static func scene_save_guard(path: String, current_hash: String, force: bool) -> Dictionary:
	if force:
		return {}
	var base := scene_baseline(path)
	if base.is_empty() or current_hash.is_empty() or base == current_hash:
		return {}
	return MCPResult.err_conflict(
		"拒绝保存 %s: 磁盘内容在编辑器加载之后已被别人改动过, 现在保存会把那份改动整份覆盖。\n  编辑器基线: %s\n  磁盘当前:  %s" % [path, base, current_hash],
		"① 先 open_scene(path=\"%s\") 重新加载磁盘版本(编辑器里未保存的改动会丢), 再重做你的编辑; ② 确认要覆盖对方改动时才带 force=true 保存。" % path,
		{"path": path, "expected_hash": base, "current_hash": current_hash, "saved": false})
