@tool
extends RefCounted

## ======= 工具契约: 请求 schema 工厂 + 入参校验 =======

## search_symbols 的 kind 合法取值(schema enum 与 handler 校验共用)。
const SEARCH_KIND := ["all", "function", "variable", "class", "signal", "export", "shader", "node", "resource", "ref"]

## 进程维度工具的 process 合法取值(schema enum 与 handler 校验共用)。
const PROCESS := ["editor", "game"]

## ======= schema 工厂 =======

## 进程维度工具共用的 process 参数(必填)。
static func process_arg(desc: String = "") -> Dictionary:
	return {
		"type": "string",
		"enum": PROCESS,
		"description": desc if not desc.is_empty() else "进程: editor=编辑器; game=游戏(需在跑)。必填。",
	}

static func str_arg(desc: String) -> Dictionary:
	return {"type": "string", "description": desc}

## 通用文件路径描述(多处文案相同)。
const _FILE_PATH_DESC := "文件路径(res:// 或 user://)"

static func no_arg() -> Dictionary:
	return {"type": "object", "properties": {}}

## code 参数的默认文案, 集中在此以免转发层再抄一份。
const _CODE_ARG_DEFAULT := "GDScript 方法体(缩进自动处理)"

static func code_arg(desc: String = "") -> Dictionary:
	return str_arg(desc if not desc.is_empty() else _CODE_ARG_DEFAULT)

static func code_timeout_arg() -> Dictionary:
	return {"type": "integer", "description": "含 await 时的等待上限毫秒(默认 8000, 上限 15000)"}

static func dry_run_arg() -> Dictionary:
	return {"type": "boolean", "description": "true=只预演, 返回将发生什么而不落改动。默认 false"}

## 单路径工具 schema(with_dry_run=true 时附带 dry_run)。
static func file_path(path_desc: String, with_dry_run: bool = false) -> Dictionary:
	var props := {"path": str_arg(path_desc)}
	if with_dry_run:
		props["dry_run"] = dry_run_arg()
	return {"type": "object", "properties": props, "required": ["path"]}

## read_file: path + 字符游标 + probe(只探测存在性, 不值得为它常驻一个工具)。
static func read_file() -> Dictionary:
	return {"type": "object", "properties": {
		"path": str_arg(_FILE_PATH_DESC),
		"probe": {"type": "boolean", "description": "true=只探存在性与大小/hash, 不读正文"},
		"offset": {"type": "integer", "minimum": 0, "description": "起始字符下标(不是字节)。默认 0"},
		"limit": {"type": "integer", "minimum": 0, "description": "本次最多返回的字符数, 默认 0=不限(仍受输出上限约束); 截断时按 next_char_offset 续读"},
		"if_match": {"type": "string", "description": "上次的 content_hash: 相同则只回 {unchanged:true}(省 token), 不同则照常回正文"},
	}, "required": ["path"]}

## 文件写入 schema(mode 决定覆盖还是追加, if_match 决定是否允许覆盖别人的改动)。
static func write_content() -> Dictionary:
	return {"type": "object", "properties": {
		"path": str_arg(_FILE_PATH_DESC),
		"content": {"type": "string", "description": "要写入/追加的内容"},
		"mode": {"type": "string", "enum": ["overwrite", "append"], "description": "默认 overwrite=整份覆盖(不可撤销); append=追加"},
		"if_match": {"type": "string", "description": "前置条件: 上次的 content_hash / \"*\"=须存在 / \"absent\"=须不存在。不满足则零写入并回 conflict(带 current_hash)"},
		"dry_run": dry_run_arg(),
	}, "required": ["path", "content"]}

## 调用方标识(可选)。默认由服务器从 _meta 里的 clientInfo 推导, 客户端没自报时统一为 shared;
## 那种情况下显式传它才能让"谁的 job / 谁能取消"成立。
static func actor_arg() -> Dictionary:
	return {"type": "string", "description": "调用方标识; 默认取 clientInfo, 未自报为 shared。多代理共用实例时显式传"}


## eval_code 的完整 schema: 唯一一个内联 schema, 与其它工具共用同一套字段工厂 —— 放在这里而不是注册处, 免得两处风格漂移。
static func eval_code_schema() -> Dictionary:
	return {"type": "object", "properties": {
		"process": process_arg(),
		"code": code_arg(),
		"timeout_ms": code_timeout_arg(),
		"auto_resume": {"type": "boolean", "description": "仅 process=game: 断点暂停时先 continue 再执行。默认 false"},
		"allow_stale": {"type": "boolean", "description": "跳过新旧代码闸门(仅供只读排查, 写操作别用)。默认 false"},
	}, "required": ["process"]}


## 一次性凭据(启动任务/游戏时返回): 身份不可验证(shared)时它是"这东西是我起的"的唯一证明, 且比 actor 更可信 —— 不依赖客户端是否自报 clientInfo。
static func token_arg(what: String) -> Dictionary:
	return {"type": "string", "description": "%s 返回的一次性凭据; 带上即可证明归属, 传错会被拒" % what}


## 强制覆盖前置校验(默认 false)。逃生口: 只在调用方**确认过要覆盖别人改动**时才能用。
static func force_arg(what: String) -> Dictionary:
	return {"type": "boolean", "description": "默认 false。%s时才跳过前置校验; 确认要覆盖对方改动再用" % what}


