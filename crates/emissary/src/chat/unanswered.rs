// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Why a person's Aqua gave no answer, for a chat: in the very words Prism
//! has for each reason of `thread.yaml` (`web/prism/app/src/unanswered.ts`).
//! Where Prism says one thing to whoever runs the CYFR and another to a
//! guest, a chat has words of its own that hold for both: it cannot tell
//! which of them reads it, nor what is shared with them.

use prima::words::quoted;

/// What a chat is told of a turn that gave no answer, for the reason `why`
/// where one is known, of `program` where it is of one that is named, and in the
/// `home`'s own words where it has some for what kept a program from answering.
/// Where nothing is at fault, as Prism has it of a missing key, it is not said
/// that the Aqua couldn’t answer.
pub(super) fn told(why: Option<&str>, program: Option<&str>, home: Option<&str>) -> String {
    let failed = "Your Aqua couldn’t answer.";
    if let Some(home) = home {
        return format!("{failed} {home} {THEN}");
    }
    let says = why.and_then(says).map(|says| {
        let program = program.map(quoted);
        says.replace(PROGRAM, program.as_deref().unwrap_or("The program"))
    });
    match says {
        None => failed.to_owned(),
        Some(says) if why.is_some_and(|why| NO_FAULT.contains(&why)) => says,
        Some(says) => format!("{failed} {says}"),
    }
}

/// What its person does about a program that failed, after the home's words.
const THEN: &str = "If asking again doesn’t help, check the program under Settings → Programs.";

/// The reasons at which nothing failed and nothing was lost.
const NO_FAULT: [&str; 2] = ["key_missing", "program_installing"];

/// Where a sentence has the name of the program.
const PROGRAM: &str = "{program}";

