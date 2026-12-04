@tool
extends RefCounted

## ======= 截图域: 请求形状(与进程无关的安全部分) =======

## 不 preload MCPToolContract: 本工具的 schema 是带 enum 的自定义字典, 那里没有对应工厂。

## ======= 请求形状(spec) =======
static func spec() -> Dictionary:
	return {
		"name": "take_screenshot",
		"desc": "截图(game 需游戏运行)。找可点元素请用 get_interactables。",
		"schema": {"type": "object", "properties": {
			"capture_type": {"type": "string", "enum": ["game", "editor", "scene"], "description": "game(默认, 需游戏运行)/editor/scene"},
			"max_width": {"type": "integer", "description": "最大宽度, 默认 1280; 0=原分辨率"},
			"color_mode": {"type": "string", "enum": ["auto", "srgb", "raw"], "description": "默认 auto; 偏色时才用 srgb/raw"}
		}},
	}

## 从 MCP 入参里挑出**调用方显式指定**的颜色处理项, 交给 ScreenshotTool 的 opts。
static func color_opts(args: Dictionary) -> Dictionary:
	var out := {}
	if args.has("color_mode"):
		out["color_mode"] = VariantTool.get_string(args, "color_mode", ScreenshotTool.COLOR_AUTO)
	return out

## ======= 截断收口在哪 =======
