@tool
extends RefCounted

## ======= 框架运维域(仅编辑器) =======
## 运行游戏、重建工具注册表、构建原生扩展 —— 都是在"操作框架本身", 而不是操作项目内容。
## 注册表生命周期与运行时对象由宿主经 provider 注入, 本域不反向引用 MCPDevServer。**必须带 @tool 且不声明 class_name**。
const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")
const MCPToolContract := preload("res://addons/DEVFramework/MCP/MCPToolContract.gd")

## rebuild: 无参 Callable, 返回 {count:int, fingerprint:String, issues:Array} —— 重建注册表并跑契约自检。
static var _rebuild: Callable = Callable()
## runtime: 无参 Callable, 返回 MCPRuntime 实例(懒创建, 回指宿主)。
static var _runtime_provider: Callable = Callable()


static func bind(rebuild: Callable, runtime: Callable) -> void:
	_rebuild = rebuild
	_runtime_provider = runtime


## 宿主未 bind(域脚本被单独重编译/加载)时给出明确错误, 而不是在空 Callable 上崩。
static func _rt() -> Variant:
	if not _runtime_provider.is_valid():
		return null
	return _runtime_provider.call()


static func tools() -> Array:
	return [
		{
			"name": "control_game",
			"desc": "start=启动; stop=停止(别人需 game_token/force); continue=解除断点暂停。start/stop 会抢占用户调试中的游戏。",
			"schema": {"type": "object", "properties": {
				"action": {"type": "string", "enum": ["start", "stop", "continue"], "description": "启动/停止/解除断点暂停"},
				"scene": {"type": "string", "description": "action=start 可选: 要运行的场景路径"},
				"extra_args": {"type": "string", "description": "start: 直传独立进程参数(无调试线)"},
				"game_token": MCPToolContract.token_arg("start"),
				"actor": MCPToolContract.actor_arg(),
				"force": MCPToolContract.force_arg("停别人的游戏"),
			}, "required": ["action"]},
			"handler": _handle_control_game,
		},
		{
			"name": "refresh_tools",
			"desc": "改 MCP 域脚本后重建工具注册表, 返回工具数与 schema_fingerprint(同值=表没变)。基建脚本改动需 restart_editor。",
			"schema": {"type": "object", "properties": {
				"force": {"type": "boolean", "description": "false=磁盘未变走快路径; true=强制重建+自检"},
			}},
			"handler": _handle_refresh_tools,
		},
		{
			# 原生库不重编不会报任何错: 游戏与测试照跑, 只是跑的是旧 dll。故必须有可调用的构建入口。action=build **必须指定 plugin**(要全部就显式传 all): 全部构建会把没改的插件也重链, 产物时间戳随之变化。
			"name": "build_native",
			"desc": "构建原生扩展。改过 Native 的 C++ 后必须调用, 否则跑旧库且不报错。status 只比时间戳, build 长任务用 job_wait。",
			"schema": {"type": "object", "properties": {
				"action": {"type": "string", "enum": ["status", "build"], "description": "status=只比时间戳; build=执行构建"},
				"restart": {"type": "boolean", "description": "build 时: 完成后自动重载编辑器"},
				# action=build 时必填(由 handler 强制): 不指定就只能"全部构建", 而全部构建会把没改的插件也重链一遍 ——
				# 链接器每次写入新的 PE TimeDateStamp, 于是"代码一行没改, 产物却变了"。需要全部构建时显式传 "all"。
				# 【为什么不写进 required】JSON Schema 的 required 是整条工具的, 无法按 action 分档; 写进去会让 status 也变成必须带 plugin。
				"plugin": {"type": "string", "description": "build 时必填: target 名, 全部传 all"},
				"queue": {"type": "boolean", "description": "build 时: true=排队等长任务(最多 20s)"},
			}, "required": ["action"]},
			"handler": _handle_build_native,
		},
		{
			"name": "export_build",
			"desc": "CLI 导出构建(export_presets.cfg 的 preset 必填)。长任务回 job_id, 用 job_wait 轮询。",
			"schema": {"type": "object", "properties": {
				"preset": {"type": "string", "description": "预设名; 传空则返回可用清单"},
				"output_path": {"type": "string", "description": "产物路径; 省略则用预设里的路径"},
				"debug": {"type": "boolean", "description": "true=debug 导出, 默认 release"},
				"wait_sec": {"type": "number", "minimum": 0, "maximum": 25, "description": "最多阻塞秒数; 默认按客户端是否支持 Tasks 选 0 或 25"},
				"timeout_sec": {"type": "number", "minimum": 0, "description": "子进程硬超时秒数, 默认 1800"},
				"actor": MCPToolContract.actor_arg(),
			}, "required": ["preset"]},
			"handler": _handle_export_build,
		},
	]


static func _handle_control_game(args: Dictionary) -> Dictionary:
	# 刻意为 Variant: MCPRuntime 由宿主按"当前磁盘版本"重编译, 这里按 preload 的类型绑定会对不上代次。
	var rt: Variant = _rt()
	if rt == null:
		return MCPResult.err_internal("运维域未绑定运行时", "调用 refresh_tools 重建注册表; 仍失败说明宿主注册后没走 _bind_domains")
	return await rt.call_control_game(args)


