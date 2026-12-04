#Requires -Version 5.1
<#
.SYNOPSIS
    便携 Edge 一站式瘦身：删无用的程序文件 + 开关组件更新（原「精简安装包」与「组件更新开关」二合一）。

.DESCRIPTION
    菜单：
      1) 全套瘦身 —— 删掉不用的程序文件，并把组件更新关掉（推荐，省 ~300 MB 且不再长）
      2) 只删文件   —— 保留组件更新（Edge 会继续下载组件）
      3) 只关组件更新
      4) 恢复组件更新（下次启动会重新下载缺失组件，可能上百 MB）
      5) 查看状态
      0) 退出

    删除范围（目标随上游版本变化，数量以 StatusJson 实时统计为准）：
      Locales 除 zh-CN/en-US 外全部、VisualElements、edge_feedback、edge_game_assist、
      Installer、PdfPreview、AdSelectionAttestationsPreloaded、Copilot/Office Hub 外壳、
      更新与通知组件（elevation_service / notification_helper /
      msedge_pwa_launcher / platform_experiences_helper）。【保留 msedge_proxy.exe：站点应用/PWA 快捷方式指向它】

    绝不删：msedge.exe / msedge_proxy.exe / msedge.dll / msedge_elf.dll / version.dll / chrome++.ini /
    resources.pak / msedge_*_percent.pak / icudtl.dat / v8_context_snapshot.bin /
    update.bat / debloater-gui.* / default-apps-multi-profile.bat / bypass_windows_defender.bat

    判据（往 $fileTargets 加条目之前先问一句）：Edge 自己会不会按绝对路径 exec / 加载它？
      只看「浏览器还能不能跑」一定会漏 —— msedge_proxy.exe 就这样被删过，结果站点应用/PWA 快捷方式
      全部报「msedge_proxy.exe 已更改或移动」。同类待查：msedge.dll 同目录的 DLL 依赖、
      *_proxy / *launcher 这类代理程序、shell 集成（PDF 预览、通知、默认关联）。

.PARAMETER Root
    便携版根目录，默认从脚本所在目录向上查找含 Edge\msedge.exe 的目录。

.PARAMETER Action
    SlimAll | SlimOnly | IniOff | IniOn | Status。给了就不弹菜单。

.PARAMETER Quiet
    不等待回车（配合 -Action 做自动化）。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File EdgeTune.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File EdgeTune.ps1 -Action Status -Quiet
