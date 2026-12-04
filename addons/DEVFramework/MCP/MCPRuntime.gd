@tool
extends RefCounted

## ======= 运行时（游戏进程）桥接 =======
## 由 MCPDevServer 以 preload 常量 `MCPRuntime` 引用。**必须 @tool 且不声明 class_name**。
## 集中在一处的原因: 这些实现全都围绕同一条判断 —— 这条请求该在编辑器进程还是游戏进程执行。

const MCPLogTools := preload("res://addons/DEVFramework/MCP/MCPLogTools.gd")
## 游戏启动凭据存在进程级模块里: 域脚本的 static 会在每次 refresh_tools 重建时归零, 那会让
## "我刚起了游戏"在刷新后变成"启动者不可验证"(stop 被拒, 只能 force)。
const ProcessState := preload("res://addons/DEVFramework/MCP/MCPProcessState.gd")

## MCPDevServer（Variant：跨编译代次不信任类型标注）
var server = null

## 当前运行中的游戏是谁启动的(空=未知)。start 写入, stop 校验并清空。
## 没有它时, 第二个调用方的 control_game(action=stop) 会安静地掐掉别人的调试会话。
## 实际存放在 MCPProcessState.game_owner / game_token(必须跨域重建存活, 见该文件说明)。


func _init(owner) -> void:
	server = owner



## ------- 编辑器专属依赖的惰性解析 -------
## TestRunner(Test/) 与 GDExtensionRebuild(Core/Editor/Generate/) 在正式包里通常被
## exclude_filter 排掉。直接写类名会让本文件在包内**解析失败**, 连带整个运行时 MCP 挂掉。
## 所以一律按路径 load, 不存在就返回一个可读错误, 而不是让脚本编不过。
const TEST_RUNNER_PATH := "res://addons/DEVFramework/Test/TestRunner.gd"
const TEST_PROCESS_PATH := "res://addons/DEVFramework/Test/TestProcess.gd"
const GDE_REBUILD_PATH := "res://addons/DEVFramework/Core/Editor/Generate/GDExtensionRebuild.gd"


func _load_optional(path: String) -> Variant:
	if not ResourceLoader.exists(path):
		return null
	return load(path)


func _missing_dep_error(what: String, path: String) -> Dictionary:
	return server._fail("%s 不在本次导出包里(%s)。它属于编辑器/测试层, 正式包默认用 exclude_filter 排除; 需要该工具请在预设里放行对应目录。" % [what, path])




## ------- 日志: process 分派 -------

func call_get_logs_local(args: Dictionary) -> Dictionary:
	var process := _require_process(args)
	if process != "game":
		return server._fail("导出运行时没有独立的编辑器进程; get_logs 的 process 只能是 'game'")
	return MCPLogTools._call_get_logs(args)


func call_get_logs_routed(args: Dictionary) -> Dictionary:
	var process := _require_process(args)
	if process == "game":
		return await server._call_runtime_proxy("get_logs", args)
	return MCPLogTools._call_get_logs(args)


func call_clear_logs_local(args: Dictionary) -> Dictionary:
	var process := _require_process(args)
	if process != "game":
		return server._fail("导出运行时没有独立的编辑器进程; clear_logs 的 process 只能是 'game'")
	return MCPLogTools._call_clear_errors(args)


func call_clear_logs_routed(args: Dictionary) -> Dictionary:
	var process := _require_process(args)
	if process == "game":
		return await server._call_runtime_proxy("clear_logs", args)
	return MCPLogTools._call_clear_errors(args)


## 读取必填的 process 参数(editor|game)；缺省/非法由调用方各自报错。
func _require_process(args: Dictionary) -> String:
	return VariantTool.get_string(args, "process", "").strip_edges()


## ------- run_tests: 双进程 -------

## runtime 侧(服务器位于游戏进程内): 只能跑 game 用例, editor 段无从执行。
func call_run_tests_local(args: Dictionary) -> Dictionary:
	var tr: Variant = _load_optional(TEST_RUNNER_PATH)
	if tr == null:
		return _missing_dep_error("run_tests", TEST_RUNNER_PATH)
	return await _run_tests_start(args, tr.MODE_GAME)


## ------- run_tests: 子进程(默认路径) -------
## 默认在**独立的 headless 子进程**里跑: 编辑器进程内的 TestRunner 会 ResetTool.all() 复位静态态、
## 挂自己的 logger 抢错误计数、整段占住主循环 —— 与用户/别的 agent 正在改的东西相撞, 排队解决不了。
## 子进程读**磁盘**上的脚本, 所以"边改边测"要先保存(这也是测试本该断言的状态)。
func _run_tests_child(args: Dictionary) -> Dictionary:
	var script := VariantTool.get_string(args, "script").strip_edges()
	if script.is_empty():
		return server._fail("必须指定测试脚本(script: 脚本路径子串如 'test_game_replay', 或 'all' 全量, 或内联 GDScript 源码)")
	var tr: Variant = _load_optional(TEST_RUNNER_PATH)
	if tr == null:
		return _missing_dep_error("run_tests", TEST_RUNNER_PATH)
	var inline := ""
	var selector := script
	if tr.is_inline_source(script):
		var pre: Variant = tr.precheck_inline(script, server._logger)
		if pre != "":
			return server._err_validation("内联测试代码预检未通过:\n%s" % pre,
				"修正内联测试源码后重试; 或改成文件放到 %s 下再用 script 路径跑" % str(tr.TESTS_DIR))
		inline = script
		selector = ""
	var timeout_sec := clampf(VariantTool.get_float(args, "timeout_sec", 1800.0), 0.0, 86400.0)
	var wait_sec := clampf(VariantTool.get_float(args, "wait_sec", 5.0), 0.0, 25.0)
	return await _run_as_job("run_tests:child:%s" % script.substr(0, 40),
		func() -> Dictionary: return await _run_tests_child_sync(selector, inline, false, timeout_sec),
		int(wait_sec * 1000.0), _queue_wait_ms(args), _owner(args))


