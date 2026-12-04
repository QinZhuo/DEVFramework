@tool
@abstract class_name EntityDef extends Def

@export_multiline var tr_desc: String:
	get():
		return get_desc(null)
@export var icon: Texture2D
@export var color: Color = Color.WHITE
@export var effect: EffectDef

func get_desc(_data) -> String:
	var display_name := get_display_name(_data)
	if effect:
		return str(display_name, '\n', get_def_desc(effect, _data))
	return display_name

func get_display_name(_data) -> String:
	var desc := str("[color=#", color.to_html(false), "]", super._to_string(), "[/color]")
	if icon:
		return str("[img]", icon.resource_path, "[/img]", desc)
	return desc
