class_name CombatState
extends ECSComponent

## 战斗实体的通用状态(玩家/子弹/敌人/拾取物共用)。
##
## 用一个组件覆盖多种实体, 而不是建四个组件: 网络同步的开销主要在
## "每实体每字段"的头部, 组件种类越少, 帧头越短。

## 实体种类, 见 ShooterLogic.KIND_*
@export var kind: int = 0
## 生命值
@export var hp: int = 0
## 归属者 netId(子弹的发射者 / 玩家自己的 netId)
@export var owner: int = 0
## 剩余存活时间(秒); <0 表示不过期
@export var ttl: float = -1.0
## 朝向弧度
@export var aim: float = 0.0
