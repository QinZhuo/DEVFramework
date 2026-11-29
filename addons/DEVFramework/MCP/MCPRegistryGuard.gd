extends RefCounted

## 注册表重建(⑦ 事务化)所需的纯函数: 不持有状态、不碰编辑器, 便于单测。
##
## 为什么需要"事务化": refresh_tools 按**磁盘源码**重编译域脚本, 而坏脚本的失败是静默的 ——
##   * 冷加载: _script_from_disk 的 gd.reload() 失败后回退 ResourceLoader.load, 拿到的**不是 null**
##     而是一个"坏 GDScript 对象"(实测); 于是 _mod(X).register() 在调用那一刻抛运行期错误,
##     注册表建到一半就停 —— 剩下的域一个工具都没注册(历史表现: 8 个场景工具掉出注册表)。
##   * 温热: ResourceLoader 可能回退到缓存里的旧对象, 于是"看着重建成功, 实际跑旧代码",
##     而 _stale_leaf_scripts() 只比对叶子, 对此一无所知。
##
## 判定"能不能用"刻意**不重编译源码**: 项目开了"警告即错误"时, 一条推断警告就会让独立重编译失败
## (MCPUITools.gd 实测被误杀), 而它在真实加载路径上是好的。正确判据是"这个脚本事后有没有预期入口":
## 坏脚本对象不是 null, 但**一个方法都没有**。

const GEN_PREFIX := "gen-"


## 参与世代戳的脚本清单: 目录下所有 .gd + 额外的 provider 路径(去重、排序, 保证戳稳定)。
static func script_paths(dir: String, extra := []) -> Array:
	var out: Array = []
	var d := DirAccess.open(dir)
	if d != null:
		for f in d.get_files():
			if str(f).ends_with(".gd"):
				out.append(dir.path_join(str(f)))
	for p in extra:
		var path := str(p).strip_edges()
		if not path.is_empty() and not out.has(path):
			out.append(path)
	out.sort()
	return out


## 域脚本是否"真的可用": 有没有声明预期的 static 入口方法。
## method: "register"(注册工具) / "tools"(返回工具表) / 其它域自己暴露的入口。
static func domain_usable(mod: Variant, method := "register") -> bool:
	if mod == null or not (mod is GDScript):
		return false
	return (mod as GDScript).has_script_method(method)


## 这个脚本声明了全局类名吗? 声明了就**不可能**被动态重编译替换:
## 独立编译出来的副本会与已注册的全局类撞名(报 Class "X" hides a global script class),
## 而 _script_from_disk 只能回退缓存 —— 于是"改了它, refresh 也换不掉"。
## 基建脚本(MCPDevServer / MCPDebuggerPlugin / MCPTcpHttpServer)正是这一类, 改它们必须 restart_editor。
static func declares_class_name(path: String) -> bool:
	return _has_class_name(FileAccess.get_file_as_string(path))


## 源码里有没有顶层的 class_name 声明(已读到的文本版本, 供一次读盘复用)。
static func _has_class_name(src: String) -> bool:
	if src.is_empty():
		return false
	for line in src.split("\n"):
		var t := line.strip_edges()
		if t.begins_with("class_name "):
			return true
	return false


## 单个脚本的内容摘要 = 字节数 + 源码 sha256 前 8 位。
static func digest(path: String) -> String:
	var src := FileAccess.get_file_as_string(path)
	if src.is_empty():
		return "0|"
	return "%d|%s" % [src.length(), src.sha256_text().substr(0, 8)]


## 可热换(= refresh_tools 真能生效)的脚本子集: 排除声明 class_name 的基建脚本。
static func hot_swappable(paths: Array) -> Array:
	var out: Array = []
	for p in paths:
		if not declares_class_name(str(p)):
			out.append(p)
	return out


## 不可热换的脚本(改它们只能 restart_editor): 报给调用方, 免得"refresh 成功"被误读成"改动生效"。
static func unswappable(paths: Array) -> Array:
	var out: Array = []
	for p in paths:
		if declares_class_name(str(p)):
			out.append(p)
	return out


## tools/list 内容指纹: 注册表(工具定义数组)压成一个短十六进制串。
## 客户端缓存了旧 tools/list 时, **只有它**能说明服务器侧到底换没换表。
static func fingerprint(defs: Array) -> String:
	return "%08x" % (JSON.stringify(defs).hash() & 0xFFFFFFFF)


## 快路径判定(纯函数, 可单测): 磁盘世代没变、当前表非空、且没被要求强制重建 ⇒ 不必重编译。
## 判据必须与"是否真的换了表"同源(都是世代戳), 否则会漏掉改动。
static func should_use_fast_path(disk_generation: String, current_generation: String, tool_count: int, force: bool) -> bool:
	if force or disk_generation.is_empty() or tool_count <= 0:
		return false
	return disk_generation == current_generation


## 已加载的版本**就是磁盘版本**吗? 这是"坏脚本"唯一不失真的判据:
## _script_from_disk 在磁盘源码编不过时会**静默回退到缓存里的旧版本**(那条 push_error 之后就当没事),
## 于是"脚本可用"却跑的是旧代码 —— 只查入口方法会漏掉它; 只查"重新编译一遍源码"又会误杀
## class_name 脚本与"警告即错误"的脚本。比较已经加载的 source_code 与磁盘文本, 两者都对不上才拒绝。
static func source_matches_disk(mod: Variant, path: String) -> bool:
	if mod == null or not (mod is GDScript):
		return false
	var disk := FileAccess.get_file_as_string(path)
	if disk.is_empty():
		return false
	return str((mod as GDScript).source_code) == disk


## "世代戳": 脚本集合的 (文件名 + 内容摘要) 摘要 —— 回答"磁盘与注册表是不是同一代"。
##
## 为什么不能只算 (字节数 + 修改秒): 同一秒内做**等长**替换(把 "foo" 改成 "bar" 是 agent 最常见的
## 改法)戳就不会变 ⇒ 快路径判定"磁盘没变" ⇒ refresh 静默不重建, 改动永远不生效, 而响应看起来是成功的。
## 读一次源码(30 个域脚本约 1~3ms)换掉这种最不该有的假绿, 很划算。
static func generation(paths: Array) -> String:
	var acc := ""
	for p in paths:
		var path := str(p)
		acc += "%s|%s;" % [path.get_file(), digest(path)]
	if acc.is_empty():
		return ""
	return GEN_PREFIX + str(absi(acc.hash()))


## 一次读盘同时做两件事: 跳过不可热换的脚本, 并累加它们的世代摘要。
## 分成 hot_swappable() + generation() 两趟意味着每个脚本读两遍, 而这条路径在每次 refresh_tools
## 与每次 whoami / get_project_info 里都会走。
static func hot_generation(paths: Array) -> String:
	var acc := ""
	for p in paths:
		var path := str(p)
		var src := FileAccess.get_file_as_string(path)
		if src.is_empty() or _has_class_name(src):
			continue
		acc += "%s|%d|%s;" % [path.get_file(), src.length(), src.sha256_text().substr(0, 8)]
	if acc.is_empty():
		return ""
	return GEN_PREFIX + str(absi(acc.hash()))
