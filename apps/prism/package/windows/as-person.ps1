# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Runs a script as a person of this computer who is no administrator, one made
# for it with nothing in their folders and registry yet:
#   pwsh apps/prism/package/windows/as-person.ps1 SCRIPT [ARGS...]
#
# Whoever runs this is an administrator, on a machine that is thrown away.
# SCRIPT, and each argument that is a file, are handed over as copies the
# person may read. Ends as the script does.
$ErrorActionPreference = "Stop"
if ($args.Count -lt 1) { [Console]::Error.WriteLine("usage: as-person.ps1 SCRIPT [ARGS...]"); exit 64 }

$person = "somebody"
$password = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(16)) + "a!"
$secret = ConvertTo-SecureString $password -AsPlainText -Force
New-LocalUser $person -Password $secret | Out-Null
Add-LocalGroupMember -SID S-1-5-32-545 -Member $person

$shared = Join-Path $env:PUBLIC "handed"
New-Item -ItemType Directory $shared | Out-Null
$handed = foreach ($one in $args) {
  if (Test-Path -LiteralPath $one -PathType Leaf) { (Copy-Item -LiteralPath $one $shared -PassThru).FullName } else { $one }
}
# What the person says goes to a file, since a console of theirs is not ours.
$said = Join-Path $shared "said"
New-Item $said | Out-Null
icacls $shared /grant "${person}:(OI)(CI)M" /T /Q | Out-Null
$quoted = @($handed | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join " "
$command = "& $quoted *> '$said'; exit `$LASTEXITCODE"
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))

$start = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh).Source, "-NoProfile -NonInteractive -EncodedCommand $encoded")
$start.UserName = $person
$start.Password = $secret
$start.LoadUserProfile = $true
$start.UseShellExecute = $false
$start.WorkingDirectory = $shared
$running = [Diagnostics.Process]::Start($start)
. (Join-Path $PSScriptRoot "stuck.ps1")
$reads = [IO.StreamReader]::new([IO.File]::Open($said, "Open", "Read", "ReadWrite, Delete"))
$since = [Diagnostics.Stopwatch]::StartNew()
$moved = 0; $looked = 0
do {
  $over = $running.WaitForExit(300)
  while ($null -ne ($line = $reads.ReadLine())) { $moved = $since.Elapsed.TotalSeconds; $looked = 0; Write-Host ("== {0,7:n1} {1}" -f $moved, $line) }
  $still = $since.Elapsed.TotalSeconds - $moved
  if ($still -gt 110 -and $looked -eq 0) { $looked = 1; Write-Host "== STUCK for $([int]$still) s"; Stuck "first" }
  if ($still -gt 160 -and $looked -eq 1) { $looked = 2; Write-Host "== STUCK for $([int]$still) s"; Stuck "second"; taskkill /f /t /pid $running.Id | Out-Null; exit 1 }
} until ($over)
exit $running.ExitCode
