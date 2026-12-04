class_name ECSWorld
extends RefCounted

## ECS 世界 —— 用户主入口, 运行时持有 C++ 核心(ECSCore)。
## 约束: 高频路径必须走原生批量 API —— 逐实体跨语言调用约 2.2µs, 与批量差数百倍。

## 批量运算操作符(传给 batch_apply / batch_apply_where 的 op 参数)。
enum BatchOp {
	ADD_VALUE = 0,
	MULTIPLY_ADD = 1,    # col = col * factor + addend
	SET_VALUE = 2,
}

## 条件比较符(传给 batch_apply_where / batch_count_where 的 conditions.op)。
enum CondOp {
	LESS_THAN = 0,
	LESS_OR_EQUAL = 1,
	GREATER_THAN = 2,
	GREATER_OR_EQUAL = 3,
	EQUAL = 4,
	NOT_EQUAL = 5,
}

## 列间运算: 目标列 OP (源列 * factor + addend); COL_DIV 遇除零跳过该行。
enum ColOp {
	COL_ADD = 0,
	COL_SUB = 1,
	COL_MUL = 2,
	COL_DIV = 3,
	COL_SET = 4,
}

# ---------------- 核心句柄 ----------------
var _core: Object = null

# ---------------- 组件注册表 ----------------
var _component_registered := {}
var _component_names := {}
var _name_cache := {}                    # 含"解析不出"的负缓存, 注册时必须失效
var _components: Array[Script] = []

# ---------------- 系统调度(状态全在 ECSScheduler) ----------------
var _scheduler: ECSScheduler = null

## 关闭后回退纯串行。
var parallel_enabled: bool:
	get:
		return scheduler().parallel_enabled
	set(value):
		scheduler().parallel_enabled = value

## 0=自动。同时改调度器分批宽度与原生线程池 —— 只改前者会名不副实(池子仍按硬件起线程)。
var parallel_threads: int:
	get:
		return scheduler().parallel_threads
	set(value):
		scheduler().parallel_threads = value
		# 原生库缺失时 _core 为 null(见 _init)
		if _core != null:
			_core.set_thread_count(maxi(value, 0))


func scheduler() -> ECSScheduler:
	if _scheduler == null:
		_scheduler = ECSScheduler.new(self)
	return _scheduler
var _cache_mutex := Mutex.new()
var _event_mutex := Mutex.new()
var _cmd_mutex := Mutex.new()
var _struct_mutex := Mutex.new()

# ---------------- 组件生命周期钩子 ----------------
## add/remove 钩子都在变更**之后**触发(立即 API 或命令缓冲 flush 后), 并行系统内不触发。
var _component_hooks := {}
var _entity_destroyed_hooks: Array = []   # Array[Callable], func(entity: int)
var _has_any_component_hooks := false
# 父子关系: ECSParent.target 由本层维护, 反向索引(parent → children)在原生层 hierarchy_* ——
# 上万子节点时 GDScript Dictionary 的分配与线性 erase 太慢。

# ---------------- 变化检测 ----------------
## get_column 返回的共享引用被原地修改时不会经过写 API, 因此不会被标记为脏。
var _frame_count := 0
# ---------------- 调试统计(实体/系统查看器用) ----------------
var _component_by_name := {}
var _component_schemas := {}
var _dirty_comps := {}
var _dirty_mutex := Mutex.new()

# ---------------- 事件队列 ----------------
var _event_queues := {}
var _event_subscribers := {}
## 实体过滤订阅的"原始 handler → 包装 handler"表: 没有它, off_event(原始) 解不掉包装。
var _event_wrappers := {}
var _in_tick := false

# ---------------- 查询缓存(增量失效) ----------------
## 行集缓存上限: 超出按插入序淘汰一半(不是整表清空, 否则查询种类偏多时每帧全量重建)。
const QUERY_CACHE_MAX := 64
var _query_cache := {}
var _comp_versions := {}
var _world_version := 0

func _init(p_use_shared_core: bool = true) -> void:
	if p_use_shared_core:
		_core = ECSNative.get_instance()
	else:
		_core = ClassDB.instantiate(&"ECSCore")
	if _core == null:
		push_error("ECSWorld: ECSCore 原生库不可用! 请确认 res://addons/DEVFramework/Native/devframework.gdextension 已加载(框架强依赖 C++, 无回退)。")
		# 不可用时世界退化为空实现: 结构操作直接返回, tick/cmd_flush 空转(见各处 _core 判空)。
	# prefab 隔离成独立 archetype 不可行: 内部组件按名查不到, get_field/add_component 全失效;
	# 热路径继续走"块内按 prefab 行分段 memcpy"。

## 原生实例(高级用法直接调用)
func native() -> Object:
	return _core

# ============================================================

## 注册组件类。ECSComponent 子类反射全部脚本变量, 普通脚本只收 @export 纯数据变量。重复注册幂等。
func register_component(component_class: Script) -> bool:
	if _component_registered.get(component_class, false):
		return true
	var probe: Variant = ECSNative.instantiate_script(component_class)
	if probe == null:
		return false
	var schema: Dictionary = ECSNative.collect_schema(probe, not probe.has_method("get_schema"))
	var fields: Array = schema.get("fields", [])
	var fnames := PackedStringArray()
	var ftypes := PackedInt32Array()
	var fdefaults: Array = []
	for f in fields:
		fnames.append(f.name)
		ftypes.append(f.type)
		fdefaults.append(f.default)
	var name: StringName = schema.get("name", &"")
	if name == &"":
		return false
	if _core.call(&"register_component", name, fnames, ftypes, fdefaults) < 0:
		return false
	_component_registered[component_class] = true
	_component_names[component_class] = name
	_name_cache.erase(component_class)   # 之前可能是"解析不出"的负缓存, 注册后必须失效
	_component_by_name[name] = component_class
	var sch: Array = []
	for fi in fnames.size():
		sch.append({"name": fnames[fi], "type": ftypes[fi]})
	_component_schemas[name] = sch
	_components.append(component_class)
	var field_desc := PackedStringArray()
	for fi in fnames.size():
		field_desc.append("%s(%s)" % [fnames[fi], type_string(ftypes[fi])])
	LogTool.log("ECS", "注册组件 %s: [%s]" % [name, ", ".join(field_desc)])
	return true

func component_name(component_class: Script) -> StringName:
	return _component_names.get(component_class, &"")

func registered_components() -> Array[Script]:
	return _components

# ============================================================

## 返回实体 id(int32: index | version<<24), version 用于识别已复用的旧 id。
func create_entity() -> int:
	var e: int = -1
	_struct_mutex.lock()
	e = _core.create_entity()
	_struct_mutex.unlock()
	return e

func is_alive(entity: int) -> bool:
	return _core.is_alive(entity)

## 销毁实体(从所有组件移除, 实体 id 可复用)。
func destroy_entity(entity: int) -> void:
	# 重复销毁必须提前返回: 原生 destroy 是空操作, 但这里会再发一遍 remove/destroyed 钩子
	# (池化对象的双重回收就是这么来的)。
	if not _core.is_alive(entity):
		return
	_cleanup_relations(entity)
	var pending_comps: Array = []
	if _has_any_component_hooks or not _entity_destroyed_hooks.is_empty():
		pending_comps = _core.get_entity_components(entity)
	_struct_mutex.lock()
	_core.destroy_entity(entity)
	_world_version += 1
	_struct_mutex.unlock()
	for c in pending_comps:
		_fire_component_remove(c, entity)
	_fire_entity_destroyed(entity)


## 递归销毁(深度优先)。与 destroy_entity 的两种语义是刻意分开的: 后者只解除父关联,
## 适合"捡起/脱下"这类搬运; 卸载是高频操作, 隐式级联会静默删掉不该删的实体。
func destroy_recursive(entity: int, max_depth := 64) -> int:
	if not is_alive(entity):
		return 0
	var killed := 0
	if max_depth > 0:
		for child in get_children(entity):
			killed += destroy_recursive(child, max_depth - 1)
	destroy_entity(entity)
	return killed + 1

