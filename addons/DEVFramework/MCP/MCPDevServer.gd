@tool
## MCP 开发服务器(autoload 单例, 编辑器/游戏双角色)
##   · 编辑器进程: 由 plugin.gd 持有节点并 start_editor(), 监听端口。
##   · 游戏进程: 不开端口, 只注册 EngineDebugger 消息捕获器("dev_mcp")。
## 本文件只做: 生命周期、工具注册装配、JSON-RPC 协议处理、路由/转发。
## 工具实现都在同目录的域脚本里。
class_name MCPDevServer extends Node

## ------- 协议层模块(均为 preload) -------
## 硬约束: 不声明 class_name、必须带 @tool —— 否则 autoload 与 plugin.gd 的 load()
## 会拿到不同的脚本代次。
const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")
const MCPRouter := preload("res://addons/DEVFramework/MCP/MCPRouter.gd")
const MCPRuntime := preload("res://addons/DEVFramework/MCP/MCPRuntime.gd")
const MCPTransport := preload("res://addons/DEVFramework/MCP/MCPTransport.gd")
const MCPFormat := preload("res://addons/DEVFramework/MCP/MCPFormat.gd")
const MCPToolContract := preload("res://addons/DEVFramework/MCP/MCPToolContract.gd")
## 工具元数据(分类/工具集/确认策略): 服务器要按它过滤与判定, 故编译期绑定。
const MCPToolMeta := preload("res://addons/DEVFramework/MCP/MCPToolMeta.gd")

## ------- 工具域文件 -------
## 域脚本 = 一个文件一组工具, 统一暴露 static func register(add_tool) 或 static func tools()。
## 只有**零编辑器引用**的域才能在这里 const preload(否则编辑器类会进导出包解析图);
## 含编辑器引用的域(MCPProjectTools / MCPDevToolsEditor / MCPResourceTools 等)走 _mod()。
## 判据: 域脚本里出现 Editor* 类的代码引用(注释不算)即为越界。
const MCPCodeIndex := preload("res://addons/DEVFramework/MCP/MCPCodeIndex.gd")
const MCPFileTools := preload("res://addons/DEVFramework/MCP/MCPFileTools.gd")
const MCPLogTools := preload("res://addons/DEVFramework/MCP/MCPLogTools.gd")
const MCPUITools := preload("res://addons/DEVFramework/MCP/MCPUITools.gd")
const MCPValidateTools := preload("res://addons/DEVFramework/MCP/MCPValidateTools.gd")

## MCP 目录(域脚本都在这儿), 供 _mod() 按路径取用。
## MCP 目录保持扁平: 域脚本里既有编辑器专用域, 也有运行时域(勾 runtime_enabled 时进包),
## 整块放进 Editor 层会让 */Editor/* 把运行时 MCP 一起排掉。
const MCP_DIR := "res://addons/DEVFramework/MCP"

## ------- 配置项(ProjectSettings) -------
const SETTING_ENABLED := "dev_framework/mcp/enabled"
const SETTING_PORT := "dev_framework/mcp/port"
const SETTING_TOKEN := MCPTransport.SETTING_TOKEN
const SETTING_MAX_OUTPUT_CHARS := "dev_framework/mcp/max_output_chars"
const SETTING_LOG_TOOL_RESULTS := "dev_framework/mcp/log_tool_results"
## 单次"等游戏回包"的上限(毫秒)。编辑器经调试线转发时的等待也用它。
const SETTING_GAME_CALL_TIMEOUT_MS := "dev_framework/mcp/game_call_timeout_ms"
const DEFAULT_GAME_CALL_TIMEOUT_MS := 600000
## 代理 deadline 比游戏侧等待多留的余量: 游戏 handler 到点返回后, 结果还要经调试线回到编辑器。
const _PROXY_RESPONSE_MARGIN_MS := 10000

## ------- 运行时服务器(导出包/独立运行)配置 -------
const SETTING_RUNTIME_ENABLED := "dev_framework/mcp/runtime_enabled"

## ------- 开发期游戏进程的独立 MCP 端点(多客户端联机调试) -------
## 游戏进程**总是**开一个自己的 HTTP 端口并注册到多实例中枢, 于是每个联机客户端都是
## 一个可单独寻址的 MCP 实例 —— 用 instance 参数就能分别 eval_code / take_screenshot /
## simulate_* 到指定的那一个。端口由内核分配(不占中枢/编辑器端口)。
##
## 为什么必须绕开编辑器: EditorInterface 只有单实例 API(play_custom_scene 等),
## 调试线也是 1 对 1 绑定。真正能"多开"的路径只有自己 spawn 进程 + 各自开端口。

## ------- 项目侧 provider(项目自定义 MCP 工具域) -------
const SETTING_PROVIDERS := "dev_framework/mcp/providers"

## ------- 多实例中枢(hub) -------
const SETTING_HUB := "dev_framework/mcp/hub"
const SETTING_HUB_PORT := "dev_framework/mcp/hub_port"
## 中枢端口默认值: 全机器唯一的通用端口, 项目一般不覆盖。
## 【破坏性】改它等于改所有客户端的 MCP URL, 故只在明确必要时改。
const DEFAULT_HUB_PORT := 9988

## 实例身份与中枢布局都由 MCPInstanceHub 负责, 本文件只做接线。
const HUB_SCRIPT := "MCPInstanceHub"


## 统一输出上限默认值(字符)。超限**截断**并附续读提示, 而非整条拒绝。
## 响应体双写(content[0].text 与 structuredContent), 故按单份计算, 实际占用翻倍。
const DEFAULT_MAX_OUTPUT_CHARS := 24000


## ------- MCP 常量 -------
## 唯一支持的协议版本: 2026-07-28 —— 无握手、无会话、无 GET 流。
const PROTOCOL_VERSION := MCPTransport.PROTOCOL_VERSION
const SUPPORTED_PROTOCOL_VERSIONS := MCPTransport.SUPPORTED_PROTOCOL_VERSIONS

## 每条请求自带的元信息(_meta 下)。2026-07-28 起版本与客户端能力逐请求声明。
const META_VERSION_KEY := MCPTransport.META_VERSION_KEY
const META_CLIENT_CAPS_KEY := MCPTransport.META_CLIENT_CAPS_KEY
const META_CLIENT_INFO_KEY := MCPTransport.META_CLIENT_INFO_KEY
const META_SERVER_INFO_KEY := "io.modelcontextprotocol/serverInfo"
## 内部转发时的归属传递: 会话头已随协议取消, 身份统一走 _meta。
const META_ACTOR_KEY := "devframework/actor"

## 扩展标识: 只声明真正实现的方法, 声明了却调不通比不声明更糟。
const EXT_TASKS := "io.modelcontextprotocol/tasks"
const EXT_SKILLS := "io.modelcontextprotocol/skills"

## ======= 错误码 =======
const ERR_PARSE := MCPTransport.ERR_PARSE
## JSON-RPC: 方法名不在方法表里(传输层同时把 HTTP 状态码置为 404)。
const ERR_METHOD_NOT_FOUND := MCPTransport.ERR_METHOD_NOT_FOUND
## JSON-RPC: 参数结构/取值不合法(同参数重试无意义)。
const ERR_INVALID_PARAMS := MCPTransport.ERR_INVALID_PARAMS
## 服务端内部异常(通常是 handler 未产出结果)。
const ERR_INTERNAL := -32603
## 传输层拒绝: 请求没进 JSON-RPC(方法不支持 / 鉴权失败 / Origin 被拦)。
const ERR_TRANSPORT_REJECTED := MCPTransport.ERR_TRANSPORT_REJECTED
## 逐请求版本与 HTTP 头不一致。
const ERR_HEADER_MISMATCH := MCPTransport.ERR_HEADER_MISMATCH
## 未实现的协议版本。
const ERR_UNSUPPORTED_VERSION := MCPTransport.ERR_UNSUPPORTED_VERSION

## 可缓存结果(discover/各 list/read)的缓存提示: 进程内这些清单是静态的。
const LIST_TTL_MS := 600000
## tools/list 等列表默认每页条数; 0 = 不分页(搜索/补全仍可按需缩小)。
const LIST_PAGE_SIZE := 100

const SERVER_NAME := "godot-dev-mcp"
const SERVER_VERSION := "0.4.0"

## 服务器级使用说明(discover 的 instructions 字段), 面向模型。
const BASE_INSTRUCTIONS := "Godot 开发调试 MCP 服务器(编辑器/游戏双模式): 改场景节点前先 get_scene_tree/get_node_info; 不确定 Godot 原生 API 先 classdb_query; get_logs / clear_logs / eval_code 用**必填** process 参数选进程(editor|game; 游戏进程工具需游戏在跑、导出运行时=本进程); simulate_*/take_screenshot(game) 作用于游戏进程(编辑器里调用经调试线转发)。长任务(run_tests/build_native)用 job_wait 轮询; 工作流入口见 prompts/list。"

## 模式
const MODE_EDITOR := "editor"
const MODE_RUNTIME := "runtime"

## 调试线消息前缀(编辑器↔游戏 EngineDebugger wire)
const DEBUGGER_PREFIX := "dev_mcp"

## 全局唯一实例(编辑器/游戏进程各自持有)
static var instance: MCPDevServer

var _http: MCPTcpHttpServer
var _logger: LogCaptureTool
var _port := int(ProjectSettings.get_setting(SETTING_PORT, 8931))
var _enabled := true
## 订阅流持有者(subscriptions/listen), 懒创建。
var _notifications_obj = null
## 已启用的工具集(见 MCPToolMeta.TOOLSETS)。空数组 = 全开。
var _enabled_toolsets := []
var _tool_handlers := {} # 工具名 -> Callable
var _tool_defs := [] # 工具定义列表(MCP 格式)
## 工具名 -> inputSchema。入参校验按名直查, 不能遍历 _tool_defs —— 重名时会静默取到
## 注册顺序上的第一个。
var _tool_schemas := {}
## 工具名 -> 自报分类(只有项目侧 provider 会填)。框架自带工具的分类在 MCPToolMeta 三张名单里。
var _tool_kinds := {}
var _mode := MODE_EDITOR # editor / runtime

## 编辑器模式: 指向 MCPDebuggerPlugin(由 plugin.gd 注入)。
var debugger_plugin: Object = null
## 编辑器模式: 游戏进程 MCP 桥接是否就绪(收到 dev_mcp:ready)
var _game_ready := false
## 当前游戏调试会话的启动时刻(unix 秒); 0 = 没有游戏在运行。
var _game_started_at: int = 0
## 编辑器模式: 等待游戏响应的请求表 req_id -> 结果(未就绪为 null)
var _pending := {}
var _next_req_id := 1
## 编辑器模式: 游戏是否被断点暂停(脚本错误/手动断点都会停主循环)
var _game_breaked := false
## 游戏进程推上来的最近错误副本。断点后主循环停摆, 请求式 get_logs 拿不到东西,
## 断点诊断只能靠它。
var _game_error_digest: Array[Dictionary] = []
## 断点期间仍可安全执行的工具(只读缓冲, 不依赖主循环)。
## game_control 必须在内: 它正是解暂停的那把钥匙, 拦它等于把出口锁在里面。
const _BREAK_SAFE_TOOLS := ["get_logs", "clear_logs", "game_control"]
## 错误副本条数上限(见 LogCaptureTool.error_sink)
const GAME_ERROR_DIGEST_KEEP := 20
## 游戏用例运行期间仍放行的工具。用例是长任务, 轮询/取消必须能进来;
## wait_for 也必须在内 —— 用例常"点了等结果"。
const _GAME_TESTS_OPEN_TOOLS := ["run_tests", "job_wait", "job_cancel", "job_list", "wait_for"]

## 本次注册表对应的"脚本世代"(见 MCPRegistryGuard.generation)。空 = 未重建过(启动时的注册)。
var _registry_generation := ""
## 本轮注册里"脚本编译不过"的域: 非空时整个重建作废(保留上一代表 + 如实报出)。
var _broken_domains: Array = []
## 不可热换脚本(声明 class_name 的基建文件)在**本进程启动时**的修改时间。
## 它变了只能 restart_editor —— 但 refresh_tools 会照常报"成功", 所以要主动把这件事报出来。
var _infra_digests := {}


## 最近一次工具契约自检的问题列表(空 = 通过), 由 refresh_tools 回给调用方。
var _tool_audit_issues: Array[String] = []
var _tool_audit_handlers := {}

## 项目 provider 追加的服务器说明, 拼进 instructions(见 _register_providers)。
var _provider_instructions: Array[String] = []

## ------- 多实例中枢状态(仅编辑器进程, 见 MCPInstanceHub) -------
var _hub: Variant = null
var _hub_enabled := false
## 本实例被限定为"只做成员"(游戏进程端点): 不抢中枢端口, 也不接管。
var _hub_only_member := false
var _hub_port := DEFAULT_HUB_PORT
## 上一次心跳的时刻(ms)与防重入标志(一次心跳会连续 await 多个 HTTP 往返,
## 而 _process 每帧都调 _hub_tick)。
var _hub_last_beat := 0
## 登记标志的失效阈值(见 _hub_tick)。
const HUB_BEAT_STALE_MS := 15000
var _hub_beating := false
## 本次登记的开始时刻: 用来识别"协程被热重载掐断导致的死标志"。
var _hub_beat_started_ms := 0
## "中枢端口被非本框架程序占用"的告警只打一次: 该判定每次心跳都成立, 不节流会刷屏。
var _hub_port_foreign_warned := false
## 路由 / 运行时 / 传输模块实例(懒创建, 见 _router() / _runtime() / _transport())。
var _router_obj = null
var _runtime_obj = null
var _transport_obj = null

## 看门狗: 父进程(拉起本进程的那个实例)的 MCP 端口。0 = 不监控。
## 为什么需要它: spawned_game_pids 是进程内的 static 数组, 编辑器一重启这份记录就没了,
## 但子进程还活着 —— 于是攒下一堆没人认领的孤儿, 一直占着端口与内存。
##
## 为什么不查 pid: Windows 上 OS.is_process_running() 只认**本进程树内**的进程,
## 对父进程恒返回 false(实测: 同一时刻查自己 true、查父进程 false)。用它做判据会把
## 每个刚起来的游戏进程立刻杀掉。改成"连父进程的 HTTP 端点", 这也顺带支持跨机场景。
var _watchdog_port := 0
var _watchdog_next_ms := 0
## 连续探测失败次数, 见 _watchdog_tick。
var _watchdog_misses := 0
## 检查周期: 父进程退出到子进程自行了结之间最多差这么久。
const WATCHDOG_INTERVAL_MS := 4000
## 连续失败几次才真退出。取 3: 单次失败可能只是父进程忙/端口瞬时不可用,
## 误杀的代价(整个联机调试断掉)远大于多活 8 秒。
const WATCHDOG_MAX_MISSES := 3
## 单次探测的超时。必须短: 它只是探活, 不该让子进程卡住。
const WATCHDOG_PROBE_TIMEOUT_MS := 1500

## ------- 生命周期(autoload) -------
func _ready() -> void:
	instance = self
	_enabled = ProjectSettings.get_setting(SETTING_ENABLED, true)
	_port = int(ProjectSettings.get_setting(SETTING_PORT, 8931))
	if Engine.is_editor_hint():
		# 编辑器进程: 生命周期完全由 plugin.gd 控制(启用时 start_editor()/停用时 stop())。
		_mod("MCPScriptSync").register_unreloadable(get_script().resource_path, "承载 MCP HTTP 服务器")
		return
	# 非编辑器进程(开发期游戏进程 / 独立运行 / 导出包)。
	if not _enabled:
		return
	# 新鲜度基准(见 MCPScriptSync.guard_eval): 游戏进程内自记一份, 取 autoload 就绪时刻。
	_game_started_at = int(Time.get_unix_time_from_system())
	_logger = LogCaptureTool.new()
	OS.add_logger(_logger)
	LogCaptureTool.error_sink = _forward_error_to_editor
	_mode = MODE_RUNTIME
	# 父进程看门狗: 只有被 spawn 出来的进程才带 --mcp-parent(见 MCPRuntime._spawn_game_process)。
	# 不带的(F5 / 导出包 / 手动命令行)父进程是谁都不知道, 也就无从监控。
	_arm_watchdog()
	# (1) 开发期桥接: "由编辑器启动的游戏进程"注册调试线工具(不占端口)。含 eval_code(process=game)
	if _is_editor_build():
		_register_game_play_tools()
		_register_providers()
		# 防御: 单例被多次实例化/热重载导致 capture 已注册时跳过, 而非崩溃。
		if not EngineDebugger.has_capture(DEBUGGER_PREFIX):
			EngineDebugger.register_message_capture(DEBUGGER_PREFIX, _on_debugger_message)
		# 通知编辑器侧桥接已就绪; 必须判 is_active —— 没有调试器时 send_message 会报错。
		if EngineDebugger.is_active():
			EngineDebugger.send_message(DEBUGGER_PREFIX + ":ready", [])
		# 联机调试: 本游戏进程额外开自己的端口并注册到中枢,
		# 成为可被 instance 参数单独寻址的 MCP 实例。调试线(1 对 1)保持原样不动。
		_start_game_endpoint()
	# (2) 导出包/独立运行: 注册共享域 + 游戏操作工具(不含 eval), 勾选时复用同一端口开服。
	elif bool(ProjectSettings.get_setting(SETTING_RUNTIME_ENABLED, false)):
		_register_runtime_domains()
		_start_runtime_server()


