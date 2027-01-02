// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Management;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Automation;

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
  delegate IntPtr Heard(int code, IntPtr what, IntPtr of);
  struct Message { public IntPtr window; public uint what; public IntPtr w, l; public uint time; public Point at; }
  [DllImport("user32")] static extern IntPtr SetWindowsHookEx(int kind, Heard heard, IntPtr module, uint thread);
  [DllImport("user32")] static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr what, IntPtr of);
  [DllImport("user32")] static extern bool PeekMessage(out Message message, IntPtr window, uint first, uint last, uint takes);
  [DllImport("kernel32", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandle(string name);
  [DllImport("user32")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32")] static extern bool AttachThreadInput(uint one, uint other, bool are);
  [DllImport("user32")] static extern IntPtr SetFocus(IntPtr window);
  [DllImport("user32")] static extern bool SetForegroundWindow(IntPtr window);
  [DllImport("user32", CharSet = CharSet.Unicode)] static extern IntPtr CreateWindowEx(uint more, string kind, string title, uint how, int x, int y, int wide, int high, IntPtr over, IntPtr menu, IntPtr module, IntPtr with);
  [DllImport("kernel32")] static extern uint GetCurrentThreadId();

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

  /// Each by its number.
  static readonly Dictionary<string, byte> Keys = new Dictionary<string, byte> {
    { "enter", 0x0D }, { "a", 0x41 }, { "alt", 0x12 }, { "f10", 0x79 }, { "space", 0x20 },
    { "escape", 0x1B }, { "previous", 0x26 }, { "next", 0x28 },
  };

  /// Moves there, and has the left button or the right one go down and up.
  static void Press(Point at, bool left) {
    SetCursorPos(at.x, at.y);
    foreach (var what in left ? new uint[] { 1, 2, 4 } : new uint[] { 1, 8, 16 }) {
      mouse_event(what, 0, 0, 0, UIntPtr.Zero);
      Thread.Sleep(50);
    }
  }

  /// Whose `window` is, and what it is called.
  static string Whose(IntPtr window) {
    uint owner;
    GetWindowThreadProcessId(window, out owner);
    return string.Format("\"{0}\" of {1}", Title(window), Process.GetProcessById((int)owner).ProcessName);
  }

  /// Brings `window` to the front, and says what is there instead where Windows
  /// does not let it. Windows may have let it there and have nothing in front yet,
  /// until the window's own thread is through with something else: that is enough
  /// where it is `let` alone.
  static bool Fronts(IntPtr window, bool let) {
    var was = new IntPtr(-1);
    for (var until = Environment.TickCount + 2000; ; Thread.Sleep(1)) {
      var answer = SetForegroundWindow(window);
      var front = GetForegroundWindow();
      if (front != was) Console.Error.WriteLine("PLANT hand: answered {0}, in front {1} after {2} ms", answer, front == IntPtr.Zero ? "none" : Whose(front), Environment.TickCount - until + 2000);
      was = front;
      if (front == window || (let && front == IntPtr.Zero)) return true;
      if (Environment.TickCount <= until) continue;
      Console.Error.WriteLine("{0} was not let to the front, which is {1}", Whose(window), Whose(front));
      return false;
    }
  }

  /// The processes that `parent` started, by what their command line has.
  static List<uint> Children(uint parent, string with) {
    var all = new List<uint>();
    var asks = "SELECT ProcessId, CommandLine FROM Win32_Process WHERE ParentProcessId = " + parent;
    foreach (var it in new ManagementObjectSearcher(asks).Get())
      if (((string)it["CommandLine"] ?? "").Contains(with)) all.Add((uint)it["ProcessId"]);
    return all;
  }

  /// The button in `window` that is called `name`, as a screen reader finds it.
  static AutomationElement Button(string window, string name) {
    var is_so = new AndCondition(new PropertyCondition(AutomationElement.NameProperty, name), new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Button));
    return AutomationElement.FromHandle(new IntPtr(long.Parse(window))).FindFirst(TreeScope.Descendants, is_so);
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
        Console.WriteLine(Whose(GetAncestor(WindowFromPoint(at), 2)));
        Press(at, said[0] == "press");
        return 0;
      case "front":
        Console.WriteLine(Whose(GetForegroundWindow()));
        return 0;
      case "finds":
        // As a screen reader reads a window that comes, until the key called so is in it.
        while (Button(said[1], said[2]) == null) Thread.Sleep(100);
        return 0;
      case "acts":
        // As Narrator presses, by no hand: the window's key that is called so.
        var button = Button(said[1], said[2]);
        if (button == null) {
          Console.Error.WriteLine("no key is called {0}", said[2]);
          return 1;
        }
        // What Windows says of it, where the press comes to nothing.
        Console.Error.WriteLine("a press by no hand on \"{0}\", enabled {1}, out of sight {2}", said[2], button.Current.IsEnabled, button.Current.IsOffscreen);
        ((InvokePattern)button.GetCurrentPattern(InvokePattern.Pattern)).Invoke();
        return 0;
      case "takes":
        // A window of another program's takes the front for so many milliseconds,
        // and gives it back to the one that had it.
        var had = GetForegroundWindow();
        var takes = CreateWindowEx(8, "STATIC", "another program", 0x90000000, 20, 20, 240, 120, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
        if (!Fronts(takes, false)) return 1;
        Thread.Sleep(int.Parse(said[1]));
        return Fronts(had, true) ? 0 : 1;
      case "old":
        // As before: until Windows has it so.
        var had0 = GetForegroundWindow();
        var takes0 = CreateWindowEx(8, "STATIC", "another program", 0x90000000, 20, 20, 240, 120, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
        if (!Fronts(takes0, false)) return 1;
        Thread.Sleep(int.Parse(said[1]));
        return Fronts(had0, false) ? 0 : 1;
      case "drops":
        // For so many milliseconds the page in front lets go of the keyboard again
        // and again, and its window keeps it, as where a screen reader presses.
        for (var until = Environment.TickCount + int.Parse(said[1]); Environment.TickCount < until; Thread.Sleep(20)) {
          uint process, here = GetCurrentThreadId(), there = GetWindowThreadProcessId(GetForegroundWindow(), out process);
          AttachThreadInput(here, there, true);
          SetFocus(IntPtr.Zero);
          AttachThreadInput(here, there, false);
        }
        return 0;
      case "taskbar":
        // The button that the taskbar has for the program's windows.
        var named = Process.GetProcessById(int.Parse(said[1])).ProcessName;
        var bars = AutomationElement.RootElement.FindAll(TreeScope.Children, new PropertyCondition(AutomationElement.ClassNameProperty, "Shell_TrayWnd"));
        foreach (AutomationElement bar in bars)
          foreach (AutomationElement it in bar.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Button))) {
            Console.Error.WriteLine("{0} ({1})", it.Current.Name, it.Current.AutomationId);
            if (!it.Current.AutomationId.Contains(named)) continue;
            var box = it.Current.BoundingRectangle;
            Press(new Point { x = (int)(box.X + box.Width / 2), y = (int)(box.Y + box.Height / 2) }, true);
            return 0;
          }
        Console.Error.WriteLine("and none of {0}", named);
        return 2;
      case "listens":
        // Which keys go down for so many milliseconds, whoever presses them.
        Heard heard = (code, what, of) => {
          if (code >= 0 && ((long)what & ~4L) == 0x100) Console.WriteLine("key {0}", Marshal.ReadInt32(of));
          return CallNextHookEx(IntPtr.Zero, code, what, of);
        };
        SetWindowsHookEx(13, heard, GetModuleHandle(null), 0);
        Console.WriteLine("listening");
        for (var until = Environment.TickCount + int.Parse(said[1]); Environment.TickCount < until; Thread.Sleep(5)) {
          Message message;
          while (PeekMessage(out message, IntPtr.Zero, 0, 0, 1)) { }
        }
        GC.KeepAlive(heard);
        return 0;
      case "key":
      case "down":
      case "again":
      case "up":
        // One that is held down says so again and again, as it did at first.
        var key = Keys[said[1]];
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
        Console.Error.WriteLine("windows PID, press X Y, menu X Y, key, down, again or up, and a key of Keys, close PID, end PID, front, finds WINDOW NAME, acts WINDOW NAME, takes MS, drops MS, taskbar PID or listens MS");
        return 2;
    }
  }
}