## 真正起子进程并整理成工具结果(供 run_tests 与 both 的编辑器段共用)。
func _run_tests_child_sync(selector: String, inline: String, game_mode: bool, timeout_sec: float) -> Dictionary:
	var tp: Variant = _load_optional(TEST_PROCESS_PATH)
	if tp == null:
		return _missing_dep_error("run_tests", TEST_PROCESS_PATH)
	# 传当前 job 的取消探针: job_cancel 会真的杀掉子进程, 而不是只改个标记陪着它跑完。
	var raw: Dictionary = await tp.run(server.get_tree(), selector, inline, game_mode, timeout_sec, JobTool.is_cancelled)
	if not bool(raw.get("started", false)):
		return server._err_internal("无法启动测试子进程: %s" % str(raw.get("error", "")),
			"确认 Godot 可执行文件可启动; 需要在当前编辑器进程里原地跑时传 in_process=true。")
	var rep: Dictionary = raw.get("report", {})
	var out := {
		"mode": "child_process",
		"isolated": true,
		"exit_code": int(raw.get("exit_code", -1)),
		"timed_out": bool(raw.get("timed_out", false)),
		"cancelled": bool(raw.get("cancelled", false)),
			# 引擎退出阶段常有"对象泄漏/捕获未注册"之类清理告警, 会把子进程退出码顶成非零;
			# 判定一律以报告为准, 这里只在两者矛盾时点明, 免得调用方把绿读成红。
			"exit_code_note": ("引擎退出阶段有清理告警, 退出码 %d; 结果以 passed/failed 为准" % int(raw.get("exit_code", -1))) if int(raw.get("exit_code", -1)) != 0 and int(rep.get("failed", 0)) == 0 else "",
		"elapsed_ms": int(raw.get("elapsed_ms", 0)),
		"total": int(rep.get("total", 0)),
		"passed": int(rep.get("passed", 0)),
		"failed": int(rep.get("failed", 0)),
		"text": str(rep.get("text", "")),
		"report_path": str(raw.get("report_path", "")),
		"log_path": str(raw.get("log_path", "")),
		"command": str(raw.get("command", "")),
		"summary": rep.get("summary", {}),
	}
	out["ok"] = not bool(out["timed_out"]) and not bool(out["cancelled"]) and int(out["failed"]) == 0 and int(out["total"]) > 0
	if bool(out["cancelled"]):
		out["text"] = "[子进程已按 job_cancel 终止] 未跑完, 结果不代表失败\n%s" % str(out.get("text", ""))
	if rep.is_empty():
		# 报告缺失最常见的两种原因: 子进程在跑用例之前就崩了 / 超时被杀。此时唯一线索是它的输出尾部。
		out["report_missing"] = true
		out["log_tail"] = str(raw.get("log_tail", ""))
		out["text"] = "[子进程未产出报告] exit=%d\n%s" % [int(out["exit_code"]), str(out["log_tail"])]
	return server._ok_json(out)


## 子进程跑挂了(没报告/超时): 造一个"合法但失败"的 summary, 让 both 的合并与 failures 清单照常工作。
func _child_failure_summary(tr: Variant, script: String, out: Dictionary) -> Dictionary:
	var why := "子进程未产出报告"
	if bool(out.get("timed_out", false)):
		why = "子进程超时被终止"
	var text := "<子进程> %s (exit=%d)" % [why, int(out.get("exit_code", -1))]
	var tail := str(out.get("log_tail", ""))
	if not tail.is_empty():
		text += "\n" + tail
	return tr._error_result(text, script, tr.MODE_EDITOR)


## 启动测试并等一个窗口: 窗口内跑完直接给结果, 超窗则返回 job 凭据交给客户端轮询。
## 调用方**不需要**知道 job 的存在 —— 返回体里有 `job_id` 且 `running` 时才需要 job_wait。
func _run_tests_start(args: Dictionary, mode: String) -> Dictionary:
	var tr: Variant = _load_optional(TEST_RUNNER_PATH)
	if tr == null:
		return _missing_dep_error("run_tests", TEST_RUNNER_PATH)
	var script := VariantTool.get_string(args, "script").strip_edges()
	if script.is_empty():
		return server._fail("必须指定测试脚本(script: 脚本路径子串如 'test_game_replay', 或 'all' 全量, 或内联 GDScript 源码)")
	# 内联源码先编译预检: 语法错就地拦, 不占用 job
	if tr.is_inline_source(script):
		var pre: Variant = tr.precheck_inline(script, server._logger)
		if pre != "":
			return server._err_validation("内联测试代码预检未通过:\n%s" % pre,
				"修正内联测试源码后重试; 或改成文件放到 %s 下再用 script 路径跑" % str(tr.TESTS_DIR))
	var wait_sec := clampf(VariantTool.get_float(args, "wait_sec", 5.0), 0.0, 25.0)
	return await _run_as_job("run_tests:%s" % script,
		func() -> Dictionary: return await tr.run_all(script, mode, server._logger),
		int(wait_sec * 1000.0), _queue_wait_ms(args), _owner(args))


## 排队等前一个长任务的上限: 必须小于客户端单次调用的 30s 窗口, 否则调用方先超时, 连 job_id 都拿不到。
const QUEUE_WAIT_MS := 20000


## queue=true 才排队(默认不排队 = 旧行为)。多 agent 共用一个实例时, 排队是"我也要跑"的正确姿势。
func _queue_wait_ms(args: Dictionary) -> int:
	return QUEUE_WAIT_MS if VariantTool.get_bool(args, "queue") else 0


## 长任务统一收口: 启动 → 等一个窗口(窗口内跑完就直接给结果) → 补"怎么轮询"的提示。
## 所有返回 job 凭据的工具都走这里, 否则等待时长与提示文案又会各写一份。
## 调用方归属: 显式 actor 参数优先, 否则用服务器从 MCP 会话头推导出的标识。
## 只用于"谁的 job / 能不能取消", 不参与调度 —— 缺省拿不到身份时退化为 shared(不拦)。
func _owner(args: Dictionary) -> String:
	return server.actor(args)


func _run_as_job(key: String, work: Callable, wait_ms: int = JobTool.DEFAULT_WAIT_MS, queue_wait_ms: int = 0, owner := "") -> Dictionary:
	var snap: Dictionary = await JobTool.start_or_queue(key, work, queue_wait_ms, owner)
	# started_now=false ⟹ 本次没启动(别人的任务在跑): 原样交回快照并提示排队, 绝不能当"我的任务"去等结果。
	if bool(snap.get("already_running", false)):
		return server._ok_json(_with_job_hint(snap))
	var token := str(snap.get("job_token", ""))
	if bool(snap.get("running", false)) and wait_ms > 0:
		# 只等调用方指定的窗口：wait_sec=0 时立即把 job_id 交回去，客户端不会因为 30s 超时丢凭据。
		snap = await JobTool.wait(str(snap.get("job_id", "")), mini(wait_ms, JobTool.DEFAULT_WAIT_MS))
		# 等待结果是 status 快照(刻意不含凭据) —— 不补回来的话, "跑得久"的任务就永远拿不到 job_token。
		if not token.is_empty() and not snap.has("job_token"):
			snap["job_token"] = token
	return server._ok_json(_with_job_hint(snap))


## 未结束时补一句"怎么轮询"(客户端只认 job_id + running, 提示只是方便读)
func _with_job_hint(snap: Dictionary) -> Dictionary:
	var token := str(snap.get("job_token", ""))
	if bool(snap.get("running", false)):
		snap["hint"] = "任务超过 %d 秒仍在运行, 已转为 job: 调 job_wait(job_id=\"%s\") 轮询 —— 完成即返回结果, 且不会重跑" % [
			JobTool.DEFAULT_WAIT_MS / 1000, str(snap.get("job_id", ""))]
	if not token.is_empty():
		# 凭据只在启动这一次回给你: 不写明"它有什么用", 调用方会当成无关字段丢掉。
		snap["hint"] = str(snap.get("hint", "")) + "（job_token=%s: 请保存 —— 取消这个任务时带上它, 否则归属证明不了会被拒绝; 它之后不会再出现在 job_wait/job_list 里)" % token
	return snap


