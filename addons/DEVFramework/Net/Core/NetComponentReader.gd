class_name NetComponentReader extends RefCounted

## 从快照的组件字典里安全取值。
##
## 为什么需要: 每个消费快照的地方都得写
##     var mv = comps.get(&"MoveComp", {})
##     e["pos"] = mv.get(&"pos", e.get("pos", Vector2.ZERO))
## 重复、易错, 而且字段名拼错时只会静默拿到默认值 —— 排查起来很难。
##
## 这一层**只做取值/设值**, 不引入任何 ECS 概念: 入参就是普通 Dictionary。
## 网络层依然不知道 ECS 的存在(见 NetSchema 的说明), 这里只是语法糖。

## 取一个字段; 组件或字段缺失时返回 [param default]。
static func field(comps: Dictionary, comp: StringName, key: StringName, default: Variant) -> Variant:
	var c: Variant = comps.get(comp, null)
	if c == null or not (c is Dictionary):
		return default
	var d: Dictionary = c
	return d.get(key, default)


static func as_int(comps: Dictionary, comp: StringName, key: StringName, default := 0) -> int:
	return int(field(comps, comp, key, default))


static func as_float(comps: Dictionary, comp: StringName, key: StringName, default := 0.0) -> float:
	return float(field(comps, comp, key, default))


static func as_vec2(comps: Dictionary, comp: StringName, key: StringName,
		default := Vector2.ZERO) -> Vector2:
	var v: Variant = field(comps, comp, key, default)
	return v if v is Vector2 else default


static func as_bool(comps: Dictionary, comp: StringName, key: StringName, default := false) -> bool:
	return bool(field(comps, comp, key, default))


## 把组件字段写进目标字典(不存在则保留目标原值)。
## 用于"服务器快照 -> 本地实体"这种逐字段覆盖的场合。
static func apply(dst: Dictionary, comps: Dictionary, comp: StringName,
		mapping: Dictionary) -> void:
	for key in mapping:
		var dk: Variant = mapping[key]
		if comps.has(comp):
			var c: Dictionary = comps[comp]
			if c.has(key):
				dst[dk] = c[key]
