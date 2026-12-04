class_name NetLagCompensation extends RefCounted

## 服务器回溯命中判定(lag compensation): 150ms ping 的玩家看到的世界晚 150ms, 他屏幕上干净命中,
## 子弹到服务器时目标早已走开 —— 解法是保留每个角色逐帧位置历史, 收到射击时把目标位置回溯到射手
## 开火那一刻再判定, 判完恢复。
## 必须设上限: 回滚不消除不公平, 只是把延迟代价从射手转给目标, 延迟过高时目标会「已经进掩体还被杀」,
## 比吞子弹更糟 —— 超过阈值就退回纯服务器权威判定, 让高延迟玩家自己承担。

## 每个 netId 的历史: [{tick, pos}]
var _history := {}
## 最多回溯多少 tick(60Hz 下 12 tick = 200ms)
var max_rewind_ticks := 12
## 超过这个 RTT 就完全不回溯(毫秒)
var max_rewind_rtt_ms := 300
## 单实体保留的历史长度
var history_size := 64


## 每个 tick 记录一次所有实体的位置
func record(tick: int, positions: Dictionary) -> void:
	for nid in positions:
		var key := int(nid)
		if not _history.has(key):
			_history[key] = []
		var arr: Array = _history[key]
		arr.append({tick = tick, pos = positions[nid]})
		if arr.size() > history_size:
			arr.pop_front()


## 取某实体在指定 tick 的位置(线性插值到精确 tick; 找不到返回 null)
func get_position_at(net_id: int, tick: int) -> Variant:
	var arr: Array = _history.get(net_id, [])
	if arr.is_empty():
		return null
	if tick <= int(arr[0]["tick"]):
		return arr[0]["pos"]
	if tick >= int(arr[-1]["tick"]):
		return arr[-1]["pos"]
	for i in arr.size() - 1:
		var a: Dictionary = arr[i]
		var b: Dictionary = arr[i + 1]
		if int(a["tick"]) <= tick and int(b["tick"]) >= tick:
			var span := float(int(b["tick"]) - int(a["tick"]))
			if span <= 0.0:
				return a["pos"]
			var alpha := float(tick - int(a["tick"])) / span
			return (a["pos"] as Vector2).lerp(b["pos"], alpha)
	return arr[-1]["pos"]


## 计算某客户端「应该回溯到哪个 tick」; 返回 -1 表示不该回溯(延迟过高)。
## ⚠ 必须把**客户端自己的插值延迟**算进去: 客户端看到的目标位置滞后 rtt/2 + 插值缓冲, 只按 rtt/2
## 回溯会让命中点落在玩家准星前方 —— 表现为「明明打中了却没伤害」。
## [param interp_delay_ticks] 应与 NetClient.interp_delay_ticks 一致。
func rewind_tick_for(client_rtt_ms: int, server_tick: int, interp_delay_ticks := 0) -> int:
	if client_rtt_ms < 0:
		return server_tick
	if client_rtt_ms > max_rewind_rtt_ms:
		return -1
	# 单程延迟对应的 tick 数 + 客户端插值缓冲
	var half := float(client_rtt_ms) * 0.5 / 1000.0
	var rtt_ticks := int(round(half * float(NetProtocol.TICK_RATE)))
	var total := rtt_ticks + maxi(0, interp_delay_ticks)
	return maxi(server_tick - mini(total, max_rewind_ticks), server_tick - max_rewind_ticks)


## 在回溯后的世界状态上做命中判定, 返回命中的 netId 列表(按距离排序)。
## [param shots] 形如 [{origin: Vector2, dir: Vector2, radius: float}]
## [param target_radii] 可选 {netId: 半径}: 不同体积的目标(玩家/小怪/拾取物)必须分别给, 统一半径会大目标漏判、小目标误判。
func resolve_hits(targets: Array, shots: Array, at_tick: int, target_radii := {}) -> Array:
	var hits: Array = []
	for shot in shots:
		var origin: Vector2 = shot.get("origin", Vector2.ZERO)
		var dir: Vector2 = (shot.get("dir", Vector2.RIGHT) as Vector2).normalized()
		var radius: float = float(shot.get("radius", 8.0))
		var best_id := 0
		var best_dist := INF
		for nid in targets:
			var pos = get_position_at(int(nid), at_tick)
			if pos == null:
				continue
			# 命中条件是"最近距离 <= 子弹半径 + 目标半径"
			var reach := radius + float(target_radii.get(int(nid), 0.0))
			var rel: Vector2 = (pos as Vector2) - origin
			var along: float = rel.dot(dir)
			if along < 0.0:
				continue
			var perp: float = absf(rel.cross(dir))
			if perp <= reach and along < best_dist:
				best_dist = along
				best_id = int(nid)
		if best_id != 0:
			hits.append({net_id = best_id, distance = best_dist})
	return hits


func clear() -> void:
	_history.clear()


func get_history_size() -> int:
	var total := 0
	for k in _history:
		total += (_history[k] as Array).size()
	return total
