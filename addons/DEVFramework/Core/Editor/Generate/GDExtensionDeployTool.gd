@tool
class_name GDExtensionDeployTool
extends RefCounted

## GDExtension 构建的"部署与声明"切片: 产物校验/改名保活/清理、universal 合并、

## 约束 1: 必须 extends RefCounted —— EditorScriptMenuTool 会把 extends…

var _host   # GDExtensionRebuild 实例
## 本次部署是否真的拿到了新库(直接改名 / 实盘兜底都算)。
## 只给 _stamp 用: 没拿到新库时绝不能改写指纹 —— 那等于把旧产物盖章成新的。
## 实测踩过: 一次被杀掉的编译留下一份更新的直出名库, 后续构建 make 认为无需重链,
## 部署回退到旧的规范名文件, 却照样把新指纹写了上去, 于是旧库被永久当成新鲜。
var _produced := false
var _probe: GDExtensionProbeTool   # 规范名/架构/声明解析等只读探测

## 部署: 默认名直出 → 实盘最新非常规名动态库 → 已存在规范名, 三级判定后统一**改名**为规范名
func _deploy(target_res: String, info: Dictionary, type: String, arch: String,
		out_dir_override := "", tgt := "") -> String:
	var out_dir: String = out_dir_override
	if out_dir == "" and not (info.get("out_dirs", []) as Array).is_empty():
		out_dir = String(info.get("out_dirs", [])[0])
	var target := tgt if tgt != "" else String(info.get("target", ""))
	var canonical := _probe._canonical_file(target, type, arch)
	_produced = false
	var actual := ""
	var direct := _probe._default_out_file(target)   # CMake 默认直出名(刚链接, mtime 最新, 内容必然新鲜)
	# 已知命名集合 = 默认名 + 本目标全部 类型×架构 规范名: 都是"声明/最终形态"文件,
	var known := PackedStringArray()
	if direct != "":
		known.append(direct)
	for t in GDExtensionProbeTool.GDEXT_TYPES:
		for a in GDExtensionProbeTool.GDEXT_ARCHS:
			known.append(_probe._canonical_file(target, t, a))
	# 默认名存在即可用, **不再要求它是"本次链接"的**(以前靠 mtime ≥ 编译启动来判断)。
	# 为什么不看 mtime: make 判断"库比 .o 新"就不重链, 这是完全正常的增量行为 ——
	# 此时盘上那个库确实就是当前代码的产物。指纹早在上一步就判过"该不该编",
	# 这里再审一次 mtime 只会造成"编译成功但部署失败"(实测: 删掉规范名后又点构建,
	# make 不重链 → 默认名文件不是本次时间戳 → 找不到产物 → 报部署失败)。
	# 唯一还需要 mtime 的地方是区分"刚链出来"与"上次留下的", 那只影响日志措辞。
	var direct_path := "" if direct == "" else String(out_dir).path_join(direct)
	if direct_path != "" and FileAccess.file_exists(direct_path):
		_produced = true
		var direct_fresh: bool = FileAccess.get_modified_time(direct_path) + 5.0 >= float(_host._build_started_unix)
		if not direct_fresh:
			_host._log("默认名产物是上一次链接留下的(make 判定无需重链, 属增量正常行为): ", direct)
		# 默认名存在 → 强制改名归位(覆盖可能残留的旧规范名, 杜绝陈旧命中)
		if _rename_lib(out_dir, direct, canonical):
			_host._log("产物规范命名: ", direct, " → ", canonical)
			actual = canonical
		else:
			_host._log("警告: 规范命名失败(文件可能被占用), 保留 ", direct, "; 声明同步将按实盘名对齐。")
			actual = direct
	else:
		# 默认名缺失/非本次产物 → 先实盘取本目标"最新"的非常规名动态库(刚链接完, 最新即本次
		actual = _probe._scan_dynamic_libs(out_dir, target, known)
		if actual != "":
			_produced = true
			_host._log("规范名产物未直出, 实盘取最新动态库: ", actual)
		elif FileAccess.file_exists(_host._abs(target_res)):
			actual = canonical   # 直出名即规范名(CMake 钉了 OUTPUT_NAME)
	if actual == "":
		_host._log("预期产物未生成: ", _host._abs(target_res))
		_host._log("请确认 CMakeLists 已钉 *_OUTPUT_DIRECTORY 直出目录, 并检查上方编译输出。")
		return ""
	if actual != canonical:
		if _rename_lib(out_dir, actual, canonical):
			_host._log("产物规范命名: ", actual, " → ", canonical)
			actual = canonical
	_host._log("产物已就位: ", _probe._abs_to_res(out_dir).path_join(actual))
	return actual

