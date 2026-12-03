# core\inbox.ps1 —— 「三合一」存储模式（便携 Edge 与系统 inbox 组件共用文件）
# 分层：core 层（零 UI 依赖），只被 EdgePanel.ps1 dot-source。
#
# 背景（2026-11-30 实测，Windows 11 26300）：
#   · 系统自带 C:\Windows\System32\Microsoft-Edge-WebView（257 文件 / 669 MiB），内容与同版本 Edge 构建逐字节相同；
#   · 那些文件属主是 TrustedInstaller，Administrators 只有 ReadAndExecute ⇒ **建不了硬链接**（管理员也报拒绝访问）；
#   · **单文件符号链接**只需 SeCreateSymbolicLinkPrivilege，管理员即可创建；
#   · 实测符号链接后 edge://sandbox 显示 RendererAppContainer=true，NtCreateSection 白名单按 WinSxS 真实路径放行 → 渲染正常。
#
# 关键：链接的**目标必须是承载该版本的 WinSxS 组件目录**（amd64_microsoft-edge-webview_..._<osver>_none_*），
#       不能指 System32\Microsoft-Edge-WebView —— 后者随 LCU 换新 inode，会让链接瞬间跟到新版本，
#       而浏览器真实文件还停在旧版 ⇒ 混版崩溃（2026-12-01 审查指出，已修）。
#
# 红线：建/删只做 unlink；**绝不 takeown / icacls /T / 改属性**（会顺着 MFT 记录污染系统组件）。

function Test-PanelAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
                [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Get-InboxRoot {
    if ($env:EP_INBOX_ROOT) { return $env:EP_INBOX_ROOT }
    return (Join-Path $env:SystemRoot 'System32\Microsoft-Edge-WebView')
}

function Get-RuntimeAppDir {
    <# 系统 WebView2 运行时根目录（二合一硬链接 / 三合一符号链接都落在这里）。
       EP_RUNTIME_APPDIR 仅供自测注入 —— 单元测试不可能真去写 Program Files。 #>
    if ($env:EP_RUNTIME_APPDIR) { return $env:EP_RUNTIME_APPDIR }
    return (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\EdgeWebView\Application')
}

function Get-InboxVersion {
    param([string]$InboxRoot)
    if (-not $InboxRoot) { $InboxRoot = Get-InboxRoot }
    if (-not (Test-Path -LiteralPath $InboxRoot)) { return '' }
    $m = @(Get-ChildItem -LiteralPath $InboxRoot -Filter '*.manifest' -File -ErrorAction SilentlyContinue)
    if ($m.Count -ne 1) { return '' }
    return $m[0].BaseName
}

function Resolve-InboxComponentDir {
    <# WinSxS 目录名里的版本是 OS 组件版本，不是 Edge 版本 ⇒ 按"目录里有没有 <ver>.manifest"来找 #>
    param([string]$Version, [string]$InboxRoot)
    if (-not $Version) { $Version = Get-InboxVersion -InboxRoot $InboxRoot }
    if (-not $Version) { return '' }
    $sxsRoot = if ($env:EP_SXS_ROOT) { $env:EP_SXS_ROOT } else { Join-Path $env:SystemRoot 'WinSxS' }
    $manifest = $Version + '.manifest'
    $dirs = @(Get-ChildItem -LiteralPath $sxsRoot -Directory -Filter 'amd64_microsoft-edge-webview_*' -ErrorAction SilentlyContinue |
              Sort-Object Name -Descending)
    foreach ($d in $dirs) {
        if (Test-Path -LiteralPath (Join-Path $d.FullName $manifest)) { return $d.FullName }
    }
    return ''
}

function Get-InboxInfo {
    <# 只读：返回 inbox 组件状态（含承载版本的 WinSxS 组件目录）。InboxRoot 可注入（测试用）。 #>
    param([string]$InboxRoot)
    if (-not $InboxRoot) { $InboxRoot = Get-InboxRoot }
    $r = [pscustomobject]@{
        exists = $false; version = ''; componentDir = ''
        fileCount = 0; sizeMiB = 0; complete = $false; reason = ''
    }
    if (-not (Test-Path -LiteralPath $InboxRoot)) { $r.reason = '本机 Windows 未内置 WebView2 组件，需 Win11 22H2 及以上（inbox 目录不存在）'; return $r }
    $r.exists  = $true
    $r.version = Get-InboxVersion -InboxRoot $InboxRoot
    if (-not $r.version) { $r.reason = '系统自带组件清单异常，可能系统文件损坏（inbox 里没有唯一的 <ver>.manifest）'; return $r }
    $r.componentDir = Resolve-InboxComponentDir -Version $r.version -InboxRoot $InboxRoot
    if (-not $r.componentDir) { $r.reason = '系统自带组件的实体目录缺失，可能已被系统清理（找不到承载该版本的 WinSxS 组件目录）'; return $r }

    $files = @(Get-ChildItem -LiteralPath $InboxRoot -Recurse -File -Force -ErrorAction SilentlyContinue)
    $r.fileCount = $files.Count
    $r.sizeMiB   = [math]::Round((($files | Measure-Object Length -Sum).Sum / 1MB), 1)

    # inbox 只有 WebView2 子集（257 文件），**不含 msedge.exe / version.dll / 大部分 locales**
    foreach ($rel in @('msedge.dll', 'msedgewebview2.exe', 'resources.pak', 'icudtl.dat',
                       'EBWebView\x64\EmbeddedBrowserWebView.dll')) {
        if (-not (Test-Path -LiteralPath (Join-Path $InboxRoot $rel))) {
            $r.reason = ('系统自带 WebView2 组件不完整，缺少 ' + $rel + '，建议让系统更新修复'); return $r
        }
    }
    # 组件目录里也得真有这些文件（建链源是它）
    foreach ($rel in @('msedge.dll', 'resources.pak')) {
        if (-not (Test-Path -LiteralPath (Join-Path $r.componentDir $rel))) {
            $r.reason = ('系统组件的实体目录不完整（WinSxS 组件目录缺少 ' + $rel + '）'); return $r
        }
    }
    $r.complete = $true
    return $r
}

function Get-StorageModeQuick {
    <#
      .SYNOPSIS
        轻量版模式判定（给界面每轮刷新用）：不递归遍历版本目录，只看几个标志。
      .DESCRIPTION
        Get-EdgeStorageMode 会递归枚举版本目录（500+ 文件）确认"有没有链接"，用在后台刷新里能接受，
        但界面每次重绘都跑就太贵。这里只看三个代表文件（msedge.dll / resources.pak / icudtl.dat，
        都在 29 文件清单里），判定顺序与全量版一致：
          · 任一文件是 SymbolicLink + 有 .inbox-link.json → inbox（三合一）
          · 任一文件是 SymbolicLink 但没有 marker         → unknown（链接来源不明）
          · 没有符号链接但有 HardLink                     → linked（二合一）
          · 全是普通文件                                 → independent
    #>
    param([Parameter(Mandatory)][string]$EdgeDir)
    $verDir = Resolve-VersionDir $EdgeDir -AllowIncomplete
    if (-not $verDir) { return 'unknown' }
    $hasMarker = Test-Path -LiteralPath (Join-Path $verDir '.inbox-link.json')
    $sawHard = $false
    $sawPlain = $false
    # 只看几个代表文件（都在 29 文件清单里），但判定顺序与全量版一致：
    # 符号链接存在才算三合一（marker 只是"链接来源已确认"的凭据），硬链接算二合一，其余算独立。
    foreach ($n in @('msedge.dll', 'resources.pak', 'icudtl.dat')) {
        $p = Join-Path $verDir $n
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $i = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
        if (-not $i) { continue }
        if ($i.LinkType -eq 'SymbolicLink') { return $(if ($hasMarker) { 'inbox' } else { 'unknown' }) }
        if ($i.LinkType -eq 'HardLink') { $sawHard = $true } else { $sawPlain = $true }
    }
    if ($sawHard) { return 'linked' }
    if ($sawPlain) { return 'independent' }
    return 'unknown'
}

function Get-StorageModeLabel([string]$Mode) {
    switch ($Mode) {
        'independent' { return '独立' }
        'linked'      { return '二合一' }
        'inbox'       { return '三合一' }
        default       { return '未知' }
    }
}

function Get-EdgeStorageMode {
    <# independent（只有自己的文件） / linked（部分文件是链接） / inbox（三合一） / unknown #>
    param([Parameter(Mandatory)][string]$EdgeDir)
    $verDir = Resolve-VersionDir $EdgeDir -AllowIncomplete
    if (-not $verDir) { return 'unknown' }
    $all = @(Get-ChildItem -LiteralPath $verDir -Recurse -File -Force -ErrorAction SilentlyContinue)
    if ($all.Count -eq 0) { return 'unknown' }
    # 三分支必须分开判：三合一是 SymbolicLink、二合一是 HardLink，混成一类会把二合一误判成独立。
    $symLinks = @($all | Where-Object { $_.LinkType -eq 'SymbolicLink' })
    $hardLinks = @($all | Where-Object { $_.LinkType -eq 'HardLink' })
    if ($symLinks.Count -gt 0) {
        # 有符号链接：带 marker 才是完整三合一；缺 marker 说明链接来源不明，按 unknown 处理
        # 不要当成 linked —— 那会让后续按二合一去处理一堆指向别处的软链
        if (Test-Path -LiteralPath (Join-Path $verDir '.inbox-link.json')) { return 'inbox' }
        return 'unknown'
    }
    if ($hardLinks.Count -gt 0) { return 'linked' }
    return 'independent'
}

function Read-InboxMarker {
    param([Parameter(Mandatory)][string]$VerDir)
    $p = Join-Path $VerDir '.inbox-link.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return (Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Write-InboxMarker {
    param([Parameter(Mandatory)][string]$VerDir, [string]$Version, [string]$ComponentDir, [int]$Linked = 0)
    $p = Join-Path $VerDir '.inbox-link.json'
    $obj = [pscustomobject]@{
        schemaVersion = 1
        mode          = 'inbox-symlink'
        inboxVersion  = $Version
        componentDir  = $ComponentDir
        linked        = $Linked
        linkedAt      = (Get-Date).ToString('o')
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($p, ($obj | ConvertTo-Json -Depth 6) + "`n", $utf8)
    return $p
}

function Set-InboxSymlinks {
    <#
      .SYNOPSIS
        把 $RelList 里的文件在 $DstRoot 下换成指向 $SrcRoot 的符号链接（安全版：先建临时名，成功后替换）。
      .DESCRIPTION
        逐个文件：建 `<name>.wv2tmp` 链接 → 原名改名为 `<name>.wv2bak` 留底 → 临时名改名为原名 →
        成功后删掉留底。中途失败（权限/杀软拦截）时把 `.wv2bak` 改回原名，**原文件保持完整真实文件**
        （2026-12-01 起：先把原名改名留底再替换，而不是先删再改名，失败路径也能真的还原）。
        只处理已存在的目标文件（不新建本不该有的文件）。绝不 takeown / icacls / 改属性。
      .OUTPUTS
        linked / skipped / failed / failedItems
    #>
    param(
        [Parameter(Mandatory)][string]$SrcRoot,
        [Parameter(Mandatory)][string]$DstRoot,
        [Parameter(Mandatory)][string[]]$RelList,
        [switch]$CreateMissing,   # 目标不存在时直接建链（运行时目录从零铺 29 个文件时用）
        [string]$Version,
        [switch]$WhatIf
    )
    $res = [pscustomobject]@{ linked = 0; skipped = 0; failed = 0; failedItems = @() }
    $fails = New-Object System.Collections.ArrayList
    foreach ($rel0 in $RelList) {
        $rel = $rel0.Replace('<ver>', $Version).Replace('{ver}', $Version)
        $src = Join-Path $SrcRoot $rel
        $dst = Join-Path $DstRoot $rel
        if (-not (Test-Path -LiteralPath $src)) { $res.skipped++; continue }
        $exists = Test-Path -LiteralPath $dst
        if (-not $exists -and -not $CreateMissing) { $res.skipped++; continue }
        if ($exists) {
            $cur = Get-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
            if ($cur -and $cur.LinkType -eq 'SymbolicLink') {
                $t0 = @($cur.Target) | Select-Object -First 1
                if ($t0 -and ($t0 -ieq $src)) { $res.skipped++; continue }   # 已指向同一目标
            }
        }
        if ($WhatIf) { $res.linked++; continue }
        $tmp = $dst + '.wv2tmp'
        $bak = $dst + '.wv2bak'
        $bakMade = $false
        try {
            $dirT = Split-Path -Parent $dst
            if ($dirT -and -not (Test-Path -LiteralPath $dirT)) { New-Item -ItemType Directory -Force -Path $dirT | Out-Null }
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction Stop }
            New-Item -ItemType SymbolicLink -Path $tmp -Target $src -ErrorAction Stop | Out-Null
            if ($exists) {
                # 原文件先改名留底，而不是直接删：删掉之后若改名/Move 失败，catch 里就只剩下
                # 「日志说原文件没变、事实上已经没了」。留底让失败路径真的能还原。
                if (Test-Path -LiteralPath $bak) { Remove-Item -LiteralPath $bak -Force -ErrorAction Stop }   # 上次中断的残留
                Rename-Item -LiteralPath $dst -NewName (Split-Path -Leaf $bak) -ErrorAction Stop
                $bakMade = $true
            }
            Move-Item -LiteralPath $tmp -Destination $dst -Force -ErrorAction Stop
            $res.linked++
            if ($bakMade) {
                Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue
                $bakMade = $false
            }
        } catch {
            $res.failed++
            [void]$fails.Add($rel + ' → ' + $_.Exception.Message)
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            $restored = $false
            if ($bakMade -and (Test-Path -LiteralPath $bak)) {
                try {
                    if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Force -ErrorAction Stop }
                    Move-Item -LiteralPath $bak -Destination $dst -Force -ErrorAction Stop
                    $restored = $true
                } catch {
                    Write-Log ('回滚失败，原文件暂存在 ' + $bak + '：' + $_.Exception.Message) 'err'
                }
            }
            if ($bakMade -and -not $restored) {
                Write-Log ('替换链接失败：' + $rel + '（原文件暂存在 ' + (Split-Path -Leaf $bak) + '）') 'warn'
            } else {
                Write-Log ('替换链接失败：' + $rel + '（原文件保持不变）') 'warn'
            }
        }
    }
    $res.failedItems = @($fails)
    return $res
}

function Test-EdgeInboxIntegrity {
    <# 只读自检：版本漂移 / 组件目录被清 / 链接失效 #>
    param([Parameter(Mandatory)][string]$EdgeDir)
    $res = [pscustomobject]@{ ok = $false; mode = ''; reason = ''; inboxVersion = ''; deployedVersion = '' }
    $verDir = Resolve-VersionDir $EdgeDir -AllowIncomplete
    if (-not $verDir) { $res.reason = '找不到版本目录'; return $res }
    $res.deployedVersion = Split-Path $verDir -Leaf
    $res.mode = Get-EdgeStorageMode -EdgeDir $EdgeDir
    if ($res.mode -ne 'inbox') { $res.reason = '当前不是三合一模式'; return $res }

    $marker = Read-InboxMarker -VerDir $verDir
    if (-not $marker) { $res.reason = '标记文件损坏或缺失'; return $res }

    $cur = Get-InboxVersion
    $res.inboxVersion = $cur
    if ($cur -and $marker.inboxVersion -ne $cur) {
        $res.reason = ('系统组件版本已变（部署 {0} → 当前 {1}），需要重新对齐' -f $marker.inboxVersion, $cur)
        return $res
    }
    if (-not (Test-Path -LiteralPath $marker.componentDir)) {
        $res.reason = 'WinSxS 组件目录已被清理，链接已断，需要重新对齐'
        return $res
    }
    $broken = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $verDir -Recurse -File -Force -ErrorAction SilentlyContinue |
                     Where-Object { $_.LinkType -eq 'SymbolicLink' })) {
        $t = @($f.Target) | Select-Object -First 1
        if (-not $t -or -not (Test-Path -LiteralPath $t)) { $broken += $f.Name }
    }
    if ($broken.Count) { $res.reason = ('{0} 个链接已失效，需要重新对齐' -f $broken.Count); return $res }
    $res.ok = $true
    return $res
}

