# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Checks the installer a person installs CYFR with, as that person, who is no
# administrator (as-person.ps1):
#   check.ps1 INSTALLER SIGNER VERSION ARCHITECTURE OLDER NAMED SMALL
#
# INSTALLER, the app, cyfr-dial and the uninstaller are signed by the certificate SIGNER
# names, which this Windows trusts, and timestamped, or none is signed where
# SIGNER is nobody. The file NAMED says in its first line by which one name the app
# goes (tauri.conf.json), and in its second which key it trusts for its updates
# (scripts/release/app.py). SMALL is a small disk that this person may write to. This
# Windows is one without WebView2, by what an
# installer looks at: nothing is installed until it is there, and its person is
# led to Microsoft's page for it. Then CYFR installs, opens,
# opens by a link of its own, and is removed; over OLDER, an installer of an
# older version, whose app is of that version too, it updates and keeps what the
# app wrote, and OLDER does not go over it. Each time a cyfr-dial runs meanwhile that no app ends. This
# script reads files of the app meanwhile, and nothing may end it for that: it is
# waited for, and while it does not let go, nothing is changed. Nothing of it is
# anybody else's, and what is left behind after each removal is listed: it is what
# was to be left and no more.
#
# Exit 0, or 1 when any of it is not so.
param(
  [Parameter(Mandatory)][string]$Installer,
  [Parameter(Mandatory)][string]$Signer,
  [Parameter(Mandatory)][string]$Version,
  [Parameter(Mandatory)][ValidateSet("X64", "Arm64")][string]$Architecture,
  [Parameter(Mandatory)][string]$Older,
  [Parameter(Mandatory)][string]$Named,
  [Parameter(Mandatory)][string]$Small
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

$called, $trusts = Get-Content -LiteralPath $Named
$folder = Join-Path $local "CYFR"
$app = Join-Path $folder "prism.exe"
$dial = Join-Path $folder "cyfr-dial.exe"
$uninstaller = Join-Path $folder "uninstall.exe"
$data = Join-Path $local $called
# As the app has its key and its homes there.
$written = Join-Path $data "written"
# And what the app itself writes as it starts: which release it is.
$keeps = Join-Path $data "kept.json"
$entry = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\CYFR"
$schemes = $called, "cyfr" | ForEach-Object { "HKCU:\Software\Classes\$_" }
$shortcuts = @("Programs", "DesktopDirectory" | ForEach-Object { Join-Path ([Environment]::GetFolderPath($_)) "CYFR.lnk" })

function Signed($file) {
  Write-Host "    signed $(Split-Path -Leaf $file)"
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
  Write-Host "    until not: $what"
  $end = [DateTime]::UtcNow.AddSeconds($seconds)
  while (-not (& $so)) {
    if ([DateTime]::UtcNow -gt $end) { throw "$what, not within $seconds s" }
    Start-Sleep -Milliseconds 200
  }
}

function Run($file, $arguments, [scriptblock]$meanwhile) {
  Write-Host "    run $(Split-Path -Leaf $file) $arguments"
  $run = if ($arguments) { Start-Process $file -ArgumentList $arguments -PassThru } else { Start-Process $file -PassThru }
  if ($meanwhile) { & $meanwhile $run }
  if (-not $run.WaitForExit(180000)) { $run.Kill($true); throw "$(Split-Path -Leaf $file) $arguments did not end" }
  Write-Host "    ended $($run.ExitCode)"
  $run.ExitCode
}

# There is a window, and WebView2 has a page in it.
function Shown {
  @(Get-Process prism -ErrorAction Ignore | Where-Object MainWindowHandle -NE 0).Count -eq 1 -and
    @(Get-CimInstance Win32_Process -Filter "Name = 'msedgewebview2.exe'" | Where-Object CommandLine -Like "*--type=renderer*").Count
}

# A shortcut leads to the app, and the app is called by its name there.
function Leads($one) {
  Write-Host "    leads $(Split-Path -Leaf (Split-Path $one))"
  $item = (New-Object -ComObject Shell.Application).NameSpace((Split-Path $one)).ParseName((Split-Path -Leaf $one))
  $leads = "$($item.GetLink.Path) as $($item.ExtendedProperty("System.AppUserModel.ID"))"
  if ($leads -ne "$app as $called") { throw "$one leads to $leads" }
}

# The app is there, for this person alone, of the version it says.
function Installed($version) {
  $there = @(Get-ChildItem -LiteralPath $folder -Force | ForEach-Object Name | Sort-Object)
  if (($there -join " ") -ne "cyfr-dial.exe licences.txt prism.exe uninstall.exe") { throw "installed was: $there" }
  $says = (Get-ItemProperty $entry).DisplayVersion
  if ($says -ne $version) { throw "installed is $says, not $version" }
  foreach ($one in $shortcuts) {
    if (-not (Test-Path -LiteralPath $one)) { throw "there is no $one" }
    Leads $one
  }
  foreach ($one in @($entry) + $schemes) {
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
  Write-Host "    refuses"
  $running = Dials
  $running.StandardInput.WriteLine("{}")
  $says = $running.StandardOutput.ReadLine()
  if (-not $running.WaitForExit(10000)) { $running.Kill(); throw "cyfr-dial did not end" }
  if ("$($running.ExitCode) $says" -ne '2 {"refused":"link"}') { throw "cyfr-dial ends with $($running.ExitCode) and says: $says" }
}
function Ended($running) {
  if (-not $running.WaitForExit(1000)) { $running.Kill(); throw "a cyfr-dial of before still runs" }
}

# Of a program, the window or the box that says so, and a press of a button in it
# by its number: 1 is the one to go on, 2 gives up, 4 tries again.
Add-Type -Namespace Of -Name Windows -UsingNamespace System.Text, System.Collections.Generic -MemberDefinition @"
  delegate bool Each(IntPtr window, IntPtr nothing);
  [DllImport("user32.dll")] static extern bool EnumWindows(Each each, IntPtr nothing);
  [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr window, Each each, IntPtr nothing);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr window, StringBuilder text, int most);
  [DllImport("user32.dll")] static extern IntPtr GetDlgItem(IntPtr window, int button);
  [DllImport("user32.dll")] static extern bool PostMessage(IntPtr window, uint what, IntPtr which, IntPtr button);
  [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr window, uint what, IntPtr nothing, IntPtr neither);
  static string Text(IntPtr window) { var text = new StringBuilder(2048); GetWindowText(window, text, text.Capacity); return text.ToString(); }
  public static IntPtr That(uint process, string says) {
    var found = IntPtr.Zero;
    EnumWindows((window, _) => {
      uint its; GetWindowThreadProcessId(window, out its);
      if (its != process || !IsWindowVisible(window)) return true;
      EnumChildWindows(window, (child, __) => { if (IsWindowVisible(child) && Text(child).Contains(says)) found = window; return found == IntPtr.Zero; }, IntPtr.Zero);
      return found == IntPtr.Zero;
    }, IntPtr.Zero);
    return found;
  }
  public static bool Chosen(IntPtr window, string choice) {
    var chosen = false;
    EnumChildWindows(window, (child, _) => { if (Text(child) == choice) chosen = SendMessage(child, 0xF0, IntPtr.Zero, IntPtr.Zero) == (IntPtr)1; return true; }, IntPtr.Zero);
    return chosen;
  }
  public static void Press(IntPtr window, int button) { PostMessage(window, 0x111, (IntPtr)button, GetDlgItem(window, button)); }
"@
$pressed = ""
function Presses($run, $says, $button) {
  # The box that was pressed last may still be there. One that says the same again
  # is another.
  Until "the installer did not say: $says" 30 {
    $script:window = [Of.Windows]::That($run.Id, $says)
    $window -ne [IntPtr]::Zero -and "$window $says" -ne $pressed
  }
  $script:pressed = "$window $says"
  [Of.Windows]::Press($window, $button)
}

# This very program reads a file, and lets nobody take it away.
function Reads($file) { [IO.File]::Open($file, "Open", "Read", "Read") }

# It shows a page, stays for so many seconds, and ends when its window is closed.
function Opens($file, $arguments, $stays = 10) {
  Write-Host "    opens"
  if ($arguments) { Start-Process $file -ArgumentList $arguments } else { Start-Process $file }
  Until "no page was shown" 60 { Shown }
  Start-Sleep -Seconds $stays
  $open = @(Get-Process prism -ErrorAction Ignore)
  if ($open.Count -ne 1) { throw "the app ended as it opened" }
  $line = (Get-CimInstance Win32_Process -Filter "Name = 'prism.exe'").CommandLine
  $open[0].CloseMainWindow() | Out-Null
  Until "the app did not end as its window was closed" 30 { -not (Get-Process prism -ErrorAction Ignore) }
  $line
}

# Everything of CYFR's that this person's folders and registry hold.
function Left {
  Write-Host "    what is left"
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
# the plugins that unpacked stay, with its pages nsDialogs too.
$always = "\\AppData\\Local\\Temp\\~nsu\d*\.tmp(\\Un\.exe)?$|\\Windows\\Shell\\MuiCache( : |$)|\\CurrentVersion\\ApplicationAssociationToasts( : |$)"
if ($Architecture -eq "Arm64") { $always += "|\\AppData\\Local\\Temp\\ns\w+\.tmp(\\(System|nsis_tauri_utils|nsDialogs)\.dll)?$" }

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
  $more = @($left | Where-Object { $_ -notmatch $always -and -not ($kept -and $_ -in $data, $written, $keeps) })
  if ($more) { throw "more is left than was to be: $($more -join '; ')" }
  if ((Test-Path -LiteralPath $written) -ne $kept) { throw "$written is there: $(-not $kept)" }
}

# What each of its files is, and the same of what an installer laid beside them, which
# the last one says is whole.
$files = "prism.exe", "cyfr-dial.exe", "licences.txt", "uninstall.exe"
$beside = Join-Path $folder "cyfr-next-1"
$laid = $files + "release"
function Sum($file) { if (Test-Path -LiteralPath $file) { (Get-FileHash -LiteralPath $file).Hash } else { "none" } }
function Sums($in = $folder) { ($files | ForEach-Object { Sum (Join-Path $in $_) }) -join " " }
function Lies($in = $folder) { @(Get-ChildItem -LiteralPath $in -Filter "cyfr-next*" | ForEach-Object Name) -join " " }

Add-Type -TypeDefinition @"
  using System; using System.Diagnostics; using System.IO;
  public static class Installs {
    // Kills it so many microseconds after a file is there, or after it is there no more,
    // and says whether it did: no such file was there before, and it was still at work.
    public static bool Cut(string installer, string arguments, string file, bool gone, long then) {
      if (File.Exists(file)) throw new IOException(file + " was there before the installer");
      using (var run = Process.Start(installer, arguments)) {
        while (!File.Exists(file)) if (run.HasExited) return false;
        while (gone && File.Exists(file)) if (run.HasExited) return false;
        for (var since = Stopwatch.StartNew(); since.ElapsedTicks * 1000000 / Stopwatch.Frequency < then; ) if (run.HasExited) return false;
        try { run.Kill(); } catch (InvalidOperationException) { }
        run.WaitForExit();
        return run.ExitCode == -1;
      }
    }
    // Reads a file as soon as it is written, and for so many seconds, and lets nobody
    // write or remove it meanwhile.
    public static string Read(string installer, string file, int seconds) {
      using (var run = Process.Start(installer, "/S /UPDATE")) {
        FileStream reads = null;
        while (reads == null && !run.HasExited) {
          try { reads = File.Open(file, FileMode.Open, FileAccess.Read, FileShare.Read); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        }
        run.WaitForExit(seconds * 1000);
        if (reads != null) reads.Dispose();
        run.WaitForExit();
        return (reads == null ? "not read" : "read") + ", and it ended with " + run.ExitCode;
      }
    }
    // Looks for a file all the while.
    public static bool Keeps(string installer, string arguments, string file) {
      var keeps = true;
      using (var run = Process.Start(installer, arguments)) while (!run.HasExited) keeps &= File.Exists(file);
      return keeps;
    }
  }
"@

Signed $Installer
$before = Left
if ($before) { "before anything:"; $before | ForEach-Object { "  $_" } }

"installs nothing where WebView2 is missing, and says so"
$webview = "Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}"
$has = "HKLM:\SOFTWARE\WOW6432Node\$webview", "HKCU:\SOFTWARE\$webview" | Where-Object { (Get-Item $_ -ErrorAction Ignore)?.GetValue("pv") }
if ($has) { throw "this Windows has WebView2: $has" }
function Without($how, $arguments, [scriptblock]$meanwhile) {
  $code = Run $Installer $arguments $meanwhile
  if ($code -ne 3) { throw "${how}: the installer ended with $code" }
  foreach ($one in @($folder, $entry) + $schemes + $shortcuts) { if (Test-Path $one) { throw "${how}: there is $one" } }
}
$first, $missing, $waits = "Welcome to CYFR Setup", "CYFR needs Microsoft Edge WebView2", "then press Retry"
Without "silent" "/S"
Without "without pages" "/P" { param($run) Presses $run $missing 2 }
Without "given up at once" "" { param($run) Presses $run $first 1; Presses $run $missing 2 }
"leads to Microsoft's page where its person goes on, and waits for it"
Without "given up later" "" {
  param($run)
  Presses $run $first 1
  Presses $run $missing 1
  # By this person's browser, or, where they have chosen none yet, by Windows'
  # question which it is to be, which tells nobody the address.
  $script:browser = $null
  Until "Microsoft's page was not opened" 60 {
    $script:browser = Get-CimInstance Win32_Process |
      Where-Object { $_.Name -eq "OpenWith.exe" -or $_.CommandLine -like "*https://developer.microsoft.com/microsoft-edge/webview2/consumer/*" } | Select-Object -First 1
    $script:browser
  }
  Write-Host "  by $($script:browser.Name)"
  Presses $run $waits 4
  Presses $run $waits 2
}
# It comes to its next page, and is given up there.
function GivesUp($run) {
  Presses $run "Destination Folder" 2
  if (-not $run.WaitForExit(10000)) { $run.Kill(); throw "the installer did not end" }
  if (Test-Path $entry) { throw "the installer went on by itself" }
}
function GoesOn {
  $run = Start-Process $Installer -PassThru
  Presses $run $first 1
  GivesUp $run
}
"goes on once WebView2 is there"
$run = Start-Process $Installer -PassThru
Presses $run $first 1
Presses $run $missing 1
Until "the installer did not wait" 30 { [Of.Windows]::That($run.Id, $waits) -ne [IntPtr]::Zero }
New-Item "HKCU:\SOFTWARE\$webview" -Force | New-ItemProperty -Name pv -Value "1.0.0.0" | Out-Null
Presses $run $waits 4
GivesUp $run
Get-Process $script:browser.Name.Replace(".exe", "") -ErrorAction Ignore | Stop-Process -Force -ErrorAction Ignore
Remove-Item "HKCU:\SOFTWARE\$webview"

"goes on where a company has said which WebView2 its programs take"
$policy = "HKLM:\SOFTWARE\Policies\Microsoft\Edge\WebView2\BrowserExecutableFolder"
$env:WEBVIEW2_BROWSER_EXECUTABLE_FOLDER = "C:\of a company"
GoesOn
$env:WEBVIEW2_BROWSER_EXECUTABLE_FOLDER = $null
foreach ($name in $called, "prism.exe", "*") {
  New-ItemProperty -LiteralPath $policy -Name $name -Value "C:\of a company" | Out-Null
  GoesOn
  [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($policy.Substring(6), $true).DeleteValue($name)
}
New-ItemProperty -LiteralPath $policy -Name "another.exe" -Value "C:\of a company" | Out-Null
Without "for another program" "/S"

"installs on a computer without it where it is told to, while its shortcuts cannot be written yet"
$held = Held "Read" "Read"
$code = Run $Installer "/S /NOWEBVIEW" {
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
foreach ($of in "three ", "tauri ", "Rust's standard library ", "rustc-demangle ", "tailscale.com ", "NSIS, ") {
  if (-not (Select-String -LiteralPath (Join-Path $folder "licences.txt") -Pattern "^$([regex]::Escape($of)).*: " -CaseSensitive -Quiet)) { throw "its licences do not name $of" }
}
$bytes = [IO.File]::ReadAllBytes($app)
$machine = [BitConverter]::ToUInt16($bytes, [BitConverter]::ToInt32($bytes, 0x3c) + 4)
if ($machine -ne @{ X64 = 0x8664; Arm64 = 0xaa64 }[$Architecture]) { throw ("the app is of machine {0:x}" -f $machine) }
# What a person's Windows may not have, and what is nobody's to know.
$text = [Text.Encoding]::Latin1.GetString($bytes)
if ($text -match "(?i)(vcruntime|msvcp)\d+[a-z0-9_]*\.dll") { throw "the app needs $($Matches[0])" }
if ($text -match "[A-Z]:[\\/](a|Users)[\\/][ -~]{0,60}") { throw "the app names a path of the machine it was compiled on: $($Matches[0])" }
if (-not $text.Contains($trusts)) { throw "the app trusts another key for its updates" }
$says = (Get-Item -LiteralPath $app).VersionInfo.ProductVersion
if ($says -ne $Version) { throw "the app says it is $says" }
foreach ($scheme in $schemes) {
  $command = (Get-Item "$scheme\shell\open\command").GetValue("")
  if ($command -ne "`"$app`" `"%1`"") { throw "a link is opened by $command" }
}

"takes away nothing of what is installed before it asks for WebView2, without pages too"
$code = Run $Installer "/P" { param($run) Presses $run $missing 2 }
if ($code -ne 3) { throw "the installer ended with $code" }
Installed $Version
New-Item "HKCU:\SOFTWARE\$webview" -Force | New-ItemProperty -Name pv -Value "1.0.0.0" | Out-Null

"opens"
Opens $app | Out-Null
"opens by a link"
$link = "${called}:/account/none?attempt=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
$line = Opens $link
if ($line -notlike "*$link*") { throw "the link did not reach the app: $line" }

"is installed over by hand, and leaves its shortcuts what their person gave them"
$shell = New-Object -ComObject WScript.Shell
function Gives {
  foreach ($one in $shortcuts) {
    $link = $shell.CreateShortcut($one)
    ($link.Hotkey, $link.WindowStyle, $link.Description) = ("Alt+Ctrl+K", 3, "mine")
    $link.Save()
  }
}
function Keeps($what) {
  foreach ($one in $shortcuts) {
    Leads $one
    $link = $shell.CreateShortcut($one)
    $has = "$($link.Hotkey) $($link.WindowStyle) $($link.Description)"
    if ($has -ne "Alt+Ctrl+K 3 mine") { throw "${what}, $one has only this of its person's: $has" }
  }
}
Gives
# As it is in a folder that was copied back from a disc.
Set-ItemProperty -LiteralPath $app IsReadOnly $true
$code = Run $Installer "/S"
if ($code) { throw "the installer ended with $code" }
Installed $Version
Keeps "installed over by hand"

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

"gives up where a file of it may not be replaced, before it has replaced any"
$was = Sums
icacls $folder /deny "$($me.Identity.Name):(DC)" /Q | Out-Null
icacls $dial /deny "$($me.Identity.Name):(DE)" /Q | Out-Null
$code = Run $Installer "/S"
icacls $dial /reset /Q | Out-Null
icacls $folder /reset /Q | Out-Null
if (-not $code) { throw "the installer passed over $dial, and said that all is well" }
if ((Sums) -ne $was) { throw "the installer gave up, and had changed something" }
$code = Run $Installer "/S"
if ($code) { throw "the installer ended with $code" }
Installed $Version
Refuses

"waits for whoever reads it, and who lets others do with it what they like, as a virus scanner does"
$reads = [IO.File]::Open($app, "Open", "Read", "ReadWrite, Delete")
$code = Run $Installer "/S" { Start-Sleep -Seconds 4; $reads.Dispose() }
if ($code) { throw "the installer ended with $code" }
Installed $Version

"is removed while it is open, with all it wrote"
Set-Content $written "by this one"
Set-ItemProperty -LiteralPath $app IsReadOnly $true
Start-Process $app
Until "no page was shown" 60 { Shown }
$running = Dials
Removed "/S /DELETEAPPDATA" $false
Ended $running

"says what stays of the data that was to be deleted, and where, and takes nothing of its person's"
$theirs = "next", "cyfr-next-1" | ForEach-Object { New-Item -ItemType Directory -Force (Join-Path $folder $_) } | ForEach-Object { Join-Path $_ "theirs" }
$theirs | ForEach-Object { Set-Content $_ "by its person" }
$code = Run $Installer "/S"
if ($code) { throw "the installer ended with $code" }
$before = Join-Path $env:TEMP "CYFR-0.0.1-updater-of-before"
New-Item -ItemType Directory $before | Out-Null
Set-Content (Join-Path $before "installer.exe") "of an update before"
Opens $app | Out-Null
if (Test-Path -LiteralPath $before) { throw "the installer of an update before stays" }
Set-Content $written "by this one"
$reads = Reads $written
# It goes on as a copy of itself, by this name. An OK that stands alone is a box's 2.
Run $uninstaller "/P /DELETEAPPDATA" | Out-Null
# Its page names each folder too, as it removes it.
Presses (Get-Process Un) "then delete this folder:`r`n`r`n$data" 2
Until "the uninstaller did not end" 60 { -not (Get-Process Un -ErrorAction Ignore) }
if (Test-Path $entry) { throw "the app was not removed" }
$reads.Dispose()
if (-not (Test-Path -LiteralPath $written)) { throw "what was open is gone" }
$left = @(Get-ChildItem -LiteralPath $folder -Recurse -File | ForEach-Object FullName)
if (($left -join " ") -ne (($theirs | Sort-Object) -join " ")) { throw "there is in its folder: $left" }
Remove-Item -LiteralPath $data, $folder -Recurse -Force

"says that there is not enough space, and leaves the older one, which opens again"
$there = Join-Path $Small "CYFR"
$code = Run $Older "/S /D=$there"
if ($code) { throw "the older installer ended with $code" }
$was = Sums $there
$fill = [IO.File]::Create((Join-Path $Small "fill"))
$fill.SetLength([IO.DriveInfo]::new($Small).AvailableFreeSpace - 6MB)
$fill.Dispose()
$code = Run $Installer "/P /UPDATE /R" { param($run) Presses $run "There isn't enough space on this disk" 2 }
if (-not $code) { throw "it was installed where there is no room" }
Until "the app was not opened again" 60 { Shown }
if ((Sums $there) -ne $was -or (Lies $there)) { throw "the installer gave up, and had changed something" }
Stop-Process -Name prism
Until "the app did not end" 30 { -not (Get-Process prism -ErrorAction Ignore) }
Run (Join-Path $there "uninstall.exe") "/S" | Out-Null
Until "the app was not removed" 60 { -not (Test-Path $entry) -and -not (Get-Process Un -ErrorAction Ignore) }
Remove-Item -LiteralPath $data -Recurse -Force

"updates an older one, as the app has it done"
$code = Run $Older "/S"
if ($code) { throw "the older installer ended with $code" }
Installed "0.0.1"
Opens $app | Out-Null
$whole = Join-Path $env:TEMP "older"
Copy-Item -LiteralPath $folder $whole -Recurse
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

Stop-Process -Name prism
Until "the app did not end" 30 { -not (Get-Process prism -ErrorAction Ignore) }
$old, $new = (Sums $whole), (Sums)
$newest = Join-Path $env:TEMP "newest"
Copy-Item -LiteralPath $folder $newest -Recurse
function IsOlder {
  Write-Host "    is older"
  if (-not (Test-Path $entry)) { Run $Older "/S" | Out-Null }
  if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force }
  Copy-Item -LiteralPath $whole $folder -Recurse
  Set-ItemProperty $entry DisplayVersion "0.0.1"
}

"is updated by hand, and keeps the older one until the newer one takes its place"
IsOlder
$run = Start-Process $Installer -PassThru
Presses $run $first 1
$replaces = "CYFR 0.0.1 is installed. CYFR $Version replaces it"
Until "the installer did not say: $replaces" 30 { $script:window = [Of.Windows]::That($run.Id, $replaces); $window -ne [IntPtr]::Zero }
Start-Sleep -Seconds 1
if ([Of.Windows]::Chosen($window, "Uninstall before installing") -or -not [Of.Windows]::Chosen($window, "Do not uninstall")) { throw "its page has the removal chosen" }
Presses $run $replaces 1
$where = "Destination Folder"
Until "the installer did not say: $where" 30 { [Of.Windows]::That($run.Id, $where) -ne [IntPtr]::Zero }
if ((Sums) -ne $old) { throw "it was removed or changed before its person said where the newer one goes" }
Presses $run $where 1
Presses $run "Installation Complete" 1
Presses $run "Completing CYFR Setup" 1
if (-not $run.WaitForExit(30000)) { $run.Kill(); throw "the installer did not end" }
Until "the app was not opened" 60 { Shown }
Installed $Version
if ((Sums) -ne $new) { throw "it is not the newer one" }
Stop-Process -Name prism
Until "the app did not end" 30 { -not (Get-Process prism -ErrorAction Ignore) }

"is installed over by the same one, without pages too, and is there all the while"
if (-not [Installs]::Keeps($Installer, "/P", $app)) { throw "it was removed first" }
Installed $Version

"waits for whoever reads what it lays, and gives the older one nothing of it where they go on"
foreach ($seconds in 3, 60) {
  foreach ($file in $laid) {
    IsOlder
    Write-Host "    reads $file $seconds"
    $says = [Installs]::Read($Installer, (Join-Path $beside $file), $seconds)
    Write-Host "    $says"
    # It gives up only for who goes on. Whoever opens a file once the installer has looked at
    # it comes too late to hold it up: then the newer one is there, and its next start makes
    # it whole and clears the rest.
    $is = switch ($says) { "read, and it ended with 0" { $new } "read, and it ended with 2" { $old } default { throw "$file was $says" } }
    if ($seconds -eq 3 -and $is -eq $old) { throw "$file was read for a moment, and it gave up" }
    if ((Sum $app) -ne $is.Split(" ")[0] -or ($is -eq $old -and (Sums) -ne $old)) { throw "$file was $says, and it is not what it was to be" }
    Opens $app -stays 1 | Out-Null
    if ((Sums) -ne $is -or (Lies)) { throw "opened after $file was $says, it is not whole, or there is $(Lies)" }
  }
}

"gives nothing that lies there whole to an app of another release"
IsOlder
Copy-Item -LiteralPath $newest $beside -Recurse
Set-Content (Join-Path $beside "release") $Version
Remove-Item -LiteralPath (Join-Path $beside "prism.exe")
Opens $app -stays 1 | Out-Null
if ((Sums) -ne $old -or (Lies)) { throw "the older one took something of the newer one, or left $(Lies)" }

"is the newer one, and whole, where two are installed at once"
$ended = @{}
foreach ($pair in ($Installer, $Installer), ($Older, $Installer), ($Installer, $Older)) {
  foreach ($nth in 0..9) {
    # Never in the same instant: two of NSIS's own, with nothing of CYFR's in them, then end
    # with 2 on Arm as they unpack, a few times in a hundred, and from 20 ms on never.
    $apart = 35 + 70 * $nth
    IsOlder
    $one = Start-Process $pair[0] "/S /UPDATE" -PassThru
    Start-Sleep -Milliseconds $apart
    $two = Start-Process $pair[1] "/S /UPDATE" -PassThru
    Write-Host "    two at once, $apart"
    foreach ($run in $one, $two) { if (-not $run.WaitForExit(60000)) { $run.Kill(); throw "an installer did not end beside another" } }
    $codes = "$($one.ExitCode) and $($two.ExitCode)"
    if (($pair[0] -eq $Installer -and $one.ExitCode) -or ($pair[1] -eq $Installer -and $two.ExitCode)) { throw "the newer one was not installed beside another, $apart ms apart: $codes" }
    if ((Sums) -ne $new -or (Lies)) { throw "two at once, $apart ms apart, ended with ${codes}: it is not the newer one, or there is $(Lies)" }
    $ended[$codes]++
  }
}
"  ended with $(($ended.GetEnumerator() | ForEach-Object { "$($_.Key): $($_.Value)" }) -join ", ")"

"is there again where it is installed right after it was removed"
$holds = Join-Path $data "contexts"
foreach ($nth in 0..5) {
  IsOlder
  # As WebView2 holds it for a moment after the app has ended, and the uninstaller waits.
  New-Item -ItemType Directory -Force $holds | Out-Null
  Set-Content (Join-Path $holds "held") "by WebView2"
  $reads = Reads (Join-Path $holds "held")
  # This comes back at once: the uninstaller goes on as a copy of itself.
  Run $uninstaller "/S" | Out-Null
  if ($nth % 2) { Until "the app was not removed" 60 { -not (Test-Path $entry) } }
  $code = Run $Installer "/S" { Start-Sleep -Seconds 2; $reads.Dispose() }
  if ($code) { throw "installed right after it was removed, it ended with $code" }
  Until "the uninstaller did not end" 60 { -not (Get-Process Un -ErrorAction Ignore) }
  # One that began before the uninstaller's copy did was first.
  if ($nth % 2 -or (Test-Path $entry)) { Installed $Version; if ((Sums) -ne $new) { throw "installed right after it was removed, it is not whole" } }
  elseif (Test-Path -LiteralPath $folder) { throw "it was removed after it was installed, and there is $(Get-ChildItem -LiteralPath $folder | ForEach-Object Name)" }
}

"changes nothing where another installer is at work and does not end"
IsOlder
$lock = [Threading.Mutex]::new($true, "Local\cyfr-installs")
foreach ($file in $Installer, $uninstaller) {
  $code = Run $file "/S"
  Until "the uninstaller did not end" 60 { -not (Get-Process Un -ErrorAction Ignore) }
  if ($file -eq $Installer -and $code -ne 2) { throw "it ended with $code beside one that is at work" }
  if ((Sums) -ne $old -or (Lies) -or -not (Test-Path $entry)) { throw "it changed something beside one that is at work" }
}
$lock.ReleaseMutex()
$lock.Dispose()
$code = Run $Installer "/S"
if ($code) { throw "the installer ended with $code" }

"is the older one or the newer one, wherever its installer is stopped"
$seen = @{}
# It is stopped there. What is in the folder then is all of the older one, or the newer
# program, with each of the others in its place or whole beside it.
function Stopped($file, $gone, $then) {
  IsOlder
  Write-Host "    cut $file $gone $then"
  $cut = [Installs]::Cut($Installer, "/S /UPDATE", (Join-Path $beside $file), $gone, $then)
  Write-Host "    cut: $cut"
  $at = "stopped at ${file}, $gone, ${then}"
  $there, $lies, $was, $is = (Sums).Split(" "), (Sums $beside).Split(" "), $old.Split(" "), $new.Split(" ")
  $which = if ($there[0] -eq $was[0]) { "the older one" } elseif ($there[0] -eq $is[0]) { "the newer one" } else { throw "${at}: the program is neither" }
  $of = Get-Content -LiteralPath (Join-Path $beside "release") -ErrorAction Ignore
  foreach ($nth in 1..3) {
    $right = if ($which -eq "the older one") { $there[$nth] -eq $was[$nth] } else { $there[$nth] -eq $is[$nth] -or ($of -eq $Version -and $lies[$nth] -eq $is[$nth]) }
    if (-not $right) { throw "${at}: $which, and not its $($files[$nth])" }
  }
  # One that was through by then was not stopped.
  if ($cut) { $seen[$which]++ }
  $which
}
foreach ($file in $laid) {
  foreach ($then in 0, 2000, 20000) { Stopped $file $false $then | Out-Null }
  foreach ($then in 0, 200, 1000, 5000, 50000) { Stopped $file $true $then | Out-Null }
}
"  stopped $(($seen.Values | Measure-Object -Sum).Sum) times of 40: $(($seen.GetEnumerator() | ForEach-Object { "$($_.Key) $($_.Value)" }) -join ", ")"
if ($seen.Count -ne 2) { throw "it was stopped on one side alone" }
# Opened then, the newer one is whole, the older one is as it was, and nothing else is there.
foreach ($file in "prism.exe", "cyfr-dial.exe") {
  if ((Stopped $file $true 0) -ne "the newer one") { throw "stopped once $file was in its place, it is the older one" }
  Opens $app -stays 1 | Out-Null
  if ((Sums) -ne $new -or (Lies)) { throw "opened after that, it is not whole, and there is $(Lies)" }
}
# Right after the last file that is laid, either may be there.
$is = if ((Stopped "release" $false 0) -eq "the older one") { $old } else { $new }
Opens $app -stays 1 | Out-Null
if ((Sums) -ne $is -or (Lies)) { throw "opened after all was laid, it is not what it was, or there is $(Lies)" }
foreach ($file in "prism.exe", "cyfr-dial.exe", "uninstall.exe") {
  if ((Stopped $file $false 0) -ne "the older one") { throw "stopped as $file was laid beside it, it is the newer one" }
  Opens $app -stays 1 | Out-Null
  if ((Sums) -ne $old -or (Lies)) { throw "opened after that, it is not the older one any more, or there is $(Lies)" }
}
$code = Run $Installer "/S /UPDATE"
if ($code) { throw "the installer ended with $code over what was stopped" }
if ((Sums) -ne $new) { throw "installed over that, it is not the newer one" }
Installed $Version

"writes no shortcut in an update, and each in one step where it is installed by hand, wherever that is stopped"
function Shortcuts { ($shortcuts | ForEach-Object { "$(Sum $_) $((Get-Item -LiteralPath $_).LastWriteTimeUtc.Ticks)" }) -join " " }
Gives
$were = Shortcuts
IsOlder
$code = Run $Installer "/S /UPDATE"
if ($code) { throw "the installer ended with $code" }
if ((Shortcuts) -ne $were) { throw "the update wrote a shortcut" }
if ([Installs]::Cut("$env:SystemRoot\System32\cmd.exe", "/c exit 0", "$($shortcuts[0]).next", $false, 0)) { throw "one that writes no shortcut counts as stopped at it" }
$stops = $waits = 0
foreach ($one in $shortcuts) {
  foreach ($gone in $false, $true) {
    $before = $stops
    foreach ($then in 0, 50, 200, 1000, 5000) {
      Write-Host "    cut at $one $gone $then"
      if ([Installs]::Cut($Installer, "/S", "$one.next", $gone, $then)) { $stops++ }
      Write-Host "    cut, $stops"
      if (Test-Path -LiteralPath "$one.next") { $waits++ }
      Remove-Item -LiteralPath "$one.next" -ErrorAction Ignore
      Keeps "stopped as it wrote $one"
    }
    if ($stops -eq $before) { throw "no installer was stopped as it wrote $one, $gone" }
  }
}
"  stopped $stops times of 20, $waits of them with one written and not in its place yet"
if (-not $waits) { throw "no installer was stopped between the two" }

"leaves a shortcut what its person gave it while it cannot be opened, or opened and not read, for a moment or for longer"
foreach ($how in "/S", "/S /UPDATE") {
  foreach ($seconds in 3, 60) {
    $held = Held "None" "ReadWrite, Delete"
    $held[1].Lock(0, $held[1].Length)
    $code = Run $Installer $how {
      param($run)
      $end = [DateTime]::UtcNow.AddSeconds($seconds)
      while (-not $run.HasExited -and [DateTime]::UtcNow -lt $end -and -not ($shortcuts | Where-Object { Test-Path -LiteralPath "$_.next" })) { Start-Sleep -Milliseconds 20 }
      $held | ForEach-Object Dispose
    }
    if ($code) { throw "the installer ended with $code" }
    Keeps "held for $seconds s and installed by $how"
  }
}

"takes away what an installer that was stopped had written beside a shortcut, whatever it writes itself"
function Beside { @($shortcuts | ForEach-Object { Get-ChildItem -LiteralPath (Split-Path $_) -Filter "CYFR*" } | ForEach-Object Name) -join " " }
foreach ($how in "/S /NS", "/S /UPDATE", "/S") {
  foreach ($one in $shortcuts) { Set-Content -LiteralPath "$one.next" "of one that was stopped" }
  $code = Run $Installer $how
  if ($code) { throw "the installer ended with $code" }
  if ((Beside) -ne "CYFR.lnk CYFR.lnk") { throw "by $how there is $(Beside)" }
  Keeps "installed by $how"
}
foreach ($one in $shortcuts) { Set-Content -LiteralPath "$one.next" "of one that was stopped" }
$reads = $shortcuts | ForEach-Object { Reads "$_.next" }
Run $uninstaller "/S" | Out-Null
Start-Sleep -Seconds 3
$reads | ForEach-Object Dispose
Until "the uninstaller did not end" 60 { -not (Get-Process Un -ErrorAction Ignore) }
if (Beside) { throw "removed, there is $(Beside)" }
$code = Run $Installer "/S"
if ($code) { throw "the installer ended with $code" }
Installed $Version

"leaves one in an update that leads elsewhere, to a program or to what has no path"
foreach ($where in "$env:SystemRoot\notepad.exe", "::{20D04FE0-3AEA-1069-A2D8-08002B30309D}") {
  foreach ($one in $shortcuts) {
    Remove-Item -LiteralPath $one
    $link = $shell.CreateShortcut($one)
    $link.TargetPath = $where
    $link.Save()
  }
  $were = Shortcuts
  $code = Run $Installer "/S /UPDATE"
  if ($code) { throw "the installer ended with $code" }
  if ((Shortcuts) -ne $were) { throw "the update wrote over one that leads to $where" }
}

"puts a shortcut right that leads nowhere, and makes none where its person wants none"
# One whose installer was stopped as it wrote it in place, at its first byte or after its head.
$header = [IO.File]::ReadAllBytes($shortcuts[0])[0..75]
foreach ($how in "/S /UPDATE", "/S") {
  foreach ($bytes in [byte[]]::new(0), [byte[]]$header) {
    foreach ($one in $shortcuts) { [IO.File]::WriteAllBytes($one, $bytes) }
    $code = Run $Installer $how
    if ($code) { throw "the installer ended with $code" }
    Installed $Version
  }
}
foreach ($how in "/S /UPDATE", "/S /NS") {
  Remove-Item -LiteralPath $shortcuts
  $code = Run $Installer $how
  if ($code) { throw "the installer ended with $code" }
  if (Beside) { throw "by $how there is $(Beside) again" }
  $code = Run $Installer "/S"
  if ($code) { throw "the installer ended with $code" }
  Installed $Version
}
Remove-Item -LiteralPath $whole, $newest -Recurse -Force
# Nor can an installer that was stopped take away what it unpacked for itself.
Get-ChildItem -LiteralPath $env:TEMP -Filter "ns*.tmp" | Remove-Item -Recurse -Force -ErrorAction Ignore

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
