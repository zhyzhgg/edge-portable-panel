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
        逐个文件：建 `<name>.wv2tmp` 链接 → 删原文件 → 临时名改名为原名。
        中途失败（权限/杀软拦截）时原名仍是**完整真实文件**，不会留下残缺目录。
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
        try {
            $dirT = Split-Path -Parent $dst
            if ($dirT -and -not (Test-Path -LiteralPath $dirT)) { New-Item -ItemType Directory -Force -Path $dirT | Out-Null }
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction Stop }
            New-Item -ItemType SymbolicLink -Path $tmp -Target $src -ErrorAction Stop | Out-Null
            if ($exists) { Remove-Item -LiteralPath $dst -Force -ErrorAction Stop }   # 只 unlink，不动目标
            Move-Item -LiteralPath $tmp -Destination $dst -Force -ErrorAction Stop
            $res.linked++
        } catch {
            $res.failed++
            [void]$fails.Add($rel + ' → ' + $_.Exception.Message)
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            Write-Log ('替换链接失败：' + $rel + '（原文件保持不变）') 'warn'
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
    if (-not $Location) { $Location = Join-Path ${env:ProgramFiles(x86)} 'Microsoft\EdgeWebView\Application' }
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
    if (-not $AppDir) { $AppDir = Join-Path ${env:ProgramFiles(x86)} 'Microsoft\EdgeWebView\Application' }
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
    if (-not $AppDir) { $AppDir = Join-Path ${env:ProgramFiles(x86)} 'Microsoft\EdgeWebView\Application' }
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
                        $remain = ''; $resetAt = ''
                        try { $remain = [string]($resp.Headers.GetValues('X-RateLimit-Remaining') | Select-Object -First 1) } catch { }
                        try {
                            $rU = $resp.Headers.GetValues('X-RateLimit-Reset') | Select-Object -First 1
                            if ($rU) { $resetAt = [DateTimeOffset]::FromUnixTimeSeconds([long]$rU).LocalDateTime.ToString('HH:mm') }
                        } catch { }
                        $res.reason = ('GitHub API 限流（匿名每小时 60 次；剩余 ' + $(if($remain){$remain}else{'未知'}) +
                                       '，约 ' + $(if($resetAt){$resetAt}else{'稍后'}) + ' 重置）。可稍后重试，或改用二合一/独立模式')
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
