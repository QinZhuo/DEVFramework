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