## editor 侧分派: process 决定"在哪个进程跑", action 决定"启动/查询"。
## 关键: job 状态在跑测试的进程里, 所以 status/result/cancel 必须路由到同一进程。
func call_run_tests_routed(args: Dictionary) -> Dictionary:
	var process := VariantTool.get_string(args, "process").strip_edges()
	if process == "":
		process = "editor"
	if process != "editor" and process != "game" and process != "both":
		return server._fail("process 必须是 editor / game / both, 收到: '%s'" % process)
	var action := VariantTool.get_string(args, "action").strip_edges().to_lower()
	if action == "":
		action = "run"
	if process == "both":
		# both = 编辑器段 + 游戏段, 天然是长任务 ⇒ 同样走 job: 超窗就交客户端轮询, 不要阻塞到跑完
		var both_script := VariantTool.get_string(args, "script").strip_edges()
		var both_args := args.duplicate(true)
		return await _run_as_job("run_tests:both:%s" % both_script,
			func() -> Dictionary: return await _run_tests_both(both_args),
			JobTool.DEFAULT_WAIT_MS, _queue_wait_ms(args), _owner(args))
	if process == "game":
		return await _run_tests_in_game(args)
	var tr: Variant = _load_optional(TEST_RUNNER_PATH)
	if tr == null:
		return _missing_dep_error("run_tests", TEST_RUNNER_PATH)
	# 默认子进程: 不动当前编辑器。只有需要断言编辑器内存态(打开的场景/选中节点)时才 in_process。
	if not VariantTool.get_bool(args, "in_process"):
		return await _run_tests_child(args)
	return await _run_tests_start(args, tr.MODE_EDITOR)


## 转发到游戏进程（含自动启动）。args 原样转发: process/script 给到对端。
func _run_tests_in_game(args: Dictionary) -> Dictionary:
	var script := VariantTool.get_string(args, "script").strip_edges()
	var fwd := {"process": "game"}
	if script != "":
		fwd["script"] = script
	var auto_started := false
	# 只收"本次自己拉起、且期间没被换成别的实例"的那个游戏: 用 pids 差集 + token 判定。
	# 人和别的 agent 都可能在你跑测试期间 F5 或重启游戏 —— 那种一律不碰。
	var spawned_before: Array = ProcessState.spawned_game_pids.duplicate()
	var started_token := ""
	# 已有游戏在跑 = 可能是"你正手动 F5 在玩的那个": 不静默把测试注入进去, 要显式 force。
	if _game_running() and not VariantTool.get_bool(args, "force"):
		var who: String = ProcessState.game_owner if not ProcessState.game_owner.is_empty() else "未知(可能是你手动启动的)"
		return server._err_conflict("已有游戏在运行(启动者: %s), 测试会被注入到那个实例里" % who,
			"要往正在玩的游戏里跑测试就带 force=true; 只想验证代码请用 process=editor(独立子进程, 不碰运行中的游戏)")
	if not _has_game_session():
		var started: Dictionary = await _call_run_game({})
		if bool(started.get("is_error", false)):
			return started
		auto_started = true
		# 自动启动在调试线 15s 内未就绪时, 启动本身仍返回成功文案, 故必须单独判就绪标志。
		started_token = ProcessState.game_token
		if not bool(server._game_ready):
			return server._err_transient("已自动启动游戏, 但调试线 15 秒内未就绪, 本轮测试未执行",
				"稍后重试; 或 control_game(action=start) 后确认游戏窗口已进入主场景再调 run_tests")
		# 调试线就绪 ≠ 主场景初始化完: autoload 的 ready 早于场景根 _ready, 此刻注入测试会插进
		# 半初始化状态, 首轮用例常因依赖对象还是 null 而失败。
		# ignore_time_scale=true: 用例常把 time_scale 调高, 等待不能被它缩短。
		await server.get_tree().create_timer(2.0, true, false, true).timeout
	var raw: Dictionary = await server._call_runtime_proxy("run_tests", fwd)
	if bool(raw.get("is_error", false)):
		return raw
	# job 快照(status/progress/...)与"跑完的汇总(total/passed/failed)"是两种形状:
	# 只有跑完(或已结束)才做汇总修饰, 运行中直接原样返回给调用方轮询。
	var payload := _summary_of(raw)
	if payload.is_empty():
		payload = raw
	if auto_started:
		payload["auto_started_game"] = true
		var keep_text := str(payload.get("text", ""))
		payload["text"] = "[已自动启动游戏进程(此前无运行实例)]\n%s" % keep_text
		# 测试自己拉起的游戏, 默认跑完就收: 留着会变成没人管得到的孤儿进程(占端口/占内存)。
		# 但只在"仍然是本次这个实例"时才收 —— token 变了说明期间有人重启过游戏, 一律不碰。
		var still_mine := not started_token.is_empty() and ProcessState.game_token == started_token
		if not VariantTool.get_bool(args, "keep_game") and still_mine:
			var new_pids: Array = ProcessState.spawned_game_pids.filter(func(pid): return not spawned_before.has(pid))
			server._mod("MCPEditorEnv").stop_playing_scene()
			_kill_spawned_games(new_pids)
			ProcessState.game_owner = ""
			ProcessState.game_token = ""
			server._game_ready = false
			payload["game_stopped"] = true
		elif not still_mine:
			payload["game_stopped"] = false
			payload["game_stop_skipped"] = "期间游戏实例已被替换(启动凭据变了), 本次不停止任何游戏"
	else:
		# 复用了已存在的游戏: 用例跑在"别人或你自己正在玩的那个实例"里, 必须让调用方知道。
		payload["ran_in_running_game"] = true
		payload["game_owner"] = ProcessState.game_owner
	return server._ok_json(payload)


