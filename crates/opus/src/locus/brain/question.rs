// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program asks its person while it works, and what a reply to it
//! may say.
//!
//! The words and the options are the program's own, in its order. A reply
//! authorises no call of the home's own tools: the Gate decides each of those.

use super::MAX_OPTIONS;
use super::value::{Detail, Id, Text};
use crate::locus::members::{Made, Record, Taken, records, unsaid, words};

words! {
    /// What a run of a program's own tool does, as its driver reads the
    /// tool.
    ToolKind {
        Read = "read",
        Edit = "edit",
        Run = "run",
        Search = "search",
        /// A read from the web.
        Fetch = "fetch",
        /// A tool the driver does not know.
        Other = "other",
    }

    /// What a question is.
    QuestionKind {
        Permission = "permission",
        Choice = "choice",
        Form = "form",
    }

    /// What an option is, as the program says it.
    Offered {
        AllowOnce = "allow_once",
        AllowAlways = "allow_always",
        RejectOnce = "reject_once",
        RejectAlways = "reject_always",
        Other = "other",
    }

    /// What a reply does.
    OutcomeKind {
        Chosen = "chosen",
        Declined = "declined",
    }
}

/// One question. Its driver carries it once, under an id unique in its own
/// process.
#[derive(Clone, PartialEq)]
pub(crate) struct Question {
    pub(crate) id: Id,
    /// Whether the program documents a way to decline it beside its options.
    pub(crate) decline: bool,
    pub(crate) asks: Asks,
}

#[derive(Clone, PartialEq)]
pub(crate) enum Asks {
    /// Leave to run a tool of the program's own.
    Permission {
        text: Text,
        options: Vec<Choice>,
        /// The tool, where the program names it.
        about: Option<About>,
    },
    Choice {
        text: Text,
        options: Vec<Choice>,
    },
    /// Something the program would have its person fill in. Nobody does, so
    /// its driver says nothing of what it asks for.
    Form {
        /// What the program says above it.
        text: Option<Text>,
    },
}

records! {
    /// An option of a question.
    Choice {
        id: Id,
        label: Text,
        is: Offered,
    }

    /// The program's own tool a permission is for.
    About {
        name: String,
        kind: ToolKind,
        detail: Option<Detail>,
    }
}

/// What a reply says to a question.
#[derive(Clone, PartialEq)]
pub(crate) enum Outcome {
    /// The option of this id.
    Chosen(Id),
    Declined,
}

unsaid!(Question, Asks, Outcome);

impl Question {
    /// Whether `outcome` is an answer this question takes.
    pub(crate) fn takes(&self, outcome: &Outcome) -> bool {
        match (outcome, &self.asks) {
            (Outcome::Declined, _) => self.decline,
            (
                Outcome::Chosen(id),
                Asks::Permission { options, .. } | Asks::Choice { options, .. },
            ) => options.iter().any(|option| option.id == *id),
            (Outcome::Chosen(_), Asks::Form { .. }) => false,
        }
    }
}

/// A question's options: 1 to `MAX_OPTIONS`, each id once.
fn options(members: &mut Taken) -> Option<Vec<Choice>> {
    let options: Vec<Choice> = members.take("options")?;
    let once =
        |(at, option): (usize, &Choice)| !options[..at].iter().any(|one| one.id == option.id);
    let stands = (1..=MAX_OPTIONS).contains(&options.len()) && options.iter().enumerate().all(once);
    stands.then_some(options)
}

/// Each kind takes what may stand beside it, so that what may not is left
/// over.
impl Record for Question {
    fn take(members: &mut Taken) -> Option<Self> {
        let asks = match members.take("kind")? {
            QuestionKind::Permission => Asks::Permission {
                text: members.take("text")?,
                options: options(members)?,
                about: members.take("about")?,
            },
            QuestionKind::Choice => Asks::Choice {
                text: members.take("text")?,
                options: options(members)?,
            },
            QuestionKind::Form => Asks::Form {
                text: members.take("text")?,
            },
        };
        Some(Self {
            id: members.take("question")?,
            decline: members.take("decline")?,
            asks,
        })
    }

    fn give(&self, made: Made) -> Made {
        let made = made
            .with("question", &self.id)
            .with("decline", &self.decline);
        match &self.asks {
            Asks::Permission {
                text,
                options,
                about,
            } => made
                .with("kind", &QuestionKind::Permission)
                .with("text", text)
                .with("options", options)
                .with("about", about),
            Asks::Choice { text, options } => made
                .with("kind", &QuestionKind::Choice)
                .with("text", text)
                .with("options", options),
            Asks::Form { text } => made.with("kind", &QuestionKind::Form).with("text", text),
        }
    }
}

impl Record for Outcome {
    fn take(members: &mut Taken) -> Option<Self> {
        Some(match members.take("outcome")? {
            OutcomeKind::Chosen => Self::Chosen(members.take("choice")?),
            OutcomeKind::Declined => Self::Declined,
        })
    }

    fn give(&self, made: Made) -> Made {
        match self {
            Self::Chosen(option) => made
                .with("outcome", &OutcomeKind::Chosen)
                .with("choice", option),
            Self::Declined => made.with("outcome", &OutcomeKind::Declined),
        }
    }
}