function Invoke-EdgeInboxAlign {
    <#
      .SYNOPSIS
        把便携 Edge 版本目录里与 inbox 同名的文件换成指向 **WinSxS 组件目录**的符号链接（三合一）。
      .DESCRIPTION
        需要管理员；只做 unlink + symlink + 临时名替换，不 takeown / 不 icacls / 不改属性。
        包根的 msedge.exe / version.dll（Chrome++）保持真实文件，绝不动。
    #>
    param(
        [Parameter(Mandatory)][string]$EdgeDir
    )
    $res = [pscustomobject]@{ ok = $false; reason = ''; linked = 0; skipped = 0; failed = 0; version = '' }
    if (-not (Test-PanelAdmin)) { $res.reason = '需要管理员权限'; return $res }

    $info = Get-InboxInfo
    if (-not $info.complete) { $res.reason = ('系统组件不可用：' + $info.reason); return $res }

    $verDir = Resolve-VersionDir $EdgeDir -AllowIncomplete
    if (-not $verDir) { $res.reason = '找不到版本目录'; return $res }
    $ver = Split-Path $verDir -Leaf
    $res.version = $ver
    if ($ver -ne $info.version) {
        $res.reason = ('便携版本 {0} 与系统组件 {1} 不一致；三合一必须同版本，请先更新便携 Edge 到 {1}' -f $ver, $info.version)
        return $res
    }

    # 只换版本目录里的文件；rel 列表用目录里的真实相对路径（不含包根的 msedge.exe）
    $relList = @(Get-ChildItem -LiteralPath $verDir -Recurse -File -Force -ErrorAction SilentlyContinue |
                 ForEach-Object { $_.FullName.Substring($verDir.Length + 1) })
    $r = Set-InboxSymlinks -SrcRoot $info.componentDir -DstRoot $verDir -RelList $relList
    $res.linked = $r.linked; $res.skipped = $r.skipped; $res.failed = $r.failed
    Write-InboxMarker -VerDir $verDir -Version $ver -ComponentDir $info.componentDir -Linked $r.linked | Out-Null
    $res.ok = ($r.failed -eq 0)
    if (-not $res.ok) { $res.reason = ('{0} 个文件替换失败' -f $r.failed) }
    return $res
}

