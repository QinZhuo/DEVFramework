class_name test_export_template
extends TestCase

## 加密导出模板模块: 只验"不会误伤"的纯逻辑(命名、密钥、指纹、加固、预设体检)。
## 真跑 SCons 要 5-30 分钟, 不进用例; 需要时在面板上手动点。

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
		assert_eq(ExportTemplateBuildTool.preset_problem(), "", "没有预设文件时不该报问题")
		assert_eq(ExportTemplateBuildTool.preset_template_paths().size(), 0, "没有预设文件时不该有模板路径")
		assert_eq(ExportTemplateBuildTool.preset_platforms().size(), 0, "没有预设文件时不该有平台行")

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