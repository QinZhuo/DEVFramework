@tool
## MCP 内置 HTTP 服务器 — 基于 TCPServer 的最小 HTTP/1.1 实现。
## 一次性请求由 send_response 收尾; 长流(SSE)由 begin_stream/send_event/end_stream 维持。
class_name MCPTcpHttpServer extends RefCounted

## 完成一个完整 HTTP 请求时触发。
signal request_received(method: String, path: String, query: String, headers: Dictionary, body: PackedByteArray, stream: StreamPeerTCP)

var _server: TCPServer
var _conns: Array = []          # 进行中的连接(字典数组)
const MAX_BODY_SIZE := 16 * 1024 * 1024   # 16MB 上限
const STREAM_KEEPALIVE_MS := 15000         # SSE 注释帧保活间隔
const STREAM_MAX_LIFETIME_MS := 1800000    # 单条流最长存活(30 分钟)后主动关闭, 作为连接泄漏的兜底
## 诊断开关: 把客户端发来的原始字节写进 MCP 日志。
static var TRACE_WIRE := false
const MAX_STREAMS := 8                     # 长流并发上限(订阅/评测等; 客户端重连时旧流不会立刻消失)
const MAX_IDLE_CONNS := 64                ## 普通连接并发上限(正常客户端一次只占一条短连接)
const IDLE_TIMEOUT_MS := 30000            ## 普通连接空闲多久后回收(远大于任何一次正常往返)

## 打开/关闭原始字节追踪。
func set_wire_trace(enabled: bool) -> void:
	TRACE_WIRE = enabled
	LogTool.log("MCP", "原始字节追踪: %s" % ("开启" if enabled else "关闭"))

func listen(port: int, bind_address: String = "127.0.0.1") -> Error:
	_server = TCPServer.new()
	var err := _server.listen(port, bind_address)
	if err != OK:
		_server = null
		return err
	return OK

func stop() -> void:
	if _server:
		_server.stop()
		_server = null
	for c in _conns:
		var stream: StreamPeerTCP = c.stream
		if stream:
			stream.disconnect_from_host()
	_conns.clear()

func is_listening() -> bool:
	return _server != null and _server.is_listening()

func get_port() -> int:
	return _server.get_local_port() if _server else 0

## 主循环轮询(每帧调用)
func poll() -> void:
	if _server == null:
		return
	var now := Time.get_ticks_msec()
	while _server.is_connection_available():
		var stream: StreamPeerTCP = _server.take_connection()
		_conns.append({"stream": stream, "buffer": PackedByteArray(), "headers_done": false, "content_length": -1, "_stream": false, "_stream_tick": 0, "_stream_sent": 0, "_touched": now})
		# 顶到上限直接拒接。
		if _conns.size() > MAX_IDLE_CONNS:
			LogTool.log("MCP", "连接数超上限 %d, 拒绝新连接(残留未收完的请求?)" % MAX_IDLE_CONNS)
			stream.disconnect_from_host()
			_conns.pop_back()
			continue
		if TRACE_WIRE:
			LogTool.log("MCP", "[wire] 新连接接入, 连接数=%d" % _conns.size())

	var finished := []
	for i in _conns.size():
		var c = _conns[i]
		var stream: StreamPeerTCP = c.stream
		stream.poll()
		var status := stream.get_status()
		if status == StreamPeerTCP.STATUS_CONNECTED or status == StreamPeerTCP.STATUS_CONNECTING:
			if c.get("_stream", false):
				# 长流只维持存活, 不再解析请求: 客户端不会在一条已开流的连接上再发请求。
				if _poll_stream(c, now):
					finished.append(i)
			else:
				_read_available(c)
				_process_buffer(c, finished, i)
		elif status == StreamPeerTCP.STATUS_ERROR or status == StreamPeerTCP.STATUS_NONE or c.get("_overload", false) or _is_idle_expired(c, now):
			finished.append(i)
	finished.sort()
	finished.reverse()
	for i in finished:
		var c = _conns[i]
		var stream: StreamPeerTCP = c.get("stream")
		if stream:
			stream.disconnect_from_host()
		_conns.remove_at(i)

## 普通连接是否已空闲超时。
func _is_idle_expired(c: Dictionary, now: int) -> bool:
	if c.get("_stream", false):
		return false
	return now - int(c.get("_touched", now)) > IDLE_TIMEOUT_MS

## 把原始字节转成可安全写日志的文本: 控制字符与全部非 ASCII 一律转义。
static func _trace_bytes(data: PackedByteArray, limit: int = 320) -> String:
	var out := "len=%d [" % data.size()
	for i in mini(data.size(), limit):
		var b := data[i]
		if b == 13:
			out += "\\r"
		elif b == 10:
			out += "\\n"
		elif b == 9:
			out += "\\t"
		elif b >= 32 and b < 127:
			out += char(b)
		else:
			out += "<%02X>" % b
	if data.size() > limit:
		out += "..."
	return out + "]"