function Get-RuntimeRelList {
    <# WebView2 运行时的 28 个文件（与 webview2-lite 的 build\profiles\lite.json 保持一致；<ver> 为版本占位）
       2026-12-02：删 onnxruntime.dll —— 上游 Lite 作者已裁（AI 表单退化为规则识别），
       兄弟仓库 lite.json 已同步为 28 条；面板不跟会让 build.ps1 的清单一致性校验直接报错。 #>
    return @(
        '<ver>.manifest', 'd3dcompiler_47.dll', 'dual_engine_adapter_x64.dll', 'dxcompiler.dll',
        'EBWebView\x64\EmbeddedBrowserWebView.dll', 'EBWebView\x86\EmbeddedBrowserWebView.dll',
        'ffmpeg.dll', 'icudtl.dat', 'learning_tools.dll',
        'Locales\en-US.pak', 'Locales\zh-CN.pak', 'Locales\zh-TW.pak',
        'msedge.dll', 'msedge_100_percent.pak', 'msedge_200_percent.pak', 'msedge_elf.dll',
        'msedgewebview2.exe', 'mspdf.dll', 'oneauth.dll', 'prefs_enclave_x64.dll',
        'resources.pak', 'v8_context_snapshot.bin', 'vcruntime140.dll', 'vcruntime140_1.dll',
        'vk_swiftshader.dll', 'vk_swiftshader_icd.json', 'vulkan-1.dll', 'webview2_integration.dll'
    )
}

function Set-RuntimeRegistration {
    <#
      .SYNOPSIS
        把 WebView2 运行时注册到 Clients\{F3017226}（32 位视图，即 WOW6432Node）。需管理员。
      .DESCRIPTION
        WebView2Loader 只认注册表 pv 指向的版本目录 —— 面板侧部署/同步完若不同步写这里，
        新目录里的 29 个链接形同虚设，系统仍加载旧版本或报"未安装 WebView2"。
    #>
    param(
        [Parameter(Mandatory)][string]$Version,
        [string]$Location,
        [switch]$WhatIf
    )
    if (-not $Location) { $Location = Get-RuntimeAppDir }
    if (-not (Test-PanelAdmin) -and -not $WhatIf) { return $false }
    if ($WhatIf) { return $true }
    $client = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    $state  = 'SOFTWARE\Microsoft\EdgeUpdate\ClientState\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    try {
        # Registry32 视图已自动映射到 WOW6432Node，不能再手写前缀
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
                  [Microsoft.Win32.RegistryHive]::LocalMachine,
                  [Microsoft.Win32.RegistryView]::Registry32)
        try {
            $k = $base.CreateSubKey($client)
            try {
                $k.SetValue('pv', $Version, [Microsoft.Win32.RegistryValueKind]::String)
                $k.SetValue('location', $Location, [Microsoft.Win32.RegistryValueKind]::String)
                # name 只在缺失时写：这条记录可能是别的安装器写的（本机就是 webview2-lite 的
                # "Microsoft Edge WebView2 Runtime (Lite, unofficial)"），覆盖掉等于抹掉溯源信息。
                $oldName = ''
                try { $oldName = [string]$k.GetValue('name', '') } catch { $oldName = '' }
                if (-not $oldName) {
                    $k.SetValue('name', 'Microsoft Edge WebView2 Runtime', [Microsoft.Win32.RegistryValueKind]::String)
                } else {
                    Write-Log ('保留既有的 WebView2 注册名：' + $oldName) 'info' -Det
                }
            } finally { $k.Close() }
            $s = $base.CreateSubKey($state)
            try {
                $s.SetValue('pv', $Version, [Microsoft.Win32.RegistryValueKind]::String)
                $s.SetValue('EBWebView', (Join-Path $Location $Version), [Microsoft.Win32.RegistryValueKind]::String)
            } finally { $s.Close() }
        } finally { $base.Close() }
        return $true
    } catch {
        Write-Log ('写 WebView2 注册表失败：' + $_.Exception.Message) 'warn'
        return $false
    }
}

function Test-SameHardLinkTarget {
    <#
      .SYNOPSIS
        判断两个路径是不是**同一个 inode**（硬链接真的链到同一份数据）。
      .DESCRIPTION
        只看 `LinkType -eq 'HardLink'` 不够：切到「独立」后便携侧已换成新副本，
        运行时目录里那些旧硬链接仍指向老 inode —— 此时按 LinkType 跳过，
        等于"报成功但根本没链上"（2026-12-01 用户实测路径暴露）。
        `fsutil hardlink list` 输出是卷内相对路径（无盘符），所以按"去掉盘符"比较；单次约 60 ms，
        只在目标已存在为硬链接时调用（首次建链不触发）。
    #>
    param([Parameter(Mandatory)][string]$A, [Parameter(Mandatory)][string]$B)
    try {
        if (-not (Test-Path -LiteralPath $A)) { return $false }
        # 跨卷不可能是同一个 inode（fsutil 只列同卷内路径）：先短路，避免以后被别处复用时把
        # C:\foo 与 D:\foo 这类同名相对路径误判成同一份数据（2026-12-01 评审建议）。
        if ([System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($A)) -ine
            [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($B))) { return $false }
        $out = @(& fsutil.exe hardlink list $A 2>$null)
        if ($LASTEXITCODE -ne 0 -or $out.Count -eq 0) { return $false }
        $want = ([System.IO.Path]::GetFullPath($B)) -replace '^[A-Za-z]:', ''
        foreach ($line in $out) {
            $have = ([string]$line).Trim() -replace '^[A-Za-z]:', ''
            if ($have -and ($have -ieq $want)) { return $true }
        }
        return $false
    } catch { return $false }
}

