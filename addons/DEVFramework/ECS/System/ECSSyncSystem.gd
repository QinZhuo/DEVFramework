class_name ECSSyncSystem
extends ECSSystem

## 批量把 ECS 字段同步到 Godot 节点属性: NodeLink 只存实体↔节点关联, **同步哪些字段由
## add_field_rule 注册的规则决定**(位置也是规则, 如 pos → position)。

## 未设置时默认取当前场景根。
var scene_root: Node = null

## false 时跳过全部同步(纯数值逻辑)。
var render_enabled := true

## 服务器直连(默认 false): true 时 position/transform 等直接写渲染服务端。
## ⚠ 只改渲染, 节点属性不更新 ⇒ 依赖节点 transform 的碰撞与拾取会失准。
var server_direct := false

## NodeLink 行号 -> Node(数组索引 O(1)), 行集变化时重建。
var _nl_nodes: Array = []
## 必须存行集而不是只比 size: "销毁 N 个又创建 N 个"数量不变但实体全换, 会指向旧对象。
var _nl_rows := PackedInt32Array()
## 免每帧 get_column 复制上万条路径。
var _nl_paths: PackedStringArray = []

var _rule_items: Array = []

## 对齐行号缓存按"全局结构版本 + 该组件版本"双判: NodeLink 行集不变也可能有组件增删,
## 只比行集会把旧行号对到新节点上。
var _aligned_cache := {}


func add_field_rule(comp, field: StringName, node_prop: StringName) -> void:
	for item in _rule_items:
		if item.comp == comp:
			item.fields.append(field)
			item.props.append(node_prop)
			return
	var new_item := {
		"comp": comp,
		"fields": PackedStringArray([field]),
		"props": PackedStringArray([node_prop]),
	}
	_rule_items.append(new_item)


func required_components() -> Array[Script]:
	return [NodeLink]

## 访问场景树 ⇒ 必须主线程串行。
func can_run_parallel() -> bool:
	return false


func _run(ctx: ECSSystemContext, _delta: float) -> void:
	if not render_enabled:
		return
	var w := ctx.world
	if w == null or _rule_items.is_empty():
		return
	if server_direct != w.native().get_sync_direct():
		w.native().set_sync_direct(server_direct)
	if scene_root == null:
		var tree := Engine.get_main_loop() as SceneTree
		scene_root = tree.current_scene if tree else null
	if scene_root == null:
		return

	var rows: PackedInt32Array = w.query_rows(NodeLink, [], [])
	if rows.is_empty():
		return

	if _nl_rows != rows:
		_nl_rows = rows
		_aligned_cache.clear()
		_nl_paths = w.get_column(NodeLink, &"node_path")
		var max_row := -1
		for e in rows:
			max_row = maxi(max_row, int(e))
		_nl_nodes.resize(max_row + 1)
		for e in rows:
			_nl_nodes[e] = scene_root.get_node_or_null(_nl_paths[e])

	for item in _rule_items:
		var comp = item.comp
		var fields: PackedStringArray = item.fields
		var props: PackedStringArray = item.props
		# aligned[0]=NodeLink 行号, aligned[1]=comp 行号(同一 k 索引)。
		var sv := w.struct_version()
		var cv := w.comp_version(comp)
		var entry: Variant = _aligned_cache.get(comp)
		if entry == null or entry.struct_v != sv or entry.comp_v != cv:
			entry = {"result": w.query_aligned(NodeLink, [comp]), "struct_v": sv, "comp_v": cv}
			_aligned_cache[comp] = entry
		var aligned: Variant = entry.result
		if aligned.size() < 2:
			continue
		var nl_rows_a: PackedInt32Array = aligned[0]
		var comp_rows_a: PackedInt32Array = aligned[1]
		# 缓存意外过期时宁可本帧跳过, 也不越界写节点。
		if not nl_rows_a.is_empty() and int(nl_rows_a[nl_rows_a.size() - 1]) >= _nl_nodes.size():
			_aligned_cache.clear()
			continue
		# 内层循环下沉到原生库: 读列 + 写节点属性。
		w.native().call(&"sync_fields", nl_rows_a, comp_rows_a, _nl_nodes,
				w.component_name(item.comp), fields, props)
