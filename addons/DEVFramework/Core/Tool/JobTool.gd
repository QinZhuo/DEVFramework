class_name JobTool extends RefCounted

## 长任务底层: **启动即返回, 超窗给凭据, 客户端轮询**。

## 单次调用最多等多久(毫秒)。
const DEFAULT_WAIT_MS := 28000
## job_wait 允许客户端指定的上限(毫秒): 再长也会被客户端自己掐断, 没意义。

## 超出则淘汰最旧的。
const MAX_KEPT_JOBS := 16
## 已结束 job 的保留时长(毫秒): 超期即回收, 长会话不会无限堆积
const KEEP_FINISHED_MS := 1800000
## 单个 job 的**绝对**上限(秒): 最后的兜底, 防"协程挂住但一直有假进展"。0=不限。
const MAX_JOB_SETTING := "dev_framework/mcp/job_max_sec"
const DEFAULT_MAX_JOB_SEC := 3600
## **无进展**判死(秒): 上报过进度的任务, 这么久没有进展/心跳就判 timeout。0=关闭。
## 不用总时长: 长任务的特征是"一直在动", 挂死的特征是"不动了", 总时长会把正常长任务一起判死。
const STALL_JOB_SETTING := "dev_framework/mcp/job_stall_sec"
const DEFAULT_STALL_SEC := 300

static func max_job_ms() -> int:
	return maxi(int(ProjectSettings.get_setting(MAX_JOB_SETTING, DEFAULT_MAX_JOB_SEC)), 0) * 1000

static func stall_ms() -> int:
	return maxi(int(ProjectSettings.get_setting(STALL_JOB_SETTING, DEFAULT_STALL_SEC)), 0) * 1000
## 速率采样窗口(毫秒): 只看最近这段的进度增量 —— 长任务里"当下速度"比全程平均更能反映还要多久。
const RATE_WINDOW_MS := 3000
## 超出丢最旧。
const MAX_SAMPLES := 64

static var _jobs: Dictionary = {}
static var _seq := 0
## 当前正在跑的 job(同一时刻只允许一个: 长任务通常改共享状态, 并发会互相污染)
static var _active := ""
## job 落终态时回调(job_id)。挂了 MCP 的 notifications/tasks 推送 —— 省掉客户端轮询;
## 无人订阅时是空操作, 故 Core 层不需要知道有没有人听。
static var finish_hook: Callable = Callable()

## 一次性凭据: 启动时返回, 取消时凭它证明"这是我的任务"。真实 MCP 客户端不发 Mcp-Session-Id,
## 归属校验默认形同虚设; token 与身份无关, 谁拿到谁能取消, 所以只回给启动者(不进 status/job_list)。
static func new_token() -> String:
	return "%08x%04x" % [absi(Time.get_ticks_usec() & 0xFFFFFFFF), absi(randi() & 0xFFFF)]


## 该 job 的凭据是否对得上(空 job_id 时按"当前 active"解析)。
static func token_matches(job_id: String, token: String) -> bool:
	if token.is_empty():
		return false
	var id := job_id if not job_id.is_empty() else _pick()
	var job: Dictionary = _jobs.get(id, {})
	if job.is_empty():
		return false
	return str(job.get("token", "")) == token


## 认领: 归属不可验证(owner 为空/shared)时**先到先得**, 记下"这是我起的"。它不是安全机制,
## 而是"可恢复 + 可追责": 认领者会被记进 claimed_by 并写日志。具名 owner 不走认领(否则等于绕过校验)。
static func claim(job_id: String, by: String) -> Dictionary:
	var who := by.strip_edges()
	var id := job_id if not job_id.is_empty() else _pick()
	var job: Dictionary = _jobs.get(id, {})
	if who.is_empty():
		return {"ok": false, "error": "认领需要一个非空的 actor"}
	if job.is_empty():
		return {"ok": false, "error": "未知 job_id: '%s'" % job_id}
	var holder := str(job.get("claimed_by", ""))
	if holder.is_empty():
		job["claimed_by"] = who
		return {"ok": true, "claimed_by": who, "first_claim": true}
	return {"ok": holder == who, "claimed_by": holder, "first_claim": false}


## 两个归属标识是否算"不同人"。shared/空 = 未知身份, 不参与判定 —— 宁可少拦一次, 不可误拦。
static func owners_differ(a: String, b: String) -> bool:
	if a.is_empty() or b.is_empty() or a == "shared" or b == "shared":
		return false
	return a != b


