@tool
class_name ExportTemplateHardenTool
extends RefCounted

## 编译期密钥加固: 让密钥不再以明文形式躺在模板二进制里。
##
## 两步, 都是给引擎源码打补丁, 编译完立刻 git checkout 还原:
## 1. core/core_builders.py 的 encryption_key_builder 改成写全零数组 ——
##    SCRIPT_AES256_ENCRYPTION_KEY 传进去的明文就不会落进 .rodata,
##    直接按字节搜那把 32 字节密钥会一无所获。
##    (旧版 keyguard.py 只改 memcpy, 数组本身还在, 明文照样能扫出来 —— 这是它最大的漏洞)
## 2. core/io/file_access_pack.cpp 的两处 key.resize(32); memcpy(...) 换成
##    "分段密文 + 运行时用种子派生掩码还原", 用完立刻清零。
##
## 为什么两处都要改: 4.7.2 里 script_encryption_key 只有两个消费点 ——
## open_pack 解目录(file_access_pack.cpp:344) 与 DirAccessPack::_get_file 解单文件(:572);
## 旧版 keyguard.py 只补了第一处, 第二处仍直接 memcpy 明文数组。
##
## 局限(必须诚实): 这只是提高静态扫描成本, 不是不可破解 —— 密文与掩码种子都在
## 同一个二进制里, 逆向者还原算法就能重建密钥。真正的抗破解要靠加壳/自定义加载器。

## 被补丁的源码文件(相对源码树根)
const BUILDER_FILE := "core/core_builders.py"
const PACK_FILE := "core/io/file_access_pack.cpp"

## 设置键: 关掉就不打补丁, 用官方行为(明文数组)
const KEY_ENABLED := "dev_framework/export_template/harden_key"

const MARK := "[DEVFramework key hardening]"

## 加固是否启用(默认开)
static func enabled() -> bool:
	return bool(ProjectSettings.get_setting(KEY_ENABLED, true))

