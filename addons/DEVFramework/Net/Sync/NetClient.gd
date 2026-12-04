class_name NetClient extends RefCounted

## 客户端: 本地预测 + 服务端和解 + 远端插值, 三者合起来才是"低延迟手感"; 只预测自己
## (预测别人会引入状态冲突, 4~10 人合作/对战不需要)。
## 本地预测: 按下即动, 不等往返 —— 否则 100ms ping 就是 100ms 操作延迟。
## 服务端和解: 权威状态到达后回到服务器版本、重放未被确认的输入; 差值大 = 网络差/被修正。
## 远端插值: 别人的位置只能等服务器, 渲染"略早于当前"的时刻在两快照间插值, 用延迟换平滑。

signal connected(player_id: int)
signal disconnected()
signal rejected(reason: int)
## 服务器纠正了预测(差值超过阈值), 上层可据此做特效/音效提示
signal corrected(tick: int, error: float)
## 实体生成(可靠事件)
signal entity_spawned(net_id: int, comps: Dictionary)
## 实体销毁(可靠事件)
signal entity_despawned(net_id: int)
## 业务事件(击杀/得分等)
signal custom_event(net_id: int, payload: String)

const STATE_DISCONNECTED := 0
const STATE_CONNECTING := 1
const STATE_CONNECTED := 2

var transport: NetTransport
var schema: NetSchema
var registry: NetEntityRegistry
var clock: NetClock

## 游戏层钩子: func(bits: int, tick: int) -> void  本地预测一步
var on_predict: Callable = Callable()
## 游戏层钩子: func(snapshot: Dictionary, tick: int) -> void  应用服务器快照(权威值)
var on_apply_snapshot: Callable = Callable()
## 游戏层钩子: func(input_bits: int, tick: int) -> void  重放一个未确认输入。
## 只推进"自己"的状态, 不产生事件/不广播 —— 它可能一帧内被连着调好几次。
var on_replay: Callable = Callable()
## 游戏层钩子: func(snapshot_a, tick_a, snapshot_b, tick_b, alpha: float) -> void  远端插值
var on_interpolate: Callable = Callable()

var state := STATE_DISCONNECTED
var player_id := 0
var local_net_entity := 0

## 已确认的输入 tick(服务器已处理到这里)
var confirmed_tick := 0
## 最近收到的快照 tick(用于 ack 回传)
var last_received_tick := 0

## tick -> 输入位图(本地已预测但未被确认的输入)
var _pending_inputs := {}
## tick -> 快照(插值与和解用)
var _snapshots := {}

var _elapsed_ms := 0.0
var _ping_stamp := 0
var _rtt_ms := -1
var _last_ping_ms := 0.0
## 插值延迟(以 tick 计): 比最新快照落后多少 tick 来渲染"别人"。
## 必须覆盖"下一个快照到达前的等待时间", 否则会插到尽头后卡住: 2 tick(33ms)只够局域网,
## 60~150ms 的公网延迟下快照到达间隔会超过它, 表现为远处玩家一顿一顿。
## 参考实践: 回溯距离 ≈ renderDelay + RTT + 1 tick, 两边必须是同一个数, 否则命中判定会偏。
var interp_delay_ticks := 6

## 客户端本地时钟要比服务器**领先**多少 tick。
## 若持平甚至落后, 输入总在服务端已过那个 tick 之后才到, 预测就退化成"纯回放",
## 玩家操作仍要等一个往返, 低延迟无从谈起。
var input_lead_ticks := 4


func _init(p_transport: NetTransport, p_schema: NetSchema,
		p_registry: NetEntityRegistry, p_clock: NetClock = null) -> void:
	transport = p_transport
	schema = p_schema
	registry = p_registry
	clock = p_clock if p_clock != null else NetClock.new()
	if transport != null:
		transport.packet_received.connect(_on_packet)
		transport.peer_disconnected.connect(_on_peer_disconnected)


## 连接并发送握手
func connect_to(address: String, port: int, player_name: String = "") -> int:
	var err := transport.connect_to(address, port)
	if err != OK:
		return err
	state = STATE_CONNECTING
	_send_hello(player_name)
	return OK