# ============================================================

## child/parent 必须存活, 否则静默忽略。
func set_parent(child: int, parent: int) -> void:
	if child == parent or not is_alive(child) or not is_alive(parent):
		return
	var old := get_parent(child)
	if old != -1 and old != parent:
		_core.hierarchy_remove_child(old, child)
	if has_component(child, ECSParent):
		set_field(child, ECSParent, &"target", parent)
	else:
		add_component(child, ECSParent, {"target": parent})
	_core.hierarchy_set_parent(child, parent)

## 返回 entity 的父实体 ID(-1 = 无父)。
func get_parent(entity: int) -> int:
	if not has_component(entity, ECSParent):
		return -1
	return int(get_field(entity, ECSParent, &"target"))

# ============================================================
#  查询级变更过滤(等价 Bevy 的 Changed<T> / flecs 的 changed 过滤器)
# ============================================================

## 当前全局写入序号。记下它, 下一帧把它传给 query_changed_rows 就得到"这期间被写过的行"。
func write_tick() -> int:
	return int(_core.write_tick())


## 返回 since 之后被写过的**聚合行号**(行序与 columns_of 完全一致), 供增量渲染/UI。
## ⚠ 需 set_change_detection(true) 才记录单个 set_field 的写; 批量写始终打戳。
func query_changed_rows(component, since: int = 0) -> PackedInt32Array:
	var cn := resolve_component_name(component)
	if cn == &"":
		return PackedInt32Array()
	_record_access(cn)
	return _core.get_changed(cn, since)


## 批量挂父: 组件 target 与反向索引在原生侧一次完成(实测 1 万个 81.7ms → ~2ms)。
## ⚠ 不逐实体触发组件 hook(与 batch_* 一致); 需要 hook 时用单条 set_parent。
func set_parent_many(children: PackedInt32Array, parent: int) -> void:
	if children.is_empty() or not is_alive(parent):
		return
	# 原生批量路径不走 add_component 的自动注册: 未注册时 comp_index 返回 -1, 静默什么都不做。
	if not _component_registered.get(ECSParent, false):
		register_component(ECSParent)
	var cn := resolve_component_name(ECSParent)
	if cn == &"":
		return
	_core.set_parent_bulk(children, parent, cn)
	_mark_dirty(cn)


## 返回 parent 的所有子实体 ID 列表(一次跨语言; 反向表在原生层)。
func get_children(parent: int) -> Array:
	return Array(_core.hierarchy_children(parent))

## 不复制数组; 判断"有没有子"时用它。
func child_count(parent: int) -> int:
	return int(_core.hierarchy_child_count(parent))

## 保留 ECSParent 组件, 只把 target 置 -1。
func clear_parent(child: int) -> void:
	var old := get_parent(child)
	if old != -1:
		_core.hierarchy_remove_child(old, child)
	if has_component(child, ECSParent):
		set_field(child, ECSParent, &"target", -1)

func _cleanup_relations(entity: int) -> void:
	var old := get_parent(entity)
	if old != -1:
		_core.hierarchy_remove_child(old, entity)
	var children: PackedInt32Array = _core.hierarchy_detach(entity)
	for c in children:
		if is_alive(c) and has_component(c, ECSParent):
			set_field(c, ECSParent, &"target", -1)

## ⚠ 批量场景不要循环调用逐实体 API: 每次跨语言约 2.2µs(20k 次 set_field = 44ms),
## 而 batch_apply_rows 处理 20k 行只要 77µs。改数值列请走 columns_of + set_columns_of。
## 给实体附加组件。component 可传 Script、类名 String(Name), 或实例(自动反射其数据字段为初值)。
func add_component(entity: int, component, def_data: Dictionary = {}) -> bool:
	if not (component is Script or component is String or component is StringName):
		if def_data.is_empty():
			def_data = ECSNative.collect_values(component, true)
		var inst_script: Script = component.get_script()
		if inst_script == null:
			return false
		component = inst_script
	if component is Script and not _component_registered.get(component, false):
		if not register_component(component):
			return false
	var name := resolve_component_name(component)
	if name == &"":
		return false
	_struct_mutex.lock()
	var ok: bool = _core.add_component(entity, name)
	if ok:
		_bump_comp(name)
		for k in def_data:
			_core.set_field(entity, name, StringName(k), def_data[k])
	_struct_mutex.unlock()
	if ok:
		_fire_component_add(name, entity)
	return ok

func has_component(entity: int, component) -> bool:
	var name := resolve_component_name(component)
	return name != &"" and _core.has_component(entity, name)

func remove_component(entity: int, component) -> void:
	var name := resolve_component_name(component)
	if name == &"":
		return
	_struct_mutex.lock()
	# 原生 remove_component 对"没有该组件/实体已死"是幂等空操作; 照样发钩子会让用户侧的解绑
	# 与归还池执行两次, 所以先确认真的移除过。
	var had: bool = _core.has_component(entity, name)
	if had:
		_core.remove_component(entity, name)
		_bump_comp(name)
	_struct_mutex.unlock()
	if had:
		_fire_component_remove(name, entity)

## 组件名解析的唯一入口: Script -> 注册名 / 反射类名; String(Name) 原样返回。
## ⚠ 结果必须缓存(含"解析不出"): destroy_entity → get_parent → has_component 每实体都会走,
## 未注册分支还要实例化脚本 + 反射 schema(实测 8000 实体 destroy: 78.5µs → 约 1µs/实体)。
func resolve_component_name(component) -> StringName:
	if component is Script:
		var n: StringName = _component_names.get(component, &"")
		if n != &"":
			return n
		if _name_cache.has(component):
			return _name_cache[component]   # 含 &"(已知解析不出)"的负缓存
		var probe: Variant = ECSNative.instantiate_script(component)
		var resolved: StringName = &""
		if probe != null:
			resolved = ECSNative.collect_schema(probe).get("name", &"")
		_name_cache[component] = resolved
		return resolved
	if component is StringName or component is String:
		return StringName(component)
	return &""

# ============================================================

func get_field(entity: int, component, field: StringName):
	_note_entity_access()
	var cn := resolve_component_name(component)
	_record_access(cn)
	return _core.get_field(entity, cn, field)

func set_field(entity: int, component, field: StringName, value) -> void:
	_note_entity_access()
	var cn := resolve_component_name(component)
	_record_access(cn)
	_core.set_field(entity, cn, field, value)
	# 逐帧"每个单位都动"的场景走单实体增量: 只挪一格, 不触发整表重建
	var spatial_moved := _spatial_comp == cn and _spatial_field == field
	if spatial_moved:
		_core.spatial_update_entity(entity)
	_mark_dirty(cn, spatial_moved)


# ---- 逐实体读写守卫(防静默慢) ----
## get_field/set_field 每次约 2.8µs(1000 个实体 = 一帧预算的 17%): 不报错、不卡顿, 只悄悄
## 吃掉帧预算。系统内超过阈值就当场告警; 256 取得比"正常零星点访问"高一截, 避免误报。
const ENTITY_CALL_WARN := 256
var _sys_depth := 0            # >0 = 在系统执行上下文内(并行批内也成立)
var _sys_current := ""         # 并行时可能不是精确的那个, 仅用于告警定位
var _entity_calls := 0

## 调度器在系统执行前后调用。
func begin_system(name: String) -> void:
	_sys_depth += 1
	_sys_current = name

func end_system() -> void:
	_sys_depth = maxi(_sys_depth - 1, 0)

func begin_frame_stats() -> void:
	_entity_calls = 0

