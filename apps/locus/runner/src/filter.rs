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
//! The list is per architecture (`allowed`): every call the runner makes
//! after this point, as traced under the crate's binary tests on both
//! architectures and under the runtime image suite on amd64, together with
//! the calls the binary can reach that no trace shows, each read from its
//! libc imports (`LIBC_IMPORTS`) or its own call sites and its reason
//! beside it. Where the code that makes a call fixes its arguments, they are
//! bounded exactly; where a library chooses one, the bound is the set that
//! library's source passes at its pinned version, named beside it.
//!
//! Every bound compares the width the kernel reads: an argument the kernel
//! takes as an `int` or reads as its low 32 bits is compared as 32 bits, so
//! a stray upper bit in a register never ends a runner.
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

/// One argument's bound: the low 32 bits of `arg`, compared by `op` with
/// `value`. Every argument bounded here is one the kernel takes as an `int`
/// or an `unsigned int`, or reads as its low 32 bits (`clone`'s flags,
/// `writev`'s descriptor), or one whose upper bits it refuses (`mprotect`'s
/// protection, `mremap`'s flags): 32 bits are what it reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Cond {
    pub arg: u8,
    pub op: Cmp,
    pub value: u64,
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

const fn eq(arg: u8, value: u64) -> Cond {
    Cond {
        arg,
        op: Cmp::Eq,
        value,
    }
}

