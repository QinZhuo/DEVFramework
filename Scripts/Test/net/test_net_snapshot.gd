extends TestCase

## 快照编解码的往返正确性与带宽有效性。
##
## 这几条是联机的"地基": 编解码错一个字节, 表现就是"玩家位置乱飞", 而且极难定位。

const Move := preload("res://Scripts/Entity/ECS/ECSDemoMoveComponent.gd")
const Health := preload("res://Scripts/Entity/ECS/HealthComponent.gd")


func _make_schema() -> NetSchema:
	var s := NetSchema.new()
	s.register(Move, {
		&"pos": NetSchema.T_VECTOR2,
		&"vel": NetSchema.T_VECTOR2,
	})
	s.register(Health, {
		&"hp": NetSchema.T_INT,
		&"max_hp": NetSchema.T_INT,
	})
	return s


func test_schema_registers_components() -> void:
	var s := _make_schema()
	assert_eq(s.size(), 2, "应注册两个组件")
	assert_true(s.has(&"ECSDemoMoveComponent"), "组件名应可查")
	assert_false(s.has(&"NotExist"), "未注册组件不应命中")


func test_varint_roundtrip() -> void:
	var cases := [0, 1, 63, 64, 127, 128, 255, 256, 16383, 16384, 1 << 20, -1, -64, -100000]
	var buf := StreamPeerBuffer.new()
	for v in cases:
		NetSnapshotCodec.put_varint(buf, int(v))
	buf.seek(0)
	for v in cases:
		assert_eq(NetSnapshotCodec.get_varint(buf), int(v), "varint 往返失败: %d" % int(v))


func test_varint_compact_for_small_values() -> void:
	# 无符号版: tick/netId 恒为正, 127 以内是 1 字节
	var buf := StreamPeerBuffer.new()
	NetSnapshotCodec.put_uvarint(buf, 100)
	assert_eq(buf.get_size(), 1, "uvarint(100) 应压成 1 字节")
	buf.clear()
	NetSnapshotCodec.put_uvarint(buf, 127)
	assert_eq(buf.get_size(), 1, "uvarint(127) 应是 1 字节边界")
	buf.clear()
	NetSnapshotCodec.put_uvarint(buf, 128)
	assert_eq(buf.get_size(), 2, "uvarint(128) 需要 2 字节")
	buf.clear()
	NetSnapshotCodec.put_uvarint(buf, 100000)
	assert_eq(buf.get_size(), 3, "uvarint(100000) 应压成 3 字节")


func test_varint_zigzag_handles_negatives() -> void:
	# 有符号版: 负数必须能正确往返, 代价是多 1 bit
	var buf := StreamPeerBuffer.new()
	for v in [-1, -100, -100000, 100]:
		buf.clear()
		NetSnapshotCodec.put_varint(buf, v)
		buf.seek(0)
		assert_eq(NetSnapshotCodec.get_varint(buf), v, "zigzag 往返失败: %d" % v)
	buf.clear()
	NetSnapshotCodec.put_varint(buf, -1)
	assert_eq(buf.get_size(), 1, "zigzag(-1) 也应是 1 字节")