## 启动并**立即返回**快照(刻意不含 await: 老调用点不必改写)。已有任务在跑时不启动, 回别人的快照
## 并标 started_now=false —— 免得调用方把别人的结果当成自己的。要排队请用 start_or_queue()。
static func start(key: String, work: Callable, owner := "") -> Dictionary:
	if _active != "":
		return _already_running_snapshot("已有任务在跑(%s)。**本次没有启动你的任务**, 上面是它的快照。" % str(status(_active).get("key", "")))
	return _launch(key, work, owner)


## 排队启动: 已有任务在跑时先等它结束(最多 queue_wait_ms)。多调用方共用实例时, "第二个人的测试"
## 才不会变成"第一个人的 job 快照"。含 await ⇒ 调用方必须 await; 普通启动用 start()。
static func start_or_queue(key: String, work: Callable, queue_wait_ms: int, owner := "") -> Dictionary:
	if _active != "" and queue_wait_ms > 0:
		var deadline := Time.get_ticks_msec() + queue_wait_ms
		while _active != "" and Time.get_ticks_msec() < deadline:
			await Engine.get_main_loop().process_frame
		if _active != "":
			var busy := _already_running_snapshot("排队等了 %dms 仍未轮到(前一个任务还在跑), 本次没有启动你的任务。" % queue_wait_ms)
			busy["queued"] = true
			return busy
	return start(key, work, owner)


## start / start_or_queue 共用。owner 只用于归属与越权取消判定, 不参与调度。
static func _launch(key: String, work: Callable, owner := "") -> Dictionary:
	_seq += 1
	# 带进程标识: 编辑器与游戏进程各自从 job_1 计数, 撞号时才能区分来源。
	var id := "%s_job_%d" % [_proc_tag(), _seq]
	_jobs[id] = {
		# token 刻意与 owner 并列: owner 可能不可信(shared), token 永远是可信凭据。
		"token": new_token(),
		"job_id": id, "key": key, "owner": owner, "status": "running",
		"progress": 0, "total": 0, "current": "", "message": "",
		"started_at": Time.get_ticks_msec(), "started_us": Time.get_ticks_usec(), "finished_at": 0,
		# 墙上时钟单独记: MCP Tasks 协议要 ISO8601 时间戳, 而 _at 系列是单调时钟(不可跨会话换算)。
		"started_wall": _now_wall(), "updated_wall": _now_wall(), "finished_wall": 0.0,
		# reported = 是否上报过进度: 从没上报过的任务(构建/导出)不走无进展判死, 只受总时长约束。
		"last_activity_at": Time.get_ticks_msec(), "reported": false,
		"result": {}, "cancel_requested": false, "samples": [],
	}
	_active = id
	_prune()
	# 必须把 work 推到**下一帧**再执行: 启动者当帧还要继续跑, 同帧执行会卡住它的调用栈。
	var starter := func() -> void: _run(id, work)
	# 用 call_deferred(下一帧空闲原语)而不是 0 秒 SceneTreeTimer: 后者要等主循环空闲, headless 下时机不确定。
	starter.call_deferred()
	var snap := status(id)
	# 与 _already_running_snapshot 对称: 调用方只认这一个字段就知道"这次到底跑没跑我的任务"。
	snap["started_now"] = true
	snap["job_token"] = str(_jobs[id].get("token", ""))
	if owner.is_empty() or owner == "shared":
		snap["owner_verified"] = false
		snap["token_hint"] = "本次调用方身份不可验证(owner=shared)。要保证只有你能取消这个任务: 取消时带上 job_token=%s, 或调用时传 actor。之后调 job_cancel 不带 token 时, 任何调用方都能取消它。" % snap["job_token"]
	else:
		snap["owner_verified"] = true
	return snap


## 核心是 started_now=false: 否则调用方会把别人的 job_id 当成这次的结果。
static func _already_running_snapshot(prefix: String) -> Dictionary:
	var running := status(_active)
	running["already_running"] = true
	running["started_now"] = false
	running["hint"] = prefix + " 要排队请带 queue=true 重新调用; 要读它的结果用 job_wait(job_id=\"%s\")。" % str(running.get("job_id", ""))
	return running