## 产物是否"就是当前这份内容编出来的" —— 只比内容指纹, 不比任何时间戳。
##
## 为什么不比时间戳: 产物/源码的 mtime 答不出"代码变没变"。git checkout 会把所有文件时间
## 刷新一遍, 拷贝、还原、部署也会; 而"本项目有没有构建缓存"答的是"这个项目编过没有"。
## 取决于这些, 就会出现"三个项目同一份源码各编一遍"(实测编出的 .obj 逐字节相同)。
##
## 指纹记在产物旁边(addons/<插件>/Native/<产物>.buildinfo), 而该目录在多个项目里往往是
## **同一个物理目录**(junction) —— 于是 A 项目编过, B 项目打开就是新鲜的, 不必再编。
func _up_to_date(target_res: String, out_dir: String, tgt: String, arch := "") -> bool:
	var art: String = _host._abs(target_res)
	if not FileAccess.file_exists(art):
		return false
	# 已部署的规范名产物必须是本架构: 共享输出目录下曾出现"arm64 名字里装 x86_64 代码",
	# 那种文件再新鲜也不能当可用产物复用。arch 为空(调用方未给)时不判。
	if arch != "":
		var real := _probe._binary_archs(art)
		if not real.is_empty() and not real.has(arch):
			_host._log("已部署产物实际架构是 %s(非 %s), 判定失效并重新构建: %s" % [", ".join(real), arch, target_res])
			return false
	var src_dir := GDExtensionProbeTool._native_src_dir_of(tgt)
	if src_dir == "":
		return false   # 查不到源码就无从证明新鲜, 宁可编一次
	var stamped := GDExtensionStampTool.read(art)
	if stamped == "":
		_host._log("产物没有构建指纹(尚未用本工具编译, 或指纹被删), 重编一次建立基线: ", target_res)
		return false
	var now := GDExtensionStampTool.compute(src_dir, tgt, _cmake_abs())
	if now == "":
		return false
	if now != stamped:
		_host._log("源码/编译参数/godot-cpp 构建脚本已变, 需要重编: ", target_res)
		return false
	return true

## 部署完成后重写指纹(只在这一步之后, 才能保证"有指纹 == 产物确实是这份内容编的")。
func _stamp(target_res: String, tgt: String) -> void:
	var art: String = _host._abs(target_res)
	var src_dir := GDExtensionProbeTool._native_src_dir_of(tgt)
	if src_dir == "":
		return
	var fp := GDExtensionStampTool.compute(src_dir, tgt, _cmake_abs())
	# 只有"这次真的产出了新库"才盖章。否则(编译被跳过、或产物回退到上次的规范名文件)
	# 把这次的指纹写上去, 等于给旧二进制发新身份证 —— 之后它对任何内容都判"新鲜"。
	if not _produced:
		return
	# 内容没变就不重写: 否则每次点构建都会刷新 sidecar 的 mtime, 白白制造"有变化"的假象。
	if fp == "" or fp == GDExtensionStampTool.read(art):
		return
	if GDExtensionStampTool.write(art, fp, String(Engine.get_version_info().get("string", ""))):
		_host._log("构建指纹已更新: ", art.get_file() + GDExtensionStampTool.SUFFIX)
	else:
		_host._log("警告: 构建指纹写入失败(下次会再编一遍): ", art.get_file() + GDExtensionStampTool.SUFFIX)

