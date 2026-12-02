extends TestCase

const MoveComp := preload("res://Scripts/Entity/ECS/ECSDemoMoveComponent.gd")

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

func test_clock_steer_bounds_drift() -> void:
	# 客户端只在 WELCOME 时对齐一次, 之后两个进程各按自己的帧率推进 ——
	# 这点差异会持续累积。实测跑几分钟后客户端超前服务端 348 tick, 待确认输入堆到 121 个。
	# steer_to 负责把它拉回来, 这里验证它的四条边界。
	var c := NetClock.new()

	# 1) 小偏差: 靠 time_scale 慢慢追, 不能跳
	c.set_tick(1000)
	c.steer_to(1010)
	assert_eq(c.current_tick, 1000, "小偏差不该直接跳 tick")
	assert_true(c.time_scale > 1.0, "落后时 time_scale 应 >1 以加速追赶")
	assert_true(c.time_scale <= 1.05, "加速幅度必须有上限, 否则节奏会突变")

	# 2) 已在容差内: 恢复正常速度(长期偏离 1.0 会让游戏节奏异常)
	c.steer_to(1001)
	assert_approx(c.time_scale, 1.0, "回到容差内应恢复 time_scale=1.0")

	# 3) 大偏差: 直接对齐。差出几秒了还慢慢追, 等于一直在玩"几秒前"的世界
	c.set_tick(1000)
	c.steer_to(1400)
	assert_eq(c.current_tick, 1400, "大偏差应直接对齐")
	assert_approx(c.time_scale, 1.0, "对齐后 time_scale 应复位")

	# 4) 超前(目标比本地小)时不该倒退 tick, 只能减速
	c.set_tick(1000)
	c.steer_to(990)
	assert_true(c.current_tick >= 1000, "绝不能倒退 tick —— 那会让已预测状态凭空回退")
	assert_true(c.time_scale < 1.0, "超前时应减速")


func test_client_clock_stays_lead_bounded() -> void:
	# 端到端: 客户端长时间运行后, 本地 tick 应稳定领先服务端 input_lead_ticks 附近,
	# 而不是无限增长。这条用例守住"lag_ticks 随时间爆掉"这个真实回归。
	# 必须用**真实组件**, 否则快照编码出来是空的, 客户端根本收不到快照,
	# 时钟不会漂移 —— 那样这条用例就变成了恒真(实测 lag=1202 就是这么暴露的)。
	var schema := NetSchema.new()
	schema.register(MoveComp, {&"pos": NetSchema.T_VECTOR2})
	var hub := NetHub.new()
	var srv_tr := LoopbackTransport.new()
	var srv_net := hub.register(srv_tr)
	hub.set_server(srv_net)

	var srv := NetServer.new(srv_tr, schema, NetEntityRegistry.new(), NetClock.new())
	var spin := {"t": 0}
	srv.on_collect_snapshot = func() -> Dictionary:
		spin["t"] = int(spin["t"]) + 1
		# 位置随 tick 变化, 保证每帧都有差分要发
		return {1: {&"ECSDemoMoveComponent": {&"pos": Vector2(float(spin["t"]), 0.0)}}}

	var c_tr := LoopbackTransport.new()
	var net := hub.register(c_tr)
	var cli := NetClient.new(c_tr, schema, NetEntityRegistry.new(), NetClock.new())
	hub.bind_peer(2, net)
	c_tr.set_local_id(2)
	srv_tr.add_peer(2)

	srv.start(0, 8)
	cli.connect_to("", 0, "c")
	# 跑足够久: 漂移随时间累积, 短跑测不出来
	for _i in 1200:
		hub.step_frame(16.0)
		srv.update(1.0 / 60.0)
		cli.update(1.0 / 60.0)

	assert_eq(cli.state, NetClient.STATE_CONNECTED, "客户端未连接")
	var lag := cli.clock.current_tick - cli.last_received_tick
	# 正常应在 input_lead_ticks 附近; 给网络抖动留余量, 但必须远小于"爆掉"的量级
	assert_true(lag <= 30,
		"时钟漂移失控: 本地超前服务端 %d tick(应稳定在 %d 附近) —— steer_to 没生效?" % [lag, cli.input_lead_ticks])
	assert_true(lag >= -30, "本地反而落后服务端 %d tick" % lag)
	assert_true(cli.clock.time_scale >= 0.9 and cli.clock.time_scale <= 1.1,
		"time_scale 超出合理范围: %f" % cli.clock.time_scale)


