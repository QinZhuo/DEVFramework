extends TestCase

## 池 × 引擎生命周期契约：复用 = 重新出生（编辑器进程即可跑）。
##
## 池不再广播任何自定义钩子，只做两件事：
##   归还 → 换到**树外**的空闲容器（引擎因此触发 _exit_tree）+ request_ready()；
##   取出 → 交给业务方 add_child，引擎因此重跑 _enter_tree / _ready。
## 于是"复用"与"新建"共用同一条初始化路径：视图的出生代码就是它的复位代码。
##
## 这套契约取代了旧的 on_pool_return / on_pool_get 广播协议与 TweenAnimation.rewind()：
## rewind 按补间的 from_value 写属性，对入场动画（scale 0.001 → 1）等于把视图永久缩成一个点，
## 而池并没有"干净态"的知识，猜错一次就是整片物品不可见。

const KEY := "test_pool_lifecycle"


## 假视图：把复位写在 _ready 里 —— 这正是契约期望视图做的事
class Probe extends Node3D:
	var enters := 0
	var exits := 0
	var readys := 0
	## 出生时把缩放摆回干净态（模拟视图的初始化代码）
	var born_scale := 1.0

	func _enter_tree() -> void:
		enters += 1

	func _exit_tree() -> void:
		exits += 1

	func _ready() -> void:
		readys += 1
		scale = Vector3.ONE * born_scale


var _nodes: Array[Node] = []
var _host: Node3D


func cleanup() -> void:
	for n in _nodes:
		if is_instance_valid(n) and not n.is_queued_for_deletion():
			n.free()
	_nodes.clear()
	if is_instance_valid(_host):
		_host.queue_free()
	_host = null


func _tree() -> SceneTree:
	return Engine.get_main_loop() as SceneTree


func _host_node() -> Node3D:
	if _host == null or not is_instance_valid(_host):
		_host = Node3D.new()
		_tree().root.add_child(_host)
	return _host


## 独立池：idle_parent 用测试自己的**树外**节点，不碰 PoolTool 的常驻容器
func _new_pool() -> Pool:
	var idle := Node.new()
	_nodes.append(idle)
	var pool := Pool.new()
	pool.idle_parent = idle
	pool.factory = func() -> Node:
		var probe := Probe.new()
		_nodes.append(probe)
		return probe
	return pool


func test_return_takes_instance_out_of_tree() -> void:
	var pool := _new_pool()
	var probe := pool.pool_get() as Probe
	_host_node().add_child(probe)
	assert_true(probe.is_inside_tree(), "在用实例应在场景树里")
	assert_eq(probe.readys, 1, "首次入树 _ready 应跑一次")
	assert_eq(probe.exits, 0, "首次入树不该有 _exit_tree")

	pool.pool_return(probe)
	assert_false(probe.is_inside_tree(), "归还必须让实例出树 —— 这是 _exit_tree 能触发的唯一条件")
	assert_eq(probe.exits, 1, "归还应触发一次 _exit_tree")
	assert_true(probe.get_parent() != null, "仍应有父节点（空闲容器），不是被 remove_child 抛弃")
	assert_false(probe.get_parent().is_inside_tree(), "空闲容器本身必须不在场景树里")


func test_reuse_reruns_ready_and_resets_state() -> void:
	var pool := _new_pool()
	var host := _host_node()
	var probe := pool.pool_get() as Probe
	host.add_child(probe)

	## 运行期被改脏：等价于入场动画把 scale 留在 from_value(0.001)
	probe.scale = Vector3.ONE * 0.001
	pool.pool_return(probe)
	assert_approx(probe.scale, Vector3.ONE * 0.001, "归还本身不替视图改属性（池没有干净态的知识）")

	var again := pool.pool_get() as Probe
	assert_true(again == probe, "应复用同一实例")
	assert_eq(probe.readys, 1, "取出但未入树时 _ready 不该提前跑")

	host.add_child(again)
	assert_eq(probe.readys, 2, "重新入树应重跑 _ready")
	assert_eq(probe.enters, 2, "_enter_tree 同样重跑")
	assert_approx(probe.scale, Vector3.ONE, "出生代码把视图摆回干净态（不再停在 0.001）")


func test_ready_runs_once_per_entry() -> void:
	var pool := _new_pool()
	var host := _host_node()
	var probe := pool.pool_get() as Probe
	host.add_child(probe)

	for i in 3:
		pool.pool_return(probe)
		host.add_child(pool.pool_get())

	assert_eq(probe.readys, 4, "首建 1 次 + 3 次复用各 1 次，不能多也不能少")
	assert_eq(probe.exits, 3, "3 次归还各离树一次")


func test_prewarmed_instance_is_born_on_first_entry() -> void:
	var pool := _new_pool()
	pool.prewarm(2)
	assert_eq(pool.idle_count(), 2, "预热应建出 2 个空闲实例")

	var first := pool.pool_get() as Probe
	assert_false(first.is_inside_tree(), "取出瞬间仍在树外，等调用方 add_child 才出生")
	assert_eq(first.readys, 0, "从未入过树的实例不该已经跑过 _ready")

	_host_node().add_child(first)
	assert_eq(first.readys, 1, "入树时才跑 _ready")


func test_tween_stops_when_it_leaves_the_tree() -> void:
	## 补间只负责"我离开树就停"，不负责把属性写回 from_value。
	## 停不掉的话，池里的实例会在下次复用时继续被旧补间改写。
	var host := _host_node()
	var view := Node3D.new()
	host.add_child(view)
	_nodes.append(view)

	var tween := TweenAnimation.new()
	var prop := TweenProperty.new()
	prop.node = view
	prop.property = ":position"
	prop.from_value = Vector3.ZERO
	prop.final_value = Vector3(5, 0, 0)
	prop.duration = 0.3
	tween.add_child(prop)
	view.add_child(tween)

	tween.play()
	assert_true(tween.cur_tween != null and tween.cur_tween.is_running(), "前置：补间应在播")

	host.remove_child(view)
	assert_true(tween.cur_tween == null, "离开场景树时补间必须停掉")

	tween.free()
