// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runner's own system-call filter (`cyfr_runner::filter`), installed
//! for real: each case runs in a child of this test binary, which installs
//! the filter on its thread and then makes the case's call, and the parent
//! reads how the child ended. A call outside the list, or one inside it
//! past its bounds, ends the child with SIGSYS; an abort stays an abort; a
//! failed write is its error; the calls the runner makes run.
//!
//! The binary's own tests (`process.rs`, `invoke.rs`, `requests.rs`,
//! `engine.rs`) run the real runner, which installs the filter in `main`:
//! every one of them runs under it.

// A test makes the system calls the filter is held to by hand.
#![expect(unsafe_code, reason = "a system call as the filter meets it")]
// A test prints its own diagnostics to the test harness's standard error
// (`clippy.toml` refuses `eprintln!` in the runner).
#![allow(clippy::disallowed_macros)]

use std::io::Write as _;
use std::os::unix::process::ExitStatusExt as _;
use std::process::{Command, ExitStatus, Stdio};

const CASE: &str = "CYFR_FILTER_CASE";
const SIGSYS: i32 = 31;

/// Runs `case` in a child of this binary, under the filter, its standard
/// error as `stderr` gives it.
fn child(case: &str, stderr: Stdio) -> ExitStatus {
    command(case)
        .stderr(stderr)
        .status()
        .expect("the child runs")
}

/// How `case` ends and what it says on its standard error.
fn said(case: &str) -> std::process::Output {
    command(case)
        .stderr(Stdio::piped())
        .output()
        .expect("the child runs")
}

fn command(case: &str) -> Command {
    let mut command = Command::new(std::env::current_exe().expect("this test binary"));
    command
        .args([
            "--exact",
            "filter::a_childs_case",
            "--nocapture",
            "--test-threads=1",
        ])
        .env(CASE, case)
        .stdin(Stdio::null())
        .stdout(Stdio::null());
    command
}

fn signal(status: ExitStatus) -> Option<i32> {
    status.signal()
}

