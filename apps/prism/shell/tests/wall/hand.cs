// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Management;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

// A person's hand and eye on Windows, for tries.rs: what is on the screen, and
// a press, a key and a window's own button as the system's input. And what no
// hand does: the end of a program's pages.
static class Hand {
  delegate bool Each(IntPtr window, IntPtr with);
  struct Box { public int left, top, right, bottom; }
  struct Point { public int x, y; }
  [DllImport("user32")] static extern bool SetProcessDPIAware();
  [DllImport("user32")] static extern bool EnumWindows(Each each, IntPtr with);
  [DllImport("user32")] static extern bool IsWindowVisible(IntPtr window);
  [DllImport("user32")] static extern bool IsIconic(IntPtr window);
  [DllImport("user32")] static extern bool GetWindowRect(IntPtr window, out Box box);
  [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
  [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr window, StringBuilder text, int most);
  [DllImport("user32")] static extern IntPtr WindowFromPoint(Point at);
  [DllImport("user32")] static extern IntPtr GetAncestor(IntPtr window, uint which);
  [DllImport("user32")] static extern IntPtr GetWindow(IntPtr window, uint which);
  [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr window, StringBuilder text, int most);
  [DllImport("user32")] static extern bool PostMessage(IntPtr window, uint message, IntPtr w, IntPtr l);
  [DllImport("user32")] static extern bool SetCursorPos(int x, int y);
  [DllImport("user32")] static extern void mouse_event(uint what, int x, int y, uint data, UIntPtr extra);
  [DllImport("user32")] static extern void keybd_event(byte key, byte scan, uint what, UIntPtr extra);

  /// The windows on the screen of the processes `of`, and what each is called. One
  /// that is put away is visible to Windows, and to nobody else.
  static IEnumerable<KeyValuePair<IntPtr, string>> Windows(ICollection<uint> of) {
    var all = new List<KeyValuePair<IntPtr, string>>();
    EnumWindows((window, _) => {
      Box box; uint process;
      GetWindowThreadProcessId(window, out process);
      if (!of.Contains(process) || !IsWindowVisible(window) || IsIconic(window) || !GetWindowRect(window, out box)) return true;
      if (box.right <= box.left || box.bottom <= box.top) return true;
      all.Add(new KeyValuePair<IntPtr, string>(window, Title(window)));
      return true;
    }, IntPtr.Zero);
    return all;
  }

  static string Title(IntPtr window) {
    var title = new StringBuilder(200);
    GetWindowText(window, title, 200);
    return title.ToString();
  }

  /// What tells a window without a title from another: its class, its size, and
  /// the window that it belongs to.
  static string Whole(IntPtr window) {
    Box box;
    var kind = new StringBuilder(200);
    GetClassName(window, kind, 200);
    GetWindowRect(window, out box);
    return string.Format("\"{0}\" {1} {2}x{3} of \"{4}\"", Title(window), kind,
      box.right - box.left, box.bottom - box.top, Title(GetWindow(window, 4)));
  }

  /// The processes that `parent` started, by what their command line has.
  static List<uint> Children(uint parent, string with) {
    var all = new List<uint>();
    var asks = "SELECT ProcessId, CommandLine FROM Win32_Process WHERE ParentProcessId = " + parent;
    foreach (var it in new ManagementObjectSearcher(asks).Get())
      if (((string)it["CommandLine"] ?? "").Contains(with)) all.Add((uint)it["ProcessId"]);
    return all;
  }

  static int Main(string[] said) {
    SetProcessDPIAware();
    switch (said[0]) {
      case "windows":
        // The engine is a child of the program's.
        var its = Children(uint.Parse(said[1]), "");
        its.Add(uint.Parse(said[1]));
        foreach (var window in Windows(its)) Console.WriteLine("{0} {1}", window.Key, Whole(window.Key));
        return 0;
      case "press":
      case "menu":
        // It moves, and the left button or the right one goes down and up. Whose
        // window that is on is said: the one that has all the others there.
        var at = new Point { x = int.Parse(said[1]), y = int.Parse(said[2]) };
        var under = GetAncestor(WindowFromPoint(at), 2);
        uint owner;
        GetWindowThreadProcessId(under, out owner);
        Console.WriteLine("\"{0}\" of {1}", Title(under), Process.GetProcessById((int)owner).ProcessName);
        SetCursorPos(at.x, at.y);
        foreach (var what in said[0] == "press" ? new uint[] { 1, 2, 4 } : new uint[] { 1, 8, 16 }) {
          mouse_event(what, 0, 0, 0, UIntPtr.Zero);
          Thread.Sleep(50);
        }
        return 0;
      case "key":
      case "down":
      case "again":
      case "up":
        // One that is held down says so again and again, as it did at first.
        var key = said[1] == "enter" ? (byte)0x0D : said[1] == "escape" ? (byte)0x1B : (byte)0x41;
        if (said[0] != "up") keybd_event(key, 0, 0, UIntPtr.Zero);
        if (said[0] == "key" || said[0] == "up") keybd_event(key, 0, 2, UIntPtr.Zero);
        return 0;
      case "close":
        // What the button in its corner says to a window that has one.
        foreach (var window in Windows(new[] { uint.Parse(said[1]) }))
          if (window.Value != "") PostMessage(window.Key, 0x10, IntPtr.Zero, IntPtr.Zero);
        return 0;
      case "end":
        // The pages' processes are children of the engine's.
        foreach (var engine in Children(uint.Parse(said[1]), "msedgewebview2"))
          foreach (var page in Children(engine, "--type=renderer")) Process.GetProcessById((int)page).Kill();
        return 0;
      default:
        Console.Error.WriteLine("windows PID, press X Y, menu X Y, key, down, again or up, and a or enter, close PID or end PID");
        return 2;
    }
  }
}