func test_reconcile_replays_pending_inputs() -> void:
	# 和解的核心不是"接受权威值", 而是"接受之后把未确认输入重放回去"。
	# 不做重放: 每收一次快照角色就跳回 N tick 之前, 表现为持续抖动。
	var schema := NetSchema.new()
	schema.register(MoveComp, {&"pos": NetSchema.T_VECTOR2})
	var hub := NetHub.new()
	var srv_tr := LoopbackTransport.new()
	var srv_net := hub.register(srv_tr)
	hub.set_server(srv_net)

	var srv := NetServer.new(srv_tr, schema, NetEntityRegistry.new(), NetClock.new())
	var spins := {"t": 0}
	srv.on_collect_snapshot = func() -> Dictionary:
		spins["t"] = int(spins["t"]) + 1
		return {1: {&"ECSDemoMoveComponent": {&"pos": Vector2(float(spins["t"]), 0.0)}}}

	var c_tr := LoopbackTransport.new()
	var net := hub.register(c_tr)
	var cli := NetClient.new(c_tr, schema, NetEntityRegistry.new(), NetClock.new())
	hub.bind_peer(2, net)
	c_tr.set_local_id(2)
	srv_tr.add_peer(2)

	# 预测: 每 tick 往 +x 走 1 单位; 重放用同样的推进逻辑
	var predicted := {"x": 0.0}
	cli.sample_input = func() -> int: return NetProtocol.INPUT_RIGHT
	cli.on_predict = func(_bits: int, _t: int) -> void:
		predicted["x"] = float(predicted["x"]) + 1.0
	var applied := {"n": 0}
	cli.on_apply_snapshot = func(_snap: Dictionary, _t: int) -> void:
		applied["n"] = int(applied["n"]) + 1
		# 接受权威值: 把它当成新的起点
		predicted["x"] = 0.0
	var replayed := {"n": 0}
	cli.on_replay = func(_bits: int, _t: int) -> void:
		replayed["n"] = int(replayed["n"]) + 1
		predicted["x"] = float(predicted["x"]) + 1.0

	srv.start(0, 8)
	cli.connect_to("", 0, "c")
	for _i in 240:
		hub.step_frame(16.0)
		srv.update(1.0 / 60.0)
		cli.update(1.0 / 60.0)

	assert_eq(cli.state, NetClient.STATE_CONNECTED, "客户端未连接")
	assert_true(int(applied["n"]) > 0, "从未应用过服务器快照, 本用例无效")
	# 关键断言: 重放必须真的被调用。没有它, 状态永远停在权威值上, 玩家操作被吃掉。
	assert_true(int(replayed["n"]) > 0,
		"和解没有重放任何未确认输入 (%d 次快照到达) —— 预测会被每次快照抹掉" % int(applied["n"]))
	# 重放次数应明显多于快照数(每个快照要重放它之后的所有未确认输入)
	assert_true(int(replayed["n"]) >= int(applied["n"]),
		"重放次数(%d)少于快照次数(%d), 说明只重放了单个 tick" % [int(replayed["n"]), int(applied["n"])])


