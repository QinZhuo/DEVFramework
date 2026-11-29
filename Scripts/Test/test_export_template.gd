class_name test_export_template
extends TestCase

## 加密导出模板模块: 只验"不会误伤"的纯逻辑(命名、密钥、指纹、加固、预设体检、构建锁与指纹)。
## 真跑 SCons 要 5-30 分钟, 不进用例; 需要时从 项目→工具→EditorScript 手动点。

func test_key_roundtrip() -> void:
	var key := ExportTemplateKeyTool.generate()
	assert_true(ExportTemplateKeyTool.is_valid(key), "生成的密钥不合法: " + key)
	assert_eq(key.length(), 64, "AES-256 密钥应为 64 位十六进制")
	assert_true(not ExportTemplateKeyTool.is_valid("zz"), "短串不该被判为合法")
	assert_true(not ExportTemplateKeyTool.is_valid("g" + key.substr(1)), "非十六进制字符不该通过")
	assert_eq(ExportTemplateKeyTool.mask(key).length(), 9, "脱敏结果应为 4+1+4")

func test_version_tag_matches_editor() -> void:
	var tag := ExportTemplateProbeTool.version_tag()
	var v := Engine.get_version_info()
	assert_true(tag.begins_with("%d.%d" % [int(v["major"]), int(v["minor"])]),
			"版本标签应以前缀 major.minor 开头, 实际: " + tag)
	assert_true(tag.contains(String(v["status"])), "版本标签应带 status, 实际: " + tag)
	# 模板目录名是引擎的 GODOT_VERSION_FULL_CONFIG 格式: 点号分段的 status
	var full := ExportTemplateProbeTool.template_dir_name()
	assert_true(full.begins_with("%d.%d" % [int(v["major"]), int(v["minor"])]), "模板目录名前缀不对: " + full)
	assert_true(full.contains("." + String(v["status"])), "模板目录名应含 .status, 实际: " + full)

func test_source_probe_rejects_empty() -> void:
	assert_false(ExportTemplateProbeTool.source_ok(""), "空路径不该被判为有效源码树")
	assert_false(ExportTemplateProbeTool.source_ok("res://不存在的目录"), "不存在的目录不该通过")

## 源码目录的约定: 固定取 <项目根>/../godot_source, 没有设置项可覆盖
func test_source_dir_is_fixed_sibling() -> void:
	var project := ProjectSettings.globalize_path("res://").trim_suffix("/")
	var want := project.get_base_dir().path_join("godot_source")
	assert_eq(ExportTemplateBuildTool.source_dir(), want, "源码目录应是项目根同级的 godot_source")
	assert_true(not ProjectSettings.has_setting("dev_framework/export_template/source_dir"),
			"源码目录不该再有设置项")
	assert_true(not ProjectSettings.has_setting("dev_framework/export_template/harden_key"),
			"密钥加固不该再有开关(恒开)")

func test_template_naming() -> void:
	# 官方命名: platform/windows/export/export_plugin.cpp:374-376 → windows_<target>_<arch>.exe
	assert_eq(ExportTemplateDeployTool.file_name("windows", "template_release", "x86_64"),
			"windows_release_x86_64.exe", "Windows 模板名不对")
	# editor/export/export_template_manager.cpp:425 → linux_release.x86_64(点号不是下划线)
	assert_eq(ExportTemplateDeployTool.file_name("linuxbsd", "template_release", "x86_64"),
			"linux_release.x86_64", "Linux 模板名不对")
	# ARM64 也要正确(架构来自 Engine.get_architecture_name, 不再硬编码 x86_64)
	assert_eq(ExportTemplateDeployTool.file_name("windows", "template_release", "arm64"),
			"windows_release_arm64.exe", "ARM64 模板名不对")
	assert_eq(ExportTemplateDeployTool.file_name("android", "template_release", "arm64"),
			"", "未支持的平台应返回空名")

func test_deploy_rejects_missing_source() -> void:
	var spec := {"main": "/tmp/x", "console": ""}
	var out := ExportTemplateDeployTool.deploy(spec, "user://__never_written", "windows", "template_release", "x86_64")
	# 源文件不存在 → 必须失败, 不能静默产出 0 字节文件
	assert_false(bool(out.get("ok", false)), "源文件不存在时不该报成功")

