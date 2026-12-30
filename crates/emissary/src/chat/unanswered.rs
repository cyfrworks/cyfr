// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Why a person's Aqua gave no answer, for a chat: in the very words Prism
//! has for each reason of `thread.yaml` (`web/prism/app/src/unanswered.ts`).

/// What a chat is told of the reason `why`, if it is one there is.
pub(super) fn says(why: &str) -> Option<&'static str> {
    Some(match why {
        "key_missing" => {
            "There is no key here for its model. Add one from the model’s provider, then ask again."
        }
        "key_refused" => {
            "The model’s provider did not take the key. Replace it with one that works, then ask again."
        }
        "model_unknown" => {
            "The model chosen for it does not exist where it was asked for. Choose another."
        }
        "not_taken" => {
            "Its model did not take what it was asked. Ask in fewer words or without a file, or choose another model."
        }
        "told_to_wait" => {
            "The model’s provider asks to wait: too much was asked of it, or a plan is used up. Ask again later."
        }
        "provider_silent" => "The model’s provider did not answer. Ask again in a few minutes.",
        "nothing_said" => {
            "Its model gave no answer that could be read. Ask again, or choose another model."
        }
        "reagent_missing" => {
            "The reagent that asks its model is not here, or is switched off. Switch it on, or choose another."
        }
        "program_missing" => {
            "There is no program here that it can think with under the name chosen. Add that program, or choose another."
        }
        "program_not_ready" => {
            "The program it thinks with is not installed, or needs an update. Do that at its terminal, then ask again."
        }
        "program_signed_out" => {
            "The program it thinks with is not signed in. Sign in at its terminal, then ask again."
        }
        "program_failed" => {
            "The program it thinks with could not go on. Ask again. If that does not help, see how it stands under Programs."
        }
        "program_unsure" => {
            "It is not known whether the program it thinks with was asked this. Ask again if you like."
        }
        "nobody_allowed" => {
            "It needed your leave, and you were not there to give it. Ask again, and answer the card that comes."
        }
        "run_stopped" => "The run that asked its model was stopped. Ask again if you like.",
        "no_room" => {
            "The disk of this CYFR is nearly full. Delete files that are not needed, then ask again."
        }
        "nothing_runs" => {
            "This CYFR cannot run anything just now. Ask again in a few minutes. If that does not help, tell whoever looks after it."
        }
        "spent" => "It took as many steps as one answer may. Ask it to go on from here.",
        "too_long" => "It took longer than one answer may. Ask it to go on, or for less at once.",
        "fault" => {
            "Something went wrong in this CYFR. Ask again. If that does not help, tell whoever looks after it."
        }
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A chat and a screen say the same, of every reason there is.
    #[test]
    fn every_reason_is_said_as_prism_says_it() {
        let catalog = include_str!("../../../../contracts/catalog/thread.yaml");
        let prism = include_str!("../../../../web/prism/app/src/unanswered.ts");
        let reasons = catalog.split("\n  Unanswered:\n").nth(1).unwrap();
        let reasons = reasons.lines().take_while(|line| line.starts_with("    "));
        let reasons: Vec<_> = reasons
            .filter_map(|line| line.trim().strip_prefix("- "))
            .collect();
        assert!(reasons.len() > 15, "{reasons:?}");
        for why in reasons {
            let says = says(why).unwrap_or_else(|| panic!("{why} is said nowhere"));
            let there = format!("  {why}: {{ says: \"{says}\"");
            assert!(prism.contains(&there), "{why}: {says}");
        }
    }
}
