@tool
class_name GDExtensionRebuild
extends EditorScript

## 三条行为都是"恒开": 同步 godot-cpp / 回写 .gdextension 声明 / 构建后重载编辑器。
## 关掉任何一条只会留下一个"编完了但没生效"的状态, 没有合理用途 —— 故不留设置项。

static var _me: GDExtensionRebuild   # 异步构建期间持有自身(菜单调用方不持有实例)

## 构建互斥: 菜单条目每按一次都会新建实例跑一遍, 没有这道闸门时连点两次就会起两个
## cmake 写同一个构建目录, 中途互相覆盖产物。MCP 与菜单共用同一个入口, 所以闸门放在
## build_now / _run 之上(_me 只能保证"活着", 不能阻止重入)。
static var _running := false

var _lines: Array[String] = []
var _start_ms := 0
var _raw_log_pos := 0       # raw_build.log 尾部读取游标
var _total_targets := -1    # 编译目标总数缓存(Makefile 解析, -1=未解析)
var _objects_logged := 0    # 上次打印磁盘进度时的目标数(≥30 才刷一行)
var _build_started_unix := 0.0   # 本次编译启动时刻(Unix 秒): 判定默认名产物是否"本次链接", 防部署残留旧库冒充新产物

var _hb_last_silent := -1   # 上次心跳时的静默秒数(避免同一秒内重复刷心跳)
var _prev_done_count := -1  # 上次心跳时的目标数(判断是否还在推进)
var _no_advance := 0        # 目标数无推进的累计秒(心跳间隔 10s)
var _stall_checked := false # 卡死检测已判定并处理
var _stall_killed := false  # 已自动终止卡死进程树
var _synced: Array[String] = []   # 本次运行同步的声明条目(最终摘要展示)
var _touched: Array = []                 # 本次定位到的 target(收尾清垃圾用, 跳过编译也照样清)
var _build_types: Array[String] = []   # 本次实际要构建的构建类型(由配置决定, 部署保活/清理据此收敛)
var _plugin_filter := "all"   # 只构建某个原生目标(插件 target 名); "all"/"" = 全部
var _reload_after_build := true   # 构建成功后是否自动重载编辑器(CLI/headless 由 build_now 的 restart 决定)

# 四个实现切片(@tool + RefCounted, 不是菜单脚本): 只由 _init_tools() 惰性装配。
var _probe: GDExtensionProbeTool
var _cmake: GDExtensionCmakeTool
var _proc: GDExtensionProcessTool
var _deploy: GDExtensionDeployTool

# 可编程入口 (MCP build_native / CI 复用)

const STATE_PATH := "res://.godot/gdextension_build/state.txt"
const SUMMARY_PATH := "res://.godot/gdextension_build/last_build.txt"