## 是否"编辑器构建"(编辑器进程本身, 或由编辑器启动的游戏进程)。导出模板为 false。
## 判据收敛在此一处, 模块也用它。
static func _is_editor_build() -> bool:
	return OS.has_feature("editor")


## 游戏进程: 每产生一条运行期错误就推一份精简副本给编辑器。
## 断点后主循环不再运行, get_logs 不会被执行 —— 只能靠这条单向推送留证。
func _forward_error_to_editor(entry: Dictionary) -> void:
	if not _is_editor_build() or not EngineDebugger.is_active():
		return
	if str(entry.get("type", "")) == "warning":
		return
	EngineDebugger.send_message(DEBUGGER_PREFIX + ":error", [{
		message = str(entry.get("message", "")),
		file = str(entry.get("file", "")),
		line = int(entry.get("line", 0)),
		function = str(entry.get("function", "")),
		type = str(entry.get("type", "")),
	}])


## 游戏进程: 处理编辑器经调试线发来的工具调用消息。
## 注册捕获器后回调收到的 message 已去掉前缀(见 EngineDebugger 文档)。
func _on_debugger_message(message: String, data: Array) -> bool:
	if message != "call" or data.size() < 3:
		return false
	var req_id := int(data[0])
	var tool_name := str(data[1])
	var args: Dictionary = data[2] if data[2] is Dictionary else {}
	# 分发到已注册的运行时工具, 结果经调试线回发(不阻塞调用方; fire-and-forget)
	_call_runtime_tool_async(req_id, tool_name, args)
	return true


func _call_runtime_tool_async(req_id: int, tool_name: String, args: Dictionary) -> void:
	var result: Dictionary
	# 用例运行期间, 需要主循环的工具会被拖慢到超时。
	if _game_tests_running and not _GAME_TESTS_OPEN_TOOLS.has(tool_name) and not _BREAK_SAFE_TOOLS.has(tool_name):
		result = _err("游戏用例正在运行, 工具 %s 需要主循环, 现在调用既会拖慢用例也大概率超时。\n请用 job_wait(job_id) 或 run_tests(process=game, script=...) 读进度直到 running=false, 再调本工具; 要中断用 job_cancel 或 game_control(action=stop)。" % tool_name,
			"busy", true, "job_wait(job_id)读进度至running=false后再调用; 或job_cancel/game_control(action=stop)中断用例")
	elif _tool_handlers.has(tool_name):
		result = await _tool_handlers[tool_name].call(args)
	else:
		result = _fail("未知运行时工具: %s" % tool_name)
	# 统一输出上限: 与编辑器进程一致, 超限转明确错误提示后再回发(避免调试线承载巨型载荷)。
	result = MCPFormat.enforce_output_cap(tool_name, result, _output_cap())
	EngineDebugger.send_message(DEBUGGER_PREFIX + ":result", [req_id, result])


## 编辑器进程: MCPDebuggerPlugin._capture 委托至此(处理 ready/result)。
func _on_debugger_capture(message: String, data: Array) -> bool:
	if not message.begins_with(DEBUGGER_PREFIX + ":"):
		return false
	var kind := message.get_slice(":", 1)
	match kind:
		"ready":
			_game_ready = true
			# 桥接就绪 ⟹ 游戏已加载完全部脚本, 是新鲜度判据最准的基准。
			_mark_script_baseline("调试线就绪")
			LogTool.log("MCP", "游戏调试线桥接已就绪")
		"result":
			if data.size() >= 2:
				var req_id := int(data[0])
				_pending[req_id] = data[1]
		"error":
			if not data.is_empty() and data[0] is Dictionary:
				_game_error_digest.append(data[0])
				if _game_error_digest.size() > GAME_ERROR_DIGEST_KEEP:
					_game_error_digest.pop_front()
	return true


## 编辑器进程: 游戏调试会话建立/结束(由 MCPDebuggerPlugin 连接信号调用)
func _on_session_started(session_id: int) -> void:
	LogTool.log("MCP", "游戏调试会话已建立(session=%d)" % session_id)
	_game_ready = false
	_game_error_digest.clear()
	_mark_script_baseline("调试会话建立")
	# 未决请求置为 transient(已失败的保留), 随后清空。
	for req_id in _pending:
		if _pending[req_id] == null:
			_pending[req_id] = _err_transient("游戏调试会话已重启, 原请求被取消", "重新调用该工具即可")
	_pending.clear()


## 游戏会话结束(正常停止/崩溃/被杀)。填充所有未决请求为失败结果。
## 填充后不能 clear(), 否则代理读不到结果, 会退回配置的超时。
func _on_session_stopped(session_id: int) -> void:
	LogTool.log("MCP", "游戏调试会话已结束(session=%d)" % session_id)
	_game_ready = false
	_game_breaked = false
	_game_started_at = 0
	# 进程已没了, 能说明原因的只有游戏侧之前推上来的错误。
	var msg := _with_game_error("游戏进程已停止(正常结束或崩溃), 所有未完成的运行时调用被取消。请先 game_control(action=start) 重新启动游戏后再试。")
	for req_id in _pending:
		if _pending[req_id] == null:
			_pending[req_id] = _err_game_stopped(msg, "调用 game_control(action=start) 重新启动游戏, 等待调试线就绪后重试")


## 游戏进入断点暂停(脚本错误/断点触发, 主循环暂停但调试线仍在)。
func _on_session_breaked(_session_id: int, can_debug: bool) -> void:
	_game_breaked = true
	LogTool.log("MCP", "游戏已进入断点暂停(调试循环=%s)。运行时工具会立即返回明确错误, 可用 game_control(action=continue) 让游戏继续。" % str(can_debug))
	# 断点后主循环停摆, 能用的只有错误发生当时推过来的副本。
	var msg := _with_game_error("游戏被断点暂停(脚本错误/断点)。get_logs(process=game) 仍可用, 先查错误; 再game_control(action=continue)继续; 要修脚本则game_control(action=stop)后改代码重跑。")
	for req_id in _pending:
		if _pending[req_id] == null:
			_pending[req_id] = _err_game_breaked(msg)


## 游戏解除断点暂停, 恢复运行
func _on_session_continued(_session_id: int) -> void:
	_game_breaked = false
	LogTool.log("MCP", "游戏已恢复运行(解除断点暂停)")


## 把宿主侧状态注入各域(bind 也可重复调用: 域是同一份静态状态)。
func _bind_domains() -> void:
	if _bind_domain("MCPDevActions", "tools"):
		_mod("MCPDevActions").bind(_rebuild_registry, _runtime)
	if _bind_domain("MCPSessionTools", "tools"):
		_mod("MCPSessionTools").bind(_runtime)
	if _bind_domain("MCPInstanceTools", "tools"):
		_mod("MCPInstanceTools").bind(_hub, _router())


## 编辑器进程: 编辑器模式显式启动(由 plugin.gd 在启用插件时调用)。
func start_editor() -> void:
	if _http:
		return
	_mode = MODE_EDITOR
	_enabled = ProjectSettings.get_setting(SETTING_ENABLED, true)
	if not _enabled:
		LogTool.log("MCP", "dev_framework/mcp/enabled=false, 编辑器 MCP 服务器已跳过启动")
		return
	if _logger == null:
		_logger = LogCaptureTool.new()
		OS.add_logger(_logger)
	_register_editor_tools()
	# 中枢开启时走"抢 hub 端口 / 退让临时端口", 否则单端口。
	_hub_enabled = bool(ProjectSettings.get_setting(SETTING_HUB, true))
	if _hub_enabled:
		_start_hub_mode()
	else:
		start()
	# 中枢先建: 实例域工具要读它。绑定放在本函数而非注册处, 因为注册也可能由 refresh_tools 触发。
	_bind_domains()
	# 两类"只有启动时才能建立"的参照点, 都必须在工具可被调用之前就位:
	#   _infra_digests: 改了不可热换的脚本也能被 refresh_tools 如实报 restart_required;
	#   _seed_scene_baselines: 用户自己在 UI 里打开的场景原本没有保存基线(= 不拦)。
	_record_infra_digests()
	_seed_scene_baselines()
	# project.godot 也是"整份写": 启动时补基线, 让启动之后别人改过的设置能被发现(域含编辑器引用, 走 _mod)。
	var resource_tools: Variant = _mod("MCPResourceTools")
	if resource_tools != null and resource_tools is GDScript and (resource_tools as GDScript).has_script_method("seed_project_baseline"):
		resource_tools.seed_project_baseline()
	# 启动时建出来的这张表就是"磁盘这一代"的产物: 记下世代, 第一次 refresh_tools 才能走快路径。
	# 有坏域时**不记**: 那种表是残缺的, 必须让 refresh 真正重建一次(并在失败时如实拒绝)。
	if _broken_domains.is_empty():
		_registry_generation = _domain_generation()
		_last_stale_leaves = _stale_leaf_scripts()


## 给"已经打开"的场景补保存基线。
## 场景基线只在 open_scene / save / 外部写盘时记录, 于是编辑器启动前就打开的场景(用户自己点开的)
## 没有基线 —— 而 scene_save_guard 在没有基线时**不拦**(证明不了冲突)。多个调用方共用一个编辑器时,
## 这恰好是最容易被整份覆盖的一类, 所以启动时按当前磁盘内容补一次基线: 之后任何外部改动都能对比出来。
func _seed_scene_baselines() -> void:
	if not Engine.is_editor_hint():
		return
	# 走 _mod 而不是 const preload: MCPEditorEnv 引用 EditorInterface, 不能进导出包解析图。
	# 注意 _mod 拿到的是"按磁盘重编译的另一个对象", 所以基线本身必须存在 MCPProcessState 里
	# (进程级共享), 否则这里写进去的基线工具侧永远读不到。
	var env: Variant = _mod("MCPEditorEnv")
	if env == null or not (env is GDScript) or not (env as GDScript).has_script_method("remember_scene_baseline"):
		return
	var seeded := 0
	for p in EditorInterface.get_open_scenes():
		var sp := str(p).strip_edges()
		if sp.is_empty():
			continue
		var hash := MCPFileTools.content_hash(sp)
		if hash.is_empty():
			continue
		env.remember_scene_baseline(sp, hash)
		seeded += 1
	if seeded > 0:
		LogTool.log("MCP", "已为 %d 个打开中的场景建立保存基线(多调用方保存时会先比对磁盘)" % seeded)


## ------- 多实例中枢: 启动与绑定 -------
## 身份(项目名 + 绝对路径哈希)先于端口确定; 监听用 listen(0) 让内核分配唯一端口
## (不用 hub_port+1: 会与别的软件或实例撞), 绑端口本身就是原子的互斥判定。


## 解析本进程该用的中枢端口: project.godot 显式写了就用它, 否则用全机器统一的默认端口。
## 改默认端口是破坏性变更 —— 客户端 MCP 配置里的 URL 必须同步改。
func _resolve_hub_port() -> int:
	if _project_overrides_setting(SETTING_HUB_PORT):
		return int(ProjectSettings.get_setting(SETTING_HUB_PORT, DEFAULT_HUB_PORT))
	return DEFAULT_HUB_PORT


## project.godot 里是否**显式**写了某个设置项(而非插件注册的默认值)。
## 直接读文本是唯一可靠的判据: 显式设置必定以 "key=value" 出现在文件里。
func _project_overrides_setting(setting_key: String) -> bool:
	# 设置名形如 "dev_framework/mcp/hub_port", 文件里写作 "[dev_framework]" 段的 "mcp/hub_port"。
	var parts := setting_key.split("/")
	if parts.size() < 2:
		return false
	var file_key := "%s/%s" % [parts[parts.size() - 2], parts[parts.size() - 1]]
	var src := FileAccess.get_file_as_string("res://project.godot")
	if src.is_empty():
		return false
	for line in src.split("\n"):
		var t := line.strip_edges()
		# 必须连等号一起比: "mcp/port=" 是 "mcp/hub_port=" 的子串, 只比前缀会把前者误判成后者。
		if t.begins_with(file_key + "="):
			return true
	return false


func _start_hub_mode(allow_hub := true) -> void:
	if _hub == null:
		_hub = _mod(HUB_SCRIPT).new()
	_hub_enabled = true
	_hub_port = clampi(_resolve_hub_port(), 1024, 65535)
	_hub.auth_token = str(ProjectSettings.get_setting(SETTING_TOKEN, ""))
	# 身份: 项目名取 project.godot 的 application/config/name; 路径必须 globalize 成绝对路径。
	var project_name := str(ProjectSettings.get_setting("application/config/name", "project"))
	var project_path := ProjectSettings.globalize_path("res://")
	# 显式标类型: `_hub` 是 Variant(动态编译出来的脚本实例), 从它身上取到的返回值静态推断不出类型。
	var instance_id: String = str(_hub.make_instance_id(project_name, project_path))
	var uid := "%s#%d" % [instance_id, OS.get_process_id()]
	_hub.set_self(uid, instance_id, project_name, project_path)
	# 角色与别名: 同项目多开时 instance_id 会撞, 用户需要能"按名字点人"。
	# 编辑器固定叫 editor; 游戏进程从命令行 --mcp-label=<name> 取(联机时传 host/client1…)。
	_hub.own_role = "editor" if Engine.is_editor_hint() else "game"
	_hub.own_label = _resolve_own_label()

	# (2) 抢中枢端口。allow_hub=false 时直接跳到退让分支: 游戏进程一律只做成员,
	# 否则它可能抢在编辑器前面成为中枢, 一关游戏编辑器就得等心跳超时才能接管。
	var err := _start(_hub_port) if allow_hub else ERR_BUSY
	if err == OK:
		_hub.set_hub_mode(true)
		_hub.set_self_port(listening_port())
		_owner = self
		LogTool.log("MCP", "MCP 中枢已就绪(%s): http://127.0.0.1:%d/mcp —— 本实例是中枢, 其余实例会登记到这里" % [instance_id, _hub_port])
		return
	# (3) 退让: 系统分配临时端口, 再登记到中枢
	err = _start(0)
	if err != OK:
		printerr("MCPDevServer: 无法监听任何端口(中枢端口 %d 被占且临时端口也失败, 错误码 %d)。AI 助手将无法连接本实例。" % [_hub_port, err])
		return
	# 只做成员: 游戏进程不参与中枢接管, 否则关掉游戏会让编辑器在心跳超时前拿不到中枢。
	if not allow_hub:
		_hub_only_member = true
		_hub.set_hub_mode(false)
		_hub.set_self_port(listening_port())
		_owner = self
		LogTool.log("MCP", "联机调试: 本游戏进程作为成员端点监听 %d, 即将登记到中枢" % listening_port())
		_hub_last_beat = 0
		return
	_hub.set_hub_mode(false)
	_hub.set_self_port(listening_port())
	_owner = self
	# 措辞是"被占用"而非"被中枢占用": 此刻还不知道占用者是谁。
	LogTool.log("MCP", "MCP 多实例: 中枢端口 %d 已被占用, 本实例退让到临时端口 %d, 即将尝试登记到中枢" % [_hub_port, listening_port()])
	# 首次登记立刻做一次, 否则刚打开的项目最多 4 秒内不出现在中枢清单里。
	_hub_last_beat = 0


## 本实例的别名: 命令行 --mcp-label=<name> 优先, 否则按角色给个默认值。
## 联机调试时每个游戏进程传不同的 label(host / client1 …), 之后就能用 instance="client1"
## 直接点到那一客户端 —— 不必手抄每次都会变的 #pid。
func _resolve_own_label() -> String:
	for a in OS.get_cmdline_user_args():
		var s := str(a)
		if s.begins_with("--mcp-label="):
			return s.substr(12).strip_edges()
	for a in OS.get_cmdline_args():
		var s2 := str(a)
		if s2.begins_with("--mcp-label="):
			return s2.substr(12).strip_edges()
	return "editor" if Engine.is_editor_hint() else "game"