## process=both: 编辑器段 → 游戏段，合并成一份汇总。
func _run_tests_both(args: Dictionary) -> Dictionary:
	var script := VariantTool.get_string(args, "script").strip_edges()
	var tr: Variant = _load_optional(TEST_RUNNER_PATH)
	if tr == null:
		return _missing_dep_error("run_tests", TEST_RUNNER_PATH)
	if tr.is_inline_source(script):
		# 内联源码只跑一次：它是临时逻辑验证，两段跑同一段代码只是翻倍耗时
		if VariantTool.get_bool(args, "in_process"):
			return await tr.run_all(script, tr.MODE_EDITOR, server._logger)
		return await _run_tests_child(args)
	var editor_sum: Dictionary
	if VariantTool.get_bool(args, "in_process"):
		editor_sum = await tr.run_all(script, tr.MODE_EDITOR, server._logger)
	else:
		# 编辑器段同样放子进程: both 最常见的用法是"全量", 而全量最不该占据用户正在用的编辑器。
		var timeout_sec := clampf(VariantTool.get_float(args, "timeout_sec", 1800.0), 0.0, 86400.0)
		var child: Dictionary = await _run_tests_child_sync(script, "", false, timeout_sec)
		if bool(child.get("is_error", false)):
			return child
		var sc: Variant = child.get("structuredContent", null)
		var child_out: Dictionary = sc if sc is Dictionary else {}
		var sum: Variant = child_out.get("summary", null)
		editor_sum = sum if sum is Dictionary and not (sum as Dictionary).is_empty() else _child_failure_summary(tr, script, child_out)
	# 选择器一条都没匹配上(早退结果)：游戏段必然同样为空，不再白起一轮
	if int(editor_sum.get("total", 0)) == 0 and int(editor_sum.get("failed", 0)) > 0:
		return editor_sum
	var game_res: Dictionary = await _run_tests_in_game({"process": "game", "action": "run", "script": script})
	if bool(game_res.get("is_error", false)):
		return _both_with_game_failure(editor_sum, script, _error_text(game_res))
	var game_sum := _summary_of(game_res)
	if game_sum.is_empty():
		return _both_with_game_failure(editor_sum, script, "游戏进程返回内容无法解析为测试汇总")
	var merged: Dictionary = _load_optional(TEST_RUNNER_PATH).merge_summaries([editor_sum, game_sum], script)
	if bool(game_sum.get("auto_started_game", false)):
		merged["auto_started_game"] = true
		merged["text"] = "[已自动启动游戏进程(此前无运行实例)]\n%s" % str(merged.get("text", ""))
	return merged


## 游戏段没跑成 = 全量没跑成：记成**一条失败项**而不是静默省略
func _both_with_game_failure(editor_sum: Dictionary, script: String, reason: String) -> Dictionary:
	var tr: Variant = _load_optional(TEST_RUNNER_PATH)
	if tr == null:
		return _missing_dep_error("run_tests", TEST_RUNNER_PATH)
	var merged: Dictionary = tr.merge_summaries([editor_sum], script)
	merged["total"] = int(merged["total"]) + 1
	merged["failed"] = int(merged["failed"]) + 1
	merged["passed"] = int(merged["total"]) - int(merged["failed"])
	merged["failures"].append("<游戏段> 未执行: %s" % reason)
	merged["cases"].append({"case": "<游戏段>", "ok": false, "elapsed_ms": 0})
	merged["text"] = tr.render_text(merged)
	return merged


## 取回结果里的结构化摘要（ok_json 放 structuredContent；少数路径只有 content[].text 的 JSON）
func _summary_of(res: Dictionary) -> Dictionary:
	var sc: Variant = res.get("structuredContent", null)
	if sc is Dictionary:
		return sc
	var content: Variant = res.get("content", null)
	if content is Array and not content.is_empty() and content[0] is Dictionary:
		var parsed: Variant = JSON.parse_string(str(content[0].get("text", "")))
		if parsed is Dictionary:
			return parsed
	return {}


## 取错误结果里的可读正文（错误封装把 message 放进 structuredContent.message）
func _error_text(res: Dictionary) -> String:
	var sc: Variant = res.get("structuredContent", null)
	if sc is Dictionary and str(sc.get("message", "")) != "":
		return str(sc.get("message"))
	var content: Variant = res.get("content", null)
	if content is Array and not content.is_empty() and content[0] is Dictionary:
		return str(content[0].get("text", ""))
	return "未知错误"


## ------- 游戏生命周期 -------

## start(支持 uid:// 场景, 已在运行时自动停旧实例后重启) / stop / continue。
## continue 并入本工具而非独立成工具：客户端决定映射哪些工具，恢复路径必须落在一定被映射的那个上。
func call_control_game(args: Dictionary) -> Dictionary:
	match VariantTool.get_string(args, "action"):
		"continue":
			return server._call_debug_continue({})
		"start":
			# 已在运行时自动停旧实例再启动：旧实例持有的是启动时固化的脚本, 而重启后才会重新读盘。
			if _has_game_session():
				# 旧实例若是别人启动的, 重启等于替它按下停止 —— 同样要归属校验(带 force 才放行)。
				var stopped: Dictionary = await _call_stop_game(args)
				if bool(stopped.get("is_error", false)):
					return stopped
				if not await _wait_game_stopped(5.0):
					return server._fail("旧游戏实例 5 秒内未停止, 无法重启。请用 control_game(action=stop) 确认状态后重试。")
			var started: Dictionary = await _call_run_game(args)
			if not bool(started.get("is_error", false)):
				started = _attach_game_token(started)
			return started
		"stop":
			return await _call_stop_game(args)
	return server._fail("未知 action: %s (可选 start/stop/continue)" % VariantTool.get_string(args, "action"))


## 编辑器模式且游戏调试线活跃（编辑器进程指向游戏进程的数据/操作要走代理）
## 有游戏在跑吗: 调试会话活着, 或编辑器仍在播放, 或还有本进程 spawn 的游戏没退出。
## 只看调试会话是不够的 —— 测试/断点结束后会话会消失, 而游戏进程还在跑。
func _game_running() -> bool:
	if _has_game_session():
		return true
	if Engine.is_editor_hint() and bool(server._mod("MCPEditorEnv").is_playing_scene()):
		return true
	for pid in ProcessState.spawned_game_pids:
		if int(pid) > 0 and OS.is_process_running(int(pid)):
			return true
	return false


func _has_game_session() -> bool:
	return server.is_editor_mode() and server.debugger_plugin != null and server.debugger_plugin.has_active_session()


## 记录"脚本新鲜度基准"的当前时刻（见 MCPScriptSync.guard_eval）。
## 基准点必须不晚于脚本加载完成的时刻才安全，故一律取"此刻"而非任何已有时间戳。
func mark_script_baseline(reason: String) -> void:
	server._game_started_at = int(Time.get_unix_time_from_system())
	LogTool.log("MCP", "脚本新鲜度基准更新(%s): %d" % [reason, server._game_started_at])


func call_take_screenshot(args: Dictionary) -> Dictionary:
	# capture_type=game(真实截图) 分析游戏运行画面：编辑器模式经调试线转发到游戏进程，运行时就地。
	var capture_type: String = VariantTool.get_string(args, "capture_type", "game")
	if capture_type == "game":
		if server.is_editor_mode():
			return await server._call_runtime_proxy("take_screenshot", args)
		return await server._runtime_take_screenshot(args)
	# editor / scene 两模式只取编辑器自己的像素，整段在 MCPScreenshotEditor 里。
	if not Engine.is_editor_hint():
		return server._fail("editor/scene 截图仅在编辑器进程可用")
	return await server._mod("MCPScreenshotEditor").capture_editor_side(capture_type, args)


