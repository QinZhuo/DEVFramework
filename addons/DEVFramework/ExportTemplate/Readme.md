# ExportTemplate 加密导出模板

在编辑器内用本机 Godot 源码编出**带密钥的导出模板**，产物落到 `<项目>/export_templates`。
编好之后导出侧不用再手填模板路径或密钥：导出插件同时接管 `custom_template/release` 与 `custom_template/debug`，导出期自动注入密钥。Debug 导出也走同一份加密模板，不需要第二份产物。

## 没有面板，也没有设置项

入口只有一个菜单（由 `EditorScriptMenuTool` 自动扫描 `Tool/` 与 `Editor/` 目录注册）：

| 菜单 | 作用 |
|---|---|
| 项目→工具→EditorScript→**编译加密导出模板** | 体检 → 构建；输入没变就秒回「跳过」 |

**没有"强制重编"**。该不该重编由构建指纹决定：源码 HEAD、密钥、Python/SCons、编译器、并行度任何一项变了就自动重编，全都没变才跳过。多留一个人工开关，只会让人在什么都没改的情况下白跑二十分钟，还得单独处理"SCons 认为无需重链接"这个边界（早期版本的 `start_ms` 时间过滤正是被它坑掉了一次成功构建）。

曾经的底部面板只是在重复一行状态，构建日志本来就 `print()` 进输出面板，所以删掉了。整模块**没有一条 ProjectSettings**。

## 三条不变量（先看这个）

1. **密钥项目优先**。项目 `.godot/export_credentials.cfg` 里已有密钥就用它（那就是 `.pck` 已经用的那把钥匙），没有才生成。否则模板与 `.pck` 用不同钥匙，导出的包启动必报 `The MD5 sum of the decrypted file does not match`。
2. **本模块不改项目文件**。`export_presets.cfg` 只读；预设缺 `encrypt_pck`、过滤器为空、旧模板路径失效、模板指纹对不上，都只在体检输出与导出面板的选项警告里报出来，由你去 项目→导出 修。
3. **每次构建都会改引擎源码再还原**。加固补丁打在 `core/core_builders.py` 与 `core/io/file_access_pack.cpp` 上，编译结束（无论成败）立刻 `git checkout` 还原，并删掉本轮生成的明文密钥源文件。

## 文件

| 文件 | 职责 |
|---|---|
| `Editor/ExportTemplateBuildTool` | 编排：探测 → 定密钥 → 抢跨进程锁 → 打加固补丁 → 编译 → 还原补丁 + 清密钥源文件 → 落地产物 → 写指纹与摘要；另有构建指纹跳过 |
| `Editor/ExportTemplateProcessTool` | 子进程：拼 SCons 命令行、按 SCons 输出协议过滤日志；起进程/轮询/杀树走公共壳 `Core/Editor/Generate/BuildProcessTool` |
| `Editor/ExportTemplateDeployTool` | 产物发现与命名：`bin/godot.<platform>.<target>.<arch>` → `windows_release_x86_64.exe` / `linux_release.x86_64`；macOS 则是两片 `lipo -create` 成 universal，再连 `misc/dist/macos_template.app` 外壳打成 `godot.macos.template_release.universal.zip`；段边界匹配 + 按 mtime 取最新；顺手写 `.gdignore` |
| `Editor/ExportTemplateProbeTool` | 环境探测：源码树 / 版本 / git HEAD、Python、SCons、MinGW、构建 PATH、并行度（进程内缓存）；持有 SCons 启动器 |
| `Editor/ExportTemplateHardenTool` | **密钥加固**：让明文不进二进制 + 两处 `memcpy` 改运行时还原 + 用后清零；含 GDScript 侧算法自检 |
| `Editor/ExportTemplateSourceTool` | 源码树：`git status` 检测残留补丁、`git checkout` 还原、清 `script_encryption_key.gen.cpp` |
| `Editor/ExportTemplateKeyTool` | 密钥：项目优先解析、生成 / 保存 / 脱敏；导出期注入与撤回 `GODOT_SCRIPT_ENCRYPTION_KEY`；另有只读的 `peek()` 供体检与对账用（不生成不写盘） |
| `Editor/ExportTemplateMetaTool` | **模板指纹**：旁边写 `.tplmeta`（源码树版本 / 密钥指纹），导出前对账。纯只读 |
| `Editor/ExportTemplatePresetTool` | **导出预设体检**（纯只读）：未勾 Encrypt PCK / 过滤器为空 / 旧模板失效 / 指纹不符。绝不改写 `export_presets.cfg` |
| `Editor/ExportTemplatePresetFilter` | `EditorExportPlugin`：覆写 `custom_template/release` 与 `/debug`、注入密钥、预设问题与指纹不符提示 |
| `Editor/ExportTemplateBuild` | 入口 `EditorScript`：先打印体检再构建 |

