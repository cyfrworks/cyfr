// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A card of Sanctum's as a chat is shown it.
//!
//! Sanctum words it, says which verdicts may be given from this very chat
//! and where its person gives any other, and leaves out what the chat is not
//! to be told. Nothing of that is decided here.

use prima::chat::{Button, CardFact, ChatVerdict, Outbound, Platform, Press};
use prima::{CardId, StandingId};
use serde::Deserialize;

/// One item of `system.cards`, as Sanctum words it for this chat.
#[derive(Deserialize)]
pub(super) struct Card {
    pub(super) card: CardId,
    revision: u64,
    state: String,
    title: String,
    sentence: Option<String>,
    facts: Vec<Fact>,
    verdicts: Vec<String>,
    link: Option<String>,
}

#[derive(Deserialize)]
struct Fact {
    label: String,
    value: String,
    untrusted: bool,
}

const fn label(verdict: ChatVerdict) -> &'static str {
    match verdict {
        ChatVerdict::Deny => "Deny",
        ChatVerdict::Cancel => "Cancel",
        ChatVerdict::AllowOnce => "Allow once",
    }
}

/// What a chat is told once a card was answered from it.
pub(super) const fn done(verdict: ChatVerdict) -> &'static str {
    match verdict {
        ChatVerdict::Deny => "Denied.",
        ChatVerdict::Cancel => "Cancelled.",
        ChatVerdict::AllowOnce => "Allowed once.",
    }
}

impl Card {
    /// Whether it waits for its person, and the chat has any say in it. One
    /// it has none in, a restore's list above all, is for the home's own
    /// page alone and is not spoken of.
    pub(super) fn is_for_a_chat(&self) -> bool {
        self.state == "open" && !self.verdicts.is_empty()
    }