## 中枢心跳(_process 里按周期调用)。
##   · 中枢: 什么都不用发, 只更新自己的 last_seen(成员会主动来登记)。
##   · 成员: 向中枢登记(登记即续约); 连续失败达到阈值时**尝试接管** —— 抢绑 hub_port。
func _hub_tick() -> void:
	if _hub == null:
		return
	var now := Time.get_ticks_msec()
	_hub.touch_self()
	if now - _hub_last_beat < _hub.heartbeat_ms():
		return
	if _hub_beating:
		# 标志位会漏: register_to 的 await 可能被脚本热重载掐断(协程随旧脚本实例一起失效),
		# 之后没有任何代码把它改回 false, 本实例就永远不再心跳、从中枢清单里消失。
		# 以时间戳判活: 一次正常的登记最多 2s 连接 + 3s 请求, 超过 STALE 必然已失效。
		if now - _hub_beat_started_ms < HUB_BEAT_STALE_MS:
			return
		_hub_beating = false
	_hub_last_beat = now
	_hub_beat_started_ms = now
	if bool(_hub.hub_mode):
		return
	_hub_beating = true
	var resp: Dictionary = await _hub.register_to(_hub_port, _hub.register_payload())
	_hub_beating = false
	if bool(resp.get("ok", false)):
		if not _hub.registered:
			LogTool.log("MCP", "MCP 多实例: 已登记到中枢 %s" % str(resp.get("hub", {}).get("instance_id", "?")))
		_hub.registered = true
		_hub.fail_streak = 0
		_hub.hub_instance_id = str(resp.get("hub", {}).get("instance_id", ""))
		# 中枢回包带全机器实例表: 同步过来, 成员进程的 list_instances 才能看到全部。
		if resp.get("instances") is Array:
			_hub.sync_from_snapshot(resp.get("instances"))
		return
	_hub.registered = false
	_hub.fail_streak += 1
	if _hub.fail_streak < 3:
		return
	# 只做成员的实例(游戏进程端点)永不接管: 它一关掉, 编辑器就得等心跳超时才拿回中枢。
	if _hub_only_member:
		if _hub.fail_streak == 3:
			LogTool.log("MCP", "联机调试: 中枢暂时不可达, 本游戏进程保持成员模式等待(不接管中枢)")
		return
	# 中枢可能已退出: 尝试接管。不重置 fail_streak —— 抢不到就继续等。
	if _take_over_hub():
		return
	if _hub.fail_streak < 3:
		return
	# 走到这里 = 既连不上中枢、又抢不到中枢端口。分两种情形, 报错必须分开写:
	#   · 从未见过中枢, 且端口抢不到 —— **端口被别的程序占着**(不是本框架的实例)。
	#     这是统一端口方案唯一的单点故障: 客户端配的是 hub_port, 而它上面坐着一个外人,
	#   · 见过中枢(记录过它的 id) —— 那就是中枢卡住或正在重启, 等着就行, 不用报错。
	if _hub.hub_instance_id.is_empty() and not _hub_port_foreign_warned:
		_hub_port_foreign_warned = true
		LogTool.log("MCP", "MCP 多实例【端口冲突】: 中枢端口 %d 已被**非本框架**的程序占用(能连上但不应答 /hub/*, 且抢不到)。本实例已退让到临时端口 %d —— 但客户端配置写的是 %d, 因此**现在连不上本实例的 MCP**。\n处理方式: ① 找出占用 %d 的程序并关掉, 或 ② 把本机所有项目的 dev_framework/mcp/hub_port 一起改成别的空闲端口, 并同步改客户端 MCP 配置里的 URL。" % [
			_hub_port, listening_port(), _hub_port, _hub_port])
	elif _hub.fail_streak == 3:
		LogTool.log("MCP", "MCP 多实例: 中枢 %s 暂时无响应, 接管失败(可能它正忙或另一个实例已先接管), 继续按成员运行并在下个周期重试" % _hub.hub_instance_id)


## 接管中枢: 关掉临时端口的监听, 改绑 hub_port(两个端口不同, 无需先释放)。
func _take_over_hub() -> bool:
	# 显式标类型: _hub 是 Variant(动态编译的脚本实例), `:=` 从它取到的值无法静态推断类型。
	var old_port: int = int(_hub.own_port)
	_stop_listening()
	var err := _start(_hub_port)
	if err != OK:
		# 回滚: 恢复临时端口, 否则本实例连成员都不是了(彻底从注册表消失, 且不自愈)。
		if _start(old_port) != OK:
			printerr("MCPDevServer: 接管中枢失败且无法恢复临时端口 %d, 本实例 MCP 已停止" % old_port)
		return false
	_hub.set_hub_mode(true)
	_hub.set_self_port(listening_port())
	_hub.registered = true
	_hub.fail_streak = 0
	_owner = self
	LogTool.log("MCP", "MCP 多实例: 原中枢已退出, 本实例接管为中枢: http://127.0.0.1:%d/mcp" % _hub_port)
	return true


## 当前真正持有监听端口的实例(进程内至多一个)。
## 真正监听的是 MCPDevServer.new() 建的子节点, 故"该不该启动/自愈"必须按**实例身份**
## 判断, 不能只看 _http 是否为 null —— 否则 autoload 那个从不监听的实例也会去抢。
static var _owner = null
static var _last_autostart := 0


## 解析 --mcp-parent-port=<port> 并启用看门狗。
## 参数可能出现在引擎参数后(由 -- 分隔)或直接跟在命令行里, 两处都找。
func _arm_watchdog() -> void:
	var want := 0
	for src in [OS.get_cmdline_user_args(), OS.get_cmdline_args()]:
		for a in src:
			var s := str(a)
			if s.begins_with("--mcp-parent-port="):
				want = int(s.substr(18))
				break
		if want > 0:
			break
	if want <= 0:
		return
	_watchdog_port = want
	# 不在 _ready 阶段先探一次: 那时候父进程可能还在处理我们本次 spawn, 探测会失败。
	# 让周期检查累积判定, 首轮从 WATCHDOG_INTERVAL_MS 之后开始。
	_watchdog_next_ms = Time.get_ticks_msec() + WATCHDOG_INTERVAL_MS


## 看门狗滴答: 父进程端点连不上就自行退出。
## 连续 WATCHDOG_MAX_MISSES 次失败才动手 —— 单次失败可能只是父进程正忙。
func _watchdog_tick(now: int) -> void:
	if _watchdog_port <= 0 or now < _watchdog_next_ms:
		return
	_watchdog_next_ms = now + WATCHDOG_INTERVAL_MS
	if await _parent_alive():
		_watchdog_misses = 0
		return
	_watchdog_misses += 1
	if _watchdog_misses < WATCHDOG_MAX_MISSES:
		return
	LogTool.log("MCP", "看门狗: 父进程端点 127.0.0.1:%d 连续 %d 次无响应, 本进程退出(避免留下孤儿)"
		% [_watchdog_port, _watchdog_misses])
	# 先关监听再退: 让端口立刻释放, 不必等操作系统回收。
	stop()
	get_tree().quit()


## 探父进程是否还活着: 向它的 MCP 端口发一个最小的 HTTP 请求, 能建连即算活着。
## 只要 TCP 握手成功就返回 true —— 不必等完整响应, 那会在父进程忙时假阴性。
func _parent_alive() -> bool:
	var peer := StreamPeerTCP.new()
	if peer.connect_to_host("127.0.0.1", _watchdog_port) != OK:
		return false
	var deadline := Time.get_ticks_msec() + WATCHDOG_PROBE_TIMEOUT_MS
	while Time.get_ticks_msec() < deadline:
		peer.poll()
		var st := peer.get_status()
		if st == StreamPeerTCP.STATUS_CONNECTED:
			peer.disconnect_from_host()
			return true
		if st == StreamPeerTCP.STATUS_ERROR:
			return false
		await get_tree().create_timer(0.05).timeout
	peer.disconnect_from_host()
	return false


## 每帧驱动 HTTP 服务器, 并在它意外消失时自动拉起。
func _process(_delta: float) -> void:
	# 看门狗必须在 _http 判空**之前**: 没有端点(导出包 / 端点启动失败)的进程同样不该留成孤儿。
	# 它是协程(探活要等 TCP 握手), 不 await —— 探测本身有超时, 不会拖住主循环。
	if _watchdog_port > 0:
		_watchdog_tick(Time.get_ticks_msec())
	if _http:
		_http.poll()
		# 心跳必须每帧都可能跑, 不能挂在下面的 return 之后。
		_hub_tick()
		return
	# 自愈只在"这个实例本来就该监听"时发生: 热重载把 _http 清成 null 后端口已释放,
	# 而用户和插件都没主动停过, 该自动重开, 否则改框架脚本都得重启编辑器。
	if _owner != self or not Engine.is_editor_hint():
		return
	var now := Time.get_ticks_msec()
	if now - _last_autostart < 5000:
		return
	_last_autostart = now
	LogTool.log("MCP", "检测到 MCP 服务器已停止(通常是脚本热重载清掉了状态), 正在自动重新启动…")
	# 热重载会清空实例成员(含 _hub): 重建并恢复身份, 否则重启后会以空身份登记。
	_hub = null
	_hub_last_beat = 0
	_hub_beating = false
	start_editor()


## tools/list 内容指纹: 把当前注册表压成一个短十六进制串。
func _schema_fingerprint() -> String:
	var guard: Variant = _registry_guard()
	if guard == null:
		return ""
	return str(guard.fingerprint(_tool_defs))


## 重建工具注册表 —— **事务化**: 建到新表里, 任何一个域不可用就整体回滚到上一代。
##
## 为什么不能"边建边换": GDScript 没有 try/catch, 而坏域脚本在 _mod(X).register() 那一刻抛运行期
## 错误会**中断当前函数**, 于是表里只剩前半段注册的域, 后半段一个工具都没有 —— 客户端看到的是
## "工具凭空消失", 服务器却报重建成功(历史事故: 8 个场景工具掉出注册表)。
## 判据刻意**不是"重编译源码"**: 那会把声明 class_name 的基础设施脚本与"警告即错误"的脚本误杀
## (实测 MCPUITools.gd / MCPDevServer.gd 等 4 个), 好脚本被拒 → 改代码永远不生效。见 MCPRegistryGuard。
func _rebuild_registry(force := false) -> Dictionary:
	if not Engine.is_editor_hint():
		return {"count": 0, "fingerprint": "", "issues": ["仅在编辑器模式可用"],
			"stale_leaves": [] as Array, "rebuilt": false, "broken_scripts": [] as Array,
			"generation": "", "disk_generation": ""}
	var disk_gen := _domain_generation()
	# 快路径: 磁盘世代没变 ⇒ 重编译 32 个脚本纯属白烧 500ms(实测 516~755ms)。
	# 判据与"是否真的换了表"同源(世代戳), 所以没有"漏掉改动"的窗口; 要强制重来传 force=true。
	var guard_for_fast: Variant = _registry_guard()
	if guard_for_fast != null and bool(guard_for_fast.should_use_fast_path(disk_gen, _registry_generation, _tool_defs.size(), force)):
		# 别让上一轮失败留下的坏域清单一直挂在这里: 世代相同就说明当前表就是"最后一次成功重建"的结果,
		# 那次重建成功必然是零坏域。不清掉的话, whoami/get_project_info 会一直报一个已经不存在的 broken。
		_broken_domains.clear()
		return {"rebuilt": false, "fast_path": true, "count": _tool_defs.size(),
			"fingerprint": _schema_fingerprint(), "issues": _tool_audit_issues.duplicate(),
			"stale_leaves": _last_stale_leaves.duplicate(),
			"generation": _registry_generation, "disk_generation": disk_gen,
			"broken_scripts": [] as Array, "requires_restart": _restart_required()}
	var prev := _registry_snapshot()
	# 注册走 _mod()(从源码重编译磁盘版本), 因此域文件里新增/改动的工具也免重启生效。
	_register_editor_tools()
	if not _broken_domains.is_empty():
		_registry_restore(prev)
		return _registry_refused(_broken_domains.duplicate(true), disk_gen)
	# 世代必须用**重建后**的算法再算一次: 世代逻辑本身就在可热换的 guard 脚本里, 改它的时候
	# 上面那次 disk_gen 还是旧算法算的 —— 直接记下来会让下一次 refresh 判定"世代不同"而多重建一遍
	# (实测: 改 GEN_PREFIX 后连续两次 519ms/600ms 重建, 第三次才走快路径)。
	disk_gen = _domain_generation()
	_registry_generation = disk_gen
	_last_stale_leaves = _stale_leaf_scripts()
	var count := _tool_defs.size()
	var fp := _schema_fingerprint()
	LogTool.log("MCP", "手动重建工具注册表: %d 个工具, 指纹 %s, 世代 %s" % [count, fp, disk_gen])
	# 清单真的换了: 订阅者手里的旧表立即失效(TTL 只是兜底, 不该让人等十分钟)。
	_notify_tools_changed()
	return {"rebuilt": true, "count": count, "fingerprint": fp,
		"issues": _tool_audit_issues.duplicate(), "stale_leaves": _last_stale_leaves.duplicate(),
		"generation": disk_gen, "disk_generation": disk_gen, "broken_scripts": [] as Array,
		"requires_restart": _restart_required()}


## 拒绝重建(保留上一代): 结构化报出"哪些脚本坏了", 别让调用方以为已经换表。
func _registry_refused(problems: Array, disk_gen: String) -> Dictionary:
	var text := _paths_text(problems)
	LogTool.log("MCP", "拒绝重建工具注册表(保留上一代 %d 个工具): %d 个域脚本不可用 —— %s" % [_tool_defs.size(), problems.size(), text])
	return {"rebuilt": false, "count": _tool_defs.size(), "fingerprint": _schema_fingerprint(),
		"issues": [] as Array, "stale_leaves": _stale_leaf_scripts(),
		"generation": _registry_generation, "disk_generation": disk_gen,
		"broken_scripts": problems, "requires_restart": _restart_required()}


static func _paths_text(problems: Array) -> String:
	var parts: PackedStringArray = []
	for b in problems:
		if b is Dictionary:
			parts.append("%s (%s)" % [str((b as Dictionary).get("path", "?")).get_file(), str((b as Dictionary).get("error", ""))])
	return ", ".join(parts)


## 注册表快照/还原: 五个索引必须同增同减, 漏一个就会出现"handler 在、schema 不在"的错位。
func _registry_snapshot() -> Dictionary:
	return {
		"handlers": _tool_handlers.duplicate(),
		"defs": _tool_defs.duplicate(),
		"schemas": _tool_schemas.duplicate(),
		"kinds": _tool_kinds.duplicate(),
		"audit": _tool_audit_handlers.duplicate(),
		"mod_cache": _mod_cache.duplicate(),
		"audit_issues": _tool_audit_issues.duplicate(),
		"generation": _registry_generation,
	}


func _registry_restore(snap: Dictionary) -> void:
	_tool_handlers = snap["handlers"]
	_tool_defs = snap["defs"]
	_tool_schemas = snap["schemas"]
	_tool_kinds = snap["kinds"]
	_tool_audit_handlers = snap["audit"]
	_mod_cache = snap["mod_cache"]
	_tool_audit_issues = snap["audit_issues"]
	_registry_generation = str(snap["generation"])


## 参与编译检查与世代戳的脚本清单(MCP 目录全部 + 项目 provider)。
func _domain_paths() -> Array:
	var guard: Variant = _registry_guard()
	if guard == null:
		return []
	return guard.script_paths(MCP_DIR, _provider_script_paths())


## 可热换的脚本子集: 声明 class_name 的基建文件永远换不掉, 算进世代戳只会制造假信号。
func _hot_paths() -> Array:
	var guard: Variant = _registry_guard()
	if guard == null:
		return []
	return guard.hot_swappable(_domain_paths())


## 上一代重建时算出的"叶子脚本未换代"清单: 快路径(磁盘没变)直接复用它, 免得为了报态再读一遍磁盘。
var _last_stale_leaves: Array = []


## 磁盘上"可热换脚本"的世代戳(内容摘要, 比 stat 精确)。重建成功后记下来, 供调用方判断"是否同一代"。
## 一次读盘同时算出"哪些可热换 + 它们的摘要": 这条路径在每次 refresh_tools 与每次 whoami 里都走。
func _domain_generation() -> String:
	var guard: Variant = _registry_guard()
	var paths: Array = _domain_paths()
	if guard == null or paths.is_empty():
		return ""
	return str(guard.hot_generation(paths))


## 记下不可热换脚本的内容摘要(启动时调一次), 之后靠比对判断"改了它但没重启"。
## 用摘要而不是 mtime: 同一秒内做等长修改(改一句提示文案)时 mtime 与字节数都可能不变,
## 用 mtime 会漏报 —— 而那正是"看起来 refresh 成功、其实跑旧代码"的场景。
func _record_infra_digests() -> void:
	_infra_digests.clear()
	var guard: Variant = _registry_guard()
	if guard == null:
		return
	for p in _domain_paths():
		var path := str(p)
		if bool(guard.declares_class_name(path)):
			_infra_digests[path] = str(guard.digest(path))


## 改了但没重启的基建脚本: 这些文件的改动**不会**因为 refresh_tools 而生效。
func _restart_required() -> Array:
	var out: Array = []
	var guard: Variant = _registry_guard()
	if guard == null:
		return out
	for path in _infra_digests:
		if str(guard.digest(str(path))) != str(_infra_digests[path]):
			out.append(str(path))
	out.sort()
	return out


## 资源文档域(devframework://docs/...)。不可用时返回 null, 请求侧降级而不是崩。
func _docs_domain() -> Variant:
	var docs: Variant = _mod("MCPResourceDocs")
	if docs == null or not (docs is GDScript) or not (docs as GDScript).has_script_method("list_all"):
		return null
	return docs


