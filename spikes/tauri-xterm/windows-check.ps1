# Windows checks (criteria 6-8 in README.md). Run in PowerShell:
#   powershell -ExecutionPolicy Bypass -File .\windows-check.ps1 -Distro Ubuntu
# Needs: Rust (MSVC toolchain), Bun >= 1.3, WebView2 (ships with Windows 11), and tmux >= 3.3 inside the WSL distribution.
# Keep this file ASCII-only: Windows PowerShell 5 decodes a script without a BOM in the system code page.
param([string]$Distro = "Ubuntu")
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

Write-Host "== 0. tmux inside WSL"
wsl.exe -d $Distro --exec sh -lc "command -v tmux && tmux -V"
if ($LASTEXITCODE -ne 0) { throw "No tmux in distribution ${Distro}: wsl -d $Distro -- sudo apt install -y tmux" }

Write-Host "== 1. Build"
bun install
bun x tauri build --no-bundle   # Bun installed by winget only has the bun alias, not bunx

Write-Host "== 2. Automatic benchmark (criteria 6 and 7): a window opens for about a minute"
New-Item -ItemType Directory -Force bench-results | Out-Null
$out = "bench-results/windows-$(Get-Date -Format yyyyMMdd-HHmmss).json"
$env:IMUX_SPIKE_TARGET = "wsl:$Distro"
$env:IMUX_SPIKE_AUTOBENCH = "1"
$env:IMUX_SPIKE_OUT = $out
# IMUX_SPIKE_KILL_ON_EXIT stays unset: the server must outlive the app, the next step tests persistence.
$p = Start-Process -PassThru .\src-tauri\target\release\imux-spike.exe
if (-not $p.WaitForExit(300000)) { $p.Kill(); throw "The benchmark did not finish within 5 minutes" }
Get-Content $out
Remove-Item Env:IMUX_SPIKE_AUTOBENCH

Write-Host "== 3. Persistence (criterion 8): the app has exited; do not open any WSL terminal during this step"
foreach ($wait in 30, 300) {
  Start-Sleep -Seconds $wait
  Write-Host "-- Another $wait seconds passed. Running distributions (this command does not start one):"
  wsl.exe -l --running
  Write-Host "-- tmux sessions (no server running = persistence failed):"
  wsl.exe -d $Distro --exec tmux -L imux-tauri ls
}

Write-Host "== 4. Checks by hand (criterion 5 on Windows)"
Write-Host "Run .\src-tauri\target\release\imux-spike.exe again (first set `$env:IMUX_SPIKE_TARGET='wsl:$Distro') and look at each of these:"
Write-Host "  - Type Chinese with Microsoft Pinyin: does the candidate window follow the cursor, is the committed text right"
Write-Host "  - Two Chinese characters, an emoji and a check mark line up: printf '\344\270\255\346\226\207 \360\237\230\200 \342\234\223\n'"
Write-Host "  - Ctrl+C interrupts; Alt combinations reach the terminal (the prototype has no copy and paste keys, just note what happens)"
Write-Host "Clean up: wsl -d $Distro --exec tmux -L imux-tauri kill-server"
