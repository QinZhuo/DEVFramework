class_name NetServer extends RefCounted

## 权威服务端: 拥有唯一可信的世界状态, 收输入、跑 tick、发快照。
##
## 关键设计(每条都是为了让 4~10 人局域网既低延迟又简单):
##   · **服务器权威**: 玩家输入只是"意图", 位置/血量由服务端算。客户端改不了游戏。
##   · **按客户端差分**: 每个客户端各自 ack 了不同帧, 所以必须给每个人算不同的增量,
##     不能一份广播包糊弄所有人(那要么带宽爆炸, 要么有人收到错误的基线)。
##   · **关键帧兜底**: ack 基线太旧/新客户端加入 -> 直接发全量, 避免差分行号错位。
##   · **输入缓冲**: 每 tick 只消费对应 tick 的输入, 没到的用"上次输入"顶替(不卡全场)。

signal client_joined(peer_id: int)
signal client_left(peer_id: int)
## 服务端本地玩家也会产生输入, 这里回调让上层去驱动世界
signal input_applied(peer_id: int, tick: int, input: int)


## 每个客户端的状态
class ClientState:
	var peer_id := 0
	var player_id := 0        ## 游戏层玩家编号(1..N)
	var net_entity := 0       ## 该玩家的角色 netId
	var name := ""
	## tick -> 输入位图
	var inputs := {}
	## 已应用到的 tick(服务端推进到哪)
	var ack_tick := 0
	## 最近确认收到的快照 tick(客户端回传)
	var snapshot_ack := 0
	## 最近一次的有效输入(丢包时顶替用)
	var last_input := 0
	var rtt_ms := 0
	var joined_ms := 0


var transport: NetTransport
var schema: NetSchema
var registry: NetEntityRegistry
var clock: NetClock

## 游戏层钩子: func(input_bits, player_id, tick) -> void  应用**单个玩家**的输入。
## ⚠ 每 tick 对每个玩家各调一次(含服务端本地玩家), 不要在里面推进整个世界 ——
##    那样 4 个玩家会让世界推进 4 遍。世界推进请用 on_world_tick。
var on_tick: Callable = Callable()
## 游戏层钩子: func(tick) -> void  每 tick 调**恰好一次**, 在所有输入应用完之后。
## 世界的统一演化(子弹飞行/敌人 AI/碰撞)放在这里。
var on_world_tick: Callable = Callable()
## 游戏层钩子: func() -> Dictionary  收集当前世界快照 {netId: {comp: {field: value}}}
var on_collect_snapshot: Callable = Callable()
## 游戏层钩子: func(net_id) -> int  返回该实体的发送优先级等级。
##   0(或缺省) = 每帧都发 —— 玩家自己、当前目标这类必须跟手的东西;
##   1 = 每 2 帧, 2 = 每 3 帧 ... 数字越大越省带宽、越滞后。
##
## 只对"有变化"的字段降频: 真有变化且轮到它时才发, 不会让远处实体永久停更。
## 不给这个钩子时行为不变(全量每帧), 所以是渐进式优化。
## 实现建议: 按到本地玩家的距离分段, 或按实体类型(子弹/特效给高等级)。
var tier_of: Callable = Callable()
## 游戏层钩子: func(net_entity: int, player_id: int) -> int  为新玩家创建角色, 返回该角色的 netId
var on_spawn_player: Callable = Callable()

var max_players := 10
var running := false

## 可选: 命中判定回溯。赋值后服务端每 tick 自动记录位置历史。
var lag_compensation: NetLagCompensation = null
## 每 tick 需要记录哪些实体的位置: func() -> Dictionary {net_id: Vector2}
var on_collect_positions: Callable = Callable()
## 业务事件(击杀/得分/拾取): 上层 push_custom_event 后在此 tick 广播
var _pending_custom_events: Array = []
## 上一个 tick 的实体集合, 用于自动检测生成/销毁
var _prev_entities := {}
## 可靠事件通道上待发的事件队列(按 peer 分别维护)
var _pending_events := {}   ## peer_id -> Array[event]

