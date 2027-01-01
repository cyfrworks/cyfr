//! A context menu over a WebView2 page that sometimes does not hear the mouse.
//!
//!     cargo run                      click the button yourself, let the mouse
//!                                    rest for a moment, then go to the menu
//!     cargo run -- timer             clicks by itself, 60 times, and counts how
//!                                    often a click on an item chose nothing
//!     cargo run -- event             the same, with the menu shown from tao's
//!                                    event handler and not from a timer
//!     cargo run -- timer disabled    the same as the first, with the webview's
//!                                    window disabled while the menu is open

use std::{cell::RefCell, env, process, thread::sleep, time::Duration};

use muda::{ContextMenu, Menu, MenuEvent, MenuItem, dpi::PhysicalPosition};
use tao::{
    dpi::LogicalSize,
    event::{Event, WindowEvent},
    event_loop::{ControlFlow, EventLoopBuilder},
    platform::windows::WindowExtWindows,
    window::WindowBuilder,
};
use windows::Win32::{
    Foundation::HWND,
    UI::{
        Input::KeyboardAndMouse::{
            EnableWindow, INPUT, INPUT_0, INPUT_MOUSE, MOUSE_EVENT_FLAGS, MOUSEEVENTF_LEFTDOWN,
            MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MOVE, MOUSEINPUT, SendInput,
        },
        WindowsAndMessaging::{
            GW_CHILD, GetCursorPos, GetWindow, KillTimer, SetCursorPos, SetTimer,
        },
    },
};

const PAGE: &str = r#"<button style="position:fixed;left:0;top:0;width:80px;height:40px"
    onclick="ipc.postMessage('')">menu</button>
<p style="margin-top:160px" id="p">Clicks on the page: 0</p>
<script>let n = 0; onpointerdown = (e) => { if (e.target.tagName != 'BUTTON') p.textContent = `Clicks on the page: ${++n}`; }</script>"#;

const ROUNDS: usize = 60;

struct State {
    menu: Menu,
    window: isize,
    under: PhysicalPosition<f64>,
    disabled: bool,
    counts: bool,
    rounds: usize,
    deaf: usize,
}

thread_local!(static STATE: RefCell<Option<State>> = const { RefCell::new(None) });

/// Shows the menu, and returns once it is closed.
fn shows() {
    let Some(mut it) = STATE.take() else { return };
    let webview = unsafe { GetWindow(HWND(it.window as _), GW_CHILD) }.unwrap();
    if it.disabled {
        let _ = unsafe { EnableWindow(webview, false) };
    }
    let at = Some(it.under.into());
    unsafe { it.menu.show_context_menu_for_hwnd(it.window, at) };
    if it.disabled {
        let _ = unsafe { EnableWindow(webview, true) };
    }
    let chosen = MenuEvent::receiver().try_recv().is_ok();
    it.rounds += 1;
    it.deaf += usize::from(!chosen);
    let what = if chosen {
        "chosen"
    } else {
        "NOTHING was chosen"
    };
    println!("{}: {what}", it.rounds);
    if it.counts && it.rounds == ROUNDS {
        println!("{} of {ROUNDS} clicks on an item chose nothing", it.deaf);
        process::exit(0);
    }
    STATE.set(Some(it));
}

unsafe extern "system" fn timer(_: HWND, _: u32, id: usize, _: u32) {
    let _ = unsafe { KillTimer(None, id) };
    shows();
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let has = |arg: &str| args.iter().any(|it| it == arg);
    let (counts, by_event) = (!args.is_empty(), has("event"));

    let events = EventLoopBuilder::<()>::with_user_event().build();
    let proxy = events.create_proxy();
    let window = WindowBuilder::new()
        .with_title("deaf menu")
        .with_inner_size(LogicalSize::new(600, 400))
        // What it clicks by itself is not to be another program's.
        .with_always_on_top(counts)
        .build(&events)
        .unwrap();
    let _webview = wry::WebViewBuilder::new()
        .with_html(PAGE)
        .with_ipc_handler(move |_| proxy.send_event(()).unwrap())
        .build(&window)
        .unwrap();
    println!("WebView2 {}", wry::webview_version().unwrap());

    let items = ["One", "Two"].map(|it| MenuItem::new(it, true, None));
    let (at, scale) = (window.inner_position().unwrap(), window.scale_factor());
    STATE.set(Some(State {
        menu: Menu::with_items(&[&items[0], &items[1]]).unwrap(),
        window: window.hwnd(),
        under: PhysicalPosition::new(0.0, 40.0 * scale),
        disabled: has("disabled"),
        counts,
        rounds: 0,
        deaf: 0,
    }));
    if counts {
        std::thread::spawn(move || clicks(at.x, at.y, scale));
    }

    events.run(move |event, _, flow| {
        *flow = ControlFlow::Wait;
        match event {
            Event::UserEvent(()) if by_event => shows(),
            Event::UserEvent(()) => {
                unsafe { SetTimer(None, 0, 0, Some(timer)) };
            }
            Event::WindowEvent {
                event: WindowEvent::CloseRequested,
                ..
            } => *flow = ControlFlow::Exit,
            _ => {}
        }
    });
}

/// Clicks the button and then the first item, as somebody does who reads the
/// menu before they go on: one small move after the click, and a rest.
fn clicks(x: i32, y: i32, scale: f64) {
    let on = |dx: f64, dy: f64| (x + (dx * scale) as i32, y + (dy * scale) as i32);
    sleep(Duration::from_secs(4));
    loop {
        travels(on(40.0, 20.0));
        click();
        sleep(Duration::from_millis(80));
        mouse(1, MOUSEEVENTF_MOVE);
        mouse(-1, MOUSEEVENTF_MOVE);
        sleep(Duration::from_millis(400));
        travels(on(30.0, 54.0));
        click();
        sleep(Duration::from_millis(500));
    }
}

fn travels(to: (i32, i32)) {
    let mut from = Default::default();
    unsafe { GetCursorPos(&mut from) }.unwrap();
    for step in 1..=12 {
        let part = |from: i32, to: i32| from + (to - from) * step / 12;
        unsafe { SetCursorPos(part(from.x, to.0), part(from.y, to.1)) }.unwrap();
        mouse(0, MOUSEEVENTF_MOVE);
        sleep(Duration::from_millis(10));
    }
}

fn click() {
    sleep(Duration::from_millis(60));
    mouse(0, MOUSEEVENTF_LEFTDOWN);
    sleep(Duration::from_millis(60));
    mouse(0, MOUSEEVENTF_LEFTUP);
}

fn mouse(dx: i32, flags: MOUSE_EVENT_FLAGS) {
    let mi = MOUSEINPUT {
        dx,
        dwFlags: flags,
        ..Default::default()
    };
    let input = INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 { mi },
    };
    unsafe { SendInput(&[input], size_of::<INPUT>() as i32) };
}