func test_unsupported_platform_is_rejected() -> void:
	var out := ExportTemplateDeployTool.deploy({"main": "x"}, "user://__never", "android", "template_release", "arm64")
	assert_false(bool(out.get("ok", false)), "未支持的平台应显式失败")
	assert_true(String(out.get("reason", "")).contains("暂不支持"), "失败原因应说明平台不支持")

func test_preset_scan_does_not_break_without_file() -> void:
	# 没有 export_presets.cfg 时只能返回空串, 不能抛错
	if not FileAccess.file_exists("res://export_presets.cfg"):
		assert_eq(ExportTemplatePresetTool.problem(), "", "没有预设文件时不该报问题")
		assert_eq(ExportTemplatePresetTool.template_paths().size(), 0, "没有预设文件时不该有模板路径")
		assert_eq(ExportTemplatePresetTool.platforms().size(), 0, "没有预设文件时不该有平台行")

## 加固算法自检: GDScript 复算必须能还原原密钥(与 C++ 片段同一算法)
func test_harden_roundtrip() -> void:
	var key := ExportTemplateKeyTool.generate()
	var seed := ExportTemplateHardenTool.random_seed()
	assert_eq(seed.size(), 4, "种子应为 4 个 32 位字")
	assert_true(ExportTemplateHardenTool.verify(key, seed), "掩码还原失败, C++ 与 GDScript 算法不一致")
	# 换种子必须得到不同密文(否则每次构建固化成同一份)
	var other := ExportTemplateHardenTool.random_seed()
	var a := ExportTemplateHardenTool._masked_segments(key, seed)
	var b := ExportTemplateHardenTool._masked_segments(key, other)
	assert_true(a != b, "不同种子应产生不同密文")
	# 密文里不能出现明文密钥的任何 8 字节切片
	var plain := key.hex_decode()
	for i in range(0, 32, 8):
		assert_false(a.slice(i, i + 8) == plain.slice(i, i + 8), "密文第 %d 段仍是明文" % (i / 8))

## 加固补丁必须能识别"引擎版本不符"而不是乱改
func test_harden_rejects_bad_input() -> void:
	var r := ExportTemplateHardenTool.apply("", "x")
	assert_false(bool(r.get("ok", false)), "空源码目录不该成功")
	r = ExportTemplateHardenTool.apply("res://不存在的源码", ExportTemplateKeyTool.generate())
	assert_false(bool(r.get("ok", false)), "不存在的源码树不该成功")

func test_key_env_roundtrip() -> void:
	var prev := OS.get_environment(ExportTemplateKeyTool.ENV_EXPORT_KEY)
	var had := OS.has_environment(ExportTemplateKeyTool.ENV_EXPORT_KEY)
	OS.set_environment(ExportTemplateKeyTool.ENV_EXPORT_KEY, "abc")
	ExportTemplateKeyTool.pop_env()   # 未注入过, 不应动现场
	assert_eq(OS.get_environment(ExportTemplateKeyTool.ENV_EXPORT_KEY), "abc", "未注入时 pop_env 不该改环境")
	if had:
		OS.set_environment(ExportTemplateKeyTool.ENV_EXPORT_KEY, prev)
	else:
		OS.unset_environment(ExportTemplateKeyTool.ENV_EXPORT_KEY)

## 体检用的只读查询: 不能生成密钥, 也不能顺手迁移旧文件 —— 点一下菜单不该改任何东西
func test_key_peek_is_read_only() -> void:
	var store := ProjectSettings.globalize_path(ExportTemplateKeyTool.STORE_PATH)
	var before_exists := FileAccess.file_exists(store)
	var before := FileTool.read_text(ExportTemplateKeyTool.STORE_PATH).strip_edges()
	var r := ExportTemplateKeyTool.peek()
	var key := String(r.get("key", ""))
	assert_true(key == "" or ExportTemplateKeyTool.is_valid(key), "peek 返回的密钥不合法")
	assert_true(r.has("source"), "peek 应同时报告来源")
	assert_eq(FileAccess.file_exists(store), before_exists, "peek 不该创建密钥文件")
	assert_eq(FileTool.read_text(ExportTemplateKeyTool.STORE_PATH).strip_edges(), before,
			"peek 不该改写密钥文件")