## 起一个**独立**游戏进程(带命令行参数), 供多客户端联机调试。
##
## 为什么不用编辑器的 F5: EditorInterface.play_custom_scene() 不接受任何参数, 而联机
## 必须让每个进程拿到不同的 --role/--port。编辑器自身也只能跑一个游戏实例。
##
## 这个进程**没有** EngineDebugger 调试线, 所以 eval_code(process=game) 走不到它 ——
## 要用 instance 参数打到它自己的 MCP 端点(见 MCPDevServer._start_game_endpoint)。
func _spawn_game_process(scene: String, extra_args: String) -> Dictionary:
	var exe := OS.get_executable_path()
	if exe.is_empty():
		return server._fail("拿不到 Godot 可执行文件路径, 无法起独立进程")
	# 参数逐个切分(支持引号), 直接交给 create_process 而不经过 shell —— 避免注入。
	# --mcp-parent-port 让子进程盯着本编辑器的 MCP 端点: 编辑器一退出(含崩溃/被强杀),
	# 子进程连续探测失败后自行退出。不传的话, spawned_game_pids 会随编辑器重启丢失,
	# 而那些进程仍然活着 —— 攒出孤儿。用端口而不是 pid: Windows 上 OS.is_process_running()
	# 对父进程恒返回 false(只认本进程树), 拿它当判据会把刚起来的进程全杀掉。
	var argv: PackedStringArray = ["--path", _project_dir(), scene, "--"]
	# 只传端口不传 pid: 看门狗靠 TCP 握手探活(见 MCPDevServer._watchdog_tick)。
	argv.append("--mcp-parent-port=%d" % server.listening_port())
	argv.append_array(_split_args(extra_args))
	var pid := OS.create_process(exe, argv, false)
	if pid <= 0:
		return server._fail("OS.create_process 未能启动独立游戏进程(可执行文件: %s)" % exe)
	ProcessState.spawned_game_pids.append(pid)
	return server._ok("已启动独立游戏进程(pid=%d, 无调试线)。用 list_instances 找到它的 MCP 端口, 之后用 instance 参数寻址。" % pid)


## 项目根目录绝对路径(--path 必需)。globalize_path 带尾斜杠, 原样传给 --path 会解析失败。
func _project_dir() -> String:
	var dir := ProjectSettings.globalize_path("res://")
	while dir.ends_with("/") or dir.ends_with("\\"):
		dir = dir.substr(0, dir.length() - 1)
	return dir.replace("\\", "/")


## 按空白切命令行参数, 双引号内的空白不切(引号本身丢弃)。
## 只做这一件事: 不解释转义/shell 元字符 —— 我们直接调 create_process, 不经过 shell。
func _split_args(s: String) -> PackedStringArray:
	var out := PackedStringArray()
	var cur := ""
	var in_q := false
	for i in s.length():
		var ch := s[i]
		if ch == "\"":
			in_q = not in_q
		elif ch == " " and not in_q:
			if not cur.is_empty():
				out.append(cur)
				cur = ""
		else:
			cur += ch
	if not cur.is_empty():
		out.append(cur)
	return out


func _call_run_game(args: Dictionary) -> Dictionary:
	if not Engine.is_editor_hint():
		return server._fail("仅在编辑器模式可运行游戏")
	if _has_game_session():
		return server._fail("游戏已在运行(活跃调试会话)。如需重启请用 control_game(action=start)(会自动停掉旧实例)。")
	var raw := VariantTool.get_string(args, "scene")
	var source := "参数 scene"
	if raw.is_empty():
		raw = str(ProjectSettings.get_setting("application/run/main_scene", ""))
		source = "项目主场景(application/run/main_scene)"
		if raw.is_empty():
			return server._err_validation(
				"必须提供 scene(要运行的场景 res:// 路径), 例如 res://Scenes/<主场景>.tscn",
				"传入 scene 参数后重试。")
	# uid:// → res://。解析失败时模块会先重扫 UID 缓存再重试一次(编辑器重启后首次启动常见)。
	var scene: String = await server._mod("MCPScriptSync").resolve_scene_path(raw)
	if scene.is_empty():
		return server._err_validation("无法把%s解析为项目内资源路径: %s" % [source, raw],
			"确认该资源已导入; 也可绕过 uid 解析 —— 直接传 res:// 路径形式。")
	if not ResourceLoader.exists(scene):
		return server._err_validation("启动场景不存在: %s" % scene,
			"传入存在的场景路径后重试。")
	var scene_res: Resource = ResourceLoader.load(scene)
	if not scene_res is PackedScene:
		return server._fail("不是有效场景文件: %s(类型: %s)" % [scene, scene_res.get_class() if scene_res else "null"])
	# 独立进程模式: 编辑器 F5 不能传命令行参数(EditorInterface.play_custom_scene 无此入口),
	# 而联机调试恰恰要给每个客户端不同的 --role/--port。此时自己 spawn 进程。
	# 该进程没有 EngineDebugger 调试线, 只能靠它自己开的 MCP 端点寻址。
	var extra: String = VariantTool.get_string(args, "extra_args").strip_edges()
	if not extra.is_empty():
		ProcessState.game_owner = server.actor(args)
		ProcessState.game_token = JobTool.new_token()
		return _attach_game_token(_spawn_game_process(scene, extra))
	# 以调试模式启动(等效编辑器 F5): 编辑器自动建立 EngineDebugger 调试线。
	server._mod("MCPEditorEnv").play_custom_scene(scene)
	# 谁启动的游戏、凭据是什么, 在**启动处**统一铸一次 —— 否则 run_tests 自动启动会拿不到 token,
	# 后续"只收自己启动的那个"就判不出来。
	ProcessState.game_owner = server.actor(args)
	ProcessState.game_token = JobTool.new_token()
	var ok_ready := await _wait_game_ready(15.0)
	if not ok_ready:
		return server._ok("已启动游戏(场景=%s), 但调试线 %d 秒内未就绪, 稍后重试运行时工具。" % [scene, int(15.0)])
	return server._ok("已启动游戏(调试模式, 场景=%s), 运行时工具已就绪。" % scene)


## 把 game_token 同时挂进结构化结果与正文: 客户端可能只看正文, 只放 structuredContent 会让它拿不到凭据。
func _attach_game_token(result: Dictionary) -> Dictionary:
	var out := result.duplicate(true)
	var sc: Variant = out.get("structuredContent", null)
	var scd: Dictionary = (sc as Dictionary).duplicate(true) if sc is Dictionary else {}
	scd["game_owner"] = ProcessState.game_owner
	scd["game_token"] = ProcessState.game_token
	scd["owner_verified"] = not (ProcessState.game_owner.is_empty() or ProcessState.game_owner == "shared")
	out["structuredContent"] = scd
	var content: Variant = out.get("content", null)
	if content is Array and not (content as Array).is_empty():
		var first: Variant = (content as Array)[0]
		if first is Dictionary:
			var c: Dictionary = first
			c["text"] = str(c.get("text", "")) + "\n（game_token=%s —— 停止这个游戏时带上它; 不带 token 且身份不可验证时, stop 会被拒绝要求 force=true。）" % ProcessState.game_token
	return out


