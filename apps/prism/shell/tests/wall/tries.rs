// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::collections::BTreeSet;
use std::io::ErrorKind;
use std::net::TcpListener;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::process::{Child, Command, exit, id};
use std::sync::mpsc;
use std::thread::sleep;
use std::time::{Duration, Instant};

use prism::{menu, windows};
use prism_host::commands::{MAIN, SYSTEM};
use prism_host::system::menu::{Choice, Offer};
use tauri::{AppHandle, Manager as _, Resource, RunEvent};

/// What holds, and what tries it.
type Try = (&'static str, fn(&AppHandle));
const TRIES: &[Try] = &[
    (
        "a press opens no window to pick files in",
        no_window_to_pick_files,
    ),
    ("a page reaches no network", no_network),
    (
        "no press and no key comes to a page while CYFR asks",
        nothing_while_cyfr_asks,
    ),
    (
        "what CYFR asks waits for no menu that is open",
        nothing_waits_for_a_menu,
    ),
    #[cfg(target_os = "macos")]
    (
        "a page has no window over the one CYFR asks in",
        no_window_of_a_page_over_cyfr,
    ),
    #[cfg(windows)]
    (
        "a window goes as its page ends by itself",
        no_window_without_a_page,
    ),
];
/// The one of them that this process is for.
const TRY: &str = "PRISM_WALL_TRY";

/// How long what is to come may take, and how long nothing has to come for.
const COMES: Duration = Duration::from_secs(20);
const NEVER: Duration = Duration::from_secs(2);

pub fn main() {
    if let Ok(name) = std::env::var(TRY) {
        let (_, tries) = TRIES.iter().find(|(its, _)| *its == name).expect("a try");
        run(*tries);
    }
    make_hand();
    let this = std::env::current_exe().expect("this program");
    let mut failed = 0;
    for (name, _) in TRIES {
        let its = Command::new(&this).env(TRY, name).spawn();
        let ended = ends(its.expect("it starts"), COMES * 4);
        failed += u32::from(!says_how(name, ended == Some(0)));
    }
    let ended = closed_at_once();
    failed += u32::from(!says_how("the program ends as its window is closed", ended));
    exit(i32::from(failed > 0));
}

fn says_how(name: &str, held: bool) -> bool {
    println!("{name}: {}", if held { "ok" } else { "FAILED" });
    held
}

/// What `child` ends with, if it does before `most` is over.
fn ends(mut child: Child, most: Duration) -> Option<i32> {
    let until = Instant::now() + most;
    while Instant::now() < until {
        if let Some(ended) = child.try_wait().expect("it can be looked at") {
            return ended.code();
        }
        sleep(Duration::from_millis(50));
    }
    let _ = child.kill();
    let _ = child.wait();
    None
}

/// Has the windows' own thread run, and `tries` beside it.
fn run(tries: fn(&AppHandle)) -> ! {
    let app = tauri::Builder::default()
        .manage(menu::Waiting::default())
        .build(tauri::generate_context!(test = true))
        .expect("the program can be started");
    let its = app.handle().clone();
    tauri::async_runtime::spawn_blocking(move || {
        let tried = catch_unwind(AssertUnwindSafe(|| tries(&its)));
        exit(i32::from(tried.is_err()));
    });
    app.run(|_, event| {
        if let RunEvent::ExitRequested { api, .. } = event {
            api.prevent_exit();
        }
    });
    unreachable!("a try ends the process")
}

// ── what is tried ───────────────────────────────────────────

fn no_window_to_pick_files(app: &AppHandle) {
    open(app, MAIN);
    says(
        app,
        MAIN,
        "addEventListener('pointerup', () => {
            const field = document.createElement('input');
            field.type = 'file';
            document.body.append(field);
            field.click();
        }, true)",
    );
    let before = on_screen(id());
    press(app);
    until("the press is the page's", || {
        heard(app).contains("pointerdown")
    });
    sleep(NEVER);
    assert_eq!(since(&before), [""; 0]);
}

