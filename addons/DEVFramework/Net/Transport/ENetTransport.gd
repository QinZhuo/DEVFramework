class_name ENetTransport extends NetTransport

## 基于 ENet 的传输实现(局域网/直连 IP)。
##
## 直接用 ENetConnection 而不走 SceneMultiplayer:
##   · 我们自己就是同步层, 不需要 RPC 那套;
##   · 但白拿 ENet 的分片、ack、多通道隔离和带宽控制。
##
## 通道用法: 控制(可靠有序) / 状态(不可靠) / 事件(可靠有序) —— 见 NetProtocol。

var _conn: ENetConnection = null
var _is_server := false
var _local_id := 1
var _peers := {}           ## peer_id -> ENetPacketPeer
var _next_peer_id := 2     ## 服务端分配: 1 留给服务端自己
var _peer_id_of := {}      ## ENetPacketPeer -> peer_id
var _closed := false


func listen(port: int, max_peers: int) -> int:
	close()
	_conn = ENetConnection.new()
	# max_channels 必须 >= NetProtocol.CHANNEL_COUNT, 否则高通道号发不出去
	var err := _conn.create_host_bound("*", port, maxi(1, max_peers), NetProtocol.CHANNEL_COUNT)
	if err != OK:
		_conn = null
		return err
	_is_server = true
	_local_id = 1
	_closed = false
	return OK


func connect_to(address: String, port: int) -> int:
	close()
	_conn = ENetConnection.new()
	var err := _conn.create_host(1, NetProtocol.CHANNEL_COUNT)
	if err != OK:
		_conn = null
		return err
	# 客户端本地 id 暂时未知(服务端在握手里分配), 先占 0
	var peer := _conn.connect_to_host(address, port, NetProtocol.CHANNEL_COUNT)
	if peer == null:
		_conn.destroy()
		_conn = null
		return ERR_CANT_CONNECT
	_is_server = false
	_local_id = 0
	_closed = false
	return OK


func poll() -> void:
	if _conn == null or _closed:
		return
	# service() 返回**扁平数组**: [event_type, peer, event_type, peer, ...]
	# (不是 [[type, peer], ...] —— 按二维取会解析失败)
	var events := _conn.service(0)
	var i := 0
	while i + 1 < events.size():
		var ev_type := int(events[i])
		var peer = events[i + 1]
		match ev_type:
			ENetConnection.EVENT_CONNECT:
				if peer != null:
					_on_connect(peer)
			ENetConnection.EVENT_DISCONNECT:
				if peer != null:
					_on_disconnect(peer)
			ENetConnection.EVENT_RECEIVE:
				if peer != null:
					_on_receive(peer)
		i += 2


func _on_connect(peer: ENetPacketPeer) -> void:
	if _is_server:
		var pid := _next_peer_id
		_next_peer_id += 1
		_peers[pid] = peer
		_peer_id_of[peer] = pid
		peer_connected.emit(pid)
	else:
		# 客户端: 服务端的 id 固定为 1
		_peers[1] = peer
		_peer_id_of[peer] = 1
		_local_id = 0   # 真正的 id 等 WELCOME 里填
		peer_connected.emit(1)


func _on_disconnect(peer: ENetPacketPeer) -> void:
	var pid: int = _peer_id_of.get(peer, 0)
	if pid == 0:
		return
	_peer_id_of.erase(peer)
	_peers.erase(pid)
	peer_disconnected.emit(pid)


func _on_receive(peer: ENetPacketPeer) -> void:
	var pid: int = _peer_id_of.get(peer, 0)
	if pid == 0:
		return
	# 一次事件可能带来多个包, 全部取干净
	while peer.get_available_packet_count() > 0:
		var data := peer.get_packet()
		if not data.is_empty():
			packet_received.emit(pid, data)


func send(peer_id: int, data: PackedByteArray, channel: int, reliable: bool) -> int:
	if _conn == null or _closed:
		return ERR_UNCONFIGURED
	var peer: ENetPacketPeer = _peers.get(peer_id, null)
	if peer == null:
		return ERR_UNAVAILABLE
	var ch := clampi(channel, 0, NetProtocol.CHANNEL_COUNT - 1)
	var flags := ENetPacketPeer.FLAG_RELIABLE if reliable else 0
	# ENet 的 send 是 0 成功 / 非 0 失败(与 Godot 的 OK==0 一致)
	return peer.send(ch, data, flags)


func broadcast(data: PackedByteArray, channel: int, reliable: bool) -> void:
	for pid in _peers.keys():
		send(int(pid), data, channel, reliable)


func disconnect_peer(peer_id: int) -> void:
	var peer: ENetPacketPeer = _peers.get(peer_id, null)
	if peer != null:
		peer.peer_disconnect_later()
		_peer_id_of.erase(peer)
		_peers.erase(peer_id)


func close() -> void:
	if _conn != null:
		_conn.flush()
		_conn.destroy()
	_conn = null
	_peers.clear()
	_peer_id_of.clear()
	_next_peer_id = 2
	_closed = true


func get_local_id() -> int:
	return _local_id


## 客户端收到 WELCOME 后由上层设置
func set_local_id(id: int) -> void:
	_local_id = id


func is_server() -> bool:
	return _is_server


func get_peers() -> PackedInt32Array:
	var out := PackedInt32Array()
	var ks: Array = _peers.keys()
	ks.sort()
	for k in ks:
		out.append(int(k))
	return out


func get_status() -> int:
	if _conn == null or _closed:
		return MultiplayerPeer.CONNECTION_DISCONNECTED
	return MultiplayerPeer.CONNECTION_CONNECTED


func get_rtt_ms(peer_id: int) -> int:
	var peer: ENetPacketPeer = _peers.get(peer_id, null)
	if peer == null:
		return -1
	var v := peer.get_statistic(ENetPacketPeer.PEER_ROUND_TRIP_TIME)
	return int(v) if v > 0.0 else -1


## 有多少个客户端(仅服务端有意义)
func peer_count() -> int:
	return _peers.size()