## 注册表守护脚本(纯函数域)。它自己坏了就返回 null —— 调用方据此拒绝重建。
func _registry_guard() -> Variant:
	var g: Variant = _mod("MCPRegistryGuard")
	if g == null or not (g is GDScript):
		return null
	return g


func _provider_script_paths() -> Array:
	var v: Variant = ProjectSettings.get_setting(SETTING_PROVIDERS, PackedStringArray())
	if v is Array:
		return v
	if v is PackedStringArray:
		return Array(v)
	return []


## 一个域脚本能不能用? 不能就记进 _broken_domains 并**跳过**它。
## 直接 _mod(X).register() 在坏脚本上会抛错并中断整个重建, 所以每个域调用前都要先过这一关。
## method 必须是该域**真实存在的 static 函数**(register / tools / build / audit_tools ...):
## 编译失败的脚本对象不是 null, 但它一个方法都没有 —— 这正是唯一可靠的判据。
func _bind_domain(name: String, method := "register") -> bool:
	var path := "%s/%s.gd" % [MCP_DIR, name]
	for b in _broken_domains:
		if str((b as Dictionary).get("path", "")) == path:
			return false
	var guard: Variant = _registry_guard()
	if guard == null:
		_broken_domains.append({"path": path, "error": "注册表守护脚本不可用"})
		return false
	var mod: Variant = _mod(name)
	var err := ""
	if not bool(guard.domain_usable(mod, method)):
		err = "脚本无法加载: 编译失败或缺少 static func %s()" % method
	elif not bool(guard.source_matches_disk(mod, path)):
		# 这条最隐蔽: 磁盘那份编不过, _script_from_disk 静默回退到缓存里的旧版本 —— 工具照常工作,
		# 但跑的是旧代码。必须当失败处理, 否则"改了代码没生效"永远查不出来。
		err = "磁盘版本编译失败(当前跑的是缓存的旧版本): 修好语法后重试"
	if err.is_empty():
		return true
	_broken_domains.append({"path": path, "error": err})
	push_warning("[MCP] 域脚本不可用, 本轮跳过: %s (%s)" % [path, err])
	return false


## 域里 const preload 绑定的"叶子"脚本: 改它们**不会**随 refresh_tools 换代。
## 实测(4.7.2): 域自身按磁盘源码重编译能拿到新代码, 但域里 preload 的叶子仍解析到
## ResourceLoader 缓存里的旧对象 —— 除非编辑器的文件系统监听已把它换掉(异步, 不可等)。
## 故重建后自检一遍, 把"改了却没生效"的叶子报出来, 而不是静默按旧版跑。
func _stale_leaf_scripts() -> Array:
	var leaves := {}
	var tag := "preload(\"%s/" % MCP_DIR
	for f in DirAccess.get_files_at(MCP_DIR):
		if not f.ends_with(".gd") or f == "MCPDevServer.gd":
			continue
		var src := FileAccess.get_file_as_string(MCP_DIR + "/" + f)
		var idx := src.find(tag)
		while idx >= 0:
			var start := idx + 9
			var end := src.find("\"", start)
			if end > start:
				var leaf := src.substr(start, end - start).get_file()
				if leaf.ends_with(".gd") and leaf != f:
					leaves[leaf] = true
			idx = src.find(tag, end)
	var stale: Array = []
	for leaf in leaves.keys():
		var path := "%s/%s" % [MCP_DIR, leaf]
		# 只读一次磁盘: 这里每个叶子原本读两遍, 而它在每次 refresh 里都跑。
		var disk_text := FileAccess.get_file_as_string(path)
		if disk_text.is_empty():
			continue
		var cached: Variant = ResourceLoader.load(path)
		if not (cached is GDScript) or str(cached.source_code).strip_edges() != disk_text.strip_edges():
			stale.append(str(leaf))
	stale.sort()
	return stale


## 关闭服务器并移除 Logger(退出时由引擎自动调用)
func _exit_tree() -> void:
	# stop() 已注销过, 这里不重复。
	stop()
	# 注销调试线捕获。判 has_capture 是必要的: 本 autoload 在非编辑器构建里也可能存在。
	# headless 跑测试时引擎 shutdown 阶段仍会打一条 ERROR, 与本函数无关; 不注销则插件
	# 停用再启用后, 旧捕获器会指向已释放对象, 代价更大。
	if EngineDebugger.is_active() and EngineDebugger.has_capture(DEBUGGER_PREFIX):
		EngineDebugger.unregister_message_capture(DEBUGGER_PREFIX)
	if _logger:
		OS.remove_logger(_logger)
		_logger = null


## 退出时通知中枢把自己摘掉(best-effort, 不等待响应)。
func _hub_notify_exit() -> void:
	if _hub == null or bool(_hub.hub_mode) or not _hub.registered:
		return
	var body := JSON.stringify({"uid": _hub.own_uid})
	var head := "POST %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nContent-Type: application/json\r\n" % [_hub.unregister_path(), _hub_port]
	if not _hub.auth_token.is_empty():
		head += "Authorization: Bearer %s\r\n" % _hub.auth_token
	head += "Content-Length: %d\r\nConnection: close\r\n\r\n" % body.to_utf8_buffer().size()
	var peer := StreamPeerTCP.new()
	if peer.connect_to_host("127.0.0.1", _hub_port) != OK:
		return
	peer.poll()
	peer.put_data((head + body).to_utf8_buffer())
	peer.disconnect_from_host()


## ------- 服务器启停 -------
func start() -> void:
	if not _enabled or _http:
		return
	var err := _start(_port)
	if err != OK:
		printerr("MCPDevServer: 监听端口 %d 失败 (错误码 %d)。已自动跳过, AI 助手将无法连接。" % [_port, err])
		return
	# 只在**监听成功**后才认领 owner: 否则自愈会认为该自己监听而反复重试。
	_owner = self
	# 工具名清单不打: 几十个名字会占满日志, 而它是静态的, 客户端随时能用 tools/list 查。
	LogTool.log("MCP", "MCP 服务器已开启(%s): http://127.0.0.1:%d/mcp, 已注册 %d 个工具" % [_mode, _port, _tool_defs.size()])


func stop() -> void:
	# 停用插件也走这里: 先向中枢注销, 否则中枢会对着本实例转发到超时(最多等满 TTL)。
	_hub_notify_exit()
	if _owner == self:
		_owner = null
	_stop_listening()


## 只停监听(不动 _owner/不注销 logger), 供接管切换与自愈共用。
func _stop_listening() -> void:
	if _http:
		# 订阅流是长连: 先按规范回一个正常结束的响应, 再断连接, 否则客户端只能看到"传输断了"。
		if _notifications_obj != null:
			_notifications_obj.close_all()
		if _http.request_received.is_connected(_on_request):
			_http.request_received.disconnect(_on_request)
		_http.stop()
		_http = null


func is_running() -> bool:
	return _http != null and _http.is_listening()


## 当前实际监听端口(中枢=固定端口 / 成员=系统分配的临时端口)。未监听时返回 0。
## get_project_info 报的就是这个值 —— 成员转发到中枢时必须报**成员自己的**端口。
func listening_port() -> int:
	return _http.get_port() if _http else 0


## ------- 运行时服务器(导出包/独立运行) -------
func _start_runtime_server() -> void:
	# 运行时用**项目级**端口: 它表达"这个产品监听在哪", 与"本机开发入口"是两件事。
	_port = int(ProjectSettings.get_setting(SETTING_PORT, 8931))
	var err := _start(_port)
	if err != OK:
		push_error("[MCP] 运行时服务器监听 127.0.0.1:%d 失败(错误码 %d)" % [_port, err])
		return
	print("[MCP] 运行时服务器已启动: http://127.0.0.1:%d/ (%d 个工具)" % [_port, _tool_defs.size()])


## 监听并接管请求。port 传 0 = 由内核分配空闲端口(多实例退让路径)。
func _start(port: int = -1) -> Error:
	var want := _port if port < 0 else port
	_http = MCPTcpHttpServer.new()
	var err := _http.listen(want, "127.0.0.1")
	if err != OK:
		_http = null
		return err
	_http.request_received.connect(_on_request)
	return OK


## 联机调试: 让**开发期的游戏进程**也能被单独寻址。
##
## 背景: 编辑器 F5 起的游戏进程走 EngineDebugger 调试线, 那条线是与编辑器 1 对 1 绑定的,
## 而且 EditorInterface 只有单实例 API(play_custom_scene 等), 编辑器本身开不了第二个游戏。
## 所以多客户端联机调试只能走"自己 spawn 进程 + 各自开端口"。
##
## 本函数做两件事:
##   1. 用内核分配的空闲端口开一个自己的 HTTP 端点(不与中枢/编辑器抢端口);
##   2. 把自己注册进多实例中枢 —— 于是 list_instances 能看到它, 用 instance 参数就能
##      把 eval_code / take_screenshot / simulate_* 精确打到这一客户端。
##
## 调试线工具(editor 转发过来的 _call_runtime_proxy)不受影响, 两条路并存。
func _start_game_endpoint() -> void:
	# 中枢注册是"成为 MCP 实例"的前提: 没有中枢就没有 list_instances 条目,
	# 127.0.0.1:<随机端口> 也没法被 instance 参数解析出来。故未启用中枢时直接放弃。
	if not bool(ProjectSettings.get_setting(SETTING_HUB, true)):
		LogTool.log("MCP", "游戏端点已跳过: 需要同时启用 dev_framework/mcp/hub")
		return
	# 直接交给 _start_hub_mode(allow_hub=false): 只做成员端点, 不抢中枢、不接管。
	# 不要在这里先 _start() 一次 —— 那会建出两个 MCPTcpHttpServer, 前一个的监听套接字就漏了。
	_start_hub_mode(false)
	if _http == null:
		printerr("[MCP] 游戏进程端点监听失败; 联机调试工具不可用, 游戏照常运行")
		return
	LogTool.log("MCP", "游戏端点已就绪: 本游戏进程是独立 MCP 实例, 端口 %d" % listening_port())


## ------- 工具注册 -------
## 第 5 个参数 kind 供项目侧 provider 自报分类("read_only" / "non_destructive" /
## "destructive"): 它们的工具名不在框架的三张名单里, 不自报就只能按破坏性兜底。
func _add_tool(name: String, desc: String, input_schema: Dictionary, handler: Callable, kind := "") -> void:
	_tool_handlers[name] = handler
	_tool_schemas[name] = input_schema
	var k := str(kind)
	if not k.is_empty():
		_tool_kinds[name] = k
	_tool_defs.append(_mod("MCPToolMeta").build(name, desc, input_schema, k))


## MCP 目录下的域脚本按"当前磁盘版本"动态取用(而非 const preload 的编译期绑定)。
## 已编译进本文件的静态调用目标连 `X.reload()` 也换不掉, 故只能从源码重编译。
var _mod_cache := {}


func _mod(name: String) -> Variant:
	if _mod_cache.has(name):
		return _mod_cache[name]
	var gd: Variant = _script_from_disk("%s/%s.gd" % [MCP_DIR, name])
	_mod_cache[name] = gd
	return gd


## 按当前磁盘源码重编译一个脚本(绕过 ResourceLoader 缓存)。域文件与项目 provider 共用。
func _script_from_disk(path: String) -> Variant:
	var src := FileAccess.get_file_as_string(path)
	if src.is_empty():
		return ResourceLoader.load(path)
	var gd := GDScript.new()
	gd.source_code = src
	if gd.reload() != OK:
		# 最常见的失败原因: 该文件声明了 class_name。动态重编译出来的是第二个副本, 与
		# 已注册的全局类重名, Godot 报 "Class X hides a global script class"(ERR 43)。
		# 所以 MCP 域脚本一律不声明 class_name, 靠路径 + 文件名做身份。
		push_error("[MCP] 脚本 %s 重编译失败(域脚本不得声明 class_name), 回退缓存版本" % path)
		gd = ResourceLoader.load(path)
	return gd


## 通用游戏操作工具注册: editor 侧 handler 经调试线转发, runtime 侧就地执行。
func _register_game_play_tool(name: String, desc: String, schema: Dictionary, runtime_handler: Callable, editor_handler := Callable()) -> void:
	var ehandler: Callable = editor_handler
	if not ehandler.is_valid():
		ehandler = func(args: Dictionary) -> Dictionary: return await _call_runtime_proxy(name, args)
	# 登记"入参自检该切哪一份"。转发 lambda 不读入参, 切不出函数体会被**静默跳过**。
	for h in [runtime_handler, ehandler]:
		var m := String(h.get_method())
		if m != "<anonymous lambda>":
			_tool_audit_handlers[name] = h
			break
	if _mode == MODE_EDITOR:
		_add_tool(name, desc, schema, ehandler)
	else:
		_add_tool(name, desc, schema, runtime_handler)


func _reset_tools() -> void:
	_tool_handlers.clear()
	_tool_defs.clear()
	# _tool_schemas 与 _tool_audit_handlers 一并清: 三份索引必须同增同减(漏清当下不会报错)。
	_tool_schemas.clear()
	_tool_kinds.clear()
	_tool_audit_handlers.clear()
	# 域脚本的源码编译缓存也必须每轮重建: 否则 refresh_tools 会复用上一轮编译的旧版本。
	_mod_cache.clear()


func _register_editor_tools() -> void:
	_reset_tools()
	_broken_domains.clear()
	# 两个"元"脚本必须先可用: 没它们其余域连"注册"这个动作都做不了(直接调用会中断整个重建)。
	if not _bind_domain("MCPRegistryGuard", "script_paths"):
		return
	if not _bind_domain("MCPToolMeta", "build"):
		return
	# 绑定必须在 _reset_tools 之后、各域 tools() 之前: _reset_tools 会清 _mod_cache,
	# 域类随之重编译, 上一轮的静态绑定就失效了。
	_bind_domains()
	_register_shared_domains()
	_register_editor_only_domains()
	_register_game_play_tools()
	_register_providers()
	_audit_tools()


## ======= 域注册 =======

## 注册"编辑器与运行时都可用"的域。走 _mod: 编辑器侧热重载, 运行时侧也能读源码。
func _register_shared_domains() -> void:
	# MCPLogTools / MCPDevTools 不在此注册工具(get_logs / eval_code 等在游戏侧域注册)。
	for name in ["MCPValidateTools", "MCPFileTools", "MCPCodeIndex"]:
		if _bind_domain(name):
			_mod(name).register(_add_tool)


## 注册**编辑器专属**的域与工具(依赖 EditorInterface / 编辑器会话), 不进导出包解析图。
func _register_editor_only_domains() -> void:
	_register_scene_tools()
	_register_project_tools()
	# restart_editor / script_status(依赖编辑器类); eval_code 留在导出安全的 MCPDevTools 里。
	for name in ["MCPDevToolsEditor", "MCPResourceTools"]:
		if _bind_domain(name):
			_mod(name).register(_add_tool)
	# 运维域(游戏运行/重建注册表/构建原生扩展)与多实例域, 只提供工具表, 状态由宿主经 bind 注入。
	for name in ["MCPDevActions", "MCPInstanceTools"]:
		if not _bind_domain(name, "tools"):
			continue
		for t in _mod(name).tools():
			_add_tool(t["name"], t["desc"], t["schema"], t["handler"])


## eval 运行上下文(见 _register_shared_domains)。方法引用即 Callable, 避免三处各写一份 lambda。
func _eval_ctx_provider() -> Dictionary:
	return {"mode": _mode, "game_started_at": _game_started_at, "logger": _logger}


## 会话事实(get_project_info / get_editor_activity 用), 现取现用。
func _session_facts_provider() -> Dictionary:
	var facts := {
		"mcp_running": is_running(),
		"game_running": _has_game_session(),
		"bridge_ready": _has_game_session() and _game_ready,
		# 断点暂停是**必须能看见**的状态: 游戏在跑但主循环停摆, 依赖帧的工具都会挂起。
		"game_breaked": _has_game_session() and debugger_plugin != null and debugger_plugin.is_breaked(),
		# 工具表健康: 启动时某域编译不过会**静默少几个工具**(要到调用时才撞 Unknown tool), 所以放在 basic 里。
		"registry": registry_health(),
	}
	# 多实例身份随会话事实一起报, 否则多开时两个项目的 basic 段除 project_name 完全一样。
	if _hub != null:
		facts["instance_id"] = _hub.own_instance_id
		facts["instance_role"] = "hub" if bool(_hub.hub_mode) else "member"
		facts["mcp_port"] = listening_port()
		if not bool(_hub.hub_mode):
			facts["instance_note"] = "本实例不是中枢: 端口 %d 是系统分配的临时端口, 客户端应连中枢的固定端口 %d/mcp" % [listening_port(), _hub_port]
	return facts