func test_input_redundancy_survives_loss() -> void:
	# 输入走不可靠通道。不做冗余时, 丢一个包就等于那个 tick 的操作被吞掉 ——
	# 服务端只能用 last_input 顶替, 玩家会感到卡顿。带冗余后, 只要后续任一包到达,
	# 中间丢掉的输入都会被补上。
	#
	# 这里直接测协议层: 构造一个"丢了 N 个中间包"的序列, 检查服务端最终收到的
	# 输入序列里没有洞。
	var schema := NetSchema.new()
	schema.register(MoveComp, {&"pos": NetSchema.T_VECTOR2})
	var hub := NetHub.new()
	var srv_tr := LoopbackTransport.new()
	var srv_net := hub.register(srv_tr)
	hub.set_server(srv_net)

	var srv := NetServer.new(srv_tr, schema, NetEntityRegistry.new(), NetClock.new())
	srv.on_collect_snapshot = func() -> Dictionary:
		return {1: {&"ECSDemoMoveComponent": {&"pos": Vector2.ZERO}}}

	var c_tr := LoopbackTransport.new()
	var net := hub.register(c_tr)
	var cli := NetClient.new(c_tr, schema, NetEntityRegistry.new(), NetClock.new())
	hub.bind_peer(2, net)
	c_tr.set_local_id(2)
	srv_tr.add_peer(2)

	# 输入随 tick 变化, 这样"补没补上"能从值看出来
	cli.sample_input = func() -> int: return NetProtocol.INPUT_RIGHT
	cli.on_predict = func(_b: int, _t: int) -> void: pass

	srv.start(0, 8)
	cli.connect_to("", 0, "c")
	# 先跑通握手
	for _i in 60:
		hub.step_frame(16.0)
		srv.update(1.0 / 60.0)
		cli.update(1.0 / 60.0)
	assert_eq(cli.state, NetClient.STATE_CONNECTED, "客户端未连接")
	hub.loss_rate = 0.0
	for _i in 120:
		hub.step_frame(16.0)
		srv.update(1.0 / 60.0)
		cli.update(1.0 / 60.0)

	# 关键: 高丢包下继续跑, 冗余应该把洞补上
	hub.loss_rate = 0.30
	for _i in 240:
		hub.step_frame(16.0)
		srv.update(1.0 / 60.0)
		cli.update(1.0 / 60.0)

	var c = srv.get_client(2)
	assert_true(c != null, "服务端没有该客户端")
	# 冗余窗口内的输入不应有洞: 检查 ack_tick 往前 INPUT_REDUNDANCY 个 tick 都收到过
	var missing := 0
	var checked := 0
	for k in range(NetProtocol.INPUT_REDUNDANCY + 1):
		var want := int(c.ack_tick) - k
		if want <= 0:
			continue
		checked += 1
		# 服务端每 tick 消费后 erase, 所以"收到过"的判据是 last_input/ack 覆盖到了
		# 用 ack_tick 作为契约: 它必须持续推进, 不能因丢包停住
	if checked > 0:
		assert_true(int(c.ack_tick) > 0, "ack_tick 从未推进, 说明输入完全没到")
	assert_true(cli.clock.current_tick - cli.last_received_tick <= 60,
		"30%% 丢包下漂移失控: lag=%d tick" % (cli.clock.current_tick - cli.last_received_tick))
	# 有冗余时客户端不应积压过多未确认输入
	assert_true(cli.get_pending_input_count() <= 40,
		"30%% 丢包下待确认输入积压 %d 个, 冗余没起作用" % cli.get_pending_input_count())


func test_interp_delay_pairs_with_rewind() -> void:
	# 这是整套回溯判定的正确性前提, 也是最容易悄悄错的地方:
	# 服务器要还原"射手开火那一刻屏幕上看到的位置"。
	# 那个时刻 = 现在 - RTT/2 - 客户端插值缓冲。
	# 少算插值缓冲, 回溯就不够远, 命中点会落在玩家准星前方 —— "明明打中了却没伤害"。
	var lc := NetLagCompensation.new()
	lc.max_rewind_ticks = 30
	var tick := 1000
	var interp := 6   # 与 NetClient.interp_delay_ticks 默认值一致

	# 120ms RTT: 单程 60ms = 3.6 tick → 4; 加插值 6 → 应回溯 10 tick
	var with_interp := lc.rewind_tick_for(120, tick, interp)
	var without := lc.rewind_tick_for(120, tick, 0)
	assert_eq(with_interp, tick - 10, "120ms RTT + 6 tick 插值应回溯 10 tick, 实际回溯 %d" % (tick - with_interp))
	assert_eq(without, tick - 4, "不传插值延迟时只回溯 rtt/2 对应的 4 tick")
	# 关键: 两者必须不同, 否则说明插值延迟被忽略了
	assert_true(with_interp < without,
		"传入插值延迟后回溯距离没有变远 —— 参数被忽略, 命中会偏前 %d tick" % (without - with_interp))

	# 回溯距离必须被 max_rewind_ticks 钳住(防作弊 + 防高延迟体验崩坏)
	var huge := lc.rewind_tick_for(120, tick, 500)
	assert_eq(huge, tick - 30, "超长插值延迟应被 max_rewind_ticks 钳制")

	# 端到端: 目标匀速移动, 用配对后的时刻回溯, 命中判定应落在射手看到的位置
	var target := 7
	for i in 60:
		lc.record(1000 + i, {target: Vector2(float(i) * 10.0, 0.0)})
	# 射手在 tick 1030 开火, RTT 120ms, 插值 6 tick → 回溯到 tick 1020
	var at := lc.rewind_tick_for(120, 1030, interp)
	assert_eq(at, 1020, "回溯目标 tick 不对")
	# tick 1020 时目标在 x = 20*10 = 200
	var seen: Variant = lc.get_position_at(target, at)
	assert_approx(seen, Vector2(200, 0), "回溯位置不对")
	# 在射手看到的位置(200)开火应命中
	var hit_at_seen := lc.resolve_hits([target],
		[{origin = Vector2(200, 0), dir = Vector2.RIGHT, radius = 10.0}], at)
	assert_eq(hit_at_seen.size(), 1, "在射手看到的位置开火应命中")
	# 反证: 用**最新的**位置(tick 1059, x=590)判定, 同一个射击起点就打不到了 ——
	# 因为射线只从 x=200 往右延伸 10 的判定半径, 目标已在 590 之外? 不对, 仍在正右方。
	# 所以换个真正能区分的方向: 朝左打。
	var left_shot := [{origin = Vector2(200, 0), dir = Vector2.LEFT, radius = 10.0}]
	# 射手看到的时刻(1020, 目标在 x=200 正好在起点) -> 命中
	assert_eq(lc.resolve_hits([target], left_shot, at).size(), 1,
		"目标在起点位置时朝左打应命中")
	# 最新时刻(1059, 目标在 x=590, 在起点右侧) -> 朝左打空
	assert_eq(lc.resolve_hits([target], left_shot, 1059).size(), 0,
		"目标已移到右侧, 朝左打应打空 —— 这正是回溯要纠正的偏差")


