// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home and the driver of a person's browser say to each other
//! over the driver's terminal session (`browser_frames.json`).
//!
//! Each message is one frame of bytes, which `frame` cuts out of whatever
//! the session's output is. `message` is what a frame says, and `flight`
//! holds what is under way: the requests and their answers, the calls a
//! page makes, and the one connection to the browser's own screen.
//!
//! The browser runs as its driver does and can write as it does, so what
//! comes is taken as the program's word: a frame that is no message of the
//! driver's is passed over, and what is kept of any is bounded here.

pub(crate) mod flight;
pub(crate) mod frame;
pub(crate) mod message;
pub(crate) mod person;
pub(crate) mod put;
#[cfg(test)]
mod tests;

/// The version a driver's hello names.
pub(crate) const VERSION: u64 = 1;
/// The most bytes of a body the driver sends,
pub(crate) const MAX_TO_HOST: usize = 131_072;
/// and of one the home does.
pub(crate) const MAX_TO_DRIVER: usize = 8_388_608;
/// The most bytes of an answer, its chunks put together.
pub(crate) const MAX_RESPONSE: usize = 16_777_216;
/// The most values of a body the driver sends, and of an answer.
const MAX_VALUES: usize = 1 << 18;
/// How long the driver may take to end once it is told to: it says its
/// windows' tabs a last time, and its Chrome writes what it holds, a
/// sign-in just made among it.
pub(crate) const END_MS: u64 = 8_000;
/// The host of the address a page the home put into a window has. No name
/// server knows it.
pub(crate) const PAGE_HOST: &str = "cyfr.invalid";

/// The most bytes of the screen in one message, either way,
pub(crate) const SCREEN_PART_BYTES: usize = 16_384;
/// and the most such messages on their way each way.
pub(crate) const SCREEN_IN_FLIGHT: u64 = 4;

/// The most bytes and files of one put,
pub(crate) const PUT_MAX_BYTES: usize = 33_554_432;
pub(crate) const PUT_MAX_FILES: usize = 1_024;
/// and the most of its bytes in one part.
pub(crate) const PUT_PART_BYTES: usize = 1_048_576;

/// The most bytes of the body of a call a page makes.
pub(crate) const CALL_MAX_BODY: usize = 65_536;
