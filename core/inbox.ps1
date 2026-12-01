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
    if (-not (Test-Path -LiteralPath $InboxRoot)) { $r.reason = 'inbox 目录不存在'; return $r }
    $r.exists  = $true
    $r.version = Get-InboxVersion -InboxRoot $InboxRoot
    if (-not $r.version) { $r.reason = 'inbox 里没有唯一的 <ver>.manifest'; return $r }
    $r.componentDir = Resolve-InboxComponentDir -Version $r.version -InboxRoot $InboxRoot
    if (-not $r.componentDir) { $r.reason = '找不到承载该版本的 WinSxS 组件目录'; return $r }

    $files = @(Get-ChildItem -LiteralPath $InboxRoot -Recurse -File -Force -ErrorAction SilentlyContinue)
    $r.fileCount = $files.Count
    $r.sizeMiB   = [math]::Round((($files | Measure-Object Length -Sum).Sum / 1MB), 1)

    # inbox 只有 WebView2 子集（257 文件），**不含 msedge.exe / version.dll / 大部分 locales**
    foreach ($rel in @('msedge.dll', 'msedgewebview2.exe', 'resources.pak', 'icudtl.dat',
                       'EBWebView\x64\EmbeddedBrowserWebView.dll')) {
        if (-not (Test-Path -LiteralPath (Join-Path $InboxRoot $rel))) {
            $r.reason = ('inbox 缺少核心文件：' + $rel); return $r
        }
    }
    # 组件目录里也得真有这些文件（建链源是它）
    foreach ($rel in @('msedge.dll', 'resources.pak')) {
        if (-not (Test-Path -LiteralPath (Join-Path $r.componentDir $rel))) {
            $r.reason = ('WinSxS 组件目录缺少：' + $rel); return $r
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
        [Parameter(Mandatory)][string]$EdgeDir,
        [string]$InboxRoot,
        [switch]$WhatIf
    )
    $res = [pscustomobject]@{ ok = $false; reason = ''; linked = 0; skipped = 0; failed = 0; version = '' }
    if (-not (Test-PanelAdmin) -and -not $WhatIf) { $res.reason = '需要管理员权限'; return $res }

    $info = Get-InboxInfo -InboxRoot $InboxRoot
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
    $r = Set-InboxSymlinks -SrcRoot $info.componentDir -DstRoot $verDir -RelList $relList -WhatIf:$WhatIf
    $res.linked = $r.linked; $res.skipped = $r.skipped; $res.failed = $r.failed
    if (-not $WhatIf) {
        Write-InboxMarker -VerDir $verDir -Version $ver -ComponentDir $info.componentDir -Linked $r.linked | Out-Null
    }
    $res.ok = ($r.failed -eq 0)
    if (-not $res.ok) { $res.reason = ('{0} 个文件替换失败' -f $r.failed) }
    return $res
}