func _send_hello(player_name: String) -> void:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.put_u8(NetProtocol.MSG_HELLO)
	NetSnapshotCodec.put_uvarint(buf, NetProtocol.VERSION)
	var nm := player_name if not player_name.is_empty() else "Player"
	var bytes := nm.to_utf8_buffer()
	NetSnapshotCodec.put_uvarint(buf, bytes.size())
	buf.put_data(bytes)
	transport.send(1, buf.data_array, NetProtocol.CHANNEL_CONTROL, true)


func disconnect_from_server() -> void:
	transport.close()
	state = STATE_DISCONNECTED
	_pending_inputs.clear()
	_snapshots.clear()
	disconnected.emit()


## 每帧驱动: 收包 -> 预测 -> 插值
func update(delta: float) -> void:
	_elapsed_ms += delta * 1000.0
	transport.poll()

	if state == STATE_CONNECTING:
		# 握手还没完成: 定期重发, 丢包也能连上
		if fmod(_elapsed_ms, 500.0) < 20.0:
			_send_hello("")
		return

	if state != STATE_CONNECTED:
		return

	var steps := clock.advance(delta)
	for _i in steps:
		_predict_step()

	# 延迟探测
	_last_ping_ms += delta * 1000.0
	if _last_ping_ms >= 1000.0:
		_last_ping_ms = 0.0
		_send_ping()

	_render_interpolation()


func _predict_step() -> void:
	var tick := clock.fixed_step()
	# 上层每 tick 采集一次输入(由 NetTool 注入)
	var bits := _sample_input()
	_pending_inputs[tick] = bits

	if on_predict.is_valid():
		on_predict.call(bits, tick)

	# 把尚未确认的输入发给服务器(带 ack 帧号)
	_send_input(tick, bits)

	# 清理过老的记录
	if _pending_inputs.size() > NetProtocol.HISTORY_TICKS:
		var cutoff := tick - NetProtocol.HISTORY_TICKS
		for t in _pending_inputs.keys():
			if int(t) < cutoff:
				_pending_inputs.erase(t)


## 输入采集钩子(默认全 0, 由上层覆盖)
var sample_input: Callable = Callable()


func _sample_input() -> int:
	if sample_input.is_valid():
		return int(sample_input.call())
	return 0


func _send_input(tick: int, bits: int) -> void:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.put_u8(NetProtocol.MSG_INPUT)
	NetSnapshotCodec.put_uvarint(buf, tick)
	buf.put_u32(bits)
	NetSnapshotCodec.put_uvarint(buf, last_received_tick)
	# **冗余历史输入**: 把最近几帧的输入一起带上。单帧输入走不可靠通道, 丢一个包
	# 那个 tick 的操作就被吞掉(服务端用 last_input 顶替, 玩家感到"卡一下");
	# 带上历史后只要任意一个后续包到达就能补齐, 代价是每包多十几字节。
	var tail: Array = _pending_inputs.keys()
	tail.sort()
	var from := maxi(0, tail.size() - NetProtocol.INPUT_REDUNDANCY)
	var hist: Array = []
	for i in range(from, tail.size()):
		var t := int(tail[i])
		if t == tick:
			continue   # 当前这帧已经写在包头
		hist.append([t, int(_pending_inputs[t])])
	NetSnapshotCodec.put_uvarint(buf, hist.size())
	for pair in hist:
		NetSnapshotCodec.put_uvarint(buf, int(pair[0]))
		buf.put_u32(int(pair[1]))
	transport.send(1, buf.data_array, NetProtocol.CHANNEL_STATE, false)


func _on_packet(_peer_id: int, data: PackedByteArray) -> void:
	if data.is_empty():
		return
	var msg := int(data[0])
	match msg:
		NetProtocol.MSG_WELCOME:
			_handle_welcome(data)
		NetProtocol.MSG_REJECT:
			_handle_reject(data)
		NetProtocol.MSG_SNAPSHOT:
			_handle_snapshot(data)
		NetProtocol.MSG_EVENT:
			_handle_events(data)
		NetProtocol.MSG_PONG:
			_handle_pong(data)