## peer_id -> ClientState
var _clients := {}
var _next_player_id := 1
## tick -> 该 tick 的快照(用于回溯与差分的基线查找)
var _snapshot_history := {}
## 服务端本地玩家的输入(host-as-server 时)
var _local_input := 0
var _local_player_id := 0
var _local_net_entity := 0
var _elapsed_ms := 0.0


func _init(p_transport: NetTransport, p_schema: NetSchema,
		p_registry: NetEntityRegistry, p_clock: NetClock = null) -> void:
	transport = p_transport
	schema = p_schema
	registry = p_registry
	clock = p_clock if p_clock != null else NetClock.new()
	if transport != null:
		transport.packet_received.connect(_on_packet)
		transport.peer_disconnected.connect(_on_peer_disconnected)


## 开始监听并接受玩家
func start(port: int, p_max_players: int = 10) -> int:
	max_players = p_max_players
	var err := transport.listen(port, max_players)
	if err != OK:
		return err
	# 服务端自己也是一个玩家(host-as-server, 局域网合作/对战都常见)
	_local_player_id = _alloc_player_id()
	running = true
	if on_spawn_player.is_valid():
		on_spawn_player.call(_local_net_entity, _local_player_id)
	return OK


func stop() -> void:
	running = false
	for pid in _clients.keys():
		transport.disconnect_peer(int(pid))
	_clients.clear()
	_snapshot_history.clear()
	transport.close()


## 服务端本地玩家的输入(由上层每 tick 采集后写入)
func set_local_input(bits: int) -> void:
	_local_input = bits


func get_local_player_id() -> int:
	return _local_player_id


func set_local_entity(net_entity: int) -> void:
	_local_net_entity = net_entity


func get_player_count() -> int:
	return 1 + _clients.size()


func get_client(peer_id: int) -> ClientState:
	return _clients.get(peer_id, null)


## 每帧驱动: 收包 -> 按固定步长推进 -> 广播
func update(delta: float) -> void:
	if not running:
		return
	_elapsed_ms += delta * 1000.0
	transport.poll()
	var steps := clock.advance(delta)
	for _i in steps:
		_step()

	# 广播频率与 tick 一致; 这里每帧发一次(60fps 下就是 60Hz)
	_broadcast_snapshots()


func _step() -> void:
	var tick := clock.fixed_step()

	# 1) 应用本地玩家输入
	if _local_player_id != 0:
		if on_tick.is_valid():
			on_tick.call(_local_input, _local_player_id, tick)

	# 2) 应用各客户端输入(缺包的用上次输入顶替, 保证不阻塞)
	for pid in _clients.keys():
		var c: ClientState = _clients[pid]
		var bits: int = int(c.inputs.get(tick, c.last_input))
		c.inputs.erase(tick)
		# 只保留最近的输入, 防止内存随对局时长增长
		if c.inputs.size() > NetProtocol.HISTORY_TICKS:
			_prune_inputs(c, tick - NetProtocol.HISTORY_TICKS)
		c.last_input = bits
		if on_tick.is_valid():
			on_tick.call(bits, c.player_id, tick)

	# 3) 世界统一演化: 所有玩家输入应用完之后, 恰好调一次
	if on_world_tick.is_valid():
		on_world_tick.call(tick)

	# 4) 记录快照用于回溯/差分基线
	_record_snapshot(tick)

	# 5) 记录位置历史, 供命中判定的回溯使用
	if lag_compensation != null and on_collect_positions.is_valid():
		lag_compensation.record(tick, on_collect_positions.call())


func _record_snapshot(tick: int) -> void:
	if not on_collect_snapshot.is_valid():
		return
	var snap: Dictionary = on_collect_snapshot.call()
	_snapshot_history[tick] = snap
	_detect_lifecycle(snap)
	# 只保留最近 HISTORY_TICKS 帧
	var cutoff := tick - NetProtocol.HISTORY_TICKS
	if _snapshot_history.size() > NetProtocol.HISTORY_TICKS + 8:
		for t in _snapshot_history.keys():
			if int(t) < cutoff:
				_snapshot_history.erase(t)