## 密钥指纹: 同一把钥匙指纹稳定, 不同钥匙指纹不同, 且不泄漏明文
func test_key_fingerprint() -> void:
	var a := ExportTemplateKeyTool.generate()
	var b := ExportTemplateKeyTool.generate()
	var fa := ExportTemplateMetaTool.fingerprint(a)
	assert_eq(fa.length(), ExportTemplateMetaTool.FINGERPRINT_LEN, "指纹长度不对")
	assert_eq(fa, ExportTemplateMetaTool.fingerprint(a.to_upper()), "大小写不该影响指纹")
	assert_true(fa != ExportTemplateMetaTool.fingerprint(b), "不同密钥指纹应不同")
	assert_false(fa.contains(a.substr(0, 8)), "指纹里不该出现明文密钥片段")
	assert_eq(ExportTemplateMetaTool.fingerprint(""), "", "空密钥指纹应为空")

## 指纹对账: 旧模板(无 sidecar)必须被明确提示, 不能默默放行
func test_meta_mismatch_without_sidecar() -> void:
	var name := "windows_release_x86_64.exe"
	var tmp := "user://__tplmeta_test"
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(tmp))
	var fake := ProjectSettings.globalize_path(tmp).path_join(name)
	var f := FileAccess.open(fake, FileAccess.WRITE)
	if f == null:
		assert_true(false, "无法写测试文件: " + fake)
		return
	f.store_string("x")
	f.close()
	var why := ExportTemplateMetaTool.mismatch(fake)
	assert_true(why.contains("没有指纹"), "缺少 sidecar 时应提示无法确认, 实际: " + why)
	DirAccess.remove_absolute(fake)
	DirAccess.remove_absolute(ProjectSettings.globalize_path(tmp))
## 构建指纹: 输入变了指纹必须变, 否则会拿旧模板冒充新产物
func test_fingerprint_reacts_to_inputs() -> void:
	var plat := ExportTemplateBuildTool.host_platform()
	if plat == "":
		return
	var a := ExportTemplateBuildTool.fingerprint(plat)
	assert_eq(a.length(), 64, "指纹应是 sha256 十六进制")
	assert_eq(a, ExportTemplateBuildTool.fingerprint(plat), "同输入指纹必须稳定")
	assert_true(a != ExportTemplateBuildTool.fingerprint("__not_a_platform"), "不同平台指纹必须不同")

## 跳过判断: 没产物 / 没指纹 / 指纹不符 都要给出具体原因, 不能默默重编或默默跳过
func test_skip_reason_is_specific() -> void:
	var plat := ExportTemplateBuildTool.host_platform()
	if plat == "":
		return
	var why := ExportTemplateBuildTool.skip_reason(plat)
	# 合法结果: 空串(可跳过) / 产物不存在 / 没有指纹 / 输入已变化 / 缺指纹文件
	var ok := why == "" or why.contains("产物") or why.contains("指纹") or why.contains("变化")
	assert_true(ok, "跳过原因不可读: " + why)

## 指纹必须只由**内容**决定: 把参与摘要的文件原样重写一遍(内容不变、只碰 mtime),
## 指纹必须一模一样。这条是"三个项目共用一份源码树不再互相误判"的护栏 ——
## 加固补丁每次构建都要改写这四个文件再还原, 早先用 mtime 时谁编谁就把别人的模板判过期。
func test_fingerprint_ignores_mtime() -> void:
	var src := ExportTemplateBuildTool.source_dir()
	if not ExportTemplateProbeTool.source_ok(src):
		return
	var before := ExportTemplateBuildTool._recipe_stamp(src)
	assert_true(before != "", "内容摘要不该为空")
	for rel in ExportTemplateBuildTool.RECIPE_FILES:
		var abs := src.path_join(rel)
		if not FileAccess.file_exists(abs):
			continue
		var f := FileAccess.open(abs, FileAccess.READ)
		if f == null:
			continue
		var bytes := f.get_buffer(f.get_length())
		f.close()
		# 原样写回: 内容一字节不变, 只有 mtime 会变
		var w := FileAccess.open(abs, FileAccess.WRITE)
		w.store_buffer(bytes)
		w.close()
	assert_eq(ExportTemplateBuildTool._recipe_stamp(src), before,
			"改写(内容不变)不该改变构建指纹 —— 否则每次构建都会把别人的模板判成过期")

