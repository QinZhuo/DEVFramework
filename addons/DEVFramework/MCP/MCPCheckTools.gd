@tool
extends RefCounted

## ======= 脚本/资源校验域 =======
const MCPResult := preload("res://addons/DEVFramework/MCP/MCPResult.gd")
const MCPToolContract := preload("res://addons/DEVFramework/MCP/MCPToolContract.gd")

## 本域私有的编译错误捕获器。
static var _compile_log: LogCaptureTool = null

## ======= 编译错误从哪来: 本域自建一个日志捕获器 =======

static func _compile_error_log() -> LogCaptureTool:
	if _compile_log == null:
		_compile_log = LogCaptureTool.new()
		OS.add_logger(_compile_log)
	return _compile_log

## ======= 域注册入口 =======
static func register(add_tool: Callable) -> void:
	add_tool.call("validate_script",
		"验证脚本或资源能否编译/加载。kind=script 传 path 或 code, kind=resource 传 path。",
		{"type": "object", "properties": {
			"kind": {"type": "string", "enum": ["script", "resource"], "description": "验证类型, 默认 script"},
			"path": MCPToolContract.str_arg("目标 res:// 路径; 与 code 二选一"),
			"code": MCPToolContract.str_arg("kind=script 时可直接传源码")
		}},
		_handle_validate_script)

	add_tool.call("query_classdb",
		"查 Godot 类 API(方法/属性/信号/枚举)。search 模糊搜类名, class_name 查成员。",
		{"type": "object", "properties": {
			"class_name": {"type": "string", "description": "类名, 如 CharacterBody2D"},
			"search": {"type": "string", "description": "类名关键字, 如 body"},
			"filter": {"type": "string", "description": "只留成员名含该子串(如 focus)"},
			"limit": {"type": "integer", "description": "每个清单最多条数, 默认 60, 上限 200"},
			"methods": {"type": "boolean", "description": "是否返回方法清单, 默认 true"},
			"properties": {"type": "boolean", "description": "是否返回属性清单, 默认 true"},
			"signals": {"type": "boolean", "description": "是否返回信号清单, 默认 true"}
		}},
		_handle_query_classdb)

## ======= 实现 =======

## validate_script 的分派: 只按 kind 选实现。
static func _handle_validate_script(args: Dictionary) -> Dictionary:
	if VariantTool.get_string(args, "kind", "script") == "resource":
		return await _handle_validate_resource(args)
	return await _validate_script_impl(args)

static func _validate_script_impl(args: Dictionary) -> Dictionary:
	var path: String = VariantTool.get_string(args, "path")
	var code: String = VariantTool.get_string(args, "code")
	if path.is_empty() and code.is_empty():
		return MCPResult.fail("必须提供 path 或 code 之一")
	if not path.is_empty():
		if not ResourceLoader.exists(path):
			return MCPResult.fail("脚本文件不存在: %s" % path)
		var file := FileAccess.open(path, FileAccess.READ)
		if not file:
			return MCPResult.fail("无法读取脚本文件: %s" % path)
		code = file.get_as_text()
		file.close()
	var script := _make_tmp_script(code)
	var outcome := _compile_and_collect(script)
	# 剔除误报: GDScript.new() 临时脚本默认无路径, 引擎会因 class_name 已全局注册而报重名。
	outcome.real_errors = _filter_class_conflicts(outcome.real_errors, path, code)
	# warnings 通道同样过滤: 带 "Warning treated as error" 后缀的 hides 消息会被归入此处…
	var filtered_warns: Array = []
	for w in outcome.warnings:
		var msg := str(w)
		if msg.contains("hides a global script class") and _is_class_conflict_false_positive(_class_from_conflict(msg), path, code):
			continue
		filtered_warns.append(msg)
	outcome.warnings = filtered_warns
	if outcome.real_errors.is_empty():
		return MCPResult.ok_json({
			"valid": true,
			"message": "脚本语法有效" + ("(含 %d 条可忽略警告)" % outcome.warnings.size() if outcome.warnings.size() > 0 else ""),
			"error_latin": 0,
			"error_text": "",
			"warnings": outcome.warnings,
		})
	var text := "; ".join(outcome.real_errors)
	return MCPResult.ok_json({
		"valid": false,
		"message": "解析失败: %s" % text,
		"error_line": 0,
		"error_text": text,
		"errors": outcome.real_errors,
		"warnings": outcome.warnings,
	})

## 构造一个用于预编译的临时 GDScript(无资源路径, 不触碰 Resource 缓存)。
static func _make_tmp_script(code: String) -> GDScript:
	var script := GDScript.new()
	script.source_code = code
	return script

