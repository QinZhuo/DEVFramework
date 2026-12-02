extends RefCounted

## 小游戏的核心规则(纯逻辑, 不依赖网络也不依赖渲染)。
##
## 独立出来是为了让"游戏逻辑"和"网络同步"能分开被测 ——
## 服务端权威跑一份, 客户端预测跑一份, 两边用同一个规则。
##
## 规则: 俯视角射击
##   · 玩家移动、可冲刺, 一直朝瞄准方向开火
##   · 子弹飞行、超时消失、命中造成伤害
##   · 敌人定期从边缘刷出、追踪玩家、被击杀后计分
##   · 地图上随机刷治疗包, 拾取回血
##
## 这几样恰好覆盖了网络同步最容易翻车的场景:
##   高频生成/销毁(子弹) —— 差分漏实体就会留下幽灵
##   可靠事件(击杀/得分) —— 丢一次玩家就不知道发生了什么
##   预测与纠偏(移动)    —— 手感的关键
##   回溯命中(射击)      —— 高延迟下的公平性

const ARENA := Rect2(0, 0, 1280, 720)

## 逻辑步长(60Hz)。服务端权威与客户端预测必须用同一个值, 否则两端算出不同结果。
const TICK := 1.0 / 60.0

## 玩家
const PLAYER_RADIUS := 16.0
const PLAYER_SPEED := 260.0
const PLAYER_SPRINT := 1.7
const PLAYER_MAX_HP := 100
const PLAYER_FIRE_COOLDOWN := 0.16

## 子弹
const BULLET_SPEED := 720.0
const BULLET_RADIUS := 4.0
const BULLET_LIFETIME := 1.0
const BULLET_DAMAGE := 12

## 敌人
const ENEMY_RADIUS := 18.0
const ENEMY_SPEED := 90.0
const ENEMY_HP := 36
const ENEMY_SPAWN_INTERVAL := 2.0
const ENEMY_MAX := 12
const ENEMY_TOUCH_DAMAGE := 8

## 治疗包
const PICKUP_RADIUS := 12.0
const PICKUP_HEAL := 25
const PICKUP_INTERVAL := 6.0
const PICKUP_MAX := 4

## 实体种类(存在 entity 字典的 kind 字段里, 表现层据此选颜色)
const KIND_PLAYER := 1
const KIND_BULLET := 2
const KIND_ENEMY := 3
const KIND_PICKUP := 4


## 一个纯粹的游戏世界。所有状态都是可序列化的基本类型。
class State:
	## net_id -> {kind, pos, vel, hp, owner, ttl, aim}
	var entities := {}
	## 玩家: net_id -> {player_id, score, cooldown}
	var players := {}
	var next_net := 1
	var rng := RandomNumberGenerator.new()
	var enemy_timer := 0.0
	var pickup_timer := 0.0
	## 本帧产生的"业务事件"(击杀/拾取/受伤), 由上层取走
	var events: Array = []

	func clone() -> State:
		var s := State.new()
		for k in entities:
			s.entities[k] = (entities[k] as Dictionary).duplicate()
		for k in players:
			s.players[k] = (players[k] as Dictionary).duplicate()
		s.next_net = next_net
		s.rng.seed = rng.seed
		s.rng.state = rng.state
		s.enemy_timer = enemy_timer
		s.pickup_timer = pickup_timer
		return s


static func new_state(seed_value: int = 0) -> State:
	var s := State.new()
	s.rng.seed = hash(seed_value)
	return s


static func alloc_net(s: State) -> int:
	var nid := s.next_net
	s.next_net += 1
	return nid


