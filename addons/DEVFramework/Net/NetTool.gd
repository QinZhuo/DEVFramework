class_name NetTool

## 联机统一入口: 把"建房间/加入房间/每帧驱动/房间发现"收成一个门面。
##
## 调用方只需要三件事:
##   1. NetTool.host(...) 或 NetTool.join(...)
##   2. 每帧 NetTool.update(delta)
##   3. 实现 on_tick / on_collect_snapshot / on_predict 这几个钩子
##
## 传输可替换(局域网 ENet / 回环 / 将来 Steam), 上层逻辑完全不变。

## 角色
enum Role { NONE, SERVER, CLIENT }

## 传输类型
enum Transport { ENET, LOOPBACK, STEAM }

static var _role := Role.NONE
static var _server: NetServer = null
static var _client: NetClient = null
static var _transport: NetTransport = null
static var _schema: NetSchema = null
static var _registry: NetEntityRegistry = null
static var _discovery: LanDiscovery = null
static var _transport_kind := Transport.ENET

## 生命周期回调(供上层挂接)
static var on_tick: Callable = Callable()
## 每 tick 调恰好一次(在 on_tick 全部应用完之后), 世界的统一演化放这里
static var on_world_tick: Callable = Callable()
static var on_collect_snapshot: Callable = Callable()
static var on_spawn_player: Callable = Callable()
static var on_predict: Callable = Callable()
static var on_apply_snapshot: Callable = Callable()
## 和解重放: 接收服务器快照后, 把未确认的输入依次重放, 让状态回到"现在"。
## 不提供则退化为"只接受权威值"(每收一次快照跳一下), 所以强烈建议实现。
static var on_replay: Callable = Callable()
## 远端插值时落后多少 tick。**客户端插值与服务端回溯必须用同一个值**,
## 否则命中判定会偏(见 NetLagCompensation.rewind_tick_for)。改这里两端一起变。
static var interp_delay_ticks := 6
## 分级发送: func(net_id) -> int  返回实体优先级等级(0=每帧, 1=每2帧, ...)。
## 不给则所有实体每帧都发。详见 NetServer.tier_of。
static var tier_of: Callable = Callable()
static var on_interpolate: Callable = Callable()
## 每 tick 需要记录哪些实体的位置(供命中判定回溯): func() -> {net_id: Vector2}
static var on_collect_positions: Callable = Callable()
static var sample_input: Callable = Callable()


## 开局: 建一个房间。返回 OK 或错误码。
## [param kind] 传输类型; 不指定时自动选(有 Steam 用 Steam, 否则局域网 ENet)。
static func host(port: int = 47777, max_players: int = 10,
		kind: int = -1) -> int:
	shutdown()
	_schema = _schema if _schema != null else NetSchema.new()
	_registry = NetEntityRegistry.new()
	_transport_kind = _resolve_transport(kind)
	_transport = _make_transport(_transport_kind)
	if _transport == null:
		return ERR_UNAVAILABLE
	_server = NetServer.new(_transport, _schema, _registry, NetClock.new())

	_server.on_tick = func(bits: int, player_id: int, tick: int) -> void:
		if on_tick.is_valid():
			on_tick.call(bits, player_id, tick)
	_server.on_world_tick = func(tick: int) -> void:
		if on_world_tick.is_valid():
			on_world_tick.call(tick)
	_server.on_collect_snapshot = func() -> Dictionary:
		return on_collect_snapshot.call() if on_collect_snapshot.is_valid() else {}
	_server.tier_of = func(net_id: int) -> int:
		return int(tier_of.call(net_id)) if tier_of.is_valid() else 0
	_server.on_spawn_player = func(net_entity: int, player_id: int):
		if on_spawn_player.is_valid():
			# 必须把上层返回的 netId 透传出去, 服务端要拿它告诉客户端"你的角色是哪个"
			return on_spawn_player.call(net_entity, player_id)
		return 0

	# 回溯命中判定需要位置历史; 上层给了采集钩子就自动开
	if on_collect_positions.is_valid():
		if _server.lag_compensation == null:
			_server.lag_compensation = NetLagCompensation.new()
		_server.on_collect_positions = func() -> Dictionary:
			return on_collect_positions.call()
		# 把客户端的插值延迟同步给服务端 —— 回溯要还原"射手开屏时看到的位置",
		# 那既有网络往返延迟, 也有客户端插值缓冲。漏掉后者, 命中点会偏。
		# 由这里统一注入的好处: 两端读同一个常量, 不会各自改一半。
		_server.client_interp_delay_ticks = interp_delay_ticks

	var err := _server.start(port, max_players)
	if err != OK:
		_server = null
		return err
	_role = Role.SERVER
	return OK


