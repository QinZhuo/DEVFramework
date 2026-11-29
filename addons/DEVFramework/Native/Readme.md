# Native C++ 原生扩展与共享库

C++ 能力集中在一个共享扩展（`devframework`）：GDScript 侧统一经 `FrameworkNative` 懒加载、校验方法齐备，再拿原生对象。
缺库、缺方法、实例化失败一律 `push_error` 并返回 null，没有静默回退——框架强依赖这个二进制。

| 路径 | 职责 |
|---|---|
| `Native/FrameworkNative.gd` | 唯一的 GDScript 入口：懒加载、类/方法存在性校验、实例缓存 |
| `Native/devframework.gdextension` | 扩展描述：`entry_symbol` 与各平台产物路径 |
| `Native/src/register_types.cpp` | 注册原生类（`GDREGISTER_CLASS`），只在 SCENE 初始化层生效 |
| `Native/src/ecs_core.h` | `ECSCore` 的 C++ 实现（SoA 列存储） |
| 构建中间产物 | `res://.godot/gdextension_build/src/`（CMakeLists + `generated/*.cmake`，每次构建刷新，**不进版本库**） |
| 构建缓存/日志 | `res://.godot/gdextension_build/<平台-架构-类型>/`（`build.log`、`last_build.txt`、`state.txt`） |
| godot-cpp | **项目外**的 `../godot-cpp/`（与 `../godot_source` 同级，三项目共用一份，无需 submodule） |
| junction 插件 | **照编**：`addons/DEVFramework` 是 junction 时，源码与产物仍是同一物理目录，在哪个项目点构建都刷新那一个库（早期按「归属」跳过，导致共享插件的项目一个原生库都编不出来） |

```gdscript
if not FrameworkNative.is_extension_loaded(&"ECSCore"):
	return null

var core := FrameworkNative.get_native(&"ECSCore", [&"create_entity", &"add_component", &"query_rows"])
if core == null:
	return null                                 # 别在这里继续调方法

FrameworkNative.refresh(&"ECSCore")             # 只清某个类的缓存
FrameworkNative.refresh_all()                   # 换库 / 重编后全清
```

构建链：编辑器侧用 `NativeScaffold` 补齐四件套（godot-cpp 浅克隆、`CMakeLists.txt`、`generated/*`、`*.gdextension`），`GDExtensionRebuild` 真编译并把产物部署回插件自己的 `Native/`。生成文件带"由 DEVFramework 生成"标记、从不覆盖用户文件。

**这条链一个设置项都没有**：源码位置（`项目同级/../godot-cpp`）、构建类型（恒 `release`）、并行度（`OS.get_processor_count()` 收敛到 2–16）、超时（硬 600 秒 / 卡死 500 秒）全部内置。

```text
共享 godot-cpp 的版本由**人**决定, 工具只做只读体检:
本地缺对应快照时它打印 git 命令, 不会自己 checkout —— 那会连带作废
其它项目的 CMake 缓存(每个 280 MB 起)。
```

## 坑

1. `Native/` 禁止移动或改名：`.gdextension` 的 `[libraries]` 是相对它的 `res://` 绝对路径，`FrameworkNative.NATIVE_EXTENSION_PATH` 也硬编码为 `res://addons/DEVFramework/Native/devframework.gdextension`。
2. 改完 `Native/src/**` 必须重新构建，否则跑的是旧库且不会报错（内容指纹会因此对不上，下次构建自动重编）；Windows 上编辑器进程会锁住 dll，部署会退化成改写 `.gdextension` 指向新产物，必须重载编辑器才生效。
3. 别把 `Native/` 里以 `~` 开头的文件当垃圾清：`~lib...` 是引擎运行期把扩展库复制成 `~原名` 再加载的产物，被进程占用删不掉，重启编辑器后可清；枚举这类残留必须开 `dir.include_hidden = true`（Windows 的 ReplaceFile 残留带 hidden 属性，默认枚举看不到）。
4. `debug` 条目实际指向 release 产物（`windows.debug` / `macos.debug` 都写的是 release 文件名），用 debug 模板跑也拿不到带调试符号的库；`linux` 两个条目已声明，但目录里没有对应 `.so`。
5. 失败是 `push_error` 而不是警告：检查 `compatibility_minimum`（4.3）、`entry_symbol`（`devframework_library_init`）与产物是否匹配当前平台/架构。
6. 类名与方法名是硬契约：GDScript 侧靠 `required_methods` 列表校验，改 C++ 方法签名不更新这份清单会在运行时炸；新增类必须写进 `register_types.cpp` 的 `GDREGISTER_CLASS`，否则 `ClassDB` 里没有。`register_types.h` 里还留着旧入口声明 `initialize_dev_module`（与实际入口名不符），一律以源码和实际文件名为准。


