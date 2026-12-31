// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::io::{self, Write as _};
use std::process::{Command, Stdio};

/// The system's own program for it, which reads text as the locale it is
/// started in has it.
pub fn copy(text: &str) -> io::Result<()> {
    let mut copies = Command::new("/usr/bin/pbcopy")
        .env("LC_ALL", "en_US.UTF-8")
        .stdin(Stdio::piped())
        .spawn()?;
    // It is waited for whatever it took.
    let took = match copies.stdin.take() {
        Some(mut takes) => takes.write_all(text.as_bytes()),
        None => Err(io::ErrorKind::BrokenPipe.into()),
    };
    let ended = copies.wait()?;
    took?;
    if ended.success() {
        Ok(())
    } else {
        Err(io::Error::other(ended.to_string()))
    }
}
