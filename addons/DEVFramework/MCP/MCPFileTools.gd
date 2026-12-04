@tool
extends RefCounted

## ======= 文件操作域 =======
## 工具面: read_file(含 probe) / write_file(含 mode, if_match) / delete_file / move_file。
##   - 追加与覆盖是同一件事的两种模式, 故 write_file(mode=overwrite|append) 一个入口;
##   - "删之前先探一下"是读动作, 故 read_file(probe=true) 顺带回答存在性, 不单独占一个工具。
##   - **乐观并发**: 读返回 content_hash, 写可带 if_match —— 多个调用方(多 AI/多子代理)同时
##     改同一工程时, "后写者整份覆盖前者且不报错" 变成一次可恢复的 conflict。
## 依赖: MCPResult(响应封装) + MCPToolContract(请求 schema 工厂)。**必须带 @tool 且不声明 class_name**。
## 写路径守卫与 dry_run 不是冗余检查: 漏一次就能删错东西或损坏工程, 且**不报错**。
const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")
const MCPToolContract := preload("res://addons/DEVFramework/MCP/MCPToolContract.gd")
const MCPEditorEnv := preload("res://addons/DEVFramework/MCP/MCPEditorEnv.gd")


## ======= 域注册入口 =======

## -- 文件操作 --
static func register(add_tool: Callable) -> void:
	add_tool.call("read_file",
		"读取文件内容(UTF-8)。返回内容与大小。大文件分段读: offset=起始字符下标(单位是**字符**不是字节), limit=本次最多返回字符数(默认0=不限); 返回的 next_char_offset=-1 表示已读完, 否则把它作为下次 offset 传入即可续读(同 get_logs 的 since/next 约定)。只想探存在性/大小而不读内容时传 probe=true(文件或目录都行)。同时返回整文件 content_hash(sha256)与 modified_time —— 写入时把它当 if_match 传回即可发现「我读之后别人改过」; 同一份文件重复读时传 if_match=上次的 hash, 没变就只回 {unchanged:true}。",
		MCPToolContract.read_file(),
		_handle_read_file)

	add_tool.call("write_file",
		"写入内容到文件(不存在则创建, 含目录)。mode=overwrite(默认)整份覆盖、不可撤销; mode=append 追加到末尾。**并发安全**: if_match 传上次读到的 content_hash 时仅在内容未被别人改过时写入, 不匹配返回 error_category=conflict 且不写任何字节; if_match=\"absent\" 安全新建, \"*\" 要求文件已存在。落盘是\"临时文件+rename\"的整份替换, 不会留下被清空或写一半的文件。建议先 dry_run=true 预演。",
		MCPToolContract.write_content(),
		_handle_write_file)

	add_tool.call("delete_file",
		"删除文件或空目录(**不可撤销**)。强烈建议先传 dry_run=true 预演(返回目标大小), 确认后再删。目录只能删空目录。",
		MCPToolContract.file_path("文件或目录路径(res:// 或 user://)", true),
		_handle_delete_file)

	add_tool.call("move_file",
		"移动/重命名文件(改路径同时改名字, 覆盖两件事)。跨目录、跨 res:// 与 user:// 都行; 目标已存在时默认报错不覆盖(overwrite=true 才覆盖)。移动脚本/场景/资源后会触发一次文件系统扫描, 让编辑器立刻认得新路径。",
		{"type": "object", "properties": {
			"from": {"type": "string", "description": "源路径(res:// 或 user://)"},
			"to": {"type": "string", "description": "目标路径(含文件名)。只给目录会被当成语法错误, 必须写全"},
			"overwrite": {"type": "boolean", "description": "目标已存在时是否覆盖, 默认 false(报错)"},
		}, "required": ["from", "to"]},
		_handle_move_file)


## ======= 文件操作实现 =======


