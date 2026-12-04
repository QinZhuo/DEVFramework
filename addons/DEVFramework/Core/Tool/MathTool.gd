@tool
class_name MathTool extends RefCounted

## 10⁹ = 1,000,000,000。
const MAX_VALUE := 999_999_999

static func clamp_value(v: int) -> int:
	return clampi(v, 0, MAX_VALUE)

static func clamp_signed(v: int) -> int:
	return clampi(v, -MAX_VALUE, MAX_VALUE)

static func ceil_div(n: int, d: int) -> int:
	assert(d != 0, "MathTool.ceil_div: divisor cannot be zero")
	return ceili(n / float(d))

static func floor_div(n: int, d: int) -> int:
	assert(d != 0, "MathTool.floor_div: divisor cannot be zero")
	return floori(n / float(d))

## 整数结果, 向上取整。
static func percent_of(value: int, percent: float) -> int:
	return ceili(value * percent / 100.0)

## 整数结果, 四舍五入。
static func percent_round(value: int, percent: float) -> int:
	return roundi(value * percent / 100.0)

## 结果四舍五入。
static func remap_int(value: int, from_min: int, from_max: int, to_min: int, to_max: int) -> int:
	return roundi(remap(value, from_min, from_max, to_min, to_max))

## 内置 move_toward 只接受 float, 这里保证整数语义。
static func move_toward_int(current: int, target: int, step: int) -> int:
	if step <= 0:
		return current
	return int(move_toward(float(current), float(target), float(step)))