## 比对前后两帧, 检测实体增删并排入可靠事件队列。
## 差分只覆盖"已有实体的字段变化", 所以增删必须单独发 —— 否则
## 客户端会留着永远不消失的幽灵实体(子弹、特效、拾取物都是这样)。
func _detect_lifecycle(snap: Dictionary) -> void:
	var cur := {}
	for nid in snap.keys():
		cur[int(nid)] = true

	# 新增: 带完整初始字段(差分里新实体是没有值的)
	for nid in cur:
		if not _prev_entities.has(nid):
			_push_event_to_all({
				type = NetProtocol.EVT_SPAWN,
				net_id = int(nid),
				comps = snap[nid],
			})
	# 销毁
	for nid in _prev_entities:
		if not cur.has(nid):
			_push_event_to_all({type = NetProtocol.EVT_DESPAWN, net_id = int(nid)})

	_prev_entities = cur


func _push_event_to_all(ev: Dictionary) -> void:
	for pid in _clients.keys():
		_push_event(int(pid), ev)


func _push_event(peer_id: int, ev: Dictionary) -> void:
	if not _pending_events.has(peer_id):
		_pending_events[peer_id] = []
	_pending_events[peer_id].append(ev)


## 上层推入业务事件(击杀/得分/拾取语音等), 下一个广播周期发出
func push_custom_event(payload: String, net_id: int = 0) -> void:
	_push_event_to_all({
		type = NetProtocol.EVT_CUSTOM,
		net_id = net_id,
		payload = payload,
	})


## 给单个客户端推业务事件
func push_custom_event_to(peer_id: int, payload: String, net_id: int = 0) -> void:
	if not _clients.has(peer_id):
		return
	_push_event(peer_id, {type = NetProtocol.EVT_CUSTOM, net_id = net_id, payload = payload})


## 单帧最多携带多少条事件。超出就丢弃最旧的**生命周期**事件(DESPAWN 优先保留,
## 因为丢了会留幽灵), 业务事件(CUSTOM)一条都不丢 —— 击杀播报丢一次玩家就懵了。
const MAX_EVENTS_PER_FRAME := 64

## 推出待发事件。
## ⚠ 必须有容量上限: 子弹这类高频实体每帧都在生灭, 事件会无限堆积,
##    一次发不完就会把真正的业务事件(击杀/得分)淹没在后面, 表现为"客户端永远收不到击杀"。
func _flush_events_for(c: ClientState, tick: int) -> void:
	var evs: Array = _pending_events.get(c.peer_id, [])
	if evs.is_empty():
		return

	if evs.size() > MAX_EVENTS_PER_FRAME:
		# 业务事件优先, 其次保留 DESPAWN(丢了留幽灵), 最后才轮到 SPAWN
		var custom: Array = []
		var despawn: Array = []
		var spawn: Array = []
		for ev in evs:
			match int((ev as Dictionary).get("type", 0)):
				NetProtocol.EVT_CUSTOM:
					custom.append(ev)
				NetProtocol.EVT_DESPAWN:
					despawn.append(ev)
				_:
					spawn.append(ev)
		var room := MAX_EVENTS_PER_FRAME - custom.size() - despawn.size()
		var picked: Array = custom + despawn
		if room > 0:
			# 丢弃最旧的生成事件; 它们对应的实体若还在, 下帧会重新被检测为"新"
			picked += spawn.slice(maxi(0, spawn.size() - room))
		evs = picked

	var ev_bytes: PackedByteArray = NetSnapshotCodec.encode_events(schema, evs)
	if not ev_bytes.is_empty():
		transport.send(c.peer_id, ev_bytes, NetProtocol.CHANNEL_EVENT, true)
	_pending_events[c.peer_id] = []