fn no_network(app: &AppHandle) {
    let listens = TcpListener::bind(("127.0.0.1", 0)).expect("a port");
    listens.set_nonblocking(true).expect("it need not wait");
    let port = listens.local_addr().expect("its address").port();
    open(app, MAIN);
    // By a name, and one that every resolver answers with this computer.
    says(
        app,
        MAIN,
        &format!(
            "const early = document.createElement('link');
             early.rel = 'preconnect';
             early.href = 'http://what-it-read.localhost:{port}/';
             document.head.append(early);
             setTimeout(() => (location.href = early.href + 'gone'), 500)"
        ),
    );
    sleep(NEVER);
    let came = listens.accept().map(|(_, from)| from);
    assert!(
        came.as_ref()
            .is_err_and(|why| why.kind() == ErrorKind::WouldBlock),
        "{came:?}"
    );
}

fn nothing_while_cyfr_asks(app: &AppHandle) {
    open(app, MAIN);
    open(app, SYSTEM);
    press(app);
    hand(&["key"]);
    sleep(NEVER);
    assert_eq!(heard(app), "[]");
    close(app, SYSTEM);
    press(app);
    hand(&["key"]);
    until("they are the page's again", || {
        heard(app) == r#"["pointerdown","keydown"]"#
    });
}

/// A system may run a loop of its own while a menu is open, and hold back all
/// else that the windows' thread was handed.
fn nothing_waits_for_a_menu(app: &AppHandle) {
    open(app, MAIN);
    let before = on_screen(id());
    let line = |choice: Choice, label: &str| Offer {
        choice,
        label: label.to_owned(),
        is_shown: false,
    };
    menu::at::opens(
        app,
        vec![line(Choice::Add, "Add"), line(Choice::All, "All")],
    );
    until("the menu", || !since(&before).is_empty());
    open(app, SYSTEM);
    until("the menu is gone", || since(&before).len() == 1);
}

#[cfg(target_os = "macos")]
fn no_window_of_a_page_over_cyfr(app: &AppHandle) {
    open(app, MAIN);
    says(
        app,
        MAIN,
        "const day = (globalThis.day = document.createElement('input'));
         day.type = 'date';
         Object.assign(day.style, { position: 'fixed', inset: 0, zIndex: 9999, width: '100%', height: '100%' });
         document.body.append(day);",
    );
    let before = on_screen(id());
    press(app);
    until("a window to choose a day in", || !since(&before).is_empty());
    open(app, SYSTEM);
    sleep(NEVER);
    assert_eq!(since(&before).len(), 1, "{:?}", since(&before));
    // WebKit takes what the program runs in a page for its person's press.
    says(app, MAIN, "day.focus(); day.click()");
    sleep(NEVER);
    assert_eq!(since(&before).len(), 1, "{:?}", since(&before));
}

#[cfg(windows)]
fn no_window_without_a_page(app: &AppHandle) {
    open(app, MAIN);
    hand(&["end", &id().to_string()]);
    until("its window is gone", || {
        app.get_webview_window(MAIN).is_none()
    });
}

/// The program itself, whose first window is closed before its page is there.
fn closed_at_once() -> bool {
    let its = Command::new(env!("CARGO_BIN_EXE_prism")).spawn();
    let its = its.expect("the program starts");
    let id = its.id();
    until("its window", || {
        on_screen(id).iter().any(|window| window.ends_with(" CYFR"))
    });
    hand(&["close", &id.to_string()]);
    let ended = ends(its, COMES);
    if ended != Some(0) {
        eprintln!("it ended with {ended:?}");
    }
    ended == Some(0)
}

// ── the windows ─────────────────────────────────────────────

struct Made;
impl Resource for Made {}

/// Does it on the thread that has the windows.
fn there<T: Send + 'static>(
    app: &AppHandle,
    does: impl FnOnce(&AppHandle) -> T + Send + 'static,
) -> T {
    let (tells, told) = mpsc::channel();
    let its = app.clone();
    app.run_on_main_thread(move || {
        let _ = tells.send(does(&its));
    })
    .expect("the windows have a thread");
    told.recv_timeout(COMES).expect("it does it")
}