## 等任务结束(最多 wait_ms)。
static func wait(job_id: String, wait_ms := DEFAULT_WAIT_MS) -> Dictionary:
	var id := job_id if job_id != "" else _active
	if id == "":
		return {"error": "没有可等价的 job(还没启动过任务?)"}
	var deadline := Time.get_ticks_msec() + mini(wait_ms, DEFAULT_WAIT_MS)
	while true:
		var job: Dictionary = _jobs.get(id, {})
		if job.is_empty():
			return {"error": "未知 job_id: '%s'" % id}
		if str(job["status"]) != "running":
			return status(id)
		if Time.get_ticks_msec() >= deadline:
			return status(id)
		await Engine.get_main_loop().process_frame
	return status(id)

static func status(job_id := "") -> Dictionary:
	var id := job_id if job_id != "" else _pick()
	if id == "":
		return {"error": "没有可用的 job(还没启动过任务?)"}
	var job: Dictionary = _jobs.get(id, {})
	if job.is_empty():
		return {"error": "未知 job_id: '%s'(可用: %s)" % [job_id, _ids_text()]}
	var snap := _snapshot(id, job)
	# 已完成就把结果一并带上: 轮询到 done 那一次就能拿到全部明细, 省一次往返。
	if str(job["status"]) != "running":
		snap.merge(job.get("result", {}), true)
		snap["status"] = str(job["status"])
	return snap

## 列出本进程记得的所有 job(最近的在前)。
static func list() -> Dictionary:
	_prune()
	var ids: Array = _jobs.keys()
	ids.sort()
	ids.reverse()
	var items: Array = []
	for k in ids:
		var snap := _snapshot(str(k), _jobs[k])
		snap["active"] = str(k) == _active
		# 只给摘要: 完整结果可能很大, 要明细用 job_wait(job_id)。
		snap.erase("current")
		items.append(snap)
	return {
		"count": items.size(),
		"active": _active,
		"items": items,
		"hint": "要完整结果(含 result)用 job_wait(job_id); 这里只列摘要。" if not items.is_empty() else "本进程还没有启动过 job。",
		"process": "editor" if Engine.is_editor_hint() else "game",
		"kept_max": MAX_KEPT_JOBS,
	}

static func cancel(job_id := "") -> Dictionary:
	var id := job_id if job_id != "" else _pick()
	var job: Dictionary = _jobs.get(id, {})
	if job.is_empty():
		return {"error": "未知 job_id: '%s'" % job_id}
	job["cancel_requested"] = true
	return {"job_id": id, "cancel_requested": true,
		"hint": "取消在任务的下一个检查点生效(无法中途掐断正在 await 的协程)"}

## 任务内部上报进度。
static func report(progress: int, total := -1, current := "", message := "") -> void:
	if _active == "":
		return
	var job: Dictionary = _jobs.get(_active, {})
	if job.is_empty():
		return
	var before := int(job.get("progress", 0))
	job["progress"] = maxi(before, progress)
	# 上报即"还活着": 无进展判死看这个时刻, 而不是进度有没有变化。
	job["last_activity_at"] = Time.get_ticks_msec()
	job["updated_wall"] = _now_wall()
	job["reported"] = true
	# 只在实际推进时记采样点: 速率外推靠这些点。
	if int(job["progress"]) != before:
		_note_progress(job)
	if total >= 0:
		job["total"] = total
	if current != "":
		job["current"] = current
	if message != "":
		job["message"] = message

## 心跳: 任务仍在推进但进度数字没变(一个用例方法跑 9 分钟)。没有它, 无进展判死会把正常长用例
## 当挂死; 有它, 判死阈值可以压到"几分钟没动静"。
static func touch() -> void:
	if _active == "":
		return
	var job: Dictionary = _jobs.get(_active, {})
	if job.is_empty():
		return
	job["last_activity_at"] = Time.get_ticks_msec()


## 任务内部检查是否被请求取消(在用例/步骤边界调用)
static func is_cancelled() -> bool:
	if _active == "":
		return false
	return bool((_jobs.get(_active, {}) as Dictionary).get("cancel_requested", false))

## 复位(ResetTool 会调)。
static func clear() -> void:
	var running: Dictionary = _jobs.get(_active, {})
	var keep := ""
	if not running.is_empty() and str(running.get("status", "")) == "running":
		keep = _active
	_jobs.clear()
	if keep != "":
		_jobs[keep] = running
	_active = keep

