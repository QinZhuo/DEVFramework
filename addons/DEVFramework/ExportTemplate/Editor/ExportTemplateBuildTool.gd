@tool
class_name ExportTemplateBuildTool
extends RefCounted

## 加密导出模板一键构建: 探测环境 → 定密钥 → 打加固补丁 → SCons 编译 → 还原补丁 → 落地产物。
## 入口是 项目→工具→EditorScript→编译加密导出模板 (ExportTemplate/Editor/ExportTemplateBuild.gd)。
## 不写成 EditorScript: 项目→工具→EditorScript 菜单只扫 Tool/ 与 Editor/ 目录
## (Core/Editor/EditorScriptMenuTool.gd:111), 扁平模块放不进菜单; RefCounted 还能在 headless 里跑。
##
## 只有一条构建路径。没有"强制重编"开关: 该不该重编由构建指纹决定 —— 源码 HEAD、密钥、
## 工具链、并行度任何一项变了指纹就变, 自动重编; 全都没变就跳过。留一个"强制"入口只会
## 让人在什么都没改的时候重跑一遍 20 分钟, 还得为它单独处理"SCons 认为无需重链"的边界。
##
## Reset: 进程级 —— static var _running 只是"当前是否有构建在跑"的互斥锁, 不属于会话状态,
## 切场景不该把它清零(否则构建途中会再启动第二个构建踩坏源码树)。

## 源码树固定约定在项目同一级目录: <项目根>/../godot_source
## (老 Python 工具也是 `source_dir = "../godot_source"`)。不做设置项: 源码本来就只有一份,
## 让每个项目各填一遍只会让新项目莫名其妙编不动。
const SOURCE_DIR_NAME := "godot_source"

## 产物目录固定为项目根下的 export_templates(与官方模板目录同名, 语义直白)
const OUTPUT_DIR := "export_templates"

const LOG_PATH := "res://.godot/export_template/build.log"
## SCons 子进程自己写的那份日志(用 cmd 的 >> 重定向, 句柄被子进程独占)。
## **绝不能与 LOG_PATH 用同一个文件**: 子进程持有 >> 句柄期间本进程再写同一文件,
## Windows 上 _wfsopen 拿不到写权限, 而编辑器开着
## filesystem/on_save/safe_save_on_backup_then_rename(默认开),
## FileAccess 会先建 build.log<ticks>.tmp 再 ReplaceFile → 失败 → 每次心跳留一个 .tmp,
## 同时弹"无法写入文件…文件正被使用、被锁定或权限不足"。实测一次构建留下 22 个 .tmp。
const RAW_LOG_PATH := "res://.godot/export_template/raw_scons.log"
## 本机可编译的宿主平台映射(跨平台编译需要目标平台工具链, 不在本期范围)
const HOST_PLATFORM := {"Windows": "windows", "Linux": "linuxbsd", "macOS": "macos"}
const TARGET_LABEL := "template_release"

## macOS 模板是 universal 二进制, 但 universal 不是合法的 SCons arch:
## platform/macos/detect.py:96-98 的 supported_arches 只有 x86_64/arm64,
## platform_methods.py:51-57 的 validate_arch 对别的值直接 sys.exit(255)。
## 所以产物架构是合成的 universal, 实际要按 MACOS_BUILD_ARCHES 各编一遍再 lipo 合并。
const MACOS_TEMPLATE_ARCH := "universal"
const MACOS_BUILD_ARCHES := ["arm64", "x86_64"]

## 跨进程构建锁: 源码树是整个机器共用的一份, 两个项目同时点构建会互相把补丁还原掉。
## 锁文件放系统临时目录(不进仓库、不污染源码树), 名字带源码树路径的哈希。
## 指纹不用手写版本号 —— 那需要在改代码时记得同步改数字, 忘了就静默拿旧模板当新鲜。
## 改成把「真正决定产物内容的输入」全部纳入, 其中命令参数与补丁算法直接从内存取:
##   · _scons_args()      SCons 参数表(改参数 → 指纹自动变)
##   · 源码 fingerprint() 里已含 source_head / key / python / scons / compiler / jobs
##   · 本数组           加固补丁改动的引擎源码文件(mtime 变化说明补丁算法或引擎变了)
const RECIPE_FILES := [
	"core/core_builders.py",
	"core/io/file_access_pack.cpp",
	"core/SCsub",
	"SConstruct",
]