## 加入房间。[param address] 局域网填 IP, Steam 填 SteamID64
static func join(address: String, port: int = 47777, player_name: String = "",
		kind: int = -1) -> int:
	shutdown()
	_schema = _schema if _schema != null else NetSchema.new()
	_registry = NetEntityRegistry.new()
	_transport_kind = _resolve_transport(kind)
	_transport = _make_transport(_transport_kind)
	if _transport == null:
		return ERR_UNAVAILABLE
	_client = NetClient.new(_transport, _schema, _registry, NetClock.new())

	_client.on_predict = func(bits: int, tick: int) -> void:
		if on_predict.is_valid():
			on_predict.call(bits, tick)
	_client.on_apply_snapshot = func(snapshot: Dictionary, tick: int) -> void:
		if on_apply_snapshot.is_valid():
			on_apply_snapshot.call(snapshot, tick)
	_client.on_replay = func(bits: int, tick: int) -> void:
		if on_replay.is_valid():
			on_replay.call(bits, tick)
	# 插值延迟由门面统一控制, 保证与 host 侧的回溯距离是同一个数
	_client.interp_delay_ticks = interp_delay_ticks
	_client.on_interpolate = func(a: Dictionary, ta: int, b: Dictionary, tb: int, alpha: float) -> void:
		if on_interpolate.is_valid():
			on_interpolate.call(a, ta, b, tb, alpha)
	_client.sample_input = func() -> int:
		return int(sample_input.call()) if sample_input.is_valid() else 0

	var err := _client.connect_to(address, port, player_name)
	if err != OK:
		_client = null
		return err
	_role = Role.CLIENT
	return OK


## 注册同步 Schema(必须在 host/join 之前调用)
static func set_schema(schema: NetSchema) -> void:
	_schema = schema


## 选传输: 显式指定优先; 否则有 Steam 就用 Steam, 没有就局域网 ENet。
## 这条降级逻辑很关键 —— 开发机没有 Steam 时不该连开局都做不到。
static func _resolve_transport(kind: int) -> int:
	if kind >= 0:
		return kind
	return Transport.STEAM if SteamNetTransport.is_available() else Transport.ENET


static func _make_transport(kind: int) -> NetTransport:
	match kind:
		Transport.LOOPBACK:
			return LoopbackTransport.new()
		Transport.STEAM:
			return SteamNetTransport.new()
		_:
			return ENetTransport.new()


## 当前传输类型
static func get_transport_kind() -> int:
	return _transport_kind


static func get_transport() -> NetTransport:
	return _transport


## 每帧驱动
static func update(delta: float) -> void:
	match _role:
		Role.SERVER:
			if _server != null:
				_server.update(delta)
		Role.CLIENT:
			if _client != null:
				_client.update(delta)
	if _discovery != null:
		_discovery.poll(delta)


## 关闭一切
static func shutdown() -> void:
	if _server != null:
		_server.stop()
		_server = null
	if _client != null:
		_client.disconnect_from_server()
		_client = null
	_transport = null
	_registry = null
	_role = Role.NONE
	if _discovery != null:
		_discovery.stop()
		_discovery = null


static func get_role() -> Role:
	return _role


static func is_active() -> bool:
	return _role != Role.NONE


static func get_server() -> NetServer:
	return _server


static func get_client() -> NetClient:
	return _client


## 服务端本地玩家(host-as-server)
static func set_local_input(bits: int) -> void:
	if _server != null:
		_server.set_local_input(bits)


static func get_local_player_id() -> int:
	if _server != null:
		return _server.get_local_player_id()
	if _client != null:
		return _client.player_id
	return 0


## 开房间广播, 让局域网内的玩家能自动发现
static func start_lan_broadcast(port: int, info: Dictionary) -> int:
	if _discovery == null:
		_discovery = LanDiscovery.new()
	return _discovery.start_responder(port, info)


## 扫描局域网房间
static func start_lan_scan(port: int) -> int:
	if _discovery == null:
		_discovery = LanDiscovery.new()
	return _discovery.start_scanning(port)


static func get_discovery() -> LanDiscovery:
	return _discovery


## 诊断信息
static func get_stats() -> Dictionary:
	var out := {role = _role}
	if _server != null:
		out["server"] = _server.get_stats()
	if _client != null:
		out["client"] = _client.get_stats()
	return out


## 会话级复位(切场景/回标题时由 ResetTool 调用): 断开连接并清空所有钩子。
static func reset() -> void:
	shutdown()
	_schema = null
	on_tick = Callable()
	on_world_tick = Callable()
	on_collect_snapshot = Callable()
	on_spawn_player = Callable()
	on_predict = Callable()
	on_apply_snapshot = Callable()
	on_replay = Callable()
	interp_delay_ticks = 6
	tier_of = Callable()
	on_interpolate = Callable()
	on_collect_positions = Callable()
	sample_input = Callable()
