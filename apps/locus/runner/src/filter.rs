// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runner's own system-call filter: an allow-list the runner installs
//! in `main` once it holds its two channels, before its engine is made and
//! while no other thread exists, so every thread it ever has runs under
//! it. A call the list does not hold ends the process
//! (`SECCOMP_RET_KILL_PROCESS`, SIGSYS); a guest that escaped the
//! WebAssembly sandbox may ask the kernel only what the runner needs. The
//! keeper's filter (`apps/locus/keeper/internal/stage/seccomp_linux.go`)
//! stays beneath it, the floor every role process has.
//!
//! The list is per architecture (`ALLOWED`), each one traced: every call
//! the runner made after this point, under the crate's binary tests and,
//! on amd64, the runtime image suite's runners, memory and canary cases
//! (probes P4 and R7's bootstrap, room "Locus in rust"), with the reasons
//! for the few no trace can show beside them. Where the code that makes a
//! call fixes its arguments, they are bounded exactly as traced; where a
//! library chooses one on paths a trace may not reach, the bound is that
//! library's whole set at its pinned version, read in its source.
//!
//! Two programs are installed: `clone3` answered ENOSYS, so glibc falls
//! back to `clone` (whose flags a filter can read; `clone3`'s are behind a
//! pointer), as the keeper's filter answers it too; then the list. Of two
//! programs' answers the kernel takes the stricter, so `clone3` is ENOSYS
//! and every other call is the list's.

use std::collections::BTreeMap;

use seccompiler::{
    BpfProgram, SeccompAction, SeccompCmpArgLen as Len, SeccompCmpOp as Op, SeccompCondition,
    SeccompFilter, SeccompRule, TargetArch,
};

/// One argument's bound: `arg`'s value, as `len` reads it, compared by `op`
/// with `value`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Cond {
    pub arg: u8,
    pub len: Width,
    pub op: Cmp,
    pub value: u64,
}

/// How much of an argument a bound reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Width {
    /// The low 32 bits: an `int`.
    Dword,
    /// All 64: a pointer-sized value.
    Qword,
}

/// How a bound compares.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Cmp {
    Eq,
    /// The argument and the mask equal the value.
    MaskedEq(u64),
}

/// One call the runner may make: its name as a trace names it, its number,
/// and when it is allowed: always (no rules), or when any one rule's
/// bounds all hold.
#[derive(Debug, Clone)]
pub struct Allowed {
    pub name: &'static str,
    pub nr: i64,
    pub rules: Vec<Vec<Cond>>,
}

const fn eq(arg: u8, len: Width, value: u64) -> Cond {
    Cond {
        arg,
        len,
        op: Cmp::Eq,
        value,
    }
}

const fn masked(arg: u8, len: Width, mask: u64, value: u64) -> Cond {
    Cond {
        arg,
        len,
        op: Cmp::MaskedEq(mask),
        value,
    }
}

fn always(name: &'static str, nr: libc::c_long) -> Allowed {
    Allowed {
        name,
        nr,
        rules: Vec::new(),
    }
}

/// `name` allowed when its argument `arg` (read as `len`) is one of `values`.
fn one_of(name: &'static str, nr: libc::c_long, arg: u8, len: Width, values: &[u64]) -> Allowed {
    Allowed {
        name,
        nr,
        rules: values
            .iter()
            .map(|value| vec![eq(arg, len, *value)])
            .collect(),
    }
}

fn u(value: libc::c_int) -> u64 {
    // An int argument is compared as its low 32 bits, as the kernel passes it.
    u64::from(value as u32)
}

/// The threads' `clone`: exactly the flags `pthread_create` passes, which a
/// thread of Rust's std and of Tokio is made with. No process, no new
/// namespace, no shared-nothing child. glibc asks `clone3` first and, the
/// first program answering it ENOSYS, makes the thread with `clone`: so
/// every thread is made here, though a trace taken without either filter
/// shows `clone3` alone.
const THREAD_FLAGS: u64 = (libc::CLONE_VM
    | libc::CLONE_FS
    | libc::CLONE_FILES
    | libc::CLONE_SIGHAND
    | libc::CLONE_THREAD
    | libc::CLONE_SYSVSEM
    | libc::CLONE_SETTLS
    | libc::CLONE_PARENT_SETTID
    | libc::CLONE_CHILD_CLEARTID) as u64;

/// The futex operation's command bits: the operation with
/// `FUTEX_PRIVATE_FLAG` and `FUTEX_CLOCK_REALTIME` masked off.
const FUTEX_COMMAND: u64 =
    !((libc::FUTEX_PRIVATE_FLAG | libc::FUTEX_CLOCK_REALTIME) as u64) & 0xffff_ffff;