static func _run(id: String, work: Callable) -> void:
	_watchdog(id)   # 看门狗: work 卡死时把 job 落成 timeout, 别让调用方永远看到 running
	var out: Variant = await work.call()
	var job: Dictionary = _jobs.get(id, {})
	if job.is_empty():
		return  # 被 clear 掉了
	if str(job.get("status", "")) == "timeout":
		return  # 看门狗已裁决, 保留 timeout 状态(返回值迟到也不再改判)
	job["result"] = out if out is Dictionary else {"value": out}
	job["finished_at"] = Time.get_ticks_msec()
	job["current"] = ""
	# 历史基线: 下次同类任务有"上次用时"可参考, 也是 ETA 的兜底。
	var dur_us := PerfTool.now_us() - int(job.get("started_us", PerfTool.now_us()))
	PerfTool.record("job:" + str(job.get("key", "")), PerfTool.to_ms(maxi(dur_us, 0)))
	PerfTool.flush_history()
	var failed := false
	if out is Dictionary:
		failed = int((out as Dictionary).get("failed", 0)) > 0 or bool((out as Dictionary).get("aborted", false))
	job["status"] = "failed" if failed else "done"
	job["finished_wall"] = _now_wall()
	job["updated_wall"] = job["finished_wall"]
	if _active == id:
		_active = ""
	_notify_finished(id)

## 协程挂死时无法从外部掐断, 但必须给调用方一个确定结论。
static func _watchdog(id: String) -> void:
	while true:
		await Engine.get_main_loop().process_frame
		var job: Dictionary = _jobs.get(id, {})
		if job.is_empty() or str(job.get("status", "")) != "running":
			return
		var reason := timeout_reason(job)
		if reason != "":
			job["status"] = "timeout"
			job["finished_at"] = Time.get_ticks_msec()
			job["finished_wall"] = _now_wall()
			job["updated_wall"] = job["finished_wall"]
			job["result"] = {"error": reason}
			if _active == id:
				_active = ""
			_notify_finished(id)
			return


## 判死口径(纯函数, 用例可直接钉住): "" = 还活着, 否则返回原因。
## 两条线: ① 上报过进度的任务连续 stall_ms() 无进展/心跳; ② 总时长超过 max_job_ms()。now 可显式传值。
static func timeout_reason(job: Dictionary, now := -1) -> String:
	var at := now if now >= 0 else Time.get_ticks_msec()
	var stall := stall_ms()
	if stall > 0 and bool(job.get("reported", false)):
		var last := int(job.get("last_activity_at", job.get("started_at", at)))
		if at - last > stall:
			return "任务已 %d 秒没有任何进展(最后一次进展在 %d 秒前), 已判超时(其协程可能仍在后台跑)" % [
				stall / 1000, (at - last) / 1000]
	var cap := max_job_ms()
	if cap > 0 and at - int(job.get("started_at", at)) > cap:
		return "任务总时长超过上限 %d 秒, 已判超时(其协程可能仍在后台跑)" % (cap / 1000)
	return ""

static func _snapshot(id: String, job: Dictionary) -> Dictionary:
	var started := int(job.get("started_at", 0))
	var finished := int(job.get("finished_at", 0))
	var elapsed := (finished if finished > 0 else Time.get_ticks_msec()) - started
	var running := str(job.get("status", "")) == "running"
	# 结束的 job 给 0, 客户端不必先判 running 才看 ETA。
	var eta := _eta_ms(job, elapsed) if running else 0
	var rate := _rate(job) if running else 0.0
	return {
		"job_id": id,
		"key": str(job.get("key", "")),
		"owner": str(job.get("owner", "")),
		"status": str(job.get("status", "")),
		"running": running,
		"progress": int(job.get("progress", 0)),
		"total": int(job.get("total", 0)),
		"current": str(job.get("current", "")),
		"message": str(job.get("message", "")),
		"elapsed_ms": elapsed,
		"elapsed_text": PerfTool.fmt_ms(float(elapsed)),
		"rate": snappedf(rate, 0.01),
		"eta_ms": eta,
		"eta_text": "未知" if eta < 0 else PerfTool.fmt_ms(float(eta)),
		"cancel_requested": bool(job.get("cancel_requested", false)),
	}

