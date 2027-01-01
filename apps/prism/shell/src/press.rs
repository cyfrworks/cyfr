// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: a window comes to the front by a person's press, and by nothing
//! else.
//!
//! Whoever is pressed on makes a token of that press, and starts the next
//! program with it in its environment. The desktop brings a window to the front
//! for a token that is of the last press. So the browser is opened with one of
//! this program's, and a start of this program has one of whatever the person
//! came from. Where the program runs already, a second start hands on its
//! arguments and not its environment: it carries its token among them.

use std::env;
use std::ffi::{OsStr, OsString};
use std::os::unix::process::CommandExt as _;
use std::process::Command;

use gtk::gio::{self, AppInfo, prelude::AppLaunchContextExt as _};
use gtk::prelude::{GtkWindowExt as _, ObjectExt as _};

/// Where a start has it: Wayland's name for it, and X11's.
const GIVEN: [&str; 2] = ["XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID"];

/// What an argument that is one begins with. A link begins with its scheme.
const BESIDE: &str = "--press=";

const MAX_BYTES: usize = 512;

/// Before there is a window, or a program is asked whether it runs: a start
/// that was given a press goes on from here with it among its arguments. The
/// environment keeps it too, for this program's own first window.
pub(crate) fn begin() {
    let arguments: Vec<OsString> = env::args_os().skip(1).collect();
    if arguments.iter().any(|it| of(it).is_some()) {
        return;
    }
    let Some(press) = GIVEN.iter().find_map(|name| read(&env::var_os(name)?)) else {
        return;
    };
    let again = env::current_exe().map(|program| {
        let mut program = Command::new(program);
        program
            .args(arguments)
            .arg(format!("{BESIDE}{press}"))
            .exec()
    });
    let (Ok(why) | Err(why)) = again;
    // It goes on as one that nobody pressed for.
    eprintln!("the program could not start itself again: {why}");
}

/// Has `program` start by `press`, or by nobody's.
pub(crate) fn gives(program: &mut Command, press: Option<&str>) {
    for name in GIVEN {
        match press {
            Some(press) => program.env(name, press),
            None => program.env_remove(name),
        };
    }
}

/// The press that was this program's last, for another that it starts. It is of
/// the thread that has the windows.
pub(crate) fn hands_on() -> Option<String> {
    let press = gtk::gdk::Display::default()?.app_launch_context()?;
    let flags = gio::AppInfoCreateFlags::SUPPORTS_STARTUP_NOTIFICATION;
    let its = AppInfo::create_from_commandline("cyfr", Some("CYFR"), flags).ok()?;
    press.startup_notify_id(Some(&its), &[]).map(Into::into)
}

/// Whether this start has a press among its arguments.
pub(crate) fn is_given() -> bool {
    env::args_os().skip(1).any(|it| of(&it).is_some())
}

/// `arguments` without the press that is the last of them, where one is.
pub(crate) fn apart(mut arguments: Vec<OsString>) -> (Vec<OsString>, Option<String>) {
    let press = arguments.last().and_then(|last| of(last));
    if press.is_some() {
        arguments.pop();
    }
    (arguments, press)
}

/// The press that `argument` carries, where it is one.
fn of(argument: &OsStr) -> Option<String> {
    read(OsStr::new(argument.to_str()?.strip_prefix(BESIDE)?))
}

/// `press` as it was handed on, where it is one.
pub(crate) fn read(press: &OsStr) -> Option<String> {
    let press = press.to_str()?;
    let is_one =
        (1..=MAX_BYTES).contains(&press.len()) && press.bytes().all(|byte| byte.is_ascii_graphic());
    is_one.then(|| press.to_owned())
}

/// Whether the windows are of Wayland, where a program cannot say of its own
/// that it is not to have the front. It is asked on the thread that has them.
pub(crate) fn is_wayland() -> bool {
    gtk::gdk::Display::default().is_some_and(|it| it.type_().name() == "GdkWaylandDisplay")
}

/// A press of this moment, as X11 tells of one: for a desktop there whose own
/// was told without a token. On Wayland there is none but the desktop's.
pub(crate) fn now() -> Option<String> {
    let at = gtk::glib::monotonic_time() / 1_000;
    (!is_wayland()).then(|| format!("cyfr_TIME{}", at & i64::from(u32::MAX)))
}

/// Whether a button is held down that was pressed in a window of this program's.
pub(crate) fn is_held(window: &tauri::WebviewWindow) -> bool {
    use gtk::gdk::{ModifierType, prelude::SeatExt as _};
    use gtk::prelude::WidgetExt as _;
    let window = window.gtk_window().ok().and_then(|it| it.window());
    let pointer = |it: &gtk::gdk::Window| it.display().default_seat()?.pointer();
    let held = window.and_then(|it| Some(it.device_position(&pointer(&it)?).3));
    let any = ModifierType::BUTTON1_MASK | ModifierType::BUTTON2_MASK | ModifierType::BUTTON3_MASK;
    held.is_some_and(|it| it.intersects(any))
}

