@tool
extends RefCounted

## ======= 会话域: 长任务 / 性能 / 日志 (进程无关) =======
const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")
const MCPToolContract := preload("res://addons/DEVFramework/MCP/MCPToolContract.gd")

## 无参 Callable, 返回 MCPRuntime 实例(宿主懒创建, 回指宿主)。
static var _runtime_provider: Callable = Callable()

static func bind(runtime: Callable) -> void:
	_runtime_provider = runtime

## 宿主未 bind(域脚本被单独重编译/加载)时给出明确错误, 而不是在空 Callable 上崩。
static func _rt() -> Variant:
	if not _runtime_provider.is_valid():
		return null
	return _runtime_provider.call()

static func tools() -> Array:
	# 日志 schema 的 process 参数走统一工厂, 免得与 get_logs 的描述各写一份而漂移。
	var logs_schema := MCPToolContract.logs("200(log)/100(warning|error)", "条目", {
		"process": MCPToolContract.process_arg("读哪个进程的缓冲"),
		"kind": {"type": "string", "enum": ["log", "warning", "error"], "description": "获取类别, 默认 log"},
	})
	logs_schema["required"] = ["process"]
	return [
		{
			"name": "run_tests",
			"desc": "运行单元测试(Scripts/Test/ 下 extends TestCase, test_ 方法自动发现)。script 必填: 脚本名子串 / 'fast'(默认)=只跑快用例(分钟级慢用例跳过) / 'slow'=只跑慢用例 / 'all'=快+慢全跑 / 内联 GDScript 源码(不落盘)。process 必填: editor|game|both。**长任务**: wait_sec 默认 5, 超窗口返回 {job_id, running:true}, 用 job_wait 继续等; 建议 wait_sec=0~5 避免客户端 30s 超时丢 job_id。**默认不在编辑器进程里跑**: 起独立 headless 子进程, 不重置静态态/不抢日志/不阻塞(只有 in_process=true 才原地跑)。**单实例同一时刻只跑一个测试**: 别人在跑时用 queue=true 排队, 否则你拿到的是别人的快照(started_now=false)。详见 resources: devframework://docs/run_tests",
			"schema": {"type": "object", "properties": {
				"process": {"type": "string", "enum": ["editor", "game", "both"], "description": "在哪个进程跑: editor=进程无关用例(**默认在独立 headless 子进程里跑, 不动编辑器**); game=游戏进程(跑 needs_game_process() 用例; 无运行中的游戏时自动启动一个); both=先 editor 段(同样默认子进程)再 game 段并合并, 跑全量用。子进程读**磁盘**上的脚本: 编辑器里未保存的改动不会被测到, 先 save。"},
				"timeout_sec": {"type": "number", "minimum": 0, "description": "子进程硬超时秒数(默认 1800, 0=不限)。到点杀掉子进程并判失败(带日志尾部), 不会拖住编辑器。进程内运行另有整轮硬超时 dev_framework/test/hard_timeout_sec(默认 1800), 到点把未执行的方法记进 not_run(不算失败)。"},
				"script": {"type": "string", "description": "必填。二选一(靠内容自动判别): ①选择器 —— 脚本名子串(如 'test_game_replay')只跑匹配文件且不受慢用例过滤影响; 'fast'(默认)=只跑快用例(分钟级的慢用例跳过); 'slow'=只跑慢用例; 'all'=快+慢全跑。②**内联 GDScript 源码**——含换行 或 以 'extends ' 开头即判为源码, 需 `extends TestCase` 并定义 test_ 开头的断言方法, 直接编译运行、**不落盘**, 适合临时验证(上限 8192 字符)。单个词(含打错的脚本名)一律按选择器处理。"},
				"wait_sec": {"type": "number", "minimum": 0, "maximum": 25, "description": "启动后最多阻塞等待秒数(默认 5, 0=立即返回 job_id, 上限 25)。长测试建议 0~5, 再用 job_wait(job_id) 轮询，避免客户端 30s 超时丢失 job_id。"},
				"queue": {"type": "boolean", "description": "默认 false: 已有其他任务在跑时**不启动你的测试**, 直接回 started_now=false 的忙碌快照(容易误读成自己的结果)。true=先排队等前一个任务结束(最多 20s)再启动, 这才是「第二个 agent 也要跑测试」该用的姿势。"},
				"in_process": {"type": "boolean", "description": "默认 false: 在**独立的 headless 子进程**里跑(不动你正在用的编辑器: 不重置静态态、不抢日志、不阻塞)。只有需要直接断言当前编辑器内存态(打开的场景/选中节点)时才传 true —— 那会把编辑器正在用的静态态复位, 与别人正在改的东西相撞。"},
				"actor": MCPToolContract.actor_arg(),
			}, "required": ["process", "script"]},
			"handler": _handle_run_tests,
		},
		{
			"name": "job_wait",
			"desc": "等待长任务结束(**通用**: 任何返回 job_id + running:true 的接口都适用, 不会重跑任务)。带上启动时返回的 job_token 可核对归属(回 token_matched, 匹配时回显 job_token)。每次调用固定等 28 秒(不超过 MCP 客户端 30s 上限, 调用方无需也不能指定): 完成 → 返回完整结果(status=done/failed); 未完成 → 返回同一 job_id 的进度快照(progress/current/elapsed_ms), 继续调它即可。job 在哪个进程不用管, 工具会自动找到(先本地, 再转游戏进程)。典型用法: 拿到 job_id 后循环 job_wait(job_id) 直到 running == false。",
			# 等待时长固定(28s)且不可指定 —— 挂一个同名"说明"参数只会诱导模型去填一个毫无作用的入参。
			"schema": {"type": "object", "properties": {
				"job_id": {"type": "string", "description": "长任务返回体里的 job_id。省略=最近启动的那个 job(JobTool 会回落 _active/最近的 job)。"},
				"job_token": MCPToolContract.token_arg("启动这个 job"),
			}},
			"handler": _handle_job_wait,
		},
		{
			"name": "job_list",
			"desc": "列出本进程记得的 job(最近的在前, 摘要级: 状态/进度/耗时/ETA/是否已请求取消/是**谁**启动的 owner)。多子代理共用一个实例时用它确认「那个跑着的任务是不是我的」(每条带 mine)。要完整结果(含 result)仍用 job_wait(job_id)。",
			"schema": {"type": "object", "properties": {"actor": MCPToolContract.actor_arg()}},
			"handler": _handle_job_list,
		},
		{
			"name": "job_cancel",
			"desc": "请求取消长任务(在任务的下一个检查点生效; 正在 await 的协程无法中途掐断, 所以可能还要等当前用例跑完)。**只能取消自己的 job**: 归属靠 job_token(启动时返回的一次性凭据, 最可靠)   actor(客户端没发会话头时全是 shared, 判不出来)。两者都证明不了、且不是自己的任务时会拒绝(回 error_category=conflict + 它的 owner), 确认要打断别人的任务才带 force=true。",
			"schema": {"type": "object", "properties": {
				"job_id": {"type": "string", "description": "要取消的 job_id。"},
				"job_token": MCPToolContract.token_arg("启动这个 job"),
				"claim": {"type": "boolean", "description": "默认 false。**只在归属不可验证(owner 为空/shared)时有效**: 先到先得把该 job 认领给你并取消, 认领者记入 claimed_by 与日志。用途是忘存 job_token 时的恢复路径; 具名 owner 不属于你时它不会生效。"},
				"actor": MCPToolContract.actor_arg(),
				"force": MCPToolContract.force_arg("确认要打断别的调用方正在跑的任务"),
			}, "required": ["job_id"]},
			"handler": _handle_job_cancel,
		},
		{
			"name": "perf",
			"desc": "性能采样。action=snapshot=即时指标(零等待); fps=采样 N 帧, 返回 avg/p50/p95/p99、fps_1pct_low(判断手感的标准口径)、卡顿次数、CV(>10% 说明测量不可信) 与 env(环境不同则数字互不可比); history=历史耗时基线; reset=清空基线。process 必填, **测帧率必须 game**(编辑器进程被空闲节流压到 10fps)。**逻辑微基准别用本工具**, 用 run_tests 传内联 TestCase(assert_fps_at_least/assert_under_ms), 阈值能进 CI。",
			"schema": {"type": "object", "properties": {
				"process": MCPToolContract.process_arg("在哪个进程采样 —— **测帧率必须选 game**"),
				"action": {"type": "string", "enum": ["snapshot", "fps", "history", "reset"], "description": "snapshot=当前即时指标(零等待); fps=采样 N 帧算 p50/p95/卡顿; history=历史耗时基线; reset=清空基线重新积累。"},
				"frames": {"type": "integer", "description": "action=fps 时采样的帧数, 默认 120(约 2 秒 @60fps), 上限 1200。"},
				"warmup": {"type": "integer", "description": "action=fps 时先丢弃的预热帧数, 默认 30 —— 首帧的着色器编译/资源加载会让结果高出量级。"},
				"key": {"type": "string", "description": "action=history 时的 key 子串过滤(如 'test:' 只看测试基线, 'job:run_tests' 只看测试任务); 省略=全部。"},
			}, "required": ["process", "action"]},
			"handler": _handle_perf,
		},
		{
			"name": "whoami",
			"desc": "我是谁 + 本进程工具表健康: 调用方标识(actor)、还连着哪些调用方、编辑器还是游戏进程、工具数/世代/坏域/需重启文件。多子代理共用一个实例时, 先用它确认自己的身份(actor 是否 shared)与工具表是否完整, 再把 job_cancel/job_list 的 actor 校验对上; 排查「谁在动我的场景/谁占着长任务」也看这里。",
			"schema": {"type": "object", "properties": {"actor": MCPToolContract.actor_arg()}},
			"handler": _handle_whoami,
		},
		{
			"name": "list_toolsets",
			"desc": "列出工具集与当前启用状态。默认全开(工具一个不少); 只有在上下文太挤、想按需收窄时才用 enable_toolset。返回每个集里的工具名, 便于判断关掉某个集会不会把要用的工具一起关掉。",
			"schema": MCPToolContract.no_arg(),
			"handler": _handle_list_toolsets,
		},
		{
			"name": "enable_toolset",
			"desc": "把工具集收窄到指定集合(逗号分隔, 如 'core,runtime')。收窄后 tools/list 只回启用的集, 并立即发 notifications/tools/list_changed; 返回体里还带 added_tools(这次新可见工具的完整定义, 给不重拉清单的客户端兜底)。传 all=全部恢复。**确定性风险**: 客户端既不处理通知、也不看 added_tools 时, 被关掉的工具会回 Unknown tool 并提示属于哪个集。",
			"schema": {"type": "object", "properties": {
				"toolset": {"type": "string", "description": "工具集名, 逗号分隔多个; all=全部启用(恢复默认)。可用值见 list_toolsets。"},
			}, "required": ["toolset"]},
			"handler": _handle_enable_toolset,
		},
		{
			"name": "get_logs",
			"desc": "获取日志/错误/警告(获取而非打印), process 必填: editor=编辑器进程缓冲, game=游戏进程缓冲(需游戏运行; 导出运行时=本进程; 游戏断点暂停时仍可安全读)。kind=log 取 print; warning 取 push_warning; error 取脚本错误(script_error/shader_error/stderr, 含栈追踪)。返回 next 游标作 since 增量拉取, 连续重复自动合并(repeat 计数)省 token。",
			"schema": logs_schema,
			"handler": _handle_get_logs,
		},
		{
			"name": "clear_logs",
			"desc": "清空指定进程的日志/错误缓冲(调试复位)。process 必填: editor/game。scope=all 全清; logs 只清 print 日志; errors 只清错误与警告。",
			"schema": MCPToolContract.clear_logs(),
			"handler": _handle_clear_logs,
		},
	]