function Invoke-RuntimeHardLinkSync {
    <#
      .SYNOPSIS
        二合一：把运行时版本目录的 29 个文件硬链接到便携 Edge 的同版本目录。
      .DESCRIPTION
        目标在 Program Files ⇒ **需要管理员**（写入受保护目录）。
        关键文件（msedgewebview2.exe / msedge.dll / msedge_elf.dll / icudtl.dat / resources.pak）缺源时
        **直接失败且不写 pv** —— 否则系统 WebView2 会指向缺文件的版本目录，DSH / Office / Teams 起不来。
      .OUTPUTS
        ok / reason / linked / skipped / failed / alreadyLinked / missingSource / locked / lockedItems / needsAdmin
    #>
    param(
        [Parameter(Mandatory)][string]$EdgeDir,
        [Parameter(Mandatory)][string]$Version,
        [string]$AppDir,
        [string[]]$ProfileRel,
        [switch]$WhatIf
    )
    $res = [pscustomobject]@{
        ok = $false; reason = ''; linked = 0; skipped = 0; failed = 0
        alreadyLinked = 0; missingSource = 0; locked = 0; lockedItems = @(); needsAdmin = $false; verDir = ''
        criticalMissing = @()
    }
    if (-not $AppDir) { $AppDir = Get-RuntimeAppDir }
    $srcDir = Join-Path $EdgeDir $Version
    $dstDir = Join-Path $AppDir $Version
    $res.verDir = $dstDir
    if (-not (Test-Path -LiteralPath $srcDir)) { $res.reason = '便携 Edge 版本目录不存在'; return $res }
    if (-not $ProfileRel -or @($ProfileRel).Count -eq 0) { $res.reason = '缺少运行时文件清单'; return $res }
    if (-not (Test-PanelAdmin) -and -not $WhatIf) { $res.reason = '需要管理员权限'; $res.needsAdmin = $true; return $res }
    # 跨卷校验下沉到 core：硬链接不能跨卷。只靠 UI 层拦截不够 —— 从别的入口进来会空跑 29 次失败。
    try {
        $srcRoot = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($srcDir))
        $dstRoot = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($dstDir))
        if ($srcRoot -and $dstRoot -and ($srcRoot -ne $dstRoot)) {
            $res.reason = ('硬链接要求同卷（便携包在 ' + $srcRoot + '，运行时在 ' + $dstRoot + '）'); return $res
        }
    } catch { }

    $criticalLeaf = @('msedgewebview2.exe', 'msedge.dll', 'msedge_elf.dll', 'icudtl.dat', 'resources.pak')
    $critical = New-Object System.Collections.ArrayList
    $locked = New-Object System.Collections.ArrayList
    foreach ($rel0 in $ProfileRel) {
        $rel = $rel0.Replace('<ver>', $Version).Replace('{ver}', $Version)
        $src = Join-Path $srcDir $rel
        $dst = Join-Path $dstDir $rel
        if (-not (Test-Path -LiteralPath $src)) {
            # 源缺失：目标已有同名**实体文件** → 视为已就绪（重复应用 / 之前建过），不算缺源。
            # 关键文件缺源时**绝不能写 pv**：注册表一旦指向缺文件的版本目录，系统 WebView2 就起不来
            # （DSH / Office / Teams 全挂）。2026-12-01 评审：瘦身后切二合一必须在这里挡住。
            $alreadyReal = $false
            if (Test-Path -LiteralPath $dst) {
                $di = Get-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
                if ($di -and -not $di.LinkType) { $alreadyReal = $true }
            }
            if ($alreadyReal) { $res.skipped++; $res.alreadyLinked++; continue }
            $res.skipped++; $res.missingSource++
            if ($criticalLeaf -contains (Split-Path $rel -Leaf)) { [void]$critical.Add($rel) }
            continue
        }
        if (Test-Path -LiteralPath $dst) {
            $i = Get-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
            # 只跳过**已经链到同一个源 inode** 的：符号链接（三合一留下的）要换成硬链接；
            # 「独立 → 二合一」时便携侧已换成新副本、运行时目录还是老 inode 的链接，也必须重建，
            # 否则会"报成功但没链上"（2026-12-01 由用户的 UAC 实测路径暴露）。
            if ($i -and $i.LinkType -eq 'HardLink' -and (Test-SameHardLinkTarget -A $dst -B $src)) {
                $res.skipped++; $res.alreadyLinked++; continue
            }
        }
        if ($WhatIf) { $res.linked++; continue }
        try {
            $d = Split-Path -Parent $dst
            if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
            if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Force -ErrorAction Stop }
            New-Item -ItemType HardLink -Path $dst -Target $src -ErrorAction Stop | Out-Null
            $res.linked++
        } catch {
            if (Test-Path -LiteralPath $dst) {
                # 替换失败但原文件仍在 → 保留原文件：它与便携侧同源、内容一致，功能上完全等价，
                # 只是这一个文件没参与共享。**不臆测原因**（文件被映射 / ACL / 杀软都可能），
                # 只把系统给的原始错误照抄进日志 —— 2026-12-01 我先把原因写死成"被 DSH 占用"，
                # 被用户当场证伪（那次 DSH 宿主是失败后 24 秒才启动的）。
                $res.skipped++; $res.locked++
                [void]$locked.Add($rel)
                Write-Log ('文件无法替换，保留原文件（不影响使用）：' + $rel + ' → ' + $_.Exception.Message) 'warn'
            } else {
                $res.failed++
                Write-Log ('硬链接失败：' + $rel + ' → ' + $_.Exception.Message) 'warn'
            }
        }
    }
    $res.criticalMissing = @($critical)
    $res.lockedItems = @($locked)
    # 语义底线（2026-12-01 评审）：msedge.dll 占约 75% 体积，而 Get-EdgeStorageMode 正是看它判当前模式 ——
    # 它没链上就会出现"刚报『存储模式已切到：二合一』，3 秒后状态刷新又变回『独立』"的自相矛盾。
    # 另外"一个都没链上"也直接判失败（否则等于什么都没做却报成功）。
    $dllLocked = @($locked | Where-Object { (Split-Path $_ -Leaf) -eq 'msedge.dll' })
    if (@($dllLocked).Count -gt 0 -or ($res.linked -eq 0 -and $res.alreadyLinked -eq 0 -and $res.locked -gt 0)) {
        $res.ok = $false
        $res.reason = $(if (@($dllLocked).Count -gt 0) {
            '核心文件 msedge.dll 被占用、无法共享：请先关闭正在使用 WebView2 的应用（含本面板上级宿主），再切「二合一」'
        } else {
            '目标全部被占用、一个文件都没能共享：请先关闭正在使用 WebView2 的应用，再切「二合一」'
        })
        Write-Log $res.reason 'err'
        return $res
    }
    if (@($critical).Count -gt 0) {
        # 关键文件缺源 → 直接失败，且**不写 pv**：系统 WebView2 保持指向原版本
        $res.reason = ('便携包缺少运行时关键文件（' + (@($critical) -join '、') +
                       '），已放弃：请先点「更新并瘦身」补全后再切二合一（系统 WebView2 注册未改动）')
        Write-Log $res.reason 'err'
        return $res
    }
    $regOk = $true
    if (-not $WhatIf -and $res.failed -eq 0) {
        # 不能 [void] 掉：注册表写失败时系统仍认旧版本，前端报成功会骗人
        $regOk = [bool](Set-RuntimeRegistration -Version $Version -Location $AppDir)
    }
    $res.ok = ($res.failed -eq 0 -and $regOk)
    if (-not $res.ok) {
        $res.reason = $(if (-not $regOk) { '运行时注册表写入失败（系统 WebView2 仍指向旧版本）' } else { ('{0} 个文件失败' -f $res.failed) })
    }
    return $res
}

function Invoke-RuntimeInboxAlign {
    <# 三合一：把运行时版本目录的 29 个文件做成指向 WinSxS 组件目录的符号链接（需管理员；0 字节新增） #>
    param(
        [Parameter(Mandatory)][string]$Version,
        [string]$AppDir,
        [string[]]$ProfileRel,
        [switch]$WhatIf
    )
    $res = [pscustomobject]@{ ok = $false; reason = ''; linked = 0; skipped = 0; failed = 0; needsAdmin = $false; verDir = '' }
    if (-not $AppDir) { $AppDir = Get-RuntimeAppDir }
    $dstDir = Join-Path $AppDir $Version
    $res.verDir = $dstDir
    if (-not (Test-PanelAdmin) -and -not $WhatIf) { $res.reason = '需要管理员权限'; $res.needsAdmin = $true; return $res }
    if (-not $ProfileRel -or @($ProfileRel).Count -eq 0) { $res.reason = '缺少运行时文件清单'; return $res }

    $info = Get-InboxInfo
    if (-not $info.complete) { $res.reason = ('系统组件不可用：' + $info.reason); return $res }
    if ($info.version -ne $Version) {
        $res.reason = ('运行时版本 {0} 与系统组件 {1} 不一致' -f $Version, $info.version); return $res
    }

    # 运行时目录通常还不存在 → -CreateMissing 直接建链（不再写 0 字节占位，-WhatIf 计数也准）
    $r = Set-InboxSymlinks -SrcRoot $info.componentDir -DstRoot $dstDir -RelList $ProfileRel -Version $Version -CreateMissing -WhatIf:$WhatIf
    $res.linked = $r.linked; $res.skipped = $r.skipped; $res.failed = $r.failed
    $regOk = $true   # 未走注册表分支（-WhatIf / 有文件失败）时保持'无需注册'语义
    if (-not $WhatIf) {
        Write-InboxMarker -VerDir $dstDir -Version $Version -ComponentDir $info.componentDir -Linked $r.linked | Out-Null
        if ($r.failed -eq 0) {
            $regOk = [bool](Set-RuntimeRegistration -Version $Version -Location $AppDir)
        }
    }
    $res.ok = ($r.failed -eq 0 -and $regOk)
    if (-not $res.ok) {
        $res.reason = $(if (-not $regOk) { '运行时注册表写入失败（系统 WebView2 仍指向旧版本）' } else { ('{0} 个文件失败' -f $r.failed) })
    }
    return $res
}

function Get-GitHubRateLimitHint {
    <#
      .SYNOPSIS
        把 403/429 的响应头翻译成用户能照做的提示（区分两种限流，别把 secondary 说成配额用完）。
      .DESCRIPTION
        GitHub 的 403/429 有两种来源，等待时间藏在不同的头里：
          · primary   —— 匿名配额（每小时 60 次 / 按 IP）真的用完：X-RateLimit-Remaining = 0，重置时刻在 X-RateLimit-Reset。
          · secondary —— 短时突发限流：Remaining 往往还 > 0，真正的等待秒数在 Retry-After（秒数或 HTTP 日期）。
        原实现只读 X-RateLimit-*，secondary 场景下会提示「剩余 47，约 14:05 重置」，
        既指错了等待时长，也让用户以为配额用光了。这里优先读 Retry-After。
    #>
    param([Parameter(Mandatory)]$Response)
    $remain = ''
    $resetAt = ''
    $retryAfter = ''
    try { $remain = [string]($Response.Headers.GetValues('X-RateLimit-Remaining') | Select-Object -First 1) } catch { $remain = '' }
    try {
        $rU = $Response.Headers.GetValues('X-RateLimit-Reset') | Select-Object -First 1
        if ($rU) { $resetAt = [DateTimeOffset]::FromUnixTimeSeconds([long]$rU).LocalDateTime.ToString('HH:mm') }
    } catch { $resetAt = '' }
    try {
        $ra = [string]($Response.Headers.GetValues('Retry-After') | Select-Object -First 1)
        $sec = 0
        if ($ra -and [int]::TryParse($ra, [ref]$sec)) {
            $retryAfter = ('约 ' + $sec + ' 秒后')
        } elseif ($ra) {
            $dt = [datetime]::MinValue
            if ([datetime]::TryParse($ra, [ref]$dt)) {
                $wait = [int][math]::Max(0, ($dt - [datetime]::Now).TotalSeconds)
                $retryAfter = ('约 ' + $wait + ' 秒后（' + $dt.ToString('HH:mm:ss') + '）')
            }
        }
    } catch { $retryAfter = '' }

    $remainNum = -1
    if ($remain) { try { $remainNum = [int]$remain } catch { $remainNum = -1 } }
    $tail = '可稍后重试，或改用二合一/独立模式'
    if ($remainNum -eq 0) {
        return ('GitHub API 限流（匿名每小时 60 次已用完；剩余 0，约 ' + $(if ($resetAt) { $resetAt } else { '1 小时内' }) + ' 重置' +
                $(if ($retryAfter) { '，' + $retryAfter + '可再试' } else { '' }) + '）。' + $tail)
    }
    if ($retryAfter) {
        return ('GitHub API 临时限流（secondary：短时请求过多，不是匿名配额用完；剩余 ' +
                $(if ($remain) { $remain } else { '未知' }) + '，' + $retryAfter + '可再试）。' + $tail)
    }
    return ('GitHub API 限流（剩余 ' + $(if ($remain) { $remain } else { '未知' }) + '，约 ' +
            $(if ($resetAt) { $resetAt } else { '稍后' }) + ' 重置）。' + $tail)
}