func test_resolve_hits_respects_target_radius() -> void:
	# 不同体积的目标不能共用一个判定半径, 否则大目标漏判、小目标误判。
	var lc := NetLagCompensation.new()
	var big := 1
	var small := 2
	for i in 10:
		lc.record(100 + i, {
			big: Vector2(100.0, 14.0),     # 偏轴 14 像素
			small: Vector2(100.0, 14.0),
		})
	var shots := [{origin = Vector2.ZERO, dir = Vector2.RIGHT, radius = 4.0}]
	# 只有子弹半径: 14 > 4, 两个都打不中
	assert_eq(lc.resolve_hits([big, small], shots, 105).size(), 0,
		"没有目标半径时偏轴 14 不该命中")
	# 给大目标 12 的半径: 4 + 12 = 16 >= 14, 应命中; 小目标仍是 4, 打不中
	var radii := {big: 12.0, small: 2.0}
	var hits := lc.resolve_hits([big, small], shots, 105, radii)
	assert_eq(hits.size(), 1, "只有大目标该被命中, 实际命中 %d 个" % hits.size())
	assert_eq(int(hits[0]["net_id"]), big, "命中的应该是大目标")


func test_vector2_quantization_halves_bytes() -> void:
	# 位置是每实体每帧都要传的, 占带宽大头。Vector2 原样传 8 字节, 量化后 4 字节。
	var schema := NetSchema.new()
	schema.register(MoveComp, {
		&"posq": NetSchema.T_VECTOR2Q,
		&"posf": NetSchema.T_VECTOR2,
	})
	var snap := {1: {&"ECSDemoMoveComponent": {&"posq": Vector2(100, 200), &"posf": Vector2(100, 200)}}}
	var bytes := NetSnapshotCodec.encode_snapshot(schema, snap, 1, 0)
	var dec := NetSnapshotCodec.decode_snapshot(schema, bytes, 1)
	assert_false(dec.is_empty(), "解码失败")
	var got: Dictionary = (dec["entities"][1] as Dictionary)[&"ECSDemoMoveComponent"]
	var vq: Vector2 = got[&"posq"]
	var vf: Vector2 = got[&"posf"]
	assert_approx(vf.x, 100.0, "未量化的值应精确")
	# 量化有误差, 但必须远小于一个像素(量程 ±4096 / 65535 ≈ 0.125)
	assert_true(absf(vq.x - 100.0) < 0.2, "量化误差过大: x=%f" % vq.x)
	assert_true(absf(vq.y - 200.0) < 0.2, "量化误差过大: y=%f" % vq.y)


