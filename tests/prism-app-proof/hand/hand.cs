// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person at Windows, as `hand.py` is one at a Linux desktop, and told and
// answering the same way: they read what its programs tell assistive programs
// is on the screen, move the mouse there, press, and type. A role goes by the
// name that it has there. Beside that it says what Windows itself says of the
// screen, and has it locked.
//
//   ["windows"]    every window that came to be on the screen so far, by whose
//                  it is and what it is called
//   ["locked"]     whether Windows says that the session is locked
//   ["locks"]      locks it, as the key for it does
//   ["writes", TEXT]
//                  types TEXT, wherever it goes
//   ["picture", FILE]
//                  has a picture of the screen in FILE
//   ["unheld"]     of each page's process of the app's, what does not hold it
//   ["before"]     whose window is in front, and whose lies where the mouse is,
//                  each with what it is called
//   ["presses", PROGRAM, ROLE, NAME, WINDOW]
//                  presses it in the window that is called WINDOW, and in no other
//   ["lies", PROGRAM, ROLE, NAME]
//                  whether it is in the window in front, with nothing over it
//   ["focused"]    what the thing is called that has the keyboard
//   ["is read"]    whether a screen reader says that it reads to them
//
// The lock's own desktop takes keys from the system alone. So the same program
// is started once more by the system, and starts itself there:
//
//   hand.exe into SESSION FILE    as the system: goes to the lock of SESSION
//   hand.exe opens FILE           there: types the password that FILE holds

using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Windows.Automation;

class Never(string what) : Exception(what);

record Thing(string Role, string Text, int X, int Y, int Wide, int High);

static class Hand
{
    const double Within = 20;
    /// How long something has stood there before its person has read it. What
    /// the app asks takes no press that comes sooner than that.
    const double Read = 0.7;

    // ── what is on the screen ─────────────────────────────────

    static readonly Dictionary<ControlType, string> Roles = new()
    {
        [ControlType.Button] = "button", [ControlType.Edit] = "entry", [ControlType.Image] = "image", [ControlType.Hyperlink] = "link",
        [ControlType.Text] = "text", [ControlType.Window] = "frame", [ControlType.Document] = "document web",
        [ControlType.StatusBar] = "status bar",
    };

    static string RoleOf(AutomationElement of)
    {
        if (of.Cached.IsPassword) return "password text";
        return of.Cached.LocalizedControlType switch
        {
            "heading" => "heading",
            "dialog" => "dialog",
            var its => Roles.GetValueOrDefault(of.Cached.ControlType, its),
        };
    }

