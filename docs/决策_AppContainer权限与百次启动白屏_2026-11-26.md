# 决策：AppContainer 目录权限与「攒满 100 次启动必现全白屏」

> 2026-11-26 立。**先读这篇再改相关代码** —— 这里的取舍是实测过的，凭直觉"优化"会踩回去。

## 一句话

便携版 Edge 装在非 `C:\Program Files` 目录时，Edge 攒满 100 次启动会正式启用
`RendererAppContainer` 强沙箱，而该目录没有 AppContainer 两个包 SID 的读执行权限
→ 沙箱内的 renderer 读不到程序文件 → **一个渲染进程都起不来**。
修法是**给目录补 ACL**，不是关掉沙箱策略。

## 根因链

```
① Edge 每次启动给 Local State 的
   edge.mitigation_manager.renderer_app_container_compatible_count 加 1
② 累计到 100 → 正式给 renderer 启用 AppContainer 强沙箱
③ 便携目录的 ACL 里没有 S-1-15-2-1 / S-1-15-2-2（Windows 只给 Program Files 系配这两个）
④ 沙箱内 renderer 读不到目录里的 DLL → 进程创建不出来
⑤ browser / GPU / utility 不受此限照常运行 ⇒ 窗口能开、所有页面空白、edge://settings 也进不去
```

**三个反直觉点，务必记住**：

- `compatible_count` 是"启用计数"**不是**"失败计数"。到 100 是**开启**沙箱，不是禁用它。
- **没有崩溃转储**是正常的 —— renderer 根本没启动，不是崩了。别拿"0 转储"当"没出事"的证据。
- **换 `Data` 备份能"修好"**只是假象：备份里计数还没到 100，等于续了十几次额度，用满又复发。

## 三个方案的取舍（实测过，别再试）

| 方案 | 安全性 | 持久性 | 结论 |
|---|---|---|---|
| **补 ACL**（现方案） | **满血** AppContainer | 目录级 `(OI)(CI)` 继承，更新出新版本目录自动继承 | **采用** |
| `RendererAppContainerEnabled=0` | 降级为常规 Chromium 沙箱 | 策略可能被微软废弃 | **不用**（曾短暂采用，已回退） |
| 删 `mitigation_manager` | 不变 | 只撑 100 次启动 | 仅作应急 |

**ACL 方案的实测依据**：强制 `RendererAppContainerEnabled=1` + `count=100` + 补 ACL →
9 个 renderer 正常启动，`GetTokenInformation(TokenIsAppContainer)` 抽查 6 个全部 = 1。
**即 `version.dll` 注入与 AppContainer 不冲突**，之前起不来纯粹是目录权限。

## 四个触发点（缺一个就有用户中招）

| 位置 | 覆盖场景 | 失败时 |
|---|---|---|
| `Invoke-UpdateNow` 更新/部署成功后 | **首次部署**（新目录，无继承来源）、换版本 | warn + 手动命令 |
| `$form.Add_Shown` 启动时（同步静默） | 手动拷包、从别处迁移、旧版升上来 | 静默，交给下一行 |
| `startupPromptTimer`（300ms 后） | 承接上一行的失败 | 弹窗 + 一键提权（可"暂不"，下次启动再提醒） |
| `Apply-RecommendedPolicies` / `Import-PolicyReg` UAC helper | 用户主动点按钮 / 同一次提权兜底 | warn / 静默 |

**启动期弹窗互斥**：`$script:startupModalShown` 由 `Prompt-IfEdgeRunning` 置位，
ACL 弹窗要求「未置位 + `$form.Enabled`」才弹，避免连着弹两个模态框。
静默探测的更新提示也加了 `$form.Enabled` 判断，不叠框。

## 为什么代码里有三处 `icacls`

看着冗余，但**不能合并**：

| 位置 | 为什么必须单独一份 |
|---|---|
| `core\_Common.ps1` 的 `Repair-EdgeAppContainerAcl` | 主实现，普通权限路径 |
| `EdgePanel.ps1` 的 UAC helper 脚本内联 | helper 是**独立 powershell 进程**，不加载 `_Common.ps1` |
| `EdgePanel.ps1` 弹窗里的提权 helper | 同上，也是独立进程 |

## 两条红线

1. **不要把 `RendererAppContainerEnabled=0` 加回 `EdgePolicyBaseline.json`** ——
   那会把 renderer 退回常规沙箱，让 ACL 修复失去意义。基线是 132 条，此事与基线无关。
2. **不要把启动期的 ACL 检查删掉或改成"只在点按钮时做"** —— 首装用户不点按钮就白装，
   攒满 100 次后又来报同一个 bug。v1.4.1 就是这么漏的。

