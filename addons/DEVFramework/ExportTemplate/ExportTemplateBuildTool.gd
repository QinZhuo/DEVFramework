@tool
class_name ExportTemplateBuildTool
extends RefCounted

## 加密导出模板一键构建: 探测环境 → 定密钥 → 打加固补丁 → SCons 编译 → 还原补丁 → 落地产物 → 写摘要。
## 入口是底部面板的构建按钮, 以及任何编辑器工具里的 await build_now()。
## 不写成 EditorScript: 项目→工具→EditorScript 菜单只扫 Tool/ 与 Editor/ 目录
## (Core/Editor/EditorScriptMenuTool.gd:111), 扁平模块放不进菜单; RefCounted 还能在 headless 里跑。
##
## Reset: 进程级 —— static var _running 只是"当前是否有构建在跑"的互斥锁, 不属于会话状态,
## 切场景不该把它清零(否则构建途中的面板会再启动第二个构建踩坏源码树)。

## 源码树固定约定在项目同一级目录: <项目根>/../godot_source
## (老 Python 工具也是 `source_dir = "../godot_source"`)。不做设置项: 源码本来就只有一份,
## 让每个项目各填一遍只会让新项目莫名其妙编不动。
const SOURCE_DIR_NAME := "godot_source"

## 产物目录固定为项目根下的 export_templates(与官方模板目录同名, 语义直白)
const OUTPUT_DIR := "export_templates"

const STATE_PATH := "res://.godot/export_template/state.txt"
const SUMMARY_PATH := "res://.godot/export_template/last_build.txt"
const LOG_PATH := "res://.godot/export_template/build.log"

## 本机可编译的宿主平台映射(跨平台编译需要目标平台工具链, 不在本期范围)
const HOST_PLATFORM := {"Windows": "windows", "Linux": "linuxbsd"}

static var _running := false   # 同一时刻只允许一个构建(并发会互相踩源码树与 bin/)

var _start_ms := 0
var _harden_applied := false

## 可编程入口(面板、MCP 工具共用): 返回 {ok, summary, state, log}
static func build_now(platform := "") -> Dictionary:
	if _running:
		return {"ok": false, "summary": "已有构建在跑, 等它结束再启动新的。", "state": FileTool.read_text(STATE_PATH), "log": LOG_PATH}
	_running = true
	var inst := ExportTemplateBuildTool.new()
	inst._start_ms = Time.get_ticks_msec()
	var started_unix := int(Time.get_unix_time_from_system())
	var summary: Dictionary
	summary = await inst._execute(platform)
	inst._summary_write(summary["text"])
	inst._state_write("完成" if bool(summary["ok"]) else "失败: " + String(summary["text"]).split("\n")[0])
	_running = false
	# 摘要必须是本次写的: 异常退出时旧摘要还留在盘上, 用时间戳把旧摘要挡掉
	var fresh := FileAccess.file_exists(SUMMARY_PATH) and int(FileAccess.get_modified_time(SUMMARY_PATH)) >= started_unix
	return {
		"ok": bool(summary["ok"]) and fresh,
		"summary": summary["text"],
		"state": FileTool.read_text(STATE_PATH),
		"log": LOG_PATH,
	}

## 源码树根目录: <项目根>/../godot_source, 没有设置项也不做模糊搜索
static func source_dir() -> String:
	var project := ProjectSettings.globalize_path("res://").trim_suffix("/")
	return project.get_base_dir().path_join(SOURCE_DIR_NAME)

## 产物目录(绝对路径)
static func output_dir() -> String:
	return ProjectSettings.globalize_path("res://" + OUTPUT_DIR)

## 本机可编译的宿主平台名; 不支持返回空串
static func host_platform() -> String:
	return String(HOST_PLATFORM.get(OS.get_name(), ""))

## 本机架构: 直接问引擎(ARCH 宏, core/config/engine.cpp:251-270),
## 不再硬编码 x86_64 —— ARM64 机器上编出来的是 arm64 模板, 名字也必须跟着变。
static func host_arch() -> String:
	return Engine.get_architecture_name()

