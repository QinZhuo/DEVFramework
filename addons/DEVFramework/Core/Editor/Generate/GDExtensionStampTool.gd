@tool
class_name GDExtensionStampTool
extends RefCounted

## 构建指纹: 产物旁边一份 [code]<产物名>.buildinfo[/code], 记下"这堆字节是用什么编出来的"。
##
## 为什么需要它: 判断"要不要重编"的唯一正确依据是**内容**(源码 + 编译参数 + 依赖的构建脚本),
## 而不是 mtime, 也不是"本项目有没有构建缓存"。后两者只答得出"这个项目编过没有",
## 答不出"代码变没变" —— 于是同一份源码会在每个项目里各编一遍
## (实测三项目编出的 ecs_core.cpp.obj 与 class_db.cpp.obj 逐字节相同)。
##
## 为什么放产物旁边: [code]addons/<插件>/Native[/code] 在多个项目里是**同一个物理目录**
## (junction), 所以 sidecar 天然跨项目共享 —— A 项目编过, B 项目打开就知道, 不必再编。
## 文件名不以点开头(避开 .gitignore 的 [code]`.*`[/code]), 进不进版本库由各项目决定。

const SUFFIX := ".buildinfo"
## 参与指纹的源码扩展名: 头文件也必须算, 只改 .h 同样会改变产物。
const SRC_EXTS := [".cpp", ".h", ".hpp", ".c", ".cc", ".cxx", ".inl"]
## godot-cpp 的构建脚本变了(升 API/改编译选项)产物就变, 必须进指纹。
## 只取 CMakeLists + cmake/*.cmake(12 个文件约 75 ms); gdextension/*.json 是生成表,
## 6.6 MB 却与产物内容无关(只影响绑定了哪些类, 而那是 API 版本决定的), 不参与。
const DEP_DIR := "cmake"
const DEP_EXTS := [".cmake", ".txt"]
const GODOT_CPP_DIR := "godot-cpp"

## 编译参数里真正决定产物内容的部分; 其余(输出目录/项目根)与内容无关, 不参与。
const FLAG_KEEP := "add_compile_options|target_compile_options|target_link_libraries" \
		+ "|CMAKE_CXX_VISIBILITY_PRESET|CMAKE_VISIBILITY_INLINES_HIDDEN|CXX_STANDARD" \
		+ "|GODOTCPP_API_VERSION|GODOTCPP_TARGET|cmake_minimum_required"

## sidecar 路径 = 被判定那个文件的完整路径 + SUFFIX。
static func stamp_path(artifact_path: String) -> String:
	return artifact_path + SUFFIX

## 读 sidecar 里记的指纹; 不存在/读不了/格式不符一律返回 ""。
static func read(artifact_path: String) -> String:
	var path := stamp_path(artifact_path)
	if not FileAccess.file_exists(path):
		return ""
	var cfg := ConfigFile.new()
	if cfg.load(path) != OK:
		return ""
	return String(cfg.get_value("build", "fingerprint", ""))

## 写 sidecar。指纹为空(计算失败)时不写, 免得留下一个"永远匹配"的坏记录。
static func write(artifact_path: String, fp: String, source_version := "") -> bool:
	if fp == "":
		return false
	var cfg := ConfigFile.new()
	cfg.set_value("build", "fingerprint", fp)
	cfg.set_value("build", "godot", source_version)
	cfg.set_value("build", "built_at", Time.get_datetime_string_from_system(false, true))
	# 写的人只用于排障, 不参与判定
	cfg.set_value("build", "built_by", OS.get_name() + " " + Engine.get_architecture_name())
	return cfg.save(stamp_path(artifact_path)) == OK

## 指纹 = sha256(源码内容 + 编译参数内容 + godot-cpp 构建脚本内容)。
## 三者任一变化产物就会变; 与项目路径、时间戳、输出目录一概无关。
## 返回 "" 表示算不出来(源码目录无效/未生成构建配置), 调用方据此退回"编译".
static func compute(source_dir_abs: String, target: String, cmake_abs: String) -> String:
	var src_files := collect_sources(source_dir_abs)
	if src_files.is_empty():
		return ""
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	_feed(ctx, "src\n")
	for f in src_files:
		# 参与的是**文件名 + 内容**, 不是绝对路径: 三个项目共用同一份源码时哈希必须相同。
		_feed(ctx, String(f).get_file())
		_feed(ctx, FileAccess.get_file_as_bytes(f))
	_feed(ctx, "flags\n")
	_feed(ctx, flag_text(cmake_abs, target))
	_feed(ctx, "dep\n")
	_feed(ctx, dep_digest(cmake_abs))
	return ctx.finish().hex_encode()

## 该插件自己的源文件(绝对路径, 已排序)。
static func collect_sources(source_dir_abs: String) -> PackedStringArray:
	var exts := PackedStringArray(SRC_EXTS)
	var out := FileTool.list_files(source_dir_abs, exts, true, false)
	var arr := Array(out)
	arr.sort()
	return PackedStringArray(arr)

