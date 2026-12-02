class_name SteamNetTransport extends NetTransport

## ⚠⚠ 实验性实现 —— 从未在真实 Steam 环境中运行过。
##
## 本机没有 GodotSteam 插件与 Steam 客户端, 因此以下都只是"按文档写出来"的:
##   · API 名称与参数顺序(取自 GodotSteam 文档 + GameNetworkingSockets 惯例);
##   · `connectP2P` 的 identity/virtual_port 语义;
##   · `sendMessageToConnection` 的 send_flags 与 lane 参数。
## 首次接入真机时请优先核对 `_do_connect` / `_do_send` 这两处, 它们最可能错。
##
## 已验证的只有**降级路径**: 没有 Steam 环境时 listen/connect 返回错误,
## NetTool 自动回落到 ENet —— 所以就算这段代码全是错的, 也不会让联机不可用。
##
## 也就是说: **不要因为项目里存在这个文件就认为 Steam 联机已经可用。**

## 基于 GodotSteam `NetworkingSockets` 的传输实现。
##
## 为什么不复用 GodotSteam 的 SteamMultiplayerPeer:
##   那个构建变体滞后于 Godot 版本(最新只跟到 4.3 左右)。而 NetworkingSockets 本身
##   在主包里一直是可用的, 还自带 NAT 穿透、加密、SDR 中继回退 —— 这些正是 P2P 最难的部分。
##   所以这里直接用它收发字节, 自己维护 SteamID <-> peer_id 映射。
##
## 设计要点:
##    · 全部 Steam 调用走 `_call`, 缺方法/未初始化时优雅降级而不是崩;
##    · 没有 Steam 环境时 listen/connect 直接返回错误, 调用方回落到 ENet;
##    · 对上层而言它和 ENetTransport 完全等价 —— 同步层零改动。

## GameNetworkingSockets 的发送标志(与 SDK 数值一致)
const SEND_UNRELIABLE := 0
const SEND_UNRELIABLE_NO_NAGLE := 1
const SEND_RELIABLE := 8
const SEND_RELIABLE_NO_NAGLE := 9

## 每个客户端占用的虚拟端口(同一 Steam 连接上区分逻辑通道)
const VIRTUAL_PORT := 0

var _is_server := false
var _local_id := 1
var _local_steam_id := 0

## peer_id -> SteamNetworkingSockets 连接句柄
var _connections := {}
## 连接句柄 -> peer_id
var _peer_of_conn := {}
## peer_id -> SteamID64(用于反向查找与显示名)
var _steam_id_of := {}
var _steam_id_to_peer := {}
var _next_peer_id := 2

## 服务端: 监听 socket 与 poll group
var _listen_socket := 0
var _poll_group := 0
var _closed := true

## 待连接的 SteamID(客户端在 connect_to 时填, 由 Steam 回调完成后真正建立)
var _pending_steam_id := 0


## Steam 环境是否可用(插件在 + 已初始化)
static func is_available() -> bool:
	return SteamTool.is_initialized()


# ------------------------------------------------------------------ 服务端

func listen(_port: int, max_peers: int) -> int:
	if not is_available():
		return ERR_UNAVAILABLE
	close()
	_is_server = true
	_local_id = 1
	_local_steam_id = _my_steam_id()

	# P2P 监听: 不占真实端口, 由 Steam 负责寻址与穿透
	var sock: Variant = _call("createListenSocketP2P", [VIRTUAL_PORT, maxi(1, max_peers)])
	if not (sock is int) or int(sock) == 0:
		return ERR_CANT_CREATE
	_listen_socket = int(sock)

	var pg: Variant = _call("createPollGroup", [])
	if pg is int and int(pg) != 0:
		_poll_group = int(pg)

	_closed = false
	return OK


# ------------------------------------------------------------------ 客户端

func connect_to(address: String, _port: int) -> int:
	if not is_available():
		return ERR_UNAVAILABLE
	close()
	_is_server = false
	_local_id = 0
	_local_steam_id = _my_steam_id()

	# address 约定: SteamID64 字符串; 也接受 "steam:7656119..." 形式
	var sid := _parse_steam_id(address)
	if sid == 0:
		return ERR_INVALID_PARAMETER
	_pending_steam_id = sid
	_closed = false
	return _do_connect(sid)