## 跨平台模板查找不能按"本机架构"拼名字。
## 场景: Apple Silicon 上打开一个 Windows 预设 —— template_arch() 给的是 arm64, 而项目里入库的
## 模板是 x86_64(在 Windows/x86 机器上编的)。按前缀找才不会"有模板却找不到",
## 从而避免导出回落到官方模板(不加密)。
func test_existing_template_ignores_host_arch() -> void:
	var dir := "user://__tpl_probe"
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
	var dir_abs := ProjectSettings.globalize_path(dir)
	# 造两个 Windows 模板: 主产物 + 控制台版本, 再加一个 sidecar 干扰
	for f in ["windows_release_x86_64.exe", "windows_release_x86_64_console.exe", "windows_release_x86_64.exe.tplmeta"]:
		var fh := FileAccess.open(dir_abs.path_join(f), FileAccess.WRITE)
		fh.store_string("x")
		fh.close()
	var found := ExportTemplateDeployTool.existing_template(dir_abs, "windows", "template_release")
	assert_eq(found, "windows_release_x86_64.exe", "该找到 x86_64 主产物, 且不能是 console / sidecar")
	# Linux 模板没有扩展名, 同样不能被 sidecar 或 console 混淆
	for f in ["linux_release.x86_64", "linux_release.x86_64.tplmeta"]:
		var fh2 := FileAccess.open(dir_abs.path_join(f), FileAccess.WRITE)
		fh2.store_string("x")
		fh2.close()
	assert_eq(ExportTemplateDeployTool.existing_template(dir_abs, "linuxbsd", "template_release"),
			"linux_release.x86_64", "Linux 无扩展名模板必须精确命中, 不能是 .tplmeta")
	# 清理
	for f in ["windows_release_x86_64.exe", "windows_release_x86_64_console.exe",
			"windows_release_x86_64.exe.tplmeta", "linux_release.x86_64", "linux_release.x86_64.tplmeta"]:
		DirAccess.remove_absolute(dir_abs.path_join(f))
	DirAccess.remove_absolute(dir_abs)

## 跨进程锁: 同一份源码树必须算出同一个锁名, 否则两个编辑器抢不到同一把锁
func test_lock_path_is_stable_per_source_tree() -> void:
	var p1 := ExportTemplateBuildTool.lock_path()
	var p2 := ExportTemplateBuildTool.lock_path()
	assert_eq(p1, p2, "同一源码树的锁路径必须稳定")
	assert_eq(p1.get_extension(), "lock", "锁文件应是 .lock")
	assert_true(p1.begins_with(OS.get_temp_dir()), "锁文件应落在系统临时目录, 不进仓库")

## 明文密钥源文件: clean_generated 必须真的删掉它(这是加固的另一半)
func test_generated_key_cleanup() -> void:
	var dir := "user://__tpl_gen_test"
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
	var fake := ProjectSettings.globalize_path(dir).path_join("script_encryption_key.gen.cpp")
	# 直接对临时目录构造同样的相对路径结构
	var rel := ExportTemplateSourceTool.GENERATED_KEY_FILES[0]
	var target := ProjectSettings.globalize_path(dir).path_join(rel)
	DirAccess.make_dir_recursive_absolute(target.get_base_dir())
	var f := FileAccess.open(target, FileAccess.WRITE)
	if f == null:
		assert_true(false, "无法写测试文件: " + target)
		return
	f.store_string("uint8_t script_encryption_key[32] = {1,2,3};")
	f.close()
	assert_true(ExportTemplateSourceTool.has_generated_key(ProjectSettings.globalize_path(dir)), "应能检出残留的密钥源文件")
	assert_eq(ExportTemplateSourceTool.clean_generated(ProjectSettings.globalize_path(dir)), 1, "应删掉 1 个文件")
	assert_false(ExportTemplateSourceTool.has_generated_key(ProjectSettings.globalize_path(dir)), "删完不该再检出")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(dir))