func _run() -> void:
	if _running:
		_log("已有 GDExtension 构建在跑, 本次跳过(等它结束再点)。")
		return
	_running = true
	_me = self
	_start_ms = Time.get_ticks_msec()
	_init_tools()
	var cache_dir := _abs("res://.godot/gdextension_build")
	DirAccess.make_dir_recursive_absolute(cache_dir)
	_state_write("构建进行中: 检查原生工程骨架…")
	_log("━━━━ GDExtension 一键构建 ━━━━")
	# 零配置: gdextension/src 下只要有 .cpp, 就把 CMakeLists / godot-cpp / 自动注册 /…
	_cmake._ensure_scaffold()
	# 顺手清掉源目录已不存在的旧缓存(改名/挪工程后会留下几百 MB 死缓存)
	_cmake._prune_orphan_caches()
	_state_write("构建进行中: 定位扩展…")
	var loc := _probe._locate()
	if loc.is_empty():
		return _finish()
	var source_dir: String = loc.get("source")
	var all_targets: Array = loc.get("targets")
	if all_targets.is_empty():
		return _finish()
	var targets: Array = GDExtensionProcessTool.filter_targets(all_targets, _plugin_filter)
	_touched = targets
	if targets.is_empty():
		var names: Array[String] = []
		for tg in all_targets:
			var n := String(tg.get("target", ""))
			if not names.has(n):
				names.append(n)
		return _finish_with("没有名为 '%s' 的原生目标, 可选: %s" % [_plugin_filter, ", ".join(names)])
	_log("源码工程: ", source_dir)

	if not _cmake._precheck(source_dir):
		return _finish_with("定位/工具链失败")
	# 编译器 PATH 引导: 编辑器进程常不带 MinGW, 探测常见安装并注入本次进程环境
	_cmake._ensure_toolchain_env()
	# 自动同步 godot-cpp(仅当本地缺少所需绑定快照时才走网络, 避免每次拉取/全量重建)
	_state_write("构建进行中: 同步 godot-cpp…")
	await _cmake._sync_godot_cpp(source_dir)
	# 双版本 × 架构依次: 配置 → 编译 → 部署验证 (当前编辑器类型+本机架构先行, 编辑器尽快可用)
	var info: Dictionary = loc.get("info")
	var gdext_by_target: Dictionary = loc.get("gdext_by_target", {})
	var done: Array[String] = []
	# 分组键 = "<target>|<type>": 多插件时每个插件的产物/声明必须各自成组,
	var groups: Dictionary = {}       # key -> 已部署文件名列表
	var group_out: Dictionary = {}    # key -> 输出目录
	var group_gdext: Dictionary = {}  # key -> 该插件的 .gdextension(res://)
	for tg in targets:
		var type := String(tg.get("type"))
		var arch := String(tg.get("arch"))
		var tgt := String(tg.get("target", ""))
		var out_dir := String(tg.get("out_dir", ""))
		var target_res := String(tg.get("artifact"))
		_log("──── %s / %s / %s ────" % [tgt, type, arch])
		var build_dir := _cmake._pick_build_dir(type, arch)
		if build_dir.is_empty():
			return _finish()
		# 新鲜度判断必须在**配置 CMake 之前**: configure 会重写 CMakeCache 与 build 目录下的
		# Makefile/规则文件(4~5 秒), 什么都不改也照跑一遍, 用户看到的就是"明明没改却重新构建了"。
		# 这条判断只需要"产物 + 源码内容 + 编译参数内容", 一个字节的构建目录都不需要。
		if _deploy._up_to_date(target_res, out_dir, tgt, arch):
			# 内容指纹一致: 不调 cmake/make —— 否则会因"直出产物已被改名"而必然重链,
			_log("产物与当前源码/编译参数一致(按内容判定), 跳过编译与 CMake 配置: ", _probe._canonical_file(tgt, type, arch))
		else:
			_state_write("构建进行中(%s.%s): 配置 CMake…" % [type, arch])
			if not _cmake._ready_build_dir(build_dir, source_dir, info, type, arch):
				return _finish_with("CMake 配置失败(%s.%s)" % [type, arch])
			var only := "" if String(_plugin_filter).strip_edges().to_lower() in ["", "all"] else tgt
			# 共享输出目录: 先清掉另一架构留下的同名直出库, 否则 make 不重链、部署会张冠李戴
			_deploy._drop_foreign_artifact(out_dir, tgt, arch)
			var ok := await _proc._build(build_dir, type, only)
			if not ok:
				return _finish_with("编译失败(%s.%s, 查看 build.log)" % [type, arch])
		var actual := _deploy._deploy(target_res, info, type, arch, out_dir, tgt)
		if actual == "":
			return _finish_with("产物部署失败(%s.%s, 查看 build.log)" % [type, arch])
		# 指纹只在部署完成之后写: 有指纹 == 产物确实是这份内容编出来的。
		# 跳过分支也走这里, 但 _stamp 只在内容真的变过时才改变文件内容, 不会无谓刷新时间戳。
		_deploy._stamp(target_res, tgt)
		done.append(target_res)
		var key := "%s|%s" % [tgt, type]
		if not groups.has(key):
			groups[key] = []
		groups[key].append(actual)
		group_out[key] = out_dir
		group_gdext[key] = String(gdext_by_target.get(tgt, ""))
	# 每个 (插件, 类型) 一组: 多架构产物齐 → lipo 合并 universal → 同步该插件自己的声明
	var platform := _probe._os_label()
	for key in groups:
		var parts := String(key).split("|")
		var tname := parts[0]
		var btype := parts[1]
		var files: Array = groups[key]
		var gd := String(group_gdext.get(key, ""))
		var odir := String(group_out.get(key, ""))
		if gd == "":
			_log("插件 %s 的产物目录未发现 *.gdextension, 跳过声明同步。" % tname)
			continue
		var uni := _deploy._lipo_merge(odir, tname, btype, files)
		if uni != "":
			done.append(uni)
			_deploy._gdext_adopt_universal(gd, platform, btype, uni)
			continue
		for f in files:
			var fname := String(f)
			# 规范名用作"同一个库的另一种名字"判据(回退部署时尤其重要)
			var fa := GDExtensionProbeTool._file_arch(fname)
			if fa == "":
				fa = _probe._arch()
			var canon := _probe._canonical_file(tname, btype, fa)
			_deploy._gdext_sync(gd, _probe._abs_to_res(odir).path_join(fname), platform, btype, fname, canon)
	# 终清: 逐插件清理(白名单取并集, 绝不跨插件误删)
	_deploy._final_cleanup(targets, gdext_by_target)
	var elapsed := (Time.get_ticks_msec() - _start_ms) / 1000.0
	var types_txt: Array[String] = []
	for tg in targets:
		types_txt.append(String(tg.get("type")))
	var summary := "构建成功(%s, 用时 %.1fs)\n产物: %s\n日志: res://.godot/gdextension_build/build.log" % [" + ".join(types_txt), elapsed, ", ".join(done)]
	if not _synced.is_empty():
		summary += "\n声明同步: " + ", ".join(_synced)
	if _reload_after_build:
		summary += "\n下一步: 2 秒后自动重载当前项目。"
	else:
		summary += "\n下一步: 项目→重新加载当前项目 生效。"
	_summary_write(summary)
	_state_write("构建完成(用时 %.1fs)" % elapsed)
	_log("构建完成。")
	_toast("GDExtension 构建成功(用时 %.1fs)" % elapsed)
	if _reload_after_build:
		_log("2 秒后自动重载当前项目使新扩展生效……")
		await _proc._restart_editor()
	else:
		_log("需 项目→重新加载当前项目 生效(引擎启动时才加载扩展)。")
	_finish()

