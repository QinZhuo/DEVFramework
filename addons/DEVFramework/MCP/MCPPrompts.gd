@tool
extends RefCounted

## ======= prompts(工作流入口) =======
## 与"工具"分工不同: 工具是模型自动挑的原子动作, prompt 是**人**主动点选的整段工作流。
## 本框架的工具组合有明确顺序(先观测再改、改完必验证), 这些顺序写在 prompt 里比写进
## 每个工具描述更省上下文, 也更容易被人直接发起。
##
## 新增一条只改 PROMPTS 表: 名称/参数/正文都在一处, list 与 get 都从它派生。

## 每条: name / title / description / arguments([{name, description, required}]) / body
## 正文里 {{arg}} 会被替换; 未提供的参数按"未指定"处理, 让模型自己取默认。
const PROMPTS := [
	{
		"name": "first_contact",
		"title": "首次接入: 摸清这个项目",
		"description": "新会话开场用。一次性拿到当前项目/实例/场景/运行状态, 而不是逐个工具试探。",
		"arguments": [],
		"body": """先建立全局认知, 不要修改任何东西:
1. `whoami` —— 我是谁、连的是哪个实例、注册表有几个工具、有没有坏脚本。
2. `get_project_info(section=settings)` —— 主场景、autoload、图层命名。
3. `get_editor_activity` —— 当前打开的场景、选中节点、游戏是否在跑。
4. 需要时 `get_scene_tree` 只看两层, 不要一次拉整片子树。
把结论用三句话讲清楚: 这是什么项目、当前编辑器在干什么、下一步能做什么。""",
	},
	{
		"name": "diagnose_crash",
		"title": "诊断崩溃/报错",
		"description": "崩溃或脚本报错后的取证顺序: 先取证再改代码, 避免重启把现场冲掉。",
		"arguments": [
			{"name": "symptom", "description": "现象一句话(崩溃/黑屏/报错信息)", "required": false},
		],
		"body": """症状: {{symptom}}
按取证优先的顺序做, 不要先改代码:
1. `crash_report(scope=full)` —— 最近一次非正常退出、存活时长、故障模块@偏移。连续两次模块+偏移相同 = 同一个 bug 没修好。
2. `get_logs(process=game, kind=error, max=50)` —— 游戏侧脚本错误栈。
3. 若游戏被断点暂停(工具回 error_category=game_breaked): 先 `get_logs` 取栈, 再 `game_control(action=continue)` 或 `stop`。
4. 定位到文件后用 `read_file` + `search_symbols` 找调用点, 改完 `validate` 校验语法再 `game_control(action=start)` 复现。
汇报必须包含: 故障点(文件:行)、直接原因、修复动作、验证结果。""",
	},
	{
		"name": "add_system",
		"title": "按框架约定新增 System/Tool",
		"description": "在 DEVFramework 里加一个 ECS System 或 Core/Tool 工具类, 沿用现有目录与命名约定。",
		"arguments": [
			{"name": "name", "description": "要新增的类名(如 DamageSystem)", "required": true},
			{"name": "kind", "description": "System / Tool / Def / View", "required": false},
		],
		"body": """新增: {{name}}(类型: {{kind}})
1. 先用 `search_symbols(query="ECSSystem")` / `read_file` 看同类实现的骨架, 抄结构不抄逻辑。
2. 目录约定: ECS → addons/DEVFramework/ECS/System; 通用工具 → Core/Tool; 数据定义 → 对应模块/Def。
   文件头一律 `@tool` + `extends RefCounted`(或框架对应基类), 全局单例类才写 `class_name`。
3. 写完 `validate(path=...)` 确认可编译; 新增 `class_name` 需要 `restart_editor` 才被引擎识别。
4. 若新类是编辑器可见工具, 记得在对应 EditorScript 注册点挂上。
不要顺手改无关文件; 不要新增抽象层, 只写这次需要的那一个类。""",
	},
	{
		"name": "fix_failing_test",
		"title": "跑测试并修到全绿",
		"description": "跑 Scripts/Test 下的用例, 按失败信息定位并修复, 直到全绿。",
		"arguments": [
			{"name": "script", "description": "脚本名子串; 留空=fast 全量", "required": false},
		],
		"body": """目标: {{script}} 的用例全绿。
1. `run_tests(process=editor, script="{{script}}")` —— 长任务, 返回 job_id 就用 `job_wait` 轮询到 running=false。
2. 读 failures: 每个失败都有 file:line 与断言原文。先判断是"代码错"还是"断言过期", 别直接改断言。
3. 修完再跑同一个脚本; 连续两次同点失败说明修错了方向, 停下来重新读断言。
4. 全绿后用 `whoami` 确认没有 broken_scripts, 再收尾。
汇报: 通过数/总数、改了什么、为什么改。""",
	},
	{
		"name": "review_session_changes",
		"title": "复查本次会话改了什么",
		"description": "在收尾前清点: 哪些文件/场景被改、哪些改动没保存、哪些副作用没有回滚。",
		"arguments": [],
		"body": """清点本次会话的全部改动, 只读不写:
1. `whoami` —— 本次会话的调用统计与注册表健康。
2. `get_logs(process=editor, contains="工具调用")` —— 若开了入参日志, 这里是调用流水。
3. 对被改过的场景: `get_editor_activity` 看是否有未保存修改; 有则说明"需要 save 才会落盘"。
4. 对被改过的脚本: `script_status` 确认磁盘与进程内版本是否一致(不一致 = 需要 restart 或 refresh_tools)。
输出三张清单: 已落盘、仅内存(需保存)、有副作用未回滚(可撤销的说明撤销方式)。""",
	},
	{
		"name": "multi_instance_recovery",
		"title": "多实例连错了/找不到实例",
		"description": "同时开了多个项目或多个游戏进程时, 定位自己连的是谁、该用哪个 instance。",
		"arguments": [],
		"body": """按顺序排查, 不要盲试 instance 参数:
1. `list_instances` —— 每个实例的 uid(项目名#pid)、instance_id、端口、角色(editor/game)、是否中枢。
2. `whoami` —— 本次请求实际落在哪个进程(结果末尾的 `[target: ...]` 是权威答案)。
3. 选目标: 优先用 uid 或端口; instance_id 在同项目多开时不唯一, 会报歧义。
4. 默认目标(use_instance 设过的)离线时会**拒绝执行**而不是退回本实例 —— 这是为防改错项目, 不是 bug。
结论要说明: 我要改哪个项目、用哪个标识、为什么这个标识不会撞。""",
	},
	{
		"name": "profile_frame",
		"title": "定位掉帧/卡顿",
		"description": "用 perf 采样与日志定位掉帧来源, 并区分「测量不可信」与「真的慢」。",
		"arguments": [],
		"body": """目标: 找出帧时间的主要来源。必须在游戏进程测(编辑器进程被空闲节流, 数字无意义)。
1. `game_control(action=start)` 起游戏; 等调试线就绪。
2. `perf(process=game, action=fps, frames=600)` —— 看 p50/p95/p99 与 fps_1pct_low; CV>10% 说明测量本身不可信, 先排除环境。
3. `perf(process=game, action=snapshot)` 看当前 draw call / 对象数 / 内存。
4. 需要逐系统耗时用 ECS 调试器或 `get_logs(process=game)` 里的 tick 日志。
汇报: 瓶颈在哪一层(CPU 逻辑/绘制/加载)、证据数字、建议动作(先给最省的改法)。""",
	},
	{
		"name": "import_asset",
		"title": "导入资源并核对",
		"description": "新增/替换资源后的标准流程: 导入 → 等重扫 → 核对引用。",
		"arguments": [
			{"name": "path", "description": "资源路径(res://...)", "required": true},
		],
		"body": """资源: {{path}}
1. `list_dir(path=父目录)` 确认文件已在磁盘上(编辑器只认扫到的文件)。
2. 需要重建缓存时 `reimport(path={{path}})`; 之后等编辑器重扫完成再继续(重扫期间改动工具会回 EDITOR_BUSY)。
3. `find_resource_users(path={{path}})` 看谁在用它 —— 改名/替换前必须确认影响面。
4. 导入设置要改时用 `resource_inspect` 先看当前配置, 再决定是否动 .import。
不要在没有影响面清单时执行 move_file / delete_file。""",
	},
	{
		"name": "add_def_resource",
		"title": "新增 Def/配置资源",
		"description": "按配置驱动约定新增一个 .tres 定义并接到使用点。",
		"arguments": [
			{"name": "def", "description": "Def 类名(如 TagDef)", "required": true},
		],
		"body": """新增一个 {{def}} 资源:
1. 读现有同类 .tres 与脚本: `resource_inspect(path=...)` 看清楚导出属性与嵌套资源。
2. `create_resource(path=..., script={{def}}, properties={...})` 创建; 属性名必须是导出名。
3. `find_resource_users` 找到加载点, 确认新资源会被扫到(有些模块要求放在指定目录)。
4. `validate(kind=resource, path=...)` 确认可加载。
约定: 一个 Def 一个文件; 不要在代码里硬编码资源路径, 走既有加载入口。""",
	},
]


