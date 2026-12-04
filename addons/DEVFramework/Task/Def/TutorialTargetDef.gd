@tool
## 教程目标 — 相对引导宿主 root 的节点路径。
class_name TutorialTargetDef extends Def

## 相对引导宿主。
@export var node_path: NodePath

func resolve(root: Node) -> Node:
	if root == null:
		return null
	return root.get_node_or_null(node_path)
