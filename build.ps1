#Requires -Version 5.1
<#
    一键编译 Edge面板.exe（使用 Windows 自带 .NET Framework 4.0 csc.exe，零外部依赖）

    用法：
        powershell -NoProfile -ExecutionPolicy Bypass -File .\build.ps1            # 用当前 ResourceVersion 编译到本目录 Edge面板.exe
        powershell -NoProfile -ExecutionPolicy Bypass -File .\build.ps1 -Bump      # 先把末位版本号 +1 再编译（改了源码就用这个）
        powershell -NoProfile -ExecutionPolicy Bypass -File .\build.ps1 -Out "<便携包根>\EdgePanel.exe"
        powershell -NoProfile -ExecutionPolicy Bypass -File .\build.ps1 -NoPacker     # 仅语法/结构验证，产物不含打包器

    说明：
      · EXE 按 build\Host.cs 里的 ResourceVersion 决定解包目录，改了源码却不改版本号，
        运行时会继续用 %LOCALAPPDATA%\EdgePanel\<旧版本>\ 里的旧副本。
      · 所以改 ps1 后要么加 -Bump，要么手工改 build\Host.cs 里那一行。
#>
[CmdletBinding()]
param(
    [switch]$Bump,
    [switch]$NoPacker,    # 明知没有打包器也要编译（只做语法/结构验证，产物不能备份）
    [string]$Out,
    [string]$Csc = ''
)

$ErrorActionPreference = 'Stop'
$src = $PSScriptRoot
$hostCs = Join-Path $src 'build\Host.cs'

# 自动定位系统自带 csc.exe（64 位优先，回退 32 位）
if ([string]::IsNullOrWhiteSpace($Csc)) {
    foreach ($cand in @(
        'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe',
        'C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe'
    )) {
        if (Test-Path -LiteralPath $cand) { $Csc = $cand; break }
    }
}
if (-not $Csc -or -not (Test-Path -LiteralPath $Csc)) { throw "找不到 .NET Framework 4.0 csc.exe，请通过 -Csc 指定路径" }
if (-not (Test-Path -LiteralPath $hostCs)) { throw "找不到 Host.cs：$hostCs" }

