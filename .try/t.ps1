$in = (New-Item -ItemType Directory -Force (Join-Path $env:USERPROFILE "t place")).FullName
foreach ($which in "skips", "on") {
  Set-Content "$in\prism.exe" "old"; Set-Content "$in\cyfr-dial.exe" "old"
  icacls "$in\cyfr-dial.exe" /deny "$([Security.Principal.WindowsIdentity]::GetCurrent().Name):(WD,AD,WA,WEA,DE)" /Q
  $r = Start-Process ".try\$which.exe" "/S /D=$in" -PassThru; $r.WaitForExit(40000) | Out-Null
  "${which}: ends with $($r.ExitCode); prism $(Get-Content "$in\prism.exe"); cyfr-dial $(Get-Content "$in\cyfr-dial.exe")"
  icacls "$in\cyfr-dial.exe" /reset /Q
}
