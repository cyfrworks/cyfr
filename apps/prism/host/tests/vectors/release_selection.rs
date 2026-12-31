// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `contracts/vectors/release_manifest.json`, `selection`: the release the
//! app takes for the newest is the one `cyfr update` takes.

use prima::testkit::{cases, own_vectors, text};
use prism_host::update::{Listing, NotWhole};

#[test]
fn the_newest_release_is_the_one_that_cyfr_takes() {
    for case in own_vectors("release_manifest").cases("selection") {
        let name = text(&case["name"]);
        let mut pages = cases(&case["pages"]).iter();
        let mut listing = Listing::default();
        let mut read = Ok(());
        while read.is_ok() && listing.next().is_some() {
            // Behind the last that is given there is an empty one.
            let page = pages.next().map_or("[]".to_owned(), ToString::to_string);
            read = listing.add(page.as_bytes());
        }
        if case.get("incomplete").is_some() {
            assert_eq!(read, Err(NotWhole), "{name}");
        } else {
            let picked = listing.newest().map(|version| version.to_string());
            assert_eq!(picked.as_deref(), case["picks"].as_str(), "{name}");
        }
    }
}
