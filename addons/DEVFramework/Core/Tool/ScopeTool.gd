@tool
class_name ScopeTool
extends RefCounted
## 作用域计时: 在热路径里埋标, 打开就出调用树 —— PerfTool 的补集。
##
## ## 为什么需要它(与 PerfTool 的分工)
## PerfTool 测的是**你已经知道名字**的 Callable(bench / bench_auto / stats)。
## 但排查"这里为什么慢"时, 恰恰是不知道慢在哪一层:
##   单车构建 1300ms → _build_physical 600 → _sync_part_highlights 212
##   → fit_hitbox_world 76 → create_convex_shape 87
## 这一路五层, 没有常驻埋标就只能一层层手写探针二分(实测花掉 40 分钟、15 个一次性脚本)。
##
## 业界做法一致: 热路径埋**常驻**的 RAII 作用域(Unreal `SCOPE_CYCLE_COUNTER`、
## Unity `ProfilerMarker`、Tracy `ZoneScoped`), 关掉时退化成一次静态布尔判断。
## Godot 没有现成的 GDScript 作用域树(GDExtension 的 `EngineProfiler` 要挂调试器),
## 所以在脚本层做: 埋点成本 = 一个 `if not enabled: return`。
##
## ## 用法
##   在热点函数头尾各一行:
##     var _s := ScopeTool.begin("CarView._build_physical")
##     ... 被测代码 ...
##     ScopeTool.end(_s)
##   跑之前打开:
##     ScopeTool.enabled = true
##     ScopeTool.reset()
##   跑完:
##     print(ScopeTool.report())      # 按 self 时间倒序的调用树
##
## ## 判读
##   total = 含子作用域; self = 扣掉子作用域后的自身耗时。
##   **先看 self** —— 那才是"真正花在这一行里的钱"; total 大但 self 小的项只是路过。
##   调用次数(count)只在多处复用时才有参考价值: count×self 才是它的总账。

## 总开关。关着时 begin() 只做一次静态布尔判断, end() 直接返回。
static var enabled := false

## 归并口径: 同一路径(name 链)的样本合并累计, 而不是每次调用记一条 ——
## 一台车有 11 个交互点各调一次 fit_hitbox_world, 我们要的是"11 次共多少", 不是 11 行。
static var _nodes: Dictionary = {}
static var _stack: Array[Dictionary] = []
static var _root: Dictionary = {}

## 一条未完成的作用域记录(交给 end)。
class Token extends RefCounted:
	var path: String = ""
	var name: String = ""
	var started_us: int = 0
	var child_us: int = 0


static func reset() -> void:
	_nodes.clear()
	_stack.clear()
	_root = _node_for("(root)")
	_stack.append({"key": "(root)", "started_us": PerfTool.now_us(), "child_us": 0})


static func begin(scope_name: String) -> Token:
	var t := Token.new()
	if not enabled:
		return t
	var parent: Dictionary = _stack.back() if not _stack.is_empty() else _root
	var path := String(parent.get("path", "(root)")) + "/" + scope_name
	t.path = path
	t.name = scope_name
	t.started_us = PerfTool.now_us()
	t.child_us = 0
	_stack.append({"key": path, "started_us": t.started_us, "child_us": 0, "path": path})
	return t


static func end(t: Token) -> void:
	if not enabled or t.started_us == 0:
		return
	var elapsed := PerfTool.now_us() - t.started_us
	# 出栈: 正常情况下栈顶就是自己; 异常路径(提前 return 忘了 end)下按 key 找回来。
	var idx := -1
	for i in range(_stack.size() - 1, -1, -1):
		if String(_stack[i].get("key", "")) == t.path:
			idx = i
			break
	if idx < 0:
		return
	var frame: Dictionary = _stack[idx]
	_stack.resize(idx)
	var self_us := maxi(elapsed - int(frame.get("child_us", 0)) - t.child_us, 0)
	var node := _node_for(t.path)
	node["name"] = t.name
	node["total_us"] = int(node.get("total_us", 0)) + elapsed
	node["self_us"] = int(node.get("self_us", 0)) + self_us
	node["calls"] = int(node.get("calls", 0)) + 1
	# 把耗时记进父帧的 child_us: 父的 self 才算得对
	if not _stack.is_empty():
		var parent: Dictionary = _stack[_stack.size() - 1]
		parent["child_us"] = int(parent.get("child_us", 0)) + elapsed


static func _node_for(path: String) -> Dictionary:
	if not _nodes.has(path):
		_nodes[path] = {"path": path, "name": path.get_file(), "total_us": 0, "self_us": 0, "calls": 0}
	return _nodes[path]


## 按 self 时间倒序的文本树。`min_ms` 过滤掉噪声行。
static func report(min_ms := 0.5) -> String:
	if _nodes.is_empty():
		return "(ScopeTool: 没有样本 —— 先设 enabled=true 并 reset())"
	var rows: Array = []
	for path in _nodes:
		var n: Dictionary = _nodes[path]
		var self_ms := PerfTool.to_ms(int(n.get("self_us", 0)))
		var total_ms := PerfTool.to_ms(int(n.get("total_us", 0)))
		if total_ms < min_ms and self_ms < min_ms:
			continue
		rows.append({"depth": String(path).count("/") - 1, "name": String(n.get("name", path)),
			"self_ms": self_ms, "total_ms": total_ms, "calls": int(n.get("calls", 0))})
	rows.sort_custom(func(a, b): return float(a["self_ms"]) > float(b["self_ms"]))
	var lines := PackedStringArray()
	lines.append("%-8s %-9s %-6s  %s" % ["self", "total", "calls", "scope"])
	var grand := 0.0
	for r in rows:
		grand += float(r["self_ms"])
		lines.append("%8.1f %9.1f %6d  %s%s" % [r["self_ms"], r["total_ms"], r["calls"],
			"  ".repeat(int(r["depth"])), String(r["name"])])
	lines.append("%8.1f %9s %6s  (self 合计)" % [grand, "", ""])
	return "\n".join(lines)


## 结构化版本(给报告 JSON / 断言用)。
static func rows() -> Array:
	var out: Array = []
	for path in _nodes:
		var n: Dictionary = _nodes[path]
		out.append({"path": String(path), "name": String(n.get("name", path)),
			"self_ms": PerfTool.to_ms(int(n.get("self_us", 0))),
			"total_ms": PerfTool.to_ms(int(n.get("total_us", 0))),
			"calls": int(n.get("calls", 0))})
	return out
