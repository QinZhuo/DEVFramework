@tool
extends RefCounted

## ======= 多实例路由：这条调用该落在哪个编辑器 + 实例管理工具 =======
## 由 MCPDevServer 以 preload 常量 `MCPRouter` 引用。**必须 @tool 且不声明 class_name**
## **不做"唯一的其他实例自动选中"**: 那在"开了两个项目、只想改当前这个"时会静默改错项目。

const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")

## 实例管理工具名: 它们**不**注入 instance 参数, 也不参与转发 —— 本身就在操作"实例"这个维度, 必须在收到请求的进程上执行。
const HUB_TOOLS := ["list_instances", "list_toolsets", "set_toolsets"]

## 注入进每个工具 schema 的 instance 参数说明。**这段文字会在每个工具里各存一份**, 故只留"怎么填"一行;
## 完整规则(歧义判定/默认目标/离线时为何拒执行)见 resources: devframework://docs/instances。
const INSTANCE_ARG_DESC := "目标编辑器实例: 实例 id / 唯一前缀 / 端口号; 省略则用默认目标(未设置=本实例)。不确定时先 list_instances。"

## MCPDevServer（Variant: 跨编译代次不信任类型标注）
var server = null


func _init(owner) -> void:
	server = owner


## tools/list 出口整形: 每个工具多一个可选 `instance` 参数(实例管理工具除外)。
func tools_for_list(defs: Array) -> Array:
	var hub = server._hub
	# 单实例(或中枢被关掉)时 _hub 依然存在, 但 instance 参数没有任何接收方 ——
	# 注入它等于给每个工具挂一个填了就报错的参数。
	if hub == null or not bool(hub.hub_mode):
		return defs
	return hub.inject_instance_arg(defs, INSTANCE_ARG_DESC, HUB_TOOLS)


## 解析本条 tools/call 该由谁执行。
func resolve_route(tool_name: String, args: Dictionary) -> Dictionary:
	var hub = server._hub
	# 成员进程没有注册表(只是被转发的一端): 请求能到这里就说明是直连成员端口的。
	if hub == null or not bool(hub.hub_mode):
		return {"port": 0}
	if HUB_TOOLS.has(tool_name):
		return {"port": 0}
	var raw := VariantTool.get_string(args, "instance", "").strip_edges()
	if not raw.is_empty():
		var hit: Dictionary = hub.resolve(raw)
		if hit.is_empty():
			# 区分"不存在"与"有歧义": 恢复动作不同, 报同一句话会让调用方反复试同一个值。
			if hub.count_matches(raw) > 1:
				return {
					"error": "实例标识 '%s' 有歧义: 同时存在多个匹配(通常是同一个项目被打开了多次, 它们共享 instance_id)。\n%s" % [raw, hub.describe()],
					"recovery": "改用 uid(带 #进程号 的那个, 在 list_instances 的 uid 字段里)或直接传端口号来精确指定; 不要用 instance_id —— 同项目多开时它不唯一。",
				}
			return {
				"error": "找不到实例 '%s'。当前可用实例:\n%s" % [raw, hub.describe()],
				"recovery": "先调 list_instances 查看可用实例(uid / 唯一前缀 / 端口号), 再把 instance 换成清单里的值; 或省略 instance 用默认目标。",
			}
		return _route_of(hit, "instance=%s" % raw)
	# 没传 instance: 只有"本机只有一个实例"时才就地执行。
	# 多实例并存时必须显式指定, 否则会静默改到发起请求的那个项目 —— 多 agent 并行时尤其危险。
	# 只把**可路由**的实例算作"多实例": 测试/导出运行时进程虽然注册, 但不该让正常调用被判歧义。
	var others: Array = []
	for item in hub.snapshot():
		if str(item.get("uid", "")) == str(hub.own_uid):
			continue
		if not hub.is_routable(item):
			continue
		others.append(item)
	if others.is_empty():
		return {"port": 0}
	return {
		"error": "本机有 %d 个 Godot 实例在跑, 但本次调用没指定 instance, 无法判断你要改哪个项目。\n%s" % [others.size() + 1, hub.describe()],
		"recovery": "在参数里加 instance(取 list_instances 里的 uid / 唯一前缀 / 端口号); 目标就是本实例时可传 instance=\"%s\"。" % str(hub.own_uid),
	}


