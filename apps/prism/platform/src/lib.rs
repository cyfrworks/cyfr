// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each system brings to `prism-host`: where the device's key is kept,
//! the device's lock, and the prompt that shows that its person is there. The
//! traits are the host's, and so is every rule: a system does what it is
//! asked, and answers what it saw.
//!
//! It is the one crate of the client with `unsafe` code. Each such call
//! stands by itself, and says why it is sound.

use std::path::Path;
use std::sync::Arc;

use prism_host::keys::{Holder, Presence};
use prism_host::links::Sessions;
use prism_host::lock::LockWatch;
use prism_host::outside::Clock;

mod absent;
#[cfg_attr(target_os = "linux", path = "linux/mod.rs")]
#[cfg_attr(target_os = "macos", path = "macos/mod.rs")]
#[cfg_attr(windows, path = "windows/mod.rs")]
mod system;

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
compile_error!("the device key has no store on this system");

/// What the program is given of the device it runs on.
pub struct Platform {
    pub holder: Arc<dyn Holder>,
    pub watch: Arc<dyn LockWatch>,
    pub presence: Arc<dyn Presence>,
    /// None where a page is opened in the default browser, and its link
    /// starts the program.
    pub sessions: Option<Arc<dyn Sessions>>,
}

/// This device's own. What it keeps of a key is in `folder`, and `clock` is
/// the host's: how long a person's presence lasts is counted by it.
pub fn open(folder: &Path, clock: Arc<dyn Clock>) -> Platform {
    system::open(folder, clock)
}

/// Puts plain text on the clipboard. On Linux that is the window toolkit's,
/// which the program has.
#[cfg(not(target_os = "linux"))]
pub fn copy(text: &str) -> std::io::Result<()> {
    system::copy(text)
}

#[cfg(all(test, not(target_os = "linux")))]
mod tests {
    use std::process::Command;

    /// Read back by the system's own program, as the next one to paste has it.
    #[test]
    #[ignore = "it takes the place of what is on this computer's clipboard"]
    fn what_is_copied_is_there_for_the_next_program() {
        let (program, args): (&str, &[&str]) = if cfg!(windows) {
            let script = "[Console]::OutputEncoding = [Text.Encoding]::UTF8; \
                          [Console]::Write((Get-Clipboard -Raw))";
            ("powershell", &["-NoProfile", "-Command", script])
        } else {
            ("/usr/bin/pbpaste", &[])
        };
        let long = "é".repeat(65_536);
        for text in ["one", "zwei \"Zeilen\"\nund 三 👩‍🚀 $HOME %PATH%\n", &long] {
            super::copy(text).unwrap();
            let mut paste = Command::new(program);
            paste.args(args).env("LC_ALL", "en_US.UTF-8");
            let pasted = paste.output().unwrap().stdout;
            let pasted = String::from_utf8(pasted).unwrap().replace("\r\n", "\n");
            assert_eq!(pasted, text);
        }
    }
}