## 用起来

1. **什么都不用配**。源码固定取 `<项目根>/../godot_source`（和旧 Python 工具 `source_dir = "../godot_source"` 一个约定）。
2. 装 SCons：`python -m pip install "scons>=4.4"`（引擎 `SConstruct:4-5` 要求 SCons 4.4 / Python 3.9）。
3. 菜单 **项目→工具→EditorScript→编译加密导出模板** 点一下。本机实测：源码树已有编译产物时 **5.6 分钟**；全新源码树首次全量编译 15 分钟以上。macOS 的模板是 universal，要按 arm64 与 x86_64 各编一遍再 `lipo -create` 合成，所以在这台机器上大约是这个数字翻倍（两遍仍各自受益于 `bin/` 里的增量缓存）。
4. 它先打印一份体检（源码 / Python / SCons / MinGW / 密钥来源 / 本机产物 / 各平台预设模板），只读不改；然后开始构建，日志直接进输出面板。
5. 之后再点同一次，若源码 HEAD、密钥、Python 与 SCons 版本、架构都没变，**1 秒内返回「跳过」**。
6. 之后正常 项目→导出。模板路径与密钥都已自动接管。

跨平台流程（Win 编 Win 模板 → 提交 → Mac 编 Mac 模板 → 提交 → Win 一键导出两个平台）靠的就是 `export_templates/` **入库**：产物目录与 `.tplmeta` 一起提交。

代码调用：

```gdscript
var r := await ExportTemplateBuildTool.build_now()          # {ok, summary, skipped}
var why := ExportTemplateBuildTool.skip_reason("windows")   # "" = 可以跳过
var k := ExportTemplateKeyTool.resolve()                    # {key, source}
var k2 := ExportTemplateKeyTool.peek()                      # 只读版, 不生成不写盘
var bad := ExportTemplatePresetTool.problem()         # "" 表示预设没问题
```

## 没有任何项目设置

全模块**没有一条 ProjectSettings**。凡是"只有一种合理取值"的东西都写死：

| 项 | 固定值 | 理由 |
|---|---|---|
| 源码树 | `<项目根>/../godot_source` | 源码全机只有一份，放同一个位置；换项目不用重填 |
| 产物目录 | `<项目根>/export_templates` | 与官方模板目录同名；必须入库，跨平台流程靠它传递 |
| 目标 | `template_release` | Debug 导出复用同一份模板 |
| 并行度 | `Engine.get_processor_count()` 夹在 2–16 | 再让人调只会调错 |
| 硬超时 | 7200 秒（另有 900 秒零推进 + 无编译器进程判死） | 对任何机器都够 |
| Python 解释器 | 自动探测 PATH 上的 `python`/`python3` | 多解释器是极少数情况 |

| 架构 | 非 macOS：`Engine.get_architecture_name()`；macOS：恒为 `universal` | 跟着编辑器走，不会错；macOS 的模板本来就要两个架构都带 |
| 密钥加固 | **恒开** | 关掉等于把明文密钥写进二进制，没有"不要加固"的合理场景 |
引擎侧的环境变量（不归项目设置管）：导出期 `GODOT_SCRIPT_ENCRYPTION_KEY`（`editor_export_platform.h:49`）、构建期 `SCRIPT_AES256_ENCRYPTION_KEY`（`core/SCsub:190`）。构建结束会把这两个连同被前置的 `PATH` 一起**还原成用户原来的样子**（不是裸 unset）。