func _call_stop_game(args: Dictionary) -> Dictionary:
	if not Engine.is_editor_hint():
		return server._fail("仅在编辑器模式可停止游戏")
	var has_session: bool = server.debugger_plugin != null and server.debugger_plugin.has_active_session()
	# 会话可能在测试结束/断线后消失, 而编辑器仍在"播放中"(进程还活着) —— 那种情况必须能停,
	# 否则 run_tests 自动拉起的游戏会变成没人管得到的孤儿进程。
	var playing: bool = bool(server._mod("MCPEditorEnv").is_playing_scene()) if Engine.is_editor_hint() else false
	if not has_session and not playing and ProcessState.spawned_game_pids.is_empty():
		return server._fail("当前没有运行中的游戏")
	# 没有调试会话就无法证明"这个游戏是谁启动的": 可能是你手动 F5 正在玩的那个。
	# 不静默停 —— 要停必须显式 force。
	if not has_session and not VariantTool.get_bool(args, "force"):
		return server._err_conflict("没有调试会话, 无法证明这个游戏是谁启动的",
			"若确实要停编辑器里当前那个游戏(例如你手动 F5 的), 再带 force=true 调用")
	var me: String = str(server.actor(args))
	var token := VariantTool.get_string(args, "game_token").strip_edges()
	var token_ok := not token.is_empty() and token == ProcessState.game_token
	var owner_known := not (ProcessState.game_owner.is_empty() or ProcessState.game_owner == "shared")
	# 停别人的游戏是破坏性的: 他可能正在断点里看状态、正在跑截图/输入模拟。
	# 归属不可证明(共享身份/没带 token)时**不静默放行**, 而是要求明示: 带 token 或 force。
	if has_session and not VariantTool.get_bool(args, "force") and not token_ok and not (owner_known and not JobTool.owners_differ(ProcessState.game_owner, me)):
		return server._err_conflict(
			"拒绝停止游戏: 启动者不可验证(game_owner=%s, 你是 %s, game_token 未命中)。" % [ProcessState.game_owner if not ProcessState.game_owner.is_empty() else "(未知)", me],
			"按顺序试: ① 带上启动时返回的 game_token; ② 用 whoami 确认自己的 actor(多代理时应显式传 actor); ③ 确认要停别人的游戏才带 force=true。",
			{"game_owner": ProcessState.game_owner, "actor": me, "stopped": false, "token_matched": token_ok})
	server._mod("MCPEditorEnv").stop_playing_scene()
	# 联机多开时 spawn 出来的独立进程没有调试线, stop_playing_scene 停不到它们 ——
	# 不在这里收尾就会留下孤儿进程(占着端口, 下次再起会撞上)。
	var killed := _kill_spawned_games()
	var prior_owner := ProcessState.game_owner
	ProcessState.game_owner = ""
	ProcessState.game_token = ""
	server._game_ready = false
	# 主动停止: 上一轮的错误副本不再代表当前状态, 别让下一次调用背上旧的"崩溃"提示
	server._game_error_digest.clear()
	var warn := ""
	if not token_ok and not owner_known:
		warn = "\n注意: 这次停止的凭据不可验证(启动者未知且未带 game_token) —— 多次出现说明各方都没传 actor, 归属校验等于没开。"
	var extra := ""
	if killed > 0:
		extra = "\n另终止了 %d 个联机 spawned 独立进程。" % killed
	return server._ok("已停止游戏(启动者: %s)%s%s" % [prior_owner if not prior_owner.is_empty() else "unknown", warn, extra])


## 杀掉本会话 spawn 的独立游戏进程, 返回终止个数。
func _kill_spawned_games(only: Array = []) -> int:
	var n := 0
	var keep: Array = []
	for pid in ProcessState.spawned_game_pids:
		if not only.is_empty() and not only.has(pid):
			keep.append(pid)
			continue
		if int(pid) > 0 and OS.is_process_running(int(pid)):
			OS.kill(int(pid))
			n += 1
	ProcessState.spawned_game_pids = keep
	return n


## 等待游戏调试会话结束(供 start 前自动停止旧实例用)，超时返回 false
func _wait_game_stopped(timeout_sec: float = 5.0) -> bool:
	var deadline := Time.get_ticks_msec() + int(timeout_sec * 1000)
	while Time.get_ticks_msec() < deadline:
		if not _has_game_session():
			return true
		await server.get_tree().create_timer(0.1).timeout
	return not _has_game_session()


## 等待游戏进程的调试线桥接就绪(session 已激活 且 收到 dev_mcp:ready)，超时返回 false
func _wait_game_ready(timeout_sec: float = 15.0) -> bool:
	var deadline := Time.get_ticks_msec() + int(timeout_sec * 1000)
	while Time.get_ticks_msec() < deadline:
		if bool(server._game_ready) and _has_game_session():
			return true
		await server.get_tree().create_timer(0.1).timeout
	return false


# ------------------------------------------------------------
# 通用长任务查询(与具体工具无关)
# 客户端只认一条规则: 返回体里有 job_id 且 running → job_wait(job_id) 循环。
# job 状态在"跑任务的进程"里, 这里自动判断在本进程还是游戏进程, 调用方不必关心。
# ------------------------------------------------------------

func call_job_wait_local(args: Dictionary) -> Dictionary:
	# 等待时长**固定** 28s(JobTool.DEFAULT_WAIT_MS): 不接受调用方指定 ——
	# 传大值只会把自己卡到 MCP 客户端的 30s 上限, 传小值则无谓地多次往返。
	# JobTool.wait 内部 await 主循环帧, 是协程 —— 必须 await
	var id := VariantTool.get_string(args, "job_id").strip_edges()
	var snap: Dictionary = await JobTool.wait(id)
	var token := VariantTool.get_string(args, "job_token").strip_edges()
	if not token.is_empty():
		# 只读核对 + 回显: 手里只有 id+token 的调用方用它确认两者配套(也方便包装层把凭据带回上层)。
		var matched := JobTool.token_matches(id, token)
		snap["token_matched"] = matched
		if matched:
			snap["job_token"] = token
	return server._ok_json(snap)


func call_job_wait_routed(args: Dictionary) -> Dictionary:
	return await _route_job("job_wait", args, call_job_wait_local)


