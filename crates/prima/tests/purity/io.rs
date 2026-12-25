// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Planted: everything `clippy.toml` says Prima may not touch, each once.
//! No build compiles this. `compile_fail.rs` hands it to Clippy under
//! Prima's rules and holds every line to a refusal.

use std::net::ToSocketAddrs as _;
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::fs::DirEntryExt;
use std::os::unix::fs::FileExt;
use std::os::unix::fs::FileTypeExt;
use std::os::unix::fs::MetadataExt;
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

pub fn work() {
    std::thread::spawn(|| ());
    let _ = std::thread::Builder::new().spawn(|| ());
    std::thread::scope(|scope| {
        scope.spawn(|| ());
        let _ = std::thread::Builder::new().spawn_scoped(scope, || ());
    });
    std::thread::sleep(std::time::Duration::ZERO);
    let _ = std::process::id();
    let _: Option<(std::process::Command, std::process::Child)> = None;
    if std::process::id() == 0 {
        std::process::exit(0);
    }
    std::process::abort();
}

pub fn files(path: &Path) {
    let _ = std::fs::canonicalize(path);
    let _ = std::fs::copy(path, path);
    let _ = std::fs::create_dir(path);
    let _ = std::fs::create_dir_all(path);
    let _ = std::fs::exists(path);
    let _ = std::fs::hard_link(path, path);
    let _ = std::fs::metadata(path);
    let _ = std::fs::read(path);
    let _ = std::fs::read_dir(path);
    let _ = std::fs::read_link(path);
    let _ = std::fs::read_to_string(path);
    let _ = std::fs::remove_dir(path);
    let _ = std::fs::remove_dir_all(path);
    let _ = std::fs::remove_file(path);
    let _ = std::fs::rename(path, path);
    let _ = std::fs::symlink_metadata(path);
    let _ = std::fs::write(path, b"");
    let _ = |permissions| std::fs::set_permissions(path, permissions);

    let _ = path.canonicalize();
    let _ = path.exists();
    let _ = path.is_dir();
    let _ = path.is_file();
    let _ = path.is_symlink();
    let _ = path.metadata();
    let _ = path.read_dir();
    let _ = path.read_link();
    let _ = path.symlink_metadata();
    let _ = path.try_exists();

    let _ = std::os::unix::fs::chown(path, None, None);
    let _ = std::os::unix::fs::chroot(path);
    let _ = |file| std::os::unix::fs::fchown::<std::os::fd::OwnedFd>(file, None, None);
    let _ = std::os::unix::fs::lchown(path, None, None);
    let _ = std::os::unix::fs::symlink(path, path);

    let _ = |builder: &mut std::fs::DirBuilder| {
        builder.mode(0);
    };
    let _ = |entry: &std::fs::DirEntry| entry.ino();
    let _ = |file: &std::fs::File, bytes: &mut [u8]| {
        let _ = file.read_at(bytes, 0);
        let _ = file.read_exact_at(bytes, 0);
        let _ = file.write_all_at(bytes, 0);
        let _ = file.write_at(bytes, 0);
    };
    let _ = |kind: &std::fs::FileType| {
        let _ = kind.is_block_device();
        let _ = kind.is_char_device();
        let _ = kind.is_fifo();
        let _ = kind.is_socket();
    };
    let _ = |of: &std::fs::Metadata| {
        let _ = (of.atime(), of.atime_nsec(), of.blksize(), of.blocks());
        let _ = (of.ctime(), of.ctime_nsec(), of.dev(), of.gid(), of.ino());
        let _ = (of.mode(), of.mtime(), of.mtime_nsec(), of.nlink());
        let _ = (of.rdev(), of.size(), of.uid());
    };
    let _ = |options: &mut std::fs::OpenOptions| {
        options.custom_flags(0);
        options.mode(0);
    };
    let _ = |permissions: &mut std::fs::Permissions| {
        let _ = permissions.mode();
        permissions.set_mode(0);
        *permissions = std::fs::Permissions::from_mode(0);
    };

    let _: Option<std::fs::DirBuilder> = None;
    let _: Option<std::fs::DirEntry> = None;
    let _: Option<std::fs::File> = None;
    let _: Option<std::fs::FileType> = None;
    let _: Option<std::fs::Metadata> = None;
    let _: Option<std::fs::OpenOptions> = None;
    let _: Option<std::fs::Permissions> = None;
    let _: Option<std::fs::ReadDir> = None;
}

pub fn sockets() {
    let _ = ("localhost", 0).to_socket_addrs();
    let _: Option<std::net::TcpListener> = None;
    let _: Option<std::net::TcpStream> = None;
    let _: Option<std::net::UdpSocket> = None;
    let _: Option<std::os::unix::net::SocketAddr> = None;
    let _: Option<std::os::unix::net::UnixDatagram> = None;
    let _: Option<std::os::unix::net::UnixListener> = None;
    let _: Option<std::os::unix::net::UnixStream> = None;
}

pub fn streams() {
    let _ = std::io::stderr();
    let _ = std::io::stdin();
    let _ = std::io::stdout();
    let _: Option<(std::io::Stderr, std::io::Stdin, std::io::Stdout)> = None;
    let _ = std::io::pipe();
    let _: Option<(std::io::PipeReader, std::io::PipeWriter)> = None;
    dbg!();
    eprint!("");
    eprintln!();
    print!("");
    println!();
}

pub fn surroundings() {
    let _ = std::env::args();
    let _ = std::env::args_os();
    let _ = std::env::current_dir();
    let _ = std::env::current_exe();
    let _ = std::env::home_dir();
    let _ = std::env::set_current_dir("/");
    let _ = std::env::temp_dir();
    let _ = std::env::var("PATH");
    let _ = std::env::var_os("PATH");
    let _ = std::env::vars();
    let _ = std::env::vars_os();
    let _ = |name: &str| unsafe { std::env::remove_var(name) };
    let _ = |name: &str| unsafe { std::env::set_var(name, "") };
}

pub fn clocks_and_chance() {
    let _: Option<std::time::Instant> = None;
    let _: Option<std::time::SystemTime> = None;
    let _: Option<std::collections::HashMap<u8, u8>> = None;
    let _: Option<std::collections::HashSet<u8>> = None;
    let _: Option<std::collections::hash_map::RandomState> = None;
}