## 本域载荷最大的工具, 也是最容易被"顺手加上截断"的地方 —— **别加**。
static func _handle_read_file(args: Dictionary) -> Dictionary:
	var path: String = VariantTool.get_string(args, "path")
	if path.is_empty():
		return MCPResult.fail("必须提供 path")
	# probe: 只探测存在性。目录也要能探(删空目录前正是最需要它的时候), 故 exists 取文件与目录的并集。
	if VariantTool.get_bool(args, "probe"):
		return _probe_path(path)
	if not FileAccess.file_exists(path):
		var dir := DirAccess.open(path)
		if dir != null:
			return MCPResult.fail("%s 是目录, 不是文件(用 list_dir 列内容, 或用 read_file(probe=true) 探测)" % path)
		return MCPResult.fail("文件不存在: %s" % path)
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return MCPResult.fail("无法打开文件: %s (错误码: %d)" % [path, FileAccess.get_open_error()])
	# if_match: 内容哈希没变就不回正文 —— 重复读同一份文件是最常见的一笔浪费。
	var expected := VariantTool.get_string(args, "if_match").strip_edges()
	if not expected.is_empty():
		var current := content_hash(path)
		if current == expected:
			var sz := file.get_length()
			file.close()
			return MCPResult.ok_json({
				"path": path, "unchanged": true, "content_hash": current,
				"size": sz, "modified_time": FileAccess.get_modified_time(path),
			})
	# 仅支持 UTF-8(引擎默认编码)。不声明未实现的解码方式, 以免误导。
	var content := file.get_as_text()
	var size := file.get_length()
	file.close()
	# 分段读: offset/limit 按**字符**切(String 的索引单位), 而 `get_length()` 给的是字节数。
	var total_chars := content.length()
	var offset: int = maxi(0, VariantTool.get_int(args, "offset", 0))
	var limit: int = VariantTool.get_int(args, "limit", 0)
	if offset > total_chars:
		# 不静默返回空串: 读到文件末尾却拿到空内容, 调用方无法区分"文件是空的"与"游标越界"。
		return MCPResult.fail("offset %d 超出文件末尾(总字符数 %d)。文件已读完, 无需续读; 若确需重读请把 offset 回退到 0" % [offset, total_chars])
	# limit<=0 表示不限: substr 的第二参传 -1 即"到末尾", 但显式分两支写, 免得读代码的人以为会切出空串。
	var chunk: String = content.substr(offset, limit) if limit > 0 else content.substr(offset)
	var consumed: int = offset + chunk.length()
	return MCPResult.ok_json({
		"path": path,
		"size": size,
		"encoding": "utf-8",
		"offset": offset,
		"total_chars": total_chars,
		"returned_chars": chunk.length(),
		# -1 = 已读完; 否则原样作为下次 offset 传回即可续读。语义与 get_logs 的 next 一致。
		"next_char_offset": consumed if consumed < total_chars else -1,
		# 整文件哈希(**不只**本次返回的这段): 写入时原样当 if_match 传回, unmatched 即"我读之后别人改过"。
		"content_hash": content_hash(path),
		"hash_algorithm": "sha256",
		"modified_time": FileAccess.get_modified_time(path),
		"content": chunk,
	})


## 存在性探测。exists 把"目录存在"也算存在 ——
## 调用方问的是"这路径上有没有东西", 只有 is_directory 用来区分是什么。
static func _probe_path(path: String) -> Dictionary:
	var is_file := FileAccess.file_exists(path)
	var is_dir := false
	var file_size := 0
	if is_file:
		# get_length() 是实例方法, 得先开文件; 顺带拿到**字节**数(与 read_file 的字符游标不是一回事)。
		var f := FileAccess.open(path, FileAccess.READ)
		if f != null:
			file_size = f.get_length()
			f = null
	else:
		is_dir = DirAccess.open(path) != null
	return MCPResult.ok_json({
		"path": path,
		"exists": is_file or is_dir,
		"is_file": is_file,
		"is_directory": is_dir,
		"size": file_size,
		# probe 是"写之前探一下"的入口, 故顺带给出哈希: 否则调用方要先整份读一遍才能拿到 if_match。
		"content_hash": content_hash(path) if is_file else "",
		"modified_time": FileAccess.get_modified_time(path) if is_file else 0,
		"message": "文件存在" if is_file else ("目录存在" if is_dir else "文件不存在"),
	})


