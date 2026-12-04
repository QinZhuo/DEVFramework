@tool
class_name CameraBehaviorDef extends Resource

func apply(vcam: VirtualCamera3D, delta: float, instant: bool = false) -> void:
	pass

## **不写回节点**。
func apply_offset(vcam: VirtualCamera3D, pose: Transform3D) -> Transform3D:
	return pose

## 球面/柱面混合的枢纽点。
func get_aim_point(vcam: VirtualCamera3D) -> Variant:
	return null
