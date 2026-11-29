extends TestCase

## MCP 文件工具的乐观并发契约(write_file 的 if_match / conflict / 整份替换)。
##
## 为什么单独立一个用例文件: 这几条性质直接决定"多个 agent / 多个子代理同时改同一工程"会不会
## 静默丢更新, 而它们在重构里极容易被改回"直接 FileAccess.WRITE 覆盖":
## 1) read_file / read_file(probe=true) / write_file 都回 content_hash, 同内容哈希稳定;
## 2) if_match 不成立时必须"一个字节都不写", 并回结构化 conflict(带 current_hash 与 wrote_bytes=0);
## 3) 覆盖写是"临时文件 + rename"的整份替换: 不残留临时文件, 旧内容也不会变成半份。

const _BASE := "user://_test_mcp_optimistic"
const MCPFileTools := preload("res://addons/DEVFramework/MCP/MCPFileTools.gd")


func cleanup() -> void:
	_remove_dir_recursive(_BASE)


## -- 哈希: 读 / 探 / 写三处都必须给, 且同内容稳定 --
func test_content_hash_exposed_everywhere() -> void:
	var p := _BASE + "/hash.txt"
	var w := _write({"path": p, "content": "alpha"})
	assert_false(_is_err(w), "首次写入应成功")
	var h := _hash_of(w)
	assert_true(h.begins_with("sha256:"), "写入结果应回 sha256 哈希, got=%s" % h)
	assert_eq(_hash_of(_read(p)), h, "读回的哈希应与写入返回的一致")
	assert_eq(_hash_of(MCPFileTools._handle_read_file({"path": p, "probe": true})), h, "probe 也应回同一哈希")
	assert_eq(_hash_of(_read(p)), h, "内容未变时哈希应稳定")


## -- if_match 命中: 正常写入, 并给出 previous_hash 与新的 content_hash --
func test_if_match_success() -> void:
	var p := _BASE + "/ok.txt"
	var h1 := _hash_of(_write({"path": p, "content": "one"}))
	var w := _write({"path": p, "content": "two", "if_match": h1})
	assert_false(_is_err(w), "if_match 命中时应允许写入")
	assert_eq(_content(p), "two", "内容应为新值")
	assert_eq(str(_sc(w).get("previous_hash", "")), h1, "应回写前哈希")
	var h2 := _hash_of(w)
	assert_ne(h2, h1, "内容变了哈希应变")
	assert_eq(_hash_of(_read(p)), h2, "回的新哈希应与磁盘一致")


## -- 裸 hex(缺 sha256: 前缀)也该接受: 调用方常把哈希复制/截断后带回来 --
func test_if_match_accepts_bare_hex() -> void:
	var p := _BASE + "/bare.txt"
	var h := _hash_of(_write({"path": p, "content": "one"}))
	var bare := h.substr("sha256:".length())
	assert_false(_is_err(_write({"path": p, "content": "two", "if_match": bare})), "缺前缀的哈希应被接受")
	assert_eq(_content(p), "two", "内容应为新值")


## -- 冲突: 一个字节都不写, 并把当前哈希交回去供合并 --
func test_conflict_writes_nothing_and_returns_current_hash() -> void:
	var p := _BASE + "/conflict.txt"
	var stale := _hash_of(_write({"path": p, "content": "mine"}))
	# 模拟"另一个调用方"在我们读取之后整份覆盖了它
	assert_false(_is_err(_write({"path": p, "content": "other"})), "第二个写者(无条件)应成功")
	var w := _write({"path": p, "content": "mine-again", "if_match": stale})
	assert_true(_is_err(w), "if_match 已失效时必须失败")
	assert_eq(str(w.get("error_category", "")), "conflict", "应归为 conflict 而不是 validation")
	assert_true(bool(w.get("is_retryable", false)), "conflict 应标记为可恢复(重新读+合并后可重试)")
	var sc := _sc(w)
	assert_eq(int(sc.get("wrote_bytes", -1)), 0, "冲突时写入字节数必须为 0")
	assert_eq(str(sc.get("current_hash", "")), _hash_of(_read(p)), "应回当前 content_hash 供合并")
	assert_eq(_content(p), "other", "冲突时绝不能改动别人的内容")


