// What Windows has of every window of so many processes: each with its box, whether it is out of sight, and how it is told.
using System.Diagnostics;
using System.Windows.Automation;

var live = AutomationProperty.LookupById(30135);
Console.WriteLine($"== live is {live?.ProgrammaticName ?? "unknown"}");
var ids = Process.GetProcessesByName(args[0]).Select(it => it.Id).ToHashSet();
void Looks(AutomationElement at, int deep, TreeWalker by)
{
    try
    {
        var it = at.Current;
        object told = live == null ? "?" : at.GetCurrentPropertyValue(live, true);
        Console.WriteLine($"== {new string(' ', deep * 2)}{it.ControlType.ProgrammaticName.Split('.')[1]} \"{it.Name}\" box {it.BoundingRectangle} off {it.IsOffscreen} live {(told == AutomationElement.NotSupported ? "-" : told)} enabled {it.IsEnabled} content {it.IsContentElement} control {it.IsControlElement}");
        for (var child = by.GetFirstChild(at); child != null; child = by.GetNextSibling(child)) Looks(child, deep + 1, by);
    }
    catch (Exception why) { Console.WriteLine($"== {new string(' ', deep * 2)}! {why.GetType().Name}: {why.Message}"); }
}
foreach (AutomationElement window in AutomationElement.RootElement.FindAll(TreeScope.Children, Condition.TrueCondition))
    if (ids.Contains(window.Current.ProcessId)) Looks(window, 0, TreeWalker.RawViewWalker);