func _note_entity_access() -> void:
	if _sys_depth == 0:
		return   # 系统外(初始化/夹具/工具)不算误用
	_entity_calls += 1
	if _entity_calls == ENTITY_CALL_WARN:
		push_warning("ECS: 本帧在系统里做了 %d 次逐实体 get/set_field(约 %.1fms, 每次≈2.8µs), 最近系统 %s。批量读写请用 columns_of/set_columns_of 或 batch_apply_*。" % [
			_entity_calls, _entity_calls * 0.0028, _sys_current])

# ============================================================

## row → 实体 id。行号属于 anchor 组件的 dense 行, 跨组件访问先用它换算。
func get_entity_at(component, row: int) -> int:
	return _core.get_entity_at(resolve_component_name(component), row)

## 该组件所有"写版本 > since"的聚合行号。
func get_changed(component, since: int) -> PackedInt32Array:
	return _core.get_changed(resolve_component_name(component), since)

## 默认关闭: 单点写打戳有开销; 批量写始终打戳, 与本开关无关。
var change_detection: bool:
	get:
		return _core.is_change_detection()
	set(v):
		_core.set_change_detection(v)

## 返回**实体 ID**(不是行号); 要按列索引请用 query_rows。
func query_entities(anchor, must: Array = [], without: Array = []) -> PackedInt32Array:
	var args := _resolve_query_args(anchor, must, without)
	if args.is_empty():
		return PackedInt32Array()
	return _core.query_entities(args[0], args[1], args[2])



## 三条查询路径共用: 解析 anchor/must/without 的类名并记录访问(供并行分批)。
func _resolve_query_args(anchor, must: Array, without: Array) -> Array:
	var anchor_name: StringName = resolve_component_name(anchor)
	if anchor_name == &"":
		return []
	_record_access(anchor_name)
	var must_names := PackedStringArray()
	for m in must:
		var mn := resolve_component_name(m)
		if mn == &"":
			continue
		must_names.append(mn)
		_record_access(mn)
	var without_names := PackedStringArray()
	for w in without:
		var wn := resolve_component_name(w)
		if wn == &"":
			continue
		without_names.append(wn)
		_record_access(wn)
	return [anchor_name, must_names, without_names]

## 扁平字符串键(字段间 \u001e, 数组元素间 \u001f), 避免嵌套 Dictionary 每次查询重新哈希。
const _QKEY_FIELD := "\u001e"
const _QKEY_ITEM := "\u001f"

func _query_cache_key(kind: String, anchor_name: StringName,
		must_names: PackedStringArray, without_names: PackedStringArray) -> String:
	return (kind + _QKEY_FIELD + anchor_name + _QKEY_FIELD
			+ _QKEY_ITEM.join(must_names) + _QKEY_FIELD + _QKEY_ITEM.join(without_names))

## 带缓存(增量失效): 仅涉及组件的结构变化才失效。
func query_rows(anchor, must: Array = [], without: Array = []) -> PackedInt32Array:
	# 快路径: 无 must/without 是最常见形态, 直接用 interned StringName 当键,
	# 省掉构造 PackedStringArray + 拼字符串键(实测这一步占 3µs/4µs)。
	if must.is_empty() and without.is_empty():
		var an := resolve_component_name(anchor)
		if an == &"":
			return PackedInt32Array()
		_record_access(an)
		if scheduler().is_parallel_active():
			return _core.query_rows(an, PackedStringArray(), PackedStringArray())
		_cache_mutex.lock()
		var e: Dictionary = _query_cache.get(an, {})
		if not e.is_empty() and _entry_valid(e):
			var hit: PackedInt32Array = e.result
			_cache_mutex.unlock()
			return hit
		var res: PackedInt32Array = _core.query_rows(an, PackedStringArray(), PackedStringArray())
		_cache_store(an, an, PackedStringArray(), PackedStringArray(), res)
		_cache_mutex.unlock()
		return res
	var args := _resolve_query_args(anchor, must, without)
	if args.is_empty():
		return PackedInt32Array()
	var anchor_name: StringName = args[0]
	var must_names: PackedStringArray = args[1]
	var without_names: PackedStringArray = args[2]
	# 并行批内跳过查询缓存: 主线程系统可能正在改结构, 缓存会读到陈旧结果
	if scheduler().is_parallel_active():
		return _core.query_rows(anchor_name, must_names, without_names)
	var key := _query_cache_key("r", anchor_name, must_names, without_names)
	_cache_mutex.lock()
	var entry: Dictionary = _query_cache.get(key, {})
	if not entry.is_empty() and _entry_valid(entry):
		var cached: PackedInt32Array = entry.result
		_cache_mutex.unlock()
		return cached
	var result: PackedInt32Array = _core.query_rows(anchor_name, must_names, without_names)
	_cache_store(key, anchor_name, must_names, without_names, result)
	_cache_mutex.unlock()
	return result

## 对齐行号: anchor 与全部 must 组件的 dense 行号, 下标一一对应。
func query_aligned(anchor, must: Array = [], without: Array = []) -> Array:
	var args := _resolve_query_args(anchor, must, without)
	if args.is_empty():
		return []
	var anchor_name: StringName = args[0]
	var must_names: PackedStringArray = args[1]
	var without_names: PackedStringArray = args[2]
	if scheduler().is_parallel_active():
		return _core.query_rows_aligned(anchor_name, must_names, without_names)
	var key := _query_cache_key("a", anchor_name, must_names, without_names)
	_cache_mutex.lock()
	var entry: Dictionary = _query_cache.get(key, {})
	if not entry.is_empty() and _entry_valid(entry):
		var cached: Array = entry.result
		_cache_mutex.unlock()
		return cached
	var result: Array = _core.query_rows_aligned(anchor_name, must_names, without_names)
	_cache_store(key, anchor_name, must_names, without_names, result)
	_cache_mutex.unlock()
	return result

## 对齐行号 + 条件过滤(供 查询链.call 等高级遍历)。
func query_aligned_where(anchor, must: Array = [], without: Array = [],
		conditions: Array = [], comps: Array = []) -> Array:
	var args := _resolve_query_args(anchor, must, without)
	if args.is_empty():
		return []
	var anchor_name: StringName = args[0]
	var must_names: PackedStringArray = args[1]
	var without_names: PackedStringArray = args[2]
	var comps_names := PackedStringArray()
	for c in comps:
		var cn := resolve_component_name(c)
		if cn == &"":
			continue
		comps_names.append(cn)
		_record_access(cn)
	for c in conditions:
		_record_access(resolve_component_name(c.get("comp", &"")))
	return _core.query_rows_aligned_where(anchor_name, must_names, without_names,
		_normalize_conds(conditions), comps_names)

## 一次写回多组件多列(结构同 get_columns, 一次跨语言替代 N 次 set_column)。
func set_columns(values: Dictionary) -> void:
	var norm := {}
	for comp in values:
		var cn := resolve_component_name(comp)
		if cn == &"":
			continue
		_record_access(cn)
		_mark_dirty(cn)
		norm[cn] = values[comp]
	_core.set_columns(norm)

## 列间运算: 对满足条件的实体, 用 src 组件字段列对目标字段做运算。
func batch_apply_col(anchor, must: Array, op_comp, op_field: StringName,
		src_comp, src_field: StringName, op: int, factor: float = 1.0,
		addend: float = 0.0, conditions: Array = []) -> int:
	var an := resolve_component_name(anchor)
	var ocn := resolve_component_name(op_comp)
	var scn := resolve_component_name(src_comp)
	_record_access(an)
	_record_access(ocn)
	_record_access(scn)
	for mn in _names(must):
		_record_access(mn)
	for c in conditions:
		_record_access(resolve_component_name(c.get("comp", &"")))
	_mark_dirty(ocn)
	return _core.batch_apply_col(an, _names(must), ocn, op_field, scn, src_field,
		op, factor, addend, _normalize_conds(conditions))