## 构建指纹：输入没变就不重编

`ExportTemplateBuildTool.fingerprint(platform)` 是这些输入的 SHA-256：`target`、`platform`、`arch`、源码树 git HEAD、源码树 version.py 版本、当前密钥指纹、Python 解释器、SCons 版本、编译器、并行度、SCons 参数表、**加固补丁改动的 4 个引擎源码文件的字节内容**。

**全部按内容算，一个时间戳都不用。** 这不是洁癖 —— 加固补丁每次构建都要改写 `core/core_builders.py`、`core/io/file_access_pack.cpp`、`core/SCsub`、`SConstruct`，编完再 `git checkout` 还原。用 mtime 的话每编一次这四个文件的时间戳就被推到现在，于是**三个共用同一份源码树的项目互相把对方的模板判成过期**，各白编 4~7 分钟（实测：Showdown 编完，DEV 那个刚编的模板立刻被判「输入已变化」，而 git status 是干净的）。按内容算则完全免疫：打完补丁再还原，字节一字不差。

4 个文件共 91 KB，算一遍 **1.1 ms**。

`skip_reason(platform)` 返回空串才允许跳过；否则给出具体原因（产物还不存在 / 模板缺少指纹文件 / 模板没有构建指纹(旧模板) / 输入已变化）—— 原因会直接打印在菜单运行前的体检里。

**指纹存在产物旁边**（`.tplmeta` 的 `build_fingerprint` 键），不放在 `.godot/` 下。因为它描述的就是**这份产物**，而产物是入库、要跨机器交接的（Windows 编 Windows 模板 → 提交 → Mac 编 macOS 模板 → 提交）。放在 `.godot/` 里有两个毛病：换台机器 clone 下来模板在、指纹不在（白编一次）；同一台机器换平台编会互相覆盖（两个产物共用一个指纹文件）。

## 模板指纹（`.tplmeta`）

每个模板旁边写一个 `<模板名>.tplmeta`（ConfigFile 段 `template`）：`godot`（编辑器版本）、`source_version`（源码树版本）、`full_config`、`platform` / `arch` / `target`、`key_fingerprint`、`build_fingerprint`（构建输入的内容指纹，决定要不要重编）`（密钥 SHA-256 前 16 位，不可逆）、`built_at`。`
只留有人读的字段：`hardened` 恒为真、`built_by` 没人看过，都已删除 —— sidecar 里每个字段都该是导出前真会被比对的输入。

为什么必须有它：模板嵌的是钥匙 A、导出时引擎用的是钥匙 B 时，导出会**成功**，游戏一启动就报 `The MD5 sum of the decrypted file does not match`（踩过）。有指纹就能在导出前对账，`ExportTemplatePresetFilter._get_export_option_warning` 会直接说「是用另一把密钥编的，请重新编译」。旧模板没有 sidecar 时提示「没有指纹信息，无法确认它用的是不是当前密钥」。

版本对账优先比 `source_version`（模板是从源码树编的），没有该键时才退回比编辑器版本。

## 密钥加固到底做了什么

旧 Python 工具只把 `memcpy` 换成拆分 XOR，**密钥数组本身还是明文**，在二进制里直接搜那 32 字节就能拿到（实测旧模板：四段 XOR 全部命中）。现在三步都做：

1. `core/core_builders.py` 的 `encryption_key_builder` 改成生成全零数组 —— `SCRIPT_AES256_ENCRYPTION_KEY` 传进去的明文不再进 `.rodata`。
2. `core/io/file_access_pack.cpp` **两处** `key.resize(32); memcpy(...)`（`:344` 解包目录、`:572` 解单文件）换成「分段密文 + xorshift128 掩码还原」，种子每次构建随机，用完 `volatile` 清零。旧工具只 patch 了第一处，第二处漏了。
3. **构建收尾删掉 `core/script_encryption_key.gen.cpp`**。`core/SCsub:196` 的 `env.CommandNoCache` 会把它生成在**源码树**里，内容是明文的十进制数组 —— 加固只抹二进制而留着这个文件，等于白做。`.gitignore:33` 的 `*.gen.*` 只挡提交，挡不住同机读取、备份和同步盘。