## 注册项目侧 provider(见 SETTING_PROVIDERS): 加载脚本, 调其 `static register(add_tool, ctx)`。
## ctx 携带契约工厂 {"schema": MCPToolContract, "result": MCPResult} —— provider 别再按路径 load 框架内部文件:
## 那层绑定在契约改名/合并时不会报错, 只会让 provider 静默不注册(tools/list 安静地少掉它的工具)。
## 老 provider 只收一个参数, 按方法签名自适应。
## 没有运行的游戏时也必须可用; 需要操作"正在运行的游戏"的项目工具应改用脚本 + eval_code(process=game)。
func _register_providers() -> void:
	# 资源注册表与服务器说明都随每轮工具注册一起重建(与 _reset_tools 同节奏), 避免残留。
	var docs: Variant = null
	if _bind_domain("MCPResourceDocs", "register_builtin"):
		docs = _mod("MCPResourceDocs")
		docs.clear()
		# 内置长文(工具描述里按 devframework://docs/... 引用)。必须在 clear 之后注册,
		# 否则会被清掉; 放在 provider 之前, 让 provider 同 uri 时能覆盖内置版本。
		docs.register_builtin()
	_provider_instructions = []
	var paths: Variant = ProjectSettings.get_setting(SETTING_PROVIDERS, PackedStringArray())
	if not (paths is Array or paths is PackedStringArray):
		return
	# tool_kinds 是能力标记: 老版 provider 只收 add_tool 一个参数, 不看它;
	# 新版据此决定要不要给 add_tool 多传第 5 个参数(分类), 避免在老版框架上报参数过多。
	# provider 依赖的两个契约脚本也必须先确认可用, 否则 register() 里取 ctx 会中断整轮注册。
	if not _bind_domain("MCPToolContract", "check") or not _bind_domain("MCPResult", "ok"):
		_provider_instructions = []
		return
	var ctx := {"schema": _mod("MCPToolContract"), "result": _mod("MCPResult"), "tool_kinds": true}
	for p in paths:
		var path := str(p).strip_edges()
		if path.is_empty():
			continue
		var script: Variant = _script_from_disk(path)
		if script == null or not (script is GDScript):
			push_warning("[MCP] provider 脚本无效: %s" % path)
			continue
		if script.has_method("register"):
			var before := _tool_handlers.size()
			if _provider_register_takes_ctx(script):
				script.register(_add_tool, ctx)
			else:
				script.register(_add_tool)
			# 注册 0 个工具基本都不是"这个 provider 本来就没工具", 而是它依赖的契约/条件没满足。
			# 静默是本域最贵的失败模式(要到调用时才撞 Unknown tool), 所以这里升级成告警。
			if _tool_handlers.size() == before:
				push_warning("[MCP] provider 注册了 0 个工具: %s —— 检查它的 register() 是否因契约缺失/条件不满足而提前返回" % path)
		if script.has_method("resources") and docs != null:
			docs.register(script.resources())
		if script.has_method("instructions"):
			var line := str(script.instructions()).strip_edges()
			if not line.is_empty():
				_provider_instructions.append(line)
		if not script.has_method("register") and not script.has_method("resources") and not script.has_method("instructions"):
			push_warning("[MCP] provider 脚本既无 static register(add_tool) / resources() / instructions(): %s" % path)


## provider 的 register 是否收第二个 ctx 参数(新协议)。只看签名, 不靠"有没有默认值"猜。
func _provider_register_takes_ctx(script: Variant) -> bool:
	if not (script is GDScript) or not script.has_script_method("register"):
		return false
	for m in script.get_script_method_list():
		if str(m.get("name", "")) == "register":
			var args: Variant = m.get("args", [])
			return args is Array and (args as Array).size() >= 2
	return false


## ======= 契约自检 =======
## 全部工具都是手写注册, 而协议层的失败模式**全部是静默的**, 故必须有。
func _audit_tools() -> void:
	# 自检规则本身在 MCPToolAudit 里; 这里只负责喂数据 + 报结果。
	# 不做"名单里的工具名是否都已注册"的反向校验: 分模式注册会被误报成名单未同步。
	# extra_scripts: provider 脚本在 MCP 目录之外, 须并入源码扫描, 否则其 handler 切不到。
	var extra: Array = _provider_script_paths()
	if not _bind_domain("MCPToolAudit", "audit_tools"):
		_tool_audit_issues = ["契约自检脚本不可用(MCPToolAudit.gd)"]
		return
	_tool_audit_issues = _mod("MCPToolAudit").audit_tools(_tool_defs, _tool_handlers, get_script().resource_path, _tool_audit_handlers, _mode == MODE_EDITOR, extra, _tool_kinds)
	# 自检通过是常态, 静默即可; 只在发现问题时报警, 否则每次启动都要宣告一遍"没问题"。
	if not _tool_audit_issues.is_empty():
		LogTool.log("MCP", "工具契约自检发现 %d 个问题:\n  - %s" % [_tool_audit_issues.size(), "\n  - ".join(_tool_audit_issues)])


## ------- 工具实现 =======

func _register_scene_tools() -> void:
	if _bind_domain("MCPSceneTools"):
		_mod("MCPSceneTools").register(_add_tool)


## -- 项目信息 --
## 注入 provider 且**现取现用**(不拍快照): 用户随时启停游戏, 快照会过期。
func _register_project_tools() -> void:
	if not _bind_domain("MCPProjectTools"):
		return
	var project_tools: Variant = _mod("MCPProjectTools")
	project_tools.set_session_facts_provider(_session_facts_provider)
	project_tools.register(_add_tool)


## ======= MCP 协议处理 =======

func _on_request(method: String, path: String, query: String, headers: Dictionary, body: PackedByteArray, stream) -> void:
	_transport().on_request(method, path, query, headers, body, stream)


## CORS 响应头(会话与订阅流共用; 传输层与通知模块都经这里, 不各写一份)
func _cors_headers(headers: Dictionary) -> Dictionary:
	return _transport()._cors_headers(headers)


## 订阅流持有者。
func _notifications():
	if _notifications_obj == null:
		_notifications_obj = _mod("MCPNotifications").new(self)
	return _notifications_obj


## ======= 调用方身份(多 agent 共用一个实例时的归属) =======
## 所有协作原语 —— "谁的 job"、"谁能取消"、"谁改了这个文件" —— 都要先知道"这是谁发的"。
## 2026-07-28 取消了会话头, 身份只可能来自两处: 客户端在 _meta 里自报的 clientInfo(自动),
## 或工具参数里显式传的 actor(手动)。两处都没有时记 shared —— 不误拦, 但也护不住。
static var _actor_now := "shared"
static var _sessions := {}   # actor -> {actor, first_seen, last_seen, calls, last_method, client_info}

## 一条请求的归属标识: clientInfo 的 "name@version" 或内部转发显式带的 actor。
static func _actor_key(ctx: Dictionary) -> String:
	var forwarded := str((ctx.get("meta", {}) as Dictionary).get(META_ACTOR_KEY, "")).strip_edges()
	if not forwarded.is_empty():
		return forwarded
	var info: Dictionary = ctx.get("client_info", {})
	var name := str(info.get("name", "")).strip_edges()
	if name.is_empty():
		return "shared"
	var ver := str(info.get("version", "")).strip_edges()
	return name if ver.is_empty() else "%s@%s" % [name, ver]


## 进入一条请求: 记归属 + 登记会话表(每次请求都重算, 不跨请求留存状态)。
func _enter_request(ctx: Dictionary) -> void:
	_actor_now = _actor_key(ctx)
	_touch_session(_actor_now, str(ctx.get("method", "")), ctx.get("client_info", {}))


## 会话表上限: 它是诊断用的"谁在连我", 不是审计日志 —— 长跑实例(几万个请求/多 agent)只增不减
## 会一直涨内存。超过就按 last_seen 淘汰最久没动的那个(shared 是兜底身份, 永不淘汰)。
const MAX_SESSIONS := 64


## 每处理一条请求登记一次(给 whoami 与排查"谁在连我"用)。
static func _touch_session(actor: String, rpc_method: String, client_info: Dictionary = {}) -> void:
	var rec: Dictionary = _sessions.get(actor, {})
	if rec.is_empty():
		rec = {"actor": actor, "first_seen": int(Time.get_unix_time_from_system()), "calls": 0, "client_info": ""}
		_evict_sessions_if_needed()
	rec["last_seen"] = int(Time.get_unix_time_from_system())
	rec["calls"] = int(rec.get("calls", 0)) + 1
	rec["last_method"] = rpc_method
	if not client_info.is_empty():
		rec["client_info"] = "%s v%s" % [str(client_info.get("name", "?")), str(client_info.get("version", "?"))]
	_sessions[actor] = rec


## 会话表满了就淘汰最久没动的非 shared 记录(LRU 近似: last_seen 越小越先走)。
static func _evict_sessions_if_needed() -> void:
	while _sessions.size() >= MAX_SESSIONS:
		var victim := ""
		var oldest := 0
		for k in _sessions:
			var key := str(k)
			if key == "shared":
				continue
			var seen := int((_sessions[k] as Dictionary).get("last_seen", 0))
			if victim.is_empty() or seen < oldest:
				victim = key
				oldest = seen
		if victim.is_empty():
			return
		_sessions.erase(victim)


## 当前请求的调用方标识; 工具显式传了 actor 就用它(兜底: 客户端不发会话头)。
func actor(args: Dictionary = {}) -> String:
	var explicit := str(args.get("actor", "")).strip_edges()
	return explicit if not explicit.is_empty() else _actor_now


## 注册表健康摘要: 给 whoami / get_project_info 这类"一眼看全"的工具用。
## 破坏性失败(启动时某域就编译不过)在以前是静默少几个工具, 只能到调用时撞 Unknown tool 才发现。
func registry_health() -> Dictionary:
	return {
		"tool_count": _tool_defs.size(),
		"generation": _registry_generation,
		"disk_generation": _domain_generation(),
		"broken_scripts": _broken_domains.duplicate(true),
		"requires_restart": _restart_required(),
	}


## 本进程见过的调用方快照(按调用次数降序)。
func sessions_snapshot() -> Array:
	var out: Array = []
	for k in _sessions:
		out.append((_sessions[k] as Dictionary).duplicate(true))
	out.sort_custom(func(a, b): return int(a.get("calls", 0)) > int(b.get("calls", 0)))
	return out



## ======= JSON-RPC 分派 =======
## 方法表是"有哪些方法"的**唯一**判据: 传输层据此回 404, 这里据此派发。
## 加一个方法只改这张表 + 一个分支, 不再有"支持多版本所以每条都要判"的分支链。
const RPC_METHODS := [
	"server/discover",
	## 单行别名: 老 SDK 仍会先握手。只回一份与 discover 同源的载荷, 不留任何状态。
	"initialize",
	"notifications/initialized",
	"tools/list",
	"tools/call",
	"prompts/list",
	"prompts/get",
	"resources/list",
	"resources/read",
	"resources/templates/list",
	"completion/complete",
	"skills/list",
	"skills/get",
	"tasks/get",
	"tasks/update",
	"tasks/cancel",
	"subscriptions/listen",
]


func supports_rpc_method(method: String) -> bool:
	return RPC_METHODS.has(method)


## 处理一条 JSON-RPC 请求(MCP), 返回响应字典(通知返回空字典)。
## ctx 由传输层给出: 版本、客户端能力、客户端身份 —— 这三样都已逐请求校验过。
func _handle_jsonrpc(req: Dictionary, ctx: Dictionary = {}) -> Dictionary:
	var req_id: Variant = req.get("id", null)
	if req_id == null:
		return {}
	# JSON 数字经 JSON.parse_string 一律变 float, 回包会成 {"id":777.0}, 严格客户端认不出。
	# 整数值的 float 收回 int, 非整数 id 原样回。
	if req_id is float and float(int(req_id)) == float(req_id):
		req_id = int(req_id)
	var method: String = req.get("method", "")
	var params: Dictionary = _params(req)
	match method:
		"server/discover":
			return {"jsonrpc": "2.0", "id": req_id, "result": _discover_result()}
		"initialize":
			# 老 SDK 的握手: 它只认自己提出过的版本号, 回别的一律判"服务端版本不支持"并断开。
			# 这里只**回显**它提出的版本(请求处理不因此分叉), 让它能继续用新形状的响应。
			return {"jsonrpc": "2.0", "id": req_id, "result": _discover_result(str(params.get("protocolVersion", "")))}
		"notifications/initialized":
			return {}
		"tools/list":
			return _rpc_list(req_id, "tools", _enabled_tool_defs(), params)
		"prompts/list":
			return _rpc_list(req_id, "prompts", _prompts_domain().list_all(), params)
		"resources/list":
			return _rpc_list(req_id, "resources", _docs_items("list_all"), params)
		"resources/templates/list":
			return _rpc_list(req_id, "resourceTemplates", _docs_items("templates"), params)
		"resources/read":
			return await _rpc_resources_read(req_id, params)
		"prompts/get":
			return _rpc_prompts_get(req_id, params)
		"completion/complete":
			return _rpc_complete(req_id, params)
		"skills/list":
			return _rpc_list(req_id, "skills", _docs_items("skills_list"), params)
		"skills/get":
			return _rpc_skills_get(req_id, params)
		"tasks/get":
			return await _rpc_tasks(req_id, params, "job_wait")
		"tasks/update":
			return await _rpc_tasks(req_id, params, "job_wait")
		"tasks/cancel":
			return await _rpc_tasks(req_id, params, "job_cancel")
		"tools/call":
			return await _rpc_tools_call(req_id, req, params, ctx)
		_:
			return _jsonrpc_error(req_id, ERR_METHOD_NOT_FOUND, "Method not found: %s" % method)


## ======= 结果形状的统一出口 =======
## 所有列表方法走这一条: 分页 + 缓存提示 + resultType, 不在每个分支里各写一遍。

func _rpc_list(req_id: Variant, key: String, items: Array, params: Dictionary) -> Dictionary:
	var page := _paginate(items, params)
	var result := {}
	result[key] = page["items"]
	if not str(page.get("next", "")).is_empty():
		result["nextCursor"] = page["next"]
	return {"jsonrpc": "2.0", "id": req_id, "result": _cacheable(result)}


## 可缓存结果(CacheableResult): 在普通结果之上再补 ttlMs + cacheScope。
## 清单在进程生命周期内静态, 故 ttl 给得较长; 工具集开关会主动发 list_changed 使其立即失效。
func _cacheable(result: Dictionary) -> Dictionary:
	result = _complete_result(result)
	result["ttlMs"] = LIST_TTL_MS
	result["cacheScope"] = "public"
	return result


## 普通结果(不可缓存): resultType + 服务端身份。可缓存结果见 _cacheable(它建在这之上)。
func _complete_result(result: Dictionary) -> Dictionary:
	result["resultType"] = "complete"
	result["_meta"] = {META_SERVER_INFO_KEY: _server_info()}
	return result


func _server_info() -> Dictionary:
	return {"name": SERVER_NAME, "version": SERVER_VERSION}


## 列表分页: cursor 即偏移量。列表本身必须是确定序(注册顺序), 否则分页会漏项。
func _paginate(items: Array, params: Dictionary) -> Dictionary:
	if LIST_PAGE_SIZE <= 0 or items.size() <= LIST_PAGE_SIZE:
		return {"items": items, "next": ""}
	var offset := maxi(0, str(params.get("cursor", "0")).to_int())
	var end := mini(offset + LIST_PAGE_SIZE, items.size())
	var next := "" if end >= items.size() else str(end)
	return {"items": items.slice(offset, end), "next": next}


func _params(req: Dictionary) -> Dictionary:
	var p: Variant = req.get("params", {})
	return p if p is Dictionary else {}


## 文档域的某个列表(域脚本可能是坏脚本: 降级成空表, 别让一个请求打断整条 JSON-RPC 路径)。
func _docs_items(method: String) -> Array:
	var docs: Variant = _docs_domain()
	if docs == null:
		return []
	var out: Variant = docs.call(method)
	return out if out is Array else []


## 当前启用的工具定义。工具集为空 = 全开(默认); 关闭的集在 tools/list 里不出现,
## 也不接受调用 —— 否则"隐藏"只是把上下文省了, 模型仍会照着旧记忆瞎调。
func _enabled_tool_defs() -> Array:
	var defs := _hub_tools_for_list()
	if _enabled_toolsets.is_empty():
		return defs
	var out: Array = []
	for d in defs:
		if d is Dictionary and _enabled_toolsets.has(MCPToolMeta.toolset_of(str((d as Dictionary).get("name", "")))):
			out.append(d)
	return out


## list_toolsets 的返回体: 每个集里"当前真注册了的"工具。
func toolsets_report() -> Dictionary:
	var sets := {}
	for name in MCPToolMeta.TOOLSET_NAMES:
		var items: Array = []
		for t in MCPToolMeta.TOOLSETS.get(name, []):
			if _tool_handlers.has(t):
				items.append(t)
		sets[name] = items
	return {
		"enabled": "all" if _enabled_toolsets.is_empty() else ", ".join(_enabled_toolsets),
		"toolset_names": MCPToolMeta.TOOLSET_NAMES,
		"toolsets": sets,
		"visible_tool_count": _enabled_tool_defs().size(),
		"total_tool_count": _tool_defs.size(),
	}