## 带条件过滤的列钳制: 仅满足条件的实体 col = clamp(col, min, max)。
func batch_clamp_where(anchor, must: Array, op_comp, op_field: StringName,
		min_comp, min_field: StringName, max_comp, max_field: StringName,
		conditions: Array = []) -> int:
	var an := resolve_component_name(anchor)
	var ocn := resolve_component_name(op_comp)
	var mincn := resolve_component_name(min_comp)
	var maxcn := resolve_component_name(max_comp)
	_record_access(an)
	_record_access(ocn)
	_record_access(mincn)
	_record_access(maxcn)
	for mn in _names(must):
		_record_access(mn)
	for c in conditions:
		_record_access(resolve_component_name(c.get("comp", &"")))
	_mark_dirty(ocn)
	var col = _core.get_column(ocn, op_field)
	if col is PackedInt32Array:
		return _gd_batch_clamp_int(an, must, ocn, op_field, mincn, min_field, maxcn, max_field, conditions)
	return _core.batch_clamp_where(an, _names(must), ocn, op_field,
		mincn, min_field, maxcn, max_field, _normalize_conds(conditions))


## int 列钳制的 GDScript 兜底实现(原生 batch_clamp 仅支持 float 列)。
func _gd_batch_clamp_int(an: StringName, must: Array, ocn: StringName, op_field: StringName,
		mincn: StringName, min_field: StringName, maxcn: StringName, max_field: StringName,
		conditions: Array) -> int:
	var comps: Array = [ocn]
	if mincn != ocn:
		comps.append(mincn)
	if maxcn != ocn and maxcn != mincn:
		comps.append(maxcn)
	var aligned: Array = query_aligned_where(an, _names(must), [], _normalize_conds(conditions), comps)
	var rows_op: PackedInt32Array = aligned[0]
	var rows_min: PackedInt32Array = aligned[comps.find(mincn)]
	var rows_max: PackedInt32Array = aligned[comps.find(maxcn)]
	var col: PackedInt32Array = _core.get_column(ocn, op_field)
	var minc = _core.get_column(mincn, min_field)
	var maxc = _core.get_column(maxcn, max_field)
	var changed := 0
	for k in rows_op.size():
		var v := col[rows_op[k]]
		var cv := clampi(v, int(minc[rows_min[k]]), int(maxc[rows_max[k]]))
		if cv != v:
			col[rows_op[k]] = cv
			changed += 1
	if changed > 0:
		_core.set_column(ocn, op_field, col)
		_mark_dirty(ocn)
	return changed

func _entry_valid(entry: Dictionary) -> bool:
	if entry.world_v != _world_version:
		return false
	for c in entry.deps:
		if entry.comp_v.get(c, 0) != _comp_versions.get(c, 0):
			return false
	return true

## 锁内调用; deps = anchor + must + without。
func _cache_store(key: String, anchor_name: StringName, must_names: PackedStringArray,
		without_names: PackedStringArray, result) -> void:
	if _query_cache.size() >= QUERY_CACHE_MAX:
		# 淘汰最旧的一半而不是整表清空: 全清会让"查询种类略多"的场景每帧重建全部行集。
		var keys: Array = _query_cache.keys()
		for i in int(keys.size() / 2):
			_query_cache.erase(keys[i])
	var deps := PackedStringArray()
	deps.append(anchor_name)
	for mn in must_names:
		deps.append(mn)
	for wn in without_names:
		deps.append(wn)
	var comp_v := {}
	for c in deps:
		comp_v[c] = _comp_versions.get(c, 0)
	_query_cache[key] = {"result": result, "deps": deps, "comp_v": comp_v, "world_v": _world_version}

func _bump_comp(comp: StringName) -> void:
	_comp_versions[comp] = _comp_versions.get(comp, 0) + 1


## 外部索引可据此判断"我的行号还作数吗"。
func struct_version() -> int:
	return _world_version


func comp_version(comp) -> int:
	return _comp_versions.get(resolve_component_name(comp), 0)

## 按 anchor 组件的 dense 行号索引。
func get_column(component, field: StringName):
	var cn := resolve_component_name(component)
	_record_access(cn)
	return _core.get_column(cn, field)

func set_column(component, field: StringName, values) -> void:
	var cn := resolve_component_name(component)
	_record_access(cn)
	_core.set_column(cn, field, values)
	_mark_dirty(cn)

## 一次取多组件多列(一次跨语言调用替代 N 次 get_column)。
func get_columns(comps_fields: Array) -> Dictionary:
	var norm := []
	for cf in comps_fields:
		var cn := resolve_component_name(cf.get("comp", &""))
		if cn == &"":
			continue
		_record_access(cn)
		norm.append({"comp": cn, "fields": cf.get("fields", [])})
	return _core.get_columns(norm)

## **逐帧读多列就走这里**: 一个组件的 N 个字段 = 1 次跨语言 + 1 份返回字典。
## 逐字段 get_column 则是 N 次跨语言 + N 次整列拷贝。
func columns_of(component, fields: Array) -> Dictionary:
	var cn := resolve_component_name(component)
	if cn == &"":
		return {}
	_record_access(cn)
	return _core.get_columns([{"comp": cn, "fields": fields}]).get(cn, {})

## 与 columns_of 配对: 一次跨语言 + 一次脏标记。
func set_columns_of(component, fields: Dictionary) -> void:
	var cn := resolve_component_name(component)
	if cn == &"" or fields.is_empty():
		return
	_record_access(cn)
	_core.set_columns({cn: fields})
	_mark_dirty(cn)


# ============================================================
#  空间索引(统一网格) —— RTS/弹幕的"附近"查询
# ============================================================

# 事件双缓冲: _event_queues = 本帧写入缓冲(系统内 emit 都进这里), _event_prev = 上帧已派发的
# 快照(take_events 从这里取走) —— "帧内可见性"与"只消费一次"分别由两侧保证。
var _event_prev := {}
var _spatial_comp: StringName = &""   # 当前索引的位置组件(写路径据此自动失效)
var _spatial_field: StringName = &""  # 该字段的单点 set_field 走增量更新, 不必整表重建

## 格子边长建议 ≈ 最大查询半径。索引在写入/结构变更后自动失效, 下次查询时整表重建 ——
## 没有写入的帧不会重建。
func spatial_enable(component, field: StringName, cell_size: float) -> bool:
	var cn := resolve_component_name(component)
	if cn == &"":
		return false
	_core.spatial_enable(cn, field, cell_size)
	_spatial_comp = cn
	_spatial_field = field
	return bool(_core.spatial_stats().get("enabled", false))

func spatial_disable() -> void:
	_spatial_comp = &""
	_core.spatial_disable()

## 矩形范围内的实体 id(升序; 不含 prefab)。min/max 为闭区间。
func spatial_query_rect(min_pos: Vector2, max_pos: Vector2) -> PackedInt32Array:
	return _core.spatial_query_rect(min_pos, max_pos)

## 圆形范围内的实体 id(升序; 不含 prefab): 先按外接矩形取格子, 再做精确距离过滤。
func spatial_query_radius(center: Vector2, radius: float) -> PackedInt32Array:
	return _core.spatial_query_radius(center, radius)

## {enabled, cells, entities, dirty, cell_size}
func spatial_stats() -> Dictionary:
	return _core.spatial_stats()


# ============================================================
#  确定性查询 / 快照差分
# ============================================================

## 按字段值排序的行集; 并列时以实体 id 为次键, 两端结果一致才可回放。
## 数值按值排, Vector2/3 按长度排, 其它类型当作 0(仍保持稳定顺序)。
func query_rows_sorted(anchor, must: Array = [], without: Array = [], field: StringName = &"",
		descending := false) -> PackedInt32Array:
	var args := _resolve_query_args(anchor, must, without)
	if args.is_empty():
		return PackedInt32Array()
	return _core.query_rows_sorted(args[0], args[1], args[2], field, descending)