诚实说边界：密文与种子在同一个二进制里，逆向者还原算法就能重建密钥。它抬高的是静态扫描成本，不是不可破解；真抗破解要加壳或自定义加载器。另外 `open_and_parse` 会把 key 拷进 `FileAccessEncrypted::key`（`core/io/file_access_encrypted.cpp:76`），所以清掉局部 buffer 不会影响解密。

## 坑

1. **只支持宿主平台 + `template_release`**。跨平台编模板要目标平台工具链（Android SDK/NDK、Xcode），不在本模块范围。非宿主平台的预设只做「无法在本机校验」的提示。宿主平台是 Windows / Linux / macOS 三个（`HOST_PLATFORM`），不在这张表里的系统直接返回「不在支持范围」，不会静默什么都不做。
2. **加固补丁的锚点是位置敏感的**。`core_builders.py` 里 `with methods.generated_wrapper(...)` 出现 **8 次**（`:11`/`:19`/`:38`/`:63`/`:79`/`:105`/`:140`/`:222`），拿它当锚点会顺手毁掉 authors/donors/disabled_classes/license/version 五个生成器，编出来报 `use of undeclared identifier 'AUTHORS_LEAD_DEVELOPERS'`。现在锚在 `        buffer = bytes.fromhex(src)`（全文件唯一）并校验落在 `def encryption_key_builder` 与 `def make_certs_header` 之间，数量不是 1 就报「引擎版本不同」并中止。
3. **只发真实存在的 SCons 参数**。`pch=yes` / `ccache=yes` / `cache_dir=` / `strip=yes` / `script_encryption_key=` / `tools=no` / `d3d12=yes` 要么在 4.7 的 `SConstruct` 里不存在（选项表 `SConstruct:161-310`），要么本来就是默认值（`platform/windows/detect.py:294`），发了也只是噪音。密钥只认环境变量。要缓存用 `cache_path` + `cache_limit`。
4. **`create_process` 不建管道**，输出必须显式重定向到日志，否则日志根本不生成。收尾要补读几轮（退出码先到、刷盘后到）。
   **子进程日志与本进程日志必须是两个文件**：子进程用 cmd 的 `>>` 独占持有句柄，本进程再写同一文件时 Windows 拿不到写权限；而编辑器默认开着
   `filesystem/on_save/safe_save_on_backup_then_rename`（`drivers/windows/file_access_windows.cpp:197-217`），`FileAccess::open(WRITE)` 会先建
   `build.log<ticks>.tmp` 再 `ReplaceFileW`，替换失败就留下 .tmp 并抛引擎错误 —— 表现为编辑器反复弹"无法写入文件…文件正被使用、被锁定或权限不足"，
   一次构建能留下 22 个 .tmp。所以子进程写 `raw_scons.log`、本进程写 `build.log`，且 `_log()` 写不进去时静默降级只警告一次。