/// Every futex command outside the priority-inheritance family (`LOCK_PI`,
/// `UNLOCK_PI`, `TRYLOCK_PI`, `WAIT_REQUEUE_PI`, `CMP_REQUEUE_PI`,
/// `LOCK_PI2`), which nothing in the runner uses and where the kernel's
/// futex defects have been.
const FUTEX_COMMANDS: [u64; 8] = [
    libc::FUTEX_WAIT as u64,
    libc::FUTEX_WAKE as u64,
    libc::FUTEX_FD as u64,
    libc::FUTEX_REQUEUE as u64,
    libc::FUTEX_CMP_REQUEUE as u64,
    libc::FUTEX_WAKE_OP as u64,
    libc::FUTEX_WAIT_BITSET as u64,
    libc::FUTEX_WAKE_BITSET as u64,
];

/// The list, for the architecture the runner is built for.
pub fn allowed() -> Vec<Allowed> {
    use Width::{Dword, Qword};
    let pid = u64::from(std::process::id());
    let mut list = vec![
        // Memory. A mapping is never made executable, and no page is ever
        // writable and executable at once: Wasmtime publishes compiled code
        // by `mprotect` from read-write to read-execute.
        Allowed {
            name: "mmap",
            nr: libc::SYS_mmap,
            rules: vec![vec![masked(2, Dword, libc::PROT_EXEC as u64, 0)]],
        },
        Allowed {
            name: "mprotect",
            nr: libc::SYS_mprotect,
            rules: vec![
                vec![masked(2, Dword, libc::PROT_EXEC as u64, 0)],
                vec![masked(2, Dword, libc::PROT_WRITE as u64, 0)],
            ],
        },
        always("munmap", libc::SYS_munmap),
        always("brk", libc::SYS_brk),
        one_of(
            "memfd_create",
            libc::SYS_memfd_create,
            1,
            Dword,
            &[u64::from(libc::MFD_CLOEXEC | libc::MFD_ALLOW_SEALING)],
        ),
        // Threads and their synchronisation.
        one_of("clone", libc::SYS_clone, 0, Qword, &[THREAD_FLAGS]),
        always("clone3", libc::SYS_clone3),
        Allowed {
            name: "futex",
            nr: libc::SYS_futex,
            rules: FUTEX_COMMANDS
                .iter()
                .map(|command| vec![masked(1, Dword, FUTEX_COMMAND, *command)])
                .collect(),
        },
        always("set_robust_list", libc::SYS_set_robust_list),
        always("rseq", libc::SYS_rseq),
        always("gettid", libc::SYS_gettid),
        always("getpid", libc::SYS_getpid),
        always("sched_getaffinity", libc::SYS_sched_getaffinity),
        one_of("prctl", libc::SYS_prctl, 0, Dword, &[u(libc::PR_SET_NAME)]),
        always("exit", libc::SYS_exit),
        always("exit_group", libc::SYS_exit_group),
        // Signals: Rust's and Wasmtime's handlers (a guest's trap is a
        // fault Wasmtime's handler turns into a trap, and returns through
        // `rt_sigreturn`), and the abort path: libc's `abort` unblocks and
        // raises SIGABRT at its own thread (`tgkill`), resetting the
        // handler and raising again should one return.
        always("rt_sigaction", libc::SYS_rt_sigaction),
        always("rt_sigprocmask", libc::SYS_rt_sigprocmask),
        always("rt_sigreturn", libc::SYS_rt_sigreturn),
        always("sigaltstack", libc::SYS_sigaltstack),
        Allowed {
            name: "tgkill",
            nr: libc::SYS_tgkill,
            rules: vec![vec![eq(0, Dword, pid), eq(2, Dword, u(libc::SIGABRT))]],
        },
        // Time. `clock_gettime` is served by the vDSO and made only where
        // the vDSO cannot read the machine's clocksource; the runner reads
        // the clock once an event (its events' budget) and at every
        // timer. The binary imports no other vDSO call (`gettimeofday`,
        // `time`, `clock_getres`, `getcpu`): `nm -D` lists `clock_gettime`
        // alone, and rustix's own vDSO reader is not linked; nothing calls
        // `gettimeofday`, `time` or `getcpu` another way. `restart_syscall` is the kernel's own resumption of an
        // interrupted sleep (the epoch thread's), made by no library.
        always("clock_gettime", libc::SYS_clock_gettime),
        // WASI's clocks answer a guest's `resolution` through rustix's raw
        // `clock_getres`, not the vDSO.
        always("clock_getres", libc::SYS_clock_getres),
        always("clock_nanosleep", libc::SYS_clock_nanosleep),
        always("restart_syscall", libc::SYS_restart_syscall),
        // Descriptors: the two channels, the event fd and epoll of the
        // runtime, and the files its start reads: its cgroup's processor
        // quota (`available_parallelism`) and, from malloc,
        // `/proc/sys/vm/overcommit_memory`, each read-only. A path is not
        // a filter's to read; `openat` is bounded to a read-only open
        // relative to the working directory.
        always("read", libc::SYS_read),
        // A write's failure (a closed log, a channel's end) is its error,
        // never the process's end: `write` is unbounded.
        always("write", libc::SYS_write),
        always("close", libc::SYS_close),
        always("lseek", libc::SYS_lseek),
        always("statx", libc::SYS_statx),
        Allowed {
            name: "openat",
            nr: libc::SYS_openat,
            // std's opens and glibc's of `overcommit_memory`; glibc 2.43's of
            // its huge-page mode passes `O_RDONLY` alone.
            rules: vec![
                vec![
                    eq(0, Dword, u(libc::AT_FDCWD)),
                    eq(2, Dword, u(libc::O_RDONLY | libc::O_CLOEXEC)),
                ],
                vec![
                    eq(0, Dword, u(libc::AT_FDCWD)),
                    eq(2, Dword, u(libc::O_RDONLY)),
                ],
            ],
        },
        one_of("recvfrom", libc::SYS_recvfrom, 3, Dword, &[0]),
        one_of(
            "sendto",
            libc::SYS_sendto,
            3,
            Dword,
            &[u(libc::MSG_NOSIGNAL)],
        ),
        one_of(
            "shutdown",
            libc::SYS_shutdown,
            1,
            Dword,
            &[u(libc::SHUT_WR)],
        ),
        one_of("ioctl", libc::SYS_ioctl, 1, Qword, &[libc::FIONBIO]),
        always("epoll_create1", libc::SYS_epoll_create1),
        one_of(
            "epoll_ctl",
            libc::SYS_epoll_ctl,
            1,
            Dword,
            &[u(libc::EPOLL_CTL_ADD), u(libc::EPOLL_CTL_DEL)],
        ),
        one_of(
            "eventfd2",
            libc::SYS_eventfd2,
            1,
            Dword,
            &[u(libc::EFD_CLOEXEC | libc::EFD_NONBLOCK)],
        ),
    ];
    list.extend(library_chosen());
    list.extend(architecture_own());
    list
}

