@tool
class_name FileTool
## 框架内一切"落盘"统一走这里。

## 按扩展名过滤(需带点, 如 ".tres"; 空则不过滤)。
static func list_files(dir_path: String, extensions: PackedStringArray = PackedStringArray(), recursive := true, include_hidden := false) -> PackedStringArray:
	var out := PackedStringArray()
	var stack: Array[String] = [dir_path]
	while not stack.is_empty():
		var cur: String = stack.pop_back()
		var dir := DirAccess.open(cur)
		if dir == null:
			continue
		dir.include_hidden = include_hidden
		dir.list_dir_begin()
		var entry := dir.get_next()
		while entry != "":
			if dir.current_is_dir():
				if recursive and not entry.begins_with("."):
					stack.append(cur.path_join(entry) + "/")
			else:
				var full := cur.path_join(entry)
				if full.ends_with(".remap"):
					full = full.trim_suffix(".remap")
				if _match_ext(full, extensions):
					out.append(full)
			entry = dir.get_next()
		dir.list_dir_end()
	return out

## 返回完整 res:// 路径(带尾部 /), 已排序。
static func list_dirs(dir_path: String, recursive := true) -> Array[String]:
	var out: Array[String] = []
	var stack: Array[String] = [dir_path]
	while not stack.is_empty():
		var cur: String = stack.pop_back()
		var dir := DirAccess.open(cur)
		if dir == null:
			continue
		dir.list_dir_begin()
		var entry := dir.get_next()
		while entry != "":
			if dir.current_is_dir() and not entry.begins_with("."):
				var full := cur.path_join(entry) + "/"
				out.append(full)
				if recursive:
					stack.append(full)
			entry = dir.get_next()
		dir.list_dir_end()
	out.sort()
	return out

static func _match_ext(path: String, extensions: PackedStringArray) -> bool:
	if extensions.is_empty():
		return true
	for ext in extensions:
		if path.ends_with(ext):
			return true
	return false

## 不校验存在性, 也不做 uid 解析(那属于调用方语义)。
static func to_res_path(path: String) -> String:
	if path.begins_with("res://"):
		return path
	return "res://" + path.trim_prefix("/")

## 项目根外原样返回。
static func abs_to_res(path: String) -> String:
	var root := ProjectSettings.globalize_path("res://")
	if path.begins_with(root):
		return "res://" + path.substr(root.length())
	return path

## 载入失败返回 null, 不抛错。
static func load_resource(path: String) -> Resource:
	if not ResourceLoader.exists(path):
		return null
	return ResourceLoader.load(path)

## 不存在则递归创建。
static func ensure_dir(path: String) -> void:
	var dir := path.get_base_dir()
	if not dir.is_empty() and not DirAccess.dir_exists_absolute(dir):
		DirAccess.make_dir_recursive_absolute(dir)

## **非原子**。
static func write_text(path: String, text: String) -> Error:
	ensure_dir(path)
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		LogTool.error("文件", "写入失败: %s (错误: %d)" % [path, FileAccess.get_open_error()])
		return FAILED
	f.store_string(text)
	f.close()
	return OK

## 不存在 / 打开失败返回 ""。
static func read_text(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return ""
	var s := f.get_as_text()
	f.close()
	return s

## 增量读"只追加"文本文件的新增完整行(tail -f 语义); 配合 LogTool.set_mirror_path。
static func read_new_lines(path: String, offset: int, max_chunk := 1 << 16) -> Dictionary:
	var result := {"lines": PackedStringArray(), "offset": offset}
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return result
	var size := f.get_length()
	if size < offset:
		offset = 0
	if size > offset:
		f.seek(offset)
		# 单次上限: 首次 tail 历史大日志时不必整份读进内存。
		var buf := f.get_buffer(mini(size - offset, max_chunk))
		# 在字节层找最后一个换行: 多字节字符按字符数换算会错位。
		var last_nl := buf.rfind(10)
		if last_nl >= 0:
			result.offset = offset + last_nl + 1
			result.lines = buf.slice(0, last_nl).get_string_from_utf8().split("\n")
	f.close()
	return result

static func atomic_write_text(path: String, text: String) -> Error:
	return atomic_write_bytes(path, text.to_utf8_buffer())

## 写 .tmp → rename 覆盖。
static func atomic_write_bytes(path: String, bytes: PackedByteArray) -> Error:
	ensure_dir(path)
	var tmp_path := path + ".tmp"
	var f := FileAccess.open(tmp_path, FileAccess.WRITE)
	if f == null:
		LogTool.error("文件", "无法打开临时文件: %s (错误: %d)" % [tmp_path, FileAccess.get_open_error()])
		return FAILED
	f.store_buffer(bytes)
	f.close()

	var err := DirAccess.rename_absolute(tmp_path, path)
	if err != OK and FileAccess.file_exists(path):
		# rename 不覆盖已存在目标 → 先把旧档挪成 .old, 成功后再删。
		var old_path := path + ".old"
		DirAccess.remove_absolute(old_path)
		var move_err := DirAccess.rename_absolute(path, old_path)
		if move_err != OK:
			err = move_err
		else:
			err = DirAccess.rename_absolute(tmp_path, path)
			if err == OK:
				DirAccess.remove_absolute(old_path)
			else:
				# 失败就把旧档挪回去, 至少保持原状态可用。
				DirAccess.rename_absolute(old_path, path)
	if err != OK:
		LogTool.error("文件", "原子写入失败: %s (错误: %d)" % [path, err])
		# 失败时保留 .tmp: 它至少是完整的新数据。
	return err
