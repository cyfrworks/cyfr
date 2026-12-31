// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The person at the computer, and what they and its system do.

use std::env;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread::sleep;
use std::time::{Duration, Instant};

use ed25519_dalek::{Verifier as _, VerifyingKey};
use prism_host::keys::{HolderError, PublicKey, SignInRequest, Unattended};
use prism_host::links::AttemptId;
use prism_host::lock::DeviceState;
use prism_host::outside::{SystemClock, SystemDraw};
use prism_host::prima::identity::grammar::{Address, Home};
use prism_host::prima::identity::sign_in::{Purpose, Request};
use prism_host::signin::Attempt;
use prism_platform::Platform;

/// How long anything a proof waits for may take.
const WITHIN: Duration = Duration::from_secs(10);

/// The person's password, which is their keyring's too, typed and sent.
pub const PASSWORD: &str = "l o v e l a c e Return";

/// Says what is held true next.
pub fn step(what: &str) {
    println!("  {what}");
}

/// Waits until `holds` does.
pub fn until(what: &str, mut holds: impl FnMut() -> bool) {
    let begun = Instant::now();
    while !holds() {
        assert!(begun.elapsed() < WITHIN, "it never came to be: {what}");
        sleep(Duration::from_millis(20));
    }
}

/// What `line` says on the terminal, which it has to end well.
pub fn sh(line: &str) -> String {
    let done = Command::new("sh")
        .args(["-euc", line])
        .stderr(Stdio::inherit())
        .output()
        .unwrap();
    assert!(done.status.success(), "{line}: {}", done.status);
    String::from_utf8(done.stdout).unwrap().trim().to_owned()
}

/// The program as it is once it was started, and what it was told since of
/// the lock.
pub struct Started {
    pub platform: Platform,
    told: Arc<Mutex<Vec<DeviceState>>>,
}

impl Started {
    pub fn told(&self) -> Vec<DeviceState> {
        std::mem::take(&mut self.told.lock().unwrap())
    }

    /// Waits until it was told that the device is `state`, which it is then.
    pub fn is(&self, state: DeviceState) {
        let begun = Instant::now();
        loop {
            let now = self.platform.watch.state();
            let told = self.told.lock().unwrap().last().copied();
            if now == state && told == Some(state) {
                return;
            }
            let is_late = begun.elapsed() > WITHIN;
            assert!(
                !is_late,
                "{state:?} is due: it is {now:?}, and told {told:?}"
            );
            sleep(Duration::from_millis(20));
        }
    }

    /// Whether what it signs with nobody there is `key`'s.
    pub fn signs_by(&self, key: &PublicKey) -> Result<bool, HolderError> {
        let request = sign_in_request();
        let what = Unattended::SignIn(&request);
        let signature = self.platform.holder.sign_unattended(what)?;
        let key = VerifyingKey::from_bytes(&key.0).unwrap();
        let signature = ed25519_dalek::Signature::from_bytes(&signature.0);
        Ok(key.verify(&what.message(), &signature).is_ok())
    }
}

/// A request to sign in at a home, as one asks it.
fn sign_in_request() -> SignInRequest {
    let home = Home::parse("https://alice.example").unwrap();
    let request = Request {
        audience: home.clone(),
        challenge: [7; 32],
        expires_at: 1,
        return_to: Address::parse("https://alice.example/sign-in").unwrap(),
        purpose: Purpose::SignIn,
    };
    SignInRequest::read(&request.to_json(), &home, 0).unwrap()
}

pub fn attempt() -> Attempt {
    Attempt {
        id: AttemptId::draw(&SystemDraw),
        expires_at: 600_000,
    }
}

/// The computer, with its person signed in at the screen.
pub struct Computer {
    /// The person's own session, as the login manager calls it.
    pub session: String,
    /// Where the app keeps what is its own.
    folder: PathBuf,
}

impl Computer {
    pub fn new() -> Self {
        let manager =
            "org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager";
        let session = sh(&format!(
            "busctl call {manager} GetSession s auto | cut -d'\"' -f2"
        ));
        let folder = env::home_dir().unwrap().join("run.cyfr.app");
        Self { session, folder }
    }

    pub fn starts(&self) -> Started {
        let platform = prism_platform::open(&self.folder, Arc::new(SystemClock::start()));
        let told = Arc::new(Mutex::new(Vec::new()));
        let hears = told.clone();
        let on = Box::new(move |state| hears.lock().unwrap().push(state));
        platform.watch.watch(on).unwrap();
        Started { platform, told }
    }

    /// The person's desktop says whether it is locked.
    pub fn desktop_says_locked(&self, is_locked: bool) {
        let session = &self.session;
        let of = "org.freedesktop.login1.Session SetLockedHint b";
        sh(&format!(
            "busctl call org.freedesktop.login1 {session} {of} {is_locked}"
        ));
    }

    /// Asks the person's session to lock, or tells it that it is unlocked.
    pub fn login_manager(&self, member: &str) {
        let session = &self.session;
        let of = "org.freedesktop.login1.Session";
        sh(&format!(
            "sudo busctl call org.freedesktop.login1 {session} {of} {member}"
        ));
    }

    /// The keyring is locked, as it is before its password is typed.
    pub fn locks_the_keyring(&self) {
        sh("secret-tool lock --collection=login");
    }

    /// The person presses `keys` in `window` once it is there. One that has
    /// just come up may not have heard them, and they press them again.
    pub fn answers(&self, window: Window, keys: &str) {
        until("the window", || window.is_up());
        sleep(Duration::from_millis(500));
        until("the window is gone", || {
            sh(&format!("xdotool key ctrl+a {keys}"));
            let pressed = Instant::now();
            while window.is_up() && pressed.elapsed() < Duration::from_secs(3) {
                sleep(Duration::from_millis(50));
            }
            !window.is_up()
        });
    }
}

/// A window of the system's, by the program it is of.
#[derive(Clone, Copy)]
pub struct Window(pub &'static str);

impl Window {
    pub const KEYRING: Self = Self("gcr-prompter");
    pub const POLKIT: Self = Self("polkit-mate");

    pub fn is_up(self) -> bool {
        let program = self.0;
        let windows = format!("xdotool search --onlyvisible --class {program} 2>/dev/null | wc -l");
        sh(&windows) != "0"
    }
}