## ======= 双进程分发 =======

## 编辑器进程: 目标可能是它自己, 也可能是它拉起的游戏 → 走 routed(内部按 process 决定)。
static func _handle_run_tests(args: Dictionary) -> Dictionary:
	var rt: Variant = _rt()
	if rt == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表; 仍失败说明宿主注册后没走 _bind_domains")
	if Engine.is_editor_hint():
		return await rt.call_run_tests_routed(args)
	return await rt.call_run_tests_local(args)

static func _handle_job_wait(args: Dictionary) -> Dictionary:
	var rt: Variant = _rt()
	if rt == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表; 仍失败说明宿主注册后没走 _bind_domains")
	if Engine.is_editor_hint():
		return await rt.call_job_wait_routed(args)
	return await rt.call_job_wait_local(args)

## 工具集: 查询 / 收窄。真正的状态在宿主上(server.toolsets_report / enable_toolset),
## 这里只做转发 —— 工具集过滤同时影响 tools/list 与调用校验, 不能由域脚本各存一份。
static func _handle_list_toolsets(_args: Dictionary) -> Dictionary:
	var srv: Variant = _server()
	if srv == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表; 仍失败说明宿主注册后没走 _bind_domains")
	return MCPResult.ok_json(srv.toolsets_report())