function Resolve-EdgePackageByVersion {
    <#
      .SYNOPSIS
        按「指定版本」去上游找便携包直链（三合一必须与 inbox 同版本，不能取最新 Stable）。
      .OUTPUTS
        ok / version / url / asset / reason
    #>
    param([Parameter(Mandatory)][string]$Version, [int]$MaxPages = 8)
    $res = [pscustomobject]@{ ok = $false; version = $Version; url = ''; asset = ''; reason = '' }
    $repo = 'bibicadotnet/edge-portable-chrome-next-mini'
    try {
        Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    } catch { }
    $hc = New-Object System.Net.Http.HttpClient
    $hc.Timeout = [TimeSpan]::FromSeconds(15)
    # GitHub REST API 强制要求 User-Agent，缺了直接 403（2026-12-01 审查指出）
    try { $hc.DefaultRequestHeaders.UserAgent.ParseAdd('edge-panel/1.0 (+portable)') } catch { }
    try {
        for ($page = 1; $page -le $MaxPages; $page++) {
            $api = 'https://api.github.com/repos/' + $repo + '/releases?per_page=100&page=' + $page
            # 用 GetAsync 而不是 GetStringAsync：403 时 GetStringAsync 直接抛异常，拿不到响应头，
            # 就没法告诉用户「是限流、剩几次、几点重置」。未认证匿名请求只有 60 次/小时（按 IP）。
            $resp = $null
            try {
                $resp = $hc.GetAsync($api).GetAwaiter().GetResult()
                if (-not $resp.IsSuccessStatusCode) {
                    $code = [int]$resp.StatusCode
                    if ($code -eq 403 -or $code -eq 429) {
                        $res.reason = Get-GitHubRateLimitHint -Response $resp
                    } else {
                        $res.reason = ('查询上游失败：HTTP ' + $code + ' ' + $resp.ReasonPhrase)
                    }
                    return $res
                }
                $json = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                $rels = $json | ConvertFrom-Json
            } catch {
                $res.reason = '查询上游失败：' + $_.Exception.GetBaseException().Message
                return $res
            } finally {
                if ($resp) { try { $resp.Dispose() } catch { } }
            }
            if (-not $rels -or @($rels).Count -eq 0) { break }
            foreach ($r in $rels) {
                foreach ($a in $r.assets) {
                    if ($a.name -like ('*' + $Version + '*.zip')) {
                        $res.ok = $true
                        $res.asset = [string]$a.name
                        $res.url = [string]$a.browser_download_url
                        return $res
                    }
                }
            }
            if (@($rels).Count -lt 100) { break }
        }
        $res.reason = ('上游最近 {0} 页里没有 {1} 的包' -f $MaxPages, $Version)
    } finally {
        try { $hc.Dispose() } catch { }
    }
    return $res
}

function Get-RuntimeRegisteredVersion {
    <# 读系统 WebView2 在 Clients\{F3017226} 里登记的版本（32 位视图）。
       删除旧运行时目录之前必须拿它复核：注册表被策略/杀软静默拦下时「写成功」是假象，
       这时删掉旧目录会让系统 WebView2 直接没有可用运行时。
       EP_RUNTIME_PV 仅供单元测试注入（否则读真注册表）；用 $null -ne 判定，空串也是合法注入值。 #>
    if ($null -ne $env:EP_RUNTIME_PV) { return [string]$env:EP_RUNTIME_PV }
    $client = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    try {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
                  [Microsoft.Win32.RegistryHive]::LocalMachine,
                  [Microsoft.Win32.RegistryView]::Registry32)
        try {
            $k = $base.OpenSubKey($client)
            if (-not $k) { return '' }
            try { return [string]$k.GetValue('pv', '') } finally { $k.Close() }
        } finally { $base.Close() }
    } catch {
        Write-Log ('读取 WebView2 注册版本失败：' + $_.Exception.Message) 'warn'
        return ''
    }
}

function Test-StorageModeNeedsAdmin {
    <# 这个模式切换要不要写系统 WebView2 目录（=要不要提权）。
       独立模式通常只动便携侧，但系统侧若还留着三合一的符号链接目录，切独立也要写 Program Files。 #>
    param([Parameter(Mandatory)][string]$Mode, [string]$Version, [string]$AppDir)
    if ($Mode -eq 'linked' -or $Mode -eq 'inbox') { return $true }
    if ($Mode -eq 'independent') {
        if (-not $Version) { return $false }
        if (-not $AppDir) { $AppDir = Get-RuntimeAppDir }
        return (Test-Path -LiteralPath (Join-Path (Join-Path $AppDir $Version) '.inbox-link.json'))
    }
    return $false
}

function Get-RuntimeVersionDirs {
    <# 列出系统 WebView2 运行时目录下的各版本子目录：体积、文件数、是否本面板建的三合一链接目录 #>
    param([string]$AppDir)
    if (-not $AppDir) { $AppDir = Get-RuntimeAppDir }
    if (-not (Test-Path -LiteralPath $AppDir)) { return @() }
    $out = New-Object System.Collections.ArrayList
    foreach ($d in @(Get-ChildItem -LiteralPath $AppDir -Directory -ErrorAction SilentlyContinue |
                     Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' })) {
        $files = @(Get-ChildItem -LiteralPath $d.FullName -Recurse -File -Force -ErrorAction SilentlyContinue)
        $mb = 0.0
        if ($files.Count -gt 0) { $mb = [math]::Round((($files | Measure-Object Length -Sum).Sum / 1MB), 1) }
        [void]$out.Add([pscustomobject]@{
            Name      = $d.Name
            Path      = $d.FullName
            SizeMB    = $mb
            FileCount = $files.Count
            Linked    = (Test-Path -LiteralPath (Join-Path $d.FullName '.inbox-link.json'))
        })
    }
    return @($out | Sort-Object { [version]$_.Name })
}

function Get-WebView2Hosts {
    <# 正在使用系统 WebView2 的宿主程序名（msedgewebview2.exe 的父进程）：
       清理运行时目录前要提示用户"先关掉谁"，而不是替他强杀。 #>
    try {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name='msedgewebview2.exe'" -ErrorAction SilentlyContinue)
    } catch {
        Write-Log ('枚举 WebView2 进程失败：' + $_.Exception.Message) 'warn'
        return @()
    }
    if ($procs.Count -eq 0) { return @() }
    $names = New-Object System.Collections.ArrayList
    $parentNames = @{}
    foreach ($pr in $procs) {
        $ppid = [int]$pr.ParentProcessId
        if ($ppid -le 0 -or $parentNames.ContainsKey($ppid)) { continue }
        $nm = ''
        try {
            $pp = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $ppid) -ErrorAction Stop
            if ($pp) { $nm = [string]$pp.Name }
        } catch {
            Write-Log ('读取宿主进程名失败（PID ' + $ppid + '）：' + $_.Exception.Message) 'warn'
        }
        $parentNames[$ppid] = $(if ($nm) { $nm } else { '未知宿主' })
    }
    foreach ($pr in $procs) {
        $nm = $parentNames[[int]$pr.ParentProcessId]
        if (-not $nm) { $nm = '未知宿主' }
        if (-not ($names -contains $nm)) { [void]$names.Add($nm) }
    }
    return @($names | Sort-Object)
}