## 给源码树打补丁。返回 {ok, reason, seed, patched}
static func apply(source_dir: String, key_hex: String) -> Dictionary:
	var key := key_hex.strip_edges().to_lower()
	if not ExportTemplateKeyTool.is_valid(key):
		return {"ok": false, "reason": "密钥不是 64 位十六进制"}
	if source_dir == "":
		return {"ok": false, "reason": "源码目录为空"}

	var builder := source_dir.path_join(BUILDER_FILE)
	var pack := source_dir.path_join(PACK_FILE)
	for p in [builder, pack]:
		if not FileAccess.file_exists(p):
			return {"ok": false, "reason": "源码树缺少 %s" % p}

	var seed := random_seed()
	var seg := _masked_segments(key, seed)

	# ── 1) core_builders.py: 让生成的数组全零, 明文不进二进制 ──
	# 锚点必须唯一: "with methods.generated_wrapper" 在这个文件里有 8 处(每个 builder 一个),
	# 用它做 replace 会把别的 generated 源文件也一起毁掉(实测: AUTHORS_* 未定义, engine.cpp 编译失败)。
	# 所以锚在 encryption_key_builder 自己的那行 buffer = bytes.fromhex(src) 上。
	var anchor := "        buffer = bytes.fromhex(src)"
	var builder_text := FileTool.read_text(builder)
	if builder_text == "":
		return {"ok": false, "reason": "读不了 %s" % builder}
	if builder_text.contains(MARK):
		return {"ok": false, "reason": "%s 里已有上次未还原的加固补丁" % BUILDER_FILE}
	if builder_text.count(anchor) != 1:
		return {"ok": false, "reason": "%s 里预期 1 处 %s, 实际 %d 处(引擎版本不同?)" % [BUILDER_FILE, anchor.strip_edges(), builder_text.count(anchor)]}
	# 仍然校验一次: buffer 变量必须就在密钥 builder 里
	var fn_at := builder_text.find("def encryption_key_builder(target, source, env):")
	var anchor_at := builder_text.find(anchor)
	if fn_at < 0 or anchor_at < fn_at or anchor_at > builder_text.find("def make_certs_header"):
		return {"ok": false, "reason": "%s 的锚点不在 encryption_key_builder 内(引擎版本不同?)" % BUILDER_FILE}
	var zero_line := "        buffer = bytes(32)  # %s 明文密钥不写入二进制, 见 file_access_pack.cpp 的运行时还原\n" % MARK
	var new_builder := builder_text.replace(anchor, zero_line + anchor)
	if FileTool.write_text(builder, new_builder) != OK:
		return {"ok": false, "reason": "写不了 %s" % builder}

	# ── 2) file_access_pack.cpp: 两处 memcpy 换成运行时还原 + 用后清零 ──
	var pack_text := FileTool.read_text(pack)
	if pack_text == "":
		return {"ok": false, "reason": "读不了 %s" % pack}
	if pack_text.contains(MARK):
		return {"ok": false, "reason": "%s 里已有上次未还原的加固补丁" % PACK_FILE}
	var old_block := "\t\t{\n\t\t\tkey.resize(32);\n\t\t\tmemcpy(key.ptrw(), script_encryption_key, 32);\n\t\t}"
	var count := pack_text.count(old_block)
	if count != 2:
		return {"ok": false, "reason": "%s 里预期 2 处 memcpy 站点, 实际找到 %d 处(引擎版本不同?)" % [PACK_FILE, count]}
	var new_block := _decode_block(seed, seg)
	var new_pack := pack_text.replace(old_block, new_block)

	# 用完立刻清零: open_and_parse 内部会把 key 拷进 FileAccessEncrypted::key
	# (core/io/file_access_encrypted.cpp:76), 所以这里清掉局部 buffer 是安全的
	var open_line := "\t\tError err = fae->open_and_parse(f, key, FileAccessEncrypted::MODE_READ, false);"
	if new_pack.count(open_line) != 2:
		return {"ok": false, "reason": "%s 里预期 2 处 open_and_parse, 数量不符" % PACK_FILE}
	var wipe := open_line + "\n" + _wipe_block()
	new_pack = new_pack.replace(open_line, wipe)

	if FileTool.write_text(pack, new_pack) != OK:
		return {"ok": false, "reason": "写不了 %s" % pack}

	return {"ok": true, "reason": "", "seed": seed, "patched": [BUILDER_FILE, PACK_FILE]}

## 还原源码树(git checkout)。返回是否全部还原成功
static func restore(source_dir: String) -> bool:
	var git := ExportTemplateSourceTool.git_binary()
	if git == "":
		return false
	var out: Array = []
	var args := PackedStringArray(["-C", source_dir, "checkout", "--", BUILDER_FILE, PACK_FILE])
	return OS.execute(git, args, out, true) == 0

## 纯 GDScript 复算一遍: 掩码还原后能否得到原密钥(编译前自检, 与 C++ 保持同一算法)
static func verify(key_hex: String, seed: PackedInt32Array) -> bool:
	var key := key_hex.strip_edges().to_lower()
	if not ExportTemplateKeyTool.is_valid(key):
		return false
	var seg := _masked_segments(key, seed)
	var stream := _stream(seed)
	var key_bytes := key.hex_decode()
	for i in key_bytes.size():
		if (int(seg[i]) ^ int(stream[i])) != int(key_bytes[i]):
			return false
	return true

## 掩码后的密文分段: seg[i] = key[i] XOR stream[i]
static func _masked_segments(key_hex: String, seed: PackedInt32Array) -> PackedByteArray:
	var key_bytes := key_hex.strip_edges().to_lower().hex_decode()
	var stream := _stream(seed)
	var out := PackedByteArray()
	for i in key_bytes.size():
		out.append(int(key_bytes[i]) ^ int(stream[i]))
	return out

