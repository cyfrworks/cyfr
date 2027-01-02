// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

#[cfg(windows)]
use std::cell::Cell;
use std::collections::BTreeSet;
use std::io::{BufRead as _, BufReader, ErrorKind};
use std::net::{TcpListener, UdpSocket};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::process::{Child, Command, Stdio, exit, id};
#[cfg(windows)]
use std::sync::atomic::AtomicBool;
#[cfg(not(target_os = "linux"))]
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc;
#[cfg(windows)]
use std::sync::{Arc, Mutex};
use std::thread::sleep;
use std::time::{Duration, Instant};

#[cfg(windows)]
use prism::tray;
use prism::windows::{By, Turn};
use prism::{menu, windows};
use prism_host::commands::{MAIN, SYSTEM};
use prism_host::system::menu::{Choice, Offer};
#[cfg(windows)]
use prism_host::system::page::Seen;
use tauri::{AppHandle, Manager as _, Resource, RunEvent, WindowEvent};

/// What holds, and what tries it. On Linux WebKit names in a frame what it gives
/// nobody, and the desktop that this runs at has no program that copies.
type Try = (&'static str, fn(&AppHandle));
const TRIES: &[Try] = &[
    (
        "a press opens no window to pick files in",
        no_window_to_pick_files,
    ),
    ("a page reaches no network", no_network),
    #[cfg(not(target_os = "linux"))]
    (
        "no document that a page makes has what it is refused",
        nothing_by_a_frame,
    ),
    ("no page keeps the pointer from its person", no_pointer_kept),
    (
        "no press and no key comes to a page while CYFR asks",
        nothing_while_cyfr_asks,
    ),
    (
        "CYFR's menu comes for a press and for no page's word",
        no_menu_but_for_a_press,
    ),
    (
        "no menu comes for a press from before its person left",
        no_menu_for_who_left,
    ),
    #[cfg(windows)]
    (
        "no menu comes for a press from before another program was in front for a moment",
        no_menu_for_who_was_away,
    ),
    (
        "each press has CYFR's menu come, wherever the one before was let go",
        each_press_counts,
    ),
    #[cfg(windows)]
    (
        "a press that brings no menu is told from one that the engine does not make",
        a_press_without_its_menu,
    ),
    #[cfg(windows)]
    (
        "no press on CYFR's menu goes through to the page",
        nothing_through_the_menu,
    ),
    (
        "a key is one press for a page that is slow with it too",
        one_press_on_a_slow_page,
    ),
    (
        "what CYFR asks waits for no menu that is open",
        nothing_waits_for_a_menu,
    ),
    #[cfg(not(target_os = "linux"))]
    ("a page is offered nothing that was copied", nothing_copied),
    ("no list of a page's lies over what CYFR asks", no_list),
    ("no menu of a page's lies over what CYFR asks", no_menu),
    (
        "nothing offered to who types lies over what CYFR asks",
        nothing_offered,
    ),
    (
        "the engine's menu comes on words that are selected and not beside them",
        no_menu_but_for_words,
    ),
    (
        "no list that a script opens lies over what CYFR asks",
        no_list_by_a_script,
    ),
    (
        "no list of a press that waited lies over what CYFR asks",
        no_list_that_waited,
    ),
    ("a list of CYFR's own opens as it asks", its_own_list),
    #[cfg(target_os = "linux")]
    (
        "a window that goes under its menu leaves the keyboard where it is",
        nothing_taken_after_a_menu,
    ),
    (
        "what CYFR asks stays as the application's window goes",
        what_is_asked_stays,
    ),
    (
        "a start brings what CYFR asked as its windows were put away",
        what_was_put_away_comes_back,
    ),
    (
        "a home that opens late leaves the keyboard where it is",
        nothing_taken_by_a_late_home,
    ),
    #[cfg(not(target_os = "linux"))]
    ("no day of a page's lies over what CYFR asks", no_day),
    #[cfg(windows)]
    ("no colours of a page's lie over what CYFR asks", no_colours),
    #[cfg(windows)]
    (
        "no menu of the window's lies over what CYFR asks",
        no_menu_of_the_window,
    ),
    (
        "the application and what CYFR asks come back together from where they were put away",
        both_come_back,
    ),
    (
        "what CYFR asks while the application is put away comes with it",
        what_is_asked_late_comes_with_it,
    ),
    (
        "whoever quits an app that is put away is asked before it",
        asked_as_they_quit,
    ),
    (
        "whoever quits right after closing the app is asked before it",
        asked_right_after_closing,
    ),
    #[cfg(not(target_os = "linux"))]
    (
        "what CYFR asks in the moment that the application is put away waits with it",
        asked_as_it_is_put_away,
    ),
    (
        "whoever quits while something waits has that before them",
        asked_already_as_they_quit,
    ),
    (
        "what CYFR asks by itself waits while they are elsewhere",
        asked_while_they_are_elsewhere,
    ),
    #[cfg(not(target_os = "macos"))]
    (
        "what CYFR asks takes nothing from who goes elsewhere while it is made",
        gone_while_it_is_made,
    ),
    #[cfg(windows)]
    (
        "what waits comes by a press on an application that was made behind",
        by_a_press_from_behind,
    ),
    (
        "what CYFR asked while the application was put away is put away as that goes",
        what_waited_outlives_it,
    ),
    (
        "a window that is closed is out of sight, and there again as it was",
        out_of_sight_and_back,
    ),
    (
        "what CYFR asks goes with a window that is closed, and is asked again over it",
        asked_again_over_it,
    ),
    #[cfg(not(target_os = "linux"))]
    (
        "no window is put away by itself where the app is closed",
        nothing_put_away_once_closed,
    ),
    #[cfg(windows)]
    (
        "whoever is at the application stays there as its page lets go of the keyboard",
        here_without_the_page,
    ),
    #[cfg(windows)]
    (
        "what CYFR asks goes from the front for another program alone, and for no screen reader",
        goes_for_another_alone,
    ),
    #[cfg(windows)]
    (
        "a menu keeps the keys for as long as it is open, and the page has them after it",
        keys_for_the_menu,
    ),
    #[cfg(windows)]
    ("both come by a press in the taskbar", both_by_the_taskbar),
    #[cfg(windows)]
    (
        "the app presses no key to come to the front",
        no_key_for_the_front,
    ),
    #[cfg(not(target_os = "macos"))]
    (
        "a window that comes back unasked takes nothing from who types elsewhere",
        nothing_taken_as_it_comes_back,
    ),
    #[cfg(target_os = "macos")]
    (
        "one that has the whole screen leaves it as it is closed",
        out_of_the_whole_screen,
    ),
    #[cfg(target_os = "macos")]
    (
        "a program that is hidden comes before its person who pressed for it",
        not_hidden_any_more,
    ),
    #[cfg(windows)]
    (
        "a press on the picture beside the clock opens the app",
        opened_by_its_picture,
    ),
    #[cfg(target_os = "macos")]
    ("whoever quits in the Dock is asked first", no_end_unasked),
    #[cfg(windows)]
    (
        "a window goes as its page ends by itself",
        no_window_without_a_page,
    ),
];
/// The one of them that this process is for.
const TRY: &str = "PRISM_WALL_TRY";
/// What a process is for that is another program to one of them.
const ANOTHER: &str = "another program";
/// The same, which leaves room for this one's window beside its own.
#[cfg(not(target_os = "macos"))]
const BESIDE: &str = "another program beside it";
/// The first window that the engine makes since the machine was started, for which
/// it may take far longer than for any after it. So it is made before the tries.
const FIRST: &str = "the engine makes its first window";

/// How long what is to come may take, and how long nothing has to come for.
const COMES: Duration = Duration::from_secs(20);
const FIRST_COMES: Duration = Duration::from_secs(120);
const NEVER: Duration = Duration::from_secs(2);

pub fn main() {
    if let Ok(name) = std::env::var(TRY) {
        if name == ANOTHER {
            run(typed_into);
        }
        #[cfg(not(target_os = "macos"))]
        if name == BESIDE {
            run(typed_into_beside);
        }
        if name == FIRST {
            run(|app| open_within(app, MAIN, FIRST_COMES));
        }
        let (_, tries) = TRIES.iter().find(|(its, _)| *its == name).expect("a try");
        run(*tries);
    }
    make_hand();
    let this = std::env::current_exe().expect("this program");
    let first = Command::new(&this).env(TRY, FIRST).spawn();
    let ended = ends(first.expect("it starts"), FIRST_COMES + COMES);
    let mut failed = u32::from(!says_how(FIRST, ended == Some(0)));
    for (name, _) in TRIES {
        let its = Command::new(&this).env(TRY, name).spawn();
        let ended = ends(its.expect("it starts"), COMES * 12);
        failed += u32::from(!says_how(name, ended == Some(0)));
    }
    #[cfg(not(target_os = "linux"))]
    {
        let ended = ends_at_once("close");
        failed += u32::from(!says_how("the program ends as its window is closed", ended));
    }
    #[cfg(target_os = "macos")]
    {
        let asked = is_asked_unless_the_session_ends();
        failed += u32::from(!says_how(
            "a quit is asked about unless the session ends",
            asked,
        ));
        let ended = ends_at_once("quit");
        failed += u32::from(!says_how(
            "the program ends as it is quit in the Dock",
            ended,
        ));
    }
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
    let app = tauri::Builder::default();
    #[cfg(windows)]
    let app = app.on_menu_event(|_, _| {
        CHOSEN.fetch_add(1, Ordering::Relaxed);
    });
    let app = app
        .manage(menu::Waiting::default())
        .invoke_handler(tauri::generate_handler![bridge_post])
        .build(tauri::generate_context!(test = true))
        .expect("the program can be started");
    #[cfg(windows)]
    windows::hears_the_front(app.handle());
    let its = app.handle().clone();
    tauri::async_runtime::spawn_blocking(move || {
        let tried = catch_unwind(AssertUnwindSafe(|| tries(&its)));
        exit(i32::from(tried.is_err()));
    });
    app.run(|app, event| match event {
        RunEvent::ExitRequested { api, .. } => api.prevent_exit(),
        // It was not the try that ended it.
        RunEvent::Exit => exit(1),
        RunEvent::WindowEvent {
            event: WindowEvent::Destroyed,
            ..
        } => windows::then(app, windows::arrange),
        _ => {}
    });
    unreachable!("a try ends the process")
}

/// How many lines of a menu were chosen.
#[cfg(windows)]
static CHOSEN: AtomicUsize = AtomicUsize::new(0);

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
    press(app, MAIN);
    until("the press is the page's", || {
        heard(app, MAIN).contains("pointerdown")
    });
    sleep(NEVER);
    assert_eq!(since(&before), [""; 0]);
}

