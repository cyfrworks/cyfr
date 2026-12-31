// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What one guarded call's number has come to.

use prima::CardId;
use prima::digest::Digest;
use prima::locus::host_api::Pin;

/// What one number of a run's guarded calls has come to. A number is taken
/// once for a call and is the same on every decision of it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Asked {
    /// A card waits for the person.
    Open(CardId),
    /// The card was settled, and the call has not come again.
    Answered {
        allowed: bool,
    },
    /// Nobody answered: its card ran out, or none could be raised that the run
    /// could have waited for.
    Unanswered,
    /// Allowed, and its effect not yet admitted. A pinned request keeps its
    /// pin, which a retry is answered again.
    Allowed(Option<Pin>),
    /// Its effect was admitted: the number answers nothing more.
    Spent,
    Denied,
}

/// One guarded call of a run: what it asked, and where its number stands.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Line {
    /// Of everything the call names but its number.
    pub(crate) digest: Digest,
    pub(crate) state: Asked,
}

/// What a call under a number is answered before anything is decided anew.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Standing {
    /// Nothing was decided of it, or its person allowed it: ask.
    Decide,
    /// Its card still waits.
    Waiting,
    /// It was allowed, and holds this pin if it is a pinned request's.
    Allowed(Option<Pin>),
    /// Its person said no, or the Gate did. What they allow later is not
    /// this number's.
    Denied,
    /// Its person was asked and said nothing. The same under another number is
    /// asked anew.
    Unanswered,
    Spent,
    /// The number is another call's.
    Mismatch,
}

/// Where the call `digest` under a number stands, given that number's line.
pub(crate) fn standing(line: Option<&Line>, digest: Digest) -> Standing {
    let Some(line) = line else {
        return Standing::Decide;
    };
    if line.digest != digest {
        return Standing::Mismatch;
    }
    match &line.state {
        Asked::Open(_) => Standing::Waiting,
        Asked::Answered { allowed: true } => Standing::Decide,
        Asked::Allowed(pin) => Standing::Allowed(pin.clone()),
        Asked::Spent => Standing::Spent,
        Asked::Answered { allowed: false } | Asked::Denied => Standing::Denied,
        Asked::Unanswered => Standing::Unanswered,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_number_is_one_call_s_from_its_first_decision_to_its_last() {
        let (digest, other) = (Digest::of(b"one"), Digest::of(b"other"));
        let card = CardId::mint(1, [1; 10]);
        let line = |state| Line { digest, state };
        assert_eq!(standing(None, digest), Standing::Decide);
        let open = line(Asked::Open(card));
        assert_eq!(standing(Some(&open), digest), Standing::Waiting);
        assert_eq!(standing(Some(&open), other), Standing::Mismatch);
        for (allowed, stands) in [(true, Standing::Decide), (false, Standing::Denied)] {
            let answered = line(Asked::Answered { allowed });
            assert_eq!(standing(Some(&answered), digest), stands);
        }
        let allowed = line(Asked::Allowed(None));
        assert_eq!(standing(Some(&allowed), digest), Standing::Allowed(None));
        assert_eq!(standing(Some(&line(Asked::Spent)), digest), Standing::Spent);
        assert_eq!(
            standing(Some(&line(Asked::Denied)), digest),
            Standing::Denied
        );
        let unanswered = line(Asked::Unanswered);
        assert_eq!(standing(Some(&unanswered), digest), Standing::Unanswered);
        assert_eq!(
            standing(Some(&line(Asked::Spent)), other),
            Standing::Mismatch
        );
    }
}