function Get-RuntimeRelList {
    <# WebView2 运行时的 29 个文件（与 webview2-lite 的 build\profiles\lite.json 保持一致；<ver> 为版本占位） #>
    return @(
        '<ver>.manifest', 'd3dcompiler_47.dll', 'dual_engine_adapter_x64.dll', 'dxcompiler.dll',
        'EBWebView\x64\EmbeddedBrowserWebView.dll', 'EBWebView\x86\EmbeddedBrowserWebView.dll',
        'ffmpeg.dll', 'icudtl.dat', 'learning_tools.dll',
        'Locales\en-US.pak', 'Locales\zh-CN.pak', 'Locales\zh-TW.pak',
        'msedge.dll', 'msedge_100_percent.pak', 'msedge_200_percent.pak', 'msedge_elf.dll',
        'msedgewebview2.exe', 'mspdf.dll', 'oneauth.dll', 'onnxruntime.dll', 'prefs_enclave_x64.dll',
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
                $k.SetValue('name', 'Microsoft Edge WebView2 Runtime', [Microsoft.Win32.RegistryValueKind]::String)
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

function Invoke-RuntimeHardLinkSync {
    <#
      .SYNOPSIS
        二合一：把运行时版本目录的 29 个文件硬链接到便携 Edge 的同版本目录。
      .DESCRIPTION
        目标在 Program Files ⇒ **需要管理员**（写入受保护目录）。缺源时从 -FallbackDir（更新时解压出的上游目录）
        补成真实副本 —— 必须在瘦身之前调用，否则 msedgewebview2.exe / Locales\zh-TW.pak 已被删。
      .OUTPUTS
        ok / reason / linked / skipped / failed / alreadyLinked / missingSource / fallbackCopied / needsAdmin
    #>
    param(
        [Parameter(Mandatory)][string]$EdgeDir,
        [Parameter(Mandatory)][string]$Version,
        [string]$AppDir,
        [string[]]$ProfileRel,
        [string]$FallbackDir,
        [switch]$SkipRegistry,
        [switch]$WhatIf
    )
    $res = [pscustomobject]@{
        ok = $false; reason = ''; linked = 0; skipped = 0; failed = 0
        alreadyLinked = 0; missingSource = 0; fallbackCopied = 0; needsAdmin = $false; verDir = ''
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

    foreach ($rel0 in $ProfileRel) {
        $rel = $rel0.Replace('<ver>', $Version).Replace('{ver}', $Version)
        $src = Join-Path $srcDir $rel
        $dst = Join-Path $dstDir $rel
        if (-not (Test-Path -LiteralPath $src)) {
            $fb = if ($FallbackDir) { Join-Path $FallbackDir $rel } else { '' }
            if ($fb -and (Test-Path -LiteralPath $fb)) {
                if ($WhatIf) { $res.fallbackCopied++; continue }
                try {
                    $d2 = Split-Path -Parent $dst
                    if ($d2 -and -not (Test-Path -LiteralPath $d2)) { New-Item -ItemType Directory -Force -Path $d2 | Out-Null }
                    if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Force -ErrorAction Stop }
                    Copy-Item -LiteralPath $fb -Destination $dst -Force -ErrorAction Stop
                    $res.fallbackCopied++
                } catch { $res.failed++; $res.missingSource++; Write-Log ('补副本失败：' + $rel) 'warn' }
                continue
            }
            $res.skipped++; $res.missingSource++; continue
        }
        if (Test-Path -LiteralPath $dst) {
            $i = Get-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
            # 只跳过**已经是硬链接**的；符号链接（三合一留下的）必须换成硬链接
            if ($i -and $i.LinkType -eq 'HardLink') { $res.skipped++; $res.alreadyLinked++; continue }
        }
        if ($WhatIf) { $res.linked++; continue }
        try {
            $d = Split-Path -Parent $dst
            if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
            if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Force -ErrorAction Stop }
            New-Item -ItemType HardLink -Path $dst -Target $src -ErrorAction Stop | Out-Null
            $res.linked++
        } catch {
            $res.failed++
            Write-Log ('硬链接失败：' + $rel + ' → ' + $_.Exception.Message) 'warn'
        }
    }
    $regOk = $true
    if (-not $WhatIf -and -not $SkipRegistry -and $res.failed -eq 0) {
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
        [string]$InboxRoot,
        [switch]$SkipRegistry,
        [switch]$WhatIf
    )
    $res = [pscustomobject]@{ ok = $false; reason = ''; linked = 0; skipped = 0; failed = 0; needsAdmin = $false; verDir = '' }
    if (-not $AppDir) { $AppDir = Get-RuntimeAppDir }
    $dstDir = Join-Path $AppDir $Version
    $res.verDir = $dstDir
    if (-not (Test-PanelAdmin) -and -not $WhatIf) { $res.reason = '需要管理员权限'; $res.needsAdmin = $true; return $res }
    if (-not $ProfileRel -or @($ProfileRel).Count -eq 0) { $res.reason = '缺少运行时文件清单'; return $res }

    $info = Get-InboxInfo -InboxRoot $InboxRoot
    if (-not $info.complete) { $res.reason = ('系统组件不可用：' + $info.reason); return $res }
    if ($info.version -ne $Version) {
        $res.reason = ('运行时版本 {0} 与系统组件 {1} 不一致' -f $Version, $info.version); return $res
    }

    # 运行时目录通常还不存在 → -CreateMissing 直接建链（不再写 0 字节占位，-WhatIf 计数也准）
    $r = Set-InboxSymlinks -SrcRoot $info.componentDir -DstRoot $dstDir -RelList $ProfileRel -Version $Version -CreateMissing -WhatIf:$WhatIf
    $res.linked = $r.linked; $res.skipped = $r.skipped; $res.failed = $r.failed
    $regOk = $true   # 未走注册表分支（-WhatIf / -SkipRegistry / 有文件失败）时保持'无需注册'语义
    if (-not $WhatIf) {
        Write-InboxMarker -VerDir $dstDir -Version $Version -ComponentDir $info.componentDir -Linked $r.linked | Out-Null
        if (-not $SkipRegistry -and $r.failed -eq 0) {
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

function Set-EdgeUpdateBlocked {
    <#
      .SYNOPSIS
        「防重装」：禁用 EdgeUpdate 的计划任务与更新服务，阻止系统后台把完整版 WebView2 又装回来。
      .DESCRIPTION
        只做两件可逆的事：schtasks 禁用/启用 MicrosoftEdgeUpdateTask*、服务 edgeupdate/edgeupdatem
        改 Disabled/Manual。**不删服务、不删任务、不写 IFEO、不动任何 ACL** —— 用户随时能 -Restore 撤销。
        需要管理员；-WhatIf 只列出会处理谁。 #>
    param([switch]$Restore, [switch]$WhatIf)
    $res = [pscustomobject]@{ ok = $false; tasks = @(); services = @(); reason = '' }
    if (-not (Test-PanelAdmin) -and -not $WhatIf) { $res.reason = '需要管理员权限'; return $res }
    $doneT = New-Object System.Collections.ArrayList
    foreach ($t in @('MicrosoftEdgeUpdateTaskMachineCore', 'MicrosoftEdgeUpdateTaskMachineUA')) {
        $exists = $false
        try { $exists = [bool](Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) } catch { $exists = $false }
        if (-not $exists) { continue }
        if ($WhatIf) { [void]$doneT.Add($t); continue }
        try {
            $flag = $(if ($Restore) { '/ENABLE' } else { '/DISABLE' })
            $o = & schtasks.exe /Change /TN $t $flag 2>&1
            if ($LASTEXITCODE -eq 0) {
                [void]$doneT.Add($t)
                Write-Log ($(if ($Restore) { '已恢复' } else { '已禁用' }) + ' EdgeUpdate 计划任务：' + $t) 'ok'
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
        if ($WhatIf) { [void]$doneS.Add($name); continue }
        try {
            if ($Restore) {
                Set-Service -Name $name -StartupType Manual -ErrorAction Stop
                Write-Log ('已恢复服务 ' + $name + ' 为手动启动') 'ok'
            } else {
                if ($svc.Status -ne 'Stopped') { Stop-Service -Name $name -Force -ErrorAction Stop }
                Set-Service -Name $name -StartupType Disabled -ErrorAction Stop
                Write-Log ('已停止并禁用更新服务：' + $name) 'ok'
            }
            [void]$doneS.Add($name)
        } catch {
            Write-Log ('服务 ' + $name + ' 处理失败：' + $_.Exception.Message) 'warn'
        }
    }
    $res.tasks = @($doneT)
    $res.services = @($doneS)
    $res.ok = ((@($doneT).Count + @($doneS).Count) -gt 0)
    if (-not $res.ok) { $res.reason = '没有找到可处理的 EdgeUpdate 计划任务或服务' }
    return $res
}

function Invoke-StorageDetach {
    <#
      .SYNOPSIS
        断链复原：把符号链接 / 硬链接换回真实副本，用于切回「独立」模式。
      .DESCRIPTION
        逐文件：把当前路径的内容复制成 `<name>.wv2mat` → 删掉链接本身 → 改名为原名。
        Copy-Item 会跟随链接取真实内容，所以符号链接（三合一）与硬链接（二合一）共用一套流程；
        复制源永远是文件自己 —— 不依赖 WinSxS 组件目录还在不在（LCU 清掉之后照样能复原）。
      .OUTPUTS
        ok / reason / materialized / failed / failedItems / dir
    #>
    param(
        [Parameter(Mandatory)][string]$Dir,
        [switch]$DropMarker,
        [switch]$WhatIf
    )
    $res = [pscustomobject]@{ ok = $false; reason = ''; materialized = 0; failed = 0; failedItems = @(); dir = $Dir }
    if (-not (Test-Path -LiteralPath $Dir)) { $res.reason = '目录不存在'; return $res }
    $fails = New-Object System.Collections.ArrayList
    $links = @(Get-ChildItem -LiteralPath $Dir -Recurse -File -Force -ErrorAction SilentlyContinue |
               Where-Object { $_.LinkType -eq 'SymbolicLink' -or $_.LinkType -eq 'HardLink' })
    foreach ($f in $links) {
        if ($WhatIf) { $res.materialized++; continue }
        $tmp = $f.FullName + '.wv2mat'
        try {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction Stop }
            Copy-Item -LiteralPath $f.FullName -Destination $tmp -Force -ErrorAction Stop
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop      # 只断链，不动数据
            Move-Item -LiteralPath $tmp -Destination $f.FullName -Force -ErrorAction Stop
            $res.materialized++
        } catch {
            $res.failed++
            [void]$fails.Add($f.Name + ' → ' + $_.Exception.Message)
            # 失败点可能在"已断链、还没改名就位"：临时副本里是完整内容，尽力放回去
            if (Test-Path -LiteralPath $tmp) {
                try { Move-Item -LiteralPath $tmp -Destination $f.FullName -Force -ErrorAction Stop }
                catch { Write-Log ('临时副本保留在 ' + $tmp + '：' + $_.Exception.Message) 'err' }
            }
            Write-Log ('断链失败（该文件仍是链接）：' + $f.Name + ' → ' + $_.Exception.Message) 'warn'
        }
        Invoke-UiPump
    }
    if (-not $WhatIf -and $DropMarker) {
        try {
            $mk = Join-Path $Dir '.inbox-link.json'
            if (Test-Path -LiteralPath $mk) { Remove-Item -LiteralPath $mk -Force -ErrorAction Stop }
        } catch { Write-Log ('删除三合一标记失败：' + $_.Exception.Message) 'warn' }
    }
    $res.failedItems = @($fails)
    $res.ok = ($res.failed -eq 0)
    if (-not $res.ok) { $res.reason = ('{0} 个文件未能复原' -f $res.failed) }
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
        [ordered]@{ mode = $m; inboxVersion = [string]$cfg.inboxVersion; updated = (Get-Date).ToString('s') } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path (Get-RuntimeCacheDir) 'storage-mode.json') -Encoding UTF8
    } catch { Write-Log ('保存存储模式失败：' + $_.Exception.Message) 'warn' }
}
