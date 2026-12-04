@tool
class_name BuildStampTool
extends RefCounted

## 内容指纹的公共底座(GDExtension 与导出模板两条构建链共用)。
## 一条铁律: 判断"要不要重编"只能看**内容**(源码字节 / 编译参数 / 依赖的构建脚本), 绝不能看
## 时间戳 —— git checkout、拷贝、还原都会刷新 mtime, 而内容一字节没变。
## 只放与业务无关的原语; 参与哪些输入由各业务自己拼。

## HashingContext.update 收到空 buffer 会报 ERROR 并让整条指纹失败, 所以空内容一律跳过
## (空文件对指纹本来也没有贡献)。
static func feed(ctx: HashingContext, data) -> void:
	if data is String:
		if not String(data).is_empty():
			ctx.update(String(data).to_utf8_buffer())
		return
	var bytes: PackedByteArray = data
	if not bytes.is_empty():
		ctx.update(bytes)

## 参与的是**文件名 + 内容**而不是绝对路径: 同一份源码在不同项目/盘符下必须算出同一个值。
## 不存在的文件记一笔 "missing", 免得"删掉一个文件"被当成没变化。
static func files_digest(paths: PackedStringArray) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	var any := false
	for p in paths:
		var name := String(p).get_file()
		if not FileAccess.file_exists(p):
			feed(ctx, name + ":missing\n")
			any = true
			continue
		feed(ctx, name + ":")
		feed(ctx, FileAccess.get_file_as_bytes(p))
		any = true
	if not any:
		return ""
	return ctx.finish().hex_encode()

## 片段间插分隔符, 避免 "ab"+"c" 与 "a"+"bc" 撞成同一哈希。
static func parts_digest(parts: PackedStringArray) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	for p in parts:
		feed(ctx, p)
		feed(ctx, "\n")
	return ctx.finish().hex_encode()

## 空文本返回 ""(调用方据此判"算不出来")。
static func text_digest(text: String) -> String:
	if text.is_empty():
		return ""
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	feed(ctx, text)
	return ctx.finish().hex_encode()

## 把"与项目位置有关"的部分抹成占位符, 只留"编译行为"。用正则而不是"找项目根再替换":
## user:// 下的构建目录反推不出项目根, 那种情况会静默不抹平 ⇒ 同一份代码算出不同哈希。
static func normalize_project_paths(text: String) -> String:
	var out := text
	for tail in ["/build", "/godot-cpp"]:
		var re := RegEx.new()
		re.compile("-ffile-prefix-map=([^\\s\"'\n]+)" + tail.replace("/", "\\/"))
		out = re.sub(out, "-ffile-prefix-map=<PATH>" + tail, true)
	return out
