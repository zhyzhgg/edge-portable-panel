@echo off
chcp 65001 >nul
cd /d "%~dp0"
echo ==================================================
echo   便携 Edge 面板 —— 一键编译
echo ==================================================
echo.
if not exist "tools\7za.exe" (
    echo [提示] 未检测到 tools\7za.exe（打包器，备份/恢复靠它）。
    echo 请下载 7-Zip Extra（https://www.7-zip.org/download.html 或
    echo https://github.com/ip7z/7zip/releases 的 7z*-extra.7z），
    echo 把包内 x86 的 7za.exe 放到本目录的 tools\ 后再运行。
    echo.
    pause
    exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0build.ps1"
if errorlevel 1 (
    echo.
    echo [失败] 编译未完成，请查看上方报错信息。
    pause
    exit /b 1
)
echo.
echo [成功] 已生成 Edge面板.exe，可直接复制到便携 Edge 根目录使用。
pause