## 构建入口

三种入口走同一份实现（`GDExtensionRebuild`）：

| 入口 | 用法 | 适合 |
|---|---|---|
| MCP 工具 | `build_native`（`action=status` 只比时间戳 / `action=build` 必带 `plugin=<target>`，`restart=true` 完成后自动重载） | AI / 自动化，改完 C++ 的首选 |
| 编辑器菜单 | 项目 → 工具 → EditorScript → `GDExtensionRebuild` | 人手点一下（构建全部 target） |
| 原始 CMake | 下面两行 + 按 `[libraries]` 手动改名 | 排障 |

```bash
# 构建中间产物由工具生成在 .godot 下; godot-cpp 在项目同级(../godot-cpp), 首次使用会自动浅克隆
cmake -S .godot/gdextension_build/src -B .godot/gdextension_build/gdextension-windows-x86_64-release \
      -G "MinGW Makefiles" -DCMAKE_BUILD_TYPE=Release -DGODOTCPP_API_VERSION:STRING=4.7
cmake --build .godot/gdextension_build/gdextension-windows-x86_64-release --config Release --target devframework
```

`-DGODOTCPP_API_VERSION` 可省略（CMakeLists 默认取引擎版本）。这条链路上**没有任何项目设置项**：源码位置、构建类型、并行度、超时全部内置。

## 发布目录里应该有什么

`addons/<插件>/Native/` 是**发布目录**，永远只该有这几类文件（其余都由构建工具在收尾时清掉）：

| 文件 | 说明 | 入库 |
|---|---|---|
| `lib<target>.<平台>.<debug\|release>.<架构>.<ext>` | 规范名动态库，`.gdextension` 声明的就是它 | ✅ |
| `<同名>.buildinfo` | 构建指纹（源码内容 + 编译参数 + godot-cpp 脚本的 sha256） | ✅ 省一次全量编译 |
| `<target>.gdextension` / `FrameworkNative.gd` | 加载声明与胶水脚本 | ✅ |

会被自动清掉的：链接器导入库（`.dll.a` / `.lib` / `.def`）、旁置副本（`.old.<ticks>`，只保留最新一份供回滚）。
清不掉的是 `~libxxx.dll~RF<hex>.TMP` —— 那是 Windows 上引擎"先复制再加载"的副本，被编辑器进程锁着，**重启编辑器后可删**。

## 产物命名

CMake 的 `*_OUTPUT_DIRECTORY` 已把库直出到 `addons/DEVFramework/Native/`，但**链接器直出的是默认名**，必须改成 `.gdextension` 声明的规范名：

| 平台 | 默认名 | 规范名 |
|---|---|---|
| Windows | `devframework.dll` | `libdevframework.windows.release.x86_64.dll` |
| macOS | `libdevframework.dylib` | `libdevframework.macos.release.universal.dylib` |
| Linux | `libdevframework.so` | `libdevframework.linux.release.x86_64.so` |

规范名规则 `lib<target>.<平台>.<debug|release>.<架构>.<ext>`；唯一硬约束是 `[libraries]` 与磁盘文件名一字不差。编辑器一键构建会自动改名。
**不要在 CMakeLists 里加 `OUTPUT_NAME` 去直接产出规范名**：部署工具靠"默认名 + 本次链接时间"识别新产物，改了会让探测失效。

## 坑