## 跑完整流程并等它结束: {ok, summary, state}。
static func build_now(restart := false, plugin := "all") -> Dictionary:
	# 与菜单共用同一道闸门: 重复调用不能变成两个 cmake 并行写同一个构建目录
	if _running:
		return {"ok": false, "summary": "已有 GDExtension 构建在跑, 等它结束再启动新的。", "state": "构建中", "log": "res://.godot/gdextension_build/build.log"}
	var started := int(Time.get_unix_time_from_system())
	var inst := GDExtensionRebuild.new()
	inst._plugin_filter = plugin
	inst._reload_after_build = restart
	await inst._run()
	var summary := FileTool.read_text(SUMMARY_PATH)
	# 摘要必须是**本次**构建写的: 卡死/异常退出时旧摘要还留在盘上,
	var ts := 0
	if FileAccess.file_exists(SUMMARY_PATH):
		ts = int(FileAccess.get_modified_time(SUMMARY_PATH))
	var fresh := ts >= started
	return {
		"ok": fresh and summary.contains("构建成功"),
		"summary": summary if fresh else "(本次构建没有产出摘要, 视为失败; 详见 build.log)",
		"state": FileTool.read_text(STATE_PATH),
		"log": "res://.godot/gdextension_build/build.log",
	}

## 产物是否就是当前源码/编译参数编出来的 —— "改了 C++ 却没重编"的检测点(测试与 MCP 共用)。
## 判据与构建时**完全同一套**(内容指纹), 不再比 mtime: 时间戳答不出"代码变没变"。
static func native_status() -> Dictionary:
	var probe := GDExtensionProbeTool.new()
	# 平台扩展名从规范命名规则反推 —— 构建/部署/清理与本处必须认同一套命名(唯一真值在 probe)。
	var ext := probe._canonical_file("probe", probe._build_type(), probe._arch()).get_extension()
	var cmake_abs: String = GDExtensionProbeTool.static_abs(GDExtensionProbeTool.BUILD_ZONE).path_join("CMakeLists.txt")
	var per_target: Array = []
	var scaf: GDScript = load(GDExtensionProbeTool.SCAFFOLD_PATH) as GDScript
	if scaf != null and ext != "":
		for p in scaf.discover_plugins(ProjectSettings.globalize_path("res://").simplify_path()):
			var tgt := String(p["target"])
			var src_dir := String(p["src_abs"])
			var l_file := ""
			var prefix := "lib%s." % tgt
			# include_hidden: 库文件可能被外部工具打上隐藏属性, 默认枚举会"看不见已存在的库"。
			for f in FileTool.list_files(String(p["native_abs"]), PackedStringArray(["." + ext]), false, true):
				var base := f.get_file()
				if base.begins_with("~") or not base.begins_with(prefix):
					continue
				l_file = f
			# 与构建时同一套判据: 比内容指纹, 不比 mtime。
			var now := GDExtensionStampTool.compute(src_dir, tgt, cmake_abs)
			var stamped := GDExtensionStampTool.read(l_file) if l_file != "" else ""
			per_target.append({
				"target": tgt, "plugin": String(p["plugin"]),
				"stale": l_file != "" and now != "" and now != stamped,
				"has_lib": l_file != "",
				"has_stamp": stamped != "",
				"stamp_match": stamped != "" and stamped == now,
				"lib": l_file,
			})
	# 全局值 = 各 target 的汇总; "需要重编"= 有任一个 target 内容对不上(不是拿全局最大源码去比全局最小产物)。
	var lib := ""
	var any_stale := false
	var any_src := false
	for t in per_target:
		any_stale = any_stale or bool(t["stale"])
		any_src = any_src or bool(t["has_lib"])
		if lib == "":
			lib = String(t["lib"])
	return {
		"targets": per_target,
		"lib": lib,
		"has_native": any_src,
		# 没有原生源码(纯 GDScript 项目)或还没编过产物时不算 stale, 免得误报
		"stale": any_stale,
	}