const LOCK_PREFIX := "devframework_export_template_"
const LOCK_STALE_SEC := 12 * 60 * 60

static var _running := false
## 日志写失败只警告一次(每次心跳都 push_warning 会刷屏)
static var _log_warned := false   # 进程内互斥(并发会互相踩源码树与 bin/)

var _start_ms := 0
var _lock_path := ""
var _env_prev := {}
var _env_had := {}

## 可编程入口: 返回 {ok, summary, skipped}
static func build_now(platform := "") -> Dictionary:
	if _running:
		return {"ok": false, "summary": "已有构建在跑, 等它结束再启动新的。", "skipped": false}
	var plat := platform if platform != "" else host_platform()
	if plat == "":
		return {"ok": false, "summary": "当前系统不在支持范围(仅 Windows / Linux / macOS 可编译宿主平台模板)。", "skipped": false}
	# 输入没变就直接告诉我, 省掉一次 7 分钟编译
	var why := skip_reason(plat)
	if why == "":
		var text := "无变化, 跳过编译(指纹已记录)\n产物: %s" % output_dir().path_join(ExportTemplateDeployTool.file_name(plat, TARGET_LABEL, template_arch(plat)))
		return {"ok": true, "summary": text, "skipped": true}
	_running = true
	var inst := ExportTemplateBuildTool.new()
	inst._start_ms = Time.get_ticks_msec()
	var summary: Dictionary = await inst._execute(plat)
	_running = false
	return {"ok": bool(summary["ok"]), "summary": String(summary["text"]), "skipped": false}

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

## 产物架构: macOS 固定是合成出来的 universal, 其余平台跟着本机引擎走。
## 模板文件名、构建指纹、导出插件的覆写路径三处必须用同一个值, 否则导出时找不到模板。
static func template_arch(platform := "") -> String:
	var plat := platform if platform != "" else host_platform()
	if plat == "macos":
		return MACOS_TEMPLATE_ARCH
	return host_arch()

## 这次构建要跑几遍 SCons, 每遍一个 arch。macOS 两遍(arm64 + x86_64), 其余平台一遍。
static func build_arches(platform: String) -> Array[String]:
	var out: Array[String] = []
	if platform == "macos":
		for a in MACOS_BUILD_ARCHES:
			out.append(String(a))
	else:
		out.append(host_arch())
	return out

## 本机宿主平台的产物是否已经编好(导出插件与体检都用它判断)
static func template_ready(platform := "") -> bool:
	var plat := platform if platform != "" else host_platform()
	if plat == "":
		return false
	var name := ExportTemplateDeployTool.file_name(plat, TARGET_LABEL, template_arch(plat))
	if name == "":
		return false
	return FileAccess.file_exists(output_dir().path_join(name))

## 构建指纹: 决定这次能不能跳过编译的全部输入。
## 少记任何一项都会留下"源码换了 commit 却复用旧模板"的坑。
## 并行度也要记: MinGW 下 -j>1 会让 SCons 加 -flto=<N>(platform/windows/detect.py:781),
## 产物因此不同; 加了构建缓存(cache_path)同理。
static func fingerprint(platform: String) -> String:
	var src_dir := source_dir()
	var py := ExportTemplateProbeTool.find_python()
	var parts := PackedStringArray([
		"target=" + TARGET_LABEL,
		"platform=" + platform,
		"arch=" + template_arch(platform),
		"source_head=" + ExportTemplateProbeTool.source_head(src_dir),
		"source_version=" + ExportTemplateProbeTool.source_version(src_dir),
		"key=" + ExportTemplateMetaTool.fingerprint(String(ExportTemplateKeyTool.peek().get("key", ""))),
		"python=" + py,
		"scons=" + ExportTemplateProbeTool.scons_version(py),
		"compiler=" + ExportTemplateProbeTool.compiler_on_path(),
		"jobs=" + str(ExportTemplateProbeTool.resolve_jobs(0)),
		# 命令参数表: 改任何一个 scons 参数, 指纹立刻变; 不再靠人同步版本号
		"args=" + _args_stamp(platform),
		# 加固补丁动到的引擎源码: 内容变 = 补丁算法/引擎变了, 必须重编(不看 mtime)
		"recipe=" + _recipe_stamp(src_dir),
		# 启动器源码: 它决定 SCons 被怎么启动, 属于构建配方。取常量而非磁盘文件 ——
		# 文件是派生物, 常量才是真身。改了它就该重编, 不需要手写版本号。
		"launcher=" + BuildStampTool.text_digest(ExportTemplateProbeTool.SCONS_LAUNCHER),
	])
	return BuildStampTool.parts_digest(parts)