## 把注册表条目翻译成路由结果。指向自己时 port=0; target 回填 uid(诊断落到具体进程)。
func _route_of(entry: Dictionary, via: String) -> Dictionary:
	if bool(entry.get("is_self", false)):
		return {"port": 0}
	var port := int(entry.get("port", 0))
	if port <= 0:
		return {
			"error": "实例 %s 的端口未知(它刚启动还没登记完?)。\n%s" % [str(entry.get("instance_id", "?")), server._hub.describe()],
			"recovery": "几秒后重试; 若持续如此, 检查该实例的 MCP 是否启用(dev_framework/mcp/enabled)。",
		}
	return {"port": port, "target": str(entry.get("instance_id", "")), "uid": str(entry.get("uid", "")), "via": via}


## 转发一条 tools/call 到目标实例, 返回**已经可以回给客户端的** JSON-RPC 响应。
func forward(req: Dictionary, req_id: Variant, _tool_name: String, route: Dictionary, margin_ms: int) -> Dictionary:
	var hub = server._hub
	var fwd: Dictionary = req.duplicate(true)
	var fparams: Variant = fwd.get("params", null)
	if fparams is Dictionary:
		var fargs: Variant = (fparams as Dictionary).get("arguments", null)
		if fargs is Dictionary:
			(fargs as Dictionary).erase("instance")
	# id 必须原样带过去: 客户端只认自己发的那个 id。
	var timeout_ms := int(server._game_call_timeout_ms()) + margin_ms
	# 身份也必须带过去: 目标实例会用它判"这是谁发起的 job/游戏"。参数里的显式 actor 优先于 clientInfo。
	var fwho := {}
	if fparams is Dictionary:
		var fa: Variant = (fparams as Dictionary).get("arguments", null)
		if fa is Dictionary:
			fwho = fa
	var resp: Dictionary = await hub.forward(int(route["port"]), fwd, timeout_ms, server.actor(fwho))
	if resp.is_empty() or resp.has("__http_status"):
		# 先探注册表里它还活着吗: 心跳过期与"TCP 拒绝"是两种不同诊断。
		var still: Dictionary = hub.find_by_uid(str(route.get("uid", "")))
		var tail := "该实例已不在注册表中(可能刚被关闭)。" if still.is_empty() else "该实例仍在注册表中, 但端口 %d 不接受连接(可能正在启动/卡住/防火墙拦截)。" % int(route["port"])
		# 目标进程**崩了**时没有任何实例能替它调 restart_editor(那是目标进程内的事), 故"崩没崩"与"怎么拉回来"必须写进**这条错误本身** —— 调用方只有这一条信息可用。
		var proj := str(still.get("project_path", ""))
		if proj == "":
			proj = str(hub.active_project_path)
		var why := ""
		var ex: Dictionary = hub.last_exit_for(proj) if proj != "" else {}
		if not ex.is_empty():
			var ago := int(ex.get("ago_ms", 0)) / 1000
			if bool(ex.get("clean", true)):
				why = "诊断: 该实例上次是**正常退出**(约 %d 秒前), 不是崩溃。" % ago
			else:
				why = "诊断: 该实例**上次是非正常退出(崩溃/被强杀)** —— %s, 约 %d 秒前。" % [str(ex.get("reason", "")), ago]
		var recovery := ""
		if proj != "":
			recovery = "若确认它需要重启: 调 launch_project(project_path=\"%s\") 由本实例拉起新进程(崩溃后 restart_editor 不可用, 因为它调的是目标进程自己的重启), 随后 list_instances 拿到新 uid 再显式传 instance。想看更多证据用 crash_report(scope=\"exits\")。" % proj
		else:
			recovery = "用 list_instances 确认清单; 目标已关闭/崩溃时用 launch_project(project_path=...) 拉起, 或换成活着的实例的 uid。"
		var parts := PackedStringArray(["转发到实例 %s 失败(%s)。" % [str(route.get("target", "?")), route.get("via", "")], tail])
		if why != "":
			parts.append(why)
		parts.append("当前可用实例:\n" + hub.describe())
		return {"jsonrpc": "2.0", "id": req_id, "result": MCPResult.for_protocol(MCPResult.err_transient(
			"\n".join(parts), recovery))}
	if resp.has("error"):
		return resp
	resp["id"] = req_id
	_stamp_forwarded(resp, route)
	return resp


