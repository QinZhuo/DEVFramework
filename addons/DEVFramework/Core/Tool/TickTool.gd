class_name TickTool extends RefCounted

## 物理 tick 步进队列 —— 让"同一 tick 内多个等待恢复的先后"变成**确定**的。
## 宿主每物理 tick 末尾调 tick() 一次; 等待者用 defer(lane, 动作) 登记本 tick 结尾执行的动作;
## 派发按 lane 升序、同 lane 先登记先执行, 且在本 tick 内完成。lane 必须是记录意图的纯函数。

## 条目只进不出 ⇒ 驱动者已不再被调用。
const BACKLOG_WARN := 512

static var _driven := false
static var _warned := false
static var _backlog_warned := false
## 防止被派发的动作间接再调 tick() 导致同一批派发两次。
static var _flushing := false
static var _seq := 0
static var _queue: Array = []


## 唯一接线点。
static func tick() -> void:
	_driven = true
	if _flushing or _queue.is_empty():
		_seq = 0
		return
	_flushing = true
	_backlog_warned = false
	var due := _queue
	_queue = []
	# 序号**每 tick 归零**: 排序只在同一 tick 内有意义。
	_seq = 0
	due.sort_custom(func(a, b):
		return int(a[0]) < int(b[0]) if int(a[0]) != int(b[0]) else int(a[1]) < int(b[1]))
	for e in due:
		var action: Callable = e[2]
		# 持有对象已释放 ⇒ 跳过(不是错误)。
		if action.is_valid():
			action.call()
	_flushing = false


static func defer(lane: int, action: Callable) -> void:
	if not _driven:
		if not _warned:
			_warned = true
			LogTool.warn("步进", "TickTool 未被驱动（无人调用 tick()）⇒ defer 退回立即执行，顺序不再受控")
		action.call()
		return
	if not _backlog_warned and _queue.size() >= BACKLOG_WARN:
		_backlog_warned = true
		LogTool.warn("步进", "队列积压 %d 条：驱动者（TickTool.tick()）是否已停？" % _queue.size())
	_seq += 1
	_queue.append([lane, _seq, action])


## 每回合/每场开始前: 避免上一轮遗留步进漏到下一轮。
static func clear() -> void:
	_queue = []
	_seq = 0


## 切场景; 新场景忘了接线仍然会告警。
static func reset() -> void:
	clear()
	_driven = false
	_warned = false
	_backlog_warned = false
