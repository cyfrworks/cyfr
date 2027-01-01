// Says each thing Windows tells of menus, of the front, and of top-level windows, with the time.
use std::time::{SystemTime, UNIX_EPOCH};
use windows::Win32::Foundation::*;
use windows::Win32::System::Threading::*;
use windows::Win32::UI::Accessibility::*;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::*;
fn whose(w: HWND) -> String {
    unsafe {
        let mut id = 0; GetWindowThreadProcessId(w, Some(&mut id));
        let mut t = [0u16; 100]; let n = GetWindowTextW(w, &mut t) as usize; let mut c = [0u16; 100]; let k = GetClassNameW(w, &mut c) as usize;
        let mut path = [0u16; 400]; let mut size = 400;
        let of = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, id).and_then(|p| { let r = QueryFullProcessImageNameW(p, PROCESS_NAME_WIN32, PWSTR(path.as_mut_ptr()), &mut size); let _ = CloseHandle(p); r }).map(|()| String::from_utf16_lossy(&path[..size as usize])).unwrap_or_default();
        format!("{}:{}({}) {:?}", of.rsplit('\\').next().unwrap(), String::from_utf16_lossy(&t[..n]), String::from_utf16_lossy(&c[..k]), w.0)
    }
}
extern "system" fn hears(_: HWINEVENTHOOK, event: u32, w: HWND, object: i32, child: i32, _: u32, _: u32) {
    let what = match event {
        EVENT_SYSTEM_FOREGROUND => "FRONT", EVENT_SYSTEM_MENUSTART => "menu start", EVENT_SYSTEM_MENUEND => "menu end", EVENT_SYSTEM_MENUPOPUPSTART => "popup start", EVENT_SYSTEM_MENUPOPUPEND => "popup end",
        EVENT_OBJECT_INVOKED => "INVOKED", EVENT_SYSTEM_CAPTURESTART => "capture", EVENT_SYSTEM_CAPTUREEND => "capture end",
        EVENT_OBJECT_CREATE | EVENT_OBJECT_DESTROY | EVENT_OBJECT_SHOW | EVENT_OBJECT_HIDE if object == 0 && child == 0 => {
            if unsafe { GetAncestor(w, GA_ROOT) } != w && event != EVENT_OBJECT_DESTROY { return; }
            match event { EVENT_OBJECT_CREATE => "create", EVENT_OBJECT_DESTROY => "destroy", EVENT_OBJECT_SHOW => "show", _ => "hide" }
        }
        EVENT_OBJECT_FOCUS => "focus", EVENT_OBJECT_STATECHANGE if object == 0 => "state",
        _ => return,
    };
    let its = whose(w);
    if !(its.starts_with("prism") || its.starts_with("msedge") || its.starts_with("Cred") || what == "FRONT" || what == "INVOKED") { return; }
    println!("{} {what} {its} {object} {child}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis());
}
fn main() {
    unsafe {
        for (from, to) in [(3, 9), (0x8000, 0x8005), (0x800A, 0x800A), (0x8013, 0x8013)] { let it = SetWinEventHook(from, to, None, Some(hears), 0, 0, WINEVENT_OUTOFCONTEXT); assert!(!it.is_invalid()); }
        let mut message = MSG::default();
        while GetMessageW(&mut message, None, 0, 0).as_bool() { DispatchMessageW(&message); }
    }
}
