class_name MultiMeshComponent
extends ECSComponent

## 多实例(3D)渲染条目 —— 大量**同网格同材质**实例(子弹/碎片/单位)的视图侧数据。
## 只做 3D: 2D 实例规模小, 走 Node 够用; 会把"逐节点 set_property"顶穿的是 3D 成片实例。
## 与 NodeLink+ECSSyncSystem 是**显式二选一**(无身份成片实例用本组件), 框架不按数量自动切换 ——
## 自动切换会让实体在两后端间迁移(视觉抖动)并静默丢失碰撞/拾取。
## 用法: world.register_component(MultiMeshComponent) → MultiMeshSystem.bind(layer, mm) → sync(world)。
##
## ⚠ 槽位按聚合行序分配: 实体增删会让同层内下标平移(视觉上可能有一帧"对调")。
## 对无身份对象无影响; 需要稳定身份的用 NodeLink + 节点。

## 对应 MultiMeshSystem.bind 的 layer。
@export var layer: int = 0
@export var pos: Vector3 = Vector3.ZERO
## 欧拉角(弧度, YXZ 顺序): 只绕 Y 转填 (0, yaw, 0)。
@export var rot: Vector3 = Vector3.ZERO
@export var scale: Vector3 = Vector3.ONE
## 需 MultiMesh.use_colors = true 才会写入。
@export var color: Color = Color.WHITE