#>
[CmdletBinding()]
param(
    [string]$Root,
    [ValidateSet('SlimAll', 'SlimOnly', 'IniOff', 'IniOn', 'Status', 'StatusJson')]
    [string]$Action,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

# 公共函数（包根定位 / 程序目录 / ini 定位）只维护一份
$scriptHome = if ($env:EP_APPDIR) { $env:EP_APPDIR } else { $PSScriptRoot }
. (Join-Path $scriptHome '_Common.ps1')
$flag = '--disable-component-update'
$localesKeep = @('zh-CN.pak', 'en-US.pak', 'zh-TW.pak')   # 繁体：跟随 Lite 版作者的选择（2026-12-02），981 KiB 换繁体系统正常显示

$dirTargets = @(
    'VisualElements'
    'edge_feedback'
    'edge_game_assist'
    'Installer'
    'PdfPreview'
    'AdSelectionAttestationsPreloaded'
)

$fileTargets = @(
    'copilotapp.exe'
    'mscopilot.exe'
    'elevation_service.exe'
    'notification_helper.exe'
    'msedge_pwa_launcher.exe'
    'platform_experiences_helper.exe'
    'mip_core_gn.dll'
    'telclient.dll'
    'oneds.dll'
    'unified_copilot_telemetry.dll'
    'onramp.dll'
    'microsoft_shell_integration.dll'
    'msedge_wer.dll'
    'eventlog_provider.dll'
    'Copilot.dat'
    'show_third_party_software_licenses.bat'
    # 158 起微软把渲染器拆成独立模块（~232 MB）；Edge-Lite 也裁它，本机 2026-11-20 手删后长期无异常。
    # 它不在 essentialRequired / essentialFeature 里，删掉不会触发缺件告警。
    'msedge_renderer.dll'
    # 158.0.4370.45 起 Lite 版作者删除了 ONNX 推理库（约 11 MB）：AI 表单自动填充退化为规则识别，
    # 浏览器本体不受影响。我们跟进同一取舍（2026-12-02）；系统侧那份不动，所以 WebView2 宿主应用无感。
    # 注意：它已随 v1.4.11 移出共享清单（29→28），二合一时不会被当共享项处理。
    'onnxruntime.dll'
    # 2026-12-04：Windows Defender Application Guard 组件，Lite 作者包也已删它。
    # 判据：本机 20 个 msedge 进程 / 239 个模块实测未加载；不在 28 文件运行时清单，
    # 也不在 essentialRequired / essentialFeature，删掉不触发缺件告警。
    # 若日后要用 Application Guard（企业隔离沙箱），需从上游包恢复此文件。
    'wdag.dll'
)

$globTargets = @(
    # 新版 Edge 附带独立 Copilot 桌面应用目录（Lite 版作者已删除，2026-12-02 跟进）
    @{ Dir = 'undocked_copilot'; Pattern = '*';        Recurse = $true }
    @{ Dir = '.';              Pattern = 'copilot_overlay_*.pak';   Recurse = $false }
    # 2026-12-02 移除 `*.sig` 规则：本机程序根层 0 个、官方未瘦身运行时目录根层也 0 个（规则空转）；
    # 而 Widevine 的 widevinecdm.dll.sig 在子目录（Dir='.' + 不递归本来也删不到）——
    # 零收益却扩大误伤面（个别策略下 VMP 会校验宿主主程序签名），故整条删掉。
    @{ Dir = 'identity_proxy'; Pattern = '*copilot*.msixbundle';   Recurse = $true }
    @{ Dir = 'identity_proxy'; Pattern = '*copilot*.p7x';          Recurse = $true }
    @{ Dir = 'identity_proxy'; Pattern = '*officehub*.msixbundle'; Recurse = $true }
    @{ Dir = 'identity_proxy'; Pattern = '*officehub*.p7x';        Recurse = $true }
)

$protectedNames = @(
    'msedge.exe', 'msedge.dll', 'msedge_elf.dll', 'msedge_elf_orig.dll', 'version.dll', 'msedge_proxy.exe',
    'resources.pak', 'msedge_100_percent.pak', 'msedge_200_percent.pak',
    'icudtl.dat', 'v8_context_snapshot.bin', 'msedge.ini', 'chrome++.ini',
    # msedgewebview2.exe 只有 3~4 MB，但它是系统 WebView2 运行时的宿主 exe：
    # 删掉之后便携包就再也切不回「二合一」（运行时目录会缺这个文件，DSH/Office/Teams 起不来）。
    # 2026-12-01 评审：为省这几 MB 让"瘦身后随时切二合一"失效不划算，改为保护。
    'msedgewebview2.exe',
    'update.bat', 'debloater-gui.bat', 'debloater-gui.ps1',
    'default-apps-multi-profile.bat', 'bypass_windows_defender.bat'
)

function Say([string]$m, [string]$c = 'Gray') { Write-Host $m -ForegroundColor $c }

# 包根定位 / 程序目录 / ini 定位 都来自 _Common.ps1（见文件顶部 dot-source），此处不再重复实现。

# ---------- 备份保留策略：只留最近 N 份（只动本脚本产生的 ini 备份，不碰别的项目文件） ----------
function Remove-OldBackups([string]$dir, [int]$keep = 10) {
    if (-not (Test-Path -LiteralPath $dir)) { return 0 }
    $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
               Where-Object { $_.Name -like 'ini.*.bak' -or $_.Name -like 'chrome++.ini.*.bak' })
    if ($files.Count -le $keep) { return 0 }
    $old = @($files | Sort-Object LastWriteTime -Descending | Select-Object -Skip $keep)
    $n = 0
    foreach ($f in $old) {
        try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $n++ } catch { Say ('  旧备份删不掉（' + $_.Exception.Message + '）：' + $f.Name) 'Yellow' }
    }
    return $n
}
# ---------- ini 读写（保留原编码与行尾空白） ----------
function Read-IniState([string]$ini, [string]$Flag = '--disable-component-update') {
    <# 读 ini 的 command_line 行并保留编码/换行风格。
       $Flag 显式传入（默认 --disable-component-update）：旧实现靠脚本级变量隐式取值，
       抽到 _Common.ps1 共享时会直接报错（2026-12-02 评审指出）。
       Off 判据用空白边界 (?<!\S)…(?!\S)：旧写法是裸子串匹配，
       含 --disable-component-updates（多个 s）时会被误判成"已关闭"。 #>
    $bytes = [System.IO.File]::ReadAllBytes($ini)
    $enc = New-Object System.Text.UTF8Encoding($false)
    $encName = 'ASCII/UTF8'
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) { $enc = [System.Text.Encoding]::Unicode; $encName = 'UTF-16LE' }
    elseif ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $enc = New-Object System.Text.UTF8Encoding($true); $encName = 'UTF-8 BOM' }
    $text = [System.IO.File]::ReadAllText($ini, $enc)
    $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.AddRange([string[]]($text -split "`r?`n"))
    $idx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*command_line\s*=') { $idx = $i; break } }
    $raw = if ($idx -ge 0) { $lines[$idx] -replace '^\s*command_line\s*=\s*', '' } else { '' }
    $trimmed = $raw.TrimEnd()
    [pscustomobject]@{
        Ini = $ini; Enc = $enc; EncName = $encName; Nl = $nl; Lines = $lines; Index = $idx
        Value = $trimmed; Trail = $raw.Substring($trimmed.Length)
        Off = ($raw -match ('(?<!\S)' + [regex]::Escape($Flag) + '(?!\S)'))
    }
}

