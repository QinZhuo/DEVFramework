extends TestCase

## P0-① 身份凭据(job_token / game_token)的纯契约回归。
##
## 为什么必须锁: 真实客户端(dsh-mcp-connector)不发 Mcp-Session-Id, 所有调用方都落到 shared,
## 而 owners_differ 把 shared 当"未知身份不参与判定" —— 于是归属校验默认**静默失效**,
## 表现就是"我的全量测试被别人一句 job_cancel 掐掉了, 谁也没报错"。token 是这条链上唯一
## 与身份体系无关、且不可伪造的证明, 所以它的三个性质(唯一、只回启动者、可核对)要钉住。

const JobTool := preload("res://addons/DEVFramework/Core/Tool/JobTool.gd")
const MCPDevServer := preload("res://addons/DEVFramework/MCP/MCPDevServer.gd")
const MCPIdentity := preload("res://addons/DEVFramework/MCP/MCPIdentity.gd")

## 会话表是进程级静态状态: 用例会灌一堆假身份, 收尾必须还原, 否则污染同进程的 whoami。
static var _saved_sessions := {}


func cleanup() -> void:
	if not _saved_sessions.is_empty():
		MCPIdentity._sessions = _saved_sessions.duplicate(true)


## -- 凭据形状: 12 位十六进制, 且批量生成不重复 --
func test_new_token_shape_and_uniqueness() -> void:
	var seen := {}
	for i in range(200):
		var t := JobTool.new_token()
		assert_eq(t.length(), 12, "token 应是 12 位十六进制, got=%s" % t)
		assert_true(t.is_valid_hex_number(), "token 只能是十六进制字符, got=%s" % t)
		assert_false(seen.has(t), "200 次生成里不应撞出同一个 token(撞了就等于归属失效): %s" % t)
		seen[t] = true


## -- 核对语义: 空 token / 未知 job 一律不匹配(不能因为"都没有"就放行) --
func test_token_matches_rejects_empty_and_unknown() -> void:
	assert_false(JobTool.token_matches("", ""), "空 token 不匹配(不能把没带凭据当成对上)")
	assert_false(JobTool.token_matches("job_不存在", JobTool.new_token()), "未知 job 不匹配")
	# 空 job_id 时按"当前 active"解析: 没有 active 时同样不匹配。
	assert_false(JobTool.token_matches("", JobTool.new_token()), "没有 active job 时不匹配")


## -- 不泄露: 快照(status/job_list 的载荷)永远不含 token --
func test_snapshot_never_leaks_token() -> void:
	var snap := JobTool._snapshot("probe_job", {
		"token": "deadbeefcafe", "key": "probe", "owner": "shared", "status": "running",
		"progress": 1, "total": 2, "current": "x", "message": "", "started_at": Time.get_ticks_msec(),
		"finished_at": 0, "cancel_requested": false, "samples": [],
	})
	assert_false(snap.has("token"), "快照不能带 token: job_list/status 会把凭据发给所有调用方")
	assert_false(snap.has("job_token"), "快照不能带 job_token")
	assert_eq(str(snap.get("owner", "")), "shared", "owner 仍要如实报(调用方据此判断能不能验证归属)")


## -- 认领: 归属不可验证时的恢复路径, 先到先得且记名 --
## 这是"忘存 job_token"时唯一的正路(force 会连带允许打断别人)。它不提供安全保证 —— 身份本来就
## 不可验证 —— 但要保证**先到先得**与**有记录**, 否则"我的任务被别人悄悄取消"就查不出来。
func test_claim_is_first_come_and_recorded() -> void:
	var saved: Dictionary = JobTool._jobs.duplicate(true)
	var id := "probe_claim_job"
	JobTool._jobs[id] = {"job_id": id, "token": JobTool.new_token(), "owner": "shared", "status": "running",
		"progress": 0, "total": 0, "current": "", "message": "", "started_at": Time.get_ticks_msec(),
		"finished_at": 0, "result": {}, "cancel_requested": false, "samples": []}
	var first: Dictionary = JobTool.claim(id, "agent-a")
	assert_true(bool(first.get("ok", false)), "无人认领时应认领成功")
	assert_eq(str(first.get("claimed_by", "")), "agent-a", "认领者应被记录")
	var second: Dictionary = JobTool.claim(id, "agent-b")
	assert_false(bool(second.get("ok", false)), "已被别人认领时必须拒绝(先到先得)")
	assert_eq(str(second.get("claimed_by", "")), "agent-a", "拒绝时仍要报出当前认领者")
	assert_true(bool(JobTool.claim(id, "agent-a").get("ok", false)), "同一个 actor 重复认领是安全的幂等操作")
	assert_false(bool(JobTool.claim(id, "  ").get("ok", false)), "空 actor 不能认领(否则认领就没有归属可言)")
	assert_false(bool(JobTool.claim("probe_missing_job", "agent-a").get("ok", false)), "未知 job 不能认领")
	JobTool._jobs = saved


## -- 会话表上限: 长跑实例里"谁在连我"不能无限涨(诊断表, 不是审计日志) --
func test_session_table_is_capped() -> void:
	_saved_sessions = MCPIdentity._sessions.duplicate(true)
	MCPIdentity._touch("shared", "initialize", {})   # 兜底身份: 淘汰逻辑必须永远留着它
	for i in range(MCPIdentity.MAX_SESSIONS + 40):
		MCPIdentity._touch("probe_actor_%d" % i, "tools/call", {})
	assert_true(MCPIdentity._sessions.size() <= MCPIdentity.MAX_SESSIONS,
		"会话表应被压到上限 %d 内, 实际 %d" % [MCPIdentity.MAX_SESSIONS, MCPIdentity._sessions.size()])
	assert_true(MCPIdentity._sessions.has("shared"), "shared 是兜底身份, 淘汰时必须留着")
	MCPIdentity._sessions = _saved_sessions.duplicate(true)
	_saved_sessions = {}


## -- 归属判定口径: shared/空 不参与判定(与 JobTool.owners_differ 同源) --
func test_shared_owner_is_not_a_difference() -> void:
	assert_false(JobTool.owners_differ("shared", "agent-a"), "shared 是未知身份, 不构成'不是我的'")
	assert_false(JobTool.owners_differ("", "agent-a"), "空 owner 同理")
	assert_true(JobTool.owners_differ("agent-a", "agent-b"), "两个具名身份才算不同人")
	assert_false(JobTool.owners_differ("agent-a", "agent-a"), "同一身份不是不同人")