/// What a chat is told of the reason `why`, if it is one there is.
fn says(why: &str) -> Option<&'static str> {
    Some(match why {
        "key_missing" => {
            "Your message is kept. Your Aqua doesn’t have a key for this model. Add one in CYFR, under Settings → Your Aqua, or ask someone there to share one with you. Then ask again."
        }
        "key_elsewhere" => {
            "No key fits the address you set for this model. If someone shared a key with you, they may have stopped. Add a key for that address, or undo the change on the reagent’s page under Entries."
        }
        "key_refused" => {
            "The model’s provider didn’t accept the key. Check it in CYFR, under Settings → Credentials, or ask the person who shared it with you to check it. Then ask again."
        }
        "model_unknown" => {
            "The model doesn’t exist at the provider. Choose another under Settings → Your Aqua."
        }
        "not_taken" => {
            "The model didn’t accept the request. Ask in fewer words or without a file, or choose another model under Settings → Your Aqua."
        }
        "too_much" => {
            "Your request, with everything that was read for it, is more than the model takes at once. Ask for less at once."
        }
        "model_unsure" => {
            "It isn’t known whether the request reached the model. Look at the run under Automation before you ask again."
        }
        "told_to_wait" => {
            "The model’s provider says to wait: it was asked too much, or a plan is used up. Ask again later."
        }
        "provider_silent" => "The model’s provider didn’t answer. Ask again in a few minutes.",
        "nothing_said" => {
            "The model gave no answer that could be read. Ask again, or choose another model under Settings → Your Aqua."
        }
        "reagent_missing" => {
            "The reagent that asks the model isn’t on this CYFR. Get it under Entries, or choose another."
        }
        "reagent_off" => {
            "The reagent that asks the model is switched off. Choose a version of it under Entries, then ask again."
        }
        "reagent_unusable" => {
            "This CYFR can’t use the chosen version of the reagent that asks the model any more. Choose another version of it under Entries, then ask again."
        }
        "program_missing" => {
            "There is no program with the chosen name. Add it under Settings → Programs, or choose another under Settings → Your Aqua."
        }
        "program_not_ready" => {
            "The program isn’t installed, doesn’t start, or is too old. Install or update it under Settings → Programs, or choose a model or another program under Settings → Your Aqua until then."
        }
        "program_installing" => {
            "Your message is kept. {program} is being installed or updated. Write again once that’s done."
        }
        "program_signed_out" => {
            "The program isn’t signed in. Sign in to it under Settings → Programs, or choose a model or another program under Settings → Your Aqua."
        }
        "program_denied" => {
            "The program asked for something that can’t be allowed while it answers, and stopped. Ask another way, or choose a model or another program under Settings → Your Aqua."
        }
        "folder_full" => {
            "The program’s folder is full. Give it more room under Settings → Programs, then ask again."
        }
        "program_failed" => {
            "The program couldn’t continue. Ask again. If that doesn’t help, check it under Settings → Programs."
        }
        "program_unsure" => {
            "It isn’t known whether the request reached the program, which may have done it already. Look at what changed before you ask again."
        }
        "nobody_allowed" => {
            "A card needed your answer and didn’t get one. Ask again, and answer the card."
        }
        "said_no" => {
            "You said no to what was needed to ask the model. Ask again, and allow it this time."
        }
        "run_stopped" => "The run that asked the model was stopped. Ask again if you like.",
        "no_room" => {
            "This CYFR’s disk is nearly full. Delete files you don’t need under Files in CYFR, then ask again. If that isn’t enough, an administrator has to free space on the computer it runs on."
        }
        "nothing_runs" => {
            "This CYFR can’t run anything right now. Ask again in a few minutes. If that doesn’t help, tell an administrator."
        }
        "spent" => "This answer used all the steps one answer allows. Ask to continue.",
        "too_long" => {
            "This answer took longer than one answer allows. Ask to continue, or ask for less at once."
        }
        "fault" => {
            "Something went wrong in this CYFR. Check what changed before you ask again. If it happens again, tell an administrator."
        }
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_missing_key_is_no_failure_and_every_other_reason_is_one() {
        let key = told(Some("key_missing"), None, None);
        assert!(key.starts_with("Your message is kept. "), "{key}");
        assert!(!key.contains("couldn’t answer"), "{key}");
        let refused = told(Some("key_refused"), None, None);
        assert!(refused.starts_with("Your Aqua couldn’t answer. The model’s provider"));
        // A reason that is none of the catalog's, and none at all.
        assert_eq!(
            told(Some("no_such"), None, None),
            "Your Aqua couldn’t answer."
        );
        assert_eq!(told(None, None, None), "Your Aqua couldn’t answer.");
    }

    /// A program that is being installed is named, and nothing failed.
    #[test]
    fn who_writes_while_a_program_is_installed_is_told_when_to_write_again() {
        let is = " is being installed or updated. Write again once that’s done.";
        for (program, named) in [
            (Some("claude-code"), "“claude-code”"),
            (None, "The program"),
        ] {
            let said = told(Some("program_installing"), program, None);
            assert_eq!(said, format!("Your message is kept. {named}{is}"));
        }
        // A screen says the same after words of its own.
        let prism = include_str!("../../../../web/prism/app/src/unanswered.ts");
        assert!(prism.contains(&format!("${{named(program)}}{is}`")));
    }

    /// What kept a program from answering is said where the home knows it, and
    /// what to do about it as a screen says it.
    #[test]
    fn a_program_that_failed_is_told_of_in_the_homes_own_words() {
        let home = "The program didn't respond in time.";
        let said = told(Some("program_failed"), None, Some(home));
        assert_eq!(said, format!("Your Aqua couldn’t answer. {home} {THEN}"));
        let prism = include_str!("../../../../web/prism/app/src/unanswered.ts");
        assert!(prism.contains(&format!("${{home}} {THEN}`")));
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
        // No turn ends by either of these: the home says why something waits, a
        // chat is told that as it stands, and a screen says the same.
        let waits = ["nobody", "not_begun"];
        assert_eq!(reasons[..2], waits);
        assert_eq!(waits.map(says), [None, None]);
        let home = include_str!("../../../aqua/src/turns.rs");
        for (why, named) in waits.iter().zip(["NOBODY_YET", "NOT_BEGUN"]) {
            let begins = format!("const {named}: &str = \"");
            let says = home.split_once(&begins).unwrap().1;
            let lines = says.split_once("\";").unwrap().0.split("\\\n");
            let says: String = lines.map(str::trim_start).collect();
            let says = says.replace('\'', "’");
            let entry = format!("  {why}: {{ says: () => \"{says}\"");
            assert!(prism.contains(&entry), "{entry}");
        }
        let tells = prism.split_once("(administrator ? ").unwrap().1;
        let tell = tells.split('"').nth(3).unwrap();
        let mut own = Vec::new();
        for why in reasons.into_iter().skip(waits.len()) {
            let says = says(why).unwrap_or_else(|| panic!("{why} is said nowhere"));
            let begins = format!("  {why}: {{ says: ");
            let entry = prism.lines().find(|line| line.starts_with(&begins));
            let entry = entry.unwrap_or_else(|| panic!("{why} has no entry"));
            let said = &entry[begins.len()..];
            // A page is in CYFR, and has a button that leads to the files.
            let there = says.replace(" in CYFR, under ", " under ");
            let there = there.replace(" under Files in CYFR", "");
            // What Prism says to whoever can't mend it themselves is the chat's: it
            // doesn't know who of its people could.
            if let Some((_, guest)) = entry.split_once(", guest: `") {
                let guest = guest.replace("${toldTo(false)}", tell);
                assert!(guest.starts_with(&format!("{there}`")), "{why}: {says}");
                continue;
            }
            // One sentence for whoever reads it is the chat's too. What Prism
            // says by who reads it, or of who would have answered, is not.
            if let Some(said) = said
                .strip_prefix('"')
                .filter(|_| !said.contains(", guest: "))
            {
                assert!(said.starts_with(&format!("{there}\"")), "{why}: {says}");
                continue;
            }
            assert!(!entry.contains(says), "{why}: {says}");
            own.push((why, says));
        }
        let key = "Your message is kept. Your Aqua doesn’t have a key for this model. Add one in CYFR, under Settings → Your Aqua, or ask someone there to share one with you. Then ask again.";
        let installing = "Your message is kept. {program} is being installed or updated. Write again once that’s done.";
        assert_eq!(
            own,
            [("key_missing", key), ("program_installing", installing)]
        );
    }
}
