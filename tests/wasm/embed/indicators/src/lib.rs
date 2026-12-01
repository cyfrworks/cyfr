// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A library a reagent embeds: moving averages, typed, and a hook that
//! grows its own memory.

wit_bindgen::generate!({ path: "wit", world: "library" });

use exports::test::indicators::api::Guest;

struct Library;

impl Guest for Library {
    fn ema(series: Vec<f64>, period: u32) -> Vec<f64> {
        let weight = 2.0 / (f64::from(period) + 1.0);
        let mut average = None;
        series
            .iter()
            .map(|value| {
                let next = match average {
                    None => *value,
                    Some(last) => last + weight * (value - last),
                };
                average = Some(next);
                next
            })
            .collect()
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
