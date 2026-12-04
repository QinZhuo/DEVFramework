@tool
extends RefCounted

## ======= 输出整形 =======

## 补齐 JSON 字符串里剩余的 C0 控制字符转义。
static func json_safe(s: String) -> String:
	var bytes := s.to_utf8_buffer()
	var dirty := bytes.find(0) != -1
	if not dirty:
		for c in range(0x20):
			if c == 0x09 or c == 0x0A or c == 0x0D:
				continue
			if bytes.find(c) != -1:
				dirty = true
				break
	if not dirty:
		return s
	var out := PackedByteArray()
	for i in bytes.size():
		var b := bytes[i]
		if b < 0x20 and b != 9 and b != 10 and b != 13:
			out.append_array(("\\u%04x" % b).to_utf8_buffer())
		else:
			out.append(b)
	return out.get_string_from_utf8()


## 从 arguments 里摘出投影参数并返回投影规格。工具 schema 自己声明了同名参数时不接管,
## 避免抢走业务参数(如 get_logs 的 max)。
static func take_projection(arguments: Dictionary, schema: Dictionary) -> Dictionary:
	var props: Dictionary = schema.get("properties", {})
	var spec := {}
	for key in ["fields", "limit", "max_chars"]:
		if props.has(key) or not arguments.has(key):
			continue
		spec[key] = arguments[key]
		arguments.erase(key)
	return spec


## 按投影规格裁剪: fields 只留列出的顶层字段, limit 截断数组, max_chars 收紧输出上限。
static func project(result: Dictionary, spec: Dictionary) -> Dictionary:
	if spec.is_empty() or result.is_empty():
		return result
	var out: Dictionary = result
	var sc: Variant = out.get("structuredContent", null)
	if sc is Dictionary:
		var d: Dictionary = sc
		d = _pick_fields(d, str(spec.get("fields", "")))
		if spec.has("limit"):
			d = _limit_arrays(d, maxi(0, int(spec["limit"])))
		out["structuredContent"] = d
	if spec.has("max_chars"):
		out = enforce_output_cap(str(out.get("tool", "")), out, maxi(0, int(spec["max_chars"])))
	return out


static func _pick_fields(d: Dictionary, fields: String) -> Dictionary:
	var raw := fields.strip_edges()
	if raw.is_empty():
		return d
	var keep := {}
	for part in raw.split(",", false):
		var k := part.strip_edges()
		if not k.is_empty():
			keep[k] = true
	var out := {}
	for k in d.keys():
		# 错误/续读这几项永远保留: 丢了它们, 裁剪后的结果就没法被后续动作接上。
		if keep.has(k) or k in ["error_category", "is_error", "message", "recovery", "next_call", "truncated", "path", "node_count"]:
			out[k] = d[k]
	return out


static func _limit_arrays(d: Dictionary, limit: int) -> Dictionary:
	if limit <= 0:
		return d
	var out := d.duplicate()
	for k in out.keys():
		var v: Variant = out[k]
		if v is Array and (v as Array).size() > limit:
			var arr: Array = v
			out[k] = arr.slice(0, limit)
			out["omitted_%s" % k] = arr.size() - limit
	return out


## 统一输出上限: 超过 cap 字符就截断并给出结构化续读建议。
static func enforce_output_cap(tool_name: String, result: Dictionary, cap: int) -> Dictionary:
	if cap <= 0:
		return result
	var text := str(result.get("text", ""))
	if text.length() <= cap:
		return result
	var original_len := text.length()
	var notice := "\n\n[已截断] 共 %d 字符, 上限 %d。用 fields/limit/max_chars 裁剪, 或用该工具自身的光标参数续读。" % [original_len, cap]
	if notice.length() >= cap:
		notice = ("[已截断] 原文 %d 字符" % original_len).substr(0, cap)
	var keep := maxi(0, cap - notice.length())
	var head := text.substr(0, keep)
	var nl := head.rfind("\n")
	if nl > keep / 2:
		head = head.substr(0, nl)
	var new_text := head + notice

	var out: Dictionary = result.duplicate(true)
	out["text"] = new_text
	out["truncated"] = true
	out["omitted_chars"] = original_len - head.length()
	if out.get("content") is Array and not out["content"].is_empty() and out["content"][0] is Dictionary:
		out["content"][0]["text"] = new_text
	var sc: Variant = out.get("structuredContent", null)
	if sc is Dictionary and not bool(out.get("is_error", false)):
		var merged: Dictionary = sc
		merged["truncated"] = true
		merged["omitted_chars"] = original_len - head.length()
		_shrink_payload(merged, cap / 2)
		var follow := follow_up(tool_name, out)
		if not follow.is_empty():
			merged["next_call"] = follow
		out["structuredContent"] = merged
	return out


## 续读建议的结构化形式 {tool, arguments}: 只对真的带游标的工具给出。
static func follow_up(tool_name: String, result: Dictionary) -> Dictionary:
	var sc: Variant = result.get("structuredContent", null)
	if not (sc is Dictionary):
		return {}
	var d: Dictionary = sc
	if d.has("next_char_offset") and int(d["next_char_offset"]) >= 0:
		return {"tool": tool_name, "arguments": {"offset": int(d["next_char_offset"])}}
	if d.has("next") and int(d["next"]) > 0:
		return {"tool": tool_name, "arguments": {"since": int(d["next"])}}
	return {}


static func _shrink_payload(node: Variant, limit: int) -> Variant:
	if node is Dictionary:
		var d: Dictionary = node
		for k in d.keys():
			d[k] = _shrink_payload(d[k], limit)
		return d
	if node is Array:
		var a: Array = node
		for i in range(a.size()):
			a[i] = _shrink_payload(a[i], limit)
		return a
	if node is String and (node as String).length() > limit:
		return "[已截断: 原文 %d 字符, 完整内容见 content/text]" % (node as String).length()
	return node
