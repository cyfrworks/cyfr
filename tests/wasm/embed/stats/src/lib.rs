// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A library a reagent embeds: a mean, typed, and a hook that grows its
//! own memory.

wit_bindgen::generate!({ path: "wit", world: "library" });

use exports::test::stats::api::Guest;

struct Library;

impl Guest for Library {
    fn mean(series: Vec<f64>) -> f64 {
        if series.is_empty() {
            0.0
        } else {
            series.iter().sum::<f64>() / series.len() as f64
        }
    }

    fn grow(pages: u32) -> u32 {
        for _ in 0..pages {
            let previous = core::arch::wasm32::memory_grow(0, 1);
            if previous == usize::MAX {
                break;
            }
            // Every page added is written, so the run's memory holds it.
            unsafe { core::ptr::write_bytes((previous * 65_536) as *mut u8, 0xA5, 65_536) };
        }
        core::arch::wasm32::memory_size(0) as u32
    }
}

export!(Library);