## 本机宿主平台的产物是否已经编好(面板与导出插件都用它判断)
static func template_ready(platform := "") -> bool:
	var plat := platform if platform != "" else host_platform()
	if plat == "":
		return false
	var name := ExportTemplateDeployTool.file_name(plat, "template_release", host_arch())
	if name == "":
		return false
	return FileAccess.file_exists(output_dir().path_join(name))

## 主线: 任何一步失败都返回可读原因, 绝不静默跳过
func _execute(platform: String) -> Dictionary:
	_log("", "━━━━ 加密导出模板构建 ━━━━")
	var plat := platform if platform != "" else host_platform()
	if plat == "":
		return _fail("当前系统不在支持范围(仅 Windows / Linux 可编译宿主平台模板)。")
	var src_dir := source_dir()
	if not ExportTemplateProbeTool.source_ok(src_dir):
		return _fail("源码树不可用: %s\n约定位置是「项目同级的 %s 目录」, 把 Godot 源码放在那里即可。" % [src_dir, SOURCE_DIR_NAME])
	var python := ExportTemplateProbeTool.find_python()
	if python == "":
		return _fail("找不到 Python。SCons 是 Python 程序, 必须能调用 python 或 python3。")
	if not ExportTemplateProbeTool.scons_ok(python):
		return _fail("SCons 不可用。请先安装: %s -m pip install scons>=%s , 装完再点一次构建。" % [python, ExportTemplateProbeTool.SCONS_MIN])
	_log("", "源码: ", src_dir)
	_log("", "版本: ", ExportTemplateProbeTool.version_tag(), " / 源码记录: ", ExportTemplateProbeTool.source_version(src_dir))

	# 密钥: 项目优先(项目 export_credentials.cfg 里那把就是 .pck 已经用的钥匙)
	var resolved := ExportTemplateKeyTool.resolve()
	var key := String(resolved.get("key", ""))
	if key == "":
		return _fail("密钥不可用: 生成后写入 %s 失败。" % ExportTemplateKeyTool.STORE_PATH)
	_log("", "密钥: ", ExportTemplateKeyTool.mask(key), " (来源: ", ExportTemplateKeyTool.describe_source(String(resolved.get("source", ""))), ")")
	var multi := ExportTemplateKeyTool.project_keys()
	if multi.size() > 1:
		_log("", "警告: 项目里有 %d 把不同密钥, 本模块用第一把。加密模板只能对上一把钥匙。" % multi.size())

	# 上一轮补丁若因异常没还原, 先兜底还原, 否则编出来的模板行为不可预期
	var dirty := ExportTemplateSourceTool.dirty_patched_files(src_dir)
	if not dirty.is_empty():
		_log("", "源码树残留未还原的补丁: ", ", ".join(dirty), " —— 先还原")
		for rel in dirty:
			if not ExportTemplateSourceTool.checkout(src_dir, rel):
				return _fail("还原 %s 失败(源码树可能被占用)。请手工 git checkout 后重试。" % rel)
	ExportTemplateSourceTool.clean_generated(src_dir)

	# 编译前加固(恒开): 隐藏明文密钥 + 两处 memcpy 改运行时还原
	# 先在 GDScript 里把掩码还原算法自检一遍, 算法不一致就绝不改源码
	var probe_seed: PackedInt32Array = ExportTemplateHardenTool.random_seed()
	if not ExportTemplateHardenTool.verify(key, probe_seed):
		return _fail("密钥加固自检失败: GDScript 侧掩码还原结果与密钥不一致, 已中止(源码未被修改)。")
	var patched: Dictionary = ExportTemplateHardenTool.apply(src_dir, key)
	if not bool(patched.get("ok", false)):
		return _fail("密钥加固失败: %s" % patched.get("reason", "未知原因"))
	_harden_applied = true
	_log("", "密钥加固: 已改 ", ", ".join(patched.get("patched", [])), " (明文密钥不进二进制)")

	var arch := host_arch()
	var out_dir := output_dir()
	var cmd := _scons_command(python, plat, arch)
	_log("", "命令: ", cmd)
	_state_write("编译中: 启动 SCons…")
	# 密钥只走环境变量: core/SCsub:190 只认 env, 命令行传 script_encryption_key= 无效
	var env := {ExportTemplateKeyTool.ENV_BUILD_KEY: key}
	var proc := ExportTemplateProcessTool.new(self)
	var result: Dictionary = await proc.run_scons(src_dir, cmd, _abs(LOG_PATH), env)
	# 密钥用完即摘, 不留到后续命令
	OS.unset_environment(ExportTemplateKeyTool.ENV_BUILD_KEY)

	# 无论成败都还原源码树, 否则下次构建会以为源码脏了
	if _harden_applied:
		_restore_source(src_dir)

	if not bool(result.get("ok", false)):
		var reason := String(result.get("reason", "SCons 退出码 %s" % result.get("exit_code", "?")))
		return _fail("编译失败: %s\n日志: %s" % [reason, LOG_PATH])

	_state_write("编译完成, 正在落地产物…")
	var found := ExportTemplateDeployTool.find_output(src_dir, plat, "template_release", arch)
	var deployed := ExportTemplateDeployTool.deploy(found, out_dir, plat, "template_release", arch)
	if not bool(deployed.get("ok", false)):
		return _fail("产物落地失败: %s" % deployed.get("reason", ""))
	# 记下这份模板的身份: 引擎版本 / 密钥指纹 / 是否加固。
	# 导出时拿它对账, 免得"导出成功、启动崩 MD5"(模板与 .pck 用的不是同一把钥匙)。
	var hardened := ExportTemplateHardenTool.enabled()
	ExportTemplateMetaTool.write(out_dir, String(deployed.get("name", "")), plat, arch, key, hardened)
	var names: Array[String] = []
	for f in deployed.get("files", []):
		names.append("%s (%.1f MB)" % [String((f as Dictionary)["dst"]).get_file(), float((f as Dictionary)["mbytes"])])
	var elapsed := (Time.get_ticks_msec() - _start_ms) / 1000.0
	var tail := ""
	if preset_problem() != "":
		tail = "\n注意: " + preset_problem()
	var text := "构建成功(%s template_release %s, 用时 %.1f 分)\n产物: %s\n目录: %s\n密钥: %s (来源: %s)\n加固: %s\n日志: %s\n下一步: 导出时 custom_template/release 由 ExportTemplatePresetFilter 自动接管。%s" % [
		plat, arch, elapsed / 60.0, ", ".join(names), out_dir,
		ExportTemplateKeyTool.mask(key), ExportTemplateKeyTool.describe_source(String(resolved.get("source", ""))),
		"已启用(明文不落二进制)" if hardened else "未启用",
		LOG_PATH, tail,
	]
	_toast("加密导出模板已生成: %s (%.1f 分钟)" % [String(deployed.get("name", "")), elapsed / 60.0])
	return {"ok": true, "text": text}