## 所有 SCons 遍的参数拼成一个字符串。macOS 两遍各有自己的 arch,
## 只记 host_arch 会让另一片架构的参数改了检测不到。
static func _args_stamp(platform: String) -> String:
	var parts := PackedStringArray()
	for a in build_arches(platform):
		parts.append("[" + a + "] " + _scons_args(platform, a).replace("\n", " "))
	return " ".join(parts)

## 补丁相关引擎源码的**内容**摘要(4 个文件共 91 KB, 实测 1.1 ms)。
##
## 为什么不记 mtime: 加固补丁每次构建都要改写这四个文件、编完再 git checkout 还原 ——
## 每编一次它们的 mtime 就被推到现在。三个项目共用同一份源码树时, 于是谁编谁就把
## 别人的模板判成"输入已变化", 各白编 4~7 分钟(实测: Showdown 04:25 编完, DEV 00:40
## 编出来的模板立刻被判过期, 而 git status 是干净的)。
## 按内容算就完全没有这个问题: 打完补丁再还原, 内容与之前一字不差。
static func _recipe_stamp(src_dir: String) -> String:
	var paths := PackedStringArray()
	for rel in RECIPE_FILES:
		paths.append(src_dir.path_join(rel))
	return BuildStampTool.files_digest(paths)

## 本次产物路径(模板文件本身的绝对路径)
static func template_path(platform: String) -> String:
	var name := ExportTemplateDeployTool.file_name(platform, TARGET_LABEL, template_arch(platform))
	if name == "":
		return ""
	return output_dir().path_join(name)

## 指纹命中且产物存在 → 返回空串(可以跳过); 否则返回不能跳过的原因。
##
## 指纹就记在产物旁边的 .tplmeta 里(见 ExportTemplateMetaTool): 它跟产物同生共死,
## 模板入库就一起入库 —— 换台机器 clone 下来立刻知道"这份模板是不是当前这把钥匙/这份源码编的"。
static func skip_reason(platform: String) -> String:
	if not template_ready(platform):
		return "产物还不存在"
	var tpl := template_path(platform)
	if not FileAccess.file_exists(tpl + ExportTemplateMetaTool.SUFFIX):
		return "模板缺少指纹文件"
	var recorded := ExportTemplateMetaTool.stored_fingerprint(tpl)
	if recorded == "":
		# 旧工具产的模板没有构建指纹, 不知道它是哪份源码编的
		return "模板没有构建指纹(旧模板), 无法判断是否需要重编"
	if recorded != fingerprint(platform):
		return "输入已变化(源码/密钥/工具链)"
	return ""

# ── 跨进程构建锁 ─────────────────────────────────────────────────────
## 锁文件路径: 系统临时目录 + 源码树路径哈希(同一份源码树 → 同一把锁)
static func lock_path() -> String:
	var h := source_dir().replace("\\", "/").to_lower().sha256_text().substr(0, 16)
	return OS.get_temp_dir().path_join(LOCK_PREFIX + h + ".lock")