## prompts/list 的响应体(服务端统一补 ttlMs/cacheScope)。
static func list_all() -> Array:
	var out: Array = []
	for p in PROMPTS:
		var entry := {
			"name": str(p["name"]),
			"title": str(p.get("title", "")),
			"description": str(p.get("description", "")),
		}
		var args: Array = p.get("arguments", [])
		if not args.is_empty():
			entry["arguments"] = args
		out.append(entry)
	return out


## prompts/get: 返回 {description, messages:[{role, content}]}; 未知名称返回空字典。
## 名字不叫 get: 本模块以脚本对象形式被调用, get 会撞上 Object.get(property)。
static func prompt(name: String, args: Dictionary) -> Dictionary:
	for p in PROMPTS:
		if str(p["name"]) != name:
			continue
		return {
			"description": str(p.get("description", "")),
			"messages": [{
				"role": "user",
				"content": {"type": "text", "text": _render(str(p.get("body", "")), args)},
			}],
		}
	return {}


## 参数补全候选。只有"取值可枚举"的参数才给(其余返回空, 由客户端自由输入)。
static func complete(arg_name: String, value: String) -> Array:
	var seeds: Array = []
	match arg_name:
		"kind":
			seeds = ["System", "Tool", "Def", "View"]
		"process":
			seeds = ["editor", "game"]
	var lower := value.to_lower()
	var out: Array = []
	for s in seeds:
		if lower.is_empty() or str(s).to_lower().begins_with(lower):
			out.append(s)
	return out


## {{arg}} 替换。未提供的参数保留占位并标注, 让模型知道这里需要自己判断。
static func _render(body: String, args: Dictionary) -> String:
	var text := body
	for key in args:
		var v := str(args[key])
		text = text.replace("{{%s}}" % str(key), v if not v.is_empty() else "(未指定, 按当前项目自行判断)")
	# 有参数但没传: 保留的占位符统一改写成提示语, 避免模型把 "{{x}}" 当成要输出的内容。
	var open := text.find("{{")
	while open != -1:
		var close := text.find("}}", open)
		if close == -1:
			break
		text = text.substr(0, open) + "(未指定, 按当前项目自行判断)" + text.substr(close + 2)
		open = text.find("{{")
	return text
