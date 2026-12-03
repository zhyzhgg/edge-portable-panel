#Requires -Version 5.1
<#
  策略管理 GUI「防裁切」注入的算法验证（2026-12-03）

  为什么需要独立脚本：
    上游窗体写死 Size=850x680 + FixedDialog + 0 处 Anchor，在「逻辑可用高度 < 680」的环境
    （1366x768@125% ≈ 582、1080p@175% ≈ 594）会把底部 5 个按钮裁掉。修法由
    zh-debloater\translate.ps1 在翻译时注入 Ep-FitToScreen。
    但本机是 100% 缩放（工作区 824），680 放得下 —— **正常环境测不出问题**。
    所以这里从生成的译文里抽出真实的 Ep-FitToScreen，喂一个"高到必然超屏"的同构窗体，
    断言它确实把底栏挪回了客户区内。

  退出码：0 = 全部通过；1 = 有失败项。
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = ''
)

# 注意：$PSScriptRoot 在 param 默认值表达式里取不到（PS 5.1 -File 模式），必须在脚本体里解析。
# 本脚本在 tests\ 下，仓库根 = 脚本目录的父目录。
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path) }

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$zh = Join-Path $RepoRoot 'zh-debloater'
$trans = Join-Path $zh 'translate.ps1'
$map = Join-Path $zh 'zh-CN.json'

# 上游脚本：优先用便携包里那份（真实上游），退而用同目录的 fixtures
$src = $null
foreach ($cand in @(
        'C:\App\Edge_Portable\Edge\debloater-gui.ps1',
        (Join-Path $env:TEMP 'ep-clamp-src.ps1'))) {
    if (Test-Path -LiteralPath $cand) { $src = $cand; break }
}
if (-not $src) {
    Write-Host 'SKIP：找不到上游 debloater-gui.ps1（需先在便携包部署一次）' -ForegroundColor Yellow
    exit 0
}

$work = Join-Path $env:TEMP ('ep-clamp-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$out = Join-Path $work 'out.ps1'
$rep = Join-Path $work 'rep.txt'
$fail = 0
function Chk([string]$name, $cond, [string]$detail = '') {
    if ($cond) { Write-Host ('  OK   ' + $name) -ForegroundColor Green }
    else { Write-Host ('  FAIL ' + $name + '  (' + $detail + ')') -ForegroundColor Red; $script:fail++ }
}

try {
    # 用子进程调用，避免 translate.ps1 的 Write-Host 逐条译文清单刷屏回归日志
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $trans -Source $src -Out $out -Map $map -Report $rep 2>&1 | Out-Null
    if (-not (Test-Path -LiteralPath $out)) { throw '翻译没有生成 out.ps1' }

    $txt = [IO.File]::ReadAllText($out, [System.Text.Encoding]::UTF8)
    $m = [regex]::Match($txt, '(?s)\r?\n(    function Ep-FitToScreen\(\$f\) \{.*?\r?\n    \})')
    if (-not $m.Success) { throw '译文里找不到 Ep-FitToScreen（translate.ps1 的注入段被改坏了？）' }
    Invoke-Expression $m.Groups[1].Value

    # ---- 场景 A：同构但超高（900 > 工作区-60）⇒ 必须触发 clamp ----
    $f = New-Object System.Windows.Forms.Form
    $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $f.MaximizeBox = $false
    $f.Size = New-Object System.Drawing.Size(850, 900)

    $banner = New-Object System.Windows.Forms.Panel
    $banner.Location = New-Object System.Drawing.Point(0, 0)
    $banner.Size = New-Object System.Drawing.Size(835, 60)

    $tabBar = New-Object System.Windows.Forms.FlowLayoutPanel
    $tabBar.Location = New-Object System.Drawing.Point(10, 70)
    $tabBar.Size = New-Object System.Drawing.Size(815, 26)

    $content = New-Object System.Windows.Forms.Panel
    $content.Location = New-Object System.Drawing.Point(10, 140)
    $content.Size = New-Object System.Drawing.Size(815, 550)

    # 与上游一致：多行 TextBox（单行 TextBox 高度会被强制成 21px，测出来的是假布局）
    $logBox = New-Object System.Windows.Forms.TextBox
    $logBox.Multiline = $true
    $logBox.ScrollBars = 'Vertical'
    $logBox.Location = New-Object System.Drawing.Point(10, 700)
    $logBox.Size = New-Object System.Drawing.Size(815, 80)

    $bottom = New-Object System.Windows.Forms.Panel
    $bottom.Location = New-Object System.Drawing.Point(10, 790)
    $bottom.Size = New-Object System.Drawing.Size(815, 45)

    foreach ($c in @($banner, $tabBar, $content, $logBox, $bottom)) { $f.Controls.Add($c) }

    Ep-FitToScreen $f

    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    Write-Host ('  工作区 ' + $wa.Width + 'x' + $wa.Height + '；clamp 后 Form.H=' + $f.Height + ' ClientH=' + $f.ClientSize.Height) -ForegroundColor DarkGray

    Chk '窗体高度收到工作区内' ($f.Height -le ($wa.Height - 60)) ('H=' + $f.Height)
    Chk '底栏完整落在客户区内（不被窗体自身裁掉）' (($bottom.Top + $bottom.Height) -le $f.ClientSize.Height) ('Bottom=' + ($bottom.Top + $bottom.Height) + ' ClientH=' + $f.ClientSize.Height)
    Chk '日志框在底栏上方（未重叠）' (($logBox.Top + $logBox.Height) -le $bottom.Top) ('logBottom=' + ($logBox.Top + $logBox.Height) + ' bottomTop=' + $bottom.Top)
    Chk '内容区未压到日志框' (($content.Top + $content.Height) -le $logBox.Top) ('contentBottom=' + ($content.Top + $content.Height) + ' logTop=' + $logBox.Top)
    Chk '窗体改成可缩放（防再次裁切）' ($f.FormBorderStyle -eq [System.Windows.Forms.FormBorderStyle]::Sizable) ([string]$f.FormBorderStyle)
    Chk '未开 AutoScroll（开了会被 WinForms 自动重排）' (-not $f.AutoScroll) ([string]$f.AutoScroll)
    $f.Dispose()

    # ---- 场景 B：本来就放得下 ⇒ 必须完全不动 ----
    $f2 = New-Object System.Windows.Forms.Form
    $f2.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $f2.Size = New-Object System.Drawing.Size(850, 480)
    $p2 = New-Object System.Windows.Forms.Panel
    $p2.Location = New-Object System.Drawing.Point(10, 390)
    $p2.Size = New-Object System.Drawing.Size(815, 45)
    $f2.Controls.Add($p2)
    $h0 = $f2.Height; $t0 = $p2.Top
    Ep-FitToScreen $f2
    Chk '放得下的窗体高度不变（不做无谓改动）' ($f2.Height -eq $h0) ('before=' + $h0 + ' after=' + $f2.Height)
    Chk '放得下的窗体底栏位置不变' ($p2.Top -eq $t0) ('before=' + $t0 + ' after=' + $p2.Top)
    $f2.Dispose()
} catch {
    Write-Host ('  FAIL 异常：' + $_.Exception.Message) -ForegroundColor Red
    $fail++
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($fail -eq 0) { Write-Host '==== 防裁切算法：全部通过 ====' -ForegroundColor Green; exit 0 }
else { Write-Host ('==== 防裁切算法：' + $fail + ' 项失败 ====') -ForegroundColor Red; exit 1 }