func _read_available(c: Dictionary) -> void:
	var stream: StreamPeerTCP = c.stream
	var available := stream.get_available_bytes()
	while available > 0:
		var chunk := stream.get_data(available)
		if chunk[0] != OK:
			break
		var data: PackedByteArray = chunk[1]
		# 只有真收到字节才算活跃。
		c["_touched"] = Time.get_ticks_msec()
		if TRACE_WIRE and not c.get("_traced", false):
			c["_traced"] = true
			LogTool.log("MCP", "[wire] 收到 %d 字节: %s" % [available, _trace_bytes(data)])
		c.buffer = c.buffer + data
		if c.buffer.size() > MAX_BODY_SIZE:
			_send_simple(c.stream, 413, {}, "Body Too Large")
			c._overload = true
			break
		available = stream.get_available_bytes()

func _process_buffer(c: Dictionary, finished: Array, conn_index: int) -> void:
	if c.get("_overload", false) or c.get("_drop", false):
		return
	var buf: PackedByteArray = c.buffer
	if not c.headers_done:
		var header_end := _find_bytes(buf, "\r\n\r\n")
		if header_end == -1:
			return
		if TRACE_WIRE and not c.get("_traced_head", false):
			c["_traced_head"] = true
			# 赶在 get_string_from_utf8() 之前记录原始字节: 那一步一旦遇到 NUL 只会报
			LogTool.log("MCP", "[wire] 请求头原始字节: %s" % _trace_bytes(buf.slice(0, header_end)))
		var head_bytes := buf.slice(0, header_end).get_string_from_utf8()
		var body_start := header_end + 4
		var parsed := _parse_head(head_bytes)
		if parsed.is_empty():
			_send_simple(c.stream, 400, {}, "Bad Request")
			finished.append(conn_index)
			c._drop = true
			return
		c.method = parsed.method
		c.path = parsed.path
		c.query = parsed.query
		c.headers = parsed.headers
		var cl: int = parsed.headers.get("content-length", "-1").to_int()
		# 无 body 的请求(GET/OPTIONS/HEAD/DELETE)通常不带 Content-Length, 按 0 处理
		if cl < 0 and (c.method == "OPTIONS" or c.method == "GET" or c.method == "HEAD" or c.method == "DELETE"):
			cl = 0
		c.content_length = cl
		c.headers_done = true
		c._body_start = body_start
		# 每条新请求都要能再发一次 100 Continue, 故在这里清标志(连接是 keep-alive 的)。
		c["_sent_continue"] = false
		if c.content_length < 0 or c.content_length > MAX_BODY_SIZE:
			_send_simple(c.stream, 411, {}, "Length Required")
			c._drop = true
			finished.append(conn_index)
			return
	# headers 已解析, 收集 body
	var body_start: int = c.get("_body_start", 0)
	var needed: int = c.content_length
	# Expect: 100-continue(RFC 9110 §10.1.1): 客户端发完头部后会**主动停下**等 100
	if buf.size() - body_start < needed and not c.get("_sent_continue", false):
		if str(c.headers.get("expect", "")).to_lower() == "100-continue":
			c["_sent_continue"] = true
			c.stream.put_data("HTTP/1.1 100 Continue\r\n\r\n".to_utf8_buffer())
	if buf.size() - body_start >= needed:
		var body := buf.slice(body_start, body_start + needed)
		c.buffer = buf.slice(body_start + needed)
		c.headers_done = false
		c.content_length = -1
		c._body_start = 0
		var headers: Dictionary = c.headers.duplicate()
		var stream: StreamPeerTCP = c.stream
		request_received.emit(c.method, c.path, c.query, headers, body, stream)
		# 未处理的请求由 send_response 挂起; 无响应则交给主控

func _find_bytes(buf: PackedByteArray, token: String) -> int:
	var needle := token.to_utf8_buffer()
	if buf.size() < needle.size():
		return -1
	for i in range(buf.size() - needle.size() + 1):
		var found := true
		for j in needle.size():
			if buf[i + j] != needle[j]:
				found = false
				break
		if found:
			return i
	return -1

func _parse_head(head: String) -> Dictionary:
	var lines := head.split("\r\n")
	if lines.is_empty():
		return {}
	var parts := lines[0].split(" ")
	if parts.size() < 3:
		return {}
	var method := parts[0].to_upper()
	var raw_path := parts[1]
	var seg := raw_path.split("?", true, 1)
	var path := seg[0]
	var query: String = seg[1] if seg.size() > 1 else ""
	var headers := {}
	for i in range(1, lines.size()):
		var line := lines[i]
		if line.is_empty():
			continue
		var colon := line.find(":")
		if colon == -1:
			continue
		var key := line.substr(0, colon).strip_edges().to_lower()
		var val := line.substr(colon + 1).strip_edges()
		headers[key] = val
	return {"method": method, "path": path, "query": query, "headers": headers}