## 加入一个玩家
static func add_player(s: State, player_id: int) -> int:
	var nid := alloc_net(s)
	var angle := float(player_id) * 1.1
	var p := Vector2(ARENA.size.x * 0.5, ARENA.size.y * 0.5) \
		+ Vector2(cos(angle), sin(angle)) * 180.0
	s.entities[nid] = {
		kind = KIND_PLAYER,
		pos = p,
		vel = Vector2.ZERO,
		hp = PLAYER_MAX_HP,
		owner = player_id,
		ttl = -1.0,
		aim = angle,
	}
	s.players[nid] = {player_id = player_id, score = 0, cooldown = 0.0}
	return nid


## 推进一个 tick。这是**唯一的**状态演化入口, 服务端和客户端预测都调它。
## [param input] 该玩家本帧的输入位图
static func step_player(s: State, net_id: int, input: int, dt: float) -> void:
	if not s.entities.has(net_id):
		return
	var e: Dictionary = s.entities[net_id]
	if int(e["kind"]) != KIND_PLAYER:
		return
	var pl: Dictionary = s.players.get(net_id, {})
	pl["cooldown"] = maxf(0.0, float(pl.get("cooldown", 0.0)) - dt)

	# 移动
	var axis := NetProtocol.input_to_axis(input)
	var speed := PLAYER_SPEED * (PLAYER_SPRINT if (input & NetProtocol.INPUT_SPRINT) != 0 else 1.0)
	var pos: Vector2 = e["pos"] + axis * speed * dt
	e["pos"] = clamp_to_arena(pos, PLAYER_RADIUS)
	e["vel"] = axis * speed
	# 瞄准方向来自输入的角度量化
	e["aim"] = NetProtocol.decode_angle((input >> NetProtocol.INPUT_AIM_SHIFT) & NetProtocol.INPUT_AIM_MASK)

	# 开火
	if (input & NetProtocol.INPUT_ACTION) != 0 and float(pl.get("cooldown", 0.0)) <= 0.0:
		pl["cooldown"] = PLAYER_FIRE_COOLDOWN
		fire(s, net_id, e)


static func fire(s: State, owner_net: int, owner: Dictionary) -> void:
	var aim := float(owner.get("aim", 0.0))
	var dir := Vector2(cos(aim), sin(aim))
	var nid := alloc_net(s)
	s.entities[nid] = {
		kind = KIND_BULLET,
		pos = (owner["pos"] as Vector2) + dir * (PLAYER_RADIUS + 4.0),
		vel = dir * BULLET_SPEED,
		hp = 1,
		owner = owner_net,
		ttl = BULLET_LIFETIME,
		aim = aim,
	}


## 推进整个世界(子弹、敌人、拾取物、碰撞)。服务端每 tick 调一次。
static func step_world(s: State, dt: float) -> void:
	_advance_projectiles(s, dt)
	_spawn_waves(s, dt)
	_resolve_collisions(s)


static func _advance_projectiles(s: State, dt: float) -> void:
	var dead: Array = []
	for nid in s.entities:
		var e: Dictionary = s.entities[nid]
		var kind := int(e["kind"])
		if kind == KIND_BULLET:
			e["pos"] = (e["pos"] as Vector2) + (e["vel"] as Vector2) * dt
			e["ttl"] = float(e["ttl"]) - dt
			if float(e["ttl"]) <= 0.0 or not ARENA.has_point(e["pos"]):
				dead.append(nid)
		elif kind == KIND_ENEMY:
			# 敌人朝最近的玩家移动
			var target: Variant = _nearest_player(s, e["pos"])
			if target != null:
				var tpos: Vector2 = (target as Dictionary)["pos"]
				var dir := (tpos - (e["pos"] as Vector2)).normalized()
				e["vel"] = dir * ENEMY_SPEED
				e["pos"] = clamp_to_arena(
					(e["pos"] as Vector2) + (e["vel"] as Vector2) * dt, ENEMY_RADIUS)
	for nid in dead:
		s.entities.erase(nid)