func _handle_welcome(data: PackedByteArray) -> void:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.data_array = data
	buf.seek(1)
	player_id = int(NetSnapshotCodec.get_uvarint(buf))
	var server_tick := int(NetSnapshotCodec.get_uvarint(buf))
	var tick_rate := int(buf.get_u32())
	# 我的角色是哪个 netId —— 客户端必须知道, 否则无法预测"自己"
	if buf.get_available_bytes() > 0:
		local_net_entity = int(NetSnapshotCodec.get_uvarint(buf))

	# 对齐时钟: 本地要**领先**服务端若干个 tick, 输入才能提前抵达
	clock.set_tick(server_tick + input_lead_ticks)
	if tick_rate > 0:
		clock.tick_rate = float(tick_rate)
	confirmed_tick = server_tick
	last_received_tick = server_tick
	state = STATE_CONNECTED
	transport.set_local_id(player_id) if transport.has_method("set_local_id") else null
	connected.emit(player_id)


func _handle_reject(data: PackedByteArray) -> void:
	var reason := int(data[1]) if data.size() > 1 else 0
	state = STATE_DISCONNECTED
	rejected.emit(reason)


## 生成/销毁/业务走可靠通道(必须到达); 幂等处理, 重复生成/重复销毁不报错。
func _handle_events(data: PackedByteArray) -> void:
	var events: Array = NetSnapshotCodec.decode_events(schema, data, 1)
	for ev in events:
		var t := int(ev.get("type", 0))
		var nid := int(ev.get("net_id", 0))
		match t:
			NetProtocol.EVT_SPAWN:
				var comps: Dictionary = ev.get("comps", {})
				_spawned[nid] = true
				entity_spawned.emit(nid, comps)
			NetProtocol.EVT_DESPAWN:
				_spawned.erase(nid)
				# 从本地快照里也清掉, 否则下一帧插值还会渲染它
				for tick in _snapshots:
					(_snapshots[tick] as Dictionary).erase(nid)
				entity_despawned.emit(nid)
			NetProtocol.EVT_CUSTOM:
				custom_event.emit(nid, str(ev.get("payload", "")))


## 已确认存在的 netId(可靠生成事件建立, 销毁事件移除)
var _spawned := {}


func has_entity(net_id: int) -> bool:
	return _spawned.has(net_id)


func get_spawned_ids() -> Array:
	var out: Array = _spawned.keys()
	out.sort()
	return out


func _handle_snapshot(data: PackedByteArray) -> void:
	var dec: Dictionary = NetSnapshotCodec.decode_snapshot(schema, data, 1)
	if dec.is_empty():
		return
	var tick := int(dec["tick"])
	var flags := int(dec["flags"])
	var entities: Dictionary = dec["entities"]

	if (flags & NetProtocol.SNAP_KEYFRAME) != 0:
		# 关键帧: 直接以它为准(新加入或基线丢失)
		var base_tick := int(dec["base_tick"])
		if base_tick > 0 and _snapshots.has(base_tick):
			# 差分基于某个已知帧: 在它上面叠加
			var merged: Dictionary = _deep_merge(_snapshots[base_tick], entities)
			_snapshots[tick] = merged
		else:
			_snapshots[tick] = entities.duplicate(true)
	else:
		var base_tick2 := int(dec["base_tick"])
		if _snapshots.has(base_tick2):
			_snapshots[tick] = _deep_merge(_snapshots[base_tick2], entities)
		else:
			# 基线丢了(乱序/丢包): 丢弃这次差分, 等服务端关键帧兜底
			return

	last_received_tick = maxi(last_received_tick, tick)
	_prune_snapshots(tick)

	# 时钟纠偏: 本地应稳定领先服务端 input_lead_ticks 个 tick, 否则两个进程各自的帧率
	# 差异会一直累积(实测几分钟后超前 348 tick, 待确认输入堆到 121 个, 预测滞后越来越大)。
	# 只拿**领先目标**去比, 网络抖动造成的单帧落后不会被误判成漂移。
	clock.steer_to(last_received_tick + input_lead_ticks)

	if on_apply_snapshot.is_valid():
		on_apply_snapshot.call(_snapshots[tick], tick)

	_reconcile(tick)


