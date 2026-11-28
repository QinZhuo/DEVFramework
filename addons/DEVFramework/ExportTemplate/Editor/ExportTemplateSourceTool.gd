@tool
class_name ExportTemplateSourceTool
extends RefCounted

## 引擎源码树的前置与收尾处理: 构建前确认干净、构建后还原加固补丁、清掉本轮生成的密钥源文件。

## 会被加固补丁改到的文件(构建前若仍有未提交改动, 说明上一轮没还原干净)
## - core/core_builders.py: 让密钥数组生成成全零
## - core/io/file_access_pack.cpp: 两处 memcpy 换成运行时还原
const PATCHED_FILES := ["core/core_builders.py", "core/io/file_access_pack.cpp"]

## 构建过程中会生成、且**含明文密钥**的文件。
## core/SCsub:196 用 env.CommandNoCache 把 SCRIPT_AES256_ENCRYPTION_KEY 展开进
## core/script_encryption_key.gen.cpp(4.7 的生成位置就在源码树, 不在构建目录),
## 内容是 uint8_t script_encryption_key[32] = { 163, 210, ... } 的明文十进制数组。
## .gitignore:33 的 *.gen.* 只挡住提交, 挡不住"能读这个目录的人/备份/同步盘"。
## 所以构建收尾必须删掉它 —— 否则加固只抹了二进制, 源码树里留了一份更易读的。
const GENERATED_KEY_FILES := ["core/script_encryption_key.gen.cpp"]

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

## 删掉构建生成的明文密钥源文件(构建前后都该调)。返回删掉了几个。 */
static func clean_generated(source_dir: String) -> int:
	var n := 0
	for rel in GENERATED_KEY_FILES:
		var p := source_dir.path_join(rel)
		if FileAccess.file_exists(p):
			if DirAccess.remove_absolute(p) == OK:
				n += 1
	return n

## 源码树里是否还残留明文密钥源文件(体检用)
static func has_generated_key(source_dir: String) -> bool:
	for rel in GENERATED_KEY_FILES:
		if FileAccess.file_exists(source_dir.path_join(rel)):
			return true
	return false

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