## ======= 并发: 内容哈希(乐观并发的前置条件) =======
## 为什么需要它: 本服务器允许多个调用方(多 AI / 多子代理)同时读写同一个工程, 而写入是整份覆盖。
## 没有前置条件时, 两个写者先后落地, 后写者会把前者的改动整段抹掉**且不报错**——这是最难查的一类故障。
## 哈希把「丢更新」变成一次可恢复的 conflict, 由调用方决定合并还是放弃。

## 整文件内容的哈希(按**字节**算, 与文本编码/换行无关), 形如 "sha256:ab12..."。
## 空串 = 文件不存在(或读不出来) —— 调用方据此区分「没有基线」与「哈希为空」。
static func content_hash(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var raw := FileAccess.get_sha256(path)
	if raw.is_empty():
		return ""
	return HASH_PREFIX + raw.to_lower()

## if_match 的比对只看十六进制本体: 调用方从别处(截断/复制)带回来的 hash 常缺前缀或大小写不同。
static func _normalize_hash(value: String) -> String:
	var h := value.strip_edges().to_lower()
	if h.begins_with(HASH_PREFIX):
		h = h.substr(HASH_PREFIX.length())
	return h

## 条件判定(公开): 场景/项目设置等域也要用同一套三形态语义, 各写一份必然漂移。
static func if_match_satisfied(cond: String, current_hash: String) -> bool:
	return _if_match_ok(cond, current_hash)


## 条件判定。三种形态: "*"=必须已存在, "absent"=必须不存在, 其余=必须等于当前哈希。
static func _if_match_ok(cond: String, current_hash: String) -> bool:
	if cond == IF_MATCH_ANY:
		return not current_hash.is_empty()
	if cond == IF_MATCH_ABSENT:
		return current_hash.is_empty()
	if current_hash.is_empty():
		return false
	return _normalize_hash(cond) == _normalize_hash(current_hash)


## ======= 文件写入安全(dry_run + 路径守卫) =======

## content_hash 的前缀与 if_match 的两个哨兵值(与 HTTP 的 If-Match 语义对齐)。
const HASH_PREFIX := "sha256:"
const IF_MATCH_ANY := "*"
const IF_MATCH_ABSENT := "absent"

## 写操作允许的路径前缀。
const _WRITE_PATH_PREFIXES := ["res://", "user://"]

## 受保护路径前缀: 这些目录由引擎/导入器管理, 人工写入要么被覆盖要么会破坏索引。
const _PROTECTED_PREFIXES := [
	"res://.godot/", "res://.import/",
	"res://project.godot",
]


## 校验写路径。返回空串 = 通过; 否则返回拒绝原因(可直接作为错误信息)。
static func guard_write_path(path: String) -> String:
	if path.is_empty():
		return "必须提供 path"
	if path.contains(".."):
		return "路径含 '..' 父级跳转(拒绝): %s" % path
	for p in _PROTECTED_PREFIXES:
		if path.begins_with(p):
			return "路径位于受保护目录, 禁止直接写入: %s (%s 由引擎/导入器管理, 请改用对应工具操作)" % [path, p]
	var ok := false
	for p in _WRITE_PATH_PREFIXES:
		if path.begins_with(p):
			ok = true
			break
	if not ok:
		return "只允许写入 res:// 或 user:// 下的路径(收到: %s)。绝对路径会写到工程外, 相对路径依赖当前工作目录, 均不允许。" % path
	return ""


## 预演结果(统一形状)。
static func _dry_run_result(tool_name: String, path: String, detail: Dictionary) -> Dictionary:
	var info := detail.duplicate(true)
	info["path"] = path
	info["dry_run"] = true
	info["message"] = "[预演] 未做任何改动。确认无误后去掉 dry_run 参数重新调用 %s。" % tool_name
	return MCPResult.ok_json(info)


## 写/追加的唯一入口(mode 决定覆盖还是追加, if_match 决定能不能动别人的版本)。
static func _handle_write_file(args: Dictionary) -> Dictionary:
	var path := VariantTool.get_string(args, "path")
	var guard := guard_write_path(path)
	if not guard.is_empty():
		return MCPResult.fail(guard)
	var content := VariantTool.get_string(args, "content")
	var mode := VariantTool.get_string(args, "mode", "overwrite").strip_edges()
	if mode.is_empty():
		mode = "overwrite"
	if mode != "overwrite" and mode != "append":
		return MCPResult.fail("未知的 mode: '%s'(只能是 overwrite 或 append)" % mode)
	var if_match := VariantTool.get_string(args, "if_match", "").strip_edges()
	var existed := FileAccess.file_exists(path)
	var current := content_hash(path)
	var dry_run := VariantTool.get_bool(args, "dry_run")
	var condition_ok := if_match.is_empty() or _if_match_ok(if_match, current)
	var dir_path := path.get_base_dir()
	# 条件判断必须在任何落盘之前: 冲突的定义是"一个字节都没写", 先写后报就没有这个性质了。
	if not condition_ok:
		var refusal := _conflict(path, if_match, current, mode)
		if dry_run:
			refusal["dry_run"] = true
		return refusal
	if dry_run:
		var plan := {
			"action": mode,
			"exists": existed,
			"current_size": FileAccess.get_file_as_string(path).length() if existed else 0,
			"current_hash": current,
			"if_match": if_match,
			"condition_ok": condition_ok,
			"bytes": content.to_utf8_buffer().size(),
		}
		if mode == "overwrite":
			plan["would_overwrite"] = existed
			plan["would_create_dirs"] = not dir_path.is_empty() and DirAccess.open(dir_path) == null
		return _dry_run_result("write_file", path, plan)
	if not dir_path.is_empty():
		var dir := DirAccess.open(dir_path)
		if dir == null:
			var err := DirAccess.make_dir_recursive_absolute(dir_path)
			if err != OK:
				return MCPResult.fail("无法创建目录: %s (错误码: %d)" % [dir_path, err])
	# 追加也走"算出完整新字节 → 整份原子替换": 就地 seek_end 写到一半崩掉会留下半行, 而整份替换后
	# content_hash 与磁盘上的内容永远一致。工程内文本文件都小, 这点代价换"不会写出半份文件"。
	var bytes := content.to_utf8_buffer()
	if mode == "append" and existed:
		var old_bytes := FileAccess.get_file_as_bytes(path)
		if old_bytes.is_empty():
			# 空文件与"读失败"在这里都是空数组: 整份替换会把旧内容丢掉, 故必须复核一次可读性。
			var probe_file := FileAccess.open(path, FileAccess.READ)
			if probe_file == null:
				return MCPResult.fail("无法读取目标文件: %s (错误码: %d)" % [path, FileAccess.get_open_error()])
			probe_file.close()
		bytes = old_bytes + bytes
	var werr := _atomic_write(path, bytes)
	if not werr.is_empty():
		return MCPResult.fail(werr)
	var written := content_hash(path)
	var out := {
		"path": path,
		"size": bytes.size(),
		"mode": mode,
		"existed": existed,
		"previous_hash": current,
		"content_hash": written,
		"if_match": if_match,
		"atomic": true,
		"message": ("内容追加成功" if mode == "append" else "文件写入成功") + ("(已按 if_match 校验)" if not if_match.is_empty() else ""),
	}
	# 编辑器把这个文件当成场景打开着(有基线)且内容已变 ⇒ 它内存里那份现在是旧的。
	# 这时候不提醒的话, 下一次 save 会静默把这次写入覆盖掉 —— 反过来也一样。
	var base := MCPEditorEnv.scene_baseline(path)
	if not base.is_empty() and base != written:
		out["editor_copy_stale"] = true
		out["hint"] = "该文件正被编辑器打开, 编辑器内存里是旧内容: 在编辑器里保存会触发 conflict(见 save 的基线校验); 要让编辑器接受磁盘内容, 先 open_scene(path=\"%s\") 重新加载。" % path
		# 基线**故意不动**: 它代表"编辑器内存对应的磁盘内容"。写成新 hash 会让闸门失去意义 ——
		# 编辑器内存仍是旧的, 下一次 save 就会把这份新内容整份覆盖, 而基线看起来却"一致"。
	return MCPResult.ok_json(out)


## 冲突结果(结构化): 调用方要能直接读到 current_hash 才能"合并后重写", 只给一句话就只剩覆盖或放弃。
static func _conflict(path: String, if_match: String, current: String, mode: String) -> Dictionary:
	var why := "该文件在你读取之后已被别人改动"
	if if_match == IF_MATCH_ABSENT:
		why = "你要求「文件不存在」, 但它已经被(可能是别的调用方)创建了"
	elif if_match == IF_MATCH_ANY:
		why = "你要求「文件已存在」, 但它现在不存在"
	return MCPResult.err_conflict(
		"写冲突(mode=%s): %s。本次没有写入任何字节。\n目标: %s\n你的 if_match: %s\n当前 content_hash: %s" % [
			mode, why, path, if_match, ("(文件不存在)" if current.is_empty() else current)],
		"先 read_file(path=\"%s\") 拿最新内容与 content_hash, 把改动合并进去后用新的 if_match 重写; 用同一个 if_match 重试一定还会失败。确认要覆盖别人的改动时才省略 if_match。" % path,
		{"path": path, "mode": mode, "if_match": if_match, "current_hash": current, "wrote_bytes": 0})


## 整份替换: 同目录临时文件 → rename 换成目标。中途崩溃只会有"旧版"或"新版", 不会留下半份。
## 临时文件用点前缀: 编辑器扫描会跳过点开头的文件, 不会在 FileSystem 面板里闪出一个怪文件。
static func _atomic_write(path: String, bytes: PackedByteArray) -> String:
	var dir_path := path.get_base_dir()
	var stamp := Time.get_ticks_usec()
	var tmp := "%s/.%s.tmp%d" % [dir_path, path.get_file(), stamp]
	var file := FileAccess.open(tmp, FileAccess.WRITE)
	if file == null:
		return "无法创建临时文件: %s (错误码: %d)" % [tmp, FileAccess.get_open_error()]
	file.store_buffer(bytes)
	file.close()
	var err := DirAccess.rename_absolute(tmp, path)
	if err != OK and FileAccess.file_exists(path):
		# Windows 上 rename 不覆盖已存在目标(核心 FileTool.atomic_write_bytes 也有同一分支)。
		# 这里**不**"先删后换": 删完再换时第二次 rename 一失败, 旧内容就彻底没了。改成把旧档挪开、
		# 换成功再删; 换失败就挪回去, 宁可这次写失败也不丢旧版本。
		var old_path := "%s/.%s.old%d" % [dir_path, path.get_file(), stamp]
		DirAccess.remove_absolute(old_path)
		if DirAccess.rename_absolute(path, old_path) != OK:
			DirAccess.remove_absolute(tmp)
			return "无法替换目标文件: %s (旧版本无法挪开)" % path
		err = DirAccess.rename_absolute(tmp, path)
		if err == OK:
			DirAccess.remove_absolute(old_path)
		else:
			DirAccess.rename_absolute(old_path, path)
			DirAccess.remove_absolute(tmp)
	if err != OK:
		DirAccess.remove_absolute(tmp)
		return "无法替换目标文件: %s (错误码: %d)" % [path, err]
	return ""


static func _handle_delete_file(args: Dictionary) -> Dictionary:
	var path := VariantTool.get_string(args, "path")
	var guard := guard_write_path(path)
	if not guard.is_empty():
		return MCPResult.fail(guard)
	# dry_run 读一次就够: `args.get("dry_run") == true` 的严格比较在入参来自 JSON 时并不可靠, 统一走 VariantTool。
	var dry_run := VariantTool.get_bool(args, "dry_run")
	if not FileAccess.file_exists(path):
		var dir := DirAccess.open(path)
		if dir == null:
			return MCPResult.fail("文件或目录不存在: %s" % path)
		if dry_run:
			return _dry_run_result("delete_file", path, {"action": "delete_empty_dir"})
		var err := DirAccess.remove_absolute(path)
		if err != OK:
			return MCPResult.fail("无法删除目录: %s (错误码: %d)。注意: 只能删除空目录" % [path, err])
		return MCPResult.ok_json({"path": path, "message": "目录删除成功"})
	if dry_run:
		return _dry_run_result("delete_file", path, {
			"action": "delete_file",
			"bytes": FileAccess.get_file_as_string(path).length(),
		})
	var err := DirAccess.remove_absolute(path)
	if err != OK:
		return MCPResult.fail("无法删除文件: %s (错误码: %d)" % [path, err])
	return MCPResult.ok_json({"path": path, "message": "文件删除成功"})


## 移动/重命名。走 DirAccess.rename_absolute 而不是"复制 + 删源": 同盘 rename 是原子的,
## 中途失败不会留下半份文件(复制+删源在两者之间崩掉就是"新旧都在"或"新旧都没")。
static func _handle_move_file(args: Dictionary) -> Dictionary:
	var from := VariantTool.get_string(args, "from")
	var to := VariantTool.get_string(args, "to")
	if from.is_empty() or to.is_empty():
		return MCPResult.fail("from 与 to 都必须提供")
	# 两侧都要过写权限守卫: 只守一侧等于给了"写到保护目录"的后门。
	for p in [from, to]:
		var guard := guard_write_path(str(p))
		if not guard.is_empty():
			return MCPResult.fail(guard)
	if from == to:
		return MCPResult.fail("from 与 to 相同, 无需移动: %s" % from)
	if not FileAccess.file_exists(from) and DirAccess.open(from) == null:
		return MCPResult.fail("源不存在: %s" % from)
	var overwrite := VariantTool.get_bool(args, "overwrite")
	if FileAccess.file_exists(to) and not overwrite:
		return MCPResult.fail("目标已存在: %s(确需覆盖请传 overwrite=true)" % to)
	# 目标目录不存在时先建: rename 不会替调用方造目录, 而"忘了建目录"是最常见的失败原因。
	var to_dir := to.get_base_dir()
	if not to_dir.is_empty() and DirAccess.open(to_dir) == null:
		var mk := DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(to_dir))
		if mk != OK:
			return MCPResult.fail("无法创建目标目录 %s (错误码: %d)" % [to_dir, mk])
	if overwrite and FileAccess.file_exists(to):
		DirAccess.remove_absolute(to)
	var err := DirAccess.rename_absolute(from, to)
	if err != OK:
		return MCPResult.fail("移动失败: %s -> %s (错误码: %d)" % [from, to, err])
	# 编辑器要重新认得新路径: 脚本/场景/资源都靠 .uid 与导入缓存, 不扫一次会看到"文件消失"。
	# 必须走 singleton 动态取: 导出包里 EditorInterface 这个全局符号不存在,
	# 静态写类名会让整个文件在包内编译失败(连累 MCP 服务器)。
	if Engine.is_editor_hint() and Engine.has_singleton(&"EditorInterface"):
		var ei: Variant = Engine.get_singleton(&"EditorInterface")
		if ei != null:
			ei.get_resource_filesystem().scan()
	return MCPResult.ok_json({
		"from": from, "to": to, "overwrite": overwrite,
		"message": "移动成功" + (", 已触发文件系统扫描" if Engine.is_editor_hint() else ""),
	})
