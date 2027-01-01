$ErrorActionPreference = "Stop"
Add-Type @'
using System; using System.Text; using System.Collections.Generic; using System.Runtime.InteropServices;
public static class Win {
  delegate bool Each(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(Each e, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr p, Each e, IntPtr l);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] static extern IntPtr GetDlgItem(IntPtr h, int id);
  [DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  static string T(IntPtr h) { var s = new StringBuilder(800); GetWindowText(h, s, 800); return s.ToString(); }
  public static IntPtr Box(int pid) { var f = IntPtr.Zero; EnumWindows((h, l) => { uint p; GetWindowThreadProcessId(h, out p); if (p == pid && IsWindowVisible(h) && GetDlgItem(h, 4) != IntPtr.Zero) { f = h; return false; } return true; }, IntPtr.Zero); return f; }
  public static IntPtr Ask(int pid) { var f = IntPtr.Zero; EnumWindows((h, l) => { uint p; GetWindowThreadProcessId(h, out p); var c = new StringBuilder(50); GetClassName(h, c, 50); if (p == pid && IsWindowVisible(h) && c.ToString() == "#32770" && T(h) != "" && !T(h).Contains(": ")) { f = h; return false; } return true; }, IntPtr.Zero); return f; }
  public static string Says(IntPtr w) { var a = new List<string>(); EnumChildWindows(w, (h, l) => { a.Add(T(h)); return true; }, IntPtr.Zero); return T(w) + " || " + string.Join(" | ", a); }
  public static void Press(IntPtr w, int id) { PostMessage(w, 0x111, (IntPtr)id, GetDlgItem(w, id)); }
}
'@
$t = (Resolve-Path .try/t.exe).Path; $in = Join-Path $env:LOCALAPPDATA "Temp\t"; $in = (New-Item -ItemType Directory -Force (Join-Path $env:USERPROFILE "t place")).FullName
# An app with a window, which notes how it was closed.
Set-Content app.cs 'using System; using System.Windows.Forms; class A { [STAThread] static void Main() { var f = new Form { Text = "the app" }; f.FormClosing += (_, e) => System.IO.File.WriteAllText(Environment.GetEnvironmentVariable("USERPROFILE") + "\\closed", e.CloseReason.ToString()); Application.Run(f); } }'
& "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe /out:app.exe app.cs
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
function Picture($n) { $s = [Windows.Forms.Screen]::PrimaryScreen.Bounds; $p = [Drawing.Bitmap]::new($s.Width, $s.Height); [Drawing.Graphics]::FromImage($p).CopyFromScreen(0, 0, 0, 0, $p.Size); $p.Save("$PWD\$n.png") }
function Lay { Get-Process prism, cyfr-dial -ErrorAction Ignore | Stop-Process -Force; Start-Sleep -Milliseconds 500; Remove-Item "$in\*" -Force; Copy-Item app.exe "$in\prism.exe"; Copy-Item "$env:SystemRoot\System32\ping.exe" "$in\cyfr-dial.exe"; Set-Content "$in\cyfr-dial.licences.txt" "x"; Copy-Item app.exe "$in\uninstall.exe"; $script:was = (Get-FileHash "$in\prism.exe").Hash; Remove-Item "$env:USERPROFILE\closed" -ErrorAction Ignore }
function App { Start-Process "$in\prism.exe"; Start-Sleep 1; (Get-Process prism).Id }
function Dial { (Start-Process "$in\cyfr-dial.exe" "-t 127.0.0.1" -PassThru -WindowStyle Hidden) }
function Reader($file, $for) { $r = Start-Process pwsh "-NoProfile -Command `$f=[IO.File]::Open('$in\$file','Open','Read','Read'); Start-Sleep $for; `$f.Dispose(); Start-Sleep 600" -PassThru -WindowStyle Hidden; Start-Sleep 3; $r }
function How { "changed: $((Get-FileHash "$in\prism.exe").Hash -ne $was); closed: $(Get-Content "$env:USERPROFILE\closed" -ErrorAction Ignore); app runs: $(@(Get-Process prism -ErrorAction Ignore).Count)" }
function Silent($a) { $w = [Diagnostics.Stopwatch]::StartNew(); $r = Start-Process $t "$a /D=$in" -PassThru; $r.WaitForExit(60000) | Out-Null; "  $a ends with {0} after {1:n1} s; $(How)" -f $r.ExitCode, $w.Elapsed.TotalSeconds }
function Box($r) { for ($i = 0; $i -lt 200; $i++) { $b = [Win]::Box($r.Id); if ($b -ne [IntPtr]::Zero) { return $b }; Start-Sleep -Milliseconds 200 }; [IntPtr]::Zero }
"1 nothing is open"; Lay; Silent "/S"
"2 the app and its cyfr-dial run"; Lay; App | Out-Null; $d = Dial; Silent "/S"; "  dial ended: $($d.HasExited)"
foreach ($f in "prism.exe", "cyfr-dial.licences.txt", "uninstall.exe") { "3 $f is read for 4 s more, and the app runs"; Lay; App | Out-Null; $r = Reader $f 7; Silent "/S"; "  reader lives: $(-not $r.HasExited)"; $r.Kill() }
"4 the app is read and never let go, while it runs"; Lay; App | Out-Null; $r = Reader "prism.exe" 600; Silent "/S"; "  reader lives: $(-not $r.HasExited)"; $r.Kill()
"5 the same as the app's own update"; Lay; $r = Reader "prism.exe" 600; $w = [Diagnostics.Stopwatch]::StartNew(); $u = Start-Process $t "/P /UPDATE /D=$in" -PassThru; $b = Box $u; "  after {0:n1} s: {1}" -f $w.Elapsed.TotalSeconds, [Win]::Says($b); Picture "update"; [Win]::Press($b, 2); $u.WaitForExit(8000) | Out-Null; Start-Sleep 2; "  Cancel: gone: $($u.HasExited), ends with $($u.ExitCode); $(How); reader lives: $(-not $r.HasExited)"; $r.Kill()
"6 by hand while the app runs: Cancel, then OK"; Lay; $a = App; $u = Start-Process $t "/D=$in" -PassThru; Start-Sleep 4; $b = [Win]::Ask($u.Id); "  $([Win]::Says($b))"; Picture "asks"; [Win]::Press($b, 2); $u.WaitForExit(8000) | Out-Null; "  Cancel: gone: $($u.HasExited), ends with $($u.ExitCode); $(How); the same app: $((Get-Process prism).Id -eq $a)"
$u = Start-Process $t "/D=$in" -PassThru; Start-Sleep 4; [Win]::Press([Win]::Ask($u.Id), 1); Start-Sleep 5; "  OK: $(How)"; if (-not $u.HasExited) { $u.Kill() }
foreach ($way in "/S _?=$in", "/S") { "7 removed by uninstall.exe $way, while the app runs and is read for 4 s more"; Lay; Silent "/S"; App | Out-Null; $r = Reader "prism.exe" 7; $u = Start-Process "$in\uninstall.exe" $way -PassThru; $u.WaitForExit(60000) | Out-Null; Start-Sleep 9; "  ends with $($u.ExitCode); left: $((Get-ChildItem $in).Name); reader lives: $(-not $r.HasExited)"; $r.Kill() }
