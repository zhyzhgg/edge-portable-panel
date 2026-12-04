#Requires -Version 5.1
<#
    便携 Edge 面板 —— 单文件 EXE（csc 宿主内嵌全部脚本；本文件即 EdgePanel.ps1）
    集成：瘦身 / 更新 Edge 本体 / 缓存清理与备份 / 推荐策略；由 Host.cs 解包后调用。
    保证"同一逻辑只有一份实现"。
    自测：Edge面板.exe -RunOnce Status（其余模式见 Add_Shown 的 switch 清单）
#>

$ErrorActionPreference = 'Stop'
$script:panelVersion = '1.4.15'
$script:panelUpdateRepo = 'zhyzhgg/edge-portable-panel'   # 自更新源（公开仓库 Releases）
# 面板 EXE 的标准名：打包判定 / 恢复白名单 / 恢复提示三处共用，避免口径分裂
$script:panelExeNameRe = '^(?i)(EdgePanel|Edge面板)\.exe$'
$script:panelProbePs = $null
$script:panelProbeRs = $null
$script:panelProbeHandle = $null
$script:panelProbeTimer = $null
$script:panelProbeDelay = $null
$script:startupModalShown = $false   # 本次启动是否已弹过启动期模态框（避免连续弹多个）
$script:panelProbeDone = $false
$script:panelProbeCancel = $null
$script:policyKey = $env:EP_POLICY_KEY

# ---------- 引导：脚本目录（EXE 解包目录）与包根（EXE 所在目录）----------
# EP_APPDIR = 宿主解出来的脚本目录；EP_EXEDIR = EXE 所在目录（用来定位便携包）
$appDir = $env:EP_APPDIR
if (-not $appDir -or -not (Test-Path (Join-Path $appDir 'EdgeTune.ps1'))) { $appDir = $PSScriptRoot }
$exeDir = $env:EP_EXEDIR
if (-not $exeDir) { $exeDir = $PSScriptRoot }

$RunOnce = ''
if ($env:EP_RUNONCE) { $RunOnce = $env:EP_RUNONCE }
if ($env:EP_ARGS) {
    $mRun = [regex]::Match($env:EP_ARGS, '(?i)-RunOnce\s+([A-Za-z]+)')
    if ($mRun.Success) { $RunOnce = $mRun.Groups[1].Value }
}

$scriptsDir = $appDir
$edgeTune = Join-Path $scriptsDir 'EdgeTune.ps1'
$cleaner = Join-Path $scriptsDir 'Clean-EdgeCaches.ps1'
$runZh = Join-Path $scriptsDir 'zh-debloater\run-zh.ps1'

. (Join-Path $scriptsDir '_Common.ps1')

# ---- 分层：core 层（零 UI 依赖），必须最先加载 ----
. (Join-Path $scriptsDir 'core\log.ps1')
. (Join-Path $scriptsDir 'core\paths.ps1')
. (Join-Path $scriptsDir 'core\system.ps1')
. (Join-Path $scriptsDir 'core\pkg.ps1')
. (Join-Path $scriptsDir 'core\status.ps1')
. (Join-Path $scriptsDir 'core\inbox.ps1')
# 把 WinForms 的消息泵注入 core：core 自己不引 WinForms，无头环境（单测/纯 PS 宿主）不会因此崩
Set-UiPump { [System.Windows.Forms.Application]::DoEvents() }

# 策略基线条数（工具提示/文案用，避免把数字写死在代码里）
$script:baselineCount = 0
$script:baselineSubCount = 0
$script:baselineLoadError = $null   # 基线 JSON 解析失败时记原因，Add_Shown 里报出来
try {
    $baselineFile0 = Join-Path $scriptsDir 'EdgePolicyBaseline.json'
    if (Test-Path -LiteralPath $baselineFile0) {
        # 注意：PS 5.1 的 ConvertFrom-Json 会把整个数组当成"不可枚举"的单个对象输出，
        # 用 @() 包起来只能得到 Count=1（里面才是 132 条）。这里用 foreach 逐条拍平。
        $rawB = [System.IO.File]::ReadAllText($baselineFile0, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $b0 = @()
        foreach ($e in $rawB) { $b0 += $e }
        $script:baseline = $b0            # F3 策略漂移体检逐条比对用
        $activeB0 = Get-ActiveBaselineRecords $b0
        $script:baselineCount = @($activeB0 | Where-Object { -not $_.sub }).Count
        $script:baselineSubCount = @($activeB0 | Where-Object { $_.sub }).Count
    }
} catch { $script:baselineLoadError = $_.Exception.Message }
$pkgRoot = Find-PackageRoot $exeDir
if (-not (Test-Path -LiteralPath (Join-Path $pkgRoot 'Edge\msedge.exe'))) {
    # 脚本装在 <包根>\.runtime\<版本>\ 里，向上找不到 Edge 时用 EXE 所在目录当包根，
    # 绝不能退到脚本目录（那会把 .runtime\版本 误当包根，界面显示一堆 0）
    $pkgRoot = $exeDir
}
if ($env:EP_TEST_PKGROOT) { $pkgRoot = $env:EP_TEST_PKGROOT }   # 自测用：指向假包，避免碰真包
$progDir = Resolve-ProgramDir $pkgRoot
$edgeRoot = Join-Path $pkgRoot 'Edge'
# R10：当前目录没有 Edge 程序（只拷了面板 EXE）时，状态卡显示占位符并禁用依赖包的功能
$script:noPackage = -not (Test-Path -LiteralPath (Join-Path $edgeRoot 'msedge.exe'))
# -RunOnce 动作失败时置位：Add_Shown 末尾用它决定进程退出码（子进程契约：失败必须非 0）
$script:runOnceFail = $false

# 策略键名跟着 chrome++.ini 的 policy_key 走（换了安装目录/改了 key 也能对上）
if (-not $script:policyKey) {
    $pkName = 'Portable'
    $iniFile = Resolve-EdgeIni $pkgRoot
    if ($iniFile) {
        $mPk = [regex]::Match((Get-Content -LiteralPath $iniFile -Raw -Encoding UTF8), '(?im)^\s*policy_key\s*=\s*(\S+)')
        if ($mPk.Success -and $mPk.Groups[1].Value.Trim()) { $pkName = $mPk.Groups[1].Value.Trim() }
    }
    $script:policyKey = 'HKCU:\SOFTWARE\Policies\Microsoft\Edge_' + $pkName
}
$script:policyKeyPlain = $script:policyKey -replace '^HKCU:', 'HKEY_CURRENT_USER'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http

# 物理像素渲染（否则 125%/150% 缩放下发虚、坐标错位）
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class DpiFix {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("shcore.dll")] public static extern int SetProcessDpiAwareness(int value);
}
"@
try { [void][DpiFix]::SetProcessDpiAwareness(1) } catch { try { [void][DpiFix]::SetProcessDPIAware() } catch { } }

# ---------------- DPI 缩放 ----------------
# 进程是 DPI 感知的（按物理像素绘制），而字体是点制（会随 DPI 放大）。
# 若控件坐标仍用固定像素，125%/150% 下就会"字变大、框不变"→ 截断错位。
# 做法：所有像素坐标统一过 S()（= 原值 × 当前 DPI/96），字体不再手工缩放。
# 2026-11-21 用户拍板：外观**完全回到 .122**（不做 DPI 缩放）。
# 旧版就是"按物理像素布局 + 点制字体随系统 DPI 放大"，用户要的就是那个观感（字大、窗口 870×676）。
# 仍保留 EP_UI_SCALE / EP_UI_BASE 两个环境变量，需要微调时可临时打开（默认 1.0 = 不缩放）。
$script:dpiScale = 1.0
$script:uiBase = 1.0
if ($env:EP_UI_SCALE) {
    $v = 0.0
    if ([double]::TryParse($env:EP_UI_SCALE, [ref]$v) -and $v -ge 0.5 -and $v -le 3.0) { $script:dpiScale = $v }
}
if ($env:EP_UI_BASE) {
    $b = 0.0
    if ([double]::TryParse($env:EP_UI_BASE, [ref]$b) -and $b -ge 0.75 -and $b -le 1.25) { $script:uiBase = $b }
}
$script:dpiScale = [math]::Round($script:dpiScale * $script:uiBase, 4)
function S([int]$v) { [int][math]::Round($v * $script:dpiScale) }
function FS([double]$pt) { return [single]($pt * $script:uiBase) }

# 自绘控件与系统主题工具集（一次 Add-Type，零外部依赖，C# 5 / .NET Framework 4.0）：
#   ThemeHelper —— Win11 原生深色标题栏 (DWMWA_USE_IMMERSIVE_DARK_MODE=20) + 滚动条深色适配
#   UiDraw      —— 圆角路径工具
#   FlatProgress—— 极简锐利直条进度条（8px 纯整数矩形，零 SetClip 锯齿，60fps 缓动 + 变速滑块）
#   CardPanel   —— 双层填充圆角卡片（1px 边在 AA 下四边完整不断线）
#   FlatBtn     —— 主题感知扁平圆角按钮（7 参 ClearType 锐利字体，NotifyDefault=false 根治 2px 焦框）
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @"
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class ThemeHelper {
    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);
    [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)]
    private static extern int SetWindowTheme(IntPtr hwnd, string pszSubAppName, string pszSubIdList);

    public static void ApplyTitleBar(IntPtr hwnd, bool dark) {
        if (hwnd == IntPtr.Zero) return;
        int v = dark ? 1 : 0;
        try { DwmSetWindowAttribute(hwnd, 20, ref v, sizeof(int)); } catch { }
    }

    public static void ApplyDarkScroll(IntPtr hwnd, bool dark) {
        if (hwnd == IntPtr.Zero) return;
        try { SetWindowTheme(hwnd, dark ? "DarkMode_Explorer" : null, null); } catch { }
    }
}

public static class UiDraw {
    public static GraphicsPath RoundedRect(float x, float y, float w, float h, float r) {
        GraphicsPath p = new GraphicsPath();
        if (w <= 0f || h <= 0f) return p;
        float d = Math.Min(r * 2f, Math.Min(w, h));
        if (d < 1f) { p.AddRectangle(new RectangleF(x, y, w, h)); return p; }
        p.AddArc(x, y, d, d, 180f, 90f);
        p.AddArc(x + w - d, y, d, d, 270f, 90f);
        p.AddArc(x + w - d, y + h - d, d, d, 0f, 90f);
        p.AddArc(x, y + h - d, d, d, 90f, 90f);
        p.CloseFigure();
        return p;
    }
}

public class FlatProgress : Control {
    private int _target;
    private double _display;
    private bool _indeterminate;
    private double _phase;
    private System.Windows.Forms.Timer _timer;

    public Color BarColor { get; set; }
    public Color TrackColor { get; set; }
    public Color TrackBorderColor { get; set; }

    public FlatProgress() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer |
                 ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        BarColor = Color.FromArgb(37, 99, 235);
        TrackColor = Color.FromArgb(226, 232, 240);
        TrackBorderColor = Color.FromArgb(203, 213, 225);
        _timer = new System.Windows.Forms.Timer();
        _timer.Interval = 16;
        _timer.Tick += delegate { Animate(); };
    }

    public int Value {
        get { return _target; }
        set {
            int v = value; if (v < 0) v = 0; if (v > 100) v = 100;
            _target = v;
            if (_timer != null && !_timer.Enabled) _timer.Start();
        }
    }

    public bool Indeterminate {
        get { return _indeterminate; }
        set {
            if (_indeterminate == value) return;
            _indeterminate = value;
            if (!value) _display = _target;
            if (_timer != null && !_timer.Enabled) _timer.Start();
            Invalidate();
        }
    }

    protected override void Dispose(bool disposing) {
        if (disposing && _timer != null) { _timer.Stop(); _timer.Dispose(); _timer = null; }
        base.Dispose(disposing);
    }

    private void Animate() {
        if (_timer == null) return;
        bool dirty = false;
        if (_indeterminate) {
            _phase += 0.014;
            if (_phase >= 1.0) _phase -= 1.0;
            dirty = true;
        } else {
            double d = _target - _display;
            if (Math.Abs(d) > 0.06) { _display += d * 0.22; dirty = true; }
            else if (Math.Abs(d) > 0.0) { _display = _target; dirty = true; }
            if (!dirty) _timer.Stop();
        }
        if (dirty) Invalidate();
    }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        // 纯整数像素直条（类 VS Code / Linear）：彻底消除小圆角与 SetClip 导致的两端畸变/锯齿
        g.SmoothingMode = SmoothingMode.None;
        int w = Width, h = Height;
        if (w <= 2 || h <= 2) return;

        using (SolidBrush tb = new SolidBrush(TrackColor)) {
            g.FillRectangle(tb, 0, 0, w, h);
        }
        using (Pen bp = new Pen(TrackBorderColor, 1)) {
            g.DrawRectangle(bp, 0, 0, w - 1, h - 1);
        }

        int innerW = w - 2;
        int innerH = h - 2;
        if (innerW <= 0 || innerH <= 0) return;

        if (_indeterminate) {
            double t = _phase;
            double ease = (t < 0.5) ? (4.0 * t * t * t) : (1.0 - Math.Pow(-2.0 * t + 2.0, 3.0) / 2.0);
            int pillW = (int)Math.Round(innerW * (0.20 + 0.12 * Math.Sin(t * Math.PI)));
            if (pillW < 12) pillW = Math.Min(innerW, 12);
            int travel = innerW - pillW;
            int px = 1 + (travel > 0 ? (int)Math.Round(ease * travel) : 0);
            using (SolidBrush bb = new SolidBrush(BarColor)) {
                g.FillRectangle(bb, px, 1, pillW, innerH);
            }
        } else {
            int fw = (int)Math.Round(innerW * _display / 100.0);
            if (fw > 0) {
                if (fw > innerW) fw = innerW;
                using (SolidBrush bb = new SolidBrush(BarColor)) {
                    g.FillRectangle(bb, 1, 1, fw, innerH);
                }
            }
        }
    }
}

public class CardPanel : Panel {
    public Color BorderColor { get; set; }
    public int Radius { get; set; }
    public CardPanel() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer |
                 ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        BackColor = Color.White;
        BorderColor = Color.FromArgb(220, 226, 234);
        Radius = 6;
    }
    protected override void OnPaintBackground(PaintEventArgs e) { }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.PixelOffsetMode = PixelOffsetMode.Half;
        Color parentBg = (Parent != null) ? Parent.BackColor : SystemColors.Control;
        g.Clear(parentBg);
        float w = Width, h = Height;
        if (w <= 2f || h <= 2f) return;
        // PixelOffsetMode.Half + 满尺寸双层填充：四边精确 1px 闭合，绝不残缺或断线
        using (GraphicsPath outer = UiDraw.RoundedRect(0f, 0f, w, h, Radius))
        using (SolidBrush ob = new SolidBrush(BorderColor)) { g.FillPath(ob, outer); }
        using (GraphicsPath inner = UiDraw.RoundedRect(1f, 1f, w - 2f, h - 2f, Math.Max(1f, Radius - 1f)))
        using (SolidBrush ib = new SolidBrush(BackColor)) { g.FillPath(ib, inner); }
    }
}

public class FlatBtn : Button {
    private bool _hover;
    private bool _down;
    public int Radius { get; set; }
    public Color DisabledBackColor { get; set; }
    public Color DisabledBorderColor { get; set; }
    public Color DisabledForeColor { get; set; }
    public Color HoverBackColor { get; set; }
    public Color HoverBorderColor { get; set; }
    public Color PressBackColor { get; set; }

    public FlatBtn() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer |
                 ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        Radius = 5;
        FlatStyle = FlatStyle.Flat;
        UseVisualStyleBackColor = false;
        DisabledBackColor = Color.FromArgb(241, 245, 249);
        DisabledBorderColor = Color.FromArgb(226, 232, 240);
        DisabledForeColor = Color.FromArgb(148, 163, 184);
        HoverBackColor = Color.FromArgb(237, 242, 247);
        HoverBorderColor = Color.FromArgb(148, 163, 184);
        PressBackColor = Color.FromArgb(226, 232, 240);
    }

    public override void NotifyDefault(bool value) { base.NotifyDefault(false); }
    protected override bool ShowFocusCues { get { return false; } }
    protected override void OnMouseEnter(EventArgs e) { _hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { _hover = false; _down = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { _down = true; Invalidate(); } base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { _down = false; Invalidate(); base.OnMouseUp(e); }

    private static Color Mix(Color a, Color b, float t) {
        return Color.FromArgb(
            (int)(a.R + (b.R - a.R) * t),
            (int)(a.G + (b.G - a.G) * t),
            (int)(a.B + (b.B - a.B) * t));
    }

    protected override void OnPaintBackground(PaintEventArgs e) { }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.PixelOffsetMode = PixelOffsetMode.Half;
        Color parentBg = (Parent != null) ? Parent.BackColor : SystemColors.Control;
        g.Clear(parentBg);

        Color fill, border, text;
        if (!Enabled) {
            fill = DisabledBackColor;
            border = DisabledBorderColor;
            text = DisabledForeColor;
        } else {
            fill = BackColor;
            border = FlatAppearance.BorderColor;
            text = ForeColor;
            bool isAccentFill = (ForeColor.R > 235 && ForeColor.G > 235 && ForeColor.B > 235 && (fill.R + fill.G + fill.B) < 520);
            if (_down) {
                fill = isAccentFill ? Mix(fill, Color.Black, 0.16f) : PressBackColor;
            } else if (_hover) {
                fill = isAccentFill ? Mix(fill, Color.White, 0.10f) : HoverBackColor;
                if (!isAccentFill) border = HoverBorderColor;
            }
        }

        float w = Width, h = Height;
        if (w > 2f && h > 2f) {
            using (GraphicsPath outer = UiDraw.RoundedRect(0f, 0f, w, h, Radius))
            using (SolidBrush ob = new SolidBrush(border)) { g.FillPath(ob, outer); }
            using (GraphicsPath inner = UiDraw.RoundedRect(1f, 1f, w - 2f, h - 2f, Math.Max(1f, Radius - 1f)))
            using (SolidBrush ib = new SolidBrush(fill)) { g.FillPath(ib, inner); }
        }

        g.PixelOffsetMode = PixelOffsetMode.Default;
        TextFormatFlags flags = TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter |
                                TextFormatFlags.SingleLine | TextFormatFlags.NoPadding |
                                TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix;
        // 7 参数重载：传入当前填充底色 fill 保证 ClearType 锐利；上偏 1px 修正雅黑中文光学居中
        TextRenderer.DrawText(g, Text, Font, new Rectangle(4, 1, Width - 8, Height - 3), text, fill, flags);
    }
}
public static class ModernFolderPicker {
    // 现代目录选择框：IFileOpenDialog + FOS_PICKFOLDERS（Edge / VS Code 用的那套）
    // 目的：彻底绕开旧版 SHBrowseForFolder（FolderBrowserDialog），后者在 Win10/11 上会同步枚举
    // 桌面/网络/网盘壳扩展整棵树，遇上断开的映射盘或云同步扩展就在 Shell COM 层死锁，连 explorer 一起拖死。
    [ComImport, Guid("DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7"), ClassInterface(ClassInterfaceType.None)]
    private class FileOpenDialogRCW { }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("d57c7288-d4ad-4768-be02-9d969532d960")]
    private interface IFileOpenDialog {
        [PreserveSig] int Show(IntPtr hwndParent);          // IModalWindow
        void SetFileTypes(uint cFileTypes, IntPtr rgFilterSpec);
        void SetFileTypeIndex(uint iFileType);
        void GetFileTypeIndex(out uint piFileType);
        void Advise(IntPtr pfde, out uint pdwCookie);
        void Unadvise(uint dwCookie);
        void SetOptions(uint fos);
        void GetOptions(out uint pfos);
        void SetDefaultFolder(IShellItem psi);
        void SetFolder(IShellItem psi);
        void GetFolder(out IShellItem ppsi);
        void GetCurrentSelection(out IShellItem ppsi);
        void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string pszName);
        void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string pszName);
        void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string pszTitle);
        void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string pszText);
        void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string pszLabel);
        IShellItem GetResult();
        void AddPlace(IShellItem psi, int fdap);
        void SetDefaultExtension([MarshalAs(UnmanagedType.LPWStr)] string pszDefaultExtension);
        void Close(int hr);
        void SetClientGuid(ref Guid guid);
        void ClearClientData();
        void SetFilter(IntPtr pFilter);
        void GetResults(out IntPtr ppenum);
        void GetSelectedItems(out IntPtr ppsai);
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("43826d1e-e718-42ee-bc55-a1e261c37bfe")]
    private interface IShellItem {
        void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
        void GetParent(out IShellItem ppsi);
        void GetDisplayName(uint sigdnName, out IntPtr ppszName);
        void GetAttributes(uint sfgaoMask, out uint psfgaoAttribs);
        void Compare(IShellItem psi, uint hint, out int piOrder);
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    private static extern void SHCreateItemFromParsingName(
        [MarshalAs(UnmanagedType.LPWStr)] string pszPath, IntPtr pbc,
        [MarshalAs(UnmanagedType.LPStruct)] Guid riid,
        [MarshalAs(UnmanagedType.Interface)] out IShellItem ppv);

    // 自测用：只创建对象并读写属性，不弹窗（验证 COM 接口顺序/封送是否正确）
    public static uint Probe() {
        IFileOpenDialog d = (IFileOpenDialog)new FileOpenDialogRCW();
        try {
            uint o; d.GetOptions(out o);
            d.SetTitle("probe");
            uint o2; d.GetOptions(out o2);
            return o2;
        } finally { Marshal.ReleaseComObject(d); }
    }

    // 返回选中目录的绝对路径；用户取消返回 null；任何 COM 失败抛异常（调用方回退旧对话框）
    public static string Pick(IntPtr owner, string title, string initial) {
        IFileOpenDialog d = (IFileOpenDialog)new FileOpenDialogRCW();
        try {
            uint opts;
            d.GetOptions(out opts);
            d.SetOptions(opts | 0x20u | 0x40u | 0x800u);   // PICKFOLDERS | FORCEFILESYSTEM | PATHMUSTEXIST
            if (!string.IsNullOrEmpty(title)) { d.SetTitle(title); }
            if (!string.IsNullOrEmpty(initial)) {
                try {
                    IShellItem start;
                    SHCreateItemFromParsingName(initial, IntPtr.Zero, typeof(IShellItem).GUID, out start);
                    if (start != null) { try { d.SetFolder(start); } finally { Marshal.ReleaseComObject(start); } }
                } catch { }
            }
            int hr = d.Show(owner);
            if (hr != 0) { return null; }                  // 取消
            IShellItem res = d.GetResult();
            if (res == null) { return null; }
            IntPtr psz = IntPtr.Zero;
            try {
                res.GetDisplayName(0x80058000u, out psz);  // SIGDN_FILESYSPATH
                return (psz == IntPtr.Zero) ? null : Marshal.PtrToStringUni(psz);
            } finally {
                if (psz != IntPtr.Zero) { Marshal.FreeCoTaskMem(psz); }
                Marshal.ReleaseComObject(res);
            }
        } finally { Marshal.ReleaseComObject(d); }
    }
}
"@

# ---------------- 系统深色/浅色主题自动检测 ----------------
# 自动读取 Windows「应用模式」；支持环境变量 EP_THEME=dark|light 强制覆盖（测试/截图用）
$script:isDark = $false
if ($env:EP_THEME -eq 'dark') {
    $script:isDark = $true
} elseif ($env:EP_THEME -eq 'light') {
    $script:isDark = $false
} else {
    try {
        $lightVal = (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name 'AppsUseLightTheme' -ErrorAction Stop).AppsUseLightTheme
        if ([int]$lightVal -eq 0) { $script:isDark = $true }
    } catch { }
}

# ---------------- 双主题配色常量 ----------------
if ($script:isDark) {
    $clrBg             = [System.Drawing.Color]::FromArgb(20, 23, 31)     # #14171F 深炭灰画布
    $clrCard           = [System.Drawing.Color]::FromArgb(28, 32, 43)     # #1C202B 卡片表面
    $clrCardEdge       = [System.Drawing.Color]::FromArgb(42, 48, 64)     # #2A3040 卡片细边
    $clrBtnBg          = [System.Drawing.Color]::FromArgb(37, 43, 59)     # #252B3B 次级按钮底
    $clrBtnEdge        = [System.Drawing.Color]::FromArgb(58, 68, 92)     # #3A445C 次级按钮边
    $clrBtnHover       = [System.Drawing.Color]::FromArgb(47, 55, 75)     # #2F374B 悬停底
    $clrBtnHoverEdge   = [System.Drawing.Color]::FromArgb(82, 95, 125)    # #525F7D 悬停边
    $clrBtnPress       = [System.Drawing.Color]::FromArgb(31, 37, 51)     # #1F2533 按下底
    $clrBtnDisBg       = [System.Drawing.Color]::FromArgb(30, 35, 47)     # 禁用底（原 24,28,38 与弹窗底 20,23,31 几乎同色，视觉上像被盖住）
    $clrBtnDisEdge     = [System.Drawing.Color]::FromArgb(48, 56, 74)     # 禁用边（原 38,44,59 太暗，细边看不见）
    $clrBtnDisText     = [System.Drawing.Color]::FromArgb(110, 121, 145)  # 禁用字（原 90,100,122 过淡）
    $clrTrack          = [System.Drawing.Color]::FromArgb(38, 44, 59)     # 进度槽
    $clrTrackEdge      = [System.Drawing.Color]::FromArgb(58, 68, 92)     # 进度槽边
    $clrText           = [System.Drawing.Color]::FromArgb(241, 245, 249)  # #F1F5F9 主文字
    $clrMuted          = [System.Drawing.Color]::FromArgb(148, 163, 184)  # #94A3B8 次要文字
    $clrLogText        = [System.Drawing.Color]::FromArgb(203, 213, 225)  # 日志文字
    $clrAccent         = [System.Drawing.Color]::FromArgb(59, 130, 246)   # #3B82F6 强调蓝
    $clrHeader         = [System.Drawing.Color]::FromArgb(15, 17, 23)     # #0F1117 顶栏
    $clrHeaderLine     = [System.Drawing.Color]::FromArgb(38, 44, 59)
    $clrHeaderBtnBg    = [System.Drawing.Color]::FromArgb(30, 36, 48)
    $clrHeaderBtnEdge  = [System.Drawing.Color]::FromArgb(55, 65, 85)
    $clrHeaderBtnHover = [System.Drawing.Color]::FromArgb(42, 50, 66)
    $clrOnDark         = [System.Drawing.Color]::FromArgb(248, 250, 252)
    $clrOnDarkMuted    = [System.Drawing.Color]::FromArgb(148, 163, 184)
    $clrHeaderAccent   = [System.Drawing.Color]::FromArgb(96, 165, 250)
    $clrWarn           = [System.Drawing.Color]::FromArgb(245, 158, 11)
    $clrBad            = [System.Drawing.Color]::FromArgb(239, 68, 68)
    $clrGo             = [System.Drawing.Color]::FromArgb(34, 197, 94)
} else {
    $clrBg             = [System.Drawing.Color]::FromArgb(241, 244, 248)  # #F1F4F8 柔和冷灰画布
    $clrCard           = [System.Drawing.Color]::White                    # #FFFFFF 纯白卡片
    $clrCardEdge       = [System.Drawing.Color]::FromArgb(220, 226, 234)  # #DCE2EA 卡片细边
    $clrBtnBg          = [System.Drawing.Color]::FromArgb(248, 250, 252)  # #F8FAFC 次级按钮底（与白卡片拉开层次）
    $clrBtnEdge        = [System.Drawing.Color]::FromArgb(203, 213, 225)  # #CBD5E1 清晰按钮边
    $clrBtnHover       = [System.Drawing.Color]::FromArgb(237, 242, 247)  # #EDF2F7 悬停底
    $clrBtnHoverEdge   = [System.Drawing.Color]::FromArgb(148, 163, 184)  # #94A3B8 悬停边
    $clrBtnPress       = [System.Drawing.Color]::FromArgb(226, 232, 240)  # #E2E8F0 按下底
    $clrBtnDisBg       = [System.Drawing.Color]::FromArgb(241, 245, 249)
    $clrBtnDisEdge     = [System.Drawing.Color]::FromArgb(226, 232, 240)
    $clrBtnDisText     = [System.Drawing.Color]::FromArgb(148, 163, 184)
    $clrTrack          = [System.Drawing.Color]::FromArgb(226, 232, 240)  # #E2E8F0 进度槽
    $clrTrackEdge      = [System.Drawing.Color]::FromArgb(203, 213, 225)  # #CBD5E1 进度槽边
    $clrText           = [System.Drawing.Color]::FromArgb(15, 23, 42)     # #0F172A 主文字
    $clrMuted          = [System.Drawing.Color]::FromArgb(100, 116, 139)  # #64748B 次要文字
    $clrLogText        = [System.Drawing.Color]::FromArgb(51, 65, 85)     # #334155 日志文字
    $clrAccent         = [System.Drawing.Color]::FromArgb(37, 99, 235)    # #2563EB 主强调蓝
    $clrHeader         = [System.Drawing.Color]::FromArgb(30, 36, 48)     # #1E2430 深石板顶栏
    $clrHeaderLine     = [System.Drawing.Color]::FromArgb(51, 60, 77)
    $clrHeaderBtnBg    = [System.Drawing.Color]::FromArgb(43, 51, 68)
    $clrHeaderBtnEdge  = [System.Drawing.Color]::FromArgb(71, 85, 105)
    $clrHeaderBtnHover = [System.Drawing.Color]::FromArgb(55, 65, 85)
    $clrOnDark         = [System.Drawing.Color]::FromArgb(248, 250, 252)
    $clrOnDarkMuted    = [System.Drawing.Color]::FromArgb(160, 174, 192)
    $clrHeaderAccent   = [System.Drawing.Color]::FromArgb(147, 197, 253)  # 深顶栏上的高可读浅蓝提示
    $clrWarn           = [System.Drawing.Color]::FromArgb(180, 83, 9)
    $clrBad            = [System.Drawing.Color]::FromArgb(220, 38, 38)
    $clrGo             = [System.Drawing.Color]::FromArgb(22, 163, 74)
}
$clrHover = $clrBtnHover

$fontBase  = New-Object System.Drawing.Font('Microsoft YaHei UI', (FS 9))
$fontSmall = New-Object System.Drawing.Font('Microsoft YaHei UI', (FS 8.25))
$fontTitle = New-Object System.Drawing.Font('Microsoft YaHei UI', (FS 13), [System.Drawing.FontStyle]::Bold)
$fontSub   = New-Object System.Drawing.Font('Microsoft YaHei UI', (FS 8.5))
$fontGroup = New-Object System.Drawing.Font('Microsoft YaHei UI', (FS 9), [System.Drawing.FontStyle]::Bold)
$fontLog   = New-Object System.Drawing.Font('Microsoft YaHei UI', (FS 8.5))
$fontValue = New-Object System.Drawing.Font('Microsoft YaHei UI', (FS 9.5), [System.Drawing.FontStyle]::Bold)

function Apply-FlatBtnTheme($b, [bool]$onHeader = $false) {
    $b.DisabledBackColor   = $clrBtnDisBg
    $b.DisabledBorderColor = $clrBtnDisEdge
    $b.DisabledForeColor   = $clrBtnDisText
    if ($onHeader) {
        $b.HoverBackColor   = $clrHeaderBtnHover
        $b.HoverBorderColor = $clrOnDarkMuted
        $b.PressBackColor   = $clrHeader
    } else {
        $b.HoverBackColor   = $clrBtnHover
        $b.HoverBorderColor = $clrBtnHoverEdge
        $b.PressBackColor   = $clrBtnPress
    }
}

[void][System.Windows.Forms.Application]::EnableVisualStyles()

$form = New-Object System.Windows.Forms.Form
$form.Text = '便携 Edge 面板 v' + $script:panelVersion
$form.FormBorderStyle = 'FixedSingle'
# 关键：显式关掉 WinForms 自带的自动缩放。否则（默认 Font 模式）会与下面的手工 S() 叠加，
# 在 125%/150% 屏上变成二次放大。可用环境变量 EP_UI_SCALE 覆盖缩放比（测尺寸用）。
$form.AutoScaleMode = 'None'
$form.MaximizeBox = $false
$form.ClientSize = New-Object System.Drawing.Size((S 870), (S 676))
$form.StartPosition = 'Manual'
$form.Opacity = 0   # 首帧深色背景与缓存状态全部画完再显形，根治深色模式启动闪白
$form.BackColor = $clrBg
$form.Font = $fontBase
$script:appIcon = $null
try {
    if ($env:EP_EXEPATH -and (Test-Path -LiteralPath $env:EP_EXEPATH)) {
        $script:appIcon = [System.Drawing.Icon]::ExtractAssociatedIcon($env:EP_EXEPATH)
    }
    if (-not $script:appIcon) {
        $icoCand = Join-Path $scriptsDir 'assets\app.ico'
        if (Test-Path -LiteralPath $icoCand) { $script:appIcon = New-Object System.Drawing.Icon($icoCand) }
    }
    if ($script:appIcon) { $form.Icon = $script:appIcon }
} catch { }
$form.SuspendLayout()
$form.Add_HandleCreated({ [ThemeHelper]::ApplyTitleBar($form.Handle, $script:isDark) })
$form.Add_Load({
    $wa0 = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $x0 = $wa0.Left + [int][math]::Max(0, (($wa0.Width - $form.Width) / 2))
    $y0 = $wa0.Top + [int][math]::Max(0, (($wa0.Height - $form.Height) / 2))
    $form.Location = New-Object System.Drawing.Point($x0, $y0)
})

# 关闭窗口时置取消标志：长任务（下载等）在循环里检查它，及时停手让窗口能关
$script:closeRequested = $false
$form.Add_FormClosing({
    $script:closeRequested = $true
    # BeginStop 异步停 Runspace：同步 Stop() 会被卡在 stream.Read 的 IO 阻塞拖住（最多 15 秒）
    if ($script:dlPs) { try { [void]$script:dlPs.BeginStop($null, $null) } catch { } }
    if ($script:chkPs) { try { [void]$script:chkPs.BeginStop($null, $null) } catch { } }
    if ($script:refreshPs) { try { [void]$script:refreshPs.BeginStop($null, $null) } catch { } }
    # 打包中的 7za 是独立进程，Kill 防孤儿继续写 .tmp
    if ($script:backupProc -and -not $script:backupProc.HasExited) { try { $script:backupProc.Kill() } catch { } }
    if ($script:policyWatch) { try { $script:policyWatch.Stop(); $script:policyWatch.Dispose() } catch { } }
    # refreshTimer / chkTimer 的 Tick 里虽有 closeRequested 守卫，但主动停表更干净；
    # 尤其 chkTimer 原先把 IsCompleted 判断放在 closeRequested 之前，任务卡住时会一直空转
    foreach ($tm in @($script:refreshTimer, $script:chkTimer)) { if ($tm) { try { $tm.Stop(); $tm.Dispose() } catch { } } }
    if ($script:logTimer) { try { $script:logTimer.Stop(); $script:logTimer.Dispose() } catch { }; $script:logTimer = $null }
    try { Drain-LogQueue } catch { }
    if ($script:startupPromptTimer) { try { $script:startupPromptTimer.Stop(); $script:startupPromptTimer.Dispose() } catch { }; $script:startupPromptTimer = $null }
    foreach ($tm in @($script:panelProbeDelay, $script:panelProbeTimer)) { if ($tm) { try { $tm.Stop(); $tm.Dispose() } catch { } } }
    $script:panelProbeDelay = $null; $script:panelProbeTimer = $null
    if ($script:panelProbeCancel) { try { $script:panelProbeCancel['Stop'] = $true } catch { } }
    if ($script:panelProbePs) { try { [void]$script:panelProbePs.BeginStop($null, $null) } catch { }; $script:panelProbePs = $null }
    $script:panelProbeRs = $null
    if ($script:ghIconPath) { try { $script:ghIconPath.Dispose() } catch { }; $script:ghIconPath = $null }
    if ($script:appIcon) { try { $script:appIcon.Dispose() } catch { }; $script:appIcon = $null }
})

$header = New-Object System.Windows.Forms.Panel
$header.Dock = 'Top'
$header.Height = S 68
$header.BackColor = $clrHeader
$header.Add_Paint({
    param($s, $e)
    $pen = New-Object System.Drawing.Pen($clrHeaderLine, 1)
    try { $e.Graphics.DrawLine($pen, 0, ($s.Height - 1), $s.Width, ($s.Height - 1)) } finally { $pen.Dispose() }
})
$form.Controls.Add($header)

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = '便携 Edge 面板 v' + $script:panelVersion
$lblTitle.Font = $fontTitle
$lblTitle.ForeColor = $clrOnDark
$lblTitle.AutoSize = $true
$lblTitle.Location = New-Object System.Drawing.Point((S 18), (S 6))
$header.Controls.Add($lblTitle)

# 顶栏轻量入口：与左标题 v1.3.4 底基线对齐（1× 落 y=10，避开下方路径行）；GitHub 左侧采用官方 24 网格矢量 Octocat 并缓存路径
$lnkH = S 20
$lnkY = $lblTitle.Top + [int](($lblTitle.PreferredHeight - $lnkH) / 2) - (S 1)
$lnkRepo = New-Object System.Windows.Forms.Label
$lnkRepo.Text = 'GitHub'
$lnkRepo.Font = $fontSmall
$lnkRepo.ForeColor = $clrOnDarkMuted
$lnkRepo.AutoSize = $false
$lnkRepo.TextAlign = 'MiddleLeft'
$lnkRepo.Padding = New-Object System.Windows.Forms.Padding((S 20), 0, 0, 0)
$lnkRepo.Location = New-Object System.Drawing.Point((S 274), $lnkY)
$lnkRepo.Size = New-Object System.Drawing.Size((S 80), $lnkH)
$lnkRepo.Cursor = 'Hand'
# 官方 GitHub Octicons mark-github-24 精确矢量路径（24 网格圆底镂空版，FillMode=Alternate，一次性构建并缓存至关窗释放）
$script:ghIconPath = & {
    $sz = [float](S 16)
    $k = $sz / 24.0
    $ox = 0.5
    $oy = ([float]$lnkH - $sz) / 2.0 - 0.5
    $ghPath = New-Object System.Drawing.Drawing2D.GraphicsPath
    $ghPath.StartFigure()
    $ghPath.AddBezier(($ox+10.2260*$k), ($oy+17.2840*$k), ($ox+7.2610*$k), ($oy+16.9240*$k), ($ox+5.1720*$k), ($oy+14.7910*$k), ($ox+5.1720*$k), ($oy+12.0280*$k))
    $ghPath.AddBezier(($ox+5.1720*$k), ($oy+12.0280*$k), ($ox+5.1720*$k), ($oy+10.9050*$k), ($ox+5.5760*$k), ($oy+9.6920*$k), ($ox+6.2500*$k), ($oy+8.8840*$k))
    $ghPath.AddBezier(($ox+6.2500*$k), ($oy+8.8840*$k), ($ox+5.9580*$k), ($oy+8.1430*$k), ($ox+6.0030*$k), ($oy+6.5700*$k), ($ox+6.3400*$k), ($oy+5.9190*$k))
    $ghPath.AddBezier(($ox+6.3400*$k), ($oy+5.9190*$k), ($ox+7.2380*$k), ($oy+5.8070*$k), ($ox+8.4510*$k), ($oy+6.2790*$k), ($ox+9.1700*$k), ($oy+6.9290*$k))
    $ghPath.AddBezier(($ox+9.1700*$k), ($oy+6.9290*$k), ($ox+10.0230*$k), ($oy+6.6600*$k), ($ox+10.9220*$k), ($oy+6.5250*$k), ($ox+12.0230*$k), ($oy+6.5250*$k))
    $ghPath.AddBezier(($ox+12.0230*$k), ($oy+6.5250*$k), ($ox+13.1230*$k), ($oy+6.5250*$k), ($ox+14.0220*$k), ($oy+6.6600*$k), ($ox+14.8300*$k), ($oy+6.9070*$k))
    $ghPath.AddBezier(($ox+14.8300*$k), ($oy+6.9070*$k), ($ox+15.5260*$k), ($oy+6.2780*$k), ($ox+16.7620*$k), ($oy+5.8070*$k), ($ox+17.6600*$k), ($oy+5.9190*$k))
    $ghPath.AddBezier(($ox+17.6600*$k), ($oy+5.9190*$k), ($ox+17.9750*$k), ($oy+6.5250*$k), ($ox+18.0200*$k), ($oy+8.0980*$k), ($ox+17.7270*$k), ($oy+8.8610*$k))
    $ghPath.AddBezier(($ox+17.7270*$k), ($oy+8.8610*$k), ($ox+18.4470*$k), ($oy+9.7150*$k), ($ox+18.8280*$k), ($oy+10.8610*$k), ($ox+18.8280*$k), ($oy+12.0280*$k))
    $ghPath.AddBezier(($ox+18.8280*$k), ($oy+12.0280*$k), ($ox+18.8280*$k), ($oy+14.7910*$k), ($ox+16.7390*$k), ($oy+16.8800*$k), ($ox+13.7300*$k), ($oy+17.2620*$k))
    $ghPath.AddBezier(($ox+13.7300*$k), ($oy+17.2620*$k), ($ox+14.4930*$k), ($oy+17.7560*$k), ($ox+15.0100*$k), ($oy+18.8340*$k), ($ox+15.0100*$k), ($oy+20.0690*$k))
    $ghPath.AddLine(($ox+15.0100*$k), ($oy+20.0690*$k), ($ox+15.0100*$k), ($oy+22.4050*$k))
    $ghPath.AddBezier(($ox+15.0100*$k), ($oy+22.4050*$k), ($ox+15.0100*$k), ($oy+23.0790*$k), ($ox+15.5710*$k), ($oy+23.4610*$k), ($ox+16.2450*$k), ($oy+23.1910*$k))
    $ghPath.AddBezier(($ox+16.2450*$k), ($oy+23.1910*$k), ($ox+20.3110*$k), ($oy+21.6410*$k), ($ox+23.5000*$k), ($oy+17.5760*$k), ($ox+23.5000*$k), ($oy+12.5450*$k))
    $ghPath.AddBezier(($ox+23.5000*$k), ($oy+12.5450*$k), ($ox+23.5000*$k), ($oy+6.1880*$k), ($ox+18.3340*$k), ($oy+1.0000*$k), ($ox+11.9780*$k), ($oy+1.0000*$k))
    $ghPath.AddBezier(($ox+11.9780*$k), ($oy+1.0000*$k), ($ox+5.6200*$k), ($oy+1.0000*$k), ($ox+0.5000*$k), ($oy+6.1880*$k), ($ox+0.5000*$k), ($oy+12.5450*$k))
    $ghPath.AddBezier(($ox+0.5000*$k), ($oy+12.5450*$k), ($ox+0.5000*$k), ($oy+17.5310*$k), ($ox+3.6670*$k), ($oy+21.6650*$k), ($ox+7.9350*$k), ($oy+23.2140*$k))
    $ghPath.AddBezier(($ox+7.9350*$k), ($oy+23.2140*$k), ($ox+8.5410*$k), ($oy+23.4390*$k), ($ox+9.1250*$k), ($oy+23.0340*$k), ($ox+9.1250*$k), ($oy+22.4280*$k))
    $ghPath.AddLine(($ox+9.1250*$k), ($oy+22.4280*$k), ($ox+9.1250*$k), ($oy+20.6300*$k))
    $ghPath.AddBezier(($ox+9.1250*$k), ($oy+20.6300*$k), ($ox+8.7833*$k), ($oy+20.7728*$k), ($ox+8.4173*$k), ($oy+20.8489*$k), ($ox+8.0470*$k), ($oy+20.8540*$k))
    $ghPath.AddBezier(($ox+8.0470*$k), ($oy+20.8540*$k), ($ox+6.5640*$k), ($oy+20.8540*$k), ($ox+5.6880*$k), ($oy+20.0460*$k), ($ox+5.0600*$k), ($oy+18.5410*$k))
    $ghPath.AddBezier(($ox+5.0600*$k), ($oy+18.5410*$k), ($ox+4.8130*$k), ($oy+17.9340*$k), ($ox+4.5430*$k), ($oy+17.5750*$k), ($ox+4.0260*$k), ($oy+17.5080*$k))
    $ghPath.AddBezier(($ox+4.0260*$k), ($oy+17.5080*$k), ($ox+3.7560*$k), ($oy+17.4850*$k), ($ox+3.6670*$k), ($oy+17.3730*$k), ($ox+3.6670*$k), ($oy+17.2380*$k))
    $ghPath.AddBezier(($ox+3.6670*$k), ($oy+17.2380*$k), ($ox+3.6670*$k), ($oy+16.9680*$k), ($ox+4.1170*$k), ($oy+16.7670*$k), ($ox+4.5650*$k), ($oy+16.7670*$k))
    $ghPath.AddBezier(($ox+4.5650*$k), ($oy+16.7670*$k), ($ox+5.2170*$k), ($oy+16.7670*$k), ($ox+5.7780*$k), ($oy+17.1710*$k), ($ox+6.3620*$k), ($oy+18.0020*$k))
    $ghPath.AddBezier(($ox+6.3620*$k), ($oy+18.0020*$k), ($ox+6.8120*$k), ($oy+18.6530*$k), ($ox+7.2830*$k), ($oy+18.9450*$k), ($ox+7.8450*$k), ($oy+18.9450*$k))
    $ghPath.AddBezier(($ox+7.8450*$k), ($oy+18.9450*$k), ($ox+8.4060*$k), ($oy+18.9450*$k), ($ox+8.7650*$k), ($oy+18.7430*$k), ($ox+9.2820*$k), ($oy+18.2260*$k))
    $ghPath.AddBezier(($ox+9.2820*$k), ($oy+18.2260*$k), ($ox+9.6640*$k), ($oy+17.8450*$k), ($ox+9.9560*$k), ($oy+17.5080*$k), ($ox+10.2260*$k), ($oy+17.2830*$k))
    $ghPath.CloseFigure()
    $ghPath.FillMode = [System.Drawing.Drawing2D.FillMode]::Alternate
    $ghPath
}
$lnkRepo.Add_Paint({
    param($s, $e)
    if (-not $script:ghIconPath) { return }
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $br = New-Object System.Drawing.SolidBrush($s.ForeColor)
    try { $g.FillPath($br, $script:ghIconPath) } finally { $br.Dispose() }
})
$lnkRepo.Add_Click({ if ($script:panelUpdateRepo) { try { Start-Process ('https://github.com/' + $script:panelUpdateRepo.Trim('/')) } catch { } } })
$lnkRepo.Add_MouseEnter({ $lnkRepo.ForeColor = $clrHeaderAccent; $lnkRepo.Invalidate() })
$lnkRepo.Add_MouseLeave({ $lnkRepo.ForeColor = $clrOnDarkMuted; $lnkRepo.Invalidate() })
$header.Controls.Add($lnkRepo)

$lnkIssues = New-Object System.Windows.Forms.Label
$lnkIssues.Text = '反馈'
$lnkIssues.Font = $fontSmall
$lnkIssues.ForeColor = $clrOnDarkMuted
$lnkIssues.AutoSize = $false
$lnkIssues.TextAlign = 'MiddleLeft'
# 中文「反馈」字形墨迹略高于拉丁「GitHub」：保留 Location.Y +1px 整数对齐，去掉 Padding 避免压缩可用高度
$lnkIssues.Location = New-Object System.Drawing.Point((S 358), ([int]$lnkY + (S 1)))
$lnkIssues.Size = New-Object System.Drawing.Size((S 40), $lnkH)
$lnkIssues.Cursor = 'Hand'
$lnkIssues.Add_Click({ if ($script:panelUpdateRepo) { try { Start-Process ('https://github.com/' + $script:panelUpdateRepo.Trim('/') + '/issues') } catch { } } })
$lnkIssues.Add_MouseEnter({ $lnkIssues.ForeColor = $clrHeaderAccent })
$lnkIssues.Add_MouseLeave({ $lnkIssues.ForeColor = $clrOnDarkMuted })
$header.Controls.Add($lnkIssues)

function Measure-TextWidthDpi([string]$text, [System.Drawing.Font]$font, [switch]$NoPadding) {
    # 宽度测量的唯一入口（「宁宽勿截」语义）：
    #   · 按钮/标签/输入框需要「给多宽才不会截断」→ 用本函数；
    #   · 顶栏链接那种「贴合实际渲染、不能留虚宽」的需求 → 用控件自身 $ctrl.PreferredWidth。
    # 两者结果本来就差 1–3 px（实测 100% DPI：'压缩格式' 56 vs 54），所以不能互相替代。
    # -NoPadding：给 LinkLabel 这类自带内边距的控件用，对应 TextFormatFlags.NoPadding。
    if ([string]::IsNullOrEmpty($text)) { return 0 }
    $flags = [System.Windows.Forms.TextFormatFlags]::Default
    $hasNoPad = $false
    if ($NoPadding -and $script:noPadMeasure) { $flags = $script:noPadMeasure; $hasNoPad = $true }
    $box = New-Object System.Drawing.Size(9999, 9999)
    if ($hasNoPad) {
        $w1 = [System.Windows.Forms.TextRenderer]::MeasureText($text, $font, $box, $flags).Width
    } else {
        $w1 = [System.Windows.Forms.TextRenderer]::MeasureText($text, $font).Width
    }
    try {
        # 按当前系统真实 DPI 修正点制字号宽度：避免 125%/150% 下「点制文字 + 1x 坐标」折行叠字
        $gDpi = $form.CreateGraphics()
        try { $ratio = $gDpi.DpiX / 96.0 } finally { $gDpi.Dispose() }
        if ($ratio -gt 1.01) {
            $fScaled = New-Object System.Drawing.Font($font.FontFamily, [single]($font.SizeInPoints * $ratio), $font.Style)
            try {
                if ($hasNoPad) {
                    $w2 = [System.Windows.Forms.TextRenderer]::MeasureText($text, $fScaled, $box, $flags).Width
                } else {
                    $w2 = [System.Windows.Forms.TextRenderer]::MeasureText($text, $fScaled).Width
                }
                if ($w2 -gt $w1) { $w1 = $w2 }
            } finally { $fScaled.Dispose() }
        }
    } catch { }
    return [int]$w1
}
function Format-MiddleEllipsisPath([string]$path, [System.Drawing.Font]$font, [int]$maxW) {
    # 路径中段省略（保留盘符 + 首段 + 末段，如 D:\App\…\Edge_Portable），实测真实 DPI 宽度确保不越界
    if ([string]::IsNullOrWhiteSpace($path)) { return '' }
    if ((Measure-TextWidthDpi $path $font) -le $maxW) { return $path }
    $parts = @($path.TrimEnd('\') -split '\\')
    if ($parts.Count -ge 4) {
        $cand = $parts[0] + '\' + $parts[1] + '\…\' + $parts[-1]
        if ((Measure-TextWidthDpi $cand $font) -le $maxW) { return $cand }
    }
    if ($parts.Count -ge 3) {
        $cand2 = $parts[0] + '\…\' + $parts[-1]
        if ((Measure-TextWidthDpi $cand2 $font) -le $maxW) { return $cand2 }
    }
    return $path
}
function Enable-DoubleBuffer($c) {
    try {
        $pi = $c.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic')
        if ($pi) { $pi.SetValue($c, $true, $null) }
    } catch { }
}
# 顶栏第二行：路径（左键打开目录）+ 「· 切换目录」（X=20 对齐上方大标题左墨迹，NoPadding 紧贴收口，长路径中段省略+悬停全显）
$script:noPadMeasure = [System.Windows.Forms.TextFormatFlags]::NoPadding -bor [System.Windows.Forms.TextFormatFlags]::NoPrefix
$swLinkW = [int][math]::Max((S 56), ((Measure-TextWidthDpi '切换目录' $fontSub -NoPadding) + (S 2)))
$swSepW = S 8
$subMaxW = (S 404) - $swSepW - $swLinkW - (S 4)
$lblSub = New-Object System.Windows.Forms.Label
$lblSub.Font = $fontSub
$lblSub.ForeColor = $clrOnDarkMuted
$lblSub.AutoSize = $false
$lblSub.AutoEllipsis = $true
$lblSub.UseMnemonic = $false
$lblSub.TextAlign = 'MiddleLeft'
$lblSub.Location = New-Object System.Drawing.Point((S 19), (S 41))
$lblSub.Text = Format-MiddleEllipsisPath $pkgRoot $fontSub ($subMaxW - (S 2))
    $lblSubW = [int][Math]::Min($lblSub.PreferredWidth, $subMaxW)   # 用控件自身渲染上下文量宽，避免 MeasureText 按系统 DPI 放大虚宽
$lblSub.Size = New-Object System.Drawing.Size($lblSubW, (S 20))
$lblSub.Cursor = 'Hand'
$lblSub.Add_Click({
    param($s, $e)
    if ($e -is [System.Windows.Forms.MouseEventArgs] -and $e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
    try { Start-Process explorer.exe -ArgumentList ('"' + $pkgRoot + '"') } catch { }
})
$lblSub.Add_MouseEnter({ $lblSub.ForeColor = $clrHeaderAccent })
$lblSub.Add_MouseLeave({ $lblSub.ForeColor = $clrOnDarkMuted })
$header.Controls.Add($lblSub)

$script:lblSubSep = New-Object System.Windows.Forms.Label
$script:lblSubSep.Text = '·'
$script:lblSubSep.Font = $fontSub
$script:lblSubSep.ForeColor = [System.Drawing.Color]::FromArgb(115, $clrOnDarkMuted)
$script:lblSubSep.AutoSize = $false
$script:lblSubSep.TextAlign = 'MiddleCenter'
$script:lblSubSep.Location = New-Object System.Drawing.Point([int]($lblSub.Right + (S 2)), (S 41))
$script:lblSubSep.Size = New-Object System.Drawing.Size($swSepW, (S 20))
$header.Controls.Add($script:lblSubSep)

$script:btnSwitchPkg = New-Object System.Windows.Forms.Label
$script:btnSwitchPkg.Text = '切换目录'
$script:btnSwitchPkg.Font = $fontSub
$script:btnSwitchPkg.ForeColor = $clrOnDarkMuted
$script:btnSwitchPkg.AutoSize = $false
$script:btnSwitchPkg.TextAlign = 'MiddleLeft'
    $script:btnSwitchPkg.Location = New-Object System.Drawing.Point([int]($script:lblSubSep.Right + (S 2)), ((S 41) + (S 1)))   # 中文墨迹比同 Y 的拉丁高 1px，下移补偿
$script:btnSwitchPkg.Size = New-Object System.Drawing.Size($swLinkW, (S 20))
$script:btnSwitchPkg.Cursor = 'Hand'
$script:btnSwitchPkg.Add_MouseEnter({ if ($script:btnSwitchPkg.Enabled) { $script:btnSwitchPkg.ForeColor = $clrHeaderAccent } })
$script:btnSwitchPkg.Add_MouseLeave({ $script:btnSwitchPkg.ForeColor = $clrOnDarkMuted })
$script:btnSwitchPkg.Add_Click({
    param($s, $e)
    if ($e -is [System.Windows.Forms.MouseEventArgs] -and $e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
    Invoke-SwitchPackageRoot
})
$header.Controls.Add($script:btnSwitchPkg)
if (-not $script:allButtons) { $script:allButtons = @() }
$script:allButtons += $script:btnSwitchPkg

$lblHint = New-Object System.Windows.Forms.Label
$lblHint.Text = '就绪'
$lblHint.Font = $fontSmall
$lblHint.ForeColor = $clrOnDarkMuted
$lblHint.AutoSize = $false
$lblHint.TextAlign = 'MiddleRight'
$lblHint.AutoEllipsis = $true
# 只占标题那一行（Y 10..36）：包根路径长的机器上，路径标签会向右伸到 452 附近，
# 原来 hint 从 Y23 起会与路径行在 Y42..51 重叠（ui-audit 报 21×9px）。
$lblHint.Location = New-Object System.Drawing.Point((S 416), (S 19))
$lblHint.Size = New-Object System.Drawing.Size((S 246), (S 30))
$header.Controls.Add($lblHint)
# 注：「刷新状态」按钮在 New-Btn 定义之后创建（见下方分组区），避免函数未定义

# ---------------- 状态卡 ----------------
$card = New-Object CardPanel
$card.BackColor = $clrCard
$card.Location = New-Object System.Drawing.Point((S 14), (S 80))
$card.Size = New-Object System.Drawing.Size((S 842), (S 76))
$card.BorderColor = $clrCardEdge
$card.Padding = New-Object System.Windows.Forms.Padding((S 6), (S 4), (S 6), (S 4))
$form.Controls.Add($card)

$tbl = New-Object System.Windows.Forms.TableLayoutPanel
$tbl.BackColor = $clrCard
$tbl.Dock = 'Fill'
$tbl.ColumnCount = 6
$tbl.RowCount = 2
$tbl.Padding = New-Object System.Windows.Forms.Padding(0, 0, 0, 0)
for ($c = 0; $c -lt 6; $c++) { [void]$tbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 16.66))) }
[void]$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, (S 24))))
[void]$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$card.Controls.Add($tbl)

function Add-Stat([int]$col, [string]$caption) {
    $c = New-Object System.Windows.Forms.Label
    $c.Text = $caption
    $c.Font = $fontSmall
    $c.ForeColor = $clrMuted
    $c.Dock = 'Fill'
    $c.AutoSize = $false
    $c.TextAlign = 'BottomCenter'
    $tbl.Controls.Add($c, $col, 0)
    $v = New-Object System.Windows.Forms.Label
    $v.Text = '—'
    $v.Font = $fontValue
    $v.ForeColor = $clrText
    $v.Dock = 'Fill'
    $v.AutoSize = $false
    $v.AutoEllipsis = $true
    $v.TextAlign = 'MiddleCenter'
    $tbl.Controls.Add($v, $col, 1)
    return $v
}
$valProg    = Add-Stat 0 '程序文件'
$valProfile = Add-Stat 1 '用户数据'
$valDrm     = Add-Stat 2 'DRM'
$valIni     = Add-Stat 3 '组件更新'
$valSlim    = Add-Stat 4 '可瘦身'
$valCache   = Add-Stat 5 '可清理'

# ---------------- 分组与按钮 ----------------
function New-Group([int]$x, [int]$y, [int]$w, [int]$h, [string]$title) {
    $x = S $x; $y = S $y; $w = S $w; $h = S $h
    $g = New-Object CardPanel
    $g.BackColor = $clrCard
    $g.Location = New-Object System.Drawing.Point($x, $y)
    $g.Size = New-Object System.Drawing.Size($w, $h)
    $g.BorderColor = $clrCardEdge
    $g.Radius = 6
    $t = New-Object System.Windows.Forms.Label
    $t.Text = $title
    $t.Font = $fontGroup
    $t.ForeColor = $clrText
    $t.BackColor = $clrCard
    $t.AutoSize = $true
    $t.Location = New-Object System.Drawing.Point((S 14), (S 11))
    $g.Controls.Add($t)
    $form.Controls.Add($g)
    return $g
}

function New-Btn($parent, [int]$x, [int]$y, [int]$w, [int]$h, [string]$text, [scriptblock]$onClick, [bool]$primary = $false) {
    $x = S $x; $y = S $y; $w = S $w; $h = S $h
    $b = New-Object FlatBtn   # 子类：NotifyDefault 恒 false，杜绝默认按钮 2px 加粗边框
    $b.Text = $text
    $b.Size = New-Object System.Drawing.Size($w, $h)
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.UseVisualStyleBackColor = $false   # 避免系统视觉样式在重绘时覆盖我们设的颜色
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderColor = if ($primary) { $clrAccent } else { $clrBtnEdge }
    $b.FlatAppearance.BorderSize = 1
    if (-not $primary) { $b.FlatAppearance.MouseOverBackColor = $clrHover }
    $b.BackColor = if ($primary) { $clrAccent } else { $clrBtnBg }
    $b.ForeColor = if ($primary) { [System.Drawing.Color]::White } else { $clrText }
    Apply-FlatBtnTheme $b $false
    $b.Cursor = 'Hand'
    $b.Add_Click($onClick)
    Enable-DoubleBuffer $b
    $parent.Controls.Add($b)
    # 统一收集：Set-Busy 全量禁用（防更新/备份中途误点其它写盘按钮造成并发写坏）
    if (-not $script:allButtons) { $script:allButtons = @() }
    $script:allButtons += $b
    return $b
}
function New-Note($parent, [int]$x, [int]$y, [int]$w, [int]$h, [string]$text) {
    $x = S $x; $y = S $y; $w = S $w; $h = S $h
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.Font = $fontSmall
    $l.ForeColor = $clrMuted
    $l.AutoSize = $false
    $l.Size = New-Object System.Drawing.Size($w, $h)
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $parent.Controls.Add($l)
    return $l
}

# 统一 12px 模块间距网格（外边距 14px，左右卡各 415px，中缝 12px，内宽 387px）
$gSlim = New-Group 14 168 415 160 '程序瘦身'
$script:btnSlimAll  = New-Btn $gSlim 14  38 189 28 '一键瘦身' { Invoke-Action 'SlimAll' }
$script:btnSlimOnly = New-Btn $gSlim 212 38 189 28 '仅删文件' { Invoke-Action 'SlimOnly' }
$script:btnIniOff   = New-Btn $gSlim 14  74 189 28 '关闭组件更新' { Invoke-Action 'IniOff' }
$script:btnIniOn    = New-Btn $gSlim 212 74 189 28 '恢复组件更新' { Invoke-Action 'IniOn' }
    $script:noteSlim = New-Note $gSlim 14 108 387 44 '移除语言包与 Copilot、遥测等非核心组件（保留中文/英文语言包）、关闭组件更新并启用多线程下载，核心文件不动。'
    # 「重新对齐」：仅在三合一模式且自检失败时显示（默认隐藏）；位置借用注释行右侧，宽度与其互补
    $script:btnRealign = New-Btn $gSlim 212 108 189 28 '重新对齐' { Invoke-Realign } $false
    # 创建时立刻隐藏：New-Btn 建出来的控件 Visible 默认是 $true，而 Update-StorageStatus 要等到
    # 首帧之后（Apply-Status）才会把它按状态收起来 —— 中间那一帧里它和注释行是重叠的，
    # ui-audit 的 1.25× 就是抓到了这个瞬时态（236×35px「重叠」）。默认值就该等于设计意图。
    $script:btnRealign.Visible = $false

$gUpdate = New-Group 441 168 415 160 'Edge 更新'
$valCurVer = New-Object System.Windows.Forms.Label
$valCurVer.Text = '当前版本：—'
$valCurVer.Font = $fontBase
$valCurVer.ForeColor = $clrText
# 固定尺寸而不是 AutoSize：AutoSize 的高度随字号线性增长，而 Y 间距是固定 22px 基准，
# 125% 下会被撑到 30px 高从而与下一行重叠 3px（ui-audit 实测 124×3px）。
$valCurVer.AutoSize = $false
$valCurVer.Size = New-Object System.Drawing.Size((S 387), (S 22))
$valCurVer.TextAlign = 'MiddleLeft'
$valCurVer.Location = New-Object System.Drawing.Point((S 14), (S 36))
$gUpdate.Controls.Add($valCurVer)
$valNewVer = New-Object System.Windows.Forms.Label
$valNewVer.Text = '最新版本：未检查'
$valNewVer.Font = $fontBase
$valNewVer.ForeColor = $clrMuted
$valNewVer.AutoSize = $false
$valNewVer.Size = New-Object System.Drawing.Size((S 387), (S 22))
$valNewVer.TextAlign = 'MiddleLeft'
$valNewVer.Location = New-Object System.Drawing.Point((S 14), (S 60))
$gUpdate.Controls.Add($valNewVer)
[void](New-Btn $gUpdate 14  84 123 28 '检查更新' { Invoke-Check })
$script:btnUpdate     = New-Btn $gUpdate 146 84 123 28 '下载并更新' { Invoke-UpdateNow $false } $false
$script:btnUpdateSlim = New-Btn $gUpdate 278 84 123 28 '更新并瘦身' { Invoke-UpdateNow $true } $false
$script:btnUpdate.Enabled = $false
$script:btnUpdateSlim.Enabled = $false
[void](New-Note $gUpdate 14 116 387 16 '仅替换本体，或更新后瘦身；便携配置始终保留。')
# 「存储模式」独立入口（待办 #11）：三合一锁在 inbox 版本线，更新按钮会常年置灰，
# 而切模式过去只能从「更新并瘦身」弹窗里进 → 用户被锁死在当前模式。
# 这行显示的是**磁盘实测**的模式（不是 storage-mode.json：多包并存时它会串味）。
$script:lnkStorage = New-Object System.Windows.Forms.Label
$script:lnkStorage.Text = '存储模式：—'
$script:lnkStorage.Font = $fontSmall
$script:lnkStorage.ForeColor = $clrAccent   # 唯一入口，用强调色让它明显可点（2026-12-02 收口后它不再是"静态备注"）
$script:lnkStorage.AutoSize = $false
$script:lnkStorage.TextAlign = 'MiddleLeft'
$script:lnkStorage.Cursor = 'Hand'
$script:lnkStorage.Location = New-Object System.Drawing.Point((S 14), (S 136))
$script:lnkStorage.Size = New-Object System.Drawing.Size((S 387), (S 18))
$script:lnkStorage.Add_MouseEnter({ $script:lnkStorage.ForeColor = $clrAccent })
$script:lnkStorage.Add_MouseLeave({ $script:lnkStorage.ForeColor = $clrAccent })
$script:lnkStorage.Add_Click({
    param($s, $e)
    if ($e -is [System.Windows.Forms.MouseEventArgs] -and $e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
    # 忙碌期（下载/瘦身/备份/切模式）点这里会并发进入切换流程：Label 不在 Set-Busy 的按钮数组里，必须自己挡
    if ($script:isBusy) { Write-Log '当前有任务执行中，请稍后再切换存储模式' 'warn'; return }
    # 还没有便携包时这一行没有可切换的对象：只提示一句，别弹出一个空弹窗
    if ($script:noPackage) { Write-Log '还没有便携包：点「部署并瘦身」装一套之后，才能切换存储模式' 'warn'; return }
    # v1.4.4 这里只写了 Show-StorageModeDialog，**把返回的 @{Ok;Mode} 丢了** —— 点「切换」窗口关掉、什么都没发生。
    # 弹窗只负责选，执行必须显式交给 Invoke-SwitchStorageMode。
    $r = Show-StorageModeDialog
    if ($r -and $r.Ok -and $r.Mode) { [void](Invoke-SwitchStorageMode $r.Mode) }
})
$gUpdate.Controls.Add($script:lnkStorage)

$gCache = New-Group 14 340 415 120 '缓存与备份'
$script:btnClean   = New-Btn $gCache 14  38 123 30 '清理缓存' { Invoke-Action 'Clean' }
$script:btnBackup  = New-Btn $gCache 146 38 123 30 '清理并备份' { Invoke-CleanAndBackup -Force:(([System.Windows.Forms.Control]::ModifierKeys -band [System.Windows.Forms.Keys]::Shift) -ne 0) } $true
$script:btnRestore = New-Btn $gCache 278 38 123 30 '从备份恢复' { Invoke-RestoreBackup }
[void](New-Note $gCache 14 76 387 36 '清理缓存不触碰书签、密码与扩展；备份默认加密，换机时直接点「从备份恢复」。')

$gPolicy = New-Group 441 340 415 120 '策略 / 系统集成'

# 原生 Form / Header 开启双缓冲（CardPanel 已在 C# 构造函数内置 OptimizedDoubleBuffer）
foreach ($c in @($form, $header)) { Enable-DoubleBuffer $c }
$valPolicy = New-Object System.Windows.Forms.Label
$valPolicy.Text = '—'
$valPolicy.Font = $fontBase
$valPolicy.ForeColor = $clrMuted
$valPolicy.AutoSize = $false
$valPolicy.Location = New-Object System.Drawing.Point((S 209), (S 11))
$valPolicy.Size = New-Object System.Drawing.Size((S 192), (S 20))
$valPolicy.TextAlign = 'MiddleRight'
$gPolicy.Controls.Add($valPolicy)
$script:btnPolicy   = New-Btn $gPolicy 14  38 189 30 '打开策略管理' { Open-PolicyGui }
$script:btnRecom    = New-Btn $gPolicy 212 38 189 30 '应用推荐策略' { Apply-RecommendedPolicies } $true
$script:btnDefApps  = New-Btn $gPolicy 14  76 189 30 '设默认浏览器' { Start-EdgeBat 'default-apps-multi-profile.bat' '设默认浏览器' }
$script:btnDefender = New-Btn $gPolicy 212 76 189 30 'Defender 排除' { Start-EdgeBat 'bypass_windows_defender.bat' 'Defender 排除' }
# 顶栏右侧：「更新面板」（预设，有新版绿/无新版灰）+「刷新状态」
$script:btnPanelUpdate = New-Btn $header 672 19 86 30 '更新面板' { Invoke-PanelUpdate }
Apply-FlatBtnTheme $script:btnPanelUpdate $true
$script:btnPanelUpdate.BackColor = $clrHeaderBtnBg
$script:btnPanelUpdate.ForeColor = $clrOnDark
$script:btnPanelUpdate.FlatAppearance.BorderColor = $clrHeaderBtnEdge

$script:btnRefresh = New-Btn $header 768 19 88 30 '刷新状态' { Update-StatusAsync }
Apply-FlatBtnTheme $script:btnRefresh $true
$script:btnRefresh.BackColor = $clrHeaderBtnBg
$script:btnRefresh.ForeColor = $clrOnDark
$script:btnRefresh.FlatAppearance.BorderColor = $clrHeaderBtnEdge
# ---------------- 悬停说明 ----------------
$script:tip = New-Object System.Windows.Forms.ToolTip
$script:tip.AutoPopDelay = 15000
$script:tip.InitialDelay = 350
$script:tip.ReshowDelay = 200
$script:tip.SetToolTip($valProg,   "程序目录（Edge\<版本号>）里的文件数与体积")
$script:tip.SetToolTip($valSlim,   "瘦身还能删掉多少：文件数与体积。显示「已瘦身」表示已经裁过")
$script:tip.SetToolTip($valProfile,"Data 目录下的组件目录数与总体积（不含程序文件）")
$script:tip.SetToolTip($valDrm,    "是否已下载 WidevineCdm（DRM 组件）。没有就播不了受版权保护的视频")
$script:tip.SetToolTip($valIni,    "是否禁止 Edge 自动下载组件。关掉后体积不会再悄悄涨回去")
$script:tip.SetToolTip($script:btnSlimAll, "删除语言包与 Copilot、遥测等非核心组件，关闭组件更新并启用多线程下载，核心运行文件一律保留")
$script:tip.SetToolTip($valCache,  "常规清理预计可释放体积（含包根目录 Cache\、GPU/着色器缓存、诊断指标与崩溃转储等）")
$script:tip.SetToolTip($script:btnBackup, "清理缓存并备份用户数据（支持加密、保留份数与目录设置，可选附带面板本体或 Edge 本体）")
$script:tip.SetToolTip($script:btnRestore, "从备份包恢复用户数据；含 Edge 本体的完整包可一并恢复程序目录")
$script:tip.SetToolTip($lblSub, ('单击在资源管理器中打开目录：' + $pkgRoot))
$script:tip.SetToolTip($script:btnSwitchPkg, ('切换管理的便携 Edge 目录（当前：' + $pkgRoot + '）'))
$script:tip.SetToolTip($lnkRepo, "打开 GitHub 项目主页：源码、版本历史与已知说明")
$script:tip.SetToolTip($lnkIssues, "打开 GitHub Issues 问题列表（可先查看已有记录，避免重复提交）")
$script:tip.SetToolTip($script:btnPanelUpdate, "检查并更新面板本体（有新版变绿，支持直连与镜像站下载并校验 SHA256）")
$script:tip.SetToolTip($script:btnRefresh, "刷新上方全部状态卡与可清理体积")
$script:tip.SetToolTip($script:btnUpdate,     "仅替换 Edge 本体文件（保留 chrome++.ini 等便携配置），不删语言包与组件")
$script:tip.SetToolTip($script:btnUpdateSlim, "替换 Edge 本体后自动执行一键瘦身（删非核心组件 + 关组件更新 + 开多线程下载）")
$script:tip.SetToolTip($script:btnPolicy,     "打开 Edge 策略管理界面（已汉化并适配深浅色模式，可逐条查看或微调）")
$script:tip.SetToolTip($script:btnDefApps,    "把本便携版注册为系统默认浏览器（需一次 UAC 确认），完成后打开系统「默认应用」页让你确认")
$script:tip.SetToolTip($script:btnDefender,   "把 Edge 目录加入 Defender 排除项，避免实时扫描拖慢启动（不含 Data / Cache，不影响系统其它软件）")
$script:tip.SetToolTip($script:btnRecom,   ('将内置 ' + $script:baselineCount + ' 条主策略与 ' + $script:baselineSubCount + ' 条子键项写入隔离注册表键（需 UAC），同步推荐项并保留其它自定义项'))



# ---------------- R10：没有 Edge 包时的降级态 ----------------
$script:pkgButtons = @($script:btnSlimAll, $script:btnSlimOnly, $script:btnIniOff, $script:btnIniOn, $script:btnClean, $script:btnBackup, $script:btnDefApps, $script:btnDefender, $script:chkMetrics, $script:btnRealign)
if ($script:noPackage) {
    foreach ($b in $script:pkgButtons) {
        if ($b) { $b.Enabled = $false }
    }
    foreach ($l in @($valProg, $valProfile, $valDrm, $valIni, $valSlim, $valCache)) { $l.Text = '—'; $l.ForeColor = $clrMuted }
}
# ---------------- 日志 ----------------
$logCard = New-Object CardPanel
$logCard.BackColor = $clrCard
$logCard.Location = New-Object System.Drawing.Point((S 14), (S 472))
$logCard.Size = New-Object System.Drawing.Size((S 842), (S 190))
$logCard.BorderColor = $clrCardEdge
$logCard.Padding = New-Object System.Windows.Forms.Padding((S 10), (S 8), (S 10), (S 8))
$form.Controls.Add($logCard)

$log = New-Object System.Windows.Forms.RichTextBox
$log.Multiline = $true
$log.ScrollBars = [System.Windows.Forms.RichTextBoxScrollBars]::Vertical
$log.ReadOnly = $true
$log.DetectUrls = $false
$log.HideSelection = $false
$log.BorderStyle = 'None'
$log.BackColor = $clrCard
$log.ForeColor = $clrLogText
$log.Add_HandleCreated({ [ThemeHelper]::ApplyDarkScroll($log.Handle, $script:isDark) })
$log.Font = $fontLog
$log.Dock = 'Fill'
$logCard.Controls.Add($log)

# 自适应高度：1:1 按 DPI 放大后，小屏（如 1536×864 @125%）上窗口会高于工作区、压到任务栏下面。
# 只在"放不下"时收缩，且只缩日志区（弹性元素），其余布局不动。
$wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$wantH = (S 676)
$maxH = $wa.Height - (S 28)
if ($maxH -lt $wantH) {
    $form.ClientSize = New-Object System.Drawing.Size((S 870), $maxH)
    $logTop = (S 472)
    $logH = $maxH - $logTop - (S 14)
    if ($logH -lt (S 80)) { $logH = (S 80) }
    $logCard.Size = New-Object System.Drawing.Size((S 842), $logH)
}

# ---------------- 日志 / 忙碌态 ----------------
# 日志发射在 core\log.ps1（零 UI）；渲染在本行下方 dot-source 的 ui\log-view.ps1。
# 顺序要求：$log 控件已创建，且主题色 $clrMuted / $clrLogText / $clrBad / $clrGo 已定义。
$script:pickedRestoreDir = ''   # 恢复弹窗里手动选的目录（用于记忆上次选择）

. (Join-Path $scriptsDir 'ui\log-view.ps1')

function Set-Busy([bool]$busy, [string]$msg = '') {
    # 全量按钮禁用/恢复（含次级按钮与策略组——更新删目录期间误点会并发写坏）
    $script:isBusy = $busy
    foreach ($b in $script:allButtons) {
        if ($b) { $b.Enabled = (-not $busy) -and (($b -ne $script:btnUpdate -and $b -ne $script:btnUpdateSlim) -or $script:updateAvailable) }
    }
    # R10：没有 Edge 包时，这些按钮即使在"空闲"态也必须保持禁用
    if ($script:noPackage -and $script:pkgButtons) {
        foreach ($b in $script:pkgButtons) { if ($b) { $b.Enabled = $false } }
    }
    $lblHint.Text = if ($busy) { $msg } else { '就绪' }
    $lblHint.ForeColor = if ($busy) { $clrHeaderAccent } else { $clrOnDarkMuted }
    $form.Invalidate($true)
    $form.Update()
    [System.Windows.Forms.Application]::DoEvents()
}


# ---------------- 状态刷新 ----------------

function Apply-Status([string]$payloadJson, [switch]$FromCache) {
    # 没有 Edge 包时不要把 EXE 目录的数字当状态显示（R10）
    if ($script:noPackage) {
        foreach ($l in @($valProg, $valProfile, $valDrm, $valIni, $valSlim, $valCache)) { $l.Text = '—'; $l.ForeColor = $clrMuted }
        # 空目录也要把「当前版本」刷成未安装：否则切到空目录后这一行还挂着旧版本号（2026-12-01）
        $valCurVer.Text = '当前版本：' + (Get-LocalVersion)
        Update-StorageStatus
        return
    }
    # 统一入口：把后台/同步拿到的 {status, cacheMB} 落到界面上
    try {
        $p = $payloadJson | ConvertFrom-Json
        $s = $p.status | ConvertFrom-Json
        if (-not $s) { throw '状态为空' }
        $valProg.Text = "{0} 个`r`n{1} MB" -f $s.ProgFiles, [int][math]::Round($s.ProgMB)
        $valSlim.Text = if ($s.SlimCount -eq 0) { '已瘦身' } else { "{0} 个`r`n{1} MB" -f $s.SlimCount, [int][math]::Round($s.SlimMB) }
        $valSlim.ForeColor = if ($s.SlimCount -eq 0) { $clrGo } else { $clrWarn }
        $valProfile.Text = "{0} 目录`r`n{1} MB" -f $s.DataDirs, [int][math]::Round($s.DataMB)
        $valDrm.Text = if ($s.HasCdm) { '可用' } else { '不可用' }
        $valDrm.ForeColor = if ($s.HasCdm) { $clrText } else { $clrBad }
        $valIni.Text = if ($s.IniOff) { '已关闭' } else { '开启' }
        $valIni.ForeColor = if ($s.IniOff) { $clrGo } else { $clrText }
        Update-StorageStatus
        $valCurVer.Text = '当前版本：' + (Get-LocalVersion)
        Set-SlimAllState ($s.SlimCount -eq 0 -and $s.IniOff)
        if ($p.cacheMB) { $valCache.Text = "{0} MB" -f $p.cacheMB } else { $valCache.Text = '—' }
        $cacheNum = 0.0
        if ($p.cacheMB -and [double]::TryParse([string]$p.cacheMB, [ref]$cacheNum)) {
            $valCache.ForeColor = if ($cacheNum -gt 500) { $clrBad } else { $clrText }   # 只有 >500MB 才标红
        } else { $valCache.ForeColor = $clrText }
        Set-CleanButtonState ($cacheNum -gt 500)
        $bkSame = ($p.PSObject.Properties.Name -contains 'backupUpToDate') -and [bool]$p.backupUpToDate
        Set-BackupButtonState (-not $bkSame)
        Update-PolicyCount
        # 只在内容变化时落盘：Add_Shown 从缓存读进来那次是"读→解析→原样写回"，纯无谓 I/O
        try {
            $cf = Get-StatusCachePath
            $oldText = if (Test-Path -LiteralPath $cf) { [System.IO.File]::ReadAllText($cf, [System.Text.Encoding]::UTF8) } else { '' }
            if ($oldText -ne $payloadJson) {
                [System.IO.File]::WriteAllText($cf, $payloadJson, (New-Object System.Text.UTF8Encoding($false)))
            }
        } catch { Write-Log ('状态缓存写入失败（不影响使用，下次刷新会重算）：' + $_.Exception.Message) 'info' -Det }
        # 关键文件静默体检：全在就一个字不写，缺了才提示（每次运行最多一条，避免刷屏）
        if (-not $script:essentialChecked) {
            $script:essentialChecked = $true
            try {
                $es = Test-EssentialSet $edgeRoot
                if ($es.Required.Count -gt 0) {
                    Write-Log ('关键文件缺失（必需）：' + ($es.Required -join '、') + ' —— 程序可能起不来，可点「下载并更新」修复') 'err'
                } elseif ($es.Feature.Count -gt 0) {
                    Write-Log ('功能件缺失：' + ($es.Feature -join '、') + '（不影响启动；升级到上游新版通常会自动补回）') 'warn'
                }
            } catch { }
        }
        # 缓存回放（启动首帧）时的 EdgeRunning 是上次的旧值，不能当实时状态报出来
        if (-not $FromCache -and $s.EdgeRunning -gt 0) {
            Write-Log ('本包 Edge 正在运行（' + $s.EdgeRunning + ' 个进程），瘦身/清理/更新会被拒绝') 'warn'
        }
        Update-UpdateBtnText
    } catch {
        Write-Log ('刷新状态失败：' + $_.Exception.Message) 'err'
    }
}

$script:statusScript = Build-StatusScript

$script:downloadScript = @'
param([string[]]$Mirrors, [string]$PartPath, [string]$ZipPath, [string]$ProgressPath)
# 后台下载：先给每个源测速（各拉 1MB），按实测速度排序后再下，越快越先；支持 Range 断点续传。
# 进度写 JSON 文件供界面读取——不在 UI 线程做任何阻塞 IO。
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.Net.Http
$PROBE = 1048576   # 每源测速取样 1MB

function Save-Progress([hashtable]$h) {
    try { [System.IO.File]::WriteAllText($ProgressPath, ($h | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false))) } catch { }
}

# ---------- 1. 前两个源各做一段 1MB 测速（2 秒上限），其余留作换源兜底 ----------
$scores = @{}
$httpOnly = @($Mirrors | Where-Object { $_ -match '^https?://' })
if ($httpOnly.Count -gt 0) {
    Save-Progress @{ phase = 'speedtest'; msg = '测速中'; src = ''; recv = [long]0; total = [long]0 }
    $deadline = (Get-Date).AddSeconds(10)
    foreach ($u in ($httpOnly | Select-Object -First 2)) {   # 只测前 2 个，其余当换源兜底
        if ((Get-Date) -gt $deadline) { $scores[$u] = 0.0; continue }
        $best = 0.0
        foreach ($startByte in @(0)) {   # 单段采样（2 秒上限）
            $got = 0
            try {
                $req = [System.Net.HttpWebRequest]::Create($u)
                $req.UserAgent = 'EdgePanel/1.0'
                $req.Timeout = 5000
                $req.ReadWriteTimeout = 2500
                $req.AllowAutoRedirect = $true
                $req.AddRange([long]$startByte, [long]($startByte + $PROBE - 1))
                $sw = [Diagnostics.Stopwatch]::StartNew()
                $resp = $req.GetResponse()
                $stream = $resp.GetResponseStream()
                $buf = New-Object byte[] (128 * 1024)
                try {
                    while ($got -lt $PROBE) {
                        $n = $stream.Read($buf, 0, [Math]::Min($buf.Length, $PROBE - $got))
                        if ($n -le 0) { break }
                        $got += $n
                        if ($sw.Elapsed.TotalSeconds -gt 2.0) { break }
                    }
                } catch { }
                $secs = [math]::Max(0.05, $sw.Elapsed.TotalSeconds)
                $spd = ($got / 1048576) / $secs
                if ($spd -gt $best) { $best = $spd }
                try { $stream.Dispose(); $resp.Close() } catch { }
            } catch { }
            if ($best -ge 0.8) { break }
        }
        $scores[$u] = [math]::Round($best, 2)
    }
    $speedLine = ($httpOnly | ForEach-Object { ([uri]$_).Host + '=' + $scores[$_] + 'MB/s' }) -join '  '
    Save-Progress @{ phase = 'speedtest'; msg = ('测速完成：' + $speedLine); src = ''; recv = [long]0; total = [long]0 }
}
# 速度高的排前面；测不到速度（0）的按原始顺序垫后（加 Idx 保证 PS 5.1 非稳定排序不打乱同分项）
    $ranked = @()
    $idx = 0
    foreach ($u in $Mirrors) {
        $ranked += [pscustomobject]@{ Url = $u; Score = $(if ($scores.ContainsKey($u)) { $scores[$u] } else { 0.0 }); Idx = $idx }
        $idx++
    }
    $ordered = @($ranked | Sort-Object @{E='Score';Descending=$true}, @{E='Idx';Ascending=$true} | ForEach-Object { $_.Url })
$speedText = ($ordered | ForEach-Object {
    $s = if ($scores.ContainsKey($_)) { $scores[$_] } else { 0 }
    ([uri]$_).Host + ' ' + $s + ' MB/s'
}) -join ' | '
Save-Progress @{ phase = 'speedtest'; msg = ('测速完成：' + $speedText); src = ''; recv = [long]0; total = [long]0 }

# ---------- 2. 按速度顺序下载 ----------
$err = ''
foreach ($u in $ordered) {
    $hostName = if ($u -match '^https?://') { ([uri]$u).Host } else { '本地文件' }
    try {
        $have = if (Test-Path -LiteralPath $PartPath) { (Get-Item -LiteralPath $PartPath).Length } else { [long]0 }
        $req = [System.Net.HttpWebRequest]::Create($u)
        if ($req -is [System.Net.HttpWebRequest]) {
            $req.UserAgent = 'EdgePanel/1.0'
            $req.Timeout = 15000
            $req.ReadWriteTimeout = 15000
            $req.AllowAutoRedirect = $true
            if ($have -gt 0) { $req.AddRange($have) }
        }
        Save-Progress @{ phase = 'download'; src = $hostName; recv = $have; total = [long]0; msg = '连接中' }

        $resp = $req.GetResponse()
        $isPartial = if ($req -is [System.Net.HttpWebRequest]) { $resp.StatusCode -eq [System.Net.HttpStatusCode]::PartialContent } else { $true }
        if ($have -gt 0 -and -not $isPartial) {
            $have = 0
            Remove-Item -LiteralPath $PartPath -Force -ErrorAction SilentlyContinue
        }
        $totalBytes = if ($resp.ContentLength -gt 0) { $have + $resp.ContentLength } else { [long]0 }
        $fs = [System.IO.File]::Open($PartPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write)
        $stream = $resp.GetResponseStream()
        $buf = New-Object byte[] (256 * 1024)
        $done = [long]$have
        $lastSave = 0.0
        $sw = [Diagnostics.Stopwatch]::StartNew()
        try {
            while ($true) {
                $n = $stream.Read($buf, 0, $buf.Length)
                if ($n -le 0) { break }
                $fs.Write($buf, 0, $n)
                $done += $n
                if (($sw.Elapsed.TotalMilliseconds - $lastSave) -ge 400) {
                    $lastSave = $sw.Elapsed.TotalMilliseconds
                    $spd = [math]::Round((($done - $have) / 1MB) / [math]::Max(1.0, $sw.Elapsed.TotalSeconds), 2)
                    Save-Progress @{ phase = 'download'; src = $hostName; recv = $done; total = $totalBytes; spd = $spd; msg = '下载中' }
                }
            }
        } finally {
            $fs.Dispose()
            try { $stream.Dispose() } catch { }
            try { $resp.Close() } catch { }
        }
        $finalLen = (Get-Item -LiteralPath $PartPath).Length
        if ($totalBytes -gt 0 -and $finalLen -ne $totalBytes) {
            throw ('下载不完整：' + $finalLen + ' / ' + $totalBytes + ' 字节')
        }
        Move-Item -LiteralPath $PartPath -Destination $ZipPath -Force
        Save-Progress @{ phase = 'download'; src = $hostName; recv = $finalLen; total = $finalLen; msg = '完成' }
        return (@{ ok = $true; src = $hostName; bytes = $finalLen; speed = $speedText; error = '' } | ConvertTo-Json -Compress)
    } catch {
        $err = $_.Exception.Message
        $kept = if (Test-Path -LiteralPath $PartPath) { (Get-Item -LiteralPath $PartPath).Length } else { 0 }
        Save-Progress @{ phase = 'download'; src = $hostName; recv = $kept; total = [long]0; msg = ('换源：' + $err) }
    }
}
return (@{ ok = $false; src = ''; bytes = 0; speed = $speedText; error = $err } | ConvertTo-Json -Compress)
'@

$script:refreshTimer = New-Object System.Windows.Forms.Timer
$script:refreshTimer.Interval = 150
$script:refreshPs = $null
$script:refreshHandle = $null

function Set-RefreshBusy([bool]$busy) {
    # 刷新按钮解锁需叠加 isBusy 守卫：后台刷新若在其它长任务中途结束，
    # 不能提前解开 Set-Busy 锁定的按钮
    if ($script:btnRefresh) { $script:btnRefresh.Enabled = (-not $busy) -and (-not $script:isBusy) }
    # 忙碌时不覆盖 $lblHint（别冲掉下载/备份进度提示）；非忙碌正常显示刷新中/就绪
    if (-not $script:isBusy) {
        $lblHint.Text = if ($busy) { '刷新中…' } else { '就绪' }
        $lblHint.ForeColor = if ($busy) { $clrHeaderAccent } else { $clrOnDarkMuted }
    }
    [System.Windows.Forms.Application]::DoEvents()
}

function Set-BtnState($btn, [bool]$on, [System.Drawing.Color]$onColor, [string]$text = '') {
    # 按钮状态统一切换：on=强调色实心白字，off=白底灰边（三处状态函数共用这一份实现）
    if (-not $btn) { return }
    if ($on) {
        $btn.BackColor = $onColor
        $btn.ForeColor = [System.Drawing.Color]::White
        $btn.FlatAppearance.BorderColor = $onColor
    } else {
        $btn.BackColor = $clrBtnBg
        $btn.ForeColor = $clrText
        $btn.FlatAppearance.BorderColor = $clrBtnEdge
    }
    if ($text) { $btn.Text = $text }
}

function Update-UpdateBtnText {
    <#  两个更新按钮的文案随「是否已安装」切换：空目录说「部署」，已安装说「更新」。
        5 字宽不变（部署/更新 同宽），不破 123px 布局。 #>
    $fresh = [bool]$script:noPackage
    if ($script:btnUpdate) {
        $script:btnUpdate.Text = if ($fresh) { '下载并部署' } else { '下载并更新' }
    }
    if ($script:btnUpdateSlim) {
        $hl = ($script:btnUpdateSlim.BackColor -eq $clrGo)
        $script:btnUpdateSlim.Text = if ($fresh) { if ($hl) { '部署并瘦身 →' } else { '部署并瘦身' } }
                                     else { if ($hl) { '更新并瘦身 →' } else { '更新并瘦身' } }
    }
}

function Set-UpdateHighlight([bool]$on) {
    # 有新版：按钮变绿并解锁；没新版/查询失败：恢复普通样式并锁回
    if (-not $script:btnUpdateSlim) { return }
    $fresh = [bool]$script:noPackage
    $txtSlim = if ($fresh) { if ($on) { '部署并瘦身 →' } else { '部署并瘦身' } }
               else { if ($on) { '更新并瘦身 →' } else { '更新并瘦身' } }
    if ($script:btnUpdate) { $script:btnUpdate.Text = if ($fresh) { '下载并部署' } else { '下载并更新' } }
    Set-BtnState $script:btnUpdateSlim $on $clrGo $txtSlim
    # 静默自动检查不会走 Set-Busy，所以这里必须自己把按钮解锁/锁回；但长任务进行中（isBusy）不许提前解锁
    if (-not $script:isBusy) {
        if ($script:btnUpdate) { $script:btnUpdate.Enabled = $on }
        $script:btnUpdateSlim.Enabled = $on
    }
}

function Set-CleanButtonState([bool]$highlight) {
    Set-BtnState $script:btnClean $highlight $clrAccent
}

function Set-BackupButtonState([bool]$needBackup) {
    # 用户数据相对上次备份有变化 → 蓝色引导；一致（无需重复备份）→ 常规灰色
    Set-BtnState $script:btnBackup $needBackup $clrAccent
}

function Set-SlimAllState([bool]$allDone) {
    # 已经「删过文件 + 组件更新已关闭」→ 按钮用普通底色；否则蓝色引导
    if (-not $script:btnSlimAll) { return }
    $wantBack = if ($allDone) { $clrBtnBg } else { $clrAccent }
    $wantBorder = if ($allDone) { $clrBtnEdge } else { $clrAccent }
    if ($script:btnSlimAll.BackColor -eq $wantBack -and $script:btnSlimAll.FlatAppearance.BorderColor -eq $wantBorder) { return }
    Set-BtnState $script:btnSlimAll (-not $allDone) $clrAccent
}

function Confirm-Action([string]$title, [string]$message) {
    # 统一走自绘深色确认框（确定=绿色 primary）；-RunOnce 自测直接放行
    return (Show-DialogAsk $title $message '确定' '取消')
}


function Update-StatusAsync {
    # 状态与缓存体积都在后台算，界面不再"顿一下"
    if ($script:refreshHandle) { Write-Log '状态正在刷新中，请稍候…' 'warn'; return }

    Set-RefreshBusy $true
    $script:refreshPs = [powershell]::Create()
    [void]$script:refreshPs.AddScript($script:statusScript)
    $script:refreshHandle = $script:refreshPs.BeginInvoke()
    $script:refreshTimer.Start()
}

$script:refreshTimer.Add_Tick({
    # 关窗瞬间 DoEvents 里 Timer 仍可能 Tick：BeginStop 后 EndInvoke 会抛
    # PipelineStoppedException 并误走 Write-Log——直接停表退出
    if ($script:closeRequested -or $form.IsDisposed) { $script:refreshTimer.Stop(); return }
    if (-not $script:refreshHandle -or -not $script:refreshHandle.IsCompleted) { return }
    $script:refreshTimer.Stop()
    $text = ''
    try {
        $out = $script:refreshPs.EndInvoke($script:refreshHandle)
        $text = ($out | Where-Object { $_ -is [string] } | Select-Object -Last 1)
    } catch {
        Write-Log ('后台刷新失败：' + $_.Exception.Message) 'err'
    } finally {
        if ($script:refreshPs) { $script:refreshPs.Dispose() }
        $script:refreshPs = $null
        $script:refreshHandle = $null
        Set-RefreshBusy $false
    }
    if ($text) {
        Start-LogBlock
        try { Apply-Status $text; Write-Log '状态已刷新' 'ok' } finally { End-LogBlock }
    }
    if ($script:pendingAutoCheck) {
        $script:pendingAutoCheck = $false
        Invoke-Check $true   # 静默检查：不打断用户操作，也不闪按钮
    }
})

function Update-Status {
    # 同步版：只在 -RunOnce 自测里用，直接跑与后台同一份脚本，避免两处命令漂移
    try {
        $payload = & ([scriptblock]::Create($script:statusScript)) | Select-Object -Last 1
        if (-not $payload) { throw '没拿到状态' }
        Apply-Status $payload
    } catch {
        Write-Log ('刷新状态失败：' + $_.Exception.Message) 'err'
    }
}


function Import-PolicyReg([string]$regFile, [string]$okLog = '策略导入完成', [string]$EdgeDir = '') {
    # 唯一实现：经 UAC helper 导入策略键并解析结果（策略键对普通用户只读，必须提权）
    # 临时文件名不可预测（GUID 片段）：%TEMP% 里预置同名文件无法劫持提权 helper
    $stamp = ([guid]::NewGuid().ToString('N')).Substring(0, 12)
    $helper = Join-Path $env:TEMP ('edgepanel-import-' + $stamp + '.ps1')
    $result = Join-Path $env:TEMP ('edgepanel-import-result-' + $stamp + '.txt')
    $helperCode = @'
param([string]$RegFile, [string]$ResultFile, [string]$EdgeDir)
$lines = New-Object System.Collections.Generic.List[string]
try {
    $out2 = & reg.exe import $RegFile 2>&1
    if ($LASTEXITCODE -eq 0) { $lines.Add('RESULT: OK') }
    else { $lines.Add('RESULT: FAIL ' + (($out2 | Out-String).Trim())) }
    # 同一次提权里顺手补 AppContainer 目录权限（幂等，零额外 UAC）
    if ($EdgeDir -and (Test-Path -LiteralPath $EdgeDir)) {
        $null = & icacls.exe $EdgeDir /grant '*S-1-15-2-1:(OI)(CI)(RX)' '*S-1-15-2-2:(OI)(CI)(RX)' 2>&1
    }
} catch {
    $lines.Add('RESULT: FAIL ' + $_.Exception.Message)
} finally {
    [System.IO.File]::WriteAllLines($ResultFile, $lines, (New-Object System.Text.UTF8Encoding($true)))
}
'@
    $ok = $false
    try {
        [System.IO.File]::WriteAllText($helper, $helperCode, (New-Object System.Text.UTF8Encoding($true)))
        if (Test-Path -LiteralPath $result) { Remove-Item -LiteralPath $result -Force -ErrorAction SilentlyContinue }
        Write-Log '正在请求管理员权限（UAC）以写入策略键…'
        try {
            $psi = @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $helper + '"'),
                '-RegFile', ('"' + $regFile + '"'), '-ResultFile', ('"' + $result + '"'),
                '-EdgeDir', ('"' + $EdgeDir + '"')
            )
            Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') `
                -ArgumentList $psi -Verb RunAs -WindowStyle Hidden -Wait | Out-Null
        } catch {
            Write-Log ('已取消（UAC 未确认）：' + $_.Exception.Message) 'warn'
            return $false
        }
        if (-not (Test-Path -LiteralPath $result)) {
            Write-Log '没有拿到导入结果，请检查 UAC 是否被拒绝' 'err'
        } else {
            foreach ($line in [System.IO.File]::ReadAllLines($result, [System.Text.Encoding]::UTF8)) {
                if ($line -like 'RESULT: OK*') { Write-Log $okLog 'ok'; $ok = $true }
                elseif ($line -like 'RESULT: FAIL*') { Write-Log ('策略导入失败：' + $line.Substring(13).Trim()) 'err' }
            }
        }
        return $ok
    } finally {
        # 成功 / 失败 / 中途抛异常，三个临时文件（helper、result、regFile）都必须清掉
        Remove-Item -LiteralPath $helper, $result, $regFile -Force -ErrorAction SilentlyContinue
    }
}

function Apply-RecommendedPolicies([switch]$SkipConfirm) {
    # 把内嵌的推荐策略基线写成临时 .reg，经 UAC helper 直接写注册表（条数以基线文件为准）
    $baselineFile = Join-Path $scriptsDir 'EdgePolicyBaseline.json'
    if (-not (Test-Path -LiteralPath $baselineFile)) { Write-Log ('找不到策略基线：' + $baselineFile) 'err'; return }
    try {
        $baseline = [System.IO.File]::ReadAllText($baselineFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    } catch {
        Write-Log ('策略基线解析失败：' + $_.Exception.Message) 'err'; return
    }
    # 该写哪些条目：唯一实现见 _Common 的 Get-ActiveBaselineRecords
    $activeRecs = Get-ActiveBaselineRecords $baseline
    # 需要顺手清掉旧值的（基线里标了 remove 的条目）
    $dropRecs = @($baseline | Where-Object { $_ -and $_.remove })
    $mainCount = @($activeRecs | Where-Object { -not $_.sub }).Count
    $subCount  = @($activeRecs | Where-Object { $_.sub }).Count

    # 调用方（更新收尾 / 恢复收尾）已经问过"要不要应用"，这里不再重复确认，免得连点两次才见到 UAC
    if (-not $SkipConfirm) {
        $ok = Confirm-Action '应用推荐策略' ("将把推荐的 " + $mainCount + " 条主策略 + " + $subCount + " 条子键项写入注册表（同步推荐项并保留其它自定义项）。`r`n`r`n因为策略键只有管理员能写，会弹一次 UAC。继续吗？")
        if (-not $ok) { Write-Log '已取消应用推荐策略'; return }
    }

    # 从这里开始到函数结束都在忙碌态里：UAC 那段会阻塞几十秒，不锁按钮就能并发点瘦身/清理
    Set-Busy $true '写入策略…'
    $regFile = $null
    try {
    # 生成临时 .reg（UTF-16LE + BOM，regedit 格式）
    $regFile = Join-Path $env:TEMP ('edgepanel-recommended-' + (Get-Date).ToString('HHmmss') + '.reg')
    $regPath = $script:policyKeyPlain
    function Esc([string]$s) { return ($s -replace '\\', '\\\\' -replace '"', '\"') }
    function ValueLine($rec) {
        if ($rec.type -eq 'DWORD') { return ('"{0}"=dword:{1:x8}' -f (Esc $rec.name), [int]$rec.value) }
        return ('"{0}"="{1}"' -f (Esc $rec.name), (Esc ([string]$rec.value)))
    }
    $out = New-Object System.Collections.Generic.List[string]
    $out.Add('Windows Registry Editor Version 5.00')
    $out.Add('')
    $out.Add('; 推荐策略基线 —— 由「便携 Edge 面板 v' + $script:panelVersion + '」内嵌基线生成')
    $out.Add('; 主策略 ' + $mainCount + ' 条 + 子键项 ' + $subCount + ' 条')
    $out.Add('')
    $out.Add('[' + $regPath + ']')
    foreach ($r in ($activeRecs | Where-Object { -not $_.sub })) { $out.Add((ValueLine $r)) }
    # 顺手删除"基线里已判定过时"的值（.reg 语法："名称"=- 表示删除该值）
    foreach ($r in ($dropRecs | Where-Object { -not $_.sub })) { $out.Add(('"{0}"=-' -f (Esc $r.name))) }
    foreach ($skName in (@($activeRecs | Where-Object { $_.sub } | ForEach-Object { $_.sub }) | Sort-Object -Unique)) {
        $out.Add('')
        $out.Add('[' + $regPath + '\' + $skName + ']')
        foreach ($r in ($activeRecs | Where-Object { $_.sub -eq $skName })) { $out.Add((ValueLine $r)) }
    }
    [System.IO.File]::WriteAllLines($regFile, $out, [System.Text.Encoding]::Unicode)

    # 顺手补齐 AppContainer 目录权限（幂等：已有就跳过；普通权限即可，目录 Owner 是当前用户）
    # 根因：便携目录默认没有 S-1-15-2-1 / S-1-15-2-2。Edge 攒满 100 次启动后会正式启用
    # RendererAppContainer 强沙箱，届时 renderer 读不到目录内 DLL ⇒ 一个渲染进程都起不来，
    # 表现为「窗口能开、所有页面空白（含 edge://settings）、无崩溃转储」。
    if (Repair-EdgeAppContainerAcl $edgeRoot) {
        Write-Log '已确认 AppContainer 目录权限（renderer 强沙箱可正常工作）'
    } else {
        Write-Log '提示：AppContainer 目录权限未能自动补齐。若以后出现「能开但全白屏」，请以管理员身份运行：' 'warn'
        Write-Log ('  icacls "' + $edgeRoot + '" /grant "*S-1-15-2-1:(OI)(CI)(RX)" "*S-1-15-2-2:(OI)(CI)(RX)"') 'warn'
    }

    # 复用统一的导入入口（UAC helper 与结果解析只有一份实现）
    $ok = Import-PolicyReg $regFile '推荐策略应用完成' -EdgeDir $edgeRoot
    if ($ok) { Write-Log '完全退出 Edge 再打开才生效。' 'warn'; try { Show-PolicyDrift } catch { } }
    } catch {
        Write-Log ('应用推荐策略失败：' + $_.Exception.Message) 'err'
    } finally {
        # 兜底清理：Import-PolicyReg 正常路径会删 regFile，这里防的是「生成后、导入前」就出错的情况
        if ($regFile -and (Test-Path -LiteralPath $regFile)) { Remove-Item -LiteralPath $regFile -Force -ErrorAction SilentlyContinue }
        if (-not $script:closeRequested -and -not $form.IsDisposed) {
            Set-Busy $false
            Update-PolicyCount
        }
    }
}


# ---------------- F9：上游包结构漂移（只在更新时跑） ----------------

# ---------------- F3：策略漂移体检（注册表 vs 内嵌基线） ----------------
function Get-PolicyDrift {
    # 基线（JSON 数组：[{type,name,value} | {type,sub,name,value}]）→ 扁平字典
    # 与 Apply-RecommendedPolicies 共用同一份「该写哪些条目」的判定（Get-ActiveBaselineRecords），
    # 避免两处口径漂移 —— v1.3.5 就是这里只对齐了一半，才让 Edge 159 后出现红字误报死循环。
    $flatBase = @{}
    foreach ($e in (Get-ActiveBaselineRecords $script:baseline)) {
        if (-not $e) { continue }
        $k = if ($e.sub) { [string]$e.sub + '\' + [string]$e.name } else { [string]$e.name }
        $flatBase[$k] = $e.value
    }
    # 注册表 → 扁平字典
    $flatCur = @{}
    if (Test-Path $script:policyKey) {
        $it = Get-Item $script:policyKey
        foreach ($n in @($it.GetValueNames())) { $flatCur[[string]$n] = $it.GetValue($n) }
        foreach ($sk in @($it.GetSubKeyNames())) {
            $sub = Get-Item ($script:policyKey + '\' + $sk)
            foreach ($n in @($sub.GetValueNames())) { $flatCur[[string]$sk + '\' + [string]$n] = $sub.GetValue($n) }
        }
    }
    $missing = @($flatBase.Keys | Where-Object { -not $flatCur.ContainsKey($_) } | Sort-Object)
    $extra = @($flatCur.Keys | Where-Object { -not $flatBase.ContainsKey($_) } | Sort-Object)
    $different = @($flatBase.Keys | Where-Object { $flatCur.ContainsKey($_) -and ("$($flatCur[$_])" -ne "$($flatBase[$_])") } | Sort-Object)
    return @{ Missing = $missing; Extra = $extra; Different = $different; Base = $flatBase; Current = $flatCur }
}

function Show-PolicyDrift {
    # 全对 → 完全静默；缺项红、值异/多余黄
    try { $d = Get-PolicyDrift } catch { Write-Log ('策略漂移检查失败（不阻断）：' + $_.Exception.Message) 'warn'; return }
    if ($d.Missing.Count -eq 0 -and $d.Extra.Count -eq 0 -and $d.Different.Count -eq 0) { return }
    if ($d.Missing.Count -gt 0) {
        Write-Log ('策略漂移：基线里有 ' + $d.Missing.Count + ' 条注册表缺失（多半是 GUI 的 Apply 清空重写过）→ 点「应用推荐策略」补回：' + (($d.Missing | Select-Object -First 4) -join '、')) 'err'
    }
    if ($d.Different.Count -gt 0) {
        Write-Log ('策略漂移：' + $d.Different.Count + ' 条取值与基线不一致：' + (($d.Different | Select-Object -First 4) -join '、')) 'warn'
    }
    if ($d.Extra.Count -gt 0) {
        Write-Log ('策略漂移：注册表有 ' + $d.Extra.Count + ' 条基线外自定义项') 'warn'
    }
}

# ---------------- 上游策略 GUI 的"专属条目丢失"监听（只读 + 询问，绝不自动改写） ----------------
# 上游 debloater-gui.ps1 的 Apply 是"清空整键 → 按勾选重写"（2026-11-22 实测其默认值）：
#   · NewTabPageAllowedBackgroundTypes：上游完全没有这一项（无开关）⇒ 每次 Apply 必被清掉，是真·专属；
#   · SleepingTabsEnabled=1 / SleepingTabsTimeout=900 / TrackingPrevention=2：上游有对应开关与下拉，
#     默认值恰好与本面板推荐值相同 ⇒ 勾着时按同值写回（不漂移），只有取消勾选或改值才漂移（那属于用户在 GUI 里的选择）。
# 因此这里盯这 4 条；提示文案按"上游有没有 UI"分两类说明，避免误说"都没有开关"。
$script:extraOnlyPolicies = @(
    'SleepingTabsEnabled',
    'SleepingTabsTimeout',
    'TrackingPrevention',
    'NewTabPageAllowedBackgroundTypes'
)
$script:upstreamUiPolicies = @(
    'SleepingTabsEnabled',
    'SleepingTabsTimeout',
    'TrackingPrevention'
)   # 上游策略 GUI 里有对应开关/下拉的条目（其余专属条目在上游完全没有 UI）
$script:policyGuiProc = $null
$script:policyGuiStarted = $null
$script:policyWatch = $null
$script:policyWatchHits = 0
$script:policyWatchDeadline = $null

function Get-ExtraPolicyDrift {
    $base = @{}
    foreach ($e in $script:baseline) { if ($e -and -not $e.sub) { $base[[string]$e.name] = $e.value } }
    $bad = @()
    foreach ($n in $script:extraOnlyPolicies) {
        if (-not $base.ContainsKey($n)) { continue }
        $cur = $null
        $has = $false
        try { $cur = (Get-ItemProperty -Path $script:policyKey -Name $n -ErrorAction Stop).$n; $has = $true } catch { }
        if (-not $has -or ("$cur" -ne "$($base[$n])")) { $bad += $n }
    }
    return $bad
}

function Restore-ExtraPolicies([string[]]$names) {
    # 只补这几条「专属策略」（不碰其它键值）：生成只含它们的 .reg，复用 Import-PolicyReg
    if (-not $names -or @($names).Count -eq 0) { return $false }
    $baselineFile = Join-Path $scriptsDir 'EdgePolicyBaseline.json'
    if (-not (Test-Path -LiteralPath $baselineFile)) { Write-Log ('找不到策略基线：' + $baselineFile) 'err'; return $false }
    $all = $null
    try { $all = [System.IO.File]::ReadAllText($baselineFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { Write-Log ('策略基线解析失败：' + $_.Exception.Message) 'err'; return $false }
    $picked = @($all | Where-Object { -not $_.sub -and (@($names) -contains [string]$_.name) })
    if ($picked.Count -eq 0) { Write-Log '基线里找不到要补的条目，已跳过' 'warn'; return $false }
    $regFile = Join-Path $env:TEMP ('edgepanel-extra-policies-' + (Get-Date).ToString('HHmmss') + '.reg')
    $out = New-Object System.Collections.Generic.List[string]
    $out.Add('Windows Registry Editor Version 5.00')
    $out.Add('')
    $out.Add('; 只补专属策略 ' + $picked.Count + ' 条 —— 便携 Edge 面板 v' + $script:panelVersion)
    $out.Add('[' + $script:policyKeyPlain + ']')
    foreach ($r in $picked) {
        if ($r.type -eq 'DWORD') { $out.Add(('"{0}"=dword:{1:x8}' -f [string]$r.name, [int]$r.value)) }
        else { $out.Add(('"{0}"="{1}"' -f [string]$r.name, ([string]$r.value -replace '"', '\"'))) }
    }
    [System.IO.File]::WriteAllLines($regFile, $out, [System.Text.Encoding]::Unicode)
    $ok = Import-PolicyReg $regFile ('已恢复 ' + $picked.Count + ' 条专属策略')
    if ($ok) { try { Update-PolicyCount } catch { } }
    return $ok
}
function Start-PolicyWatch {
    # 打开上游策略 GUI 后开表：每 1 秒只读检查那 4 条专属策略；
    # 等上游窗口退出后再判（不盖在它界面上），连续 2 次缺失（≈2 秒）即提示。
    try {
        if ($script:policyWatch) { $script:policyWatch.Stop(); $script:policyWatch.Dispose() }
    } catch { }
    $script:policyWatchHits = 0
    $script:policyWatchDeadline = (Get-Date).AddMinutes(30)
    $script:policyWatch = New-Object System.Windows.Forms.Timer
    $script:policyWatch.Interval = 1000
    $script:policyWatch.Add_Tick({
        if ($script:closeRequested -or $form.IsDisposed) { $script:policyWatch.Stop(); return }
        if ($script:isBusy) { $script:policyWatchHits = 0; return }
        if ((Get-Date) -gt $script:policyWatchDeadline) { $script:policyWatch.Stop(); return }
        $guiGone = $true
        try { if ($script:policyGuiProc -and -not $script:policyGuiProc.HasExited) { $guiGone = $false } } catch { }
        if (-not $guiGone) {
            try { if ($script:policyGuiStarted -and ((Get-Date) - $script:policyGuiStarted).TotalSeconds -gt 90) { $guiGone = $true } } catch { }
        }
        if (-not $guiGone) { $script:policyWatchHits = 0; return }
        $bad = @()
        try { $bad = @(Get-ExtraPolicyDrift) } catch { }
        if ($bad.Count -eq 0) { $script:policyWatchHits = 0; return }
        $script:policyWatchHits++
        if ($script:policyWatchHits -lt 2) { return }
        $script:policyWatch.Stop()
        Write-Log ('上游策略工具导致这些推荐策略与基线不一致：' + ($bad -join '、')) 'warn'
        # 分两类说明：A=上游完全没有这一项（无开关，只能被清键误删）；B=上游有开关/下拉（默认值与推荐值相同）
        $noUi = @($bad | Where-Object { $script:upstreamUiPolicies -notcontains $_ })
        $hasUi = @($bad | Where-Object { $script:upstreamUiPolicies -contains $_ })
        $why2 = @()
        if ($noUi.Count -gt 0) { $why2 += ('· ' + ($noUi -join '、') + ' —— 上游没有这个开关，必被删掉') }
        if ($hasUi.Count -gt 0) { $why2 += ('· ' + ($hasUi -join '、') + ' —— 上游有开关；若是你刚在上面主动关的，选「暂不处理」即可') }
        $msg = ("上游策略工具重写注册表后，以下推荐策略未保留：`r`n`r`n" + ($why2 -join "`r`n") + "`r`n`r`n是否立即补回？（仅写入上述条目，其他策略不变，需 UAC 确认）")
        if (Show-DialogAsk '检测到专属策略被覆盖' $msg '立即补回' '暂不处理') {
            [void](Restore-ExtraPolicies $bad)
        } else {
            Write-Log '这次先不补回；下次打开面板还会提示。' 'warn'
        }
    })
    $script:policyWatch.Start()
    Write-Log ('开始盯上游策略工具：它一旦删掉 ' + $script:extraOnlyPolicies.Count + ' 条专属推荐策略，会在你关掉策略窗口后提示')
}

function Update-PolicyCount {
    $key = $script:policyKey
    if (Test-Path $key) {
        $valPolicy.Text = '当前已应用 ' + (Get-Item $key).ValueCount + ' 条策略'
        $valPolicy.ForeColor = $clrText
    } else {
        $valPolicy.Text = '未应用任何策略'
        $valPolicy.ForeColor = $clrMuted
    }
}

$script:packerSupportsZip = $false
function Find-Packer {
    # 内置 7za.exe 是唯一打包器：7z 与 zip/ZipCrypto 都由它一个搞定（不再需要 7za）
    $pZa = Join-Path $scriptsDir 'tools\7za.exe'
    if (Test-Path -LiteralPath $pZa) { $script:packerSupportsZip = $true; return $pZa }
    $script:packerSupportsZip = $false
    return $null
}

# ---------------- 备份密码（DPAPI 存储 + stdin 喂给 7za） ----------------
function Get-BackupPwFile {
    $root = $env:EP_RUNTIME
    if (-not $root) { $root = Join-Path $env:LOCALAPPDATA 'EdgePanel' }
    if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
    return (Join-Path $root 'backup-pw.bin')
}
function Get-BackupPw {
    $f = Get-BackupPwFile
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    try {
        Add-Type -AssemblyName System.Security -ErrorAction Stop
        $ent = [System.Text.Encoding]::UTF8.GetBytes('EdgePanel.BackupPw.v1')
        $plain = [System.Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($f), $ent, 'CurrentUser')
        return [System.Text.Encoding]::UTF8.GetString($plain)
    } catch {
        Write-Log ('读不出本机保存的备份密码（' + $_.Exception.Message + '）；请在备份弹窗里点「修改密码…」重设一次') 'warn'
        return $null
    }
}
function Set-BackupPw([string]$plain) {
    Add-Type -AssemblyName System.Security -ErrorAction Stop
    $ent = [System.Text.Encoding]::UTF8.GetBytes('EdgePanel.BackupPw.v1')
    $enc = [System.Security.Cryptography.ProtectedData]::Protect([System.Text.Encoding]::UTF8.GetBytes($plain), $ent, 'CurrentUser')
    [IO.File]::WriteAllBytes((Get-BackupPwFile), $enc)
}

function Get-BackupModeFile { return (Join-Path (Get-RuntimeCacheDir) 'backup-mode.json') }
function Get-BackupCfg {
    # 备份偏好：方式(encrypted/plain)、格式(7z/zip)、保留份数(1-9)、目标目录(空=包根)、附带面板/浏览器(默认不勾，记忆上次)
    $cfg = @{ last = 'encrypted'; fmt = '7z'; keep = 3; dir = ''; panel = $false; full = $false; rdir = '' }
    $f = Get-BackupModeFile
    if (Test-Path -LiteralPath $f) {
        try {
            $o = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
            if ($o.last -in @('encrypted', 'plain')) { $cfg.last = [string]$o.last }
            if ($o.fmt -in @('7z', 'zip')) { $cfg.fmt = [string]$o.fmt }
            if ($o.keep) { $k = [int]$o.keep; if ($k -ge 1 -and $k -le 9) { $cfg.keep = $k } }
            if ($o.dir) { $cfg.dir = [string]$o.dir }
            if ($o.PSObject.Properties.Name -contains 'panel') { $cfg.panel = [bool]$o.panel }
            if ($o.PSObject.Properties.Name -contains 'full')  { $cfg.full  = [bool]$o.full }
            if ($o.rdir) { $cfg.rdir = [string]$o.rdir }
        } catch { }
    }
    return $cfg
}
function Normalize-Keep($val) {
    $k = 3
    if ($null -ne $val) { [void][int]::TryParse([string]$val, [ref]$k) }
    if ($k -lt 1) { $k = 1 }
    if ($k -gt 9) { $k = 9 }
    return $k
}
function Save-BackupCfg([hashtable]$cfg) {
    try {
        [ordered]@{ last = [string]$cfg.last; fmt = $(if ($cfg.fmt -eq 'zip') { 'zip' } else { '7z' }); keep = (Normalize-Keep $cfg.keep); dir = [string]$cfg.dir; panel = [bool]$cfg.panel; full = [bool]$cfg.full; rdir = [string]$cfg.rdir; updated = (Get-Date).ToString('s') } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath (Get-BackupModeFile) -Encoding UTF8
    } catch { Write-Log ('保存备份配置失败：' + $_.Exception.Message) 'warn' }
}
function Resolve-BackupDir([string]$dir) {
    # 目标目录：空或不可写 → 回退包根（不静默丢备份）
    if ([string]::IsNullOrWhiteSpace($dir)) { return $pkgRoot }
    if (-not (Test-Path -LiteralPath $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null } catch { Write-Log ('备份目录不可用，回退包根：' + $dir) 'warn'; return $pkgRoot }
    }
    try {
        $probe = Join-Path $dir ('.wtest-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        [IO.File]::WriteAllText($probe, 'x'); Remove-Item -LiteralPath $probe -Force
        return $dir
    } catch { Write-Log ('备份目录不可写，回退包根：' + $dir) 'warn'; return $pkgRoot }
}
function Get-DataFingerprint([string]$dataDir) {
    # 指纹 = 排序后的 (路径|大小|mtime) 清单 SHA256；再把清理清单文件的 大小+mtime 拌进去，
    # 这样"清理清单改了但不该跳过"的情况不会被误判成没变化。实测 5,200 余文件约 0.8 秒。
    try {
        $sb = New-Object System.Text.StringBuilder
        foreach ($f in (Get-ChildItem -LiteralPath $dataDir -Recurse -File -Force -ErrorAction SilentlyContinue | Sort-Object FullName)) {
            [void]$sb.Append($f.FullName).Append('|').Append($f.Length).Append('|').Append($f.LastWriteTimeUtc.Ticks).Append("`n")
        }
        if (Test-Path -LiteralPath $cleaner) {
            $ci = Get-Item -LiteralPath $cleaner
            [void]$sb.Append('cleaner|').Append($ci.Length).Append('|').Append($ci.LastWriteTimeUtc.Ticks).Append("`n")
        }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sb.ToString())))).Replace('-', '') } finally { $sha.Dispose() }
    } catch { return $null }
}
function Get-FingerprintFile { return (Join-Path (Get-RuntimeCacheDir) 'last-backup-fingerprint.json') }
function Clear-FpProbe {
    # 指纹快检缓存（60 秒 / 300 秒两级）只对「同一个包根 + 同一份数据」成立。
    # 切目录或恢复后必须删掉，否则会拿上一个目录的结论冒充当前目录的「数据一致」。
    # 删不掉绝不能静默：陈旧 probe 会让「切目录后」与「恢复后」的备份判定给出错误结论
    # （= 把上一个目录的「数据一致」当成当前目录的结论）。
    $pf = Join-Path (Get-RuntimeCacheDir) 'last-fp-probe.json'
    if (-not (Test-Path -LiteralPath $pf)) { return $true }
    try {
        Remove-Item -LiteralPath $pf -Force -ErrorAction Stop
        return $true
    } catch {
        Write-Log ('指纹快检缓存删不掉（' + $_.Exception.Message + '）：备份判定可能沿用陈旧结论，请稍后重试或手动删 ' + $pf) 'warn'
        return $false
    }
}
function Get-LastBackupStamp {
    # 上次成功备份记录：{ fp, time, name }
    $f = Get-FingerprintFile
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    try { return (Get-Content -LiteralPath $f -Raw | ConvertFrom-Json) } catch { return $null }
}
function Save-LastBackupStamp([string]$fp, [string]$name, [bool]$full = $false, [bool]$panel = $false, [string]$fmt = '7z') {
    try {
        [ordered]@{ fp = [string]$fp; time = (Get-Date).ToString('s'); name = [string]$name; full = [bool]$full; panel = [bool]$panel; fmt = [string]$fmt } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath (Get-FingerprintFile) -Encoding UTF8
    } catch { Write-Log ('保存备份指纹失败：' + $_.Exception.Message) 'warn' }
}

# 量出文本在给定宽度下需要多高（对话框按内容自适应，避免 DPI/字号变大时文字被切）
function Get-TextHeight([string]$text, $font, [int]$width) {
    try {
        $bmp = New-Object System.Drawing.Bitmap(8, 8)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $sz = $g.MeasureString($text, $font, [single]$width)
        $g.Dispose(); $bmp.Dispose()
        return [int][math]::Ceiling($sz.Height)
    } catch { return [int]([math]::Ceiling($font.GetHeight() * 2)) }
}

function New-DialogBase([string]$title, [int]$width, [switch]$NoClose, [System.Windows.Forms.Form]$Owner = $null) {
    # 所有弹窗共用外壳：Owner + 样式 + 字体 + 背景 + Win11 深色标题栏
    # -Owner：**嵌套弹窗必须传直接父弹窗**（例如备份弹窗里再弹密码框）。
    # 不传则挂主窗体；挂错会让模态层级错位——子框可能被父弹窗压住，或被重复弹出。
    $dlg = New-Object System.Windows.Forms.Form
    $ownerWin = if ($Owner) { $Owner } else { $form }
    try { $dlg.Owner = $ownerWin } catch { }
    $dlg.Text = $title
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.AutoScaleMode = 'None'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    if ($NoClose) {
        $dlg.ControlBox = $false
        $dlg.ShowInTaskbar = $false
    }
    $dlg.StartPosition = 'Manual'
    $dlg.Font = $fontBase
    $dlg.BackColor = $clrBg
    $dlg.ForeColor = $clrText
    $dlg.Add_HandleCreated({ [ThemeHelper]::ApplyTitleBar($dlg.Handle, $script:isDark) })
    return $dlg
}

function Select-FolderDialog([string]$title, [string]$initial, [IntPtr]$owner) {
    # 全库唯一的目录选择入口：优先现代 IFileOpenDialog（FOS_PICKFOLDERS），不走旧版 SHBrowseForFolder；
    # 旧版会在 UI 线程同步枚举桌面/网络/网盘壳扩展整棵树，遇上断开的映射盘或云同步扩展就在 Shell COM 层死锁，
    # 连带 explorer.exe 一起拖死（2026-11-24 实机事故）。owner 必须传，否则模态层级错乱。
    try {
        $p = [ModernFolderPicker]::Pick($owner, $title, $initial)
        return [string]$p          # $null → 空串，表示用户取消
    } catch {
        Write-Log ('现代目录选择框不可用，回退系统对话框：' + $_.Exception.Message) 'warn'
        try {
            $fb = New-Object System.Windows.Forms.FolderBrowserDialog
            $fb.Description = $title
            if ($initial -and (Test-Path -LiteralPath $initial)) { $fb.SelectedPath = $initial }
            if ($fb.ShowDialog() -eq 'OK') { return [string]$fb.SelectedPath }
        } catch { }
        return ''
    }
}

function New-TextInput($parent, [int]$x, [int]$y, [int]$w, [int]$h, [string]$text = '', [string]$align = 'Center', [switch]$Password) {
    # 圆角扁平输入框（与 FlatBtn 同款 5px 圆角 + 双层 1px 边，内部 TextBox 按 PreferredHeight 精确垂直居中）
    $shell = New-Object CardPanel
    $shell.Location = New-Object System.Drawing.Point($x, $y)
    $shell.Size = New-Object System.Drawing.Size($w, $h)
    $shell.BackColor = $clrBtnBg
    $shell.BorderColor = $clrBtnEdge
    $shell.Radius = 5
    $tb = New-Object System.Windows.Forms.TextBox
    $tb.BorderStyle = 'None'
    $tb.Text = $text
    $tb.TextAlign = $align
    $tb.Font = $fontBase
    $tb.BackColor = $clrBtnBg
    $tb.ForeColor = $clrText
    if ($Password) { $tb.UseSystemPasswordChar = $true }
    $padX = S 6
    $th = $tb.PreferredHeight
    $ty = [int][math]::Max(2, [math]::Floor(($h - $th) / 2))
    $tb.Location = New-Object System.Drawing.Point($padX, $ty)
    $tb.Size = New-Object System.Drawing.Size([math]::Max(10, ($w - 2 * $padX)), $th)
    $shell.Controls.Add($tb)
    $parent.Controls.Add($shell)
    return @{ Shell = $shell; Box = $tb }
}

function New-DialogBtn($parent, [int]$x, [int]$y, [int]$w, [int]$h, [string]$text, [ValidateSet('primary','secondary','danger')][string]$variant = 'secondary', [string]$dialogResult = 'None', [scriptblock]$onClick = $null) {
    # 弹窗内按钮统一走这里：primary / secondary / danger 三种克制样式（双主题感知）
    $b = New-Object FlatBtn
    Apply-FlatBtnTheme $b $false
    $b.Text = $text
    $b.Font = $fontBase
    $b.Size = New-Object System.Drawing.Size($w, $h)
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Cursor = 'Hand'
    if ($dialogResult -ne 'None') { $b.DialogResult = $dialogResult }
    switch ($variant) {
        'primary' { $b.BackColor = $clrAccent; $b.ForeColor = [System.Drawing.Color]::White; $b.FlatAppearance.BorderColor = $clrAccent }
        'danger'  { $b.BackColor = $clrBad;    $b.ForeColor = [System.Drawing.Color]::White; $b.FlatAppearance.BorderColor = $clrBad }
        default   { $b.BackColor = $clrBtnBg;  $b.ForeColor = $clrText; $b.FlatAppearance.BorderColor = $clrBtnEdge }
    }
    if ($onClick) { $b.Add_Click($onClick) }
    $parent.Controls.Add($b)
    return $b
}

function Add-DialogFooter($dlg, [int]$dlgWidth, [int]$contentBottomY, [string]$okText, [ValidateSet('primary','danger')][string]$okVariant = 'primary', [string]$cancelText = '取消', [string]$leftText = '', [scriptblock]$onLeft = $null) {
    # 统一底部操作栏：顶部 1px 分割线 + 卡片底色 + 右侧「主按钮 + 取消」
    $pad = S 16
    $barH = S 56
    $footer = New-Object System.Windows.Forms.Panel
    $footer.BackColor = $clrCard
    $footer.Location = New-Object System.Drawing.Point(0, ($contentBottomY + (S 16)))
    $footer.Size = New-Object System.Drawing.Size($dlgWidth, $barH)
    $footer.Add_Paint({
        param($s, $e)
        $pen = New-Object System.Drawing.Pen($clrCardEdge, 1)
        $e.Graphics.DrawLine($pen, 0, 0, $s.Width, 0)
        $pen.Dispose()
    })
    $dlg.Controls.Add($footer)

    # 宽度按文字实测 + 内边距（下限沿用设计值），避免长文案被截断成「关闭 Edge 并…」
    $btnH = S 30; $btnY = S 13; $gap = S 10
    $padX = S 18
    $wOk = [int][math]::Max((S 112), ((Measure-TextWidthDpi $okText $fontBase) + 2 * $padX))
    # 单按钮模式（$cancelText 为空）：纯提示框只留一个主按钮，不再摆两个功能相同的按钮
    $wCancel = 0
    if ($cancelText) { $wCancel = [int][math]::Max((S 92), ((Measure-TextWidthDpi $cancelText $fontBase) + 2 * $padX)) }
    # 两个按钮 + 间距不得超过底栏可用宽度（超了等比压缩，宁窄也不出界）
    $availW = $dlgWidth - 2 * $pad
    if ($cancelText -and (($wOk + $wCancel + $gap) -gt $availW)) {
        $scaleW = ([double]($availW - $gap)) / ($wOk + $wCancel)
        $wOk = [int][math]::Floor($wOk * $scaleW)
        $wCancel = [int][math]::Floor($wCancel * $scaleW)
    }
    $btnCancel = $null
    if ($cancelText) { $btnCancel = New-DialogBtn $footer ($dlgWidth - $pad - $wCancel) $btnY $wCancel $btnH $cancelText 'secondary' 'Cancel' }
    # 左侧次要动作（如「选择目录…」）：与右侧主/次按钮同一行，不必再多占一行
    if ($leftText) {
        $wLeft = [int][math]::Max((S 110), ((Measure-TextWidthDpi $leftText $fontBase) + 2 * $padX))
        $btnLeft = New-DialogBtn $footer $pad $btnY $wLeft $btnH $leftText 'secondary'
        if ($onLeft) { $btnLeft.Add_Click($onLeft) }
    }
    $btnOkX = if ($cancelText) { $dlgWidth - $pad - $wCancel - $gap - $wOk } else { $dlgWidth - $pad - $wOk }
    $btnOk     = New-DialogBtn $footer $btnOkX $btnY $wOk $btnH $okText $okVariant 'OK'

    $dlg.ClientSize = New-Object System.Drawing.Size($dlgWidth, ($footer.Top + $barH))
    $dlg.AcceptButton = $btnOk
    if ($btnCancel) { $dlg.CancelButton = $btnCancel }
    Show-DialogCentered $dlg
    return @{ Footer = $footer; Ok = $btnOk; Cancel = $btnCancel }
}

function Show-DialogCentered($dlg) {
    # Owner 在部分场景不生效，直接按面板矩形算坐标最稳
    try {
        $dlg.StartPosition = 'Manual'
        $dlg.Location = New-Object System.Drawing.Point(
            ($form.Left + [int](($form.Width - $dlg.Width) / 2)),
            ($form.Top + [int](($form.Height - $dlg.Height) / 2)))
    } catch { }
}

function New-ModeOptionDialog {
    <#
      .SYNOPSIS
        存储模式弹窗的共同骨架：说明行 + N 个「RadioButton + 灰字副标题」+ 可选备注行。
      .DESCRIPTION
        「更新并瘦身」与「切换存储模式」两个弹窗此前各写了一份逐行相同的排版代码
        （2026-12-01 全仓体检：两处去缩进后重合 60 行），改规则时很容易只改一边。
        这里只收拢**排版**；可用性判定仍由 Get-StorageModeState 统一给出。
        调用方拿到 Dialog / NextY / W / Pad / Inner 之后自己追加附加控件与 footer。
      .PARAMETER Modes
        @{ Key; Text; Sub; Disabled } 数组，顺序即显示顺序。
      .OUTPUTS
        @{ Dialog; Modes = @{ key = RadioButton }; NextY; W; Pad; Inner }
    #>
    param(
        [Parameter(Mandatory)][string]$Title,
        [string[]]$Lead = @(),
        [string]$Note = '',
        [Parameter(Mandatory)][object[]]$Modes,
        [string]$DefaultMode = '',
        [int]$Width = 560
    )
    $w = S $Width; $pad = S 18; $inner = $w - 2 * $pad
    $dlg = New-DialogBase $Title $w
    $y = $pad
    foreach ($t in $Lead) {
        if (-not $t) { continue }
        $hT = Get-TextHeight $t $fontBase $inner
        $lbT = New-Object System.Windows.Forms.Label
        $lbT.AutoSize = $false
        $lbT.Text = $t
        $lbT.Font = $fontBase
        $lbT.ForeColor = $clrText
        $lbT.BackColor = [System.Drawing.Color]::Transparent
        $lbT.Location = New-Object System.Drawing.Point($pad, $y)
        $lbT.Size = New-Object System.Drawing.Size($inner, $hT)
        $dlg.Controls.Add($lbT)
        $y += $hT
    }
    if ($Note) {
        $y += (S 6)
        $hNote = Get-TextHeight $Note $fontSmall $inner
        $lbNote = New-Object System.Windows.Forms.Label
        $lbNote.AutoSize = $false
        $lbNote.Text = $Note
        $lbNote.Font = $fontSmall
        $lbNote.ForeColor = $clrMuted
        $lbNote.BackColor = [System.Drawing.Color]::Transparent
        $lbNote.Location = New-Object System.Drawing.Point($pad, $y)
        $lbNote.Size = New-Object System.Drawing.Size($inner, $hNote)
        $dlg.Controls.Add($lbNote)
        $y += $hNote
    }
    $y += (S 10)

    # RadioButton 圆圈≈S13 + 间隙≈S4 + 左偏移 S2 ⇒ 选项文字起点约 $pad + S19
    # 副标题必须对齐到这条线，不能再用一个拍脑袋的 S24（会右偏 5px）
    $subX = $pad + (S 19)
    $subW = $inner - (S 19)
    $rbW  = $inner - (S 2)
    $rbs = @{}
    foreach ($m in $Modes) {
        $rb = New-Object System.Windows.Forms.RadioButton
        $rb.Text = $m.Text
        $rb.AutoSize = $false
        $rb.Size = New-Object System.Drawing.Size($rbW, (S 24))
        $rb.CheckAlign = 'MiddleLeft'
        $rb.TextAlign = 'MiddleLeft'
        $rb.ForeColor = $clrText
        $rb.Location = New-Object System.Drawing.Point(($pad + (S 2)), $y)
        if ($m.Disabled) {
            # 不用 Enabled=$false：WinForms 对禁用控件走 ControlPaint.DrawStringDisabled，
            # 绕过 ClearType，字会发虚。AutoCheck=$false 保持启用态渲染，只是点了不选中。
            $rb.AutoCheck = $false
            $rb.ForeColor = $clrMuted
        }
        $rb.Checked = ($m.Key -eq $DefaultMode)
        $dlg.Controls.Add($rb)
        $rbs[$m.Key] = $rb
        $hSub = Get-TextHeight $m.Sub $fontSmall $subW
        $lbSub = New-Object System.Windows.Forms.Label
        $lbSub.AutoSize = $false
        $lbSub.Text = $m.Sub
        $lbSub.Font = $fontSmall
        $lbSub.ForeColor = $clrMuted   # 副标题统一灰字；不可用项由 RadioButton 自身置灰区分
        $lbSub.BackColor = [System.Drawing.Color]::Transparent
        $lbSub.Location = New-Object System.Drawing.Point($subX, ($y + (S 24)))
        $lbSub.Size = New-Object System.Drawing.Size($subW, $hSub)
        $dlg.Controls.Add($lbSub)
        $y += (S 24) + $hSub + (S 10)
    }
    return [pscustomobject]@{ Dialog = $dlg; Modes = $rbs; NextY = $y; W = $w; Pad = $pad; Inner = $inner }
}

function Show-DialogAsk([string]$title, [string]$message, [string]$okText = '确定', [string]$cancelText = '取消', [switch]$Danger, [switch]$FocusCancel, [string]$WarnText = '', [string]$MutedText = '') {
    # 统一的自绘确认框（深色主题）：确定=绿色 primary；取消=secondary；-Danger 时确定变红
    # -MutedText：正文下方的灰色小字补充说明（不抢眼、不算警示；用于"模式/占用"这类附注，
    #   避免把长括号塞进正文导致折行混乱 —— 2026-12-03 用户要求）
    if ($RunOnce) { return $true }
    if (-not $form -or $form.IsDisposed) { return $true }
    $w = S 470; $pad = S 18; $inner = $w - 2 * $pad
    $dlg = New-DialogBase $title $w
    $probe = New-Object System.Windows.Forms.Label
    $probe.AutoSize = $true
    $probe.MaximumSize = New-Object System.Drawing.Size($inner, 0)
    $probe.Text = $message
    $probe.Font = $fontBase
    $h = [int]$probe.PreferredHeight
    $probe.Dispose()
    if ($h -lt (S 18)) { $h = S 18 }
    $lb = New-Object System.Windows.Forms.Label
    $lb.AutoSize = $false
    $lb.Text = $message
    $lb.Font = $fontBase
    $lb.ForeColor = $clrText
    $lb.BackColor = [System.Drawing.Color]::Transparent
    $lb.Location = New-Object System.Drawing.Point($pad, $pad)
    $lb.Size = New-Object System.Drawing.Size($inner, $h)
    $dlg.Controls.Add($lb)
    # 可选灰色小字附注：正文正下方，紧贴（不占警示色、不加分隔）
    $extraY = $pad + $h
    if ($MutedText) {
        $probeM = New-Object System.Windows.Forms.Label
        $probeM.AutoSize = $true
        $probeM.MaximumSize = New-Object System.Drawing.Size($inner, 0)
        $probeM.Text = $MutedText
        $probeM.Font = $fontSmall
        $mutedH = [int]$probeM.PreferredHeight
        $probeM.Dispose()
        if ($mutedH -lt (S 16)) { $mutedH = S 16 }
        $ml = New-Object System.Windows.Forms.Label
        $ml.AutoSize = $false
        $ml.Text = $MutedText
        $ml.Font = $fontSmall
        $ml.ForeColor = $clrMuted
        $ml.BackColor = [System.Drawing.Color]::Transparent
        $ml.Location = New-Object System.Drawing.Point($pad, ($extraY + (S 8)))
        $ml.Size = New-Object System.Drawing.Size($inner, $mutedH)
        $dlg.Controls.Add($ml)
        $extraY = $ml.Top + $mutedH
    }
    # 可选红色警示行：正文下方单独一块，用于突出"会带来副作用"的说明
    $warnBlock = 0
    if ($WarnText) {
        $probeW = New-Object System.Windows.Forms.Label
        $probeW.AutoSize = $true
        $probeW.MaximumSize = New-Object System.Drawing.Size($inner, 0)
        $probeW.Text = $WarnText
        $probeW.Font = $fontBase
        $warnH = [int]$probeW.PreferredHeight
        $probeW.Dispose()
        if ($warnH -lt (S 16)) { $warnH = S 16 }
        $wl = New-Object System.Windows.Forms.Label
        $wl.AutoSize = $false
        $wl.Text = $WarnText
        $wl.Font = $fontBase
        $wl.ForeColor = $clrBad
        $wl.BackColor = [System.Drawing.Color]::Transparent
        $wl.Location = New-Object System.Drawing.Point($pad, ($extraY + (S 10)))
        $wl.Size = New-Object System.Drawing.Size($inner, $warnH)
        $dlg.Controls.Add($wl)
        $warnBlock = $warnH + (S 10)
    }
    $okVariant = if ($Danger) { 'danger' } else { 'primary' }
    $footerTop = $extraY + $warnBlock
    if ($warnBlock -eq 0 -and $MutedText) { $footerTop = $extraY + (S 8) }
    $ft = Add-DialogFooter $dlg $w $footerTop $okText $okVariant $cancelText
    if ($FocusCancel -and $ft.Cancel) { try { $dlg.ActiveControl = $ft.Cancel } catch { } }
    $res = $dlg.ShowDialog($form)
    try { $dlg.Dispose() } catch { }
    return ($res -eq 'OK')
}


function Show-BackupDialog([bool]$edgeRunning, [hashtable]$cfg) {
    # 一次问完：关 Edge（若在运行）+ 加密 + 保留份数 + 目标目录。整框按文字实测高度排版。
    $w = S 560
    $pad = S 16
    $inner = $w - 2 * $pad
    $dlg = New-DialogBase '备份用户数据' $w
    # 弹窗专属 ToolTip：把主窗体的 $script:tip 绑到独立模态子弹窗的控件上经常不触发（实测），
    # 这里给本弹窗单独建一个，ShowAlways 保证悬停稳定出提示，关窗时 Dispose。
    $dlgTip = New-Object System.Windows.Forms.ToolTip
    $dlgTip.ShowAlways = $true
    $dlgTip.InitialDelay = 300
    $dlgTip.AutoPopDelay = 20000

    $lead = if ($edgeRunning) { '备份前将先关闭 Edge 并清理缓存，' } else { '备份前将先清理缓存，' }
    $textTop = $lead + "书签、扩展与登录状态均完整保留。"
    $hTop = Get-TextHeight $textTop $fontBase $inner

    $lb = New-Object System.Windows.Forms.Label
    $lb.AutoSize = $false
    $lb.Size = New-Object System.Drawing.Size($inner, ($hTop + (S 4)))
    $lb.Location = New-Object System.Drawing.Point($pad, $pad)
    $lb.ForeColor = $clrText
    $lb.Text = $textTop
    $dlg.Controls.Add($lb)

    # ── 第 1 行：加密 ──
    $rowY = $pad + $hTop + (S 14)
    # 同第 3 行：glyph 只画方块，文字走独立 Label，三者（方块/文字/状态）同高 26 同 Y
    $chk = New-Object System.Windows.Forms.CheckBox
    $chk.Text = ''
    $chk.AutoSize = $false
    $chk.CheckAlign = 'MiddleCenter'
    $chk.Size = New-Object System.Drawing.Size((S 20), (S 26))
    $chk.Checked = ($cfg.last -eq 'encrypted')
    $chk.ForeColor = $clrText
    $chk.Location = New-Object System.Drawing.Point(($pad + (S 2)), $rowY)
    $dlg.Controls.Add($chk)

    $chkLbl = New-Object System.Windows.Forms.Label
    $chkLbl.AutoSize = $false
    $chkLbl.Size = New-Object System.Drawing.Size(([int][math]::Max((S 76), ((Measure-TextWidthDpi '加密备份' $fontBase) + (S 10)))), (S 26))
    $chkLbl.TextAlign = 'MiddleLeft'
    $chkLbl.ForeColor = $clrText
    $chkLbl.Text = '加密备份'
    $chkLbl.Location = New-Object System.Drawing.Point(($pad + (S 22)), $rowY)
    $chkLbl.Add_Click({ $chk.Checked = -not $chk.Checked })
    $dlg.Controls.Add($chkLbl)

    $pwStatus = New-Object System.Windows.Forms.Label
    $pwStatus.AutoSize = $false
    $pwStatus.TextAlign = 'MiddleLeft'
    $pwStatus.Size = New-Object System.Drawing.Size((S 130), (S 26))
    $pwStatus.ForeColor = $clrMuted
    $pwStatus.Location = New-Object System.Drawing.Point(($chkLbl.Right + (S 8)), $rowY)
    $dlg.Controls.Add($pwStatus)

    $btnPw = New-DialogBtn $dlg ($w - $pad - (S 104)) $rowY (S 104) (S 26) '修改密码…' 'secondary'
    # 2026-12-04：原先这里还有个「校验备份」按钮（全目录扫历史包并逐个跑 7za t），已删除 ——
    # 恢复时 7za 解压本身会做完整 CRC 校验，且恢复流程是先校验再替换，不会把坏包静默盖进 Data\；
    # 平时要验完整性，用系统 7-Zip 右键「测试压缩包」更直接。
    # 那个按钮还会踩一个坑：本机只存一个密码，目录里混着旧密码包/未加密包时只能给出含糊结论。

    $refreshPw = { if (Get-BackupPw) { $pwStatus.Text = '已保存密码' } else { $pwStatus.Text = '未设置密码' } }
    & $refreshPw
    $btnPw.Add_Click({
        # Owner 必须指向备份弹窗本身，否则密码框会被备份弹窗压住（模态层级错位）
        $newPw = Show-PwDialog '备份密码' '设置备份密码。忘记密码后，备份文件将无法打开。' $true -Owner $dlg
        if (-not $newPw) { return }
        if ($newPw -notmatch '^[\x21-\x7E]{6,64}$' -or $newPw -match '["\\]') { Write-Log '密码只能用 6–64 位字母、数字和常见符号（不能含引号或反斜杠）' 'err'; return }
        try { Set-BackupPw $newPw } catch { Write-Log ('密码保存失败：' + $_.Exception.Message) 'err'; return }
        $chk.Checked = $true
        & $refreshPw
    })

    # ── 说明行 ──
    $noteText = '不加密时，谁拿到备份文件都能直接打开。'
    $noteY = $rowY + (S 30)
    $hNote = Get-TextHeight $noteText $fontSmall $inner
    $note = New-Object System.Windows.Forms.Label
    $note.AutoSize = $false
    $note.Size = New-Object System.Drawing.Size($inner, ($hNote + (S 2)))
    $note.Location = New-Object System.Drawing.Point($pad, $noteY)
    $note.ForeColor = $clrMuted
    $note.Text = $noteText
    $dlg.Controls.Add($note)

    # ── 第 2 行：保留份数 + 目标目录 ──
    $row2Y = $noteY + $hNote + (S 12)
    $lbKeep = New-Object System.Windows.Forms.Label
    $lbKeep.AutoSize = $true
    $lbKeep.Text = '保留最近'
    $lbKeep.ForeColor = $clrText
    $lbKeep.Location = New-Object System.Drawing.Point($pad, ($row2Y + (S 4)))
    $dlg.Controls.Add($lbKeep)

    $keepInput = New-TextInput $dlg ($pad + (S 70)) $row2Y (S 44) (S 26) ([string]$cfg.keep)
    $boxKeep = $keepInput.Box

    $lbKeep2 = New-Object System.Windows.Forms.Label
    $lbKeep2.AutoSize = $true
    $lbKeep2.Text = '份'
    $lbKeep2.ForeColor = $clrText
    $lbKeep2.Location = New-Object System.Drawing.Point(($pad + (S 120)), ($row2Y + (S 4)))
    $dlg.Controls.Add($lbKeep2)

    $script:pendingBackupDir = [string]$cfg.dir
    $btnDirW = S 60; $btnOpenW = S 50; $btnResetW = S 48; $btnGap = S 6
    $btnDirX = $w - $pad - $btnDirW
    $btnOpenX = $btnDirX - $btnGap - $btnOpenW
    $btnResetX = $btnOpenX - $btnGap - $btnResetW
    $lbDirX = $pad + (S 150)
    $lbDirW = $btnResetX - $lbDirX - (S 8)

    $lbDir = New-Object System.Windows.Forms.Label
    $lbDir.AutoSize = $false
    $lbDir.Size = New-Object System.Drawing.Size($lbDirW, (S 26))
    $lbDir.TextAlign = 'MiddleLeft'
    $lbDir.AutoEllipsis = $true
    $lbDir.UseMnemonic = $false
    $lbDir.ForeColor = $clrMuted
    $lbDir.Location = New-Object System.Drawing.Point($lbDirX, $row2Y)
    $dlg.Controls.Add($lbDir)

    $btnResetDir = New-DialogBtn $dlg $btnResetX $row2Y $btnResetW (S 26) '默认' 'secondary'
    $btnOpen = New-DialogBtn $dlg $btnOpenX $row2Y $btnOpenW (S 26) '打开' 'secondary'
    $btnDir = New-DialogBtn $dlg $btnDirX $row2Y $btnDirW (S 26) '更改…' 'secondary'
    $btnOpen.Add_Click({ try { Start-Process explorer.exe -ArgumentList ('"' + (Resolve-BackupDir $script:pendingBackupDir) + '"') } catch { } })

    $showDir = {
        $d = $script:pendingBackupDir
        $isCustom = -not [string]::IsNullOrWhiteSpace($d)
        if (-not $isCustom) {
            $lbDir.Text = '备份到：包根目录'
            if ($dlgTip) { $dlgTip.SetToolTip($lbDir, ('当前备份到默认包根目录：' + $pkgRoot)) }
        } else {
            $prefixW = Measure-TextWidthDpi '备份到：' $fontBase
            $dispPath = Format-MiddleEllipsisPath $d $fontBase ([int][math]::Max((S 40), ($lbDirW - $prefixW - (S 4))))
            $lbDir.Text = '备份到：' + $dispPath
            if ($dlgTip) { $dlgTip.SetToolTip($lbDir, ('备份保存目录：' + $d)) }
        }
        $btnResetDir.Enabled = $isCustom
    }
    if ($dlgTip) { $dlgTip.SetToolTip($btnResetDir, '一键恢复为默认备份目录（包根目录）') }
    & $showDir
    $btnResetDir.Add_Click({ $script:pendingBackupDir = ''; & $showDir })
    $btnDir.Add_Click({
        $gotDir = Select-FolderDialog '选择备份保存位置' $script:pendingBackupDir $dlg.Handle
        if ($gotDir) { $script:pendingBackupDir = $gotDir; & $showDir }
    })

    # ── 格式行：(●) 7z / ( ) zip；下一行：[ ] 面板程序 / [ ] 浏览器程序
    # 行标签直接挂在控件左侧（不再单独占一列）：两个标签都是 4 字、等宽，控件起点天然对齐，
    # 也不会像之前那样在 125% DPI 下因为标签列变宽而多出一条"孤立纵线"。
    [void](Find-Packer)
    $fmtY = $row2Y + (S 30) + (S 10)
    $lblW = [int][math]::Max(((Measure-TextWidthDpi '压缩格式' $fontBase) + (S 10)), ((Measure-TextWidthDpi '同时备份' $fontBase) + (S 10)))
    $wRb7z  = [int]((Measure-TextWidthDpi '7z（高压缩）' $fontBase) + (S 30))
    $wChkP  = [int]((Measure-TextWidthDpi '面板程序' $fontBase) + (S 30))
    $segA   = $pad + $lblW + $wRb7z
    $segB   = $pad + $lblW + $wChkP
    $col2X  = [int][math]::Max($segA, $segB) + (S 24)
    $wCol2  = [int](($w - $pad) - $col2X)

    $lbFmt = New-Object System.Windows.Forms.Label
    $lbFmt.Text = '压缩格式'
    $lbFmt.AutoSize = $false
    $lbFmt.Size = New-Object System.Drawing.Size($lblW, (S 24))
    $lbFmt.TextAlign = 'MiddleLeft'
    $lbFmt.ForeColor = $clrText
    $lbFmt.Location = New-Object System.Drawing.Point($pad, $fmtY)
    $dlg.Controls.Add($lbFmt)

    $rb7z = New-Object System.Windows.Forms.RadioButton
    $rb7z.Text = '7z（高压缩）'
    $rb7z.AutoSize = $false
    $rb7z.Size = New-Object System.Drawing.Size($wRb7z, (S 24))
    $rb7z.CheckAlign = 'MiddleLeft'
    $rb7z.TextAlign = 'MiddleLeft'
    $rb7z.ForeColor = $clrText
    $rb7z.Location = New-Object System.Drawing.Point((($pad + $lblW) - (S 1)), $fmtY)   # 圆点/方块的内缩随 DPI 与主题变，实测 125% 下圆点比方块中心偏右约 1px，故左移补正
    $dlg.Controls.Add($rb7z)
    # 它左缘压着「压缩格式」标签的最后 1px，而 Controls.Add 是追加到末尾（z 序在下），
    # 圆环最左那一列会被标签盖掉 —— 表现为「圆圈左边显示不全」。提到最上层即可，坐标不动。
    $rb7z.BringToFront()

    $rbZip = New-Object System.Windows.Forms.RadioButton
    $rbZip.Text = 'zip（Win10 直接解压）'
    $rbZip.AutoSize = $false
    $rbZip.Size = New-Object System.Drawing.Size($wCol2, (S 24))
    $rbZip.CheckAlign = 'MiddleLeft'
    $rbZip.TextAlign = 'MiddleLeft'
    $rbZip.ForeColor = $clrText
    $rbZip.Location = New-Object System.Drawing.Point(($col2X - (S 1)), $fmtY)   # 同上，与下方方块中心对齐
    $rbZip.Enabled = [bool]$script:packerSupportsZip
    if (-not $script:packerSupportsZip) { $dlgTip.SetToolTip($rbZip, '需在编译时放入 tools\7za.exe 才支持 zip 格式') }
    $dlg.Controls.Add($rbZip)

    $useZip0 = ($cfg.fmt -eq 'zip') -and [bool]$script:packerSupportsZip
    $rb7z.Checked = (-not $useZip0)
    $rbZip.Checked = $useZip0

    # 体积按压缩后贡献估算并放进悬停提示（保持选项行零括号）
    $edgeRatio = 0.39
    $panelRatio = 0.99
    $panelMbTxt = '0.6'
    try {
        if ($env:EP_EXEPATH -and (Test-Path -LiteralPath $env:EP_EXEPATH)) {
            $pMb = ((Get-Item -LiteralPath $env:EP_EXEPATH).Length / 1MB) * $panelRatio
            $panelMbTxt = [string][math]::Max(0.1, [math]::Round($pMb, 1))
        }
    } catch { }
    $edgeMbTxt = ''
    try {
        $edgeDirDlg = Join-Path $pkgRoot 'Edge'
        if (Test-Path -LiteralPath $edgeDirDlg) {
            # 用 .NET 枚举直接累加长度：不产生 PSObject，比 Get-ChildItem -Recurse 快一个数量级
            $edgeSum = 0
            try {
                foreach ($fOne in [System.IO.Directory]::EnumerateFiles($edgeDirDlg, '*', [System.IO.SearchOption]::AllDirectories)) {
                    try { $edgeSum += (New-Object System.IO.FileInfo($fOne)).Length } catch { }
                }
            } catch { }
            if ($edgeSum -gt 0) { $edgeMbTxt = [string][math]::Round(($edgeSum / 1MB) * $edgeRatio) }
        }
    } catch { }

    # ── 同时备份行：与上一行共用 $lblW / $col2X，同高同 Y ──
    $rowY = $fmtY + (S 26) + (S 4)
    $lbInc = New-Object System.Windows.Forms.Label
    $lbInc.Text = '同时备份'
    $lbInc.AutoSize = $false
    $lbInc.Size = New-Object System.Drawing.Size($lblW, (S 24))
    $lbInc.TextAlign = 'MiddleLeft'
    $lbInc.ForeColor = $clrText
    $lbInc.Location = New-Object System.Drawing.Point($pad, $rowY)
    $dlg.Controls.Add($lbInc)

    $chkPanel = New-Object System.Windows.Forms.CheckBox
    $chkPanel.Text = '面板程序'
    $chkPanel.AutoSize = $false
    $chkPanel.Size = New-Object System.Drawing.Size($wChkP, (S 24))
    $chkPanel.CheckAlign = 'MiddleLeft'
    $chkPanel.TextAlign = 'MiddleLeft'
    $chkPanel.Checked = [bool]$cfg.panel
    $chkPanel.ForeColor = $clrText
    $chkPanel.Location = New-Object System.Drawing.Point(($pad + $lblW), $rowY)
    $dlg.Controls.Add($chkPanel)

    $chkFull = New-Object System.Windows.Forms.CheckBox
    $chkFull.Text = '浏览器程序'
    $chkFull.AutoSize = $false
    $chkFull.Size = New-Object System.Drawing.Size($wCol2, (S 24))
    $chkFull.CheckAlign = 'MiddleLeft'
    $chkFull.TextAlign = 'MiddleLeft'
    $chkFull.Checked = [bool]$cfg.full
    $chkFull.ForeColor = $clrText
    $chkFull.Location = New-Object System.Drawing.Point($col2X, $rowY)
    $dlg.Controls.Add($chkFull)

    $tipPanelTxt = ('一并打包面板 EXE（压缩后约 +' + $panelMbTxt + ' MB），换机解压双击即可部署 Edge')
    $tipFullTxt = $(if ($edgeMbTxt) { '一并打包 Edge 程序目录（压缩后约 +' + $edgeMbTxt + ' MB），适合离线换机或重装' } else { '当前目录未检测到 Edge 程序，仅打包用户数据' })
    $dlgTip.SetToolTip($chkPanel, $tipPanelTxt)
    $dlgTip.SetToolTip($chkFull, $tipFullTxt)

    # 原生勾选控件在深色下按系统「浅色主题」画 glyph（实测：未勾复选框是 243,243,243 纯白块、
    # 单选环是 0,95,184 的暗蓝，压在 #14171F 弹窗底上几乎看不见，看着像被盖住）。
    # 不重绘，只让 Windows 用深色主题画它 —— 与日志框 / 目录列表滚动条同一个入口。
    $chk.Add_HandleCreated({ [ThemeHelper]::ApplyDarkScroll($chk.Handle, $script:isDark) })
    $rb7z.Add_HandleCreated({ [ThemeHelper]::ApplyDarkScroll($rb7z.Handle, $script:isDark) })
    $rbZip.Add_HandleCreated({ [ThemeHelper]::ApplyDarkScroll($rbZip.Handle, $script:isDark) })
    $chkPanel.Add_HandleCreated({ [ThemeHelper]::ApplyDarkScroll($chkPanel.Handle, $script:isDark) })
    $chkFull.Add_HandleCreated({ [ThemeHelper]::ApplyDarkScroll($chkFull.Handle, $script:isDark) })

    # ── 统一底部操作栏（恢复入口已挪到主界面「缓存与备份」组）──
    [void](Add-DialogFooter $dlg $w ($rowY + (S 26)) '开始备份' 'primary')
    $res = $dlg.ShowDialog($form)
    $enc = [bool]$chk.Checked
    $keep = Normalize-Keep $boxKeep.Text
    $dirOut = [string]$script:pendingBackupDir
    $script:pendingBackupDir = ''
    try { $dlgTip.Dispose() } catch { }   # 弹窗销毁前释放专属 ToolTip
    $dlg.Dispose()
    $fmtOut = if ($rbZip.Checked -and $script:packerSupportsZip) { 'zip' } else { '7z' }
    return @{ Start = ($res -eq 'OK'); Encrypt = $enc; Fmt = $fmtOut; Keep = $keep; Dir = $dirOut; Full = [bool]$chkFull.Checked; Panel = [bool]$chkPanel.Checked }
}
function Show-PwDialog([string]$title, [string]$note, [bool]$confirm, [System.Windows.Forms.Form]$Owner = $null) {
    # 按文字实测高度自适应；密码框统一走 New-TextInput，与备份弹窗视觉一致
    $w = S 460
    $pad = S 16
    $inner = $w - 2 * $pad
    $dlg = New-DialogBase $title $w -Owner $Owner

    $hNote = Get-TextHeight $note $fontBase $inner
    $lb = New-Object System.Windows.Forms.Label
    $lb.AutoSize = $false
    $lb.Size = New-Object System.Drawing.Size($inner, ($hNote + (S 4)))
    $lb.Location = New-Object System.Drawing.Point($pad, $pad)
    $lb.ForeColor = $clrMuted
    $lb.Text = $note
    $dlg.Controls.Add($lb)

    $y = $pad + $hNote + (S 12)
    $in1 = New-TextInput $dlg $pad $y $inner (S 28) '' 'Left' -Password
    $t1 = $in1.Box
    $y = $y + (S 28) + (S 10)
    $t2 = $null
    if ($confirm) {
        $in2 = New-TextInput $dlg $pad $y $inner (S 28) '' 'Left' -Password
        $t2 = $in2.Box
        $y = $y + (S 28) + (S 10)
    }

    [void](Add-DialogFooter $dlg $w ($y - (S 4)) '确定' 'primary')
    $dlg.Add_Shown({ $t1.Focus() })
    # 关键：ShowDialog(owner) 会**重置**模态所有者，必须传同一个 owner；
    # 否则 New-DialogBase 里设的 -Owner 在这里被覆盖（嵌套弹窗再次错位）。
    $ownerWin = if ($Owner -and -not $Owner.IsDisposed) { $Owner } else { $form }
    $res = $dlg.ShowDialog($ownerWin)
    $v1 = $t1.Text
    $v2 = if ($t2) { $t2.Text } else { '' }
    $dlg.Dispose()
    if ($res -ne 'OK') { return $null }
    if ($confirm -and $v1 -ne $v2) { Write-Log '两次输入的密码不一致，没保存' 'warn'; return $null }
    if ([string]::IsNullOrWhiteSpace($v1)) { return $null }
    return $v1
}
function Show-ProgressWindow([string]$title, [switch]$TopMost) {
    # 通用进度窗：上行左阶段右百分比耗时 + 中间 8px 锐利直条 + 下行单行省略文件名（留白充裕，适配双主题）
    $w = S 460
    $pad = S 16
    $inner = $w - 2 * $pad
    $dlg = New-DialogBase $title $w -NoClose
    $dlg.BackColor = $clrCard

    $metaW = S 152
    $lbStatus = New-Object System.Windows.Forms.Label
    $lbStatus.AutoSize = $false
    $lbStatus.AutoEllipsis = $true
    $lbStatus.UseMnemonic = $false
    $lbStatus.Font = $fontGroup
    $lbStatus.Size = New-Object System.Drawing.Size(($inner - $metaW - (S 8)), (S 22))
    $lbStatus.Location = New-Object System.Drawing.Point($pad, $pad)
    $lbStatus.ForeColor = $clrText
    $lbStatus.TextAlign = 'MiddleLeft'
    $lbStatus.Text = '准备中…'
    $dlg.Controls.Add($lbStatus)

    $lbMeta = New-Object System.Windows.Forms.Label
    $lbMeta.AutoSize = $false
    $lbMeta.AutoEllipsis = $true
    $lbMeta.UseMnemonic = $false
    $lbMeta.Font = $fontSmall
    $lbMeta.Size = New-Object System.Drawing.Size($metaW, (S 22))
    $lbMeta.Location = New-Object System.Drawing.Point(($w - $pad - $metaW), $pad)
    $lbMeta.ForeColor = $clrMuted
    $lbMeta.TextAlign = 'MiddleRight'
    $lbMeta.Text = ''
    $dlg.Controls.Add($lbMeta)

    $bar = New-Object FlatProgress
    $bar.BackColor = $clrCard
    $bar.BarColor = $clrAccent
    $bar.TrackColor = $clrTrack
    $bar.TrackBorderColor = $clrTrackEdge
    $bar.Value = 0
    $bar.Indeterminate = $true
    $bar.Size = New-Object System.Drawing.Size($inner, (S 8))
    $bar.Location = New-Object System.Drawing.Point($pad, ($pad + (S 30)))
    $dlg.Controls.Add($bar)

    # TopLeft 固定顶基线 + UseMnemonic=$false + AutoEllipsis=$true，避免中英文路径切换时上下跳动
    $lbFile = New-Object System.Windows.Forms.Label
    $lbFile.AutoSize = $false
    $lbFile.AutoEllipsis = $true
    $lbFile.UseMnemonic = $false
    $lbFile.Font = $fontSmall
    $lbFile.Size = New-Object System.Drawing.Size($inner, (S 20))
    $lbFile.Location = New-Object System.Drawing.Point($pad, ($pad + (S 48)))
    $lbFile.ForeColor = $clrMuted
    $lbFile.TextAlign = 'TopLeft'
    $lbFile.Text = ''
    $dlg.Controls.Add($lbFile)

    $fileBottom = $pad + (S 48) + (S 20)
    $baseH = $fileBottom + $pad
    $dlg.ClientSize = New-Object System.Drawing.Size($w, $baseH)
    if ($TopMost) { $dlg.TopMost = $true }
    Show-DialogCentered $dlg
    $dlg.Show()
    [System.Windows.Forms.Application]::DoEvents()
    return @{ Form = $dlg; Status = $lbStatus; Meta = $lbMeta; File = $lbFile; Bar = $bar; Start = (Get-Date) }
}




function Invoke-CleanAndBackup([bool]$plaintext = $false, [switch]$Force, [switch]$Silent, [switch]$Full, [switch]$Panel) {
    # 一键：备份用户数据。$Silent 供"更新前自动备份"用：不弹窗、失败返回 $false。
    $packer = Find-Packer
    if (-not $packer) {
        Write-Log '面板内置的 7za 不在（多半被杀毒软件删了）。关掉面板重新打开会自动解包恢复。' 'err'
        return $false
    }
    $dataDir = Join-Path $pkgRoot 'Data'
    if (-not (Test-Path -LiteralPath $dataDir)) { Write-Log ('找不到数据目录：' + $dataDir) 'err'; return $false }

    # 1) 读偏好（方式 / 保留份数 / 目标目录）
    $cfg = Get-BackupCfg
    $encrypt = ($cfg.last -ne 'plain')
    $fmt = if ($cfg.fmt -eq 'zip' -and $script:packerSupportsZip) { 'zip' } else { '7z' }
    $keep = Normalize-Keep $cfg.keep
    $targetDir = Resolve-BackupDir $cfg.dir
    $full = [bool]$Full
    $panel = [bool]$Panel
    $running = @(Get-PackageProcs).Count

    if ($Silent) {
        if ($plaintext) { $encrypt = $false }
    } elseif ($RunOnce) {
        if ($plaintext) { $encrypt = $false }
    } else {
        try {
            $ans = Show-BackupDialog ($running -gt 0) $cfg
            if (-not $ans.Start) { Write-Log '已取消备份'; return $false }
            $encrypt = [bool]$ans.Encrypt
            $fmt = if ($ans.Fmt -eq 'zip' -and $script:packerSupportsZip) { 'zip' } else { '7z' }
            $keep = [int]$ans.Keep
            $full = [bool]$ans.Full
            $panel = [bool]$ans.Panel
            $cfg.last = $(if ($encrypt) { 'encrypted' } else { 'plain' })
            $cfg.fmt = $fmt
            $cfg.keep = $keep
            $cfg.dir = [string]$ans.Dir
            $cfg.panel = $panel
            $cfg.full = $full
            $targetDir = Resolve-BackupDir $cfg.dir
        } catch {
            Write-Log ('备份没能开始：' + $_.Exception.Message) 'err'
            return $false
        }
    }
    if (-not $Silent) { Save-BackupCfg $cfg }

    # 空间预检：打包时目标目录会同时存在 .tmp（≈数据体积），至少留 500 MB
    try {
        $freeMB = Get-DriveFreeMB $targetDir
        if ($null -ne $freeMB -and $freeMB -lt 500) { Write-Log ('磁盘剩余空间不足（' + $freeMB + ' MB，至少要 500 MB），已中止备份') 'err'; return $false }
    } catch { }

    Write-Log '开始：清理缓存 + 备份用户数据…'

    # 2) Edge 必须先退出，否则文件被占用、数据也不一致
    if ($running -gt 0) {
        if (-not (Close-Edge)) { Write-Log 'Edge 没能完全关闭，已中止备份' 'err'; return $false }
    }
    Write-Log ('打包器：' + $packer)

    # 3) 加密就用本机存好的密码；没有就当场设一个
    $pw = $null
    if ($encrypt) {
        $pw = Get-BackupPw
        if (-not $pw) {
            if ($RunOnce -or $Silent) {
                Write-Log '没有可用密码，这次改做未加密备份' 'warn'
                $encrypt = $false
            } else {
                $pw = Show-PwDialog '备份密码' '设置备份密码。忘记密码后，备份文件将无法打开。' $true
                if (-not $pw) { Write-Log '没设密码，已取消备份' 'warn'; return $false }
                if ($pw -notmatch '^[\x21-\x7E]{6,64}$' -or $pw -match '["\\]') { Write-Log '密码只能用 6–64 位字母、数字和常见符号（不能含引号或反斜杠）' 'err'; return $false }
                try { Set-BackupPw $pw } catch { Write-Log ('密码保存失败，已取消：' + $_.Exception.Message) 'err'; return $false }
            }
        }
    }
    Write-Log ('本次备份：' + $(if ($encrypt) { '已加密' } else { '未加密' }))
    if (-not $Silent) { Set-Busy $true '清理中…' }
    $fpNow = $null
    try {
        # 3) 常规清理
        Write-Log '步骤 1/3：常规清理缓存…'
        $rc = Invoke-Ps $cleaner @('-Apply', '-Quiet', '-Root', $pkgRoot)
        Write-CleanerOutput $rc.Output -Brief
        if ($rc.Code -ne 0) { Write-Log ('清理返回码 ' + $rc.Code + '，继续备份') 'warn' }


        # 4.5) 无变化跳过（D12）：清理之后再算指纹——Edge 一上网就改 BrowserMetrics 等文件，
        #      清理前的指纹几乎不可能与上次一致，必须先清再算。
        $fpNow = Get-DataFingerprint $dataDir
        if ($fpNow -and -not $Force) {
            $lastStamp = Get-LastBackupStamp
            # 勾选项也算"内容"：数据没变、但上次只打了数据包、这次勾了面板 → 不能当没变化跳过
            $lastFmt = if ($lastStamp -and ($lastStamp.PSObject.Properties.Name -contains 'fmt') -and $lastStamp.fmt) { [string]$lastStamp.fmt } else { '7z' }
            $sameShape = $lastStamp -and ([bool]$lastStamp.full -eq $full) -and ([bool]$lastStamp.panel -eq $panel) -and ($lastFmt -eq $fmt)
            if ($lastStamp -and $lastStamp.fp -eq $fpNow -and $sameShape) {
                Write-Log ('数据与上次备份一致（指纹 ' + $fpNow.Substring(0, 12) + '…），本次跳过打包。要强制备份：按住 Shift 点「清理并备份」') 'ok'
                Set-BackupButtonState $false
                return $true
            }
        }

        # 5) 打包到 .tmp，校验通过才改名（旧备份绝不先删）
        $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
        $prefix = if ($full) { 'Edge_Portable_Full_' } else { 'Edge_Portable_Data_' }
        $ext = if ($fmt -eq 'zip') { '.zip' } else { '.7z' }
        $out = Join-Path $targetDir ($prefix + $stamp + $ext)
        $tmp = Join-Path $targetDir ('Edge_Portable.tmp' + $ext)
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        Write-Log ('步骤 2/3：打包到 ' + (Split-Path $out -Leaf) + ' …')
        $lblHint.Text = '打包中…'
        [System.Windows.Forms.Application]::DoEvents()
        $script:backupDlg = $null
        $script:backupPct = 0
        try { $script:backupDlg = Show-ProgressWindow '正在备份' } catch { }   # 进度窗只是锦上添花，失败不影响备份

        if ($fmt -eq 'zip') {
            # zip 偏向压缩率选 -mx7（Deflate Maximum）+ 多线程；加密走 ZipCrypto 以兼容 Win10/11 资源管理器自带解压
            $mxLevel = if ($env:EP_TEST_LIGHT -eq '1') { '-mx1' } else { '-mx7' }
            $argList = @('a', '-tzip', $mxLevel, '-mmt=on', '-bsp1', '-bso1')
            if ($pw) { $argList += @('-p', '-mem=ZipCrypto') }
        } else {
            $mxLevel = if ($env:EP_TEST_LIGHT -eq '1') { '-mx1' } else { '-mx4' }
            $argList = @('a', '-t7z', $mxLevel, '-mmt=on', '-md=16m', '-bsp1', '-bso1')
            if ($pw) { $argList += @('-p', '-mhe=on') }
        }
        # 两个可选项互相独立：面板程序（约 1 MB）/ 浏览器程序（约 218 MB）；文件名前缀只按"带不带 Edge"分
        $panelIncluded = $false
        if ($full) {
            $argList += @($tmp, 'Data', 'Edge', '-x!Edge\_old', '-x!Edge\_old\*')
        } else {
            $argList += @($tmp, 'Data')
        }
        if ($panel) {
            $selfExe = Get-PanelExePath
            $selfName = if ($selfExe) { Split-Path -Leaf $selfExe } else { '' }
            $inPkg = $selfExe -and ((Split-Path -Parent $selfExe).TrimEnd('\') -eq $pkgRoot.TrimEnd('\'))
            if ($selfExe -and (Test-Path -LiteralPath $selfExe) -and ($selfName -match $script:panelExeNameRe)) {
                # 即使跨目录运行面板，传入完整路径也能将面板 EXE 置于归档顶层
                $argList += $(if ($inPkg) { $selfName } else { $selfExe })
                $panelIncluded = $true
            } elseif ($selfName) {
                Write-Log ('面板文件名不在白名单（' + $selfName + '），未打入备份包；请使用标准文件名 EdgePanel.exe 或 Edge面板.exe') 'warn'
            } else {
                Write-Log '未定位到当前面板 EXE，未打入备份包' 'warn'
            }
        }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $packer
        $psi.Arguments = (($argList | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ')
        $psi.WorkingDirectory = $pkgRoot
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        if ($pw) { $psi.RedirectStandardInput = $true }
        $proc = [System.Diagnostics.Process]::Start($psi)
        $script:backupProc = $proc
        if ($pw) {
            try { $proc.StandardInput.WriteLine($pw); $proc.StandardInput.Flush() } catch { }
            try { $proc.StandardInput.Close() } catch { }
        }
        $errTask = $proc.StandardError.ReadToEndAsync()
        $n = 0
        # 非阻塞读：ReadLine() 会在 7za 闷头压 16 MB 块时整条线程冻住好几秒（进度窗和秒表都不动）。
        # 这里改成 ReadLineAsync + 30ms 轮询 + 每 120ms 固定刷一次 UI，秒表与进度条都能平稳走。
        $pctNow = 0
        $curName = ''
        $lastUi = [Environment]::TickCount
        $lastPump = [Environment]::TickCount
        $readTask = $proc.StandardOutput.ReadLineAsync()
        while ($true) {
            if ($readTask.IsCompleted) {
                $line = $readTask.Result
                if ($null -eq $line) {
                    if ($proc.HasExited) { break }
                    $readTask = $proc.StandardOutput.ReadLineAsync()
                } else {
                    $n++
                    if ($line -match '(\d+)%') { $pctNow = [int]$matches[1]; if ($pctNow -gt 100) { $pctNow = 100 } }
                    if ($line -match 'Compressing[:]?\s*(.+)$') { $curName = $matches[1].Trim() }
                    elseif ($line -match '^\s*\d+%\s+\S+\s+\S+\s+(.+)$') { $curName = $matches[1].Trim() }
                    $readTask = $proc.StandardOutput.ReadLineAsync()
                }
            } else {
                Start-Sleep -Milliseconds 15
            }
            $nowTick = [Environment]::TickCount
            if (($nowTick - $lastUi) -ge 120) {
                $lastUi = $nowTick
                if ($pctNow -ge $script:backupPct) { $script:backupPct = $pctNow }
                if ($script:backupDlg) {
                    if ($script:backupPct -gt 0 -and $script:backupDlg.Bar.Indeterminate) { $script:backupDlg.Bar.Indeterminate = $false }
                    if ($script:backupPct -ge $script:backupDlg.Bar.Value) { $script:backupDlg.Bar.Value = $script:backupPct }
                    $secs = [int]((Get-Date) - $script:backupDlg.Start).TotalSeconds
                    $script:backupDlg.Status.Text = '正在打包用户数据…'
                    if ($script:backupDlg.Meta) { $script:backupDlg.Meta.Text = ($script:backupDlg.Bar.Value.ToString() + '% · ' + $secs + ' 秒') }
                    $script:backupDlg.File.Text = $curName
                }
                try { $lblHint.Text = ('打包 ' + $script:backupPct + '%') } catch { }
            }
            # 消息泵按 16ms 放行（≈60fps）：进度条缓动才有帧可走；文字仍 120ms 节流
            if (($nowTick - $lastPump) -ge 16) {
                $lastPump = $nowTick
                [System.Windows.Forms.Application]::DoEvents()
            }
            # 关窗即停：别让 7za 变成孤儿继续写 .tmp（FormClosing 也会 Kill，这里是双保险）
            if ($script:closeRequested) {
                try { if (-not $proc.HasExited) { $proc.Kill(); [void]$proc.WaitForExit(1000) } } catch { }
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                Write-Log '已取消打包（关窗）' 'warn'
                return $false
            }
        }
        $tail = $proc.StandardOutput.ReadToEnd()
        $errRaw = $errTask.Result
        $code = $proc.ExitCode
        $proc.Dispose()
        $script:backupProc = $null
        Get-ChildItem -LiteralPath $targetDir -Filter ('Edge_Portable.tmp' + $ext + '.tmp*') -ErrorAction SilentlyContinue |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }

        if ($code -ne 0) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            $errText = if ($errRaw -and $errRaw.Trim()) { '：' + (($errRaw -split "`r?`n" | Where-Object { $_.Trim() }) -join ' / ') } else { '' }
            Write-Log ('打包失败（7za 退出码 ' + $code + '，非 0 一律判失败）' + $errText) 'err'
            if ($tail) { Write-Log $tail 'err' }
            return $false
        }

        # 6) 打包后校验：完整性 + 加密断言
        Write-Log '步骤 3/3：校验备份包…'
        # 打包已结束：进度窗别急着关，置满并切文案，盖住校验那 1–2 秒的空白
        if ($script:backupDlg) {
            try {
                $script:backupDlg.Bar.Indeterminate = $true
                $script:backupDlg.Status.Text = '正在校验备份包…'
                if ($script:backupDlg.Meta) { $script:backupDlg.Meta.Text = '校验中' }
                $script:backupDlg.File.Text = '校验完成后将自动关闭'
                [System.Windows.Forms.Application]::DoEvents()
            } catch { }
        }
        # 密码走 stdin（不带 -p 时 7za 会从 stdin 读），避免 -p<密码> 被 PowerShell 拆坏
        $verifyArgs = @('t', $tmp)
        $vt = Invoke-Packer $packer $verifyArgs $pkgRoot $pw
        if ($vt.Code -ne 0) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            Write-Log ('校验失败（7za t 退出码 ' + $vt.Code + '），已删除临时包，旧备份未动') 'err'
            return $false
        }
        if ($pw) {
            $listArgs = @('l', '-slt', $tmp)
            $lt = Invoke-Packer $packer $listArgs $pkgRoot $pw
            # 逐条解析：7-Zip 对 0 字节文件不做加密（没有内容可加密，Encrypted 记 -），
            # 所以断言只针对"非空文件"；空文件单独计数并在日志里说明，避免误判成加密失败。
            $raw = [string]$lt.Out
            $blocks = @($raw -split '(?m)^Path = ' | Where-Object { $_ -match '(?m)^Size = ' })
            $files = 0
            $encFiles = 0
            $empty = 0
            foreach ($b in $blocks) {
                if ($b -match '(?m)^Attributes = D') { continue }
                $sz = 0
                $mSz = [regex]::Match($b, '(?m)^Size = (\d+)')
                if ($mSz.Success) { $sz = [int]$mSz.Groups[1].Value }
                if ($sz -le 0) { $empty++; continue }
                $files++
                if ($b -match '(?m)^Encrypted = \+') { $encFiles++ }
            }
            $isEncMethod = if ($fmt -eq 'zip') { ($raw -match '(?m)^Method = .*ZipCrypto') } else { ($raw -match '(?m)^Method = .*7zAES') }
            if ($lt.Code -ne 0 -or -not $isEncMethod -or $files -lt 1 -or $encFiles -lt $files) {
                # 断言不通过＝包没按预期加密：删掉临时包并中止，绝不能改名上线、更不能删旧备份
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                Write-Log ('加密没生效（已加密 ' + $encFiles + ' / 共 ' + $files + ' 个文件），已丢弃这次生成的临时文件，旧备份没动') 'err'
                return $false
            } else {
                $encOkMsg = if ($fmt -eq 'zip') { '已确认整套 ZIP 备份均已 ZipCrypto 加密（兼容 Win10 自带解压）' } else { '已确认整套 7z 备份均已加密（文件名已隐藏）' }
                Write-Log $encOkMsg 'ok'
            }
        }
        Write-Log '完整性校验通过' 'ok'

        # 7) 改名 + 合并轮转：数据包与完整包共用保留最近 N 份额度，严格按文件名时间戳倒序（避免 Full_ 字母序排在 Data_ 前面）
        Move-Item -LiteralPath $tmp -Destination $out -Force
        # 只轮转「带时间戳的标准包」：手动去掉时间戳改名的包（如 Edge_Portable_Data_重要.7z）
        # 用户意图几乎一定是永久留存，一律不参与自动删除。它们仍能被「从备份恢复」正常列出。
        $all = @(Get-ChildItem -LiteralPath $targetDir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^(?i)Edge_Portable_(Data|Full)_\d{8}-\d{6}\.(7z|zip)$' } |
            Sort-Object { ([regex]::Match($_.Name, '(\d{8}-\d{6})').Groups[1].Value) } -Descending)
        $kept = @($all | Select-Object -First $keep)
        $all | Select-Object -Skip $keep | ForEach-Object {
            $delKind = if ($_.Name -like '*_Full_*') { '完整包' } else { '数据包' }
            try { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop; Write-Log ('已删除较旧' + $delKind + '：' + $_.Name) 'warn' } catch { Write-Log ('删除较旧' + $delKind + '失败（' + $_.Name + '）：' + $_.Exception.Message) 'warn' }
        }
        $mb = [math]::Round((Get-Item -LiteralPath $out).Length / 1MB, 1)
        $kindParts = @('Data\')
        if ($full) { $kindParts += 'Edge\' }
        if ($panelIncluded) { $kindParts += '面板 EXE' }
        $kindTag = if ($full) { '完整包' } else { '数据包' }
        Write-Log ('备份完成：' + (Split-Path $out -Leaf) + '（' + $mb + ' MB，' + $kindTag + '（' + ($kindParts -join ' + ') + '），' + $(if ($encrypt) { '已加密' } else { '未加密' }) + '，当前共保留 ' + $kept.Count + ' 份）') 'ok'
        if ($fpNow) { Save-LastBackupStamp $fpNow (Split-Path $out -Leaf) $full $panel $fmt; Set-BackupButtonState $false }
        if ($full) {
            Write-Log ('完整包用法：解压到任意目录即可用（含 ' + ($kindParts -join ' + ') + '）。') 'warn'
        } elseif ($panelIncluded) {
            Write-Log '包里带面板：换机时解压双击 EdgePanel.exe，点「部署并瘦身」即可就地装好 Edge（无需另外下面板）。' 'warn'
        } else {
            Write-Log '恢复方法：直接在面板点「从备份恢复」即可一键还原（含完整校验与回滚保护）。' 'warn'
        }
        if (($full -or $panelIncluded) -and $keep -le 1) {
            Write-Log ('提示：当前保留份数为 1，下次日常备份会覆盖这份' + $kindTag + '；如需保留请把份数调到 2 以上。') 'warn'
        }
        return $true
    } catch {
        Write-Log ('执行失败：' + $_.Exception.Message) 'err'
        return $false
    } finally {
        $script:backupProc = $null
        if ($script:backupDlg) {
            try { $script:backupDlg.Form.Close() } catch { }
            try { $script:backupDlg.Form.Dispose() } catch { }
            $script:backupDlg = $null
        }
        if (-not $Silent -and -not $script:closeRequested -and -not $form.IsDisposed) {
            Set-Busy $false
            Update-StatusAsync
        }
    }
}
# ---------------- D1：从备份恢复（含 5 道护栏） ----------------
function Get-BackupPackages {
    # 备份目录里的候选包（数据包 + 完整包），按时间戳倒序（最新的在前）
    $dir = Resolve-BackupDir (Get-BackupCfg).dir
    return @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^(?i)Edge_Portable_(Data|Full)_.*\.(7z|zip)$' } |
            Sort-Object { $m = [regex]::Match($_.Name, '(\d{8}-\d{6})'); if ($m.Success) { $m.Groups[1].Value } else { $_.Name } } -Descending)
}

function Test-ArchiveSafe([string]$path, [string]$pw, [string]$packer) {
    # 只读检查：能否打开 + 条目是否安全 + 顶层结构 + 解压后总大小
    $args = @('l', '-slt', $path)
    # 密码走 stdin：不带 -p 时 7za 需要密码才读 stdin，对/错密码可区分（实测三种特殊字符均正常）
    $r = Invoke-Packer $packer $args $pkgRoot $pw
    $out = @{ Ok = $false; Reason = ''; TotalBytes = 0; HasData = $false; HasEdge = $false }
    if ($r.Code -ne 0) {
        $out.Reason = if ($pw) { '密码不对，或者包已损坏' } else { '包打不开（可能需要密码，或已损坏）' }
        return $out
    }
    $raw = [string]$r.Out
    $blocks = @($raw -split '(?m)^Path = ' | Where-Object { $_ -match '(?m)^Size = ' })
    $tops = @{}
    $total = [long]0
    foreach ($b in $blocks) {
        $lines = $b -split "`n"
        $p0 = $lines[0].Trim()
        if (-not $p0) { continue }
        # 路径穿越 / 绝对路径一律拒绝
        if ($p0 -match '^[A-Za-z]:' -or $p0 -match '\.\.' -or $p0.StartsWith('\') -or $p0.StartsWith('/')) {
            $out.Reason = ('包里含有不安全路径：' + $p0)
            return $out
        }
        $mSz = [regex]::Match($b, '(?m)^Size = (\d+)')
        if ($mSz.Success) { $total += [long]$mSz.Groups[1].Value }
        $top = ($p0 -split '\\')[0]
        if ($top) { $tops[$top] = $true }
    }
    # 完整包可能带一份面板 EXE（换机时解压即用）：只放行已知的两个名字，其它顶层项一律拒收
    $bad = @($tops.Keys | Where-Object { $_ -ne 'Data' -and $_ -ne 'Edge' -and $_ -notmatch $script:panelExeNameRe })
    if ($bad.Count -gt 0) {
        $out.Reason = ('包顶层不是 Data/Edge（发现：' + ($bad -join '、') + '），不像是本面板生成的备份')
        return $out
    }
    $out.HasData = $tops.ContainsKey('Data')
    $out.HasEdge = $tops.ContainsKey('Edge')
    if (-not $out.HasData) { $out.Reason = '包里没有 Data 目录'; return $out }
    $out.TotalBytes = $total
    $out.Ok = $true
    return $out
}



function Prompt-IfEdgeRunning([switch]$LogOnly) {
    <#  -LogOnly：只记日志、不弹模态框。启动时用这个 —— 用户可能只是打开面板看一眼状态/查版本/切目录，
        一进来就被"要不要关 Edge"打断体验很差；真正点到需要关 Edge 的操作（更新/瘦身/清理/备份/恢复/切模式）时再问。 #>
    if ($env:EP_NO_PROMPT -eq '1' -or $RunOnce -or $script:closeRequested -or $form.IsDisposed) { return }
    $running = @(Get-PackageProcs)
    if ($running.Count -gt 0) {
        Write-Log ('检测到本包 Edge 正在运行（' + $running.Count + ' 个进程）') 'warn'
        if ($LogOnly) {
            Write-Log '保持运行；等你要瘦身/清理/备份/切换模式时，面板会再问一次要不要关。' 'warn'
            return
        }
        $script:startupModalShown = $true   # 启动期已弹过框，后续启动期弹窗让位（避免连着弹两个）
        $ansRun = $(if (Show-DialogAsk 'Edge 正在运行' ("当前便携包 Edge 正在运行（" + $running.Count + " 个进程）。`r`n`r`n" + "执行瘦身、清理或更新前需先退出浏览器。`r`n`r`n" + "是否现在关闭？（先正常关闭窗口，8 秒未退出将强制结束，不影响系统其他浏览器）") '关闭并继续' '暂不') { 'Yes' } else { 'No' })
        if ($ansRun -eq 'Yes') { Close-Edge }
        else { Write-Log '保持运行；等你要瘦身/清理/备份时，面板会再问一次要不要关。' 'warn' }
    }
}

function Show-PkgPickerDialog([string[]]$foundDirs, [string]$curExeDir, [string]$lastSaved, [bool]$allowDeployHere) {
    # 统一目录选择弹窗：支持多份便携 Edge 选择、空目录全新部署二选一（默认选中上次或首个已发现便携 Edge）、以及手动浏览目录
    $w = S 560
    $pad = S 16
    $inner = $w - 2 * $pad
    $dlg = New-DialogBase '选择便携 Edge 目录' $w
    $tipText = '检测到本机已有便携 Edge，请选择要管理的目录（或浏览指定其他目录）。'
    $hTip = Get-TextHeight $tipText $fontSmall $inner
    $tip = New-Object System.Windows.Forms.Label
    $tip.AutoSize = $false
    $tip.Font = $fontSmall
    $tip.Size = New-Object System.Drawing.Size($inner, ($hTip + (S 2)))
    $tip.Location = New-Object System.Drawing.Point($pad, $pad)
    $tip.ForeColor = $clrMuted
    $tip.Text = $tipText
    $dlg.Controls.Add($tip)

    $lbY = $pad + $hTip + (S 10)
    $list = New-Object System.Windows.Forms.ListBox
    $list.Dock = 'Fill'
    $list.IntegralHeight = $false
    $list.Font = $fontSmall
    $list.BorderStyle = 'None'
    $list.BackColor = $clrCard
    $list.ForeColor = $clrText
    $list.Add_HandleCreated({ [ThemeHelper]::ApplyDarkScroll($list.Handle, $script:isDark) })
    $listBox = New-Object CardPanel
    $listBox.BackColor = $clrCard
    $listBox.Location = New-Object System.Drawing.Point($pad, $lbY)
    $listH = S 140
    $listBox.Size = New-Object System.Drawing.Size($inner, $listH)
    $listBox.BorderColor = $clrCardEdge
    $listBox.Padding = New-Object System.Windows.Forms.Padding((S 6), (S 6), (S 6), (S 6))
    $listBox.Controls.Add($list)
    $dlg.Controls.Add($listBox)

    $choices = New-Object System.Collections.ArrayList
    $defIdx = 0
    foreach ($d in @($foundDirs)) {
        $verDir = Resolve-VersionDir (Join-Path $d 'Edge') 'msedge.exe'
        $verTxt = if ($verDir) { Split-Path -Leaf $verDir } else { '已就绪' }
        $mark = if ($lastSaved -and $d.Equals($lastSaved, [System.StringComparison]::OrdinalIgnoreCase)) { '（上次）' } else { '' }
        $idx = $choices.Add([pscustomobject]@{ Kind = 'existing'; Path = $d })
        [void]$list.Items.Add(('{0} ｜ {1}{2}' -f $d, $verTxt, $mark))
        if ($mark) { $defIdx = $idx }
    }
    if ($allowDeployHere -and $curExeDir) {
        [void]$choices.Add([pscustomobject]@{ Kind = 'deploy'; Path = $curExeDir })
        [void]$list.Items.Add(('在当前目录全新部署 ｜ ' + $curExeDir))
    }
    if ($list.Items.Count -gt 0) { $list.SelectedIndex = $defIdx }

    $script:pickedBrowseDir = ''
    $script:pickedBrowseKind = ''
    $ft = Add-DialogFooter $dlg $w ($lbY + $listH) '确定' 'primary'
    $wBrowse = [int][math]::Max((S 98), ((Measure-TextWidthDpi '浏览目录…' $fontBase) + (S 24)))
    $btnBrowse = New-DialogBtn $ft.Footer $pad (S 13) $wBrowse (S 30) '浏览目录…' 'secondary'
    $btnBrowse.Add_Click({
        $gotB = Select-FolderDialog '选择便携 Edge 根目录（包含 Edge\msedge.exe）' '' $dlg.Handle
        if ($gotB) {
            if (Test-PortableEdgeDir $gotB) {
                $script:pickedBrowseDir = $gotB
                $script:pickedBrowseKind = 'existing'
                $dlg.DialogResult = 'OK'
                $dlg.Close()
            } else {
                # 空目录 / 只有 Data\（还没有 Edge 本体）也允许切过去：进入"未安装，可在此部署"状态，
                # 否则用户想在别处从零装一套就没有入口了（2026-12-01 反馈）。
                $safeB = Test-SafeDeployDir $gotB
                if ($safeB.Ok) {
                    $script:pickedBrowseDir = $gotB
                    $script:pickedBrowseKind = 'deploy'
                    $dlg.DialogResult = 'OK'
                    $dlg.Close()
                } else {
                    $others = (($safeB.Others | Select-Object -First 3) -join '、')
                    Write-Log ('所选目录既不是便携 Edge 目录、也不能在此部署（发现无关项：' + $others + '）') 'warn'
                }
            }
        }
    })
    $res = $dlg.ShowDialog($form)
    $sel = $list.SelectedIndex
    $browsed = $script:pickedBrowseDir
    $browsedKind = $script:pickedBrowseKind
    $script:pickedBrowseDir = ''
    $script:pickedBrowseKind = ''
    $dlg.Dispose()
    if ($res -ne 'OK') { return $null }
    if ($browsed) { return [pscustomobject]@{ Kind = $(if ($browsedKind) { $browsedKind } else { 'existing' }); Path = $browsed } }
    if ($sel -ge 0 -and $sel -lt $choices.Count) { return $choices[$sel] }
    return $null
}

function Update-PathLabel {
    # 路径按可用宽做中段省略，NoPadding 紧贴文字收口，后跟「· 切换目录」
    if (-not $lblSub) { return }
    $t = Format-MiddleEllipsisPath $pkgRoot $fontSub ($subMaxW - (S 2))
    $lblSub.Text = $t
    $w = [int][Math]::Min($lblSub.PreferredWidth, $subMaxW)   # 同上：改用 PreferredWidth，不再被 125% DPI 放大
    if ($w -gt $subMaxW) { $w = $subMaxW }
    $lblSub.Size = New-Object System.Drawing.Size([int]$w, (S 20))
    if ($script:lblSubSep) {
        $script:lblSubSep.Location = New-Object System.Drawing.Point([int]($lblSub.Right + (S 2)), (S 41))
    }
    if ($script:btnSwitchPkg) {
        $swX = if ($script:lblSubSep) { $script:lblSubSep.Right + (S 2) } else { $lblSub.Right + (S 10) }
        $script:btnSwitchPkg.Location = New-Object System.Drawing.Point([int]$swX, ((S 41) + (S 1)))
    }
    if ($script:tip) {
        $script:tip.SetToolTip($lblSub, ('单击在资源管理器中打开目录：' + $pkgRoot))
        if ($script:btnSwitchPkg) { $script:tip.SetToolTip($script:btnSwitchPkg, ('切换管理的便携 Edge 目录（当前：' + $pkgRoot + '）')) }
    }
}

function Switch-PackageRoot([string]$newRoot, [switch]$CheckRunning) {
    if ([string]::IsNullOrWhiteSpace($newRoot)) { return }
    $norm = [System.IO.Path]::GetFullPath($newRoot).TrimEnd('\')
    $script:pkgRoot = $norm
    $script:progDir = Resolve-ProgramDir $norm
    $script:edgeRoot = Join-Path $norm 'Edge'
    $script:noPackage = -not (Test-Path -LiteralPath (Join-Path $script:edgeRoot 'msedge.exe'))
    # 同步刷新策略键（跟随新目录的 chrome++.ini policy_key）
    $pkName = 'Portable'
    $iniFile = Resolve-EdgeIni $norm
    if ($iniFile) {
        try {
            $mPk = [regex]::Match((Get-Content -LiteralPath $iniFile -Raw -Encoding UTF8), '(?im)^\s*policy_key\s*=\s*(\S+)')
            if ($mPk.Success -and $mPk.Groups[1].Value.Trim()) { $pkName = $mPk.Groups[1].Value.Trim() }
        } catch { }
    }
    $script:policyKey = 'HKCU:\SOFTWARE\Policies\Microsoft\Edge_' + $pkName
    $script:policyKeyPlain = $script:policyKey -replace '^HKCU:', 'HKEY_CURRENT_USER'
    $script:statusScript = Build-StatusScript
    Clear-FpProbe   # 换目录后旧 probe 缓存必须失效
    if ($script:btnSwitchPkg) {
        Update-PathLabel
    }
    # 空包根时 pkgButtons（依赖已有 Edge\ 的按钮）必须禁用，否则会对着空目录执行瘦身/备份
    if ($script:pkgButtons) {
        foreach ($b in $script:pkgButtons) { if ($b) { $b.Enabled = (-not $script:noPackage) } }
    }
    if (-not $script:noPackage) { Save-LastPkgRoot $norm }
    # 切换目录后重置依赖旧目录的缓存态，触发新目录的必需件体检、版本复核与策略漂移体检
    $script:essentialChecked = $false
    $script:updateAvailable = $false
    Set-UpdateHighlight $false
    $valNewVer.Text = '最新版本：未检查'
    $valNewVer.ForeColor = $clrMuted
    $script:pendingAutoCheck = $true
    Set-Busy $false
    Update-PolicyCount
    try { Show-PolicyDrift } catch { }
    # 跨卷提示：二合一是硬链接、必须与系统盘同卷（三合一是符号链接，跨卷合法）
    try {
        $volNew = [System.IO.Path]::GetPathRoot($norm)
        $volSys = [System.IO.Path]::GetPathRoot($env:SystemRoot)
        if ($volNew -and $volSys -and ($volNew -ne $volSys)) {
            $whyVol = if ($script:noPackage) {
                '注意：该目录在 ' + $volNew + '，与系统盘 ' + $volSys + ' 不同卷：首次部署将按「独立」模式进行（二合一是硬链接，跨卷无效）'
            } else {
                '注意：该目录在 ' + $volNew + '，与系统盘 ' + $volSys + ' 不同卷：更新时「二合一」不可用（硬链接跨卷无效），可用「独立」或「三合一」'
            }
            Write-Log $whyVol 'warn'
        }
    } catch { }
    Write-Log ('已切换目标目录：' + $norm) 'ok'
    if ($CheckRunning) { Prompt-IfEdgeRunning }
    if (-not $script:closeRequested -and -not $form.IsDisposed) { Update-StatusAsync }
}

function Invoke-SwitchPackageRoot {
    if ($script:isBusy) { Write-Log '当前有任务执行中，请稍后再切换目录' 'warn'; return }
    $lastSaved = Get-ValidLastSavedPkgRoot   # 失效记录会被静默清掉，不拿它去提示用户
    $found = @(Find-PortableEdgeDirs $lastSaved)
    $safeHere = Test-SafeDeployDir $exeDir
    $allowDeploy = $safeHere.Ok -and (-not ($found -contains $exeDir.TrimEnd('\')))
    $pick = Show-PkgPickerDialog $found $exeDir $lastSaved $allowDeploy
    if ($pick -and $pick.Path) {
        Switch-PackageRoot $pick.Path -CheckRunning
        if ($pick.Kind -eq 'deploy') {
            Write-Log ('已切到该目录：' + $pick.Path + '（还没有 Edge 本体）。点「部署并瘦身」即可在此装一套便携包') 'warn'
        }
    }
}

function Show-RestorePicker($packages) {
    $w = S 560
    $pad = S 16
    $inner = $w - 2 * $pad
    $dlg = New-DialogBase '从备份恢复' $w
    $tipText = '数据包仅恢复用户数据；完整包一并恢复浏览器程序（不覆盖当前面板）。'
    $hTip = Get-TextHeight $tipText $fontSmall $inner
    $tip = New-Object System.Windows.Forms.Label
    $tip.AutoSize = $false
    $tip.Font = $fontSmall
    $tip.Size = New-Object System.Drawing.Size($inner, ($hTip + (S 2)))
    $tip.Location = New-Object System.Drawing.Point($pad, $pad)
    $tip.ForeColor = $clrMuted
    $tip.Text = $tipText
    $dlg.Controls.Add($tip)

    $lbY = $pad + $hTip + (S 10)
    $list = New-Object System.Windows.Forms.ListBox
    $list.Dock = 'Fill'
    $list.IntegralHeight = $false
    $list.Font = $fontSmall
    $list.BorderStyle = 'None'
    $list.BackColor = $clrCard
    $list.ForeColor = $clrText
    $list.Add_HandleCreated({ [ThemeHelper]::ApplyDarkScroll($list.Handle, $script:isDark) })
    $listBox = New-Object CardPanel
    $listBox.BackColor = $clrCard
    $listBox.Location = New-Object System.Drawing.Point($pad, $lbY)
    $listBox.Size = New-Object System.Drawing.Size($inner, (S 132))
    $listBox.BorderColor = $clrCardEdge
    $listBox.Padding = New-Object System.Windows.Forms.Padding((S 6), (S 6), (S 6), (S 6))
    $listBox.Controls.Add($list)
    $dlg.Controls.Add($listBox)
    $candList = New-Object System.Collections.ArrayList
    foreach ($pk in @($packages)) {
        if (-not $pk) { continue }
        [void]$candList.Add($pk)
        $mb = [math]::Round($pk.Length / 1MB, 1)
        $kind = if ($pk.Name -like '*_Full_*') { '完整包' } else { '数据包' }
        [void]$list.Items.Add(('{0} ｜ {1} ｜ {2} MB' -f $pk.Name, $kind, $mb))
    }
    if ($list.Items.Count -gt 0) { $list.SelectedIndex = 0 }

    # 上次用过的手动目录：直接并入候选（不必每次重新浏览）
    $lastRestoreDir = [string](Get-BackupCfg).rdir
    $script:pickedRestoreDir = ''
    $addDirPkgs = {
        param([string]$dir, [string]$tag)
        if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path -LiteralPath $dir)) { return 0 }
        $added = 0
        foreach ($f2 in @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(?i)Edge_Portable_(Data|Full)_.*\.(7z|zip)$' } | Sort-Object LastWriteTime -Descending)) {
            if (@($candList | Where-Object { $_.FullName -eq $f2.FullName }).Count -gt 0) { continue }
            $ix = $candList.Add($f2)
            $mb2 = [math]::Round($f2.Length / 1MB, 1)
            $kind2 = if ($f2.Name -like '*_Full_*') { '完整包' } else { '数据包' }
            [void]$list.Items.Add(('{0} ｜ {1} ｜ {2} MB{3}' -f $f2.Name, $kind2, $mb2, $tag))
            $added++
        }
        return $added
    }
    [void](& $addDirPkgs $lastRestoreDir '（上次目录）')
    if ($list.Items.Count -gt 0) { $list.SelectedIndex = 0 }

    # 「选择目录…」并入底部操作栏左侧（与右侧主/次按钮同一行），不再单独占一行
    $pickDirAction = {
        $gotDir2 = Select-FolderDialog '选择备份包所在的目录（自动记住上次选择）' ([string](Get-BackupCfg).rdir) $dlg.Handle
        if ($gotDir2) {
            $script:pickedRestoreDir = $gotDir2
            $n = & $addDirPkgs $gotDir2 '（外部目录）'
            if ($n -gt 0) { $list.SelectedIndex = $list.Items.Count - $n }
            else { Write-Log ('该目录里没有 Edge_Portable_*.7z / *.zip 备份包：' + $gotDir2) 'warn' }
        }
    }
    [void](Add-DialogFooter $dlg $w ($lbY + (S 132)) '开始恢复' 'primary' '取消' '选择目录…' $pickDirAction)
    $res = $dlg.ShowDialog($form)
    $idx = $list.SelectedIndex
    $dlg.Dispose()
    if ($res -ne 'OK' -or $idx -lt 0 -or $idx -ge $candList.Count) { return $null }
    return $candList[$idx]
}

function Invoke-RestoreBackup([switch]$Auto) {
    # 从备份恢复用户数据（完整包还可铺回 Edge 本体）。全部护栏：只读校验 → 空间预检 → 关 Edge → 临时目录解压 → 原子切换
    $packer = Find-Packer
    if (-not $packer) { Write-Log '面板内置的 7za 不在，无法恢复' 'err'; return }
    Write-Log '打开恢复：正在扫描备份目录…'
    $pkgs = @(Get-BackupPackages)
    if ($Auto) {
        if ($pkgs.Count -eq 0) { Write-Log ('备份目录里没有可恢复的包：' + (Resolve-BackupDir (Get-BackupCfg).dir)) 'err'; return }
        $pick = $pkgs[0]; Write-Log ('自动选择最新备份：' + $pick.Name)
    }
    else {
        $pick = Show-RestorePicker $pkgs
        if ($script:pickedRestoreDir) { try { $cfgR = Get-BackupCfg; $cfgR.rdir = $script:pickedRestoreDir; Save-BackupCfg $cfgR; $script:pickedRestoreDir = '' } catch { } }
        if (-not $pick) { Write-Log '已取消恢复'; return }
    }
    $isFull = $pick.Name -like 'Edge_Portable_Full_*'

    # ① 密码：先试本机 DPAPI，不行再手输（新机器没有 backup-pw.bin 就走这条）
    # 先按"有没有本机密码"试一次：没有密码时按明文包试（l 不带 -p 能打开就说明是明文包）
    $pw = Get-BackupPw
    $safe = Test-ArchiveSafe $pick.FullName $pw $packer
    if (-not $safe -or -not $safe.Ok) {
        if ($Auto) { Write-Log ('自测模式：包打不开（' + $safe.Reason + '），不弹密码框，直接中止') 'err'; return }
        if ($pw) { Write-Log ('本机保存的密码打不开这个包：' + $safe.Reason + '；请手动输入') 'warn' }
        for ($k = 0; $k -lt 3; $k++) {
            $in = Show-PwDialog '恢复密码' ('这个备份包需要密码，输对才能恢复：' + $pick.Name) $false
            if (-not $in) { Write-Log '已取消恢复'; return }
            $safe = Test-ArchiveSafe $pick.FullName $in $packer
            if ($safe.Ok) {
                $pw = $in
                if (-not (Get-BackupPw)) { try { Set-BackupPw $in; Write-Log '密码已存到本机，下次自动用' 'ok' } catch { Write-Log ('密码保存失败（下次恢复需重输）：' + $_.Exception.Message) 'warn' } }
                break
            }
            Write-Log ('密码不对（第 ' + ($k + 1) + ' 次）：' + $safe.Reason) 'warn'
        }
        if (-not $safe.Ok) { Write-Log '密码连续错误，已中止恢复' 'err'; return }
    }
    Write-Log ('备份包校验通过：' + $pick.Name + '（解压后约 ' + [math]::Round($safe.TotalBytes / 1MB, 0) + ' MB）') 'ok'

    $swRestore = [Diagnostics.Stopwatch]::StartNew()
    # ② 空间预检：直调 DriveInfo（避免 Get-PSDrive 偶发卡顿），解压后体积 + 300 MB 余量
    Write-Log '恢复[2/7] 空间预检…'
    $needMB = [math]::Round($safe.TotalBytes / 1MB, 0) + 300
    $freeMB = Get-DriveFreeMB $pkgRoot
    if ($null -ne $freeMB -and $freeMB -lt $needMB) {
        Write-Log ('空间不足：需要约 ' + $needMB + ' MB，当前剩 ' + $freeMB + ' MB，已中止') 'err'
        return
    }

    # ③ 关 Edge 前置（绝不带锁硬切 Data\；支持 EP_NO_CLOSE_EDGE=1 测试护栏）
    Write-Log '恢复[3/7] 检查本包 Edge 进程…'
    if ($env:EP_NO_CLOSE_EDGE -eq '1') {
        Write-Log '（测试模式：跳过关闭 Edge）'
    } else {
        $runningEdge = @(Get-PackageProcs)
        if ($runningEdge.Count -gt 0) {
            if (-not $Auto -and -not $RunOnce) {
                $ansClose = $(if (Show-DialogAsk '需要先关闭 Edge' ("当前便携包 Edge 正在运行（" + $runningEdge.Count + " 个进程），恢复数据前需先关闭。`r`n`r`n是否立即关闭 Edge 并继续恢复？") '关闭并继续' '暂不') { 'Yes' } else { 'No' })
                if ($ansClose -ne 'Yes') { Write-Log '已取消恢复（请先手动关闭本包 Edge 后重试）' 'warn'; return }
            }
            if (-not (Close-Edge)) { Write-Log 'Edge 没能完全关闭，已中止恢复（请手动关闭 Edge 后重试）' 'err'; return }
        }
    }

    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $tmp = Join-Path $pkgRoot ('_restore_tmp_' + $stamp)
    $oldData = Join-Path $pkgRoot ('Data_old_' + $stamp)
    $oldEdge = Join-Path $pkgRoot ('Edge_old_' + $stamp)
    $curData = Join-Path $pkgRoot 'Data'
    $movedData = $false
    $movedEdge = $false
    $prog = $null
    $busyEntered = $false
    try {
        # R2：Set-Busy 移入 try 内，确保任何异常都能在 finally 恢复按钮可用
        Set-Busy $true '恢复中…'
        $busyEntered = $true
        try {
            $prog = Show-ProgressWindow '正在恢复备份'
        } catch {
            # R4：不再静默吞异常
            Write-Log ('进度窗创建失败（不影响恢复继续）：' + $_.Exception.Message) 'warn'
        }
        New-Item -ItemType Directory -Force -Path $tmp | Out-Null

        # ④ 解压到同盘临时目录（绝不直接往包根解；600 秒看门狗防死挂）
        Write-Log '恢复[4/7] 正在解压到临时目录…'
        if ($prog) { $prog.Status.Text = '正在解压备份包…'; if ($prog.Meta) { $prog.Meta.Text = '解压中' }; $prog.Bar.Indeterminate = $true; [System.Windows.Forms.Application]::DoEvents() }
        $xr = Invoke-Packer $packer @('x', '-y', ('-o' + $tmp), $pick.FullName) $pkgRoot $pw 600
        if ($xr.Code -ne 0) {
            $xWhy = if ($xr.TimedOut) { $xr.Err } else { '解压失败（7za 退出码 ' + $xr.Code + '）' }
            throw $xWhy
        }
        Write-Log ('恢复[4/7] 解压完成（已用 ' + [math]::Round($swRestore.Elapsed.TotalSeconds, 1) + ' 秒）')
        # 完整包里可能带了一份面板 EXE：只提示、不覆盖（本机正在运行、且可能比包里新）
        $tmpExe = @(Get-ChildItem -LiteralPath $tmp -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $script:panelExeNameRe })
        if ($tmpExe.Count -gt 0) {
            Write-Log ('包里带面板 ' + $tmpExe[0].Name + '（' + [math]::Round($tmpExe[0].Length / 1MB, 1) + ' MB）：本机保留当前面板不覆盖；换机时可直接从包里取出这个 EXE 使用') 'warn'
        }

        # ⑤ 关键条目校验：Local State + Default\Preferences（Bookmarks/Cookies 只提示）
        Write-Log '恢复[5/7] 校验解压结果关键文件…'
        $tmpData = Join-Path $tmp 'Data'
        if (-not (Test-Path -LiteralPath $tmpData)) { throw '解压结果里没有 Data 目录' }
        $lsFile = Join-Path $tmpData 'Local State'
        $prefFile = Join-Path $tmpData 'Default\Preferences'
        if (-not (Test-Path -LiteralPath $lsFile) -or (Get-Item -LiteralPath $lsFile).Length -lt 10) { throw '备份里的 Local State 缺失或为空，拒绝覆盖现有数据' }
        if (-not (Test-Path -LiteralPath $prefFile) -or (Get-Item -LiteralPath $prefFile).Length -lt 10) { throw '备份里的 Default\Preferences 缺失或为空，拒绝覆盖现有数据' }
        if (-not (Test-Path -LiteralPath (Join-Path $tmpData 'Default\Bookmarks'))) { Write-Log '提示：这个包里没有书签文件（可能当时就没收藏）' 'warn' }

        # ⑤.5 版本护栏（2026-12-02 P1）：`Data\Last Version` 记录备份数据对应的 Edge 版本，
        # 向下不兼容 —— 把 158 的备份灌进 154 三合一，Chromium 会判"配置文件来自较新版本"，
        # 轻则重置部分数据、重则丢登录态。落点必须在**解压后、原子替换 Data\ 之前**：
        # 加密包（7z -mhe=on）解密前读不到内容；此时取消只需删 $tmp，原 Data\ 毫发无损。
        if ($isFull) {
            Write-Log '恢复[5/7] 完整包（含 Edge\）：Edge 与 Data 同源，版本天然一致，跳过降级校验'
        } else {
            $lvFile = Join-Path $tmpData 'Last Version'
            $bakVer = ''
            if (Test-Path -LiteralPath $lvFile) {
                try { $bakVer = ([System.IO.File]::ReadAllText($lvFile, [System.Text.Encoding]::UTF8)).Trim() } catch { }
            }
            $curVer = Get-LocalVersion
            $vB = $null; $vC = $null
            if ($bakVer -and [version]::TryParse($bakVer, [ref]$vB) -and [version]::TryParse($curVer, [ref]$vC) -and $vB -gt $vC) {
                $msgV = "备份里的用户数据来自更高版本（" + $bakVer + "），当前便携 Edge 是 " + $curVer + "。`r`n`r`n" +
                        "直接用低版本启动会触发 Chromium 的「配置文件来自较新版本」保护：轻则部分数据被重置，重则丢登录态与扩展配置。`r`n`r`n" +
                        "建议先升级便携 Edge（点「更新并瘦身」）再恢复。仍要继续吗？"
                Write-Log ('备份数据版本 ' + $bakVer + ' 高于当前便携版 ' + $curVer + '，需用户确认') 'warn'
                if ($RunOnce -or $Auto) {
                    Write-Log '（无界面模式：已跳过降级确认，按继续处理；如需拦截请在界面里操作）' 'warn'
                } elseif (-not (Show-DialogAsk '备份数据来自更高版本' $msgV '仍然恢复' '取消' -Danger -FocusCancel)) {
                    Write-Log '已取消恢复（备份数据版本高于当前便携版）'
                    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
                    return
                } else {
                    Write-Log '用户选择仍然恢复（版本差异已记录）' 'warn'
                }
            } else {
                Write-Log ('恢复[5/7] 备份数据版本 ' + $(if ($bakVer) { $bakVer } else { '未知（老备份没有 Last Version）' }) + ' ≤ 当前 ' + $curVer + '，版本校验通过')
            }
        }

        # ⑥ 完整包：先把 Edge 本体铺回来（R5：改名前后打日志 + 杀软瞬时占用重试）
        if ($isFull) {
            $tmpEdge = Join-Path $tmp 'Edge'
            if (-not (Test-Path -LiteralPath $tmpEdge)) { throw '完整包里没有 Edge 目录' }
            if ($prog) { $prog.Status.Text = '正在替换 Edge 程序文件…'; [System.Windows.Forms.Application]::DoEvents() }
            Write-Log '恢复[6/7] 正在改名切换 Edge 本体…'
            if (Test-Path -LiteralPath $edgeRoot) { Move-DirWithRetry $edgeRoot $oldEdge; $movedEdge = $true }
            Move-DirWithRetry $tmpEdge $edgeRoot
            # 完整备份是整个 Edge\ 目录：如果备份早于 2026-11-21（那时包根还没有 proxy），恢复会把
            # PWA 快捷方式的目标一起换掉 ⇒ 这里立刻补齐（有就什么都不做）
            try { [void](Sync-RootProxy $edgeRoot) } catch { }
            Write-Log ('已用完整包里的 Edge 本体替换（旧本体在 ' + (Split-Path $oldEdge -Leaf) + '，确认正常后可手动删）') 'warn'
            Write-Log '注意：完整包里的 Edge\ 是实体文件，原本的链接（二合一/三合一）已被覆盖；如需恢复共用请点「存储模式 · 切换」' 'warn'
        }

        # ⑦ 原子切换 Data：现用改名 → 新数据改名上位（R5：前后日志 + 3 次重试）
        if ($prog) { $prog.Status.Text = '正在切换用户数据…'; [System.Windows.Forms.Application]::DoEvents() }
        Write-Log '恢复[6/7] 正在改名切换用户数据…'
        if (Test-Path -LiteralPath $curData) { Move-DirWithRetry $curData $oldData; $movedData = $true }
        Move-DirWithRetry $tmpData $curData
        Write-Log '恢复[6/7] 用户数据改名切换完成' 'ok'

        # ⑧ 本体就位 → 复核 → 瘦身
        Write-Log '恢复[7/7] 复核程序文件与瘦身状态…'
        $script:noPackage = -not (Test-Path -LiteralPath (Join-Path $edgeRoot 'msedge.exe'))
        if (-not $script:noPackage) {
            $post = Test-EssentialSet $edgeRoot
            if ($post.Required.Count -gt 0) { Write-Log ('恢复后关键文件缺失（必需）：' + ($post.Required -join '、')) 'err' }
            else { Write-Log ('关键文件复核：必需 ' + $script:essentialRequired.Count + ' 项齐全') 'ok' }
            if ($prog) { $prog.Status.Text = '正在瘦身…'; [System.Windows.Forms.Application]::DoEvents() }
            $rs = Invoke-Ps $edgeTune @('-Action', 'SlimAll', '-Quiet', '-Root', $pkgRoot)
            foreach ($line in $rs.Output) { $s2 = [string]$line; if (-not [string]::IsNullOrWhiteSpace($s2)) { Write-Log ($s2 -replace '^\s+', '') } }
            # 与「更新并瘦身」同一口径：完整包恢复会把 renderer 与组件带回来，瘦身没跑成必须让用户看见
            if ($rs.Code -eq 0) { Write-Log '恢复后瘦身完成' 'ok' }
            else { Write-Log ('恢复后瘦身返回码 ' + $rs.Code + '：请稍后手动点「一键瘦身」') 'warn' }
        }
    } catch {
        # 失败回滚：把旧数据/旧本体改回来，清掉临时目录
        Write-Log ('恢复失败（已用 ' + [math]::Round($swRestore.Elapsed.TotalSeconds, 1) + ' 秒）：' + $_.Exception.Message) 'err'
        try {
            if ($movedData -and -not (Test-Path -LiteralPath $curData) -and (Test-Path -LiteralPath $oldData)) {
                Move-Item -LiteralPath $oldData -Destination $curData -Force; Write-Log '已把原来的 Data 改回来' 'warn'
            }
            if ($movedEdge -and -not (Test-Path -LiteralPath $edgeRoot) -and (Test-Path -LiteralPath $oldEdge)) {
                Move-Item -LiteralPath $oldEdge -Destination $edgeRoot -Force; Write-Log '已把原来的 Edge 改回来' 'warn'
            }
        } catch { Write-Log ('回滚也失败了，请手动检查包根：' + $_.Exception.Message) 'err' }
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
        return
    } finally {
        if ($prog) { try { $prog.Form.Close() } catch { }; try { $prog.Form.Dispose() } catch { }; $prog = $null }
        if ($busyEntered -and -not $script:closeRequested -and -not $form.IsDisposed) { Set-Busy $false }
    }

    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Log ('恢复完成（总用时 ' + [math]::Round($swRestore.Elapsed.TotalSeconds, 1) + ' 秒）。') 'ok'
    Clear-FpProbe   # 数据已被换回旧版，旧 probe 缓存必须失效
    if ($movedData) { Write-Log ('旧数据保留在 ' + (Split-Path $oldData -Leaf) + '：确认新数据一切正常后再手动删除它') 'warn' }
    if ($movedEdge) { Write-Log ('旧程序保留在 ' + (Split-Path $oldEdge -Leaf) + '：确认能正常启动后再手动删除它') 'warn' }

    # ⑨ 空包根（新机只放了面板+备份包）：提示装本体
    if ($Auto) { Write-Log '（自测模式：跳过收尾提问）' }
    elseif ($script:noPackage) {
        $ans = $(if (Show-DialogAsk '需要安装 Edge 本体' "用户数据已恢复，但当前目录缺少 Edge 程序本体。`r`n`r`n是否立即下载并部署便携 Edge？（自动瘦身，不覆盖刚恢复的数据）" '现在安装' '暂不') { 'Yes' } else { 'No' })
        if ($ans -eq 'Yes') { Invoke-UpdateNow $true }
        else { Write-Log '请稍后点「部署并瘦身」装一套 Edge 本体' 'warn' }
    } else {
        $ans2 = $(if (Show-DialogAsk '恢复后应用策略' '要顺便把推荐策略也应用一遍吗？（会弹一次 UAC）' '应用' '暂不') { 'Yes' } else { 'No' })
        if ($ans2 -eq 'Yes') { Apply-RecommendedPolicies -SkipConfirm }
    }
    if (-not $script:closeRequested -and -not $form.IsDisposed) { Update-StatusAsync }
}
function Invoke-Action([string]$kind) {
    if ($kind -eq 'IniOn') {
        $askI = "恢复组件更新会把 --disable-component-update 从 chrome++.ini 去掉，Edge 之后会重新自动下载组件（体积会涨回来）。继续吗？"
        if (-not (Confirm-Action '恢复组件更新' $askI)) { Write-Log '已取消'; return }
    }
    # 动作 → 脚本/参数/起始日志的唯一映射：首次执行与重试共用（原来 switch 写了两遍）
    $map = @{
        'SlimAll'  = @{ Script = $edgeTune; Args = @('-Action', 'SlimAll', '-Quiet', '-Root', $pkgRoot);  Log = '开始一键瘦身（删文件 + 关闭组件更新）…' }
        'SlimOnly' = @{ Script = $edgeTune; Args = @('-Action', 'SlimOnly', '-Quiet', '-Root', $pkgRoot); Log = '开始删除无用文件…' }
        'IniOff'   = @{ Script = $edgeTune; Args = @('-Action', 'IniOff', '-Quiet', '-Root', $pkgRoot);   Log = '关闭组件更新…' }
        'IniOn'    = @{ Script = $edgeTune; Args = @('-Action', 'IniOn', '-Quiet', '-Root', $pkgRoot);    Log = '恢复组件更新…' }
        'Clean'    = @{ Script = $cleaner;  Args = @('-Apply', '-Quiet', '-Root', $pkgRoot);              Log = '清理缓存…' }
    }
    if (-not $map.ContainsKey($kind)) { Write-Log ('未知动作：' + $kind) 'err'; return }
    $job = $map[$kind]
    Set-Busy $true '处理中…'
    try {
        Write-Log $job.Log
        $r = Invoke-Ps $job.Script $job.Args
            # Brief：界面只留「清理前/清理后/实际释放/跳过/失败项」，逐项 [OK] 与 Top5 走 -Det 进磁盘日志
            # （2026-12-03 反馈：点「清理缓存」后刷一大堆。这条路径一直漏了 -Brief，只有「清理并备份」带）
            if ($kind -eq 'Clean') { Write-CleanerOutput $r.Output -Brief }
        else {
            foreach ($line in $r.Output) {
                $s = [string]$line
                if (-not [string]::IsNullOrWhiteSpace($s)) { Write-Log ($s -replace '^\s+', '') }
            }
        }
        if ($r.Code -eq 0) {
            Write-Log '完成' 'ok'
        } elseif ($r.Code -eq 2) {
            Write-Log '被拒绝：本包 Edge 还在运行' 'warn'
            $ans = if ($RunOnce) { 'No' } else {
                $(if (Show-DialogAsk '需要先关闭 Edge' ("本包 Edge 正在运行，缓存/程序文件被占用。`r`n`r`n现在关掉它并继续吗？（会关闭你正在用的 Edge 窗口）") '关闭并继续' '暂不') { 'Yes' } else { 'No' })
            }
            if ($ans -eq 'Yes') {
                if (-not (Close-Edge)) { Write-Log 'Edge 没能完全关闭，已中止重试' 'err'; return }
                Write-Log '重试…'
                $r = Invoke-Ps $job.Script $job.Args
            # Brief：界面只留「清理前/清理后/实际释放/跳过/失败项」，逐项 [OK] 与 Top5 走 -Det 进磁盘日志
            # （2026-12-03 反馈：点「清理缓存」后刷一大堆。这条路径一直漏了 -Brief，只有「清理并备份」带）
            if ($kind -eq 'Clean') { Write-CleanerOutput $r.Output -Brief }
                else {
                    foreach ($line in $r.Output) {
                        $s2 = [string]$line
                        if (-not [string]::IsNullOrWhiteSpace($s2)) { Write-Log ($s2 -replace '^\s+', '') }
                    }
                }
                if ($r.Code -eq 0) { Write-Log '完成（已重试成功）' 'ok' }
                elseif ($r.Code -eq 2) { Write-Log '未完成：Edge 仍未完全关闭' 'warn' }
                else { Write-Log ('未完成：脚本返回码 ' + $r.Code) 'warn' }
            }
        } else {
            Write-Log ('脚本返回码 ' + $r.Code) 'err'
        }
    } catch {
        Write-Log ('执行失败：' + $_.Exception.Message) 'err'
    } finally {
        # 关窗守卫：窗体已销毁时不再碰控件、不拉孤儿 Runspace
        if (-not $script:closeRequested -and -not $form.IsDisposed) {
            Set-Busy $false
            Update-StatusAsync
        }
    }
}

function Open-PolicyGui {
    if (-not (Test-Path $runZh)) { Write-Log ('找不到 ' + $runZh) 'err'; return }
    # 防重入：连点两次会起两个 run-zh → 两次 UAC
    if ($script:policyGuiProc) { try { if (-not $script:policyGuiProc.HasExited) { Write-Log '策略管理窗口已经打开，请先在它里面操作' 'warn'; return } } catch { } }
    # 前置校验（2026-12-03 用户反馈）：面板被复制到没有便携 Edge 的目录时，策略管理**必然起不来** ——
    # run-zh.ps1 会因找不到 msedge.exe 直接 throw，而它是隐藏窗口启动、错误只落在 work\launch.log，
    # 用户看到的就是"点了没反应"。这里提前拦住并说清原因，别让它静默失败。
    if (-not (Test-Path -LiteralPath (Join-Path $edgeRoot 'msedge.exe'))) {
        Write-Log ('当前目录没有便携 Edge（缺 ' + (Join-Path $edgeRoot 'msedge.exe') + '），策略管理无法启动') 'err'
        Write-Log '策略管理要靠便携包的配置文件定位策略注册表键（chrome++.ini）；请先点「部署并瘦身」装一套，或用左上角「切换目录」指向已装好的便携包。' 'warn'
        if (-not $RunOnce -and $form -and -not $form.IsDisposed) {
            $msgNoEdge = "当前目录没有便携 Edge 程序：`r`n" + $edgeRoot + "`r`n`r`n" +
                         "策略管理要靠便携包的配置文件定位策略注册表键（chrome++.ini），所以现在打不开。`r`n`r`n" +
                         "请先点「部署并瘦身」装一套，或用左上角「切换目录」指向已装好的便携包。"
            [void](Show-DialogAsk '还没有便携 Edge' $msgNoEdge '知道了' '')
        }
        return
    }

    # 二次确认（2026-12-03）：把"两个入口范围不同"讲清楚，默认焦点放「取消」降低误入
    if (-not $RunOnce -and -not $env:EP_NO_PROMPT -and $form -and -not $form.IsDisposed) {
        $mainCnt = 0
        try {
            $bFile = Join-Path $scriptsDir 'EdgePolicyBaseline.json'
            if (Test-Path -LiteralPath $bFile) {
                $bl = [System.IO.File]::ReadAllText($bFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                $mainCnt = @($bl | Where-Object { $_ -and -not $_.remove }).Count
            }
        } catch { }
        $msgGui = "日常使用建议直接点主界面的「应用推荐策略」：它写入面板精选的 " + $mainCnt + " 条基线策略，范围克制、可预期。`r`n`r`n" +
                  "进入「策略管理」界面适合按需微调单条策略。界面里那个「应用全部」按钮会勾选上游的全部非废弃策略，范围比面板基线大得多（其中有些项会改变浏览器的正常行为）。`r`n`r`n" +
                  "确认要进入策略管理界面吗？"
        if (-not (Show-DialogAsk '进入策略管理界面？' $msgGui '进入管理界面' '取消' -FocusCancel)) {
            Write-Log '已取消打开策略管理界面（建议直接用「应用推荐策略」）'
            return
        }
    }
    try {
        $env:EP_THEME = if ($script:isDark) { 'dark' } else { 'light' }
        # 上游策略 GUI 会自己提权重启，环境变量在提权后丢失 ⇒ 再写一份跨提权可读的主题文件
        try {
            $themeDir = Get-RuntimeCacheDir
            [ordered]@{ theme = [string]$env:EP_THEME; updated = (Get-Date).ToString('s') } |
                ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $themeDir 'ui-theme.json') -Encoding UTF8
        } catch { Write-Log ('主题文件写入失败（策略窗口可能跟随系统色）：' + $_.Exception.Message) 'warn' }
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $zhDir = Split-Path $runZh -Parent
        # 与 run-zh.ps1 共用 _Common.ps1 的 Get-ZhWorkDir，机制化杜绝双处路径漂移
        $outPs1 = Join-Path (Get-ZhWorkDir $zhDir) 'out.ps1'
        if (-not (Test-Path -LiteralPath $outPs1)) {
            $legacy = Join-Path (Join-Path $zhDir 'work') 'out.ps1'
            if (Test-Path -LiteralPath $legacy) { $outPs1 = $legacy }
        }
        $upSrc = Join-Path $edgeRoot 'debloater-gui.ps1'
        # 快路径：中文副本可复用 ⇒ 直接拉起它，省掉"下载 + 翻译 + 一次冷启动"
        # 判据（2026-12-03 改）：**不能用 mtime** —— Host.cs 每次启动把 zh-CN.json / translate.ps1
        # 重新解包到新的 %TEMP%\EdgePanel-<pid>-<guid8>\（FileMode.Create、不调 SetLastWriteTime），
        # 这两个文件的 mtime 恒等于启动时刻；也不能用 $script:panelVersion（-Bump 只动
        # ResourceVersion 末段、不动 panelVersion，只改词库时版本号不变）。
        # 改用三输入文件的内容指纹，与 run-zh.ps1 的复用判据共用同一个函数。
        $fast = $false
        try {
            $fast = Test-ZhCacheFresh -WorkDir (Split-Path $outPs1 -Parent) -ZhDir $zhDir -EdgeDir $edgeRoot
        } catch { $fast = $false }
        if ($fast) {
            # 快路径跳过 run-zh，所以它那步「复制 chrome++.ini」要在这里补上：
            # out.ps1 靠同目录的 chrome++.ini 读 policy_key，过期会导致策略读写到错误的键
            try {
                $iniSrc = Join-Path $edgeRoot 'chrome++.ini'
                if (Test-Path -LiteralPath $iniSrc) {
                    $iniDst = Join-Path (Split-Path $outPs1 -Parent) 'chrome++.ini'
                    $needCopy = $true
                    if (Test-Path -LiteralPath $iniDst) {
                        $needCopy = ((Get-Item -LiteralPath $iniSrc).LastWriteTime -gt (Get-Item -LiteralPath $iniDst).LastWriteTime)
                    }
                    if ($needCopy) { Copy-Item -LiteralPath $iniSrc -Destination $iniDst -Force }
                }
            } catch { Write-Log ('chrome++.ini 同步失败（策略键可能不对）：' + $_.Exception.Message) 'warn' }
            Write-Log '启动中文策略界面（快路径直接提权拉起，请在 UAC 中点「是」）…'
            $hostExe = [string]$env:EP_EXEPATH
            if ($hostExe -and (Test-Path -LiteralPath $hostExe)) {
                # 经 GUI 子系统宿主（winexe）提权，再以 CreateNoWindow 拉起 PowerShell：彻底消除蓝窗闪现（0.00 s）
                $script:policyGuiProc = Start-Process -FilePath $hostExe `
                    -ArgumentList @('--elevated-run', ('"' + $outPs1 + '"'), ('"' + $zhDir + '"')) `
                    -WorkingDirectory $zhDir -Verb RunAs -PassThru
            } else {
                $script:policyGuiProc = Start-Process -FilePath $psExe `
                    -ArgumentList @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $outPs1 + '"')) `
                    -WorkingDirectory $zhDir -Verb RunAs -PassThru
            }
        } else {
            Write-Log '启动中文策略界面（首次需下载/翻译上游脚本，稍慢；之后会快）…'
            $useSkip = Test-Path -LiteralPath $upSrc
            $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $runZh + '"'), '-NoElevate', '-EdgeRoot', ('"' + $edgeRoot + '"'))
            if ($useSkip) { $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $runZh + '"'), '-NoElevate', '-SkipFetch', '-EdgeRoot', ('"' + $edgeRoot + '"')) }
            $script:policyGuiProc = Start-Process -FilePath $psExe -ArgumentList $a -WorkingDirectory $zhDir -WindowStyle Hidden -PassThru
        }
        $script:policyGuiStarted = Get-Date
        Write-Log '已拉起策略界面' 'ok'
        try { Start-PolicyWatch } catch { }   # 只读监听那几条专属推荐策略
    } catch { Write-Log ('启动失败：' + $_.Exception.Message) 'err' }
}


function Start-EdgeBat([string]$fileName, [string]$label) {
    # 原样调用 Edge\ 下的上游批处理：脚本自己提权、自己跑；面板只负责拉起，不改写它们
    $bat = Join-Path $edgeRoot $fileName
    if (-not (Test-Path -LiteralPath $bat)) { Write-Log ('找不到 ' + $bat) 'err'; return }
    $isDefender = $fileName -like '*defender*'
    if ($isDefender) {
        $ask = "会调用包内脚本，把 Edge 子目录加入 Windows Defender 排除列表（需要管理员权限，会弹 UAC）。`r`n`r`n排除范围仅 Edge\ 目录，不含 Data / Cache。继续吗？"
    } else {
        $ask = "会调用包内脚本，把 Edge Portable 注册为默认浏览器（需要管理员权限，会弹 UAC），完成后会打开系统「默认应用」页面让你确认。继续吗？"
    }
    if (-not (Confirm-Action $label $ask)) { Write-Log ('已取消「' + $label + '」'); return }
    Write-Log ('启动「' + $label + '」：独立控制台窗口，脚本自带 UAC 提权')
    try {
        Start-Process -FilePath $bat -WorkingDirectory $edgeRoot | Out-Null
        Write-Log '已在独立窗口启动，请在弹出的窗口里操作' 'ok'
        if ($isDefender) {
            Write-Log '提示：该脚本排除的是 Edge 子目录（%~dp0），不含 Data / Cache。' 'warn'
        } else {
            Write-Log '提示：注册完成后它会打开「默认应用」设置页，请在那里选中 Edge Portable。' 'warn'
        }
    } catch {
        Write-Log ('启动失败（可能取消了 UAC）：' + $_.Exception.Message) 'warn'
    }
}


# ---------------- 更新（等价于上游 update.bat） ----------------
$script:updateAvailable = $false
Set-UpdateHighlight $false
$script:latestInfo = $null

$script:protectedOnUpdate = @('chrome++.ini', 'default-apps-multi-profile.bat')


# 关键文件清单（essentialRequired / essentialFeature）已随 Test-EssentialSet 搬进 core\pkg.ps1




# ---------------- 检查更新（后台线程，UI 不卡） ----------------
$script:chkTimer = New-Object System.Windows.Forms.Timer
$script:chkTimer.Interval = 150
$script:chkPs = $null
$script:chkHandle = $null

$script:checkScript = @'
$urls = @(
    'https://raw.githubusercontent.com/bibicadotnet/edge-portable-chrome-next-mini/refs/heads/main/latest-versions.json',
    'https://cdn.jsdelivr.net/gh/bibicadotnet/edge-portable-chrome-next-mini@main/latest-versions.json',
    'https://ghfast.top/https://raw.githubusercontent.com/bibicadotnet/edge-portable-chrome-next-mini/refs/heads/main/latest-versions.json',
    'https://gh-proxy.com/https://raw.githubusercontent.com/bibicadotnet/edge-portable-chrome-next-mini/refs/heads/main/latest-versions.json',
    'https://raw.gitmirror.com/bibicadotnet/edge-portable-chrome-next-mini/main/latest-versions.json'
)
Add-Type -AssemblyName System.Net.Http
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

# 五个源同时发，谁先回来用谁（不再一个接一个等超时）
$hc = New-Object System.Net.Http.HttpClient
$hc.Timeout = [TimeSpan]::FromSeconds(6)
$pending = New-Object System.Collections.ArrayList
foreach ($u in $urls) {
    try { [void]$pending.Add([pscustomobject]@{ Url = $u; Task = $hc.GetStringAsync($u) }) }
    catch { }
}
$errors = @()
$ok = $null
$deadline = (Get-Date).AddSeconds(8)
while (-not $ok -and $pending.Count -gt 0 -and (Get-Date) -lt $deadline) {
    $arr = [System.Threading.Tasks.Task[]]@($pending | ForEach-Object { $_.Task })
    $i = [System.Threading.Tasks.Task]::WaitAny($arr, 400)
    if ($i -lt 0) { continue }
    $entry = $pending[$i]
    $pending.RemoveAt($i)
    if ($entry.Task.Status -eq [System.Threading.Tasks.TaskStatus]::RanToCompletion) {
        try {
            $d = $entry.Task.Result | ConvertFrom-Json
            if ($d.channels.stable.version) {
                $ok = [pscustomobject]@{ ok = $true; host = ([uri]$entry.Url).Host; version = $d.channels.stable.version; url = $d.channels.stable.download_url; chromeNext = $d.channels.stable.chromeNext }
            } else { $errors += ([uri]$entry.Url).Host + ' 内容无效' }
        } catch { $errors += ([uri]$entry.Url).Host + ' 解析失败' }
    } else {
        $errors += ([uri]$entry.Url).Host + ' ' + $entry.Task.Exception.GetBaseException().Message
    }
}
try { $hc.Dispose() } catch { }
if ($ok) { return ($ok | ConvertTo-Json -Compress) }
return ([pscustomobject]@{ ok = $false; errors = @($errors) } | ConvertTo-Json -Compress)
'@

function Complete-Check([string]$jsonText) {
    $silent = $script:chkSilent
    $script:chkSilent = $false
    if (-not $silent) { Set-Busy $false }
    else { if (-not $script:isBusy) { $lblHint.Text = '就绪'; $lblHint.ForeColor = $clrOnDarkMuted } }
    Apply-CheckResult $jsonText
}

function Invoke-Check([bool]$silent = $false) {
    # 测试钩子：EP_UPDATE_VERSION 直接伪造「线上版本」，跳过网络查询（配合 EP_UPDATE_URL / EP_UPDATEDRY 演练整体流程）
    if ($env:EP_UPDATE_VERSION) {
        $script:latestInfo = [pscustomobject]@{ version = [string]$env:EP_UPDATE_VERSION; download_url = [string]$env:EP_UPDATE_URL }
        Write-Log ('测试钩子：线上版本强制为 ' + $script:latestInfo.version + '（不查询网络）') 'warn'
        if (-not $silent) { $lblHint.Text = '就绪' }
        Set-UpdateHighlight $true
        return
    }
    if ($script:chkHandle) { Write-Log '正在检查中，请稍候…' 'warn'; return }
    $script:chkSilent = $silent
    if ($silent) {
        # 自动检查：只更新右上角提示，不禁用任何按钮（否则清理缓存等按钮会闪一下禁用态）
        $lblHint.Text = '检查更新…'
        $lblHint.ForeColor = $clrHeaderAccent
    } else {
        Set-Busy $true '检查更新…'
    }
    # 静默检查（启动时的自动检查）**不禁用任何按钮**，所以提示语必须分叉 ——
    # 原来两种情况共用一句"按钮暂时不可点"，用户点了清理缓存发现能点，会以为面板在撒谎（2026-12-03 反馈）
    if ($silent) { Write-Log '正在后台查询线上版本（不影响操作）…' }
    else { Write-Log '正在查询线上版本（完成前按钮暂时不可点）…' }
    $script:chkPs = [powershell]::Create()
    [void]$script:chkPs.AddScript($script:checkScript)
    $script:chkHandle = $script:chkPs.BeginInvoke()
    $script:chkTimer.Start()
}

$script:chkTimer.Add_Tick({
    # 关窗判断必须在 IsCompleted 之前：任务卡住时 IsCompleted 永远 false，会一直空转 Tick
    if ($script:closeRequested -or $form.IsDisposed) { $script:chkTimer.Stop(); return }
    if (-not $script:chkHandle -or -not $script:chkHandle.IsCompleted) { return }
    $script:chkTimer.Stop()
    $text = ''
    try {
        $out = $script:chkPs.EndInvoke($script:chkHandle)
        $text = ($out | Where-Object { $_ -is [string] } | Select-Object -Last 1)
    } catch {
        $text = ([pscustomobject]@{ ok = $false; errors = @($_.Exception.Message) } | ConvertTo-Json -Compress)
    } finally {
        if ($script:chkPs) { $script:chkPs.Dispose() }
        $script:chkPs = $null
        $script:chkHandle = $null
    }
    Complete-Check $text
})

function Apply-CheckResultInboxLine([string]$localText, [string]$stableVer) {
    <# 三合一模式下的版本行：比较基准是**系统自带组件版本**，不是 Stable（待办 #11）。
       否则「便携 154 = inbox 154、Stable 158」会永远报"有新版"，点更新又只能装回 154，
       用户会以为更新没生效。 #>
    $inboxVer = Get-InboxVersion
    $vL = $null; $vI = $null
    $okL = [version]::TryParse($localText, [ref]$vL)
    $okI = [version]::TryParse($inboxVer, [ref]$vI)
    if (-not $okI) {
        $valNewVer.Text = '系统组件：读不到版本'
        $valNewVer.ForeColor = $clrBad
        $script:updateAvailable = $false
        Set-UpdateHighlight $false
        Write-Log '三合一模式：读不到系统自带组件版本，无法判断是否需要更新' 'warn'
        return
    }
    $valNewVer.Text = '系统组件：' + $inboxVer
    if (-not $okL) {
        $script:updateAvailable = $true
        Set-UpdateHighlight $true
        $valNewVer.ForeColor = $clrGo
        Write-Log ('三合一模式：本包未安装 Edge；系统组件版本 ' + $inboxVer) 'warn'
        return
    }
    if ($vI -gt $vL) {
        $script:updateAvailable = $true
        Set-UpdateHighlight $true
        $valNewVer.ForeColor = $clrGo
        Write-Log ('系统组件已升级：' + $localText + ' → ' + $inboxVer + '，可跟随更新（更新会锁定该版本）') 'warn'
    } elseif ($vI -eq $vL) {
        $script:updateAvailable = $false
        Set-UpdateHighlight $false
        $valNewVer.ForeColor = $clrMuted
        Write-Log ('三合一已与系统组件同版本（' + $inboxVer + '），无需更新；想换模式点「存储模式」那一行') 'ok'
    } else {
        $script:updateAvailable = $false
        Set-UpdateHighlight $false
        $valNewVer.ForeColor = $clrBad
        Write-Log ('系统组件（' + $inboxVer + '）低于便携版（' + $localText + '）：三合一不可用且禁止降级；可点「存储模式」改二合一或独立') 'warn'
    }
}

function Apply-CheckResult([string]$jsonText, [bool]$logSource = $true) {
    # 异步回调与同步自测共用的结果处理：版本比对 + 颜色 + 高亮
    try {
        $res = $jsonText | ConvertFrom-Json
        if ($res.ok) {
            $script:latestInfo = [pscustomobject]@{ version = $res.version; download_url = $res.url; chromeNext = $res.chromeNext }
            if ($logSource) { Write-Log ('版本源：' + $res.host + ' → ' + $res.version) }
            # 版本线跟随存储模式（待办 #11）：三合一锁在 inbox 版本线，比 Stable 只会得出"永远有新版"
            $modeNow = 'unknown'
            try {
                if (-not $script:noPackage -and $pkgRoot) { $modeNow = Get-StorageModeQuick -EdgeDir (Join-Path $pkgRoot 'Edge') }
            } catch { $modeNow = 'unknown' }
            $localText = Get-LocalVersion
            if ($modeNow -eq 'inbox') {
                Apply-CheckResultInboxLine $localText $res.version
                return
            }
            $valNewVer.Text = '最新版本：' + $res.version
            # 本地版本可能是 '未安装'（空包根）——TryParse 失败视为待安装，直接提示有新版
            $localVer = $null
            $localOk = [version]::TryParse($localText, [ref]$localVer)
            if ((-not $localOk) -or ([version]$res.version -gt $localVer)) {
                $script:updateAvailable = $true
                Set-UpdateHighlight $true
                $valNewVer.ForeColor = $clrGo
                Write-Log ($(if ($localOk) { '发现新版本：' + $localText + ' → ' + $res.version } else { '本包未安装 Edge，线上版本：' + $res.version + '（点「部署并瘦身」就地安装）' })) 'warn'
            } else {
                $script:updateAvailable = $false
                Set-UpdateHighlight $false
                $valNewVer.ForeColor = $clrMuted
                Write-Log '已经是最新版本' 'ok'
            }
        } else {
            $script:updateAvailable = $false
            Set-UpdateHighlight $false
            $valNewVer.Text = '最新版本：查询失败'
            $valNewVer.ForeColor = $clrBad
            Write-Log ('所有版本源都失败：' + ($res.errors -join ' | ')) 'err'
            Write-Log 'GitHub / jsDelivr 在国内直连常被拦，先开代理再点「检查更新」通常就好。' 'warn'
        }
    } catch {
        Write-Log ('检查结果解析失败：' + $_.Exception.Message) 'err'
    }
}

function Invoke-CheckSync {
    # 自测模式用：同步采集，展示与异步检查共用 Apply-CheckResult
    try {
        $raw = & ([scriptblock]::Create($script:checkScript)) | Select-Object -Last 1
        $res = $raw | ConvertFrom-Json
        if (-not $res.ok) { throw ('所有版本源都失败：' + ($res.errors -join ' | ')) }
        Apply-CheckResult $raw
    } catch {
        $script:updateAvailable = $false
        Set-UpdateHighlight $false
        $valNewVer.Text = '最新版本：查询失败'
        Write-Log ('检查更新失败：' + $_.Exception.Message) 'err'
    } finally {
        Set-Busy $false
    }
}

function Get-RealignLabel([string]$reason, [string]$inboxVer, [string]$deployedVer) {
    # 「重新对齐」按钮文案要区三种境况，否则用户点下去才知道被护栏拦住（待办 #6）
    if ($reason -notmatch '版本已变') { return '重新对齐' }
    $vI = $null; $vD = $null
    if (-not [version]::TryParse($inboxVer, [ref]$vI)) { return '重新对齐（需更新）' }
    if (-not [version]::TryParse($deployedVer, [ref]$vD)) { return '重新对齐（需更新）' }
    if ($vI -lt $vD) { return '重新对齐（系统已回退）' }
    return '重新对齐（需更新）'
}

function Update-StorageLink {
    # 「存储模式」行：模式取自**磁盘实测**（storage-mode.json 已不再写入读取，仅旧版本可能残留该文件）
    if (-not $script:lnkStorage) { return }
    $mode = 'unknown'
    try {
        if (-not $script:noPackage -and $pkgRoot) { $mode = Get-StorageModeQuick -EdgeDir (Join-Path $pkgRoot 'Edge') }
    } catch { $mode = 'unknown' }
    $text = if ($script:noPackage) { '存储模式：未安装（部署后可切换）' } else { ('存储模式：' + (Get-StorageModeLabel $mode) + ' · 切换') }
    if ($script:lnkStorage.Text -ne $text) { $script:lnkStorage.Text = $text }
    # 没有便携包时不能落到 default 那句"模式无法识别"——那是切换中断的提示，会误导
    $tip = if ($script:noPackage) {
        '部署一套便携 Edge 后，可在这里切换存储模式'
    } else {
        switch ($mode) {
            'inbox'       { '三合一：与系统自带组件共用文件，版本锁定为系统组件版本' }
            'linked'      { '二合一：与系统 WebView2 硬链接共享文件（省约 400 MB）' }
            'independent' { '独立：便携包自带完整运行时，不与系统共享' }
            default       { '当前模式无法识别（可能是上次切换中断），点开可重新选择' }
        }
    }
    # 无包时尾巴不能再拼「点这里切换」——前后会矛盾（2026-12-01 评审抓到）
    try { $script:tip.SetToolTip($script:lnkStorage, ($tip + $(if ($script:noPackage) { '' } else { '；点这里切换' }))) } catch { }
}

function Update-StorageStatus {
    # 主界面「重新对齐」按钮：仅"三合一模式且自检失败"时出现，平时隐藏不占版面
    Update-StorageLink
    if (-not $script:btnRealign) { return }
    $show = $false; $tipText = ''
    $label = '重新对齐'
    try {
        if (-not $script:noPackage -and $pkgRoot) {
            $edgeRootR = Join-Path $pkgRoot 'Edge'
            if (Test-Path -LiteralPath $edgeRootR) {
                $integR = Test-EdgeInboxIntegrity -EdgeDir $edgeRootR
                if ($integR.mode -eq 'inbox' -and -not $integR.ok) {
                    $show = $true; $tipText = $integR.reason
                    $label = Get-RealignLabel $integR.reason $integR.inboxVersion $integR.deployedVersion
                }
            }
        }
    } catch { $show = $false }
    if ($script:btnRealign.Text -ne $label) { $script:btnRealign.Text = $label }
    if ($script:btnRealign.Visible -ne $show) { $script:btnRealign.Visible = $show }
    if ($show) { try { $script:tip.SetToolTip($script:btnRealign, $tipText) } catch { } }
    if ($script:noteSlim) {
        $wantW = if ($show) { S 189 } else { S 387 }
        if ($script:noteSlim.Width -ne $wantW) { $script:noteSlim.Width = $wantW }
    }
}

function Invoke-Realign {
    # 三合一失效后的修复入口：同版本断链直接重链；版本漂移则走更新流程到 inbox 版本
    if ($script:noPackage -or -not $pkgRoot) { Write-Log '没有便携 Edge，无需对齐' 'warn'; return }
    $edgeRootR = Join-Path $pkgRoot 'Edge'
    $integ = Test-EdgeInboxIntegrity -EdgeDir $edgeRootR
    if ($integ.mode -ne 'inbox') { Write-Log '当前不是三合一模式，无需对齐' 'warn'; return }
    if ($integ.ok) { Write-Log '三合一状态正常，无需对齐' 'ok'; Update-StorageStatus; return }
    if ($integ.reason -match '版本已变') {
        $vI = $null; $vD = $null
        $hasI = [version]::TryParse([string]$integ.inboxVersion, [ref]$vI)
        $hasD = [version]::TryParse([string]$integ.deployedVersion, [ref]$vD)
        if ($hasI -and $hasD -and ($vI -lt $vD)) {
            # 系统组件回退：三合一已经不可能再对齐（不允许把便携版降到系统组件的旧版本）
            $msgBack = '系统自带组件已回退到 ' + $integ.inboxVersion + '，而便携 Edge 是 ' + $integ.deployedVersion + '。' +
                       "`r`n`r`n" + '三合一要求「系统组件版本 ≥ 便携版」，现在这个方向反了，重新对齐也建不起来。' +
                       '为了不把便携版降到旧版本（会牵动浏览器数据兼容性），这里不做降级。' +
                       "`r`n`r`n" + '点「暂不处理」= 保持现状，等系统组件追平后再点「重新对齐」。' +
                       "`r`n" + '点「改用二合一」= 立刻恢复可用：文件仍是便携版 ' + $integ.deployedVersion +
                       '，只是改为与系统硬链接共享（会弹一次 UAC）。'
            # 主按钮给"不动"的一侧（2026-12-01 评审建议）：回退多因用户临时卸了有问题的 LCU，
            # 不该诱导他为了消除一个提示而多占约 500 MB。
            $ansKeep = Show-DialogAsk '系统组件已回退，禁止降级' $msgBack '暂不处理' '改用二合一'
            if (-not $ansKeep) { [void](Invoke-SwitchStorageMode 'linked') }
            else { Write-Log '已保持现状：等系统组件追平后再点「重新对齐」；想立刻恢复可用可切「二合一」' 'warn' }
            Update-StorageStatus
            return
        }
        $msgGo = '系统组件已更新到 ' + $integ.inboxVersion + '，但便携 Edge 仍在 ' + $integ.deployedVersion + '。' +
                 "`r`n`r`n" + '本次将把便携 Edge 更新到 ' + $integ.inboxVersion +
                 '（需下载上游包，约 300–460 MB），随后重新建立三合一链接。' + "`r`n`r`n" + '继续吗？'
        $okGo = Show-DialogAsk '需要先更新便携 Edge' $msgGo '开始对齐' '取消' -FocusCancel
        if (-not $okGo) { Write-Log '已取消重新对齐'; return }
        Invoke-UpdateNow $false -ForceInbox
        Update-StorageStatus
        return
    }
    # 同版本断链：原地重建。走统一入口（非管理员时按需提权、收尾清理可一并勾选），
    # 不再自己拉 -RunOnce AlignNow 子进程 —— 那条路要求面板本来就有管理员权限（v1.4.5 统一口径）。
    [void](Invoke-InboxAlignNoDownload $integ.deployedVersion ('三合一链接已失效（' + $integ.reason + '），原地重建'))
    Update-StorageStatus
}

function Get-StorageModeState {
    <# 「切换存储模式」用的现状快照：模式（磁盘实测）+ 三档各自能不能选、为什么不能选。
       弹窗展示与执行前复核共用这一份判定，避免两处各写一半（v1.4.3 审查踩过同类问题）。 #>
    param(
        # -WithUpdate：给「更新并瘦身」弹窗用 —— 那条路径会下载到 inbox 版本，所以「便携版更低」不算不可用；
        #              空包根（即将首次安装）同理。切换弹窗不下载，必须保持"低了就不能选"。
        [switch]$WithUpdate
    )
    $st = [pscustomobject]@{
        Mode = 'unknown'; ModeLabel = '未知'; LocalVer = ''; InboxVer = ''
        IsAdmin = $false; SameVolume = $true; PkgVol = ''; SysVol = ''
        CanLinked = $false; LinkedWhy = ''
    CanInbox = $false; InboxWhy = ''; InboxNeedsUpdate = $false
        UacNote = ''; VerDirSizeMB = 0
    }
    # -WithUpdate：空包根（即将首次部署）也必须给出可用性 —— 否则"更新并瘦身"弹窗会把二合一/三合一
    # 全灰掉、新用户只能选「独立」（2026-12-01 评审抓到的回归：这个 early return 让后面的 -WithUpdate
    # 分支永远走不到）。切换弹窗（不带该开关）保持原语义：没有包就没有可切换的东西。
    if ((-not $WithUpdate -and $script:noPackage) -or -not $pkgRoot) { return $st }
    $ed = Join-Path $pkgRoot 'Edge'
    if ($script:noPackage) {
        $st.Mode = 'none'; $st.ModeLabel = '未安装'
    } else {
        $st.Mode = Get-StorageModeQuick -EdgeDir $ed
        $st.ModeLabel = Get-StorageModeLabel $st.Mode
    }
    $st.LocalVer = Get-LocalVersion
    $info = Get-InboxInfo
    $st.InboxVer = if ($info.complete) { [string]$info.version } else { '' }
    $st.IsAdmin = Test-PanelAdmin
    try { $st.SysVol = [System.IO.Path]::GetPathRoot($env:SystemRoot) } catch { $st.SysVol = '' }
    try { $st.PkgVol = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($pkgRoot)) } catch { $st.PkgVol = '' }
    $st.SameVolume = ((-not $st.SysVol) -or (-not $st.PkgVol)) -or ($st.SysVol -eq $st.PkgVol)
    # 版本目录体积（「断链复原要复制多少」的实测量，只在界面上开一次，别放到每次刷新里）
    if (-not $script:noPackage) {
        try {
            $vd = Resolve-VersionDir $ed -AllowIncomplete
            if ($vd) {
                $sz = @(Get-ChildItem -LiteralPath $vd -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
                if ($sz) { $st.VerDirSizeMB = [int][math]::Round($sz / 1MB) }
            }
        } catch { $st.VerDirSizeMB = 0 }
    }

    # v1.4.5 起不再因为"没以管理员身份运行"而置灰：执行时会按需弹一次 UAC（与「应用推荐策略」同一口径）
    if (-not $st.IsAdmin) { $st.UacNote = '（执行时将弹一次 UAC）' }
    if (-not $st.SameVolume) {
        $st.CanLinked = $false; $st.LinkedWhy = ('需与系统盘同卷（当前在 ' + $st.PkgVol + '，系统盘 ' + $st.SysVol + '）—— 跨卷请选「独立」或「三合一」（符号链接可以跨卷）')
    } else { $st.CanLinked = $true }

    $vL = $null; $vI = $null
    if (-not $info.complete) {
        # reason 已由 Get-InboxInfo 写成「人话 + 括号技术细节」（2026-12-03 统一），这里直接透出，
        # 不再在展示层做一次映射 —— 否则两处口径各改一半，正是上次只有 Win10 那条被翻译的原因。
        $st.CanInbox = $false
        $st.InboxWhy = [string]$info.reason
    } elseif (-not [version]::TryParse($st.InboxVer, [ref]$vI)) {
        $st.CanInbox = $false; $st.InboxWhy = '读不到系统组件版本'
    } elseif (-not [version]::TryParse($st.LocalVer, [ref]$vL)) {
        # 空包根 / 版本号读不出来：更新流程会装到目标版本 → -WithUpdate 下可选用
        $st.CanInbox = [bool]$WithUpdate
        if (-not $WithUpdate) { $st.InboxWhy = '版本号未知（先完成一次安装或更新）' }
    } elseif ($vL -gt $vI) {
        $st.CanInbox = $false; $st.InboxWhy = ('便携版 ' + $st.LocalVer + ' 高于系统组件 ' + $st.InboxVer + '，不支持降级')
    } elseif ($vL -lt $vI) {
        # 2026-12-04 修（v1.4.11 砍掉更新弹窗后的遗留死胡同）：
        # 原来这里一律置灰「三合一」并提示"先把便携版升到该版本、再去切换"。
        # 但「更新并瘦身」拉的是**线上最新版**：现实里常见 localVer < inboxVer < 线上最新版，
        # 一点就冲过头变成 vL > vI，反而被"不支持降级"永久锁死三合一。
        # 现在改为「允许选 + 标记需先精准升级」，确认后走 Invoke-UpdateNow -ForceInbox 只下 inboxVer。
        $st.CanInbox = $true
        $st.InboxNeedsUpdate = $true
        $st.InboxWhy = ('需先下载并升级到系统组件版本 ' + $st.InboxVer + '（不升到线上最新版），完成后启用三合一')
    } else { $st.CanInbox = $true }
    return $st
}

function Show-StorageModeDialog {
    <#
      .SYNOPSIS
        「切换存储模式」独立入口（不依赖更新按钮）：三档 + 各自的目标版本与代价。
      .DESCRIPTION
        与「更新并瘦身」弹窗的分工：这里**不下载任何东西**，只在本机现有文件之间做链接 / 断链。
        所以每档副标题必须写清「要不要下载、要不要管理员、会不会多占空间」。
      .OUTPUTS
        @{ Ok; Mode }
    #>
    param([switch]$AlwaysShow)
    if ($RunOnce -and -not $AlwaysShow) { return @{ Ok = $false; Mode = '' } }
    if (-not $form -or $form.IsDisposed) { return @{ Ok = $false; Mode = '' } }
    $st = Get-StorageModeState
    if ($script:noPackage) {
        Write-Log '没有便携 Edge，无法切换存储模式（先部署一套便携包）' 'warn'
        return @{ Ok = $false; Mode = '' }
    }

    $leadL1 = '当前模式：' + $st.ModeLabel + '（' + $(if ($st.LocalVer) { $st.LocalVer } else { '未安装' }) + '）'
    # 三合一在 vL<vI 时要先精准下载一次上游包，此时"不下载任何东西"就是假话
    $leadL2 = if ($st.InboxNeedsUpdate) {
        '除「三合一」需先下载一次上游包外，其余各档只在本机文件之间做链接或断链。'
    } else { '切换只在本机文件之间做链接或断链，不下载任何东西。' }
    $defMode = if ($st.Mode -in @('independent', 'linked', 'inbox')) { $st.Mode } else { 'linked' }
    $copyMb = if ($st.VerDirSizeMB -gt 0) { $st.VerDirSizeMB } else { 552 }
    $modes = @(
        @{ Key = 'independent'; Text = '独立'; Disabled = $false
           Sub = $(if ($st.Mode -eq 'independent') { '已经各持一份真实副本（无需操作） · 约 ' + $copyMb + ' MB' }
                   else { '与系统各自一份真实副本 · 目标 ' + $st.LocalVer + ' · 断链需复制约 ' + $copyMb + ' MB' }) },
        @{ Key = 'linked'; Text = '二合一（推荐）'; Disabled = (-not $st.CanLinked)
           Sub = $(if ($st.CanLinked) { '与系统 WebView2 硬链接共享 · 目标 ' + $st.LocalVer + ' · 原地建链，无需下载' + $st.UacNote }
                   else { $(if ($st.LinkedWhy) { $st.LinkedWhy } else { '当前不可用' }) }) },
        @{ Key = 'inbox'; Text = '三合一（省空间）'; Disabled = (-not $st.CanInbox)
           Sub = $(if ($st.InboxNeedsUpdate) { '需先下载并升级到系统组件版本 ' + $st.InboxVer + '（不升到线上最新版）· 完成后启用三合一' + $st.UacNote }
                   elseif ($st.CanInbox) { '与系统自带组件共用文件 · 锁定系统版本 ' + $st.InboxVer + ' · 原地建链，无需下载' + $(if (-not $st.SameVolume) { ' · 跨卷符号链接，尚未实测' } else { '' }) + $st.UacNote }
                   else { $(if ($st.InboxWhy) { $st.InboxWhy } else { '当前不可用' }) }) }
    )
    # 副作用警告（2026-12-03 补厚）：副标题空间只够写"目标版本 + 要不要下载 + 要不要 UAC"，
    # 真正会改变系统行为的后果放这里讲清，避免用户点完才发现 Office/Teams 换了内核。
    $noteSide = "切换的实际影响：`r`n" +
                "· 二合一：会改写系统 WebView2 的版本指向（Clients\{F3017226} 的 pv）→ Office / Teams / 小组件等依赖系统 WebView2 的程序会改用便携版内核；此后由面板随便携 Edge 同步升级。`r`n" +
                "· 三合一：便携版与系统 WebView2 一并锁定为 Windows 自带组件版本（不再跟最新正式版）；系统累积更新清理旧组件后需点「重新对齐」。"
    # 已停用 WebView2 自动更新时，顺手给一条恢复指引（入口在 GUI 里能开、也得能关）
    $noteEdgeUpd = ''
    try {
        $recF = Join-Path (Get-RuntimeCacheDir) 'edgeupdate-policy-written.json'
        if (Test-Path -LiteralPath $recF) {
            $noteEdgeUpd = "`r`n`r`n当前已停用 WebView2 自动更新（面板写入的政策值）。如需恢复微软官方更新，运行：EdgePanel.exe -RunOnce EdgeUpdateRestore"
        }
    } catch { }
    $bd = New-ModeOptionDialog -Title '切换存储模式' -Lead @($leadL1, $leadL2) -Note ($noteSide + $noteEdgeUpd) -Modes $modes -DefaultMode $defMode
    $dlg = $bd.Dialog; $y = $bd.NextY; $w = $bd.W
    $rbIndependent = $bd.Modes['independent']; $rbLinked = $bd.Modes['linked']; $rbInbox = $bd.Modes['inbox']

    [void](Add-DialogFooter $dlg $w ($y + (S 4)) '切换' 'primary' '取消')
    # 尺寸探针（2026-12-03）：副作用说明变长后要能验证"低分辨率/高缩放下不超屏"，冒烟与回归据此断言
    $sizeTxtSD = ''
    try { $sizeTxtSD = [string]$dlg.Size } catch { }
    $res = $dlg.ShowDialog($form)
    $mode = if ($rbInbox -and $rbInbox.Checked) { 'inbox' }
            elseif ($rbIndependent -and $rbIndependent.Checked) { 'independent' }
            else { 'linked' }
    try { $dlg.Dispose() } catch { }
    if ($res -ne 'OK') { return @{ Ok = $false; Mode = $mode; Size = $sizeTxtSD } }
    return @{ Ok = $true; Mode = $mode; Size = $sizeTxtSD }
}

function Show-RuntimeCleanupDialog {
    <#
      .SYNOPSIS
        三合一建成之后的一次性收尾（待办 #5）：删旧版本目录（真腾出空间）+ 防 EdgeUpdate 重装。
      .DESCRIPTION
        顺序是「先建后删」：调用到这一步时新版本目录已建好、pv 已指向它，删旧版才是安全的。
        不跑官方卸载器、不动 System32/WinSxS、不用 IFEO、不写 Deny ACL。
      .OUTPUTS
        @{ Ok; CleanOld; BlockUpdate; Global; OldDirs; OldMB; Hosts }
    #>
    param([Parameter(Mandatory)][string]$KeepVersion, [switch]$BeforeBuild, [switch]$AlwaysShow)
    $oldDirs = @(Get-RuntimeVersionDirs | Where-Object { $_.Name -ne $KeepVersion })
    $oldMB = 0.0
    foreach ($d in $oldDirs) { $oldMB += $d.SizeMB }
    $hosts = @(Get-WebView2Hosts)
    $res = @{ Ok = $false; CleanOld = $false; BlockUpdate = $false; Global = $false; OldDirs = $oldDirs; OldMB = [math]::Round($oldMB, 1); Hosts = $hosts }
    # -AlwaysShow：仅自测用 —— 让 -RunOnce 下也真正构造弹窗（否则冒烟只是走了早退分支，等于没测）
    if ($RunOnce -and -not $AlwaysShow) { return $res }
    if (-not $form -or $form.IsDisposed) { return $res }

    $w = S 560; $pad = S 18; $inner = $w - 2 * $pad
    $dlgTitle = if ($BeforeBuild) { '三合一收尾选项（可选）' } else { '三合一已建成，接着清理？' }
    $dlg = New-DialogBase $dlgTitle $w
    $y = $pad
    $leadLines = if ($BeforeBuild) {
        @(
            '接下来会建立三合一：便携 Edge 与系统自带组件共用同一份文件。',
            '下面两步可选，只在建链成功之后才执行（先建后删，失败绝不动旧版本）。'
        )
    } else {
        @(
            ('现在系统 WebView2 指向 ' + $KeepVersion + '（已与便携 Edge 共用文件）。'),
            '下面两步是可选收尾，都不影响已经建好的三合一。'
        )
    }
    foreach ($t in $leadLines) {
        $hT = Get-TextHeight $t $fontBase $inner
        $lbT = New-Object System.Windows.Forms.Label
        $lbT.AutoSize = $false
        $lbT.Text = $t
        $lbT.Font = $fontBase
        $lbT.ForeColor = $clrText
        $lbT.BackColor = [System.Drawing.Color]::Transparent
        $lbT.Location = New-Object System.Drawing.Point($pad, $y)
        $lbT.Size = New-Object System.Drawing.Size($inner, $hT)
        $dlg.Controls.Add($lbT)
        $y += $hT
    }
    $y += (S 8)

    # ① 清理旧版本目录
    $chkOld = New-Object System.Windows.Forms.CheckBox
    $chkOld.Text = ''
    $chkOld.AutoSize = $false
    $chkOld.CheckAlign = 'MiddleCenter'
    $chkOld.Size = New-Object System.Drawing.Size((S 20), (S 24))
    $chkOld.Checked = ($oldDirs.Count -gt 0)
    $chkOld.Location = New-Object System.Drawing.Point(($pad + (S 2)), $y)
    if ($oldDirs.Count -eq 0) { $chkOld.Enabled = $false }
    $dlg.Controls.Add($chkOld)
    $tOld = if ($oldDirs.Count -gt 0) {
        '删除旧运行时目录（' + (($oldDirs | ForEach-Object { $_.Name }) -join '、') + '，约 ' + $res.OldMB + ' MB）'
    } else { '没有旧运行时目录需要清理' }
    $hOld = Get-TextHeight $tOld $fontBase ($inner - (S 30))
    $lnkOld = New-Object System.Windows.Forms.Label
    $lnkOld.AutoSize = $false
    $lnkOld.TextAlign = 'MiddleLeft'
    $lnkOld.Font = $fontBase
    $lnkOld.ForeColor = $(if ($oldDirs.Count -gt 0) { $clrText } else { $clrMuted })
    $lnkOld.Text = $tOld
    $lnkOld.Location = New-Object System.Drawing.Point(($pad + (S 22)), $y)
    $lnkOld.Size = New-Object System.Drawing.Size(($inner - (S 22)), $hOld)
    $lnkOld.Add_Click({ if ($chkOld.Enabled) { $chkOld.Checked = -not $chkOld.Checked } })
    $dlg.Controls.Add($lnkOld)
    $y += $hOld + (S 4)
    if ($hosts.Count -gt 0) {
        $tHost = '提示：现在有程序正用着 WebView2（' + ($hosts -join '、') + '）。删不动的话先关掉它们再清。'
        $hHost = Get-TextHeight $tHost $fontSmall $inner
        $lbHost = New-Object System.Windows.Forms.Label
        $lbHost.AutoSize = $false
        $lbHost.Text = $tHost
        $lbHost.Font = $fontSmall
        $lbHost.ForeColor = $clrWarn
        $lbHost.BackColor = [System.Drawing.Color]::Transparent
        $lbHost.Location = New-Object System.Drawing.Point($pad, $y)
        $lbHost.Size = New-Object System.Drawing.Size($inner, $hHost)
        $dlg.Controls.Add($lbHost)
        $y += $hHost + (S 6)
    }

    # ② 防重装
    $chkBlock = New-Object System.Windows.Forms.CheckBox
    $chkBlock.Text = ''
    $chkBlock.AutoSize = $false
    $chkBlock.CheckAlign = 'MiddleCenter'
    $chkBlock.Size = New-Object System.Drawing.Size((S 20), (S 24))
    $chkBlock.Checked = $true
    $chkBlock.Location = New-Object System.Drawing.Point(($pad + (S 2)), $y)
    $dlg.Controls.Add($chkBlock)
    $tBlock = '禁用 EdgeUpdate 计划任务与更新服务（防止系统把完整版 WebView2 又装回来；只改启动类型，不删服务与任务，日后需要微软官方自动更新可手动恢复）'
    $hBlock = Get-TextHeight $tBlock $fontBase ($inner - (S 30))
    $lnkBlock = New-Object System.Windows.Forms.Label
    $lnkBlock.AutoSize = $false
    $lnkBlock.TextAlign = 'MiddleLeft'
    $lnkBlock.Font = $fontBase
    $lnkBlock.ForeColor = $clrText
    $lnkBlock.Text = $tBlock
    $lnkBlock.Location = New-Object System.Drawing.Point(($pad + (S 22)), $y)
    $lnkBlock.Size = New-Object System.Drawing.Size(($inner - (S 22)), $hBlock)
    $lnkBlock.Add_Click({ $chkBlock.Checked = -not $chkBlock.Checked })
    $dlg.Controls.Add($lnkBlock)
    $y += $hBlock + (S 8)

    # ③ 强效全局停更（显式、默认关）：连系统自带 Edge 的自动更新一起停
    $chkGlobal = New-Object System.Windows.Forms.CheckBox
    $chkGlobal.Text = ''
    $chkGlobal.AutoSize = $false
    $chkGlobal.CheckAlign = 'MiddleCenter'
    $chkGlobal.Size = New-Object System.Drawing.Size((S 20), (S 24))
    $chkGlobal.Checked = $false
    $chkGlobal.Enabled = [bool]$chkBlock.Checked
    $chkGlobal.Location = New-Object System.Drawing.Point(($pad + (S 2)), $y)
    $dlg.Controls.Add($chkGlobal)
    $tGlobal = '强效模式：连系统自带 Edge 的自动更新一起停（会写全局政策 UpdateDefault=0 与 AutoUpdateCheckPeriodMinutes=0；系统 Edge 将不再收到安全更新，仅建议"只用便携 Edge"的机器开启）'
    $hGlobal = Get-TextHeight $tGlobal $fontSmall ($inner - (S 30))
    $lnkGlobal = New-Object System.Windows.Forms.Label
    $lnkGlobal.AutoSize = $false
    $lnkGlobal.TextAlign = 'MiddleLeft'
    $lnkGlobal.Font = $fontSmall
    $lnkGlobal.ForeColor = $clrMuted
    $lnkGlobal.Text = $tGlobal
    $lnkGlobal.Location = New-Object System.Drawing.Point(($pad + (S 22)), $y)
    $lnkGlobal.Size = New-Object System.Drawing.Size(($inner - (S 22)), $hGlobal)
    $lnkGlobal.Add_Click({ if ($chkGlobal.Enabled) { $chkGlobal.Checked = -not $chkGlobal.Checked } })
    $dlg.Controls.Add($lnkGlobal)
    # 取消"防重装"时强效模式一并失效（不能出现"没开防重装却写了全局政策"）
    $chkBlock.Add_CheckedChanged({ $chkGlobal.Enabled = [bool]$chkBlock.Checked; if (-not $chkBlock.Checked) { $chkGlobal.Checked = $false } })
    $y += $hGlobal + (S 8)

    [void](Add-DialogFooter $dlg $w ($y + (S 4)) '执行' 'primary' '跳过')
    $r = $dlg.ShowDialog($form)
    $res.CleanOld = [bool]$chkOld.Checked
    $res.BlockUpdate = [bool]$chkBlock.Checked
    $res.Global = ([bool]$chkBlock.Checked -and [bool]$chkGlobal.Checked)
    $res.Size = ([string]$dlg.ClientSize.Width + 'x' + [string]$dlg.ClientSize.Height)
    try { $dlg.Dispose() } catch { }
    $res.Ok = ($r -eq 'OK')
    return $res
}

function Invoke-StorageModeApply {
    <# 真正执行一次模式切换：**不下载**，只在本机文件之间建链 / 断链。
       两个调用方：① 提权/普通子进程（-RunOnce StorageRaise，见 Invoke-StorageRaiseFromFile）；
                   ② 调试用的 -RunOnce StorageMode。
       -CleanOld / -BlockUpdate 必须在**同一次**提权里做完（先建后删），否则用户要连点两次 UAC。
       -Steps 收集给父进程复述的步骤（提权子进程的日志与父进程不在同一个文件里）。 #>
    param(
        [Parameter(Mandatory)][string]$Mode,
        [string]$PkgRoot = '',
        [string]$KeepVersion = '',
        [switch]$CleanOld,
        [switch]$BlockUpdate,
        [switch]$BlockGlobal,
        [System.Collections.ArrayList]$Steps = $null
    )
    $step = { param([string]$t) if ($null -ne $Steps) { [void]$Steps.Add($t) } }
    $root = if ($PkgRoot) { $PkgRoot } else { $pkgRoot }
    if (-not ($Mode -in @('independent', 'linked', 'inbox'))) { Write-Log ('未知存储模式：' + $Mode) 'err'; return $false }
    if (-not $root -or -not (Test-Path -LiteralPath (Join-Path $root 'Edge'))) {
        Write-Log ('没有便携 Edge（' + $(if ($root) { $root } else { '包根为空' }) + '），无法切换存储模式') 'err'
        return $false
    }
    $ed = Join-Path $root 'Edge'
    $verDir = Resolve-VersionDir $ed -AllowIncomplete
    if (-not $verDir) { Write-Log '找不到版本目录，无法切换存储模式' 'err'; return $false }
    $ver = Split-Path $verDir -Leaf
    $rel = Get-RuntimeRelList
    # 2026-12-04 加固：三合一要求「便携版版本 == 系统内置组件版本」，在这里提前拒绝。
    # 为什么加在外层：这个判定的真闸在下面两个对齐函数里（`core\inbox.ps1` L320 与 L575，
    # 各有一处 `ver -ne info.version` 检查），所以**即使绕过外层也建不出混版** ——
    # 加这层的价值是「早失败 + 错误信息直白」，以及为将来新增的入口（如放开空包根后的
    # 首次三合一）兜底：那时入口不会再走 Get-StorageModeState 的 UI 闸。
    # 若日后收敛成"单一实现"，应把三处合并成一个 core 函数，而不是删掉这里。
    if ($Mode -eq 'inbox') {
        $inboxNow = Get-InboxInfo
        if (-not $inboxNow.complete) {
            Write-Log ('系统内置组件不可用（' + $inboxNow.reason + '），无法建三合一') 'err'
            return $false
        }
        if ($ver -ne [string]$inboxNow.version) {
            Write-Log ('三合一被拒绝：便携版 ' + $ver + ' 与系统内置组件 ' + $inboxNow.version + ' 不同版本（必须同一版本，否则会变成"链接指向旧版"的混版）') 'err'
            return $false
        }
    }
    Write-Log ('开始切换存储模式 → ' + (Get-StorageModeLabel $Mode) + '（' + $ver + '）')

    $applied = $false
    if ($Mode -eq 'independent') {
        # 断链复原要按体积复制（msedge.dll 一份就 385 MB），先看盘上够不够
        $freeMB = Get-DriveFreeMB $root
        if ($null -ne $freeMB -and $freeMB -lt 1024) {
            Write-Log ('可用空间不足：' + [math]::Round($freeMB / 1024, 1) + ' GB（断链复原需要约 1 GB 周转）') 'err'
            return $false
        }
        $det = Invoke-StorageDetach -Dir $verDir -DropMarker
        if (-not $det.ok) { Write-Log ('便携侧断链未完成：' + $det.reason) 'err'; return $false }
        Write-Log ('便携侧已复原为真实副本：' + $det.materialized + ' 个文件') 'ok'
        & $step ('便携侧断链复原 ' + $det.materialized + ' 个文件')
        $rtDir = Join-Path (Get-RuntimeAppDir) $ver
        if (Test-Path -LiteralPath (Join-Path $rtDir '.inbox-link.json')) {
            $rr = Invoke-StorageDetach -Dir $rtDir -DropMarker
            if ($rr.ok) {
                Write-Log ('系统运行时也复原为真实副本：' + $rr.materialized + ' 个文件（不留死链）') 'ok'
                & $step ('系统运行时断链复原 ' + $rr.materialized + ' 个文件')
            } else {
                Write-Log ('系统运行时复原未完成（' + $rr.reason + '），请稍后重试') 'warn'
                & $step ('系统运行时复原未完成：' + $rr.reason)
            }
        }
        Write-Log '独立模式完成：便携包与系统 WebView2 各持一份真实副本' 'ok'
        $applied = $true
    }
    elseif ($Mode -eq 'linked') {
        # 二合一的源必须是真实文件：先把可能残留的三合一符号链接断掉，再建硬链接
        $det = Invoke-StorageDetach -Dir $verDir -DropMarker
        if (-not $det.ok) { Write-Log ('便携侧断链未完成：' + $det.reason) 'err'; return $false }
        if ($det.materialized -gt 0) {
            Write-Log ('便携侧已复原 ' + $det.materialized + ' 个文件（硬链接的源必须是真实文件）')
            & $step ('便携侧复原 ' + $det.materialized + ' 个文件')
        }
        $rr = Invoke-RuntimeHardLinkSync -EdgeDir $ed -Version $ver -ProfileRel $rel
        if ($rr.ok) {
            Write-Log ('二合一完成：新硬链接 ' + $rr.linked + ' 个、已就绪 ' + $rr.alreadyLinked + ' 个' + $(if ($rr.locked -gt 0) { '、未替换 ' + $rr.locked + ' 个' } else { '' })) 'ok'
            & $step ('二合一：硬链接 ' + $rr.linked + ' 个、已就绪 ' + $rr.alreadyLinked + ' 个' + $(if ($rr.locked -gt 0) { '、未替换 ' + $rr.locked + ' 个（见日志）' } else { '' }))
            $applied = $true
        } else {
            Write-Log ('二合一未完成：' + $rr.reason) 'err'
            return $false
        }
    }
    else {
        # inbox（三合一）
        $re = Invoke-EdgeInboxAlign -EdgeDir $ed
        if (-not $re.ok) { Write-Log ('便携侧三合一失败：' + $re.reason + '；便携 Edge 保持原样') 'err'; return $false }
        Write-Log ('便携 Edge 已三合一：' + $re.linked + ' 个文件指向系统组件') 'ok'
        & $step ('便携 Edge 三合一 ' + $re.linked + ' 个文件')
        $ri = Invoke-RuntimeInboxAlign -Version $ver -ProfileRel $rel
        if (-not $ri.ok) { Write-Log ('运行时三合一失败：' + $ri.reason) 'err'; return $false }
        Write-Log ('运行时已三合一：' + $ri.linked + ' 个文件指向系统组件') 'ok'
        & $step ('运行时三合一 ' + $ri.linked + ' 个文件')
        $applied = $true
    }

    if (-not $applied) { return $false }

    # ── 收尾：只有建链成功之后才允许执行（先建后删）──
    if ($CleanOld) {
        $keep = if ($KeepVersion) { $KeepVersion } else { $ver }
        $rm = Remove-OldRuntimeVersions -KeepVersion $keep
        if ($rm.ok) {
            Write-Log ('已清理旧运行时目录 ' + $rm.removed + ' 个，释放约 ' + $rm.freedMB + ' MB') 'ok'
            & $step ('清理旧运行时目录 ' + $rm.removed + ' 个（' + $rm.freedMB + ' MB）')
        } else {
            Write-Log ('旧运行时目录未清理：' + $rm.reason) 'warn'
            & $step ('旧运行时目录未清理：' + $rm.reason)
        }
    }
    if ($BlockUpdate) {
        $bl = Set-EdgeUpdateBlocked -Global:([bool]$BlockGlobal)
        $policyTxt = if (@($bl.policy).Count -gt 0) { '、政策值 ' + @($bl.policy).Count + ' 项' } else { '' }
        if ($bl.ok) {
            Write-Log ('已禁用 EdgeUpdate：计划任务 ' + (@($bl.tasks).Count) + ' 个、服务 ' + (@($bl.services).Count) + ' 个' + $policyTxt + '（防系统装回完整版）') 'ok'
            & $step ('防重装：任务 ' + (@($bl.tasks).Count) + ' 个、服务 ' + (@($bl.services).Count) + ' 个' + $policyTxt)
            if ($bl.backup) { Write-Log ('政策备份：' + $bl.backup) 'ok' }
        } else {
            Write-Log ('防重装未生效：' + $bl.reason) 'warn'
            & $step ('防重装未生效：' + $bl.reason)
        }
    } else {
        # 未勾选防重装也要留一条只读排查结论（只记日志、不弹窗）：Commands 钩子 / Active Setup / Uninstall 残留
        foreach ($r in @(Get-EdgeUpdateResiduals)) { Write-Log ('EdgeUpdate 残留项：[' + $r.Kind + '] ' + $r.Detail) 'warn' }
    }
    return $true
}

function Invoke-StorageModeChild {
    <#
      .SYNOPSIS
        把模式切换（含可选的收尾清理）交给自身 EXE 的子进程；要写系统目录且当前不是管理员时走 UAC 提权。
      .DESCRIPTION
        参数与结果都走 JSON 文件：`Start-Process -Verb RunAs`（内部是 UseShellExecute）
        **不继承环境变量**，跨完整性级别也常常读不到子进程 ExitCode，所以只认结果文件。
        UAC 被取消（Win32 1223）单独识别成 cancelled，不报成失败。
      .OUTPUTS
        ok / cancelled / reason / steps
    #>
    param(
        [Parameter(Mandatory)][string]$Mode,
        [hashtable]$Opt = @{},
        [string]$KeepVersion = '',
        [int]$timeoutSec = 300
    )
    $out = [pscustomobject]@{ ok = $false; cancelled = $false; reason = ''; steps = @() }
    $selfExe = $env:EP_EXEPATH
    if (-not $selfExe -or -not (Test-Path -LiteralPath $selfExe)) {
        Write-Log '拿不到面板 EXE 路径，无法后台切换存储模式；请重开面板再试' 'err'
        $out.reason = '拿不到面板 EXE 路径'
        return $out
    }
    $ver = if ($KeepVersion) { $KeepVersion } else { Get-LocalVersion }
    $needElev = (-not (Test-PanelAdmin)) -and (Test-StorageModeNeedsAdmin -Mode $Mode -Version $ver)
    # 只传"随机后缀"、不传路径：Host.cs 把命令行 join 成 EP_ARGS 时会丢引号，
    # 路径里一旦有空格（用户名带空格 / 自定义 TEMP）就会解析错。两边各自用 %TEMP% 拼同一个文件名。
    $stamp = ([guid]::NewGuid().ToString('N')).Substring(0, 12)
    $reqFile = Join-Path $env:TEMP ('ep-req-' + $stamp + '.json')
    $resFile = Join-Path $env:TEMP ('ep-res-' + $stamp + '.json')
    $req = [ordered]@{
        schema      = 1
        mode        = $Mode
        pkgRoot     = $pkgRoot
        keepVersion = $ver
        cleanOld    = [bool]$Opt.CleanOld
        blockUpdate = [bool]$Opt.BlockUpdate
        blockGlobal = [bool]$Opt.BlockGlobal
        runtimeDir  = $(if ($env:EP_RUNTIME) { [string]$env:EP_RUNTIME } else { '' })
        resultFile  = $resFile
        requestedAt = (Get-Date).ToString('o')
    }
    try {
        [IO.File]::WriteAllText($reqFile, ($req | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $resFile) { Remove-Item -LiteralPath $resFile -Force -ErrorAction Stop }
    } catch {
        Write-Log ('准备切换参数失败：' + $_.Exception.Message) 'err'
        $out.reason = $_.Exception.Message
        return $out
    }

    # 调用方可能已经在忙（Invoke-UpdateNow 全程持锁）：这时不能由我们把锁解开，
    # 否则子进程一结束主界面就解锁，而更新流程后面还要跑瘦身/复核/策略检查 → 用户一点就并发互踩。
    $wasBusy = [bool]$script:isBusy
    Set-Busy $true ('切换存储模式 → ' + (Get-StorageModeLabel $Mode) + '…')
    try {
        if ($needElev) { Write-Log '这一步要写系统 WebView2 目录，正在请求管理员权限（UAC）…' 'warn' }
        $spArgs = @{
            FilePath         = $selfExe
            ArgumentList     = ('-RunOnce StorageRaise -Stamp ' + $stamp)
            WorkingDirectory = $pkgRoot
            PassThru         = $true
        }
        if ($needElev) { $spArgs['Verb'] = 'runas' }
        $proc = Start-Process @spArgs
        $swR = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-Path -LiteralPath $resFile)) {
            if ($script:closeRequested -or $form.IsDisposed) { break }
            $alive = $true
            try { $alive = -not $proc.HasExited } catch { $alive = $true }
            if (-not $alive) { Start-Sleep -Milliseconds 400; break }   # 已退出：给结果文件一点落盘时间
            Start-Sleep -Milliseconds 200
            [System.Windows.Forms.Application]::DoEvents()
            try { $lblHint.Text = ('切换存储模式中… 已 ' + [int]$swR.Elapsed.TotalSeconds + ' 秒') } catch { }
            if ($swR.Elapsed.TotalSeconds -gt $timeoutSec) {
                Write-Log ('切换存储模式超时（>' + $timeoutSec + ' 秒），已中止等待；详见日志') 'err'
                break
            }
        }
    } catch {
        $code = 0
        try { $code = [int]$_.Exception.NativeErrorCode } catch { $code = 0 }
        if ($code -eq 1223 -or ($_.Exception.Message -match '取消|cancel')) {
            $out.cancelled = $true
            Write-Log '已取消提权：存储模式与系统文件均未改动' 'warn'
        } else {
            $out.reason = $_.Exception.Message
            Write-Log ('拉起切换子进程失败：' + $_.Exception.Message) 'err'
        }
    } finally {
        if (-not $wasBusy) { Set-Busy $false }
    }

    if (Test-Path -LiteralPath $resFile) {
        try {
            $r = Get-Content -LiteralPath $resFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $out.ok = [bool]$r.ok
            $out.reason = [string]$r.reason
            $out.steps = @($r.steps)
        } catch { Write-Log ('读结果文件失败：' + $_.Exception.Message) 'warn' }
    } elseif (-not $out.cancelled -and -not $out.reason) {
        $out.reason = '子进程没有留下结果文件（可能被安全软件拦下，或提权被系统拒绝）'
    }
    # 提权子进程的日志与父进程不在同一文件，把它的步骤复述到这里，用户只看一个日志就够
    foreach ($s in @($out.steps)) { if ($s) { Write-Log ('  · ' + [string]$s) } }
    if ($out.ok) { Write-Log ('存储模式已切到：' + (Get-StorageModeLabel $Mode)) 'ok' }
    elseif ($out.reason) { Write-Log ('存储模式未切换：' + $out.reason) 'warn' }
    foreach ($f in @($reqFile, $resFile)) {
        try {
            if ($f -and (Test-Path -LiteralPath $f)) { Remove-Item -LiteralPath $f -Force -ErrorAction Stop }
        } catch {
            Write-Log ('清理临时文件失败（' + $f + '）：' + $_.Exception.Message) 'info' -Det
        }
    }
    return $out
}

function Invoke-SwitchStorageMode([string]$Mode) {
    <# 弹窗选中后的执行入口：先按最新状态复核，再问收尾选项，最后一次子进程（必要时只要一次 UAC）做完。 #>
    $st = Get-StorageModeState
    if ($Mode -eq $st.Mode) { Write-Log ('当前已经是' + (Get-StorageModeLabel $Mode) + '模式，无需切换') 'ok'; return $true }
    if ($Mode -eq 'linked' -and -not $st.CanLinked) { Write-Log ('不能切到二合一：' + $st.LinkedWhy) 'warn'; return $false }
    if ($Mode -eq 'inbox' -and -not $st.CanInbox) { Write-Log ('不能切到三合一：' + $st.InboxWhy) 'warn'; return $false }
    # 便携版低于系统组件（vL < vI）：必须**精准下载 inbox 版本**再建链。
    # 绝不能引导用户去点「更新并瘦身」—— 那拉的是线上最新版，冲过 inbox 就再也回不来（不支持降级）。
    if ($Mode -eq 'inbox' -and $st.InboxNeedsUpdate) {
        Write-Log ('便携版 ' + $st.LocalVer + ' 低于系统组件 ' + $st.InboxVer + '：先精准下载并升级到 ' + $st.InboxVer + '，再建三合一链接') 'warn'
        Invoke-UpdateNow $true -ForceInbox
        Update-StatusAsync
        $afterSw = Get-StorageModeState
        return ($afterSw.Mode -eq 'inbox')
    }
    $opt = @{}
    if ($Mode -eq 'inbox' -and -not $RunOnce) {
        # 收尾选项**先问**：这样"建链 + 删旧版 + 防重装"在同一次提权里做完，不必连弹两次 UAC
        $co = Show-RuntimeCleanupDialog -KeepVersion $st.LocalVer -BeforeBuild
        if ($co.Ok) {
            $opt.CleanOld = [bool]$co.CleanOld
            $opt.BlockUpdate = [bool]$co.BlockUpdate
            $opt.BlockGlobal = [bool]$co.Global
        }
    }
    $r = Invoke-StorageModeChild -Mode $Mode -Opt $opt
    Update-StatusAsync
    return [bool]$r.ok
}

function Invoke-StorageRaiseFromFile {
    <#
      .SYNOPSIS
        提权/普通子进程的执行体：读请求 JSON → 建链或断链（成功后按需删旧版、禁用 EdgeUpdate）→ 写结果 JSON。
      .DESCRIPTION
        为什么必须走文件：`Start-Process -Verb RunAs` 用的是 ShellExecute，**不继承环境变量**；
        跨完整性级别也常常读不到子进程 ExitCode。所以参数与结果都落在 %TEMP%，退出码只作辅助。
      .OUTPUTS
        进程退出码：0 成功 / 1 失败
    #>
    param([string]$ArgFile = '')
    $steps = New-Object System.Collections.ArrayList
    $res = [ordered]@{ schema = 1; ok = $false; mode = ''; reason = ''; steps = @(); finishedAt = '' }
    $req = $null
    $resultFile = ''
    try {
        if (-not $ArgFile -or -not (Test-Path -LiteralPath $ArgFile)) { throw ('参数文件不存在：' + $ArgFile) }
        $req = Get-Content -LiteralPath $ArgFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $resultFile = [string]$req.resultFile
        $res.mode = [string]$req.mode
        if ($req.runtimeDir) { $env:EP_RUNTIME = [string]$req.runtimeDir }   # 与父进程共用缓存目录
    } catch {
        $res.reason = '读取请求失败：' + $_.Exception.Message
        Write-Log $res.reason 'err'
        return 1
    }
    Write-Log ('存储模式子进程启动：' + $res.mode + '；包根 ' + [string]$req.pkgRoot +
               $(if ($req.cleanOld) { '；将清理旧运行时' } else { '' }) +
               $(if ($req.blockUpdate) { '；将禁用 EdgeUpdate' + $(if ($req.blockGlobal) { '（含系统 Edge 的全局停更）' } else { '' }) } else { '' }))
    try {
        $okApply = Invoke-StorageModeApply -Mode ([string]$req.mode) -PkgRoot ([string]$req.pkgRoot) `
                        -KeepVersion ([string]$req.keepVersion) `
                        -CleanOld:([bool]$req.cleanOld) -BlockUpdate:([bool]$req.blockUpdate) -BlockGlobal:([bool]$req.blockGlobal) -Steps $steps
        $res.ok = [bool]$okApply
        if (-not $okApply) { $res.reason = '模式切换未完成（详见日志）' }
    } catch {
        $res.reason = $_.Exception.Message
        Write-Log ('存储模式子进程异常：' + $_.Exception.Message) 'err'
    }
    $res.steps = @($steps)
    $res.finishedAt = (Get-Date).ToString('o')
    if ($resultFile) {
        try {
            [IO.File]::WriteAllText($resultFile, ($res | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        } catch { Write-Log ('写结果文件失败：' + $_.Exception.Message) 'err' }
    }
    if ($res.ok) { Write-Log ('存储模式子进程完成：' + (Get-StorageModeLabel ([string]$res.mode))) 'ok' }
    return $(if ($res.ok) { 0 } else { 1 })
}

function Invoke-InboxAlignNoDownload([string]$Version, [string]$Why) {
    <# 同版本三合一的「原地建链 / 原地重建」：不下载、不覆盖任何程序文件，只做链接。
       收尾清理（删旧版 + 防重装）与建链合并成同一次提权；建链失败则什么都不清（先建后删）。 #>
    Write-Log $Why 'warn'
    $opt = @{}
    if (-not $RunOnce) {
        $co = Show-RuntimeCleanupDialog -KeepVersion $Version -BeforeBuild
        if ($co.Ok) {
            $opt.CleanOld = [bool]$co.CleanOld
            $opt.BlockUpdate = [bool]$co.BlockUpdate
            $opt.BlockGlobal = [bool]$co.Global
        }
    }
    $r = Invoke-StorageModeChild -Mode 'inbox' -Opt $opt -KeepVersion $Version
    if ($r.ok) {
        Write-Log ('三合一已就绪（' + $Version + '，未下载任何文件）') 'ok'
    }
    Update-StatusAsync
    return [bool]$r.ok
}

function Invoke-UpdateNow([bool]$withSlim = $false, [switch]$ForceInbox) {
    # 测试钩子：EP_UPDATE_URL 指向本地 zip 时可演练下载/解压（配合 EP_UPDATEDRY=1 不落盘）
    if ($env:EP_UPDATE_URL) {
        $script:latestInfo = [pscustomobject]@{ version = $env:EP_UPDATE_VERSION; download_url = $env:EP_UPDATE_URL }
    }
    $dry = ($env:EP_UPDATEDRY -eq '1')
    if (-not $script:latestInfo -and -not $ForceInbox) {
        # 没拿到线上版本（多半是启动时没网/代理没开）：先自动同步查一次再接续，别让用户点两遍
        Write-Log '还没拿到线上版本，先自动检查一次…'
        try { Invoke-CheckSync } catch { Write-Log ('自动检查失败：' + $_.Exception.Message) 'warn' }
        if (-not $script:latestInfo) { Write-Log '仍拿不到线上版本：请检查网络/代理后点「检查更新」重试' 'warn'; return }
    }
    $target = if ($ForceInbox) { $null } else { $script:latestInfo }
    $local = Get-LocalVersion
    # 首次部署判定：后面「弹什么」与「收尾日志口径」都用它，所以提到这里定义（RunOnce 会跳过弹窗块）
    $isFresh = $script:noPackage -or (-not ($local -match '^\d+\.\d+\.\d+\.\d+$'))
    if ($target -and $target.version -eq $local) { Write-Log '已经是最新版本，无需更新' 'ok'; return }
    if ($script:noPackage -and -not $dry) {
        $safe = Test-SafeDeployDir $pkgRoot
        if (-not $safe.Ok) {
            $sample = (($safe.Others | Select-Object -First 5) -join '、')
            Write-Log ('当前目录不是空目录，已阻止部署（发现无关项：' + $sample + '）') 'err'
            if (-not $RunOnce) {
                [void](Show-DialogAsk '无法在非空目录部署' ("当前目录包含非备份/非面板文件（" + $sample + "），不允许直接部署便携 Edge。`r`n`r`n请将面板移至空目录，或点击左上角「切换目录」选择已有便携 Edge。") '知道了' '')
            }
            return
        }
    }
    # ── 目标版本与存储模式：**更新不再弹「三档选择框」** ──
    # 2026-12-02 收口：部署/更新只负责"装/升 Edge"，模式切换全部收口到主界面「存储模式 · 切换」。
    # 这样砍掉了 C/D 盘条件迷宫（Resolve-UpdateModePlan 的 Picker 分支 + Show-UpdateOptionsDialog 130 行 + 5 个透传参数）。
    # 模式来源用**磁盘实测**（Get-EdgeStorageMode）而非 storage-mode.json —— 配置会过时（多包并存、
    # 手动改动、恢复完整包后都会串味）；unknown 一律兜底 independent（最保守、不动系统）。
    $storageMode = 'independent'
    if (-not $RunOnce) {
        $bkKeepTxt = try { [string](Normalize-Keep (Get-BackupCfg).keep) } catch { '3' }
        $noteBk = if ($isFresh) { '' } else { ('更新前会自动备份用户数据（按保留份数 ' + $bkKeepTxt + ' 份清理更早的备份包）。') }
        $stS = Get-StorageModeState -WithUpdate
        $inboxVer = $stS.InboxVer
        if ($ForceInbox -and $inboxVer -and $stS.CanInbox) {
            $pkg0 = Resolve-EdgePackageByVersion -Version $inboxVer
            if ($pkg0.ok) { $target = [pscustomobject]@{ version = $inboxVer; download_url = $pkg0.url } }
            else { Write-Log ('重新对齐所需的上游包取不到（' + $pkg0.reason + '）') 'err'; return }
        }
        $curModeNow = if ($script:noPackage) { 'independent' } else { Get-EdgeStorageMode -EdgeDir $edgeRoot }
        if ($curModeNow -notin @('independent', 'linked', 'inbox')) {
            Write-Log ('存储模式判定为 ' + $curModeNow + '，按「独立」处理（最保守，不动系统文件）') 'warn'
            $curModeNow = 'independent'
        }
    # 2026-12-04 修：-ForceInbox 的目标就是把便携包落到 inbox 版本并建成三合一，
    # 所以模式必须显式锁成 'inbox'。原来沿用 $curModeNow，从独立/二合一切入时会变成
    # "下载了正确的 inbox 版本、却没建链"，等于白下 300+ MB 且三合一依旧进不去。
    $storageMode = if ($ForceInbox) { 'inbox' } else { $curModeNow }

        # 三合一：目标版本必须锁定 inbox 版本（否则会变成"便携版最新 + 链接仍指旧版"的混版）
        $verTxt = if ($storageMode -eq 'inbox' -and $inboxVer) { $inboxVer }
                  elseif ($target -and $target.version) { [string]$target.version }
                  else { '最新正式版' }
        $modeLabel = Get-StorageModeLabel $storageMode
        # 占用口径（2026-12-03 修正）：独立模式原来写「约 1.08 GB」，实际是
        # 「便携程序 552 MB + 系统 WebView2 521 MB」，而系统那份本来就有、不算本次新增；
        # 空包根首次部署时 Data\ 还是空的 ⇒ 应报"程序瘦身后 + 长期含数据的量"两层。
        # 占用口径（2026-12-03）：**必须区分"瘦身"与"不瘦身"** —— 两个更新按钮传的 $withSlim 不同，
        # 以前共用一个数字，等于给「下载并部署」报了"瘦身后"的体积。
        #   独立 + 瘦身 = 约 540 MB（本机实测 Edge\<ver> 全目录）
        #   独立 + 不瘦身 = 约 976 MB（README 记录：上游包解出 976.7 MB）
        # 二合一/三合一的"不瘦身"没有实测数据，只能给下界 + 「未瘦身」标注，不编数字。
        $sizeTxt = if ($storageMode -eq 'inbox') {
            if ($withSlim) { '约 26 MB（与系统自带组件共用文件）' } else { '约 26 MB 以上（未瘦身，实际更大）' }
        } elseif ($storageMode -eq 'linked') {
            if ($withSlim) { '约 566 MB（与系统 WebView2 共用运行时）' } else { '约 566 MB 以上（未瘦身，实际更大）' }
        } else {
            if ($withSlim) { '约 540 MB（瘦身后，不含数据）' } else { '约 976 MB（未瘦身，不含数据）' }
        }
        $actTxt = if ($isFresh) { '部署' } else { '更新' }
        # 正文只留「标签：值」四行；模式说明与被份说明降到灰色小字，避免长括号把正文折乱
        $msgMain = '目标目录：' + $pkgRoot + "`r`n" +
                   '目标版本：' + $verTxt + "`r`n" +
                   '存储模式：' + $modeLabel + "`r`n" +
                   '预计占用：' + $sizeTxt + "`r`n"
        if ($withSlim) { $msgMain += "`r`n完成后会自动瘦身（删语言包等可再下的文件）。" + "`r`n" }
        $msgMain += "`r`n现在开始下载并" + $actTxt + "吗？"
        # 第一次部署**不留灰字区**（2026-12-03 用户定）：二合一/三合一都会改写系统 WebView2 的指向、有风险，
        # 不在"部署"这个流程里主动引导；想省空间的高阶用户自己会去点「存储模式 · 切换」。
    $modeHint = if ($ForceInbox) { '本次会把便携版与系统自带组件锁定为同一版本，并建成三合一。' }
                elseif ($isFresh) { '' }
                else { '沿用当前存储模式；要换档请点主界面「存储模式 · 切换」' }
        if ($noteBk) { $modeHint = if ($modeHint) { $modeHint + "`r`n" + $noteBk } else { $noteBk } }
        if (-not (Show-DialogAsk ('在此目录' + $actTxt + '便携 Edge？') $msgMain ('开始' + $actTxt) '取消' -MutedText $modeHint)) {
            Write-Log ('已取消' + $actTxt)
            return
        }
        Write-Log ($actTxt + '确认：' + $pkgRoot + ' / ' + $verTxt + ' / ' + $modeLabel)

        if ($storageMode -eq 'inbox') {
            # ── 待办 #10：本地已经是 inbox 版本时，别再去下载同版本重装一遍 ──
            # 判据全部走磁盘实测（Get-EdgeStorageMode），不看 storage-mode.json（多包并存会串味）。
            # 放在取包之前：取包之后才判就只能省下载，放这里连翻页请求都省了。
            if ($inboxVer -and $local -eq $inboxVer) {
                $curModeNow = Get-EdgeStorageMode -EdgeDir $edgeRoot
                if ($curModeNow -eq 'inbox') {
                    $integNow = Test-EdgeInboxIntegrity -EdgeDir $edgeRoot
                    if ($integNow.ok) {
                        Write-Log ('已是同版本三合一（' + $inboxVer + '）且链接完好，无需重装，已跳过下载') 'ok'
                        return
                    }
                    [void](Invoke-InboxAlignNoDownload $local ('三合一链接已失效（' + $integNow.reason + '），原地重建，不下载'))
                    return
                }
                [void](Invoke-InboxAlignNoDownload $local ('便携版已是 ' + $local + '（与系统组件同版本），原地建链，不下载'))
                return
            }
            # 目标版本必须锁定为 inbox 版本：用最新 Stable 会被下面的版本护栏拦下，三合一永远进不去
            # 弹窗前若已取过同一版本，直接复用（避免重复打 API）
            $pkg = if ($pkg0 -and $pkg0.ok -and $pkg0.version -eq $inboxVer) { $pkg0 } else { Resolve-EdgePackageByVersion -Version $inboxVer }
            if (-not $pkg.ok) {
                # 不能静默回落成 linked：跨卷时硬链接必失败；同卷也会把用户想要的旧版换成最新 Stable，
                # 装完版本更高反而永远回不到三合一。直接中止，让用户自己决定。
                Write-Log ('三合一取包失败（' + $pkg.reason + '）；本次更新已中止') 'err'
                if (-not $RunOnce) {
                    [void](Show-DialogAsk '三合一取包失败' ("无法获取与系统组件同版本（" + $inboxVer + "）的上游包：`r`n`r`n" + $pkg.reason + "`r`n`r`n本次更新已中止，便携 Edge 与系统 WebView2 均未改动。可改选「二合一」或「独立」后重试，或检查网络后重试三合一。") '知道了' '')
                }
                return
            } else {
                Write-Log ('已选择三合一：本次部署 ' + $inboxVer + '（与系统组件同版本）')
                $target = [pscustomobject]@{ version = $inboxVer; download_url = $pkg.url }
            }
        }
        Write-Log ('存储模式：' + $storageMode)
    }
    # 兜底：-ForceInbox 且 inbox 不可用时会跳过取包，$target 可能仍是 $null
    if (-not $target -or -not $target.download_url) {
        Write-Log '缺少目标安装包信息，请先点「检查更新」后再试' 'err'
        return
    }
    Set-Busy $true '更新中…'
    $temp = Join-Path $env:TEMP ('edge-update-' + (Get-Date).ToString('HHmmss'))
    $script:dlLast = $null   # F7：本次更新开始时清空上次的下载现场（失败时才有意义）
    try {
        if (-not $dry) {
            if (-not (Close-Edge)) { throw 'Edge 没能完全关闭，已中止（避免覆盖正在运行的文件）' }
        }
        if (-not (Test-Path $temp)) { New-Item -ItemType Directory -Path $temp -Force | Out-Null }
        $zip = Join-Path $temp 'update.zip'
        $part = $zip + '.part'
        Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        # 下载源：按实测速度排序（GitHub 直连在国内会直接卡住，放最后兜底）
        $dl = $target.download_url
        if ($dl -match '^https?://') {
            $mirrors = @(
                ('https://gh-proxy.org/' + $dl),
                ('https://ghfast.top/' + $dl),
                ('https://gh-proxy.com/' + $dl),
                ('https://ghproxy.net/' + $dl),
                ('https://gh.llkk.cc/' + $dl),
                $dl
            )
        } else { $mirrors = @($dl) }   # 本地演练文件不套加速前缀
        # 日志只打一行汇总（2026-12-03）：原来 foreach 一次刷 6 条完整长 URL，把日志区撑得很长且难读。
        # 完整地址降到 -Det 明细（只进磁盘日志，不上界面）；全部失败时下面下载循环会把整串列出来定位。
        if ($mirrors.Count -gt 1) {
            $mDomains = @($mirrors | ForEach-Object { try { ([uri]$_).Host } catch { '直连' } } | Select-Object -Unique)
            Write-Log ('候选下载源 ' + $mirrors.Count + ' 个：' + ($mDomains -join ' / '))
            foreach ($u in $mirrors) { Write-Log ('  · ' + $u) -Det }
        } else {
            Write-Log ('下载源：' + $mirrors[0])
        }

        # 下载丢到后台 Runspace：UI 线程只轮询进度文件，窗口任何时候都能关
        $progFile = Join-Path $temp 'progress.json'
        Remove-Item -LiteralPath $progFile -Force -ErrorAction SilentlyContinue
        $script:dlPs = [powershell]::Create()
        [void]$script:dlPs.AddScript($script:downloadScript).AddArgument([string[]]$mirrors).AddArgument($part).AddArgument($zip).AddArgument($progFile)
        $dlHandle = $script:dlPs.BeginInvoke()
        $lblHint.Text = '下载中…'
        $lastPaint = 0
        while (-not $dlHandle.IsCompleted) {
            # BeginStop（异步）：同步 Stop() 会阻塞在 stream.Read 的 IO 上（最多 15 秒）
            if ($script:closeRequested) { try { [void]$script:dlPs.BeginStop($null, $null) } catch { }; throw '已取消下载' }
            Start-Sleep -Milliseconds 150
            [System.Windows.Forms.Application]::DoEvents()
            $now = [Environment]::TickCount
            if (($now - $lastPaint) -ge 400) {
                $lastPaint = $now
                try {
                    $po = [System.IO.File]::ReadAllText($progFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            $script:dlLast = $po   # F7：取消/失败时把源与已收字节带进日志
                    if ($po.phase -eq 'speedtest') {
                        $lblHint.Text = if ($po.msg -like '测速完成*') { '测速完成，准备下载' } else { '测速中…（给各源各拉 1MB 比速度）' }
                    } else {
                        $recv = [double]$po.recv / 1MB
                        $total = [double]$po.total / 1MB
                        if ($total -gt 0) {
                            $pct = [int]($recv * 100 / $total)
                            $spd = if ($po.spd) { [double]$po.spd } else { [double]0 }
                            $lblHint.Text = ('下载中 {0}%  {1} MB/s' -f $pct, $spd)
                        } else {
                            $lblHint.Text = ('下载中 {0:N1} MB' -f $recv)
                        }
                    }
                } catch { }
            }
        }
        if ($script:closeRequested) { throw '已取消下载' }   # 关窗时后台被 BeginStop，别报成"所有源失败"
        try {
            $dlOut = $script:dlPs.EndInvoke($dlHandle)
            $dlText = (@($dlOut) | Where-Object { $_ -is [string] } | Select-Object -Last 1)
        } catch {
            $dlText = (@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Compress)
        } finally {
            if ($script:dlPs) { try { $script:dlPs.Dispose() } catch { } }
            $script:dlPs = $null   # 统一置空：防二次释放，也让 FormClosing 的判空可靠
        }
        $dlRes = $null
        try { $dlRes = $dlText | ConvertFrom-Json } catch { }
        if (-not $dlRes -or -not $dlRes.ok) {
            $why = if ($dlRes) { $dlRes.error } else { '未知错误' }
            Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
            throw ('所有下载源都失败（' + $why + '）；GitHub 直连在国内常被拦，先开代理再试')
        }
        $sizeMb = [math]::Round((Get-Item -LiteralPath $zip).Length / 1MB, 1)
        if ($dlRes.speed) { Write-Log ('各源实测速度：' + $dlRes.speed) }
        $speedAllZero = $false
        if ($dlRes.speed) {
            $nums = @([regex]::Matches([string]$dlRes.speed, '(\d+(?:\.\d+)?)\s*MB/s') | ForEach-Object { [double]$_.Groups[1].Value })
            if ($nums.Count -gt 0 -and (@($nums) | Measure-Object -Maximum).Maximum -le 0) { $speedAllZero = $true }
        }
        $zeroNote = if ($speedAllZero) { '（各源测速全 0，按默认顺序取的源）' } else { '' }
        Write-Log ('下载完成：' + $sizeMb + ' MB（源 ' + $dlRes.src + '）' + $zeroNote + '；临时目录 ' + $temp + ' 结束时自动删除') 'ok'

        Write-Log '解压…'
        $ex = Join-Path $temp 'ex'
        if (-not (Test-Path -LiteralPath $ex)) { New-Item -ItemType Directory -Path $ex -Force | Out-Null }
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
        # 435 MB 压缩包解出 976 MB：同步跑会占住 UI 线程十几秒，Windows 直接标「未响应」（实测 11.1 秒）。
        # 跟下载一样丢到独立 runspace，UI 只 DoEvents，解压期间窗口仍可拖动/关闭。
        $exRs = [runspacefactory]::CreateRunspace(); $exRs.Open()
        $exPs = [powershell]::Create(); $exPs.Runspace = $exRs
        [void]$exPs.AddScript('[void][System.Reflection.Assembly]::LoadWithPartialName("System.IO.Compression.FileSystem"); [System.IO.Compression.ZipFile]::ExtractToDirectory($args[0], $args[1])').AddArgument($zip).AddArgument($ex)
        $exHandle = $exPs.BeginInvoke()
        $exT0 = Get-Date
        try {
            while (-not $exHandle.IsCompleted) {
                if ($script:closeRequested) { try { [void]$exPs.BeginStop($null, $null) } catch { }; throw '已取消解压' }
                Start-Sleep -Milliseconds 120
                try { [System.Windows.Forms.Application]::DoEvents() } catch { }
                $secNow = [int]((Get-Date) - $exT0).TotalSeconds
                try { $lblHint.Text = ('解压中… 已 ' + $secNow + ' 秒'); $form.Refresh() } catch { }
            }
            [void]$exPs.EndInvoke($exHandle)      # 内层抛的异常会在这里冒出来
        } catch {
            if ($script:closeRequested) { throw '已取消解压' }
            throw ('解压失败：' + $_.Exception.Message)
        } finally {
            try { $exPs.Dispose() } catch { }
            try { $exRs.Dispose() } catch { }
        }
        Remove-Item -LiteralPath $zip -Force
        $extracted = Get-ChildItem $ex -Recurse -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'Edge' } | Select-Object -First 1
        if (-not $extracted) { throw '压缩包里没找到 Edge 目录' }

        # ---- 预检（在删旧文件之前）：必需文件齐不齐 + 浏览器本体签名可信不可信 ----
        $pre = Test-EssentialSet $extracted.FullName
        if ($pre.Required.Count -gt 0) {
            throw ('新包缺少必需文件（' + ($pre.Required -join '、') + '），已中止更新；旧版未动')
        }
        $sigTarget = if ($pre.Ver) { Join-Path (Join-Path $extracted.FullName $pre.Ver) 'msedge.exe' } else { Join-Path $extracted.FullName 'msedge.exe' }
        if (-not (Test-Path -LiteralPath $sigTarget)) { $sigTarget = Join-Path $extracted.FullName 'msedge.exe' }
        $sigCheck = Test-MsSignature $sigTarget
        if (-not $sigCheck.Ok) {
            throw ('新包的 msedge.exe 签名不可信（' + $sigCheck.Why + '），已中止更新；旧版未动')
        }
        Write-Log ('预检通过：必需 ' + $script:essentialRequired.Count + ' 项齐全，msedge.exe 签名 ' + $sigCheck.Why + '（' + (Split-Path $sigTarget -Leaf) + '）') 'ok'
        # F9：上游包结构漂移（只在这里跑；本地瘦身目录不参与比对）
        $newSnap = $null
        try { $newSnap = Test-StructureDrift $extracted.FullName $pkgRoot } catch { Write-Log ('结构比对失败（不阻断）：' + $_.Exception.Message) 'warn' }
        # F8：上游包始终带 msedge_renderer.dll，而本地是用户手动删掉的 —— 每次更新提示一次（不在启动体检里反复吵）
        try {
            $rNew = if ($pre.Ver) { Join-Path (Join-Path $extracted.FullName $pre.Ver) 'msedge_renderer.dll' } else { Join-Path $extracted.FullName 'msedge_renderer.dll' }
            $rLoc = Join-Path (Resolve-ProgramDir $pkgRoot) 'msedge_renderer.dll'
            if ((Test-Path -LiteralPath $rNew) -and -not (Test-Path -LiteralPath $rLoc)) {
                $rMb = [math]::Round((Get-Item -LiteralPath $rNew).Length / 1MB, 1)
                Write-Log ('新包带 msedge_renderer.dll（' + $rMb + ' MB）——你本地是删掉的；更新完成后记得点一次「一键瘦身」再删掉它') 'warn'
            }
        } catch { }
        if ($pre.Feature.Count -gt 0) { Write-Log ('新包功能件缺 ' + $pre.Feature.Count + ' 项（不阻断）：' + ($pre.Feature -join '、')) 'warn' }
        if ($dry) {
            $dfiles = @(Get-ChildItem -LiteralPath $extracted.FullName -Recurse -File -ErrorAction SilentlyContinue)
            $dmb = [math]::Round((($dfiles | Measure-Object Length -Sum).Sum / 1MB), 2)
            Write-Log ('[演练] 压缩包内 Edge 目录：' + $dfiles.Count + ' 个文件 / ' + $dmb + ' MB；未删除、未覆盖任何东西') 'ok'
            if ($withSlim) {
                Write-Log '[演练] 顺带验证「更新后自动瘦身」段：现在跑一键瘦身 + 关组件更新（幂等）' 'warn'
                $rs = Invoke-Ps $edgeTune @('-Action', 'SlimAll', '-Quiet', '-Root', $pkgRoot)
                foreach ($line in $rs.Output) {
                    $s4 = [string]$line
                    if (-not [string]::IsNullOrWhiteSpace($s4)) { Write-Log ($s4 -replace '^\s+', '') }
                }
                if ($rs.Code -eq 0) { Write-Log '[演练] 自动瘦身段执行成功' 'ok' } else { Write-Log ('[演练] 自动瘦身返回码 ' + $rs.Code) 'warn' }
            }
            else { Write-Log '[演练] 本次不执行瘦身（「下载并更新」模式）' 'warn' }
            return
        }

        # 空间预检：暂存期间旧版与新文件会同时存在（≈旧版体积 + 新版体积）；复用 DriveInfo 避开 Get-PSDrive 卡顿
        $freeMB = Get-DriveFreeMB $pkgRoot
        if ($null -ne $freeMB -and $freeMB -lt 1536) {
            throw ('可用空间不足：所在盘剩 ' + [math]::Round($freeMB / 1024, 1) + ' GB，更新需要约 1.5 GB 用于暂存旧版')
        }

        # ── 更新前自动备份（D8）：此时 Edge 已关闭、安装包已预检通过、还没动旧版 ──
try {
    $script:updateBackupOk = $true
    $fpU = Get-DataFingerprint (Join-Path $pkgRoot 'Data')
    $lastU = Get-LastBackupStamp
    $needBackup = $true
    if (-not (Test-Path -LiteralPath (Join-Path $pkgRoot 'Data'))) {
        # 全新目录还没有 Data\：没有用户数据可备份，别走"更新前备份失败"的红框（2026-12-01 评审抓到的真 Bug）
        Write-Log '更新前备份：还没有 Data\（首次部署，无用户数据可备份），跳过'
        $needBackup = $false
    } elseif ($fpU -and $lastU -and $lastU.fp -eq $fpU) {
        Write-Log '更新前备份：数据与上次备份一致，跳过（指纹相同）'
        $needBackup = $false
    } elseif ($lastU -and $lastU.time) {
        try {
            $ageH = ((Get-Date) - [datetime]::Parse($lastU.time)).TotalHours
            if ($ageH -lt 24) { Write-Log ('更新前备份：' + [math]::Round($ageH, 1) + ' 小时前刚备份过，跳过'); $needBackup = $false }
        } catch { }
    }
    if ($needBackup) {
        Write-Log '更新前自动备份：开始（沿用上次的方式与目录，不弹窗）…'
        $okB = Invoke-CleanAndBackup -Silent
        if (-not $okB) {
            $script:updateBackupOk = $false
            Write-Log '更新前自动备份失败' 'err'
        }
    }
} catch {
    $script:updateBackupOk = $false
    Write-Log ('更新前自动备份异常：' + $_.Exception.Message) 'err'
}
if (-not $script:updateBackupOk -and -not $dry -and -not $RunOnce) {
    $ansB = $(if (Show-DialogAsk '更新前备份失败' "更新前自动备份失败。`r`n`r`n是否跳过备份并继续更新 Edge？（更新不会改动用户数据，但本次将无新备份可回滚）" '跳过备份继续' '中止' -Danger -FocusCancel) { 'Yes' } else { 'No' })
    if ($ansB -ne 'Yes') { Write-Log '已取消更新（因为更新前备份失败）'; return }
    Write-Log '用户选择跳过备份继续更新' 'warn'
}

# 旧版先挪进 Edge\_old\（同盘改名，近 0 耗时）：新文件拷完 + 校验通过才删，
        # 拷到 358 MB 的 msedge.dll 中途被杀软锁 / 断电 / 空间不足时可以把 _old 挪回来，绝不变砖。
        $oldDir = Join-Path $edgeRoot '_old'
        if (Test-Path -LiteralPath $oldDir) { Remove-Item -LiteralPath $oldDir -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Path $oldDir -Force | Out-Null
        $staged = @()
        Write-Log '把旧版挪进 Edge\_old\（可回滚）…'
        foreach ($f in @('msedge.exe', 'msedge_proxy.exe', 'version.dll')) {
            $fp = Join-Path $edgeRoot $f
            if (Test-Path -LiteralPath $fp) {
                Move-Item -LiteralPath $fp -Destination (Join-Path $oldDir $f) -Force
                $staged += $f
            }
        }
        if ($local -ne '未安装') {
            $vd = Join-Path $edgeRoot $local
            if (Test-Path -LiteralPath $vd) { Move-Item -LiteralPath $vd -Destination (Join-Path $oldDir $local) -Force; $staged += $local }
        }
        Write-Log ('已暂存 ' + $staged.Count + ' 项；开始拷贝新文件…')

        try {
            Write-Log '覆盖新文件…'
            $base = $extracted.FullName
            # 逐条推进 + 定期 DoEvents：976 MB / 500 个文件，同步拷贝也会让窗口短暂"未响应"
            $allItems = @(Get-ChildItem -LiteralPath $base -Recurse -Force)
            $nItem = 0
            $lastPump = Get-Date
            foreach ($item in $allItems) {
                if ($script:closeRequested) { throw '用户关闭窗口，已取消覆盖' }
                $nItem++
                $rel = $item.FullName.Substring($base.Length + 1)
                $dest = Join-Path $edgeRoot $rel
                if ($item.PSIsContainer) {
                    if (-not (Test-Path -LiteralPath $dest)) { New-Item -ItemType Directory -Path $dest -Force | Out-Null }
                } else {
                    if (-not (($script:protectedOnUpdate -contains $item.Name) -and (Test-Path -LiteralPath $dest))) {
                        $dir = Split-Path $dest -Parent
                        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                        Copy-Item -LiteralPath $item.FullName -Destination $dest -Force
                    }
                }
                if ((($nItem % 20) -eq 0) -or (((Get-Date) - $lastPump).TotalMilliseconds -ge 250)) {
                    $lastPump = Get-Date
                    try {
                        $lblHint.Text = ('覆盖文件 {0}/{1} …' -f $nItem, $allItems.Count)
                        [System.Windows.Forms.Application]::DoEvents()
                    } catch { }
                }
            }
            # 包根 proxy：PWA/站点应用快捷方式指向它，而上游包根从不提供。必须在下面的复核之前补，
            # 否则复核会先报"功能件缺失"、紧接着又被补回来，日志自相矛盾。
            try {
                if (-not (Sync-RootProxy $edgeRoot)) {
                    $stagedProxy = Join-Path $oldDir 'msedge_proxy.exe'
                    if ((Test-Path -LiteralPath $stagedProxy) -and -not (Test-Path -LiteralPath (Join-Path $edgeRoot 'msedge_proxy.exe'))) {
                        Move-Item -LiteralPath $stagedProxy -Destination (Join-Path $edgeRoot 'msedge_proxy.exe') -Force
                        Write-Log '已把包根的 msedge_proxy.exe 补回（站点应用/PWA 快捷方式靠它启动）' 'ok'
                    }
                }
            } catch { Write-Log ('包根 proxy 补回失败（不影响更新）：' + $_.Exception.Message) 'warn' }
            # 拷完先复核必需文件，缺了同样回滚（不等到用户下次启动才发现）
            $mid = Test-EssentialSet $edgeRoot
            if ($mid.Required.Count -gt 0) { throw ('拷贝后仍缺必需文件：' + ($mid.Required -join '、')) }
        } catch {
            $why = $_.Exception.Message
            Write-Log ('拷贝失败，正在回滚：' + $why) 'warn'
            foreach ($f in @('msedge.exe', 'msedge_proxy.exe', 'version.dll')) { Remove-Item -LiteralPath (Join-Path $edgeRoot $f) -Force -ErrorAction SilentlyContinue }
            $nv = Resolve-VersionDir $edgeRoot -AllowIncomplete
            if ($nv) { Remove-Item -LiteralPath $nv -Recurse -Force -ErrorAction SilentlyContinue }
            foreach ($f in $staged) { Move-Item -LiteralPath (Join-Path $oldDir $f) -Destination (Join-Path $edgeRoot $f) -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $oldDir) { Remove-Item -LiteralPath $oldDir -Recurse -Force -ErrorAction SilentlyContinue }
            throw ('已回滚到旧版：' + $why)
        }
        Remove-Item -LiteralPath $oldDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Log '新文件已就位，旧版暂存已清除' 'ok'
        $new = Get-LocalVersion
        if ($new -eq $target.version) {
            Write-Log ('更新成功：' + $new) 'ok'
            # 补 AppContainer 目录权限：首次部署时 Edge\ 是新建目录，没有可继承的来源。
            # 不加这句，新装用户攒满 100 次启动后必然出现「窗口能开、所有页面全白」。
            # 幂等：已有就跳过（普通权限即可，目录 Owner 是当前用户）。
            if (Repair-EdgeAppContainerAcl $edgeRoot) {
                Write-Log '已确认 AppContainer 目录权限（renderer 强沙箱可正常工作）'
            } else {
                Write-Log '提示：AppContainer 目录权限未能自动补齐。若以后出现「能开但全白屏」，请以管理员身份运行：' 'warn'
                Write-Log ('  icacls "' + $edgeRoot + '" /grant "*S-1-15-2-1:(OI)(CI)(RX)" "*S-1-15-2-2:(OI)(CI)(RX)"') 'warn'
            }
            # ── 运行时 / 便携 Edge 的存储模式联动（必须在瘦身之前：瘦身会删掉 msedgewebview2.exe 与 zh-TW.pak）──
            # 这一步要写 Program Files、建链接、写注册表：非管理员时由子进程按需弹**一次** UAC
            # （v1.4.5 起不再要求"整个面板以管理员身份运行"，与「应用推荐策略」同一口径）。
            $storageOk = $false
            if ($storageMode -eq 'linked' -or $storageMode -eq 'inbox') {
                $optS = @{}
                if ($storageMode -eq 'inbox' -and -not $RunOnce) {
                    # 收尾选项先问，与建链合并进同一次提权；"先建后删"由子进程内部保证（建链失败不动旧版）
                    $co = Show-RuntimeCleanupDialog -KeepVersion $new -BeforeBuild
                    if ($co.Ok) {
                        $optS.CleanOld = [bool]$co.CleanOld
                        $optS.BlockUpdate = [bool]$co.BlockUpdate
                        $optS.BlockGlobal = [bool]$co.Global
                    }
                }
                try {
                    $sres = Invoke-StorageModeChild -Mode $storageMode -Opt $optS -KeepVersion $new
                    $storageOk = [bool]$sres.ok
                    if (-not $storageOk) {
                        Write-Log ('存储模式联动未完成（' + $sres.reason + '）；便携 Edge 已更新到 ' + $new + '，运行时可稍后在「存储模式」里重试') 'warn'
                    }
                } catch {
                    Write-Log ('存储模式联动异常（不影响已更新的便携 Edge）：' + $_.Exception.Message) 'warn'
                }
            } else {
                if ($isFresh) {
                    Write-Log '独立模式：便携包自带完整运行时，不与系统 WebView2 联动（部署完成后可在「存储模式」里切换）' 'ok'
                } else {
                    Write-Log '独立模式：不做联动（若原来已是链接/三合一，可用「存储模式」入口切回独立以复原真实副本）' 'warn'
                }
                $storageOk = $true
            }
            if ($withSlim) {
                Write-Log '更新完成，接着执行「一键瘦身 + 关闭组件更新」…'
                $rs = Invoke-Ps $edgeTune @('-Action', 'SlimAll', '-Quiet', '-Root', $pkgRoot)
                foreach ($line in $rs.Output) {
                    $s3 = [string]$line
                    if (-not [string]::IsNullOrWhiteSpace($s3)) { Write-Log ($s3 -replace '^\s+', '') }
                }
                if ($rs.Code -eq 0) { Write-Log '自动瘦身与组件更新关闭已完成' 'ok' }
                else { Write-Log ('自动瘦身返回码 ' + $rs.Code + '：请稍后手动点「一键瘦身」') 'warn' }
            }
            else { Write-Log '已只完成更新（未瘦身）。需要省空间请点「一键瘦身」，或用「更新并瘦身」。' 'warn' }
        }
        else {
            Write-Log ('更新可能不完整：期望 ' + $target.version + '，实际 ' + $new) 'warn'
            Write-Log '新包会把裁掉的组件带回来，请手动点一次「一键瘦身」' 'warn'
        }
        # ---- 更新后复核（不论版本号是否对上都要跑）----
        # 必需件缺了只红字报告、不回滚：文件已就位，回滚反而丢掉刚下的新包；功能件只黄字。
        $post = Test-EssentialSet $edgeRoot
        if ($post.Required.Count -gt 0) {
            Write-Log ('关键文件缺失（必需）：' + ($post.Required -join '、') + ' —— 程序可能起不来') 'err'
        } else {
            Write-Log ('关键文件复核：必需 ' + $script:essentialRequired.Count + ' 项齐全') 'ok'
        }
        # 策略存在性判定（A 方案）：只认策略键是否存在（Test-Path），存在一律不动，完全不存在才询问是否应用
        if (Test-Path $script:policyKey) {
            $curPolCnt = 0
            try { $curPolCnt = (Get-Item $script:policyKey).ValueCount } catch { }
            Write-Log ('本地已有策略键（主键 ' + $curPolCnt + ' 条），保持不动')
        } elseif ($RunOnce) {
            Write-Log '本地暂无策略键（自测模式跳过弹窗询问）'
        } else {
            $ansPol = $(if (Show-DialogAsk '更新后应用策略' '更新完成。本地还没有推荐策略，现在应用吗？（会弹一次 UAC）' '应用' '暂不') { 'Yes' } else { 'No' })
            if ($ansPol -eq 'Yes') { Apply-RecommendedPolicies -SkipConfirm }
            else { Write-Log '稍后可点「应用推荐策略」手动应用' 'warn' }
        }
        # F9：覆盖成功后（含复核）才把新结构写回基线；中途回滚则保持旧基线
        if ($newSnap) { try { Save-PkgSnapshot $newSnap (Join-Path (Get-RuntimeCacheDir) 'last_pkg_snapshot.json') } catch { } }
        # 空包根就地安装成功后必须解除 R10 降级态，否则状态卡永远显示 — 、按钮永久锁死
        $script:noPackage = -not (Test-Path -LiteralPath (Join-Path $edgeRoot 'msedge.exe'))
        if ($post.Feature.Count -gt 0) {
            Write-Log ('功能件缺失（不影响启动，对应功能不可用）：' + ($post.Feature -join '、')) 'warn'
        }
        # ---- 上游换便携补丁了吗？只提醒，不阻断 ----
        # 三合一分支构造的 $target 只有 version/download_url，没有 chromeNext —— 必须按属性存在性判断
        $upNext = if ($target -and $target.PSObject.Properties['chromeNext'] -and $target.chromeNext) { ([string]$target.chromeNext).TrimStart('v', 'V') } else { '' }
        $vdll = Join-Path $edgeRoot 'version.dll'
        if ($upNext -and (Test-Path -LiteralPath $vdll)) {
            $locNext = ([string](Get-Item -LiteralPath $vdll).VersionInfo.FileVersion).Trim()
            if ($locNext -and $locNext -ne $upNext) {
                Write-Log ('上游便携补丁版本变了：本地 ' + $locNext + ' → 上游 ' + $upNext + '；首次启动后留意数据目录是否仍在 Data\') 'warn'
            }
        }
        $script:updateAvailable = $false
        Set-UpdateHighlight $false
    } catch {
$ctx = ''
        if ($script:dlLast) {
            $srcTxt = if ($script:dlLast.src) { [string]$script:dlLast.src } else { '未确定' }
            $recvMb = [math]::Round(([long]$script:dlLast.recv) / 1MB, 1)
            $totMb = if ([long]$script:dlLast.total -gt 0) { [string][math]::Round(([long]$script:dlLast.total) / 1MB, 1) + ' MB' } else { '未知' }
            $ctx = '（源 ' + $srcTxt + '；已收 ' + $recvMb + ' MB / 总量 ' + $totMb + '；阶段 ' + $script:dlLast.phase + '）'
        }
        Write-Log ('更新失败：' + $_.Exception.Message + $ctx) 'err'
    } finally {
        # 关窗路径：进程即将退出，同步 Dispose() 同样会阻塞在 Stopping 的 Runspace 上——
        # 只 BeginStop + 置空，不 Dispose；非关窗路径才正常释放
        if ($script:dlPs) {
            if ($script:closeRequested) { try { [void]$script:dlPs.BeginStop($null, $null) } catch { } }
            else { try { $script:dlPs.Dispose() } catch { } }
            $script:dlPs = $null
        }
        for ($k = 0; $k -lt 20; $k++) {
            if (-not (Test-Path -LiteralPath $temp)) { break }
            Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $temp) { Start-Sleep -Milliseconds 150 }
            if (-not $script:closeRequested) { [System.Windows.Forms.Application]::DoEvents() }
        }
        # 关窗重入守卫：窗体已销毁时操作控件/拉起后台任务会崩或留下孤儿 Runspace
        if (-not $script:closeRequested -and -not $form.IsDisposed) {
            Set-Busy $false
            Update-StatusAsync
        }
    }
}


# ---------------- 面板自更新（预设：复用国内镜像站 + SHA256 校验 + .old 回退） ----------------
function Set-PanelUpdateHighlight([bool]$hasNew) {
    if (-not $script:btnPanelUpdate) { return }
    if ($hasNew) {
        $script:btnPanelUpdate.BackColor = $clrGo
        $script:btnPanelUpdate.ForeColor = [System.Drawing.Color]::White
        $script:btnPanelUpdate.FlatAppearance.BorderColor = $clrGo
        $script:btnPanelUpdate.Text = '有新版本'   # 与「更新面板」同 4 字宽，1.25× 下绝不截断
    } else {
        $script:btnPanelUpdate.BackColor = $clrHeaderBtnBg
        $script:btnPanelUpdate.ForeColor = $clrOnDark
        $script:btnPanelUpdate.FlatAppearance.BorderColor = $clrHeaderBtnEdge
        $script:btnPanelUpdate.Text = '更新面板'
    }
}

try {
    foreach ($staleNm in @('edgepanel-apply-update.cmd', 'edgepanel-apply-update.ps1')) {
        $staleP = Join-Path $env:TEMP $staleNm
        if (Test-Path -LiteralPath $staleP) { Remove-Item -LiteralPath $staleP -Force -ErrorAction SilentlyContinue }
    }
} catch { Write-Log ('清理更新残留脚本失败（不影响使用）：' + $_.Exception.Message) 'warn' }



function Start-PanelUpdateProbe {
    # 启动后静默探测面板自身有没有新版：30 分钟本地缓存免重复联网；后台 runspace 用可中断异步请求，
    # 单源 2.5s、仅 2 源（去 ghfast.top）、总预算 <=8s；关窗时通过 $panelProbeCancel 立即 Abort。
    if ($script:panelProbeDone) { return }
    if ($script:closeRequested -or $form.IsDisposed) { return }
    if ([string]::IsNullOrWhiteSpace($script:panelUpdateRepo)) { return }
    if ($env:EP_NO_PANEL_PROBE -eq '1' -or $env:EP_NO_PROMPT -eq '1') { return }
    $script:panelProbeDone = $true
    # 30 分钟内已探测过：直接复用缓存，0 网络请求（手动点「更新面板」始终实时直查）
    $probeCachePath = Join-Path (Get-RuntimeCacheDir) 'panel-probe-cache.json'
    try {
        if (Test-Path -LiteralPath $probeCachePath) {
            $pc = Get-Content -LiteralPath $probeCachePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($pc -and $pc.time -and $pc.tag -and (((Get-Date) - [datetime]::Parse($pc.time)).TotalMinutes -lt 30)) {
                $curV = $null; $newV = $null
                $ct = ([string]$pc.tag).Trim().TrimStart('v', 'V')
                if ([version]::TryParse($script:panelVersion, [ref]$curV) -and [version]::TryParse($ct, [ref]$newV) -and ($newV -gt $curV)) {
                    Set-PanelUpdateHighlight $true
                    Write-Log ('静默探测（缓存）：面板有新版本 v' + $script:panelVersion + ' → v' + $ct) 'warn'
                }
                return
            }
        }
    } catch { }
    $repoSlug = $script:panelUpdateRepo.Trim('/')
    $page = 'https://github.com/' + $repoSlug + '/releases/latest'
    $api = 'https://api.github.com/repos/' + $repoSlug + '/releases/latest'
    $cancelBox = [hashtable]::Synchronized(@{ Stop = $false })
    $script:panelProbeCancel = $cancelBox
    $probe = @'
param([string]$Page, [string]$Api, $Cancel, [string]$CachePath)
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
$swAll = [Diagnostics.Stopwatch]::StartNew()
function Save-ProbeCache([string]$tv) {
    try {
        $tmp = $CachePath + '.tmp.' + $PID
        [ordered]@{ tag = $tv; time = (Get-Date).ToString('s') } | ConvertTo-Json -Compress | Set-Content -LiteralPath $tmp -Encoding UTF8
        [System.IO.File]::Copy($tmp, $CachePath, $true)
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    } catch { }
}
function Invoke-AbortableGet([string]$url, [bool]$noRedirect, [int]$msLimit) {
    if ($Cancel['Stop'] -or $swAll.ElapsedMilliseconds -ge 8000) { return $null }
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.UserAgent = 'EdgePanel-Probe'
    $req.AllowAutoRedirect = (-not $noRedirect)
    $req.Timeout = $msLimit
    $req.ReadWriteTimeout = $msLimit
    $ar = $req.BeginGetResponse($null, $null)
    $wh = $ar.AsyncWaitHandle
    $swOne = [Diagnostics.Stopwatch]::StartNew()
    while (-not $ar.IsCompleted) {
        if ($Cancel['Stop'] -or $swOne.ElapsedMilliseconds -ge $msLimit -or $swAll.ElapsedMilliseconds -ge 8000) {
            try { $req.Abort() } catch { }
            try { [void]$wh.WaitOne(50) } catch { }
            try { $wh.Close() } catch { }
            return $null
        }
        [void]$wh.WaitOne(120)
    }
    try { return $req.EndGetResponse($ar) } catch { return $_.Exception.Response } finally { try { $wh.Close() } catch { } }
}
# ① 优先走 releases/latest 的 302（仅 2 源：直连 + gh-proxy.org，单源 2.5s，总预算 <=8s）
foreach ($u in @($Page, ('https://gh-proxy.org/' + $Page))) {
    if ($Cancel['Stop'] -or $swAll.ElapsedMilliseconds -ge 8000) { return 'ERR|' }
    try {
        $resp = Invoke-AbortableGet $u $true 2500
        if ($resp) {
            $loc = [string]$resp.Headers['Location']
            try { $resp.Close() } catch { }
            $m = [regex]::Match([string]$loc, '/tag/(v?[0-9][0-9A-Za-z\.\-_]*)$')
            if ($m.Success) {
                $tv = $m.Groups[1].Value
                Save-ProbeCache $tv
                return ('OK|' + $tv)
            }
        }
    } catch { }
}
# ② 重定向拿不到再退回 API（仅 2 源，受 8s 总预算约束）
foreach ($u in @($Api, ('https://gh-proxy.org/' + $Api))) {
    if ($Cancel['Stop'] -or $swAll.ElapsedMilliseconds -ge 8000) { return 'ERR|' }
    try {
        $resp = Invoke-AbortableGet $u $false 2500
        if ($resp) {
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $txt = $sr.ReadToEnd()
            $sr.Dispose(); $resp.Close()
            $o = $txt | ConvertFrom-Json
            if ($o.tag_name) {
                $tv = [string]$o.tag_name
                Save-ProbeCache $tv
                return ('OK|' + $tv)
            }
        }
    } catch { }
}
return ('ERR|')
'@
    try {
        $rs = [runspacefactory]::CreateRunspace()
        $rs.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript($probe).AddArgument($page).AddArgument($api).AddArgument($cancelBox).AddArgument($probeCachePath)
        $script:panelProbeRs = $rs
        $script:panelProbePs = $ps
        $script:panelProbeHandle = $ps.BeginInvoke()
    } catch {
        Write-Log ('面板更新静默探测未能启动：' + $_.Exception.Message) 'warn'
        try { if ($ps) { $ps.Dispose() } } catch { }
        try { if ($rs) { $rs.Dispose() } } catch { }
        $script:panelProbePs = $null; $script:panelProbeRs = $null; $script:panelProbeHandle = $null
        return
    }
    Write-Log '正在后台检查面板更新（不影响使用）…'
    $script:panelProbeTimer = New-Object System.Windows.Forms.Timer
    $script:panelProbeTimer.Interval = 500
    $script:panelProbeTimer.Add_Tick({
        if ($script:closeRequested -or $form.IsDisposed) {
            if ($script:panelProbeTimer) { try { $script:panelProbeTimer.Stop(); $script:panelProbeTimer.Dispose() } catch { }; $script:panelProbeTimer = $null }
            return
        }
        if (-not $script:panelProbeHandle -or -not $script:panelProbeHandle.IsCompleted) { return }
        try { $script:panelProbeTimer.Stop(); $script:panelProbeTimer.Dispose() } catch { }
        $script:panelProbeTimer = $null
        $raw = ''
        try { $raw = [string](@($script:panelProbePs.EndInvoke($script:panelProbeHandle)) | Where-Object { $_ } | Select-Object -Last 1) } catch { }
        try { $script:panelProbePs.Dispose() } catch { }
        try { $script:panelProbeRs.Dispose() } catch { }
        $script:panelProbePs = $null
        $script:panelProbeRs = $null
        $script:panelProbeHandle = $null
        if ($raw -notlike 'OK|*') { Write-Log '面板更新静默检查未取得版本信息（网络或限流），下次启动再试' 'warn'; return }
        $tagText = ([string]($raw.Substring(3))).Trim().TrimStart('v', 'V')
        $curV = $null; $newV = $null
        if (-not ([version]::TryParse($script:panelVersion, [ref]$curV) -and [version]::TryParse($tagText, [ref]$newV))) { return }
        if ($newV -le $curV) { return }
        Set-PanelUpdateHighlight $true
        Write-Log ('静默探测：面板有新版本 v' + $script:panelVersion + ' → v' + $tagText) 'warn'
        if ($script:isBusy) { return }
        if ($RunOnce) { return }
        # 启动期可能正有别的模态框（如权限补齐提示）：此时不叠上来，高亮标记已设，下次再提示
        if (-not $form.Enabled) { return }
        $ansP = $(if (Show-DialogAsk '面板有新版本' ("发现面板新版本：v" + $script:panelVersion + " → v" + $tagText + "`r`n`r`n是否立即下载并更新？会校验文件完整性，替换后自动重启。

选「暂不」的话，顶栏「更新面板」按钮会保持绿色，随时可以手动更新。") '现在更新' '暂不' -FocusCancel) { 'Yes' } else { 'No' })
        if ($ansP -eq 'Yes') { Invoke-PanelUpdate -SkipConfirm }
    })
    $script:panelProbeTimer.Start()
}

function Invoke-PanelUpdate([switch]$SkipConfirm) {
    if ([string]::IsNullOrWhiteSpace($script:panelUpdateRepo)) {
        Write-Log '面板更新源尚未配置：GitHub 仓库上线后，在 EdgePanel.ps1 顶部填入 $script:panelUpdateRepo = ''用户名/仓库名'' 即可启用镜像检查与更新。' 'warn'
        return
    }
    Set-Busy $true '检查面板更新…'
    $rs = $null; $ps = $null
    try {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
        $rawApi = 'https://api.github.com/repos/' + $script:panelUpdateRepo.Trim('/') + '/releases/latest'
        Write-Log ('正在检查面板更新：' + $script:panelUpdateRepo + ' …')
        $rel = $null
        $apiErr = ''
        # 与启动探测同口径：仅 2 源（直连 + gh-proxy.org，已淘汰 ghfast.top），单源 2.5s，UI 全程可响应
        foreach ($apiUrl in @($rawApi, ('https://gh-proxy.org/' + $rawApi))) {
            $apiText = Get-TextQuick $apiUrl 2500
            if (-not $apiText) { $apiErr = '超时或连接失败'; continue }
            try { $rel = $apiText | ConvertFrom-Json } catch { $rel = $null; $apiErr = '返回内容不是合法 JSON' }
            if ($rel -and $rel.tag_name) { break }
        }
        $rawTag = ''
        $tagVerText = ''
        $exeAsset = $null
        $shaAsset = $null
        if ($rel -and $rel.tag_name) {
            $rawTag = [string]$rel.tag_name
            $exeAsset = @($rel.assets | Where-Object { $_.name -like '*.exe' }) | Select-Object -First 1
            $shaAsset = @($rel.assets | Where-Object { $_.name -match '(?i)sha256' }) | Select-Object -First 1
        } else {
            # API 可能被匿名限流（60 次/小时）：改走 releases/latest 的 302，零配额
            $rawTag = Get-PanelLatestTagRedirect
            if (-not $rawTag) { throw ('无法连接 GitHub（API：' + $apiErr + '）') }
            Write-Log ('Release API 不可用（' + $apiErr + '），已改用 releases/latest 重定向取得版本：' + $rawTag) 'warn'
        }
        # 比较用去掉 v 的版本号；拼下载地址必须用**原始 tag**（我们的 Release tag 形如 v1.3.4）
        $tagVerText = ([string]$rawTag).TrimStart('v', 'V')
        $curV = $null; $newV = $null
        if (-not ([version]::TryParse($script:panelVersion, [ref]$curV) -and [version]::TryParse($tagVerText, [ref]$newV))) {
            $tagForLog = if ($rawTag) { $rawTag } else { '(空)' }
            Write-Log ('无法解析线上版本号：' + $tagForLog) 'warn'
            Set-PanelUpdateHighlight $false
            return
        }
        if ($newV -le $curV) {
            Set-PanelUpdateHighlight $false
            Write-Log ('面板已是最新版本（v' + $script:panelVersion + '）') 'ok'
            return
        }

        if (-not $exeAsset) {
            # 约定式地址：Release 附件名固定为 EdgePanel.exe / SHA256SUMS.txt
            $dlBase = 'https://github.com/' + $script:panelUpdateRepo.Trim('/') + '/releases/download/' + $(if ($rawTag) { $rawTag } else { $tagVerText })
            $panelLatestInfo = @{ Version = $tagVerText; ExeUrl = ($dlBase + '/EdgePanel.exe'); ShaUrl = ($dlBase + '/SHA256SUMS.txt'); Digest = '' }
        } else {
            $panelLatestInfo = @{ Version = $tagVerText; ExeUrl = [string]$exeAsset.browser_download_url; ShaUrl = $(if ($shaAsset) { [string]$shaAsset.browser_download_url } else { '' }); Digest = $(if ($exeAsset.digest) { [string]$exeAsset.digest } else { '' }) }
        }
        Set-PanelUpdateHighlight $true
        Write-Log ('发现面板新版本：v' + $script:panelVersion + ' → v' + $tagVerText) 'warn'
        if ($RunOnce) { return }
        if (-not $SkipConfirm) {
            $ans = $(if (Show-DialogAsk '面板有新版本' ("发现面板新版本：v" + $script:panelVersion + " → v" + $tagVerText + "`r`n`r`n将通过国内镜像下载新版 EXE，校验完整性后替换并重启。旧版会留一份，出问题可以换回去。现在更新吗？") '现在更新' '暂不') { 'Yes' } else { 'No' })
            if ($ans -ne 'Yes') { Write-Log '已取消面板更新'; return }
        }

        $dlUrl = $panelLatestInfo.ExeUrl
        $mirrors = @(
            ('https://gh-proxy.org/' + $dlUrl),
            ('https://gh-proxy.com/' + $dlUrl),
            ('https://ghproxy.net/' + $dlUrl),
            ('https://gh.llkk.cc/' + $dlUrl),
            $dlUrl
        )
        $tmpDir = Join-Path $env:TEMP ('edgepanel-selfupd-' + (Get-Date).ToString('HHmmss'))
        New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
        $newExe = Join-Path $tmpDir 'Edge面板.new.exe'
        $partExe = $newExe + '.part'
        $progFile = Join-Path $tmpDir 'progress.json'

        # 显式创建并绑定 Runspace（B9），避免换宿主时抛 No runspace available
        $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $rs.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript($script:downloadScript).AddArgument([string[]]$mirrors).AddArgument($partExe).AddArgument($newExe).AddArgument($progFile)
        $h = $ps.BeginInvoke()
        while (-not $h.IsCompleted) {
            if ($script:closeRequested) { try { [void]$ps.BeginStop($null, $null) } catch { }; throw '已取消下载' }
            Start-Sleep -Milliseconds 100
            [System.Windows.Forms.Application]::DoEvents()
        }
        $dlOut = ($ps.EndInvoke($h) | Where-Object { $_ -is [string] } | Select-Object -Last 1)
        $dlRes = $dlOut | ConvertFrom-Json
        if (-not $dlRes -or -not $dlRes.ok -or -not (Test-Path -LiteralPath $newExe)) { throw ('下载新版面板失败：' + $(if ($dlRes) { $dlRes.error } else { '未知错误' })) }

        # SHA256 强制校验：优先用 GitHub API asset.digest，其次拉 SHA256SUMS.txt；两者均不可得时中止替换（绝不静默降级）
        $expectSha = ''
        if ($panelLatestInfo.Digest) {
            $mDig = [regex]::Match($panelLatestInfo.Digest, '(?i)\b([0-9a-f]{64})\b')
            if ($mDig.Success) { $expectSha = $mDig.Groups[1].Value.ToLowerInvariant() }
        }
        if (-not $expectSha -and $panelLatestInfo.ShaUrl) {
            $shaText = ''
            # 原实现用 WebClient.DownloadString（无超时，UI 线程阻塞），改为同款可中断 GET + 2 源
            foreach ($su in @(('https://gh-proxy.org/' + $panelLatestInfo.ShaUrl), $panelLatestInfo.ShaUrl)) {
                $shaText = Get-TextQuick $su 2500
                if ($shaText) { break }
            }
            $mSha = [regex]::Match($shaText, '(?i)\b([0-9a-f]{64})\b')
            if ($mSha.Success) { $expectSha = $mSha.Groups[1].Value.ToLowerInvariant() }
        }
        if (-not $expectSha) { throw '未能获取新版 SHA256 校验值（已尝试 API digest 与 SHA256SUMS.txt），为安全起见已中止替换' }
        $shaObj = [System.Security.Cryptography.SHA256]::Create()
        $fs = [System.IO.File]::OpenRead($newExe)
        try { $gotSha = ([BitConverter]::ToString($shaObj.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() } finally { $fs.Dispose(); $shaObj.Dispose() }
        if ($gotSha -ne $expectSha) { throw 'SHA256 校验不通过，已中止替换' }
        Write-Log '新版面板 SHA256 校验通过' 'ok'

        # 替换"当前正在运行的这个 EXE"：宿主通过 EP_EXEPATH 传入真实路径（用户可能把文件改名成 EdgePanel.exe）
        $curExe = [string]$env:EP_EXEPATH
        if (-not $curExe -or -not (Test-Path -LiteralPath $curExe)) {
            $curExe = ''
            foreach ($nm in @('EdgePanel.exe', 'Edge面板.exe')) {
                $cand = Join-Path $exeDir $nm
                if (Test-Path -LiteralPath $cand) { $curExe = $cand; break }
            }
        }
        if (-not $curExe) { throw ('未找到当前面板 EXE（已查 EP_EXEPATH、EdgePanel.exe、Edge面板.exe）') }
        $failLog = Join-Path $exeDir 'update-failed.txt'
        # 用 PowerShell 助手脚本做替换（不再用 .cmd）：
        # ① .cmd 里的 `timeout /t 1 /nobreak` 在无控制台窗口下会卡住（实测整个替换挂死不退出）；
        # ② .cmd 还必须按 ANSI 写盘，中文文件名容易踩编码；
        # ③ 也顺手避开 `cmd /c move /y + del %~f0` 这套杀软最容易误报的组合。
        $helperPath = Join-Path $env:TEMP 'edgepanel-apply-update.ps1'
        $helperBody = @'
param([string]$CurExe, [string]$NewExe, [string]$TmpDir, [string]$FailLog)
Start-Sleep -Milliseconds 1200
$ok = $false
$lastErr = ''
$bakDone = $false
for ($i = 0; $i -lt 24; $i++) {
    try {
        # 备份只在第一轮做一次，之后不再碰它：老写法每轮「先删 .old 再重建」——
        # 一旦 $CurExe 在重试过程中被外部删掉／被独占，就会把唯一的备份也一起丢掉。
        if (-not $bakDone -and (Test-Path -LiteralPath $CurExe)) {
            $bakTmp = $CurExe + '.old.tmp'
            $bakDst = $CurExe + '.old'
            $srcLen = (Get-Item -LiteralPath $CurExe -ErrorAction Stop).Length
            Copy-Item -LiteralPath $CurExe -Destination $bakTmp -Force -ErrorAction Stop
            if ((Get-Item -LiteralPath $bakTmp -ErrorAction Stop).Length -ne $srcLen) {
                Remove-Item -LiteralPath $bakTmp -Force -ErrorAction SilentlyContinue
                throw '旧版备份文件大小校验不一致'
            }
            if (Test-Path -LiteralPath $bakDst) { Remove-Item -LiteralPath $bakDst -Force -ErrorAction SilentlyContinue }
            Move-Item -LiteralPath $bakTmp -Destination $bakDst -Force -ErrorAction Stop
            $bakDone = $true
        }
        Move-Item -LiteralPath $NewExe -Destination $CurExe -Force -ErrorAction Stop
        $ok = $true
        break
    } catch {
        $lastErr = $_.Exception.Message
        Start-Sleep -Milliseconds 500
    }
}
if ($ok) {
    try { if (Test-Path -LiteralPath $FailLog) { Remove-Item -LiteralPath $FailLog -Force -ErrorAction SilentlyContinue } } catch { }
    try { Start-Process -FilePath $CurExe } catch { }
    try { Remove-Item -LiteralPath $TmpDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
} else {
    # 失败自愈（面板此前已自己退出，不补这一步用户看到的就是"窗口消失、再也不出现"）：
    # ① 极端情况目标 EXE 已不在（被外部删掉/清掉）→ 从 .old 还原；
    # ② 无论哪种失败，都把旧面板重新拉起来；并置 EP_NO_PANEL_PROBE=1，避免拉起后又弹一次更新提示形成死循环。
    $restored = $false
    try {
        if (-not (Test-Path -LiteralPath $CurExe) -and (Test-Path -LiteralPath ($CurExe + '.old'))) {
            Copy-Item -LiteralPath ($CurExe + '.old') -Destination $CurExe -Force -ErrorAction Stop
            $restored = $true
        }
    } catch { }
    try {
        $msg = ('[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '] 替换失败（24 次重试均失败）：' + $lastErr +
                '；当前面板：' + $CurExe + $(if ($restored) { '（已从 .old 还原）' } else { '' }) +
                '；旧版备份：' + $CurExe + '.old；新版文件仍在：' + $NewExe)
        Set-Content -LiteralPath $FailLog -Value $msg -Encoding UTF8
    } catch { }
    try {
        if (Test-Path -LiteralPath $CurExe) {
            $env:EP_NO_PANEL_PROBE = '1'
            Start-Process -FilePath $CurExe
        }
    } catch { }
}
if ($PSCommandPath) { try { Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue } catch { } }
'@
        [System.IO.File]::WriteAllText($helperPath, $helperBody, (New-Object System.Text.UTF8Encoding($true)))
        Write-Log '新版面板已就绪，即将退出并自动重启更新…' 'ok'
        # 含路径的元素自己加引号：-ArgumentList 不会替你加。这条尤其致命——
        # 面板所在目录带空格（如 C:\Program Files\... 或把便携包放进带空格的文件夹）时参数整体错位，
        # Copy-Item 每次必失败、连 update-failed.txt 的路径也一起错位 ⇒ 更新静默失败且无任何提示。
        Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') `
            -ArgumentList @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $helperPath + '"'), ('"' + $curExe + '"'), ('"' + $newExe + '"'), ('"' + $tmpDir + '"'), ('"' + $failLog + '"')) `
            -WindowStyle Hidden | Out-Null
        $form.Close()

    } catch {
        Write-Log ('面板更新失败：' + $_.Exception.Message) 'err'
    } finally {
        if ($ps) { try { $ps.Dispose() } catch { } }
        if ($rs) { try { $rs.Close(); $rs.Dispose() } catch { } }
        if (-not $script:closeRequested -and -not $form.IsDisposed) { Set-Busy $false }
    }
}

# ---------------- 启动 ----------------
function Start-AutoClose([int]$ms, [string]$why = '') {
    # 自测模式用：到点自己关窗（$script: 作用域，避免闭包取不到变量）
    $script:autoClose = New-Object System.Windows.Forms.Timer
    $script:autoClose.Interval = $ms
    $script:autoClose.Add_Tick({
        $script:autoClose.Stop()
        $script:autoClose.Dispose()
        if ($why) { Write-Log $why }
        $form.Close()
    })
    $script:autoClose.Start()
}

$form.Add_Shown({
    try {
        # Edge 运行检测延后一拍：不在 Add_Shown（ShowDialog 首事件）里弹模态框——
        # 那样对话框关闭后事件处理器会被中止（实测），后续启动逻辑全不执行。
        $script:startupPromptTimer = New-Object System.Windows.Forms.Timer
        $script:startupPromptTimer.Interval = 300
        $script:startupPromptTimer.Add_Tick({
            $script:startupPromptTimer.Stop()
            if ($script:closeRequested -or $form.IsDisposed) { return }
            $script:startupPromptTimer.Dispose()
            if ($env:EP_NO_PROMPT -eq '1') { return }
            # 若面板未放在便携 Edge 目录内：自动扫描本机便携 Edge 并弹出统一选择窗（默认选中上次/首个已发现目录）
            if ($script:noPackage -and -not $env:EP_TEST_PKGROOT -and -not $RunOnce) {
                $lastSaved = Get-ValidLastSavedPkgRoot   # 包被搬走后记录已失效 → 静默清掉，不进提示 #1
                $safeHere = Test-SafeDeployDir $exeDir
                # 面板自己就在一个「可全新部署」的干净目录里（空目录 / 只有面板 EXE）→ 尊重「就地部署」的意图：
                # 用户把 EXE 拷进新文件夹，期望点「更新并瘦身」就装在这里，不该被上次的包根静默劫走
                # （2026-12-01 实测：EXE 放 D:\App\新建文件夹，面板启动后自动跳到 C:\App\Edge_Portable）。
                $deployHere = $safeHere.Ok -and ($exeDir.TrimEnd('\') -ine ([string]$lastSaved).TrimEnd('\'))
                if ($lastSaved -and (Test-PortableEdgeDir $lastSaved)) {
                    if ($deployHere) {
                        Write-Log ('检测到上次管理的便携包：' + $lastSaved + '；当前目录是干净的，按「就地部署」处理 —— 要回到那个包请点左上角「切换目录」')
                    } else {
                        Write-Log ('沿用上次的便携 Edge 目录：' + $lastSaved)
                        Switch-PackageRoot $lastSaved -CheckRunning
                        return
                    }
                } elseif (-not $deployHere) {
                    $found = @(Find-PortableEdgeDirs $lastSaved)
                    if ($found.Count -gt 0) {
                        $pick = Show-PkgPickerDialog $found $exeDir $lastSaved $safeHere.Ok
                        if ($pick -and $pick.Kind -eq 'existing' -and $pick.Path) {
                            Switch-PackageRoot $pick.Path -CheckRunning
                            return
                        }
                    }
                }
            }
            Prompt-IfEdgeRunning -LogOnly   # 启动只记日志，不打断（真正需要关时再问）
            # AppContainer 权限：静默补齐失败时强提醒（每次启动都提醒，直到修好）。
            # 放在 Prompt-IfEdgeRunning 之后，且本次启动已弹过框就跳过 —— 避免连着弹两个模态框。
            if (-not $script:startupModalShown -and $form.Enabled -and
                -not (Test-EdgeAppContainerAcl $edgeRoot) -and (Test-EdgeAclApplicable $edgeRoot)) {
                $aclMsg = ("Edge 用满约 100 次启动后会突然出问题：窗口能打开，但所有页面全白，连 edge://settings 都进不去。" + "`r`n`r`n" +
                           "根因是这个便携目录缺少 AppContainer 运行所需的两项权限。Edge 累积到一定启动次数后会启用更强沙箱，渲染进程读不到程序文件，于是一个页面都渲染不出来。" + "`r`n`r`n" +
                           "点「立即补齐」会请求一次管理员权限（UAC）自动修好；只需这一次，后续更新会永久继承，不会再问。" + "`r`n`r`n" +
                           "点「暂不」你可以继续使用面板（切目录 / 恢复备份都不受影响），但下次启动仍会提醒。")
                if (Show-DialogAsk '需要补齐 AppContainer 权限' $aclMsg '立即补齐' '暂不') {
                    try {
                        $stamp = ([guid]::NewGuid().ToString('N')).Substring(0, 12)
                        $aclHelper = Join-Path $env:TEMP ('edgepanel-aclfix-' + $stamp + '.ps1')
                        $aclCode = "param([string]`$Dir)`r`n`$null = & icacls.exe `$Dir /grant '*S-1-15-2-1:(OI)(CI)(RX)' '*S-1-15-2-2:(OI)(CI)(RX)' 2>&1`r`n"
                        [System.IO.File]::WriteAllText($aclHelper, $aclCode, (New-Object System.Text.UTF8Encoding($true)))
                        Write-Log '正在请求管理员权限（UAC）以补齐 AppContainer 目录权限…'
                        Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') `
                            -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $aclHelper + '"'),'-Dir',('"' + $edgeRoot + '"')) `
                            -Verb RunAs -WindowStyle Hidden -Wait | Out-Null
                        Remove-Item -LiteralPath $aclHelper -Force -ErrorAction SilentlyContinue
                        if (Test-EdgeAppContainerAcl $edgeRoot) {
                            Write-Log 'AppContainer 目录权限已补齐（后续更新会自动继承，不再提示）' 'ok'
                        } else {
                            Write-Log '补齐后复检仍未通过，请手动以管理员运行：' 'err'
                            Write-Log ('  icacls "' + $edgeRoot + '" /grant "*S-1-15-2-1:(OI)(CI)(RX)" "*S-1-15-2-2:(OI)(CI)(RX)"') 'err'
                        }
                    } catch {
                        Write-Log ('补齐失败（UAC 未确认？）：' + $_.Exception.Message) 'warn'
                    }
                } else {
                    Write-Log '已跳过 AppContainer 权限补齐：Edge 用满约 100 次启动后可能全白屏，建议尽快点「立即补齐」' 'warn'
                }
            }
        })
        $script:startupPromptTimer.Start()
        # 启动时先静默补齐 AppContainer 目录权限（幂等：已有就跳过，通常只多一次 Get-Acl）。
        # 覆盖「手动拷包 / 从别处迁移 / 旧版本升上来」这些没走面板部署的路径 ——
        # 缺这两个 SID 时，Edge 攒满 100 次启动后会启用强沙箱，renderer 读不到程序文件，
        # 表现为窗口能开但所有页面全白、设置页也进不去。
        # 95% 场景目录 Owner 就是当前用户，普通权限即可补上，不会弹任何框；
        # 补不上的情况交给 startupPromptTimer（300ms 后）弹窗，Add_Shown 里不能弹模态框。
        if (-not $RunOnce) { [void](Repair-EdgeAppContainerAcl $edgeRoot) }
        # 上次被强杀可能留下 edge-update-* 半成品，超过 30 分钟没动的一律清掉
        Get-ChildItem $env:TEMP -Directory -Filter 'edge-update-*' -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddMinutes(-30) } |
            ForEach-Object { Remove-Item $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
        # 打包 / 恢复被强杀会在包根留下这两类残留，同样超过 30 分钟的清掉（只认这两个前缀，不碰用户数据）
        foreach ($pat in @('Edge_Portable.tmp.*', '_restore_tmp_*')) {
            Get-ChildItem -LiteralPath $pkgRoot -Filter $pat -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -lt (Get-Date).AddMinutes(-30) } |
                ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
        }
        # 只有在手动指定了缩放（EP_UI_SCALE / EP_UI_BASE）时才打这行；默认恒等缩放不打扰日志
if ($env:EP_UI_SCALE -or $env:EP_UI_BASE) {
    Write-Log ('界面缩放（手动）：' + $script:dpiScale + '× → 窗口 ' + $form.ClientSize.Width + '×' + $form.ClientSize.Height + ' px')
}
Write-Log ('面板已启动；包根：' + $pkgRoot)
        Write-Log ('程序目录：' + $progDir)
        Write-Log ('策略键：' + $script:policyKey)
    if ($script:baselineLoadError) { Write-Log ('策略基线读取失败：' + $script:baselineLoadError + ' —— 漂移体检本次不可用') 'err' }
    try { Show-PolicyDrift } catch { }   # F3：启动时比对一次策略漂移（全对静默）
        if (-not (Test-Path -LiteralPath (Join-Path $pkgRoot 'Edge\msedge.exe'))) { Write-Log ('这个目录还没有 Edge 程序：点「部署并瘦身」就地装一套完整的便携包（会把 Edge\ 铺到 ' + $pkgRoot + '）') 'warn' }
        if ($RunOnce) {
            Update-Status
            $form.Refresh()
            $form.Opacity = 1
        } else {
            # 先用上次状态把界面填满（毫秒级），画完首帧再把 Opacity 置 1，彻底消除深色启动闪白
            $cacheFile = Get-StatusCachePath
            if (Test-Path -LiteralPath $cacheFile) {
                try { Apply-Status ([System.IO.File]::ReadAllText($cacheFile, [System.Text.Encoding]::UTF8)) -FromCache } catch { }
            }
            $form.Refresh()
            $form.Opacity = 1
            $script:pendingAutoCheck = $true
            Update-StatusAsync
            # 启动 6 秒后静默探测面板自身更新（避开启动时的状态刷新与 Edge 版本查询，不抢带宽）
            try {
                $script:panelProbeDelay = New-Object System.Windows.Forms.Timer
                $script:panelProbeDelay.Interval = 6000
                $script:panelProbeDelay.Add_Tick({
                    try { $script:panelProbeDelay.Stop(); $script:panelProbeDelay.Dispose() } catch { }
                    $script:panelProbeDelay = $null
                    # WM_TIMER 可能在 FormClosing 停表前已入队，关窗后不得再拉起探测
                    if ($script:closeRequested -or $form.IsDisposed) { return }
                    Start-PanelUpdateProbe
                })
                $script:panelProbeDelay.Start()
            } catch { }
        }
        if ($RunOnce) {
            Write-Log ('自测模式：' + $RunOnce)
            switch ($RunOnce) {
                'Clean'      { Invoke-Action 'Clean' }
                'SlimOnly'   { Invoke-Action 'SlimOnly' }
                'SlimAll'    { Invoke-Action 'SlimAll' }
                'IniOff'     { Invoke-Action 'IniOff' }
                'IniOn'      { Invoke-Action 'IniOn' }
                'CheckUpdate'{ Invoke-CheckSync }
                'CheckAsync' { Invoke-Check; Start-AutoClose 20000 '自测：异步检查超时，关闭' }
                'RefreshAsync' { Update-StatusAsync; Start-AutoClose 12000 '自测：异步刷新结束，关闭' }
                'ApplyRecommended' { Apply-RecommendedPolicies }
        'BackupPlain' { Invoke-CleanAndBackup $true }   # 自测：一次不加密的备份
        # 自测：加密备份（先写入固定测试密码，再强制备份）。用于回归验证 AES-256 与密码校验链路。
        'BackupEnc'   { try { Set-BackupPw 'EdgePanelTest123' } catch { }; Invoke-CleanAndBackup -Force }
        # 自测：zip 格式加密备份（ZipCrypto），验证 7za 的 zip 分支与文件名明文
        'BackupZip'   { try { Set-BackupPw 'EdgePanelTest123' } catch { }; $c = Get-BackupCfg; $c.fmt = 'zip'; Save-BackupCfg $c; Invoke-CleanAndBackup -Force }
        'BackupFull' { Invoke-CleanAndBackup -Force -Full }   # 自测：带本体完整包
        'BackupPanel' { Invoke-CleanAndBackup -Force -Panel }   # 自测：数据 + 面板
        'Restore' { Invoke-RestoreBackup -Auto }   # 自测：恢复最新备份（跳过选包与提问）
        'RestoreTwice' {
            # R6 自测：连续两轮恢复压测，检验连续操作下是否退化/卡顿
            for ($round = 1; $round -le 2; $round++) {
                $swR = [Diagnostics.Stopwatch]::StartNew()
                Write-Log ('[压测] 第 ' + $round + '/2 轮恢复开始…')
                Invoke-RestoreBackup -Auto
                Write-Log ('[压测] 第 ' + $round + '/2 轮结束，耗时 ' + [math]::Round($swR.Elapsed.TotalSeconds, 1) + ' 秒') 'ok'
            }
        }
        'DialogSmoke' {
            # 自测：构造备份弹窗 → 1.5 秒后自动关掉 → 记录构造结果（不点任何业务按钮）
            $t2 = New-Object System.Windows.Forms.Timer
            $t2.Interval = 1500
            $t2.Add_Tick({ $t2.Stop(); foreach ($f2 in @([System.Windows.Forms.Application]::OpenForms)) { try { $f2.Close() } catch { } } })
            $t2.Start()
            try {
                $r = Show-BackupDialog $false (Get-BackupCfg)
                Write-Log ('对话框冒烟：构造成功 Start=' + $r.Start + ' Keep=' + $r.Keep + ' Full=' + $r.Full) 'ok'
            } catch {
                Write-Log ('对话框冒烟失败：' + $_.Exception.Message) 'err'
            }
            Start-AutoClose 3000
        }
        'AlignNow' {
            # 自测/子进程用：对当前包根做一次三合一重新对齐（浏览器 + 运行时）
            $edA = Join-Path $pkgRoot 'Edge'
            $integA = Test-EdgeInboxIntegrity -EdgeDir $edA
            if ($integA.mode -ne 'inbox') { Write-Log '当前不是三合一模式，跳过对齐' 'warn' }
            else {
                $relA = Get-RuntimeRelList
                $reA = Invoke-EdgeInboxAlign -EdgeDir $edA
                if ($reA.ok) { Write-Log ('便携 Edge 已重新对齐：' + $reA.linked + ' 个文件') 'ok' }
                else { Write-Log ('便携 Edge 对齐失败（' + $reA.reason + '）') 'warn' }
                $riA = Invoke-RuntimeInboxAlign -Version $integA.deployedVersion -ProfileRel $relA
                if ($riA.ok) { Write-Log ('运行时已重新对齐：' + $riA.linked + ' 个文件') 'ok' }
                else { Write-Log ('运行时对齐失败（' + $riA.reason + '）') 'warn' }
            }
        }
        'EdgeUpdateRestore' {
            # 恢复被「防重装」挡住的 EdgeUpdate：**只删面板自己写的那两个政策值**，不动任务/服务、不整键删除
            $rb = Set-EdgeUpdateBlocked -Restore
            Write-Log ('恢复结果：移除政策值 ' + (@($rb.restored).Count) + ' 项' + $(if (@($rb.restored).Count) { '（' + (@($rb.restored) -join '、') + '）' } else { '' })) 'ok'
            if (-not $rb.ok) { Write-Log ('恢复失败：' + $rb.reason) 'err' }
        }
        'ModeState' {
            # 自测/排障用：把三档可用性 + 「更新将沿用哪个模式」打出来（不建 UI、不下载）。
            # v1.4.11 起更新不再弹三档框，所以这里报的是「磁盘实测继承 + unknown 兜底独立」的结果。
            $stMS = Get-StorageModeState -WithUpdate
    Write-Log ('模式状态：noPackage=' + [bool]$script:noPackage + ' Mode=' + $stMS.Mode +
        ' CanLinked=' + [bool]$stMS.CanLinked + ' CanInbox=' + [bool]$stMS.CanInbox +
        ' InboxNeedsUpdate=' + [bool]$stMS.InboxNeedsUpdate + ' InboxVer=' + $stMS.InboxVer + ' LocalVer=' + $stMS.LocalVer +
        ' 同卷=' + [bool]$stMS.SameVolume + ' UacNote=' + [bool]$stMS.UacNote) 'ok'
            $updMode = 'independent'
            if (-not $script:noPackage -and $pkgRoot) {
                $updMode = Get-EdgeStorageMode -EdgeDir (Join-Path $pkgRoot 'Edge')
                if ($updMode -notin @('independent', 'linked', 'inbox')) { $updMode = 'independent' }
            }
            Write-Log ('更新模式：' + $updMode + '（磁盘实测；空包根或 unknown 一律按独立）') 'ok'
            # 切换弹窗视角（不带 -WithUpdate）：vL<vI 时这里应给出 CanInbox=True + InboxNeedsUpdate=True，
            # 那是「允许选中该项、确认后精准下载 inbox 版本」的判据。回归据此断言，否则该分支无法验证。
            $stSw = Get-StorageModeState
            Write-Log ('切换弹窗判定：CanInbox=' + [bool]$stSw.CanInbox + ' InboxNeedsUpdate=' + [bool]$stSw.InboxNeedsUpdate +
                ' InboxWhy=' + $stSw.InboxWhy) 'ok'
        }
        'StorageMode' {
            # 调试用入口（生产路径走 StorageRaise 快速通道）。**失败必须让退出码非 0**：
            # v1.4.4 这里写成 [void](Invoke-StorageModeApply …) 把 $false 吞了 → 父进程以为建链成功，
            # 接着引导用户删掉唯一可用的旧运行时，等于把机器弄成没有 WebView2（2026-12-01 评审抓到的实锤）。
            $okSm = Invoke-StorageModeApply -Mode ([string]$env:EP_STORAGE_MODE)
            if (-not $okSm) { $script:runOnceFail = $true }
        }
        'StorageDialogSmoke' {
            # 自测：构造「切换存储模式」弹窗 → 自动关掉 → 记录构造结果（不点任何业务按钮）
            $holdMs = 1500
            if ($env:EP_SMOKE_HOLD) { try { $holdMs = [int]$env:EP_SMOKE_HOLD } catch { $holdMs = 1500 } }
            $t4 = New-Object System.Windows.Forms.Timer
            $t4.Interval = $holdMs
            $t4.Add_Tick({ $t4.Stop(); foreach ($f4 in @([System.Windows.Forms.Application]::OpenForms)) { try { $f4.Close() } catch { } } })
            $t4.Start()
            try {
                $r4 = Show-StorageModeDialog -AlwaysShow
                Write-Log ('存储模式弹窗冒烟：构造成功 Ok=' + $r4.Ok + ' Mode=' + $r4.Mode + ' 尺寸=' + [string]$r4.Size) 'ok'
            } catch {
                Write-Log ('存储模式弹窗冒烟失败：' + $_.Exception.Message) 'err'
            } finally { try { $t4.Stop(); $t4.Dispose() } catch { } }
            Start-AutoClose ($holdMs + 1500)
        }
        'CleanupDialogSmoke' {
            # 自测：构造「三合一收尾清理」弹窗 → 自动关掉 → 记录构造结果
            $holdMs2 = 1500
            if ($env:EP_SMOKE_HOLD) { try { $holdMs2 = [int]$env:EP_SMOKE_HOLD } catch { $holdMs2 = 1500 } }
            $t5 = New-Object System.Windows.Forms.Timer
            $t5.Interval = $holdMs2
            $t5.Add_Tick({ $t5.Stop(); foreach ($f5 in @([System.Windows.Forms.Application]::OpenForms)) { try { $f5.Close() } catch { } } })
            $t5.Start()
            try {
                $keepV = Get-LocalVersion
                if (-not $keepV) { $keepV = '0.0.0.0' }
                $r5 = Show-RuntimeCleanupDialog -KeepVersion $keepV -BeforeBuild:($env:EP_SMOKE_BEFORE -eq '1') -AlwaysShow
                Write-Log ('清理弹窗冒烟：构造成功 Ok=' + $r5.Ok + ' 旧目录=' + @($r5.OldDirs).Count + ' 旧体积=' + $r5.OldMB + ' MB 防重装=' + [bool]$r5.BlockUpdate + ' 强效=' + [bool]$r5.Global + ' 尺寸=' + [string]$r5.Size) 'ok'
            } catch {
                Write-Log ('清理弹窗冒烟失败：' + $_.Exception.Message) 'err'
            } finally { try { $t5.Stop(); $t5.Dispose() } catch { } }
            Start-AutoClose ($holdMs2 + 1500)
        }
                'HighlightTest' { Set-UpdateHighlight $true; Start-AutoClose 15000 }
                'UpdateDry'  { Invoke-UpdateNow }
                'UpdateDrySlim' { Invoke-UpdateNow $true }
                default      { Write-Log '自测模式：仅刷新状态' }
            }
            if ($RunOnce -notin @('CheckAsync', 'RefreshAsync', 'HighlightTest')) { $form.Close() }
        }
    } catch {
        $form.Opacity = 1
        Write-Log ('Add_Shown 异常：' + $_.Exception.ToString()) 'err'
    }
})

$form.ResumeLayout($false)

# ---------------- 提权/普通子进程快速通道（v1.4.5）----------------
# `Start-Process -Verb RunAs` 拉起的是本 EXE 自己，但子进程只做文件操作，不该再显示一整个窗体。
# 放在 ShowDialog 之前：所有函数都已定义完毕，也不会触发 Add_Shown 的状态采集。
if ($env:EP_ARGS -match '-RunOnce\s+StorageRaise') {
    $argFile = ''
    $stampArg = ''
    $mArg = [regex]::Match([string]$env:EP_ARGS, '-ArgFile\s+"([^"]+)"')
    if ($mArg.Success) { $argFile = $mArg.Groups[1].Value }
    $mStamp = [regex]::Match([string]$env:EP_ARGS, '-Stamp\s+([0-9A-Za-z]+)')
    if ($mStamp.Success) { $stampArg = $mStamp.Groups[1].Value }
    if (-not $argFile -and $stampArg) { $argFile = Join-Path $env:TEMP ('ep-req-' + $stampArg + '.json') }
    $rc = Invoke-StorageRaiseFromFile -ArgFile $argFile
    exit $rc
}

[void]$form.ShowDialog()

# -RunOnce 动作失败 → 进程以非 0 退出（父进程已改成以结果文件为准，这里只是让契约自洽）
if ($script:runOnceFail) { exit 1 }