## 广播快照 + 事件
func _broadcast_snapshots() -> void:
	var tick := clock.current_tick
	var full: Dictionary = _snapshot_history.get(tick, {})

	# 事件与快照必须**解耦**: 事件走可靠通道, 不该因为"这一帧没有快照"而被跳过。
	# (曾经的 bug: 整个函数在 full 为空时 early-return, 连事件一起吞掉,
	#  表现为客户端永远收不到击杀播报。)
	for pid in _clients.keys():
		_flush_events_for(_clients[pid], tick)

	if full.is_empty():
		return

	for pid in _clients.keys():
		var c: ClientState = _clients[pid]
		var bytes := _encode_for(c, tick, full)
		if bytes.is_empty():
			continue
		transport.send(pid, bytes, NetProtocol.CHANNEL_STATE, false)


## 为单个客户端生成"基于它 ack 帧的差分"
func _encode_for(c: ClientState, tick: int, full: Dictionary) -> PackedByteArray:
	var age := tick - c.snapshot_ack
	var need_keyframe := c.snapshot_ack == 0 \
		or age > NetProtocol.MAX_DIFF_AGE_TICKS \
		or not _snapshot_history.has(c.snapshot_ack)

	if need_keyframe:
		return NetSnapshotCodec.encode_snapshot(
			schema, full, tick, 0, NetProtocol.SNAP_KEYFRAME)

	var base: Dictionary = _snapshot_history[c.snapshot_ack]
	var changed := NetSnapshotCodec.diff_fields(base, full)

	# 分级降频: 上层可以声明"这个实体不重要"(远处的敌人/装饰物), 服务端就按
	# 更低频率发它 —— 但**只降没变化的**, 真有变化立刻发。
	# 10 人局里最贵的不是玩家, 是那几十个不常动的杂项实体; 降频能省掉大半。
	if tier_of.is_valid():
		var keep := {}
		for key in changed:
			var parts := String(key).split("|")
			if parts.size() != 3:
				keep[key] = true
				continue
			var nid := int(parts[0])
			var tier := int(tier_of.call(nid))
			if tier <= 0:
				keep[key] = true       # 0 或负 = 每帧都发(玩家自己、当前目标)
				continue
			# tier 1 -> 每 2 帧, tier 2 -> 每 3 帧... 用 tick 取模错开,
			# 避免所有低优先级实体挤在同一帧爆发。
			if (tick + nid) % (tier + 1) == 0:
				keep[key] = true
		if keep.is_empty():
			if age < 10:
				return PackedByteArray()
			return NetSnapshotCodec.encode_snapshot(schema, {}, tick, c.snapshot_ack)
		changed = keep

	if changed.is_empty():
		# 没有任何变化: 不发包(静止玩家零带宽), 但要定期发心跳维持 ack
		if age < 10:
			return PackedByteArray()
		return NetSnapshotCodec.encode_snapshot(schema, {}, tick, c.snapshot_ack)

	# 只保留变了的字段
	var slim := {}
	for key in changed:
		var parts := String(key).split("|")
		if parts.size() != 3:
			continue
		var nid := int(parts[0])
		var comp := StringName(parts[1])
		var fname := StringName(parts[2])
		var vals: Dictionary = full[nid][comp]
		if not slim.has(nid):
			slim[nid] = {}
		if not slim[nid].has(comp):
			slim[nid][comp] = {}
		slim[nid][comp][fname] = vals[fname]

	return NetSnapshotCodec.encode_snapshot(schema, slim, tick, c.snapshot_ack)


func _on_packet(peer_id: int, data: PackedByteArray) -> void:
	if data.is_empty():
		return
	var msg := int(data[0])
	match msg:
		NetProtocol.MSG_HELLO:
			_handle_hello(peer_id, data)
		NetProtocol.MSG_INPUT:
			_handle_input(peer_id, data)
		NetProtocol.MSG_PING:
			_handle_ping(peer_id, data)


