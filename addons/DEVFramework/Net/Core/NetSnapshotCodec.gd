class_name NetSnapshotCodec extends RefCounted

## 快照的线格式编解码: 把"哪些实体的哪些字段变了"压成字节, 再解回来。
##
## 设计要点(每一条都对应一个真实带宽问题):
##   1. 按 **netId 而非行号** 传输 —— 行号会因结构变化重排, 两端对不上。
##   2. 字段级差分 —— 只发变化的字段, 静止实体的开销趋近于 0。
##   3. 变长整数(VarInt) —— tick 和 id 在几百的量级, 用 1~2 字节而不是 4~8。
##   4. 稀疏行索引 —— 只发"变了的那些行", 而不是整列数组。
##
## 编解码两端共用 NetSchema 的字段顺序, 所以 schema 必须一致。

## 编码一个快照。
## [param snapshot] 形如 {net_id: {comp_name: {field: value}}}
## [param changed_only] 不为空时, 只编码其中列出的 (net_id, comp, field) 三元组
static func encode_snapshot(schema: NetSchema, snapshot: Dictionary,
		tick: int, base_tick: int, flags: int = 0) -> PackedByteArray:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.put_u8(NetProtocol.MSG_SNAPSHOT)
	buf.put_u8(flags & 0xFF)
	put_uvarint(buf, tick)
	put_uvarint(buf, base_tick)
	put_uvarint(buf, snapshot.size())

	# 按 netId 升序, 保证同样的状态编出同样的字节(可测试、可回放)
	var ids: Array = snapshot.keys()
	ids.sort()

	# netId 用**增量**而不是原值: 升序之后相邻两个往往只差 1~2,
	# 一个 netId 从 2 字节压到 1 字节。实体越多、越密集, 收益越大。
	var prev_id := 0
	for nid in ids:
		var cid := int(nid)
		put_uvarint(buf, cid - prev_id)
		prev_id = cid
		var comps: Dictionary = snapshot[nid]
		put_uvarint(buf, comps.size())
		for comp_name in comps:
			var decl := schema.get_component(comp_name)
			if decl.is_empty():
				continue
			var values: Dictionary = comps[comp_name]
			var fields: Array = decl.fields
			# 字段掩码: 先写"哪些字段存在", 再只写存在的那些
			var mask_bytes := (fields.size() + 7) / 8
			var mask := PackedByteArray()
			mask.resize(mask_bytes)
			var present: Array = []
			for i in fields.size():
				var fname: StringName = fields[i].name
				if values.has(fname):
					mask[i >> 3] |= (1 << (i & 7))
					present.append(i)
			put_uvarint(buf, _comp_index(schema, comp_name))
			buf.put_data(mask)
			for i in present:
				_put_field(buf, fields[i].type, values[fields[i].name])
	return buf.data_array


## 解码一个快照。返回 {tick, base_tick, flags, entities: {net_id: {comp: {field: value}}}}
static func decode_snapshot(schema: NetSchema, data: PackedByteArray, offset: int = 1) -> Dictionary:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.data_array = data
	buf.seek(offset)

	var out := {
		flags = buf.get_u8(),
		tick = 0, base_tick = 0,
		entities = {},
	}
	out.tick = int(get_uvarint(buf))
	out.base_tick = int(get_uvarint(buf))
	var count := int(get_uvarint(buf))
	var comps_table: Array = schema.get_components()
	# netId 是增量编码的, 这里累加还原
	var prev_id := 0
	for _i in count:
		prev_id += int(get_uvarint(buf))
		var nid := prev_id
		var comp_count := int(get_uvarint(buf))
		var comps := {}
		for _j in comp_count:
			var ci := int(get_uvarint(buf))
			if ci < 0 or ci >= comps_table.size():
				return {}
			var decl: Dictionary = comps_table[ci]
			var fields: Array = decl.fields
			var mask_bytes := (fields.size() + 7) / 8
			var mask: PackedByteArray = buf.get_data(mask_bytes)[1]
			var values := {}
			for k in fields.size():
				if (mask[k >> 3] & (1 << (k & 7))) == 0:
					continue
				values[fields[k].name] = _get_field(buf, fields[k].type)
			comps[decl.name] = values
		out.entities[nid] = comps
	return out