5. **启动器为什么存在**：Windows 应用商店版 Python 把 `pip --user` 的包装进 `%LOCALAPPDATA%\Packages\PythonSoftwareFoundation.Python.*\LocalCache\local-packages\Python3xx\site-packages`，该目录带着陈旧的 `pathlib.py` 等标准库副本。用 `PYTHONPATH` 前置会遮蔽 stdlib（`ImportError: cannot import name 'Sequence' from 'collections'`）；`scons_launcher.py` 用 `sys.path.append` 只做追加，再 `runpy.run_module("SCons")`。启动器写在 `res://.godot/export_template/scons_launcher.py`。
6. **命令里的路径必须加引号**：项目路径含空格时 `cmd` 会在空格处截断。
7. **命名分隔符按平台不同**：Windows `windows_release_x86_64.exe`，Linux `linux_release.x86_64`（点号，`export_template_manager.cpp:403`/`:425`）。架构取自 `Engine.get_architecture_name()`，ARM64 机器上自动变 `windows_release_arm64.exe`。macOS 又不一样：产物本身就是整包 `godot.macos.template_release.universal.zip`，因为 macOS 的自定义模板必须是带 `macos_template.app/` 前缀的 zip，不是单个可执行文件。
8. **console 产物两种写法都要认**：SCons 出 `.console.exe`，官方模板是 `_console.exe`（`editor_export_platform_pc.cpp:177-184` 的 wrapper_extensions 两种都收）。
9. **产物发现必须做段边界匹配**。`x86_64` 前缀会同时命中 `...x86_64.llvm.exe`、`...x86_64.double.exe` 这类变体。现在要求前缀后面紧跟 `.` 或文件名结束（或 `_console`），再按 mtime 取最新。早期还要求 `mtime >= 本次构建开始时间`，这是错的：SCons 认为无需重链接时不会碰产物，那个过滤会把好好的产物判成不存在。
10. **空的加密过滤器等于不加密**。`encrypt_pck=true` 但 `encryption_include_filters` 为空时，`_encrypt_and_store_data` 里 `r_encrypt` 恒为 false（`editor_export_platform.cpp:377-391`），一个字节都不会加密。
11. **加密模板没编出来时不做覆写**：`_get_export_options_overrides` 里文件不存在就返回 `{}`（`editor_export_platform_pc.cpp:107-118` 否则直接报 Custom release template not found），改在 `_get_export_option_warning` 里提示。
12. **`encrypt_pck` 无法用脚本打开**：`EditorExportPreset` 只绑了 `get_encrypt_pck`（`editor_export_preset.cpp:116`），没有 setter；`EditorExport` 单例没注册给脚本（`register_editor_types.cpp:177-182`）。所以只能由人去 项目→导出 勾，插件只做体检。
13. **不要声明自定义导出选项**：`_get_export_options` 返回的选项会被引擎写进 `export_presets.cfg`（`editor_export.cpp:467-475`、`:488-496`、`:119` 的 `config->save`）。早期正是这样把 `devframework/auto_template=true` 写进了用户项目，与「不改项目文件」冲突，现已删除，警告改挂到引擎官方的 `custom_template/release` 上。
14. **输出目录要 `.gdignore`**：否则 `.exe` / `.zip` 可能被收进资源树进而打进 `.pck`（官方模板目录自己也放一份，`export_template_manager.cpp:1453-1454`）。`deploy()` 每次都会补写。
15. **不要给 `JobTool` 加任务**：它的判死是“无进展 300 秒”（`dev_framework/mcp/job_stall_sec`）加“总时长 3600 秒”兜底（`dev_framework/mcp/job_max_sec`），而模板构建要 15 分钟以上、且中间常有几分钟没有任何进度上报 —— 套进去会被判超时。
16. **加固补丁是「改源码」且不可关**。补丁文件在构建前后都会被 `git status` 检查，异常中断留下的脏改动下一次构建会自动 `git checkout` 还原。加固补丁必须**全有或全无**：两个文件的锚点全部校验通过才写盘，写第二个失败就把第一个回滚 —— 早期是"校验一个写一个"，锚点对不上时源码已脏而调用方以为没打过补丁，得靠兜底 checkout 救。
17. **对账必须是纯只读的**。`mismatch()` 会被导出面板的 inspector 反复调用；早期它内部调了 `ensure()`，结果只是打开 项目→导出 就凭空生成并落盘一把密钥。现在只用 `peek()`。
19. **跨平台预设不能在本机判"文件不存在"**：macOS / Linux 预设里存的是**出包那台机器**的路径
   （Showdown 的 macOS 预设写的是 `/Users/hyher/Documents/...`，在 Windows 上永远为假）。而工作流本来就是
   "Win 端一键导出 Win + Mac" —— 导出时 `ExportTemplatePresetFilter` 会跨平台覆写 `custom_template/*`，
   预设里那条旧路径根本不参与导出。所以体检对跨平台预设看的是**本机 `export_templates/` 里那份**能不能用
   （`ExportTemplatePresetTool.local_template()`），而不是预设字符串。早期版本在这里误报"已不存在"，让每次导出都顶一条红字。