## 快照差分: 只返回 b 相对 a 变化的字段值, 用于网络同步省带宽。
## ⚠ 只覆盖**字段值**变化; 实体增删单独走 created/destroyed 分支, 不与值差分行混排。
func snapshot_diff(a: Dictionary, b: Dictionary) -> Dictionary:
	var out := {}
	var ac: Array = a.get("components", [])
	var bc: Array = b.get("components", [])
	var bmap := {}
	for cd in bc:
		bmap[cd.get("name", &"")] = cd
	for ca in ac:
		var cn: StringName = ca.get("name", &"")
		var cb: Dictionary = bmap.get(cn, {})
		if cb.is_empty():
			continue
		var ea = ca.get("entities", PackedInt32Array())
		var eb = cb.get("entities", PackedInt32Array())
		if ea != eb:
			# 结构变化: 记新增/消失的实体 id(值差分的行号已不对齐, 不能混在一起)
			var in_a := {}
			for e in ea:
				in_a[e] = true
			var in_b := {}
			for e in eb:
				in_b[e] = true
			var created := PackedInt32Array()
			for e in eb:
				if not in_a.has(e):
					created.append(e)
			var destroyed := PackedInt32Array()
			for e in ea:
				if not in_b.has(e):
					destroyed.append(e)
			out[cn] = {"created": created, "destroyed": destroyed}
			continue
		var fa: Dictionary = ca.get("columns", {})
		var fb: Dictionary = cb.get("columns", {})
		var fields := {}
		for fname in fa:
			var va = fa[fname]
			var vb = fb.get(fname)
			if vb == null or typeof(va) != typeof(vb):
				continue
			var idx := PackedInt32Array()
			for i in mini((va as Array).size() if va is Array else va.size(), vb.size()):
				if va[i] != vb[i]:
					idx.append(i)
			if not idx.is_empty():
				var picked = vb.duplicate()
				fields[fname] = {"rows": idx, "values": picked}
		if not fields.is_empty():
			out[cn] = fields
	return out

## 应用差分: 只把 diff 里点名的行写回(结构变化部分由本函数自行处理 created/destroyed)。
func apply_diff(diff: Dictionary) -> int:
	var written := 0
	for cn in diff:
		var spec: Dictionary = diff[cn]
		# 新增实体只能建出实体(字段值为默认): 差分格式不带新实体字段值, 要保数据请用全量存档。
		if spec.has("created") or spec.has("destroyed"):
			var cn_s: StringName = resolve_component_name(cn)
			for e in (spec.get("destroyed", PackedInt32Array()) as PackedInt32Array):
				if is_alive(e):
					destroy_entity(e)
					written += 1
			for _e in (spec.get("created", PackedInt32Array()) as PackedInt32Array):
				var ne := create_entity()
				if cn_s != &"":
					add_component(ne, cn_s)
					written += 1
			continue
		var cn_name: StringName = resolve_component_name(cn)
		if cn_name == &"":
			continue
		var cols := {}
		for fname in spec:
			var item: Dictionary = spec[fname]
			var rows: PackedInt32Array = item.get("rows", PackedInt32Array())
			var vals = item.get("values")
			if rows.is_empty() or vals == null:
				continue
			var col = vals.duplicate()
			for r in rows:
				if r < col.size():
					col[r] = vals[r]
			cols[fname] = col
			written += rows.size()
		if not cols.is_empty():
			set_columns_of(cn_name, cols)
	return written

## 行号 -> 实体 id(anchor 组件的 dense 行号)。
func entity_of_row(component, row: int) -> int:
	return _core.entity_of_row(resolve_component_name(component), row)

## 实体 id -> 某组件的 dense 行号(跨组件列访问用)。
func row_of_entity(component, entity: int) -> int:
	return _core.row_of_entity(resolve_component_name(component), entity)

# ---- 原生API层: 批量运算(纯 C++ 循环, 无 GDScript 解释开销) ----

## 对 anchor 中同时拥有 must 的实体, 原地运算 op 字段。
func batch_apply(anchor, must: Array, op_comp, op_field: StringName, op: int, factor: float, addend: float) -> int:
	var an := resolve_component_name(anchor)
	var ocn := resolve_component_name(op_comp)
	_record_access(an)
	_record_access(ocn)
	for mn in _names(must):
		_record_access(mn)
	_mark_dirty(ocn)
	return _core.batch_apply(an, _names(must), ocn, op_field, op, factor, addend)

## 边界钳制 col = clamp(col, min, max), min/max 取自其他组件字段。
## 原生实现仅支持 float 列; int 列自动走 GDScript 兜底(否则静默不写回)。
func batch_clamp(anchor, must: Array, op_comp, op_field: StringName, min_comp, min_field: StringName, max_comp, max_field: StringName) -> int:
	var an := resolve_component_name(anchor)
	var ocn := resolve_component_name(op_comp)
	var mincn := resolve_component_name(min_comp)
	var maxcn := resolve_component_name(max_comp)
	_record_access(an)
	_record_access(ocn)
	_record_access(mincn)
	_record_access(maxcn)
	for mn in _names(must):
		_record_access(mn)
	_mark_dirty(ocn)
	var col = _core.get_column(ocn, op_field)
	if col is PackedInt32Array:
		return _gd_batch_clamp_int(an, must, ocn, op_field, mincn, min_field, maxcn, max_field, [])
	return _core.batch_clamp(an, _names(must), ocn, op_field,
		mincn, min_field, maxcn, max_field)

## 批量向量积分: pos += vel * delta (Vector2/3)
func batch_vec_add(anchor, must: Array, pos_comp, pos_field: StringName, vel_comp, vel_field: StringName, delta: float) -> int:
	var an := resolve_component_name(anchor)
	var pcn := resolve_component_name(pos_comp)
	var vcn := resolve_component_name(vel_comp)
	_record_access(an)
	_record_access(pcn)
	_record_access(vcn)
	for mn in _names(must):
		_record_access(mn)
	_mark_dirty(pcn)
	return _core.batch_vec_add(an, _names(must), pcn, pos_field, vcn, vel_field, delta)

func _names(arr: Array) -> PackedStringArray:
	var out := PackedStringArray()
	for a in arr:
		out.append(resolve_component_name(a))
	return out

## 拥有某组件的实体总数。
func count(component) -> int:
	return _core.count_entities(resolve_component_name(component))

# ============================================================

## 命令镜像只在有人登记了组件/实体 hook 时才需要: 实测 1000 创建 + 1000 销毁, 纯原生 0.047ms,
## 走 GDScript API 1.866ms —— 97.5% 花在 _cmd_ops 的逐条 append 与 flush 后的解析循环上。
func _cmd_mirror_needed() -> bool:
	return _has_any_component_hooks or not _entity_destroyed_hooks.is_empty()


func _cmd_note(op: Array) -> void:
	if _cmd_mirror_needed():
		_cmd_ops.append(op)


## 返回负值占位句柄 -(序号+1), flush 时才解析成真实实体。
func cmd_create() -> int:
	_cmd_mutex.lock()
	_core.cmd_create()
	_cmd_create_count += 1
	_cmd_note(["create"])
	_cmd_mutex.unlock()
	return -_cmd_create_count  # -(序号+1) 负句柄

## 排队: 销毁实体(flush 时执行, 若已死亡则忽略)。
func cmd_destroy(entity: int) -> void:
	# 负句柄是 cmd_create 的占位值, 原生 flush 时才解析成真实实体; 这里只放行 >=0 的话,
	# "批量建完立刻删"的命令就只建不删(实体与内存持续泄漏)。
	_cmd_mutex.lock()
	_core.cmd_destroy(entity)
	_cmd_note(["destroy", entity])
	_cmd_mutex.unlock()