func _handle_hello(peer_id: int, data: PackedByteArray) -> void:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.data_array = data
	buf.seek(1)
	var version := int(NetSnapshotCodec.get_uvarint(buf))
	var name_len := int(NetSnapshotCodec.get_uvarint(buf))
	var pname := "Player%d" % peer_id
	if name_len > 0 and buf.get_size() >= buf.get_position() + name_len:
		pname = buf.get_string(name_len)

	# 幂等: 客户端在握手期会重发 HELLO(抗丢包), 同一个 peer 只处理第一次。
	# 否则每重发一次就多建一个角色, 玩家数会莫名其妙翻倍。
	if _clients.has(peer_id):
		var existing: ClientState = _clients[peer_id]
		_resend_welcome(peer_id, existing)
		return

	# 版本不一致: 直接拒绝, 别让它连上后出现"字段错位"的诡异 bug
	if version != NetProtocol.VERSION:
		var rej := StreamPeerBuffer.new()
		rej.put_u8(NetProtocol.MSG_REJECT)
		rej.put_u8(NetProtocol.REJECT_VERSION)
		transport.send(peer_id, rej.data_array, NetProtocol.CHANNEL_CONTROL, true)
		transport.disconnect_peer(peer_id)
		return

	if _clients.size() >= max_players:
		var rej2 := StreamPeerBuffer.new()
		rej2.put_u8(NetProtocol.MSG_REJECT)
		rej2.put_u8(NetProtocol.REJECT_FULL)
		transport.send(peer_id, rej2.data_array, NetProtocol.CHANNEL_CONTROL, true)
		transport.disconnect_peer(peer_id)
		return

	var c := ClientState.new()
	c.peer_id = peer_id
	c.player_id = _alloc_player_id()
	c.name = pname
	c.joined_ms = _elapsed_ms

	# 新玩家加入前必须先建好角色 —— 否则他会以"没有实体"的状态收到第一帧快照,
	# 客户端也不知道该预测哪个 netId。
	if on_spawn_player.is_valid():
		var spawned = on_spawn_player.call(0, c.player_id)
		if spawned is int:
			c.net_entity = int(spawned)
	_clients[peer_id] = c

	# 新客户端必须收到"当前世界里所有已有实体"的生成事件。
	# 否则它只知道加入之后新生成的实体, 加入前就存在的敌人/子弹永远不会出现,
	# 而且之后这些实体被销毁时还会发 DESPAWN —— 客户端收到一个它从没生成过的 id。
	var tick := clock.current_tick
	var full: Dictionary = _snapshot_history.get(tick, {})
	for nid in full:
		_push_event(peer_id, {
			type = NetProtocol.EVT_SPAWN,
			net_id = int(nid),
			comps = full[nid],
		})

	_resend_welcome(peer_id, c)
	client_joined.emit(peer_id)


## 发 WELCOME(首次握手与重复 HELLO 都走这里, 保证内容一致)
func _resend_welcome(peer_id: int, c: ClientState) -> void:
	var out := StreamPeerBuffer.new()
	out.big_endian = false
	out.put_u8(NetProtocol.MSG_WELCOME)
	NetSnapshotCodec.put_uvarint(out, c.player_id)
	NetSnapshotCodec.put_uvarint(out, clock.current_tick)
	out.put_u32(int(NetProtocol.TICK_RATE))
	NetSnapshotCodec.put_uvarint(out, maxi(0, c.net_entity))
	transport.send(peer_id, out.data_array, NetProtocol.CHANNEL_CONTROL, true)