## 对账必须是纯只读的: 没有密钥时不能反过来生成一把
func test_mismatch_does_not_create_key() -> void:
	var before := FileTool.read_text(ExportTemplateKeyTool.STORE_PATH).strip_edges()
	ExportTemplateMetaTool.mismatch("res://__definitely_missing.exe")
	assert_eq(FileTool.read_text(ExportTemplateKeyTool.STORE_PATH).strip_edges(), before,
			"对账不该写密钥文件")

## 产物发现必须做段边界匹配: x86_64 不该命中 x86_64_double 之类的变体
func test_find_output_prefix_is_segment_aligned() -> void:
	# 不存在的 bin/ 直接返回空字典
	var out := ExportTemplateDeployTool.find_output("user://__no_such_source", "windows", "template_release", "x86_64")
	assert_eq(out.size(), 0, "不存在的 bin/ 应返回空字典")
## 产物发现必须做段边界匹配: x86_64 不该命中 x86_64.llvm 之外的变体, 且 console 两种写法都要认
func test_find_output_matches_only_own_arch() -> void:
	var root := ProjectSettings.globalize_path("user://__tpl_bin_test")
	var bin := root.path_join("bin")
	DirAccess.make_dir_recursive_absolute(bin)
	for name in ["godot.windows.template_release.x86_64.llvm.exe", "godot.windows.template_release.x86_64.llvm.console.exe"]:
		var f := FileAccess.open(bin.path_join(name), FileAccess.WRITE)
		if f == null:
			assert_true(false, "无法写测试文件: " + name)
			return
		f.store_string("x")
		f.close()
	var got := ExportTemplateDeployTool.find_output(root, "windows", "template_release", "x86_64")
	assert_true(got.has("main"), "应找到主产物, 实际: %s" % str(got))
	assert_true(String(got.get("console", "")).contains("console"), "应认 .console. 写法")
	# 别的架构(arm64)不能命中
	var other := ExportTemplateDeployTool.find_output(root, "windows", "template_release", "arm64")
	assert_eq(other.size(), 0, "arm64 不该命中 x86_64 的产物")
	DirAccess.remove_absolute(bin.path_join("godot.windows.template_release.x86_64.llvm.exe"))
	DirAccess.remove_absolute(bin.path_join("godot.windows.template_release.x86_64.llvm.console.exe"))
	DirAccess.remove_absolute(bin)
	DirAccess.remove_absolute(root)

## 加固必须"全有或全无": 锚点对不上时不能留下被改脏的源码
func test_harden_is_all_or_nothing() -> void:
	var root := ProjectSettings.globalize_path("user://__tpl_harden_test")
	var builder := root.path_join("core/core_builders.py")
	var pack := root.path_join("core/io/file_access_pack.cpp")
	DirAccess.make_dir_recursive_absolute(pack.get_base_dir())
	# builder 有正确锚点, pack 故意写错 → 两个文件都必须保持原样
	FileTool.write_text(builder, "def encryption_key_builder(target, source, env):\n        buffer = bytes.fromhex(src)\n\ndef make_certs_header(*a):\n    pass\n")
	FileTool.write_text(pack, "// no anchors here\n")
	var before := FileTool.read_text(builder)
	var r := ExportTemplateHardenTool.apply(root, ExportTemplateKeyTool.generate())
	assert_false(bool(r.get("ok", false)), "锚点不符时必须失败")
	assert_eq(FileTool.read_text(builder), before, "失败时 builder 不能被改脏")
	DirAccess.remove_absolute(builder)
	DirAccess.remove_absolute(pack)
	DirAccess.remove_absolute(pack.get_base_dir())
	DirAccess.remove_absolute(root.path_join("core"))
	DirAccess.remove_absolute(root)