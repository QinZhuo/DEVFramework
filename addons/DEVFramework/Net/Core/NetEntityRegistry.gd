class_name NetEntityRegistry extends RefCounted

## netId <-> 本地 ECS 实体 的双向映射。
##
## 为什么必须要有这一层: ECS 的实体 id 是本地分配顺序决定的(两端各不相同),
## 而 snapshot_diff 又用"组件的 dense 行号"索引 —— 行号更是随时会因为结构变化而重排。
## 直接拿实体 id 上网, 两端永远对不上。netId 只由服务端发放, 全局唯一且稳定。

## 保留 id: 0 表示"无", 65535 表示"通配/全部"
const ID_NONE := 0
const ID_ALL := 0xFFFF

var _to_entity := {}      ## netId -> entity
var _to_net := {}         ## entity -> netId
var _next_id := 1


## 为新实体发放 netId(服务端调用)。返回 0 表示失败。
func allocate(entity: int, forced_id: int = ID_NONE) -> int:
	if entity < 0:
		return ID_NONE
	if _to_net.has(entity):
		return _to_net[entity]
	var nid := forced_id
	if nid == ID_NONE or _to_entity.has(nid):
		nid = _grab_free_id()
		if nid == ID_NONE:
			return ID_NONE
	_to_entity[nid] = entity
	_to_net[entity] = nid
	return nid


## 绑定已知的 netId(客户端收到生成事件时调用)
func bind(net_id: int, entity: int) -> bool:
	if net_id == ID_NONE or entity < 0:
		return false
	if _to_entity.has(net_id) or _to_net.has(entity):
		return false
	_to_entity[net_id] = entity
	_to_net[entity] = net_id
	_next_id = maxi(_next_id, net_id + 1)
	return true


## 解绑(实体销毁时调用)
func release_net(net_id: int) -> void:
	var e = _to_entity.get(net_id, -1)
	if e == -1:
		return
	_to_entity.erase(net_id)
	_to_net.erase(e)


## 解绑(按本地实体)
func release_entity(entity: int) -> void:
	var n = _to_net.get(entity, ID_NONE)
	if n == ID_NONE:
		return
	_to_net.erase(entity)
	_to_entity.erase(n)


func entity_of(net_id: int) -> int:
	return _to_entity.get(net_id, -1)


func net_of(entity: int) -> int:
	return _to_net.get(entity, ID_NONE)


func has_net(net_id: int) -> bool:
	return _to_entity.has(net_id)


func has_entity(entity: int) -> bool:
	return _to_net.has(entity)


func size() -> int:
	return _to_entity.size()


## 当前所有 netId(升序, 保证两端的遍历顺序一致)
func net_ids() -> PackedInt32Array:
	var ids := PackedInt32Array()
	ids.resize(_to_entity.size())
	var i := 0
	for k in _to_entity.keys():
		ids[i] = int(k)
		i += 1
	ids.sort()
	return ids


func clear() -> void:
	_to_entity.clear()
	_to_net.clear()
	_next_id = 1


func _grab_free_id() -> int:
	# 线性探测; 实际规模是几十~几百, 不必用更复杂结构
	while _next_id < ID_ALL:
		var candidate := _next_id
		_next_id += 1
		if not _to_entity.has(candidate):
			return candidate
	return ID_NONE