func call_job_cancel_local(args: Dictionary) -> Dictionary:
	var id := VariantTool.get_string(args, "job_id").strip_edges()
	# 取消是**破坏性**操作: 别人的长任务(可能是全量测试/原生构建)不能被一句 job_cancel 掐掉。
	var st := JobTool.status(id)
	# 根本不存在的 job: 如实报"未知 job_id", 别让它伪装成"归属不可验证"(那会把调用方引去折腾 token)。
	if st.has("error"):
		return server._ok_json(st)
	var owner := str(st.get("owner", ""))
	var me: String = str(server.actor(args))
	var token := VariantTool.get_string(args, "job_token").strip_edges()
	var token_ok := JobTool.token_matches(id, token)
	# 显式传了 token 却不匹配 ⇒ 一定是搞错了(拿了别的 job 的凭据), 必须硬拒, 不能落到 force 之外放行。
	if not token.is_empty() and not token_ok and not VariantTool.get_bool(args, "force"):
		return server._err_conflict(
			"拒绝取消 job %s: job_token 与该 job 不匹配(它属于另一次启动)。" % (id if not id.is_empty() else "(active)"),
			"核对 job_id 与启动时返回的 job_token; 只想看进度请用 job_wait/job_list(它们不需要凭据)。",
			{"job_id": id, "actor": me, "cancelled": false, "token_matched": false})
	var owner_known := not (owner.is_empty() or owner == "shared")
	var owner_ok := owner_known and not JobTool.owners_differ(owner, me)
	if not VariantTool.get_bool(args, "force") and not token_ok and not owner_ok:
		# 认领: **只**在"归属本来就不可能验证"(owner 为空/shared)时开放。这是"忘存 token"的恢复路径 ——
		# 具名 owner 不属于你时绝不放行(那不是归属不可验证, 是明确属于别人)。
		if VariantTool.get_bool(args, "claim") and not owner_known:
			var c := JobTool.claim(id, me)
			if not bool(c.get("ok", false)):
				return server._err_conflict(
					"拒绝取消 job %s: 归属不可验证, 且它已被 %s 认领(认领先到先得)。" % [id if not id.is_empty() else "(active)", str(c.get("claimed_by", "(未知)"))],
					"用 whoami 确认你的 actor; 若确实是你的任务但已被别人认领, 说明两边都没传 actor —— 之后请每次调用都带 actor, 或保存启动时返回的 job_token, 或确认后用 force=true。",
					{"job_id": id, "owner": owner, "actor": me, "cancelled": false, "claimed_by": str(c.get("claimed_by", ""))})
			var claimed := JobTool.cancel(id)
			claimed["verified_by"] = "claim"
			claimed["claimed_by"] = str(c.get("claimed_by", ""))
			claimed["warning"] = "本次是通过**认领**取消的(owner 不可验证, 认领先到先得且已记入 claimed_by/日志)。要紧的是下次启动任务后保存 job_token, 或每次调用都传 actor。"
			LogTool.log("MCP", "job 认领: %s 由 %s 认领并取消(原 owner=%s)" % [id, me, owner if not owner.is_empty() else "(空)"])
			return server._ok_json(claimed)
		return server._err_conflict(
			"拒绝取消 job %s: 归属不可验证(owner=%s, 你是 %s, 未带匹配的 job_token)。" % [id if not id.is_empty() else "(active)", owner if not owner.is_empty() else "(未知)", me],
			"按顺序试: ① 带上该 job 启动时返回的 job_token; ② 用 whoami 确认自己的 actor(多代理时应显式传 actor); ③ 忘了存 token 且 owner 不可验证时带 claim=true(先到先得, 会记录认领者); ④ 确认要打断别人的任务才带 force=true。",
			{"job_id": id, "owner": owner, "actor": me, "cancelled": false, "token_matched": false, "claim_available": not owner_known})
	var out := JobTool.cancel(id)
	out["verified_by"] = "token" if token_ok else ("actor" if owner_known else "none")
	return server._ok_json(out)


func call_job_cancel_routed(args: Dictionary) -> Dictionary:
	return await _route_job("job_cancel", args, call_job_cancel_local)


## 列出 job: 本地有就直接给本地; 本地空且有游戏会话时才去问游戏进程。
## 与 wait/cancel 的"先探本地"不同 —— 列表没有 id 可探, 本地"空列表"本身不是答案。
func call_job_list_local(args: Dictionary) -> Dictionary:
	var listed := JobTool.list()
	var me: String = str(server.actor(args))
	for it in listed.get("items", []):
		var item: Dictionary = it
		var owner := str(item.get("owner", ""))
		# mine 是"这条是不是我起的": 未知身份(shared)时一律算 mine, 免得调用方误判为自己不该等。
		item["mine"] = not JobTool.owners_differ(owner, me)
		# 与 mine 并列的诚实字段: mine=true 也可能只是"两边都不可验证", 调用方据此决定要不要带 token。
		item["owner_verified"] = not (owner.is_empty() or owner == "shared")
	listed["actor"] = me
	if me.is_empty() or me == "shared":
		listed["identity_warning"] = "你的 actor 是 shared(请求 _meta 里没有 clientInfo, 也没显式传 actor): 此时 mine 全为 true、job_cancel 分不清人 —— 要让归属真正生效, 启动长任务后保存返回的 job_token, 或每次调用都传 actor。"
	return server._ok_json(listed)


func call_job_list_routed(args: Dictionary) -> Dictionary:
	# 必须走 _local 版本: 归属标记(mine/actor)是在那里打的, 直接读 JobTool.list() 会漏掉。
	var local: Dictionary = call_job_list_local(args)
	var local_count := int((local.get("structuredContent", {}) as Dictionary).get("count", 0))
	if local_count > 0 or not _has_game_session():
		return local
	var r: Dictionary = await server._call_runtime_proxy("job_list", args)
	if not bool(r.get("is_error", false)):
		return r
	return server._ok_json(local)


## ------- measure_perf: 帧率 / 引擎指标 -------
## action=snapshot(即时指标) / fps(采样 N 帧) / history(历史耗时基线) / reset(清基线)。
## 逻辑微基准**不走这里**: 用 run_tests 传内联 TestCase + assert_under_ms —— 那边才有断言与历史基线。

func call_measure_perf_local(args: Dictionary) -> Dictionary:
	var action := VariantTool.get_string(args, "action", "snapshot").strip_edges().to_lower()
	match action:
		"snapshot":
			return server._ok_json(PerfTool.snapshot())
		"fps":
			var frames := clampi(VariantTool.get_int(args, "frames", 120), 10, 1200)
			var warmup := clampi(VariantTool.get_int(args, "warmup", 30), 0, 600)
			var report: Dictionary = await PerfTool.sample_frames(frames, warmup)
			if report.has("error"):
				return server._err_transient(str(report["error"]), "改在游戏进程里调用(action=fps 需要真实帧循环)")
			return server._ok_json(report)
		"history":
			return server._ok_json({"items": PerfTool.history_all(VariantTool.get_string(args, "key").strip_edges())})
		"reset":
			PerfTool.clear_history()
			return server._ok_json({"cleared": true})
	return server._fail("action 必须是 snapshot / fps / history / reset, 收到: '%s'" % action)


