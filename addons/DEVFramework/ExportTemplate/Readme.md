# ExportTemplate 加密导出模板

在编辑器内用本机 Godot 源码编出**带密钥的导出模板**，产物落到 `<项目>/export_templates`。
编好之后导出侧不用再手填模板路径或密钥：导出插件接管 `custom_template/release`，导出期自动注入密钥。

## 三条不变量（先看这个）

1. **密钥项目优先**。项目 `.godot/export_credentials.cfg` 里已有密钥就用它（那就是 `.pck` 已经用的那把钥匙），没有才生成。否则模板与 `.pck` 用不同钥匙，导出的包启动必报 `The MD5 sum of the decrypted file does not match`。
2. **本模块不改项目文件**。预设缺 `encrypt_pck`、过滤器为空、旧模板路径失效，都只在面板/导出选项里报出来，由你去 项目→导出 修。
3. **每次构建都会改引擎源码再还原**。加固补丁打在 `core/core_builders.py` 与 `core/io/file_access_pack.cpp` 上，编译结束（无论成败）立刻 `git checkout` 还原。

## 文件

| 文件 | 职责 |
|---|---|
| `ExportTemplateBuildTool` | 编排：探测 → 定密钥 → 打加固补丁 → 编译 → 还原补丁 → 落地产物 → 写摘要；另含导出预设体检（只读） |
| `ExportTemplateProcessTool` | 子进程：写 `.cmd`、`OS.create_process` 不建管道、轮询退出码、尾读日志、超时杀进程树 |
| `ExportTemplateDeployTool` | 产物发现与命名：`bin/godot.<platform>.<target>.<arch>` → `windows_release_x86_64.exe` |
| `ExportTemplateProbeTool` | 环境探测：源码树、Python、SCons、MinGW、并行度；持有 SCons 启动器 |
| `ExportTemplateHardenTool` | **密钥加固**：让明文不进二进制 + 两处 `memcpy` 改运行时还原 + 用后清零；含 GDScript 侧算法自检 |
| `ExportTemplateSourceTool` | 源码树：`git status` 检测残留补丁、`git checkout` 还原、清 `script_encryption_key.gen.cpp` |
| `ExportTemplateKeyTool` | 密钥：项目优先解析、生成 / 保存 / 脱敏；导出期注入与撤回 `GODOT_SCRIPT_ENCRYPTION_KEY` |
| `ExportTemplatePresetFilter` | `EditorExportPlugin`：覆写 `custom_template/release`、注入密钥、预设问题提示 |
| `ExportTemplatePanelView` | 底部面板 **Template**：环境与密钥一行、编译 / 自检 / 打开目录、实时日志 |

## 用起来

1. 项目设置填 `dev_framework/export_template/source_dir` 指向 Godot 源码根（含 `SConstruct` 与 `version.py`）。
2. 装 SCons：`python -m pip install "scons>=4.4"`（引擎 `SConstruct:4-5` 要求 SCons 4.4 / Python 3.9）。多解释器时用 `dev_framework/export_template/python` 指定绝对路径。
3. 底部面板 **Template** 点「编译加密模板」。本机实测：源码树已有编译产物时 **5.6 分钟**；全新源码树首次全量编译约 15 分钟以上。
4. 面板「自检」按钮列出源码/Python/SCons/密钥/预设/产物状态，有问题会先告诉你去哪里改。
5. 之后正常 项目→导出。模板路径与密钥都已自动接管。

代码调用：

```gdscript
var r := await ExportTemplateBuildTool.build_now()   # {ok, summary, state, log}
var k := ExportTemplateKeyTool.resolve()             # {key, source, created}
var bad := ExportTemplateBuildTool.preset_problem()  # "" 表示预设没问题
```

## 设置（`dev_framework/export_template/`）

| 设置 | 默认 | 说明 |
|---|---|---|
| `source_dir` | 空 | Godot 源码根，绝对路径 |
| `output_dir` | `export_templates` | 产物目录，相对项目根；也是导出插件查找模板的地方 |
| `jobs` | 0 | 并行度，0=核数（限制 2–16） |
| `cache_path` | 空 | SCons 缓存目录，空=不启用 |
| `reveal_after_build` | false | 编完自动打开产物目录 |
| `hard_timeout_sec` | 7200 | 硬超时；另有 900 秒零推进+无编译器进程判死 |
| `python` | 空 | 指定解释器绝对路径 |
| `harden_key` | true | 编译期密钥加固（改引擎源码，编完还原） |
| `auto_inject_key` | true | 导出期自动注入密钥；关掉则用 preset 里存的 key |

引擎侧的环境变量（不归项目设置管）：导出期 `GODOT_SCRIPT_ENCRYPTION_KEY`（`editor_export_platform.h:49`）、构建期 `SCRIPT_AES256_ENCRYPTION_KEY`（`core/SCsub:190`）。