# ---- ini 落盘的两个公共步骤（三个 Set-* 函数共用，改一处不再漏两处）----
function Backup-IniFile([string]$ini) {
    <#  备份 ini 到运行时备份目录，保留最近 10 份，返回备份路径。
        与 Remove-OldBackups 配合：只清本脚本产生的 ini.*.bak，不碰别的项目文件。
        时间戳带毫秒：只到秒时，同一秒内的多次改动会互相覆盖 —— 而第一次备份的才是**原始 ini**，
        被中间态覆盖后"回到原始状态"的能力就永久丢了（2026-12-02 假包实测：三次改动同秒 → 只留 1 份中间态）。 #>
    if (-not (Test-Path -LiteralPath $backupDir)) { New-Item -ItemType Directory -Path $backupDir -Force | Out-Null }
    $bak = Join-Path $backupDir ('ini.' + (Get-Date).ToString('yyyyMMdd-HHmmss-fff') + '.bak')
    Copy-Item -LiteralPath $ini -Destination $bak -Force
    $pruned = Remove-OldBackups $backupDir 10
    if ($pruned -gt 0) { Say ("  已清理 $pruned 个旧备份（保留最近 10 份）") 'DarkGray' }
    return $bak
}

function Save-IniCommandLine([string]$ini, $state, [string]$newVal) {
    <#  把 command_line 写回并落盘：保持原文件的编码与换行风格。
        $newVal 必须是「已包含行尾空白」的完整值——不同调用方对 Trail 的处理不同，这里不做猜测。 #>
    $state.Lines[$state.Index] = 'command_line=' + $newVal
    $out = ($state.Lines -join $state.Nl)
    if (-not $out.EndsWith($state.Nl)) { $out += $state.Nl }
    [System.IO.File]::WriteAllText($ini, $out, $state.Enc)
}
function Set-ComponentUpdate([string]$ini, [bool]$disable) {
    $s = Read-IniState $ini
    if ($s.Index -lt 0) { Say '[错误] ini 里没有 command_line 行，未改动。' 'Red'; return $false }
    if ($disable -eq $s.Off) { Say ('已经是' + $(if ($disable) { '关闭' } else { '开启' }) + '状态，无需修改。') 'Green'; return $true }

    # 边界 (?<!\S)…(?!\S)：只认完整开关，避免误伤 --disable-component-updates 这类前缀相同的项；
    # 空 command_line 时不拼前导空格（旧写法会写出 "command_line= --disable-component-update"）。
    $pat = ('(?<!\S)' + [regex]::Escape($flag) + '(?!\S)')
    $newVal = if ($disable) {
        if ($s.Value) { $s.Value + ' ' + $flag + $s.Trail } else { $flag + $s.Trail }
    } else {
        (($s.Value -replace ($pat + '\s*'), '') -replace '\s{2,}', ' ').Trim() + $s.Trail
    }

    $bak = Backup-IniFile $ini
    Save-IniCommandLine $ini $s $newVal

    Say ('已' + $(if ($disable) { '关闭' } else { '恢复' }) + '组件更新。') 'Green'
    Say ('  command_line = ' + $newVal.Trim())
    Say ('  备份: ' + $bak) 'DarkGray'
    return $true
}