## 编译临时脚本并收集此刻新增的错误/警告。
static func _compile_and_collect(script: GDScript) -> Dictionary:
	var log := _compile_error_log()
	var n0: int = log.get_error_cursor() if log else 0
	script.reload()
	var new_errs: Array = []
	if log:
		new_errs = log.take_errors_since(n0).entries
	var real: Array = []
	var warns: Array = []
	for e in new_errs:
		var msg: String = str(e.get("message", ""))
		if msg.contains("Warning treated as error") or msg.contains("inferred from a Variant"):
			warns.append(msg)
		else:
			real.append(msg)
	return {"real_errors": real, "warnings": warns}

## 逐个过滤 class 冲突: 保留真实冲突, 剔除"验证该 class_name 注册文件本身"造成的误报。
static func _filter_class_conflicts(errors: Array, path: String, code: String) -> Array:
	var kept: Array = []
	for e in errors:
		var msg := str(e)
		if msg.contains("hides a global script class"):
			var cls := _class_from_conflict(msg)
			if not _is_class_conflict_false_positive(cls, path, code):
				kept.append(e)
		else:
			kept.append(e)
	return kept

## 从冲突错误文本解析出冲突的 class_name(形如 "Class \"Foo\" hides a global class.")。
static func _class_from_conflict(msg: String) -> String:
	var start := msg.find("\"")
	if start < 0:
		return ""
	var end := msg.find("\"", start + 1)
	if end < 0:
		return ""
	return msg.substr(start + 1, end - start - 1)

## 判定一条 class 冲突是否为误报:
static func _is_class_conflict_false_positive(cls: String, path: String, code: String) -> bool:
	if cls.is_empty():
		return false
	var reg := _global_class_path(cls)
	if reg.is_empty():
		return true
	if not path.is_empty() and _same_path(reg, path):
		return true
	if path.is_empty() and _extract_class_name(code) == cls:
		return true
	return false

## 查询一个 class_name 在全局类缓存中的注册路径(res://…); 未注册返回 ""。
static func _global_class_path(target_class: String) -> String:
	var classes: Array = ProjectSettings.get_setting("_global_script_classes", [])
	for c in classes:
		if c is Dictionary and str(c.get("class", "")) == target_class:
			return str(c.get("path", ""))
	return ""

## 简化路径比较(处理分隔符/大小写, 避免 Windows 盘符差异导致误判)。
static func _same_path(a: String, b: String) -> bool:
	return a.replace("\\", "/").to_lower() == b.replace("\\", "/").to_lower()

## 扫描脚本头部(class_name 仅允许在 extends 之前), 返回声明的类名; 未声明返回 ""。
static func _extract_class_name(code: String) -> String:
	for line in code.split("\n"):
		var t := line.strip_edges()
		if t.is_empty() or t.begins_with("#") or t.begins_with("@"):
			continue
		if t.begins_with("class_name "):
			return t.trim_prefix("class_name ").split(" ")[0].replace("\t", "").strip_edges()
		if not t.begins_with("extends"):
			break
	return ""

static func _handle_validate_resource(args: Dictionary) -> Dictionary:
	var path: String = VariantTool.get_string(args, "path")
	if path.is_empty():
		return MCPResult.fail("必须提供 path")
	if not ResourceLoader.exists(path):
		return MCPResult.fail("资源不存在: %s" % path)
	var res: Resource = ResourceLoader.load(path)
	if res == null:
		return MCPResult.fail("资源加载失败: %s" % path)
	return MCPResult.ok_json({
		"valid": true,
		"type": res.get_class(),
		"message": "资源可正常加载",
	})