static func _handle_enable_toolset(args: Dictionary) -> Dictionary:
	var srv: Variant = _server()
	if srv == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表; 仍失败说明宿主注册后没走 _bind_domains")
	return srv.enable_toolset(str(args.get("toolset", "")))


static func _server() -> Variant:
	var rt: Variant = _rt()
	return null if rt == null else rt.server


## 身份自检: 归属校验(job_cancel/game_control)都基于这个 actor, 对不上时最先查这里。
static func _handle_whoami(args: Dictionary) -> Dictionary:
	var rt: Variant = _rt()
	if rt == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表; 仍失败说明宿主注册后没走 _bind_domains")
	var srv: Variant = rt.server
	var me: String = str(srv.actor(args))
	var payload := {
		"actor": me,
		"explicit": not str(args.get("actor", "")).strip_edges().is_empty(),
		"process": "editor" if Engine.is_editor_hint() else "game",
		"sessions": srv.sessions_snapshot(),
		"scope": "actor 取自请求 _meta 里客户端自报的 clientInfo(name@version); 没自报的客户端落到 shared, 那种情况下归属校验退化成'人人可取消' —— 这时只有启动任务返回的 job_token / game_token 能证明归属。",
		"registry": srv.registry_health(),
	}
	if me.is_empty() or me == "shared":
		payload["identity_warning"] = "你是 shared: 客户端没在 _meta 里自报 clientInfo, 也没显式传 actor。多子代理共用一个实例时请每次调用都传 actor=(你的名字), 或保存长任务返回的 job_token; 否则 job_cancel/game_control 的归属校验形同虚设。"
	return MCPResult.ok_json(payload)