func test_snapshot_roundtrip() -> void:
	var s := _make_schema()
	var snap := {
		2: {
			&"ECSDemoMoveComponent": {&"pos": Vector2(1.5, -2.25), &"vel": Vector2(0.5, 0.0)},
			&"HealthComponent": {&"hp": 87, &"max_hp": 100},
		},
		5: {
			&"ECSDemoMoveComponent": {&"pos": Vector2(10.0, 20.0)},
		},
	}
	var bytes := NetSnapshotCodec.encode_snapshot(s, snap, 1234, 1200, NetProtocol.SNAP_KEYFRAME)
	assert_true(bytes.size() > 0, "编码结果不应为空")

	var dec := NetSnapshotCodec.decode_snapshot(s, bytes)
	assert_eq(int(dec["tick"]), 1234, "tick 不一致")
	assert_eq(int(dec["base_tick"]), 1200, "base_tick 不一致")
	assert_eq(int(dec["flags"]), NetProtocol.SNAP_KEYFRAME, "flags 不一致")

	var ents: Dictionary = dec["entities"]
	assert_eq(ents.size(), 2, "实体数不一致")
	var e2: Dictionary = ents[2]
	assert_eq(e2.size(), 2, "实体 2 应有两个组件")
	var move2: Dictionary = e2[&"ECSDemoMoveComponent"]
	assert_approx(move2[&"pos"], Vector2(1.5, -2.25), "pos 往返失真")
	assert_approx(move2[&"vel"], Vector2(0.5, 0.0), "vel 往返失真")
	assert_eq(int((e2[&"HealthComponent"] as Dictionary)[&"hp"]), 87, "hp 不一致")

	# 实体 5 只发了 pos, 不应出现 vel 键
	var move5: Dictionary = (ents[5] as Dictionary)[&"ECSDemoMoveComponent"]
	assert_eq(move5.size(), 1, "未赋值的字段不应被编码")
	assert_approx(move5[&"pos"], Vector2(10.0, 20.0), "pos 往返失真")


func test_snapshot_is_deterministic() -> void:
	var s := _make_schema()
	# 同样的逻辑内容, 不同的插入顺序 —— 编出的字节必须一致
	var a := {
		7: {&"HealthComponent": {&"hp": 5}},
		3: {&"HealthComponent": {&"hp": 9}},
	}
	var b := {
		3: {&"HealthComponent": {&"hp": 9}},
		7: {&"HealthComponent": {&"hp": 5}},
	}
	var ba := NetSnapshotCodec.encode_snapshot(s, a, 10, 9)
	var bb := NetSnapshotCodec.encode_snapshot(s, b, 10, 9)
	assert_eq(ba, bb, "同样的状态必须编出同样的字节(否则无法对拍/回放)")


func test_diff_detects_only_changes() -> void:
	var prev := {
		1: {&"ECSDemoMoveComponent": {&"pos": Vector2.ZERO, &"vel": Vector2.ONE}},
		2: {&"ECSDemoMoveComponent": {&"pos": Vector2(5, 5), &"vel": Vector2.ONE}},
	}
	var cur := {
		1: {&"ECSDemoMoveComponent": {&"pos": Vector2(1, 0), &"vel": Vector2.ONE}},  # pos 变了
		2: {&"ECSDemoMoveComponent": {&"pos": Vector2(5, 5), &"vel": Vector2.ONE}},  # 没变
	}
	var d := NetSnapshotCodec.diff_fields(prev, cur)
	# 只有实体 1 的 pos 变化
	assert_eq(d.size(), 1, "应只报一处变化, 实际 %d" % d.size())


func test_bandwidth_small_vs_full() -> void:
	var s := _make_schema()
	# 模拟 32 个实体, 只有 1 个在动
	var full := {}
	for i in 32:
		full[i + 1] = {&"ECSDemoMoveComponent": {&"pos": Vector2(i, i), &"vel": Vector2.ZERO}}
	var changed := {}
	changed[1] = {&"ECSDemoMoveComponent": {&"pos": Vector2(99, 99)}}

	var full_bytes := NetSnapshotCodec.encode_snapshot(s, full, 100, 99, NetProtocol.SNAP_KEYFRAME)
	var diff_bytes := NetSnapshotCodec.encode_snapshot(s, changed, 100, 99)
	assert_true(diff_bytes.size() * 10 < full_bytes.size(),
		"差分应显著小于全量 (diff=%d full=%d)" % [diff_bytes.size(), full_bytes.size()])
	assert_true(diff_bytes.size() <= 32, "单实体单字段应 <= 32 字节, 实际 %d" % diff_bytes.size())