## 自检结果必须回给调用方: 只落到编辑器日志里等于没查。判定"是否真的生效"以 schema_fingerprint 跨次对比为准 ——
## 客户端缓存了旧 tools/list 时, 只有指纹能说明服务器侧到底换没换。
static func _handle_refresh_tools(args: Dictionary) -> Dictionary:
	if not Engine.is_editor_hint():
		return MCPResult.err_validation("仅在编辑器模式可用", "游戏进程与导出包里没有可重建的编辑域")
	if not _rebuild.is_valid():
		return MCPResult.err_internal("注册表重建回调未绑定", "restart_editor 后重试")
	var r: Dictionary = _rebuild.call(bool(args.get("force", false)))
	var count := int(r.get("count", 0))
	var fp := str(r.get("fingerprint", ""))
	var issues: Array = r.get("issues", [])
	var stale: Array = r.get("stale_leaves", [])
	var broken: Array = r.get("broken_scripts", [])
	var gen := str(r.get("generation", ""))
	var disk_gen := str(r.get("disk_generation", ""))
	# 拒绝重建必须**是错误**: 回 ok 会让调用方以为磁盘改动已生效, 而实际上跑的还是旧表。
	if not broken.is_empty():
		var parts: PackedStringArray = []
		for b in broken:
			if b is Dictionary:
				parts.append("%s (%s)" % [str((b as Dictionary).get("path", "?")), str((b as Dictionary).get("error", ""))])
		var res := MCPResult.err_validation(
			"拒绝重建工具注册表: %d 个域脚本当前不可用(编译失败, 或磁盘改了但正在跑缓存的旧版本)。\n  - %s\n本次**没有换表**: 仍在用上一代(%d 个工具, 世代 %s), 磁盘上的改动尚未生效(工具不会凭空消失, 但也不是新版)。" % [broken.size(), "\n  - ".join(parts), count, gen],
			"修好上述脚本后重试 refresh_tools(预检通过才会换表); 要立刻让编辑器可用就 restart_editor —— 坏脚本所在的域会整体缺失, 其余域照常。")
		var sc: Dictionary = res.get("structuredContent", {})
		sc["kept_registry"] = true
		sc["tool_count"] = count
		sc["generation"] = gen
		sc["disk_generation"] = disk_gen
		sc["broken_scripts"] = broken
		sc["requires_restart"] = r.get("requires_restart", [])
		res["structuredContent"] = sc
		return res
	var rebuilt := bool(r.get("rebuilt", true))
	var fast := bool(r.get("fast_path", false))
	var restart: Array = r.get("requires_restart", [])
	# 三类"看起来成功、其实没生效"必须各自单独说, 不能混进 audit 的通过/失败:
	#   叶子脚本(const preload, 换代才生效) / 基建脚本(声明 class_name, 只能重启) / 快路径(压根没重编译)。
	var stale_note := "" if stale.is_empty() else "【叶子脚本未换代】%s 是域里 const preload 绑定的, 磁盘已改但当前仍跑旧版(需要 restart_editor, 或等编辑器文件系统重扫后再 refresh_tools)。" % ", ".join(PackedStringArray(stale))
	var restart_note := "" if restart.is_empty() else "【必须重启编辑器】%s 声明了 class_name(无法被热编译替换), 磁盘改动**没有**生效 —— 调 restart_editor。世代戳已不含这些文件, 所以『世代一致』并不代表它们已更新。" % ", ".join(PackedStringArray(restart))
	var did := "沿用当前一代(磁盘没变, 未重编译)" if fast else "已重建"
	var audit_text := "契约自检通过" if issues.is_empty() else "但契约自检发现 %d 个问题(见 issues)" % issues.size()
	var payload := {
		"tool_count": count,
		"schema_fingerprint": fp,
		"generation": gen,
		"disk_generation": disk_gen,
		"rebuilt": rebuilt,
		"fast_path": fast,
		"audit": "pass" if issues.is_empty() else "fail",
		"stale_leaves": stale,
		"requires_restart": restart,
		"message": "%s%s注册表%s: %d 个工具, %s, 指纹 %s。指纹跨次相同=表没变; list_changed 已推给订阅者, 没订阅的客户端要重连或等 ttlMs。" % [stale_note, restart_note, did, count, audit_text, fp],
	}
	if not issues.is_empty():
		payload["issues"] = issues
	return MCPResult.ok_json(payload)


static func _handle_build_native(args: Dictionary) -> Dictionary:
	var rt: Variant = _rt()
	if rt == null:
		return MCPResult.err_internal("运维域未绑定运行时", "调用 refresh_tools 重建注册表")
	return await rt.call_build_native_local(args)


static func _handle_export_build(args: Dictionary) -> Dictionary:
	var rt: Variant = _rt()
	if rt == null:
		return MCPResult.err_internal("运维域未绑定运行时", "调用 refresh_tools 重建注册表")
	return await rt.call_export_build_local(args)