## 和解: 以服务器状态为准, 重放尚未确认的本地输入。这是预测能"对得上"的关键, 不是可选项:
## 快照里的"我"是 N 个 tick 之前的状态, 只把权威位置盖回本地会从"现在"跳回"N tick 之前",
## 表现成每收到一次快照就哆嗦一下; 正确做法是接受权威值后, 把 confirmed_tick 之后本地
## 已做、服务器还没看到的输入依次重放一遍, 把状态推回"现在"。
func _reconcile(server_tick: int) -> void:
	if server_tick > confirmed_tick:
		confirmed_tick = server_tick
	# 去掉服务器已处理的输入
	for t in _pending_inputs.keys():
		if int(t) <= confirmed_tick:
			_pending_inputs.erase(t)

	# 重放未确认输入, 把状态从"服务器那一刻"推回"本地当前"。
	if on_replay.is_valid():
		var pending: Array = _pending_inputs.keys()
		pending.sort()
		for t in pending:
			on_replay.call(int(_pending_inputs[t]), int(t))

	# 兜底: 服务端长时间不回(卡顿/丢包)时输入会无限堆下去、重放越来越慢;
	# 正常情况下时钟纠偏让积压稳定在 input_lead_ticks 附近。
	if _pending_inputs.size() > NetProtocol.HISTORY_TICKS:
		var keys: Array = _pending_inputs.keys()
		keys.sort()
		var drop := keys.size() - NetProtocol.HISTORY_TICKS
		for i in drop:
			_pending_inputs.erase(keys[i])


## 取当前应渲染的远端状态(在快照之间插值)
func _render_interpolation() -> void:
	if not on_interpolate.is_valid():
		return
	if _snapshots.size() < 2:
		return
	var target_tick := last_received_tick - interp_delay_ticks
	var ticks: Array = _snapshots.keys()
	ticks.sort()

	var before := -1
	var after := -1
	for t in ticks:
		if int(t) <= target_tick:
			before = int(t)
		elif int(t) > target_tick:
			after = int(t)
			break
	if before == -1 or after == -1:
		return
	var span := float(after - before)
	var alpha := 0.0 if span <= 0.0 else float(target_tick - before) / span
	on_interpolate.call(_snapshots[before], before, _snapshots[after], after, clampf(alpha, 0.0, 1.0))


func _send_ping() -> void:
	_ping_stamp += 1
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.put_u8(NetProtocol.MSG_PING)
	NetSnapshotCodec.put_uvarint(buf, _ping_stamp)
	buf.put_u64(Time.get_ticks_msec())
	transport.send(1, buf.data_array, NetProtocol.CHANNEL_CONTROL, false)


func _handle_pong(data: PackedByteArray) -> void:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.data_array = data
	buf.seek(1)
	NetSnapshotCodec.get_uvarint(buf)   # stamp
	if buf.get_available_bytes() >= 8:
		var sent_ms := buf.get_u64()
		_rtt_ms = int(Time.get_ticks_msec() - sent_ms)


func _on_peer_disconnected(_peer_id: int) -> void:
	if state == STATE_CONNECTED:
		state = STATE_DISCONNECTED
		disconnected.emit()


func _prune_snapshots(_latest: int) -> void:
	if _snapshots.size() <= NetProtocol.CLIENT_SNAPSHOT_BUFFER:
		return
	var ticks: Array = _snapshots.keys()
	ticks.sort()
	var drop := _snapshots.size() - NetProtocol.CLIENT_SNAPSHOT_BUFFER
	for i in drop:
		_snapshots.erase(ticks[i])


## 深合并: 用 patch 覆盖 base(只覆盖出现的字段)
func _deep_merge(base: Dictionary, patch: Dictionary) -> Dictionary:
	var out := base.duplicate(true)
	for nid in patch:
		if not out.has(nid):
			out[nid] = {}
		var comps: Dictionary = patch[nid]
		for comp_name in comps:
			if not out[nid].has(comp_name):
				out[nid][comp_name] = {}
			var vals: Dictionary = comps[comp_name]
			for fname in vals:
				out[nid][comp_name][fname] = vals[fname]
	return out


func get_snapshot(tick: int) -> Dictionary:
	return _snapshots.get(tick, {})


func get_latest_snapshot() -> Dictionary:
	if _snapshots.is_empty():
		return {}
	return _snapshots.get(last_received_tick, {})


func get_pending_input_count() -> int:
	return _pending_inputs.size()


func get_rtt_ms() -> int:
	return _rtt_ms if _rtt_ms >= 0 else transport.get_rtt_ms(1)


func get_stats() -> Dictionary:
	return {
		state = state,
		player_id = player_id,
		local_tick = clock.current_tick,
		confirmed_tick = confirmed_tick,
		last_received_tick = last_received_tick,
		pending_inputs = _pending_inputs.size(),
		buffered_snapshots = _snapshots.size(),
		rtt_ms = get_rtt_ms(),
		lag_ticks = clock.current_tick - last_received_tick,
	}