## 共享文件(project.godot 等)的 if_match: 与 write_file 同一套三形态(hash / "*" / "absent")。
static func if_match_arg(target: String) -> Dictionary:
	return {"type": "string", "description": "前置条件: %s 的 content_hash / \"*\"=须存在 / \"absent\"=须不存在; 不满足则零写入并回 conflict" % target}


## 场景游标前置条件(可选)。与 node_path() 并列而不是塞进它: 只读工具不需要它。
static func scene_expect() -> Dictionary:
	return {"type": "string", "description": "前提: 你以为的当前场景(res://); 不符则零改动并回 conflict(带 scene_current)"}


## 场景内节点路径参数(读/写/调方法/删节点共用)。
static func node_path() -> Dictionary:
	return str_arg("节点路径(编辑场景内), 如 'Main' 或 'Main/Player'")

## clear_logs: 与 get_logs 同域, 但参数集不同(它是"清"), 故不复用 logs()。
static func clear_logs() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"process": process_arg("清哪个进程的缓冲: editor=编辑器进程; game=游戏进程(需游戏运行; 导出运行时=本进程)。必填。"),
			"scope": {"type": "string", "enum": ["all", "logs", "errors"], "description": "清理范围, 默认 all"},
		},
		"required": ["process"],
	}

## get_logs 的 schema: 该工具独有参数(extra)在前, 游标参数在后, 同名以游标参数为准。
static func logs(default_max: String, unit: String, extra: Dictionary = {}) -> Dictionary:
	var props := extra.duplicate(true)
	props["max"] = {"type": "integer", "minimum": 1, "description": "最多条数(合并后), 默认 %s" % default_max}
	props["since"] = {"type": "integer", "description": "游标(上次的 next): 只回此位置之后的%s; 默认 0=全量" % unit}
	props["contains"] = {"type": "string", "description": "按 message 子串过滤(区分大小写); 过滤先于 max 截断"}
	props["merge"] = {"type": "boolean", "description": "合并连续重复%s, 默认 true" % unit}
	return {"type": "object", "properties": props}

## ======= 输入模拟工具(editor 代理版与 runtime 原生版共用同一份 schema) =======

static func simulate_click() -> Dictionary:
	return {"type": "object", "properties": {
		"ref": {"type": "string", "description": "元素引用(如 e3), 优先于 x/y: 2D 由服务端解析实时位置; 3D 在物体自身激活"},
		"x": {"type": "integer", "description": "X(窗口坐标); 无 ref 时用"},
		"y": {"type": "integer", "description": "Y(窗口坐标); 无 ref 时用"},
		"space": {"type": "string", "enum": ["window", "viewport"], "description": "x/y 的坐标系, 默认 window; viewport 按 content_scale 换算。子视口 UI 只能靠 ref"},
	}}

static func simulate_drag() -> Dictionary:
	return {"type": "object", "properties": {
		"from_x": {"type": "integer", "description": "起始X坐标"},
		"from_y": {"type": "integer", "description": "起始Y坐标"},
		"to_x": {"type": "integer", "description": "目标X坐标"},
		"to_y": {"type": "integer", "description": "目标Y坐标"},
	}, "required": ["from_x", "from_y", "to_x", "to_y"]}

static func simulate_key() -> Dictionary:
	return {"type": "object", "properties": {
		"key": {"type": "string", "description": "按键名称, 如 'space', 'enter', 'escape', 'a'-'z', '0'-'9'"},
		"pressed": {"type": "boolean", "description": "true=按下, false=释放, 默认 true"},
		"hold": {"type": "boolean", "description": "true=只按下不自动松开(要自己再发 pressed=false); 默认 false=点按(按下后立刻补一个松开事件)"},
	}, "required": ["key"]}

## 文本输入走控件的 insert_text_at_caret, 不逐字符注入按键: 后者要处理 IME、修饰键、
static func simulate_text() -> Dictionary:
	return {"type": "object", "properties": {
		"text": {"type": "string", "description": "要输入的文本"},
		"ref": {"type": "string", "description": "目标控件的 ref, 优先于 path"},
		"path": {"type": "string", "description": "节点路径(/root/... 或相对游戏场景根); 与 ref 二选一"},
		"submit": {"type": "boolean", "description": "输入后发一次回车(触发 text_submitted), 默认 false"},
		"replace": {"type": "boolean", "description": "true=先清空再输入(默认); false=光标处插入"},
	}, "required": ["text"]}

## 滚轮: 容器/列表滚动只能靠 WHEEL_UP/DOWN, 键盘翻页并不等价。
static func simulate_scroll() -> Dictionary:
	return {"type": "object", "properties": {
		"amount": {"type": "integer", "description": "格数, 正=向下, 负=向上。默认 1"},
		"ref": {"type": "string", "description": "目标控件 ref; 省略则用 x/y 或视口中心"},
		"x": {"type": "integer", "description": "X(窗口坐标); 无 ref 时用"},
		"y": {"type": "integer", "description": "Y(窗口坐标); 无 ref 时用"},
	}}

## ======= 入参校验(MCP 规范要求对所有工具入参做校验) =======

## 需要展开成普通 Array 而非原样接受的类型。
