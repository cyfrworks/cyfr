// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Why a person's Aqua gave no answer, for a chat: in the very words Prism
//! has for each reason of `thread.yaml` (`web/prism/app/src/unanswered.ts`).
//! Where Prism says one thing to whoever runs the CYFR and another to a
//! guest, a chat has words of its own that hold for both: it cannot tell
//! which of them reads it, nor what is shared with them.

use prima::words::quoted;

/// What a chat is told of a turn that gave no answer, for the reason `why`
/// where one is known, and of `program` where it is of one that is named.
/// Where nothing is at fault, as Prism has it of a missing key, it is not said
/// that the Aqua could not answer.
pub(super) fn told(why: Option<&str>, program: Option<&str>) -> String {
    let failed = "Your Aqua could not answer.";
    let says = why.and_then(says).map(|says| {
        let program = program.map(quoted);
        says.replace(PROGRAM, program.as_deref().unwrap_or("The program it uses"))
    });
    match says {
        None => failed.to_owned(),
        Some(says) if why.is_some_and(|why| NO_FAULT.contains(&why)) => says,
        Some(says) => format!("{failed} {says}"),
    }
}

/// The reasons at which nothing failed and nothing was lost.
const NO_FAULT: [&str; 2] = ["key_missing", "program_installing"];

/// Where a sentence has the name of the program.
const PROGRAM: &str = "{program}";

/// What a chat is told of the reason `why`, if it is one there is.
fn says(why: &str) -> Option<&'static str> {
    Some(match why {
        "key_missing" => {
            "Your message is kept. Your Aqua doesn’t have a key it can use for this model. Add one in CYFR, or ask someone there with a key for this model to share it with you. One that is shared with you works once the model’s address is the one it is for. Then ask again."
        }
        "key_elsewhere" => {
            "No key fitted where this model was asked, at the address you set for it. If somebody shared a key with you, they may have ended that. Add one for that address, or undo the change on the reagent’s page under Entries."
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
        "too_much" => {
            "What it was asked, with all it has looked at, is more than its model takes at once. Ask for less at once."
        }
        "model_unsure" => {
            "It is not known whether its model was asked this: the request may have gone through. Look at the run under Automation before you ask again."
        }
        "told_to_wait" => {
            "The model’s provider asks to wait: too much was asked of it, or a plan is used up. Ask again later."
        }
        "provider_silent" => "The model’s provider did not answer. Ask again in a few minutes.",
        "nothing_said" => {
            "Its model gave no answer that could be read. Ask again, or choose another model."
        }
        "reagent_missing" => {
            "The reagent that asks its model is not here. Get it under Entries, or choose another."
        }
        "reagent_off" => {
            "The reagent that asks its model is switched off. Choose a version of it under Entries, then ask again."
        }
        "program_missing" => {
            "There is no program here that it can think with under the name chosen. Add that program, or choose another."
        }
        "program_not_ready" => {
            "The program it thinks with is not installed, does not start, or is too old to be used here. Install it or bring it up to date, or have it think with something else until then."
        }
        "program_installing" => {
            "Your message is kept. {program} is being installed or updated. Write again once that’s done."
        }
        "program_signed_out" => {
            "The program it thinks with is not signed in. Give it a key of its provider under Programs, or have it think with something else."
        }
        "program_denied" => {
            "The program it thinks with asked for something nobody can allow while it answers, and went no further. Ask for it another way, or have it think with something else."
        }
        "folder_full" => {
            "The folder of the program it thinks with is full. Give it more room under Programs, then ask again."
        }
        "program_failed" => {
            "The program it thinks with could not go on. Ask again. If that does not help, see how it stands under Programs."
        }
        "program_unsure" => {
            "It is not known whether the program it thinks with was asked this: it may have done it already. Look at what it has changed before you ask again."
        }
        "nobody_allowed" => {
            "It needed your OK and did not have it. Ask again, and answer the card that comes."
        }
        "said_no" => {
            "You said no to what it needed to ask its model. Ask again, and allow it this time."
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

    #[test]
    fn a_missing_key_is_no_failure_and_every_other_reason_is_one() {
        let key = told(Some("key_missing"), None);
        assert!(key.starts_with("Your message is kept. "), "{key}");
        assert!(!key.contains("could not answer"), "{key}");
        let refused = told(Some("key_refused"), None);
        assert!(refused.starts_with("Your Aqua could not answer. The model’s provider"));
        // A reason that is none of the catalog's, and none at all.
        assert_eq!(told(Some("no_such"), None), "Your Aqua could not answer.");
        assert_eq!(told(None, None), "Your Aqua could not answer.");
    }

    /// A program that is being installed is named, and nothing failed.
    #[test]
    fn who_writes_while_a_program_is_installed_is_told_when_to_write_again() {
        let is = " is being installed or updated. Write again once that’s done.";
        for (program, named) in [
            (Some("claude-code"), "“claude-code”"),
            (None, "The program it uses"),
        ] {
            let said = told(Some("program_installing"), program);
            assert_eq!(said, format!("Your message is kept. {named}{is}"));
        }
        // A screen says the same after words of its own.
        let prism = include_str!("../../../../web/prism/app/src/unanswered.ts");
        assert!(prism.contains(&format!("${{named(program)}}{is}`")));
    }

    /// A chat and a screen say the same, of every reason there is but those
    /// the screen says by who reads it: there a chat says neither, and what
    /// it says is its own.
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
        let mut own = Vec::new();
        for why in reasons {
            let says = says(why).unwrap_or_else(|| panic!("{why} is said nowhere"));
            let begins = format!("  {why}: {{ says: ");
            let entry = prism.lines().find(|line| line.starts_with(&begins));
            let entry = entry.unwrap_or_else(|| panic!("{why} has no entry"));
            let said = &entry[begins.len()..];
            // One sentence for whoever reads it is the chat's too. What Prism
            // says by who reads it, or of who would have answered, is not.
            if let Some(said) = said
                .strip_prefix('"')
                .filter(|_| !said.contains(", guest: "))
            {
                assert!(said.starts_with(&format!("{says}\"")), "{why}: {says}");
                continue;
            }
            assert!(!entry.contains(says), "{why}: {says}");
            own.push((why, says));
        }
        let key = "Your message is kept. Your Aqua doesn’t have a key it can use for this model. Add one in CYFR, or ask someone there with a key for this model to share it with you. One that is shared with you works once the model’s address is the one it is for. Then ask again.";
        let installing = "Your message is kept. {program} is being installed or updated. Write again once that’s done.";
        assert_eq!(
            own,
            [("key_missing", key), ("program_installing", installing)]
        );
    }
}