function Set-IniBulk([string]$ini, [hashtable]$Changes) {
    <#  把「关组件更新 + 加 enable-features + 并静态开关」三件事合成**一次读取、一次备份、一次落盘**。
        为什么需要：旧实现由 Do-SlimAll 连调三个 Set-* 函数，每个都备份一次 —— 同一秒内三次备份互相覆盖，
        且产生三次磁盘 I/O（2026-12-02 评审 + 实测）。
        $Changes 支持键：DisableComponentUpdate(bool) / EnableFeatures(string[]) / StaticFlags(string[])。 #>
    $s = Read-IniState $ini
    if ($s.Index -lt 0) { Say '[错误] ini 里没有 command_line 行，未改动。' 'Red'; return $false }
    $val = $s.Value
    $notes = New-Object System.Collections.ArrayList
    $changed = $false
    $pat = ('(?<!\S)' + [regex]::Escape($flag) + '(?!\S)')

    # ① 关闭组件更新
    if ($Changes.ContainsKey('DisableComponentUpdate') -and $Changes['DisableComponentUpdate']) {
        $has = ($val -match $pat)
        if ($has) { [void]$notes.Add('组件更新已是关闭状态') }
        else {
            $val = if ($val) { $val + ' ' + $flag } else { $flag }
            [void]$notes.Add('已关闭组件更新')
            $changed = $true
        }
    }

    # ② 并入 --enable-features（必须合并进同名开关，写第二个会覆盖前一个）
    $feats = @($Changes['EnableFeatures'] | Where-Object { $_ })
    if ($feats.Count -gt 0) {
        $m = [regex]::Match($val, '(?<!\S)--enable-features=([^\s]*)')
        $cur = @()
        if ($m.Success -and $m.Groups[1].Value.Trim() -ne '') { $cur = @($m.Groups[1].Value -split ',' | Where-Object { $_ -ne '' }) }
        $missing = @($feats | Where-Object { $cur -notcontains $_ })
        if ($missing.Count -eq 0) { [void]$notes.Add('特性已在启用列表中') }
        else {
            $joined = (@(($cur + $missing) | Select-Object -Unique) -join ',')
            $val = if ($m.Success) { $val.Replace($m.Value, '--enable-features=' + $joined) }
                   else { ($val + ' --enable-features=' + $joined).Trim() }
            [void]$notes.Add('已加入启用列表：' + ($missing -join ','))
            $changed = $true
        }
    }

    # ③ 并入静态开关（缺的追加，幂等）
    $statics = @($Changes['StaticFlags'] | Where-Object { $_ })
    if ($statics.Count -gt 0) {
        $tokens = @($val -split '\s+' | Where-Object { $_ -ne '' })
        $miss = @($statics | Where-Object { $tokens -notcontains $_ })
        if ($miss.Count -eq 0) { [void]$notes.Add('静态开关已齐全') }
        else {
            $val = ((($tokens + $miss) -join ' '))
            [void]$notes.Add('已并入静态开关：' + ($miss -join ' '))
            $changed = $true
        }
    }

    foreach ($n in $notes) { Say ('  ' + $n) 'DarkGray' }
    if (-not $changed) { Say 'ini 已经是目标状态，无需修改。' 'Green'; return $true }

    $bak = Backup-IniFile $ini
    Save-IniCommandLine $ini $s ($val + $s.Trail)
    Say ('  command_line = ' + $val.Trim())
    Say ('  备份: ' + $bak) 'DarkGray'
    return $true
}