## 查询 Godot 类的 API(方法/属性/信号)。
static func _handle_query_classdb(args: Dictionary) -> Dictionary:
	var query_class: String = VariantTool.get_string(args, "class_name")
	var search: String = VariantTool.get_string(args, "search")
	var filter: String = VariantTool.get_string(args, "filter").strip_edges().to_lower()
	var limit: int = clampi(VariantTool.get_int(args, "limit", 60), 1, 200)
	var want_methods: bool = VariantTool.get_bool(args, "methods", true)
	var want_props: bool = VariantTool.get_bool(args, "properties", true)
	var want_signals: bool = VariantTool.get_bool(args, "signals", true)

	if search != "":
		var matches: Array = []
		var all_classes := ClassDB.get_class_list()
		for c in all_classes:
			if str(c).to_lower().contains(search.to_lower()):
				matches.append(c)
		matches.sort()
		if matches.size() > 50:
			matches = matches.slice(0, 50)
		return MCPResult.ok_json({"mode": "search", "query": search, "match_count": matches.size(), "classes": matches})

	if query_class == "":
		return MCPResult.fail("必须提供 class_name 或 search")
	if not ClassDB.class_exists(query_class):
		return MCPResult.fail("类不存在: %s(请用 search 模糊搜索)" % query_class)

	var out := {"class_name": query_class, "inherits": _class_inheritance_chain(query_class)}
	if want_methods:
		var methods: Array = []
		for m in ClassDB.class_get_method_list(query_class, true):
			var arg_sig := ""
			var arg_names: Array = m.get("args", [])
			if arg_names.size() > 0:
				var parts := PackedStringArray()
				for a in arg_names:
					parts.append("%s:%s" % [a.get("name", "?"), a.get("type", "?")])
				arg_sig = "(" + ", ".join(parts) + ")"
			else:
				arg_sig = "()"
			var ret: int = int(m.get("return", {}).get("type", 0)) if m.get("return", {}) is Dictionary else 0
			methods.append("%s%s -> %s" % [m.get("name", "?"), arg_sig, _type_name(ret)])
		out["methods"] = methods
	if want_props:
		var props: Array = []
		for p in ClassDB.class_get_property_list(query_class, true):
			props.append("%s : %s" % [p.get("name", "?"), _type_name(int(p.get("type", 0)))])
		out["properties"] = props
	if want_signals:
		var signals: Array = []
		var sigs: Array = _instance_signal_list(query_class)
		for s in sigs:
			var arg_sig := ""
			var arg_names: Array = s.get("args", [])
			if arg_names.size() > 0:
				var parts := PackedStringArray()
				for a in arg_names:
					parts.append("%s:%s" % [a.get("name", "?"), a.get("type", "?")])
				arg_sig = "(" + ", ".join(parts) + ")"
			else:
				arg_sig = "()"
			signals.append("%s%s" % [s.get("name", "?"), arg_sig])
		out["signals"] = signals
	return MCPResult.ok_json(_trim_members(out, filter, limit))

## 成员清单瘦身: 先按名字过滤, 再按上限截断, 并回 *_count/truncated —— 一个 Control 的成员全量约 2.4 万字符,
## 每次问"有没有 focus 相关方法"都拖这么一大坨进上下文没有意义。
static func _trim_members(out: Dictionary, filter: String, limit: int) -> Dictionary:
	var any_truncated := false
	for key in ["methods", "properties", "signals"]:
		if not (out.get(key) is Array):
			continue
		var all: Array = out[key]
		var kept: Array = all
		if not filter.is_empty():
			kept = all.filter(func(s: Variant) -> bool: return str(s).to_lower().contains(filter))
		var total := kept.size()
		if kept.size() > limit:
			kept = kept.slice(0, limit)
			any_truncated = true
		out[key] = kept
		out[key + "_count"] = total
	if any_truncated:
		out["truncated"] = true
		out["hint"] = "清单按 limit 截断; 传 filter(成员名子串) 或调大 limit"
	return out
static func _instance_signal_list(cname: String) -> Array:
	if not ClassDB.can_instantiate(cname):
		return []
	var inst: Object = ClassDB.instantiate(cname)
	if inst == null:
		return []
	var sigs: Array = inst.get_signal_list()
	inst.free()
	return sigs

static func _class_inheritance_chain(cname: String) -> Array:
	var chain: Array = []
	var cur := cname
	while cur != "" and ClassDB.class_exists(cur):
		chain.append(cur)
		cur = ClassDB.get_parent_class(cur)
	return chain

static func _type_name(type_id: int) -> String:
	match type_id:
		TYPE_NIL: return "null"
		TYPE_BOOL: return "bool"
		TYPE_INT: return "int"
		TYPE_FLOAT: return "float"
		TYPE_STRING: return "String"
		TYPE_VECTOR2: return "Vector2"
		TYPE_VECTOR3: return "Vector3"
		TYPE_COLOR: return "Color"
		TYPE_ARRAY: return "Array"
		TYPE_DICTIONARY: return "Dictionary"
		TYPE_OBJECT: return "Object"
		TYPE_NODE_PATH: return "NodePath"
		TYPE_PACKED_STRING_ARRAY: return "PackedStringArray"
		_:
			if type_id >= TYPE_OBJECT:
				return "Object/%s" % type_id
			return "type_%d" % type_id
