@tool
## 世代 —— 一段逻辑「第几轮运行」的身份, 供跨 await 的检查点判定是否已被新一代顶掉。
class_name Generation extends RefCounted

## 旧世代的快照随之作废。
signal advanced(gen: int)

var _gen := 0

## 作废此前取出的所有快照。
func next() -> int:
	_gen += 1
	advanced.emit(_gen)
	return _gen

func snapshot() -> int:
	return _gen

func is_current(gen: int) -> bool:
	return gen == _gen

## 检查点的常用写法。
func is_stale(gen: int) -> bool:
	return gen != _gen
