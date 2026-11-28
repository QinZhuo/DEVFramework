@tool
class_name ExportTemplateMetaTool
extends RefCounted

## 模板身份指纹(sidecar)。每个模板旁边放一个 <模板名>.tplmeta, 记下它是什么版本、用哪把钥匙编的、有没有加固。
##
## 解决的真实事故: 模板嵌的是钥匙 A, 导出时引擎用的是钥匙 B(环境变量或 preset),
## 导出会"成功", 但游戏启动时报
##   The MD5 sum of the decrypted file does not match the expected value.
## 有了指纹, 导出前就能对账并提示"模板与当前密钥不一致, 请重编"。
##
## 指纹只存密钥的 SHA-256 前 16 位(不可逆), 不落明文密钥。

const SUFFIX := ".tplmeta"
const FINGERPRINT_LEN := 16

## 密钥指纹: SHA-256(密钥小写) 前 16 个十六进制字符
static func fingerprint(key_hex: String) -> String:
	var k := key_hex.strip_edges().to_lower()
	if k == "":
		return ""
	return k.sha256_text().substr(0, FINGERPRINT_LEN)

## sidecar 路径(模板文件同目录同名 + .tplmeta)
static func meta_path(template_path: String) -> String:
	return template_path + SUFFIX

## 写指纹。返回是否成功
static func write(out_dir: String, template_name: String, platform: String, arch: String, key_hex: String, hardened: bool) -> bool:
	if template_name == "" or out_dir == "":
		return false
	var cfg := ConfigFile.new()
	cfg.set_value("template", "name", template_name)
	cfg.set_value("template", "godot", ExportTemplateProbeTool.version_tag())
	cfg.set_value("template", "full_config", ExportTemplateProbeTool.template_dir_name())
	cfg.set_value("template", "platform", platform)
	cfg.set_value("template", "arch", arch)
	cfg.set_value("template", "target", "template_release")
	cfg.set_value("template", "key_fingerprint", fingerprint(key_hex))
	cfg.set_value("template", "hardened", hardened)
	cfg.set_value("template", "built_at", Time.get_datetime_string_from_system())
	cfg.set_value("template", "built_by", "DEVFramework ExportTemplate")
	return cfg.save(out_dir.path_join(template_name + SUFFIX)) == OK

## 读一枚指纹; 文件不存在或读不了返回空字典
static func read(template_path: String) -> Dictionary:
	var path := meta_path(template_path)
	if not FileAccess.file_exists(path):
		return {}
	var cfg := ConfigFile.new()
	if cfg.load(path) != OK:
		return {}
	var out := {}
	for k in cfg.get_section_keys("template"):
		out[k] = cfg.get_value("template", k)
	return out

## 对账: 这份模板和"现在要用的钥匙/引擎版本"是否匹配。
## 返回一句人话(不匹配原因), 匹配或无从判断时返回空串。
static func mismatch(template_path: String) -> String:
	if not FileAccess.file_exists(template_path):
		return "文件不存在"
	var meta := read(template_path)
	if meta.is_empty():
		# 老工具或别的机器产的模板没有指纹, 只能提醒
		return "没有指纹信息(旧模板), 无法确认它用的是不是当前密钥"
	var want := fingerprint(ExportTemplateKeyTool.ensure())
	if String(meta.get("key_fingerprint", "")) != want:
		return "是用另一把密钥编的(模板 %s / 当前 %s), 导入后会因密钥不符而启动崩溃, 请重新编译" % [
			String(meta.get("key_fingerprint", "?")), want]
	var built := String(meta.get("godot", ""))
	var now := ExportTemplateProbeTool.version_tag()
	if built != "" and built != now:
		return "是 Godot %s 编的, 当前编辑器是 %s, 版本不一致请重新编译" % [built, now]
	return ""
