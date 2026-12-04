extends RefCounted

## 并行跑测试: 按文件分组起多个 headless 子进程, 再合并结果。
## 按文件而非按用例分组: 拆开单文件内的用例会掩盖"用例之间有顺序依赖"这类真问题,
## 而单文件内用例多是毫秒级, 拆分收益远小于每进程约 3s 的启动成本。
## 负载均衡用 PerfTool 的历史耗时(LPT 贪心), 没有历史时退化成轮询分配。

const PROCESS_TIMEOUT_MS := 900_000

## 一次并行跑的配置。
class Plan extends RefCounted:
	var bins: Array = []          ## Array[Array[String]]，每个元素是一批要跑的文件选择器
	var max_procs := 1

## 按历史耗时把 `files` 分成 `n` 批, 尽量让各批总耗时接近。
## 返回 Array[Array[String]], 每个子数组可直接喂给 --script。
static func build_bins(files: Array, n: int) -> Array:
	var count := maxi(1, mini(n, files.size()))
	var bins: Array = []
	for i in count:
		bins.append([])
	if files.is_empty():
		return bins

	# 按历史耗时降序(没有历史的按 0 算, 排后面)
	var weighted: Array = []
	for f in files:
		var name := str(f)
		var key := "test:%s::" % name.get_file()
		weighted.append([name, _file_weight(name)])
	weighted.sort_custom(func(a, b): return a[1] > b[1])

	# LPT: 每次把最重的文件丢进累计最轻的批次
	var loads: Array = []
	loads.resize(count)
	loads.fill(0.0)
	for item in weighted:
		var lightest := 0
		for i in count:
			if loads[i] < loads[lightest]:
				lightest = i
		bins[lightest].append(item[0])
		loads[lightest] += float(item[1])

	# 去掉空批次（文件数少于进程数时会出现）
	var out: Array = []
	for b in bins:
		if not b.is_empty():
			out.append(b)
	return out

## 某文件的预计耗时权重。
## 优先用 PerfTool 的历史耗时; 没历史(新脚本/换机器)的文件若按 0 算, 分配会退化成
## "有记录的挤一起、没记录的全堆一批"。所以退路用脚本字节数近似: 用例数与文件大小强相关,
## 不精确, 但足以把 4/5/123/173 那种极端分布拉平。
static func _file_weight(selector: String) -> float:
	var prefix := "test:%s::" % selector.get_file()
	var total := 0.0
	var any := false
	var all: Dictionary = PerfTool.history_all()
	for k in all:
		if str(k).begins_with(prefix):
			total += float((all[k] as Dictionary).get("ms", 0.0))
			any = true
	if any and total > 0.0:
		return total
	# 没历史: 按脚本字节数估一个**毫秒量级**的权重。系数取 4ms/KB
	# (实测常规测试文件"加载+执行"大致是这个量级, 59KB 的中位文件约 200~300ms)。
	# 必须与有历史文件的毫秒同尺度: 若返回"字节数/1024"(20KB→20) 而历史是 4430,
	# LPT 会把所有无历史文件当成最轻的全塞进同一批, 那批就成了最慢的。
	var f := FileAccess.open(selector, FileAccess.READ)
	if f == null:
		return 1.0
	var n := f.get_length()
	f.close()
	return maxf(1.0, float(n) / 1024.0 * 4.0)

## 拼成 `--script` 能吃的逗号选择器
static func join_selector(names: Array) -> String:
	var parts: Array = []
	for n in names:
		parts.append(str(n).get_basename())
	return ",".join(parts)