## 同目录改名。
func _rename_lib(dir_path: String, from_file: String, to_file: String) -> bool:
	var from_abs := String(dir_path).path_join(from_file)
	var to_abs := String(dir_path).path_join(to_file)
	if from_abs == to_abs:
		return true
	if FileAccess.file_exists(to_abs) and DirAccess.remove_absolute(to_abs) != OK:
		# 被编辑器锁着(已加载的 dll 在 Windows 上删不掉): 旁置一份再覆盖。
		# 只有一份旧产物值得留(回滚用), 但旁置文件名带 ticks 各不相同, 会越攒越多 ——
		# 所以旁置前先把同类旧副本清掉, 保证这类文件永远最多 1 个。
		_drop_old_aside(to_abs)
		var aside := "%s.old.%d" % [to_abs, Time.get_ticks_usec()]
		if DirAccess.rename_absolute(to_abs, aside) != OK:
			return false   # 连重命名都不行: 调用方回退到"按实盘名部署 + 改写声明"
		_host._log("旧产物被占用, 已旁置: ", aside.get_file(), "(下次部署时替换)")
	return DirAccess.rename_absolute(from_abs, to_abs) == OK

## 共享输出目录里的同名直出库若是别的架构(上一轮编译刚覆盖), 删掉它再编 ——
## 否则 make 认为"产物比目标文件新"不会重链, 部署阶段又把它改名成本架构产物。
func _drop_foreign_artifact(out_dir_override: String, target: String, arch: String) -> void:
	var def_file := _probe._default_out_file(target)
	if def_file == "":
		return
	var p := String(out_dir_override).path_join(def_file)
	var real := _probe._binary_archs(p)
	if real.is_empty() or real.has(arch):
		return
	if DirAccess.remove_absolute(p) == OK:
		_host._log("直出库实际架构是 %s(非本轮 %s), 已删除以强制重新链接。" % [", ".join(real), arch])

## 终清: 全部轮次与合并完成后执行一次(轮间零清理, 合并输入绝不误删)。
func _final_cleanup(targets: Array, gdext_by_target: Dictionary) -> void:
	var types: Array[String] = _host._build_types if not _host._build_types.is_empty() else ["debug", "release"]
	var seen := {}
	for tg in targets:
		var target := String(tg.get("target", ""))
		var native_dir := String(tg.get("out_dir", ""))
		var dir_key := "%s|%s" % [target, native_dir]
		if target == "" or native_dir == "" or seen.has(dir_key):
			continue
		seen[dir_key] = true
		var gdext_res := String(gdext_by_target.get(target, ""))
		var keep := _probe._gdext_keep_files(gdext_res) if gdext_res != "" else PackedStringArray()
		keep.append(target + ".gdextension")
		for a in (["x86_64", "arm64", "arm32", "x86_32"] if gdext_res == "" else _probe._declared_archs(gdext_res)):
			for bt in types:
				keep.append(_probe._canonical_file(target, bt, a))
		if _probe._os_label() == "macos":
			for bt in types:
				keep.append(_probe._universal_file(target, bt))
		_cleanup_native(native_dir, keep)

## lipo 合并: 同类型多架构产物 → universal 单文件, 成功后**删除输入架构文件**
func _lipo_merge(out_dir_override: String, target: String, type: String, files: Array) -> String:
	if _probe._os_label() != "macos" or files.size() < 2:
		return ""
	var out_dir := out_dir_override
	var out_name := _probe._universal_file(target, type)
	var out_abs := String(out_dir).path_join(out_name)
	var args := PackedStringArray(["-create"])
	for f in files:
		args.append(String(out_dir).path_join(String(f)))
	args.append_array(["-output", out_abs])
	DirAccess.remove_absolute(out_abs)   # lipo 不覆盖已存在输出
	var out: Array = []
	if OS.execute("lipo", args, out, true) != 0:
		_host._log("lipo 合并失败(不影响各架构独立产物): ", " ".join(out))
		return ""
	_host._log("lipo 合并完成: ", _probe._abs_to_res(out_dir).path_join(out_name), " ← ", ", ".join(files))
	var removed := 0
	for f in files:
		var in_abs := String(out_dir).path_join(String(f))
		if FileAccess.file_exists(in_abs) and DirAccess.remove_absolute(in_abs) == OK:
			removed += 1
		else:
			_host._log("警告: 架构产物删除失败(可能被占用, 可手动删除): ", String(f))
	if removed > 0:
		_host._log("已删除合并输入架构产物 %d 项(universal 为最终形态)。" % removed)
	return _probe._abs_to_res(out_dir).path_join(out_name)