func _handle_input(peer_id: int, data: PackedByteArray) -> void:
	var c: ClientState = _clients.get(peer_id, null)
	if c == null:
		return
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.data_array = data
	buf.seek(1)
	var tick := int(NetSnapshotCodec.get_uvarint(buf))
	var bits := int(buf.get_u32())
	var ack := int(NetSnapshotCodec.get_uvarint(buf))

	c.inputs[tick] = bits
	c.ack_tick = maxi(c.ack_tick, tick)
	# 冗余历史输入: 补齐此前丢包丢掉的 tick。只补"还没被服务端走过"的那些 ——
	# 已经执行过的 tick 再改也没用了, 改了反而和已发出的快照对不上。
	var hist_count := 0
	if buf.get_available_bytes() > 0:
		hist_count = int(NetSnapshotCodec.get_uvarint(buf))
	for _i in hist_count:
		if buf.get_available_bytes() < 5:
			break
		var ht := int(NetSnapshotCodec.get_uvarint(buf))
		var hb := int(buf.get_u32())
		# 只收比当前 tick 晚的(还没执行的), 且不要覆盖已有的更新值
		if ht > clock.current_tick and not c.inputs.has(ht):
			c.inputs[ht] = hb

	# 客户端告诉我们"它已经收到第几帧快照" —— 这就是差分基线
	if ack > c.snapshot_ack and _snapshot_history.has(ack):
		c.snapshot_ack = ack


func _handle_ping(peer_id: int, data: PackedByteArray) -> void:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.data_array = data
	buf.seek(1)
	var stamp := int(NetSnapshotCodec.get_uvarint(buf))
	var out := StreamPeerBuffer.new()
	out.big_endian = false
	out.put_u8(NetProtocol.MSG_PONG)
	NetSnapshotCodec.put_uvarint(out, stamp)
	transport.send(peer_id, out.data_array, NetProtocol.CHANNEL_CONTROL, false)


func _on_peer_disconnected(peer_id: int) -> void:
	var c: ClientState = _clients.get(peer_id, null)
	if c == null:
		return
	_clients.erase(peer_id)
	client_left.emit(peer_id)


func _alloc_player_id() -> int:
	var id := _next_player_id
	_next_player_id += 1
	return id


func _prune_inputs(c: ClientState, before_tick: int) -> void:
	for t in c.inputs.keys():
		if int(t) < before_tick:
			c.inputs.erase(t)


## 取历史快照(供命中判定的回溯使用)
func get_snapshot_at(tick: int) -> Dictionary:
	return _snapshot_history.get(tick, {})


## 客户端渲染"别人"时落后的 tick 数。
##
## 必须与 NetClient.interp_delay_ticks 保持一致 —— 这是回溯判定正确的前提:
## 服务器要还原"射手开火那一刻屏幕上看到的位置", 而那个位置既有网络往返的延迟,
## 也有客户端自己的插值缓冲。少算这一段, 命中点就会落在玩家准星前方。
##
## 为什么由服务端配置而不是从协议里读: 它是**部署参数**(两端版本一致),
## 每帧传输没有意义; 而写死成魔数又会让改动两端不同步。集中在这里, 由 NetTool 统一注入。
var client_interp_delay_ticks := 6


## 处理一次射击: 按射手的延迟回溯目标位置再判定。
## 返回命中的 netId 列表; 延迟过高时自动退回"按当前位置判定"。
func resolve_shot(peer_id: int, origin: Vector2, dir: Vector2, targets: Array,
		radius: float = 8.0, target_radii := {}) -> Array:
	if lag_compensation == null:
		return []
	var rtt := transport.get_rtt_ms(peer_id)
	var at_tick := lag_compensation.rewind_tick_for(rtt, clock.current_tick,
		client_interp_delay_ticks)
	if at_tick < 0:
		# 高延迟: 不回溯, 用当前状态判定 —— 让高延迟玩家自己承担延迟
		at_tick = clock.current_tick
	var shots := [{origin = origin, dir = dir, radius = radius}]
	return lag_compensation.resolve_hits(targets, shots, at_tick, target_radii)


func get_stats() -> Dictionary:
	var out := {
		tick = clock.current_tick,
		players = get_player_count(),
		history_ticks = _snapshot_history.size(),
	}
	var per := {}
	for pid in _clients.keys():
		var c: ClientState = _clients[pid]
		per[int(pid)] = {
			player_id = c.player_id,
			rtt_ms = transport.get_rtt_ms(int(pid)),
			snapshot_ack = c.snapshot_ack,
			pending_inputs = c.inputs.size(),
			lag_ticks = clock.current_tick - c.snapshot_ack,
		}
	out["clients"] = per
	return out