## enable_toolset 的实现: 改启用集 → 立刻推 list_changed(客户端据此重拉, 不靠 TTL 过期)。
func enable_toolset(spec: String) -> Dictionary:
	var raw := spec.strip_edges()
	if raw.is_empty() or raw.to_lower() == "all":
		_enabled_toolsets = []
	else:
		var want: Array = []
		for part in raw.split(",", false):
			var name := part.strip_edges()
			if not MCPToolMeta.TOOLSET_NAMES.has(name):
				return MCPResult.err_validation("未知工具集: %s" % name,
					"可用: %s; 或传 all 全部启用" % ", ".join(MCPToolMeta.TOOLSET_NAMES))
			want.append(name)
		_enabled_toolsets = want
	_notify_tools_changed()
	var report := toolsets_report()
	return MCPResult.ok_json(report)


## 工具清单变了(工具集开关 / refresh_tools 重建): 通知所有订阅者立即重拉。
## 没有订阅者时是空操作 —— 绝大多数会话都是这种。
func _notify_tools_changed() -> void:
	_notifications().publish("notifications/tools/list_changed")


## server/discover 的载荷。同时带新旧两套字段名: 新版字段名(supportedVersions / _meta.serverInfo)
## 是规范要求的, protocolVersion / 顶层 serverInfo 只给尚未跟进的老 SDK 读, 不构成第二套实现。
## echo_version: 老 SDK 走 initialize 时回显它自报的版本(否则它会判"版本不支持"直接断开)。
func _discover_result(echo_version := "") -> Dictionary:
	var result := {
		"supportedVersions": SUPPORTED_PROTOCOL_VERSIONS,
		"protocolVersion": echo_version if not echo_version.is_empty() else PROTOCOL_VERSION,
		"capabilities": _server_capabilities(),
		"serverInfo": _server_info(),
		"instructions": _server_instructions(),
	}
	return _cacheable(result)


## 服务端能力: 只声明真实实现的东西。
func _server_capabilities() -> Dictionary:
	return {
		# 工具集启停会发 notifications/tools/list_changed, 故 listChanged 为 true。
		"tools": {"listChanged": true},
		"prompts": {"listChanged": false},
		"resources": {"listChanged": false},
		"completions": {},
		"extensions": {
			# 长任务以 task 形状暴露(job_* 是其底层句柄, tasks/* 是标准入口)。
			EXT_TASKS: {},
			# 约定文档同时以 skill 目录形式暴露(见 MCPResourceDocs.skills_list)。
			EXT_SKILLS: {"directoryRead": false},
		},
	}


## 服务器级 instructions(BASE + 项目 provider 追加)。discover 与 initialize 都发它。
func _server_instructions() -> String:
	var parts: Array[String] = []
	if not BASE_INSTRUCTIONS.is_empty():
		parts.append(BASE_INSTRUCTIONS)
	parts.append_array(_provider_instructions)
	return "\n".join(parts)


# ======= server-card(SEP-2127) =======
## 连接前就能读到的静态卡片: 谁、哪个项目、支持哪个版本、端点在哪。
## 多实例下它顺手回答了"9988 现在是谁"—— 这是纯运行时查询给不出的信息。
func _server_card_json() -> String:
	var port := _http.get_port() if _http else 0
	var card := {
		"name": SERVER_NAME,
		"version": SERVER_VERSION,
		"title": "Godot DEV Framework MCP",
		"description": "Godot 4 编辑器/游戏双模式调试服务器: 场景、脚本、资源、运行期输入与测试。",
		"supportedProtocolVersions": SUPPORTED_PROTOCOL_VERSIONS,
		"transports": [{"type": "streamable-http", "url": "http://127.0.0.1:%d/mcp" % port}],
		"_meta": {
			"devframework/project": {
				"name": str(ProjectSettings.get_setting("application/config/name", "")),
				"path": ProjectSettings.globalize_path("res://"),
				"mode": _mode,
				"instance": str(_hub.own_instance_id) if _hub else "",
				"pid": OS.get_process_id(),
			},
		},
	}
	return MCPFormat.json_safe(JSON.stringify(card))


func _jsonrpc_error(req_id: Variant, code: int, message: String) -> Dictionary:
	return {"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}}


# ======= 各方法的具体实现 =======

## tools/call: 身份 → 人机确认(MRTR) → 忙碌闸门 → 路由 → 校验 → 执行 → 整形。
## 顺序是有代价的: 确认放在路由之前, 才不会出现"确认完才说实例不存在"。
func _rpc_tools_call(req_id: Variant, req: Dictionary, params: Dictionary, ctx: Dictionary) -> Dictionary:
	var tool_name := str(params.get("name", ""))
	var raw_args: Variant = params.get("arguments", {})
	if not (raw_args is Dictionary):
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Invalid params: 'arguments' must be an object: %s" % str(raw_args))
	var arguments: Dictionary = raw_args
	_log_tool_args(tool_name, arguments)
	if not _tool_handlers.has(tool_name):
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS,
			"Unknown tool: %s\n%s" % [tool_name, _toolset_hint(tool_name)])
	var gate := _resolve_interaction(tool_name, arguments, params, ctx)
	if gate.has("declined"):
		return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(MCPResult.for_protocol(MCPResult.err_validation(
			"用户拒绝执行 %s, 未做任何改动。" % tool_name, "换一种做法或先说明为什么需要这一步, 再让用户确认。")))}
	if gate.has("input_required"):
		return {"jsonrpc": "2.0", "id": req_id, "result": gate["input_required"]}
	# 多实例路由: 目标不是本实例时, 把整条请求**原样转发**到目标实例的 MCP 端点。
	var route := _resolve_route(tool_name, arguments)
	if not str(route.get("error", "")).is_empty():
		return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(MCPResult.for_protocol(
			_err_validation(str(route.get("error", "")), str(route.get("recovery", "")))))}
	if int(route.get("port", 0)) > 0:
		return await _forward_call(req, req_id, tool_name, route)
	# 本实例执行: 摘掉只在路由层有意义的 instance 参数, 不让它进 handler 与日志。
	if not MCPRouter.HUB_TOOLS.has(tool_name):
		arguments.erase("instance")
	# 入参校验: 拦在 handler **之前**(handler 内的 VariantTool 为健壮而非诚实)。
	var arg_issues := MCPToolContract.check(_tool_schemas.get(tool_name, {}), arguments)
	if not arg_issues.is_empty():
		return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(MCPResult.for_protocol(_err_validation(
			"参数校验未通过 (%d 项):\n- %s" % [arg_issues.size(), "\n- ".join(arg_issues)],
			"按上述提示修正后重试; 每个参数的合法取值见 tools/list 里该工具的 inputSchema(enum/required)与 description")))}
	var busy := _busy_gate(tool_name)
	if not busy.is_empty():
		return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(MCPResult.for_protocol(busy))}
	# 安全执行: 隔离 handler 运行期错误 —— GDScript 无 try/catch, 协程中止则响应永不发出。
	var result := await _safe_call_handler(_tool_handlers[tool_name], arguments)
	# 统一输出上限: 超限转明确错误提示, 避免巨型响应撑爆上下文。
	result = MCPFormat.enforce_output_cap(tool_name, result, _output_cap())
	if result.is_empty():
		return _jsonrpc_error(req_id, ERR_INTERNAL, "Internal error: 工具执行未返回结果")
	# 记日志便于诊断"返回异常/空"; 必须在剥离 text/is_error **之前**记, 摘要读的就是这两个字段。
	_log_tool_result(tool_name, result)
	# 盖章: 带上"本次在哪个项目执行"(多实例下最难查的是执行在了别的项目)。
	result = _stamp_target(result)
	# 出协议边界: 剥掉仅供进程内使用的 text / is_error —— 它们与 content[0].text 重复。
	return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(MCPResult.for_protocol(result))}


func _log_tool_args(tool_name: String, arguments: Dictionary) -> void:
	if not ProjectSettings.get_setting(SETTING_LOG_TOOL_RESULTS, false):
		return
	var arg_log := str(arguments)
	if arg_log.length() > 300:
		arg_log = arg_log.left(300) + ("…(已截断, 共 %d 字符)" % arg_log.length())
	LogTool.log("MCP", "工具调用(%s): %s, 参数: %s" % [_mode, tool_name, arg_log])


## 工具不在当前启用的工具集里时的提示: 说清怎么开, 而不是只说 Unknown tool。
func _toolset_hint(tool_name: String) -> String:
	if _enabled_toolsets.is_empty():
		return ""
	var set_name := MCPToolMeta.toolset_of(tool_name)
	if set_name.is_empty() or _enabled_toolsets.has(set_name):
		return ""
	return "该工具属于未启用的工具集 '%s'; 先调 enable_toolset(toolset=\"%s\")。" % [set_name, set_name]


# ======= 人机确认(Multi Round-Trip Requests) =======
## 2026-07-28 取消了服务端主动发起的 elicitation, 改成: 服务端回 resultType=input_required,
## 客户端带着 inputResponses + requestState 重试原请求。这里只做一件事 —— 判断这条请求
## "还需要人说什么"或"人已经说了什么", 不维护任何跨请求状态。

const SETTING_CONFIRM := "dev_framework/mcp/confirm_destructive"
## requestState 有效期: 确认是"临门一脚", 过期就该重新问。
const REQUEST_STATE_TTL_MS := 300000

func _resolve_interaction(tool: String, args: Dictionary, params: Dictionary, ctx: Dictionary) -> Dictionary:
	if not MCPToolMeta.needs_confirm(tool):
		return {}
	if not bool(ProjectSettings.get_setting(SETTING_CONFIRM, true)):
		return {}
	var verdict := _read_approval(tool, args, params)
	if verdict == "accepted":
		return {}
	if verdict == "declined":
		return {"declined": true}
	# 客户端不支持 elicitation 时不做无意义的往返: 问不出人, 只会多一轮失败。
	if not _client_supports_elicitation(ctx):
		return {}
	return {"input_required": {
		"resultType": "input_required",
		"inputRequests": {"confirm": {
			"method": "elicitation/create",
			"params": {
				"mode": "form",
				"message": "确认执行 %s？\n参数: %s\n该操作不可撤销或影响运行中的进程。" % [tool, JSON.stringify(args).left(500)],
				"requestedSchema": {
					"type": "object",
					"properties": {"approve": {"type": "boolean", "title": "确认执行", "default": false}},
					"required": ["approve"],
				},
			},
		}},
		"requestState": _make_request_state(tool, args),
	}}


static func _client_supports_elicitation(ctx: Dictionary) -> bool:
	var caps: Dictionary = ctx.get("client_caps", {})
	return caps.has("elicitation")


## 校验重试请求里的确认结果: accept → accepted, decline/cancel → declined, 其余返回空(继续问)。
func _read_approval(tool: String, args: Dictionary, params: Dictionary) -> String:
	var responses: Variant = params.get("inputResponses", null)
	if not (responses is Dictionary):
		return ""
	if not _verify_request_state(tool, args, str(params.get("requestState", ""))):
		# 状态串过期或被改动: 不采信, 重新问一次(规范允许重复回 input_required)。
		return ""
	var entry: Variant = (responses as Dictionary).get("confirm", null)
	if not (entry is Dictionary):
		return ""
	var action := str((entry as Dictionary).get("action", ""))
	if action == "decline" or action == "cancel":
		return "declined"
	if action != "accept":
		return ""
	var content: Variant = (entry as Dictionary).get("content", {})
	return "accepted" if content is Dictionary and bool((content as Dictionary).get("approve", false)) else "declined"


## requestState: 只证明"这次确认对应这条请求、且没过期"。用 HMAC 保护, 防客户端改写参数。
func _make_request_state(tool: String, args: Dictionary) -> String:
	var payload := {
		"tool": tool,
		"digest": _args_digest(tool, args),
		"exp": Time.get_unix_time_from_system() + REQUEST_STATE_TTL_MS / 1000.0,
	}
	var body := Marshalls.utf8_to_base64(JSON.stringify(payload))
	return "%s.%s" % [body, _sign(body)]


func _verify_request_state(tool: String, args: Dictionary, state: String) -> bool:
	var parts := state.split(".", false, 1)
	if parts.size() != 2 or parts[1] != _sign(parts[0]):
		return false
	var parsed: Variant = JSON.parse_string(Marshalls.base64_to_utf8(parts[0]))
	if not (parsed is Dictionary):
		return false
	var p: Dictionary = parsed
	if str(p.get("tool", "")) != tool or str(p.get("digest", "")) != _args_digest(tool, args):
		return false
	return float(p.get("exp", 0)) >= Time.get_unix_time_from_system()


func _sign(body: String) -> String:
	var key := str(ProjectSettings.get_setting(SETTING_TOKEN, "devframework"))
	if key.is_empty():
		key = "devframework"
	var crypto := Crypto.new()
	return crypto.hmac_digest(HashingContext.HASH_SHA256, key.to_utf8_buffer(), body.to_utf8_buffer()).hex_encode()


func _args_digest(tool: String, args: Dictionary) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update((tool + JSON.stringify(args, "", true)).to_utf8_buffer())
	return ctx.finish().hex_encode()


# ======= 编辑器忙碌闸门 =======
## 编辑器重扫资源/导入期间改场景会得到"改了但没生效"的假成功, 也可能让命令排队到超时。
## 在派发**之前**就拒绝, 并给出一条可执行的恢复路径。
func _busy_gate(tool_name: String) -> Dictionary:
	if _mode != MODE_EDITOR or MCPToolMeta.is_read_only(tool_name):
		return {}
	# 编辑器引用只在 MCPEditorEnv 里(它不进导出包解析图), 这里只取判定结果。
	var env: Variant = _mod("MCPEditorEnv")
	if env == null or not (env is GDScript) or not (env as GDScript).has_script_method("busy_reason"):
		return {}
	var why := str(env.busy_reason())
	if why.is_empty():
		return {}
	return MCPResult.err_transient(
		"%s, 此刻执行 %s 可能改到一半或排队到超时(EDITOR_BUSY)。" % [why, tool_name],
		"等重扫结束再重试; 只读工具现在仍可用。")


# ======= resources: 静态文档 + 活资源(模板展开) =======

func _rpc_resources_read(req_id: Variant, params: Dictionary) -> Dictionary:
	var uri := str(params.get("uri", ""))
	var contents: Array = await _read_resource(uri)
	if contents.is_empty():
		# SEP-2164: 资源不存在用 -32602(不再自造 -32002)。
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Resource not found: %s" % uri)
	return {"jsonrpc": "2.0", "id": req_id, "result": _cacheable({"contents": contents})}


## 资源读取的唯一入口: godot:// 走活数据(转调对应工具), 其余交给文档域(含 skill://)。
func _read_resource(uri: String) -> Array:
	if uri.begins_with("godot://"):
		var text: String = await _read_live_resource(uri)
		return [] if text.is_empty() else [{"uri": uri, "mimeType": "text/plain", "text": text}]
	var docs: Variant = _docs_domain()
	if docs == null:
		return []
	var res: Variant = docs.read(uri)
	if not (res is Dictionary):
		return []
	var out: Variant = (res as Dictionary).get("contents", [])
	return out if out is Array else []


## 活资源表: 每条都是"某个已有工具的一次调用"。不复制业务逻辑, 只声明 URI 形状。
const LIVE_RESOURCES := [
	{"prefix": "godot://project/info", "tool": "get_project_info", "arg": "", "convert": "none"},
	{"prefix": "godot://editor/activity", "tool": "get_editor_activity", "arg": "", "convert": "none"},
	{"prefix": "godot://scene/tree/", "tool": "get_scene_tree", "arg": "max_depth", "convert": "int"},
	{"prefix": "godot://node/", "tool": "get_node_info", "arg": "path", "convert": "text"},
	{"prefix": "godot://script/", "tool": "read_file", "arg": "path", "convert": "res"},
	{"prefix": "godot://log/errors", "tool": "get_logs", "arg": "", "convert": "none", "extra": {"process": "editor", "kind": "error", "max": 50}},
]


func _read_live_resource(uri: String) -> String:
	for row in LIVE_RESOURCES:
		var prefix := str(row["prefix"])
		if not uri.begins_with(prefix):
			continue
		var tail := uri.substr(prefix.length()).uri_decode()
		var args: Dictionary = (row.get("extra", {}) as Dictionary).duplicate()
		var arg := str(row["arg"])
		if not arg.is_empty():
			match str(row["convert"]):
				"int":
					args[arg] = tail.to_int()
				"res":
					args[arg] = "res://" + tail
				_:
					args[arg] = tail
		var tool := str(row["tool"])
		if not _tool_handlers.has(tool):
			return ""
		var result: Dictionary = await _safe_call_handler(_tool_handlers[tool], args)
		return str(result.get("text", ""))
	return ""


# ======= prompts / completion / skills =======

func _prompts_domain() -> Variant:
	return _mod("MCPPrompts")