static func _spawn_waves(s: State, dt: float) -> void:
	s.enemy_timer -= dt
	if s.enemy_timer <= 0.0:
		s.enemy_timer = ENEMY_SPAWN_INTERVAL
		if _count_kind(s, KIND_ENEMY) < ENEMY_MAX:
			_spawn_enemy(s)

	s.pickup_timer -= dt
	if s.pickup_timer <= 0.0:
		s.pickup_timer = PICKUP_INTERVAL
		if _count_kind(s, KIND_PICKUP) < PICKUP_MAX:
			_spawn_pickup(s)


static func _spawn_enemy(s: State) -> void:
	var nid := alloc_net(s)
	# 从边缘随机刷
	var edge := s.rng.randi_range(0, 3)
	var pos: Vector2
	match edge:
		0: pos = Vector2(s.rng.randf_range(0, ARENA.size.x), 40.0)
		1: pos = Vector2(s.rng.randf_range(0, ARENA.size.x), ARENA.size.y - 40.0)
		2: pos = Vector2(40.0, s.rng.randf_range(0, ARENA.size.y))
		_: pos = Vector2(ARENA.size.x - 40.0, s.rng.randf_range(0, ARENA.size.y))
	s.entities[nid] = {
		kind = KIND_ENEMY,
		pos = pos,
		vel = Vector2.ZERO,
		hp = ENEMY_HP,
		owner = 0,
		ttl = -1.0,
		aim = 0.0,
	}


static func _spawn_pickup(s: State) -> void:
	var nid := alloc_net(s)
	var pos := Vector2(
		s.rng.randf_range(100.0, ARENA.size.x - 100.0),
		s.rng.randf_range(100.0, ARENA.size.y - 100.0))
	s.entities[nid] = {
		kind = KIND_PICKUP,
		pos = pos,
		vel = Vector2.ZERO,
		hp = 1,
		owner = 0,
		ttl = -1.0,
		aim = 0.0,
	}


static func _resolve_collisions(s: State) -> void:
	var dead: Array = []
	var players_by_net := {}
	for nid in s.entities:
		if int((s.entities[nid] as Dictionary)["kind"]) == KIND_PLAYER:
			players_by_net[nid] = s.entities[nid]

	for nid in s.entities.keys():
		var e: Dictionary = s.entities[nid]
		var kind := int(e["kind"])
		if kind == KIND_BULLET:
			# 用**线段扫掠**而不是点判定: 子弹一帧移动 12+ 像素, 比敌人半径还大,
			# 点距离判定会让子弹直接穿过敌人(tunneling)。
			var from: Vector2 = (e["pos"] as Vector2) - (e["vel"] as Vector2) * NetProtocol.TICK_DELTA
			var to: Vector2 = e["pos"]
			var hit := _first_enemy_on_segment(s, from, to, BULLET_RADIUS + ENEMY_RADIUS)
			if hit != 0:
				var enemy: Dictionary = s.entities[hit]
				enemy["hp"] = int(enemy["hp"]) - BULLET_DAMAGE
				dead.append(nid)
				if int(enemy["hp"]) <= 0:
					if not dead.has(hit):
						dead.append(hit)
					var killer := int(e.get("owner", 0))
					if s.players.has(killer):
						s.players[killer]["score"] = int(s.players[killer]["score"]) + 1
					s.events.append({type = "kill", net_id = hit, by = killer})
		elif kind == KIND_ENEMY:
			for pnet in players_by_net:
				var p: Dictionary = players_by_net[pnet]
				var d: float = (p["pos"] as Vector2).distance_to(e["pos"])
				if d < ENEMY_RADIUS + PLAYER_RADIUS:
					p["hp"] = maxi(0, int(p["hp"]) - ENEMY_TOUCH_DAMAGE)
					s.events.append({type = "hurt", net_id = int(pnet), amount = ENEMY_TOUCH_DAMAGE})
					break
		elif kind == KIND_PICKUP:
			for pnet in players_by_net:
				var p2: Dictionary = players_by_net[pnet]
				if (p2["pos"] as Vector2).distance_to(e["pos"]) < PICKUP_RADIUS + PLAYER_RADIUS:
					p2["hp"] = mini(PLAYER_MAX_HP, int(p2["hp"]) + PICKUP_HEAL)
					dead.append(nid)
					s.events.append({type = "heal", net_id = int(pnet), amount = PICKUP_HEAL})
					break

	for nid in dead:
		s.entities.erase(nid)


