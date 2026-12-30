// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a guest's document is really held in while a call carries it: the
//! run's budget counts it by its text (`cyfr_runner::budget::call_room`),
//! whatever a tree of it would take.

#![allow(unsafe_code)]

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;

use cyfr_runner::budget::call_room;
use cyfr_runner::wire::{Document, read, request_body};

/// The system's allocator, which counts what each thread has of it.
struct Counting;

thread_local! {
    /// The bytes the thread has, and the most it had.
    static HELD: Cell<(usize, usize)> = const { Cell::new((0, 0)) };
}

// SAFETY: every call goes to the system's allocator as it came.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let _ = HELD.try_with(|held| {
            let now = held.get().0 + layout.size();
            held.set((now, held.get().1.max(now)));
        });
        // SAFETY: the caller's own promise.
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, at: *mut u8, layout: Layout) {
        let _ = HELD.try_with(|held| {
            let (now, most) = held.get();
            held.set((now.saturating_sub(layout.size()), most));
        });
        // SAFETY: the caller's own promise.
        unsafe { System.dealloc(at, layout) }
    }
}

#[global_allocator]
static COUNTING: Counting = Counting;

/// What `makes` leaves held, and the most that was held as it did.
fn held<T>(makes: impl FnOnce() -> T) -> (T, usize, usize) {
    let before = HELD.get().0;
    HELD.set((before, before));
    let made = makes();
    let (after, most) = HELD.get();
    (made, after - before, most - before)
}

#[test]
fn a_calls_arguments_are_held_in_what_they_are_counted_by() {
    let numbers = |many: usize| format!(r#"{{"samples":[{}]}}"#, vec!["1"; many].join(","));
    let rows = format!(r#"{{"rows":[{}]}}"#, vec![r#"{"a":1}"#; 32_768].join(", "));
    for text in [numbers(32_768), numbers(190_000), rows] {
        let ((), _, tree) = held(|| drop(read(text.as_bytes()).expect("a document")));
        let (body, left, most) = held(|| {
            let document = Document::of(&text).expect("a document");
            request_body("tool_call", &document)
        });
        // The text the guest gave is held beside it.
        let lifted = text.len();
        let room = usize::try_from(call_room(lifted as u64, text.len() as u64)).unwrap();
        assert_eq!(left, body.len());
        assert!(lifted + most <= room, "{most} beside {lifted}, for {room}");
        assert!(tree > room, "a tree of it takes {tree}, more than {room}");
    }
}