## 声明切换 universal: 合并成功后调用 —— 本平台本类型统一到**无架构后缀的通用键**。
## 引擎拼库名时只按 平台.类型[.架构](架构取 Engine.get_architecture_name()) 逐级回退,
## 从不认识 "universal" 这种键名: 写成 macos.release.universal 等于没有这一条, 编辑器/导出包
## 都会报 "Can't open GDExtension dynamic library"。所以 universal 的正确写法是去掉架构段。
func _gdext_adopt_universal(gdext_res: String, platform: String, type: String, uni_res: String) -> void:
	var parsed := _probe._gdext_parse(gdext_res)
	if parsed.is_empty():
		return
	var lines: PackedStringArray = parsed["lines"]
	var base_key := "%s.%s" % [platform, type]
	var value := "\"%s\"" % uni_res
	var base_line := -1        # 通用键(macos.release)行号
	var remove_lines := {}     # 待删除的架构专属键行号(指向的文件已被合并删除)
	var siblings: Array = []   # 同平台其它键(典型: macOS 的 debug 复用 release 产物)
	for ent in parsed["entries"]:
		var key := String(ent.get("key"))
		if not key.begins_with(platform + "."):
			continue
		var tags := key.split(".")
		var has_type := false
		var has_arch := false
		for t in tags:
			if GDExtensionProbeTool.GDEXT_TYPES.has(t):
				has_type = true
			elif GDExtensionProbeTool.GDEXT_ARCHS.has(t):
				has_arch = true
		if not has_type or not tags.has(type):
			siblings.append([key, int(ent.get("line")), has_arch])
			continue
		if has_arch:
			remove_lines[int(ent.get("line"))] = true
			continue
		base_line = int(ent.get("line"))
	var edits := {}
	if base_line >= 0:
		if String(lines[base_line]) == "%s = %s" % [base_key, value]:
			_host._log("声明已一致, 无需同步: ", String(gdext_res).get_file(), " [", base_key, "]")
		else:
			edits[base_line] = "%s = %s" % [base_key, value]
			_host._synced.append("%s → %s(切换 universal)" % [base_key, uni_res])
			_host._log("已同步声明(切换 universal): ", gdext_res, " [", base_key, "] = ", value)
	# 同平台其它键若指向已被合并删除的文件(如 macOS 的 debug 复用 release 产物),
	# 一并改指 universal, 否则编辑器(debug 库)启动就 dlopen 失败。
	for pair in siblings:
		var skey := String(pair[0])
		var sln := int(pair[1])
		var declared := String(parsed["values"].get(skey, ""))
		if declared == "" or declared == uni_res or FileAccess.file_exists(declared):
			continue
		if bool(pair[2]):
			# 架构专属的旁支键(如 macos.debug.arm64)指向的文件已合并删除 → 这是条死键, 删掉
			remove_lines[sln] = true
			_host._synced.append("%s → (删除, 架构产物已合并)" % skey)
			_host._log("已删除死键(指向的架构产物已合并): ", gdext_res, " [", skey, "]")
			continue
		edits[sln] = "%s = %s" % [skey, value]
		_host._synced.append("%s → %s(原架构产物已合并删除)" % [skey, uni_res])
		_host._log("已同步声明(原架构产物已合并删除): ", gdext_res, " [", skey, "] = ", value)
	var out: Array[String] = []
	for i in lines.size():
		if remove_lines.has(i):
			continue
		out.append(String(edits.get(i, String(lines[i]))))
	if base_line < 0:
		var at := _lib_end_of(out)
		out.insert(at, "%s = %s" % [base_key, value])
		_host._synced.append("%s → %s(新增)" % [base_key, uni_res])
		_host._log("已同步声明(新增): ", gdext_res, " [", base_key, "] = ", value)
	if FileTool.atomic_write_text(gdext_res, "\n".join(out)) != OK:
		_host._log("声明写回失败: ", gdext_res)