/// The child's side: install the filter, then make the case's call. A case
/// whose call is allowed exits 0 after it, or 1 when the call did not do
/// what it should; one that is not allowed never returns from it.
#[test]
fn a_childs_case() {
    let Ok(case) = std::env::var(CASE) else {
        return;
    };
    // A closed log: this child's standard error becomes a pipe whose reader
    // it drops itself, so no other process holds a copy of the reader.
    if case == "write-closed" {
        let (reader, writer) = std::io::pipe().expect("a pipe");
        drop(reader);
        // SAFETY: duplicates a descriptor this child owns onto its standard error.
        let fd = unsafe { libc::dup2(std::os::fd::AsRawFd::as_raw_fd(&writer), 2) };
        assert_eq!(fd, 2, "the closed log is standard error");
    }
    cyfr_runner::filter::install().expect("the filter installs");
    let ok = match case.as_str() {
        // Outside the list.
        "socket" => std::net::TcpListener::bind("127.0.0.1:0").is_ok(),
        "fork" => Command::new("/bin/true").status().is_ok(),
        // Inside it, past its bounds.
        "openat-write" => std::fs::OpenOptions::new()
            .write(true)
            .open("/dev/null")
            .is_ok(),
        "mprotect-wx" => {
            let page = vec![0u8; 8192];
            let at = (page.as_ptr() as usize + 4095) & !4095;
            // SAFETY: changes the protection of a page this vector owns; the
            // filter ends the process before the call returns.
            unsafe {
                libc::mprotect(
                    at as *mut libc::c_void,
                    4096,
                    libc::PROT_READ | libc::PROT_WRITE | libc::PROT_EXEC,
                )
            };
            true
        }
        "mmap-exec" => {
            // SAFETY: an anonymous mapping this case never touches.
            unsafe {
                libc::mmap(
                    std::ptr::null_mut(),
                    4096,
                    libc::PROT_READ | libc::PROT_EXEC,
                    libc::MAP_PRIVATE | libc::MAP_ANONYMOUS,
                    -1,
                    0,
                )
            };
            true
        }
        "futex-pi" => {
            let word = std::sync::atomic::AtomicU32::new(0);
            // SAFETY: a futex call on a word this case owns.
            unsafe {
                libc::syscall(
                    libc::SYS_futex,
                    word.as_ptr(),
                    libc::FUTEX_LOCK_PI | libc::FUTEX_PRIVATE_FLAG,
                    0,
                    std::ptr::null::<libc::timespec>(),
                )
            };
            true
        }
        "futex-requeue" => {
            let (one, two) = (
                std::sync::atomic::AtomicU32::new(0),
                std::sync::atomic::AtomicU32::new(0),
            );
            // SAFETY: a requeue between two words this case owns, waking none.
            unsafe {
                libc::syscall(
                    libc::SYS_futex,
                    one.as_ptr(),
                    libc::FUTEX_CMP_REQUEUE | libc::FUTEX_PRIVATE_FLAG,
                    0,
                    0,
                    two.as_ptr(),
                    0,
                )
            };
            true
        }
        "madvise-nohugepage" => {
            let page = vec![0u8; 8192];
            let at = (page.as_ptr() as usize + 4095) & !4095;
            // SAFETY: advice on a page this vector owns.
            unsafe { libc::madvise(at as *mut libc::c_void, 4096, libc::MADV_NOHUGEPAGE) };
            true
        }
        "ioctl-other" => {
            let mut size: libc::winsize = libc::winsize {
                ws_row: 0,
                ws_col: 0,
                ws_xpixel: 0,
                ws_ypixel: 0,
            };
            // SAFETY: a terminal query on standard input into a local.
            unsafe { libc::ioctl(0, libc::TIOCGWINSZ, &mut size) };
            true
        }
        "prctl-other" => {
            // SAFETY: a read of the process's dumpable flag.
            unsafe { libc::prctl(libc::PR_GET_DUMPABLE, 0, 0, 0, 0) };
            true
        }
        "tgkill-other" => {
            // SAFETY: a signal the process ignores, sent to itself.
            unsafe {
                libc::syscall(
                    libc::SYS_tgkill,
                    libc::getpid(),
                    libc::syscall(libc::SYS_gettid),
                    libc::SIGWINCH,
                )
            };
            true
        }
        // A panic, on a thread of its own and where it would be caught: the
        // process ends before anything unwinds to it.
        "panic" => {
            cyfr_runner::end_on_panic();
            let caught =
                std::thread::spawn(|| std::panic::catch_unwind(|| panic!("GUESTS-WORDS")).is_err());
            caught.join().is_ok_and(|caught| caught)
        }
        // The abort path: SIGABRT, not SIGSYS.
        "abort" => std::process::abort(),
        // glibc's own abort on a corrupted heap writes its message to
        // standard error with `writev` first: a free of what malloc never
        // gave is "free(): invalid pointer" or, in 2.43, "invalid size".
        "glibc-fatal" => {
            // SAFETY: a deliberate invalid free, which glibc catches and ends
            // the process for.
            unsafe {
                let block = libc::calloc(1, 256).cast::<u8>();
                libc::free(block.add(32).cast());
            }
            true
        }
        // std's yield, which its channel makes when a sender holds a slot.
        "yield" => {
            std::thread::yield_now();
            true
        }
        // The compile queue's channel, three senders and one receiver as
        // fast as they go for two seconds: a receiver meets a slot taken and
        // not yet written within milliseconds, and std's channel yields. A
        // sender waits while the receiver is a million behind, so the queue
        // holds megabytes and not the hundreds a free run does.
        "channel" => {
            use std::sync::atomic::{AtomicU64, Ordering};
            const BEHIND: u64 = 1 << 20;
            let (jobs, queue) = std::sync::mpsc::channel::<u64>();
            let until = std::time::Instant::now() + std::time::Duration::from_secs(2);
            let sent = std::sync::Arc::new(AtomicU64::new(0));
            let taken = std::sync::Arc::new(AtomicU64::new(0));
            let senders: Vec<_> = (0..3)
                .map(|_| {
                    let (jobs, sent, taken) = (jobs.clone(), sent.clone(), taken.clone());
                    std::thread::spawn(move || {
                        while std::time::Instant::now() < until {
                            // Counted before it is sent, so the receiver's
                            // count never passes the senders'.
                            let behind = sent
                                .load(Ordering::Relaxed)
                                .saturating_sub(taken.load(Ordering::Relaxed));
                            if behind > BEHIND {
                                std::hint::spin_loop();
                                continue;
                            }
                            sent.fetch_add(64, Ordering::Relaxed);
                            for n in 0..64 {
                                let _ = jobs.send(n);
                            }
                        }
                    })
                })
                .collect();
            drop(jobs);
            let receiver = std::thread::spawn(move || {
                for _ in queue {
                    taken.fetch_add(1, Ordering::Relaxed);
                }
            });
            senders.into_iter().all(|sender| sender.join().is_ok()) && receiver.join().is_ok()
        }
        // An ioctl's request with a stray upper bit: the kernel reads 32.
        // (Standard input is /dev/null, whose blocking mode any descriptor
        // may set.)
        "ioctl-highbit" => {
            let on: libc::c_int = 1;
            // SAFETY: FIONBIO on standard input, its argument a local.
            let answered = unsafe {
                libc::syscall(libc::SYS_ioctl, 0, libc::FIONBIO | (1 << 32), &raw const on)
            };
            answered == 0
        }
        // A failed write is its error.
        "write-closed" => matches!(
            std::io::stderr().write_all(b"a line nobody reads\n"),
            Err(error) if error.kind() == std::io::ErrorKind::BrokenPipe
        ),
        // What the runner does: threads (through clone3's ENOSYS and
        // clone), their names, the files its start reads, a pipe of the
        // clock, memory, a write and a read.
        "listed" => {
            let named = std::thread::Builder::new()
                .name("filtered".to_owned())
                .spawn(|| std::thread::available_parallelism().is_ok())
                .expect("a thread")
                .join()
                .expect("the thread's answer");
            let cgroup = std::fs::read_to_string("/proc/self/cgroup").is_ok();
            let quota = std::fs::metadata("/proc/self/fd/0").is_ok();
            let now = std::time::Instant::now();
            std::thread::sleep(std::time::Duration::from_millis(2)); // sleep-ok: clock_nanosleep under the filter, once
            let slept = now.elapsed() >= std::time::Duration::from_millis(2);
            let grown: Vec<u8> = (0..(16 << 20)).map(|i| i as u8).collect();
            named && cgroup && quota && slept && grown.len() == 16 << 20
        }
        other => panic!("no case {other}"),
    };
    std::process::exit(if ok { 0 } else { 1 });
}