## 给工具结果盖上"本次在哪个项目执行"的章(`_meta.target` + 正文末尾一行)。
func stamp(result: Dictionary, iid: String, ppath: String, role: String) -> Dictionary:
	if iid.is_empty():
		return result
	var meta: Variant = result.get("_meta", null)
	if not (meta is Dictionary):
		meta = {}
	if (meta as Dictionary).has("target"):
		return result
	(meta as Dictionary)["target"] = {"instance_id": iid, "project_path": ppath, "role": role}
	result["_meta"] = meta
	var content: Variant = result.get("content", null)
	if content is Array and not (content as Array).is_empty():
		var last: Variant = (content as Array)[(content as Array).size() - 1]
		if last is Dictionary and str((last as Dictionary).get("type", "")) == "text":
			(last as Dictionary)["text"] = "%s\n\n[target: %s (%s)]" % [
				str((last as Dictionary).get("text", "")), iid, ppath]
	return result


## 转发结果若没有执行方盖的章(对端是旧版本), 由中枢补一个。
func _stamp_forwarded(resp: Dictionary, route: Dictionary) -> void:
	var result: Variant = resp.get("result", null)
	if not (result is Dictionary):
		return
	var iid := str(route.get("target", ""))
	if iid.is_empty():
		return
	var ppath := ""
	var hub = server._hub
	if hub != null:
		var hits: Array = hub.find_all_by_instance_id(iid)
		# 同项目多开时命中多个, 无法确定是哪一个 —— 宁可不填, 也不要瞎填。
		if hits.size() == 1:
			ppath = str((hits[0] as Dictionary).get("project_path", ""))
	stamp(result, iid, ppath, "remote")


## list_instances: 实例清单 + 当前默认目标。
func call_list_instances(_args: Dictionary) -> Dictionary:
	var hub = server._hub
	if hub == null:
		return MCPResult.fail("多实例功能未启用(dev_framework/mcp/hub=false)。同一时间只应有一个编辑器在用 MCP; 同时打开多个编辑器时请开启它。")
	# 成员侧顺手拉一次最新快照, 否则看到的是上一次心跳(最多 4 秒前)的清单。
	if not bool(hub.hub_mode):
		var resp: Dictionary = await hub.post_json(server._hub_port, hub.instances_path(), {}, 2000)
		if bool(resp.get("ok", false)) and resp.get("instances") is Array:
			hub.sync_from_snapshot(resp.get("instances"))
	hub.touch_self()
	var instances: Array = hub.snapshot()
	var self_entry := {}
	for item in instances:
		if bool(item.get("is_self", false)):
			self_entry = item
	var data := {
		"role": "hub" if bool(hub.hub_mode) else "member",
		"hub_port": server._hub_port,
		"instance_count": instances.size(),
		"instances": instances,
		"hint": "多实例并存时, 每次调用都要在参数里传 instance(uid / 唯一前缀 / 端口号)。只有一个实例时可省略, 就地执行。",
	}
	if self_entry.is_empty():
		data["warning"] = "注册表里没有本实例条目; 若持续出现请重启编辑器(热重载可能清掉了身份)。"
	return MCPResult.ok_json(data)