static func _nearest_player(s: State, from: Vector2):
	var best = null
	var best_d := INF
	for nid in s.entities:
		var e: Dictionary = s.entities[nid]
		if int(e["kind"]) != KIND_PLAYER:
			continue
		var d: float = (e["pos"] as Vector2).distance_to(from)
		if d < best_d:
			best_d = d
			best = e
	return best


static func _first_enemy_in_range(s: State, pos: Vector2, radius: float) -> int:
	for nid in s.entities:
		var e: Dictionary = s.entities[nid]
		if int(e["kind"]) != KIND_ENEMY:
			continue
		if (e["pos"] as Vector2).distance_to(pos) <= radius:
			return int(nid)
	return 0


## 线段扫掠命中: 找首个与线段 [from, to] 距离 <= radius 的敌人。
## 子弹速度快时必须这样做, 否则一帧跳过整个敌人。
static func _first_enemy_on_segment(s: State, from: Vector2, to: Vector2, radius: float) -> int:
	var best := 0
	var best_t := INF
	var seg := to - from
	var seg_len_sq := seg.length_squared()
	for nid in s.entities:
		var e: Dictionary = s.entities[nid]
		if int(e["kind"]) != KIND_ENEMY:
			continue
		var c: Vector2 = e["pos"]
		# 点到线段的最近点参数 t
		var t := 0.0
		if seg_len_sq > 0.0001:
			t = clampf((c - from).dot(seg) / seg_len_sq, 0.0, 1.0)
		var closest := from + seg * t
		if closest.distance_to(c) <= radius and t < best_t:
			best_t = t
			best = int(nid)
	return best


## 点到线段的距离与参数(公开给测试用)
static func segment_hit(a: Vector2, b: Vector2, center: Vector2, radius: float) -> bool:
	var seg := b - a
	var seg_len_sq := seg.length_squared()
	var t := 0.0
	if seg_len_sq > 0.0001:
		t = clampf((center - a).dot(seg) / seg_len_sq, 0.0, 1.0)
	return (a + seg * t).distance_to(center) <= radius


static func _count_kind(s: State, kind: int) -> int:
	var n := 0
	for nid in s.entities:
		if int((s.entities[nid] as Dictionary)["kind"]) == kind:
			n += 1
	return n


static func clamp_to_arena(p: Vector2, radius: float) -> Vector2:
	return Vector2(
		clampf(p.x, radius, ARENA.size.x - radius),
		clampf(p.y, radius, ARENA.size.y - radius))


## 导出成网络快照格式: {net_id: {comp: {field: value}}}
static func to_snapshot(s: State) -> Dictionary:
	var out := {}
	for nid in s.entities:
		var e: Dictionary = s.entities[nid]
		out[int(nid)] = {
			&"ECSDemoMoveComponent": {
				&"pos": e["pos"],
				&"vel": e["vel"],
			},
			&"CombatState": {
				&"kind": int(e["kind"]),
				&"hp": int(e["hp"]),
				&"owner": int(e["owner"]),
				&"ttl": float(e["ttl"]),
				&"aim": float(e["aim"]),
			},
		}
	return out


## 统计(测试断言用)
static func stats(s: State) -> Dictionary:
	var kind_counts := {}
	for nid in s.entities:
		var k := int((s.entities[nid] as Dictionary)["kind"])
		kind_counts[k] = int(kind_counts.get(k, 0)) + 1
	var scores := {}
	for nid in s.players:
		scores[int(nid)] = int(s.players[nid]["score"])
	return {counts = kind_counts, scores = scores, total = s.entities.size()}
