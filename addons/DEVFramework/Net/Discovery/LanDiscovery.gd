class_name LanDiscovery extends RefCounted

## 局域网房间发现: UDP 广播探测, 不需要玩家手输 IP。
##
## 做法: 客户端向广播地址发一个短探测包, 服务端在同端口回一个"房间信息"包。
## 用独立端口的 PacketPeerUDP, 不干扰 ENet 的游戏数据通道。

## 发现到的房间
signal room_found(info: Dictionary)
## 房间超时消失(超过 timeout_ms 没再收到心跳)
signal room_lost(room_id: String)

const PROBE_MAGIC := "DFNET1"
const DEFAULT_PORT := 47820

var _udp: PacketPeerUDP = null
var _broadcasting := false
var _scanning := false
var _port := DEFAULT_PORT
var _elapsed := 0.0
var _probe_timer := 0.0

## 房间信息(服务端侧)
var _room_info := {}
## 已发现房间: room_id -> {info, last_seen}
var _rooms := {}
## 多久没消息算房间消失(毫秒)
var timeout_ms := 5000.0


## 服务端: 开始应答探测
func start_responder(port: int, info: Dictionary) -> int:
	stop()
	_udp = PacketPeerUDP.new()
	var err := _udp.bind(port)
	if err != OK:
		_udp = null
		return err
	_port = port
	_room_info = info
	_broadcasting = true
	return OK


## 客户端: 开始扫描
func start_scanning(port: int) -> int:
	stop()
	_udp = PacketPeerUDP.new()
	# 绑定 0 让系统挑端口; 探测用独立端口, 不与 ENet 冲突
	var err := _udp.bind(0)
	if err != OK:
		_udp = null
		return err
	_port = port
	_scanning = true
	return OK


func poll(delta: float) -> void:
	if _udp == null:
		return
	_elapsed += delta * 1000.0
	_probe_timer += delta * 1000.0

	if _scanning and _probe_timer >= 1000.0:
		_probe_timer = 0.0
		_send_probe()

	while _udp.get_available_packet_count() > 0:
		var data := _udp.get_packet()
		var ip := _udp.get_packet_ip()
		var port := _udp.get_packet_port()
		_handle(data, ip, port)

	if _scanning:
		_expire_rooms()


func _send_probe() -> void:
	# 广播到局域网; set_broadcast_enabled 必须先开
	_udp.set_broadcast_enabled(true)
	_udp.set_dest_address("255.255.255.255", _port)
	_udp.put_packet(PROBE_MAGIC.to_utf8_buffer())


func _handle(data: PackedByteArray, ip: String, port: int) -> void:
	var text := data.get_string_from_utf8()
	if not text.begins_with(PROBE_MAGIC):
		return
	var payload := text.substr(PROBE_MAGIC.length())

	if _broadcasting:
		# 服务端收到探测: 回房间信息
		if payload.is_empty():
			var reply := PROBE_MAGIC + JSON.stringify(_room_info)
			_udp.set_dest_address(ip, port)
			_udp.put_packet(reply.to_utf8_buffer())
		return

	if _scanning and not payload.is_empty():
		var info = JSON.parse_string(payload)
		if info is Dictionary:
			var room_id := str(info.get("room_id", ""))
			if room_id.is_empty():
				room_id = "%s:%d" % [ip, port]
			var entry := {info = info, last_seen = _elapsed, ip = ip, port = port}
			var is_new := not _rooms.has(room_id)
			_rooms[room_id] = entry
			if is_new:
				room_found.emit(entry)


func _expire_rooms() -> void:
	var gone: Array[String] = []
	for rid in _rooms.keys():
		if _elapsed - float(_rooms[rid]["last_seen"]) > timeout_ms:
			gone.append(rid)
	for rid in gone:
		_rooms.erase(rid)
		room_lost.emit(rid)


## 当前发现的房间列表
func get_rooms() -> Array:
	var out: Array = []
	for rid in _rooms.keys():
		var e: Dictionary = _rooms[rid]
		out.append({
			room_id = rid,
			ip = e["ip"],
			port = e["port"],
			info = e["info"],
		})
	return out


func room_count() -> int:
	return _rooms.size()


func stop() -> void:
	if _udp != null:
		_udp.close()
	_udp = null
	_broadcasting = false
	_scanning = false
	_rooms.clear()
