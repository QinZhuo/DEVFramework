@tool
class_name ExportTemplateBuild
extends EditorScript

## 加密导出模板的唯一入口: 项目→工具→EditorScript→编译加密导出模板。
## 由 Core/Editor/EditorScriptMenuTool 自动扫描注册(只扫 Tool/ 与 Editor/ 目录,
## EditorScriptMenuTool.gd:111), 所以放在 Tool/ 子目录里。
##
## 该不该重编由构建指纹决定, 这里不提供"强制重编": 源码 HEAD / 密钥 / 工具链 / 并行度
## 任何一项变了指纹就变, 会自动重编; 全都没变就跳过。
##
## 只做三件事: 打印体检 → 构建 → 打印结果。没有设置项可调(见 Readme)。

## 菜单调用方不持有实例(_on_tool_pressed 的 inst 是局部变量), 而构建要跑几分钟:
## 用静态引用抱住自己, 否则协程 await 期间实例可能被回收。
## 与 GDExtensionRebuild.gd:9 的 static var _me 同一个理由。
static var _me: ExportTemplateBuild

func _run() -> void:
	if not Engine.is_editor_hint():
		return
	_me = self
	_print_report()
	var box := await ExportTemplateBuildTool.build_now("")
	print("")
	if bool(box.get("skipped", false)):
		print("[ExportTemplate] " + String(box.get("summary", "")))
		ExportTemplateBuildTool.toast("输入未变化, 已跳过编译")
	elif bool(box.get("ok", false)):
		print("[ExportTemplate] 完成")
		ExportTemplateBuildTool.toast("加密导出模板已生成")
	else:
		printerr("[ExportTemplate] 失败, 见上方日志")
		ExportTemplateBuildTool.toast("加密导出模板构建失败, 见输出面板")
	_me = null

## 构建前先体检: 源码 / Python / SCons / 编译器 / 密钥 / 产物 / 各平台预设模板。
## 只读, 不改任何文件。
func _print_report() -> void:
	var src_dir := ExportTemplateBuildTool.source_dir()
	print("━━━━ 加密导出模板 ━━━━")
	print("源码树: %s (%s)" % ["就绪" if ExportTemplateProbeTool.source_ok(src_dir) else "未找到", src_dir])
	var src_tag := ExportTemplateProbeTool.source_version(src_dir)
	var editor_tag := ExportTemplateProbeTool.version_tag()
	if src_tag != "" and src_tag != editor_tag:
		print("版本: 源码树 %s / 编辑器 %s —— 不一致, 模板按源码树版本编" % [src_tag, editor_tag])
	else:
		print("版本: " + (src_tag if src_tag != "" else editor_tag))
	var py := ExportTemplateProbeTool.find_python()
	print("Python: " + (py if py != "" else "未找到"))
	var scons_ver := ExportTemplateProbeTool.scons_version(py)
	print("SCons: " + (scons_ver if scons_ver != "" else "未安装, 先 %s -m pip install \"scons>=%s\"" % [py if py != "" else "python", ExportTemplateProbeTool.SCONS_MIN]))
	# 编译器: PATH 上有没有决定构建用哪套工具链, 探到的 MinGW 兜底只在 PATH 空着时才用
	var cc := ExportTemplateProbeTool.compiler_on_path()
	var fallback := ExportTemplateProbeTool.mingw_bin()
	var cc_text := "PATH 上没有 g++, 也没找到 MinGW"
	if cc != "":
		cc_text = cc
	elif fallback != "":
		cc_text = "PATH 上没有 g++, 将使用 " + fallback
	print("编译器: " + cc_text)
	# peek 而不是 resolve: 体检不该有副作用, 否则点一下菜单就凭空生出一把密钥
	var r := ExportTemplateKeyTool.peek()
	var key := String(r.get("key", ""))
	print("密钥: " + ("%s (来源: %s)" % [ExportTemplateKeyTool.mask(key), ExportTemplateKeyTool.describe_source(String(r.get("source", "")))] if key != "" else "还没有, 构建时会生成"))
	var multi := ExportTemplateKeyTool.project_keys()
	if multi.size() > 1:
		print("警告: 项目里有 %d 把不同密钥, 本模块用第一把" % multi.size())
	if ExportTemplateBuildTool.template_ready():
		print("本机产物: 已编好 (%s)" % ExportTemplateBuildTool.template_arch())
		var why := ExportTemplateBuildTool.skip_reason(ExportTemplateBuildTool.host_platform())
		print("是否需要重编: " + ("不需要, 输入未变化" if why == "" else why))
	else:
		print("本机产物: 尚未编译")
	if ExportTemplateSourceTool.has_generated_key(src_dir):
		print("警告: 源码树里残留明文密钥源文件 %s, 下次构建会自动删掉" % ExportTemplateSourceTool.GENERATED_KEY_FILES[0])
	# 每个平台预设各自的模板: 跨平台时能一眼看出"macOS 那份是旧钥匙编的"
	for row in ExportTemplatePresetTool.platforms():
		var d := row as Dictionary
		print("预设 %s: %s%s" % [
			String(d.get("name", "")),
			String(d.get("template", "")) if String(d.get("template", "")) != "" else "(未指定, 会回落到官方模板)",
			(" — " + String(d.get("note", ""))) if String(d.get("note", "")) != "" else "",
		])
	var problem := ExportTemplatePresetTool.problem()
	if problem != "":
		printerr("导出预设: " + problem)
	print("")
