class_name NetHub extends RefCounted

## 回环网络的中枢: 把多个 LoopbackTransport 连起来, 并可模拟真实网络的坏行为。
##
## 有了丢包/延迟/抖动模拟, "预测与和解是否真的收敛"就能在单测里被证明,
## 而不是靠人肉开两台机器、祈祷网络刚好差到能复现。

## net_id -> LoopbackTransport
var _nodes := {}
var _next_net_id := 1
## 服务端视角: peer_id -> net_id(由 bind_peer 建立)
var _peer_to_net := {}
## net_id -> 该节点在服务端的 peer_id
var _net_to_peer := {}
## 服务端节点的 net_id
var server_net_id := 0

## 网络模拟参数(双向对称)
var latency_ms: int = 0
var jitter_ms: int = 0
var loss_rate: float = 0.0     ## 只丢不可靠包; 可靠包不模拟丢(否则语义就不叫可靠)
var enabled := true

var _pending: Array = []
var _clock_ms: float = 0.0

var sent_packets := 0
var delivered_packets := 0
var dropped_packets := 0


## 注册一个节点, 返回它的 net_id
func register(t: LoopbackTransport) -> int:
	var id := _next_net_id
	_next_net_id += 1
	_nodes[id] = t
	t.attach_hub(self, id)
	return id


func unregister(net_id: int) -> void:
	_nodes.erase(net_id)


## 声明"服务端节点"
func set_server(net_id: int) -> void:
	server_net_id = net_id


## 建立 peer_id <-> 节点 的双向映射(client_net_id 是客户端的节点)
func bind_peer(peer_id: int, client_net_id: int) -> void:
	_peer_to_net[peer_id] = client_net_id
	_net_to_peer[client_net_id] = peer_id


func unbind_peer(peer_id: int) -> void:
	var net_id: int = _peer_to_net.get(peer_id, 0)
	if net_id != 0:
		_peer_to_net.erase(peer_id)
		_net_to_peer.erase(net_id)


## 由 LoopbackTransport.send 调用
func route(from_net_id: int, target_peer: int, data: PackedByteArray,
		_channel: int, reliable: bool) -> int:
	if not enabled:
		return ERR_UNAVAILABLE
	sent_packets += 1

	var target_net := _resolve_target(from_net_id, target_peer)
	if target_net == 0:
		return ERR_UNAVAILABLE

	if not reliable and loss_rate > 0.0 and randf() < loss_rate:
		dropped_packets += 1
		return OK

	_enqueue(target_net, _source_peer_of(from_net_id), data)
	return OK


## 是否由服务端发往客户端
func _resolve_target(from_net_id: int, target_peer: int) -> int:
	if from_net_id == server_net_id:
		# 服务端 -> 某客户端
		return int(_peer_to_net.get(target_peer, 0))
	# 客户端 -> 服务端(客户端只会发给 peer 1)
	if target_peer == 1:
		return server_net_id
	return 0


## 接收方看到的"发包者 peer_id"
func _source_peer_of(from_net_id: int) -> int:
	if from_net_id == server_net_id:
		return 1
	return int(_net_to_peer.get(from_net_id, 0))


## 直接把包投给某个节点(建连/握手用)
func deliver_direct(target_net_id: int, from_peer: int, data: PackedByteArray) -> void:
	_enqueue(target_net_id, from_peer, data)


## 推进时间, 投递到期的包
func advance(delta_ms: float) -> void:
	_clock_ms += delta_ms
	if _pending.is_empty():
		return
	var due: Array = []
	var keep: Array = []
	for item in _pending:
		if float(item["due_ms"]) <= _clock_ms:
			due.append(item)
		else:
			keep.append(item)
	_pending = keep
	for item in due:
		var node: LoopbackTransport = _nodes.get(int(item["target_net_id"]), null)
		if node != null:
			node.deliver(int(item["from_peer"]), item["data"])
			delivered_packets += 1


## 一帧: 推进时间让包投递
func step_frame(delta_ms: float = 16.0) -> void:
	advance(delta_ms)


func get_simulated_latency_ms() -> int:
	return latency_ms


func reset_stats() -> void:
	sent_packets = 0
	delivered_packets = 0
	dropped_packets = 0
	_pending.clear()
	_clock_ms = 0.0


func node_count() -> int:
	return _nodes.size()


func _enqueue(target_net_id: int, from_peer: int, data: PackedByteArray) -> void:
	var delay := float(latency_ms)
	if jitter_ms > 0:
		delay += randf_range(-float(jitter_ms), float(jitter_ms))
	delay = maxf(0.0, delay)
	_pending.append({
		due_ms = _clock_ms + delay,
		target_net_id = target_net_id,
		from_peer = from_peer,
		data = data,
	})
