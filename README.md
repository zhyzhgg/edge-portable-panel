# 便携 Edge 面板（EdgePanel）

**让便携版 Microsoft Edge 与系统 WebView2 共用同一份运行时**——把本机"便携包 ~540 MB + 系统运行时 ~521 MB"的两份重复文件收拢成一份，随时在「独立 / 二合一 / 三合一」三档存储间零下载切换。
在此之前，面板提供完整的便携 Edge 运维底座（一键部署、签名校验、瘦身、缓存清理、加密备份恢复、隔离策略与回滚式更新）：**正是因为便携包的版本、文件完整性与回滚都可控，才能安全地与系统 WebView2 共享运行时。**
单文件 EXE（约 702 KB），双击即用，零外部依赖（仅用系统自带 .NET Framework 4.0 + Windows PowerShell 5.1）。

> 个人开源维护工具，与 Microsoft 及上游便携打包项目无隶属关系。启用二合一 / 三合一会改写系统 WebView2 的版本指向，瘦身会删除非核心组件，策略会修改浏览器行为，请了解边界后按需使用、风险自负。

<details>
<summary>English summary（界面仅中文 · UI is Chinese only）</summary>

**EdgePanel** is a single-file Windows tool for maintaining a portable build of Microsoft Edge — and, as its headline feature, for making that portable build and the **system-wide WebView2 runtime share one set of files** instead of keeping two ~500 MB copies.

- **Three storage modes**, switchable at any time from the main window with **zero download**:
  `Independent` (the portable package carries its own runtime files) ·
  `Dual` (28 runtime files hard-linked into `Program Files (x86)\Microsoft\EdgeWebView\Application\<ver>`, same inode, no extra disk) ·
  `Triple` (both sides symlinked into the OS component store, `WinSxS`).
- **On-demand UAC**: the panel runs unelevated; a single prompt appears only for the step that writes `Program Files` and the machine-wide WebView2 `pv` value.
- **Maintenance base**: one-click deploy, update with Microsoft signature check and rollback, debloat, cache cleanup, AES-256 encrypted backup/restore, isolated policy set (`HKCU\SOFTWARE\Policies\Microsoft\Edge_Portable`), self-update.
- **Requirements**: Windows 10/11 x64 with .NET Framework 4.0 + Windows PowerShell 5.1 (both built in). One EXE, ~701 KB, no external dependencies.
- **Limitations**: the user interface is **Chinese only** (no i18n). `Dual` requires the portable package to be on the same volume as the system drive. `Dual` and `Triple` both rewrite the machine-wide WebView2 version pointer, so other WebView2 apps follow that version. `Triple` additionally requires the OS-provided component to be **at least** the portable build's version, and has not yet been verified on a real machine.
- **License**: MIT — see `LICENSE` and `THIRD-PARTY-NOTICES.md`.

</details>

## 三档存储模式：与系统 WebView2 共享运行时