## 向指定连接发送一次性 HTTP 响应(需传入 request_received 时保存的 stream)
func send_response(stream: StreamPeerTCP, status: int, headers: Dictionary, body: String, body_bytes: PackedByteArray = PackedByteArray()) -> void:
	if stream == null or stream.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		return
	var reason := _status_reason(status)
	var out := "HTTP/1.1 %d %s\r\n" % [status, reason]
	for key in headers:
		out += "%s: %s\r\n" % [key, headers[key]]
	if body_bytes.is_empty():
		body_bytes = body.to_utf8_buffer()
	out += "Content-Length: %d\r\n" % body_bytes.size()
	out += "Connection: close\r\n\r\n"
	stream.put_data(out.to_utf8_buffer() + body_bytes)
	stream.disconnect_from_host()

## 开启一条 SSE 长流: 只写响应头且**不**关闭连接, 之后由 _poll_stream 发帧维持。
func begin_stream(stream: StreamPeerTCP, headers: Dictionary) -> bool:
	var live := 0
	for k in _conns:
		if k.get("_stream", false):
			live += 1
	if live >= MAX_STREAMS:
		return false
	for c in _conns:
		if c.get("stream", null) != stream:
			continue
		if stream == null or stream.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			return false
		var out := "HTTP/1.1 200 OK\r\n"
		for key in headers:
			# 流式响应自己声明 Content-Type/Cache-Control: 调用方传进来的是 JSON 那套, 会撞成两个头。
			if str(key).to_lower() == "content-type" or str(key).to_lower() == "cache-control":
				continue
			out += "%s: %s\r\n" % [key, headers[key]]
		out += "Content-Type: text/event-stream\r\n"
		out += "Cache-Control: no-cache\r\n"
		# 关掉反向代理的响应缓冲, 否则事件会被攒着不发(规范 SHOULD)。
		out += "X-Accel-Buffering: no\r\n"
		out += "Transfer-Encoding: chunked\r\n"
		out += "Connection: keep-alive\r\n\r\n"
		if stream.put_data(out.to_utf8_buffer()) != OK:
			return false
		# 开流即发一个注释帧, 让客户端解析器立刻见到第一个字节, 不用干等首个保活周期。
		if not _stream_write(stream, ": open\n\n"):
			return false
		c["_stream"] = true
		c["_stream_tick"] = Time.get_ticks_msec()
		c["_stream_sent"] = 0
		return true
	return false

## 往长流写一个 SSE 事件(或注释帧)。
func send_event(stream: StreamPeerTCP, text: String) -> bool:
	if stream == null or stream.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		return false
	return _stream_write(stream, text)

## 维持一条已开启的长流: 按间隔发注释帧(SSE 里以 ":" 开头的行是注释, 客户端会忽略)。
func _poll_stream(c: Dictionary, now: int) -> bool:
	var stream: StreamPeerTCP = c.stream
	# 流不承载请求, 但仍要把客户端可能发来的字节读走: 堆在接收缓冲里不读会让
	var avail := stream.get_available_bytes()
	if avail > 0:
		var chunk := stream.get_data(avail)
		if TRACE_WIRE and chunk[0] == OK:
			LogTool.log("MCP", "[wire] !! 长流上又收到 %d 字节: %s" % [avail, _trace_bytes(chunk[1])])
	var elapsed := now - int(c.get("_stream_tick", now))
	if elapsed >= STREAM_MAX_LIFETIME_MS:
		_stream_write(stream, ": bye\n\n")
		_stream_end(stream)
		return true
	if elapsed - int(c.get("_stream_sent", 0)) >= STREAM_KEEPALIVE_MS:
		if not _stream_write(stream, ": keepalive\n\n"):
			return true
		c["_stream_sent"] = elapsed
	return false

## 往长流写一段数据, 按 chunked 传输编码加帧: "<十六进制长度>\r\n<数据>\r\n"。
func _stream_write(stream: StreamPeerTCP, text: String) -> bool:
	var body := text.to_utf8_buffer()
	stream.put_data(("%x\r\n" % body.size()).to_utf8_buffer() + body + "\r\n".to_utf8_buffer())
	return stream.get_status() == StreamPeerTCP.STATUS_CONNECTED

## 结束 chunked 响应体: 补一个长度为 0 的终止块, 客户端才认为这条流是正常收尾。
func _stream_end(stream: StreamPeerTCP) -> void:
	stream.put_data("0\r\n\r\n".to_utf8_buffer())

func _send_simple(stream: StreamPeerTCP, status: int, headers: Dictionary, msg: String) -> void:
	send_response(stream, status, headers, msg)

func _status_reason(code: int) -> String:
	match code:
		200: return "OK"
		202: return "Accepted"
		204: return "No Content"
		400: return "Bad Request"
		404: return "Not Found"
		405: return "Method Not Allowed"
		411: return "Length Required"
		413: return "Payload Too Large"
		500: return "Internal Server Error"
	return "Unknown"