1. 引擎只在启动时加载 `.gdextension`：部署后必须重启编辑器（或项目 → 重新加载当前项目）才生效；Windows 上编辑器锁住已加载的 dll，覆盖失败时工具会打印手动复制指引。
2. 项目同级的 `../godot-cpp` 不存在时无法构建（构建工具会自动浅克隆；也可手动 `git clone --depth 1 https://github.com/godotengine/godot-cpp ../godot-cpp`）。
3. `build_native action=build` 必须指定 `plugin`（target 名，如 `devframework`）；只构建一个 target 时不要传 `all`，否则没改的插件也会被重链、产物时间戳跟着变。
4. 过期检测**只看内容，不看任何时间戳**：产物旁边有 `<产物名>.buildinfo`，里面是"源码文件内容 + 编译参数 + godot-cpp 构建脚本"的 sha256；构建前重算并与它比对，一致就跳过编译与 CMake 配置（实测 0.1 秒返回）。
   - 为什么不比 mtime：拷备、git checkout、还原、部署都会改时间戳，而"本项目有没有构建缓存"答的是"这个项目编过没有"，两者都决定不了"代码变没变"。旧判据就因此让三个共用同一份 C++ 的项目各编了一遍（实测编出的 `.obj` 逐字节相同）。
   - sidecar 与产物同目录，而那通常是各项目 junction 指向的**同一个物理目录**，所以 A 项目编过，B 项目打开就是新鲜的；没有 sidecar（旧产物/被手删）时自动重编一次建立基线。
5. 构建中间产物（`CMakeLists.txt`、`generated/*.cmake`）住在 `.godot/gdextension_build/src/`：**每个项目一份、每次构建刷新**，属于缓存，删掉也能自动重建；项目目录里只为最终产物（`Native/*.dll`）留位置。
6. **切片工具不能调用宿主未定义的私有方法**：构建入口拆成 `GDExtensionCmakeTool` / `GDExtensionProcessTool` 等切片后，切片里的 `_host._xxx(...)` 必须真的在 `GDExtensionRebuild` 里存在。曾删掉 `_print_out` / `_restart_editor` 的定义却留着调用点：前者让 x86_64 的 `_ready_build_dir` 在 CMake 配置后崩（`Nonexistent function '_print_out'`，表面症状是"CMake 配置失败(release.x86_64)"），后者让菜单构建的"重启编辑器"抛错。新增 `_host._xxx` 调用前先确认宿主有它；不实例化也能查：`load(path).get_script_method_list()`。
7. **共享输出目录会让架构张冠李戴**：`cmake --build` 不带 `--target` 时会重链所有目标，而直出库名不带架构（`libvoxelsupport.dylib`），所以 x86_64 那一轮会把 arm64 的产物覆盖掉。只比 mtime 的"产物已最新"判定会把这份 x86_64 文件改名成 `...arm64.dylib`，随后 lipo 报 `same architectures (x86_64) found`。现在 `_artifact_ready` / `_up_to_date` 用 `lipo -archs` 校验**内容**架构，建前用 `_drop_foreign_artifact` 删掉外来架构直出库以强制重链。
8. **universal 只能写在无架构后缀的键上**：引擎拼库名时按 `平台.类型[.架构]` 逐级回退（架构取 `Engine.get_architecture_name()`），**不认 `macos.release.universal` 这种键名**。这样写等于没写：编辑器（debug 库）与导出包（release 库）都会报 `Can't open GDExtension dynamic library`。正确写法是 `macos.debug` / `macos.release` 都指向 `lib*.macos.release.universal.dylib`，架构专属键（合并后文件已删除）必须删掉——`_gdext_adopt_universal` 现在会这么做，并把仍指向已删除文件的同平台键一并改指 universal。
9. **跳过编译必须发生在配置 CMake 之前**：`cmake` 的 configure 阶段会重写 `CMakeCache.txt` 与 build 目录下的 Makefile/规则文件，即使源码一个字没改也要 4~5 秒，日志看起来就像「明明没改却重新构建了」。`GDExtensionRebuild._run()` 里 `_deploy._up_to_date(...)` / `_artifact_ready(...)` 两个分支都在 `_cmake._ready_build_dir(...)` **之前**返回，只有真要编译时才配置；跳过时构建目录一个字节都不会被碰。
