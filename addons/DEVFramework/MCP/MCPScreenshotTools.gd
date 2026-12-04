@tool
extends RefCounted

## ======= 截图域: 请求形状(与进程无关的安全部分) =======

## 不 preload MCPToolContract: 本工具的 schema 是带 enum 的自定义字典, 那里没有对应工厂。

## ======= 请求形状(spec) =======
static func spec() -> Dictionary:
	return {
		"name": "take_screenshot",
		"desc": "截图(capture_type=game 默认需游戏运行/editor 视口/scene 缩略图), 保存 PNG 返回路径; 颜色空间自动判定, 只有偏色时才用 color_mode 覆盖。**只找可点元素请用 get_interactables**(结构化返回 ref), 仅当你能识图时才需要本工具。",
		"schema": {"type": "object", "properties": {
			"capture_type": {"type": "string", "enum": ["game", "editor", "scene"], "description": "模式: game=真实游戏截图(默认, 需游戏运行; 导出运行时=本进程), editor=编辑器视口截图, scene=当前场景缩略图。传错值会直接报错而非静默回落"},
			"max_width": {"type": "integer", "description": "最大宽度, 超过则等比缩小。默认 1280, 传 0 或更大值可保留原始分辨率"},
			"color_mode": {"type": "string", "enum": ["auto", "srgb", "raw"], "description": "颜色处理模式, 默认 auto(按渲染缓冲的实际数据格式自动判定, 出图即所见)。srgb=强制补一次 linear→sRGB 编码(认定读回的是线性光值), raw=强制不转换(认定读回的已是显示值)。只有确认出图偏色时才需要手动指定"}
		}},
	}

## 从 MCP 入参里挑出**调用方显式指定**的颜色处理项, 交给 ScreenshotTool 的 opts。
static func color_opts(args: Dictionary) -> Dictionary:
	var out := {}
	if args.has("color_mode"):
		out["color_mode"] = VariantTool.get_string(args, "color_mode", ScreenshotTool.COLOR_AUTO)
	return out

## ======= 截断收口在哪 =======
