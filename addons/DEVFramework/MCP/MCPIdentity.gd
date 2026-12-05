@tool
extends RefCounted

## ======= 调用方身份 =======
## 协作原语("谁的 job"、"谁能取消"、"谁改了什么")都先要知道"这是谁发的"。2026-07-28 取消了会话头, 身份只来自两处:
## _meta.clientInfo(自动) 或工具参数 actor(手动); 都没有时记 shared —— 不误拦, 也护不住。
const META_ACTOR_KEY := "devframework/actor"
## 会话表上限: 诊断用的"谁在连我", 不是审计日志, 只增不减会一直涨内存。
const MAX_SESSIONS := 64

static var _now := "shared"
static var _sessions := {}


## 一条请求的归属: 内部转发显式带的 actor 优先, 其次 clientInfo 的 name@version。
static func key(ctx: Dictionary) -> String:
	var forwarded := str((ctx.get("meta", {}) as Dictionary).get(META_ACTOR_KEY, "")).strip_edges()
	if not forwarded.is_empty():
		return forwarded
	var info: Dictionary = ctx.get("client_info", {})
	var name := str(info.get("name", "")).strip_edges()
	if name.is_empty():
		return "shared"
	var ver := str(info.get("version", "")).strip_edges()
	return name if ver.is_empty() else "%s@%s" % [name, ver]


## 进入一条请求: 记归属 + 登记会话表(每次请求重算, 不跨请求留存)。
static func enter(ctx: Dictionary) -> void:
	_now = key(ctx)
	_touch(_now, str(ctx.get("method", "")), ctx.get("client_info", {}))


## 当前调用方: 参数里的显式 actor > 派发时钉进参数的请求级 actor > 进程当前请求。
## 中间那一档是并发安全的关键 —— _now 只是"最后一条进来的请求", 而钉进参数的值跟着这次调用走到底。
static func actor(args: Dictionary = {}) -> String:
	var explicit := str(args.get("actor", "")).strip_edges()
	if not explicit.is_empty():
		return explicit
	var pinned := str(args.get("_request_actor", "")).strip_edges()
	return pinned if not pinned.is_empty() else _now


static func sessions_snapshot() -> Array:
	var out: Array = []
	for k in _sessions:
		out.append((_sessions[k] as Dictionary).duplicate(true))
	out.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return int(a.get("calls", 0)) > int(b.get("calls", 0)))
	return out


static func _touch(actor: String, rpc_method: String, client_info: Dictionary) -> void:
	var rec: Dictionary = _sessions.get(actor, {})
	if rec.is_empty():
		rec = {"actor": actor, "first_seen": int(Time.get_unix_time_from_system()), "calls": 0, "client_info": ""}
		_evict()
	rec["last_seen"] = int(Time.get_unix_time_from_system())
	rec["calls"] = int(rec.get("calls", 0)) + 1
	rec["last_method"] = rpc_method
	if not client_info.is_empty():
		rec["client_info"] = "%s v%s" % [str(client_info.get("name", "?")), str(client_info.get("version", "?"))]
	_sessions[actor] = rec


## 满了淘汰最久没动的非 shared 记录(last_seen 越小越先走)。
static func _evict() -> void:
	while _sessions.size() >= MAX_SESSIONS:
		var victim := ""
		var oldest := 0
		for k in _sessions:
			var kk := str(k)
			if kk == "shared":
				continue
			var seen := int((_sessions[k] as Dictionary).get("last_seen", 0))
			if victim.is_empty() or seen < oldest:
				victim = kk
				oldest = seen
		if victim.is_empty():
			return
		_sessions.erase(victim)
