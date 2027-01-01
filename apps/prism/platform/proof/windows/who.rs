// Trial for the reading of #2125. who cyfr | other | hand : one line on stdin is one thing to do.
#![allow(unsafe_code, clippy::all, clippy::pedantic, clippy::nursery, unsafe_op_in_unsafe_fn)]
use std::collections::BTreeMap;
use std::io::BufRead;
use std::sync::atomic::{AtomicBool, AtomicIsize, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll, Waker};
use std::thread::{sleep, spawn};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use prism_host::keys::ConfirmRecord;
use prism_host::outside::SystemClock;
use prism_host::testkit::{confirm_signing, face_titled};
use windows::Security::Credentials::UI::{UserConsentVerificationResult, UserConsentVerifier};
use windows::Win32::Foundation::*;
use windows::Win32::Security::Credentials::*;
use windows::Win32::System::Com::*;
use windows::Win32::System::WinRT::IUserConsentVerifierInterop;
use windows::Win32::UI::Accessibility::*;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::*;

const PROMPT: PCWSTR = w!("Credential Dialog Xaml Host");
static COUNTS: Mutex<BTreeMap<String, u32>> = Mutex::new(BTreeMap::new());
static DROP: AtomicBool = AtomicBool::new(false);
static FIRST: AtomicIsize = AtomicIsize::new(0);
static SECOND: AtomicIsize = AtomicIsize::new(0);

fn say(what: String) {
    let at = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis() % 10_000_000;
    println!("{at} {what}");
}
fn ms(n: u64) { sleep(Duration::from_millis(n)) }
fn title(w: HWND) -> String {
    let mut t = [0u16; 120];
    let n = unsafe { GetWindowTextW(w, &mut t) } as usize;
    String::from_utf16_lossy(&t[..n])
}
fn class(w: HWND) -> String {
    let mut t = [0u16; 120];
    let n = unsafe { GetClassNameW(w, &mut t) } as usize;
    String::from_utf16_lossy(&t[..n])
}
fn prompts() -> Vec<isize> {
    let mut all = vec![];
    let mut after = None;
    while let Ok(w) = unsafe { FindWindowExW(None, after, PROMPT, None) } { all.push(w.0 as isize); after = Some(w); }
    all
}
fn front() -> String {
    let w = unsafe { GetForegroundWindow() };
    let mut id = 0;
    unsafe { GetWindowThreadProcessId(w, Some(&mut id)) };
    format!("{:?} of {id} ({})", title(w), class(w))
}
/// What an assistive program is told is in the window.
fn texts(a: &IUIAutomation, w: isize) -> String {
    let all = || unsafe {
        let all = a.ElementFromHandle(HWND(w as *mut _))?.FindAll(TreeScope_Subtree, &a.CreateTrueCondition()?)?;
        let mut names = vec![];
        for n in 0..all.Length()? { if let Ok(name) = all.GetElement(n).and_then(|it| it.CurrentName()) { let name = name.to_string(); if !name.is_empty() && !names.contains(&name) { names.push(name); } } }
        Ok::<_, Error>(names.join(" / "))
    };
    all().unwrap_or_else(|why| format!("[{why}]"))
}
fn automation() -> IUIAutomation {
    unsafe { let _ = CoInitializeEx(None, COINIT_MULTITHREADED); CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER).unwrap() }
}