func _rpc_prompts_get(req_id: Variant, params: Dictionary) -> Dictionary:
	var name := str(params.get("name", ""))
	var args: Variant = params.get("arguments", {})
	var got: Variant = _prompts_domain().prompt(name, args if args is Dictionary else {})
	if not (got is Dictionary) or (got as Dictionary).is_empty():
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Unknown prompt: %s" % name)
	return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(got)}


## completion/complete: 参数补全。prompt 参数走 prompts 模块, 资源 URI 走文档清单。
func _rpc_complete(req_id: Variant, params: Dictionary) -> Dictionary:
	var refobj: Dictionary = params.get("ref", {}) if params.get("ref") is Dictionary else {}
	var argument: Dictionary = params.get("argument", {}) if params.get("argument") is Dictionary else {}
	var arg_name := str(argument.get("name", ""))
	var value := str(argument.get("value", ""))
	var values: Array = []
	match str(refobj.get("type", "")):
		"ref/prompt":
			values = _prompts_domain().complete(arg_name, value)
		"ref/resource":
			var docs: Variant = _docs_domain()
			var uris: Array = [] if docs == null else docs.uris()
			for u in uris:
				if value.is_empty() or str(u).contains(value):
					values.append(u)
	var out := {"completion": {"values": values.slice(0, 100), "total": values.size(), "hasMore": values.size() > 100}}
	return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(out)}


func _rpc_skills_get(req_id: Variant, params: Dictionary) -> Dictionary:
	var docs: Variant = _docs_domain()
	var entry: Variant = null if docs == null else docs.skill_entry(str(params.get("uri", "")))
	if not (entry is Dictionary) or (entry as Dictionary).is_empty():
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Unknown skill: %s" % str(params.get("uri", "")))
	return {"jsonrpc": "2.0", "id": req_id, "result": _cacheable({"skill": entry})}


# ======= tasks 扩展(长任务的标准入口, 底层仍是 job_*) =======

## tasks/get|update|cancel → 直接转调 job_* 工具, 不另建一套任务存储。
## 客户端没声明 tasks 扩展时这些方法照样可用(只是没人会调), 不会退化成第二条长任务路径。
func _rpc_tasks(req_id: Variant, params: Dictionary, tool: String) -> Dictionary:
	var task_id := str(params.get("taskId", params.get("task_id", ""))).strip_edges()
	if task_id.is_empty():
		return _jsonrpc_error(req_id, ERR_INVALID_PARAMS, "Invalid params: taskId 必填")
	if not _tool_handlers.has(tool):
		return _jsonrpc_error(req_id, ERR_METHOD_NOT_FOUND, "%s 不可用: 当前进程没有 job 支持" % tool)
	var args := {"job_id": task_id}
	if tool == "job_wait":
		args["wait_sec"] = 0
	var raw: Dictionary = await _call_tool_inline(tool, args)
	var snap: Dictionary = raw.get("structuredContent", {}) if raw.get("structuredContent") is Dictionary else {}
	# 取消是即时语义: job_cancel 只表示"已请求取消", 任务可能在下一个检查点才停, 故独立映射。
	if tool == "job_cancel" and not bool(raw.get("is_error", false)):
		return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result({
			"taskId": task_id, "status": "cancelled", "ttlMs": LIST_TTL_MS,
			"pollIntervalMs": 2000, "statusMessage": str(raw.get("text", "")).left(2000)})}
	var status := "working"
	if bool(raw.get("is_error", false)):
		status = "failed"
	elif not bool(snap.get("running", true)):
		status = "completed"
	var task := {
		"taskId": task_id,
		"status": status,
		"ttlMs": LIST_TTL_MS,
		"pollIntervalMs": 2000,
		"statusMessage": str(raw.get("text", "")).left(2000),
	}
	if status == "completed":
		task["result"] = {"content": raw.get("content", []), "structuredContent": snap}
	elif status == "failed":
		task["error"] = {"code": -32603, "message": str(raw.get("text", "")).left(2000)}
	return {"jsonrpc": "2.0", "id": req_id, "result": _complete_result(task)}


## 进程内转调一次工具(不经 HTTP/路由), 供 tasks 与资源模板共用。
func _call_tool_inline(tool: String, args: Dictionary) -> Dictionary:
	if not _tool_handlers.has(tool):
		return {}
	var result: Dictionary = await _safe_call_handler(_tool_handlers[tool], args)
	return MCPFormat.enforce_output_cap(tool, result, _output_cap())


## ======= 多实例: tools/list 整形与路由 =======
## 这三处(本节 + _hub_tools_for_list / _resolve_route / _serve_hub_path)的**唯一**前置条件是
##   · 编辑器进程        → _hub 非 null, 多实例全功能可用;
##   · F5 游戏进程       → _hub 为 null(走调试线分支, 不开端口), 不注入、不路由;
##   · 导出包/独立运行   → _hub 为 null(见 _start_runtime_server), 同上;

## tools/list 的出口整形：交给路由层（每个工具多一个可选 `instance` 参数）。
func _hub_tools_for_list() -> Array:
	return _router().tools_for_list(_tool_defs)


## 路由模块的唯一入口（懒创建：它要回指本服务器）。
func _router():
	if _router_obj == null:
		_router_obj = MCPRouter.new(self)
	return _router_obj


## 运行时（游戏进程）模块的唯一入口（懒创建：它要回指本服务器）。
func _runtime():
	if _runtime_obj == null:
		_runtime_obj = MCPRuntime.new(self)
	return _runtime_obj


## 传输层模块的唯一入口（懒创建）。
func _transport():
	if _transport_obj == null:
		_transport_obj = MCPTransport.new(self)
	return _transport_obj


## 本服务器是否跑在编辑器进程（常量不在实例上，模块需要这个判据）。
func is_editor_mode() -> bool:
	return _mode == MODE_EDITOR


## 解析本条 tools/call 该由谁执行（优先级与失败策略见 MCPRouter）。
func _resolve_route(tool_name: String, args: Dictionary) -> Dictionary:
	return _router().resolve_route(tool_name, args)


## 转发一条 tools/call 到目标实例，返回可直接回给客户端的 JSON-RPC 响应。
func _forward_call(req: Dictionary, req_id: Variant, tool_name: String, route: Dictionary) -> Dictionary:
	return await _router().forward(req, req_id, tool_name, route, _PROXY_RESPONSE_MARGIN_MS)


## ======= 多实例: /hub/* 内部端点 =======

## 实例间内部端点。只有中枢应答; 成员收到时回 404 并说明原因(便于诊断"客户端配错了端口")。
## 本机任何进程塞一个好端口就能把后续的工具调用导向自己 —— 在有 token 的部署里必须同样受管。
func _serve_hub_path(method: String, path: String, headers: Dictionary, body: PackedByteArray, stream) -> void:
	var token: String = ProjectSettings.get_setting(SETTING_TOKEN, "")
	if not token.is_empty():
		if str(headers.get("authorization", "")) != "Bearer " + token:
			_http.send_response(stream, 401, _cors_headers(headers), "{\"ok\":false,\"error\":\"Unauthorized\"}")
			return
	if _hub == null or not bool(_hub.hub_mode):
		_http.send_response(stream, 404, _cors_headers(headers),
			"{\"ok\":false,\"error\":\"本实例不是中枢(hub_mode=false); /hub/* 端点只在中枢上可用。若你在配置里写死了端口, 请改成中枢所在实例。\"}")
		return
	var rpc_body := {}
	if not body.is_empty():
		var parsed: Variant = JSON.parse_string(body.get_string_from_utf8())
		if parsed is Dictionary:
			rpc_body = parsed
	var res: Dictionary = _hub.handle(method, path, rpc_body)
	_http.send_response(stream, int(res.get("status", 500)), _cors_headers(headers), JSON.stringify(res.get("body", {})))


## HTTP 层直接回 JSON-RPC 错误的**唯一出口**。
## 协议边界必须单一收口(必须经 MCPFormat.json_safe), 否则往 json_safe 加规则时会整类漏掉。
## 本函数直接发出 HTTP 响应, 服务于"还没进 JSON-RPC 就必须拒绝"的场景(方法/鉴权/版本)。
func _send_rpc_error(stream, status: int, req_headers: Dictionary, req_id: Variant, code: int, message: String, data: Dictionary = {}, extra_headers: Dictionary = {}) -> void:
	var hdrs := _cors_headers(req_headers)
	for k in extra_headers:
		hdrs[k] = extra_headers[k]
	# data 仅在非空时才出现。规范原文是"客户端需要结构化信息时放在 data"。
	var err_obj := {"code": code, "message": message}
	if not data.is_empty():
		err_obj["data"] = data
	_http.send_response(stream, status, hdrs, MCPFormat.json_safe(JSON.stringify({
		"jsonrpc": "2.0", "id": req_id, "error": err_obj,
	})))


## 给 tools/call 的结果盖上"本次在哪个项目执行"的章。
func _stamp_target(result: Dictionary) -> Dictionary:
	if _hub == null:
		return result
	return _router().stamp(result, str(_hub.own_instance_id), str(_hub.own_project_path),
			"hub" if bool(_hub.hub_mode) else "member")


## 安全执行工具 handler: 比对执行前后的错误缓冲, 把运行期错误转成结构化诊断附加到结果。
## GDScript 无 try/catch, handler 内的硬错误仍会使 await 协程中止, 这一点拦不住。
func _safe_call_handler(handler: Callable, arguments: Dictionary) -> Dictionary:
	var err_before: int = _logger.get_error_cursor() if _logger else 0
	var result: Variant = await handler.call(arguments)
	if not (result is Dictionary):
		return {}
	if _logger and _logger.get_error_count() > err_before:
		var outcome := _collect_runtime_error(err_before)
		# 全部命中忽略模式(如 UID 缓存重建期的噪音)时不附加诊断: 模式表与判定都在 MCPDevTools
		# (含编辑器引用, 导出包不加载) —— 只在编辑器构建里做忽略判定, 否则直接附加诊断。
		if _is_editor_build():
			var dev_tools: Variant = _mod("MCPDevTools")
			if dev_tools.is_all_ignored(outcome, dev_tools.get_ignored_error_patterns()):
				return result
		var base: Dictionary = result
		var new_text := str(base.get("text", "")) + "\n[警告] 执行过程中捕获运行期错误:\n%s" % outcome
		base["text"] = new_text
		# 同步更新 MCP 标准 content 数组, 保证官方 SDK 客户端也能看到诊断信息
		if base.get("content") is Array and not base["content"].is_empty() and base["content"][0] is Dictionary:
			base["content"][0]["text"] = new_text
	return result


## 自 err_before 起最新的运行期错误条目, 组成诊断文本。
func _collect_runtime_error(err_before: int) -> String:
	if _logger == null:
		return "(无诊断数据)"
	var taken: Dictionary = _logger.take_errors_since(err_before)
	var entries: Array = taken.get("entries", [])
	if entries.is_empty():
		return "(无诊断数据)"
	var e: Dictionary = entries[entries.size() - 1]
	var msg := str(e.get("message", ""))
	var f := str(e.get("file", ""))
	var ln := str(e.get("line", ""))
	var fn := str(e.get("function", ""))
	return "%s  (%s:%s %s)" % [msg, f, ln, fn]


## 实时读统一输出上限(设置改动免重启生效)。截断实现在 MCPFormat。
func _output_cap() -> int:
	return int(ProjectSettings.get_setting(SETTING_MAX_OUTPUT_CHARS, DEFAULT_MAX_OUTPUT_CHARS))


## 记录工具调用结果到 MCP 日志。成功路径默认不打, 由 log_tool_results 开关。
func _log_tool_result(tool_name: String, result: Dictionary) -> void:
	var text: String = str(result.get("text", ""))
	var is_err: bool = result.get("is_error", false)
	if is_err:
		# 用 error 级别而非 log: LogTool 的 ERROR 不受 enabled 开关与 tag 忽略影响,
		# 否则关掉 MCP 日志后工具错误会被一并吞掉。
		LogTool.error("MCP", "[%s] %s 错误: %s" % [_mode, tool_name, text.left(400)])
		return
	if not ProjectSettings.get_setting(SETTING_LOG_TOOL_RESULTS, false):
		return
	# 打全文还是打结构摘要(顶层键 + 数组/字典计数)只按**长度**判, 不按工具名维护名单。
	const SUMMARY_THRESHOLD := 600
	const INLINE_LIMIT := 400
	var head := "[%s] %s 返回: " % [_mode, tool_name]
	if text.length() > SUMMARY_THRESHOLD:
		var summary := ""
		var t := text.strip_edges()
		if t.begins_with("{") or t.begins_with("["):
			var parsed: Variant = JSON.parse_string(t)
			if parsed is Dictionary:
				for key in parsed.keys():
					var v = parsed[key]
					var vdesc: String = str(v)
					if v is Array:
						vdesc = "Array[%d]" % v.size()
					elif v is Dictionary:
						vdesc = "Dict{%d}" % v.size()
					summary += "%s=%s " % [key, vdesc]
		if summary.is_empty():
			summary = t.left(200)
		LogTool.log("MCP", "%s%s" % [head, summary])
	else:
		LogTool.log("MCP", "%s%s" % [head, text.left(INLINE_LIMIT)])


## ======= 结果封装(薄转发, 实现在 MCPResult) =======
## 分类常量请写 MCPResult.CAT_*。


func _wrap(text: String, is_error: bool, extra: Dictionary = {}, content_text: String = "") -> Dictionary:
	return MCPResult.make(text, is_error, extra, content_text)


func _ok(text: String) -> Dictionary:
	return MCPResult.ok(text)


func _fail(text: String) -> Dictionary:
	return MCPResult.fail(text)


func _ok_json(data: Dictionary) -> Dictionary:
	return MCPResult.ok_json(data)


## 语义化错误封装: retryable 由类别固化, 调用方只负责给出恢复动作。
## 故意不转发 CAT_STALE_CODE: 它唯一的用法在新鲜度守卫里, 不摆没人调用的空壳。
func _err_validation(text: String, recovery: String) -> Dictionary:
	return MCPResult.err_validation(text, recovery)


func _err_transient(text: String, recovery: String) -> Dictionary:
	return MCPResult.err_transient(text, recovery)


func _err_game_stopped(text: String, recovery: String) -> Dictionary:
	return MCPResult.err_game_stopped(text, recovery)


func _err_game_breaked(text: String, recovery: String = "") -> Dictionary:
	return MCPResult.err_game_breaked(text, recovery)


## 乐观并发冲突: 目标在你读取之后变了(if_match/基线不成立)。调用方正确的动作是"重新读一次再合并"。
func _err_conflict(text: String, recovery: String, facts: Dictionary = {}) -> Dictionary:
	return MCPResult.err_conflict(text, recovery, facts)


func _err_internal(text: String, recovery: String = "") -> Dictionary:
	return MCPResult.err_internal(text, recovery)


## 底层结构化错误封装。category 取值见 MCPResult.CAT_*; retryable 由语义化封装固化。
func _err(text: String, category: String, retryable: bool, recovery: String) -> Dictionary:
	return MCPResult.err(text, category, retryable, recovery)


## ======= 统一入参读取: 一律走 VariantTool =======
## 需要值级转换时用 as_*(或 infer / coerce)。规则与坑位说明的唯一事实来源是 VariantTool 顶部。
## 两处合法的裸读(不要当漂移收掉): 约定而非守卫 —— 契约自检只校验 VariantTool 的写法。


## 编辑器模式且游戏调试线活跃(指向游戏进程的数据/操作要走代理)。
func _has_game_session() -> bool:
	return _runtime()._has_game_session()


## 读必填的 process 参数(editor|game), 非法值落到空串, 由调用方报错。
func _require_process(args: Dictionary) -> String:
	var p := VariantTool.get_string(args, "process")
	return p if p == "editor" or p == "game" else ""


## 记录"脚本新鲜度基准"的当前时刻(见 MCPScriptSync.guard_eval)。
func _mark_script_baseline(reason: String) -> void:
	_runtime().mark_script_baseline(reason)


## 编辑器进程: 把截图请求交给运行时模块(它决定就地拍还是转去游戏)。
func _call_take_screenshot(args: Dictionary) -> Dictionary:
	return await _runtime().call_take_screenshot(args)


## ======= 运行时工具(游戏进程内原生执行) =======

## 非编辑器(导出包/独立运行)进程的工具注册: 共享域 + 游戏操作宿主工具。
func _register_runtime_domains() -> void:
	_reset_tools()
	_register_shared_domains()
	_register_game_play_tools()
	_register_providers()
	_audit_tools()