static func _handle_job_list(args: Dictionary) -> Dictionary:
	var rt: Variant = _rt()
	if rt == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表; 仍失败说明宿主注册后没走 _bind_domains")
	if Engine.is_editor_hint():
		return await rt.call_job_list_routed(args)
	return await rt.call_job_list_local(args)

static func _handle_job_cancel(args: Dictionary) -> Dictionary:
	var rt: Variant = _rt()
	if rt == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表; 仍失败说明宿主注册后没走 _bind_domains")
	if Engine.is_editor_hint():
		return await rt.call_job_cancel_routed(args)
	return await rt.call_job_cancel_local(args)

static func _handle_perf(args: Dictionary) -> Dictionary:
	var rt: Variant = _rt()
	if rt == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表; 仍失败说明宿主注册后没走 _bind_domains")
	if Engine.is_editor_hint():
		return await rt.call_perf_routed(args)
	return await rt.call_perf_local(args)

static func _handle_get_logs(args: Dictionary) -> Dictionary:
	var rt: Variant = _rt()
	if rt == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表; 仍失败说明宿主注册后没走 _bind_domains")
	if Engine.is_editor_hint():
		return await rt.call_get_logs_routed(args)
	return await rt.call_get_logs_local(args)

static func _handle_clear_logs(args: Dictionary) -> Dictionary:
	var rt: Variant = _rt()
	if rt == null:
		return MCPResult.err_internal("会话域未绑定运行时", "调用 refresh_tools 重建注册表; 仍失败说明宿主注册后没走 _bind_domains")
	if Engine.is_editor_hint():
		return await rt.call_clear_logs_routed(args)
	return await rt.call_clear_logs_local(args)