## 还原加固补丁(尽力而为, 失败要吼出来)
func _restore_source(src_dir: String) -> void:
	var bad: Array[String] = []
	for rel in ExportTemplateSourceTool.PATCHED_FILES:
		if ExportTemplateSourceTool.is_dirty(src_dir, rel):
			if not ExportTemplateSourceTool.checkout(src_dir, rel):
				bad.append(rel)
	_harden_applied = false
	if bad.is_empty():
		_log("", "源码已还原: ", ", ".join(ExportTemplateSourceTool.PATCHED_FILES))
	else:
		_log("", "警告: 这些文件没能自动还原, 请手工 git checkout: ", ", ".join(bad))

## SCons 命令行: 只发 4.7 真实存在的参数。
## 旧版工具里的 pch=yes / ccache=yes / cache_dir= / strip=yes / script_encryption_key= 在 4.7 的
## SConstruct 里根本不存在(见 SConstruct:161-310 的选项表), 会被静默忽略。
## tools= 也不再发: 4.7 没有这个选项, TOOLS_ENABLED 由 target 决定(SConstruct:549)。
func _scons_command(python: String, platform: String, arch: String) -> String:
	# 启动器 + site 目录: 用 sys.path.append 而不是 PYTHONPATH, 见 ExportTemplateProbeTool.SCONS_LAUNCHER 的注释
	var launcher := _q(_abs(ExportTemplateProbeTool.LAUNCHER_PATH))
	var site := _q(ExportTemplateProbeTool.scons_site(python))
	var args: Array[String] = [launcher, site]
	args.append("platform=" + platform)
	args.append("target=template_release")
	if arch != "":
		args.append("arch=" + arch)
	# production=yes 展开为 use_static_cpp + debug_symbols=no + lto=auto(SConstruct:674-680)
	args.append("production=yes")
	if platform == "windows":
		args.append("use_mingw=yes")
		args.append("d3d12=yes")
	args.append("-j%d" % ExportTemplateProbeTool.resolve_jobs(0))
	return "%s %s" % [_q(python), " ".join(args)]