| 模式 | 做法 | 磁盘占用 | 前提条件 | 代价 |
|---|---|---|---|---|
| **独立** | 便携包自带完整程序文件，与系统 WebView2 互不关联 | 两份并存（本机实测：便携程序目录 `540.9 MB` + 系统运行时 `521.0 MB`） | 无 | 占两份空间 |
| **二合一（硬链接）** | 把系统 `Program Files (x86)\Microsoft\EdgeWebView\Application\<ver>\` 下 28 个核心文件**硬链接**到便携包同版本目录（实测同 inode，不额外占盘） | 只占一份（省去一整份 ~521 MB 系统运行时） | ① 与系统盘**同卷**；② 需一次 **UAC**；③ 版本与便携版一致 | 系统 WebView2 与便携包生命周期绑定 |
| **三合一（符号链接）** | 便携侧与系统侧均改为指向系统 **WinSxS 组件目录**的符号链接 | 两边仅留链接（**已实现，尚未在真机实测最终体积**） | ① 需一次 **UAC**；② **系统自带组件版本 ≥ 便携版**（禁止便携版降级） | 系统更新（LCU）清理旧 WinSxS 后需点「重新对齐」 |

**切换与日常体验（v1.4.5 起）**：

- **随时零下载换档**：主界面「Edge 更新」卡片提供 `存储模式：<当前模式> · 切换` 入口，只在本机文件间建链或断链，不重新下载安装包；切回「独立」时自动把链接复原为真实副本，不留死链。
- **按需 UAC**：平时普通权限运行即可，仅在实际写入 `Program Files` 与系统注册表的那一步弹一次 UAC（与「应用推荐策略」「Defender 排除」同一口径）。
- **三合一收尾清理（可选）**：建成三合一后可勾选清理旧版系统运行时目录（约 500 MB），并禁用 EdgeUpdate 计划任务与更新服务（只改启动类型，不删服务与任务，日后需要微软官方自动更新可手动恢复）。
- **版本线联动**：三合一模式下自动对齐系统自带组件版本，不再长期提示存在更高版更新。

## 快速开始（3 步）

1. **下载面板**：前往本仓库 [Releases](https://github.com/zhyzhgg/edge-portable-panel/releases) 下载最新 `EdgePanel.exe` 与 `SHA256SUMS.txt`（可选校验）。
2. **放置位置（任选其一）**：
   - **已有便携包**：把 `EdgePanel.exe` 放进便携包根目录（与 `Edge\`、`Data\` 同级），双击即可读取当前状态。
   - **空目录全新部署**：新建普通文件夹（若打算用「二合一」，需与系统盘同卷），仅放入 `EdgePanel.exe`，双击后点「检查更新」→「更新并瘦身」，自动部署完整便携 Edge。
3. **按需切换存储模式**：在主界面「Edge 更新」卡片点 **`存储模式 · 切换`**，选择「独立 / 二合一 / 三合一」；若选二合一或三合一，在 UAC 里确认一次即可完成建链。

> 界面自动跟随 Windows 深/浅色模式（也可用环境变量 `EP_THEME=light|dark` 强制指定）。

## 便携 Edge 维护底座

共享运行时依赖可控的本地包状态。以下基础能力构成这套底座，也可在「独立」模式下单独使用：

- **一键部署与更新**：自动拉取上游[便携版 Microsoft Edge](https://github.com/bibicadotnet/edge-portable-chrome-next-mini/)，补齐根部 `msedge_proxy.exe`（保障 PWA 快捷方式可用）；更新走"多镜像测速 → 断点续传 → 微软数字签名预检 → 上游结构漂移比对 → `Edge\_old\` 暂存 → 覆写复核 → 失败自动回滚"闭环。
- **一键瘦身**：裁撤约 380 项非核心组件（多余语言包、Copilot 外壳、更新与通知链、遥测日志、诊断模板）并关闭组件更新；上游包解出约 976.7 MB → 瘦身后程序目录约 540 MB（103 个文件），核心运行文件一律保留（含 WebView2 宿主 `msedgewebview2.exe`——它一被删就再也切不回「二合一」）。
- **缓存清理**：精准清理可再生缓存（GPU/着色器、WebView2 图形缓存、崩溃转储、诊断日志等），书签、密码、历史、登录态、Cookies、扩展本体明确排除绝不触碰；清理后给出剩余构成 Top 5 与扩展/站点占用 Top 5。
- **加密备份与恢复**：内置 7za 打包 `Data\`，支持 `7z`（AES-256 + 文件名加密，默认）与 `zip`（ZipCrypto、文件名明文、资源管理器可双击解压），可勾选附带面板本体或 `Edge\` 本体；一键恢复内置 5 道护栏（只读校验、动态空间预检、关 Edge 前置、同盘临时目录原子切换、失败自动回滚）。
- **隔离策略管理**：内置 **130 条主策略 + 2 条子键项**，写入独立隔离键 `HKCU\SOFTWARE\Policies\Microsoft\Edge_Portable`，不污染系统标准 Edge；附带中文策略 GUI 与策略漂移体检。
- **绿色运行与面板自更新**：单文件 EXE 约 **702 KB**，运行时解包至 `%TEMP%\EdgePanel-<pid>-<hex>\`、退出即删，`%LOCALAPPDATA%\EdgePanel\` 仅存偏好、密码指针与 30 天自清日志；启动 6 秒后通过 `releases/latest` 302 跳转零配额探测新版，校验 SHA256 后由助手进程退出替换并支持 `.old` 回滚。

## 边界与风险（使用前请阅读）

1. **会改写系统 WebView2 的版本指向**：启用「二合一」或「三合一」会改写 `HKLM\...\EdgeUpdate\Clients\{F3017226}` 的 `pv` 指向目标运行时目录。这是共享同一份运行时的设计意图——**本机其它依赖系统 WebView2 的应用（如 Office、Teams 等）也会随之切换至该版本**；同时面板内置护栏，**禁止便携版向低版本降级**。
2. **三合一的版本前提与验证状态**：三合一要求**系统自带 WebView2 组件版本 ≥ 便携版**。该模式已在代码中完整实现，但需待系统组件版本追平便携版后方可启用，**目前尚未在真机环境实测最终磁盘占用**。跨卷时使用符号链接（NTFS 原生支持），同样尚未在真机实测。
3. **按需提权（UAC）**：写入 `Program Files` 与系统注册表需要管理员权限，执行二合一 / 三合一时会弹一次 UAC，并非"全程免提权"。
4. **二合一要求与系统盘同卷**：NTFS 硬链接不能跨卷。若便携包在 D 盘而系统在 C 盘，「二合一」会自动置灰并提示原因（跨卷只能选「独立」或满足条件时的「三合一」）。
5. **切换时若有应用正在使用 WebView2**（包括本面板自身的上级宿主、Office、Teams 等），个别运行时文件会被占用而无法替换。面板会保留原文件、在日志里列出「未替换 N 个」并照常完成切换（内容同源、功能等价，只是那几个文件没参与共享）；关闭相关应用后再切一次即可补齐。若被占用的是核心文件 `msedge.dll`，则直接判失败并提示先关闭这些应用。
6. **交互与布局限制**：主窗口客户区固定 `870×676`（外形约 `888×723`），不做 WinForms 自动 DPI 缩放（高分屏可设 `EP_UI_SCALE=1.25` 等比放大）；深色模式下系统原生 `MessageBox` 仍为浅色；仅面向单机单用户本地维护，更新或恢复前需关闭当前便携包 Edge 进程。

## 系统要求、校验与杀软误报说明

- **系统要求**：Windows 10 / Windows 11（64 位），仅依赖系统自带 **.NET Framework 4.0** 与 **Windows PowerShell 5.1**，无需额外运行库。
- **SHA256 校验**：下载后可用 PowerShell 核对 `SHA256SUMS.txt`：

```powershell
Get-FileHash .\EdgePanel.exe -Algorithm SHA256
```

- **杀软误报说明**：本工具采用 **C# 单文件自解包宿主 + PowerShell 5.1 WinForms**，内嵌官方 7-Zip `7za.exe` 并带自更新替换逻辑，属无数字签名的开源单文件 EXE，易被火绒、Windows Defender 等启发式引擎误报为 `Trojan/Agent.*`。全部源码公开可审，无闭源载荷或后台上报；遇拦截可将便携包目录加入信任区并上报误报，或拉取源码运行 `一键编译.bat` 自行编译。

## 更新机制与版本号约定

- **单源版本对齐**：Release Tag、`EdgePanel.ps1` 的 `$script:panelVersion` 与 `build\Host.cs` 的 `ProductVersion` 强制一致，`build.ps1` 编译前自动校验。
- **同号热修已废除**：自更新只比对语义化版本号。既有 Release 的附件**一律不再替换**——任何重新编译都要递增 PATCH 并发布新 Release，否则已装同版本号的用户永远收不到提示。
- **零配额探测**：优先通过 `releases/latest` 302 跳转提取 Tag，不消耗 GitHub 匿名 API 配额（60 次/小时），失败时回退 API 与镜像代理。
- **源码可能领先发布包**：`main` 上的改动随下一次正式 Release 进入可下载 EXE。

## 免责声明

- 「瘦身」会删除 `Edge\` 版本目录内约 380 项非核心文件；如需恢复完整程序文件，随时可点「下载并更新」。
- 「应用推荐策略」向当前用户隔离键写入 130 条主策略与 2 条子键项，可能改变自动填充、侧边栏、Copilot 等默认行为；可在「打开策略管理」中逐项调整或一键还原。
- 重要数据请定期执行加密备份并妥善保管密码（密码丢失无法解开加密备份包）。

## 从源码构建（3 步）

1. 下载 [7-Zip Extra](https://www.7-zip.org/download.html)（Public Domain），将包内 **x86 的 `7za.exe`**（约 855 KB）放入 `tools\7za.exe`。
2. 双击 `一键编译.bat`，或在仓库目录执行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\build.ps1
```