function Remove-OldRuntimeVersions {
    <#
      .SYNOPSIS
        三合一「先建后删」里的那一步「删」：保留 KeepVersion，其余版本目录整目录删除。
      .DESCRIPTION
        只有在新目录已经建好、注册表 pv 已指向它之后才该调用 —— 删旧版是真正腾出约 500 MB 的动作，
        顺序反了会把唯一可用的运行时删掉。删不掉（文件被占用）不抛异常，返回明细由调用方提示。
    #>
    param([string]$AppDir, [Parameter(Mandatory)][string]$KeepVersion, [switch]$WhatIf)
    $res = [pscustomobject]@{ ok = $false; removed = 0; freedMB = 0.0; failed = @(); reason = '' }
    if (-not $AppDir) { $AppDir = Get-RuntimeAppDir }
    if (-not (Test-PanelAdmin) -and -not $WhatIf) { $res.reason = '需要管理员权限（系统 WebView2 目录在 Program Files 下）'; return $res }
    # 删之前**读回**注册表：pv 必须已经指向要保留的版本。写注册表被静默拦下时，
    # 「建链成功、删旧版」会直接把机器变成没有 WebView2（2026-12-01 评审要求加这道闸）。
    $pv = ([string](Get-RuntimeRegisteredVersion)).Trim()
    if (-not $pv) {
        # 调用方是"刚写完 pv 才走到这里"的：刚写完却读回空，只能是写入没生效，
        # 不能当成"本机没装过 Evergreen"放行（评审 2026-12-01 指出）。
        $res.reason = '注册表里读不到 WebView2 版本（刚写完 pv 却是空值 → 写入没生效？），已拒绝删除旧版本目录'
        Write-Log $res.reason 'err'
        return $res
    }
    if ($pv -ne $KeepVersion) {
        $res.reason = ('注册表 pv 仍指向 ' + $pv + '（不是要保留的 ' + $KeepVersion + '），已拒绝删除旧版本目录')
        Write-Log $res.reason 'err'
        return $res
    }
    # 登记表里的 location 必须落在我们管辖的目录下：第三方安装器（如 Lite 版）可能把运行时装到别处，
    # 盲删会破坏别人的安装（2026-12-02 评审要求）。location 为空时只告警放行 —— 不能因噎废食。
    $regLoc = (Get-RuntimeRegisteredLocation)
    if ($regLoc) {
        $normLoc = $regLoc.TrimEnd('\')
        $normApp = ([System.IO.Path]::GetFullPath($AppDir)).TrimEnd('\')
        if (($normLoc -ine $normApp) -and (-not $normLoc.StartsWith($normApp + '\', [System.StringComparison]::OrdinalIgnoreCase))) {
            $res.reason = ('注册表 location 指向 ' + $regLoc + '，不在 ' + $normApp + ' 下，已拒绝删除（该运行时可能由第三方安装器安装）')
            Write-Log $res.reason 'err'
            return $res
        }
    } else {
        Write-Log '登记表里没有 location，跳过安装目录归属校验' 'warn'
    }
    $targets = @(Get-RuntimeVersionDirs -AppDir $AppDir | Where-Object { $_.Name -ne $KeepVersion })
    if ($targets.Count -eq 0) { $res.ok = $true; $res.reason = '没有其它版本目录，无需清理'; return $res }
    $fails = New-Object System.Collections.ArrayList
    foreach ($t in $targets) {
        if ($WhatIf) { $res.removed++; $res.freedMB += $t.SizeMB; continue }
        try {
            Remove-Item -LiteralPath $t.Path -Recurse -Force -ErrorAction Stop
            $res.removed++
            $res.freedMB += $t.SizeMB
            Write-Log ('已删除旧运行时版本目录：' + $t.Name + '（约 ' + $t.SizeMB + ' MB）') 'ok'
        } catch {
            [void]$fails.Add($t.Name + '：' + $_.Exception.Message)
            Write-Log ('旧运行时目录删不掉（可能仍被占用）：' + $t.Name + ' → ' + $_.Exception.Message) 'warn'
        }
    }
    $res.freedMB = [math]::Round($res.freedMB, 1)
    $res.failed = @($fails)
    $res.ok = (@($fails).Count -eq 0)
    if (-not $res.ok) { $res.reason = '有目录被占用：先关掉用 WebView2 的程序（或重启）再清理' }
    return $res
}

function Get-RuntimeRegisteredLocation {
    <# 读 Clients\{F3017226} 的 location（32 位视图）。EP_RUNTIME_LOCATION 仅供单元测试注入。 #>
    if ($null -ne $env:EP_RUNTIME_LOCATION) { return [string]$env:EP_RUNTIME_LOCATION }
    $client = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    try {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
                  [Microsoft.Win32.RegistryHive]::LocalMachine,
                  [Microsoft.Win32.RegistryView]::Registry32)
        try {
            $k = $base.OpenSubKey($client)
            if (-not $k) { return '' }
            try { return [string]$k.GetValue('location', '') } finally { $k.Close() }
        } finally { $base.Close() }
    } catch { return '' }
}

function Get-EdgeUpdateResiduals {
    <#
      .SYNOPSIS
        只读排查：列出可能让「防重装」失效、或留下残渣的登记项。**绝不修改任何东西**。
      .DESCRIPTION
        2026-12-02 从 Lite 版安装包的注册表 hive 里学到的三类登记点：
          ① Clients\{...}\Commands\on-finish-install|on-os-upgrade —— EdgeUpdate 自己的"自动修复/重装"入口，
             这是只禁任务与服务时挡不住的隐蔽渠道；
          ② Active Setup\Installed Components\{9459C573-…} —— 每次用户登录跑一次 setup.exe 的用户级桩；
          ③ Uninstall\… 登记项 —— 安装器留下的卸载入口，目录已删时会变成残渣。
        正常装过 Microsoft Edge 的机器大多带 ②，所以调用方**只记日志、不弹窗**（避免制造误报焦虑）。
      .OUTPUTS
        数组，每项 @{ Kind; Detail }
    #>
    $out = New-Object System.Collections.ArrayList
    # ① Commands 钩子（两个视图都扫：EdgeUpdate 是 32 位进程，但 64 位机可能只写了一侧）
    foreach ($view in @([Microsoft.Win32.RegistryView]::Registry32, [Microsoft.Win32.RegistryView]::Registry64)) {
        try {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
            try {
                $ck = $base.OpenSubKey('SOFTWARE\Microsoft\EdgeUpdate\Clients')
                if ($ck) {
                    try {
                        foreach ($g in @($ck.GetSubKeyNames())) {
                            $gk = $ck.OpenSubKey($g + '\Commands')
                            if (-not $gk) { continue }
                            try {
                                foreach ($cn in @($gk.GetSubKeyNames())) {
                                    [void]$out.Add([pscustomobject]@{ Kind = 'Commands'; Detail = ($g + ' → ' + $cn) })
                                }
                            } finally { $gk.Close() }
                        }
                    } finally { $ck.Close() }
                }
            } finally { $base.Close() }
        } catch { }
    }
    # ② Active Setup 用户级桩（Edge 的安装器会在登录时跑 --configure-user-settings）
    try {
        $as = 'SOFTWARE\Microsoft\Active Setup\Installed Components\{9459C573-B17A-45AE-9F64-1857B5D58CEE}'
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        try {
            $k = $base.OpenSubKey($as)
            if ($k) {
                try {
                    $stub = [string]$k.GetValue('StubPath', '')
                    $miss = $false
                    if ($stub -match '^\s*"([^"]+)"') { $exe = $Matches[1] } elseif ($stub) { $exe = ($stub -split '\s+')[0] } else { $exe = '' }
                    if ($exe -and -not (Test-Path -LiteralPath $exe)) { $miss = $true }
                    [void]$out.Add([pscustomobject]@{
                        Kind   = 'ActiveSetup'
                        Detail = $(if ($miss) { 'StubPath 指向已不存在的程序（登录时会尝试修复 Edge）：' + $exe } else { '存在用户级登录桩：' + $stub })
                    })
                } finally { $k.Close() }
            }
        } finally { $base.Close() }
    } catch { }
    # ③ 卸载登记项
    foreach ($u in @(
        'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge',
        'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft EdgeWebView',
        'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft EdgeWebView2 Runtime'
    )) {
        try {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
            try {
                $k = $base.OpenSubKey($u)
                if (-not $k) { continue }
                try {
                    $dn = [string]$k.GetValue('DisplayName', '')
                    $dv = [string]$k.GetValue('DisplayVersion', '')
                    $us = [string]$k.GetValue('UninstallString', '')
                    [void]$out.Add([pscustomobject]@{ Kind = 'Uninstall'; Detail = ($dn + ' ' + $dv + $(if ($us) { '（' + $us + '）' } else { '' })) })
                } finally { $k.Close() }
            } finally { $base.Close() }
        } catch { }
    }
    return @($out)
}

function Set-EdgeUpdateBlocked {
    <#
      .SYNOPSIS
        「防重装」：阻止 EdgeUpdate 把完整版 WebView2 又装回来 / 自动升级掉我们共享的运行时。
      .DESCRIPTION
        三层，由软到硬，**全部可逆**（2026-12-02 起）：

        L1 官方政策层（主力）—— 只写**应用级**两个值：
             HKLM\SOFTWARE\Policies\Microsoft\EdgeUpdate
               Update{F3017226-…} = 0
               Install{F3017226-…} = 0
           **刻意不写** `UpdateDefault` 与 `AutoUpdateCheckPeriodMinutes`：按微软 Edge Update 策略文档，
           这两个是**全局总开关**（AutoUpdateCheckPeriodMinutes 作用于 Edge Update 本身而非单个应用），
           写下去会连系统 Edge `{56EB18F8}` 一起停更 —— 与"只停 WebView2"的目标自相矛盾。
           写前对已存在的政策键做 `reg export` 备份；写完逐个读回校验。

        L2 调度层（兜底）—— 禁用 MicrosoftEdgeUpdateTask* 计划任务、edgeupdate/edgeupdatem 服务。
        L3 只读排查 —— Commands 钩子 / Active Setup 桩 / Uninstall 登记项，**只记日志不改**。

        -Global（强效模式，**必须显式开启、默认关**）：额外写全局两个值
              UpdateDefault = 0
              AutoUpdateCheckPeriodMinutes = 0
          作用：连 EdgeUpdate 自身的周期检查一起休眠，并堵死"未来新增组件被顺带装回来"。
          代价：**系统自带 Edge 也不再自动更新**（含安全更新）。只给"只用便携 Edge"的机器用。
          为什么要提供它：L2 的任务/服务会被 Edge 自身升级重建（用户直觉对），而 L1 政策层是
          管理员领地、EdgeUpdate 只读不写 —— 两层强度不同，所以做成显式开关而不是默认行为。

        -Restore：**只删写入记录里记过的值**（绝不整键删除，本机可能原本就有别人配的政策），
                  不动同键下的其它值，也不动任务与服务（恢复后微软官方更新自然恢复）。
        需要管理员；-WhatIf 只列出计划、不写任何东西。
      .OUTPUTS
        ok / reason / tasks / services / policy / backup / restored / residuals / global
    #>
    param([switch]$WhatIf, [switch]$Restore, [switch]$Global)
    $res = [pscustomobject]@{
        ok = $false; reason = ''; tasks = @(); services = @()
        policy = @(); backup = ''; restored = @(); residuals = @(); global = [bool]$Global
    }
    if (-not (Test-PanelAdmin) -and -not $WhatIf) { $res.reason = '需要管理员权限'; return $res }

    # ── L1 官方政策层 ──
    $policyPath = 'SOFTWARE\Policies\Microsoft\EdgeUpdate'
    $policyNames = @(
        'Update{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
        'Install{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    )
    if ($Global) {
        # 强效模式：连 EdgeUpdate 自身的周期检查一起停（会连带系统 Edge 停更，所以必须显式开启）
        $policyNames += @('UpdateDefault', 'AutoUpdateCheckPeriodMinutes')
    }
    $doneP = New-Object System.Collections.ArrayList
    $applied = New-Object System.Collections.ArrayList   # 本次真正生效的值（用于展示，不等于要记账）
    if ($Restore) {
        # 只删**本面板自己写过**的值：从写入记录里取名单。没有记录就一律不动 ——
        # 本机可能本来就有别人（或早期手工）配的政策，整键/整值盲删会误伤（2026-12-02 评审）。
        $recPath = ''
        try { $recPath = Join-Path (Get-RuntimeCacheDir) 'edgeupdate-policy-written.json' } catch { }
        $recorded = @()
        if ($recPath -and (Test-Path -LiteralPath $recPath)) {
            try {
                $rec = Get-Content -LiteralPath $recPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $recorded = @($rec.names) | Where-Object { $_ }
            } catch { $recorded = @() }
        }
        if (@($recorded).Count -eq 0) {
            Write-Log '政策层：没有找到本面板的写入记录，为避免误删他人配置已跳过（任务/服务不受影响）' 'warn'
            $res.reason = '没有本面板的写入记录'
            $res.ok = $true
            return $res
        }
        foreach ($view in @([Microsoft.Win32.RegistryView]::Registry32, [Microsoft.Win32.RegistryView]::Registry64)) {
            try {
                # -WhatIf 只读打开：无管理员权限时也能给出"会删哪些"的结论
                $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
                try {
                    $k = $base.OpenSubKey($policyPath, (-not $WhatIf))
                    if ($k) {
                        try {
                            foreach ($n in $recorded) {
                                if ($null -eq $k.GetValue($n, $null)) { continue }
                                [void]$doneP.Add($n)
                                if ($WhatIf) { continue }
                                $k.DeleteValue($n, $false)
                                Write-Log ('已移除面板写的政策值：' + $n) 'ok'
                            }
                        } finally { $k.Close() }
                    }
                } finally { $base.Close() }
            } catch { Write-Log ('移除政策值失败：' + $_.Exception.Message) 'warn' }
        }
        $res.restored = @($doneP | Sort-Object -Unique)
        $res.ok = $true
        if (-not $WhatIf) {
            # 记录用掉即删：下次恢复不会去动别人后来写的值
            if ($recPath) { Remove-Item -LiteralPath $recPath -Force -ErrorAction SilentlyContinue }
        }
        if (@($res.restored).Count -eq 0) { Write-Log '政策层：记录里的值当前都不存在（可能已被移除）' 'warn' }
        return $res
    }
    if ($WhatIf) {
        foreach ($n in $policyNames) { [void]$doneP.Add($n) }
        $res.policy = @($doneP)
        $res.ok = $true
        $res.residuals = @(Get-EdgeUpdateResiduals)
        return $res
    }
    # 备份：只有该键已存在才需要（否则恢复=删值即可）
    try {
        $exists = $false
        $b32 = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        try { $exists = ($null -ne $b32.OpenSubKey($policyPath)) } finally { $b32.Close() }
        if ($exists) {
            $bkDir = Get-RuntimeCacheDir
            if ($bkDir -and -not (Test-Path -LiteralPath $bkDir)) { New-Item -ItemType Directory -Force -Path $bkDir | Out-Null }
            $bk = Join-Path $bkDir ('edgeupdate-policy-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.reg')
            & reg.exe export ('HKLM\' + $policyPath) $bk /y 2>&1 | Out-Null
            if (Test-Path -LiteralPath $bk) { $res.backup = $bk; Write-Log ('已备份现有 EdgeUpdate 政策：' + $bk) 'ok' }
            else { Write-Log 'EdgeUpdate 政策备份失败（继续写，但恢复时只能靠删值）' 'warn' }
        }
    } catch { Write-Log ('EdgeUpdate 政策备份异常：' + $_.Exception.Message) 'warn' }
    foreach ($view in @([Microsoft.Win32.RegistryView]::Registry32, [Microsoft.Win32.RegistryView]::Registry64)) {
        try {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
            try {
                $k = $base.CreateSubKey($policyPath)
                if ($k) {
                    try {
                        foreach ($n in $policyNames) {
                            # 先看这个值原本存不存在：只给"由面板新建"的值记账，
                            # 否则 -Restore 会把用户原本就有的配置一并删掉（2026-12-02 评审）。
                            $hadBefore = ($null -ne $k.GetValue($n, $null))
                            $k.SetValue($n, 0, [Microsoft.Win32.RegistryValueKind]::DWord)
                            $back = $k.GetValue($n, $null)   # 读回校验：被策略/杀软静默拦下时写入是假象
                            if ($null -ne $back -and [int]$back -eq 0) {
                                if (-not ($applied -contains $n)) { [void]$applied.Add($n) }
                                if (-not $hadBefore) {
                                    if (-not ($doneP -contains $n)) { [void]$doneP.Add($n) }
                                } else {
                                    Write-Log ('政策值 ' + $n + ' 原本已存在（值相同），保留并**不记入**写入记录，恢复时不会删除它') 'ok'
                                }
                            } else {
                                Write-Log ('政策值写入后读回不一致：' + $n) 'warn'
                            }
                        }
                    } finally { $k.Close() }
                }
            } finally { $base.Close() }
        } catch { Write-Log ('写 EdgeUpdate 政策失败：' + $_.Exception.Message) 'warn' }
    }
    $res.policy = @($applied | Sort-Object -Unique)
    # 落"写入记录"：恢复时只删这里记过的名字，绝不盲删本机原有政策（2026-12-02 评审）
    if (@($res.policy).Count -gt 0) {
        try {
            $recDir = Get-RuntimeCacheDir
            if ($recDir -and -not (Test-Path -LiteralPath $recDir)) { New-Item -ItemType Directory -Force -Path $recDir | Out-Null }
            if ($recDir) {
                $recFile = Join-Path $recDir 'edgeupdate-policy-written.json'
                $prev = @()
                if (Test-Path -LiteralPath $recFile) {
                    try { $prev = @((Get-Content -LiteralPath $recFile -Raw -Encoding UTF8 | ConvertFrom-Json).names) | Where-Object { $_ } } catch { $prev = @() }
                }
                $allNames = @(@($prev) + @($res.policy) | Sort-Object -Unique)
                [pscustomobject]@{ names = $allNames; time = (Get-Date).ToString('s') } |
                    ConvertTo-Json -Compress | Set-Content -LiteralPath $recFile -Encoding UTF8
            }
        } catch { Write-Log ('写入记录保存失败（不影响防重装）：' + $_.Exception.Message) 'warn' }
    }
    if (@($res.policy).Count -gt 0) {
        Write-Log ('政策层已生效（' + $(if ($Global) { '含全局停更：系统 Edge 也不会自动更新' } else { '仅 WebView2' }) + '）：' + (@($res.policy) -join '、') + ' = 0') 'ok'
    }
    # 提示：本机若原本就有全局停更值，说明它来自别处，恢复时不会被删
    foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64)) {
        try {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
            try {
                $k = $base.OpenSubKey($policyPath)
                if ($k) {
                    try {
                        foreach ($g in @('UpdateDefault', 'AutoUpdateCheckPeriodMinutes')) {
                            if ($null -ne $k.GetValue($g, $null)) {
                                if ($Global) {
                                    Write-Log ('强效模式：全局停更值 ' + $g + ' = 0（系统自带 Edge 也不会自动更新，可用 EdgeUpdateRestore 恢复）') 'warn'
                                } else {
                                    Write-Log ('注意：本机已存在全局停更值 ' + $g + '（非本面板写入，恢复时不会删除；它会让系统 Edge 也不更新）') 'warn'
                                }
                            }
                        }
                    } finally { $k.Close() }
                }
            } finally { $base.Close() }
        } catch { }
    }

    # ── L2 调度层（兜底，保留原行为）──
    $doneT = New-Object System.Collections.ArrayList
    # Windows 上 EdgeUpdate 的任务名常带随机后缀（如 MicrosoftEdgeUpdateTaskMachineCore{GUID}），
    # 写死两个精确名字很容易一个都匹配不到 —— 用通配枚举，且前缀足够独特，不会误伤别的系统任务。
    $taskTargets = @()
    try {
        $taskTargets = @(Get-ScheduledTask -ErrorAction SilentlyContinue |
                         Where-Object { $_.TaskName -like 'MicrosoftEdgeUpdateTask*' } |
                         ForEach-Object { [string]$_.TaskName })
    } catch {
        Write-Log ('枚举 EdgeUpdate 计划任务失败，按已知名字回退：' + $_.Exception.Message) 'warn'
    }
    if (@($taskTargets).Count -eq 0) {
        $taskTargets = @('MicrosoftEdgeUpdateTaskMachineCore', 'MicrosoftEdgeUpdateTaskMachineUA')
    }
    foreach ($t in $taskTargets) {
        try {
            $o = & schtasks.exe /Change /TN $t /DISABLE 2>&1
            if ($LASTEXITCODE -eq 0) {
                [void]$doneT.Add($t)
                Write-Log ('已禁用 EdgeUpdate 计划任务：' + $t) 'ok'
            } else {
                Write-Log ('计划任务 ' + $t + ' 处理失败（返回 ' + $LASTEXITCODE + '）：' + (($o | Out-String).Trim())) 'warn'
            }
        } catch {
            Write-Log ('计划任务 ' + $t + ' 处理失败：' + $_.Exception.Message) 'warn'
        }
    }
    $doneS = New-Object System.Collections.ArrayList
    foreach ($name in @('edgeupdate', 'edgeupdatem')) {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if (-not $svc) { continue }
        try {
            if ($svc.Status -ne 'Stopped') { Stop-Service -Name $name -Force -ErrorAction Stop }
            Set-Service -Name $name -StartupType Disabled -ErrorAction Stop
            Write-Log ('已停止并禁用更新服务：' + $name) 'ok'
            [void]$doneS.Add($name)
        } catch {
            Write-Log ('服务 ' + $name + ' 处理失败：' + $_.Exception.Message) 'warn'
        }
    }
    $res.tasks = @($doneT)
    $res.services = @($doneS)

    # ── L3 只读排查（只记日志）──
    $res.residuals = @(Get-EdgeUpdateResiduals)
    foreach ($r in @($res.residuals)) {
        Write-Log ('EdgeUpdate 残留项（只读排查）：[' + $r.Kind + '] ' + $r.Detail) 'warn'
    }

    $res.ok = ((@($doneP).Count + @($doneT).Count + @($doneS).Count) -gt 0)
    if (-not $res.ok) { $res.reason = '没有找到可处理的 EdgeUpdate 计划任务、服务或政策' }
    return $res
}

function Invoke-StorageDetach {
    <#
      .SYNOPSIS
        断链复原：把符号链接 / 硬链接换回真实副本，用于切回「独立」模式。
      .DESCRIPTION
        逐文件：把当前路径的内容复制成 `<name>.wv2mat` → 原名改名 `<name>.wv2bak` 留底 →
        临时副本就位 → 成功后删留底，失败则把留底改回原名（任何时刻磁盘上都不缺这个文件）。
        Copy-Item 会跟随链接取真实内容，所以符号链接（三合一）与硬链接（二合一）共用一套流程。
        **能复原的前提**：硬链接的数据还在（系统侧目录被删也不影响），符号链接的目标还在 ——
        若 WinSxS 组件已被 LCU 清掉，那条符号链接就是死链，复制必然失败：这里明确报「死链无法复原」，
        不会假装成功、也不会留下半个文件。
      .OUTPUTS
        ok / reason / materialized / failed / failedItems / deadLinks / dir
    #>
    param(
        [Parameter(Mandatory)][string]$Dir,
        [switch]$DropMarker
    )
    $res = [pscustomobject]@{ ok = $false; reason = ''; materialized = 0; failed = 0; failedItems = @(); deadLinks = @(); dir = $Dir }
    if (-not (Test-Path -LiteralPath $Dir)) { $res.reason = '目录不存在'; return $res }
    $fails = New-Object System.Collections.ArrayList
    $dead = New-Object System.Collections.ArrayList
    $links = @(Get-ChildItem -LiteralPath $Dir -Recurse -File -Force -ErrorAction SilentlyContinue |
               Where-Object { $_.LinkType -eq 'SymbolicLink' -or $_.LinkType -eq 'HardLink' })
    foreach ($f in $links) {
        # 死链先判掉：符号链接目标被 LCU 清掉时 Copy-Item 只会抛"找不到文件"，说清原因更有用
        if ($f.LinkType -eq 'SymbolicLink') {
            $t0 = @($f.Target) | Select-Object -First 1
            if (-not $t0 -or -not (Test-Path -LiteralPath $t0)) {
                $res.failed++
                [void]$fails.Add($f.Name + ' → 符号链接目标已被清理（死链）')
                [void]$dead.Add($f.Name)
                Write-Log ('断链失败：' + $f.Name + ' 指向的组件已被清理（死链），无法复原；需要重新部署该版本') 'err'
                continue
            }
        }
        $tmp = $f.FullName + '.wv2mat'
        $bak = $f.FullName + '.wv2bak'
        $bakMade = $false
        try {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction Stop }
            Copy-Item -LiteralPath $f.FullName -Destination $tmp -Force -ErrorAction Stop
            if (Test-Path -LiteralPath $bak) { Remove-Item -LiteralPath $bak -Force -ErrorAction Stop }
            Rename-Item -LiteralPath $f.FullName -NewName (Split-Path -Leaf $bak) -ErrorAction Stop   # 留底，不直接删
            $bakMade = $true
            Move-Item -LiteralPath $tmp -Destination $f.FullName -Force -ErrorAction Stop
            $res.materialized++
            if ($bakMade) {
                Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue
                $bakMade = $false
            }
        } catch {
            $res.failed++
            [void]$fails.Add($f.Name + ' → ' + $_.Exception.Message)
            $restored = $false
            if ($bakMade -and (Test-Path -LiteralPath $bak)) {
                try {
                    if (Test-Path -LiteralPath $f.FullName) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop }
                    Move-Item -LiteralPath $bak -Destination $f.FullName -Force -ErrorAction Stop
                    $restored = $true
                } catch { Write-Log ('回滚失败，原链接暂存在 ' + $bak + '：' + $_.Exception.Message) 'err' }
            }
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            if ($bakMade -and -not $restored) {
                Write-Log ('断链失败，原链接暂存在 ' + (Split-Path -Leaf $bak) + '：' + $_.Exception.Message) 'warn'
            } else {
                Write-Log ('断链失败（该文件仍是链接）：' + $f.Name + ' → ' + $_.Exception.Message) 'warn'
            }
        }
        Invoke-UiPump
    }
    if ($DropMarker) {
        try {
            $mk = Join-Path $Dir '.inbox-link.json'
            if (Test-Path -LiteralPath $mk) { Remove-Item -LiteralPath $mk -Force -ErrorAction Stop }
        } catch { Write-Log ('删除三合一标记失败：' + $_.Exception.Message) 'warn' }
    }
    $res.failedItems = @($fails)
    $res.deadLinks = @($dead)
    $res.ok = ($res.failed -eq 0)
    if (-not $res.ok) {
        $res.reason = $(if (@($dead).Count -gt 0) {
            ('{0} 个文件是死链（组件已被清理），复原需要重新部署该版本' -f @($dead).Count)
        } else {
            ('{0} 个文件未能复原' -f $res.failed)
        })
    }
    return $res
}

function Get-StorageCfg {
    <# 存储模式偏好：mode = independent | linked | inbox（默认 linked） #>
    $cfg = @{ mode = 'linked'; inboxVersion = '' }
    $f = Join-Path (Get-RuntimeCacheDir) 'storage-mode.json'
    if (Test-Path -LiteralPath $f) {
        try {
            $o = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($o.mode -in @('independent', 'linked', 'inbox')) { $cfg.mode = [string]$o.mode }
            if ($o.inboxVersion) { $cfg.inboxVersion = [string]$o.inboxVersion }
        } catch { }
    }
    return $cfg
}

function Save-StorageCfg([hashtable]$cfg) {
    try {
        $m = if ($cfg.mode -in @('independent', 'linked', 'inbox')) { [string]$cfg.mode } else { 'linked' }
        [ordered]@{ mode = $m; updated = (Get-Date).ToString('s') } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path (Get-RuntimeCacheDir) 'storage-mode.json') -Encoding UTF8
    } catch { Write-Log ('保存存储模式失败：' + $_.Exception.Message) 'warn' }
}
