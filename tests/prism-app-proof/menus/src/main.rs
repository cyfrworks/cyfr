// A page with a button, and a menu that comes up as it is pressed, made of what the app's is made of; each opening by the next of several ways.
use std::cell::RefCell;
use muda::{ContextMenu as _, Menu, MenuEvent, MenuItem, CheckMenuItem, PredefinedMenuItem, dpi::PhysicalPosition};
use tao::{dpi::LogicalSize, event::{Event, WindowEvent}, event_loop::{ControlFlow, EventLoopBuilder}, platform::windows::WindowExtWindows as _, window::WindowBuilder};
use windows::Win32::Foundation::*;
use windows::Win32::System::Threading::{AttachThreadInput, GetCurrentThreadId};
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::BOOL;
const WAYS: [&str; 7] = ["moved", "moved-late", "moved-apart", "moved-focus", "moved-shut", "quiet", "moved-shutfocus"];
thread_local! { static ALL: RefCell<(isize, usize)> = const { RefCell::new((0, 0)) }; }
fn nudge() { let one = |x| INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: MOUSEINPUT { dx: x, dwFlags: MOUSEEVENTF_MOVE, ..Default::default() } } }; unsafe { SendInput(&[one(1), one(-1)], size_of::<INPUT>() as i32) }; }
fn threads(of: HWND) -> Vec<u32> {
    unsafe extern "system" fn each(w: HWND, with: LPARAM) -> BOOL { let all = unsafe { &mut *(with.0 as *mut Vec<u32>) }; let t = unsafe { GetWindowThreadProcessId(w, None) }; if !all.contains(&t) { all.push(t); } true.into() }
    let mut all = Vec::new(); unsafe { let _ = EnumChildWindows(Some(of), Some(each), LPARAM(&raw mut all as isize)); let own = GetCurrentThreadId(); all.retain(|it| *it != own); } all
}
unsafe extern "system" fn goes(_: HWND, _: u32, timer: usize, _: u32) {
    unsafe { let _ = KillTimer(None, timer); }
    let (window, n) = ALL.with_borrow_mut(|it| { it.1 += 1; (it.0, it.1 - 1) });
    let (way, w) = (WAYS[n % WAYS.len()], HWND(window as *mut _));
    let others = threads(w);
    let before = unsafe { format!("left {:x} async {:x} capture {:?} focus {:?} others {others:?}", GetKeyState(VK_LBUTTON.0.into()), GetAsyncKeyState(VK_LBUTTON.0.into()), GetCapture().0, GetFocus().0) };
    if way.starts_with("moved") { std::thread::spawn(|| for _ in 0..45 { nudge(); std::thread::sleep(std::time::Duration::from_millis(7)); }); std::thread::sleep(std::time::Duration::from_millis(3)); }
    let apart = way.ends_with("apart"); let shut = way.contains("shut");
    if apart { for t in &others { unsafe { let _ = AttachThreadInput(*t, GetCurrentThreadId(), false); } } }
    if way.ends_with("focus") { unsafe { let _ = SetFocus(Some(w)); } }
    let page = unsafe { GetWindow(w, GW_CHILD) }.unwrap_or_default();
    if shut { unsafe { let _ = EnableWindow(page, false); } }
    let one = CheckMenuItem::with_id("one", "home.test", true, true, None); let two = MenuItem::with_id("two", "work.test", true, None); let three = MenuItem::with_id("three", "Add a CYFR…", true, None);
    let menu = Menu::with_items(&[&one, &two, &PredefinedMenuItem::separator(), &three]).unwrap();
    while MenuEvent::receiver().try_recv().is_ok() {}
    let _ = unsafe { menu.show_context_menu_for_hwnd(window, Some(PhysicalPosition::new(8, 50).into())) };
    if shut { unsafe { let _ = EnableWindow(page, true); } }
    if apart { for t in &others { unsafe { let _ = AttachThreadInput(*t, GetCurrentThreadId(), true); } } }
    let chosen = MenuEvent::receiver().try_recv().map(|it| it.id.0).unwrap_or("NOTHING".into());
    println!("{n} {way} {chosen} | {before} | then focus {:?}", unsafe { GetFocus().0 });
}
fn main() {
    let events = EventLoopBuilder::<()>::with_user_event().build(); let proxy = events.create_proxy();
    let window = WindowBuilder::new().with_title("menus").with_inner_size(LogicalSize::new(900., 600.)).build(&events).unwrap();
    ALL.set((window.hwnd(), 0));
    let page = "<style>body{margin:0;font:16px sans-serif}button{position:absolute;left:4px;top:4px;width:60px;height:44px}</style><button onclick=\"ipc.postMessage('menu')\">name</button><p style='margin:120px'>Under it";
    let _view = wry::WebViewBuilder::new().with_html(page).with_ipc_handler(move |_| { let _ = proxy.send_event(()); }).build(&window).unwrap();
    events.run(move |event, _, flow| {
        *flow = ControlFlow::Wait;
        match event {
            Event::UserEvent(()) => { let n = ALL.with_borrow(|it| it.1); unsafe { SetTimer(None, 0, if WAYS[n % WAYS.len()].ends_with("late") { 150 } else { 0 }, Some(goes)) }; }
            Event::WindowEvent { event: WindowEvent::CloseRequested, .. } => *flow = ControlFlow::Exit,
            _ => {}
        }
    });
}