## 在已过滤的行数组里找 [libraries] 段的插入位置(段内最后一行之后)。
func _lib_end_of(lines: Array[String]) -> int:
	var at := -1
	for i in lines.size():
		var s := String(lines[i]).strip_edges()
		if s.begins_with("[") and s.ends_with("]"):
			if at >= 0:
				break                     # 已进入下一个段
			if s.to_lower() == "[libraries]":
				at = i + 1
	if at < 0:
		return lines.size()
	while at < lines.size():
		var s2 := String(lines[at]).strip_edges()
		if s2 == "" or s2.begins_with("["):
			break
		at += 1
	while at > 0 and String(lines[at - 1]).strip_edges() == "":
		at -= 1
	return at

## 声明同步: 以实盘产物为准, 把 [libraries] 里"本平台"的键值对齐到本次产物。
func _gdext_sync(gdext_res: String, file_res: String, platform: String, type: String, file: String,
		canonical := "") -> void:
	var parsed := _probe._gdext_parse(gdext_res)
	if parsed.is_empty():
		return
	var lines: PackedStringArray = parsed["lines"]
	var value := "\"%s\"" % file_res
	var arch := GDExtensionProbeTool._file_arch(file)
	var changed := false
	var touched: Array[String] = []
	for ent in parsed["entries"]:
		var key := String(ent.get("key"))
		if not key.begins_with(platform + "."):
			continue
		var declared := String(parsed["values"].get(key, ""))
		var matched := GDExtensionProbeTool._gdext_key_matches(key, platform, type, arch)
		var dangling := declared != "" and not FileAccess.file_exists(declared)
		var same_product := canonical != "" and declared.get_file() == canonical
		if not matched and not dangling and not same_product:
			continue
		if declared == file_res:
			continue   # 已一致
		lines[int(ent.get("line"))] = "%s = %s" % [key, value]
		touched.append(key)
		changed = true
	if not changed:
		_host._log("声明已一致, 无需同步: ", String(gdext_res).get_file())
		return
	for k in touched:
		_host._synced.append("%s → %s" % [k, file_res])
		_host._log("已同步声明: ", gdext_res, " [", k, "] = ", value)
	if FileTool.atomic_write_text(gdext_res, "\n".join(lines)) != OK:
		_host._log("声明写回失败: ", gdext_res)
		return

	# 本平台没有任何可用的键(纯 CMake 新工程)才补一条; 同名键已存在时改写而非追加,
	for ent in parsed["entries"]:
		if String(ent.get("key")).begins_with(platform + "."):
			return
	var new_key := "%s.%s" % [platform, type]
	if arch != "" and arch != "universal":
		new_key += "." + arch
	var at: int = parsed["lib_end"]
	while at > 0 and String(lines[at - 1]).strip_edges() == "":
		at -= 1
	lines.insert(at, "%s = %s" % [new_key, value])
	_host._synced.append("%s → %s(新增)" % [new_key, file_res])
	_host._log("已同步声明(新增): ", gdext_res, " [", new_key, "] = ", value)
	if FileTool.atomic_write_text(gdext_res, "\n".join(lines)) != OK:
		_host._log("声明写回失败: ", gdext_res)

