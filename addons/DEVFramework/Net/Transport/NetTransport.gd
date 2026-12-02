class_name NetTransport extends RefCounted

## 传输层抽象: 只负责"把字节送到某个 peer", 不理解游戏。
##
## 有了这一层, 换传输(ENet/Steam/回环)不需要动任何同步逻辑 ——
## 这正是"局域网和 Steam 共用同一套游戏代码"的前提。
##
## 实现约定:
##   · 非阻塞: poll() 每次只取出已到达的包, 不等待;
##   · 通道语义由实现映射(ENet 用多通道, Steam 用 send flags);
##   · peer_id 必须两端一致: 服务端给每个客户端分配一个正的 id。

## 有包到达
signal packet_received(peer_id: int, data: PackedByteArray)
## 新 peer 完成握手/连接
signal peer_connected(peer_id: int)
## peer 断开
signal peer_disconnected(peer_id: int)


## 服务端: 开始监听。返回 OK 或错误码。
func listen(_port: int, _max_peers: int) -> int:
	return ERR_UNAVAILABLE


## 客户端: 连接到服务端。
func connect_to(_address: String, _port: int) -> int:
	return ERR_UNAVAILABLE


## 发送数据。[param mode] 见 NetProtocol.CHANNEL_*
func send(_peer_id: int, _data: PackedByteArray, _channel: int, _reliable: bool) -> int:
	return ERR_UNAVAILABLE


## 广播给所有已连接 peer
func broadcast(_data: PackedByteArray, _channel: int, _reliable: bool) -> void:
	pass


## 驱动收发(每帧调用)
func poll() -> void:
	pass


## 主动断开某个 peer(服务端踢人/客户端退出)
func disconnect_peer(_peer_id: int) -> void:
	pass


## 关闭整个传输
func close() -> void:
	pass


## 本端 id(服务端为 1)
func get_local_id() -> int:
	return 0


## 是否作为服务端
func is_server() -> bool:
	return false


## 当前已连接的 peer id 列表
func get_peers() -> PackedInt32Array:
	return PackedInt32Array()


## 连接状态(见 MultiplayerPeer.ConnectionStatus)
func get_status() -> int:
	return MultiplayerPeer.CONNECTION_DISCONNECTED


## 往返延迟(毫秒); 不知道时返回 -1
func get_rtt_ms(_peer_id: int) -> int:
	return -1
