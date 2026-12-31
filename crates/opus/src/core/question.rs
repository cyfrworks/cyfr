// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a reagent asks its person leave for: what one request is, and how
//! often a tree of runs may ask.

use prima::digest::Digest;

/// How often a tree may ask in one window, and how long that is: a guard
/// against a reagent that floods its person, and no authority.
pub(crate) const ASKS: u64 = 60;
pub(crate) const ASK_WINDOW_MS: u64 = 60_000;

/// What one request is known by: its action, its summary and its operation,
/// each behind its own length, so that no two requests are one.
pub(crate) fn digest(action: &str, summary: &str, operation: &str) -> Digest {
    let mut said = Vec::with_capacity(action.len() + summary.len() + operation.len() + 12);
    for part in [action, summary, operation] {
        // A call's whole body is far shorter than four gigabytes.
        let length = u32::try_from(part.len()).unwrap_or(u32::MAX);
        said.extend(length.to_be_bytes());
        said.extend(part.as_bytes());
    }
    Digest::of(&said)
}

/// The window of a tree's asks: when it began, and how many were made in it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Window {
    pub(crate) began: u64,
    pub(crate) taken: u64,
}

/// The window once one more is asked at `now`, or for how many milliseconds
/// nothing more is.
pub(crate) fn paced(window: Option<Window>, now: u64) -> Result<Window, u64> {
    let open = window.filter(|window| now.saturating_sub(window.began) < ASK_WINDOW_MS);
    let Some(window) = open else {
        return Ok(Window {
            began: now,
            taken: 1,
        });
    };
    if window.taken < ASKS {
        return Ok(Window {
            taken: window.taken + 1,
            ..window
        });
    }
    // In whole seconds, and never none.
    let left = (window.began + ASK_WINDOW_MS).saturating_sub(now);
    Err(left.div_ceil(1_000).max(1) * 1_000)
}

#[cfg(test)]
mod tests {
    use prima::testkit::{text, vectors};

    use super::*;

    #[test]
    fn a_request_is_its_action_its_summary_and_its_operation() {
        let cases = vectors("host_api").section("question_cases");
        let digests = cases["request_digests"].as_array().unwrap();
        assert_eq!(digests.len(), 3);
        for case in digests {
            let [action, summary, operation, expected] =
                ["action", "summary", "operation", "digest"].map(|name| text(&case[name]));
            let digest = digest(action, summary, operation).to_string();
            assert_eq!(digest.rsplit(':').next(), Some(expected));
        }
        // Where one part ends is part of what is asked.
        assert_ne!(digest("ab", "c", "d"), digest("a", "bc", "d"));
    }

    #[test]
    fn a_tree_asks_so_often_and_is_told_when_it_may_again() {
        let mut window = None;
        for asked in 1..=ASKS {
            window = Some(paced(window, 5_000).unwrap());
            assert_eq!(window.unwrap().taken, asked);
        }
        assert_eq!(paced(window, 5_000), Err(60_000));
        assert_eq!(paced(window, 63_100), Err(2_000));
        assert_eq!(paced(window, 64_999), Err(1_000));
        let again = paced(window, 65_000);
        assert_eq!(
            again,
            Ok(Window {
                began: 65_000,
                taken: 1
            })
        );
    }
}