func _do_connect(steam_id: int) -> int:
	# connectP2P(identity_remote, remote_virtual_port, options)
	var conn: Variant = _call("connectP2P", [steam_id, VIRTUAL_PORT, {}])
	if not (conn is int) or int(conn) == 0:
		return ERR_CANT_CONNECT
	_bind_connection(1, int(conn), steam_id)
	peer_connected.emit(1)
	return OK


## Steam 认证/连接状态变化时重试连接(握手可能被延迟到 P2P 打通之后)
func on_connection_status_changed(steam_id: int, _result: int, _state: int) -> void:
	if _is_server or _closed:
		return
	if steam_id != _pending_steam_id:
		return
	if _connections.has(1):
		return
	_do_connect(steam_id)


# ------------------------------------------------------------------ 收发

func poll() -> void:
	if _closed or not is_available():
		return
	# 驱动 Steam 回调(网络状态、认证结果都靠它)
	_call("runNetworkingCallbacks", [])

	if _is_server:
		_poll_server_incoming()
	else:
		_poll_client_incoming()


func _poll_server_incoming() -> void:
	# 1) 接受新连接
	var incoming: Variant = _call("receiveMessagesOnPollGroup", [_poll_group, 64] if _poll_group != 0 else [0, 0])
	# 2) 若没有 poll group, 退化为按连接收取
	if _poll_group == 0:
		for conn in _connections.values():
			_drain_connection(int(conn))
		return
	if incoming is Array:
		_handle_messages(incoming)


func _poll_client_incoming() -> void:
	for conn in _connections.values():
		_drain_connection(int(conn))


func _drain_connection(conn: int) -> void:
	var msgs: Variant = _call("receiveMessagesOnConnection", [conn, 64], [])
	if msgs is Array:
		_handle_messages(msgs)


## Steam 的消息条目格式因版本而异, 这里兼容几种常见形状
func _handle_messages(msgs: Array) -> void:
	for m in msgs:
		var conn := 0
		var payload = null
		if m is Dictionary:
			conn = int(m.get("connection", m.get("conn", 0)))
			payload = m.get("payload", m.get("data", null))
		elif m is Array and m.size() >= 2:
			conn = int(m[0])
			payload = m[1]
		if payload == null:
			continue
		var data: PackedByteArray
		if payload is PackedByteArray:
			data = payload
		elif payload is String:
			data = (payload as String).to_utf8_buffer()
		else:
			continue
		if data.is_empty():
			continue

		var pid := _peer_for_connection(conn)
		if pid == 0:
			continue
		packet_received.emit(pid, data)


func send(peer_id: int, data: PackedByteArray, _channel: int, reliable: bool) -> int:
	if _closed or not is_available():
		return ERR_UNCONFIGURED
	var conn: int = int(_connections.get(peer_id, 0))
	if conn == 0:
		return ERR_UNAVAILABLE
	var flags := SEND_RELIABLE_NO_NAGLE if reliable else SEND_UNRELIABLE_NO_NAGLE
	return _do_send(conn, data, flags)


func _do_send(conn: int, data: PackedByteArray, flags: int) -> int:
	# sendMessageToConnection(connection, data, send_flags, lane)
	var r: Variant = _call("sendMessageToConnection", [conn, data, flags, 0], null)
	if r == null:
		return ERR_UNAVAILABLE
	if r is int:
		return OK if int(r) != 0 else ERR_UNAVAILABLE
	if r is Dictionary:
		var res := int(r.get("result", 0))
		return OK if res == 0 else ERR_UNAVAILABLE
	return OK


func broadcast(data: PackedByteArray, channel: int, reliable: bool) -> void:
	for pid in _connections.keys():
		send(int(pid), data, channel, reliable)


# ------------------------------------------------------------------ 生命周期

func disconnect_peer(peer_id: int) -> void:
	var conn := int(_connections.get(peer_id, 0))
	if conn != 0:
		# closeConnection(connection, reason, debug_string, enable_linger)
		_call("closeConnection", [conn, 0, "", false])
	_release(peer_id)


