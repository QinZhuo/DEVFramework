@tool
class_name ExportTemplateKeyTool
extends RefCounted

## 加密导出模板的密钥: 定权威来源、生成、校验、本地保存, 以及在导出期注入进程环境变量。
##
## 权威来源(用户已定): **项目优先** —— 项目里 export_credentials.cfg 已经存了密钥
## (编辑器导出面板里填过的那把), 就用它; 只有项目没有时才生成并保存到 user://。
## 理由: 模板与 .pck 必须用同一把钥匙。项目里那把是"已经用过的", 反过来覆盖它会让
## 旧模板/旧存档全部失效, 而且 export_credentials.cfg 早就随项目存在, 不需要用户再做任何事。
##
## 引擎侧依据(4.7.2):
## - 项目密钥存在 res://.godot/export_credentials.cfg 的 <preset.N> 段 script_encryption_key
##   (editor/export/editor_export.cpp:105 写、:415-417 读);
## - 导出期优先读环境变量 GODOT_SCRIPT_ENCRYPTION_KEY(editor_export_platform.cpp:1139-1145);
## - 编译期只认环境变量 SCRIPT_AES256_ENCRYPTION_KEY(core/SCsub:190)。
##
## Reset: 进程级 —— static var _env_* 是"本进程环境变量被我们改成什么了"的记账,
## 一旦被 ResetTool 清空, 导出失败后 pop_env 就还不回用户原来的环境。

## AES-256 = 32 字节 = 64 个十六进制字符
const KEY_BYTES := 32
const HEX_LEN := 64
## 兜底保存位置: 项目里没有密钥时才用(按项目隔离, 不随仓库分发)
const STORE_PATH := "user://dev_framework/export_template_key.txt"
## 模块改名前的旧位置: 读到就迁移, 免得用户以为密钥丢了
const LEGACY_STORE_PATH := "user://dev_framework/template_key.txt"

## 引擎导出期读取的密钥环境变量(editor/export/editor_export_platform.h:49)。
## 优先级高于 preset 里存的密钥, 且只影响本进程(platform/windows/os_windows.cpp:2081-2087)。
const ENV_EXPORT_KEY := "GODOT_SCRIPT_ENCRYPTION_KEY"
## 编译期变量: core/SCsub:190 只认 os.environ
const ENV_BUILD_KEY := "SCRIPT_AES256_ENCRYPTION_KEY"

## 注入前的现场, 用于原样还原(用户可能本来就有同名变量)
static var _env_had := false
static var _env_prev := ""
static var _env_active := false

## 来源标记
const SRC_PROJECT := "project"
const SRC_STORE := "store"
const SRC_NONE := "none"

## 64 位十六进制才算合法密钥。
## 用引擎自带的判定: String::is_valid_hex_number(false)(core/ustring.cpp:4762),
## pck_packer.cpp:59 校验导出密钥用的就是它 —— 与引擎保持同一套规则, 别自己写循环。
static func is_valid(key: String) -> bool:
	var k := key.strip_edges()
	return k.length() == HEX_LEN and k.is_valid_hex_number(false)

## 生成新密钥(Crypto 走系统 CSPRNG)
static func generate() -> String:
	var crypto := Crypto.new()
	return crypto.generate_random_bytes(KEY_BYTES).hex_encode()

## 项目 export_credentials.cfg 里的所有合法密钥, 按段顺序去重。
## 多个预设理论上可能各存一把; 实际项目里都是同一把。
static func project_keys() -> Array[String]:
	var out: Array[String] = []
	var path := ProjectSettings.globalize_path("res://.godot/export_credentials.cfg")
	if not FileAccess.file_exists(path):
		return out
	var cfg := ConfigFile.new()
	if cfg.load(path) != OK:
		return out
	for sec in cfg.get_sections():
		var v := String(cfg.get_value(sec, "script_encryption_key", "")).strip_edges().to_lower()
		if is_valid(v) and not out.has(v):
			out.append(v)
	return out

