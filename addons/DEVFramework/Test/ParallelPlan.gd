extends RefCounted

## 并行跑测试：按文件分组，起多个 headless 子进程同时执行，再合并结果。
##
## 为什么按**文件**而不是按用例分组：
## 同一个测试脚本里的用例共享脚本级静态状态（`static var`），
## 拆到不同进程会各自拿到一份干净副本 —— 表面上更"隔离"，
## 但也会掩盖"用例之间有顺序依赖"这类真问题，而且单文件内部用例通常都是毫秒级，
## 拆分收益远小于进程启动成本（每进程约 3s）。按文件分组既省进程数，
## 又保持"同一文件内的用例照常按原顺序执行"。
##
## 负载均衡用 `PerfTool` 的历史耗时：把最慢的文件先分配给最空的批次
## （LPT 贪心，最长处理时间优先）。没有历史时退化成轮询分配。

const PROCESS_TIMEOUT_MS := 900_000

## 一次并行跑的配置。
class Plan extends RefCounted:
	var bins: Array = []          ## Array[Array[String]]，每个元素是一批要跑的文件选择器
	var max_procs := 1            ## 同时最多几个子进程

## 按历史耗时把 `files` 分成 `n` 批，尽量让各批总耗时接近。
##
## 返回 Array[Array[String]]，每个子数组是一批文件名（不含 test_ 后缀，可直接喂给 --script）。
static func build_bins(files: Array, n: int) -> Array:
	var count := maxi(1, mini(n, files.size()))
	var bins: Array = []
	for i in count:
		bins.append([])
	if files.is_empty():
		return bins

	# 按历史耗时降序排（没有历史的按 0 算，排后面）
	var weighted: Array = []
	for f in files:
		var name := str(f)
		var key := "test:%s::" % name.get_file()
		weighted.append([name, _file_weight(name)])
	weighted.sort_custom(func(a, b): return a[1] > b[1])

	# LPT：每次把当前最重的文件丢进累计最轻的批次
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
##
## 优先用 PerfTool 的历史耗时；但没有历史的文件（新脚本、或换了机器）就没有可比性，
## 全靠历史会让分配退化成"有记录的挤一起、没记录的全堆一批"。
## 所以退路用**脚本字节数**近似 —— 用例数与文件大小强相关（每个用例几十行），
## 这个近似不精确，但足以把"48 个文件分 8 批"从 4/5/123/173 那种极端分布拉平。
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
	# 没历史：按脚本字节数估一个**毫秒量级**的权重。
	#
	# 早先这里返回 "字节数 / 1024"，注释说"跟毫秒同量级" —— 那是错的：
	# 20KB 的文件给 20，而有历史的文件给 4430，差 200 倍。
	# LPT 按权重降序装箱，于是所有无历史文件都被当成"最轻"，
	# 集中塞进同一批，那批就成了最慢的（实测 8 批 1.5s~7.6s，极差 6s，
	# 正好把并行赚到的抵消掉）。
	#
	# 系数取 4ms/KB：实测常规测试文件"加载+执行"大致在这个量级
	# （59KB 的中位文件约 200~300ms）。估不准没关系，**量级对**就行，
	# 关键是让它和有历史的文件在同一条尺度上比较。
	var f := FileAccess.open(selector, FileAccess.READ)
	if f == null:
		return 1.0
	var n := f.get_length()
	f.close()
	return maxf(1.0, float(n) / 1024.0 * 4.0)

## 把一批文件的名字拼成 `--script` 能吃的逗号选择器。
static func join_selector(names: Array) -> String:
	var parts: Array = []
	for n in names:
		parts.append(str(n).get_basename())
	return ",".join(parts)