## 抢锁: 成功返回空串, 失败返回"谁占着"的说明
func _acquire_lock() -> String:
	_lock_path = lock_path()
	if FileAccess.file_exists(_lock_path):
		var text := FileTool.read_text(_lock_path).strip_edges()
		var pid := int(text.split("\n")[0]) if text != "" else 0
		var age := int(Time.get_unix_time_from_system()) - int(FileAccess.get_modified_time(_lock_path))
		var alive := pid > 0 and OS.is_process_running(pid)
		# 进程已死 或 锁太老(进程被强杀时来不及删锁) → 回收
		if alive and age < LOCK_STALE_SEC and pid != OS.get_process_id():
			return "另一个编辑器正在编译这份源码树(PID %d, %d 分钟前)。等它结束再点。" % [pid, maxi(age / 60, 0)]
		DirAccess.remove_absolute(_lock_path)
	FileTool.ensure_dir(_lock_path)
	var f := FileAccess.open(_lock_path, FileAccess.WRITE)
	if f == null:
		return "无法写入构建锁 %s(磁盘只读?)" % _lock_path
	f.store_string("%d\n%s\n%s" % [OS.get_process_id(), source_dir(), Time.get_datetime_string_from_system()])
	f.close()
	return ""

func _release_lock() -> void:
	if _lock_path == "":
		return
	if FileAccess.file_exists(_lock_path):
		var text := FileTool.read_text(_lock_path).strip_edges()
		# 只删自己的锁, 别把别人刚抢到的锁删了
		if text != "" and int(text.split("\n")[0]) == OS.get_process_id():
			DirAccess.remove_absolute(_lock_path)
	_lock_path = ""

# ── 环境变量记账 ─────────────────────────────────────────────────────
## 注入前先记下原值: 直接 unset 会把用户自己的同名变量一起抹掉
func _env_push(name: String, value: String) -> void:
	if not _env_had.has(name):
		_env_had[name] = OS.has_environment(name)
		_env_prev[name] = OS.get_environment(name) if bool(_env_had[name]) else ""
	OS.set_environment(name, value)

func _env_restore_all() -> void:
	for name in _env_had:
		if bool(_env_had[name]):
			OS.set_environment(String(name), String(_env_prev[name]))
		else:
			OS.unset_environment(String(name))
	_env_had.clear()
	_env_prev.clear()