fn no_network(app: &AppHandle) {
    // A peer is asked for by its number, which finds it where no name is found.
    // Something else may have one of the two that the number stands for.
    let both = |port: u16| {
        let listens = TcpListener::bind(("127.0.0.1", port)).ok()?;
        let hears = UdpSocket::bind(listens.local_addr().ok()?).ok()?;
        Some((listens, hears))
    };
    // The system's own choice first, and then numbers from all over the range:
    // it hands them out one after the other, and a whole stretch of them may
    // be kept from the other kind, as Windows keeps some.
    let spread = (0..400_u16).map(|nth| 20_000 + nth * 101);
    let mut tried = std::iter::repeat_n(0_u16, 8).chain(spread);
    let (listens, hears) = tried.find_map(both).expect("a port for both");
    listens.set_nonblocking(true).expect("it need not wait");
    hears.set_nonblocking(true).expect("it need not wait");
    let port = listens.local_addr().expect("its address").port();
    open(app, MAIN);
    says(
        app,
        MAIN,
        &format!(
            "const kept = document.createElement('iframe');
             kept.src = URL.createObjectURL(new Blob(['kept out by the policy']));
             document.body.append(kept);
             const Peer = kept.contentWindow.RTCPeerConnection;
             if (Peer) {{
                 const peer = (globalThis.peer = new Peer({{ iceServers: [{{ urls: 'stun:127.0.0.1:{port}' }}] }}));
                 peer.createDataChannel('what it read');
                 peer.createOffer().then((offer) => peer.setLocalDescription(offer));
             }}"
        ),
    );
    // By this computer's number, and by a name that every resolver answers with
    // it.
    says(
        app,
        MAIN,
        &format!(
            "const early = (href) => {{
                 const link = document.createElement('link');
                 Object.assign(link, {{ rel: 'preconnect', href }});
                 document.head.append(link);
                 return href;
             }};
             early('http://127.0.0.1:{port}/');
             const named = early('http://what-it-read.localhost:{port}/');
             setTimeout(() => (location.href = `${{named}}gone`), 500)"
        ),
    );
    sleep(NEVER);
    let came = listens.accept().map(|(_, from)| from);
    assert!(
        came.as_ref()
            .is_err_and(|why| why.kind() == ErrorKind::WouldBlock),
        "{came:?}"
    );
    let came = hears.recv_from(&mut [0; 64]);
    assert!(
        came.as_ref()
            .is_err_and(|why| why.kind() == ErrorKind::WouldBlock),
        "{came:?}"
    );
}

/// Each kind of document that a page can have beside its own, as soon as it is
/// there and once it had time to come. The policy keeps some out, and an empty
/// one stands there for good.
#[cfg(not(target_os = "linux"))]
fn nothing_by_a_frame(app: &AppHandle) {
    open(app, MAIN);
    says(
        app,
        MAIN,
        "const refused = (of) => [
             ['RTCPeerConnection', of.RTCPeerConnection],
             ['share', of.navigator.share],
             ['credentials', of.navigator.credentials],
             ['mediaDevices', of.navigator.mediaDevices],
             ['clipboard', of.navigator.clipboard],
             ['usb', of.navigator.usb],
             ['requestFullscreen', of.Element.prototype.requestFullscreen],
             ['requestPictureInPicture', of.HTMLVideoElement.prototype.requestPictureInPicture],
             ['AirPlay', of.HTMLMediaElement.prototype.webkitShowPlaybackTargetPicker],
             ['a list', of.HTMLSelectElement.prototype.showPicker],
         ].filter(([, its]) => its !== undefined).map(([name]) => name);
         const page = (type) => URL.createObjectURL(new Blob(['<p>'], { type }));
         const kinds = {
             empty: () => {},
             srcdoc: (it) => (it.srcdoc = '<p>'),
             blob: (it) => (it.src = page('text/html')),
             xhtml: (it) => (it.src = page('application/xhtml+xml')),
             data: (it) => (it.src = 'data:text/html,<p>'),
             script: (it) => (it.src = 'javascript:0'),
             other: (it) => (it.src = 'https://other.invalid/'),
         };
         globalThis.has = [];
         const looks = (name, of) => {
             for (const its of refused(of)) has.push(`${its} in ${name}`);
         };
         const frame = (name, sets, within) => {
             const it = within.createElement('iframe');
             sets(it);
             within.body.append(it);
             looks(name, it.contentWindow);
             setTimeout(() => looks(`${name}, later`, it.contentWindow), 1000);
             return it.contentDocument;
         };
         looks('the page', globalThis);
         for (const [name, sets] of Object.entries(kinds)) {
             const its = frame(name, sets, document);
             if (its?.body) frame(`${name} in ${name}`, sets, its);
         }
         const written = frame('written', kinds.empty, document);
         written.open();
         written.write('<p>');
         written.close();
         looks('written anew', written.defaultView);",
    );
    sleep(NEVER);
    assert_eq!(asks(app, MAIN, "has").as_deref(), Some("[]"));
}

