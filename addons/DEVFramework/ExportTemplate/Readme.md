# ExportTemplate 加密导出模板

在编辑器内用本机 Godot 源码编出**带密钥的导出模板**，产物落到 `<项目>/export_templates`。
导出侧不用再手填模板路径或密钥：导出插件同时接管 `custom_template/release` 与 `custom_template/debug`，导出期自动注入密钥。Debug 导出走同一份加密模板，不需要第二份产物。

## 没有面板，也没有设置项

入口只有一个菜单（由 `EditorScriptMenuTool` 自动扫描 `Tool/` 与 `Editor/` 目录注册）：**项目→工具→EditorScript→编译加密导出模板**，点了先体检再构建，输入没变就秒回「跳过」。

**没有"强制重编"**。该不该重编由构建指纹决定：源码 HEAD、密钥、Python/SCons、编译器、并行度任何一项变了就自动重编，全都没变才跳过。多留一个人工开关，只会让人在什么都没改的情况下白跑二十分钟，还得单独处理"SCons 认为无需重链接"这个边界。

## 三条不变量（先看这个）

1. **密钥项目优先**。项目 `.godot/export_credentials.cfg` 里已有密钥就用它（那就是 `.pck` 已经用的那把钥匙），没有才生成。否则模板与 `.pck` 用不同钥匙，导出的包启动必报 `The MD5 sum of the decrypted file does not match`。
2. **本模块不改项目文件**。`export_presets.cfg` 只读；预设缺 `encrypt_pck`、过滤器为空、旧模板路径失效、模板指纹对不上，都只在体检输出与导出面板的选项警告里报出来，由你去 项目→导出 修。
3. **每次构建都会改引擎源码再还原**。加固补丁打在 `core/core_builders.py` 与 `core/io/file_access_pack.cpp` 上，编译结束（无论成败）立刻 `git checkout` 还原，并删掉本轮生成的明文密钥源文件。

## 文件

主链路：`ExportTemplateBuild`（入口 `EditorScript`，先体检再构建）→ `ExportTemplateBuildTool`（编排：探测 → 定密钥 → 抢跨进程锁 → 打补丁 → 编译 → 还原补丁 + 清密钥源文件 → 落地产物 → 写指纹）→ `ExportTemplateProcessTool`（拼 SCons 命令行、按 SCons 输出协议过滤日志；起进程/轮询/杀树走 `Core/Editor/Generate/BuildProcessTool`）→ `ExportTemplateDeployTool`（产物发现与命名、写 `.gdignore`）。

其余各管一块，纯只读的不要写成写：`ProbeTool` 环境探测（源码树、Python、SCons、MinGW、PATH、并行度，进程内缓存）、`SourceTool` 源码树还原、`KeyTool` 密钥解析与注入、`MetaTool` 模板指纹、`PresetTool` 预设体检、`HardenTool` 密钥加固、`PresetFilter`（`EditorExportPlugin`，覆写 `custom_template/release` 与 `/debug`）。

## 用起来

1. **什么都不用配**。源码固定取 `<项目根>/../godot_source`（全机只有一份）。
2. 装 SCons：`python -m pip install "scons>=4.4"`（引擎 `SConstruct` 要求 SCons 4.4 / Python 3.9）。
3. 点菜单。源码树已有编译产物时约 6 分钟；全新源码树首次全量 15 分钟以上。macOS 模板是 universal，要按 arm64 与 x86_64 各编一遍再 `lipo -create`，耗时大致翻倍（两遍仍各自受益于 `bin/` 增量缓存）。
4. 它先打印体检（源码 / Python / SCons / MinGW / 密钥来源 / 本机产物 / 各平台预设模板），只读不改；然后构建，日志进输出面板。
5. 再点一次，构建指纹的输入全没变就 **1 秒内返回「跳过」**。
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

凡是"只有一种合理取值"的东西都写死：

