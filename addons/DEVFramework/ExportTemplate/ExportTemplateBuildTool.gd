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

## 源码树根目录(绝对路径)。空=未配置, 面板上让用户填。
const KEY_SOURCE_DIR := "dev_framework/export_template/source_dir"
## 产物输出目录(相对项目根)
const KEY_OUTPUT_DIR := "dev_framework/export_template/output_dir"
## 并行度, 0=自动(核数, 限制在 [2,16])
const KEY_JOBS := "dev_framework/export_template/jobs"
## SCons 缓存目录(绝对路径), 空=不启用
const KEY_CACHE_PATH := "dev_framework/export_template/cache_path"
## 构建完成后是否自动打开产物目录
const KEY_REVEAL := "dev_framework/export_template/reveal_after_build"
## 导出期是否自动注入密钥(默认开): 关掉后引擎改用 preset 里存的密钥
const KEY_AUTO_KEY := "dev_framework/export_template/auto_inject_key"

const STATE_PATH := "res://.godot/export_template/state.txt"
const SUMMARY_PATH := "res://.godot/export_template/last_build.txt"
const LOG_PATH := "res://.godot/export_template/build.log"

## 本机可编译的宿主平台映射(跨平台编译需要目标平台工具链, 不在本期范围)
const HOST_PLATFORM := {"Windows": "windows", "Linux": "linuxbsd"}
## 桌面平台默认架构
const DEFAULT_ARCH := {"windows": "x86_64", "linuxbsd": "x86_64"}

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

## 产物目录(绝对路径)
static func output_dir() -> String:
	var rel := String(ProjectSettings.get_setting(KEY_OUTPUT_DIR, "export_templates")).strip_edges()
	if rel == "":
		rel = "export_templates"
	if rel.is_absolute_path():
		return rel
	return ProjectSettings.globalize_path("res://" + rel.trim_prefix("res://"))

## 本机可编译的宿主平台名; 不支持返回空串
static func host_platform() -> String:
	return String(HOST_PLATFORM.get(OS.get_name(), ""))

## 本机宿主平台的产物是否已经编好(面板与导出插件都用它判断)
static func template_ready(platform := "") -> bool:
	var plat := platform if platform != "" else host_platform()
	if plat == "":
		return false
	var arch := String(DEFAULT_ARCH.get(plat, ""))
	var name := ExportTemplateDeployTool.file_name(plat, "template_release", arch)
	if name == "":
		return false
	return FileAccess.file_exists(output_dir().path_join(name))

## 主线: 任何一步失败都返回可读原因, 绝不静默跳过
func _execute(platform: String) -> Dictionary:
	_log("", "━━━━ 加密导出模板构建 ━━━━")
	var plat := platform if platform != "" else host_platform()
	if plat == "":
		return _fail("当前系统不在支持范围(仅 Windows / Linux 可编译宿主平台模板)。")
	var source_dir := String(ProjectSettings.get_setting(KEY_SOURCE_DIR, "")).strip_edges()
	if not ExportTemplateProbeTool.source_ok(source_dir):
		return _fail("源码树不可用: %s\n请在项目设置里把 %s 指向含 SConstruct 与 version.py 的 Godot 源码目录。" % [source_dir, KEY_SOURCE_DIR])
	var python := ExportTemplateProbeTool.find_python()
	if python == "":
		return _fail("找不到 Python。SCons 是 Python 程序, 必须能调用 python 或 python3（多解释器时用 %s 指定绝对路径）。" % ExportTemplateProbeTool.KEY_PYTHON)
	if not ExportTemplateProbeTool.scons_ok(python):
		return _fail("SCons 不可用。请先安装: %s -m pip install scons>=4.4 , 装完再点一次构建。" % python)
	_log("", "源码: ", source_dir)
	_log("", "版本: ", ExportTemplateProbeTool.version_tag(), " / 源码记录: ", ExportTemplateProbeTool.source_version(source_dir))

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
	var dirty := ExportTemplateSourceTool.dirty_patched_files(source_dir)
	if not dirty.is_empty():
		_log("", "源码树残留未还原的补丁: ", ", ".join(dirty), " —— 先还原")
		for rel in dirty:
			if not ExportTemplateSourceTool.checkout(source_dir, rel):
				return _fail("还原 %s 失败(源码树可能被占用)。请手工 git checkout 后重试。" % rel)
	ExportTemplateSourceTool.clean_generated(source_dir)

	# 编译前加固: 隐藏明文密钥 + 两处 memcpy 改运行时还原
	if ExportTemplateHardenTool.enabled():
		# 先在 GDScript 里把掩码还原算法自检一遍, 算法不一致就绝不改源码
		var probe_seed: PackedInt32Array = ExportTemplateHardenTool.random_seed()
		if not ExportTemplateHardenTool.verify(key, probe_seed):
			return _fail("密钥加固自检失败: GDScript 侧掩码还原结果与密钥不一致, 已中止(源码未被修改)。")
		var patched: Dictionary = ExportTemplateHardenTool.apply(source_dir, key)
		if not bool(patched.get("ok", false)):
			return _fail("密钥加固失败: %s" % patched.get("reason", "未知原因"))
		_harden_applied = true
		_log("", "密钥加固: 已改 ", ", ".join(patched.get("patched", [])), " (明文密钥不进二进制)")
	else:
		_log("", "密钥加固: 已关闭(%s=false), 用官方行为" % ExportTemplateHardenTool.KEY_ENABLED)

	var arch := String(DEFAULT_ARCH.get(plat, ""))
	var out_dir := output_dir()
	var cmd := _scons_command(python, plat, arch)
	_log("", "命令: ", cmd)
	_state_write("编译中: 启动 SCons…")
	# 密钥只走环境变量: core/SCsub:190 只认 env, 命令行传 script_encryption_key= 无效
	var env := {ExportTemplateKeyTool.ENV_BUILD_KEY: key}
	var proc := ExportTemplateProcessTool.new(self)
	var result: Dictionary = await proc.run_scons(source_dir, cmd, _abs(LOG_PATH), env)
	# 密钥用完即摘, 不留到后续命令
	OS.unset_environment(ExportTemplateKeyTool.ENV_BUILD_KEY)

	# 无论成败都还原源码树, 否则下次构建会以为源码脏了
	if _harden_applied:
		_restore_source(source_dir)

	if not bool(result.get("ok", false)):
		var reason := String(result.get("reason", "SCons 退出码 %s" % result.get("exit_code", "?")))
		return _fail("编译失败: %s\n日志: %s" % [reason, LOG_PATH])

	_state_write("编译完成, 正在落地产物…")
	var found := ExportTemplateDeployTool.find_output(source_dir, plat, "template_release", arch)
	var deployed := ExportTemplateDeployTool.deploy(found, out_dir, plat, "template_release", arch)
	if not bool(deployed.get("ok", false)):
		return _fail("产物落地失败: %s" % deployed.get("reason", ""))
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
		"已启用(明文不落二进制)" if ExportTemplateHardenTool.enabled() else "未启用",
		LOG_PATH, tail,
	]
	if bool(ProjectSettings.get_setting(KEY_REVEAL, false)):
		OS.shell_open(out_dir)
	return {"ok": true, "text": text}