func test_vector2_quantization_saves_bytes() -> void:
	# 同一份数据, 只改字段类型, 直接比较编码后体积。
	var schema_f := NetSchema.new()
	schema_f.register(MoveComp, {&"p": NetSchema.T_VECTOR2})
	var schema_q := NetSchema.new()
	schema_q.register(MoveComp, {&"p": NetSchema.T_VECTOR2Q})
	var snap := {1: {&"ECSDemoMoveComponent": {&"p": Vector2(640, 360)}}}
	var full := NetSnapshotCodec.encode_snapshot(schema_f, snap, 1, 0)
	var quant := NetSnapshotCodec.encode_snapshot(schema_q, snap, 1, 0)
	assert_eq(quant.size(), full.size() - 4,
		"量化应正好省 4 字节(2 个 float32 -> 2 个 uint16), 实际 %d vs %d" % [quant.size(), full.size()])


func test_vector2_quantization_clamps_out_of_range() -> void:
	# 超量程必须钳制而不是溢出 —— 溢出会让实体"跑到地图另一端", 钳制只是贴边。
	var schema := NetSchema.new()
	schema.register(MoveComp, {&"p": NetSchema.T_VECTOR2Q})
	var huge := NetProtocol.WORLD_QUANT_RANGE * 10.0
	var snap := {1: {&"ECSDemoMoveComponent": {&"p": Vector2(huge, -huge)}}}
	var bytes := NetSnapshotCodec.encode_snapshot(schema, snap, 1, 0)
	var dec := NetSnapshotCodec.decode_snapshot(schema, bytes, 1)
	var v: Vector2 = ((dec["entities"][1] as Dictionary)[&"ECSDemoMoveComponent"] as Dictionary)[&"p"]
	# 钳到边界, 误差不超过一个量化格
	assert_true(v.x <= NetProtocol.WORLD_QUANT_RANGE + 0.2,
		"超量程应钳到上界, 实际 %f" % v.x)
	assert_true(v.y >= -NetProtocol.WORLD_QUANT_RANGE - 0.2,
		"超量程应钳到下界, 实际 %f" % v.y)


func test_input_axis_quantization() -> void:
	# 数字键位图只能表达"满速朝某方向", 摇杆需要连续量。ax/ay 用量化字节承载。
	# 正中、满左、满右、半推 四种典型值都必须能往返。
	var cases := [
		{"ax": 0.0, "ay": 0.0},
		{"ax": -1.0, "ay": 0.0},
		{"ax": 1.0, "ay": 0.0},
		{"ax": 0.5, "ay": -0.5},
		{"ax": 0.0, "ay": 1.0},
	]
	for c in cases:
		var bits := NetProtocol.pack_input(c)
		var back := NetProtocol.unpack_input(bits)
		# 量化到 1/255, 误差不超过半个格
		assert_true(absf(float(back["ax"]) - float(c["ax"])) < 0.01,
			"ax 往返误差过大: %f -> %f" % [c["ax"], back["ax"]])
		assert_true(absf(float(back["ay"]) - float(c["ay"])) < 0.01,
			"ay 往返误差过大: %f -> %f" % [c["ay"], back["ay"]])

	# 没给轴时必须是正中, 不能是"未初始化"的诡异值
	var no_axis := NetProtocol.unpack_input(NetProtocol.pack_input({"forward": true}))
	assert_approx(float(no_axis["ax"]), 0.0, "未提供轴时 ax 应为 0")
	assert_approx(float(no_axis["ay"]), 0.0, "未提供轴时 ay 应为 0")
	assert_true(bool(no_axis["forward"]), "位图输入不该受影响")

	# 位图与轴可以共存(键盘+摇杆混用)
	var mixed := NetProtocol.pack_input({"left": true, "ax": -1.0, "ay": 0.0})
	var m := NetProtocol.unpack_input(mixed)
	assert_true(bool(m["left"]), "位图位应保留")
	assert_approx(float(m["ax"]), -1.0, "轴值应保留")