## 注册"游戏操作宿主工具"(截图 / UI 交互 / 日志 / 用例 / eval)。三个调用场景:
##   · 编辑器进程: _register_editor_tools 追加在编辑工具之后;
##   · 开发期游戏进程(F5): _ready 里注册(供调试线 eval_code 用);
##   · 导出/独立运行: _register_runtime_domains 里注册。
func _register_game_play_tools() -> void:
	# 仅首次进入时清空: 编辑器进程已由 _register_editor_tools 注册过编辑/项目工具,
	# 这里只能追加, reset 会清掉前面分组的注册。
	if _tool_handlers.is_empty():
		_reset_tools()
	# 绑定日志捕获器: get_logs / clear_logs 复用 MCPLogTools 的底层件。server 侧用的是
	# preload 实例, 故必须绑这个对象而非 _mod 出的那份。
	MCPLogTools.bind_logger(_logger)
	# eval ctx provider: eval_code(process=game) 经 MCPDevTools.eval_code 取运行上下文。
	if _bind_domain("MCPDevTools", "set_eval_ctx_provider"):
		_mod("MCPDevTools").set_eval_ctx_provider(_eval_ctx_provider)
	# 输入模拟域(先查后点 + 等待条件): 整域一张表, 注册顺序即工具表顺序。
	if _bind_domain("MCPSimulateTools", "tools"):
		for t in _mod("MCPSimulateTools").tools():
			_register_game_play_tool(t["name"], t["desc"], t["schema"], t["handler"])

	# take_screenshot 的 name/desc/schema 由 MCPScreenshotTools.spec() 单副本提供。
	if _bind_domain("MCPScreenshotTools", "spec"):
		var _shot_spec: Variant = _mod("MCPScreenshotTools").spec()
		_register_game_play_tool(_shot_spec["name"],
			_shot_spec["desc"],
			_shot_spec["schema"],
			_runtime_take_screenshot,
			_call_take_screenshot)

	# eval_code: 统一入口, process 必填。编辑器进程里 editor=本进程、game=转发; 运行时只有 game。
	_register_game_play_tool("eval_code",
		"执行一段 GDScript(方法体, 缩进由服务器处理; 可 return, 支持 await)。process 必填: editor=编辑器进程; game=游戏进程(需游戏在跑)。**【副作用】执行任意代码, 不可自动重试; 纯观测优先用专用只读工具。** 节点路径用 /root/...。改过 .gd 后 game 侧可能报 stale_code。详见 resources: devframework://docs/eval_code",
		MCPToolContract.eval_code_schema(),
		_call_eval_code_local,
		_call_eval_code_routed)

	# 会话域(用例/job/性能/日志): 同一张表在两个进程都注册, 进程差异收在域内。
	# 两个进程都用同一个 handler, 不能留空让宿主套上"转发到游戏"的默认包装。
	if _bind_domain("MCPSessionTools", "tools"):
		for t in _mod("MCPSessionTools").tools():
			_register_game_play_tool(t["name"], t["desc"], t["schema"], t["handler"], t["handler"])
	# 游戏进程只走本函数(编辑器走 start_editor), 域不绑就会在 _runtime_provider.call() 上空调用崩溃。
	# 必须在 _reset_tools() 之后: 它清 _mod_cache, 重编译出的域实例会丢掉静态 bind。
	_bind_domains()

## ======= 运行时: 游戏进程用例(依赖项目单例 / 场景树 / 真实时间轴) =======

## 运行中的测试标志: run_tests(process=game) 执行期间为 true, 供 _call_runtime_tool_async 判断。
var _game_tests_running := false


## 运行时: 捕获游戏视口真实截图(文件名自动生成)
func _runtime_take_screenshot(args: Dictionary) -> Dictionary:
	var filename := ScreenshotTool.make_filename("mcp")
	var dir_path := "user://mcp_screenshots"
	var viewport := get_viewport()
	if viewport == null:
		return _fail("无法获取游戏视口")
	# 统一走 ScreenshotTool: 取图 -> 颜色处理(auto) -> 缩放 -> 保存。
	var shot_opts := {
		"path": "%s/%s" % [dir_path, filename],
		"max_width": VariantTool.get_int(args, "max_width", ScreenshotTool.DEFAULT_MAX_WIDTH),
		"capture_type": "game",
	}
	shot_opts.merge(_mod("MCPScreenshotTools").color_opts(args))
	var shot: Dictionary = await ScreenshotTool.capture(viewport, shot_opts)
	if not shot.get("ok", false):
		return _fail(str(shot.get("error", "截图失败")))
	var img_w := int(shot.get("width", 0))
	var img_h := int(shot.get("height", 0))
	var result: Dictionary = {
		"path": shot.get("path", ""),
		"res_path": shot.get("res_path", ""),
		"width": img_w,
		"height": img_h,
		"bytes": int(shot.get("bytes", 0)),
		"capture_type": "game",
		"color_mode": str(shot.get("color_mode", "")),
	}
	# 直接把像素放进 content: 只回路径时调用方还得再读一次图才看得见画面。
	return _mod("MCPResult").attach_image(_ok_json(result), str(shot.get("path", "")))


## ======= 编辑器模式的运行时工具转发(经 EngineDebugger 调试线) =======

## 编辑器进程: 解除游戏断点暂停(等效编辑器的 Continue 按钮)。
func _call_debug_continue(_args: Dictionary) -> Dictionary:
	if not _has_game_session():
		return _fail("没有运行中的游戏, 无需继续")
	if not debugger_plugin.is_breaked():
		return _ok("游戏当前未处于断点暂停状态, 无需继续")
	if debugger_plugin.debug_continue():
		_game_breaked = false
		return _ok("已让游戏继续运行(解除断点暂停)")
	return _err_internal("无法解除断点暂停", "尝试 game_control(action=stop) 后 game_control(action=start) 重启")


## 读游戏调用单次等待上限并裁剪边界(实时读取, 改设置无需重启)。
func _game_call_timeout_ms() -> int:
	return clampi(int(ProjectSettings.get_setting(SETTING_GAME_CALL_TIMEOUT_MS, DEFAULT_GAME_CALL_TIMEOUT_MS)), 2000, 600000)


## 转发工具调用到游戏进程(经 EngineDebugger 调试线)。仅编辑器模式。
func _call_runtime_proxy(tool_name: String, args: Dictionary) -> Dictionary:
	if debugger_plugin == null or not debugger_plugin.has_active_session():
		return _err_game_stopped(_with_game_error("游戏未运行。请先使用 game_control(action=start) 启动游戏"),
			"调用 game_control(action=start) 启动游戏, 等待调试线就绪后重试")
	if _game_breaked and tool_name == "get_logs" and not _game_error_digest.is_empty() \
			and VariantTool.get_string(args, "kind", "log") == "error":
		# 断点期间主循环停摆, 请求式 get_logs 收不到响应: 直接给推上来的错误副本。
		return MCPResult.ok_json({count = _game_error_digest.size(), errors = _game_error_digest,
			source = "game_digest"})
	if _game_breaked and not _BREAK_SAFE_TOOLS.has(tool_name):
		# 断点暂停: 依赖主循环的工具必然挂起; get_logs/clear_logs(process=game) 仍可用。
		var diagnose := await _fetch_recent_game_error(tool_name)
		if diagnose != "":
			return _err_game_breaked("游戏被断点暂停, 工具 %s 需要主循环无法执行。\n已自动读取错误:\n%s\n\n修正脚本后 game_control(action=continue) 继续, 或 game_control(action=stop) 重启。" %
				[tool_name, diagnose])
		return _err_game_breaked("游戏被断点暂停, 工具 %s 需要主循环无法执行。\n错误缓冲无内容(可能是手动断点)。get_logs(process=game,kind=error)复核后 game_control(action=continue), 或 game_control(action=stop) 重启。" %
			tool_name, "get_logs(process=game,kind=error)复核后game_control(action=continue); 或game_control(action=stop)修复重启")
	if not _game_ready:
		# 启动期编译错误会让桥接永远不 ready, 那时只能靠编辑器侧的编译失败记录说明原因。
		if _describe_game_error() != "":
			return _err_validation(_with_game_error("游戏调试线未就绪(启动期大概率有脚本错误)。"),
				"修正上方脚本错误后 game_control(action=stop), 再 game_control(action=start) 重启")
		return _err_transient("游戏调试线尚未就绪", "等待游戏启动完成(可稍后重试, 或 game_control(action=start) 重启)")
	var req_id := _next_req_id
	_next_req_id += 1
	_pending[req_id] = null
	debugger_plugin.send_call(req_id, tool_name, args)
	# 轮询等待游戏响应。会话断开时 _on_session_stopped 会填充失败结果。
	var timeout_ms := _game_call_timeout_ms() + _PROXY_RESPONSE_MARGIN_MS
	var deadline := Time.get_ticks_msec() + timeout_ms
	while Time.get_ticks_msec() < deadline:
		if _pending.has(req_id) and _pending[req_id] != null:
			var result: Dictionary = _pending[req_id]
			_pending.erase(req_id)
			return _normalize_wire_result(result, tool_name)
		if not debugger_plugin.has_active_session():
			_pending.erase(req_id)
			return _err_game_stopped("游戏进程已停止/崩溃(工具 %s 请求被取消)。先 game_control(action=start) 重启。" % tool_name,
				"game_control(action=start)重启后重试")
		await get_tree().process_frame
	if _pending.has(req_id):
		_pending.erase(req_id)
	# 超时主因: eval 触发运行期错误致协程中止未回发, 或死循环。自动回查错误缓冲拼进响应。
	var diagnose := await _fetch_recent_game_error(tool_name)
	var secs := "%.1f" % (timeout_ms / 1000.0)
	if diagnose != "":
		# 原样重发必然再超时一次, 故 is_retryable=false。
		return _err_validation("游戏进程响应超时(%ss), 工具: %s。已发现运行期脚本错误:\n%s\n\n修正代码后重试; 若无疑错误仍超时再考虑死循环。" %
			[secs, tool_name, diagnose],
			"修正上方脚本错误后重试; 仍超时则 game_control(action=stop) 后 game_control(action=start) 重启")
	return _err("游戏进程响应超时(%ss), 工具: %s。错误缓冲无脚本错误, 可能是死循环/卡死或无响应。" % [secs, tool_name],
		MCPResult.CAT_TRANSIENT, true, "查 eval_code(process=game) 是否死循环; 必要时 game_control(action=stop) 后 game_control(action=start) 重启")


## 超时诊断: 回查游戏错误缓冲, 返回最近一条脚本错误描述(无则返回 "")。
func _fetch_recent_game_error(tool_name: String) -> String:
	# 断点暂停时主循环停着, 下面的调试线请求不会被处理 —— 先用推上来的错误副本。
	var pushed := _describe_game_error()
	if pushed != "":
		return pushed
	# 用内部 req_id 再发一次 get_logs(process=game, kind=error), 短超时避免二次挂起。
	var req_id := _next_req_id
	_next_req_id += 1
	_pending[req_id] = null
	if not debugger_plugin.send_call(req_id, "get_logs", {"process": "game", "kind": "error"}):
		return ""
	var deadline := Time.get_ticks_msec() + mini(5000, _game_call_timeout_ms())
	while Time.get_ticks_msec() < deadline:
		if _pending.has(req_id) and _pending[req_id] != null:
			var result: Dictionary = _pending[req_id]
			_pending.erase(req_id)
			if not result.get("is_error", false):
				var text := str(result.get("text", ""))
				var parsed: Variant = JSON.parse_string(text)
				if parsed is Dictionary:
					var entries: Array = parsed.get("errors", [])
					if not entries.is_empty():
						var e: Dictionary = entries[entries.size() - 1]
						var msg := str(e.get("message", ""))
						var f := str(e.get("file", ""))
						var ln := str(e.get("line", ""))
						var fn := str(e.get("function", ""))
						return "  错误: %s\n  位置: %s:%s (函数: %s)" % [msg, f, ln, fn]
			return ""
		if not debugger_plugin.has_active_session():
			_pending.erase(req_id)
			return ""
		await get_tree().process_frame
	if _pending.has(req_id):
		_pending.erase(req_id)
	return ""


## 给诊断文本补上"已捕获的错误"(没有则不追加)。三类提示共用同一份措辞。
func _with_game_error(text: String) -> String:
	var detail := _describe_game_error()
	return text + ("\n已捕获的错误:\n" + detail if detail != "" else "")


## 最近一条游戏进程错误的描述(没有则返回 ""): 优先用游戏实时推送的副本;
## 启动期编译错误来不及推, 回落到编辑器侧"脚本仍编译不出来"的记录。
func _describe_game_error() -> String:
	if not _game_error_digest.is_empty():
		var e: Dictionary = _game_error_digest[_game_error_digest.size() - 1]
		var file := str(e.get("file", ""))
		if file.is_empty():
			return "  错误: " + str(e.get("message", "")).strip_edges()
		return "  错误: %s\n  位置: %s:%s (函数: %s)" % [
			str(e.get("message", "")).strip_edges(), file,
			str(e.get("line", "?")), str(e.get("function", "?"))]
	return _editor_side_compile_error()


## 编辑器日志里最近一条"脚本当前仍编译不出来"的解析错误。
## 以"现在还能不能编译"为准, 避免把早已修好的旧错误翻出来。
func _editor_side_compile_error() -> String:
	if _logger == null:
		return ""
	var entries: Array = _logger.take_errors_since(0).get("entries", [])
	for i in range(entries.size() - 1, -1, -1):
		var e: Dictionary = entries[i]
		var msg := str(e.get("message", ""))
		if not (msg.begins_with("Parse Error") or msg.contains("Parser Error") or msg.contains("Failed to load script")):
			continue
		var path := str(e.get("file", ""))
		if path.begins_with("res://") and _script_still_broken(path):
			return "  错误: %s\n  位置: %s:%s" % [msg, path, str(e.get("line", "?"))]
	return ""


## 该脚本现在是否仍编译失败(坏脚本实例化不出来)。
func _script_still_broken(path: String) -> bool:
	var res := ResourceLoader.load(path)
	return res == null or (res is Script and not (res as Script).can_instantiate())


## 归一化来自游戏的 wire 结果, 保留结构化错误元数据供 AI 决策。
func _normalize_wire_result(result: Dictionary, _tool_name: String) -> Dictionary:
	var text: String = str(result.get("text", ""))
	if text.is_empty() and result.get("content") is Array:
		var c: Array = result["content"]
		if not c.is_empty() and c[0] is Dictionary:
			text = str(c[0].get("text", ""))
	var is_err: bool = bool(result.get("is_error", false))
	if result.has("isError"):
		is_err = bool(result.get("isError", is_err))
	var extra := {}
	if result.get("structuredContent") is Dictionary:
		extra["structuredContent"] = result.get("structuredContent")
	if result.get("error_category", "") != "":
		extra["error_category"] = result.get("error_category")
		extra["is_retryable"] = bool(result.get("is_retryable", false))
		extra["recovery"] = str(result.get("recovery", ""))
	# 保留来源侧的 content[].text(错误响应里是 _err 拼的结构化 JSON), 只归一化其余字段。
	var content_text := text
	var extra_blocks: Array = []
	if result.get("content") is Array:
		var c: Array = result["content"]
		if not c.is_empty() and c[0] is Dictionary:
			content_text = str(c[0].get("text", text))
		# 保留文本以外的内容块(截图/预览的 image): 只重建 content[0] 会把刚拍好的像素
		# 丢在转发路上。
		for i in range(1, c.size()):
			if c[i] is Dictionary and str(c[i].get("type", "")) != "text":
				extra_blocks.append(c[i])
	var wrapped := _wrap(text, is_err, extra, content_text)
	if not extra_blocks.is_empty():
		var out_content: Array = wrapped.get("content", [])
		out_content.append_array(extra_blocks)
		wrapped["content"] = out_content
	return wrapped


## eval_code 的 runtime 侧(服务器位于游戏进程内): process 只能是 game。
## **必须 await**: eval 含 await 时会挂起, 漏 await 会把协程句柄当结果返回。
func _call_eval_code_local(args: Dictionary) -> Dictionary:
	if _require_process(args) != "game":
		return _fail("导出运行时没有独立的编辑器进程; eval_code 的 process 只能是 'game'")
	return await _mod("MCPDevTools")._call_eval_code(args)


## eval_code 的 editor 侧: process=editor 就地执行, process=game 经预检 + 调试线转发。
## **必须 await**(同上), 否则客户端报 -32600。
func _call_eval_code_routed(args: Dictionary) -> Dictionary:
	if _require_process(args) == "game":
		return await _call_game_eval_proxy(args)
	return await _mod("MCPDevTools")._call_eval_code(args)


## 编辑器侧 eval_code(process=game) 的转发: 先本地预编译 + 静态检查, 通过后才发到游戏进程。
## 语法错误在编辑器内拦截, 避免污染游戏进程(运行时解析错误可能中断游戏)。
func _call_game_eval_proxy(args: Dictionary) -> Dictionary:
	var precheck: String = _mod("MCPDevTools").precheck_eval_code(VariantTool.get_string(args, "code"), _logger)
	if precheck != "":
		return _err_validation("eval_code(process=game) 被编辑器侧预检拦截: %s" % precheck, "修正代码后重新调用 eval_code(语法错误无法通过重试解决, 需修改代码)")
	# auto_resume: 调用方明确要求时先解除断点暂停再执行(默认不开, 避免掩盖真错误)。
	if VariantTool.get_bool(args, "auto_resume") and _game_breaked:
		var resumed := await _call_debug_continue({})
		if bool(resumed.get("is_error", false)):
			return resumed
	return await _call_runtime_proxy("eval_code", args)
