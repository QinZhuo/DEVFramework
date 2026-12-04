@tool
extends RefCounted

## ======= 入参校验 =======
## 拦在 handler 之前: handler 内的 VariantTool 取值是健壮而非诚实(取错类型会静默用默认值),
## 这一层负责把"参数名打错/类型不对/多余字段"变成可读的错误。
const _PACKED := [
	TYPE_PACKED_BYTE_ARRAY, TYPE_PACKED_INT32_ARRAY, TYPE_PACKED_INT64_ARRAY,
	TYPE_PACKED_FLOAT32_ARRAY, TYPE_PACKED_FLOAT64_ARRAY, TYPE_PACKED_STRING_ARRAY,
]

## 拼写纠错的最大编辑距离。
const _NEAREST_MAX_DISTANCE := 3

## 校验一次 tools/call 的 arguments。
static func check(schema: Dictionary, args: Dictionary) -> Array[String]:
	var out: Array[String] = []
	_walk(schema, args, "", out)
	return out

static func _walk(schema: Dictionary, args: Dictionary, prefix: String, out: Array[String]) -> void:
	for key in VariantTool.as_string_array(schema.get("required", [])):
		var at := prefix + key
		if not args.has(key) or VariantTool.is_blank(args[key]):
			out.append('"%s" 是必填参数, 但未提供或为空。' % at)
	var props = schema.get("properties", {})
	if not props is Dictionary:
		return
	# 未知参数必须报错, 不能交给 handler 静默忽略: 拼错的参数会让工具"看起来坏了"
	_check_unknown(props, args, prefix, out)
	for key in props:
		# 省略的键交给 handler 用默认值处理 —— 在这一层报"缺失"会把所有可选参数变成必填。
		if not args.has(key):
			continue
		var v: Variant = args[key]
		var prop = props[key]
		if not prop is Dictionary:
			continue
		var at := prefix + str(key)
		var tname := str(prop.get("type", ""))
		if not _type_ok(v, tname):
			out.append('"%s" 期望 %s, 实际收到 %s。请直接传符合类型的 JSON 值: 数字不要加引号, 布尔不要写成字符串("true" 不是布尔)。' % [at, tname, _describe(v)])
			continue
		var legal: Variant = prop.get("enum", null)
		if legal is Array and not legal.has(v):
			out.append('"%s" 的值 %s 不在合法取值内。合法值: %s。' % [at, _describe(v), " / ".join(PackedStringArray(legal))])
			continue
		# 只递归显式声明了 properties 的嵌套对象。
		if tname == "object" and prop.get("properties", null) is Dictionary:
			_walk(prop, v, at + ".", out)
		elif tname == "array" and prop.get("items", null) is Dictionary:
			# 数组元素声明了 properties 时才逐个查(apply_scene_edits.ops 就是这种形状)。
			var item: Dictionary = prop["items"]
			if not item.get("properties", null) is Dictionary:
				continue
			var arr: Array = v if v is Array else Array(v)
			for i in arr.size():
				if arr[i] is Dictionary:
					_walk(item, arr[i], "%s[%d]." % [at, i], out)

## 报出 schema 未声明的参数(拼错的键几乎都落在这里), 能确定时附带最接近的合法参数名。
static func _check_unknown(props: Dictionary, args: Dictionary, prefix: String, out: Array[String]) -> void:
	var known: Array = props.keys()
	for key in args:
		var k := str(key)
		if props.has(key) or props.has(k):
			continue
		# 路由参数: 就地执行前 MCPRouter 已把它摘掉, 但转发与自检路径里可能残留, 不该报成拼写错。
		if k == "instance" and prefix.is_empty():
			continue
		var near := _nearest(k, known)
		var hint := ("(最接近: %s)" % near) if not near.is_empty() else ""
		var names: Array = []
		for known_key in known:
			names.append(str(known_key))
		out.append('"%s%s" 不是本工具的合法参数%s。可用参数: %s。' % [prefix, k, hint, " / ".join(PackedStringArray(names))])

## 找最接近的已知参数名。
## 先按"下划线分词交集"找: 改名多半是词序调换(game_control → control_game), 编辑距离抓不到。
static func nearest(name: String, known: Array) -> String:
	var want := _name_tokens(name)
	var best := ""
	var best_score := 0
	for k in known:
		var kk := str(k)
		if kk == name:
			continue
		var score := 0
		for w in want:
			if _name_tokens(kk).has(w):
				score += 2
		# 同分时取更短的名字: "tool_search" 应指向 "search_tools" 而不是更长的近义词。
		score = score * 100 - kk.length()
		if score > best_score:
			best_score = score
			best = kk
	return best if best_score > 0 else _nearest(name, known)


## 名字分词: 小写、按 _ 切, 去掉复数 s —— "tools" 与 "tool" 视为同一词。
static func _name_tokens(n: String) -> Array:
	var out: Array = []
	for part in n.to_lower().split("_", false):
		var t := str(part)
		if t.ends_with("s") and t.length() > 3:
			t = t.substr(0, t.length() - 1)
		out.append(t)
	return out


static func _nearest(name: String, known: Array) -> String:
	var best := ""
	var best_d := _NEAREST_MAX_DISTANCE
	for k in known:
		var d := _distance(name.to_lower(), str(k).to_lower())
		if d < best_d:
			best_d = d
			best = str(k)
	return best

## Levenshtein 距离。
static func _distance(a: String, b: String) -> int:
	var la := a.length()
	var lb := b.length()
	if la == 0:
		return lb
	if lb == 0:
		return la
	var prev: Array[int] = []
	for j in lb + 1:
		prev.append(j)
	for i in range(1, la + 1):
		var cur: Array[int] = [i]
		for j in range(1, lb + 1):
			var cost := 0 if a[i - 1] == b[j - 1] else 1
			cur.append(mini(mini(cur[j - 1] + 1, prev[j] + 1), prev[j - 1] + cost))
		prev = cur
	return prev[lb]

## 值能否被该 schema 类型承载。
static func _type_ok(v: Variant, tname: String) -> bool:
	match tname:
		"integer", "number":
			# 两者都收 int 与 float: JSON 区分不了 3 与 3.0, 解析器给出哪一种取决于客户端。
			return v is int or v is float
		"boolean":
			return v is bool
		"string":
			# 数字字符串放行(表单手填的常态); 容器必须报错, 否则会被静默转成 "[]" 这种看着像值的字符串。
			return v is String or VariantTool.is_number(v)
		"array":
			return v is Array or typeof(v) in _PACKED
		"object":
			return v is Dictionary
	return true

## 报给调用方看的值描述。
static func _describe(v: Variant) -> String:
	var t := type_string(typeof(v))
	if v is Array or v is Dictionary:
		return t
	var s := str(v)
	return t if s.is_empty() else '%s("%s")' % [t, s]