func call_measure_perf_routed(args: Dictionary) -> Dictionary:
	var process := _require_process(args)
	if process == "game":
		return await server._call_runtime_proxy("measure_perf", args)
	if process == "" or process == "editor":
		return await call_measure_perf_local(args)
	return server._fail("process 必须是 editor / game, 收到: '%s'" % process)


## 可构建的原生 target 名(供 build_native 报错时列选项)。
func _native_target_names() -> Array[String]:
	var out: Array[String] = []
	var ge: Variant = _load_optional(GDE_REBUILD_PATH)
	if ge == null:
		return out
	var st: Dictionary = ge.native_status()
	for t in st.get("targets", []):
		var name := String((t as Dictionary).get("target", ""))
		if name != "" and not out.has(name):
			out.append(name)
	return out


## ------- build_native: 原生扩展构建 -------
## 构建流程**只存在于 GDExtensionRebuild**(菜单与 MCP 共用同一份), 这里只做 action 分发 + job 包装。

func call_build_native_local(args: Dictionary) -> Dictionary:
	var action := VariantTool.get_string(args, "action", "status").strip_edges().to_lower()
	var ge: Variant = _load_optional(GDE_REBUILD_PATH)
	if ge == null:
		return _missing_dep_error("build_native", GDE_REBUILD_PATH)
	match action:
		"status":
			return server._ok_json(ge.native_status())
		"build":
			var restart := bool(args.get("restart", false))
			# 必须显式指定插件: 全部构建会把没改的插件也重链一遍, 产物时间戳因此变化。
			# schema 已把 plugin 标为必填(见 MCPActions), 这里再兜一层并给出可选项。
			var plugin := VariantTool.get_string(args, "plugin").strip_edges()
			if plugin == "":
				return server._fail("build 必须指定 plugin(要全部构建请显式传 \"all\")。可选: %s"
						% ", ".join(PackedStringArray(_native_target_names())))
			return await _run_as_job("build_native",
				func() -> Dictionary: return await ge.build_now(restart, plugin),
				JobTool.DEFAULT_WAIT_MS, _queue_wait_ms(args), _owner(args))
	return server._fail("action 必须是 status / build, 收到: '%s'" % action)


## ------- export_build: 导出走 CLI -------
## 导出是典型的"CLI 该干的活": 进程隔离、退出码、可进流水线。这里只做参数整理 + job 包装。

func call_export_build_local(args: Dictionary) -> Dictionary:
	if not Engine.is_editor_hint():
		return server._fail("导出只能在编辑器进程执行")
	var preset := VariantTool.get_string(args, "preset").strip_edges()
	var presets := _export_presets()
	if preset.is_empty():
		return server._fail("preset 必填。可用: %s" % (", ".join(PackedStringArray(presets)) if not presets.is_empty() else "项目里没有 export_presets.cfg"))
	if not presets.has(preset):
		return server._fail("预设不存在: %s。可用: %s" % [preset, ", ".join(PackedStringArray(presets))])
	var out_path := VariantTool.get_string(args, "output_path").strip_edges()
	var debug_build := bool(args.get("debug", false))
	var timeout_sec := clampf(VariantTool.get_float(args, "timeout_sec", 1800.0), 0.0, 86400.0)
	var wait_sec := clampf(VariantTool.get_float(args, "wait_sec", 5.0), 0.0, 25.0)
	return await _run_as_job("export_build:%s" % preset,
		func() -> Dictionary: return await _export_sync(preset, out_path, debug_build, timeout_sec),
		int(wait_sec * 1000.0), _queue_wait_ms(args), _owner(args))


func _export_sync(preset: String, out_path: String, debug_build: bool, timeout_sec: float) -> Dictionary:
	var tp: Variant = _load_optional(TEST_PROCESS_PATH)
	if tp == null:
		return _missing_dep_error("export_build", TEST_PROCESS_PATH)
	var argv := PackedStringArray(["--headless", "--path", str(tp.project_dir()),
		"--export-debug" if debug_build else "--export-release", preset])
	if not out_path.is_empty():
		argv.append(out_path)
	var raw: Dictionary = await tp.run_engine(server.get_tree(), argv, timeout_sec, JobTool.is_cancelled)
	if not bool(raw.get("started", false)):
		return server._err_internal("导出子进程未能启动: %s" % str(raw.get("error", "")),
			"确认 Godot 可执行文件可启动; 也可以在终端直接跑同样的命令行")
	var tail := str(raw.get("log_tail", ""))
	var ok := int(raw.get("exit_code", -1)) == 0 and not bool(raw.get("timed_out", false)) and not bool(raw.get("cancelled", false))
	var payload := {
		"preset": preset,
		"mode": "debug" if debug_build else "release",
		"output_path": out_path,
		"exit_code": int(raw.get("exit_code", -1)),
		"timed_out": bool(raw.get("timed_out", false)),
		"cancelled": bool(raw.get("cancelled", false)),
		"elapsed_ms": int(raw.get("elapsed_ms", 0)),
		"log_tail": tail,
	}
	if ok:
		return server._ok_json(payload)
	payload["message"] = "导出失败(exit=%d); 日志尾部见 log_tail" % int(raw.get("exit_code", -1))
	payload["recovery"] = "常见原因: 未安装导出模板、预设缺导出路径、脚本编译错误。修好后重跑, 该任务不会自动重试。"
	payload["error_category"] = "runtime"
	return server._fail(str(payload["message"]), str(payload["recovery"]))


## export_presets.cfg 里的 [preset.N] name="..."。没有该文件 = 项目还没配导出。
func _export_presets() -> Array:
	var path := "res://export_presets.cfg"
	if not FileAccess.file_exists(path):
		return []
	var out: Array = []
	for line in FileAccess.get_file_as_string(path).split("\n"):
		var t := line.strip_edges()
		if t.begins_with("name=") and t.length() > 6:
			out.append(t.substr(5).strip_edges().trim_prefix("\"").trim_suffix("\""))
	return out


## job 状态存在**跑任务的那个进程**里: 先查本进程, 没有再转发游戏进程。
## wait / cancel 的路由逻辑完全相同, 抽在这里避免两份拷贝各自漂移。
func _route_job(tool: String, args: Dictionary, local: Callable) -> Dictionary:
	var job_id := VariantTool.get_string(args, "job_id").strip_edges()
	var probe := JobTool.status(job_id)
	if not probe.has("error"):
		return await local.call(args)
	if not _has_game_session():
		return server._ok_json(probe)
	# 只转 job_id 会把 actor/force/job_token 丢在编辑器侧 —— 游戏进程上的归属校验随即退化成 shared。
	var fwd := {"job_id": job_id}
	for k in ["actor", "force", "job_token"]:
		if args.has(k):
			fwd[k] = args[k]
	var r: Dictionary = await server._call_runtime_proxy(tool, fwd)
	if not bool(r.get("is_error", false)):
		return r
	return server._ok_json(probe)   # 两边都没有 → 返回本进程的原始错误