## xorshift128 生成的 32 字节掩码流。必须与下面 C++ 片段的实现逐位一致。
static func _stream(seed: PackedInt32Array) -> PackedByteArray:
	var a := seed[0] & 0xFFFFFFFF
	var b := seed[1] & 0xFFFFFFFF
	var c := seed[2] & 0xFFFFFFFF
	var d := seed[3] & 0xFFFFFFFF
	var out := PackedByteArray()
	for i in 32:
		var t := (a ^ ((a << 11) & 0xFFFFFFFF)) & 0xFFFFFFFF
		a = b
		b = c
		c = d
		d = (d ^ (d >> 19) ^ t ^ (t >> 8)) & 0xFFFFFFFF
		out.append((d >> 16) & 0xFF)
	return out

## 随机种子(对外公开: 构建前的自检与测试都要用同一套算法)
static func random_seed() -> PackedInt32Array:
	var raw := Crypto.new().generate_random_bytes(16)
	var w := PackedInt32Array()
	for i in 4:
		var v := int(raw[i * 4]) | (int(raw[i * 4 + 1]) << 8) | (int(raw[i * 4 + 2]) << 16) | (int(raw[i * 4 + 3]) << 24)
		w.append(v & 0xFFFFFFFF)
	return w

## C++ 还原片段(两个站点共用同一份静态表)
static func _decode_block(seed: PackedInt32Array, seg: PackedByteArray) -> String:
	var seed_src := ""
	for w in seed:
		seed_src += ("0x%08Xu, " % (int(w) & 0xFFFFFFFF))
	var seg_src := ""
	for i in seg.size():
		if i > 0:
			seg_src += ", "
		seg_src += str(int(seg[i]))
	var lines := PackedStringArray()
	lines.append("\t\t{")
	lines.append("\t\t\t// %s 分段密文 + 运行时还原, 明文密钥不再出现在二进制里" % MARK)
	lines.append("\t\t\tkey.resize(32);")
	lines.append("\t\t\tstatic const uint32_t kg_seed[4] = { %s};" % seed_src)
	lines.append("\t\t\tstatic const uint8_t kg_seg[32] = { %s };" % seg_src)
	lines.append("\t\t\tuint32_t kg_a = kg_seed[0], kg_b = kg_seed[1], kg_c = kg_seed[2], kg_d = kg_seed[3];")
	lines.append("\t\t\tvolatile uint8_t *kg_dst = key.ptrw();")
	lines.append("\t\t\tfor (int kg_i = 0; kg_i < 32; kg_i++) {")
	lines.append("\t\t\t\tuint32_t kg_t = kg_a ^ (kg_a << 11);")
	lines.append("\t\t\t\tkg_a = kg_b;")
	lines.append("\t\t\t\tkg_b = kg_c;")
	lines.append("\t\t\t\tkg_c = kg_d;")
	lines.append("\t\t\t\tkg_d = kg_d ^ (kg_d >> 19) ^ kg_t ^ (kg_t >> 8);")
	lines.append("\t\t\t\tkg_dst[kg_i] = kg_seg[kg_i] ^ (uint8_t)((kg_d >> 16) & 0xFF);")
	lines.append("\t\t\t}")
	lines.append("\t\t}")
	return "\n".join(lines)

static func _wipe_block() -> String:
	var lines := PackedStringArray()
	lines.append("\t\t{")
	lines.append("\t\t\t// %s 用完立刻清零, 免得密钥在进程内存里长期驻留" % MARK)
	lines.append("\t\t\tvolatile uint8_t *kg_w = key.ptrw();")
	lines.append("\t\t\tfor (int kg_i = 0; kg_i < key.size(); kg_i++) {")
	lines.append("\t\t\t\tkg_w[kg_i] = 0;")
	lines.append("\t\t\t}")
	lines.append("\t\t}")
	return "\n".join(lines)