/// Brings `window` to the front by `press`. Without one its person stays where
/// they are, and on X11 the desktop tells them that it is there. On Wayland it
/// has no way to: a window asks for the front or for nothing, and where the last
/// press was CYFR's, as by the button that put it away, KDE gives it that.
pub(crate) fn front(window: &gtk::ApplicationWindow, press: Option<&str>) {
    let is_wayland = is_wayland();
    if let Some(press) = press {
        window.set_startup_id(press);
        // On Wayland that was all. On X11 it told when the press was.
        if !is_wayland {
            window.present();
        }
    } else if !is_wayland {
        // Told once more, where it was told before.
        window.set_urgency_hint(false);
        window.set_urgency_hint(true);
    }
}

/// Opens `address` in the system's browser, with the press that is this
/// program's last. It is of the thread that has the windows.
pub(crate) fn opens(address: &str) -> bool {
    let display = gtk::gdk::Display::default();
    let press = display.and_then(|display| display.app_launch_context());
    launches(address, press.as_ref().map(AsRef::as_ref))
}

fn launches(address: &str, press: Option<&gio::AppLaunchContext>) -> bool {
    AppInfo::launch_default_for_uri(address, press).is_ok()
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::time::{Duration, Instant};

    use prism_host::links::SCHEME;

    use super::*;

    #[test]
    fn a_press_is_an_argument_of_its_own() {
        let of = |argument: &str| of(OsStr::new(argument));
        let press = "gnome-shell/Chrome/42-1-desk_TIME7";
        assert_eq!(of(&format!("--press={press}")).as_deref(), Some(press));
        for none in [
            "",
            "--press=",
            "--press=a b",
            "--press=\n",
            &format!("{SCHEME}:/oauth?state=--press=a"),
            &format!("--press={}", "a".repeat(MAX_BYTES + 1)),
        ] {
            assert_eq!(of(none), None, "{none:?}");
        }
    }

    const ADDRESS: &str = "https://a.example/b?c=$(id)&d=1;e='#--help";
    const OPENS: &str = "CYFR_TEST_OPENS";

    /// Runs this very test in a process whose desktop has the browser that
    /// `entry` is, and says what that was started with.
    fn runs(entry: Option<&str>) -> Option<String> {
        let folder = env::temp_dir().join(format!("cyfr-browser-{}", std::process::id()));
        let applications = folder.join("applications");
        fs::create_dir_all(&applications).unwrap();
        let told = folder.join("told");
        if let Some(program) = entry {
            let entry = format!(
                "[Desktop Entry]\nType=Application\nName=A\nExec={program} %u\n\
                 MimeType=x-scheme-handler/https;\n"
            );
            fs::write(applications.join("a.desktop"), entry).unwrap();
            let kinds = "[Default Applications]\nx-scheme-handler/https=a.desktop\n";
            fs::write(applications.join("mimeapps.list"), kinds).unwrap();
        }
        let browser = folder.join("browser");
        let script = format!("#!/bin/sh\nprintf '%s|' \"$#\" \"$@\" > \"${OPENS}\"\n");
        fs::write(&browser, script).unwrap();
        let mode = std::os::unix::fs::PermissionsExt::from_mode(0o700);
        fs::set_permissions(&browser, mode).unwrap();
        let ran = Command::new(env::current_exe().unwrap())
            .args([
                "--exact",
                "press::tests::a_page_reaches_the_systems_browser_as_it_is",
            ])
            .env(OPENS, &told)
            .env("BROWSER_IS", if entry.is_some() { "there" } else { "none" })
            .env("PATH", format!("{}:/usr/bin:/bin", folder.display()))
            .env("XDG_DATA_HOME", &folder)
            .env("XDG_DATA_DIRS", &folder)
            .env("XDG_CONFIG_HOME", &folder)
            .env("XDG_CONFIG_DIRS", &folder)
            .output()
            .unwrap();
        assert!(ran.status.success(), "{ran:?}");
        // Nobody waits for a browser: what it was started with is there soon.
        let until = Instant::now() + Duration::from_secs(5);
        while entry.is_some() && !told.exists() && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(10));
        }
        std::thread::sleep(Duration::from_millis(50));
        let read = fs::read_to_string(&told).ok();
        fs::remove_dir_all(&folder).unwrap();
        read
    }

    #[test]
    fn a_page_reaches_the_systems_browser_as_it_is() {
        if let Some(browser) = env::var_os("BROWSER_IS") {
            assert_eq!(launches(ADDRESS, None), browser == "there");
            return;
        }
        assert_eq!(runs(Some("browser")), Some(format!("1|{ADDRESS}|")));
        // Where the system has none, that is said.
        assert_eq!(runs(None), None);
    }
}