18. **多把密钥要说出来**：项目里若有多个预设各存不同密钥，`project_keys()` 会返回多于一个，构建日志会给警告——加密模板只能对上一把钥匙。
19. **不要无条件把探测到的 MinGW 前置到 PATH**。早期版本无条件前置 `GDExtensionProbeTool._find_exe_dir("g++.exe")` 的结果，本机把 `C:/Users/QZ/w64devkit/bin` 顶到了 PATH 最前面，挤掉了原本更好的 LLVM-MinGW，于是 `production=yes` → `lto=full` 直接炸：`cc1plus.exe: error: LTO support has not been enabled in this configuration`（w64devkit 的 GCC 是关掉 LTO 编的）。现在的规则是：**PATH 上已经有能跑的 `g++` 就一个字节都不动**；只有根本没有编译器时才前置探测到的 bin，并在构建结束随其他环境变量一起还原。编译器版本横幅也进了构建指纹，换工具链会自动重编。
20. **子进程看门狗必须用真实时钟**。静默时长原来是"轮询次数 × 0.5 秒"累加，而计时器可能提前返回（编辑器忙、Phantom 场景树未开始跑帧），结果一次正常编译在 2 秒内被判成"卡死 900 秒并终止"（实测踩到）。现在一律用 `Time.get_ticks_msec()` 差值。
21. **macOS 没有 `arch=universal`**。`platform/macos/detect.py:96-98` 的 `supported_arches` 只有 `x86_64` / `arm64`，`platform_methods.py:51-57` 的 `validate_arch` 碰到别的值直接 `print_error` + `sys.exit(255)`（`detect.py:218-220` 那段 universal 分支实际到不了）。所以 universal 模板必须按两个架构各编一遍，再用 `lipo -create` 合并；`ExportTemplateDeployTool.assemble_macos` 会校验合并结果里两片都在、体积不小于 10 MB 才算数。
22. **macOS 模板是整包 zip**。引擎只认 `macos_template.app/Contents/...` 这种条目前缀（`platform/macos/export/export_plugin.cpp:1890-2050`，先 `file.replace_first("macos_template.app/", "")`），`Contents/Info.plist` 里的 `$binary` / `$bundle_identifier` 等占位符由导出期 `_fix_plist` 替换，而 `Contents/MacOS/godot_macos_release.universal` 这个名字必须和预设 `binary_format/architecture` 拼出来的 `binary_to_use` 一致（`export_plugin.cpp:1673`、`:1924`）。外壳取 `misc/dist/macos_template.app`，用 `ZIPPacker` 逐文件写条目即可（`start_file` 会自动补父目录条目，`zip_packer.cpp:73-75`，导出插件对 0 字节条目 `make_dir_recursive` 后跳过）。导出期其实不看 zip 里的权限位 ——`is_executable` 是按文件内容判 Mach-O / lipo 的（`:1595-1597`、`:2034-2036`），但还是按 `rw-r--r--` / `rwxr-xr-x` 写，手工解压才正常。
23. **SCons 4.6+ 换了版本横幅格式**。老解析只认 `script: v4.x`，4.6 起输出的是 `SCons: v4.10.1.055b01f429...`（后面还拖一长串 commit hash），于是体检误报「SCons 未安装」、指纹里的 `scons=` 跟着变空（换了 SCons 版本也不会触发重编）。现在两种前缀都认，超过三段的版本号截到 `major.minor.patch`，避免每次构建因为 hash 变化而白白重编。
24. **`ZIPPacker.start_file` 的 permissions 不是 POSIX 八进制字面量**。GDScript 里 `0644` / `0755` 是**十进制** 644 / 755（GDScript 没有 C 那样的八进制字面量），而参数类型是 `FileAccess.UnixPermissionFlags` 位域（`core/io/file_access.h:65-78`：`READ_OWNER=0x100`、`WRITE_OWNER=0x080`、`EXECUTE_OWNER=0x040`、`READ_GROUP=0x020` …）。直接写 `0755` 会被 `zip_packer.cpp:96-102` 再 `|0100000` 后左移 16 位当 `st_mode`，实测 `zipinfo` 显示成 `--w----r--`，手工解压出来的可执行文件连 `lipo -archs` 都打不开（`Permission denied`）。现在用 `PERM_FILE` / `PERM_EXEC` 两个常量拼枚举值。注意 Godot 导出不受影响，因为它自己 `FileAccess::open(WRITE)` 写文件再按内容 `chmod 0755`。

