@tool
extends RefCounted

## ======= 大结果暂存: 摘要进上下文, 全文留在服务端 =======
## 超过输出上限的结果不再"截断丢弃", 而是把全文存进来只回一个 id;
## 模型需要细节时用 resources/read 读 godot://full/<id> 拿到同一份数据(不重算、不重跑工具)。

const CAP := 24
const TTL_MS := 900000
const MAX_CHARS := 4 * 1024 * 1024

static var _items := {}
static var _order: Array = []
static var _chars := 0
static var _seq := 0


static func put(text: String, tool_name: String) -> String:
	_sweep()
	_seq += 1
	var id := "%d-%d" % [Time.get_ticks_msec(), _seq]
	_items[id] = {"text": text, "at": Time.get_ticks_msec(), "tool": tool_name, "chars": text.length()}
	_order.append(id)
	_chars += text.length()
	while _order.size() > CAP or (_chars > MAX_CHARS and _order.size() > 1):
		_drop(str(_order[0]))
	return id


static func text_of(id: String) -> String:
	_sweep()
	var item: Variant = _items.get(id, null)
	return "" if item == null else str((item as Dictionary).get("text", ""))


## 指针的机器可读描述: 让模型知道这份全文是什么、多大、会不会过期。
static func describe(id: String) -> Dictionary:
	var item: Variant = _items.get(id, null)
	if item == null:
		return {}
	var d: Dictionary = item
	var age_ms := Time.get_ticks_msec() - int(d.get("at", 0))
	return {
		"uri": "godot://full/%s" % id,
		"tool": str(d.get("tool", "")),
		"chars": int(d.get("chars", 0)),
		"ttl_left_ms": maxi(0, TTL_MS - age_ms),
	}


static func _drop(id: String) -> void:
	var item: Variant = _items.get(id, null)
	if item != null:
		_chars -= int((item as Dictionary).get("chars", 0))
		_items.erase(id)
	_order.erase(id)


static func _sweep() -> void:
	var now := Time.get_ticks_msec()
	for id in _order.duplicate():
		var item: Dictionary = _items.get(id, {})
		if now - int(item.get("at", 0)) > TTL_MS:
			_drop(str(id))