## 密钥加固到底做了什么

旧 Python 工具只把 `memcpy` 换成拆分 XOR，**密钥数组本身还是明文**，在二进制里直接搜那 32 字节就能拿到（实测本机旧模板：`credentials_key xor_seg0` 等多段可命中，说明只做了 memcpy 那层）。现在两步都做：

1. `core/core_builders.py` 的 `encryption_key_builder` 改成生成全零数组 —— `SCRIPT_AES256_ENCRYPTION_KEY` 传进去的明文不再进 `.rodata`。
2. `core/io/file_access_pack.cpp` **两处** `key.resize(32); memcpy(...)`（`:344` 解包目录、`:572` 解单文件）换成「分段密文 + xorshift128 掩码还原」，种子每次构建随机，用完 `volatile` 清零。

诚实说边界：密文与种子在同一个二进制里，逆向者还原算法就能重建密钥。它抬高的是静态扫描成本，不是不可破解；真抗破解要加壳或自定义加载器。另外 `open_and_parse` 会把 key 拷进 `FileAccessEncrypted::key`（`core/io/file_access_encrypted.cpp:76`），所以清掉局部 buffer 不会影响解密。

## 坑

1. **只支持宿主平台 + `template_release`**。跨平台编模板要目标平台工具链（Android SDK/NDK、Xcode），不在本模块范围。
1.1 **加固补丁的锚点是位置敏感的**。`core_builders.py` 里 `with methods.generated_wrapper(...)` 出现 **8 次**（:11/:19/:38/:63/:79/:105/:140/:222），拿它当锚点会顺手毁掉 authors/donors/disabled_classes/license/version 五个生成器，编出来报 `use of undeclared identifier 'AUTHORS_LEAD_DEVELOPERS'`。现在锚在 `        buffer = bytes.fromhex(src)`（全文件唯一）并校验落在 `def encryption_key_builder` 与 `def make_certs_header` 之间。
2. **只发真实存在的 SCons 参数**。`pch=yes` / `ccache=yes` / `cache_dir=` / `strip=yes` / `script_encryption_key=` 在 4.7 的 `SConstruct` 里根本不存在（选项表 `SConstruct:161-310`），会被静默忽略；密钥只认环境变量。缓存要用 `cache_path`+`cache_limit`。
3. **`create_process` 不建管道**，输出必须显式重定向到日志，否则 `build.log` 根本不生成。收尾要补读几轮（退出码先到、刷盘后到）。
4. **启动器为什么存在**：Windows 应用商店版 Python 把 `pip --user` 的包装进 `%LOCALAPPDATA%\Packages\PythonSoftwareFoundation.Python.*\LocalCache\local-packages\Python3xx\site-packages`，该目录带着陈旧的 `pathlib.py` 等标准库副本。用 `PYTHONPATH` 前置会遮蔽 stdlib（`ImportError: cannot import name 'Sequence' from 'collections'`）；`scons_launcher.py` 用 `sys.path.append` 只做追加，再 `runpy.run_module("SCons")`。启动器写在 `res://.godot/export_template/scons_launcher.py`。
5. **命令里的路径必须加引号**：项目路径含空格时 `cmd` 会在空格处截断。
6. **命名分隔符按平台不同**：Windows `windows_release_x86_64.exe`，Linux `linux_release.x86_64`（`export_template_manager.cpp:403/:425`）。
7. **空的加密过滤器等于不加密**。`encrypt_pck=true` 但 `encryption_include_filters` 为空时，`_encrypt_and_store_data` 里 `r_encrypt` 恒为 false（`editor_export_platform.cpp:377-391`），一个字节都不会加密。
8. **加密模板没编出来时不做覆写**：`_get_export_options_overrides` 里文件不存在就返回 `{}`（`editor_export_platform_pc.cpp:107-118` 否则直接报 Custom release template not found），改在 `_get_export_option_warning` 里提示。
9. **`encrypt_pck` 无法用脚本打开**：`EditorExportPreset` 只绑了 `get_encrypt_pck`（`editor_export_preset.cpp:116`），没有 setter；`EditorExport` 单例没注册给脚本（`register_editor_types.cpp:177-182`）。所以只能由人去 项目→导出 勾，插件只做体检。
10. **不要给 `JobTool` 加任务**：它的看门狗上限 10 分钟（`Core/Tool/JobTool.gd:14` `MAX_JOB_MS := 600000`），模板构建要 15 分钟以上，套进去会被判超时。
11. **加固补丁是"改源码"**：`harden_key=false` 可关掉。补丁文件在构建前后都会被 `git status` 检查，异常中断留下的脏改动下一次构建会自动 `git checkout` 还原。
12. **多把密钥要说出来**：项目里若有多个预设各存不同密钥，`project_keys()` 会返回多于一个，构建日志会给警告——加密模板只能对上一把钥匙。
