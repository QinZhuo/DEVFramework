class_name NetSchema extends RefCounted

## 同步模式声明: 明确"哪些组件的哪些字段要上网"。
##
## 为什么不直接序列化整个 ECSWorld: 全量存档会带上实体 id、行号、内部结构,
## 既浪费带宽又跟本地实体分配顺序耦合。联机只需要"这一帧变了什么值"。
##
## 字段顺序是协议的一部分 —— 两端必须用同一份 schema, 否则解出的值会错位。

## 支持的字段类型(编码方式不同, 必须显式声明)
const T_INT := 0        ## 变长有符号整数
const T_FLOAT := 1      ## 32 位浮点(够用; 位置精度由量化层控制)
const T_BOOL := 2       ## 1 bit
const T_VECTOR2 := 3    ## 2 × float32(精确但占 8 字节)
const T_VECTOR3 := 4    ## 3 × float32
## 量化的 Vector2: 2 × uint16, 只占 4 字节 —— 带宽直接减半。
## 适用于坐标类字段(位置/速度)。超出量程会被钳到边界。
const T_VECTOR2Q := 5

## [{name: StringName, script: Script, fields: [{name, type}], comp_name: StringName}]
var _components: Array = []
var _by_name := {}


## 声明一个要同步的组件。
## [param fields] 形如 {&"pos": NetSchema.T_VECTOR2, &"hp": NetSchema.T_INT}
func register(script: Script, fields: Dictionary) -> bool:
	if script == null or fields.is_empty():
		return false
	var comp_name := NetSchema._component_name_of(script)
	if comp_name == &"" or _by_name.has(comp_name):
		return false
	var fl: Array = []
	for fname in fields:
		fl.append({name = StringName(fname), type = int(fields[fname])})
	var entry := {name = comp_name, script = script, fields = fl, comp_name = comp_name}
	_components.append(entry)
	_by_name[comp_name] = entry
	return true


## 组件数量
func size() -> int:
	return _components.size()


## 按声明顺序取组件表
func get_components() -> Array:
	return _components


## 按名字取组件声明; 未声明返回空字典
func get_component(comp_name: StringName) -> Dictionary:
	return _by_name.get(StringName(comp_name), {})


## 该组件是否有同步声明
func has(comp_name) -> bool:
	return _by_name.has(StringName(comp_name))


## 生成一个"空快照"骨架, 便于两端对齐结构
func describe() -> String:
	var parts: Array[String] = []
	for c in _components:
		var fs: Array[String] = []
		for f in c.fields:
			fs.append("%s:%d" % [f.name, f.type])
		parts.append("%s(%s)" % [c.name, ", ".join(fs)])
	return " | ".join(parts)


## 从脚本取全局类名; 没有 class_name 时退回文件名
static func _component_name_of(script: Script) -> StringName:
	var g := String(script.get_global_name())
	if not g.is_empty():
		return StringName(g)
	var path := script.resource_path
	var base := path.get_file().get_basename()
	return StringName(base)