## 主线: 任何一步失败都返回可读原因, 绝不静默跳过
func _execute(platform: String) -> Dictionary:
	_log("━━━━ 加密导出模板构建 ━━━━")
	var plat := platform if platform != "" else host_platform()
	if plat == "":
		return _fail("当前系统不在支持范围(仅 Windows / Linux / macOS 可编译宿主平台模板)。")
	var src_dir := source_dir()
	if not ExportTemplateProbeTool.source_ok(src_dir):
		return _fail("源码树不可用: %s\n约定位置是「项目同级的 %s 目录」, 把 Godot 源码放在那里即可。" % [src_dir, SOURCE_DIR_NAME])
	var python := ExportTemplateProbeTool.find_python()
	if python == "":
		return _fail("找不到 Python。SCons 是 Python 程序, 必须能调用 python 或 python3。")
	if not ExportTemplateProbeTool.scons_ok(python):
		return _fail("SCons 不可用。请先安装: %s -m pip install scons>=%s , 装完再点一次构建。" % [python, ExportTemplateProbeTool.SCONS_MIN])
	_log("源码: " + src_dir)
	var editor_tag := ExportTemplateProbeTool.version_tag()
	var src_tag := ExportTemplateProbeTool.source_version(src_dir)
	_log("版本: 编辑器 %s / 源码树 %s" % [editor_tag, src_tag])
	if src_tag != "" and src_tag != editor_tag:
		_log("注意: 源码树是 %s, 编辑器是 %s —— 模板按源码树版本编, 用当前编辑器导出可能不匹配。" % [src_tag, editor_tag])

	# 密钥: 项目优先(项目 export_credentials.cfg 里那把就是 .pck 已经用的钥匙)
	var resolved := ExportTemplateKeyTool.resolve()
	var key := String(resolved.get("key", ""))
	if key == "":
		return _fail("密钥不可用: 生成后写入 %s 失败。" % ExportTemplateKeyTool.STORE_PATH)
	_log("密钥: %s (来源: %s)" % [ExportTemplateKeyTool.mask(key), ExportTemplateKeyTool.describe_source(String(resolved.get("source", "")))])
	var multi := ExportTemplateKeyTool.project_keys()
	if multi.size() > 1:
		_log("警告: 项目里有 %d 把不同密钥, 本模块用第一把。加密模板只能对上一把钥匙。" % multi.size())

	# 抢跨进程锁: 源码树是机器共用的一份, 两个项目同时编会互相还原补丁
	var busy := _acquire_lock()
	if busy != "":
		return _fail(busy)

	# 上一轮补丁若因异常没还原, 先兜底还原, 否则编出来的模板行为不可预期
	var dirty := ExportTemplateSourceTool.dirty_patched_files(src_dir)
	if not dirty.is_empty():
		_log("源码树残留未还原的补丁: " + ", ".join(dirty) + " —— 先还原")
		for rel in dirty:
			if not ExportTemplateSourceTool.checkout(src_dir, rel):
				return _fail("还原 %s 失败(源码树可能被占用)。请手工 git checkout 后重试。" % rel)
	# 构建前也清一次: 上一轮若在收尾前被打断, 明文密钥还留在源码树里
	ExportTemplateSourceTool.clean_generated(src_dir)

	# 编译前加固(恒开): 隐藏明文密钥 + 两处 memcpy 改运行时还原
	# 先在 GDScript 里把掩码还原算法自检一遍, 算法不一致就绝不改源码
	var probe_seed: PackedInt32Array = ExportTemplateHardenTool.random_seed()
	if not ExportTemplateHardenTool.verify(key, probe_seed):
		return _fail("密钥加固自检失败: GDScript 侧掩码还原结果与密钥不一致, 已中止(源码未被修改)。")
	var patched: Dictionary = ExportTemplateHardenTool.apply(src_dir, key)
	if not bool(patched.get("ok", false)):
		return _fail("密钥加固失败: %s" % patched.get("reason", "未知原因"))
	_log("密钥加固: 已改 " + ", ".join(patched.get("patched", [])) + " (明文密钥不进二进制)")

	var arch := template_arch(plat)
	var arches := build_arches(plat)
	# 密钥只走环境变量: core/SCsub:190 只认 env, 命令行传 script_encryption_key= 无效
	_env_push(ExportTemplateKeyTool.ENV_BUILD_KEY, key)
	# PATH: 只有系统 PATH 上根本没有编译器时才把探到的 MinGW 前置, 见 build_path() 的注释
	var build_env := {ExportTemplateKeyTool.ENV_BUILD_KEY: key}
	var path_now := ExportTemplateProbeTool.build_path()
	if path_now != "" and path_now != OS.get_environment("PATH"):
		_env_push("PATH", path_now)
		build_env["PATH"] = path_now
		_log("PATH: 已前置 " + ExportTemplateProbeTool.mingw_bin())
	var proc := ExportTemplateProcessTool.new(self)
	var result: Dictionary = {}
	# macOS 没有 arch=universal(见 MACOS_BUILD_ARCHES 的注释): 同一份已打补丁的源码
	# 按架构各编一遍, 两遍只差 arch 参数, 任何一遍失败就整体失败。
	for i in arches.size():
		var pass_arch := arches[i]
		var cmd := _scons_command(python, plat, pass_arch)
		if arches.size() > 1:
			_log("编译 %d/%d 遍: arch=%s" % [i + 1, arches.size(), pass_arch])
		_log("命令: " + cmd)
		result = await proc.run_scons(src_dir, cmd, _abs(RAW_LOG_PATH), build_env)
		if not bool(result.get("ok", false)):
			break
	# 环境用完即还, 不留到后续命令
	_env_restore_all()

	# 无论成败都还原源码树, 否则下次构建会以为源码脏了
	_restore_source(src_dir)

	if not bool(result.get("ok", false)):
		var reason := String(result.get("reason", "SCons 退出码 %s" % result.get("exit_code", "?")))
		return _fail("编译失败: %s\n日志: %s" % [reason, LOG_PATH])

	_log("编译完成, 正在落地产物…")
	var found: Dictionary
	if plat == "macos":
		# 两片 per-arch 产物 → lipo → bin/godot.macos.<target>.universal, 再当主产物落地
		var made := ExportTemplateDeployTool.assemble_macos(src_dir, TARGET_LABEL, arches)
		if not bool(made.get("ok", false)):
			return _fail("合并 universal 二进制失败: %s" % made.get("reason", ""))
		_log("universal: 已合并 %s (%.1f MB)" % [", ".join(PackedStringArray(arches)), float(made.get("mbytes", 0.0))])
		found = {"main": String(made.get("path", ""))}
	else:
		found = ExportTemplateDeployTool.find_output(src_dir, plat, TARGET_LABEL, arch)
	if found.is_empty():
		return _fail("bin/ 下没有 %s 的产物, 编译似乎没有真正产出文件。" % plat)
	var deployed := ExportTemplateDeployTool.deploy(found, output_dir(), plat, TARGET_LABEL, arch, src_dir)
	if not bool(deployed.get("ok", false)):
		return _fail("产物落地失败: %s" % deployed.get("reason", ""))
	# 记下这份模板的身份: 源码树版本 / 密钥指纹 / 是否加固。
	# 导出时拿它对账, 免得"导出成功、启动崩 MD5"(模板与 .pck 用的不是同一把钥匙)。
	var tpl_name := String(deployed.get("name", ""))
	# 指纹与模板身份写在同一份 sidecar: 它描述的就是这个文件, 所以必须和它放一起
	ExportTemplateMetaTool.write(output_dir(), tpl_name, plat, arch, key, src_tag, fingerprint(plat))
	var names: Array[String] = []
	for f in deployed.get("files", []):
		names.append("%s (%.1f MB)" % [String((f as Dictionary)["dst"]).get_file(), float((f as Dictionary)["mbytes"])])
	var elapsed := (Time.get_ticks_msec() - _start_ms) / 1000.0
	var tail := ""
	if plat == "macos":
		# 说清耗时与形态: universal 是两遍编译 lipo 出来的, 产物是整包 zip 而不是单二进制
		tail = "\nmacOS 模板 = arm64 + x86_64 各编一遍再 lipo 成 universal, 打成含 macos_template.app 外壳的整包 zip。"
	if ExportTemplatePresetTool.problem() != "":
		tail += "\n注意: " + ExportTemplatePresetTool.problem()
	var text := "构建成功(%s %s %s, 用时 %.1f 分)\n产物: %s\n目录: %s\n密钥: %s (来源: %s)\n日志: %s\n下一步: 导出时 custom_template/release 与 /debug 都由 ExportTemplatePresetFilter 自动接管。%s" % [
		plat, TARGET_LABEL, arch, elapsed / 60.0, ", ".join(names), output_dir(),
		ExportTemplateKeyTool.mask(key), ExportTemplateKeyTool.describe_source(String(resolved.get("source", ""))),
		LOG_PATH + " (SCons 原始输出: " + RAW_LOG_PATH + ")", tail,
	]
	toast("加密导出模板已生成: %s (%.1f 分钟)" % [tpl_name, elapsed / 60.0])
	return {"ok": true, "text": text}