## 计算两份快照之间变化的字段集合, 返回 {(net_id, comp, field): true}
## 与服务端的 "acked 基线" 对比配合使用。
static func diff_fields(prev: Dictionary, cur: Dictionary) -> Dictionary:
	var out := {}
	for nid in cur:
		var cur_comps: Dictionary = cur[nid]
		var prev_comps: Dictionary = prev.get(nid, {})
		for comp_name in cur_comps:
			var cur_vals: Dictionary = cur_comps[comp_name]
			var prev_vals: Dictionary = prev_comps.get(comp_name, {})
			for fname in cur_vals:
				if not prev_vals.has(fname) or prev_vals[fname] != cur_vals[fname]:
					out[_key(nid, comp_name, fname)] = true
	return out


static func _key(nid, comp_name, fname) -> String:
	return "%d|%s|%s" % [int(nid), String(comp_name), String(fname)]


static func _comp_index(schema: NetSchema, comp_name) -> int:
	var table: Array = schema.get_components()
	for i in table.size():
		if StringName(table[i].name) == StringName(comp_name):
			return i
	return 0


# ---- 生命周期事件(走可靠通道) ----
# 差分包丢了下一帧会补, 但"实体没了"丢一次客户端就永远留个幽灵。
# 所以生成/销毁单独走可靠通道, 且带完整初始字段(新实体在差分里是没有值的)。


## 编码一批事件。
## [param events] 形如 [{type: EVT_SPAWN, net_id: 5, comps: {comp: {f: v}}},
##                      {type: EVT_DESPAWN, net_id: 7}]
static func encode_events(schema: NetSchema, events: Array) -> PackedByteArray:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.put_u8(NetProtocol.MSG_EVENT)
	put_uvarint(buf, events.size())
	for ev in events:
		var e: Dictionary = ev
		buf.put_u8(int(e.get("type", 0)))
		put_uvarint(buf, int(e.get("net_id", 0)))
		match int(e.get("type", 0)):
			NetProtocol.EVT_SPAWN:
				var comps: Dictionary = e.get("comps", {})
				put_uvarint(buf, comps.size())
				for comp_name in comps:
					var decl := schema.get_component(comp_name)
					if decl.is_empty():
						continue
					var values: Dictionary = comps[comp_name]
					put_uvarint(buf, _comp_index(schema, comp_name))
					for f in decl.fields:
						var fname: StringName = f.name
						# 生成时所有声明字段都写, 缺失的给默认值, 保证两端结构一致
						_put_field(buf, f.type, values.get(fname, _default_for(f.type)))
			NetProtocol.EVT_CUSTOM:
				var payload = e.get("payload", "")
				var bytes := str(payload).to_utf8_buffer()
				put_uvarint(buf, bytes.size())
				buf.put_data(bytes)
	return buf.data_array


## 解码一批事件。返回事件数组(格式同 encode_events 的输入)
static func decode_events(schema: NetSchema, data: PackedByteArray, offset: int = 1) -> Array:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.data_array = data
	buf.seek(offset)
	var count := int(get_uvarint(buf))
	var out: Array = []
	var table: Array = schema.get_components()
	for _i in count:
		var t := buf.get_u8()
		var nid := int(get_uvarint(buf))
		var ev := {type = t, net_id = nid}
		match t:
			NetProtocol.EVT_SPAWN:
				var cc := int(get_uvarint(buf))
				var comps := {}
				for _j in cc:
					var ci := int(get_uvarint(buf))
					if ci < 0 or ci >= table.size():
						continue
					var decl: Dictionary = table[ci]
					var values := {}
					for f in decl.fields:
						values[f.name] = _get_field(buf, f.type)
					comps[decl.name] = values
				ev["comps"] = comps
			NetProtocol.EVT_CUSTOM:
				var n := int(get_uvarint(buf))
				if n > 0 and buf.get_available_bytes() >= n:
					ev["payload"] = buf.get_data(n)[1].get_string_from_utf8()
		out.append(ev)
	return out


