@tool
class_name DiagnosticsTool
extends RefCounted
## 窗口诊断: 把"墙钟 / 游戏时间 / 帧数 / 物理步数"放在一起看。
##
## ## 为什么需要它
## `PerfTool` 回答"这段代码多快", `ScopeTool` 回答"快/慢在哪个函数"。
## 但还有一类问题两者都答不了: **时间根本没按你以为的方式流动**。
## 实测踩过: 给一条"跑 16 游戏秒"的用例加了 4 倍 time_scale, 它仍然是 16.7 秒。
## 连查两轮(先怀疑物理步数上限、再放开它)都是错的 —— 因为没人把
## "游戏时间推进了多少"和"墙钟过了多久"并排摆出来。本工具就干这件事:
##
##   wall_ms  墙钟过了多久
##   game_ms  游戏时间推进了多少 = Σ process delta(已被 time_scale 缩放)
##   ratio    game_ms / wall_ms。**加速态下这个值不接近 time_scale, 就说明加速没生效**
##   fps      窗口内渲染帧率
##   steps    每渲染帧跑了几个物理步(撞 max_physics_steps_per_frame 时会封顶)
##
## ## 与 Godot 原生能力的分工
## Godot 提供的是**瞬时监视器**(`Performance.get_monitor`: TIME_PROCESS /
## TIME_PHYSICS_PROCESS / OBJECT_NODE_COUNT / MEMORY_STATIC ……)与
## `Performance.add_custom_monitor()`(把自定义指标挂进编辑器 Debugger 面板)。
## 这些是"此刻多少", 不是"这个窗口里累积/比例多少", 也没有游戏时间口径。
## 这里在它们之上补窗口聚合, 并把本工具的瞬时值也注册成 custom monitor,
## 于是编辑器里能实时看, 无头 CI 里能出报告 —— 一套代码两种用法。
##
## ## 用法
##   DiagnosticsTool.enabled = true
##   var w := DiagnosticsTool.begin("单车构建")
##   ... 被测代码 ...
##   DiagnosticsTool.end(w)
##   print(DiagnosticsTool.report())
##
## 运行器已自动接线: `--profile=hot` 会给**每条用例**开一个窗口, 跑完打印最慢的若干条。

static var enabled := false

## 游戏时钟: 由 process delta 累加。**delta 已被 time_scale 缩放**, 所以这就是游戏时间。
static var _game_us := 0
static var _wired := false
static var _windows: Array[Dictionary] = []
static var _monitors_added := false

const MONITOR_RATIO := "Diagnostics/GameWallRatio"
const MONITOR_WALL := "Diagnostics/LastWindowWallMs"


class Token extends RefCounted:
	var label := ""
	var wall_start_us := 0
	var game_start_us := 0
	var frames_start := 0
	var physics_start := 0


static func reset() -> void:
	_windows.clear()


static func begin(label: String) -> Token:
	var t := Token.new()
	t.label = label
	if not enabled:
		return t
	_ensure_wired()
	_ensure_monitors()
	t.wall_start_us = PerfTool.now_us()
	t.game_start_us = _game_us
	t.frames_start = Engine.get_process_frames()
	t.physics_start = Engine.get_physics_frames()
	return t


static func end(t: Token) -> void:
	if not enabled or t.wall_start_us == 0:
		return
	var wall_ms := PerfTool.to_ms(PerfTool.now_us() - t.wall_start_us)
	var game_ms := float(_game_us - t.game_start_us) / 1000.0
	var frames := Engine.get_process_frames() - t.frames_start
	var steps := Engine.get_physics_frames() - t.physics_start
	var ratio := game_ms / wall_ms if wall_ms > 0.0 else 0.0
	var fps := float(frames) / maxf(wall_ms / 1000.0, 0.001)
	var steps_per_frame := float(steps) / maxf(float(frames), 1.0)
	_windows.append({
		"label": t.label, "wall_ms": wall_ms, "game_ms": game_ms,
		"ratio": ratio, "fps": fps, "steps_per_frame": steps_per_frame,
		"frames": frames, "physics": steps,
	})
	if _windows.size() > 4000:
		_windows = _windows.slice(_windows.size() - 4000)


## 供 `Performance` 自定义监视器读的瞬时值(编辑器 Debugger 面板可见)。
static func last_ratio() -> float:
	if _windows.is_empty():
		return 1.0
	return float(_windows[_windows.size() - 1].get("ratio", 1.0))


static func last_wall_ms() -> float:
	if _windows.is_empty():
		return 0.0
	return float(_windows[_windows.size() - 1].get("wall_ms", 0.0))


## 按 wall 时间倒序的窗口表。`min_ms` 过滤噪声。
static func report(top_n := 15, min_ms := 1.0) -> String:
	if _windows.is_empty():
		return "(DiagnosticsTool: 没有窗口 —— 先设 enabled=true 并 begin/end)"
	var rows := _windows.duplicate()
	rows.sort_custom(func(a, b): return float(a["wall_ms"]) > float(b["wall_ms"]))
	var lines := PackedStringArray()
	lines.append("%8s %8s %6s %6s %6s %7s  %s" % [
		"wall", "game", "ratio", "fps", "step/f", "frames", "window"])
	for i in mini(top_n, rows.size()):
		var r: Dictionary = rows[i]
		if float(r["wall_ms"]) < min_ms:
			break
		lines.append("%8.1f %8.1f %6.2f %6.1f %6.2f %7d  %s" % [
			float(r["wall_ms"]), float(r["game_ms"]), float(r["ratio"]),
			float(r["fps"]), float(r["steps_per_frame"]), int(r["frames"]), String(r["label"])])
	var total := 0.0
	for r in _windows:
		total += float(r["wall_ms"])
	lines.append("%8.1f %8s %6s %6s %6s %7s  (%d 个窗口)" % [total, "", "", "", "", "", _windows.size()])
	return "\n".join(lines)


## 结构化版本(给报告 JSON / 断言用)。
static func rows() -> Array:
	return _windows.duplicate()


## 某个 label 前缀的聚合: {wall_ms, game_ms, ratio, frames, count}
static func aggregate(prefix := "") -> Dictionary:
	var out := {"wall_ms": 0.0, "game_ms": 0.0, "frames": 0, "count": 0}
	for r in _windows:
		if prefix != "" and not String(r["label"]).begins_with(prefix):
			continue
		out["wall_ms"] = float(out["wall_ms"]) + float(r["wall_ms"])
		out["game_ms"] = float(out["game_ms"]) + float(r["game_ms"])
		out["frames"] = int(out["frames"]) + int(r["frames"])
		out["count"] = int(out["count"]) + 1
	out["ratio"] = float(out["game_ms"]) / maxf(float(out["wall_ms"]), 0.001)
	return out


static func _ensure_wired() -> void:
	if _wired:
		return
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		return
	tree.process_frame.connect(_on_process_frame)
	_wired = true


static func _on_process_frame() -> void:
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null or tree.root == null:
		return
	# 根节点的 process delta 已被 time_scale 缩放 ⇒ 累加它就是游戏时间。
	_game_us += int(round(tree.root.get_process_delta_time() * 1000000.0))


static func _ensure_monitors() -> void:
	if _monitors_added:
		return
	_monitors_added = true
	Performance.add_custom_monitor(MONITOR_RATIO, last_ratio)
	Performance.add_custom_monitor(MONITOR_WALL, last_wall_ms)