| 项 | 固定值 | 理由 |
|---|---|---|
| 源码树 | `<项目根>/../godot_source` | 源码全机只有一份 |
| 产物目录 | `<项目根>/export_templates` | 与官方同名；必须入库，跨平台流程靠它传递 |
| 目标 | `template_release` | Debug 复用同一份模板 |
| 并行度 | `Engine.get_processor_count()` 夹在 2–16 | 再让人调只会调错 |
| 硬超时 | 7200 秒（另有 900 秒零推进 + 无编译器进程判死） | 对任何机器都够 |
| Python | 自动探测 PATH 上的 `python`/`python3` | 多解释器是极少数情况 |
| 架构 | 非 macOS：`Engine.get_architecture_name()`；macOS 恒为 `universal` | macOS 模板本来就要两个架构 |
| 密钥加固 | **恒开** | 关掉等于把明文密钥写进二进制 |

引擎侧环境变量（不归项目设置管）：导出期 `GODOT_SCRIPT_ENCRYPTION_KEY`、构建期 `SCRIPT_AES256_ENCRYPTION_KEY`。构建结束会把这两个连同被前置的 `PATH` 一起**还原成用户原来的样子**（不是裸 unset）。

## 构建指纹：输入没变就不重编

`ExportTemplateBuildTool.fingerprint(platform)` 是这些输入的 SHA-256：`target`、`platform`、`arch`、源码树 git HEAD、源码树 version.py 版本、当前密钥指纹、Python 解释器、SCons 版本、编译器、并行度、SCons 参数表、**加固补丁改动的 4 个引擎源码文件的字节内容**（共 91 KB，算一遍 1.1 ms）。

**全部按内容算，一个时间戳都不用。** 加固补丁每次构建都要改写那 4 个文件（另两个是 `core/SCsub`、`SConstruct`），编完再还原；用 mtime 的话它们的时间戳每次都被推到现在，于是**三个共用同一份源码树的项目互相把对方的模板判成过期**，各白编 4~7 分钟。按内容算则免疫：打完补丁再还原，字节一字不差。

`skip_reason(platform)` 返回空串才允许跳过；否则给出具体原因（产物还不存在 / 模板缺少指纹文件 / 模板没有构建指纹 / 输入已变化），原因会直接打印在菜单运行前的体检里。

**指纹存在产物旁边**（`.tplmeta` 的 `build_fingerprint` 键），不放在 `.godot/` 下：它描述的就是**这份产物**，而产物要入库、跨机器交接。放 `.godot/` 里换台机器 clone 下来模板在、指纹不在（白编一次）；同机换平台编还会互相覆盖。

## 模板指纹（`.tplmeta`）

每个模板旁边写一个 `<模板名>.tplmeta`（ConfigFile 段 `template`），只留导出前真会被比对的字段：`source_version`、`key_fingerprint`（密钥 SHA-256 前 16 位，不可逆）、`build_fingerprint`、`platform` / `arch` / `target` / `godot` / `full_config` / `built_at`。

为什么必须有它：模板嵌的是钥匙 A、导出时引擎用的是钥匙 B 时，导出会**成功**，游戏一启动才报 `The MD5 sum of the decrypted file does not match`。有指纹就能在导出前对账，`ExportTemplatePresetFilter` 的选项警告会直说「是用另一把密钥编的，请重新编译」；没有 sidecar 时提示「无法确认它用的是不是当前密钥」。

版本对账优先比 `source_version`（模板是从源码树编的），没有该键时才退回比编辑器版本。

## 密钥加固到底做了什么

三步都做，缺一步就等于白做：

1. `encryption_key_builder` 生成全零数组 —— `SCRIPT_AES256_ENCRYPTION_KEY` 传进去的明文不再进 `.rodata`。
2. `file_access_pack.cpp` **两处** `key.resize(32); memcpy(...)`（解包目录、解单文件）换成「分段密文 + xorshift128 掩码还原」，种子每次构建随机，用完 `volatile` 清零。只 patch 第一处的话，二进制里仍能搜出那 32 字节。
3. **构建收尾删掉 `core/script_encryption_key.gen.cpp`**。`core/SCsub` 会把它生成在**源码树**里，内容是明文的十进制数组；`.gitignore` 的 `*.gen.*` 只挡提交，挡不住同机读取、备份和同步盘。