## 排队: 给实体加组件(flush 时执行)。
func cmd_add_component(entity: int, component) -> void:
	var name := resolve_component_name(component)
	if name != &"":
		_cmd_mutex.lock()
		_core.cmd_add_component(entity, name)
		_cmd_note(["add", entity, name])
		_cmd_mutex.unlock()

## 排队: 给实体移除组件(flush 时执行)。
func cmd_remove_component(entity: int, component) -> void:
	var name := resolve_component_name(component)
	if name != &"":
		_cmd_mutex.lock()
		_core.cmd_remove_component(entity, name)
		_cmd_note(["remove", entity, name])
		_cmd_mutex.unlock()

# ---- 批量入队: N 条命令 = 1 次跨语言(逐条排队在 2000 实体时要 4000 次调用) ----

## 批量排队创建, 返回负值占位句柄(可直接交给 cmd_add_many)。
func cmd_create_many(count: int) -> PackedInt32Array:
	if count <= 0:
		return PackedInt32Array()
	_cmd_mutex.lock()
	var handles: PackedInt32Array = _core.cmd_create_many(count)
	_cmd_create_count += handles.size()
	if _cmd_mirror_needed():
		for i in handles.size():
			_cmd_note(["create"])
	_cmd_mutex.unlock()
	return handles

## 批量排队: 给一组实体加同一个组件。
func cmd_add_many(entities: PackedInt32Array, component) -> void:
	var name := resolve_component_name(component)
	if name == &"" or entities.is_empty():
		return
	_cmd_mutex.lock()
	_core.cmd_add_many(entities, name)
	if _cmd_mirror_needed():
		for e in entities:
			_cmd_note(["add", e, name])
	_cmd_mutex.unlock()

## 批量排队: 销毁一组实体。
func cmd_destroy_many(entities: PackedInt32Array) -> void:
	if entities.is_empty():
		return
	_cmd_mutex.lock()
	_core.cmd_destroy_many(entities)
	if _cmd_mirror_needed():
		for e in entities:
			if e >= 0:
				_cmd_note(["destroy", e])
	_cmd_mutex.unlock()

func cmd_pending_count() -> int:
	_cmd_mutex.lock()
	var n: int = _core.pending_command_count()
	_cmd_mutex.unlock()
	return n

## 立即执行全部排队命令(通常由 tick() 帧末自动调用)。
func cmd_flush() -> void:
	if _core == null:
		return
	# 快路径: 没有 hook 时 _cmd_ops 为空(见 _cmd_mirror_needed) → 一次原生 flush + 粗粒度失效。
	# 这些都是结构变更, 本该让全部查询缓存失效, 比逐条精确失效更省。
	if _cmd_ops.is_empty():
		_cmd_mutex.lock()
		var pending: int = _core.pending_command_count()
		if pending > 0:
			_core.flush_commands()
		_cmd_mutex.unlock()
		# 队列本来就空时不能加版本号: tick() 每帧都调这里, 无条件 +1 会让全部查询缓存每帧失效。
		if pending > 0:
			_world_version += 1
		# 占位句柄计数必须每批重置, 否则下一批 create 占位从 -2 起, 会解析到上一批的实体。
		_cmd_create_count = 0
		return
	# destroy 之后无法再枚举组件, 必须在 flush 前收集
	var destroy_comps := {}
	var need_enum := _has_any_component_hooks or not _entity_destroyed_hooks.is_empty()
	if need_enum:
		for op in _cmd_ops:
			if op[0] == "destroy" and op[1] >= 0:
				destroy_comps[op[1]] = _core.get_entity_components(op[1])
	_cmd_mutex.lock()
	_core.flush_commands()
	_cmd_mutex.unlock()
	# 占位句柄 -> 真实实体: 实体只在 flush 时才生成, 必须 flush 之后查
	var created_map := {}
	var create_idx := 0
	for op in _cmd_ops:
		if op[0] == "create":
			created_map[-(create_idx + 1)] = _core.created_entity_at(create_idx)
			create_idx += 1
	var has_destroy := false
	for op in _cmd_ops:
		match op[0]:
			"destroy":
				has_destroy = true
			"add":
				_bump_comp(op[2])
			"remove":
				_bump_comp(op[2])
	if has_destroy:
		_world_version += 1
	# 触发钩子(flush 后, 主线程)
	for op in _cmd_ops:
		match op[0]:
			"add":
				var ae: int = op[1]
				if ae < 0:
					ae = created_map.get(ae, -1)
				if ae >= 0:
					_fire_component_add(op[2], ae)
			"remove":
				var re: int = op[1]
				if re < 0:
					re = created_map.get(re, -1)
				if re >= 0:
					_fire_component_remove(op[2], re)
			"destroy":
				var ee: int = op[1]
				if ee < 0:
					ee = created_map.get(ee, -1)
				if ee >= 0:
					var comps: Array = destroy_comps.get(ee, [])
					for c in comps:
						_fire_component_remove(c, ee)
					_fire_entity_destroyed(ee)
	_cmd_ops.clear()
	_cmd_create_count = 0  # 句柄仅在当帧内有效

var _cmd_create_count: int = 0
var _cmd_ops: Array = []   # 本帧排队的命令操作记录(供 flush 精确失效缓存)

# ============================================================

## priority 越大越先执行; 不传则取 system.priority。
func register_system(system: ECSSystem, priority = null, before: Array = [], after: Array = []) -> void:
	scheduler().register(system, priority, before, after)


func remove_system(system: ECSSystem) -> void:
	scheduler().remove(system)


## 副本, 供宿主只读遍历; 不要在遍历中注册/移除。
func get_systems() -> Array[ECSSystem]:
	return scheduler().get_systems()


## 记录当前任务对某组件的访问(查询/批量路径内部调用, 供下一帧并行分批)。
func _record_access(comp: StringName) -> void:
	scheduler().record_access(comp)

## 驱动全部系统。先按依赖图拓扑排序(优先级仅作同层次序), 并行开启时第一帧自动串行预热以采集访问记录。
func tick(delta: float) -> void:
	if _core == null:
		return
	_frame_count += 1
	_in_tick = true
	scheduler().tick(delta)
	_dispatch_events()
	cmd_flush()
	_in_tick = false


## 是否处于 tick() 内。系统内排队销毁后不要自己 flush(会打断本帧其余系统), 交给帧末 cmd_flush();
## 手动驱动(测试)仍需自己 flush, 否则同帧断言看不到结果。
func is_ticking() -> bool:
	return _in_tick


## 不可用时世界为空实现, 只报错不崩溃。
func is_available() -> bool:
	return _core != null

## 各系统本帧耗时(ms), 键为系统名。
func get_system_times() -> Dictionary:
	return scheduler().get_system_times()

## 返回实体的组件字段视图 {组件名: {字段: 值}}(实体/组件查看器用)。
func get_entity_view(entity: int) -> Dictionary:
	var view := {}
	if not is_alive(entity):
		return view
	for cn in _core.get_entity_components(entity):
		var fields := {}
		var sch: Array = _component_schemas.get(cn, [])
		for f in sch:
			fields[f["name"]] = _core.get_field(entity, cn, f["name"])
		view[cn] = fields
	return view



## 按 archetype(组件组合)分组枚举实体: [{comps, entities}](查看器分组显示用)。
func get_archetype_groups() -> Array:
	return _core.get_archetype_groups()

## 各系统耗时与累计运行次数。
func get_system_stats() -> Dictionary:
	return scheduler().get_system_stats()


## 当前执行顺序 + 是否可并行。
func get_topology() -> Dictionary:
	return scheduler().get_topology()


func is_parallel_active() -> bool:
	return scheduler().is_parallel_active()


func debug_parallel_stats() -> Dictionary:
	return scheduler().debug_parallel_stats()

# ============================================================

func on_component_added(comp, callable: Callable) -> void:
	var cn := resolve_component_name(comp)
	if cn == &"":
		return
	if not _component_hooks.has(cn):
		_component_hooks[cn] = {"add": [], "remove": []}
	var arr: Array = _component_hooks[cn]["add"]
	if not arr.has(callable):
		arr.append(callable)
	_has_any_component_hooks = true