## 排查备忘（如果以后又出问题）

### 白屏时怎么查生效的命令行

**白屏（0 renderer）状态下 `edge://version`、`edge://sandbox` 全都打不开** —— 别指望用它们。

- 看磁盘上的 `Edge\chrome++.ini` 的 `command_line` 行
- 或取进程命令行：`Get-CimInstance Win32_Process -Filter "Name='msedge.exe'" | Select ProcessId, CommandLine`

`edge://version` / `edge://sandbox` 只在**页面能正常打开**时才有意义（用来核实配置是否真生效）。

### 上游可能带入的降级项（语义别搞混）

如果上游（`edge-portable-chrome-next-mini`）为规避白屏在 `chrome++.ini` 里加了
`--disable-features=RendererAppContainer`（或 `GpuAppContainer` 之类），

**它不会造成白屏，只会让沙箱静默降级** —— renderer 照常启动，只是不再跑在 AppContainer 里。
所以不能用"有没有白屏"来判断，要看沙箱状态：

> 首装后浏览器能正常用，但 `edge://sandbox` 里 AppContainer 意外消失/降级
> → 检查上游 `chrome++.ini` 的 `command_line` 与 `edge://policy` 是否被带入了禁用项。

**风险范围有限**：`chrome++.ini` 在 `$script:protectedOnUpdate` 里，**更新不会覆盖**它，
只有**首次部署**会带入上游原版。所以这条只存在于"新装"这一条路径。

**暂不写预测性代码**：上游至今对该问题零回应，改法不可预测，提前猜"他会加什么 flag"
再写白名单覆盖属于过度防御。等真的出现降级迹象再处理，届时按上面两条定位即可。

## 相关

- 上游同类报告：`bibicadotnet/microsoft-edge-portable#7`（2026-11-06，Edge 156 + Chrome++ 1.19.0）
- 排障记录：`notes\排障_Edge渲染全失效_2026-11-26.md`（含"绝不用原版 exe 挂载生产 Data"那条红线）
- 修复版本：v1.4.2
## 验证记录

### 2026-11-27：真实更新 + 真实计数越过 100

第一次在**非构造数据**上完整走通全链路：

```
① 用户从 .33 更新到 158.0.4370.45（走面板的更新流程）
② 新版本目录 158.0.4370.45 从未跑过 icacls
   → ACL 检查结果：两个包 SID 均为「继承」✔
   → 证实 (OI)(CI) 继承在真实更新中生效，无需重补
③ 一天多正常使用后，compatible_count 自然累积到 103（越过 100 阈值）
④ 启动实测：15 进程 / 9 个 renderer
   TokenIsAppContainer 抽查 5/5 全部 = 1  → AppContainer 满血生效
⑤ Local State 的 incompatible_version 为空（此前 .33 时代到 100 时会被写成
   "158.0.4370.33"）→ Edge 判定「兼容」，没有再走降级/禁用那条路
```

**结论**：补 ACL 后，Edge 在计数越过阈值时照常启用 AppContainer 强沙箱，renderer 正常
加载，且不再标记不兼容——**修复在真实累积场景下成立，不是只在强制策略的构造测试里成立**。

同时确认便携化侧未受影响：包根 `msedge.exe` 含 `version.dll` 导入、`version.dll` 未变、
`encrypted_key` 仍是 52 字符裸密钥（未被原版逻辑改写）、书签 100 / Cookies / Login Data 齐全。

## 附：三合一模式的硬约束（2026-12-01 实测）

三合一要把便携 Edge 锁到**与系统 inbox 同版本**，因此必须去上游取「指定版本」的包
（`Resolve-EdgePackageByVersion`，翻最近 8 页 / 最多 800 个 Release）。

**约束**：上游必须仍然保留该版本的 Release。上游只保留有限历史——实测 2026-12-01 时
共 4 页 / 346 个 Release，最早到 `155.0.4283.45`；`154.0.4258.62` 在第 2 页仍能找到
（`edge-stable-portable-x64_154.0.4258.62_v1.0.7.zip`），所以**当前可用**。

**风险**：inbox 版本越落后，越接近上游删除的边缘；一旦上游清掉对应版本，三合一就取不到包。

**另一个容易踩的坑**：`Resolve-EdgePackageByVersion` 走未认证 GitHub API，匿名额度
60 次/小时（按 IP）。同小时内反复点「检查更新」可能耗尽，此时会提示剩余次数与重置时间
（2026-12-01 起）。遇到限流不是"版本不存在"，等重置或改用二合一/独立即可。

**排查时注意**：判断"上游有没有某版本"必须翻页查（`per_page=100` 的第一页只有 100 个），
只查第一页会得出错误结论——本次就误判过一轮。