/// `madvise`'s `MADV_GUARD_INSTALL` and `MADV_GUARD_REMOVE` (Linux 6.13),
/// which the libc crate does not name.
const MADV_GUARD_INSTALL: u64 = 102;
const MADV_GUARD_REMOVE: u64 = 103;

/// The calls whose arguments a library chooses on paths a trace may not
/// reach: each library's whole set at its pinned version, read in its
/// source (the R7 records' `library-sets.md` cites each value), for the
/// three glibcs the runner meets: Debian's 2.41 in the image, and 2.43 and
/// 2.39 under the crate's tests on GitHub's amd64 and arm64 runners.
fn library_chosen() -> Vec<Allowed> {
    use Width::Dword;
    vec![
        // glibc's alone (Wasmtime advises only in its pooling allocator,
        // which is off): `DONTNEED` as a thread's stack is given back and as
        // a heap shrinks; 2.43's guard page of every new thread's stack and
        // its removal on a reused one; `HUGEPAGE` and `NOHUGEPAGE` under its
        // tunables, and `HUGEPAGE` by default on 2.43's aarch64.
        one_of(
            "madvise",
            libc::SYS_madvise,
            2,
            Dword,
            &[
                u(libc::MADV_DONTNEED),
                u(libc::MADV_HUGEPAGE),
                u(libc::MADV_NOHUGEPAGE),
                MADV_GUARD_INSTALL,
                MADV_GUARD_REMOVE,
            ],
        ),
        // glibc's `realloc` of a mapped chunk.
        one_of(
            "mremap",
            libc::SYS_mremap,
            3,
            Dword,
            &[u(libc::MREMAP_MAYMOVE)],
        ),
        // std's descriptor clone (Tokio's epoll), the memfd's seals; and in
        // a debug build std's check of a descriptor it closes (`F_GETFD`)
        // and Tokio's of a socket it adopts (`F_GETFL`), each a read.
        one_of(
            "fcntl",
            libc::SYS_fcntl,
            1,
            Dword,
            &[
                u(libc::F_DUPFD_CLOEXEC),
                u(libc::F_ADD_SEALS),
                u(libc::F_GETFD),
                u(libc::F_GETFL),
            ],
        ),
        // getrandom's crate (0), std's hash keys (`INSECURE`, then
        // `NONBLOCK`), and glibc 2.41's and 2.43's vDSO fallback, which adds
        // `NONBLOCK` to the caller's.
        one_of(
            "getrandom",
            libc::SYS_getrandom,
            2,
            Dword,
            &[
                0,
                u64::from(libc::GRND_NONBLOCK),
                u64::from(libc::GRND_INSECURE),
                u64::from(libc::GRND_INSECURE | libc::GRND_NONBLOCK),
            ],
        ),
    ]
}