3. `build.ps1` 自动完成 UTF-8 BOM 预检、PowerShell 5.1 语法解析与三方版本号校验，并调用系统 `.NET Framework 4.0 csc.exe` 输出单文件 EXE。

## 发布流程（维护者）

严格遵循**先推源码、再发 Release**：

1. 修改代码并同步版本号：改内容务必递增解包键（`.\build.ps1 -Bump`）；发新版本需同步更新 `EdgePanel.ps1` 的 `$script:panelVersion` 与 `build\Host.cs` 的 `ProductVersion`。
2. 中立文件名编译后再复制（规避杀软拦截 `csc.exe` 直写运行目录）：

```powershell
.\build.ps1 -Bump -Out "$env:TEMP\ep_build.exe"
Copy-Item "$env:TEMP\ep_build.exe" '<发布暂存目录>\EdgePanel.exe' -Force
Get-FileHash '<发布暂存目录>\EdgePanel.exe' -Algorithm SHA256
```

3. 先提交并推送源码到 `main`（若遇 `schannel` TLS 握手失败，可加 `git -c http.sslBackend=openssl push origin main`）。
4. 创建与 `$script:panelVersion` 一致的 Tag 并发布 Release，附件固定命名为 **`EdgePanel.exe`** 与 **`SHA256SUMS.txt`**（格式：`<64位十六进制哈希>  EdgePanel.exe`）。

## 工程文档

- [GUI 规范与验收流程](docs/GUI规范_WinForms_v2_2026-11-22.md)：布局栅格、深浅色渲染、长任务异步、机械化验收门槛。
- [踩坑与教训](docs/踩坑与教训_2026-11-22.md)：多轮返工与两次桌面假死复盘，末附一页速查表。
- [同类项目借鉴结论](docs/参考_同类项目_结论_2026-11-23.md)：ChromeDebloater / CentBrowser 等的能力对照，哪些已落地、哪些明确不做。
- [架构速查（全景图）](docs/架构速查_v1.4.7_2026-12-02.html)：5 张流程图 + 2 张护栏/复用速查表，覆盖全部按钮入口、判断分支与跨模块复用关系；**发中版本（新增模式或改主链路）时要同步更新**。（.html 请下载后用浏览器打开，GitHub 网页直接点只会显示源码）

## 许可

本仓库代码基于 [MIT](LICENSE) 许可开源；第三方组件与上游项目说明见 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)。