25. **覆写 `custom_template` 不能只在"本机就是目标平台"时做**。工作流是"Windows 编 Windows 模板 → 提交 → Mac 编 macOS 模板 → 提交 → 回 Windows 一键导出两个平台"，所以 Windows 上必须能导 macOS。早期实现把覆写限制在 `plat == host_platform()`，于是 Windows 端导 macOS 会死在
    `ERROR: 准备模板: 无法找到导出的模板应用："…/Users/hyher/…/godot.macos.template_release.universal.zip"`
    —— 预设里存的是**当初出包那台机器**的绝对路径，在本机永远不存在，而那份 zip 就在项目 `export_templates/` 里（已入库）。判据只有一条：**项目目录里有这个平台的模板就指过去**，与当前操作系统无关。文件不存在则不覆写（引擎对 custom 路径不存在是直接判失败：`editor_export_platform_pc.cpp:113-118`、`platform/macos/export/export_plugin.cpp:2476-2481`）。
26. **不要用 `template_arch()` 去猜"项目里那份模板叫什么名字"**。`template_arch()` 对非 macOS 返回的是**本机**架构，于是 Apple Silicon 上打开 Windows 预设会去找 `windows_release_arm64.exe` —— 而项目里入库的是在 x86 机器上编的 `windows_release_x86_64.exe`，结果"有模板却找不到"，导出静默回落到官方模板（不加密）。统一用 `ExportTemplateDeployTool.existing_template(dir, platform, target)`：按平台前缀找，不猜架构。Linux 模板名没有扩展名，`endswith("")` 恒真，所以要单独挡掉 `.tplmeta` 与 `.console.`。
27. **SCons 启动器的 site 参数为空时不能传空串**。命令行是拼出来的字符串，`""` 在拼接处变成连续两个空格，被 cmd/sh 折叠成一个分隔符 —— `sys.argv[1]` 就变成了第一个 SCons 参数（`platform=windows`），而它随后被 `sys.argv[2:]` 丢掉，SCons 在"没有 platform 参数"的状态下开编。现在传 `"-"` 占位，启动器里 `if site and site != "-"` 才 append。这个源码本身也进了构建指纹（`launcher=`），改启动器会自动重编。
28. **macOS 模板是整包 zip，不是单个二进制**。`export_plugin.cpp:1670` 按 `"godot_macos_" + release/debug + "." + architecture` 在 zip 里找可执行文件，所以 entry 名必须是 `Contents/MacOS/godot_macos_release.universal`（连 `.app` 外壳一起打包，外壳取自源码树 `misc/dist/macos_template.app`）。universal 不是合法的 SCons arch（`platform/macos/detect.py:97` 只认 x86_64/arm64），必须按 `MACOS_BUILD_ARCHES` 各编一遍再用 `/usr/bin/lipo` 合并。
29. **两遍 SCons 构建共用同一个 `bin/obj` 目录**：`SConstruct:1159` 只把 arch 拼进 `OBJSUFFIX`，目标文件本身仍按源文件名共存。本模块的做法是"同一份已打补丁的源码，按 arch 依次编，每遍各自 `assemble_macos` 取产物"，因此不能并发跑两遍。
