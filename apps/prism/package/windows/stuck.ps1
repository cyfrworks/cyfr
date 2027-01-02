# What a check that stands still stands at.
$begun = Get-Date
$env:_NT_SYMBOL_PATH = "srv*C:\sym*https://msdl.microsoft.com/download/symbols"
Add-Type -Namespace Its -Name Windows -UsingNamespace System.Text, System.Collections.Generic -MemberDefinition @"
  delegate bool Each(IntPtr window, IntPtr nothing);
  [DllImport("user32.dll")] static extern bool EnumWindows(Each each, IntPtr nothing);
  [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr window, Each each, IntPtr nothing);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
  [DllImport("user32.dll")] static extern bool IsHungAppWindow(IntPtr window);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int InternalGetWindowText(IntPtr window, StringBuilder text, int most);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr window, StringBuilder text, int most);
  static string Of(IntPtr w) { uint p; GetWindowThreadProcessId(w, out p); var t = new StringBuilder(300); InternalGetWindowText(w, t, 300); var c = new StringBuilder(100); GetClassName(w, c, 100); return p + " " + c + " \"" + t + "\" seen " + IsWindowVisible(w) + " hung " + IsHungAppWindow(w); }
  public static List<string> All(uint[] of) { var all = new List<string>(); EnumWindows((w, _) => { uint p; GetWindowThreadProcessId(w, out p); if (Array.IndexOf(of, p) < 0) return true; all.Add(Of(w)); EnumChildWindows(w, (c, __) => { all.Add("    " + Of(c)); return true; }, IntPtr.Zero); return true; }, IntPtr.Zero); return all; }
"@
function Stuck($nth) {
  $all = @(Get-CimInstance Win32_Process | Where-Object { $_.CreationDate -gt $begun } | Sort-Object CreationDate)
  foreach ($one in $all) { Write-Host ("==   {0} of {1} {2} since {3:HH:mm:ss.fff} cpu {4:n1} s threads {5}: {6}" -f $one.ProcessId, $one.ParentProcessId, $one.Name, $one.CreationDate, (($one.KernelModeTime + $one.UserModeTime) / 1e7), $one.ThreadCount, "$($one.CommandLine)".Substring(0, [Math]::Min(160, "$($one.CommandLine)".Length))) }
  [Its.Windows]::All([uint32[]]@($all | ForEach-Object ProcessId)) | ForEach-Object { Write-Host "==   window $_" }
  try {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $box = [Windows.Forms.SystemInformation]::VirtualScreen
    $picture = [Drawing.Bitmap]::new($box.Width, $box.Height)
    [Drawing.Graphics]::FromImage($picture).CopyFromScreen($box.Location, [Drawing.Point]::Empty, $box.Size)
    New-Item -ItemType Directory -Force stuck | Out-Null
    $picture.Save((Join-Path (Resolve-Path stuck) "$nth.png"))
  } catch { Write-Host "==   no picture: $_" }
  $kits = "${env:ProgramFiles(x86)}\Windows Kits\10\Debuggers"
  foreach ($one in $all | Where-Object { $_.Name -match "installer|CYFR|uninstall|^Un\.exe|older|cyfr|prism|^cmd" -and $_.Name -notmatch "msedge" }) {
    foreach ($kind in "x86", "arm64") {
      $cdb = "$kits\$kind\cdb.exe"
      if (-not (Test-Path $cdb)) { Write-Host "==   no $cdb"; continue }
      $job = Start-Job { param($cdb, $its) & $cdb -pv -p $its -c ".lines -d; ~*kb 40; !locks; q" 2>&1 } -ArgumentList $cdb, $one.ProcessId
      if (Wait-Job $job -Timeout 60) { Receive-Job $job | Where-Object { $_ -notmatch "^(ModLoad|\*|Symbol search|Executable search|Microsoft|Copyright|$)" } | Select-Object -First 160 | ForEach-Object { Write-Host "==   $kind $($one.Name) | $_" } } else { Write-Host "==   $kind $($one.Name) | cdb did not end" }
      Remove-Job $job -Force
    }
  }
}
