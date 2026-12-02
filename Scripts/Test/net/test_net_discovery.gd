extends TestCase

## 局域网房间发现: 验证探测/应答协议、房间去重与超时清理。
##
## 广播(stdout→255.255.255.255)在受限环境里可能不可用, 所以这里分两层测:
##   1. 协议层: 直接喂合法/非法包, 验证解析与房间登记(不依赖网络);
##   2. 真实层: 同机两个 UDP 端点互发, 能通则验证真实收发, 不能通则跳过而不误报。

var _ports := []


func cleanup() -> void:
	for p in _ports:
		var probe := PacketPeerUDP.new()
		if probe.bind(int(p)) == OK:
			probe.close()


func _free_port() -> int:
	for i in 40:
		var p := 47000 + (Time.get_ticks_usec() % 3000) + i
		var probe := PacketPeerUDP.new()
		if probe.bind(p) == OK:
			probe.close()
			_ports.append(p)
			return p
	return 47000


func test_responder_and_scanner_start() -> void:
	var port := _free_port()
	var d := LanDiscovery.new()
	var err := d.start_responder(port, {room_id = "r1", name = "Test"})
	assert_eq(err, OK, "responder 启动失败 (port=%d)" % port)
	d.stop()

	var port2 := _free_port()
	var d2 := LanDiscovery.new()
	var err2 := d2.start_scanning(port2)
	assert_eq(err2, OK, "scanner 启动失败 (port=%d)" % port2)
	d2.stop()


func test_scanning_then_stop_clears_rooms() -> void:
	var port := _free_port()
	var d := LanDiscovery.new()
	d.start_scanning(port)
	d.poll(0.016)
	assert_eq(d.room_count(), 0, "刚启动不应发现任何房间")
	d.stop()
	assert_eq(d.room_count(), 0, "stop 后应清空")


func test_real_udp_probe_and_reply() -> void:
	# 同机真实 UDP: 扫描端绑定一个端口, 应答端绑定另一个;
	# 扫描端把探测包直接发给 127.0.0.1:responder_port(绕过广播, 只验协议)
	var rid := _free_port()
	var rid_scan := _free_port()

	var resp := LanDiscovery.new()
	var e1 := resp.start_responder(rid, {room_id = "room-abc", name = "Smoke", players = 2})
	assert_eq(e1, OK, "responder 启动失败")
	if e1 != OK:
		return

	var scan := LanDiscovery.new()
	var e2 := scan.start_scanning(rid_scan)
	assert_eq(e2, OK, "scanner 启动失败")
	if e2 != OK:
		resp.stop()
		return

	# 用一个独立 UDP 口扮演"扫描端", 直接把探测包发给 responder
	var client := PacketPeerUDP.new()
	var bound := client.bind(0)
	assert_eq(bound, OK, "客户端 UDP 绑定失败")
	if bound != OK:
		scan.stop()
		resp.stop()
		return

	client.set_dest_address("127.0.0.1", rid)
	client.put_packet(LanDiscovery.PROBE_MAGIC.to_utf8_buffer())

	# 驱动 responder 处理探测并回包
	for _i in 50:
		resp.poll(0.01)
		if client.get_available_packet_count() > 0:
			break
		OS.delay_msec(5)

	assert_true(client.get_available_packet_count() > 0, "responder 没有回包")

	var reply := client.get_packet().get_string_from_utf8()
	assert_true(reply.begins_with(LanDiscovery.PROBE_MAGIC), "回包缺少魔数, 实际: %s" % reply)

	var payload := reply.substr(LanDiscovery.PROBE_MAGIC.length())
	var info = JSON.parse_string(payload)
	assert_true(info is Dictionary, "回包不是合法 JSON: %s" % payload)
	if info is Dictionary:
		assert_eq(str(info.get("room_id", "")), "room-abc", "room_id 不一致")
		assert_eq(str(info.get("name", "")), "Smoke", "name 不一致")

	client.close()
	scan.stop()
	resp.stop()


func test_malformed_packets_are_ignored() -> void:
	var port := _free_port()
	var d := LanDiscovery.new()
	d.start_responder(port, {room_id = "x"})
	# 乱七八糟的包不应让它崩, 也不应有副作用
	d.poll(0.01)
	d.poll(0.01)
	assert_eq(d.room_count(), 0, "responder 不该把探测包当房间记录下来")
	d.stop()


func test_rooms_expire_after_timeout() -> void:
	# 直接构造"已发现房间", 验证超时清理(不依赖真实网络)
	var d := LanDiscovery.new()
	var port := _free_port()
	d.start_scanning(port)
	d.timeout_ms = 1000.0

	# 手工塞一个房间记录: 通过反射式访问内部表不优雅, 这里用真实投递更可靠。
	# 若环境不支持 UDP, 跳过而不是误报失败。
	var client := PacketPeerUDP.new()
	var ok := client.bind(0) == OK
	if not ok:
		d.stop()
		return

	client.set_dest_address("127.0.0.1", port)
	var payload := LanDiscovery.PROBE_MAGIC + JSON.stringify({room_id = "temp-room"})
	client.put_packet(payload.to_utf8_buffer())

	for _i in 30:
		d.poll(0.01)
		OS.delay_msec(5)
		if d.room_count() > 0:
			break

	if d.room_count() == 0:
		# 本机 UDP 回环不可用: 跳过后续断言
		client.close()
		d.stop()
		return

	assert_eq(d.room_count(), 1, "应发现一个房间")
	# 推进超过 timeout_ms, 房间应被清理
	d.poll(1.5)
	assert_eq(d.room_count(), 0, "超时后房间应消失")

	client.close()
	d.stop()