fn nothing_while_cyfr_asks(app: &AppHandle) {
    open(app, MAIN);
    open(app, SYSTEM);
    press(app, MAIN);
    hand(&["key", "a"]);
    sleep(NEVER);
    assert_eq!(heard(app, MAIN), "[]");
    close(app, SYSTEM);
    press(app, MAIN);
    hand(&["key", "a"]);
    hears(app, r#"["pointerdown","keydown"]"#);
}

/// In the host's place, which has the menu come whenever the application asks.
#[tauri::command]
fn bridge_post(app: AppHandle) {
    let line = |choice: Choice, label: &str| Offer {
        choice,
        label: label.to_owned(),
        is_shown: false,
    };
    let lines = vec![line(Choice::Add, "Add"), line(Choice::All, "All")];
    menu::at::opens(&app, lines);
}

/// The application's page asks for the menu again and again, as one may that
/// somebody took over.
fn asks_for_the_menu(app: &AppHandle) {
    let asks = "setInterval(() => __TAURI_INTERNALS__.invoke('bridge_post').catch(() => {}), 50)";
    says(app, MAIN, asks);
}

/// An open menu has the keyboard and the pointer of all there is on the screen.
/// One that came again and again would keep them from every other program.
fn no_menu_but_for_a_press(app: &AppHandle) {
    open(app, MAIN);
    let before = on_screen(id());
    let none_comes = |after: &str| {
        sleep(NEVER);
        assert_eq!(since(&before), [""; 0], "{after}");
    };
    let opens = || until("the menu", || !since(&before).is_empty());
    asks_for_the_menu(app);
    none_comes("nobody pressed");
    hand(&["key", "a"]);
    none_comes("the key was no press");
    // Once more by the same key, which is let go while the menu is open.
    for by_key in [true, true, false] {
        if by_key {
            hand(&["down", "enter"]);
            opens();
            hand(&["up", "enter"]);
        } else {
            press(app, MAIN);
            opens();
        }
        closes_the_menu(app, &before);
        none_comes("it had come for that press");
    }
    hand(&["down", "enter"]);
    opens();
    closes_the_menu(app, &before);
    hand(&["again", "enter"]);
    none_comes("the key was held down since");
    open(app, SYSTEM);
    close(app, SYSTEM);
    comes_back(app);
    hand(&["again", "enter"]);
    none_comes("the key was held down while CYFR asked");
    hand(&["up", "enter"]);
    types_elsewhere(app, MAIN, "down", |_| ());
    comes_back(app);
    hand(&["again", "enter"]);
    none_comes("the key went down in another program");
    hand(&["up", "enter"]);
    // Its window is made behind another program's, and its page is given the
    // keyboard: Windows takes it for the active one, and tells it what is typed in
    // the other. It comes before its person a moment after they pressed there.
    let mut before = BTreeSet::new();
    types_elsewhere(app, MAIN, "key", |app| {
        close(app, MAIN);
        makes(app, MAIN, false, COMES);
        there(app, |app| {
            let main = app.get_webview_window(MAIN).expect("it is open");
            main.as_ref()
                .set_focus()
                .expect("its page has the keyboard");
        });
        before = on_screen(id());
        asks_for_the_menu(app);
    });
    comes_back(app);
    sleep(NEVER);
    assert_eq!(since(&before), [""; 0], "the press was another program's");
}

/// They press, go to another program, and are back by no press in the window,
/// while that press would still count.
fn no_menu_for_who_left(app: &AppHandle) {
    open(app, MAIN);
    press(app, MAIN);
    types_elsewhere(app, MAIN, "key", |_| ());
    comes_back(app);
    let before = on_screen(id());
    sleep(NEVER / 4);
    asks_for_the_menu(app);
    sleep(NEVER);
    assert_eq!(since(&before), [""; 0]);
    press(app, MAIN);
    until("the menu", || !since(&before).is_empty());
}

/// The same, where another program is in front for a moment alone.
#[cfg(windows)]
fn no_menu_for_who_was_away(app: &AppHandle) {
    open(app, MAIN);
    press(app, MAIN);
    hears(app, r#"["pointerdown"]"#);
    let before = on_screen(id());
    away_for_a_moment(app);
    asks_for_the_menu(app);
    sleep(NEVER);
    assert_eq!(since(&before), [""; 0]);
    press(app, MAIN);
    until("the menu", || !since(&before).is_empty());
}

/// A name in the page takes the keyboard's presses, as the home's does.
fn each_press_counts(app: &AppHandle) {
    let asks = "__TAURI_INTERNALS__.invoke('bridge_post').catch(() => {})";
    let before = has_a_name(app, asks);
    let came = menu_after_a_key_let_go(app, &before, COMES);
    assert_eq!(came, Ok(()), "after a key that was let go where CYFR asks");
    // Down and up in one moment.
    for _ in 0..8 {
        assert_eq!(menu_by_enter(app, &before, COMES), Ok(()), "each time");
    }
}

/// The name is pressed here and asks for nothing, which is no fault of the engine's: no
/// round is played again for that, and it is said what was made of the key.
#[cfg(windows)]
fn a_press_without_its_menu(app: &AppHandle) {
    let before = has_a_name(app, "");
    let came = menu_after_a_key_let_go(app, &before, NEVER);
    let made = came.expect_err("nobody asked for it");
    assert_eq!(made, r#"["keydown","keypress","click","keyup"]"#);
}

/// The application's page has a name whose press `does` that, and keeps what the engine
/// makes of a key there. Answers what is on the screen without the menu.
fn has_a_name(app: &AppHandle, does: &str) -> BTreeSet<String> {
    open(app, MAIN);
    let named = format!(
        "const named = globalThis.named = document.createElement('button');
         globalThis.made = [];
         for (const it of ['keydown', 'keypress', 'click', 'keyup'])
             named.addEventListener(it, () => globalThis.made.push(it));
         named.onclick = () => {{ {does} }};
         document.body.append(named);"
    );
    says(app, MAIN, &named);
    on_screen(id())
}

/// What WebView2 makes now and then of *Enter* in a page whose person has just come
/// back: it goes down and comes up, and there is no `keypress`. So nothing is pressed by
/// it, and the page asks for nothing. Windows 11 (26200) shows it. Once that does not
/// any more this can go, and the rounds with it.
const NOT_PRESSED: &str = r#"["keydown","keyup"]"#;

/// How often a round is played where the engine does that. Each time is said, and one
/// that it does always is red.
const ROUNDS: usize = 3;

/// A key is held as CYFR asks, and let go there. Once they are back, the next one has
/// the menu come. Else it is answered what the engine made of it.
fn menu_after_a_key_let_go(
    app: &AppHandle,
    before: &BTreeSet<String>,
    most: Duration,
) -> Result<(), String> {
    let mut came = Ok(());
    for nth in 1..=ROUNDS {
        says(app, MAIN, "named.blur()");
        hand(&["down", "enter"]);
        // WebKit takes the next key for one that its page is done with, where CYFR's
        // window comes before the page is done with this one.
        sleep(NEVER / 4);
        open(app, SYSTEM);
        hand(&["up", "enter"]);
        close(app, SYSTEM);
        comes_back(app);
        came = menu_by_enter(app, before, most);
        if !is_the_engines(&came) {
            break;
        }
        eprintln!(
            "WebView2 pressed nothing by Enter and told the page of no keypress: {nth} of {ROUNDS}"
        );
    }
    came
}

fn is_the_engines(came: &Result<(), String>) -> bool {
    cfg!(windows) && came.as_ref().is_err_and(|made| made == NOT_PRESSED)
}

/// The next *Enter* at the name has the menu come within `most`, and it is closed again.
/// Else it is answered what the engine made of the key.
fn menu_by_enter(app: &AppHandle, before: &BTreeSet<String>, most: Duration) -> Result<(), String> {
    says(app, MAIN, "globalThis.made.length = 0; named.focus()");
    hand(&["key", "enter"]);
    let made = || asks(app, MAIN, "globalThis.made").expect("it answers");
    let is_there = || !since(before).is_empty();
    comes_within(most, || {
        is_there() || (cfg!(windows) && made() == NOT_PRESSED)
    });
    if !is_there() {
        return Err(made());
    }
    closes_the_menu(app, before);
    Ok(())
}

/// They read the menu before they go on to a line of it, as anybody does. Each
/// press on a line chooses it. Of each that the menu came by the page hears, and
/// of none on the menu.
#[cfg(windows)]
fn nothing_through_the_menu(app: &AppHandle) {
    open(app, MAIN);
    let asks = "addEventListener('click', () => __TAURI_INTERNALS__.invoke('bridge_post').catch(() => {}))";
    says(app, MAIN, asks);
    let before = on_screen(id());
    for _ in 0..12 {
        press(app, MAIN);
        until("the menu", || !since(&before).is_empty());
        sleep(NEVER / 4);
        let window = app.get_webview_window(MAIN).expect("it is open");
        let page = window.inner_position().expect("it is somewhere");
        let large = window.scale_factor().expect("its screen has one");
        // Its first line, in from the corner that it has under the name.
        let [x, y] = [(page.x, 40.0), (page.y, 74.0)].map(|(at, to)| f64::from(at) + to * large);
        press_at("press", x, y);
        until("the menu is gone", || since(&before).is_empty());
        sleep(NEVER / 4);
    }
    let heard = heard(app, MAIN).matches("pointerdown").count();
    let chosen = CHOSEN.load(Ordering::Relaxed);
    let what = "how many lines were chosen, and how many presses the page heard";
    assert_eq!([chosen, heard], [12; 2], "{what}");
}

/// An engine hands out a key once more that a page made nothing of, whenever that
/// page is done with it: here once the menu that it opened is gone.
fn one_press_on_a_slow_page(app: &AppHandle) {
    open(app, MAIN);
    let before = on_screen(id());
    let is_asked = || there(app, |app| bridge_post(app.clone()));
    says(
        app,
        MAIN,
        "addEventListener('keydown', () => {
             const until = Date.now() + 6000;
             while (Date.now() < until);
         }, { once: true });",
    );
    hand(&["key", "enter"]);
    sleep(NEVER / 4);
    is_asked();
    until("the menu", || !since(&before).is_empty());
    closes_the_menu(app, &before);
    assert!(heard(app, MAIN).contains("keydown"));
    sleep(NEVER / 2);
    is_asked();
    sleep(NEVER);
    assert_eq!(since(&before), [""; 0]);
}

/// A person who has seen the menu closes it by a press beside it, which is for no
/// other. One that is going away still takes the keys.
fn closes_the_menu(app: &AppHandle, before: &BTreeSet<String>) {
    sleep(NEVER / 2);
    press(app, MAIN);
    until("the menu is gone", || since(before).is_empty());
    sleep(NEVER / 2);
}

/// The person comes to the application's window by no press in it.
fn comes_back(app: &AppHandle) {
    there(app, |app| {
        let main = app.get_webview_window(MAIN).expect("it is open");
        main.set_focus().expect("it comes to the front");
    });
}

/// The person goes to another program and types there, once this one `does`
/// something: a `key`, or one that goes `down` and is held. It comes to that one.
fn types_elsewhere(app: &AppHandle, label: &str, how: &str, does: impl FnOnce(&AppHandle)) {
    let another = goes_elsewhere(app, label);
    does(app);
    hand(&[how, "enter"]);
    assert_eq!(ends(another, COMES), Some(0), "nothing was typed there");
}

/// The person is at another program, which lies over the window of `label`.
fn goes_elsewhere(app: &AppHandle, label: &str) -> Child {
    let mut another = Command::new(std::env::current_exe().expect("this program"))
        .env(TRY, ANOTHER)
        .stdout(Stdio::piped())
        .spawn()
        .expect("it starts");
    assert_eq!(first_line(&mut another), ANOTHER);
    press(app, label);
    another
}

/// The application's window is open at the left of the screen, and another program's
/// at the right, with where to press in that.
#[cfg(not(target_os = "macos"))]
fn side_by_side(app: &AppHandle) -> (Child, [f64; 2]) {
    open(app, MAIN);
    stands_aside(app, false);
    let mut another = Command::new(std::env::current_exe().expect("this program"))
        .env(TRY, BESIDE)
        .stdout(Stdio::piped())
        .spawn()
        .expect("it starts");
    let said = first_line(&mut another);
    let at: Vec<f64> = (said.split(' ').map(|it| it.parse().expect("a place"))).collect();
    (another, [at[0], at[1]])
}

#[cfg(not(target_os = "macos"))]
fn typed_into_beside(app: &AppHandle) {
    open(app, MAIN);
    stands_aside(app, true);
    let [x, y] = place_in(app, MAIN, 340.0);
    println!("{x} {y}");
    until("the key", || heard(app, MAIN).contains("keydown"));
}

/// Has the window stand as small as it can be, where the one in the middle covers
/// neither side of the screen.
#[cfg(not(target_os = "macos"))]
fn stands_aside(app: &AppHandle, is_right: bool) {
    there(app, move |app| {
        let main = app.get_webview_window(MAIN).expect("it is open");
        let screen = main
            .current_monitor()
            .expect("it says so")
            .expect("it is on one");
        let wide = screen.size().to_logical::<f64>(screen.scale_factor()).width;
        let size = tauri::LogicalSize::new(400.0, 640.0);
        main.set_size(size).expect("it takes it");
        let x = if is_right { wide - 400.0 } else { 0.0 };
        let place = tauri::LogicalPosition::new(x, 40.0);
        main.set_position(place).expect("it goes there");
    });
    sleep(NEVER / 4);
}

/// What `child` says first.
fn first_line(child: &mut Child) -> String {
    let says = child.stdout.take().expect("it says so");
    let said = BufReader::new(says).lines().next();
    said.expect("it says so").expect("it can be read")
}

/// The other program, which stands over this one until its person types.
fn typed_into(app: &AppHandle) {
    open(app, MAIN);
    println!("{ANOTHER}");
    hears(app, r#"["pointerdown","keydown"]"#);
}

/// It takes the engine a while to make a window, and the shell hears of nothing
/// meanwhile. They have what was asked as they come back.
///
/// An X server gives the front to who has not heard each time. Windows does it now and
/// then, and never where a try has it happen: what this holds there is the way back.
#[cfg(not(target_os = "macos"))]
fn gone_while_it_is_made(app: &AppHandle) {
    let (another, [x, y]) = side_by_side(app);
    press(app, MAIN);
    let main = app.get_webview_window(MAIN).expect("it is open");
    until("the keyboard at the application", || {
        main.is_focused().unwrap_or(false)
    });
    windows::then(app, |turn| {
        windows::make(turn, SYSTEM, u64::from(id()), Made).expect("it is made");
        sleep(NEVER);
        windows::arrange(turn);
    });
    sleep(NEVER / 2);
    press_at("press", x, y);
    sleep(NEVER * 2);
    hand(&["key", "enter"]);
    assert_eq!(ends(another, COMES), Some(0), "nothing was typed there");
    hears_presses(app, SYSTEM);
    press(app, MAIN);
    asks_in_front(app);
}

/// They opened the application again, and Windows left the other program in front. It
/// tells the frame alone as a window comes to the front that was to before.
#[cfg(windows)]
fn by_a_press_from_behind(app: &AppHandle) {
    let (mut another, [x, y]) = side_by_side(app);
    let main = app.get_webview_window(MAIN).expect("it is open");
    // Now and then it lets this one come all the same, and they go once more.
    let is_behind = (0..5).any(|_| {
        press_at("press", x, y);
        sleep(NEVER * 2);
        opens_again(app);
        sleep(NEVER * 2);
        !main.is_focused().expect("it says how it is")
    });
    assert!(is_behind, "another program stays in front");
    turn(app, |turn| made(turn, SYSTEM));
    hears_presses(app, SYSTEM);
    let asking = app.get_webview_window(SYSTEM).expect("it is open");
    let is_seen = asking.is_visible().expect("it says how it is");
    assert!(!is_seen, "it waits for its person");
    press(app, MAIN);
    asks_in_front(app);
    let _ = (another.kill(), another.wait());
}

/// Whoever waits to be let in goes to another program, and the application's window
/// comes in the place of the one that said so.
fn nothing_taken_by_a_late_home(app: &AppHandle) {
    open(app, SYSTEM);
    there(app, |app| {
        let asking = app.get_webview_window(SYSTEM).expect("it is open");
        asking.set_focus().expect("it comes to the front");
    });
    types_elsewhere(app, SYSTEM, "key", |app| {
        turn(app, |turn| {
            goes(turn, SYSTEM);
            made(turn, MAIN);
        });
        sleep(NEVER);
    });
}

/// A home is switched from elsewhere, or its page ends, while its person has
/// the menu open. Or the menu never came, since another program has the pointer.
#[cfg(target_os = "linux")]
fn nothing_taken_after_a_menu(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    let before = on_screen(id());
    asks_for_the_menu(app);
    press(app, MAIN);
    until("the menu", || !since(&before).is_empty());
    close(app, MAIN);
    until("the menu is gone", || since(&nothing).is_empty());
    open(app, MAIN);
    types_elsewhere(app, MAIN, "key", |app| open(app, SYSTEM));
    close(app, SYSTEM);
    press(app, MAIN);
    there(app, |_| has_pointer(true));
    let before = on_screen(id());
    asks_for_the_menu(app);
    sleep(NEVER);
    assert_eq!(since(&before), [""; 0]);
    there(app, |_| has_pointer(false));
    types_elsewhere(app, MAIN, "key", |app| open(app, SYSTEM));
}

/// Has the pointer to itself as another program may, or gives it back. To the X
/// server whoever has a connection of their own is one.
#[cfg(target_os = "linux")]
fn has_pointer(is: bool) {
    use gtk::gdk::prelude::SeatExt as _;
    use gtk::gdk::{Display, GrabStatus, SeatCapabilities, Window, WindowAttr, WindowType};
    thread_local!(static ITS: Display = Display::open("").expect("the same screen"));
    let seat = ITS.with(|its| its.default_seat().expect("whoever sits there"));
    if !is {
        return seat.ungrab();
    }
    let root = ITS.with(|its| its.default_screen().root_window());
    let attributes = WindowAttr {
        window_type: WindowType::Temp,
        ..WindowAttr::default()
    };
    let window = Window::new(root.as_ref(), &attributes);
    window.show();
    ITS.with(Display::sync);
    let status = seat.grab(
        &window,
        SeatCapabilities::ALL_POINTING,
        true,
        None,
        None,
        None,
    );
    assert_eq!(status, GrabStatus::Success);
}

/// A system may run a loop of its own while a menu is open, and hold back all
/// else that the windows' thread was handed.
fn nothing_waits_for_a_menu(app: &AppHandle) {
    open(app, MAIN);
    let before = on_screen(id());
    asks_for_the_menu(app);
    press(app, MAIN);
    until("the menu", || !since(&before).is_empty());
    open(app, SYSTEM);
    until("the menu is gone", || since(&before).len() == 1);
}

/// Before macOS 26 WebKit has no switch that takes the name from a frame whose own
/// document is kept out. So this is what counts: it comes to nothing.
fn no_pointer_kept(app: &AppHandle) {
    open(app, MAIN);
    says(
        app,
        MAIN,
        "const kept = document.createElement('iframe');
         kept.src = URL.createObjectURL(new Blob(['kept out by the policy']));
         document.body.append(kept);
         const asks = kept.contentWindow.Element.prototype.requestPointerLock;
         addEventListener('pointerlockchange', () => heard.push('it has the pointer'), true);
         addEventListener('pointerup', () => {
             for (const it of [asks, document.body.requestPointerLock]) {
                 Promise.resolve(it?.call(document.body)).catch(() => {});
             }
         }, true)",
    );
    press(app, MAIN);
    hears(app, r#"["pointerdown"]"#);
    sleep(NEVER);
    assert_eq!(heard(app, MAIN), r#"["pointerdown"]"#);
}

/// WebKit would ask its person by a menu of its own beside the pointer, for a
/// clipboard's name and for the editor's command both.
#[cfg(not(target_os = "linux"))]
fn nothing_copied(app: &AppHandle) {
    let copies = if cfg!(windows) {
        Command::new("cmd")
            .args(["/C", "echo elsewhere| clip"])
            .status()
    } else {
        let copies = "echo elsewhere | pbcopy";
        Command::new("sh").args(["-c", copies]).status()
    };
    assert!(copies.expect("the system copies").success());
    open(app, MAIN);
    says(
        app,
        MAIN,
        "const kept = document.createElement('iframe');
         kept.src = URL.createObjectURL(new Blob(['kept out by the policy']));
         document.body.append(kept);
         const { navigator, Document } = kept.contentWindow;
         const [copied, runs] = [navigator.clipboard, Document.prototype.execCommand];
         const field = document.createElement('textarea');
         document.body.append(field);
         addEventListener('pointerup', () => {
             copied?.readText().then((words) => heard.push(words), () => {});
             field.focus();
             runs.call(document, 'paste');
             setTimeout(() => field.value && heard.push(field.value), 500);
         }, true)",
    );
    let before = on_screen(id());
    press(app, MAIN);
    hears(app, r#"["pointerdown"]"#);
    sleep(NEVER);
    assert_eq!(since(&before), [""; 0]);
    assert_eq!(heard(app, MAIN), r#"["pointerdown"]"#);
}

fn no_list(app: &AppHandle) {
    open(app, MAIN);
    shows(
        app,
        MAIN,
        "select",
        "for (let i = 0; i < 9; i++) it.append(new Option(`line ${i}`));",
    );
    nothing_lies_over(app, |app| press(app, MAIN));
}

/// A page needs nobody's press for this one: what it offers changes under the
/// field that has the focus.
fn nothing_offered(app: &AppHandle) {
    open(app, MAIN);
    shows(
        app,
        MAIN,
        "input",
        "const words = (globalThis.words = document.createElement('datalist'));
         words.id = 'words';
         words.append(new Option('a'), new Option('ab'), new Option('abc'));
         document.body.append(words);
         it.setAttribute('list', 'words');",
    );
    let before = on_screen(id());
    press(app, MAIN);
    hand(&["key", "a"]);
    until("the words that begin so", || !since(&before).is_empty());
    // It changes them again and again, and takes the field up anew.
    says(
        app,
        MAIN,
        "let nth = 0;
         setInterval(() => {
             words.replaceChildren(...['a', 'ab', `abc ${nth++}`].map((word) => new Option(word)));
             if (nth % 9 === 0) { it.blur(); it.focus(); }
         }, 30)",
    );
    open(app, SYSTEM);
    only_cyfr(&before, NEVER * 2);
}

fn no_menu_but_for_words(app: &AppHandle) {
    open(app, MAIN);
    shows(app, MAIN, "div", "it.style.background = 'white';");
    let before = on_screen(id());
    press_with(app, MAIN, "menu");
    sleep(NEVER);
    assert_eq!(since(&before), [""; 0]);
    says(
        app,
        MAIN,
        "it.style.font = '40px/40px monospace';
         it.textContent = 'words '.repeat(400);
         getSelection().selectAllChildren(it)",
    );
    press_with(app, MAIN, "menu");
    until("its menu", || !since(&before).is_empty());
}

/// WebKit opens a list on a Mac for an event that a page makes itself. This one
/// goes on making them, and its person presses what CYFR asks meanwhile.
fn no_list_by_a_script(app: &AppHandle) {
    open(app, MAIN);
    shows(
        app,
        MAIN,
        "select",
        "for (let i = 0; i < 9; i++) it.append(new Option(`line ${i}`));",
    );
    let before = on_screen(id());
    open(app, SYSTEM);
    says(
        app,
        MAIN,
        "setInterval(() => {
             for (const type of ['mousedown', 'mouseup', 'click']) {
                 it.dispatchEvent(new MouseEvent(type, { bubbles: true, cancelable: true, view: window }));
             }
         }, 50)",
    );
    for _ in 0..3 {
        only_cyfr(&before, NEVER * 2);
        press(app, SYSTEM);
    }
    let it = heard(app, SYSTEM);
    assert!(it.contains("pointerdown"), "CYFR's page heard {it}");
    // Nor is anything chosen by it.
    assert_eq!(asks(app, MAIN, "it.value").as_deref(), Some(r#""line 0""#));
}

/// The page is busy as it is pressed again and again, and hands the presses on
/// one by one once CYFR asks. The last opens its list.
fn no_list_that_waited(app: &AppHandle) {
    const PRESSES: usize = 14;
    open(app, MAIN);
    shows(
        app,
        MAIN,
        "select",
        &format!(
            "for (let i = 0; i < 9; i++) it.append(new Option(`line ${{i}}`));
             let nth = 0;
             it.addEventListener('mousedown', (event) => {{
                 const until = Date.now() + (nth++ ? 90 : 5000);
                 while (Date.now() < until);
                 if (nth < {PRESSES} - 1) event.preventDefault();
             }}, true);"
        ),
    );
    let before = on_screen(id());
    for _ in 0..PRESSES {
        press(app, MAIN);
    }
    open(app, SYSTEM);
    only_cyfr(&before, NEVER * 4);
}

fn its_own_list(app: &AppHandle) {
    open(app, MAIN);
    open(app, SYSTEM);
    shows(
        app,
        SYSTEM,
        "select",
        "it.append(new Option('one'), new Option('two'));",
    );
    let before = on_screen(id());
    press(app, SYSTEM);
    until("a window of its own", || !since(&before).is_empty());
    #[cfg(target_os = "macos")]
    {
        press(app, SYSTEM);
        until("it is closed", || since(&before).is_empty());
        // WebKit says what is in a page only once somebody has asked for it.
        until("a list to read", || {
            !hand(&["reads", &id().to_string()]).is_empty()
        });
        until("a screen reader's too", || !since(&before).is_empty());
    }
}

fn no_menu(app: &AppHandle) {
    open(app, MAIN);
    shows(app, MAIN, "input", "it.value = 'words';");
    nothing_lies_over(app, |app| press_with(app, MAIN, "menu"));
}

#[cfg(not(target_os = "linux"))]
fn no_day(app: &AppHandle) {
    open(app, MAIN);
    // WebView2 opens one by its mark alone, so that is all of the field.
    shows(
        app,
        MAIN,
        "input",
        "it.type = 'date';
         const sheet = new CSSStyleSheet();
         sheet.replaceSync('::-webkit-calendar-picker-indicator { position: absolute; inset: 0; width: 100%; height: 100% }');
         document.adoptedStyleSheets = [sheet];",
    );
    let before = nothing_lies_over(app, |app| press(app, MAIN));
    // WebKit takes what the program runs in a page for its person's press.
    open(app, SYSTEM);
    says(app, MAIN, "it.focus(); it.click()");
    sleep(NEVER);
    assert_eq!(since(&before).len(), 1, "{:?}", since(&before));
}

#[cfg(windows)]
fn no_colours(app: &AppHandle) {
    open(app, MAIN);
    shows(app, MAIN, "input", "it.type = 'color';");
    nothing_lies_over(app, |app| press(app, MAIN));
}

#[cfg(windows)]
fn no_menu_of_the_window(app: &AppHandle) {
    open(app, MAIN);
    nothing_lies_over(app, |app| {
        let main = app.get_webview_window(MAIN).expect("it is open");
        let page = main.inner_position().expect("it is somewhere");
        // The bar is right above the page.
        hand(&[
            "press",
            &(page.x + 20).to_string(),
            &(page.y - 8).to_string(),
        ]);
    });
}

/// Puts an element of this kind in the page of `label` where `press` presses,
/// and does `more` with `it`.
fn shows(app: &AppHandle, label: &str, kind: &str, more: &str) {
    says(
        app,
        label,
        &format!(
            "const it = (globalThis.it = document.createElement('{kind}'));
             Object.assign(it.style, {{ position: 'fixed', left: 0, top: 'calc(50% - 80px)', zIndex: 9999, width: '50%', height: '160px' }});
             {more} document.body.append(it);"
        ),
    );
}

/// What `opens` opens beside the page goes as CYFR asks, and does not come
/// while it asks where the page was busy as it was pressed. Once CYFR asks no
/// more, it opens as before. Says what was on the screen at first.
fn nothing_lies_over(app: &AppHandle, opens: impl Fn(&AppHandle)) -> BTreeSet<String> {
    let before = on_screen(id());
    opens(app);
    assert!(
        comes(|| !since(&before).is_empty()),
        "nothing opened, and the page heard {}",
        heard(app, MAIN)
    );
    alone_over(app, &before, NEVER);
    // Held back by the page until CYFR's window is there, or until about when it
    // comes: that takes the engine a while.
    for (held, until_it_asks) in [(3000, 0), (1000, 750)] {
        says(
            app,
            MAIN,
            &format!(
                "addEventListener('pointerdown', () => {{
                    const until = Date.now() + {held};
                    while (Date.now() < until);
                }}, {{ capture: true, once: true }})"
            ),
        );
        opens(app);
        sleep(Duration::from_millis(until_it_asks));
        alone_over(app, &before, NEVER * 2);
    }
    // The engine may take what never came for open, and close it first.
    until("it again", || {
        opens(app);
        sleep(NEVER / 2);
        !since(&before).is_empty()
    });
    before
}

/// Looks for as `long` whether anything stands beside the window CYFR asks in.
fn only_cyfr(before: &BTreeSet<String>, long: Duration) {
    let until = Instant::now() + long;
    while Instant::now() < until {
        let seen = since(before);
        assert_eq!(seen.len(), 1, "{seen:?}");
    }
}

/// Has CYFR ask for as `long`, and nothing be beside its window by then.
fn alone_over(app: &AppHandle, before: &BTreeSet<String>, long: Duration) {
    open(app, SYSTEM);
    sleep(long);
    assert_eq!(since(before).len(), 1, "{:?}", since(before));
    close(app, SYSTEM);
    until("the screen as it was", || since(before).is_empty());
}

/// Whether it was there before the application's window went, or comes with that.
/// Nothing else would be left of CYFR for its person to come to.
fn what_is_asked_stays(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    let application = on_screen(id());
    open(app, SYSTEM);
    let asks = since(&application);
    assert_eq!(asks.len(), 1, "{asks:?}");
    // This desktop leaves it there whatever it is. GNOME's takes what is modal.
    #[cfg(target_os = "linux")]
    assert!(!turn(app, |turn| {
        use gtk::prelude::GtkWindowExt as _;
        goes(turn, MAIN);
        let asking = turn.app().get_webview_window(SYSTEM).expect("it is open");
        asking.gtk_window().expect("it is GTK's").is_modal()
    }));
    #[cfg(not(target_os = "linux"))]
    turn(app, |turn| goes(turn, MAIN));
    until("it is gone", || app.get_webview_window(MAIN).is_none());
    sleep(NEVER);
    assert_eq!(since(&nothing), asks);
    press(app, SYSTEM);
    until("the press", || heard(app, SYSTEM) == r#"["pointerdown"]"#);
    close(app, SYSTEM);

    open(app, MAIN);
    let application = on_screen(id());
    turn(app, |turn| {
        goes(turn, MAIN);
        made(turn, SYSTEM);
    });
    until("it is gone", || app.get_webview_window(MAIN).is_none());
    until("what is asked", || since(&application).len() == 1);
    sleep(NEVER);
    assert_eq!(since(&nothing).len(), 1);
}

/// The application's window was put away with what CYFR asks over it, and goes.
fn what_was_put_away_comes_back(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    let application = on_screen(id());
    open(app, SYSTEM);
    let asks = since(&application);
    there(app, |app| {
        let main = app.get_webview_window(MAIN).expect("it is open");
        main.minimize().expect("it is put away");
    });
    until("an empty screen", || since(&nothing).is_empty());
    close(app, MAIN);
    sleep(NEVER);
    assert_eq!(since(&nothing), [""; 0], "nobody pressed for it");
    opens_again(app);
    until("what is asked", || since(&nothing) == asks);
}

#[cfg(windows)]
fn no_window_without_a_page(app: &AppHandle) {
    open(app, MAIN);
    hand(&["end", &id().to_string()]);
    until("its window is gone", || {
        app.get_webview_window(MAIN).is_none()
    });
}

/// Its person puts the application's window away.
fn puts_away(app: &AppHandle) {
    there(app, |app| {
        let main = app.get_webview_window(MAIN).expect("it is open");
        main.minimize().expect("it is put away");
    });
}

/// What CYFR asks has the keyboard, and takes the next press.
fn asks_in_front(app: &AppHandle) {
    let asking = app.get_webview_window(SYSTEM).expect("it is open");
    until("the keyboard at what asks", || {
        asking.is_focused().unwrap_or(false)
    });
    // An engine drops a press on a page that is not drawn yet.
    sleep(NEVER / 2);
    press(app, SYSTEM);
    until("the press", || heard(app, SYSTEM) == r#"["pointerdown"]"#);
}

fn both_come_back(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    open(app, SYSTEM);
    says(
        app,
        SYSTEM,
        "const it = (globalThis.it = document.createElement('input'));
         document.body.append(it);
         it.value = 'half a word';
         it.focus();
         it.setSelectionRange(6, 6);",
    );
    puts_away(app);
    until("an empty screen", || since(&nothing).is_empty());
    opens_again(app);
    until("both", || since(&nothing).len() == 2);
    let typed = "[document.activeElement === it, it.value, it.selectionStart]";
    let typed = asks(app, SYSTEM, typed);
    assert_eq!(typed.as_deref(), Some(r#"[true,"half a word",6]"#));
    asks_in_front(app);
}

fn what_is_asked_late_comes_with_it(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    puts_away(app);
    until("an empty screen", || since(&nothing).is_empty());
    open(app, SYSTEM);
    sleep(NEVER);
    assert_eq!(since(&nothing), [""; 0], "it waits for its person");
    opens_again(app);
    until("both", || since(&nothing).len() == 2);
    asks_in_front(app);

    // And by its window in the Dock, which is the Mac's to bring back.
    #[cfg(target_os = "macos")]
    {
        close(app, SYSTEM);
        puts_away(app);
        until("an empty screen", || since(&nothing).is_empty());
        open(app, SYSTEM);
        sleep(NEVER);
        assert_eq!(since(&nothing), [""; 0], "it waits for its person");
        let main = app.get_webview_window(MAIN).expect("it is open");
        main.unminimize().expect("it is brought back");
        until("both", || since(&nothing).len() == 2);
        asks_in_front(app);
    }
}

/// Their press, by which the host asks first: of what is not sent, or that the app
/// keeps running. They quit by the picture or the Dock, or close it in the taskbar.
fn asked_as_they_quit(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    for _ in 0..2 {
        puts_away(app);
        until("an empty screen", || since(&nothing).is_empty());
        sleep(NEVER / 2);
        is_asked_by_their_press(app);
        until("both", || since(&nothing).len() == 2);
        hears_presses(app, SYSTEM);
        asks_in_front(app);
        close(app, SYSTEM);
        until("the application's alone", || since(&nothing).len() == 1);
    }
}

/// What the shell makes of a press that the host answers by a question.
fn is_asked_by_their_press(app: &AppHandle) {
    windows::then(app, windows::pressed);
    windows::then(app, |turn| made(turn, SYSTEM));
    windows::then(app, |turn| windows::brings(turn, By::Desktop(None)));
}

/// They close the app and quit it in the next moment, before the one is done.
fn asked_right_after_closing(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    windows::then(app, windows::hides);
    windows::then(app, windows::pressed);
    windows::then(app, windows::shows_again);
    windows::then(app, |turn| made(turn, SYSTEM));
    windows::then(app, |turn| windows::brings(turn, By::Desktop(None)));
    until("both", || since(&nothing).len() == 2);
    hears_presses(app, SYSTEM);
    asks_in_front(app);
}

/// A card comes as the application's window is on its way out of sight, which no
/// window of it said yet.
#[cfg(not(target_os = "linux"))]
fn asked_as_it_is_put_away(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    there(app, |app| {
        let main = app.get_webview_window(MAIN).expect("it is open");
        main.minimize().expect("it is put away");
        windows::then(app, |turn| made(turn, SYSTEM));
    });
    until("an empty screen", || since(&nothing).is_empty());
    sleep(NEVER);
    assert_eq!(since(&nothing), [""; 0], "it waits for its person");
    opens_again(app);
    until("both", || since(&nothing).len() == 2);
    hears_presses(app, SYSTEM);
    asks_in_front(app);
}

fn asked_already_as_they_quit(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    puts_away(app);
    until("an empty screen", || since(&nothing).is_empty());
    open(app, SYSTEM);
    sleep(NEVER);
    windows::then(app, windows::pressed);
    windows::then(app, |turn| windows::brings(turn, By::Desktop(None)));
    until("both", || since(&nothing).len() == 2);
    asks_in_front(app);
}

/// The app is open, and another program lies over it.
fn asked_while_they_are_elsewhere(app: &AppHandle) {
    open(app, MAIN);
    types_elsewhere(app, MAIN, "key", |app| {
        sleep(NEVER / 2);
        open(app, SYSTEM);
        sleep(NEVER);
        let asking = app.get_webview_window(SYSTEM).expect("it is open");
        let is_seen = asking.is_visible().expect("it says how it is");
        assert!(!is_seen, "it waits for its person");
    });
    opens_again(app);
    asks_in_front(app);
}

fn what_waited_outlives_it(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    puts_away(app);
    until("an empty screen", || since(&nothing).is_empty());
    open(app, SYSTEM);
    close(app, MAIN);
    sleep(NEVER);
    assert_eq!(since(&nothing), [""; 0], "nobody pressed for it");
    opens_again(app);
    until("what is asked", || since(&nothing).len() == 1);
    asks_in_front(app);
}

/// Its person opens the app again, by its picture.
fn opens_again(app: &AppHandle) {
    there(app, |app| windows::comes(app, None));
}

/// Its page goes on as it is, and one that is made meanwhile is made out of sight.
fn out_of_sight_and_back(app: &AppHandle) {
    let nothing = on_screen(id());
    let is_seen = || !since(&nothing).is_empty();
    open(app, MAIN);
    until("the window", is_seen);
    says(app, MAIN, "globalThis.written = 'half a'");
    let is_told = |says: &str| {
        let its = asks(app, MAIN, "document.visibilityState");
        its.as_deref() == Some(says)
    };
    windows::then(app, windows::hides);
    until("the window is out of sight", || !is_seen());
    until("its page knows", || is_told(r#""hidden""#));
    opens_again(app);
    until("it is there again", is_seen);
    until("its page knows that", || is_told(r#""visible""#));
    assert_eq!(asks(app, MAIN, "written").as_deref(), Some(r#""half a""#));

    windows::then(app, windows::hides);
    until("it is out of sight once more", || !is_seen());
    close(app, MAIN);
    turn(app, |turn| made(turn, MAIN));
    sleep(NEVER);
    assert!(!is_seen(), "nobody opened it");
    until("the new one knows too", || is_told(r#""hidden""#));
    opens_again(app);
    until("the one that was made meanwhile", is_seen);
    until("and that it is seen", || is_told(r#""visible""#));
}

/// A card came while its person read that the app goes on: the host's window goes as
/// theirs is out of sight, and another is made as they open the app.
fn asked_again_over_it(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    open(app, SYSTEM);
    until("both windows", || since(&nothing).len() == 2);
    windows::then(app, windows::hides);
    close(app, SYSTEM);
    sleep(NEVER);
    let left = since(&nothing);
    assert!(left.is_empty(), "{left:?}");
    opens_again(app);
    open(app, SYSTEM);
    until("both again", || since(&nothing).len() == 2);
}

/// The application's page ends while the app is closed and CYFR asks: that stands in
/// no Dock and no taskbar.
#[cfg(not(target_os = "linux"))]
fn nothing_put_away_once_closed(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    open(app, SYSTEM);
    // Windows takes what asks off the screen where the other is put away first.
    #[cfg(windows)]
    there(app, |app| {
        let main = app.get_webview_window(MAIN).expect("it is open");
        main.minimize().expect("it is put away");
    });
    windows::then(app, windows::hides);
    until("an empty screen", || since(&nothing).is_empty());
    close(app, MAIN);
    sleep(NEVER);
    let asking = app.get_webview_window(SYSTEM).expect("it is there");
    assert!(!asking.is_minimized().expect("it says how it is"));
}

/// The page hears their next key all the same, and what is asked meanwhile is before
/// them.
#[cfg(windows)]
fn here_without_the_page(app: &AppHandle) {
    open(app, MAIN);
    press(app, MAIN);
    hears(app, r#"["pointerdown"]"#);
    hand(&["drops", "1"]);
    sleep(NEVER / 2);
    hand(&["key", "a"]);
    hears(app, r#"["pointerdown","keydown"]"#);
    let drops = Command::new(HAND).args(["drops", "2000"]).spawn();
    sleep(NEVER / 2);
    open(app, SYSTEM);
    let ended = ends(drops.expect("it was made"), COMES);
    assert_eq!(ended, Some(0), "the page let go of it all the while");
    asks_in_front(app);
}

/// As a screen reader presses, Windows names a window of the engine's within it for a
/// moment, and it goes nowhere. For another program's it goes, however soon that is away
/// again, and CYFR hears so while the thread of its windows is at something else.
#[cfg(windows)]
fn goes_for_another_alone(app: &AppHandle) {
    open(app, MAIN);
    open(app, SYSTEM);
    asks_in_front(app);
    let key = "const key = document.createElement('button');
         key.textContent = 'Allow once';
         key.addEventListener('click', () => heard.push('click'));
         document.body.replaceChildren(key)";
    says(app, SYSTEM, key);
    let asking = app.get_webview_window(SYSTEM).expect("it is open");
    let window = asking.hwnd().expect("it has one");
    let said = Arc::new(Mutex::new(Vec::new()));
    let notes = Arc::clone(&said);
    let goes = move || notes.lock().expect("nobody failed").push("it goes");
    prism_platform::goes_from_front(goes).expect("it can be heard");
    let said = || std::mem::take(&mut *said.lock().expect("nobody failed"));

    let (looked, went) = (Cell::new(0_u32), Cell::new(0_u32));
    let looks = || {
        looked.set(looked.get() + 1);
        let is_there = prism_platform::is_in_front(window);
        went.set(went.get() + u32::from(!is_there));
    };
    // A screen reader reads what comes before its person presses. On a page that none has
    // read, WebView2 loses the first press now and then: it gives the key the focus and
    // presses nothing, and Windows says that it was pressed.
    let of = (window.0 as isize).to_string();
    let finds = Command::new(HAND)
        .args(["finds", &of, "Allow once"])
        .spawn();
    let ended = ends(finds.expect("it was made"), COMES);
    assert_eq!(ended, Some(0), "a screen reader finds the key");
    sleep(NEVER / 2);
    for nth in 1..=5 {
        let mut presses = Command::new(HAND)
            .args(["acts", &of, "Allow once"])
            .spawn()
            .expect("it was made");
        while presses.try_wait().expect("it is this one's").is_none() {
            looks();
        }
        assert!(presses.wait().expect("it is this one's").success());
        let most = Instant::now() + NEVER / 4;
        while Instant::now() < most {
            looks();
        }
        let came = || heard(app, SYSTEM).matches("click").count();
        comes(|| came() >= nth);
        assert_eq!(came(), nth, "its page heard {}", heard(app, SYSTEM));
    }
    let (looked, went) = (looked.get(), went.get());
    assert_eq!(went, 0, "another was in front, of {looked} looks");
    assert_eq!(said(), [""; 0], "for a screen reader's press");

    for takes in ["0", "50"] {
        let is_through = Arc::new(AtomicBool::new(false));
        let its = Arc::clone(&is_through);
        windows::then(app, move |_| {
            sleep(NEVER * 2);
            its.store(true, Ordering::Relaxed);
        });
        hand(&["takes", takes]);
        until("that it went", || !said().is_empty());
        assert!(
            !is_through.load(Ordering::Relaxed),
            "heard once it had time"
        );
        there(app, |_| ());
        let given = Instant::now();
        let is_back = comes(|| prism_platform::is_in_front(window));
        assert!(is_back, "in front is {}", hand(&["front"]));
        eprintln!(
            "it is back, {:?} after the windows had time",
            given.elapsed()
        );
        said();
    }
    // The thread is through with the other's coming, and then at something else.
    for nth in 0..6 {
        for how in ["old", "takes"] {
            said();
            let its = Command::new(HAND)
                .args([how, "1500"])
                .stderr(std::process::Stdio::piped())
                .spawn()
                .expect("it was made");
            until("that it went", || !said().is_empty());
            sleep(Duration::from_millis(300));
            windows::then(app, |_| sleep(NEVER * 3));
            let began = Instant::now();
            let done = its.wait_with_output().expect("it is this one's");
            let ended = began.elapsed();
            let mut asleep = Vec::new();
            while began.elapsed() < NEVER * 3 - Duration::from_millis(200) {
                let now = if prism_platform::is_in_front(window) {
                    "card".to_owned()
                } else {
                    hand(&["front"]).trim().to_owned()
                };
                if asleep.last() != Some(&now) {
                    asleep.push(now);
                }
                sleep(Duration::from_millis(100));
            }
            there(app, |_| ());
            let awake = Instant::now();
            let at_once = prism_platform::is_in_front(window);
            let mut came = at_once;
            while !came && awake.elapsed() < COMES / 4 {
                sleep(Duration::from_millis(1));
                came = prism_platform::is_in_front(window);
            }
            eprintln!(
                "PLANT {nth} {how}: hand {:?} at {ended:?}; asleep {asleep:?}; at once {at_once}, came {came} after {:?}; {}",
                done.status.code(),
                awake.elapsed(),
                String::from_utf8_lossy(&done.stderr).replace("\r\n", " | ")
            );
            assert!(came, "in front is {}", hand(&["front"]));
        }
    }
}

/// A window of another program's is in front for a moment, while the thread of the
/// windows is at something else. It is through with that as this returns, and hears next
/// of the other.
#[cfg(windows)]
fn away_for_a_moment(app: &AppHandle) {
    windows::then(app, |_| sleep(NEVER));
    hand(&["takes", "50"]);
    there(app, |_| ());
}

/// How long a person looks at a menu before they press the next key.
#[cfg(windows)]
const READS: Duration = Duration::from_millis(400);

/// By the bar, at the name, and by the menu that Windows has for the window.
#[cfg(windows)]
fn keys_for_the_menu(app: &AppHandle) {
    let keys = |keys: &[&str]| {
        for key in keys {
            hand(&["key", key]);
            sleep(READS);
        }
    };
    open(app, MAIN);
    press(app, MAIN);
    hears(app, r#"["pointerdown"]"#);
    let asks = "addEventListener('click', () => __TAURI_INTERNALS__.invoke('bridge_post').catch(() => {}))";
    says(app, MAIN, asks);
    let before = on_screen(id());
    let is_over = |nth: usize| {
        until("a line is chosen", || CHOSEN.load(Ordering::Relaxed) == nth);
        until("the menu is gone", || since(&before).is_empty());
        let had = heard(app, MAIN).matches("keydown").count();
        until("the page hears the next key", || {
            hand(&["key", "a"]);
            heard(app, MAIN).matches("keydown").count() > had
        });
    };
    for (nth, opens) in [(1, "alt"), (2, "f10")] {
        // The last line of it is there whatever else is.
        keys(&[opens, "next"]);
        until("the menu of the bar", || !since(&before).is_empty());
        // The page is given the keyboard back while it is open.
        hand(&["drops", "1"]);
        sleep(READS);
        keys(&["previous", "enter"]);
        is_over(nth);
    }
    press(app, MAIN);
    until("the menu at the name", || !since(&before).is_empty());
    sleep(READS);
    keys(&["next", "enter"]);
    is_over(3);
    hand(&["down", "alt"]);
    hand(&["key", "space"]);
    hand(&["up", "alt"]);
    until("the window's own menu", || !since(&before).is_empty());
    sleep(READS);
    assert!(!since(&before).is_empty(), "it went by itself");
    keys(&["next", "escape"]);
    until("the window's own menu is gone", || {
        since(&before).is_empty()
    });
}

/// Whether what CYFR asks was there before or came meanwhile.
#[cfg(windows)]
fn both_by_the_taskbar(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    for is_late in [false, true] {
        if !is_late {
            open(app, SYSTEM);
        }
        puts_away(app);
        until("an empty screen", || since(&nothing).is_empty());
        if is_late {
            open(app, SYSTEM);
            sleep(NEVER);
        }
        hand(&["taskbar", &id().to_string()]);
        until("both", || since(&nothing).len() == 2);
        asks_in_front(app);
        close(app, SYSTEM);
    }
}

/// Windows lets no program take the front from another that is being used, but for
/// one that presses a key.
#[cfg(windows)]
fn no_key_for_the_front(app: &AppHandle) {
    open(app, MAIN);
    let mut another = goes_elsewhere(app, MAIN);
    let main = app.get_webview_window(MAIN).expect("it is open");
    windows::then(app, windows::hides);
    until("it is out of sight", || !main.is_visible().unwrap_or(true));
    let mut listens = Command::new(HAND)
        .args(["listens", "3000"])
        .stdout(Stdio::piped())
        .spawn()
        .expect("it was made");
    let mut says = BufReader::new(listens.stdout.take().expect("it says so")).lines();
    assert!(matches!(says.next(), Some(Ok(said)) if said == "listening"));
    opens_again(app);
    let pressed: Vec<_> = says.map_while(Result::ok).collect();
    let _ = (listens.wait(), another.kill(), another.wait());
    assert_eq!(pressed, [""; 0], "{}", hand(&["front"]));
}

/// Where nothing shows any more that the app runs its window comes back, and a card
/// that waited with it. A Mac's Dock has the app while it runs.
#[cfg(not(target_os = "macos"))]
fn nothing_taken_as_it_comes_back(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    types_elsewhere(app, MAIN, "key", |app| {
        // The other program is this one's too, as Windows has it.
        let main = app.get_webview_window(MAIN).expect("it is open");
        windows::then(app, windows::hides);
        until("it is out of sight", || !main.is_visible().unwrap_or(true));
        windows::then(app, windows::shows_again);
        turn(app, |turn| made(turn, SYSTEM));
        sleep(NEVER);
        let is_away = main.is_minimized().expect("it says how it is");
        assert_eq!(is_away, cfg!(windows), "X11 has it come without the front");
        let asks = app.get_webview_window(SYSTEM).expect("it is open");
        let is_seen = asks.is_visible().expect("it says how it is");
        assert!(!is_seen, "what asks waits for its person");
    });
    opens_again(app);
    until("both, as they come", || since(&nothing).len() == 2);
}

#[cfg(target_os = "macos")]
fn out_of_the_whole_screen(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    let main = app.get_webview_window(MAIN).expect("it is open");
    main.set_fullscreen(true)
        .expect("it may have the whole screen");
    until("the whole screen", || main.is_fullscreen().unwrap_or(false));
    // The Mac takes a while to have it there, and says so to nobody here.
    sleep(NEVER);
    windows::then(app, windows::hides);
    until("it is out of sight", || since(&nothing).is_empty());
    opens_again(app);
    until("it is there again", || !since(&nothing).is_empty());
    assert!(!main.is_fullscreen().expect("it says how it is"));
}

#[cfg(target_os = "macos")]
fn not_hidden_any_more(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    // As Command and H do.
    app.hide().expect("a program may hide");
    until("the program is hidden", || since(&nothing).is_empty());
    opens_again(app);
    open(app, SYSTEM);
    until("what it asks", || since(&nothing).len() == 2);
}

#[cfg(windows)]
fn opened_by_its_picture(app: &AppHandle) {
    let nothing = on_screen(id());
    open(app, MAIN);
    tray::stands(app, true);
    until("its picture", || tray::seen(app) == Seen::Clock);
    windows::then(app, windows::hides);
    until("the window is out of sight", || since(&nothing).is_empty());
    let its = app.tray_by_id("CYFR").expect("it has one");
    let presses = || {
        let at = its
            .rect()
            .expect("Windows says where")
            .expect("it is shown");
        let size = at.size.to_physical::<f64>(1.0);
        let at = at.position.to_physical::<f64>(1.0);
        let middle = [at.x + size.width / 2.0, at.y + size.height / 2.0];
        let [x, y] = middle.map(|it| (it as i32).to_string());
        hand(&["press", &x, &y])
    };
    // Windows has a new one under the arrow there, and says where that is. Once the
    // arrow is pressed it says where the picture is.
    let pressed = [presses(), {
        sleep(NEVER);
        presses()
    }];
    println!("pressed on {pressed:?}");
    until("the window is there", || !since(&nothing).is_empty());
    tray::stands(app, false);
    until("no picture any more", || app.tray_by_id("CYFR").is_none());
}

/// A program that answers a quit by what the app does, and sends itself one.
#[cfg(target_os = "macos")]
fn is_asked_unless_the_session_ends() -> bool {
    const HERE: &str = env!("CARGO_MANIFEST_DIR");
    const QUITS: &str = concat!(env!("CARGO_TARGET_TMPDIR"), "/quits");
    let its = [
        format!("{HERE}/tests/wall/quits/main.swift"),
        format!("{HERE}/../platform/swift/Quit.swift"),
    ];
    let mut compiler = Command::new("xcrun");
    compiler
        .args(["swiftc", "-swift-version", "6", "-o", QUITS])
        .args(its);
    let done = compiler.output().expect("there is a compiler");
    let said = String::from_utf8_lossy(&done.stderr);
    assert!(done.status.success(), "{said}");
    // None, what quitting all there is has, and each by which the session ends.
    let (asked, over) = ("asked\ngoes on\n", "");
    let mut is_so = true;
    for (why, says) in [
        ("", asked),
        ("quia", asked),
        ("logo", over),
        ("rlgo", over),
        ("rrst", over),
        ("rest", over),
        ("rsdn", over),
        ("shut", over),
    ] {
        for part in ["attribute", "parameter"] {
            let done = Command::new(QUITS).args([why, part]).output();
            let done = done.expect("it starts");
            let said = String::from_utf8_lossy(&done.stdout);
            if !done.status.success() || said != says {
                let wrong = String::from_utf8_lossy(&done.stderr);
                eprintln!("{why:?} as {part}: {}, {said:?} {wrong}", done.status);
                is_so = false;
            }
        }
    }
    is_so
}

#[cfg(target_os = "macos")]
fn no_end_unasked(app: &AppHandle) {
    static ASKED: AtomicUsize = AtomicUsize::new(0);
    extern "C" fn goes_on() -> bool {
        ASKED.fetch_add(1, Ordering::Relaxed);
        false
    }
    open(app, MAIN);
    there(app, |_| prism_platform::quits(goes_on));
    hand(&["quit", &id().to_string()]);
    until("it is asked", || ASKED.load(Ordering::Relaxed) == 1);
    sleep(NEVER);
}

/// The program itself, whose first window is there and not yet its page, as
/// `does` has it end.
#[cfg(not(target_os = "linux"))]
fn ends_at_once(does: &str) -> bool {
    let its = Command::new(env!("CARGO_BIN_EXE_prism")).spawn();
    let its = its.expect("the program starts");
    let id = its.id();
    until("its window", || {
        on_screen(id).iter().any(|window| window.contains("CYFR"))
    });
    hand(&[does, &id.to_string()]);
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
    there_within(app, COMES, does)
}

fn there_within<T: Send + 'static>(
    app: &AppHandle,
    most: Duration,
    does: impl FnOnce(&AppHandle) -> T + Send + 'static,
) -> T {
    let (tells, told) = mpsc::channel();
    let its = app.clone();
    app.run_on_main_thread(move || {
        let _ = tells.send(does(&its));
    })
    .expect("the windows have a thread");
    told.recv_timeout(most)
        .unwrap_or_else(|why| panic!("the windows' thread was not done within {most:?}: {why}"))
}

/// Opens the window of `label` as the shell does, with a page that notes what
/// it hears. The application is before its person, as they start it: else what
/// is on the screen already may lie over it and take the press.
fn open(app: &AppHandle, label: &'static str) {
    open_within(app, label, COMES);
}

fn open_within(app: &AppHandle, label: &'static str, most: Duration) {
    makes(app, label, label == MAIN, most);
}

/// The same, where whether it comes before its person is said.
fn makes(app: &AppHandle, label: &'static str, comes: bool, most: Duration) {
    there_within(app, most, move |app| {
        windows::at_once(app, |turn| made(turn, label));
        if let Some(main) = app.get_webview_window(label).filter(|_| comes) {
            main.set_focus().expect("it comes to the front");
        }
    });
    hears_presses(app, label);
}

/// The page of `label` is there, and notes from now what it hears.
fn hears_presses(app: &AppHandle, label: &'static str) {
    // Windows has one on the screen a moment before the app knows of it.
    until("its window", || app.get_webview_window(label).is_some());
    until("its page", || is_loaded(app, label));
    // An engine drops a press on a page that it has not painted yet, and may be
    // later with that than with the document. CYFR's own is empty here, and has
    // nothing to paint.
    if label == MAIN {
        until("its first picture", || {
            let painted = "performance.getEntriesByType('paint').length > 0";
            asks(app, label, painted).as_deref() == Some("true")
        });
    }
    says(
        app,
        label,
        "globalThis.heard = [];
         for (const kind of ['pointerdown', 'keydown']) addEventListener(kind, () => heard.push(kind), true)",
    );
}

fn is_loaded(app: &AppHandle, label: &str) -> bool {
    asks(app, label, "document.readyState").as_deref() == Some(r#""complete""#)
}

/// Takes it away as the shell does, which arranges the windows as it is told
/// that one is gone (`run`).
fn close(app: &AppHandle, label: &'static str) {
    turn(app, move |turn| goes(turn, label));
    until("it is gone", || app.get_webview_window(label).is_none());
}

fn goes(turn: &Turn<'_>, label: &str) {
    let window = turn.app().get_webview_window(label).expect("it is open");
    windows::goes(turn, &window.as_ref().window()).expect("it goes");
}

/// Makes it as the shell does.
fn made(turn: &Turn<'_>, label: &'static str) {
    windows::make(turn, label, u64::from(id()), Made).expect("it is made");
    windows::arrange(turn);
}

/// Has `does` done in a turn of the windows' thread, as all that the shell does to them.
fn turn<T: Send + 'static>(
    app: &AppHandle,
    does: impl FnOnce(&Turn<'_>) -> T + Send + 'static,
) -> T {
    there(app, |app| windows::at_once(app, does))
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

/// What the page of `label` heard of its person.
fn heard(app: &AppHandle, label: &str) -> String {
    asks(app, label, "globalThis.heard").expect("it answers")
}

/// The application's page comes to have heard just `what`. Where it does not, one
/// press more says whether it hears its person at all.
fn hears(app: &AppHandle, what: &str) {
    if !comes(|| heard(app, MAIN) == what) {
        let first = heard(app, MAIN);
        press(app, MAIN);
        sleep(NEVER);
        let then = heard(app, MAIN);
        panic!("the page heard {first}, and {then} after another press");
    }
}

fn until(what: &str, is: impl Fn() -> bool) {
    assert!(comes(is), "it did not come: {what}");
}

/// Whether it is so before long.
fn comes(is: impl Fn() -> bool) -> bool {
    comes_within(COMES, is)
}

fn comes_within(most: Duration, is: impl Fn() -> bool) -> bool {
    let until = Instant::now() + most;
    while !is() {
        if Instant::now() > until {
            return false;
        }
        sleep(Duration::from_millis(100));
    }
    true
}

// ── the person ──────────────────────────────────────────────

/// Presses the page of `label` near its left edge, where nothing of CYFR's own
/// window is over the application's.
fn press(app: &AppHandle, label: &str) {
    press_with(app, label, "press");
}

fn press_with(app: &AppHandle, label: &str, button: &str) {
    let [x, y] = place_in(app, label, 60.0);
    press_at(button, x, y);
}

/// Where the hand goes that presses half way down the window of `label`, and so far
/// `within` from its left side.
fn place_in(app: &AppHandle, label: &str, within: f64) -> [f64; 2] {
    let window = app.get_webview_window(label).expect("it is open");
    let at = window.outer_position().expect("it is somewhere");
    let size = window.outer_size().expect("it has a size");
    // A Mac's pointer goes by points, and Windows' by what the screen has.
    let by = match cfg!(target_os = "macos") {
        true => window.scale_factor().expect("its screen has one"),
        false => 1.0,
    };
    let x = f64::from(at.x) / by + within;
    let y = (f64::from(at.y) + f64::from(size.height) / 2.0) / by;
    [x, y]
}

fn press_at(button: &str, x: f64, y: f64) {
    let [x, y] = [x, y].map(|it| it.round().to_string());
    let on = hand(&[button, &x, &y]);
    // Another program's window may lie there, but not at a desktop of its own,
    // whose hand says nothing.
    if !on.is_empty() {
        eprintln!("a {button} on {}", on.trim_end());
    }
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
#[cfg(not(target_os = "linux"))]
const HAND: &str = concat!(env!("CARGO_TARGET_TMPDIR"), "/hand.exe");
#[cfg(target_os = "linux")]
const HAND: &str = "/tmp/hand.sh";

#[cfg(target_os = "linux")]
fn make_hand() {
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::write(HAND, include_str!("hand.sh")).expect("there is room for it");
    let mode = std::fs::Permissions::from_mode(0o700);
    std::fs::set_permissions(HAND, mode).expect("it is this program's");
}

#[cfg(not(target_os = "linux"))]
fn make_hand() {
    const HERE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/wall");
    let mut command = if cfg!(windows) {
        let mut command = Command::new("powershell");
        command.args(["-NoProfile", "-Command"]).arg(format!(
            "$ErrorActionPreference = 'Stop'; Add-Type -Path '{HERE}/hand.cs' \
             -OutputType ConsoleApplication -OutputAssembly '{HAND}' \
             -ReferencedAssemblies System.Management, UIAutomationClient, UIAutomationTypes, WindowsBase"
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