## 从生成的 CMakeLists 里抽出"与产物内容有关"的编译参数, 并把项目相关路径抹平。
## 抹平是必须的: -ffile-prefix-map 的值里带项目绝对路径, 不抹的话三项目哈希永远不同,
## 而它恰恰是**让产物跨项目一致**的那个选项 —— 抹掉之后表达的正是"编译行为相同"。
static func flag_text(cmake_abs: String, target: String) -> String:
	if not FileAccess.file_exists(cmake_abs):
		return ""
	var text := FileAccess.get_file_as_string(cmake_abs)
	text = normalize_paths(text)
	var re := RegEx.new()
	re.compile("^\\s*(" + FLAG_KEEP + ")")
	# 分段必须基于**原始行**: 段标记(# ---- <target> ----)本身不匹配 FLAG_KEEP,
	# 若先过滤再分段, 标记全被丢掉 → 所有插件段都被当成"全局段"混进来,
	# 于是"只有一个插件的项目"与"有多个插件的项目"算出不同的哈希(实测踩过)。
	var marker := "# ---- %s ----" % target
	var section := ""   # ""=全局段(第一个段标记之前), target=本插件段, "other"=别人的段
	var out: Array[String] = []
	for raw in text.split("\n"):
		var line := raw.strip_edges()
		if line.begins_with("# ---- "):
			section = target if line == marker else "other"
			continue
		# 注释只是给人看的解释文字, 改注释不该触发重编
		if line == "" or line.begins_with("#"):
			continue
		if section == "other":
			continue
		if re.search(line) == null:
			continue
		out.append(line)
	return "\n".join(out)

## godot-cpp 构建脚本摘要: 升 API 版本、改编译选项都会改产物, 必须进指纹。
## 目录固定为 <项目同级>/godot-cpp/{CMakeLists.txt, cmake/*.cmake}。
static func dep_digest(cmake_abs: String) -> String:
	var root := project_root_of(cmake_abs)
	if root == "":
		return ""
	var gc := root.get_base_dir().path_join(GODOT_CPP_DIR)
	var files: Array[String] = []
	var top := gc.path_join("CMakeLists.txt")
	if FileAccess.file_exists(top):
		files.append(top)
	var dep := gc.path_join(DEP_DIR)
	if DirAccess.dir_exists_absolute(dep):
		for f in FileTool.list_files(dep, PackedStringArray(DEP_EXTS), false, false):
			files.append(f)
	if files.is_empty():
		return ""
	files.sort()
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	for f in files:
		ctx.update(String(f).get_file().to_utf8_buffer())
		ctx.update(FileAccess.get_file_as_bytes(f))
	return ctx.finish().hex_encode()

## 一行人话, 供日志/体检输出(不参与判定)。
static func describe(artifact_path: String) -> String:
	var path := stamp_path(artifact_path)
	if not FileAccess.file_exists(path):
		return "无构建指纹(尚未用本工具编译过, 或指纹文件被删)"
	var cfg := ConfigFile.new()
	if cfg.load(path) != OK:
		return "构建指纹文件无法解析: " + path
	return "构建指纹 %s (godot %s, %s)" % [
		String(cfg.get_value("build", "fingerprint", "")).substr(0, 16),
		String(cfg.get_value("build", "godot", "?")),
		String(cfg.get_value("build", "built_at", "?")),
	]

## 从 <项目>/.godot/gdextension_build/src/CMakeLists.txt 向上找到项目根。
## 用"含 project.godot"而不是数层数: 构建区位置变过多次(先 gdextension/, 后 .godot/…),
## 数层数迟早会错, 认标志文件不会。
static func project_root_of(cmake_abs: String) -> String:
	var dir := cmake_abs.get_base_dir()
	for _i in 6:
		if FileAccess.file_exists(dir.path_join("project.godot")):
			return dir
		var up := dir.get_base_dir()
		if up == dir:
			break
		dir = up
	return ""

## 把"与项目位置有关"的部分抹成占位符, 只留下"编译行为"。
## 用正则而不是"找到项目根再字符串替换": 后者依赖能从路径反推出项目根,
## 而 user:// 下的构建目录反推不出来 —— 那种情况下会静默不抹平, 同一份代码在不同
## 项目里算出不同哈希(实测踩过: 单插件项目与多插件项目哈希不一致)。
static func normalize_paths(text: String) -> String:
	var out := text
	# -ffile-prefix-map=<任意绝对路径>=/build|/godot-cpp
	for tail in ["/build", "/godot-cpp"]:
		var re := RegEx.new()
		re.compile("-ffile-prefix-map=([^\\s\"'\n]+)" + tail.replace("/", "\\/"))
		out = re.sub(out, "-ffile-prefix-map=<PATH>" + tail, true)
	return out

## HashingContext.update 收到空 buffer 会报 Condition "len == 0"(引擎侧 ERR)
## 并让整条指纹失败, 故空内容一律跳过 —— 空文件对指纹没有贡献。
static func _feed(ctx: HashingContext, data) -> void:
	if data is String:
		if String(data).is_empty():
			return
		ctx.update(String(data).to_utf8_buffer())
		return
	var bytes: PackedByteArray = data
	if not bytes.is_empty():
		ctx.update(bytes)