## 进度速率(项/秒): 优先取 RATE_WINDOW_MS 窗口内的增量(当下速度比全程平均更能反映还要多久)。
static func _rate(job: Dictionary) -> float:
	var now := Time.get_ticks_msec()
	var progress := int(job.get("progress", 0))
	var base_t := int(job.get("started_at", 0))
	var base_p := 0
	for s in job.get("samples", []):
		if now - int(s.get("t", now)) <= RATE_WINDOW_MS:
			base_t = int(s.get("t", now))
			base_p = int(s.get("p", 0))
			break
	if base_p >= progress:
		base_t = int(job.get("started_at", 0))
		base_p = 0
	var dt := float(now - base_t) / 1000.0
	return 0.0 if dt <= 0.0 else float(progress - base_p) / dt

## 剩余毫秒估算; -1 = 无法预估(既没有确定总数, 也没有同类任务历史)。
static func _eta_ms(job: Dictionary, elapsed_ms: int) -> int:
	var total := int(job.get("total", 0))
	var progress := int(job.get("progress", 0))
	var rate := _rate(job)
	if total > progress and progress > 0 and rate > 0.0:
		return int(ceil(float(total - progress) / rate * 1000.0))
	var hist: Dictionary = PerfTool.history("job:" + str(job.get("key", "")))
	if not hist.is_empty():
		return maxi(0, int(float(hist.get("ms", 0.0))) - elapsed_ms)
	return -1

static func _note_progress(job: Dictionary) -> void:
	var samples: Array = job.get("samples", [])
	samples.append({"t": Time.get_ticks_msec(), "p": int(job.get("progress", 0))})
	while samples.size() > MAX_SAMPLES:
		samples.pop_front()
	job["samples"] = samples

## MCP Tasks 视图: 快照 + 墙上时钟。**不塞进 _snapshot**: job_list 每项都带三个时间戳是纯浪费。
static func task_view(job_id: String) -> Dictionary:
	var id := job_id if job_id != "" else _pick()
	if id.is_empty():
		return {"error": "没有可用的 job(还没启动过任务?)"}
	var job: Dictionary = _jobs.get(id, {})
	if job.is_empty():
		return {"error": "未知 job_id: '%s'" % job_id}
	var snap := status(id)
	snap["started_wall"] = float(job.get("started_wall", 0.0))
	snap["updated_wall"] = float(job.get("updated_wall", snap.get("started_wall", 0.0)))
	snap["finished_wall"] = float(job.get("finished_wall", 0.0))
	return snap


static func _now_wall() -> float:
	return Time.get_unix_time_from_system()


## 有人订阅才推: 回调未绑定时是空操作, 故 Core 层不判断"有没有监听者"。
static func _notify_finished(id: String) -> void:
	if finish_hook.is_valid():
		finish_hook.call(id)


## job id 的进程前缀: 编辑器 e / 游戏 g
static func _proc_tag() -> String:
	return "e" if Engine.is_editor_hint() else "g"

static func _pick() -> String:
	if _active != "":
		return _active
	var best := ""
	var best_seq := -1
	for k in _jobs.keys():
		var n := str(k).get_slice("_", 2).to_int()   # "<tag>_job_<n>"
		if n > best_seq:
			best_seq = n
			best = str(k)
	return best

static func _ids_text() -> String:
	var ids: Array = _jobs.keys()
	ids.sort()
	return ", ".join(ids) if not ids.is_empty() else "(无)"

static func _prune() -> void:
	# 1) TTL: 已结束且超过保留期的回收(长会话反复跑测试不会无限堆积)。
	var now := Time.get_ticks_msec()
	for k in _jobs.keys():
		if str(k) == _active:
			continue
		var job: Dictionary = _jobs[k]
		if str(job.get("status", "")) == "running":
			continue
		var finished := int(job.get("finished_at", 0))
		if finished > 0 and now - finished > KEEP_FINISHED_MS:
			_jobs.erase(k)
	# 2) 数量上限: 仍超限时淘汰最旧的已结束 job。
	if _jobs.size() <= MAX_KEPT_JOBS:
		return
	var keys: Array = _jobs.keys()
	keys.sort()
	for k in keys:
		if _jobs.size() <= MAX_KEPT_JOBS:
			break
		if str(k) == _active:
			continue
		if str(_jobs[k].get("status", "")) == "running":
			continue
		_jobs.erase(k)
