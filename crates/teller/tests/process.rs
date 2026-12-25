// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The binary as one user can test it. What takes two is
//! `tests/custody-proof`.

use std::fs::Permissions;
use std::io::Read as _;
use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::time::{Duration, Instant};

struct Folder(PathBuf);

impl Folder {
    fn new(name: &str) -> Self {
        let path = std::env::temp_dir().join(format!("cyfr-teller-{name}-{}", std::process::id()));
        std::fs::create_dir(&path).unwrap();
        std::fs::set_permissions(&path, Permissions::from_mode(0o700)).unwrap();
        Self(path)
    }

    fn own(&self) -> u32 {
        std::fs::metadata(&self.0).unwrap().uid()
    }

    fn teller(&self, home: u32) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cyfr-teller"));
        command
            .arg("--dir")
            .arg(&self.0)
            .arg("--socket")
            .arg(self.0.join("teller.sock"))
            .args(["--home-uid", &home.to_string()])
            .stderr(Stdio::piped());
        command
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn refused(output: &Output, saying: &str) {
    let said = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(78), "{said}");
    assert!(said.contains(saying), "{said}");
}

fn connect(socket: &Path) -> UnixStream {
    let began = Instant::now();
    loop {
        match UnixStream::connect(socket) {
            Ok(stream) => return stream,
            Err(_) if began.elapsed() < Duration::from_secs(10) => {
                std::thread::sleep(Duration::from_millis(5));
            }
            Err(why) => panic!("it does not listen: {why}"),
        }
    }
}

fn stop(mut teller: Child) -> Output {
    let ended = Command::new("kill").arg(teller.id().to_string()).status();
    assert!(ended.unwrap().success());
    teller.wait().unwrap();
    teller.wait_with_output().unwrap()
}

#[test]
fn it_does_not_start_as_the_homes_user() {
    let folder = Folder::new("same");
    refused(
        &folder.teller(folder.own()).output().unwrap(),
        "a user of its own",
    );
    assert!(!folder.0.join("teller.sock").exists());
}

#[test]
fn it_does_not_start_on_a_folder_others_may_read() {
    let folder = Folder::new("shared");
    for mode in [0o750, 0o705] {
        std::fs::set_permissions(&folder.0, Permissions::from_mode(mode)).unwrap();
        refused(&folder.teller(folder.own() + 1).output().unwrap(), "0700");
    }
}

#[test]
fn it_does_not_start_on_a_command_line_or_a_policy_it_cannot_read() {
    let folder = Folder::new("policy");
    let bare = Command::new(env!("CARGO_BIN_EXE_cyfr-teller")).output();
    refused(&bare.unwrap(), "--home-uid");
    std::fs::write(folder.0.join("policy.json"), "[]").unwrap();
    refused(
        &folder.teller(folder.own() + 1).output().unwrap(),
        "policy.json",
    );
}

#[test]
fn a_stranger_is_hung_up_on_and_no_key_is_made_for_it() {
    let folder = Folder::new("stranger");
    let teller = folder.teller(folder.own() + 1).spawn().unwrap();
    let socket = folder.0.join("teller.sock");
    let mut heard = Vec::new();
    let _ = connect(&socket).read_to_end(&mut heard);
    assert!(heard.is_empty());
    let mode = std::fs::metadata(&socket).unwrap().permissions().mode();
    assert_eq!(mode & 0o777, 0o660);
    assert!(!folder.0.join("keyring.json").exists());

    let output = stop(teller);
    assert_eq!(output.status.code(), Some(0));
    let said = String::from_utf8_lossy(&output.stderr);
    assert!(said.contains("not_the_home"), "{said}");
    assert!(!socket.exists());
}
