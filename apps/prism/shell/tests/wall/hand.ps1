# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# A person's hand and eye on Windows, for wall.rs: what is on the screen, and a
# press, a key and a window's own button as the system's input. And what no hand
# does: the end of a program's pages.
param([string]$what, [int]$x, [int]$y)
$ErrorActionPreference = 'Stop'
Add-Type @'
using System; using System.Text; using System.Collections.Generic; using System.Runtime.InteropServices;
public static class Hand {
  delegate bool Each(IntPtr window, IntPtr with);
  struct Box { public int left, top, right, bottom; }
  [DllImport("user32")] static extern bool SetProcessDPIAware();
  [DllImport("user32")] static extern bool EnumWindows(Each each, IntPtr with);
  [DllImport("user32")] static extern bool IsWindowVisible(IntPtr window);
  [DllImport("user32")] static extern bool GetWindowRect(IntPtr window, out Box box);
  [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
  [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr window, StringBuilder text, int most);
  [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr window, StringBuilder text, int most);
  [DllImport("user32")] static extern bool PostMessage(IntPtr window, uint message, IntPtr w, IntPtr l);
  [DllImport("user32")] static extern bool SetCursorPos(int x, int y);
  [DllImport("user32")] static extern void mouse_event(uint what, int x, int y, uint data, UIntPtr extra);
  [DllImport("user32")] static extern void keybd_event(byte key, byte scan, uint what, UIntPtr extra);
  static Hand() { SetProcessDPIAware(); }
  static string Title(IntPtr window) {
    var title = new StringBuilder(200);
    GetWindowText(window, title, 200);
    return title.ToString();
  }
  static List<KeyValuePair<IntPtr, uint>> All() {
    var all = new List<KeyValuePair<IntPtr, uint>>();
    EnumWindows((window, _) => {
      Box box; uint process;
      GetWindowThreadProcessId(window, out process);
      if (IsWindowVisible(window) && GetWindowRect(window, out box) && box.right > box.left && box.bottom > box.top)
        all.Add(new KeyValuePair<IntPtr, uint>(window, process));
      return true;
    }, IntPtr.Zero);
    return all;
  }
  public static void Windows() {
    foreach (var it in All()) {
      var kind = new StringBuilder(200);
      GetClassName(it.Key, kind, 200);
      Console.WriteLine("{0} {1} {2} {3}", it.Key, it.Value, kind, Title(it.Key));
    }
  }
  public static void Press(int x, int y) {
    SetCursorPos(x, y);
    foreach (var what in new uint[] { 1, 2, 4 }) { mouse_event(what, 0, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(50); }
  }
  public static void Key() { foreach (var what in new uint[] { 0, 2 }) keybd_event(0x41, 0, what, UIntPtr.Zero); }
  // What the button in a window's corner says to it, where there is one.
  public static void Close(int process) {
    foreach (var it in All()) if (it.Value == process && Title(it.Key) != "") PostMessage(it.Key, 0x10, IntPtr.Zero, IntPtr.Zero);
  }
}
'@
switch ($what) {
  'windows' { [Hand]::Windows() }
  'press' { [Hand]::Press($x, $y) }
  'key' { [Hand]::Key() }
  'close' { [Hand]::Close($x) }
  # The pages' processes are children of the engine's, and that is the program's.
  'end' {
    $all = Get-CimInstance Win32_Process -Filter "Name='msedgewebview2.exe'"
    $engine = $all | Where-Object ParentProcessId -EQ $x
    $all | Where-Object { $_.ParentProcessId -in $engine.ProcessId -and $_.CommandLine -match '--type=renderer' } |
      ForEach-Object { Stop-Process -Force -Id $_.ProcessId }
  }
  default { throw 'windows, press X Y, key, close PID or end PID' }
}