## 还原加固补丁 + 清掉源码树里的明文密钥 + 放锁(尽力而为, 失败要吼出来)
func _restore_source(src_dir: String) -> void:
	var bad: Array[String] = []
	for rel in ExportTemplateSourceTool.PATCHED_FILES:
		if ExportTemplateSourceTool.is_dirty(src_dir, rel):
			if not ExportTemplateSourceTool.checkout(src_dir, rel):
				bad.append(rel)
	# 关键: core/SCsub:196 的 env.CommandNoCache 会把 SCRIPT_AES256_ENCRYPTION_KEY 展开成
	# core/script_encryption_key.gen.cpp 里的明文数组, 而且就写在**源码树**里。
	# 谎言之下的加固等于白做 —— 编译一结束立刻删掉它。
	ExportTemplateSourceTool.clean_generated(src_dir)
	_release_lock()
	if bad.is_empty():
		_log("源码已还原: " + ", ".join(ExportTemplateSourceTool.PATCHED_FILES) + " (并清掉生成的密钥源文件)")
	else:
		_log("警告: 这些文件没能自动还原, 请手工 git checkout: " + ", ".join(bad))

## SCons 命令行: 只发 4.7 真实存在的参数。
## 旧版工具里的 pch=yes / ccache=yes / cache_dir= / strip=yes / script_encryption_key= 在 4.7 的
## SConstruct 里根本不存在(见 SConstruct:161-310 的选项表), 会被静默忽略。
## tools= 也不再发: 4.7 没有这个选项, TOOLS_ENABLED 由 target 决定(SConstruct:548-549)。
## d3d12 也不再发: platform/windows/detect.py:294 的 Defaults 里本来就是 True。
## SCons 参数表(**不含** python 与启动器路径: 那两个进指纹的其它字段)。
## 单独抽出来是为了让指纹直接覆盖它 —— 改这里任何一个参数, 指纹自动变, 不需要
## 维护一个手写的 'tool=1.1' 版本号。
static func _scons_args(platform: String, arch: String) -> String:
	var args := PackedStringArray()
	args.append("platform=" + platform)
	args.append("target=" + TARGET_LABEL)
	if arch != "":
		args.append("arch=" + arch)
	# production=yes 展开为 use_static_cpp + debug_symbols=no + lto=auto(SConstruct:674-680)
	args.append("production=yes")
	if platform == "windows":
		args.append("use_mingw=yes")
	args.append("-j%d" % ExportTemplateProbeTool.resolve_jobs(0))
	return "\n".join(args)

