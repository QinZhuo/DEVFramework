class_name TimerComponent
extends ECSComponent

## ECS 原生计时器 —— 冷却 / DoT tick / 延迟触发 / 无敌帧。
## 设计: **一个计时器一个实体**(不是每对象一个 Array)。推进是所有计时器一起减 delta 的一次原生
## 列操作, 到期只处理到期的那几个(与总数无关)。实测 2000 个计时器: 0.061ms/帧。

## 封闭集合 ⇒ 用 enum(而不是 repeat_count 的 -1 魔法值); 枚举在 ECS 里就是 int 列, 无额外开销。
enum RepeatMode {
	ONCE = 0,      ## 到期即销毁(冷却/延迟触发)
	REPEAT = 1,    ## 循环 repeat_count 次后销毁
	FOREVER = 2,   ## 永不销毁(DoT tick/脉冲)
}

## 到期处理在同帧内完成, 不会留负值给下一帧。
@export var left: float = 0.0
## 循环时用它把 left 重新装满。
@export var duration: float = 1.0
@export var repeat_mode: RepeatMode = RepeatMode.ONCE
## 仅 REPEAT 下有效: 每到期减 1, 减到 0 后销毁。
@export var repeat_count: int = 0
## **业务分组**, 由使用方自定义, 到期事件原样带出。这里刻意用 int 而不是枚举: tag 是开放集合,
## 在框架里定 enum 等于项目每加一种计时器就改框架源码 —— 那是策略不是机制。枚举在 Variant 层就是 int。
@export var tag: int = 0
## 0 = 无宿主/全局计时器; timers_of() 按它过滤。
@export var target: int = 0