extern "system" fn hears(w: HWND, m: u32, a: WPARAM, l: LPARAM) -> LRESULT {
    match m {
        WM_KEYDOWN => { let what = if a.0 == 0x58 || a.0 == 0x7E { "x" } else if (0x30..0x3A).contains(&a.0) { "figure" } else { "other key" }; *COUNTS.lock().unwrap().entry(format!("{what} in {}", title(w))).or_default() += 1; }
        WM_APP => { say(format!("{} goes", title(w))); unsafe { let _ = DestroyWindow(w); } return LRESULT(0); }
        WM_CLOSE => { say(format!("{} is told to close", title(w))); return LRESULT(0); }
        WM_LBUTTONDOWN => say(format!("pressed in {}", title(w))),
        WM_ENABLE => say(format!("{} is {}", title(w), if a.0 == 1 { "enabled" } else { "disabled" })),
        WM_ACTIVATE => say(format!("{} {}", title(w), if a.0 & 0xffff == 0 { "goes back" } else { "is active" })),
        _ => {}
    }
    unsafe { DefWindowProcW(w, m, a, l) }
}
fn make(called: PCWSTR, x: i32, y: i32, wide: i32, high: i32, style: WINDOW_STYLE) -> HWND {
    unsafe {
        let c = WNDCLASSW { lpfnWndProc: Some(hears), lpszClassName: w!("who"), hCursor: LoadCursorW(None, IDC_ARROW).unwrap(), hbrBackground: windows::Win32::Graphics::Gdi::HBRUSH(6 as *mut _), ..Default::default() };
        RegisterClassW(&c);
        CreateWindowExW(WINDOW_EX_STYLE(0), w!("who"), called, style, x, y, wide, high, None, None, None, None).unwrap()
    }
}
fn raise(w: HWND) { unsafe { for after in [HWND_TOPMOST, HWND_NOTOPMOST] { let _ = SetWindowPos(w, Some(after), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE); } } }
fn key(vk: u16, up: bool) -> INPUT {
    INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: VIRTUAL_KEY(vk), wScan: 0, dwFlags: if up { KEYEVENTF_KEYUP } else { KEYBD_EVENT_FLAGS(0) }, time: 0, dwExtraInfo: 0 } } }
}
fn strikes(vk: u16) { unsafe { SendInput(&[key(vk, false), key(vk, true)], size_of::<INPUT>() as i32) }; }
fn presses(x: i32, y: i32) {
    unsafe {
        let _ = SetCursorPos(x, y); ms(40);
        let m = |f| INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: MOUSEINPUT { dx: 0, dy: 0, mouseData: 0, dwFlags: f, time: 0, dwExtraInfo: 0 } } };
        SendInput(&[m(MOUSEEVENTF_LEFTDOWN)], size_of::<INPUT>() as i32); ms(30); SendInput(&[m(MOUSEEVENTF_LEFTUP)], size_of::<INPUT>() as i32);
    }
}

#[link(name = "ntdll", kind = "raw-dylib")]
unsafe extern "system" { fn NtSuspendProcess(of: *mut core::ffi::c_void) -> i32; fn NtResumeProcess(of: *mut core::ffi::c_void) -> i32; }
/// As a computer that sleeps: nothing of these goes on for so long.
fn freezes(mut ids: Vec<u32>, for_ms: u64) {
    use windows::Win32::System::Threading::{OpenProcess, PROCESS_SUSPEND_RESUME};
    for w in prompts() { let mut id = 0; unsafe { GetWindowThreadProcessId(HWND(w as *mut _), Some(&mut id)) }; ids.push(id); }
    let all: Vec<_> = ids.iter().filter_map(|id| unsafe { OpenProcess(PROCESS_SUSPEND_RESUME, false, *id) }.ok()).collect();
    let did: Vec<i32> = all.iter().map(|it| unsafe { NtSuspendProcess(it.0) }).collect(); say(format!("frozen {ids:?} {did:?}")); ms(for_ms);
    for it in &all { unsafe { NtResumeProcess(it.0) }; } say("thawed".into());
}
const TITLES: [&str; 10] = ["Store this credential", "Let the agent of the household's kitchen read every recipe there is and write the list of what has to be bought, for as long as the winter lasts, and tell it to everybody who cooks there on any day of the week, each at the time that suits them best, without asking once more", "Вера 🦫 أهلاً بك 你好 שלום", "a & b && c &amp; <b>x</b> %s %1 {0} \\n C:\\x", "e\u{301}te\u{301} ﬁ A\u{30a} ½", "👩‍👩‍👧 family 🇩🇪 ✍🏽", "WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW", "It’s `quoted` 'so' “and” \"so\"", "tab\tand nbsp\u{a0}here\nand a line", "\u{200b}"];