func off_component_added(comp, callable: Callable) -> void:
	var cn := resolve_component_name(comp)
	if _component_hooks.has(cn):
		(_component_hooks[cn]["add"] as Array).erase(callable)

func on_component_removed(comp, callable: Callable) -> void:
	var cn := resolve_component_name(comp)
	if cn == &"":
		return
	if not _component_hooks.has(cn):
		_component_hooks[cn] = {"add": [], "remove": []}
	var arr: Array = _component_hooks[cn]["remove"]
	if not arr.has(callable):
		arr.append(callable)
	_has_any_component_hooks = true

func off_component_removed(comp, callable: Callable) -> void:
	var cn := resolve_component_name(comp)
	if _component_hooks.has(cn):
		(_component_hooks[cn]["remove"] as Array).erase(callable)

func on_entity_destroyed(callable: Callable) -> void:
	if not _entity_destroyed_hooks.has(callable):
		_entity_destroyed_hooks.append(callable)

func off_entity_destroyed(callable: Callable) -> void:
	_entity_destroyed_hooks.erase(callable)

func _fire_component_add(comp: StringName, entity: int) -> void:
	if not _component_hooks.has(comp):
		return
	var h: Dictionary = _component_hooks[comp]
	for cb in h["add"]:
		cb.call(entity)

func _fire_component_remove(comp: StringName, entity: int) -> void:
	if not _component_hooks.has(comp):
		return
	var h: Dictionary = _component_hooks[comp]
	for cb in h["remove"]:
		cb.call(entity)

func _fire_entity_destroyed(entity: int) -> void:
	for cb in _entity_destroyed_hooks:
		cb.call(entity)

# ============================================================

## 标记组件本帧被写(写路径内部调用)。
func _mark_dirty(comp: StringName, skip_spatial := false) -> void:
	if comp == &"":
		return
	# 空间索引靠这里失效: 所有写路径(单字段/整列/批量)最终都会走到 _mark_dirty,
	# 在 C++ 的 set_field 里逐个挂钩反而不如这里一处可靠。
	if not skip_spatial and _spatial_comp != &"" and comp == _spatial_comp:
		_core.spatial_invalidate()
	_dirty_mutex.lock()
	_dirty_comps[comp] = _frame_count
	_dirty_mutex.unlock()

## 组件级(非实体级)判定。
func is_component_dirty(comp) -> bool:
	var cn := resolve_component_name(comp)
	if cn == &"":
		return false
	return _dirty_comps.get(cn, -1) == _frame_count

func dirty_components() -> Array:
	var out := []
	for c in _dirty_comps:
		if _dirty_comps[c] == _frame_count:
			out.append(c)
	return out

# ============================================================

## 投递事件(帧末统一派发给订阅者)。
func emit_event(type: StringName, payload = null) -> void:
	_event_mutex.lock()
	if not _event_queues.has(type):
		_event_queues[type] = []
	_event_queues[type].append(payload)
	_event_mutex.unlock()

func emit_entity_event(type: StringName, entity: int, data = null) -> void:
	var payload := {"entity": entity, "data": data}
	emit_event(type, payload)

## handler(payload)。
func on_event(type: StringName, handler: Callable) -> void:
	if not _event_subscribers.has(type):
		_event_subscribers[type] = []
	_event_subscribers[type].append(handler)

func on_entity_event(type: StringName, filter: Array, handler: Callable) -> void:
	var wrapped := func(payload):
		if not payload is Dictionary or not payload.has("entity"):
			return
		var eid: int = payload["entity"]
		for comp in filter:
			if not has_component(eid, comp):
				return
		handler.call(eid, payload.get("data", null))
	_subscribe_wrapped(type, handler, wrapped)

## 同 on_entity_event, 额外按字段条件过滤。
func on_entity_event_where(type: StringName, filter: Array, conditions: Array, handler: Callable) -> void:
	var wrapped := func(payload):
		if not payload is Dictionary or not payload.has("entity"):
			return
		var eid: int = payload["entity"]
		for comp in filter:
			if not has_component(eid, comp):
				return
		if not _entity_matches_conds(eid, conditions):
			return
		handler.call(eid, payload.get("data", null))
	_subscribe_wrapped(type, handler, wrapped)

## on_event 存的是包装版, 本表留"原始 → 包装", off_event(原始) 才解得掉。
func _subscribe_wrapped(type: StringName, handler: Callable, wrapped: Callable) -> void:
	on_event(type, wrapped)
	if not _event_wrappers.has(type):
		_event_wrappers[type] = []
	_event_wrappers[type].append([handler, wrapped])


func off_event(type: StringName, handler: Callable) -> void:
	var arr: Array = _event_subscribers.get(type, [])
	arr.erase(handler)
	# 实体过滤订阅存的是包装版: 按原始 handler 找到包装版一并摘掉, 否则回调永久泄漏。
	var pairs: Array = _event_wrappers.get(type, [])
	for i in range(pairs.size() - 1, -1, -1):
		var pair: Array = pairs[i]
		if pair[0] == handler:
			arr.erase(pair[1])
			pairs.remove_at(i)
	if pairs.is_empty():
		_event_wrappers.erase(type)

## 取走本帧某类事件(取一次即清空)。与 on_event 是两种并存的消费方式:
## 广播(所有订阅者都看到) vs 抢占(谁先取走就归谁, 适合只应由一个系统处理的事件)。
func take_events(type: StringName) -> Array:
	var out: Array = _event_prev.get(type, [])
	_event_prev.erase(type)
	return out


## 上一帧是否有该类事件未被取走(不清空)。
func has_last_events(type: StringName) -> bool:
	return not (_event_prev.get(type, []) as Array).is_empty()


func has_pending_events(type: StringName) -> bool:
	_event_mutex.lock()
	var b: bool = _event_queues.has(type) and not (_event_queues[type] as Array).is_empty()
	_event_mutex.unlock()
	return b

## 待派发事件总数(帧末统计用)
func pending_event_count() -> int:
	_event_mutex.lock()
	var total := 0
	for type in _event_queues:
		total += (_event_queues[type] as Array).size()
	_event_mutex.unlock()
	return total

func subscriber_count(type: StringName) -> int:
	_event_mutex.lock()
	var n := (_event_subscribers.get(type, []) as Array).size()
	_event_mutex.unlock()
	return n

func _entity_matches_conds(eid: int, conditions: Array) -> bool:
	if conditions.is_empty():
		return true
	for c in conditions:
		var comp_name := resolve_component_name(c.get("comp", &""))
		var field: StringName = c.get("field", &"")
		var op: int = int(c.get("op", 0))
		var value = c.get("value", 0.0)
		var v = get_field(eid, StringName(comp_name), field)
		if v == null:
			return false
		var num := float(v)
		match op:
			CondOp.LESS_THAN:
				if not num < float(value): return false
			CondOp.LESS_OR_EQUAL:
				if not num <= float(value): return false
			CondOp.GREATER_THAN:
				if not num > float(value): return false
			CondOp.GREATER_OR_EQUAL:
				if not num >= float(value): return false
			CondOp.EQUAL:
				if not num == float(value): return false
			CondOp.NOT_EQUAL:
				if not num != float(value): return false
	return true

