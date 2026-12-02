extends TestCase

## 固定时钟 / netId 注册表 / 回溯命中判定 —— 这三块是联机的"地基配件"。
##
## 尤其是时钟: 变步长驱动是联机最常见的隐形杀手, 必须能证明它是定步长的。


func test_clock_produces_fixed_steps() -> void:
	var clock := NetClock.new(60.0)
	# 喂 1 秒的变长帧, 应该恰好产出约 60 个 tick
	var ticks := 0
	var rng := RandomNumberGenerator.new()
	rng.seed = 12345
	var fed := 0.0
	while fed < 1.0:
		var dt := rng.randf_range(0.005, 0.033)   # 5ms ~ 33ms 抖动
		dt = minf(dt, 1.0 - fed)
		ticks += clock.advance(dt)
		fed += dt
	assert_true(ticks >= 58 and ticks <= 62,
		"1 秒应收敛到 ~60 tick, 实际 %d" % ticks)


func test_clock_respects_max_catchup() -> void:
	var clock := NetClock.new(60.0)
	clock.max_catchup = 4
	# 一次卡顿 1 秒: 不应补跑 60 帧, 而应被钳制
	var steps := clock.advance(1.0)
	assert_eq(steps, 4, "补步应被 max_catchup 限制")
	assert_true(clock.dropped_catchup > 0, "应记录被丢弃的补步")


func test_clock_set_tick_resets_accumulator() -> void:
	var clock := NetClock.new(60.0)
	clock.advance(0.5)
	clock.set_tick(1000)
	assert_eq(clock.current_tick, 1000, "set_tick 未生效")
	# 对齐后不应残留半帧的累积
	assert_true(clock.get_alpha() < 0.01, "对齐后累积时间应清零")


func test_registry_allocates_unique_ids() -> void:
	var reg := NetEntityRegistry.new()
	var a := reg.allocate(1001)
	var b := reg.allocate(1002)
	assert_ne(a, b, "netId 不应重复")
	assert_ne(a, NetEntityRegistry.ID_NONE, "不应返回 0")
	assert_eq(reg.entity_of(a), 1001, "反查失败")
	assert_eq(reg.net_of(1001), a, "正查失败")


func test_registry_bind_and_release() -> void:
	var reg := NetEntityRegistry.new()
	assert_true(reg.bind(7, 500), "绑定失败")
	assert_eq(reg.entity_of(7), 500, "绑定后反查失败")
	assert_false(reg.bind(7, 501), "重复 netId 应绑定失败")
	reg.release_net(7)
	assert_eq(reg.entity_of(7), -1, "释放后应查不到")
	assert_eq(reg.size(), 0, "释放后应为空")


func test_registry_ids_are_sorted() -> void:
	var reg := NetEntityRegistry.new()
	reg.bind(9, 100)
	reg.bind(3, 101)
	reg.bind(7, 102)
	var ids := reg.net_ids()
	assert_eq(ids.size(), 3, "数量不对")
	# 升序保证两端遍历顺序一致(编解码可对拍的前提)
	for i in ids.size() - 1:
		assert_true(ids[i] < ids[i + 1], "netIds 必须升序")


func test_lagcomp_interpolates_position() -> void:
	var lc := NetLagCompensation.new()
	lc.record(100, {1: Vector2(0, 0)})
	lc.record(102, {1: Vector2(10, 0)})
	# 中间帧应插值出来, 而不是取最近邻
	var mid: Variant = lc.get_position_at(1, 101)
	assert_true(mid != null, "应能取到插值位置")
	assert_approx(mid, Vector2(5, 0), "101 帧应插值到中点")


func test_lagcomp_clamps_out_of_range() -> void:
	var lc := NetLagCompensation.new()
	lc.record(100, {1: Vector2(3, 3)})
	# 早于历史: 返回最旧值而不是 null(否则命中判定会漏)
	assert_approx(lc.get_position_at(1, 50), Vector2(3, 3), "过早的 tick 应退化为最旧值")
	assert_approx(lc.get_position_at(1, 999), Vector2(3, 3), "过晚的 tick 应退化为最新值")


func test_lagcomp_refuses_rewind_for_high_ping() -> void:
	var lc := NetLagCompensation.new()
	lc.max_rewind_rtt_ms = 300
	# 低延迟: 正常回溯
	var t := lc.rewind_tick_for(60, 1000)
	assert_true(t > 0 and t < 1000, "60ms 应回溯到较早的 tick, 实际 %d" % t)
	# 高延迟: 拒绝回溯(返回 -1), 由调用方退回纯权威判定
	assert_eq(lc.rewind_tick_for(500, 1000), -1, "500ms 应拒绝回溯")


func test_lagcomp_rewind_is_bounded() -> void:
	var lc := NetLagCompensation.new()
	lc.max_rewind_ticks = 12
	# 即使延迟很大(但未超 RTT 阈值), 回溯深度也不能无限
	var t := lc.rewind_tick_for(250, 1000)
	assert_true(1000 - t <= 12, "回溯深度应被 max_rewind_ticks 限制, 实际回溯 %d" % (1000 - t))


func test_lagcomp_hit_regression() -> void:
	# 经典场景: 目标在移动, 射手按自己屏幕上的位置开枪。
	# 回溯到射手看到的时刻应该命中; 用"当前位置"判定则会打空。
	var lc := NetLagCompensation.new()
	var target := 42
	# 目标每 tick 向右移动 10
	for i in 20:
		lc.record(100 + i, {target: Vector2(float(i) * 10.0, 0.0)})

	# 射手看到的时刻是 tick 105, 目标在 x=50
	var shooter_sees: Variant = lc.get_position_at(target, 105)
	assert_approx(shooter_sees, Vector2(50, 0), "回溯位置不对")

	# 射手朝正右方开枪, 原点在 x=40
	var shots := [{origin = Vector2(40, 0), dir = Vector2.RIGHT, radius = 12.0}]
	var hits := lc.resolve_hits([target], shots, 105)
	assert_eq(hits.size(), 1, "回溯到射手视角应命中")

	# 反证: 若目标真的在最后位置(x=190)而射手只有射程以内的判定,
	# 用"最新位置"配一个短射程判定就会落空 —— 说明位置取错确实改变结果。
	# 这里用"朝左射击"做干净对比: 射手在 x=100 朝左, 只有 x<100 的目标才会被命中。
	var left_shot := [{origin = Vector2(100, 0), dir = Vector2.LEFT, radius = 12.0}]
	# 回到 tick 105(目标在 x=50, 在射手左侧) -> 命中
	assert_eq(lc.resolve_hits([target], left_shot, 105).size(), 1,
		"射手视角(tick 105, 目标在左侧)应命中")
	# 用最新状态(tick 119, 目标在 x=190, 已在射手右侧) -> 应打空
	assert_eq(lc.resolve_hits([target], left_shot, 119).size(), 0,
		"按最新位置判定应打空 —— 这正是回溯要纠正的偏差")