## 命令行参数加引号: 项目路径常含空格("DEV Framework"), 不加引号 cmd 会在空格处截断命令
func _q(s: String) -> String:
	if s == "" or not s.contains(" "):
		return s
	return "\"%s\"" % s

func _abs(p: String) -> String:
	return ProjectSettings.globalize_path(p)   # user:// 与 res:// 都可 globalize

## 编辑器顶部提示(非模态); 非编辑器进程静默跳过
func _toast(text: String) -> void:
	# 非编辑器进程(headless 脚本、导出的游戏)里 get_singleton("EditorInterface") 会直接报错,
	# 必须先用 is_editor_hint() 把门关住
	if not Engine.is_editor_hint():
		return
	var ei = Engine.get_singleton(&"EditorInterface")
	if ei == null or not ei.has_method("get_editor_toaster"):
		return
	var toaster = ei.get_editor_toaster()
	if toaster != null and toaster.has_method("push_text"):
		toaster.push_text(text)

func _fail(reason: String) -> Dictionary:
	_log("", "失败: ", reason)
	# 失败也要还原源码树, 免得用户随手再点一次时源码还是脏的
	var src_dir := source_dir()
	if _harden_applied and src_dir != "":
		_restore_source(src_dir)
	return {"ok": false, "text": "构建失败\n" + reason + "\n修复后再次运行即可重试。"}

func _state_write(text: String) -> void:
	FileTool.write_text(_abs(STATE_PATH), text)

func _summary_write(text: String) -> void:
	FileTool.write_text(_abs(SUMMARY_PATH), text)

## 输出实时回显 + 追加镜像到 build.log(编辑器重启后仍可查)
func _log(tag: String, ...parts) -> void:
	var text := " ".join(parts.map(str))
	if text == "":
		return
	print(text)
	var path := _abs(LOG_PATH)
	FileTool.ensure_dir(path)
	var f := FileAccess.open(path, FileAccess.READ_WRITE)
	if f == null:
		f = FileAccess.open(path, FileAccess.WRITE)   # 文件不存在时先创建(READ_WRITE 不建文件)
	if f != null:
		f.seek_end()
		f.store_string(text + "\n")
		f.close()

# ── 导出预设检查: 本模块只诊断, 绝不改写 ────────────────────────────────
## encrypt_pck / encryption_include_filters 在 4.7 里既没有 setter 也没有暴露成属性
## (EditorExportPreset 只绑了 get_encrypt_pck, editor_export_preset.cpp:116),
## 而 EditorExport 单例不注册给脚本(editor/register_editor_types.cpp:177-182) ——
## 所以插件无法把 encrypt_pck 打开, 也不打算偷偷改项目文件(用户明确要求)。
## 这里只做体检, 把"哪里不对、怎么点"讲清楚。

const PRESET_FILE := "res://export_presets.cfg"
## 导出插件的 platform 名 → 本模块平台名
const PRESET_PLATFORM_OS := {"Windows Desktop": "windows", "Linux": "linuxbsd", "macOS": "macos"}