    /// It as `chat` of `channel`, which is on `platform`, is shown it, with a
    /// button for each verdict that may be given from there.
    pub(super) fn shown(&self, platform: Platform, channel: StandingId, chat: String) -> Outbound {
        let may = |verdict: &ChatVerdict| self.verdicts.iter().any(|it| it == verdict.word());
        let buttons: Vec<_> = ChatVerdict::ALL
            .into_iter()
            .filter(may)
            .map(|verdict| Button {
                label: label(verdict),
                press: Press {
                    channel,
                    card: self.card,
                    revision: self.revision,
                    verdict,
                },
            })
            .collect();
        let allows = |it: &Button| it.press.verdict == ChatVerdict::AllowOnce;
        let below = (buttons.iter().any(allows), self.link.as_deref());
        let facts = self.facts.iter().map(|fact| CardFact {
            label: &fact.label,
            value: &fact.value,
            untrusted: fact.untrusted,
        });
        let facts: Vec<_> = facts.collect();
        let text = platform.card((&self.title, self.sentence.as_deref()), &facts, below);
        Outbound {
            chat,
            link: text.link.map(str::to_owned),
            body: text.body,
            buttons,
        }
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use super::*;

    const CARD: &str = "card_01a09fee-045b-770b-b745-a62792bb8798";

    fn card(verdicts: &[&str], link: Option<&str>) -> Card {
        let card = serde_json::json!({
            "card": CARD, "revision": 3, "kind": "line", "state": "open",
            "title": "Send a request", "sentence": "It goes\nout.",
            "facts": [
                { "label": "Asked by", "value": "r:local.http:2.0.4", "untrusted": false },
                { "label": "Address", "value": "x.example\nCredential: none", "untrusted": true },
                { "label": "Body", "value": "y".repeat(512), "untrusted": true },
            ],
            "verdicts": verdicts, "link": link,
        });
        serde_json::from_value(card).unwrap()
    }

    fn channel() -> StandingId {
        StandingId::mint(1, [1; 10])
    }

    fn buttons(out: &Outbound) -> Vec<(&str, ChatVerdict)> {
        let each = out.buttons.iter();
        each.map(|it| {
            // Which card it is, as it was shown, and where.
            let (at, revision) = (it.press.channel, it.press.revision);
            assert_eq!((at, revision), (channel(), 3));
            assert_eq!(it.press.card.to_string(), CARD);
            (it.label, it.press.verdict)
        })
        .collect()
    }

    #[test]
    fn a_card_is_shown_with_what_may_be_answered_there() {
        let link = "https://home.example/#card";
        let shown =
            card(&["deny"], Some(link)).shown(Platform::Telegram, channel(), "77".to_owned());
        let long = "y".repeat(512);
        assert_eq!(
            shown.body,
            format!(
                "Send a request\nIt goes out.\nAsked by: r:local.http:2.0.4\n\
                 Address (not checked): x.example Credential: none\n\
                 Body (not checked): {long}\nTo allow this, open CYFR."
            )
        );
        assert_eq!((&*shown.chat, shown.link.as_deref()), ("77", Some(link)));
        assert_eq!(buttons(&shown), [("Deny", ChatVerdict::Deny)]);

        let shown = card(&["deny", "allow_once"], Some(link)).shown(
            Platform::Telegram,
            channel(),
            "77".to_owned(),
        );
        assert!(
            shown
                .body
                .ends_with("\nThere is more you can answer in CYFR.")
        );
        assert_eq!(
            buttons(&shown),
            [
                ("Deny", ChatVerdict::Deny),
                ("Allow once", ChatVerdict::AllowOnce)
            ]
        );
        let shown = card(&["cancel"], None).shown(Platform::Telegram, channel(), "77".to_owned());
        assert_eq!(buttons(&shown), [("Cancel", ChatVerdict::Cancel)]);
        assert_eq!(shown.link, None);
    }

    /// What is asked goes before what stands below it: where one message has no
    /// room for both, the chat has all that was asked, whatever it may answer
    /// and wherever its person is signed in.
    #[test]
    fn what_stands_below_a_card_never_takes_it_another_message() {
        let link = "https://home.example/#card";
        let (platform, room) = (Platform::Telegram, Platform::Telegram.card_room());
        let of = |letters: usize, verdicts: &[&str], link| {
            let mut card = card(verdicts, link);
            card.facts[2].value = "y".repeat(letters);
            card.shown(platform, channel(), String::new())
        };
        let without = |out: &Outbound| out.body.lines().take(5).collect::<Vec<_>>().join("\n");
        let beside = without(&of(0, &["deny"], None)).len();
        let most = room - beside;
        for verdicts in [&["deny"][..], &["deny", "allow_once"]] {
            for link in [None, Some(link)] {
                for letters in (most - 120)..=most {
                    let out = of(letters, verdicts, link);
                    assert!(platform.shows_whole(&out.body, out.link.as_deref()));
                    assert_eq!(without(&out).len(), beside + letters);
                }
                let least = of(most - 120, verdicts, link);
                assert_eq!(least.link.as_deref(), link);
                assert_eq!(of(most, verdicts, link).link, None);
            }
        }
        // A chat that may not allow it is told where to before it is led there.
        let out = of(most - 27, &["deny"], Some(link));
        assert!(out.body.ends_with("\nTo allow this, open CYFR."));
        assert_eq!(out.link, None);
    }

    /// Whatever Sanctum lets a chat answer has a button, and a verdict no
    /// table lets a chat give has none, if one ever came.
    #[test]
    fn every_verdict_a_chat_may_give_has_a_button_and_no_other_does() {
        let table = prima::testkit::contracts_json("authority.json");
        let of_a_chat = |it: &&serde_json::Value| it["surface"] == "channel";
        let settlements = table["settlements"].as_array().unwrap().iter();
        let given: BTreeSet<_> = settlements
            .filter(of_a_chat)
            .map(|it| it["verdict"].as_str().unwrap())
            .collect();
        assert_eq!(given, ChatVerdict::ALL.map(ChatVerdict::word).into());
        for verdict in table["verdicts"].as_array().unwrap() {
            let verdict = verdict.as_str().unwrap();
            let shown = card(&[verdict], None).shown(Platform::Telegram, channel(), String::new());
            assert_eq!(shown.buttons.len(), usize::from(given.contains(verdict)));
            assert!(shown.buttons.iter().all(|it| it.label.len() <= 20));
        }
    }

    #[test]
    fn a_card_a_chat_has_no_say_in_is_not_spoken_of() {
        assert!(card(&["deny"], None).is_for_a_chat());
        assert!(!card(&[], None).is_for_a_chat());
        for state in ["left", "settled", "expired", "withdrawn"] {
            let over = Card {
                state: state.to_owned(),
                ..card(&["deny"], None)
            };
            assert!(!over.is_for_a_chat(), "{state}");
        }
    }
}
