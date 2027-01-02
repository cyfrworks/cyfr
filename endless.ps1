# Each of the looks at a program that never ends, with three seconds for it.
$ErrorActionPreference = "Stop"
$text = Get-Content -Raw apps/prism/package/windows/check.ps1
$type = [regex]::Match($text, '(?s)using System; using System\.Diagnostics; using System\.IO;.*?\n"@').Value -replace '"@$'
if (-not $type.Contains("Most = 180000")) { throw "the class was not found" }
Add-Type -TypeDefinition $type.Replace("Most = 180000", "Most = 3000")
$never = "$env:SystemRoot\System32\notepad.exe"; $none = "$env:TEMP\none"
$all = [ordered]@{
  "Cut, it is never there" = { [Installs]::Cut($never, "", $none, $false, 0) }
  "Read, it is never there" = { [Installs]::Read($never, $none, 1) }
  "Keeps" = { [Installs]::Keeps($never, "", $none) }
  "Cut, it never goes" = { $job = Start-ThreadJob { Start-Sleep 1; Set-Content $using:none "x" }; try { [Installs]::Cut($never, "", $none, $true, 0) } finally { Receive-Job $job -Wait -AutoRemoveJob; Remove-Item $none } }
  "Read, it was read and goes on" = { Set-Content $none "x"; try { [Installs]::Read($never, $none, 1) } finally { Remove-Item $none } }
}
foreach ($one in $all.Keys) {
  $since = [Diagnostics.Stopwatch]::StartNew()
  $came = try { "came back with $(& $all[$one])" } catch { "$_" }
  "== ${one}: {0:f1} s, {1}" -f $since.Elapsed.TotalSeconds, $came
}
"== left: $(@(Get-Process notepad -ErrorAction Ignore).Count) of them"
"== one that ends: $([Installs]::Keeps("$env:SystemRoot\System32\cmd.exe", "/c exit 0", "$env:SystemRoot\System32\cmd.exe"))"