#[test]
fn a_call_outside_the_list_ends_the_process_with_sigsys() {
    for case in ["socket", "fork"] {
        let status = child(case, Stdio::null());
        assert_eq!(signal(status), Some(SIGSYS), "{case}: {status:?}");
    }
}

#[test]
fn a_listed_call_past_its_bounds_ends_the_process_with_sigsys() {
    for case in [
        "openat-write",
        "mprotect-wx",
        "mmap-exec",
        "futex-pi",
        "futex-requeue",
        "madvise-nohugepage",
        "ioctl-other",
        "prctl-other",
        "tgkill-other",
    ] {
        let status = child(case, Stdio::null());
        assert_eq!(signal(status), Some(SIGSYS), "{case}: {status:?}");
    }
}

#[test]
fn an_abort_under_the_filter_is_an_abort() {
    let status = child("abort", Stdio::null());
    assert_eq!(signal(status), Some(libc::SIGABRT), "{status:?}");
}

#[test]
fn a_panic_ends_the_process_before_it_unwinds_and_says_where_alone() {
    let output = said("panic");
    let said = String::from_utf8_lossy(&output.stderr);
    assert_eq!(signal(output.status), Some(libc::SIGABRT), "{said}");
    assert!(said.contains("cyfr-runner: panicked at "), "{said}");
    assert!(!said.contains("GUESTS-WORDS"), "{said}");
}

#[test]
fn glibcs_own_abort_under_the_filter_is_an_abort_with_its_message() {
    let output = said("glibc-fatal");
    let said = String::from_utf8_lossy(&output.stderr);
    assert_eq!(
        signal(output.status),
        Some(libc::SIGABRT),
        "{:?}: {said}",
        output.status
    );
    assert!(said.contains("free(): invalid "), "{said}");
}

#[test]
fn a_yield_under_the_filter_runs() {
    let status = child("yield", Stdio::null());
    assert_eq!(status.code(), Some(0), "{status:?}");
}

#[test]
fn the_compile_queues_channel_under_contention_runs_under_the_filter() {
    let status = child("channel", Stdio::null());
    assert_eq!(status.code(), Some(0), "{status:?}");
}

#[test]
fn a_bounded_argument_is_compared_as_the_32_bits_the_kernel_reads() {
    let status = child("ioctl-highbit", Stdio::null());
    assert_eq!(status.code(), Some(0), "{status:?}");
}

#[test]
fn a_write_to_a_closed_log_under_the_filter_is_its_error() {
    let status = child("write-closed", Stdio::null());
    assert_eq!(status.code(), Some(0), "{status:?}");
}

#[test]
fn the_calls_the_runner_makes_run_under_the_filter() {
    let status = child("listed", Stdio::inherit());
    assert_eq!(status.code(), Some(0), "{status:?}");
}

#[test]
fn each_call_is_listed_once_with_its_number() {
    let list = cyfr_runner::filter::allowed();
    let mut names: Vec<&str> = list.iter().map(|call| call.name).collect();
    names.sort_unstable();
    let total = names.len();
    names.dedup();
    assert_eq!(names.len(), total, "a call listed twice");
    let mut numbers: Vec<i64> = list.iter().map(|call| call.nr).collect();
    numbers.sort_unstable();
    numbers.dedup();
    assert_eq!(numbers.len(), total, "two names of one number");
    cyfr_runner::filter::programs().expect("the programs compile");
}
