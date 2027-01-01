// over KIND: a window that asks Windows Hello as CYFR's does, and what Windows does with whose window is in front, meanwhile and after.
use std::sync::atomic::{AtomicIsize, Ordering::SeqCst};
use std::time::{Duration, Instant};
use windows::Security::Credentials::UI::{UserConsentVerificationResult, UserConsentVerifier};
use windows::Win32::Foundation::*;
use windows::Win32::System::Threading::*;
use windows::Win32::System::WinRT::IUserConsentVerifierInterop;
use windows::Win32::UI::Input::KeyboardAndMouse::{EnableWindow, IsWindowEnabled};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::*;
static M: AtomicIsize = AtomicIsize::new(0);
static S: AtomicIsize = AtomicIsize::new(0);
static KIND: std::sync::OnceLock<String> = std::sync::OnceLock::new();
fn at(it: &AtomicIsize) -> HWND { HWND(it.load(SeqCst) as *mut _) }
fn kind(has: &str) -> bool { KIND.get().unwrap().split('-').any(|it| it == has) }
fn called(w: HWND) -> String {
    if w.is_invalid() { return "nobody".into(); }
    if w == at(&M) { return "MAIN".into(); }
    if w == at(&S) { return "ASKS".into(); }
    if w == at(&H) { return "STANDS-BY".into(); }
    unsafe {
        let mut id = 0; GetWindowThreadProcessId(w, Some(&mut id));
        let mut t = [0u16; 100]; let n = GetWindowTextW(w, &mut t) as usize; let mut c = [0u16; 100]; let k = GetClassNameW(w, &mut c) as usize;
        let mut path = [0u16; 400]; let mut size = 400;
        let whose = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, id).and_then(|p| { let r = QueryFullProcessImageNameW(p, PROCESS_NAME_WIN32, PWSTR(path.as_mut_ptr()), &mut size); let _ = CloseHandle(p); r }).map(|()| String::from_utf16_lossy(&path[..size as usize])).unwrap_or_default();
        let top = if GetWindowLongPtrW(w, GWL_EXSTYLE) as u32 & WS_EX_TOPMOST.0 != 0 { "topmost " } else { "" };
        format!("{top}{}:{}({})", whose.rsplit('\\').next().unwrap(), String::from_utf16_lossy(&t[..n]), String::from_utf16_lossy(&c[..k]))
    }
}
fn now() -> String {
    unsafe {
        let f = GetForegroundWindow(); let owner = GetWindow(f, GW_OWNER).unwrap_or_default();
        format!("front {} owned by {} | MAIN {} ASKS {}", called(f), called(owner), if IsWindowEnabled(at(&M)).as_bool() { "on" } else { "off" }, if IsWindowEnabled(at(&S)).as_bool() { "on" } else { "off" })
    }
}
static H: AtomicIsize = AtomicIsize::new(0);
static ASKED: AtomicIsize = AtomicIsize::new(0);
fn asks() {
    if ASKED.swap(1, SeqCst) == 1 { println!("pressed while it is asked"); return; }
    let it = at(if kind("main") { &M } else { &S }).0 as isize;
    std::thread::spawn(move || {
        let verifier = factory::<UserConsentVerifier, IUserConsentVerifierInterop>().unwrap();
        let _ = UserConsentVerifier::CheckAvailabilityAsync().and_then(|it| it.join());
        let prompt: windows_future::IAsyncOperation<UserConsentVerificationResult> = unsafe { verifier.RequestVerificationForWindowAsync(HWND(it as *mut _), &HSTRING::from("Sign “Store this credential” in CYFR")) }.unwrap();
        if kind("again") { println!("asked: {}", now()); let was = unsafe { EnableWindow(at(&S), true) }; println!("enabled again, and was {}: {}", if was.as_bool() { "off" } else { "on" }, now()); }
        for ms in [0u64, 40, 90, 130, 170, 300] { if kind(&format!("early{ms}")) { let it = prompt.clone(); std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(ms));
            let w = unsafe { FindWindowW(w!("Credential Dialog Xaml Host"), None) }.unwrap_or_default();
            if w.is_invalid() { println!("none is there after {ms}: {:?}", it.Cancel()); } else { println!("told to close after {ms}: {:?}", unsafe { PostMessageW(Some(w), WM_CLOSE, WPARAM(0), LPARAM(0)) }); }
            for _ in 0..8 { std::thread::sleep(Duration::from_millis(400)); println!("then {:?}, there {}: {}", it.Status().map(|it| it.0), unsafe { FindWindowW(w!("Credential Dialog Xaml Host"), None) }.is_ok(), now()); }
        }); } }
        if kind("taken") { let it = prompt.clone(); std::thread::spawn(move || { std::thread::sleep(Duration::from_millis(6000)); println!("taken back: {:?} at {}", it.Cancel(), now()); std::thread::sleep(Duration::from_millis(1500)); println!("then {:?}: {}", it.Status(), now()); }); }
        if kind("closed") { std::thread::spawn(move || { std::thread::sleep(Duration::from_millis(6000)); unsafe { let w = FindWindowW(w!("Credential Dialog Xaml Host"), None).unwrap_or_default(); println!("told to close {}: {:?}", called(w), PostMessageW(Some(w), WM_CLOSE, WPARAM(0), LPARAM(0))); } std::thread::sleep(Duration::from_millis(1500)); println!("then: {}", now()); }); }
        if kind("gone") { std::thread::spawn(move || { std::thread::sleep(Duration::from_millis(6000)); println!("its window goes"); unsafe { let _ = PostMessageW(Some(at(&S)), WM_CLOSE, WPARAM(0), LPARAM(0)); } std::thread::sleep(Duration::from_millis(1500)); println!("then: {}", now()); }); }
        if kind("on") { std::thread::sleep(Duration::from_millis(1500)); unsafe { let _ = EnableWindow(at(&M), true); } println!("MAIN is enabled"); }
        let came = prompt.join();
        println!("{:?} at that moment: {}", came, now());
        if kind("letgo") { unsafe { let _ = PostMessageW(Some(at(&H)), WM_CLOSE, WPARAM(0), LPARAM(0)); } for _ in 0..4 { std::thread::sleep(Duration::from_millis(100)); println!("the helper was let go: {}", now()); } }
        if kind("front") { let did = unsafe { SetForegroundWindow(at(&S)) }; println!("SetForegroundWindow: {} then {}", did.as_bool(), now()); }
    });
}
extern "system" fn hears(w: HWND, m: u32, a: WPARAM, l: LPARAM) -> LRESULT {
    unsafe {
        match m {
            WM_COMMAND => { println!("pressed");
                if kind("helper") && at(&H).is_invalid() {
                    let more = if kind("tool") { WS_EX_TOOLWINDOW } else { WINDOW_EX_STYLE(0) };
                    let root = if kind("rooted") { CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!(""), WS_POPUP, 0, 0, 0, 0, None, None, None, None).unwrap() } else { HWND::default() };
                    let owner = if kind("rooted") { Some(root) } else if kind("free") { None } else { Some(at(&S)) };
                    let it = CreateWindowExW(more | WS_EX_NOPARENTNOTIFY, w!("STATIC"), w!(""), WS_POPUP, 0, 0, 0, 0, owner, None, None, None).unwrap();
                    // Right under CYFR's windows, and shown without being in front.
                    let under = if at(&M).is_invalid() { at(&S) } else { at(&M) };
                    SetWindowPos(it, Some(under), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW).unwrap();
                    H.store(it.0 as isize, SeqCst); let _ = SetForegroundWindow(w); println!("one stands by: {}", now());
                }
                asks(); LRESULT(0) }
            WM_ENABLE | WM_ACTIVATE | WM_NCACTIVATE => { println!("{} hears {} {:#x}", if w == at(&M) { "MAIN" } else { "ASKS" }, match m { WM_ENABLE => "ENABLE", WM_ACTIVATE => "ACTIVATE", _ => "NCACTIVATE" }, a.0); DefWindowProcW(w, m, a, l) }
            _ => DefWindowProcW(w, m, a, l),
        }
    }
}
fn main() {
    KIND.set(std::env::args().nth(1).unwrap()).unwrap();
    unsafe {
        let class = WNDCLASSW { lpfnWndProc: Some(hears), lpszClassName: w!("over"), hCursor: LoadCursorW(None, IDC_ARROW).unwrap(), ..Default::default() };
        RegisterClassW(&class);
        let make = |title, x, y, wide, high, parent| CreateWindowExW(WINDOW_EX_STYLE(0), w!("over"), title, WS_OVERLAPPEDWINDOW | WS_VISIBLE, x, y, wide, high, parent, None, None, None).unwrap();
        let main = if kind("alone") { HWND::default() } else { make(w!("MAIN"), 0, 0, 1000, 700, None) };
        M.store(main.0 as isize, SeqCst);
        let system = make(w!("ASKS"), 250, 30, 520, 640, (!main.is_invalid()).then_some(main));
        S.store(system.0 as isize, SeqCst);
        CreateWindowExW(WINDOW_EX_STYLE(0), w!("BUTTON"), w!("Sign here"), WS_CHILD | WS_VISIBLE, 350, 560, 120, 40, Some(system), None, None, None).unwrap();
        if kind("owned") { let _ = EnableWindow(main, false); }
        let _ = SetForegroundWindow(system);
        // Over whatever is there, as what its person has just been at; their press has it in front.
        for after in [HWND_TOPMOST, HWND_NOTOPMOST] { for it in [main, system] { if !it.is_invalid() { SetWindowPos(it, Some(after), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE).unwrap(); } } }
        std::thread::spawn(|| { let (begun, mut before) = (Instant::now(), String::new()); while begun.elapsed() < Duration::from_secs(40) { let it = now(); if it != before { println!("{:>6} ms {it}", begun.elapsed().as_millis()); before = it; } std::thread::sleep(Duration::from_millis(2)); } std::process::exit(0) });
        let mut message = MSG::default();
        while GetMessageW(&mut message, None, 0, 0).as_bool() { let _ = TranslateMessage(&message); DispatchMessageW(&message); }
    }
}