fn cyfr_asks(title: usize) {
    DROP.store(false, SeqCst);
    spawn(move || {
        let folder = std::env::temp_dir().join("who"); let _ = std::fs::create_dir_all(&folder);
        let presence = prism_platform::open(&folder, Arc::new(SystemClock::start())).presence;
        let home = prism_host::prima::identity::grammar::Home::parse("https://work.test").unwrap();
        let record = ConfirmRecord::read(&confirm_signing(&home, "Store", 1), &home).unwrap();
        let face = face_titled(&record, 1, TITLES[title]);
        say(format!("said Sign {} in CYFR", face.called()));
        say(format!("CYFR asks, in front {}", front()));
        let mut asks = presence.confirm(&face);
        let came = loop {
            if DROP.load(SeqCst) { break None; }
            if let Poll::Ready(it) = asks.as_mut().poll(&mut Context::from_waker(Waker::noop())) { break Some(it); }
            ms(1);
        };
        let came = came.map(|it| it.map(|_| "there"));
        say(format!("CYFR's came to {came:?}"));
        drop(asks);
        say("CYFR's is let go of".into());
    });
}
fn other_asks(by: &str, over: isize) {
    let by = by.to_owned();
    spawn(move || unsafe {
        let over = HWND(over as *mut _);
        say(format!("OTHER asks by {by}"));
        if by == "cred" {
            let info = CREDUI_INFOW { cbSize: size_of::<CREDUI_INFOW>() as u32, hwndParent: over, pszMessageText: w!("Open the vault of OTHER"), pszCaptionText: w!("OTHER"), ..Default::default() };
            let (mut package, mut out, mut size) = (0u32, std::ptr::null_mut(), 0u32);
            let came = CredUIPromptForWindowsCredentialsW(Some(&info), 0, &mut package, None, 0, &mut out, &mut size, None, CREDUIWIN_GENERIC);
            say(format!("OTHER's came to {came}"));
        } else {
            let verifier = factory::<UserConsentVerifier, IUserConsentVerifierInterop>().unwrap();
            let prompt: windows_future::IAsyncOperation<UserConsentVerificationResult> = verifier.RequestVerificationForWindowAsync(over, &HSTRING::from("Open the vault of OTHER")).unwrap();
            say(format!("OTHER's came to {:?}", prompt.join()));
        }
    });
}

