// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program of this one's that is to be gone once this one is, however it
//! ended.

use std::io;
use std::mem::size_of_val;
use std::sync::{Mutex, PoisonError};

use windows::Win32::Foundation::HANDLE;
use windows::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
    SetInformationJobObject,
};
use windows::Win32::System::Threading::{OpenProcess, PROCESS_SET_QUOTA, PROCESS_TERMINATE};
use windows::core::Owned;

/// The job that all of them are in. Its one handle is this program's, which
/// Windows closes as the program ends, and with it whoever is in the job.
struct Job(Owned<HANDLE>);

// SAFETY: a job is any thread's, and its handle is closed by none before the
// program ends.
#[expect(unsafe_code, reason = "a handle is a pointer to Rust")]
unsafe impl Send for Job {}

static JOB: Mutex<Option<Job>> = Mutex::new(None);

#[expect(unsafe_code, reason = "Win32 is C")]
fn made() -> io::Result<Job> {
    // SAFETY: it has no name and nobody's rights but the usual.
    let job = unsafe { CreateJobObjectW(None, None) }?;
    // SAFETY: it was made here, and nobody else closes it.
    let job = unsafe { Owned::new(job) };
    let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    let bytes = u32::try_from(size_of_val(&limits)).map_err(io::Error::other)?;
    let limits = (&raw const limits).cast();
    // SAFETY: what is read is there for the call, and is as long as it says.
    unsafe { SetInformationJobObject(*job, JobObjectExtendedLimitInformation, limits, bytes) }?;
    Ok(Job(job))
}

/// Has Windows end the process `number`, which this program started and has
/// not let go of, once this one is gone.
#[expect(unsafe_code, reason = "Win32 is C")]
pub fn ends_with_this(number: u32) -> io::Result<()> {
    // SAFETY: it only asks. The number is no other's while who started the
    // process holds it.
    let process = unsafe { OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, false, number) }?;
    // SAFETY: it was opened here, and nobody else closes it.
    let process = unsafe { Owned::new(process) };
    let mut job = JOB.lock().unwrap_or_else(PoisonError::into_inner);
    let job = match &mut *job {
        Some(job) => job,
        none => none.insert(made()?),
    };
    // SAFETY: both are held for the call.
    Ok(unsafe { AssignProcessToJobObject(*job.0, *process) }?)
}
