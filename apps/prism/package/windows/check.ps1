# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Checks the installer a person installs CYFR with, as that person, who is no
# administrator (as-person.ps1):
#   check.ps1 INSTALLER SIGNER VERSION ARCHITECTURE OLDER TRUSTS
#
# INSTALLER, the app, cyfr-dial and the uninstaller are signed by the certificate SIGNER
# names, which this Windows trusts, and timestamped, or none is signed where
# SIGNER is nobody. The app trusts the key in the file TRUSTS for its updates
# (scripts/release/app.py). CYFR installs, opens,
# opens by a link of its own, and is removed; over OLDER, an installer of an
# older version, it updates and keeps what the app wrote, and OLDER does not
# go over it. Each time a cyfr-dial runs meanwhile that no app ends. This
# script reads files of the app meanwhile, and nothing may end it for that: it is
# waited for, and while it does not let go, nothing is changed. Nothing of it is anybody else's, and what is left behind after
# each removal is listed: it is what was to be left and no more.
#
# Exit 0, or 1 when any of it is not so.
param(
  [Parameter(Mandatory)][string]$Installer,
  [Parameter(Mandatory)][string]$Signer,
  [Parameter(Mandatory)][string]$Version,
  [Parameter(Mandatory)][ValidateSet("X64", "Arm64")][string]$Architecture,
  [Parameter(Mandatory)][string]$Older,
  [Parameter(Mandatory)][string]$Trusts
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
trap { "refused: $_"; exit 1 }

# The environment is that of whoever made this person's session.
$local = [Environment]::GetFolderPath("LocalApplicationData")
$roaming = [Environment]::GetFolderPath("ApplicationData")
$env:USERPROFILE = [Environment]::GetFolderPath("UserProfile")
$env:LOCALAPPDATA = $local
$env:APPDATA = $roaming
$env:TEMP = $env:TMP = (New-Item -ItemType Directory -Force (Join-Path $local "Temp")).FullName

$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if ($me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw "this is run by an administrator" }

$folder = Join-Path $local "CYFR"
$app = Join-Path $folder "prism.exe"
$dial = Join-Path $folder "cyfr-dial.exe"
$uninstaller = Join-Path $folder "uninstall.exe"
$data = Join-Path $local "run.cyfr.app"
# As the app has its key and its homes there.
$written = Join-Path $data "written"
$entry = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\CYFR"
$scheme = "HKCU:\Software\Classes\run.cyfr.app"
$shortcuts = @("Programs", "DesktopDirectory" | ForEach-Object { Join-Path ([Environment]::GetFolderPath($_)) "CYFR.lnk" })

function Signed($file) {
  $signature = Get-AuthenticodeSignature -LiteralPath $file
  if ($Signer -eq "nobody") {
    if ($signature.Status -ne "NotSigned") { throw "$file is signed, and was to be by nobody" }
    return
  }
  if ($signature.Status -ne "Valid") { throw "$file is not signed: $($signature.StatusMessage)" }
  if ($signature.SignerCertificate.Subject -ne $Signer) { throw "$file is signed by $($signature.SignerCertificate.Subject)" }
  if (-not $signature.TimeStamperCertificate) { throw "$file has no timestamp" }
}

function Until($what, $seconds, [scriptblock]$so) {
  $end = [DateTime]::UtcNow.AddSeconds($seconds)
  while (-not (& $so)) {
    if ([DateTime]::UtcNow -gt $end) { throw "$what, not within $seconds s" }
    Start-Sleep -Milliseconds 200
  }
}

function Run($file, $arguments, [scriptblock]$meanwhile) {
  $run = Start-Process $file -ArgumentList $arguments -PassThru
  if ($meanwhile) { & $meanwhile $run }
  if (-not $run.WaitForExit(180000)) { $run.Kill($true); throw "$(Split-Path -Leaf $file) $arguments did not end" }
  $run.ExitCode
}

# There is a window, and WebView2 has a page in it.
function Shown {
  @(Get-Process prism -ErrorAction Ignore | Where-Object MainWindowHandle -NE 0).Count -eq 1 -and
    @(Get-CimInstance Win32_Process -Filter "Name = 'msedgewebview2.exe'" | Where-Object CommandLine -Like "*--type=renderer*").Count
}

# The app is there, for this person alone, of the version it says.
function Installed($version) {
  $there = @(Get-ChildItem -LiteralPath $folder -Force | ForEach-Object Name | Sort-Object)
  if (($there -join " ") -ne "cyfr-dial.exe licences.txt prism.exe uninstall.exe") { throw "installed was: $there" }
  $says = (Get-ItemProperty $entry).DisplayVersion
  if ($says -ne $version) { throw "installed is $says, not $version" }
  foreach ($one in $shortcuts) {
    if (-not (Test-Path -LiteralPath $one)) { throw "there is no $one" }
    $item = (New-Object -ComObject Shell.Application).NameSpace((Split-Path $one)).ParseName((Split-Path -Leaf $one))
    $leads = "$($item.GetLink.Path) as $($item.ExtendedProperty("System.AppUserModel.ID"))"
    if ($leads -ne "$app as run.cyfr.app") { throw "$one leads to $leads" }
  }
  foreach ($one in $entry, $scheme) {
    $everybody = $one.Replace("HKCU:", "HKLM:")
    if (Test-Path $everybody) { throw "$everybody is everybody's" }
  }
}

# A cyfr-dial that waits for the line an app says, and the same told one that
# leads nowhere.
function Dials {
  $start = [Diagnostics.ProcessStartInfo]::new($dial)
  $start.UseShellExecute = $false
  $start.CreateNoWindow = $true
  $start.RedirectStandardInput = $start.RedirectStandardOutput = $true
  $running = [Diagnostics.Process]::Start($start)
  Start-Sleep -Seconds 1
  if ($running.HasExited) { throw "cyfr-dial ended by itself, with $($running.ExitCode)" }
  $running
}
function Refuses {
  $running = Dials
  $running.StandardInput.WriteLine("{}")
  $says = $running.StandardOutput.ReadLine()
  if (-not $running.WaitForExit(10000)) { $running.Kill(); throw "cyfr-dial did not end" }
  if ("$($running.ExitCode) $says" -ne '2 {"refused":"link"}') { throw "cyfr-dial ends with $($running.ExitCode) and says: $says" }
}
function Ended($running) {
  if (-not $running.WaitForExit(1000)) { $running.Kill(); throw "a cyfr-dial of before still runs" }
}

# This very program reads a file, and lets nobody take it away.
function Reads($file) { [IO.File]::Open($file, "Open", "Read", "Read") }

# It shows a page, stays for ten seconds, and ends when its window is closed.
function Opens($file, $arguments) {
  if ($arguments) { Start-Process $file -ArgumentList $arguments } else { Start-Process $file }
  Until "no page was shown" 60 { Shown }
  Start-Sleep -Seconds 10
  $open = @(Get-Process prism -ErrorAction Ignore)
  if ($open.Count -ne 1) { throw "the app ended as it opened" }
  $line = (Get-CimInstance Win32_Process -Filter "Name = 'prism.exe'").CommandLine
  $open[0].CloseMainWindow() | Out-Null
  Until "the app did not end as its window was closed" 30 { -not (Get-Process prism -ErrorAction Ignore) }
  $line
}

# Everything of CYFR's that this person's folders and registry hold.
function Left {
  $files = Get-ChildItem -LiteralPath $env:USERPROFILE -Recurse -Force -ErrorAction Ignore |
    Where-Object { $_.FullName.Substring($env:USERPROFILE.Length) -match "cyfr|prism|WebView|\\Temp\\~?ns" } |
    ForEach-Object FullName
  $keys = foreach ($word in "cyfr", "prism.exe") {
    $key = ""
    foreach ($line in reg query HKCU /s /f $word) {
      if ($line -match "^HKEY_") { $key = $line; $line } elseif ($line -match "^\s+(.+?)\s{4}REG_") { "$key : $($Matches[1])" }
    }
  }
  @($files) + @($keys) | Where-Object { $_ } | Sort-Object -Unique
}

# What no removal takes: the copy of itself the uninstaller goes on as, which
# cannot remove itself, and what Windows notes of any program that ran and of
# any scheme that was opened. On Arm it runs the installer by emulation, and
# the plugins that unpacked stay.
$always = "\\AppData\\Local\\Temp\\~nsu\d*\.tmp(\\Un\.exe)?$|\\Windows\\Shell\\MuiCache( : |$)|\\CurrentVersion\\ApplicationAssociationToasts( : |$)"
if ($Architecture -eq "Arm64") { $always += "|\\AppData\\Local\\Temp\\ns\w+\.tmp(\\(System|nsis_tauri_utils)\.dll)?$" }

# Something else has the shortcuts open, as Windows has files it takes note of,
# and lets others do with the first and with the second what it says.
function Held($first, $second) {
  [IO.File]::Open($shortcuts[0], "OpenOrCreate", "Read", $first)
  [IO.File]::Open($shortcuts[1], "OpenOrCreate", "Read", $second)
}

function Removed($arguments, $kept) {
  $held = Held "None" "ReadWrite"
  $reads = $app, $dial | ForEach-Object { Reads $_ }
  Run $uninstaller $arguments | Out-Null
  # It waits for whoever reads them, and takes nothing before.
  Start-Sleep -Seconds 5
  foreach ($file in $app, $dial, $uninstaller, $entry) { if (-not (Test-Path $file)) { throw "$file was removed while the app was read" } }
  $reads | ForEach-Object Dispose
  Until "the app was not removed" 60 { -not (Test-Path $entry) -and -not (Test-Path -LiteralPath $folder) }
  $held | ForEach-Object Dispose
  # It goes on as a copy of itself by this name.
  Until "the uninstaller did not end" 60 { -not (Get-Process Un -ErrorAction Ignore) }
  $left = Left
  "left behind after ${arguments}:"
  $left | ForEach-Object { "  $_" }
  $more = @($left | Where-Object { $_ -notmatch $always -and -not ($kept -and $_ -in $data, $written) })
  if ($more) { throw "more is left than was to be: $($more -join '; ')" }
  if ((Test-Path -LiteralPath $written) -ne $kept) { throw "$written is there: $(-not $kept)" }
}

Signed $Installer
$before = Left
if ($before) { "before anything:"; $before | ForEach-Object { "  $_" } }

"installs on a computer without it, while its shortcuts cannot be written yet"
$held = Held "Read" "Read"
$code = Run $Installer "/S" {
  param($run)
  Until "nothing was installed" 60 { Test-Path $entry }
  # It waits for them, or has ended without them.
  $run.WaitForExit(5000) | Out-Null
  $held | ForEach-Object Dispose
}
if ($code) { throw "the installer ended with $code" }
Installed $Version
foreach ($file in $app, $dial, $uninstaller) { Signed $file }
Refuses
foreach ($of in "three ", "tauri ", "Rust's standard library ", "rustc-demangle ", "tailscale.com ", "NSIS, ", "Microsoft's installer of WebView2, ") {
  if (-not (Select-String -LiteralPath (Join-Path $folder "licences.txt") -Pattern "^$([regex]::Escape($of)).*: " -CaseSensitive -Quiet)) { throw "its licences do not name $of" }
}
$bytes = [IO.File]::ReadAllBytes($app)
$machine = [BitConverter]::ToUInt16($bytes, [BitConverter]::ToInt32($bytes, 0x3c) + 4)
if ($machine -ne @{ X64 = 0x8664; Arm64 = 0xaa64 }[$Architecture]) { throw ("the app is of machine {0:x}" -f $machine) }
# What a person's Windows may not have, and what is nobody's to know.
$text = [Text.Encoding]::Latin1.GetString($bytes)
if ($text -match "(?i)(vcruntime|msvcp)\d+[a-z0-9_]*\.dll") { throw "the app needs $($Matches[0])" }
if ($text -match "[A-Z]:\\(a|Users)\\[ -~]{0,60}") { throw "the app names a path of the machine it was compiled on: $($Matches[0])" }
if (-not $text.Contains((Get-Content -LiteralPath $Trusts -Raw).Trim())) { throw "the app trusts another key for its updates" }
$says = (Get-Item -LiteralPath $app).VersionInfo.ProductVersion
if ($says -ne $Version) { throw "the app says it is $says" }
$command = (Get-Item "$scheme\shell\open\command").GetValue("")
if ($command -ne "`"$app`" `"%1`"") { throw "a link is opened by $command" }

"opens"
Opens $app | Out-Null
"opens by a link"
$link = "run.cyfr.app:/account/none?attempt=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
$line = Opens $link
if ($line -notlike "*$link*") { throw "the link did not reach the app: $line" }

"is installed over by hand, and leaves its shortcuts what their person gave them"
$shell = New-Object -ComObject WScript.Shell
foreach ($one in $shortcuts) {
  $link = $shell.CreateShortcut($one)
  ($link.Hotkey, $link.WindowStyle, $link.Description) = ("Alt+Ctrl+K", 3, "mine")
  $link.Save()
}
# As it is in a folder that was copied back from a disc.
Set-ItemProperty -LiteralPath $app IsReadOnly $true
$code = Run $Installer "/S"
if ($code) { throw "the installer ended with $code" }
Installed $Version
foreach ($one in $shortcuts) {
  $link = $shell.CreateShortcut($one)
  $has = "$($link.Hotkey) $($link.WindowStyle) $($link.Description)"
  if ($has -ne "Alt+Ctrl+K 3 mine") { throw "$one has only this of its person's: $has" }
}

"is left as it is while another program has a file of it open, and opens again where it was open"
foreach ($file in $app, $dial) {
  Start-Process $app
  Until "no page was shown" 60 { Shown }
  $reads = Reads $file
  $code = Run $Installer "/S"
  if (-not $code) { throw "the installer went over $file, which is open" }
  Until "the app was not opened again" 60 { Shown }
  $reads.Dispose()
  Installed $Version
  Stop-Process -Name prism
  Until "the app did not end" 30 { -not (Get-Process prism -ErrorAction Ignore) }
}
Refuses

"gives up where a file of it may not be written"
icacls $dial /deny "$($me.Identity.Name):(WD,AD,WA,WEA,DE)" /Q | Out-Null
$code = Run $Installer "/S"
icacls $dial /reset /Q | Out-Null
if (-not $code) { throw "the installer passed over $dial, and said that all is well" }
$code = Run $Installer "/S"
if ($code) { throw "the installer ended with $code" }
Installed $Version
Refuses

"is removed while it is open, with all it wrote"
Set-Content $written "by this one"
Set-ItemProperty -LiteralPath $app IsReadOnly $true
Start-Process $app
Until "no page was shown" 60 { Shown }
$running = Dials
Removed "/S /DELETEAPPDATA" $false
Ended $running

"updates an older one, as the app has it done"
$code = Run $Older "/S"
if ($code) { throw "the older installer ended with $code" }
Installed "0.0.1"
Opens $app | Out-Null
Set-Content $written "by the older one"
$running = Dials
$reads = $app, $dial | ForEach-Object { Reads $_ }
$code = Run $Installer "/P /UPDATE /R" { Start-Sleep -Seconds 5; $reads | ForEach-Object Dispose }
if ($code) { throw "the update ended with $code" }
Ended $running
Installed $Version
foreach ($file in $app, $dial) { Signed $file }
if (-not (Test-Path -LiteralPath $written)) { throw "the update took what the app wrote" }
Until "the app was not opened again" 60 { Shown }

"is not replaced by an older one"
$code = Run $Older "/S"
if (-not $code) { throw "the older installer went over it" }
Installed $Version

"is removed while it is open, and leaves what it wrote"
$running = Dials
Removed "/S" $true
Ended $running
"checked $(Split-Path -Leaf $Installer): $Version, $Architecture"
exit 0
