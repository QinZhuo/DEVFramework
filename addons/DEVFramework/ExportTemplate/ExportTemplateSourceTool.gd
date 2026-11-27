@tool
class_name ExportTemplateSourceTool
extends RefCounted

## 引擎源码树的前置处理: 构建前确认干净、构建后还原加固补丁、清掉本轮生成的中间文件。

## 会被加固补丁改到的文件(构建前若仍有未提交改动, 说明上一轮没还原干净)
## - core/core_builders.py: 让密钥数组生成成全零
## - core/io/file_access_pack.cpp: 两处 memcpy 换成运行时还原
const PATCHED_FILES := ["core/core_builders.py", "core/io/file_access_pack.cpp"]

## 源码树里仍有未提交改动的补丁文件
static func dirty_patched_files(source_dir: String) -> Array[String]:
	var out: Array[String] = []
	for rel in PATCHED_FILES:
		if is_dirty(source_dir, rel):
			out.append(rel)
	return out

## git status --porcelain <rel> 是否非空
static func is_dirty(source_dir: String, rel: String) -> bool:
	var git := git_binary()
	if git == "":
		return false
	var out: Array = []
	var code := OS.execute(git, PackedStringArray(["-C", source_dir, "status", "--porcelain", "--", rel]), out, true)
	if code != 0:
		return false
	for line in out:
		if String(line).strip_edges() != "":
			return true
	return false

## git checkout 还原指定文件, 成功返回 true
static func checkout(source_dir: String, rel: String) -> bool:
	var git := git_binary()
	if git == "":
		return false
	var out: Array = []
	return OS.execute(git, PackedStringArray(["-C", source_dir, "checkout", "--", rel]), out, true) == 0

## 清掉上一轮可能残留的密钥源文件(4.7 实际生成在构建目录, 此处只兜底历史产物)
static func clean_generated(source_dir: String) -> void:
	var stale := source_dir.path_join("core/script_encryption_key.gen.cpp")
	if FileAccess.file_exists(stale):
		DirAccess.remove_absolute(stale)

## git 可执行文件(Windows 常见安装路径兜底), 找不到返回空
static func git_binary() -> String:
	if _has_exe("git"):
		return "git"
	for p in ["C:/Program Files/Git/bin/git.exe", "C:/Program Files (x86)/Git/bin/git.exe"]:
		if FileAccess.file_exists(p):
			return p
	return ""

static func _has_exe(prog: String) -> bool:
	var out: Array = []
	return OS.execute(prog, PackedStringArray(["--version"]), out, true) == 0
