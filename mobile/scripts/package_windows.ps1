# Build Flutter Windows release and optionally package with Inno Setup.
# Run on Windows with Flutter in PATH.
# Output:
#   build\windows\x64\runner\Release\          — app folder
#   dist\qingya-windows-setup.exe              — installer (if ISCC available)

param(
  [string]$InnoScript = "$PSScriptRoot\qingya_windows.iss",
  [string]$OutDir = "$PSScriptRoot\..\..\dist\flutter",
  [string]$BundledBinary = ""
)

$ErrorActionPreference = "Stop"
Set-Location "$PSScriptRoot\.."

Write-Host "flutter pub get"
flutter pub get

# Impeller 在部分 Windows 显示器上文字更糊；runner 内也会默认关闭。
$env:FLUTTER_ENGINE_SWITCHES = "1"
$env:FLUTTER_ENGINE_SWITCH_1 = "enable-impeller=false"

Write-Host "flutter build windows --release"
flutter build windows --release

$releaseDir = "build\windows\x64\runner\Release"
if (-not (Test-Path $releaseDir)) {
  throw "Release dir not found: $releaseDir"
}

# 将单二进制后端 qingya.exe 放入 Release\bin\qingya.exe（避免与 GUI 主程序 Release\qingya.exe 同名冲突）
$binaryCandidates = @()
if ($BundledBinary -and $BundledBinary.Trim().Length -gt 0) {
  $binaryCandidates += $BundledBinary
}
$binaryCandidates += @(
  "$PSScriptRoot\..\..\dist\qingya-windows-amd64.exe",
  "$PSScriptRoot\..\..\backend\target\release\qingya.exe"
)
$stagedBin = $null
foreach ($cand in $binaryCandidates) {
  if (Test-Path $cand) {
    $binDir = Join-Path $releaseDir "bin"
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null
    $dest = Join-Path $binDir "qingya.exe"
    Copy-Item -Force $cand $dest
    $stagedBin = $dest
    Write-Host "Staged bundled backend binary: $cand -> $dest"
    break
  }
}
if ($null -eq $stagedBin) {
  Write-Warning "Bundled qingya.exe not found (checked dist\qingya-windows-amd64.exe and backend\target\release\qingya.exe); local/bundled monitor mode will require qingya.exe in bin\."
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$iscc = Get-Command iscc -ErrorAction SilentlyContinue
if ($null -eq $iscc) {
  $candidates = @(
    "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
    "${env:ProgramFiles}\Inno Setup 6\ISCC.exe"
  )
  foreach ($c in $candidates) {
    if (Test-Path $c) { $iscc = @{ Source = $c }; break }
  }
}

if ($null -ne $iscc) {
  Write-Host "Packaging with Inno Setup: $($iscc.Source)"
  & $iscc.Source $InnoScript
  $setup = "build\windows\qingya-windows-setup.exe"
  if (Test-Path $setup) {
    Copy-Item -Force $setup "$OutDir\qingya-windows-setup.exe"
    Write-Host "Wrote $OutDir\qingya-windows-setup.exe"
  } else {
    Write-Warning "Inno finished but setup not at $setup"
  }
} else {
  Write-Warning "ISCC not found. Copying portable zip instead."
  $zip = "$OutDir\qingya-windows-portable.zip"
  if (Test-Path $zip) { Remove-Item $zip }
  Compress-Archive -Path "$releaseDir\*" -DestinationPath $zip
  Write-Host "Wrote $zip (install Inno Setup 6 to produce qingya-windows-setup.exe)"
}
