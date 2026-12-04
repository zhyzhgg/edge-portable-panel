#Requires -Version 5.1
<#
  tests\core-tests.ps1 —— core 层单元测试（纯逻辑 / 文件系统，不依赖界面）

  为什么需要它：
    run-regression.ps1 走的是 EXE 的 -RunOnce 契约，属于「黑盒整机行为」，
    覆盖的是"动作做完了没有"。而 core 里的纯函数（安全目录判定、必需件校验、
    结构漂移、路径解析、持久化）属于「单个判断对不对」，黑盒测不到分支细节。
    分层（1a/1b）之后这些函数可以独立调用，因此这里直接断言。

  用法：
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\core-tests.ps1
    powershell ... -File tests\core-tests.ps1 -Filter pkg     只跑某一组

  退出码：0 = 全部通过；1 = 有失败
#>
[CmdletBinding()]
param(
    [string]$Repo,
    [string[]]$Filter = @()
)

$ErrorActionPreference = 'Stop'
if (-not $Repo) { $Repo = Split-Path -Parent $PSScriptRoot }

$script:Results = New-Object System.Collections.ArrayList

function Add-R([string]$g, [string]$name, [bool]$ok, [string]$detail = '') {
    [void]$script:Results.Add([pscustomobject]@{ Group = $g; Name = $name; Ok = $ok; Detail = $detail })
    $mark = if ($ok) { '  OK  ' } else { ' FAIL ' }
    Write-Host ($mark + '[' + $g + '] ' + $name + $(if ($detail) { '  → ' + $detail } else { '' })) `
        -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
}
function Assert-True([string]$g, [string]$n, $cond, [string]$d = '') { Add-R $g $n ([bool]$cond) $d }
function Assert-NoPath([string]$g, [string]$n, [string]$path) { Add-R $g $n (-not (Test-Path -LiteralPath $path)) $path }
function Assert-Eq([string]$g, [string]$n, $expect, $actual) {
    Add-R $g $n ("$expect" -eq "$actual") ('期望 ' + $expect + '，实际 ' + $actual)
}

# ---------------- 环境准备 ----------------
$work = Join-Path $env:TEMP 'ep-core-tests'
if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
New-Item -ItemType Directory -Force -Path $work | Out-Null

$oldRuntime = $env:EP_RUNTIME
$env:EP_RUNTIME = Join-Path $work 'runtime'
$pkgRoot = Join-Path $work 'pkgsim'   # Get-PanelExePath 的兜底查找目录
New-Item -ItemType Directory -Force -Path $pkgRoot | Out-Null
New-Item -ItemType Directory -Force -Path $env:EP_RUNTIME | Out-Null

# core 层：日志 → 路径 → 系统 → 包（顺序与 EdgePanel.ps1 一致）
. (Join-Path $Repo '_Common.ps1')
. (Join-Path $Repo 'core\log.ps1')
. (Join-Path $Repo 'core\paths.ps1')
. (Join-Path $Repo 'core\system.ps1')
. (Join-Path $Repo 'core\pkg.ps1')
. (Join-Path $Repo 'core\inbox.ps1')

# 日志静默：单元测试不需要刷屏，但要能断言顺序
$script:captured = New-Object System.Collections.ArrayList
Set-LogSink { param($row) [void]$script:captured.Add($row) }

Write-Host ''
Write-Host '==== core 层单元测试 ====' -ForegroundColor Cyan
Write-Host ('仓库: ' + $Repo)
Write-Host ('临时区: ' + $work)

function Want([string]$g) { return ($Filter.Count -eq 0 -or $Filter -contains $g) }

# =====================================================================
# 组 A：paths —— 路径解析（$env:EP_RUNTIME / EP_EXEPATH 覆盖优先级）
# =====================================================================
if (Want 'paths') {
    Write-Host ''
    Write-Host '--- 组 paths ---' -ForegroundColor DarkCyan

    $rt = Get-RuntimeCacheDir
    Assert-True 'paths' 'EP_RUNTIME 被采纳' ($rt -like ('*ep-core-tests*')) $rt
    Assert-True 'paths' '运行时目录已创建' (Test-Path -LiteralPath $rt) $rt

    $sc = Get-StatusCachePath
    Assert-True 'paths' 'status.json 落在运行时目录下' ($sc -like (Join-Path $rt 'status.json')) $sc
    Assert-Eq   'paths' 'status 缓存路径可重复取（内部缓存）' $sc (Get-StatusCachePath)

    $oldExe = $env:EP_EXEPATH
    $fakeExe = Join-Path $work 'MyPanel.exe'
    Set-Content -LiteralPath $fakeExe -Value 'x'
    $env:EP_EXEPATH = $fakeExe
    Assert-Eq 'paths' 'EP_EXEPATH 优先（真实存在时采纳）' $fakeExe (Get-PanelExePath)

    # EP_EXEPATH 指向不存在的文件 → 回落到 $pkgRoot 下的默认名
    $env:EP_EXEPATH = (Join-Path $work 'not-there.exe')
    Assert-True 'paths' 'EP_EXEPATH 无效时返回 null（$pkgRoot 下也没有）' ($null -eq (Get-PanelExePath)) ''

    Set-Content -LiteralPath (Join-Path $pkgRoot 'EdgePanel.exe') -Value 'x'
    Assert-Eq 'paths' '回落到 $pkgRoot\EdgePanel.exe' (Join-Path $pkgRoot 'EdgePanel.exe') (Get-PanelExePath)

    if ($oldExe) { $env:EP_EXEPATH = $oldExe } else { Remove-Item Env:\EP_EXEPATH -ErrorAction SilentlyContinue }
}

# =====================================================================
# 组 B：pkg/安全目录 —— Test-SafeDeployDir（防误部署到杂乱目录）
# =====================================================================
if (Want 'pkg') {
    Write-Host ''
    Write-Host '--- 组 pkg ---' -ForegroundColor DarkCyan

    # B1 空目录 → 允许
    $d1 = Join-Path $work 'empty'
    New-Item -ItemType Directory -Force -Path $d1 | Out-Null
    $r1 = Test-SafeDeployDir $d1
    Assert-True 'pkg' '空目录允许部署' ($r1.Ok -eq $true) ($r1.Others -join ',')

    # B2 只有面板 EXE + 备份包 + Data/Cache → 允许
    $d2 = Join-Path $work 'clean'
    New-Item -ItemType Directory -Force -Path (Join-Path $d2 'Data'), (Join-Path $d2 'Cache') | Out-Null
    Set-Content (Join-Path $d2 'EdgePanel.exe') 'x'
    Set-Content (Join-Path $d2 'Edge_Portable_data_20260101.7z') 'x'
    $r2 = Test-SafeDeployDir $d2
    Assert-True 'pkg' '面板EXE+备份包+Data/Cache 允许部署' ($r2.Ok -eq $true) ($r2.Others -join ',')

    # B3 有杂物 → 拒绝，且列出杂物
    $d3 = Join-Path $work 'dirty'
    New-Item -ItemType Directory -Force -Path $d3 | Out-Null
    Set-Content (Join-Path $d3 'readme.txt') 'x'
    New-Item -ItemType Directory -Force -Path (Join-Path $d3 'Documents') | Out-Null
    $r3 = Test-SafeDeployDir $d3
    Assert-True 'pkg' '有杂物时拒绝部署' ($r3.Ok -eq $false)
    Assert-True 'pkg' '杂物被列出（文件）' (@($r3.Others) -contains 'readme.txt') ($r3.Others -join ',')
    Assert-True 'pkg' '杂物被列出（目录带反斜杠）' (@($r3.Others) -contains 'Documents\') ($r3.Others -join ',')

    # B4 目录不存在 → 拒绝
    $r4 = Test-SafeDeployDir (Join-Path $work 'nope')
    Assert-True 'pkg' '目录不存在时拒绝' ($r4.Ok -eq $false)
    Assert-True 'pkg' '不存在时给出原因' (@($r4.Others) -contains '目录不存在') ($r4.Others -join ',')

    # B5 空字符串 → 拒绝
    $r5 = Test-SafeDeployDir ''
    Assert-True 'pkg' '空路径拒绝' ($r5.Ok -eq $false)

    # B6 含 Edge 目录时应当**拒绝**：Test-SafeDeployDir 只放行 Data/Cache/面板EXE/备份包，Edge\ 不在白名单
    $d6 = Join-Path $work 'withedge'
    New-Item -ItemType Directory -Force -Path (Join-Path $d6 'Edge') | Out-Null
    $r6 = Test-SafeDeployDir $d6
    Assert-True 'pkg' '含 Edge 目录时拒绝（Edge 不算可忽略项）' ($r6.Ok -eq $false) ($r6.Others -join ',')
}

# =====================================================================
# 组 C：pkg/必需件 —— Test-EssentialSet（缺件识别，决定"能不能起得来"）
# =====================================================================
if (Want 'pkg') {
    Write-Host ''
    Write-Host '--- 组 essential ---' -ForegroundColor DarkCyan

    $edge = Join-Path $work 'edge'
    $ver = Join-Path $edge '999.0.0.1'
    New-Item -ItemType Directory -Force -Path (Join-Path $ver 'Locales') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $ver 'WidevineCdm\_platform_specific\win_x64') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $ver 'EBWebView\x64') | Out-Null

    # 先造"全缺"状态
    $empty = Test-EssentialSet $edge
    Assert-True 'essential' '全缺时报出必需件' (@($empty.Required).Count -gt 0) ('缺 ' + @($empty.Required).Count + ' 项')
    Assert-True 'essential' '版本目录被识别' ($empty.Ver -eq '999.0.0.1') $empty.Ver

    # 补齐必需件
    Set-Content (Join-Path $edge 'msedge.exe') 'x'
    Set-Content (Join-Path $edge 'version.dll') 'x'
    Set-Content (Join-Path $edge 'chrome++.ini') 'x'
    Set-Content (Join-Path $ver 'msedge.dll') 'x'
    $after = Test-EssentialSet $edge
    Assert-Eq 'essential' '补齐必需件后 Required 为空' 0 (@($after.Required).Count)
    Assert-True 'essential' '功能件仍报缺（msedge_elf 等）' (@($after.Feature).Count -gt 0) ('缺 ' + @($after.Feature).Count + ' 项')

    # 补齐全部功能件
    foreach ($f in 'msedge.exe', 'msedge_elf.dll', 'ffmpeg.dll', 'd3dcompiler_47.dll',
        'vk_swiftshader.dll', 'icudtl.dat', 'resources.pak', 'v8_context_snapshot.bin') {
        Set-Content (Join-Path $ver $f) 'x'
    }
    Set-Content (Join-Path $ver 'Locales\zh-CN.pak') 'x'
    Set-Content (Join-Path $ver 'Locales\en-US.pak') 'x'
    Set-Content (Join-Path $ver 'WidevineCdm\_platform_specific\win_x64\widevinecdm.dll') 'x'
    Set-Content (Join-Path $ver 'EBWebView\x64\EmbeddedBrowserWebView.dll') 'x'
    Set-Content (Join-Path $edge 'msedge_proxy.exe') 'x'
    $full = Test-EssentialSet $edge
    Assert-Eq 'essential' '全齐后 Required 为空' 0 (@($full.Required).Count)
    Assert-Eq 'essential' '全齐后 Feature 为空' 0 (@($full.Feature).Count)

    # 版本目录不存在时不崩，且必需件带上未替换的占位
    $nov = Join-Path $work 'edge-nover'
    New-Item -ItemType Directory -Force -Path $nov | Out-Null
    $rn = Test-EssentialSet $nov
    Assert-True 'essential' '无版本目录时不抛异常' ($null -ne $rn)
    Assert-True 'essential' '无版本目录时 Ver 为空' ([string]::IsNullOrEmpty($rn.Ver)) ('Ver=' + $rn.Ver)
}

# =====================================================================
# 组 D：pkg/结构漂移 —— Get-PkgSnapshot + Test-StructureDrift
# =====================================================================
if (Want 'drift') {
    Write-Host ''
    Write-Host '--- 组 drift ---' -ForegroundColor DarkCyan

    $e1 = Join-Path $work 'snap1'
    # 版本目录必须叫 x.x.x.x：Get-PkgSnapshot 只对匹配该格式的目录做 {ver} 归一化
    New-Item -ItemType Directory -Force -Path (Join-Path $e1 '120.0.1.1') | Out-Null
    # 用 WriteAllText 精确控制字节数（Set-Content 会额外追加 CRLF，导致 total 断言失真）
    [System.IO.File]::WriteAllText((Join-Path $e1 '120.0.1.1\a.dll'), ('x' * 100))
    [System.IO.File]::WriteAllText((Join-Path $e1 '120.0.1.1\b.dll'), ('x' * 200))

    $snap = Get-PkgSnapshot $e1 'test-scope'
    Assert-True 'drift' '快照含 total' ($snap.total -gt 0) ([string]$snap.total)
    Assert-True 'drift' '快照含 2 个文件条目' ($snap.files.Count -eq 2) ([string]$snap.files.Count)
    Assert-True 'drift' '版本目录被归一化成 {ver}' ($snap.files.ContainsKey('{ver}\a.dll')) (($snap.files.PSObject.Properties.Name) -join ',')
    Assert-Eq 'drift' '快照记录版本号' '120.0.1.1' $snap.version
    Assert-Eq 'drift' '总体积等于两文件之和' 300 $snap.total

    $snapPath = Join-Path $env:EP_RUNTIME 'snap.json'
    Save-PkgSnapshot $snap $snapPath
    Assert-True 'drift' '快照已落盘' (Test-Path -LiteralPath $snapPath)
    $reload = Get-Content -LiteralPath $snapPath -Raw | ConvertFrom-Json
    Assert-True 'drift' '落盘后可回读（files 保留）' ($reload.files.PSObject.Properties.Name.Count -eq 2) ([string]$reload.files.PSObject.Properties.Name.Count)

    # 首次比对：无基线 → 返回快照且不报错
    $first = Test-StructureDrift $e1 'test-scope'
    Assert-True 'drift' '首次比对返回快照' ($null -ne $first)
    # 设计意图：首次比对只返回快照，不落盘——由调用方在「覆盖成功」后才写，避免回滚时基线跟着跑偏
    Assert-True 'drift' '首次比对不落盘（基线延迟到覆盖成功后写）' (-not (Test-Path -LiteralPath (Join-Path $env:EP_RUNTIME 'cache\last_pkg_snapshot.json'))) ''
    # ---- 漂移比对的 5 条分支（原来只测了「首次无基线」这一条）----
    $snapFile = Join-Path $env:EP_RUNTIME 'cache\last_pkg_snapshot.json'

    # 建立基线
    Save-PkgSnapshot (Get-PkgSnapshot $e1 'test-scope') $snapFile
    Assert-True 'drift' '基线已建立' (Test-Path -LiteralPath $snapFile)

    # 分支 C：结构相同 → 不报警
    $script:captured.Clear()
    $null = Test-StructureDrift $e1 'test-scope'
    Assert-Eq 'drift' '结构相同不产生任何告警' 0 $script:captured.Count

    # 分支 D：新增文件 → 报「新增 1」
    [System.IO.File]::WriteAllText((Join-Path $e1 '120.0.1.1\c.dll'), ('y' * 50))
    $script:captured.Clear()
    $null = Test-StructureDrift $e1 'test-scope'
    $driftText = ($script:captured | ForEach-Object { $_.Text }) -join ' / '
    Assert-True 'drift' '新增文件会报「新增 1」' ($driftText -match '新增 1') $driftText
    Assert-True 'drift' '新增条目被逐条列出' ($driftText -match '\+ \{ver\}\\c\.dll') $driftText
    Save-PkgSnapshot (Get-PkgSnapshot $e1 'test-scope') $snapFile   # 重设基线

    # 分支 E：消失文件 → 报「消失 1」
    Remove-Item -LiteralPath (Join-Path $e1 '120.0.1.1\c.dll') -Force
    $script:captured.Clear()
    $null = Test-StructureDrift $e1 'test-scope'
    $driftText2 = ($script:captured | ForEach-Object { $_.Text }) -join ' / '
    Assert-True 'drift' '消失文件会报「消失 1」' ($driftText2 -match '消失 1') $driftText2
    Save-PkgSnapshot (Get-PkgSnapshot $e1 'test-scope') $snapFile

    # 分支 F：scope 变了 → 判定不可比对并重建
    $script:captured.Clear()
    $null = Test-StructureDrift $e1 'another-scope'
    $scopeText = ($script:captured | ForEach-Object { $_.Text }) -join ' / '
    Assert-True 'drift' 'scope 变化时判定不可比对' ($scopeText -match '不可比对') $scopeText

    # 分支 G：基线 JSON 损坏 → 告警并重建
    [System.IO.File]::WriteAllText($snapFile, '{ 这不是合法 JSON ')
    $script:captured.Clear()
    $null = Test-StructureDrift $e1 'another-scope'
    $brokenText = ($script:captured | ForEach-Object { $_.Text }) -join ' / '
    Assert-True 'drift' '基线损坏时告警并要求重建' ($brokenText -match '损坏') $brokenText

    # 分支 H：上游带回 msedge_renderer.dll → 单独告警
    Save-PkgSnapshot (Get-PkgSnapshot $e1 'test-scope') $snapFile
    [System.IO.File]::WriteAllText((Join-Path $e1 '120.0.1.1\msedge_renderer.dll'), ('z' * 1024))
    $script:captured.Clear()
    $null = Test-StructureDrift $e1 'test-scope'
    $rendText = ($script:captured | ForEach-Object { $_.Text }) -join ' / '
    Assert-True 'drift' 'renderer 回归时提示再瘦身' ($rendText -match 'msedge_renderer') $rendText
    Remove-Item -LiteralPath (Join-Path $e1 '120.0.1.1\msedge_renderer.dll') -Force
    Remove-Item -LiteralPath $snapFile -Force -ErrorAction SilentlyContinue

    # ---- 版本归一化的边界 ----
    # 目录名不是 x.x.x.x → 不做 {ver} 替换，version 为 null
    $e2 = Join-Path $work 'snap-nover'
    New-Item -ItemType Directory -Force -Path (Join-Path $e2 'not-a-version') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $e2 'not-a-version\x.dll'), ('x' * 10))
    $snap2 = Get-PkgSnapshot $e2 'nover'
    Assert-True 'drift' '非版本目录名不做 {ver} 归一化' ($null -eq $snap2.version) ([string]$snap2.version)
    Assert-True 'drift' '非版本目录名保留原相对路径' ($snap2.files.ContainsKey('not-a-version\x.dll')) (($snap2.files.PSObject.Properties.Name) -join ',')

    # x.x.x.x.manifest 文件要归一化成 {ver}.manifest
    $e3 = Join-Path $work 'snap-manifest'
    New-Item -ItemType Directory -Force -Path (Join-Path $e3 '120.0.1.1') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $e3 '120.0.1.1.manifest'), 'm')
    $snap3 = Get-PkgSnapshot $e3 'mani'
    Assert-True 'drift' '版本清单文件归一化成 {ver}.manifest' ($snap3.files.ContainsKey('{ver}.manifest')) (($snap3.files.PSObject.Properties.Name) -join ',')
}

# =====================================================================
# 组 E：持久化 —— Save-LastPkgRoot / Get-LastSavedPkgRoot
# =====================================================================
if (Want 'persist') {
    Write-Host ''
    Write-Host '--- 组 persist ---' -ForegroundColor DarkCyan

    $fakeRoot = Join-Path $work 'fake-pkg'
    New-Item -ItemType Directory -Force -Path $fakeRoot | Out-Null
    Save-LastPkgRoot $fakeRoot
    $got = Get-LastSavedPkgRoot
    Assert-Eq 'persist' '记住的包根可读回' $fakeRoot $got

    # 目录被删后仍返回记录（由调用方用 Test-PortableEdgeDir 判断有效性）
    Remove-Item -LiteralPath $fakeRoot -Recurse -Force
    Assert-Eq 'persist' '目录消失后仍返回记录（有效性交给调用方）' $fakeRoot (Get-LastSavedPkgRoot)
}

# =====================================================================
# 组 F：系统 —— Get-DriveFreeMB
# =====================================================================
if (Want 'system') {
    Write-Host ''
    Write-Host '--- 组 system ---' -ForegroundColor DarkCyan

    $mb = Get-DriveFreeMB $work
    Assert-True 'system' '磁盘余量返回正数' ($null -ne $mb -and $mb -gt 0) ([string]$mb)
    # 不存在的盘：DriveInfo 可能返回 0 也可能抛（→null），关键是「不抛异常」
    $bad = Get-DriveFreeMB 'Z:\definitely-not-here'
    Assert-True 'system' '不存在的盘不抛异常（返回 null 或 0）' (($null -eq $bad) -or ($bad -eq 0)) ([string]$bad)
}

# =====================================================================
# 组 G：log —— 块顺序与 -Det 过滤（Write-Log 的行为契约）
# =====================================================================
if (Want 'log') {
    Write-Host ''
    Write-Host '--- 组 log ---' -ForegroundColor DarkCyan

    $script:captured.Clear()
    Start-LogBlock
    Write-Log 'in-block-A'
    Write-Log 'in-block-B'
    Assert-Eq 'log' '块未结束时不外泄' 0 $script:captured.Count
    End-LogBlock
    Assert-Eq 'log' '块结束后整块吐出' 2 $script:captured.Count
    Assert-Eq 'log' '块内顺序保持（A 在前）' 'in-block-A' $script:captured[0].Text
    Assert-Eq 'log' '块内顺序保持（B 在后）' 'in-block-B' $script:captured[1].Text

    $script:captured.Clear()
    Write-Log 'visible-line'
    Write-Log 'detail-line' 'info' -Det
    Assert-Eq 'log' '-Det 明细不上界面' 1 $script:captured.Count
    Assert-Eq 'log' '-Det 之外的照常' 'visible-line' $script:captured[0].Text

    $script:captured.Clear()
    Write-Log 'lvl-ok' 'ok'
    Write-Log 'lvl-warn' 'warn'
    Write-Log 'lvl-err' 'err'
    Assert-Eq 'log' '级别被翻译成中文标签' '完成' $script:captured[0].Tag
    Assert-Eq 'log' 'warn 标签' '警告' $script:captured[1].Tag
    Assert-Eq 'log' 'err 标签' '失败' $script:captured[2].Tag
    Assert-True 'log' 'row 只含 Level 不含颜色' ($null -ne $script:captured[0].Level -and $null -eq $script:captured[0].PSObject.Properties['Clr']) ''

    # 嵌套块
    $script:captured.Clear()
    Start-LogBlock
    Write-Log 'outer-1'
    Start-LogBlock
    Write-Log 'inner-1'
    End-LogBlock
    Assert-Eq 'log' '嵌套内层结束不吐出' 0 $script:captured.Count
    End-LogBlock
    Assert-Eq 'log' '嵌套外层结束一起吐出' 2 $script:captured.Count
}

# =====================================================================
# 组 H：Write-CleanerOutput 的 Brief 过滤（界面只留关键行）
# =====================================================================
if (Want 'cleaner') {
    Write-Host ''
    Write-Host '--- 组 cleaner ---' -ForegroundColor DarkCyan

    $lines = @(
        '清理前：1200 MB'
        '扩展占用 Top5:'
        '  1. Bitwarden 114.7 MB'
        '清理后：800 MB'
        '实际释放：400 MB'
        '（附带说明）xxx'
        '[跳过] 某文件'
    )
    $script:captured.Clear()
    Write-CleanerOutput $lines -Brief
    $texts = @($script:captured | ForEach-Object { $_.Text })
    Assert-True 'cleaner' 'Brief 保留「清理前」' (@($texts | Where-Object { $_ -like '清理前*' }).Count -eq 1) ($texts -join ' / ')
    Assert-True 'cleaner' 'Brief 保留「实际释放」' (@($texts | Where-Object { $_ -like '实际释放*' }).Count -eq 1) ($texts -join ' / ')
    Assert-True 'cleaner' 'Brief 过滤掉扩展 Top5 明细' (@($texts | Where-Object { $_ -like '*Bitwarden*' }).Count -eq 0) ($texts -join ' / ')
    # 2026-12-03：-Brief 的白名单原来用裸前缀「清理后」，把 Show-Composition 的小标题也放进界面，
    # 而它的 5 行明细（数字开头）早被 -Det 吞掉 ⇒ 界面上挂一行空标题。正则锚全角冒号后必须隐藏。
    $lines2 = @(
        '清理前：1200 MB ；Cache 0 MB'
        '清理后：800 MB ；Cache 0 MB'
        '实际释放：400 MB'
        '清理后剩余构成（Top 5，受保护项不清理）'
        '当前剩余构成（Top 5，受保护项不清理）'
        '  253.8 MB  Default\Extensions   扩展本体'
        '（想减少占用：扩展可在 edge://extensions 停用或卸载）'
    )
    $script:captured.Clear()
    Write-CleanerOutput $lines2 -Brief
    $texts2 = @($script:captured | ForEach-Object { $_.Text })
    Assert-True 'cleaner' 'Brief 隐藏「剩余构成」小标题（不留空标题）' (@($texts2 | Where-Object { $_ -like '*剩余构成*' }).Count -eq 0) ($texts2 -join ' / ')
    Assert-True 'cleaner' 'Brief 仍保留「清理后：」摘要行' (@($texts2 | Where-Object { $_ -like '清理后：*' }).Count -eq 1) ($texts2 -join ' / ')
    Assert-True 'cleaner' 'Brief 保留「实际释放」且不含明细' ((@($texts2 | Where-Object { $_ -like '实际释放*' }).Count -eq 1) -and (@($texts2 | Where-Object { $_ -like '*253.8 MB*' }).Count -eq 0)) ($texts2 -join ' / ')
}

# =====================================================================
# 组 inbox —— 三合一链接（-CreateMissing / -WhatIf 计数 / 清单一致性）
# =====================================================================
if (Want 'inbox') {
    Write-Host ''
    Write-Host '--- 组 inbox ---' -ForegroundColor DarkCyan

    # 清单：29 条、无重复、<ver> 占位符只出现一次
    $rels = Get-RuntimeRelList
        Assert-Eq 'inbox' '运行时清单 28 条' 28 @($rels).Count
        Assert-True 'inbox' '清单无重复项' (@($rels | Sort-Object -Unique).Count -eq 28)
    Assert-Eq 'inbox' '<ver> 占位符仅一处' 1 @($rels | Where-Object { $_ -match '<ver>' }).Count

    $src = Join-Path $work 'inbox-src'
    $dst = Join-Path $work 'inbox-dst'
    New-Item -ItemType Directory -Force -Path $src | Out-Null
    foreach ($rel0 in @('a.dll', 'B\c.dll')) {
        $q = Join-Path $src $rel0
        $d = Split-Path -Parent $q
        if ($d -and -not (Test-Path $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
        [IO.File]::WriteAllText($q, 'x')
    }

    # 目标不存在 + 不给 -CreateMissing → 一律 skipped（沿用「只替换已有文件」的安全默认）
    $r1 = Set-InboxSymlinks -SrcRoot $src -DstRoot $dst -RelList @('a.dll', 'B\c.dll') -WhatIf
    Assert-Eq 'inbox' '默认不建缺失文件（linked=0）' 0 $r1.linked
    Assert-Eq 'inbox' '默认不建缺失文件（skipped=2）' 2 $r1.skipped

    # 目标不存在 + -CreateMissing + -WhatIf → 计数正确且不落盘（2026-12-01 修复点）
    $r2 = Set-InboxSymlinks -SrcRoot $src -DstRoot $dst -RelList @('a.dll', 'B\c.dll') -CreateMissing -WhatIf
    Assert-Eq 'inbox' '-CreateMissing WhatIf 计数=2' 2 $r2.linked
    Assert-True 'inbox' '-WhatIf 不创建目标目录' (-not (Test-Path -LiteralPath $dst))

    # -WhatIf 也必须尊重「源不存在」→ skipped
    $r3 = Set-InboxSymlinks -SrcRoot $src -DstRoot $dst -RelList @('nope.dll') -CreateMissing -WhatIf
    Assert-Eq 'inbox' '源缺失仍然 skipped' 0 $r3.linked

    # 管理员判定不抛异常，且返回布尔
    $adm = Test-PanelAdmin
    Assert-True 'inbox' 'Test-PanelAdmin 返回布尔' ($adm -is [bool])
    # 写注册表在 -WhatIf 下直接返回 true 且不改注册表
    Assert-True 'inbox' 'Set-RuntimeRegistration -WhatIf 返回 true' ((Set-RuntimeRegistration -Version '0.0.0.0' -WhatIf) -eq $true)

    # 模式判定：空目录 = unknown，裸文件 = independent
    $fakeEdge = Join-Path $work 'mode-edge'
    New-Item -ItemType Directory -Force -Path (Join-Path $fakeEdge '9.9.9.9') | Out-Null
    Assert-Eq 'inbox' '空版本目录判为 unknown' 'unknown' (Get-EdgeStorageMode -EdgeDir $fakeEdge)
    [IO.File]::WriteAllText((Join-Path $fakeEdge '9.9.9.9\msedge.dll'), 'x')
    Assert-Eq 'inbox' '裸文件判为 independent' 'independent' (Get-EdgeStorageMode -EdgeDir $fakeEdge)

    # 二合一：硬链接必须判成 linked。此前只查 SymbolicLink，任何正常二合一都会被误判成 independent
    $hlSrc = Join-Path $work 'hl-src.dll'
    [IO.File]::WriteAllText($hlSrc, 'hardlink-content')
    try {
        New-Item -ItemType HardLink -Path (Join-Path $fakeEdge '9.9.9.9\hardlinked.dll') -Target $hlSrc -ErrorAction Stop | Out-Null
        Assert-Eq 'inbox' '硬链接判为 linked（回归：曾误判 independent）' 'linked' (Get-EdgeStorageMode -EdgeDir $fakeEdge)
    } catch {
        Assert-True 'inbox' '硬链接建不了（环境限制，跳过该用例）' $true
    }

    # 三合一：符号链接 + marker = inbox；符号链接缺 marker = unknown（不能当 linked）
    $slSrc = Join-Path $work 'sl-src.dll'
    [IO.File]::WriteAllText($slSrc, 'symlink-content')
    try {
        New-Item -ItemType SymbolicLink -Path (Join-Path $fakeEdge '9.9.9.9\symlinked.dll') -Target $slSrc -ErrorAction Stop | Out-Null
        Assert-Eq 'inbox' '符号链接缺 marker 判为 unknown（不误判 linked）' 'unknown' (Get-EdgeStorageMode -EdgeDir $fakeEdge)
        [IO.File]::WriteAllText((Join-Path $fakeEdge '9.9.9.9\.inbox-link.json'), '{}')
        Assert-Eq 'inbox' '符号链接带 marker 判为 inbox' 'inbox' (Get-EdgeStorageMode -EdgeDir $fakeEdge)
    } catch {
        Assert-True 'inbox' '符号链接建不了（需管理员/开发者模式，跳过该用例）' $true
    }

    # -ForceInbox 时空引用：源码必须写成 `$target -and $target.version ...`
    $epSrc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\EdgePanel.ps1'))
    Assert-True 'inbox' 'Invoke-UpdateNow 的版本判空保护在位' ($epSrc -match '\$target -and \$target\.version -eq \$local')
    Assert-True 'inbox' 'Invoke-Realign 走统一建链入口（按需提权）' ($epSrc -match 'Invoke-InboxAlignNoDownload \$integ\.deployedVersion')

    # Invoke-RuntimeInboxAlign -WhatIf 必须返回 ok。
    # 回归点：$regOk 若未初始化为 $true，-WhatIf 分支不写注册表 → $regOk 保持未定义/$null
    # → $res.ok = ($r.failed -eq 0 -and $regOk) 变成 $false，-WhatIf 误报失败。
    $inboxInfo = Get-InboxInfo
    if ($inboxInfo.complete) {
        $ia = Invoke-RuntimeInboxAlign -Version $inboxInfo.version -ProfileRel @('msedge.dll') -WhatIf
        Assert-True 'inbox' 'InboxAlign -WhatIf 返回 ok（$regOk 初始化回归）' ($ia.ok -eq $true) ([string]$ia.reason)
    } else {
        Assert-True 'inbox' 'InboxAlign -WhatIf（本机无可用 inbox，跳过）' $true
    }
    # 源码级兜底：两个函数都必须有 $regOk = $true 初始化
    $inboxSrc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\core\inbox.ps1'))
    Assert-Eq 'inbox' '$regOk 初始化出现 2 次（HardLinkSync + InboxAlign）' 2 ([regex]::Matches($inboxSrc, '\$regOk = \$true')).Count

}

# =====================================================================
# 组 storage —— 存储模式：快速判定 / 断链复原 / 旧版本清理 / 防重装（2026-12-01 新增）
# =====================================================================
if (Want 'storage') {
    Write-Host ''
    Write-Host '--- 组 storage ---' -ForegroundColor DarkCyan

    # --- 1) Get-StorageModeQuick：与 Get-EdgeStorageMode 同结论，但不递归遍历 ---
    $q1 = Join-Path $work 'quick-edge'
    New-Item -ItemType Directory -Force -Path (Join-Path $q1 '9.9.9.9') | Out-Null
    Assert-Eq 'storage' '空版本目录 → unknown' 'unknown' (Get-StorageModeQuick -EdgeDir $q1)
    [IO.File]::WriteAllText((Join-Path $q1 '9.9.9.9\msedge.dll'), 'x')
    Assert-Eq 'storage' '普通文件 → independent' 'independent' (Get-StorageModeQuick -EdgeDir $q1)
    $hlSrc2 = Join-Path $work 'quick-hl.dll'
    [IO.File]::WriteAllText($hlSrc2, 'hl')
    New-Item -ItemType HardLink -Path (Join-Path $q1 '9.9.9.9\resources.pak') -Target $hlSrc2 -ErrorAction Stop | Out-Null
    Assert-Eq 'storage' '硬链接 → linked（与全量判定同口径）' 'linked' (Get-StorageModeQuick -EdgeDir $q1)
    # marker 只对"有符号链接"的目录生效（与 Get-EdgeStorageMode 一致）：这里没有符号链接，仍应判 linked
    [IO.File]::WriteAllText((Join-Path $q1 '9.9.9.9\.inbox-link.json'), '{}')
    Assert-Eq 'storage' '无符号链接时 marker 不改变判定（同全量版）' 'linked' (Get-StorageModeQuick -EdgeDir $q1)
    Assert-Eq 'storage' '全量判定同结论' 'linked' (Get-EdgeStorageMode -EdgeDir $q1)
    Remove-Item -LiteralPath (Join-Path $q1 '9.9.9.9\.inbox-link.json') -Force
    Assert-Eq 'storage' '模式中文名：linked' '二合一' (Get-StorageModeLabel 'linked')
    Assert-Eq 'storage' '模式中文名：inbox' '三合一' (Get-StorageModeLabel 'inbox')
    Assert-Eq 'storage' '模式中文名：未知值也有兜底' '未知' (Get-StorageModeLabel 'whatever')

    # --- 2) Invoke-StorageDetach：硬链接必须换回真实副本，内容不变、marker 被清 ---
    $detDir = Join-Path $work 'detach'
    New-Item -ItemType Directory -Force -Path $detDir | Out-Null
    $srcA = Join-Path $work 'detach-src-a.bin'
    [IO.File]::WriteAllText($srcA, ('A' * 512))
    New-Item -ItemType HardLink -Path (Join-Path $detDir 'a.dll') -Target $srcA -ErrorAction Stop | Out-Null
    [IO.File]::WriteAllText((Join-Path $detDir 'plain.dll'), 'plain')
    [IO.File]::WriteAllText((Join-Path $detDir '.inbox-link.json'), '{}')
    $dr = Invoke-StorageDetach -Dir $detDir -DropMarker
    Assert-True 'storage' '断链复原返回 ok' ($dr.ok -eq $true) ([string]$dr.reason)
    Assert-Eq 'storage' '断链复原处理了 1 个链接' 1 $dr.materialized
    Assert-True 'storage' '复原后不再是硬链接' ((Get-Item -LiteralPath (Join-Path $detDir 'a.dll')).LinkType -ne 'HardLink') ([string](Get-Item -LiteralPath (Join-Path $detDir 'a.dll')).LinkType)
    Assert-Eq 'storage' '复原后内容不变' ('A' * 512) ([IO.File]::ReadAllText((Join-Path $detDir 'a.dll')))
    Assert-True 'storage' '普通文件不受影响' (Test-Path -LiteralPath (Join-Path $detDir 'plain.dll'))
    Assert-NoPath 'storage' 'marker 已清' (Join-Path $detDir '.inbox-link.json')
    [IO.File]::WriteAllText($srcA, 'changed')
    Assert-Eq 'storage' '断链后与源文件已分离（改源不影响副本）' ('A' * 512) ([IO.File]::ReadAllText((Join-Path $detDir 'a.dll')))

    # --- 3) Get-RuntimeVersionDirs / Remove-OldRuntimeVersions：假运行时目录 ---
    $appDir = Join-Path $work 'rt-app'
    foreach ($v in @('111.0.0.1', '222.0.0.2', '333.0.0.3')) {
        New-Item -ItemType Directory -Force -Path (Join-Path $appDir $v) | Out-Null
        [IO.File]::WriteAllText((Join-Path $appDir ($v + '\msedge.dll')), ('x' * 1024))
    }
    New-Item -ItemType Directory -Force -Path (Join-Path $appDir 'not-a-version') | Out-Null
    $dirs = @(Get-RuntimeVersionDirs -AppDir $appDir)
    Assert-Eq 'storage' '只认 x.x.x.x 版本目录' 3 @($dirs).Count
    Assert-Eq 'storage' '版本目录按版本升序' '111.0.0.1' $dirs[0].Name
    # v1.4.5 起删旧版前会读回注册表 pv：这里必须把 pv 注入成"要保留的版本"，否则会被闸门拒绝
    $env:EP_RUNTIME_PV = '222.0.0.2'
    # v1.4.8 起删旧版前还要校验登记表 location 的归属：测试里的 AppDir 是临时目录，必须一并注入
    $env:EP_RUNTIME_LOCATION = $appDir
    Assert-Eq 'storage' '-WhatIf 不删任何东西（removed 计数=2）' 2 (Remove-OldRuntimeVersions -AppDir $appDir -KeepVersion '222.0.0.2' -WhatIf).removed
    Assert-True 'storage' '-WhatIf 之后目录都还在' (@(Get-RuntimeVersionDirs -AppDir $appDir).Count -eq 3)
    # 非管理员：不给 -WhatIf 时必须明确拒绝，而不是静默空跑
    if (-not (Test-PanelAdmin)) {
        $rNo = Remove-OldRuntimeVersions -AppDir $appDir -KeepVersion '222.0.0.2'
        Assert-True 'storage' '非管理员明确拒绝（给出原因）' (($rNo.ok -eq $false) -and ($rNo.reason -match '管理员')) ([string]$rNo.reason)
    } else {
        Assert-True 'storage' '本进程是管理员，跳过"非管理员拒绝"用例' $true
    }

    # --- 4) 防重装：-WhatIf 只列计划，不改服务/任务 ---
    $blk = Set-EdgeUpdateBlocked -WhatIf
    Assert-True 'storage' '防重装 -WhatIf 不报错' ($null -ne $blk)
    Assert-True 'storage' '防重装 -WhatIf 有明确结论（处理了谁 / 为什么没有）' (($blk.ok) -or ([string]$blk.reason)) ("tasks=" + (@($blk.tasks) -join ',') + " services=" + (@($blk.services) -join ',') + " reason=" + $blk.reason)

    # --- 5) WebView2 宿主枚举：只要不抛异常即可（结果取决于本机正在跑什么） ---
    $hosts = @(Get-WebView2Hosts)
    Assert-True 'storage' 'Get-WebView2Hosts 返回数组' ($hosts -is [array])

    # --- 6) 删旧版之前必须读回注册表 pv（v1.4.5 新增的闸）---
    $oldPv = $env:EP_RUNTIME_PV
    $env:EP_RUNTIME_PV = '888.0.0.9'
    Assert-Eq 'storage' 'Get-RuntimeRegisteredVersion 采纳 EP_RUNTIME_PV 注入' '888.0.0.9' (Get-RuntimeRegisteredVersion)
    $rGuard = Remove-OldRuntimeVersions -AppDir $appDir -KeepVersion '222.0.0.2' -WhatIf
    Assert-True 'storage' 'pv 与保留版本不一致时拒绝删除（-WhatIf 也拦）' (($rGuard.ok -eq $false) -and ($rGuard.reason -match '注册表')) ([string]$rGuard.reason)
    $env:EP_RUNTIME_PV = '222.0.0.2'
    Assert-Eq 'storage' 'pv 一致时 -WhatIf 正常计数' 2 (Remove-OldRuntimeVersions -AppDir $appDir -KeepVersion '222.0.0.2' -WhatIf).removed
    # pv 读回为空 → 同样拒绝：调用方是"刚写完 pv 才走到删旧版"，刚写却空 = 写入没生效
    # 注意：`$env:X = ''` 在 PowerShell 里等于删掉变量，白值要用单个空格注入（代码里做了 Trim）
    $env:EP_RUNTIME_PV = ' '
    $rEmpty = Remove-OldRuntimeVersions -AppDir $appDir -KeepVersion '222.0.0.2' -WhatIf
    Assert-True 'storage' 'pv 为空时也拒绝删除旧目录' (($rEmpty.ok -eq $false) -and ($rEmpty.reason -match '读不到')) ([string]$rEmpty.reason)
    $env:EP_RUNTIME_PV = '222.0.0.2'
    # location 指向第三方安装目录时必须拒绝（防误删别人的运行时）
    $env:EP_RUNTIME_LOCATION = 'C:\Other\Vendor\EdgeWebView\Application'
    $rLoc = Remove-OldRuntimeVersions -AppDir $appDir -KeepVersion '222.0.0.2' -WhatIf
    Assert-True 'storage' 'location 不在管辖目录下时拒绝删除' (($rLoc.ok -eq $false) -and ($rLoc.reason -match '不在')) ([string]$rLoc.reason)
    $env:EP_RUNTIME_LOCATION = $appDir
    Assert-Eq 'storage' 'location 归属正确时 -WhatIf 正常计数' 2 (Remove-OldRuntimeVersions -AppDir $appDir -KeepVersion '222.0.0.2' -WhatIf).removed
    Remove-Item Env:\EP_RUNTIME_LOCATION -ErrorAction SilentlyContinue
    if ($oldPv) { $env:EP_RUNTIME_PV = $oldPv } else { Remove-Item Env:\EP_RUNTIME_PV -ErrorAction SilentlyContinue }

    # --- 7) 断链复原不留 .wv2bak / .wv2mat，且 deadLinks 为空 ---
    Assert-True 'storage' '复原后没有 .wv2bak 残留' (-not (Test-Path -LiteralPath (Join-Path $detDir 'a.dll.wv2bak')))
    Assert-True 'storage' '复原后没有 .wv2mat 残留' (-not (Test-Path -LiteralPath (Join-Path $detDir 'a.dll.wv2mat')))
    Assert-Eq 'storage' '成功路径没有死链' 0 @($dr.deadLinks).Count

    # --- 8) 哪些模式要提权（v1.4.5 按需 UAC 的判定依据）---
    Assert-True 'storage' '二合一需要提权' (Test-StorageModeNeedsAdmin -Mode 'linked' -Version '1.0.0.0')
    Assert-True 'storage' '三合一需要提权' (Test-StorageModeNeedsAdmin -Mode 'inbox' -Version '1.0.0.0')
    $oldApp = $env:EP_RUNTIME_APPDIR
    $env:EP_RUNTIME_APPDIR = Join-Path $work 'needs-admin-app'
    New-Item -ItemType Directory -Force -Path (Join-Path $env:EP_RUNTIME_APPDIR '1.0.0.0') | Out-Null
    Assert-True 'storage' '独立模式（系统侧无三合一 marker）不需要提权' (-not (Test-StorageModeNeedsAdmin -Mode 'independent' -Version '1.0.0.0'))
    [IO.File]::WriteAllText((Join-Path $env:EP_RUNTIME_APPDIR '1.0.0.0\.inbox-link.json'), '{}')
    Assert-True 'storage' '独立模式但系统侧有三合一 marker → 需要提权' (Test-StorageModeNeedsAdmin -Mode 'independent' -Version '1.0.0.0')
    if ($oldApp) { $env:EP_RUNTIME_APPDIR = $oldApp } else { Remove-Item Env:\EP_RUNTIME_APPDIR -ErrorAction SilentlyContinue }

    # --- 10) 关键文件缺源必须拦截（瘦身后切「二合一」的高危路径）---
    $gEdge = Join-Path $work 'guard-edge'
    $gVer = Join-Path $gEdge '5.5.5.5'
    New-Item -ItemType Directory -Force -Path $gVer | Out-Null
    [IO.File]::WriteAllText((Join-Path $gVer 'msedge.dll'), 'x')
    $gApp = Join-Path $work 'guard-app'
    New-Item -ItemType Directory -Force -Path $gApp | Out-Null
    $gr = Invoke-RuntimeHardLinkSync -EdgeDir $gEdge -Version '5.5.5.5' -AppDir $gApp -ProfileRel @('msedgewebview2.exe', 'msedge.dll') -WhatIf
    Assert-True 'storage' '关键文件缺源 → ok=false' ($gr.ok -eq $false) ([string]$gr.reason)
    Assert-True 'storage' '缺源清单点名 msedgewebview2.exe' (@($gr.criticalMissing) -contains 'msedgewebview2.exe') (@($gr.criticalMissing) -join ',')
    Assert-True 'storage' '拦截提示语指向「更新并瘦身」' ($gr.reason -match '更新并瘦身') ([string]$gr.reason)
    # 目标侧已有同名**实体文件** → 视为已就绪，不再算缺源（重复应用 / 之前建过）
    $gDst = Join-Path $gApp '5.5.5.5'
    New-Item -ItemType Directory -Force -Path $gDst | Out-Null
    [IO.File]::WriteAllText((Join-Path $gDst 'msedgewebview2.exe'), 'real')
    $gr2 = Invoke-RuntimeHardLinkSync -EdgeDir $gEdge -Version '5.5.5.5' -AppDir $gApp -ProfileRel @('msedgewebview2.exe') -WhatIf
    Assert-True 'storage' '目标已有实体文件时不误报缺源' ($gr2.ok -eq $true) ([string]$gr2.reason)

    # --- 12) 「独立 → 二合一」时必须重建链接（不能只看 LinkType）---
    $hEdge = Join-Path $work 'relink-edge'
    $hVer = Join-Path $hEdge '7.7.7.7'
    New-Item -ItemType Directory -Force -Path $hVer | Out-Null
    [IO.File]::WriteAllText((Join-Path $hVer 'resources.pak'), 'newcopy')
    $hApp = Join-Path $work 'relink-app'
    $hDst = Join-Path $hApp '7.7.7.7'
    New-Item -ItemType Directory -Force -Path $hDst | Out-Null
    # 模拟"切独立前留下的旧硬链接"：dst 是硬链接，但指向另一个 inode
    $oldSrc = Join-Path $work 'relink-old.bin'
    [IO.File]::WriteAllText($oldSrc, 'oldcopy')
    $dstPak = Join-Path $hDst 'resources.pak'
    $srcPak = Join-Path $hVer 'resources.pak'
    New-Item -ItemType HardLink -Path $dstPak -Target $oldSrc -ErrorAction Stop | Out-Null
    Assert-Eq 'storage' '预置：dst 确为硬链接（指向别的 inode）' 'HardLink' (Get-Item -LiteralPath $dstPak).LinkType
    Assert-True 'storage' 'Test-SameHardLinkTarget：不同 inode 判 false' (-not (Test-SameHardLinkTarget -A $dstPak -B $srcPak))
    $rl = Invoke-RuntimeHardLinkSync -EdgeDir $hEdge -Version '7.7.7.7' -AppDir $hApp -ProfileRel @('resources.pak') -WhatIf
    Assert-Eq 'storage' '指向别的 inode 时不计入"已就绪"' 0 $rl.alreadyLinked
    Assert-Eq 'storage' '指向别的 inode 时计入"需要重建"' 1 $rl.linked
    # 同一个 inode 时要跳过（幂等）
    $dupSrc = Join-Path $work 'relink-same.bin'
    [IO.File]::WriteAllText($dupSrc, 'same')
    $sameDst = Join-Path $hDst 'icudtl.dat'
    New-Item -ItemType HardLink -Path $sameDst -Target $dupSrc -ErrorAction Stop | Out-Null
    Assert-True 'storage' 'Test-SameHardLinkTarget：同一 inode 判 true' (Test-SameHardLinkTarget -A $sameDst -B $dupSrc)
    # 跨卷必须直接判 false（fsutil 只列同卷路径，短路避免同名相对路径误判）
    $dDrive = 'D:\ep-crossvol-probe.bin'
    Assert-True 'storage' '跨卷路径不可能是同一 inode' (-not (Test-SameHardLinkTarget -A $sameDst -B $dDrive))

    # --- 9) 无效包根记录：静默清掉，不返回失效路径 ---
    $goneRoot = Join-Path $work 'gone-pkg'
    New-Item -ItemType Directory -Force -Path $goneRoot | Out-Null
    Save-LastPkgRoot $goneRoot
    Remove-Item -LiteralPath $goneRoot -Recurse -Force
    Assert-Eq 'storage' '失效记录返回空串' '' (Get-ValidLastSavedPkgRoot)
    Assert-NoPath 'storage' '失效记录文件已被清掉' (Get-LastPkgFile)
}

# =====================================================================
# 组 ratelimit —— 403/429 提示：primary 与 secondary 必须分开说（待办 #4）
# =====================================================================
if (Want 'ratelimit') {
    Write-Host ''
    Write-Host '--- 组 ratelimit ---' -ForegroundColor DarkCyan
    function New-FakeResp([hashtable]$map) {
        $h = New-Object psobject
        $h | Add-Member -MemberType NoteProperty -Name Map -Value $map
        $h | Add-Member -MemberType ScriptMethod -Name GetValues -Value {
            param($name)
            if (-not $this.Map.ContainsKey($name)) { throw ('header not found: ' + $name) }
            return @([string]$this.Map[$name])
        }
        $r = New-Object psobject
        $r | Add-Member -MemberType NoteProperty -Name Headers -Value $h
        return $r
    }
    $tPrimary = Get-GitHubRateLimitHint -Response (New-FakeResp @{ 'X-RateLimit-Remaining' = '0'; 'X-RateLimit-Reset' = '1795492437'; 'Retry-After' = '120' })
    Assert-True 'ratelimit' 'primary 说明"配额用完"' ($tPrimary -match '60 次已用完') $tPrimary
    Assert-True 'ratelimit' 'primary 也带 Retry-After 秒数' ($tPrimary -match '120 秒后') $tPrimary
    $tSecondary = Get-GitHubRateLimitHint -Response (New-FakeResp @{ 'X-RateLimit-Remaining' = '47'; 'X-RateLimit-Reset' = '1795492437'; 'Retry-After' = '120' })
    Assert-True 'ratelimit' 'secondary 明确说"不是配额用完"' (($tSecondary -match 'secondary') -and ($tSecondary -match '不是匿名配额用完')) $tSecondary
    Assert-True 'ratelimit' 'secondary 报出剩余次数' ($tSecondary -match '剩余 47') $tSecondary
    Assert-True 'ratelimit' 'secondary 不再冒充"约 HH:mm 重置"' ($tSecondary -notmatch '重置') $tSecondary
    $tDate = Get-GitHubRateLimitHint -Response (New-FakeResp @{ 'X-RateLimit-Remaining' = '51'; 'Retry-After' = ((Get-Date).AddSeconds(90).ToUniversalTime().ToString('r')) })
    Assert-True 'ratelimit' 'Retry-After 是 HTTP 日期也能解析出秒数' ($tDate -match '约 \d+ 秒后') $tDate
    $tNone = Get-GitHubRateLimitHint -Response (New-FakeResp @{})
    Assert-True 'ratelimit' '一个头都没有时也给可读提示（不抛异常）' ($tNone -match '限流') $tNone
}

# =====================================================================
# 组 wire —— 源码级契约（待办落地后的"接线"有没有被后续改动剪断）
# =====================================================================
if (Want 'wire') {
    Write-Host ''
    Write-Host '--- 组 wire ---' -ForegroundColor DarkCyan
    $epSrc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\EdgePanel.ps1'))
    $ibSrc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\core\inbox.ps1'))
    $bldSrc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\build.ps1'))
    $pkSrc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\core\pkg.ps1'))

    Assert-True 'wire' '#11 存储模式独立入口已接线（lnkStorage）' ($epSrc -match 'lnkStorage')
    Assert-True 'wire' '#11 版本线跟随模式（Apply-CheckResult 走 inbox 线）' ($epSrc -match 'modeNow -eq ''inbox''')
    Assert-True 'wire' '#11 切换弹窗存在' ($epSrc -match 'function Show-StorageModeDialog')
    Assert-True 'wire' '#10 同版本三合一短路在位' ($epSrc -match '已是同版本三合一')
    Assert-True 'wire' '#5 先建后删的清理对话框已接线' ($epSrc -match 'Show-RuntimeCleanupDialog -KeepVersion')
    Assert-True 'wire' '#6 系统组件回退分支在位' ($epSrc -match '禁止降级.*改用二合一|系统组件已回退')
    Assert-True 'wire' '#7 留底回滚用 .wv2bak' ($ibSrc -match '\.wv2bak')
    Assert-True 'wire' '#4 Retry-After 已进提示链' (($ibSrc -match 'Retry-After') -and ($epSrc.Length -gt 0))
    Assert-True 'wire' '#3 资源清单按目录自动枚举' ($bldSrc -match "foreach \(\`$sub in @\('core', 'ui'\)\)")
    Assert-True 'wire' '#3 构建期校验 dot-source 完整性' ($bldSrc -match 'dot-source 完整性通过')
    Assert-True 'wire' '#1 失效包根记录有专用读取函数' ($pkSrc -match 'function Get-ValidLastSavedPkgRoot')

    # ---- v1.4.5：两个实锤 Bug 的回归锁（评审 2026-12-01 指出）----
    Assert-True 'wire' 'Bug1 修复：点「存储模式」后真的执行切换' `
        ($epSrc -match 'if \(\$r -and \$r\.Ok -and \$r\.Mode\) \{ \[void\]\(Invoke-SwitchStorageMode \$r\.Mode\) \}')
    Assert-True 'wire' 'Bug1 修复：不再只调弹窗就结束' (-not ($epSrc -match '(?m)^\s+Show-StorageModeDialog\s*$'))
    Assert-True 'wire' 'Bug2 修复：StorageMode 失败要置 runOnceFail' `
        ($epSrc -match '\$okSm = Invoke-StorageModeApply' -and $epSrc -match '\$script:runOnceFail = \$true')
    Assert-True 'wire' 'Bug2 修复：runOnceFail 会让进程 exit 1' ($epSrc -match 'if \(\$script:runOnceFail\) \{ exit 1 \}')
    Assert-True 'wire' '提权子进程走 StorageRaise 快速通道（不建 UI）' `
        (($epSrc -match 'Invoke-StorageRaiseFromFile') -and ($epSrc -match 'StorageRaise'))
    Assert-True 'wire' '提权/结果都走文件（RunAs 不继承环境变量）' `
        (($epSrc -match 'ep-req-') -and ($epSrc -match 'ep-res-') -and ($epSrc -match 'ArgFile'))
    Assert-True 'wire' 'UAC 取消单独识别（Win32 1223）' ($epSrc -match '1223')
    Assert-True 'wire' '收尾清理与建链合并进同一次提权（-BeforeBuild 先问）' `
        (($epSrc -match '-BeforeBuild') -and ($epSrc -match 'Invoke-StorageModeChild -Mode \$storageMode -Opt'))
    Assert-True 'wire' '#10 短路也走统一的原地建链入口（含收尾与刷新）' ($epSrc -match 'Invoke-InboxAlignNoDownload')
    Assert-True 'wire' '#6 回退弹窗主按钮是「暂不处理」' ($epSrc -match "'暂不处理' '改用二合一'")
    Assert-True 'wire' '#5 删旧版前读回 pv' ($ibSrc -match 'Get-RuntimeRegisteredVersion')
    Assert-True 'wire' '#5 EdgeUpdate 任务名用通配枚举' ($ibSrc -match 'MicrosoftEdgeUpdateTask\*')
    Assert-True 'wire' '#7 断链复原也留底（.wv2bak）' ([regex]::Matches($ibSrc, '\.wv2bak').Count -ge 2) ([string][regex]::Matches($ibSrc, '\.wv2bak').Count)

    # ---- v1.4.5 二轮评审（全量检查）在 Host.cs / 构建脚本里抓到的必改项 ----
    $hostSrc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\build\Host.cs'))
    $batSrc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\一键编译.bat'))
    Assert-True 'wire' 'Host.cs 有 IsHeadlessChild 放行名单（StorageRaise 不被单实例挡）' `
        (($hostSrc -match 'IsHeadlessChild') -and ($hostSrc -match 'StorageRaise'))
    Assert-True 'wire' '单实例守卫确实调用了 IsHeadlessChild' ($hostSrc -match '!IsHeadlessChild\(args\)')
    Assert-True 'wire' '更新弹窗不再按 isAdmin 置灰' (-not ($epSrc -match '需以管理员身份运行（需写入系统 WebView2 目录）'))
    Assert-True 'wire' '更新确认框：正文四行 + 首次部署不留灰字区 + 占用按瘦身分叉' `
        (($epSrc -match '预计占用：') -and ($epSrc -match '-MutedText \$modeHint') -and ($epSrc -match '\$modeHint = if \(\$ForceInbox\) \{') -and ($epSrc -match 'elseif \(\$isFresh\) \{ '''' \}') -and (-not ($epSrc -match '首次部署默认独立')) -and ($epSrc -match '约 540 MB（瘦身后，不含数据）') -and ($epSrc -match '约 976 MB（未瘦身，不含数据）'))
    Assert-True 'wire' '一键编译.bat 检查 7za.exe 且不再提 7zr' (($batSrc -match '7za\.exe') -and (-not ($batSrc -match '7zr\.exe')))
    Assert-True 'wire' 'Set-RuntimeRegistration 保留既有 name' ($ibSrc -match "GetValue\('name'")

    # ---- v1.4.5 清理专场（全仓体检后的结构性收口）----
    $tuneSrc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\EdgeTune.ps1'))
    $bldSrc2 = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\build.ps1'))
    $rmeSrc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\README.md'))
    Assert-True 'wire' '瘦身保护 msedgewebview2.exe（二合一的宿主 exe）' `
        (($tuneSrc -match "'msedgewebview2\.exe',") -and (-not ($tuneSrc -match "(?m)^\s+'msedgewebview2\.exe'\s*$")))
    Assert-True 'wire' '硬链接缺源会拦（criticalMissing）' (($ibSrc -match 'criticalMissing') -and ($ibSrc -match '更新并瘦身'))
        Assert-True 'wire' '存储模式弹窗仍用 New-ModeOptionDialog（更新弹窗已收口删除）' `
            (($epSrc -match 'function New-ModeOptionDialog') -and ([regex]::Matches($epSrc, 'New-ModeOptionDialog -Title').Count -eq 1))
    Assert-True 'wire' '更新弹窗改用 Get-StorageModeState -WithUpdate' ($epSrc -match 'Get-StorageModeState -WithUpdate')
    Assert-True 'wire' '死参数已清干净（FallbackDir / SkipRegistry）' `
        (($ibSrc -notmatch '\$FallbackDir') -and ($ibSrc -notmatch '\$SkipRegistry'))
    Assert-True 'wire' 'EdgeUpdate 政策恢复能力有真实调用点（不再是死参数）' `
        (($ibSrc -match '\[switch\]\$Restore') -and ($epSrc -match 'Set-EdgeUpdateBlocked -Restore'))
    Assert-True 'wire' '僵尸 RunOnce 分支已删' `
        ((-not ($epSrc -match "'BackupAll' \{ Invoke-CleanAndBackup")) -and (-not ($epSrc -match "'BackupForce'")) -and (-not ($epSrc -match "'BackupFullPanel'")))
    Assert-True 'wire' 'Host.cs 不再容忍 7zr.exe' (-not ($hostSrc -match '7zr\.exe'))
    Assert-True 'wire' 'build.ps1 开关改名 -NoPacker' (($bldSrc2 -match '\$NoPacker') -and (-not ($bldSrc2 -match 'No7zr')))
    Assert-True 'wire' 'README 不再教"附件热修"' ($rmeSrc -match '同号热修已废除')

    # ---- v1.4.5 真机实测暴露：目标被占用不能算失败 ----
    Assert-True 'wire' '替换失败但原文件仍在时计为 locked 而非 failed（并照抄原始错误）' `
        (($ibSrc -match '\$res\.locked\+\+') -and ($ibSrc -match '文件无法替换，保留原文件'))
    Assert-True 'wire' '二合一完成日志会如实报"未替换"的个数' ($epSrc -match '未替换')
    Assert-True 'wire' '忙碌提示不再谎称"界面仍可用"' (-not ($epSrc -match '界面仍可用'))
    # ---- v1.4.5 评审第三轮：两处修 + 一条语义底线 ----
    Assert-True 'wire' 'msedge.dll 被占用时直接判失败（模式判定会失真）' ($ibSrc -match '核心文件 msedge\.dll 被占用')
    # ---- 2026-12-01 用户实测：EXE 放进新目录不该被"上次包根"劫走 ----
    Assert-True 'wire' '启动时优先「就地部署」（$deployHere）' ($epSrc -match '\$deployHere = \$safeHere\.Ok')
    Assert-True 'wire' '被上次包根挡住时给出「切换目录」提示' ($epSrc -match '按「就地部署」处理')
    Assert-True 'wire' '跨卷置灰原因补上"三合一仍可用"' ($epSrc -match '符号链接可以跨卷')
    Assert-True 'wire' '无便携包时存储模式行标明"部署后可切换"' ($epSrc -match '部署后可切换')
    Assert-True 'wire' '无包时 tooltip 不再误用"模式无法识别"' `
        (($epSrc -match '\$tip = if \(\$script:noPackage\)') -and ($epSrc -match '部署一套便携 Edge 后，可在这里切换存储模式'))
        Assert-True 'wire' '更新/部署确认框已统一（不再有 Picker 分支与 plan.Why）' `
                ((-not ($epSrc -match '\$plan\.Why')) -and (-not ($epSrc -match '\$plan = Resolve-UpdateModePlan')) -and ($epSrc -match '现在开始下载并'))
    Assert-True 'wire' '确认框不再替未实测的跨卷三合一打包票' `
        (-not ($epSrc -match '日后系统自带 WebView2 版本追平便携版后，可在「存储模式」里切到三合一'))
    Assert-True 'wire' '三合一跨卷时标注"尚未实测"' ($epSrc -match '跨卷符号链接，尚未实测')
    # ---- v1.4.8：Lite 版借鉴 + 官方政策层 + 归属校验（2026-12-02）----
    Assert-True 'wire' '瘦身保留繁体语言包 zh-TW.pak' ($tuneSrc -match 'zh-TW\.pak')
    Assert-True 'wire' '瘦身删除新版 Copilot 桌面应用目录 undocked_copilot' ($tuneSrc -match 'undocked_copilot')
    Assert-True 'wire' '瘦身跟进 Lite 版：删除 ONNX 推理库 onnxruntime.dll' ($tuneSrc -match "onnxruntime\.dll")
    Assert-True 'wire' '恢复只删本面板写过的值（有写入记录才动手）' `
        (($ibSrc -match 'edgeupdate-policy-written\.json') -and ($ibSrc -match '没有找到本面板的写入记录'))
    Assert-True 'wire' '强效全局停更是显式开关（-Global 才写那两个全局值）' `
        (($ibSrc -match '\[switch\]\$Global') -and ($ibSrc -match 'if \(\$Global\) \{') -and ($ibSrc -match 'UpdateDefault'))
    Assert-True 'wire' '强效勾选默认关，且取消防重装时一并失效' `
        (($epSrc -match '\$chkGlobal\.Checked = \$false') -and ($epSrc -match '\$chkBlock\.Add_CheckedChanged'))
    Assert-True 'wire' '强效选项经子进程 JSON 传到执行体（blockGlobal → -BlockGlobal）' `
        (($epSrc -match 'blockGlobal = \[bool\]\$Opt\.BlockGlobal') -and ($epSrc -match '-BlockGlobal:\(\[bool\]\$req\.blockGlobal\)'))
    Assert-True 'wire' '收尾弹窗有 -AlwaysShow，且冒烟真的构造（不再只走早退分支）' `
        (($epSrc -match '\[switch\]\$BeforeBuild, \[switch\]\$AlwaysShow') -and ($epSrc -match 'Show-RuntimeCleanupDialog -KeepVersion \$keepV.*-AlwaysShow'))
    Assert-True 'wire' '政策记账只记「原本不存在、由面板新建」的值' `
        (($ibSrc -match '\$hadBefore = \(\$null -ne \$k\.GetValue\(\$n, \$null\)\)') -and ($ibSrc -match 'if \(-not \$hadBefore\)'))
    Assert-True 'wire' '政策层日志措辞随 -Global 变化（不再一律说仅 WebView2）' `
        ($ibSrc -match '含全局停更：系统 Edge 也不会自动更新')
    Assert-True 'wire' '-Restore -WhatIf 用只读句柄（无管理员也能列出）' `
        ($ibSrc -match 'OpenSubKey\(\$policyPath, \(-not \$WhatIf\)\)')
    Assert-True 'wire' '-Restore -WhatIf 只列不删（WhatIf 分支在 DeleteValue 之前）' `
        (($ibSrc -match 'if \(\$WhatIf\) \{ continue \}') -and ($ibSrc -match '\$k\.DeleteValue\(\$n, \$false\)'))
    Assert-True 'wire' '政策层只写 WebView2 的两个应用级值（不写全局 UpdateDefault）' `
        (($ibSrc -match 'Update\{F3017226') -and ($ibSrc -match 'Install\{F3017226') -and (-not ($ibSrc -match "SetValue\(\s*'UpdateDefault'")))
    Assert-True 'wire' '政策写前有 reg export 备份' ($ibSrc -match 'reg\.exe export')
    Assert-True 'wire' '恢复只删值、不删键（DeleteValue 有 / DeleteSubKeyTree 无）' `
        (($ibSrc -match 'DeleteValue') -and (-not ($ibSrc -match 'DeleteSubKeyTree')))
    Assert-True 'wire' '删旧版前校验 location 归属（可注入 EP_RUNTIME_LOCATION）' `
        (($ibSrc -match 'function Get-RuntimeRegisteredLocation') -and ($ibSrc -match 'EP_RUNTIME_LOCATION') -and ($ibSrc -match '不在'))
    Assert-True 'wire' 'Commands/ActiveSetup/Uninstall 三项只读排查存在且声明不改' `
        (($ibSrc -match 'function Get-EdgeUpdateResiduals') -and ($ibSrc -match '绝不修改任何东西'))
    # ---- v1.4.7：评审第三轮抓到的 2 处真 Bug + 1 处取舍 ----
    Assert-True 'wire' '没有 Data\ 时不做"更新前备份"（否则红框）' `
        ($epSrc -match '还没有 Data\\（首次部署，无用户数据可备份），跳过')
        Assert-True 'wire' '更新按磁盘实测继承模式（unknown 兜底独立）' `
            (($epSrc -match 'Get-EdgeStorageMode -EdgeDir \$edgeRoot') -and ($epSrc -match 'unknown') -and ($epSrc -match 'curModeNow = ''independent'''))
    Assert-True 'wire' '无包时 tooltip 尾巴不再拼「点这里切换」' `
        ($epSrc -match "if \(\`$script:noPackage\) \{ '' \} else \{ '；点这里切换' \}")
    Assert-True 'wire' '首次部署的「建议先用独立」文案已随「同卷提供三合一」一并移除' `
        (-not ($epSrc -match '首次部署建议先用'))
    # ---- v1.4.6 收尾轮：并发守卫 + 首次部署的三处口径 ----
    Assert-True 'wire' '存储模式 Label 点击有 isBusy 守卫（它不在 Set-Busy 的按钮数组里）' `
        ($epSrc -match '当前有任务执行中，请稍后再切换存储模式')
    Assert-True 'wire' '首次部署不提"更新前会自动备份用户数据"' `
        ($epSrc -match '\$noteBk = if \(\$isFresh\) \{ '''' \}')
    Assert-True 'wire' '空包根跨卷提示改口径（首次部署按独立）' ($epSrc -match '首次部署将按「独立」模式进行')
    Assert-True 'wire' '全新部署选独立不再打"复原真实副本"的警告' `
        (($epSrc -match '便携包自带完整运行时，不与系统 WebView2 联动') -and ($epSrc -match 'if \(\$isFresh\) \{'))
    Assert-True 'wire' '空包根 + -WithUpdate 不再被早退短路' `
        ($epSrc -match 'if \(\(-not \$WithUpdate -and \$script:noPackage\) -or -not \$pkgRoot\) \{ return \$st \}')

    # ---- 译文缓存指纹（2026-12-03）：%TEMP% 解包出的文件 mtime 恒为启动时刻，判据必须用内容哈希 ----
    $zcRoot = Join-Path $work 'zhcache'
    $zcWork = Join-Path $zcRoot 'work'; $zcZh = Join-Path $zcRoot 'zh'; $zcEd = Join-Path $zcRoot 'ed'
    foreach ($d in @($zcWork, $zcZh, $zcEd)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    Set-Content -LiteralPath (Join-Path $zcZh 'zh-CN.json') -Value '{"exact":{"a":"b"}}' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $zcZh 'translate.ps1') -Value '# v1' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $zcEd 'debloater-gui.ps1') -Value '# up1' -Encoding UTF8
    Assert-True 'zhcache' '没有 out.ps1 时不可复用' (-not (Test-ZhCacheFresh -WorkDir $zcWork -ZhDir $zcZh -EdgeDir $zcEd))
    Set-Content -LiteralPath (Join-Path $zcWork 'out.ps1') -Value '# out' -Encoding UTF8
    Assert-True 'zhcache' '有 out.ps1 但缺 out.stamp 时不可复用（升级后首启会重译一次）' (-not (Test-ZhCacheFresh -WorkDir $zcWork -ZhDir $zcZh -EdgeDir $zcEd))
    [void](Save-ZhCacheStamp -WorkDir $zcWork -ZhDir $zcZh -EdgeDir $zcEd)
    Assert-True 'zhcache' '写入指纹后可复用（快路径命中）' (Test-ZhCacheFresh -WorkDir $zcWork -ZhDir $zcZh -EdgeDir $zcEd)
    Start-Sleep -Milliseconds 40
    Set-Content -LiteralPath (Join-Path $zcZh 'zh-CN.json') -Value '{"exact":{"a":"CHANGED"}}' -Encoding UTF8
    Assert-True 'zhcache' '改词库后指纹失效（mtime 判据做不到这点）' (-not (Test-ZhCacheFresh -WorkDir $zcWork -ZhDir $zcZh -EdgeDir $zcEd))
    [void](Save-ZhCacheStamp -WorkDir $zcWork -ZhDir $zcZh -EdgeDir $zcEd)
    Start-Sleep -Milliseconds 40
    Set-Content -LiteralPath (Join-Path $zcEd 'debloater-gui.ps1') -Value '# up2' -Encoding UTF8
    Assert-True 'zhcache' '换上游脚本后指纹失效' (-not (Test-ZhCacheFresh -WorkDir $zcWork -ZhDir $zcZh -EdgeDir $zcEd))
    Assert-True 'wire' '快路径判据已改用内容指纹（不再比 out.ps1 与上游的 mtime）' `
        (($epSrc -match 'Test-ZhCacheFresh') -and (-not ($epSrc -match 'LastWriteTime -ge \(Get-Item -LiteralPath \$upSrc')))
    # 2026-12-03：启动时的自动检查更新**不禁用按钮**，所以提示语必须分叉 ——
    # 原来两种情况共用「按钮暂时不可点」，用户点了清理缓存发现能点，以为面板在撒谎。
    Assert-True 'wire' '静默检查与手动检查的提示语已分叉' `
        (($epSrc -match '正在后台查询线上版本（不影响操作）') -and ($epSrc -match '正在查询线上版本（完成前按钮暂时不可点）'))
    Assert-True 'wire' '静默分支只改提示文字、不调 Set-Busy（按钮不闪禁用态）' `
        ($epSrc -match 'if \(\$silent\) \{' -and $epSrc -match '只更新右上角提示，不禁用任何按钮')
    # 2026-12-03：「清理缓存」路径原来没带 -Brief，逐项 [OK] 与三组 Top5 全刷进界面（实测 21 行）。
    # 现在三条清理输出（清理并备份 / 清理缓存 / 清理重试）统一走 -Brief。
    Assert-True 'wire' '清理输出三条路径都带 -Brief（原来只有清理并备份带）' `
        ([regex]::Matches($epSrc, 'Write-CleanerOutput \$r\w*\.Output -Brief').Count -eq 3)
    # 2026-12-03：装过站点应用的警告实测为误导（功能正常），整块删除；空包根文案统一成「部署并瘦身」；
    # 策略管理在缺便携 Edge 时必须给可见反馈（原来 run-zh 隐藏启动、只把错误写进 launch.log，用户只看到没反应）。
    Assert-True 'wire' '站点应用（PWA 未登记）警告已整块删除' `
        ((-not ($epSrc -match 'Test-PwaRegistrationGap')) -and (-not ($epSrc -match 'edge://apps')) -and (-not ($epSrc -match 'pwaGapChecked')))
    Assert-True 'wire' '空包根提示统一为「部署并瘦身」（不再指向不存在的按钮）' `
        ((-not ($epSrc -match '点「更新并瘦身」就地')) -and (-not ($epSrc -match '点「更新并瘦身」装一套')) -and ($epSrc -match '点「部署并瘦身」就地装一套完整的便携包'))
    Assert-True 'wire' '策略管理缺便携 Edge 时前置拦截并给可见提示' `
        (($epSrc -match '策略管理无法启动') -and ($epSrc -match '还没有便携 Edge') -and ($epSrc -match 'Join-Path \$edgeRoot ''msedge\.exe'''))
    # v1.4.11 删掉三档选择框后，「点『更新并瘦身』选三合一」这类旧交互话术必须消失。
    Assert-True 'wire' '三合一不可用提示不再提「选三合一」旧交互' `
        ((-not ($epSrc -match '选三合一')) -and ($epSrc -match '不支持降级'))
    # 2026-12-03：纯提示框不该摆两个功能相同的按钮。Add-DialogFooter 现支持「cancelText 传空 = 单按钮」，
    # 三个纯提示（还没有便携 Edge / 无法在非空目录部署 / 三合一取包失败）都改成单按钮「知道了」。
    Assert-True 'wire' 'Add-DialogFooter 支持单按钮（取消为空则不建按钮）' `
        ($epSrc.Contains('$btnCancel = $null') -and $epSrc.Contains('if ($cancelText) { $btnCancel = New-DialogBtn'))
    # 2026-12-04：Invoke-Packer 必须【无条件】重定向 stdin。
    # 不重定向时 7za 继承调用方 stdin；面板隐藏启动时那是打开着的管道，
    # 加密包会一直等密码，卡满 timeoutSec（默认 600s）——表现为「点校验备份没反应、弹窗关不掉」。
    $sysSrc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\core\system.ps1'))
    $pkgSrc  = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\core\pkg.ps1'))
    Assert-True 'wire' 'Invoke-Packer 无条件重定向 stdin（修加密包卡死）' `
        (($sysSrc.Contains('$psi.RedirectStandardInput = $true')) -and (-not ($sysSrc.Contains('if ($stdinPw) { $psi.RedirectStandardInput'))))
    Assert-True 'wire' '纯提示框不再出现「知道了 + 关闭」双按钮' `
        (-not ($epSrc.Contains('''知道了'' ''关闭''')))
    Assert-True 'wire' '策略管理拦截文案把 chrome++.ini 后置' `
        ($epSrc.Contains('便携包的配置文件定位策略注册表键（chrome++.ini）') -and (-not ($epSrc.Contains('便携包的 chrome++.ini 定位策略注册表键'))))
    # 2026-12-04：v1.4.11 砍掉更新弹窗后留下的死胡同 —— localVer < inboxVer < 线上最新版 时，
    # 「三合一」被置灰并提示"先用「更新并瘦身」升到该版本"；但更新拉的是线上最新版，
    # 一点就冲过头变成 localVer > inboxVer，被"不支持降级"永久锁死。现在改为允许选 + 精准下载 inboxVer。
    Assert-True 'wire' 'vL<vI 不再置灰三合一（改标记 InboxNeedsUpdate）' `
        (($epSrc.Contains('$st.InboxNeedsUpdate = $true')) -and (-not ($epSrc.Contains('$st.InboxNewer'))))
    Assert-True 'wire' 'vL<vI 的提示不再误导去点「更新并瘦身」' `
        (($epSrc.Contains('不升到线上最新版')) -and (-not ($epSrc.Contains('先用「更新并瘦身」升到该版本'))))
    Assert-True 'wire' '切换三合一时按需精准下载（-ForceInbox + 瘦身）' `
        (($epSrc.Contains('$Mode -eq ''inbox'' -and $st.InboxNeedsUpdate')) -and ($epSrc.Contains('Invoke-UpdateNow $true -ForceInbox')))
    Assert-True 'wire' '-ForceInbox 下 storageMode 锁为 inbox（不再沿用当前模式）' `
        ($epSrc.Contains('$storageMode = if ($ForceInbox) { ''inbox'' } else { $curModeNow }'))
    # 2026-12-04 加固：三合一版本闸原来只在 UI 入口把着，底层 Invoke-StorageModeApply 自己不校验 ——
    # -RunOnce StorageMode 或将来新增的入口都能绕过，造出「便携版 158 + 链接指向 WinSxS 154」的混版。
    # core\inbox.ps1 L320 / L575 两个对齐函数本来就有同款校验，缺的是外层编排函数。
    Assert-True 'wire' 'Invoke-StorageModeApply 有三合一版本硬校验' `
        (($epSrc.Contains('$inboxNow = Get-InboxInfo')) -and ($epSrc.Contains('$ver -ne [string]$inboxNow.version')))
    Assert-True 'wire' '版本不匹配时拒绝建链并写错误日志' `
        ($epSrc.Contains('三合一被拒绝：便携版 '))
    # 2026-12-04：wdag.dll 按 Lite 作者包取舍删除（本机 20 进程 / 239 模块实测未加载）
    Assert-True 'wire' 'EdgeTune 删项清单含 wdag.dll' `
        ($tuneSrc.Contains('wdag.dll'))
    Assert-True 'wire' 'wdag.dll 不在 28 文件清单、也不在必需件/功能件' `
        ((-not ($ibSrc.Contains('wdag'))) -and (-not ($pkgSrc.Contains('wdag'))))
}

# ---------------- 收尾 ----------------
if ($oldRuntime) { $env:EP_RUNTIME = $oldRuntime } else { Remove-Item Env:\EP_RUNTIME -ErrorAction SilentlyContinue }
Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue

$fail = @($script:Results | Where-Object { -not $_.Ok })
$pass = @($script:Results | Where-Object { $_.Ok })
Write-Host ''
Write-Host ('==== 结果：' + $pass.Count + ' 通过 / ' + $fail.Count + ' 失败 ====') `
    -ForegroundColor $(if ($fail.Count -eq 0) { 'Green' } else { 'Red' })
if ($fail.Count -gt 0) {
    Write-Host '失败明细：' -ForegroundColor Red
    foreach ($f in $fail) { Write-Host ('  [' + $f.Group + '] ' + $f.Name + '  → ' + $f.Detail) -ForegroundColor Red }
    exit 1
}
exit 0