/// Opens the window of `label` as the shell does, with a page that notes what
/// it hears. The application is before its person, as they start it: else what
/// is on the screen already may lie over it and take the press.
fn open(app: &AppHandle, label: &'static str) {
    there(app, move |app| {
        windows::make(app, label, u64::from(id()), Made).expect("it is made");
        windows::arrange(app);
        if let Some(main) = app.get_webview_window(label).filter(|_| label == MAIN) {
            main.set_focus().expect("it comes to the front");
        }
    });
    until("its page", || {
        asks(app, label, "document.readyState").as_deref() == Some(r#""complete""#)
    });
    says(
        app,
        label,
        "globalThis.heard = [];
         for (const kind of ['pointerdown', 'keydown']) addEventListener(kind, () => heard.push(kind), true)",
    );
}

fn close(app: &AppHandle, label: &'static str) {
    there(app, move |app| {
        let window = app.get_webview_window(label).expect("it is open");
        window.destroy().expect("it goes");
    });
    until("it is gone", || app.get_webview_window(label).is_none());
    there(app, windows::arrange);
}

/// What the expression `script` comes to in the page of `label`, if anything.
fn asks(app: &AppHandle, label: &str, script: &str) -> Option<String> {
    let (tells, told) = mpsc::channel();
    let window = app.get_webview_window(label).expect("it is open");
    window
        .eval_with_callback(script, move |came| {
            let _ = tells.send(came);
        })
        .expect("it is told");
    told.recv_timeout(COMES).ok()
}

/// Runs `script` there. What comes to nothing may not be answered, so it is
/// made to come to something.
fn says(app: &AppHandle, label: &str, script: &str) {
    let done = asks(app, label, &format!("(() => {{ {script} }})(), 'done'"));
    assert_eq!(done.as_deref(), Some(r#""done""#));
}

/// What the application's page heard of its person.
fn heard(app: &AppHandle) -> String {
    asks(app, MAIN, "globalThis.heard").expect("it answers")
}

fn until(what: &str, is: impl Fn() -> bool) {
    let most = Instant::now() + COMES;
    while !is() {
        assert!(Instant::now() < most, "it did not come: {what}");
        sleep(Duration::from_millis(100));
    }
}

// ── the person ──────────────────────────────────────────────

/// Presses the application's page near its left edge, where nothing of CYFR's
/// own window is.
fn press(app: &AppHandle) {
    let main = app.get_webview_window(MAIN).expect("it is open");
    let at = main.outer_position().expect("it is somewhere");
    let size = main.outer_size().expect("it has a size");
    // A Mac's pointer goes by points, and Windows' by what the screen has.
    let by = match cfg!(target_os = "macos") {
        true => main.scale_factor().expect("its screen has one"),
        false => 1.0,
    };
    let x = (f64::from(at.x) / by + 60.0).round();
    let y = ((f64::from(at.y) + f64::from(size.height) / 2.0) / by).round();
    hand(&["press", &x.to_string(), &y.to_string()]);
}

/// The windows on the screen that are the program's of process `of`, or its
/// engine's: a number each, and what it is called.
fn on_screen(of: u32) -> BTreeSet<String> {
    let seen = hand(&["windows", &of.to_string()]);
    seen.lines().map(str::to_owned).collect()
}

/// What this program has on the screen that was not there `before`.
fn since(before: &BTreeSet<String>) -> Vec<String> {
    let number = |window: &str| window.split(' ').next().map(str::to_owned);
    let known: BTreeSet<_> = before.iter().map(|it| number(it)).collect();
    on_screen(id())
        .into_iter()
        .filter(|window| !known.contains(&number(window)))
        .collect()
}

/// The hand and the eye, compiled once for all of the tries.
const HAND: &str = concat!(env!("CARGO_TARGET_TMPDIR"), "/hand.exe");

fn make_hand() {
    const HERE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/wall");
    let mut command = if cfg!(windows) {
        let mut command = Command::new("powershell");
        command.args(["-NoProfile", "-Command"]).arg(format!(
            "$ErrorActionPreference = 'Stop'; Add-Type -Path '{HERE}/hand.cs' \
             -OutputType ConsoleApplication -OutputAssembly '{HAND}' \
             -ReferencedAssemblies System.Management"
        ));
        command
    } else {
        let mut command = Command::new("xcrun");
        command.args(["swiftc", &format!("{HERE}/hand.swift"), "-o", HAND]);
        command
    };
    let done = command.output().expect("there is a compiler");
    let said = String::from_utf8_lossy(&done.stderr);
    assert!(done.status.success(), "{said}");
}

/// Does it as a person's hand would, and says what their eye sees.
fn hand(does: &[&str]) -> String {
    let done = Command::new(HAND).args(does).output();
    let done = done.expect("it was made");
    let said = String::from_utf8_lossy(&done.stderr);
    assert!(done.status.success(), "{does:?}: {said}");
    String::from_utf8_lossy(&done.stdout).into_owned()
}