# ---- 需要内嵌的资源清单 ----
# core\ 与 ui\ 下的 *.ps1 一律**按目录自动枚举**：手工表在 2026-11-30 漏登记过 core\inbox.ps1，
# 打出来的 EXE 解包后缺文件、启动即 dot-source 失败、退出码 1（回归 101 项全线红）。
# 其余（入口脚本 / 数据文件 / 打包器）仍显式列出，避免把临时文件误打进包。
$resources = [ordered]@{
    'EdgePanel.ps1'                        = 'app/EdgePanel.ps1'
    '_Common.ps1'                          = 'app/_Common.ps1'
    'EdgeTune.ps1'                         = 'app/EdgeTune.ps1'
    'Clean-EdgeCaches.ps1'                 = 'app/Clean-EdgeCaches.ps1'
    'EdgePolicyBaseline.json'              = 'app/EdgePolicyBaseline.json'
}
foreach ($sub in @('core', 'ui')) {
    $subDir = Join-Path $src $sub
    if (-not (Test-Path -LiteralPath $subDir)) { throw "缺少目录：$subDir" }
    $mods = @(Get-ChildItem -LiteralPath $subDir -Filter '*.ps1' -File | Sort-Object Name)
    if ($mods.Count -eq 0) { throw "目录里没有任何 .ps1：$subDir" }
    foreach ($m in $mods) { $resources[($sub + '\' + $m.Name)] = ('app/' + $sub + '/' + $m.Name) }
}
foreach ($name in @('run-zh.ps1', 'translate.ps1', 'zh-CN.json', 'policy-hints.json')) {
    $resources['zh-debloater\' + $name] = 'app/zh-debloater/' + $name
}

# 内置 7za.exe（7-Zip Extra 包内 x86 版，public domain）：7z 与 zip/ZipCrypto 都由它一个搞定，不再需要 7zr
$sevenZa = Join-Path $src 'tools\7za.exe'
if (Test-Path -LiteralPath $sevenZa) {
    $resources['tools\7za.exe'] = 'app/tools/7za.exe'
} elseif ($NoPacker) {
    Write-Warning '按 -NoPacker 跳过打包器（tools\7za.exe）：产物不能备份/恢复，仅供语法验证'
} else {
    throw ("缺少打包器：$sevenZa`n" +
        "  面板靠它做备份与恢复（7z 与 zip 都靠它），缺了会变成'半残 EXE'。`n" +
        "  获取：下载 7-Zip Extra（https://www.7-zip.org/download.html 或 github.com/ip7z/7zip/releases 的 7z*-extra.7z），`n" +
        "  把包内 x86 的 7za.exe 放到 tools\ 后重试。`n" +
        "  确实只想验证编译：加 -NoPacker。")
}

# ---- 预检：文件存在 + .ps1 必须带 UTF-8 BOM + PowerShell 语法解析 ----
foreach ($rel in $resources.Keys) {
    $p = Join-Path $src $rel
    if (-not (Test-Path -LiteralPath $p)) { throw "缺少资源文件：$p" }
    if ($rel -like '*.ps1') {
        $bytes = [System.IO.File]::ReadAllBytes($p)
        if ($bytes.Length -lt 3 -or $bytes[0] -ne 0xEF -or $bytes[1] -ne 0xBB -or $bytes[2] -ne 0xBF) {
            throw "编码错误（缺少 UTF-8 BOM，PS 5.1 会把中文读成乱码）：$rel"
        }
        # 只允许一个 BOM：补 BOM 时重复写入会让 PS 5.1 把第二个 BOM 当成命令名，每次启动刷一行报错
        if ($bytes.Length -ge 6 -and $bytes[3] -eq 0xEF -and $bytes[4] -eq 0xBB -and $bytes[5] -eq 0xBF) {
            throw "编码错误（UTF-8 BOM 重复，文件头有两个 BOM）：$rel"
        }
        $tokens = $null; $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        if ($errs -and $errs.Count -gt 0) {
            $first = $errs[0]
            throw ("PowerShell 语法错误（" + $rel + " 第 " + $first.Extent.StartLineNumber + " 行）：" + $first.Message)
        }
    }
}
Write-Host '预检通过：全部 .ps1 均为 UTF-8 BOM 且语法无误' -ForegroundColor DarkGray

# ---- 预检：core\ / ui\ 下每个模块都必须被 EdgePanel.ps1 dot-source ----
# 资源清单改成自动枚举之后，漏掉的不再是「打进包里缺文件」，而是「打进去了却从不加载」——
# 同样是静默失效，而且更难发现（解包目录里文件齐全，功能就是不生效）。这里把它变成构建期硬错误。
$entryText = [System.IO.File]::ReadAllText((Join-Path $src 'EdgePanel.ps1'), [System.Text.Encoding]::UTF8)
$moduleRels = @($resources.Keys | Where-Object { $_ -like 'core\*' -or $_ -like 'ui\*' })
$missingDotSource = @(foreach ($rel in $moduleRels) {
    if ($entryText -notmatch [regex]::Escape($rel)) { $rel }
})
if ($missingDotSource.Count -gt 0) {
    throw ('这些模块没有被 EdgePanel.ps1 dot-source：' + ($missingDotSource -join '、') +
           "`n  在 EdgePanel.ps1 的 dot-source 区块补一行：. (Join-Path `$scriptsDir 'core\<文件名>')")
}
Write-Host ('dot-source 完整性通过：core\ui 共 ' + $moduleRels.Count + ' 个模块均已加载') -ForegroundColor DarkGray
# ---- 预检：运行时 29 文件清单必须与 webview2-lite 的 lite.json 一致 ----
# 两份清单手工维护（面板自包含，不引用对方仓库），已经漂移过一次；构建期硬校验，避免再次出错。
try {
    $siblingProfile = Join-Path (Split-Path -Parent $src) 'webview2-lite\build\profiles\lite.json'
    if (Test-Path -LiteralPath $siblingProfile) {
        $panelInbox = Join-Path $src 'core\inbox.ps1'
        $inboxText = [System.IO.File]::ReadAllText($panelInbox, [System.Text.Encoding]::UTF8)
        $mList = [regex]::Match($inboxText, '(?s)function Get-RuntimeRelList.*?return @\((.*?)\r?\n    \)')
        if (-not $mList.Success) { throw '清单一致性校验：在 core\inbox.ps1 里找不到 Get-RuntimeRelList 的清单块' }
        $panelRels = @([regex]::Matches($mList.Groups[1].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
        $json = [System.IO.File]::ReadAllText($siblingProfile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $coreRels = @($json.files | ForEach-Object { $_.rel } | Sort-Object)
        $onlyJson = @($coreRels | Where-Object { $panelRels -notcontains $_ })
        $onlyPanel = @($panelRels | Where-Object { $coreRels -notcontains $_ })
        if (($onlyJson.Count -gt 0) -or ($onlyPanel.Count -gt 0) -or ($panelRels.Count -ne $coreRels.Count)) {
            throw ('清单一致性校验失败：面板 ' + $panelRels.Count + ' 条 / lite.json ' + $coreRels.Count + ' 条' +
                   [Environment]::NewLine + '  仅在 lite.json：' + ($onlyJson -join ', ') +
                   [Environment]::NewLine + '  仅在面板：' + ($onlyPanel -join ', '))
        }
        Write-Host ('清单一致性通过：面板与 lite.json 同为 ' + $panelRels.Count + ' 条') -ForegroundColor DarkGray
    } else {
        Write-Host '跳过清单一致性校验（同级目录没有 webview2-lite 仓库）' -ForegroundColor DarkGray
    }
} catch {
    if ($_.Exception.Message -like '清单一致性*') { throw }
    Write-Warning ('清单一致性校验异常（已跳过）：' + $_.Exception.Message)
}

# ---- 构建宿主提示：.NET 8 (pwsh 7) 与 .NET Framework (powershell 5.1) 的 DeflateStream
#      实现不同，同样的源码两条产物体积稳定相差约 13.8 KB（连未改动的 7za.exe 都均匀涨 ~2%）。
#      正式发布统一用 powershell 5.1 构建（更小，且与面板实际运行环境一致）。
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    Write-Warning ('当前构建宿主是 ' + $PSVersionTable.PSEdition + ' ' + $PSVersionTable.PSVersion +
        '（.NET ' + [string]$PSVersionTable.PSVersion.Major + '.x）。' +
        '用 powershell.exe（5.1 / .NET Framework）构建的产物会小约 13.8 KB；正式发布请用 5.1。')
}
# ---- 版本号 + 单源一致性校验（B7）----
$text = [System.IO.File]::ReadAllText($hostCs, [System.Text.Encoding]::UTF8)
$epText = [System.IO.File]::ReadAllText((Join-Path $src 'EdgePanel.ps1'), [System.Text.Encoding]::UTF8)
$mEpVer = [regex]::Match($epText, '\$script:panelVersion\s*=\s*''([^'']+)''')
$mHostVer = [regex]::Match($text, 'ProductVersion\s*=\s*"([^"]+)"')
if (-not $mEpVer.Success -or -not $mHostVer.Success) { throw '版本号校验失败：未能同时读出 EdgePanel.ps1 的 $script:panelVersion 与 Host.cs 的 ProductVersion' }
# 文件属性里显示的 ProductVersion 来自 AssemblyInformationalVersion，也必须一起校验 ——
# 否则 panelVersion 改了、右键属性还是旧号，用户看到两个版本号。
$mInfoVer = [regex]::Match($text, 'AssemblyInformationalVersion\(\"([^\"]+)\"\)')
if (-not $mInfoVer.Success -or $mInfoVer.Groups[1].Value -ne ('v' + $mEpVer.Groups[1].Value)) {
    throw ('版本号校验失败：AssemblyInformationalVersion=' + $(if($mInfoVer.Success){$mInfoVer.Groups[1].Value}else{'（缺失）'}) + '，应为 v' + $mEpVer.Groups[1].Value)
}
if (('v' + $mEpVer.Groups[1].Value) -ne $mHostVer.Groups[1].Value) {
    throw ("版本号不一致：EdgePanel.ps1 为 v" + $mEpVer.Groups[1].Value + "，Host.cs 为 " + $mHostVer.Groups[1].Value + "，请先对齐后再编译")
}
$m = [regex]::Match($text, 'ResourceVersion\s*=\s*"([^"]+)"')
if (-not $m.Success) { throw 'Host.cs 里没找到 ResourceVersion' }
$old = $m.Groups[1].Value
$new = $old
if ($Bump) {
    $parts = $old -split '\.'
    $last = [int]$parts[-1]
    $parts[-1] = [string]($last + 1)
    $new = ($parts -join '.')
    $text = $text.Replace('ResourceVersion = "' + $old + '"', 'ResourceVersion = "' + $new + '"')
    [System.IO.File]::WriteAllText($hostCs, $text, (New-Object System.Text.UTF8Encoding($true)))
    Write-Host ("版本号：{0} → {1}" -f $old, $new) -ForegroundColor Yellow
} else {
    Write-Host ("版本号：{0}（未变动）" -f $old) -ForegroundColor DarkGray
}

# AssemblyFileVersion 必须与 ResourceVersion 末段同步 —— 否则右键属性里的"文件版本"
# 会停在旧构建号，与 ResourceVersion 对不上，排障/交接时误导（.311→.324 就漏了 13 次）。
$resTail = ($new -split '\.')[-1]
$expectFileVer = $mEpVer.Groups[1].Value + '.' + $resTail
$mFileVer = [regex]::Match($text, 'AssemblyFileVersion\("([^"]+)"\)')
if (-not $mFileVer.Success) { throw '版本号校验失败：Host.cs 里没找到 AssemblyFileVersion' }
$curFileVer = $mFileVer.Groups[1].Value
if ($curFileVer -ne $expectFileVer) {
    if ($Bump) {
        $text = $text.Replace('AssemblyFileVersion("' + $curFileVer + '")', 'AssemblyFileVersion("' + $expectFileVer + '")')
        [System.IO.File]::WriteAllText($hostCs, $text, (New-Object System.Text.UTF8Encoding($true)))
        Write-Host ("文件版本号：{0} → {1}" -f $curFileVer, $expectFileVer) -ForegroundColor Yellow
    } else {
        throw ('版本号校验失败：AssemblyFileVersion=' + $curFileVer + '，应为 ' + $expectFileVer + '（跑一次 -Bump 会自动同步，或手工改 build\Host.cs）')
    }
}

# ---- 输出路径（默认本目录 Edge面板.exe，不写死个人盘符）----
if ([string]::IsNullOrWhiteSpace($Out)) { $Out = Join-Path $src 'Edge面板.exe' }
$dir = Split-Path $Out -Parent
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

# ---- 编译（资源 Deflate 压缩为 appz/* + 嵌入应用图标，目标 EXE <= 1 MB）----
$stageDir = Join-Path $env:TEMP ('ep-build-res-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
$rawSum = 0L; $zipSum = 0L
try {
    $cscArgs = @(
        '/nologo', '/target:winexe', '/platform:anycpu', '/optimize+',
        '/r:System.Windows.Forms.dll',
        ('/out:' + $Out)
    )
    $appIco = Join-Path $src 'assets\app.ico'
    if (Test-Path -LiteralPath $appIco) {
        $cscArgs += ('/win32icon:' + $appIco)
    }
    $resIdx = 0
    foreach ($rel in $resources.Keys) {
        $srcFile = Join-Path $src $rel
        $rawBytes = [System.IO.File]::ReadAllBytes($srcFile)
        $rawSum += $rawBytes.Length
        $ms = New-Object System.IO.MemoryStream
        # 严格使用 .NET 4.0 构造函数（兼容 .NET 4.0，仅传 CompressionMode）
        $ds = New-Object System.IO.Compression.DeflateStream($ms, [System.IO.Compression.CompressionMode]::Compress, $true)
        $ds.Write($rawBytes, 0, $rawBytes.Length)
        $ds.Close()
        $zBytes = $ms.ToArray()
        $ms.Dispose()
        $zipSum += $zBytes.Length
        $zFile = Join-Path $stageDir ('r' + $resIdx + '.deflate')
        [System.IO.File]::WriteAllBytes($zFile, $zBytes)
        $logicalName = ($resources[$rel] -replace '^app/', 'appz/')
        $cscArgs += ('/resource:' + $zFile + ',' + $logicalName)
        $resIdx++
    }
    Write-Host ('资源压缩（Deflate）：{0:N0} KB → {1:N0} KB' -f ($rawSum / 1KB), ($zipSum / 1KB)) -ForegroundColor DarkGray
    $cscArgs += $hostCs

    & $Csc @cscArgs
    if ($LASTEXITCODE -ne 0) { throw ("编译失败（csc 退出码 $LASTEXITCODE）") }
} finally {
    if (Test-Path -LiteralPath $stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
}

$f = Get-Item -LiteralPath $Out
Write-Host ''
Write-Host ("编译完成：{0}" -f $f.FullName) -ForegroundColor Green
Write-Host ("  {0:N0} 字节 / {1}" -f $f.Length, $f.LastWriteTime) -ForegroundColor Gray
Write-Host ''
Write-Host '提示：把编译好的 Edge面板.exe 复制到便携包根目录（与 Edge\ 同级）双击即可使用。' -ForegroundColor DarkGray