## 还原加固补丁(尽力而为, 失败要吼出来)
func _restore_source(source_dir: String) -> void:
	var bad: Array[String] = []
	for rel in ExportTemplateSourceTool.PATCHED_FILES:
		if ExportTemplateSourceTool.is_dirty(source_dir, rel):
			if not ExportTemplateSourceTool.checkout(source_dir, rel):
				bad.append(rel)
	_harden_applied = false
	if bad.is_empty():
		_log("", "源码已还原: ", ", ".join(ExportTemplateSourceTool.PATCHED_FILES))
	else:
		_log("", "警告: 这些文件没能自动还原, 请手工 git checkout: ", ", ".join(bad))

## SCons 命令行: 只发 4.7 真实存在的参数。
## 旧版工具里的 pch=yes / ccache=yes / cache_dir= / strip=yes / script_encryption_key= 在 4.7 的
## SConstruct 里根本不存在(见 SConstruct:161-310 的选项表), 会被 SetOption 静默忽略。
func _scons_command(python: String, platform: String, arch: String) -> String:
	# 启动器 + site 目录: 用 sys.path.append 而不是 PYTHONPATH, 见 ExportTemplateProbeTool.SCONS_LAUNCHER 的注释
	var launcher := _q(_abs(ExportTemplateProbeTool.LAUNCHER_PATH))
	var site := _q(ExportTemplateProbeTool.scons_site(python))
	var args: Array[String] = [launcher, site]
	args.append("platform=" + platform)
	args.append("target=template_release")
	args.append("tools=no")
	if arch != "":
		args.append("arch=" + arch)
	# production=yes 展开为 use_static_cpp + debug_symbols=no + lto=auto(SConstruct:674-680)
	args.append("production=yes")
	if platform == "windows":
		args.append("use_mingw=yes")
		args.append("d3d12=yes")
	var cache_path := String(ProjectSettings.get_setting(KEY_CACHE_PATH, "")).strip_edges()
	if cache_path != "":
		args.append("cache_path=" + _q(cache_path.replace("\\", "/")))
	var jobs := ExportTemplateProbeTool.resolve_jobs(int(ProjectSettings.get_setting(KEY_JOBS, 0)))
	args.append("-j%d" % jobs)
	return "%s %s" % [_q(python), " ".join(args)]

## 命令行参数加引号: 项目路径常含空格("DEV Framework"), 不加引号 cmd 会在空格处截断命令
func _q(s: String) -> String:
	if s == "" or not s.contains(" "):
		return s
	return "\"%s\"" % s

func _abs(p: String) -> String:
	return ProjectSettings.globalize_path(p)   # user:// 与 res:// 都可 globalize

func _fail(reason: String) -> Dictionary:
	_log("", "失败: ", reason)
	# 失败也要还原源码树, 免得用户随手再点一次时源码还是脏的
	var source_dir := String(ProjectSettings.get_setting(KEY_SOURCE_DIR, "")).strip_edges()
	if _harden_applied and source_dir != "":
		_restore_source(source_dir)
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

## 默认加密过滤器(仅作提示)
const DEFAULT_ENC_INCLUDE := "*.gd,*.gdc"
const PRESET_FILE := "res://export_presets.cfg"
## 导出插件的 platform 名 → 本模块平台名
const PRESET_PLATFORM_OS := {"Windows Desktop": "windows", "Linux": "linuxbsd"}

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
		if custom != "":
			# 模板里嵌的是哪把钥匙, 只能靠"项目密钥"对账: 旧模板是旧密钥编的, 会与新密钥不符
			pass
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
