// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the system says of this computer.

/// What it is called, or nothing where the system does not say. How much of
/// that is shown is `prism_host::channel::device_name`'s.
pub(crate) fn name() -> String {
    said().unwrap_or_default()
}

#[cfg(target_os = "linux")]
fn said() -> Option<String> {
    std::fs::read_to_string("/proc/sys/kernel/hostname").ok()
}

/// As its person named it in the system's settings.
#[cfg(target_os = "macos")]
fn said() -> Option<String> {
    let mut asked = std::process::Command::new("/usr/sbin/scutil");
    let told = asked.args(["--get", "ComputerName"]).output().ok()?;
    String::from_utf8(told.stdout).ok()
}

#[cfg(windows)]
fn said() -> Option<String> {
    std::env::var("COMPUTERNAME").ok()
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_computer_has_a_name() {
        assert!(!super::name().trim().is_empty());
    }
}
