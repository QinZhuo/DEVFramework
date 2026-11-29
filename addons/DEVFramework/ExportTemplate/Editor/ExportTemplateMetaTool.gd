@tool
class_name ExportTemplateMetaTool
extends RefCounted

## 模板身份指纹(sidecar)。每个模板旁边放一个 <模板名>.tplmeta, 记下它是什么版本、用哪把钥匙编的。
##
## 解决的真实事故: 模板嵌的是钥匙 A, 导出时引擎用的是钥匙 B(环境变量或 preset),
## 导出会"成功", 但游戏启动时报
##   The MD5 sum of the decrypted file does not match the expected value.
## 有了指纹, 导出前就能对账并提示"模板与当前密钥不一致, 请重编"。
##
## 指纹只存密钥的 SHA-256 前 16 位(不可逆), 不落明文密钥。
##
## **对账必须是纯只读的**: 它会被导出面板的 inspector 反复调用, 也会被构建前体检调用。
## 早期版本在这里调了 ExportTemplateKeyTool.ensure(), 结果只是打开 项目→导出 就会
## 凭空生成并落盘一把密钥 —— 现在一律走 peek()。

const SUFFIX := ".tplmeta"
const FINGERPRINT_LEN := 16

## 密钥指纹: SHA-256(密钥小写) 前 16 个十六进制字符
static func fingerprint(key_hex: String) -> String:
	var k := key_hex.strip_edges().to_lower()
	if k == "":
		return ""
	return k.sha256_text().substr(0, FINGERPRINT_LEN)

## 写指纹。返回是否成功。
## source_version: 源码树自己的版本(version.py), 与编辑器版本可能不同, 必须分开记
## build_fingerprint: 构建输入的内容指纹(见 ExportTemplateBuildTool.fingerprint)。
##   记在这里而不是 .godot/ 下, 因为它描述的是**这份产物**, 而产物是入库、要跨机器交接的。
##   放在 .godot/ 里有两个毛病: 换台机器 clone 下来模板在、指纹不在(白编一次);
##   同一台机器换平台编会互相覆盖(两个产物共用一个指纹文件)。
static func write(out_dir: String, template_name: String, platform: String, arch: String, key_hex: String, source_version := "", build_fingerprint := "") -> bool:
	if template_name == "" or out_dir == "":
		return false
	var cfg := ConfigFile.new()
	cfg.set_value("template", "name", template_name)
	cfg.set_value("template", "godot", ExportTemplateProbeTool.version_tag())
	cfg.set_value("template", "source_version", source_version)
	cfg.set_value("template", "full_config", ExportTemplateProbeTool.template_dir_name())
	cfg.set_value("template", "platform", platform)
	cfg.set_value("template", "arch", arch)
	cfg.set_value("template", "target", "template_release")
	cfg.set_value("template", "key_fingerprint", fingerprint(key_hex))
	cfg.set_value("template", "build_fingerprint", build_fingerprint)
	cfg.set_value("template", "built_at", Time.get_datetime_string_from_system())
	return cfg.save(out_dir.path_join(template_name + SUFFIX)) == OK

## 读一枚指纹; 文件不存在或读不了返回空字典
static func read(template_path: String) -> Dictionary:
	var path := template_path + SUFFIX
	if not FileAccess.file_exists(path):
		return {}
	var cfg := ConfigFile.new()
	if cfg.load(path) != OK:
		return {}
	var out := {}
	for k in cfg.get_section_keys("template"):
		out[k] = cfg.get_value("template", k)
	return out

## 该模板记录的构建指纹; 没有(旧模板)返回空串
static func stored_fingerprint(template_path: String) -> String:
	return String(read(template_path).get("build_fingerprint", ""))

## 对账: 这份模板和"现在要用的钥匙/引擎版本"是否匹配。
## 返回一句人话(不匹配原因), 匹配或无从判断时返回空串。
## 纯只读: 不生成密钥、不写任何文件。
static func mismatch(template_path: String) -> String:
	if not FileAccess.file_exists(template_path):
		return "文件不存在"
	var meta := read(template_path)
	if meta.is_empty():
		# 老工具或别的机器产的模板没有指纹, 只能提醒
		return "没有指纹信息(旧模板), 无法确认它用的是不是当前密钥"
	var now_key := String(ExportTemplateKeyTool.peek().get("key", ""))
	if now_key == "":
		# 还没有密钥 = 还没编过模板, 无从对账, 不要瞎报
		return ""
	var want := fingerprint(now_key)
	if String(meta.get("key_fingerprint", "")) != want:
		return "是用另一把密钥编的(模板 %s / 当前 %s), 导入后会因密钥不符而启动崩溃, 请重新编译" % [
			String(meta.get("key_fingerprint", "?")), want]
	# 版本对账: 先看源码树自己记的版本(模板是从源码树编出来的), 再退回编辑器版本
	# 两者不同(源码树比编辑器旧/新)时, 只比编辑器版本会得出错误结论
	var src_dir := ExportTemplateBuildTool.source_dir()
	var src_ver := ExportTemplateProbeTool.source_version(src_dir) if ExportTemplateProbeTool.source_ok(src_dir) else ""
	var built := String(meta.get("source_version", ""))
	if built == "":
		built = String(meta.get("godot", ""))
	var now := src_ver if src_ver != "" else ExportTemplateProbeTool.version_tag()
	if built != "" and now != "" and built != now:
		return "是 Godot %s 的源码编的, 当前源码树是 %s, 版本不一致请重新编译" % [built, now]
	return ""