function Get-SlimTargets([string]$prog) {
    $list = @()
    $loc = Join-Path $prog 'Locales'
    if (Test-Path -LiteralPath $loc) {
        $list += @(Get-ChildItem -LiteralPath $loc -File -ErrorAction SilentlyContinue |
                   Where-Object { $localesKeep -notcontains $_.Name })
    }
    foreach ($d in $dirTargets) {
        $p = Join-Path $prog $d
        if (Test-Path -LiteralPath $p -PathType Container) {
            $list += @(Get-ChildItem -LiteralPath $p -Recurse -File -ErrorAction SilentlyContinue)
        }
    }
    foreach ($f in $fileTargets) {
        $p = Join-Path $prog $f
        if (Test-Path -LiteralPath $p -PathType Leaf) { $list += (Get-Item -LiteralPath $p) }
    }
    foreach ($g in $globTargets) {
        $dir = if ($g.Dir -eq '.') { $prog } else { Join-Path $prog $g.Dir }
        if (Test-Path -LiteralPath $dir) {
            $gi = @{ LiteralPath = $dir; File = $true; ErrorAction = 'SilentlyContinue' }
            if ($g.Recurse) { $gi['Recurse'] = $true }
            $list += @(Get-ChildItem @gi | Where-Object { $_.Name -like $g.Pattern })
        }
    }
    $kept = @()
    foreach ($f in $list) {
        if ($protectedNames -contains $f.Name) { continue }
        $kept += $f
    }
    return @($kept | Sort-Object FullName -Unique)
}