## -- "*": 必须已存在(只改不建) --
func test_if_match_star_requires_existing() -> void:
	var p := _BASE + "/star.txt"
	assert_eq(str(_write({"path": p, "content": "x", "if_match": "*"}).get("error_category", "")), "conflict", "文件不存在时 \"*\" 应冲突")
	assert_false(FileAccess.file_exists(p), "冲突时不应顺手把文件建出来")
	assert_false(_is_err(_write({"path": p, "content": "x"})), "先正常创建")
	assert_false(_is_err(_write({"path": p, "content": "y", "if_match": "*"})), "已存在时 \"*\" 应允许写入")
	assert_eq(_content(p), "y", "内容应为新值")


## -- "absent": 安全新建, 只允许第一次成功 --
func test_if_match_absent_creates_once() -> void:
	var p := _BASE + "/absent.txt"
	assert_false(_is_err(_write({"path": p, "content": "first", "if_match": "absent"})), "文件不存在时 absent 应允许")
	var second := _write({"path": p, "content": "second", "if_match": "absent"})
	assert_eq(str(second.get("error_category", "")), "conflict", "文件已存在时 absent 应冲突")
	assert_eq(_content(p), "first", "第二次绝不能覆盖第一次")


## -- 整份替换: 覆盖写后目录里只该剩目标文件 --
func test_overwrite_leaves_no_temp_file() -> void:
	var p := _BASE + "/atomic.txt"
	assert_false(_is_err(_write({"path": p, "content": "one"})), "首写应成功")
	assert_false(_is_err(_write({"path": p, "content": "two-longer"})), "覆盖写应成功")
	assert_eq(_content(p), "two-longer", "覆盖后内容应为新值")
	var names := _list(_BASE)
	assert_eq(names, ["atomic.txt"], "目录里只应剩目标文件(临时/旧版文件都必须清掉), got=%s" % str(names))


## -- append: 保留前缀, 哈希随之更新(实现是整份替换) --
func test_append_keeps_prefix_and_updates_hash() -> void:
	var p := _BASE + "/append.txt"
	var h1 := _hash_of(_write({"path": p, "content": "abc"}))
	var w := _write({"path": p, "content": "de", "mode": "append"})
	assert_false(_is_err(w), "追加应成功")
	assert_eq(_content(p), "abcde", "追加应保留原内容")
	var h2 := _hash_of(w)
	assert_ne(h2, h1, "追加后哈希应变化")
	assert_eq(_hash_of(_read(p)), h2, "追加结果的哈希应与磁盘一致")
	assert_eq(int(_sc(w).get("size", -1)), 5, "size 应为字节数")


## -- dry_run: 条件不成立也要提前说清楚, 且绝不落盘 --
func test_dry_run_reports_condition_without_writing() -> void:
	var p := _BASE + "/dry.txt"
	var h1 := _hash_of(_write({"path": p, "content": "one"}))
	var ok := _write({"path": p, "content": "two", "if_match": h1, "dry_run": true})
	assert_false(_is_err(ok), "条件成立的预演不应报错")
	assert_eq(str(_sc(ok).get("current_hash", "")), h1, "预演应说明当前哈希")
	assert_true(bool(_sc(ok).get("condition_ok", false)), "预演应说明条件成立")
	assert_eq(_content(p), "one", "预演不能改文件")
	var stale := _write({"path": p, "content": "three", "if_match": "sha256:0000000000000000000000000000000000000000000000000000000000000000", "dry_run": true})
	assert_eq(str(stale.get("error_category", "")), "conflict", "条件不成立的预演也应回 conflict")
	assert_eq(_content(p), "one", "预演的冲突也不能改文件")


func _write(args: Dictionary) -> Dictionary:
	return MCPFileTools._handle_write_file(args)


func _read(path: String) -> Dictionary:
	return MCPFileTools._handle_read_file({"path": path})


func _is_err(res: Dictionary) -> bool:
	return bool(res.get("is_error", false))


func _sc(res: Dictionary) -> Dictionary:
	var v: Variant = res.get("structuredContent", {})
	return v if v is Dictionary else {}


func _hash_of(res: Dictionary) -> String:
	return str(_sc(res).get("content_hash", ""))


func _content(path: String) -> String:
	return FileAccess.get_file_as_string(path)


func _list(dir_path: String) -> Array:
	var out := []
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return out
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "":
		if not dir.current_is_dir():
			out.append(entry)
		entry = dir.get_next()
	dir.list_dir_end()
	out.sort()
	return out


static func _remove_dir_recursive(dir_path: String) -> void:
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "":
		if dir.current_is_dir():
			_remove_dir_recursive(dir_path.path_join(entry))
		else:
			dir.remove(entry)
		entry = dir.get_next()
	dir.list_dir_end()
	DirAccess.remove_absolute(dir_path)
