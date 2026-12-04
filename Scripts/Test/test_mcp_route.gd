extends TestCase

## 多实例路由的契约（不依赖真实网络与编辑器进程）：
##   · 传了 instance 且在线 → 给出端口转发
##   · 传了 instance 但找不到 → **必须报错**，不能回落"就地执行"
##   · 没传 instance: 单实例就地执行; 多实例 **必须报错**（避免静默改错项目）

const HUB := preload("res://addons/DEVFramework/MCP/MCPInstanceHub.gd")
const ROUTER := preload("res://addons/DEVFramework/MCP/MCPRouter.gd")

## 路由层只读 server 的这三个成员；用假 server 就能在无网络下测完整决策链。
class FakeServer:
	var _hub = null
	var _hub_port := 9988

	func _game_call_timeout_ms() -> int:
		return 1000


func _entry(uid: String, iid: String, port: int, is_self := false) -> Dictionary:
	return {"uid": uid, "instance_id": iid, "project_path": "D:/" + iid, "port": port, "is_self": is_self}


func _hub_with(members: Dictionary, hub_mode := true) -> Variant:
	var h = HUB.new()
	h.hub_mode = hub_mode
	h.members = members
	return h


func _router(hub: Variant) -> Variant:
	var s := FakeServer.new()
	s._hub = hub
	return ROUTER.new(s)


func test_unknown_instance_errors() -> void:
	var h: Variant = _hub_with({
		"Self@me#1": _entry("Self@me#1", "Self@me", 9988, true),
	})
	var r: Dictionary = _router(h).resolve_route("list_dir", {"instance": "Gone@abc#7"})
	assert_true(r.has("error"), "找不到实例时必须报错，不能就地执行")
	assert_false(r.has("port"), "报错时不应给出端口")


func test_explicit_instance_routes_to_its_port() -> void:
	var h: Variant = _hub_with({
		"Self@me#1": _entry("Self@me#1", "Self@me", 9988, true),
		"A@abc#3": _entry("A@abc#3", "A@abc", 5555),
	})
	var r: Dictionary = _router(h).resolve_route("list_dir", {"instance": "A@abc#3"})
	assert_eq(int(r.get("port", 0)), 5555, "显式目标应转发到它的端口")
	assert_eq(str(r.get("target", "")), "A@abc")


func test_explicit_self_runs_locally() -> void:
	var h: Variant = _hub_with({
		"Self@me#1": _entry("Self@me#1", "Self@me", 9988, true),
	})
	var r: Dictionary = _router(h).resolve_route("list_dir", {"instance": "Self@me#1"})
	assert_eq(int(r.get("port", -1)), 0, "目标就是本实例时应就地执行")


func test_single_instance_without_target_runs_locally() -> void:
	var h: Variant = _hub_with({
		"Self@me#1": _entry("Self@me#1", "Self@me", 9988, true),
	})
	h.set_self("Self@me#1", "Self@me", "Self", "D:/Self@me")
	h.set_self_port(9988)
	var r: Dictionary = _router(h).resolve_route("list_dir", {})
	assert_eq(int(r.get("port", -1)), 0, "只有本实例时可省略 instance")


func test_multi_instance_without_target_errors() -> void:
	var h: Variant = _hub_with({
		"Self@me#1": _entry("Self@me#1", "Self@me", 9988, true),
		"A@abc#3": _entry("A@abc#3", "A@abc", 5555),
	})
	# 路由按 own_uid 判定"自己", 用例必须把本实例身份告诉 hub。
	h.set_self("Self@me#1", "Self@me", "Self", "D:/Self@me")
	h.set_self_port(9988)
	var r: Dictionary = _router(h).resolve_route("list_dir", {})
	assert_true(r.has("error"), "多实例并存且未指定 instance 时必须报错，不能猜")
	assert_false(r.has("port"), "报错时不应给出端口")


## 转发结果没有执行方盖章时，由中枢补一个 —— 否则"这条结果来自哪个项目"无从回答。
## 这条曾经因为把 Array 当 Dictionary 用而静默失效（只有转发路径会走到）。
func test_forwarded_result_gets_target_stamp() -> void:
	var h: Variant = _hub_with({
		"A@abc#3": _entry("A@abc#3", "A@abc", 5555),
	})
	var router: Variant = _router(h)
	var resp := {"result": {"content": [{"type": "text", "text": "ok"}]}}
	router._stamp_forwarded(resp, {"target": "A@abc", "uid": "A@abc#3"})

	var meta: Dictionary = resp["result"].get("_meta", {})
	var target: Dictionary = meta.get("target", {})
	assert_eq(str(target.get("instance_id", "")), "A@abc", "转发结果应带上目标实例")
	assert_eq(str(target.get("project_path", "")), "D:/A@abc", "项目路径应从中枢注册表补全")
	assert_true(str(resp["result"]["content"][0]["text"]).contains("[target: A@abc"),
			"正文末尾应附一行可读标记")


func test_member_never_routes() -> void:
	# 成员进程没有注册表：直连它的请求必须就地执行
	var h: Variant = _hub_with({}, false)
	var r: Dictionary = _router(h).resolve_route("list_dir", {})
	assert_eq(int(r.get("port", -1)), 0, "成员进程应就地执行")