function Show-Status([string]$pkgRoot, [string]$prog, [string]$ini) {
    $files = @(Get-ChildItem $prog -Recurse -File -Force -ErrorAction SilentlyContinue)
    $mb = if ($files.Count) { [math]::Round((($files | Measure-Object Length -Sum).Sum / 1MB), 1) } else { 0 }
    $targets = Get-SlimTargets $prog
    $tmb = if ($targets.Count) { [math]::Round((($targets | Measure-Object Length -Sum).Sum / 1MB), 1) } else { 0 }
    $data = Join-Path $pkgRoot 'Data'
    $compDirs = if (Test-Path $data) { @(Get-ChildItem $data -Directory -Force -ErrorAction SilentlyContinue).Count } else { 0 }
    $dataMb = if (Test-Path $data) { [math]::Round(((Get-ChildItem $data -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum / 1MB), 1) } else { 0 }

    Say ''
    Say '==== 便携 Edge 瘦身 · 状态 ====' 'Cyan'
    Say ('程序目录 : ' + $prog)
    Say ('  文件 ' + $files.Count + ' 个 / ' + $mb + ' MB')
    Say ('  待删     : ' + $targets.Count + ' 个 / ' + $tmb + ' MB' + $(if ($targets.Count -eq 0) { '（已瘦身过）' } else { '' }))
    Say ('profile  : ' + $(if (Test-Path $data) { "$compDirs 个目录 / $dataMb MB" } else { 'Data 不存在' }))
    Say ('  DRM      : ' + $(if (Test-Path (Join-Path $data 'WidevineCdm')) { 'WidevineCdm 已安装' } else { '无 CDM（DRM 不可用）' }))
    if ($ini) {
        $s = Read-IniState $ini
        Say ('组件更新 : ' + $(if ($s.Off) { '【已关闭】不再下载组件' } else { '【已开启】会自动下载组件' })) $(if ($s.Off) { 'Yellow' } else { 'Green' })
        Say ('  ini      : ' + $ini)
        Say ('  command_line = ' + $s.Value)
    } else { Say '组件更新 : 没找到 ini（chrome++.ini / msedge.ini）' 'Yellow' }
}

function Show-StatusJson([string]$pkgRoot, [string]$prog, [string]$ini) {
    $files = @(Get-ChildItem $prog -Recurse -File -Force -ErrorAction SilentlyContinue)
    $progMb = if ($files.Count) { [math]::Round((($files | Measure-Object Length -Sum).Sum / 1MB), 1) } else { 0 }
    $targets = Get-SlimTargets $prog
    $tMb = if ($targets.Count) { [math]::Round((($targets | Measure-Object Length -Sum).Sum / 1MB), 1) } else { 0 }
    $data = Join-Path $pkgRoot 'Data'
    $dataDirs = 0; $dataMb = 0
    if (Test-Path -LiteralPath $data) {
        $dataDirs = @(Get-ChildItem $data -Directory -Force -ErrorAction SilentlyContinue).Count
        $dataMb = [math]::Round(((Get-ChildItem $data -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum / 1MB), 1)
    }
    $off = $false; $cmdLine = ''
    if ($ini) { $s = Read-IniState $ini; $off = $s.Off; $cmdLine = $s.Value }
    [pscustomobject]@{
        Root       = $pkgRoot
        Prog       = $prog
        ProgFiles  = $files.Count
        ProgMB     = $progMb
        SlimCount  = $targets.Count
        SlimMB     = $tMb
        DataDirs   = $dataDirs
        DataMB     = $dataMb
        HasCdm     = (Test-Path (Join-Path $data 'WidevineCdm'))
        Ini        = $ini
        IniOff     = $off
        CmdLine    = $cmdLine
        EdgeRunning = (Test-EdgeRunningIn $pkgRoot)
    } | ConvertTo-Json -Compress
}
function Move-RootProxy([string]$pkgRoot, [string]$programDir) {
    # 版本目录里的 msedge_proxy.exe 对功能没用（站点应用/PWA 快捷方式只认**包根**那份），
    # 上游每版又都会带一份 ⇒ 瘦身时顺手归位：包根缺就移过去，包根已有就删掉版本目录这份。
    # 幂等；只是瘦身的常规动作，失败也不阻断（可手工删）。
    if ([string]::IsNullOrWhiteSpace($programDir)) { return }
    $verProxy = Join-Path $programDir 'msedge_proxy.exe'
    if (-not (Test-Path -LiteralPath $verProxy)) { return }
    $rootProxy = Join-Path (Join-Path $pkgRoot 'Edge') 'msedge_proxy.exe'
    # 扁平包（程序直接在 Edge\ 根层、无版本号子目录）时两者是**同一个文件**：
    # 此时走下面的 else 分支会把它当"版本目录里的多余副本"删掉 —— 等于删掉包根唯一那份，
    # 且绕过 $protectedNames（本函数在 Get-SlimTargets 之前调用）。2026-12-02 假包实测复现。
    try {
        if ([System.IO.Path]::GetFullPath($verProxy) -ieq [System.IO.Path]::GetFullPath($rootProxy)) { return }
    } catch { }
    try {
        $sz = [math]::Round((Get-Item -LiteralPath $verProxy).Length / 1MB, 1)
        if (-not (Test-Path -LiteralPath $rootProxy)) {
            $dir = Split-Path $rootProxy -Parent
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Move-Item -LiteralPath $verProxy -Destination $rootProxy -Force -ErrorAction Stop
            Say ('msedge_proxy.exe 已移至包根（' + $sz + ' MB，版本目录内已移除）')
        } else {
            Remove-Item -LiteralPath $verProxy -Force -ErrorAction Stop
            Say ('已移除版本目录内的 msedge_proxy.exe（' + $sz + ' MB，包根已有副本）')
        }
    } catch {
        Say ('msedge_proxy.exe 归位失败（不影响其它功能）：' + $_.Exception.Message) 'Yellow'
    }
}

function Invoke-Slim([string]$prog, [string]$pkgRoot = '') {
    <#  返回 @{ FreedMB; FailCount; FailedItems } —— 失败文件名要能传到外层，
        否则 Do-SlimAll 会在"有文件没删掉"时照样报「改动已完成」（2026-12-02 评审指出）。
        空目录清理**不再**受 $files.Count 影响：旧实现在没有可删文件时提前 return，
        连"该清的空目录"也一并跳过（实测两种后果：要么隐藏文件被连带删、要么空目录清不掉）。 #>
    if ([string]::IsNullOrWhiteSpace($pkgRoot)) {
        $parent = Split-Path $prog -Parent
        $pkgRoot = if ((Split-Path $prog -Leaf) -eq 'Edge') { $parent } else { Split-Path $parent -Parent }
    }
    Move-RootProxy $pkgRoot $prog
    $files = @(Get-SlimTargets $prog)
    $freed = 0.0
    $failedItems = New-Object System.Collections.ArrayList

    if ($files.Count -eq 0) {
        Say '程序目录没有可删的文件（已瘦身过）。' 'Green'
    } else {
        $mb = [math]::Round((($files | Measure-Object Length -Sum).Sum / 1MB), 1)
        Say ''
        Say ('开始删除：' + $files.Count + ' 个文件 / ' + $mb + ' MB') 'Cyan'
        foreach ($f in $files) {
            try { $sz = $f.Length / 1MB; Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $freed += $sz }
            catch { [void]$failedItems.Add($f.FullName.Substring($prog.Length).TrimStart('\') + ' → ' + $_.Exception.Message) }
        }
    }

    # 空目录清理：判空必须带 -Force，否则只含隐藏文件的目录会被误判为空而连带删除（2026-12-02 实测复现）
    foreach ($d in $dirTargets) {
        $p = Join-Path $prog $d
        if (Test-Path -LiteralPath $p -PathType Container) {
            if (@(Get-ChildItem -LiteralPath $p -Recurse -File -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
    foreach ($g in $globTargets) {
        if ($g.Dir -eq '.') { continue }
        $dir = Join-Path $prog $g.Dir
        if ((Test-Path -LiteralPath $dir) -and @(Get-ChildItem -LiteralPath $dir -Recurse -File -Force -ErrorAction SilentlyContinue).Count -eq 0) {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    $freedR = [math]::Round($freed, 1)
    if ($failedItems.Count -gt 0) {
        Say ('已删除，释放约 ' + $freedR + ' MB；' + $failedItems.Count + ' 个文件删不掉（多半被占用）：') 'Yellow'
        foreach ($it in $failedItems) { Say ('  - ' + $it) 'Yellow' }
        Say '  完全退出 Edge 后重跑一次即可。' 'Yellow'
    } elseif ($files.Count -gt 0) {
        Say ('已删除，释放约 ' + $freedR + ' MB') 'Green'
    }
    return [pscustomobject]@{ FreedMB = $freedR; FailCount = $failedItems.Count; FailedItems = @($failedItems) }
}


# ---------- 主流程 ----------
if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Find-PackageRoot $PSScriptRoot }
if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Find-PackageRoot (Get-Location).Path }
$Root = [System.IO.Path]::GetFullPath($Root).TrimEnd('\')
if (-not (Test-Path -LiteralPath $Root)) { Say ('[错误] 根目录不存在：' + $Root) 'Red'; exit 1 }
# 备份目录优先放运行时目录（包根保持干净，不再生成 .backups）；无 EP_RUNTIME 时退回包内 .backups
$backupDir = if ($env:EP_RUNTIME) { Join-Path $env:EP_RUNTIME 'ini-backups' } else { Join-Path $Root '.backups' }   # 必须在 $Root 规范化之后求值

$prog = Resolve-ProgramDir $Root
$ini = Resolve-EdgeIni $Root

function Do-SlimAll([string]$pkgRoot, [string]$programDir, [string]$iniPath) {
    $n = Test-EdgeRunningIn $pkgRoot
    if ($n -gt 0) { Say ('[中止] 本包有 ' + $n + ' 个进程在跑，先完全退出 Edge。') 'Red'; return $false }
    $sr = Invoke-Slim $programDir $pkgRoot
    if ($iniPath) {
        # 三件事合成一次事务：一次读取 → 一次备份 → 一次落盘（旧实现连调三个函数，同秒三次备份互相覆盖）
        [void](Set-IniBulk $iniPath @{
            DisableComponentUpdate = $true
            # 多线程下载：Chromium 的 ParallelDownloading 只能走 --enable-features（没有对应注册表策略，
            # 且 SmartScreen 那类"下载检查"策略在个人电脑上无效），并入同一个 --enable-features 列表。
            EnableFeatures = @('ParallelDownloading')
            # 静态开关：跳过首次运行引导、关崩溃上报（dmp 从源头不产生，与清理清单里的 Crashpad 事后清互补）
            StaticFlags    = @('--no-first-run', '--disable-breakpad')
        })
    } else { Say '找不到 ini，跳过组件更新开关。' 'Yellow' }
    # 有文件删不掉时不能对外报成功 —— 否则面板会显示「改动已完成」（2026-12-02 评审指出）
    if ($sr.FailCount -gt 0) {
        Say ('[部分完成] ' + $sr.FailCount + ' 个文件被占用没删掉（已释放 ' + $sr.FreedMB + ' MB）；完全退出 Edge 后重跑即可。') 'Yellow'
        return $false
    }
    return $true
}

function Do-SlimOnly([string]$pkgRoot, [string]$programDir) {
    $n = Test-EdgeRunningIn $pkgRoot
    if ($n -gt 0) { Say ('[中止] 本包有 ' + $n + ' 个进程在跑，先完全退出 Edge。') 'Red'; return $false }
    $sr = Invoke-Slim $programDir $pkgRoot
    if ($sr.FailCount -gt 0) {
        Say ('[部分完成] ' + $sr.FailCount + ' 个文件被占用没删掉（已释放 ' + $sr.FreedMB + ' MB）；完全退出 Edge 后重跑即可。') 'Yellow'
        return $false
    }
    return $true
}

if ($Action) {
    $rc = 0
    switch ($Action) {
        'Status'  { Show-Status $Root $prog $ini }
        'StatusJson' { Show-StatusJson $Root $prog $ini }
        'SlimAll' { if (-not (Do-SlimAll $Root $prog $ini)) { $rc = 2 } }
        'SlimOnly'{ if (-not (Do-SlimOnly $Root $prog)) { $rc = 2 } }
        'IniOff'  { if ($ini) { if (-not (Set-ComponentUpdate $ini $true)) { $rc = 1 } } else { Say '找不到 ini' 'Red'; $rc = 1 } }
        'IniOn'      { if ($ini) { if (-not (Set-ComponentUpdate $ini $false)) { $rc = 1 } } else { Say '找不到 ini' 'Red'; $rc = 1 } }
    }
    if (-not $Quiet) { [void](Read-Host '按回车退出') }
    exit $rc
}

if (-not $Quiet) {
    Show-Status $Root $prog $ini        # 打开即显示当前状态
    Say ''
    Say '请选择：' 'Cyan'
    Say '  1) 全套瘦身 —— 删不用的文件 + 关闭组件更新（推荐）'
    Say '  2) 只删文件   —— 组件更新保持原样'
    Say '  3) 只关闭组件更新'
    Say '  4) 恢复组件更新（下次启动会重新下载组件）'
    Say '  5) 刷新状态（不做改动）'
    Say '  0) 退出'
    Say ''
    $sel = Read-Host '输入编号'
    $ok = $true
    $did = $true
    switch ($sel) {
        '1' { $ok = Do-SlimAll $Root $prog $ini }
        '2' { $ok = Do-SlimOnly $Root $prog }
        '3' { if ($ini) { $ok = Set-ComponentUpdate $ini $true } else { Say '找不到 ini' 'Red'; $ok = $false } }
        '4' { if ($ini) { $ok = Set-ComponentUpdate $ini $false } else { Say '找不到 ini' 'Red'; $ok = $false } }
        '5' { $did = $false }
        default { Say '已退出，未做修改。' 'DarkGray'; exit 0 }
    }
    Show-Status $Root $prog $ini        # 动作完成后回显最新状态
    Say ''
    if ($did) {
        if ($ok) { Say '（改动已完成。删文件/改 ini 后需要重新启动 Edge 才全部生效。）' 'DarkGray' }
        else     { Say '（本次没有完成：见上面的红字提示，Edge 完全退出后重跑本脚本。）' 'Red' }
    }
    [void](Read-Host '按回车退出')
}
exit 0