/// The calls one architecture's names alone carry.
#[cfg(target_arch = "x86_64")]
fn architecture_own() -> Vec<Allowed> {
    vec![always("epoll_wait", libc::SYS_epoll_wait)]
}

/// Wasmtime's icache coherence on aarch64 makes code it publishes visible to
/// every core: `PRIVATE_EXPEDITED_SYNC_CORE`, registering for it first
/// where the kernel asks (`REGISTER_…`), and `GLOBAL` where it has neither.
#[cfg(target_arch = "aarch64")]
fn architecture_own() -> Vec<Allowed> {
    use Width::Dword;
    const GLOBAL: u64 = 1;
    const PRIVATE_EXPEDITED_SYNC_CORE: u64 = 32;
    const REGISTER_PRIVATE_EXPEDITED_SYNC_CORE: u64 = 64;
    vec![
        always("epoll_pwait", libc::SYS_epoll_pwait),
        Allowed {
            name: "membarrier",
            nr: libc::SYS_membarrier,
            rules: [
                GLOBAL,
                PRIVATE_EXPEDITED_SYNC_CORE,
                REGISTER_PRIVATE_EXPEDITED_SYNC_CORE,
            ]
            .iter()
            .map(|command| vec![eq(0, Dword, *command), eq(1, Dword, 0)])
            .collect(),
        },
    ]
}

#[cfg(target_arch = "x86_64")]
const ARCH: TargetArch = TargetArch::x86_64;
#[cfg(target_arch = "aarch64")]
const ARCH: TargetArch = TargetArch::aarch64;

/// Why the filter was not installed.
#[derive(Debug)]
pub struct Unfiltered(String);

impl std::fmt::Display for Unfiltered {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

fn program(
    rules: BTreeMap<i64, Vec<SeccompRule>>,
    mismatch: SeccompAction,
    matched: SeccompAction,
) -> Result<BpfProgram, Unfiltered> {
    let filter = SeccompFilter::new(rules, mismatch, matched, ARCH)
        .map_err(|error| Unfiltered(format!("the filter does not build: {error}")))?;
    BpfProgram::try_from(filter)
        .map_err(|error| Unfiltered(format!("the filter does not compile: {error}")))
}

fn condition(cond: &Cond) -> Result<SeccompCondition, Unfiltered> {
    let len = match cond.len {
        Width::Dword => Len::Dword,
        Width::Qword => Len::Qword,
    };
    let op = match cond.op {
        Cmp::Eq => Op::Eq,
        Cmp::MaskedEq(mask) => Op::MaskedEq(mask),
    };
    SeccompCondition::new(cond.arg, len, op, cond.value)
        .map_err(|error| Unfiltered(format!("a bound does not build: {error}")))
}

/// The two programs: `clone3` answered ENOSYS, then the list.
pub fn programs() -> Result<[BpfProgram; 2], Unfiltered> {
    let enosys = program(
        BTreeMap::from([(libc::SYS_clone3, Vec::new())]),
        SeccompAction::Allow,
        SeccompAction::Errno(libc::ENOSYS as u32),
    )?;
    let mut rules = BTreeMap::new();
    for call in allowed() {
        let mut each = Vec::new();
        for bounds in &call.rules {
            let conditions = bounds
                .iter()
                .map(condition)
                .collect::<Result<Vec<_>, _>>()?;
            each.push(SeccompRule::new(conditions).map_err(|error| {
                Unfiltered(format!("{}'s rule does not build: {error}", call.name))
            })?);
        }
        if rules.insert(call.nr, each).is_some() {
            return Err(Unfiltered(format!("{} is listed twice", call.name)));
        }
    }
    let list = program(rules, SeccompAction::KillProcess, SeccompAction::Allow)?;
    Ok([enosys, list])
}

/// Install both programs on the calling thread, which every thread it
/// starts afterwards inherits: called while it is the process's only one.
pub fn install() -> Result<(), Unfiltered> {
    let [enosys, list] = programs()?;
    seccompiler::apply_filter(&enosys)
        .map_err(|error| Unfiltered(format!("clone3's program is refused: {error}")))?;
    seccompiler::apply_filter(&list)
        .map_err(|error| Unfiltered(format!("the list is refused: {error}")))
}