    /// What it is called, or else what it says. Of a field it is both.
    static string Said(AutomationElement of, string role)
    {
        var name = of.Cached.Name ?? "";
        if (role is "entry" && of.GetCachedPropertyValue(ValuePattern.ValueProperty, true) is string holds && !name.Contains(holds)) name += " " + holds;
        return string.Join(' ', name.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
    }

    static HashSet<int> Programs(string name) =>
        name == "*" ? [.. Process.GetProcesses().Where(it => it.ProcessName != "prism").Select(it => it.Id)] : [.. Process.GetProcessesByName(name).Select(it => it.Id)];

    /// Every window there is. Where one goes as they are looked through, they are looked through again.
    static AutomationElementCollection Windows()
    {
        while (true)
        {
            try { return AutomationElement.RootElement.FindAll(TreeScope.Children, Condition.TrueCondition); }
            catch (Exception why) when (why is ElementNotAvailableException or COMException) { Thread.Sleep(20); }
        }
    }

    /// Everything of `name` that is showing, each before what it holds: of its windows that are called `called`, where that is said.
    static List<Thing> Things(string name, string? called = null)
    {
        var found = new List<Thing>();
        var asks = new CacheRequest { TreeScope = TreeScope.Subtree, TreeFilter = Automation.ControlViewCondition, AutomationElementMode = AutomationElementMode.None };
        foreach (var property in new[] { AutomationElement.NameProperty, AutomationElement.ControlTypeProperty, AutomationElement.LocalizedControlTypeProperty, AutomationElement.BoundingRectangleProperty, AutomationElement.IsOffscreenProperty, AutomationElement.IsPasswordProperty, ValuePattern.ValueProperty })
            asks.Add(property);
        void Looks(AutomationElement at, string within)
        {
            var role = RoleOf(at);
            // What stands in a window's bar of menus is a menu, closed or open.
            if (within is "menu bar" && role is "menu item") role = "menu";
            var box = at.Cached.BoundingRectangle;
            // What a page says to whoever does not see it stands in a status, and may be out of sight.
            if (!box.IsEmpty && box.Width > 0 && box.Height > 0 && (within is "status bar" || !at.Cached.IsOffscreen))
            {
                found.Add(new(role, Said(at, role), (int)(box.X + box.Width / 2), (int)(box.Y + box.Height / 2), (int)box.Width, (int)box.Height));
            }
            foreach (AutomationElement child in at.CachedChildren) Looks(child, role);
        }
        var programs = Programs(name);
        foreach (AutomationElement window in Windows())
        {
            for (var again = true; again;)
            {
                again = false;
                try { if (programs.Contains(window.Current.ProcessId) && (called is null || window.Current.Name == called)) Looks(window.GetUpdatedCache(asks), ""); }
                catch (Exception why) when (why is ElementNotAvailableException or COMException) { }
                // What Windows' own reader comes to where the window changed as it was read.
                catch (IndexOutOfRangeException) { again = true; Thread.Sleep(20); }
            }
        }
        return found;
    }

    static string Shows(string name) => string.Join('\n', Things(name).Where(it => it.Text != "").Select(it => $"{it.Role}: {it.Text}"));

    /// What `look` finds, once it has found the same for as long as it takes to read.
    static T Until<T>(string what, Func<T?> look) where T : class
    {
        var (end, since) = (Stopwatch.StartNew(), Stopwatch.StartNew());
        T? before = null;
        while (end.Elapsed.TotalSeconds < Within)
        {
            var found = look();
            if (!Equals(found, before)) { before = found; since.Restart(); }
            if (found != null && since.Elapsed.TotalSeconds >= Read) return found;
            Thread.Sleep(100);
        }
        throw new Never(what);
    }

    // ── the mouse and the keyboard ────────────────────────────

    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern void mouse_event(uint flags, int x, int y, int data, nuint extra);
    [DllImport("user32.dll")] static extern void keybd_event(byte key, byte scan, uint flags, nuint extra);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern short VkKeyScanW(char letter);

    static void Press(int x, int y)
    {
        SetCursorPos(x, y);
        mouse_event(1, 0, 0, 0, 0);
        Thread.Sleep(100);
        mouse_event(2, 0, 0, 0, 0);
        Thread.Sleep(60);
        mouse_event(4, 0, 0, 0, 0);
        Thread.Sleep(60);
    }

    static void Key(byte key, params byte[] held)
    {
        foreach (var one in held) keybd_event(one, 0, 0, 0);
        keybd_event(key, 0, 0, 0);
        Thread.Sleep(20);
        keybd_event(key, 0, 2, 0);
        foreach (var one in held) keybd_event(one, 0, 2, 0);
        Thread.Sleep(20);
    }

    static void Writes(string text)
    {
        foreach (var letter in text)
        {
            var key = VkKeyScanW(letter);
            if (key == -1) throw new Never("a key for a letter");
            Key((byte)key, (key & 0x100) != 0 ? [0x10] : []);
        }
    }

    static readonly Dictionary<string, byte> Held = new() { ["alt"] = 0x12, ["ctrl"] = 0x11, ["win"] = 0x5B };

    /// Keys by their names, each with all that is held beside it, for as many as follow: `alt+F4`, `alt+Tab+Tab`, `win+ctrl+Return`.
    static void Keys(IEnumerable<string> names)
    {
        foreach (var name in names)
        {
            var parts = name.Split('+');
            byte[] held = [.. parts.TakeWhile(Held.ContainsKey).Select(it => Held[it])];
            foreach (var one in held) keybd_event(one, 0, 0, 0);
            foreach (var part in parts[held.Length..]) Key(part switch { "Return" => 0x0D, "Escape" => 0x1B, "Tab" => 0x09, "F4" => 0x73, _ => (byte)VkKeyScanW(part[0]) });
            foreach (var one in held) keybd_event(one, 0, 2, 0);
            Thread.Sleep(20);
        }
    }

    static void Presses(string name, string role, string called, string? window = null)
    {
        // What unfolds by a press is a button to Windows.
        if (role == "summary") role = "button";
        // A field's name goes on with what stands in it, and so does one that is told with … at its end.
        var goesOn = role == "entry" || called.EndsWith('…');
        var at = Until($"the {role} \"{called}\" of {name}", () => Things(name, window).Find(it => it.Role == role && (it.Text == called || goesOn && it.Text.StartsWith(called.TrimEnd('…')))));
        Press(at.X, at.Y);
    }

    /// Has it pressed by no hand, as Narrator has it.
    static long Acts(string name, string role, string called)
    {
        var what = $"the {role} \"{called}\" of {name}";
        Until(what, () => Things(name).Find(it => it.Role == role && it.Text == called));
        var its = new AndCondition(new PropertyCondition(AutomationElement.NameProperty, called), new PropertyCondition(AutomationElement.ControlTypeProperty, Roles.First(it => it.Value == role).Key));
        var programs = Programs(name);
        foreach (AutomationElement window in Windows())
        {
            if (!programs.Contains(window.Current.ProcessId) || window.FindFirst(TreeScope.Descendants, its) is not { } found) continue;
            var press = (InvokePattern)found.GetCurrentPattern(InvokePattern.Pattern);
            var clock = Stopwatch.StartNew();
            press.Invoke();
            return clock.ElapsedMilliseconds;
        }
        throw new Never($"a press of {what} by no hand");
    }

    // ── the screen, from outside ──────────────────────────────

    delegate bool Each(nint window, nint with);
    [DllImport("user32.dll")] static extern bool EnumWindows(Each each, nint with);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(nint window);
    [DllImport("user32.dll")] static extern nint GetAncestor(nint window, uint which);
    [DllImport("user32.dll")] static extern bool GetWindowRect(nint window, out Rect rect);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(nint window, out int process);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(nint window, StringBuilder text, int most);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(nint window, StringBuilder text, int most);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(nint window, int what, out int value, int size);
    struct Rect { public int Left, Top, Right, Bottom; }

    /// What a Windows desktop is furnished with: none of it is anybody's window.
    static readonly HashSet<string> Furniture = ["explorer", "StartMenuExperienceHost", "SearchHost", "ShellExperienceHost", "TextInputHost", "conhost", "WindowsTerminal", "SystemSettings", "LockApp", "WWAHost"];

    static List<(nint Window, string Whose)> OnScreen()
    {
        var found = new List<(nint, string)>();
        EnumWindows((window, _) =>
        {
            if (!IsWindowVisible(window) || !GetWindowRect(window, out var rect) || rect.Right <= rect.Left || rect.Bottom <= rect.Top) return true;
            // One that became part of another as they were looked through, such as
            // the page of a card in the card's window, is none of its own.
            if (GetAncestor(window, 2) != window) return true;
            if (DwmGetWindowAttribute(window, 14, out var cloaked, 4) == 0 && cloaked != 0) return true;
            GetWindowThreadProcessId(window, out var id);
            string whose;
            try { whose = Process.GetProcessById(id).ProcessName; } catch (Exception why) when (why is ArgumentException or InvalidOperationException) { return true; }
            if (Furniture.Contains(whose)) return true;
            var (title, kind) = (new StringBuilder(200), new StringBuilder(200));
            GetWindowTextW(window, title, 200);
            GetClassNameW(window, kind, 200);
            found.Add((window, $"{whose}: {title} ({kind})"));
            return true;
        }, 0);
        return found;
    }

    [DllImport("user32.dll")] static extern nint GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool GetCursorPos(out Point at);
    [DllImport("user32.dll")] static extern nint WindowFromPoint(Point at);
    struct Point { public int X, Y; }

    /// Whether a press in the middle of it would come to it, as it stands on the screen now.
    static bool Lies(string name, string role, string called)
    {
        var its = Until($"the {role} \"{called}\" of {name}", () => Things(name).Find(it => it.Role == role && it.Text == called));
        var window = GetAncestor(WindowFromPoint(new() { X = its.X, Y = its.Y }), 2);
        GetWindowThreadProcessId(window, out var id);
        if (window != GetForegroundWindow() || !Programs(name).Contains(id)) return false;
        var kind = Roles.First(it => it.Value == role).Key;
        for (var at = AutomationElement.FromPoint(new(its.X, its.Y)); at is not null; at = TreeWalker.ControlViewWalker.GetParent(at))
            if (at.Current.ControlType == kind && at.Current.Name == called) return true;
        return false;
    }

    static object Before()
    {
        static string Whose(nint window)
        {
            if (window == 0) return "nobody: nothing";
            window = GetAncestor(window, 2);
            GetWindowThreadProcessId(window, out var id);
            var title = new StringBuilder(200);
            GetWindowTextW(window, title, 200);
            try { return $"{Process.GetProcessById(id).ProcessName}: {title}"; } catch (ArgumentException) { return $"one that ended: {title}"; }
        }
        GetCursorPos(out var mouse);
        return new { front = Whose(GetForegroundWindow()), under = Whose(WindowFromPoint(mouse)) };
    }

    [DllImport("user32.dll")] static extern bool SystemParametersInfoW(uint what, uint with, out bool answer, uint how);

    static string Focused()
    {
        try { return AutomationElement.FocusedElement?.Current.Name ?? ""; }
        catch (Exception why) when (why is ElementNotAvailableException or COMException) { return ""; }
    }

    static readonly List<string> Came = [];

    /// Notes every window that comes to be there, however short.
    static void Watches()
    {
        var known = new HashSet<nint>();
        while (true)
        {
            var now = OnScreen();
            lock (Came) foreach (var (window, whose) in now) if (known.Add(window)) Came.Add(whose);
            known.IntersectWith(now.Select(it => it.Window));
            Thread.Sleep(5);
        }
    }

    // ── what holds the app's pages ────────────────────────────

    [DllImport("kernel32.dll", SetLastError = true)] static extern nint OpenProcess(uint access, bool inherit, int id);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(nint handle);
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(nint process, int what, nint into, int size, out int needed);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(nint process, uint access, out nint token);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool GetTokenInformation(nint token, int what, nint into, int size, out int needed);
    [DllImport("advapi32.dll")] static extern nint GetSidSubAuthorityCount(nint sid);
    [DllImport("advapi32.dll")] static extern nint GetSidSubAuthority(nint sid, int nth);

    static (int Parent, string Line) Told(nint process)
    {
        var into = Marshal.AllocHGlobal(65536);
        try
        {
            var parent = NtQueryInformationProcess(process, 0, into, 6 * nint.Size, out _) == 0 ? (int)Marshal.ReadIntPtr(into, 5 * nint.Size) : 0;
            var line = NtQueryInformationProcess(process, 60, into, 65536, out _) == 0 ? Marshal.PtrToStringUni(Marshal.ReadIntPtr(into, nint.Size), Marshal.ReadInt16(into) / 2) : "";
            return (parent, line);
        }
        finally { Marshal.FreeHGlobal(into); }
    }

    /// The integrity a process has: below 0x2000 it writes to nothing of its person's.
    static int Integrity(nint process)
    {
        if (!OpenProcessToken(process, 8, out var token)) throw new Win32Exception();
        var into = Marshal.AllocHGlobal(256);
        try
        {
            if (!GetTokenInformation(token, 25, into, 256, out _)) throw new Win32Exception();
            var sid = Marshal.ReadIntPtr(into);
            return Marshal.ReadInt32(GetSidSubAuthority(sid, Marshal.ReadByte(GetSidSubAuthorityCount(sid)) - 1));
        }
        finally { Marshal.FreeHGlobal(into); CloseHandle(token); }
    }

    static List<string> Unheld()
    {
        var known = new Dictionary<int, (int Parent, string Line, int Integrity)>();
        foreach (var one in Process.GetProcessesByName("msedgewebview2").Concat(Process.GetProcessesByName("prism")))
        {
            var process = OpenProcess(0x1000, false, one.Id);
            if (process == 0) continue;
            var (parent, line) = Told(process);
            known[one.Id] = (parent, line, Integrity(process));
            CloseHandle(process);
        }
        var app = Programs("prism");
        bool IsIts(int id) { for (var n = 0; n < 8 && known.TryGetValue(id, out var it); n++) { if (app.Contains(id)) return true; id = it.Parent; } return app.Contains(id); }
        return [.. known.Where(it => it.Value.Line.Contains("--type=renderer") && IsIts(it.Key)).Select(it => it.Value.Integrity < 0x2000 ? "" : "an integrity below its person's")];
    }

    // ── the lock ──────────────────────────────────────────────

    [DllImport("user32.dll", SetLastError = true)] static extern bool LockWorkStation();
    [DllImport("wtsapi32.dll", SetLastError = true)] static extern bool WTSQuerySessionInformationW(nint server, int session, int what, out nint into, out int size);
    [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(nint memory);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool DuplicateTokenEx(nint token, uint access, nint security, int level, int kind, out nint made);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SetTokenInformation(nint token, int what, ref int value, int size);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CreateProcessAsUserW(nint token, string? program, StringBuilder line, nint its, nint threads, bool inherit, uint flags, nint environment, string? folder, ref Startup startup, out Begun begun);
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Startup { public int Size; public string? Reserved, Desktop, Title; public int X, Y, Width, Height, Columns, Rows, Fill, Flags; public short Show, More; public nint Bytes, In, Out, Error; }
    struct Begun { public nint Process, Thread; public int ProcessId, ThreadId; }

    static bool IsLocked()
    {
        if (!WTSQuerySessionInformationW(0, Process.GetCurrentProcess().SessionId, 25, out var into, out _)) throw new Win32Exception();
        // WTSINFOEX of level 1: the session, its state, and its flags, of which 0 is locked.
        var flags = Marshal.ReadInt32(into, 16);
        WTSFreeMemory(into);
        return flags == 0;
    }

    /// As the system: starts this program once more, at the lock's own desktop of `session`.
    static void Into(int session, string file)
    {
        if (!OpenProcessToken(-1, 0x02000000, out var own) || !DuplicateTokenEx(own, 0x02000000, 0, 2, 1, out var token) || !SetTokenInformation(token, 12, ref session, 4)) throw new Win32Exception();
        var startup = new Startup { Size = Marshal.SizeOf<Startup>(), Desktop = @"winsta0\winlogon" };
        if (!CreateProcessAsUserW(token, null, new StringBuilder($"\"{Environment.ProcessPath}\" opens \"{file}\""), 0, 0, false, 0x08000000, 0, null, ref startup, out _)) throw new Win32Exception();
    }

    static void Pictured(string file)
    {
        var screen = System.Windows.Forms.SystemInformation.VirtualScreen;
        using var picture = new System.Drawing.Bitmap(screen.Width, screen.Height);
        using (var into = System.Drawing.Graphics.FromImage(picture)) into.CopyFromScreen(screen.Left, screen.Top, 0, 0, picture.Size);
        picture.Save(file);
    }

    /// At the lock: a key puts its picture away, and is taken out again where the password's field had it already. Where that does not open it, what the lock says is pictured beside FILE.
    static void Opens(string file)
    {
        Key(0x20);
        Thread.Sleep(3000);
        Key(0x08);
        Key(0x08);
        Writes(File.ReadAllText(file).Trim());
        Thread.Sleep(300);
        Key(0x0D);
        Thread.Sleep(3000);
        if (IsLocked()) Pictured(file + ".png");
    }

    // ── one thing after another ───────────────────────────────

    static object? Does(string what, string[] rest)
    {
        switch (what)
        {
            case "shows": return Shows(rest[0]);
            case "sees": Until($"\"{rest[1]}\" in {rest[0]}", () => Things(rest[0]).Exists(it => it.Text.Contains(rest[1])) ? "it" : null); break;
            case "presses": Presses(rest[0], rest[1], rest[2], rest.ElementAtOrDefault(3)); break;
            case "lies": return Lies(rest[0], rest[1], rest[2]);
            case "acts": return Acts(rest[0], rest[1], rest[2]);
            case "types": Presses(rest[0], rest[1], rest[2]); Writes(rest[3]); break;
            case "measures":
                var of = Until($"the {rest[1]} \"{rest[2]}\" of {rest[0]}", () => Things(rest[0]).Find(it => it.Role == rest[1] && it.Text == rest[2]));
                return new[] { of.X - of.Wide / 2, of.Y - of.High / 2, of.Wide, of.High };
            case "scrolls":
                var at = Until($"a dialog of {rest[0]}", () => Things(rest[0]).Find(it => it.Role == "dialog"));
                SetCursorPos(at.X, at.Y);
                for (var n = 0; n < 20; n++) { mouse_event(0x800, 0, 0, -120, 0); Thread.Sleep(20); }
                break;
            case "keys": Keys(rest); break;
            case "writes": Writes(rest[0]); break;
            // As the taskbar does, whose own menu no hand finds by its name.
            case "closes":
                foreach (AutomationElement window in Windows())
                    if (Programs(rest[0]).Contains(window.Current.ProcessId) && window.Current.Name != "" && window.TryGetCurrentPattern(WindowPattern.Pattern, out var its))
                        ((WindowPattern)its).Close();
                break;
            case "windows": lock (Came) return Came.ToArray();
            case "unheld": return Unheld();
            case "before": return Before();
            case "focused": return Focused();
            case "is read": return SystemParametersInfoW(0x46, 0, out var isRead, 0) && isRead;
            case "picture": Pictured(rest[0]); break;
            case "locked": return IsLocked();
            case "locks": if (!LockWorkStation()) throw new Win32Exception(); break;
            default: throw new Never($"a hand that {what}");
        }
        return null;
    }

    static void Main(string[] args)
    {
        SetProcessDPIAware();
        if (args is ["into", var session, var into]) { Into(int.Parse(session), into); return; }
        if (args is ["opens", var opens]) { Opens(opens); return; }
        new Thread(Watches) { IsBackground = true }.Start();
        Console.OutputEncoding = Console.InputEncoding = new UTF8Encoding(false);
        while (Console.ReadLine() is { } line)
        {
            var asked = JsonSerializer.Deserialize<string[]>(line)!;
            object answer;
            try { answer = new { did = Does(asked[0], asked[1..]) }; }
            // What Windows refuses is said as well, and it goes on.
            catch (Exception why) when (why is Never or ExternalException or InvalidOperationException or ElementNotAvailableException) { answer = new { never = why.Message }; }
            Console.WriteLine(JsonSerializer.Serialize(answer));
        }
    }
}
