extends PanelContainer

## 池化视图示例：显示数据 + 自己的实例号。
## 重刷后实例号不变 = 池真的复用了节点（而不是又 instantiate 了一批）。

var data: int = 0:
	set(value):
		data = value
		_update()

@onready var _label: Label = $Label


## 池复用 = 重新出生（见 Core/Pool/Pool.gd）：入树跑 _ready、出树跑 _exit_tree。
## 所以"借出"与"归还"的外观直接写在这两个引擎回调里，不再有 on_pool_get / on_pool_return 钩子。
func _ready() -> void:
	modulate = Color.WHITE
	_update()

func _exit_tree() -> void:
	modulate = Color(0.55, 0.55, 0.55)

## data 可能在进树前就被写入（create_view 先赋值再挂载），故取不到 label 时直接跳过
func _update() -> void:
	if _label == null:
		return
	_label.text = "%d\n#%d" % [data, get_instance_id() % 100000]

