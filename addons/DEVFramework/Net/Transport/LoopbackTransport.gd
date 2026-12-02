class_name LoopbackTransport extends NetTransport

## 进程内回环传输: 让"服务端 + 多个客户端"在同一个进程里跑完整协议。
##
## 为什么需要它: 双进程调试 ENet 时, 分不清"是协议错了还是网络环境的问题"。
## 回环把网络这一变量彻底去掉, 于是同步逻辑的 bug 能被单测直接抓到。
##
## 通过 NetHub 把多个 LoopbackTransport 连在一起, 可模拟丢包/延迟/抖动。

## 由 NetHub 注入的连接器: func(target_net_id, data, channel, reliable)
var _hub: NetHub = null
var _net_id := 0
var _is_server := false
var _local_id := 0
var _connected := false
var _closed := false
var _peers := {}          ## peer_id -> true
var _inbox: Array = []    ## [{from: peer_id, data: PackedByteArray}]


func attach_hub(hub: NetHub, net_id: int) -> void:
	_hub = hub
	_net_id = net_id


## 服务端侧: 把某个客户端视为已连接
func add_peer(peer_id: int) -> void:
	_peers[peer_id] = true


func remove_peer(peer_id: int) -> void:
	_peers.erase(peer_id)


## 服务端侧: 设置自己收到的应答 id(客户端回包时用)
func set_local_id(id: int) -> void:
	_local_id = id


func listen(_port: int, _max_peers: int) -> int:
	_is_server = true
	_local_id = 1
	_connected = true
	_closed = false
	return OK


func connect_to(_address: String, _port: int) -> int:
	_is_server = false
	_local_id = 0
	_connected = true
	_closed = false
	_peers[1] = true
	return OK


func send(peer_id: int, data: PackedByteArray, channel: int, reliable: bool) -> int:
	if _hub == null or _closed:
		return ERR_UNCONFIGURED
	return _hub.route(_net_id, peer_id, data, channel, reliable)


func broadcast(data: PackedByteArray, channel: int, reliable: bool) -> void:
	for pid in _peers.keys():
		send(int(pid), data, channel, reliable)


func poll() -> void:
	if _inbox.is_empty():
		return
	var batch := _inbox
	_inbox = []
	for item in batch:
		packet_received.emit(int(item["from"]), item["data"])


## 由 NetHub 投递
func deliver(from_peer: int, data: PackedByteArray) -> void:
	_inbox.append({from = from_peer, data = data})


func disconnect_peer(peer_id: int) -> void:
	_peers.erase(peer_id)
	peer_disconnected.emit(peer_id)


func close() -> void:
	_closed = true
	_connected = false
	_peers.clear()


func get_local_id() -> int:
	return _local_id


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
	if _closed or not _connected:
		return MultiplayerPeer.CONNECTION_DISCONNECTED
	return MultiplayerPeer.CONNECTION_CONNECTED


func get_rtt_ms(_peer_id: int) -> int:
	# 回环的延迟由 NetHub 的模拟参数决定, 这里报 0 表示"无额外延迟"
	return 0 if _hub == null else _hub.get_simulated_latency_ms()
