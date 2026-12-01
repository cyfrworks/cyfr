// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A reagent that embeds two libraries, indicators and stats, and calls
//! each through its typed interface: the build composes them into this
//! reagent's one file.

wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

use exports::test::embedder::api::Guest;
use test::indicators::api as indicators;
use test::stats::api as stats;

struct Reagent;

impl Guest for Reagent {
    fn ema(series: Vec<f64>, period: u32) -> Vec<f64> {
        indicators::ema(&series, period)
    }

    fn mean(series: Vec<f64>) -> f64 {
        stats::mean(&series)
    }

    fn fill(indicators_pages: u32, stats_pages: u32, embedder_pages: u32) -> Vec<u32> {
        let indicators_size = indicators::grow(indicators_pages);
        let stats_size = stats::grow(stats_pages);
        for _ in 0..embedder_pages {
            if core::arch::wasm32::memory_grow(0, 1) == usize::MAX {
                break;
            }
        }
        vec![
            indicators_size,
            stats_size,
            core::arch::wasm32::memory_size(0) as u32,
        ]
    }
}

export!(Reagent);