边界：密文与种子在同一个二进制里，逆向者还原算法就能重建密钥。它抬高的是静态扫描成本，不是不可破解；真抗破解要加壳或自定义加载器。另外 `open_and_parse` 会把 key 拷进 `FileAccessEncrypted::key`，所以清掉局部 buffer 不影响解密。

## 坑

1. **只支持宿主平台 + `template_release`**：跨平台要目标平台工具链（Android SDK/NDK、Xcode），不在本模块范围；非宿主预设只报「无法在本机校验」。宿主是 Windows / Linux / macOS，其余系统直接返回「不在支持范围」，不会静默什么都不做。
2. **加固补丁的锚点位置敏感**：`core_builders.py` 里 `with methods.generated_wrapper(...)` 出现 8 次，拿它当锚点会毁掉 authors/license 等五个生成器（编出来报 `use of undeclared identifier 'AUTHORS_LEAD_DEVELOPERS'`）。现锚在全文件唯一的 `buffer = bytes.fromhex(src)`，并校验它落在 `def encryption_key_builder` 与 `def make_certs_header` 之间；命中数不是 1 就报「引擎版本不同」并中止。
3. **只发真实存在的 SCons 参数**：`pch=yes` / `ccache=yes` / `strip=yes` / `tools=no` / `d3d12=yes` 等要么 4.7 的 `SConstruct` 里没有，要么本来就是默认值。密钥只认环境变量；要缓存用 `cache_path` + `cache_limit`。
4. **`create_process` 不建管道**，输出必须显式重定向到日志，收尾还要补读几轮（退出码先到、刷盘后到）。**子进程与本进程日志必须分两个文件**：cmd 的 `>>` 独占句柄，本进程再写同一文件时，编辑器的安全保存（`safe_save_on_backup_then_rename`）会不断留下 `.tmp` 并抛引擎错误，表现为反复弹"文件正被使用、被锁定或权限不足"。所以子进程写 `raw_scons.log`、本进程写 `build.log`，写不进去时静默降级只警告一次。
5. **启动器为什么存在**：商店版 Python 的 `pip --user` 目录带陈旧的 `pathlib.py` 等 stdlib 副本，用 `PYTHONPATH` 前置会遮蔽 stdlib（`cannot import name 'Sequence' from 'collections'`）；`scons_launcher.py` 改用 `sys.path.append` 只做追加，再 `runpy.run_module("SCons")`，写在 `res://.godot/export_template/`。
6. **产物命名按平台不同**：Windows `windows_release_x86_64.exe`、Linux `linux_release.x86_64`（点号）、macOS 是整包 zip（见 14）；架构取自 `Engine.get_architecture_name()`。console 两种写法都要认（`.console.exe` 与 `_console.exe`）。发现必须做**段边界匹配**（`x86_64` 会命中 `...x86_64.llvm.exe` 这类变体），**不能用"mtime ≥ 本次构建开始时间"过滤** —— SCons 认为无需重链接时不会碰产物，那样会把好产物判成不存在。
7. **命令里的路径必须加引号**：项目路径含空格时 `cmd` 会在空格处截断。
8. **加密三件套互相依赖**：`encrypt_pck=true` 但 `encryption_include_filters` 为空时一个字节都不会加密（`r_encrypt` 恒 false）；`encrypt_pck` 没有 setter、`EditorExport` 也没注册给脚本，只能人去 项目→导出 勾，插件只做体检；加密模板没编出来时不做覆写（否则引擎直接报 Custom release template not found），改在选项警告里提示。
9. **不要声明自定义导出选项**：`_get_export_options` 返回的选项会被引擎写进 `export_presets.cfg`，与「不改项目文件」冲突；警告要挂在引擎官方的 `custom_template/release` 上。
10. **输出目录要 `.gdignore`**，否则 `.exe` / `.zip` 可能被收进资源树进而打进 `.pck`。
11. **不要给 `JobTool` 加任务**：它的"无进展 300 秒 / 总时长 3600 秒"判死挡不住一次 15 分钟以上、中间常有几分钟无进度上报的构建，套进去会被判超时。
12. **加固补丁必须全有或全无**：两个文件的锚点全部校验通过才写盘，写第二个失败就回滚第一个；异常中断留下的脏改动下一次构建会自动 `git checkout` 还原。补丁是"改源码"且不可关。
13. **对账必须纯只读**：`mismatch()` 会被导出面板的 inspector 反复调用，内部一旦调 `ensure()`，只是打开 项目→导出 就会凭空生成并落盘一把密钥。只能用 `peek()`。
14. **macOS 模板是整包 zip**：`supported_arches` 只有 `x86_64` / `arm64`，`validate_arch` 碰到 `universal` 直接 `sys.exit(255)`，所以要两个架构各编一遍再 `lipo -create`（`assemble_macos` 校验两片都在、≥10 MB）。外壳取 `misc/dist/macos_template.app` 用 `ZIPPacker` 逐文件写条目，产出 `godot.macos.template_release.universal.zip`；引擎只认 `macos_template.app/Contents/...` 条目前缀，且 `Contents/MacOS/godot_macos_release.universal` 必须与预设 `binary_format/architecture` 拼出的 `binary_to_use` 一致。两遍构建共用同一个 `bin/obj`（`OBJSUFFIX` 只拼 arch），所以按 arch 依次编、**不能并发**。
15. **跨平台预设不能在本机判"文件不存在"，也不能只在宿主平台才覆写**：预设存的是**出包那台机器**的绝对路径，在本机永远为假；工作流本来就是"Win 端一键导出 Win + Mac"。判据只有一条：**项目 `export_templates/` 里有这个平台的模板就指过去**，与当前操作系统无关；文件不存在则不覆写（引擎对 custom 路径不存在直接判失败）。
16. **不要用 `template_arch()` 猜模板名**：它对非 macOS 返回**本机**架构，Apple Silicon 上会去找不存在的 `windows_release_arm64.exe`，于是"有模板却找不到"，导出静默回落到官方模板（不加密）。统一用 `existing_template(dir, platform, target)` 按平台前缀找；Linux 模板名没有扩展名，`endswith("")` 恒真，要单独挡掉 `.tplmeta` 与 `.console.`。
17. **多把密钥要说出来**：`project_keys()` 返回多于一个时构建日志给警告 —— 加密模板只能对上一把钥匙。
18. **不要无条件把探测到的 MinGW 前置到 PATH**：把差的工具链顶到最前面，`production=yes` → `lto=full` 直接炸 `cc1plus.exe: error: LTO support has not been enabled in this configuration`。规则：**PATH 上已有能跑的 `g++` 就一个字节都不动**，只有根本没有编译器时才前置，并在构建结束随其他环境变量一起还原。编译器版本横幅进了构建指纹，换工具链会自动重编。
19. **子进程看门狗必须用真实时钟**：按"轮询次数 × 0.5 秒"累加会在计时器提前返回（编辑器忙、场景树未开始跑帧）时把正常编译判成"卡死并终止"，一律用 `Time.get_ticks_msec()` 差值。
20. **SCons 4.6+ 换了版本横幅格式**（`SCons: v4.10.1.055b01f429...` 后面拖 commit hash）：老解析只认 `script: v4.x`，会误报「SCons 未安装」、指纹里的 `scons=` 变空。两种前缀都认，版本号截到 `major.minor.patch`。
21. **`ZIPPacker.start_file` 的 permissions 不是八进制字面量**：GDScript 里 `0755` 是十进制 755，而参数是 `FileAccess.UnixPermissionFlags` 位域，写错会得到 `--w----r--`，手工解压出的可执行文件打不开。用 `PERM_FILE` / `PERM_EXEC` 常量。Godot 自己导出不受影响。
22. **SCons 启动器的 site 参数为空时不能传空串**：`""` 在拼接处变成两个空格被 shell 折叠成一个分隔符，`sys.argv[1]` 就变成第一个 SCons 参数。传 `"-"` 占位，启动器里 `if site and site != "-"` 才 append。