const fn masked(arg: u8, mask: u64, value: u64) -> Cond {
    Cond {
        arg,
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

/// `name` allowed when its argument `arg` is one of `values`.
fn one_of(name: &'static str, nr: libc::c_long, arg: u8, values: &[u64]) -> Allowed {
    Allowed {
        name,
        nr,
        rules: values.iter().map(|value| vec![eq(arg, *value)]).collect(),
    }
}

fn u(value: libc::c_int) -> u64 {
    // An int argument is compared as its low 32 bits, as the kernel passes it.
    u64::from(value as u32)
}

/// The threads' `clone`: exactly the flags glibc's `pthread_create` passes
/// (`nptl/pthread_create.c`, `create_thread`), with which every thread of
/// Rust's std and of Tokio is made. No process, no new namespace, no
/// shared-nothing child. glibc asks `clone3` first and, the first program
/// answering it ENOSYS, makes the thread with `clone`
/// (`sysdeps/unix/sysv/linux/clone-internal.c`). The legacy `clone` reads
/// the low 32 bits of its flags.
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

/// The futex commands the runner's libraries make, and no other; each with
/// or without the private bit, `WAIT_BITSET` also with the realtime clock:
/// - `WAIT_BITSET`: std 1.100's futex wait (`std/src/sys/sync/futex/unix.rs`,
///   `futex_wait`), behind every Mutex, Condvar, Once and thread parker;
///   glibc's `__futex_abstimed_wait64` (`nptl/futex-internal.c`), behind
///   `pthread_join` and its condition variables, in 2.39, 2.41 and 2.43;
/// - `WAKE`: std's `futex_wake` and `futex_wake_all` (same file); glibc's
///   `lll_futex_wake` (`sysdeps/nptl/lowlevellock-futex.h`);
/// - `WAIT`: glibc's `lll_futex_timed_wait` (same header), and getrandom
///   0.4.4's wait for its file fallback (`src/backends/use_file.rs`).
///
/// Tokio parks on std's; Wasmtime and the rest make no futex call. The
/// priority-inheritance family and every other command is refused.
const FUTEX_COMMANDS: [u64; 3] = [
    libc::FUTEX_WAIT as u64,
    libc::FUTEX_WAKE as u64,
    libc::FUTEX_WAIT_BITSET as u64,
];

/// The list, for the architecture the runner is built for.
pub fn allowed() -> Vec<Allowed> {
    let pid = u64::from(std::process::id());
    let mut list = vec![
        // Memory. A mapping is never made executable, and no page is ever
        // writable and executable at once: Wasmtime publishes compiled code
        // by `mprotect` from read-write to read-execute.
        Allowed {
            name: "mmap",
            nr: libc::SYS_mmap,
            rules: vec![vec![masked(2, libc::PROT_EXEC as u64, 0)]],
        },
        Allowed {
            name: "mprotect",
            nr: libc::SYS_mprotect,
            rules: vec![
                vec![masked(2, libc::PROT_EXEC as u64, 0)],
                vec![masked(2, libc::PROT_WRITE as u64, 0)],
            ],
        },
        always("munmap", libc::SYS_munmap),
        always("brk", libc::SYS_brk),
        one_of(
            "memfd_create",
            libc::SYS_memfd_create,
            1,
            &[u64::from(libc::MFD_CLOEXEC | libc::MFD_ALLOW_SEALING)],
        ),
        // Threads and their synchronisation.
        one_of("clone", libc::SYS_clone, 0, &[THREAD_FLAGS]),
        always("clone3", libc::SYS_clone3),
        Allowed {
            name: "futex",
            nr: libc::SYS_futex,
            rules: FUTEX_COMMANDS
                .iter()
                .map(|command| vec![masked(1, FUTEX_COMMAND, *command)])
                .collect(),
        },
        // std's channel (the compile queue) spins, then yields, when a
        // receiver meets a slot its sender has taken and not yet written
        // (`std/src/sync/mpmc/utils.rs`, `Backoff::spin_heavy`).
        always("sched_yield", libc::SYS_sched_yield),
        always("set_robust_list", libc::SYS_set_robust_list),
        always("rseq", libc::SYS_rseq),
        always("gettid", libc::SYS_gettid),
        always("getpid", libc::SYS_getpid),
        always("sched_getaffinity", libc::SYS_sched_getaffinity),
        one_of("prctl", libc::SYS_prctl, 0, &[u(libc::PR_SET_NAME)]),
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
            rules: vec![vec![eq(0, pid), eq(2, u(libc::SIGABRT))]],
        },
        // Time. `clock_gettime` is served by the vDSO and made only where
        // the vDSO cannot read the machine's clocksource; the runner reads
        // the clock once an event (its events' budget) and at every timer.
        // The binary imports no other vDSO-served call (`gettimeofday`,
        // `time`, `getcpu`), and rustix's own vDSO reader is not linked.
        // `restart_syscall` is the kernel's own resumption of an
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
        // glibc's last words before it aborts on a corrupted heap or a
        // fortify failure (`sysdeps/posix/libc_fatal.c`, `writev_for_fatal`),
        // on standard error alone.
        one_of("writev", libc::SYS_writev, 0, &[2]),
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
                    eq(0, u(libc::AT_FDCWD)),
                    eq(2, u(libc::O_RDONLY | libc::O_CLOEXEC)),
                ],
                vec![eq(0, u(libc::AT_FDCWD)), eq(2, u(libc::O_RDONLY))],
            ],
        },
        one_of("recvfrom", libc::SYS_recvfrom, 3, &[0]),
        one_of("sendto", libc::SYS_sendto, 3, &[u(libc::MSG_NOSIGNAL)]),
        one_of("shutdown", libc::SYS_shutdown, 1, &[u(libc::SHUT_WR)]),
        // std's `set_nonblocking`, which `main` calls on each channel
        // before Tokio adopts it; the kernel reads the request as an
        // `unsigned int`.
        one_of("ioctl", libc::SYS_ioctl, 1, &[libc::FIONBIO]),
        always("epoll_create1", libc::SYS_epoll_create1),
        one_of(
            "epoll_ctl",
            libc::SYS_epoll_ctl,
            1,
            &[u(libc::EPOLL_CTL_ADD), u(libc::EPOLL_CTL_DEL)],
        ),
        one_of(
            "eventfd2",
            libc::SYS_eventfd2,
            1,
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
/// reach: the set each library's source passes at its pinned version, for
/// the three glibcs the runner meets (Debian's 2.41 in the image, 2.43 and
/// 2.39 under the crate's tests on GitHub's amd64 and arm64 runners), each
/// value kept only where a start of the shipped runner can reach it: the
/// keeper builds a runner's environment from nothing, so no glibc tunable
/// reaches one.
fn library_chosen() -> Vec<Allowed> {
    vec![
        // glibc's alone (Wasmtime advises only in its pooling allocator,
        // which is off): `DONTNEED` as a thread's stack is given back
        // (`nptl/allocatestack.c`, `advise_stack_range`) and as a heap shrinks
        // (`malloc/arena.c`, `shrink_heap`); 2.43's guard page of every new
        // thread's stack and its removal on a reused one
        // (`allocatestack.c`, `setup_stack_prot`, `adjust_stack_prot`); and
        // `HUGEPAGE`, which 2.43 on aarch64 gives large allocations by default
        // where the machine's transparent huge pages are on `madvise`
        // (`malloc/malloc.c`, `madvise_thp`). `NOHUGEPAGE` is a tunable's
        // alone, and is refused.
        one_of(
            "madvise",
            libc::SYS_madvise,
            2,
            &[
                u(libc::MADV_DONTNEED),
                u(libc::MADV_HUGEPAGE),
                MADV_GUARD_INSTALL,
                MADV_GUARD_REMOVE,
            ],
        ),
        // glibc's `realloc` of a mapped chunk (`malloc/malloc.c`,
        // `mremap_chunk`); the kernel refuses a flag it does not know.
        one_of("mremap", libc::SYS_mremap, 3, &[u(libc::MREMAP_MAYMOVE)]),
        // std's descriptor clone (`OwnedFd::try_clone`, for mio's epoll),
        // the memfd crate's seals (Wasmtime's memory images); and in a debug
        // build std's check of a descriptor it closes (`F_GETFD`,
        // `debug_assert_fd_is_open`) and Tokio's of a socket it adopts
        // (`F_GETFL`, `check_socket_for_blocking`), each a read.
        one_of(
            "fcntl",
            libc::SYS_fcntl,
            1,
            &[
                u(libc::F_DUPFD_CLOEXEC),
                u(libc::F_ADD_SEALS),
                u(libc::F_GETFD),
                u(libc::F_GETFL),
            ],
        ),
        // The getrandom crate 0.4.4 (0), std's hash keys (`INSECURE`, then
        // `NONBLOCK`; `std/src/sys/random/linux.rs`), and glibc 2.41's and
        // 2.43's fallback from its vDSO, which adds `NONBLOCK` to the
        // caller's (`sysdeps/unix/sysv/linux/getrandom.c`).
        one_of(
            "getrandom",
            libc::SYS_getrandom,
            2,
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

/// Wasmtime 51's icache coherence on aarch64
/// (`wasmtime-internal-jit-icache-coherence`, `src/libc/membarrier.rs`)
/// makes code it publishes visible to every core:
/// `PRIVATE_EXPEDITED_SYNC_CORE`, registering for it first where the kernel
/// asks (`REGISTER_…`). Its `GLOBAL` is for a kernel without the core
/// serializing command, which arm64 has had since Linux 4.16, older than
/// any kernel CYFR runs on; it is refused.
#[cfg(target_arch = "aarch64")]
fn architecture_own() -> Vec<Allowed> {
    const PRIVATE_EXPEDITED_SYNC_CORE: u64 = 32;
    const REGISTER_PRIVATE_EXPEDITED_SYNC_CORE: u64 = 64;
    vec![
        always("epoll_pwait", libc::SYS_epoll_pwait),
        Allowed {
            name: "membarrier",
            nr: libc::SYS_membarrier,
            rules: [
                PRIVATE_EXPEDITED_SYNC_CORE,
                REGISTER_PRIVATE_EXPEDITED_SYNC_CORE,
            ]
            .iter()
            .map(|command| vec![eq(0, *command), eq(1, 0)])
            .collect(),
        },
    ]
}

/// What one of the runner's libc imports asks the kernel once the filter is
/// installed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reach {
    /// No system call: a pure function, data, or the loader's own.
    None,
    /// These calls, each on the list.
    Calls(&'static [&'static str]),
    /// Calls a running runner never makes through it after the install;
    /// why.
    Unreached(&'static str),
}

#[cfg(target_arch = "x86_64")]
const EPOLL_WAIT: &[&str] = &["epoll_wait"];
#[cfg(target_arch = "aarch64")]
const EPOLL_WAIT: &[&str] = &["epoll_pwait"];

/// `syscall()`'s first arguments in the binary: std's futex, its thread ids,
/// its `getrandom` and `statx` where the weak symbol is null; and on aarch64
/// Wasmtime's `membarrier`. seccompiler's own `seccomp` comes before the list
/// is in force.
#[cfg(target_arch = "x86_64")]
const RAW_CALLS: &[&str] = &["futex", "gettid", "getrandom", "statx"];
#[cfg(target_arch = "aarch64")]
const RAW_CALLS: &[&str] = &["futex", "gettid", "getrandom", "statx", "membarrier"];

const SOCKETS: &str =
    "a WASI socket's, refused before the call: the runner grants a guest no network";
const FILES: &str = "a WASI file's, which needs a preopened directory: the runner grants none";
const BACKTRACE: &str =
    "a panic's backtrace, printed only with RUST_BACKTRACE set, which no start sets";
const BEFORE: &str = "the start's, before main";
const UNWINDING: &str = "a panic's unwinding, before which the runner ends (`crate::end_on_panic`)";

/// Every libc import of the runner, on either architecture, with what it
/// asks the kernel after the install. `tests/runner/libc_imports.rs` reads the
/// built binary's imports and fails on one not accounted for here. The
/// binary's own call sites (rustix's and std's raw calls) are not imports.
pub const LIBC_IMPORTS: &[(&str, Reach)] = &[
    ("_ITM_deregisterTMCloneTable", Reach::None),
    ("_ITM_registerTMCloneTable", Reach::None),
    ("__gmon_start__", Reach::None),
    ("__tls_get_addr", Reach::None),
    ("__environ", Reach::None),
    ("environ", Reach::None),
    ("__libc_start_main", Reach::Unreached(BEFORE)),
    // Wasmtime registers each compiled module's unwind tables with libgcc;
    // libunwind's three are null under libgcc. None makes a call of its own.
    ("__register_frame", Reach::None),
    ("__deregister_frame", Reach::None),
    ("__unw_add_dynamic_eh_frame_section", Reach::None),
    ("__unw_add_dynamic_fde", Reach::None),
    ("__unw_remove_dynamic_eh_frame_section", Reach::None),
    // The unwinder: a backtrace's walk, and nothing ever unwinds.
    ("_Unwind_RaiseException", Reach::Unreached(UNWINDING)),
    ("_Unwind_DeleteException", Reach::Unreached(UNWINDING)),
    ("_Unwind_Backtrace", Reach::None),
    ("_Unwind_FindEnclosingFunction", Reach::None),
    ("_Unwind_GetCFA", Reach::None),
    ("_Unwind_GetDataRelBase", Reach::None),
    ("_Unwind_GetIP", Reach::None),
    ("_Unwind_GetIPInfo", Reach::None),
    ("_Unwind_GetLanguageSpecificData", Reach::None),
    ("_Unwind_GetRegionStart", Reach::None),
    ("_Unwind_GetTextRelBase", Reach::None),
    ("_Unwind_Resume", Reach::None),
    ("_Unwind_SetGR", Reach::None),
    ("_Unwind_SetIP", Reach::None),
    ("__cxa_finalize", Reach::None),
    ("__cxa_thread_atexit_impl", Reach::None),
    ("__errno_location", Reach::None),
    ("__xpg_strerror_r", Reach::None),
    ("bcmp", Reach::None),
    ("memcmp", Reach::None),
    ("memcpy", Reach::None),
    ("memmove", Reach::None),
    ("memset", Reach::None),
    ("strlen", Reach::None),
    ("pow", Reach::None),
    ("sigemptyset", Reach::None),
    ("getenv", Reach::None),
    ("getauxval", Reach::None),
    ("gnu_get_libc_version", Reach::None),
    ("gai_strerror", Reach::None),
    ("freeaddrinfo", Reach::None),
    ("pthread_attr_destroy", Reach::None),
    ("pthread_attr_getguardsize", Reach::None),
    ("pthread_attr_getstack", Reach::None),
    ("pthread_attr_init", Reach::None),
    ("pthread_attr_setstacksize", Reach::None),
    ("pthread_key_create", Reach::None),
    ("pthread_key_delete", Reach::None),
    ("pthread_self", Reach::None),
    ("pthread_setspecific", Reach::None),
    // The heap: glibc's malloc maps, protects, advises, remaps and gives
    // back, and reads `/sys/devices/system/cpu/online` read-only for its
    // first extra arena.
    (
        "malloc",
        Reach::Calls(&[
            "brk", "mmap", "mprotect", "munmap", "madvise", "mremap", "futex", "openat", "read",
            "close",
        ]),
    ),
    (
        "calloc",
        Reach::Calls(&["brk", "mmap", "mprotect", "munmap", "madvise", "futex"]),
    ),
    (
        "realloc",
        Reach::Calls(&[
            "brk", "mmap", "mprotect", "munmap", "madvise", "mremap", "futex",
        ]),
    ),
    (
        "posix_memalign",
        Reach::Calls(&["brk", "mmap", "mprotect", "munmap", "madvise", "futex"]),
    ),
    ("free", Reach::Calls(&["munmap", "madvise", "futex"])),
    ("mmap64", Reach::Calls(&["mmap"])),
    ("mprotect", Reach::Calls(&["mprotect"])),
    ("munmap", Reach::Calls(&["munmap"])),
    // `sysconf(_SC_PAGESIZE)` makes no call; `_SC_NPROCESSORS_ONLN` reads
    // the online processors where `sched_getaffinity` fails.
    (
        "sysconf",
        Reach::Calls(&["openat", "read", "close", "sched_getaffinity"]),
    ),
    // Threads.
    (
        "pthread_create",
        Reach::Calls(&[
            "mmap",
            "mprotect",
            "madvise",
            "clone3",
            "clone",
            "rt_sigprocmask",
            "set_robust_list",
            "rseq",
        ]),
    ),
    (
        "pthread_join",
        Reach::Calls(&["futex", "munmap", "madvise"]),
    ),
    ("pthread_detach", Reach::Calls(&["munmap", "madvise"])),
    ("pthread_getattr_np", Reach::Calls(&["sched_getaffinity"])),
    ("pthread_setname_np", Reach::Calls(&["prctl"])),
    ("dlsym", Reach::Calls(&["futex"])),
    ("sched_getaffinity", Reach::Calls(&["sched_getaffinity"])),
    ("sched_yield", Reach::Calls(&["sched_yield"])),
    ("getpid", Reach::Calls(&["getpid"])),
    ("gettid", Reach::Calls(&["gettid"])),
    ("syscall", Reach::Calls(RAW_CALLS)),
    // Signals and the abort path.
    ("sigaction", Reach::Calls(&["rt_sigaction"])),
    ("sigaltstack", Reach::Calls(&["sigaltstack"])),
    (
        "abort",
        Reach::Calls(&[
            "rt_sigprocmask",
            "gettid",
            "getpid",
            "tgkill",
            "rt_sigaction",
            "exit_group",
        ]),
    ),
    ("signal", Reach::Unreached(BEFORE)),
    // Time and randomness.
    ("clock_gettime", Reach::Calls(&["clock_gettime"])),
    (
        "clock_nanosleep",
        Reach::Calls(&["clock_nanosleep", "restart_syscall"]),
    ),
    ("getrandom", Reach::Calls(&["getrandom", "mmap"])),
    // The channels and the runtime's descriptors.
    ("recv", Reach::Calls(&["recvfrom"])),
    ("send", Reach::Calls(&["sendto"])),
    ("shutdown", Reach::Calls(&["shutdown"])),
    ("ioctl", Reach::Calls(&["ioctl"])),
    ("epoll_create1", Reach::Calls(&["epoll_create1"])),
    ("epoll_ctl", Reach::Calls(&["epoll_ctl"])),
    ("epoll_wait", Reach::Calls(EPOLL_WAIT)),
    ("eventfd", Reach::Calls(&["eventfd2"])),
    ("fcntl", Reach::Calls(&["fcntl"])),
    ("close", Reach::Calls(&["close"])),
    ("read", Reach::Calls(&["read"])),
    ("write", Reach::Calls(&["write"])),
    ("writev", Reach::Calls(&["writev"])),
    ("lseek64", Reach::Calls(&["lseek"])),
    ("open64", Reach::Calls(&["openat"])),
    ("statx", Reach::Calls(&["statx"])),
    // The rest.
    (
        "prctl",
        Reach::Unreached("seccompiler's no_new_privs, made before the list is in force"),
    ),
    (
        "open",
        Reach::Unreached(
            "the getrandom crate's file fallback, only where getrandom is missing or refused",
        ),
    ),
    (
        "stat64",
        Reach::Unreached("std's fallback where statx fails, which it does not"),
    ),
    (
        "lstat64",
        Reach::Unreached("std's fallback where statx fails, which it does not"),
    ),
    (
        "fstat64",
        Reach::Unreached("std's fallback where statx fails, which it does not"),
    ),
    ("dup", Reach::Unreached(BEFORE)),
    (
        "poll",
        Reach::Unreached(
            "the start's, and std's and the getrandom crate's random fallbacks, never taken",
        ),
    ),
    (
        "socket",
        Reach::Unreached(
            "the relay's socket, connected before the install; and a WASI socket's, refused before the call",
        ),
    ),
    (
        "connect",
        Reach::Unreached(
            "the relay's socket, connected before the install; and a WASI socket's, refused before the call",
        ),
    ),
    ("accept4", Reach::Unreached(SOCKETS)),
    ("bind", Reach::Unreached(SOCKETS)),
    ("listen", Reach::Unreached(SOCKETS)),
    ("getpeername", Reach::Unreached(SOCKETS)),
    ("getsockname", Reach::Unreached(SOCKETS)),
    ("getsockopt", Reach::Unreached(SOCKETS)),
    ("setsockopt", Reach::Unreached(SOCKETS)),
    ("recvfrom", Reach::Unreached(SOCKETS)),
    ("sendto", Reach::Unreached(SOCKETS)),
    (
        "getaddrinfo",
        Reach::Unreached("WASI name lookup's, refused before the call: the runner grants none"),
    ),
    (
        "__res_init",
        Reach::Unreached("WASI name lookup's, refused before the call: the runner grants none"),
    ),
    ("fdatasync", Reach::Unreached(FILES)),
    ("fsync", Reach::Unreached(FILES)),
    ("ftruncate64", Reach::Unreached(FILES)),
    ("futimens", Reach::Unreached(FILES)),
    ("pread64", Reach::Unreached(FILES)),
    ("pwrite64", Reach::Unreached(FILES)),
    ("getcwd", Reach::Unreached(BACKTRACE)),
    ("readlink", Reach::Unreached(BACKTRACE)),
    ("realpath", Reach::Unreached(BACKTRACE)),
    ("dl_iterate_phdr", Reach::Unreached(BACKTRACE)),
    // std's stack-overflow bookkeeping pauses a starting or ending thread
    // while another is inside its fault handler: a crash already, which
    // then ends by SIGSYS.
    (
        "pause",
        Reach::Unreached("std's fault handler's, during a crash"),
    ),
];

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
    let op = match cond.op {
        Cmp::Eq => Op::Eq,
        Cmp::MaskedEq(mask) => Op::MaskedEq(mask),
    };
    SeccompCondition::new(cond.arg, Len::Dword, op, cond.value)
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