## 帧末派发(事件契约的唯一出口):
##   1) 取快照并清空写缓冲 _event_queues —— 并行系统可能仍在投递, 故统一在主线程派发;
##   2) 快照整份换成读缓冲 _event_prev: 下一帧 take_events 从这里取走, 取一次就没了;
##   3) 订阅者按快照广播 —— 与本帧系统顺序无关(系统内 emit 一律本帧末可见)。
func _dispatch_events() -> void:
	_event_mutex.lock()
	var snapshot := {}
	for type in _event_queues:
		var queue: Array = _event_queues[type]
		if queue.is_empty():
			continue
		snapshot[type] = queue.duplicate()
		queue.clear()
	_event_mutex.unlock()
	# 双缓冲交换: 未取走的旧事件随之丢弃, 与"每帧一批"语义一致。
	_event_prev = snapshot
	for type in snapshot:
		var handlers: Array = _event_subscribers.get(type, [])
		for payload in snapshot[type]:
			for h in handlers:
				h.call(payload)

# ============================================================

## 序列化整个世界的组件数据 → Dictionary, 可交给 SaveTool.save_data 存档。
func serialize() -> Dictionary:
	return _core.serialize()

## 组件需先 register_component(名称一致)再调用。
func deserialize(data: Dictionary) -> Array:
	var ids: Array = _core.deserialize(data)
	_world_version += 1  # 批量重建, 无法精确追踪 → 全局失效
	return ids

func debug_stats() -> Dictionary:
	return _core.debug_stats()

## 压缩空 archetype 块: 长跑游戏反复刷怪/死亡后空块会越积越多, 聚合与遍历每帧都得跳过它们。
## 块下标会重建 ⇒ 匹配缓存/迁移图自动失效, 下一次查询重扫一次。返回移除的块数。
func compact_archetypes() -> int:
	_struct_mutex.lock()
	var removed: int = _core.compact_archetypes()
	if removed > 0:
		_world_version += 1
	_struct_mutex.unlock()
	return removed

# ============================================================

## 条件过滤批量运算: 仅对满足全部条件的实体执行 op 运算。
## comp 可传组件类(Script)或类名(String); op 取 CondOp(LT/LE/GT/GE/EQ/NE)。
func batch_apply_where(anchor, must: Array, op_comp, op_field: StringName,
		op: int, factor: float, addend: float, conditions: Array) -> int:
	var an := resolve_component_name(anchor)
	var ocn := resolve_component_name(op_comp)
	_record_access(an)
	_record_access(ocn)
	for mn in _names(must):
		_record_access(mn)
	for c in conditions:
		_record_access(resolve_component_name(c.get("comp", &"")))
	_mark_dirty(ocn)
	return _core.batch_apply_where(an, _names(must),
		ocn, op_field, op, factor, addend, _normalize_conds(conditions))

## 统计满足条件的实体数量(纯查询, 不修改数据)。
func batch_count_where(anchor, must: Array, conditions: Array) -> int:
	var an := resolve_component_name(anchor)
	_record_access(an)
	for mn in _names(must):
		_record_access(mn)
	for c in conditions:
		_record_access(resolve_component_name(c.get("comp", &"")))
	return _core.batch_count(an, _names(must), _normalize_conds(conditions))

## 批量收集: 单次遍历匹配 anchor+must(不含 without)的实体, 同时判定多组条件。
func batch_collect(anchor, must: Array, without: Array, groups: Array) -> Array:
	var an := resolve_component_name(anchor)
	_record_access(an)
	for mn in _names(must):
		_record_access(mn)
	for mn in _names(without):
		_record_access(mn)
	var norm_groups: Array = []
	for g in groups:
		for c in g:
			_record_access(resolve_component_name(c.get("comp", &"")))
		norm_groups.append(_normalize_conds(g))
	return _core.batch_collect(an, _names(must), _names(without), norm_groups)

## 条件已规范化时用它, 跳过 _normalize_conds(配合 ECSQuery.get_norm_conditions 缓存)。
func batch_collect_norm(anchor, must: Array, without: Array, norm_groups: Array) -> Array:
	var an := resolve_component_name(anchor)
	_record_access(an)
	for mn in _names(must):
		_record_access(mn)
	for mn in _names(without):
		_record_access(mn)
	return _core.batch_collect(an, _names(must), _names(without), norm_groups)

## 对预收集的行集做标量批量动作(跳过收集, 复用 batch_collect 的行集)。
func batch_apply_rows(anchor, rows: PackedInt32Array, op_comp, op_field: StringName,
		op: int, factor: float, addend: float) -> int:
	var an := resolve_component_name(anchor)
	var ocn := resolve_component_name(op_comp)
	_record_access(an)
	_record_access(ocn)
	_mark_dirty(ocn)
	return _core.batch_apply_rows(an, rows, ocn, op_field, op, factor, addend)

## 对预收集的行集做列间动作: 目标列 = 目标列 OP (src列 * factor + addend)。
func batch_apply_col_rows(anchor, rows: PackedInt32Array, op_comp, op_field: StringName,
		src_comp, src_field: StringName, op: int, factor: float, addend: float) -> int:
	var an := resolve_component_name(anchor)
	var ocn := resolve_component_name(op_comp)
	var scn := resolve_component_name(src_comp)
	_record_access(an)
	_record_access(ocn)
	_record_access(scn)
	_mark_dirty(ocn)
	return _core.batch_apply_col_rows(an, rows, ocn, op_field, scn, src_field, op, factor, addend)

## 一次跨语言执行多个动作, 免逐动作跨语言调用。
func batch_apply_actions(anchor, rows: PackedInt32Array, actions: Array) -> int:
	var an := resolve_component_name(anchor)
	_record_access(an)
	_mark_dirty(an)
	return _core.batch_apply_actions(an, rows, actions)

## comp(Script/String) → 类名 String, 便于 C++ 解析
func _normalize_conds(conditions: Array) -> Array:
	var out: Array = []
	for c in conditions:
		var d := {}
		d["comp"] = resolve_component_name(c.get("comp", &""))
		d["field"] = str(c.get("field", &""))
		d["op"] = int(c.get("op", 0))
		d["value"] = c.get("value", 0.0)
		out.append(d)
	return out

# ============================================================

## 创建 prefab 模板实体(带模板标记, 不参与普通查询/序列化)。
func create_prefab() -> int:
	return _core.create_prefab()

func is_prefab(entity: int) -> bool:
	return _core.is_prefab(entity)

## 给 prefab 模板添加组件并设置初始字段值。
func prefab_add(prefab: int, component, values: Dictionary) -> bool:
	register_component(component) if component is Script else null
	var name := resolve_component_name(component)
	if name != &"":
		_bump_comp(name)
	return _core.prefab_add(prefab, name, values)

## 批量实例化: 复制 prefab 的组件结构与字段值到 count 个新实体。
func instantiate(prefab: int, count: int, overrides: Dictionary = {}) -> Array:
	# overrides 的 key 可能是 Script, 归一化为类名
	var norm_overrides := {}
	for k in overrides:
		norm_overrides[resolve_component_name(k)] = overrides[k]
	_world_version += 1  # 批量生成实体 + 组件, 无法精确追踪 → 全局失效
	return _core.instantiate(prefab, count, norm_overrides)

## 便捷: 从 ECSPrefabDef 配置构建 prefab 模板, 返回 prefab 实体 ID。
func build_prefab(def: ECSPrefabDef) -> int:
	if def == null:
		return -1
	var prefab := create_prefab()
	if prefab < 0:
		return -1
	for inst in def.component_instances:
		if inst == null:
			continue
		var comp_script: Script = inst.get_script()
		if comp_script == null:
			continue
		var fields: Dictionary = ECSNative.collect_values(inst)
		prefab_add(prefab, comp_script, fields)
	return prefab

## 便捷: 从配置直接批量生成实体(构建 prefab + 实例化)。
func spawn_from_def(def: ECSPrefabDef, count: int = 1, overrides: Dictionary = {}) -> Array:
	var prefab := build_prefab(def)
	if prefab < 0:
		return []
	return instantiate(prefab, count, overrides)

# ============================================================

## ⚠️ 会覆盖各系统自己的 enabled: 恢复时一律置 true, 原本手动关掉的系统会被一起打开。
func set_paused(paused: bool) -> void:
	scheduler().set_paused(paused)