## 提前失败收尾: 记录摘要与状态, 并弹编辑器提示
func _finish_with(result: String) -> void:
	_summary_write("%s\n日志: res://.godot/gdextension_build/build.log\n修复后再次运行即可重试。" % result)
	_state_write(result)
	_toast("GDExtension 构建失败: " + result)
	_finish()

## ── 实现切片装配 ─────────────────────────────────────────────────
func _init_tools() -> void:
	if _probe != null:
		return
	_probe = GDExtensionProbeTool.new()
	_probe._host = self
	_cmake = GDExtensionCmakeTool.new()
	_cmake._host = self
	_cmake._probe = _probe
	_proc = GDExtensionProcessTool.new()
	_proc._host = self
	_deploy = GDExtensionDeployTool.new()
	_deploy._host = self
	_deploy._probe = _probe

func _res(p: String) -> String:
	return FileTool.to_res_path(p)

func _abs(p: String) -> String:
	return ProjectSettings.globalize_path(_res(p))

## 回显一次同步子进程(OS.execute)的全部输出行(配置/ccache 探测等短命令用)
func _print_out(out: Array) -> void:
	for line in out:
		_log_raw(String(line))

func _log(...parts) -> void:
	_log_raw(" ".join(parts.map(str)))

## 输出实时回显 + 追加镜像到 res://.godot/gdextension_build/build.log(编辑器重启后仍可查)
func _log_raw(text: String) -> void:
	_lines.append(text)
	print(text)
	var f := FileAccess.open(_log_path(), FileAccess.READ_WRITE)
	if f == null:
		f = FileAccess.open(_log_path(), FileAccess.WRITE)   # 文件不存在时先创建(READ_WRITE 不建文件)
	if f:
		f.seek_end()
		f.store_string(text + "\n")
		f.close()

func _log_path() -> String:
	return _abs("res://.godot/gdextension_build/build.log")

## 编辑器内自动提示: Godot 4.3+ 顶部 Toaster(非模态、自动消失), 无需翻日志或手动查询。
func _toast(text: String) -> void:
	# 走单例取法(而非已弃用的 get_editor_interface()), 非编辑器进程直接跳过
	if not Engine.has_singleton(&"EditorInterface"):
		return
	var ei = Engine.get_singleton(&"EditorInterface")
	if ei == null or not ei.has_method("get_editor_toaster"):
		return
	var toaster = ei.get_editor_toaster()
	if toaster == null or not toaster.has_method("push_text"):
		return
	toaster.push_text(text)

## 阶段/结果状态文件(实时阶段/进度; 供查看, 非必要)
func _state_write(text: String) -> void:
	FileTool.write_text(_abs("res://.godot/gdextension_build/state.txt"), text)

## 最终摘要(成败/用时/产物/下一步): 自动重载前落盘 + 同步进 build.log/Output。
func _summary_write(text: String) -> void:
	FileTool.write_text(_abs("res://.godot/gdextension_build/last_build.txt"), text)
	for line in text.split("\n"):
		if line != "":
			_log_raw(line)

func _finish() -> void:
	# 链接器的中间产物(导入库/模块定义)在任何退出口都不该留在发布目录:
	# 跳过编译的分支不会走到终清, 失败分支更是直接返回 —— 统一放到这里最稳。
	if not _touched.is_empty() and _deploy != null:
		_deploy._drop_linker_junk(_touched)
	var tail := "━ 完成(共 %d 行输出, 日志: res://.godot/gdextension_build/build.log) ━" % _lines.size()
	_log(tail)
	_state_write("done")
	_running = false
	_me = null
