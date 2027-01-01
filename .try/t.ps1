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
  public static string Says(IntPtr w) { var a = new List<string>(); EnumChildWindows(w, (h, l) => { a.Add(T(h)); return true; }, IntPtr.Zero); return T(w) + " || " + string.Join(" | ", a); }
  public static void Press(IntPtr w, int id) { PostMessage(w, 0x111, (IntPtr)id, GetDlgItem(w, id)); }
}
'@
$t = (Resolve-Path .try/t.exe).Path; $in = Join-Path $env:TEMP "t"; $other = Join-Path $env:TEMP "other"
mkdir -Force $in, $other | Out-Null
function Lay { Copy-Item "$env:SystemRoot\System32\ping.exe" "$in\cyfr-dial.exe" -Force }
Copy-Item "$env:SystemRoot\System32\ping.exe" "$other\cyfr-dial.exe" -Force
$stays = Start-Process "$other\cyfr-dial.exe" "-t 127.0.0.1" -PassThru -WindowStyle Hidden
function Timed($args_) { $w = [Diagnostics.Stopwatch]::StartNew(); $r = Start-Process $t $args_ -PassThru -Wait; "{0}: ends with {1} after {2:n1} s, file there: {3}" -f "$args_", $r.ExitCode, $w.Elapsed.TotalSeconds, (Test-Path "$in\cyfr-dial.exe") }
"nothing has it open"; Lay; Timed "/S"
"one runs without its app"; Lay; $own = Start-Process "$in\cyfr-dial.exe" "-t 127.0.0.1" -PassThru -WindowStyle Hidden; Timed "/S"; "  it has ended: $($own.HasExited)"
"another program reads it, and lets go after 4 s"; Lay; $reader = Start-Process pwsh "-NoProfile -Command `$f=[IO.File]::Open('$in\cyfr-dial.exe','Open','Read','Read'); Start-Sleep 7; `$f.Dispose(); Start-Sleep 600" -PassThru -WindowStyle Hidden; Start-Sleep 3; Timed "/S"; "  the reader goes on: $(-not $reader.HasExited)"
"another program reads it and lets go never"; Lay; $f = [IO.File]::Open("$in\cyfr-dial.exe", "Open", "Read", "Read"); Timed "/S"; "  this one goes on"
"the same, with a window"; $r = Start-Process $t -PassThru
for ($i = 0; $i -lt 200 -and ($b = [Win]::Box($r.Id)) -eq [IntPtr]::Zero; $i++) { Start-Sleep -Milliseconds 200 }
if ($b -eq [IntPtr]::Zero) { "  no message" } else { "  after {0:n1} s: {1}" -f ($i / 5), [Win]::Says($b) }
Add-Type -AssemblyName System.Windows.Forms, System.Drawing; $s = [Windows.Forms.Screen]::PrimaryScreen.Bounds; $p = [Drawing.Bitmap]::new($s.Width, $s.Height); [Drawing.Graphics]::FromImage($p).CopyFromScreen(0, 0, 0, 0, $p.Size); $p.Save("$PWD\box.png")
$f.Dispose(); [Win]::Press($b, 4); Start-Sleep 3; "  Retry, once it let go: file there: $(Test-Path "$in\cyfr-dial.exe")"
"the one in another folder goes on: $(-not $stays.HasExited)"
$stays.Kill(); $reader.Kill(); if (-not $r.HasExited) { $r.Kill() }