## 项目里的第一把合法密钥; 没有返回空串
static func load_project_key() -> String:
	var keys := project_keys()
	return keys[0] if not keys.is_empty() else ""

## 读回兜底保存的密钥; 不存在或已损坏返回空串。旧路径里有则顺手迁移过来。
static func load_saved() -> String:
	var text := FileTool.read_text(STORE_PATH).strip_edges().to_lower()
	if is_valid(text):
		return text
	var legacy := FileTool.read_text(LEGACY_STORE_PATH).strip_edges().to_lower()
	if is_valid(legacy) and save(legacy) == OK:
		return legacy
	return ""

## 保存密钥(先校验再落盘)
static func save(key: String) -> Error:
	var k := key.strip_edges().to_lower()
	if not is_valid(k):
		return ERR_INVALID_PARAMETER
	return FileTool.write_text(STORE_PATH, k + "\n")

## 当前应该用的密钥: 项目优先, 其次本地保存, 都没有再生成。
## 返回 {key, source}。这是**唯一**会把密钥落盘的入口 —— 只在真正要编译时调用。
static func resolve() -> Dictionary:
	var proj := load_project_key()
	if proj != "":
		# 项目有就用项目的; 顺手同步到 user://, 保证下次 peek 与 resolve 看到同一个答案
		if load_saved() != proj:
			save(proj)
		return {"key": proj, "source": SRC_PROJECT}
	var saved := load_saved()
	if saved != "":
		return {"key": saved, "source": SRC_STORE}
	var fresh := generate()
	if save(fresh) != OK:
		return {"key": "", "source": SRC_NONE}
	return {"key": fresh, "source": SRC_STORE}

## 只看不改: 报告当前会用哪把钥匙, 但不生成、不保存、不迁移。
## 体检与模板对账都必须走这个 —— 否则打开 项目→导出 或点一下菜单就会凭空生出一把密钥。
## 返回 {key, source}
static func peek() -> Dictionary:
	var proj := load_project_key()
	if proj != "":
		return {"key": proj, "source": SRC_PROJECT}
	# 直接读文件而不是走 load_saved(): 后者会顺手把旧路径的密钥迁移过来(也是一次写盘)
	for p in [STORE_PATH, LEGACY_STORE_PATH]:
		var text := FileTool.read_text(p).strip_edges().to_lower()
		if is_valid(text):
			return {"key": text, "source": SRC_STORE}
	return {"key": "", "source": SRC_NONE}

## 来源的中文说明
static func describe_source(src: String) -> String:
	match src:
		SRC_PROJECT: return "项目 export_credentials.cfg"
		SRC_STORE: return "本机 user:// 保存"
		_: return "不可用"

## 显示用脱敏: 只留首尾各 4 位
static func mask(key: String) -> String:
	var k := key.strip_edges()
	if k.length() <= 8:
		return "****"
	return "%s…%s" % [k.substr(0, 4), k.substr(k.length() - 4)]

## 把密钥推进本进程环境变量, 导出期由引擎直接取用(用户无需在导出面板填 key)。
## 返回是否注入成功; 没有可用密钥时返回 false(此时导出仍走 preset 里存的 key)。
static func push_to_env() -> bool:
	if _env_active:
		return true
	var key := String(resolve().get("key", ""))
	if key == "":
		return false
	_env_had = OS.has_environment(ENV_EXPORT_KEY)
	_env_prev = OS.get_environment(ENV_EXPORT_KEY) if _env_had else ""
	OS.set_environment(ENV_EXPORT_KEY, key)
	_env_active = true
	return true

## 撤回注入: 原来有就还原原值, 原来没有就删掉
static func pop_env() -> void:
	if not _env_active:
		return
	_env_active = false
	if _env_had:
		OS.set_environment(ENV_EXPORT_KEY, _env_prev)
	else:
		OS.unset_environment(ENV_EXPORT_KEY)