## 预设体检: 有问题返回一句可读说明, 没问题返回空串
static func preset_problem() -> String:
	var abs_path := ProjectSettings.globalize_path(PRESET_FILE)
	if not FileAccess.file_exists(abs_path):
		return ""   # 还没有预设不算问题
	var cfg := ConfigFile.new()
	if cfg.load(abs_path) != OK:
		return "读不了 %s。" % PRESET_FILE
	var i := 0
	var issues: Array[String] = []
	while cfg.has_section("preset.%d" % i):
		var sec := "preset.%d" % i
		i += 1
		var plat := String(cfg.get_value(sec, "platform", ""))
		if not PRESET_PLATFORM_OS.has(plat):
			continue
		var name := String(cfg.get_value(sec, "name", sec))
		if not bool(cfg.get_value(sec, "encrypt_pck", false)):
			issues.append("%s 未勾选 Encrypt Exported PCK" % name)
		var filters := String(cfg.get_value(sec, "encryption_include_filters", "")).strip_edges()
		if filters == "":
			issues.append("%s 的加密过滤器为空(空的等于一个字节都不加密)" % name)
		var custom := String(cfg.get_value(sec + ".options", "custom_template/release", "")).strip_edges()
		if custom != "" and not FileAccess.file_exists(custom):
			issues.append("%s 指向的 custom_template/release 已不存在(%s)" % [name, custom])
		elif custom != "":
			# 模板里嵌的是哪把钥匙, 只能靠 sidecar 对账: 密钥换过之后旧模板必须重编
			var why := ExportTemplateMetaTool.mismatch(custom)
			if why != "":
				issues.append("%s 的模板 %s" % [name, why])
	return "" if issues.is_empty() else "导出预设有问题: " + "; ".join(issues) + "。在 项目→导出 里修正后重新导出。"

## 预设中登记的 custom_template/release 路径(用于发现旧模板)
static func preset_template_paths() -> Array[String]:
	var out: Array[String] = []
	var abs_path := ProjectSettings.globalize_path(PRESET_FILE)
	if not FileAccess.file_exists(abs_path):
		return out
	var cfg := ConfigFile.new()
	if cfg.load(abs_path) != OK:
		return out
	var i := 0
	while cfg.has_section("preset.%d.options" % i):
		var p := String(cfg.get_value("preset.%d.options" % i, "custom_template/release", "")).strip_edges()
		if p != "" and not out.has(p):
			out.append(p)
		i += 1
	return out

## 每个平台预设各自的模板情况(跨平台体检用): [{platform, name, template, exists, note}]
static func preset_platforms() -> Array:
	var out: Array = []
	var abs_path := ProjectSettings.globalize_path(PRESET_FILE)
	if not FileAccess.file_exists(abs_path):
		return out
	var cfg := ConfigFile.new()
	if cfg.load(abs_path) != OK:
		return out
	var i := 0
	while cfg.has_section("preset.%d" % i):
		var sec := "preset.%d" % i
		var opt := sec + ".options"
		i += 1
		var plat := String(cfg.get_value(sec, "platform", ""))
		if not PRESET_PLATFORM_OS.has(plat):
			continue
		var custom := String(cfg.get_value(opt, "custom_template/release", "")).strip_edges()
		var os_name := String(PRESET_PLATFORM_OS[plat])
		var note := ""
		if custom == "":
			note = "未指定 custom_template/release(会回落到官方模板, 不加密)"
		elif not FileAccess.file_exists(custom):
			note = "模板文件不存在"
		elif os_name != host_platform():
			# 非宿主平台的模板只能由那台机器上的本模块产出; 没有 sidecar 就无法对账
			note = ExportTemplateMetaTool.mismatch(custom)
			if note == "":
				note = "无法在本机校验(需在 %s 上用本模块编译才有指纹)" % plat
		out.append({
			"platform": plat,
			"name": String(cfg.get_value(sec, "name", sec)),
			"template": custom,
			"exists": custom != "" and FileAccess.file_exists(custom),
			"note": note,
		})
	return out