func _cleanup_native(native_dir: String, keep: PackedStringArray) -> void:
	var keep_set := {}
	for k in keep:
		keep_set[k] = true
	var dir := DirAccess.open(native_dir)
	if dir == null:
		return
	var removed := 0
	# ⚠ 必须包含隐藏文件: Windows 的 ReplaceFile 残留(`xxx.dll~RF123abc.TMP`)与部分改名旁置
	dir.include_hidden = true
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "":
		var low := entry.to_lower()
		# 垃圾文件统一规则(不限于动态库后缀):
		var is_tmp := entry.begins_with("~") or low.ends_with(".tmp") or low.ends_with(".temp") \
				or low.contains(".old.") or low.ends_with(".dll.a")
		var is_lib := low.ends_with(".dll") or low.ends_with(".so") or low.ends_with(".dylib") \
				or low.ends_with(".a") or low.ends_with(".lib")
		if not dir.current_is_dir() and not keep_set.has(entry) and (is_tmp or is_lib):
			if dir.remove(entry) == OK:
				removed += 1
				_host._log("清理非必要产物: ", entry)
			elif entry.begins_with("~lib"):
				# Windows 上 Godot 会把扩展库复制成 `~<原名>` 再加载(为了能覆盖原文件),
				_host._log("跳过引擎运行期副本(重启编辑器后可清理): ", entry)
			else:
				_host._log("清理失败(文件可能被占用): ", entry)
		entry = dir.get_next()
	dir.list_dir_end()
	if removed > 0:
		_host._log("Native 仅保留 CMake 声明的各平台产物, 已清理 ", removed, " 项。")

## 指纹要读的构建配置**文件**。
## 必须是文件而不是目录: compute() 对不存在的路径会静默返回空的编译参数段,
## 于是"编译参数改了也不重编"(实测踩过, 因为两个调用点各自拼路径、其中一个传了目录)。
func _cmake_abs() -> String:
	return GDExtensionProbeTool.static_abs(GDExtensionProbeTool.BUILD_ZONE).path_join("CMakeLists.txt")

## 清掉 <库名>.old.* 里除"最新一份"之外的副本。
## why: 旁置名带 ticks 永不重复, 不做这一步就会在 Native/ 里越攒越多
## (实测攒下 4 个 1.6 MB 的副本); 留最新的一个够回滚, 多一个都不值。
func _drop_old_aside(base_abs: String) -> void:
	var dir_path := base_abs.get_base_dir()
	var prefix := base_abs.get_file() + ".old."
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return
	var found: Array[String] = []
	dir.list_dir_begin()
	var e := dir.get_next()
	while e != "":
		if not dir.current_is_dir() and e.begins_with(prefix):
			found.append(e)
		e = dir.get_next()
	dir.list_dir_end()
	if found.size() <= 1:
		return
	found.sort()
	# 带 ticks 的名字按字典序即为时间序, 保留最后一个(= 最新)
	for i in found.size() - 1:
		dir.remove(found[i])

## 删掉链接器留下的中间产物: 导入库(.dll.a/.lib/.a)与模块定义(.def)。
## 它们既不是 .gdextension 声明的东西, 也不是运行时要加载的文件, 留在发布目录里
## 只会让"这个目录该有什么"变得没法一眼判断(还被 git 当成未跟踪文件)。
## 独立成一次(而不是并进 _final_cleanup): 跳过编译的分支不调终清, 那里也会留下残留。
func _drop_linker_junk(targets: Array) -> void:
	var seen := {}
	for tg in targets:
		var target := String(tg.get("target", ""))
		var native_dir := String(tg.get("out_dir", ""))
		if target == "" or native_dir == "" or seen.has(native_dir):
			continue
		seen[native_dir] = true
		var dir := DirAccess.open(native_dir)
		if dir == null:
			continue
		dir.include_hidden = true
		dir.list_dir_begin()
		var e := dir.get_next()
		while e != "":
			var low := e.to_lower()
			var junk := low.ends_with(".dll.a") or low.ends_with(".lib") \
					or low.ends_with(".def") or low == "lib%s.a" % target
			if not dir.current_is_dir() and junk:
				if dir.remove(e) == OK:
					_host._log("清理链接中间产物: ", e)
			e = dir.get_next()
		dir.list_dir_end()