func _scons_command(python: String, platform: String, arch: String) -> String:
	# 启动器 + site 目录: 用 sys.path.append 而不是 PYTHONPATH, 见 ExportTemplateProbeTool.SCONS_LAUNCHER 的注释
	# site 为空时用 "-" 占位: 传空串会在拼接处消失, 让后面的 scons 参数整体错位
	var site := ExportTemplateProbeTool.scons_site(python)
	var head: Array[String] = [_q(_abs(ExportTemplateProbeTool.LAUNCHER_PATH)), _q(site if site != "" else "-")]
	for a in _scons_args(platform, arch).split("\n"):
		if a != "":
			head.append(a)
	return "%s %s" % [_q(python), " ".join(head)]

## 命令行参数加引号: 项目路径常含空格("DEV Framework"), 不加引号 cmd 会在空格处截断命令
func _q(s: String) -> String:
	if s == "" or not s.contains(" "):
		return s
	return "\"%s\"" % s

## res:// 与 user:// 都能直接 globalize; 静态/实例上下文共用一份(只留静态版,
## 实例方法也能调静态方法, 没必要写两个名字)。
static func _abs(p: String) -> String:
	return ProjectSettings.globalize_path(p)

## 编辑器顶部提示(非模态); 非编辑器进程静默跳过。
## 做成 static: 三个入口 + 构建本体原本各抄了一份 8 行的同款函数
static func toast(text: String) -> void:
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
	_log("失败: " + reason)
	# 失败也要还原源码树并放锁, 免得用户随手再点一次时源码还是脏的、锁还占着。
	# 注意不能只看 _harden_applied: 加固可能只写成功一半就失败返回, 那时源码同样是脏的。
	var src_dir := source_dir()
	if src_dir != "" and ExportTemplateProbeTool.source_ok(src_dir):
		_restore_source(src_dir)
	else:
		_env_restore_all()
		_release_lock()
	return {"ok": false, "text": "构建失败\n" + reason + "\n修复后再次运行即可重试。"}

## 心跳: 编译静默期也要让日志看见"还活着"(之前写 state.txt, 但没有任何读者)
func _beat(text: String) -> void:
	_log(text)

## 输出实时回显 + 追加镜像到 build.log(编辑器重启后仍可查)
func _log(text: String) -> void:
	if text == "":
		return
	print(text)
	# 日志写不进去不该中断构建: 输出已经 print 到编辑器输出面板了, 文件只是方便事后查。
	# 早期实现每次心跳都 FileAccess.open(WRITE), 一旦文件被别人占着就抛引擎错误 →
	# 编辑器反复弹"无法写入文件"直到构建结束。现在静默降级 + 记一次警告。
	var path := _abs(LOG_PATH)
	FileTool.ensure_dir(path)
	var f := FileAccess.open(path, FileAccess.READ_WRITE)
	if f == null:
		f = FileAccess.open(path, FileAccess.WRITE)   # 文件不存在时先创建(READ_WRITE 不建文件)
	if f == null:
		if not _log_warned:
			_log_warned = true
			push_warning("导出模板: build.log 暂时写不进去(已有其它进程占用), 后续日志只回显到编辑器输出面板。")
		return
	f.seek_end()
	f.store_string(text + "\n")
	f.close()