fn main() {
    let mode = std::env::args().nth(1).unwrap();
    if mode != "hand" {
        let over = WS_OVERLAPPEDWINDOW | WS_VISIBLE;
        let (one, two) = if mode == "cyfr" { (make(w!("CYFR"), 300, 40, 460, 660, over), make(w!("CYFR two"), 770, 40, 240, 660, over)) }
            else { (make(w!("OTHER"), 0, 40, 290, 660, over), make(w!("FULL"), 0, 0, 1024, 768, WS_POPUP)) };
        FIRST.store(one.0 as isize, SeqCst); SECOND.store(two.0 as isize, SeqCst);
        raise(one); if mode == "cyfr" { raise(two); }
    }
    let its = mode.clone();
    spawn(move || {
        let a = automation();
        for line in std::io::stdin().lock().lines() {
            let line = line.unwrap(); let p: Vec<&str> = line.split(' ').collect();
            match p[0] {
                "ask" if its == "cyfr" => cyfr_asks(p.get(1).and_then(|it| it.parse().ok()).unwrap_or(0)),
                "goes" => unsafe { let _ = PostMessageW(Some(HWND(FIRST.load(SeqCst) as *mut _)), WM_APP, WPARAM(0), LPARAM(0)); }
                "sysclose" => unsafe { let r = PostMessageW(Some(HWND(FIRST.load(SeqCst) as *mut _)), WM_SYSCOMMAND, WPARAM(SC_CLOSE as usize), LPARAM(0)); say(format!("told as the taskbar tells: {r:?}")); }
                "freeze" => freezes(vec![p[1].parse().unwrap()], p[2].parse().unwrap()),
                "ask" => other_asks(p.get(1).unwrap_or(&"hello"), FIRST.load(SeqCst)),
                "drop" => { say("taken back".into()); DROP.store(true, SeqCst) }
                "quit" => { let t = Instant::now(); prism_platform::asks_no_more(); say(format!("quits after {} ms", t.elapsed().as_millis())); std::process::exit(0); }
                "full" => unsafe { let w = HWND(SECOND.load(SeqCst) as *mut _); let _ = SetWindowPos(w, Some(HWND_TOPMOST), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW); }
                "unfull" => unsafe { let _ = ShowWindowAsync(HWND(SECOND.load(SeqCst) as *mut _), SW_HIDE); }
                "raise" => { raise(HWND(FIRST.load(SeqCst) as *mut _)); if its == "cyfr" { raise(HWND(SECOND.load(SeqCst) as *mut _)) } }
                "counts" => { let all = std::mem::take(&mut *COUNTS.lock().unwrap()); say(format!("counts {all:?}")) }
                "press" => { presses(p[1].parse().unwrap(), p[2].parse().unwrap()); say(format!("pressed at {} {}: front {}", p[1], p[2], front())) }
                // As alt and tab have it, for two that lie in the same place.
                "fronts" => { for w in prompts() { if texts(&a, w).contains("in CYFR") { strikes(0x12); let did = unsafe { SetForegroundWindow(HWND(w as *mut _)) }.as_bool(); ms(300); say(format!("fronts {w:#x}: {did}, front {}", front())); } } }
                "front" => say(format!("front {}", front())),
                // types PIN N STEP: the figures, and right after them N times x.
                "types" => { let (n, step): (u32, u64) = (p[2].parse().unwrap(), p[3].parse().unwrap()); say("types".into());
                    if p[1] != "-" { for it in p[1].bytes() { strikes(it.into()); ms(25); } } say("figures are in".into());
                    let mut before = String::new();
                    let vk = if p.len() > 4 { 0x31 } else { 0x7E }; for k in 0..n { strikes(vk); let now = front(); if now != before { say(format!("at x {k} front {now}")); before = now; } ms(step); } say(format!("typed {n}")); }
                "look" => { let all = prompts(); say(format!("look: {} prompts, topmost first; front {}", all.len(), front()));
                    for w in all { let t = Instant::now(); let said = texts(&a, w); let mut id = 0; unsafe { GetWindowThreadProcessId(HWND(w as *mut _), Some(&mut id)) }; say(format!("  prompt {w:#x} of process {id}, visible {}, read in {} ms: {said}", unsafe { IsWindowVisible(HWND(w as *mut _)) }.as_bool(), t.elapsed().as_millis())); } say("looked".into()); }
                // watch MS: each prompt as it comes, and when it says whose it is.
                "watch" => { let until = Instant::now() + Duration::from_millis(p[1].parse().unwrap()); let mut known: Vec<(isize, Instant, bool)> = prompts().into_iter().map(|it| (it, Instant::now(), true)).collect();
                    while Instant::now() < until { let now = prompts();
                        for w in &now { if !known.iter().any(|it| it.0 == *w) { say(format!("comes {w:#x}")); known.push((*w, Instant::now(), false)); } }
                        known.retain(|it| { let is = now.contains(&it.0); if !is { say(format!("goes {:#x}", it.0)); } is });
                        for it in known.iter_mut().filter(|it| !it.2) { let said = texts(&a, it.0); let whose = if said.contains("in CYFR") { "CYFR" } else if said.contains("of OTHER") { "OTHER" } else { continue }; it.2 = true; say(format!("{:#x} says it is {whose}'s, {} ms after it came", it.0, it.1.elapsed().as_millis())); }
                        ms(2); } say("watched".into()); }
                _ => say(format!("what is {line}?")),
            }
        }
        std::process::exit(0);
    });
    if mode == "hand" { loop { ms(1000) } }
    say("ready".into());
    let mut m = MSG::default();
    while unsafe { GetMessageW(&mut m, None, 0, 0) }.as_bool() { unsafe { let _ = TranslateMessage(&m); DispatchMessageW(&m); } }
}
