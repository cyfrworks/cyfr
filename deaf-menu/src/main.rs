//! A context menu over a WebView2 page that sometimes does not hear the mouse.
//!
//!     cargo run -- twitch            one small mouse move after the click, then rest
//!     cargo run -- rest              no mouse move after the click
//!     cargo run -- twitch disabled   the same, with the webview's window disabled
//!                                    for as long as the menu is open
//!
//! The program clicks the button and then a line of the menu by itself, 40
//! times, and counts how often the click on the line chose nothing. Without an
//! argument it leaves the mouse to you.

use std::{env, process, thread::sleep, time::Duration};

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
        WindowsAndMessaging::{GW_CHILD, GetCursorPos, GetWindow, SetCursorPos},
    },
};

const PAGE: &str = r#"<button style="position:fixed;left:0;top:0;width:80px;height:40px"
    onclick="ipc.postMessage('')">menu</button>
<p style="margin-top:160px" id="p">Clicks on the page: 0</p>
<script>let n = 0; onpointerdown = (e) => { if (e.target.tagName != 'BUTTON') p.textContent = `Clicks on the page: ${++n}`; }</script>"#;

const ROUNDS: usize = 40;

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if let [drive, x, y, scale, twitch] = &args[..]
        && drive == "drive"
    {
        clicks(
            x.parse().unwrap(),
            y.parse().unwrap(),
            scale.parse().unwrap(),
            twitch == "true",
        );
    }
    let has = |arg: &str| args.iter().any(|it| it == arg);
    let (twitch, disabled, by_itself) = (has("twitch"), has("disabled"), !args.is_empty());
    // How long after the click the menu is shown.
    let after = args.iter().find_map(|it| it.parse().ok()).unwrap_or(15);

    let events = EventLoopBuilder::<()>::with_user_event().build();
    let proxy = events.create_proxy();
    let window = WindowBuilder::new()
        .with_title("deaf menu")
        .with_inner_size(LogicalSize::new(600, 400))
        // What it clicks by itself is not to be another program's.
        .with_always_on_top(by_itself)
        .build(&events)
        .unwrap();
    let _webview = wry::WebViewBuilder::new()
        .with_html(PAGE)
        .with_ipc_handler(move |_| {
            let proxy = proxy.clone();
            std::thread::spawn(move || {
                sleep(Duration::from_millis(after));
                let _ = proxy.send_event(());
            });
        })
        .build(&window)
        .unwrap();
    println!("WebView2 {}", wry::webview_version().unwrap());

    let (one, two) = (
        MenuItem::new("One", true, None),
        MenuItem::new("Two", true, None),
    );
    let menu = Menu::with_items(&[&one, &two]).unwrap();
    let at = window.inner_position().unwrap();
    let scale = window.scale_factor();
    let mut driver = None;
    if by_itself && has("outside") {
        let of = [
            at.x.to_string(),
            at.y.to_string(),
            scale.to_string(),
            twitch.to_string(),
        ];
        let this = env::current_exe().unwrap();
        driver = process::Command::new(this)
            .arg("drive")
            .args(of)
            .spawn()
            .ok();
    } else if by_itself {
        std::thread::spawn(move || clicks(at.x, at.y, scale, twitch));
    }

    let (mut rounds, mut deaf) = (0, 0);
    events.run(move |event, _, flow| {
        *flow = ControlFlow::Wait;
        match event {
            Event::UserEvent(()) => {
                let hwnd = window.hwnd();
                let webview = unsafe { GetWindow(HWND(hwnd as _), GW_CHILD) }.unwrap();
                if disabled {
                    let _ = unsafe { EnableWindow(webview, false) };
                }
                // Returns once the menu is closed.
                let under = PhysicalPosition::new(0.0, 40.0 * scale);
                unsafe { menu.show_context_menu_for_hwnd(hwnd, Some(under.into())) };
                if disabled {
                    let _ = unsafe { EnableWindow(webview, true) };
                }
                let chosen = MenuEvent::receiver().try_recv().is_ok();
                rounds += 1;
                deaf += usize::from(!chosen);
                println!(
                    "{rounds}: {}",
                    if chosen {
                        "chosen"
                    } else {
                        "NOTHING was chosen"
                    }
                );
                if by_itself && rounds == ROUNDS {
                    println!("{deaf} of {rounds} clicks on a line of the menu chose nothing");
                    if let Some(driver) = &mut driver {
                        let _ = driver.kill();
                    }
                    process::exit(0);
                }
            }
            Event::WindowEvent {
                event: WindowEvent::CloseRequested,
                ..
            } => {
                *flow = ControlFlow::Exit;
            }
            _ => {}
        }
    });
}

/// Clicks the button and then the first line of the menu, as somebody does who
/// reads the menu before they go on.
fn clicks(x: i32, y: i32, scale: f64, twitch: bool) -> ! {
    let on = |dx: f64, dy: f64| (x + (dx * scale) as i32, y + (dy * scale) as i32);
    sleep(Duration::from_secs(4));
    loop {
        travels(on(40.0, 20.0));
        click();
        sleep(Duration::from_millis(80));
        if twitch {
            mouse(1, MOUSEEVENTF_MOVE);
            mouse(-1, MOUSEEVENTF_MOVE);
        }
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