static func _default_for(type: int):
	match type:
		NetSchema.T_INT:
			return 0
		NetSchema.T_FLOAT:
			return 0.0
		NetSchema.T_BOOL:
			return false
		NetSchema.T_VECTOR2:
			return Vector2.ZERO
		NetSchema.T_VECTOR2Q:
			return Vector2.ZERO
		NetSchema.T_VECTOR3:
			return Vector3.ZERO
	return null


# ---- 变长整数 ----
# 分两套: tick/netId/计数 恒为正, 走无符号版(0..127 只占 1 字节);
# 只有可能为负的量(增量、坐标差)才走 zigzag 的有符号版。

static func put_uvarint(buf: StreamPeerBuffer, value: int) -> void:
	var v := value
	while v >= 0x80:
		buf.put_u8((v & 0x7F) | 0x80)
		v >>= 7
	buf.put_u8(v & 0x7F)


static func get_uvarint(buf: StreamPeerBuffer) -> int:
	var result := 0
	var shift := 0
	while true:
		var b := buf.get_u8()
		result |= (b & 0x7F) << shift
		if (b & 0x80) == 0:
			break
		shift += 7
		if shift > 63:
			break
	return result


static func put_varint(buf: StreamPeerBuffer, value: int) -> void:
	var v := (value << 1) ^ (value >> 63)   # zigzag
	put_uvarint(buf, v)


static func get_varint(buf: StreamPeerBuffer) -> int:
	var result := get_uvarint(buf)
	return (result >> 1) ^ -(result & 1)


static func _put_field(buf: StreamPeerBuffer, type: int, value) -> void:
	match type:
		NetSchema.T_INT:
			put_varint(buf, int(value))
		NetSchema.T_FLOAT:
			buf.put_float(float(value))
		NetSchema.T_BOOL:
			buf.put_u8(1 if bool(value) else 0)
		NetSchema.T_VECTOR2:
			var v := value as Vector2
			buf.put_float(v.x)
			buf.put_float(v.y)
		NetSchema.T_VECTOR2Q:
			var vq := value as Vector2
			buf.put_u16(_quant(vq.x))
			buf.put_u16(_quant(vq.y))
		NetSchema.T_VECTOR3:
			var v3 := value as Vector3
			buf.put_float(v3.x)
			buf.put_float(v3.y)
			buf.put_float(v3.z)


## 世界坐标 -> uint16。钳到 [0, 65535] 而不是溢出: 溢出会变成"跑到地图另一端",
## 钳制只是贴在边缘, 后者的错误可控得多。
static func _quant(v: float) -> int:
	var lo := -NetProtocol.WORLD_QUANT_RANGE
	var hi := NetProtocol.WORLD_QUANT_RANGE
	var t := clampf((v - lo) / (hi - lo), 0.0, 1.0)
	return int(round(t * 65535.0))


static func _dequant(q: int) -> float:
	var lo := -NetProtocol.WORLD_QUANT_RANGE
	var hi := NetProtocol.WORLD_QUANT_RANGE
	return lo + (float(q) / 65535.0) * (hi - lo)


static func _get_field(buf: StreamPeerBuffer, type: int):
	match type:
		NetSchema.T_INT:
			return int(get_varint(buf))
		NetSchema.T_FLOAT:
			return buf.get_float()
		NetSchema.T_BOOL:
			return buf.get_u8() != 0
		NetSchema.T_VECTOR2:
			var x := buf.get_float()
			return Vector2(x, buf.get_float())
		NetSchema.T_VECTOR2Q:
			var qx := buf.get_u16()
			return Vector2(_dequant(qx), _dequant(buf.get_u16()))
		NetSchema.T_VECTOR3:
			var x3 := buf.get_float()
			var y3 := buf.get_float()
			return Vector3(x3, y3, buf.get_float())
	return null