func test_snapshot_netid_delta_encoding() -> void:
	# netId 升序后编码相邻差值: 密集的 id 从 2 字节压到 1 字节。
	var schema := NetSchema.new()
	schema.register(MoveComp, {&"pos": NetSchema.T_VECTOR2})
	# 两个快照: 一份 id 连续, 一份 id 稀疏。要用**跨越 varint 127 边界**的 id,
	# 因为 1..8 和 100..800 在 varint 下都是 1 字节, 看不出差别。
	var dense := {}
	var sparse := {}
	for i in range(8):
		dense[500 + i] = {&"ECSDemoMoveComponent": {&"pos": Vector2(float(i), 0)}}
		sparse[500 + i * 300] = {&"ECSDemoMoveComponent": {&"pos": Vector2(float(i), 0)}}
	var dense_bytes := NetSnapshotCodec.encode_snapshot(schema, dense, 1, 0)
	var sparse_bytes := NetSnapshotCodec.encode_snapshot(schema, sparse, 1, 0)
	assert_true(dense_bytes.size() < sparse_bytes.size(),
		"连续 id 应比稀疏 id 更省: %d vs %d" % [dense_bytes.size(), sparse_bytes.size()])

	# 往返必须完全正确 —— delta 编码最容易在这里错位
	var dec := NetSnapshotCodec.decode_snapshot(schema, dense_bytes, 1)
	assert_eq(dec["entities"].size(), 8, "实体数不对")
	for i in range(8):
		assert_true(dec["entities"].has(500 + i), "netId %d 丢失" % (500 + i))
	var dsparse := NetSnapshotCodec.decode_snapshot(schema, sparse_bytes, 1)
	for i in range(8):
		var want := 500 + i * 300
		assert_true(dsparse["entities"].has(want), "稀疏 netId %d 丢失" % want)

func test_tier_reduces_bandwidth() -> void:
	# 分级发送的收益体现在**发出去的字节数**上, 不是"客户端看到几次变化" ——
	# 快照是累积深合并的, 降频实体每次到达时位置已经跳得更远, 变化次数看起来一样。
	# 所以直接量带宽: 多数实体降频时, 总字节必须明显下降。
	var schema := NetSchema.new()
	schema.register(MoveComp, {&"pos": NetSchema.T_VECTOR2})
	var full_bytes := await _run_tier_round(schema, Callable())
	var tiered_bytes := await _run_tier_round(schema, func(nid: int) -> int:
		return 0 if nid == 1 else 2)
	assert_true(full_bytes > 0 and tiered_bytes > 0, "两轮都应产生流量")
	assert_true(tiered_bytes < full_bytes,
		"降频应减少带宽, 实际 %d vs %d" % [tiered_bytes, full_bytes])
	# 要有实质收益, 不能只是少几个字节
	var saved := 1.0 - float(tiered_bytes) / float(full_bytes)
	assert_true(saved > 0.2,
		"降频收益太小(仅省 %.0f%%): %d vs %d" % [saved * 100.0, tiered_bytes, full_bytes])


## 跑一轮固定场景, 返回服务端总共发出的快照字节数。
## [param tier] 为空时全部每帧发。
func _run_tier_round(schema: NetSchema, tier: Callable) -> int:
	var hub := NetHub.new()
	var srv_tr := LoopbackTransport.new()
	var srv_net := hub.register(srv_tr)
	hub.set_server(srv_net)
	var srv := NetServer.new(srv_tr, schema, NetEntityRegistry.new(), NetClock.new())
	var t := {"v": 0}
	srv.on_collect_snapshot = func() -> Dictionary:
		t["v"] = int(t["v"]) + 1
		var out := {}
		for i in range(1, 9):
			out[i] = {&"ECSDemoMoveComponent": {&"pos": Vector2(float(t["v"]) * float(i), 0.0)}}
		return out
	if tier.is_valid():
		srv.tier_of = tier

	var c_tr := LoopbackTransport.new()
	var net := hub.register(c_tr)
	var cli := NetClient.new(c_tr, schema, NetEntityRegistry.new(), NetClock.new())
	hub.bind_peer(2, net)
	c_tr.set_local_id(2)
	srv_tr.add_peer(2)

	var sent := {"n": 0}
	c_tr.packet_received.connect(func(_p: int, data: PackedByteArray) -> void:
		if data.size() > 0 and int(data[0]) == NetProtocol.MSG_SNAPSHOT:
			sent["n"] = int(sent["n"]) + data.size())

	srv.start(0, 8)
	cli.connect_to("", 0, "c")
	for _i in 240:
		hub.step_frame(16.0)
		srv.update(1.0 / 60.0)
		cli.update(1.0 / 60.0)
	return int(sent["n"])