func close() -> void:
	for pid in _connections.keys():
		var conn := int(_connections[pid])
		if conn != 0:
			_call("closeConnection", [conn, 0, "", false])
	_connections.clear()
	_peer_of_conn.clear()
	_steam_id_of.clear()
	_steam_id_to_peer.clear()
	if _poll_group != 0:
		_call("destroyPollGroup", [_poll_group])
		_poll_group = 0
	if _listen_socket != 0:
		_call("closeListenSocket", [_listen_socket])
		_listen_socket = 0
	_next_peer_id = 2
	_pending_steam_id = 0
	_closed = true


func get_local_id() -> int:
	return _local_id


func set_local_id(id: int) -> void:
	_local_id = id


func is_server() -> bool:
	return _is_server


func get_peers() -> PackedInt32Array:
	var out := PackedInt32Array()
	var ks: Array = _connections.keys()
	ks.sort()
	for k in ks:
		out.append(int(k))
	return out


func get_status() -> int:
	if _closed:
		return MultiplayerPeer.CONNECTION_DISCONNECTED
	if _is_server:
		return MultiplayerPeer.CONNECTION_CONNECTED
	return MultiplayerPeer.CONNECTION_CONNECTED if _connections.has(1) else MultiplayerPeer.CONNECTION_CONNECTING


func get_rtt_ms(peer_id: int) -> int:
	var conn := int(_connections.get(peer_id, 0))
	if conn == 0:
		return -1
	# getConnectionRealTimeStatus 返回含 ping 的结构
	var st: Variant = _call("getConnectionRealTimeStatus", [conn], null)
	if st is Dictionary:
		var pong := int(st.get("ping", st.get("m_nPing", -1)))
		return pong
	return -1


# ------------------------------------------------------------------ 内部

## 服务端收到新连接时登记(由上层在 accept 后调用, 或 poll 时自动)
func register_incoming(steam_id: int, conn: int) -> int:
	var pid := _next_peer_id
	_next_peer_id += 1
	_bind_connection(pid, conn, steam_id)
	# 把连接挂进 poll group, 之后统一从组里收包
	if _poll_group != 0:
		_call("setConnectionPollGroup", [conn, _poll_group])
	_call("acceptConnection", [conn])
	peer_connected.emit(pid)
	return pid


func _bind_connection(peer_id: int, conn: int, steam_id: int) -> void:
	_connections[peer_id] = conn
	_peer_of_conn[conn] = peer_id
	if steam_id != 0:
		_steam_id_of[peer_id] = steam_id
		_steam_id_to_peer[steam_id] = peer_id


func _peer_for_connection(conn: int) -> int:
	if _peer_of_conn.has(conn):
		return int(_peer_of_conn[conn])
	# 未登记的新连接: 服务端自动分配 peer_id
	if _is_server and conn != 0:
		return register_incoming(0, conn)
	return 0


func _release(peer_id: int) -> void:
	var conn := int(_connections.get(peer_id, 0))
	_connections.erase(peer_id)
	if conn != 0:
		_peer_of_conn.erase(conn)
	var sid := int(_steam_id_of.get(peer_id, 0))
	_steam_id_of.erase(peer_id)
	if sid != 0:
		_steam_id_to_peer.erase(sid)
	peer_disconnected.emit(peer_id)


func get_steam_id_of(peer_id: int) -> int:
	return int(_steam_id_of.get(peer_id, 0))


func _my_steam_id() -> int:
	return int(SteamTool.get_steam_id().to_int())


## 解析 SteamID: 纯数字或 "steam:765..."
static func _parse_steam_id(address: String) -> int:
	var s := address.strip_edges()
	if s.begins_with("steam:"):
		s = s.substr(6)
	if not s.is_valid_int():
		return 0
	return s.to_int()


## 统一调用出口: 缺方法/未初始化时返回默认值, 绝不抛错
func _call(method: String, args: Array, default_value = null):
	return SteamTool.call_steam(StringName(method), args, default_value)


## 本端 SteamID(供上层放进大厅元数据)
func get_local_steam_id() -> int:
	return _local_steam_id
