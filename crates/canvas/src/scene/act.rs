// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person did with a control: whether that is something the control
//! takes, what it writes, and what it says to whoever is told. It runs
//! nothing and settles nothing.

use prima::canvas::NodeId;
use prima::{Class, Reason, Refusal};
use serde_json::Value as Json;

use crate::ops::canvas::{
    Did, Filled, FilledValue, Form, FormFieldsItem, FormFieldsItemAsks, Kind, Unit,
};
use crate::scene::check::is_shown;
use crate::scene::digests;
use crate::scene::doc::{Doc, Node};
use crate::scene::refusals as no;

/// The most of what one person answers a form with, together.
const MAX_ANSWERS: usize = 4 * 1024;

const fn refuse(reason: &'static str, message: &'static str) -> Refusal {
    Refusal::new(Class::InvalidArgument, Reason::new(reason), message)
}

const NOT_SO: Refusal = refuse(
    "control_not_used_so",
    "A button is pressed, a slider moved, a toggle switched and a form sent.",
);
const OUT_OF_RANGE: Refusal = refuse(
    "value_out_of_range",
    "This is not a value the control goes to.",
);
const UNANSWERED: Refusal = refuse(
    "answer_missing",
    "The form needs an answer that is not there.",
);
const MISANSWERED: Refusal = refuse(
    "answer_of_another_type",
    "An answer is not of the kind its question asks for.",
);
const UNASKED: Refusal = refuse("answer_unasked", "The form asks no such thing.");
const ANSWERS_TOO_LONG: Refusal = refuse(
    "answers_too_long",
    "The answers to a form are at most 4 KiB together.",
);

/// What somebody did, in the words they had in front of them.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Said {
    Pressed,
    /// A figure of so many digits behind the point.
    Moved {
        value: i64,
        decimals: u64,
        unit: String,
    },
    Switched(bool),
    /// Each question that was answered, as it was asked.
    Sent(Vec<(String, Answer)>),
}

/// One answer to a form, as the person read it.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Answer {
    Words(String),
    Picked(Vec<String>),
    Yes(bool),
}

/// What an act comes to, once the control takes it.
#[derive(Debug)]
pub(crate) struct Effect {
    /// The property it writes, and the node that has it.
    pub(crate) writes: Option<(NodeId, String, Json)>,
    pub(crate) said: Said,
    /// Whether its person's Aqua is to hear of it, in a thread of their own.
    pub(crate) tells: bool,
    /// What the control is called, as the person read it.
    pub(crate) label: String,
}

pub(crate) fn effect(doc: &Doc, node: &Node, did: &Did) -> Result<Effect, Refusal> {
    let is = node.is().ok_or(NOT_SO)?;
    let label = |label: &Option<String>| label.clone().unwrap_or_default();
    match (&is, did) {
        (Kind::Button(button), Did::Pressed(_)) => Ok(Effect {
            writes: None,
            said: Said::Pressed,
            tells: true,
            label: label(&button.label),
        }),
        (Kind::Form(form), Did::Sent(sent)) => Ok(Effect {
            writes: None,
            said: Said::Sent(answers(form, sent)?),
            tells: true,
            label: label(&form.title.clone().or_else(|| form.send.clone())),
        }),
        (Kind::Slider(slider), Did::Moved(value)) => {
            let moved = digests::moved(doc, node);
            let own = node.props().clone();
            let held = moved.and_then(|(_, param)| param.as_object());
            let held = held.unwrap_or(&own);
            let number = |name: &str| held.get(name).and_then(Json::as_i64);
            let is_within = number("least").is_none_or(|least| least <= *value)
                && number("most").is_none_or(|most| *value <= most);
            let on_step = number("step").is_none_or(|step| {
                let from = i128::from(number("least").unwrap_or(0));
                // The end is one of its places too, wherever the last step is.
                (i128::from(*value) - from).rem_euclid(i128::from(step.max(1))) == 0
                    || number("most") == Some(*value)
            });
            if !is_within || !on_step {
                return Err(OUT_OF_RANGE);
            }
            let unit = held.get("unit").and_then(Json::as_str);
            Ok(Effect {
                writes: writes(doc, node, *value),
                said: Said::Moved {
                    value: *value,
                    decimals: number("decimals").map_or(0, i64::unsigned_abs),
                    unit: unit.map_or_else(|| word(Unit::None), str::to_owned),
                },
                tells: slider.tells == Some(true),
                label: label(&slider.label),
            })
        }
        (Kind::Toggle(toggle), Did::Switched(is_on)) => {
            let writes = match digests::moved(doc, node) {
                None => Some((node.id.clone(), "is_on".to_owned(), Json::Bool(*is_on))),
                // It makes the figure one or nothing.
                Some((_, param)) => {
                    let decimals = param.get("decimals").and_then(Json::as_u64);
                    let one = 10_i64.pow(decimals.and_then(|it| it.try_into().ok()).unwrap_or(0));
                    let value = if *is_on { one } else { 0 };
                    let number = |name: &str| param.get(name).and_then(Json::as_i64);
                    let is_within = number("least").is_none_or(|least| least <= value)
                        && number("most").is_none_or(|most| value <= most);
                    if !is_within {
                        return Err(OUT_OF_RANGE);
                    }
                    self::writes(doc, node, value)
                }
            };
            Ok(Effect {
                writes,
                said: Said::Switched(*is_on),
                tells: toggle.tells == Some(true),
                label: label(&toggle.label),
            })
        }
        _ => Err(NOT_SO),
    }
}

fn word(unit: Unit) -> String {
    let word = serde_json::to_value(unit).ok();
    let word = word.as_ref().and_then(Json::as_str);
    word.unwrap_or_default().to_owned()
}

/// Where the figure `value` of the control `node` goes: into the parameter it
/// moves, or into its own value.
fn writes(doc: &Doc, node: &Node, value: i64) -> Option<(NodeId, String, Json)> {
    let Some((model, param)) = digests::moved(doc, node) else {
        return Some((node.id.clone(), "value".to_owned(), value.into()));
    };
    let mut param = param.clone();
    let key = param.get("key")?.as_str()?.to_owned();
    param
        .as_object_mut()?
        .insert("value".to_owned(), value.into());
    Some((model.id.clone(), format!("params.{key}"), param))
}

/// Holds what was sent to what `form` asks, every field of it at once.
fn answers(form: &Form, sent: &[Filled]) -> Result<Vec<(String, Answer)>, Refusal> {
    let long = serde_json::to_string(sent).map_or(usize::MAX, |text| text.len());
    if long > MAX_ANSWERS {
        return Err(ANSWERS_TOO_LONG);
    }
    let fields = form.fields.as_deref().unwrap_or_default();
    for (nth, one) in sent.iter().enumerate() {
        let is_asked = fields.iter().any(|field| field.key == one.key);
        let is_twice = sent[..nth].iter().any(|before| before.key == one.key);
        if !is_asked || is_twice {
            return Err(UNASKED);
        }
    }
    let mut answers = Vec::new();
    for field in fields {
        let given = sent.iter().find(|one| one.key == field.key);
        let answer = given.map(|one| answer(field, &one.value)).transpose()?;
        match answer.flatten() {
            Some(answer) => answers.push((field.label.clone().unwrap_or_default(), answer)),
            None if field.needed == Some(true) => return Err(UNANSWERED),
            None => {}
        }
    }
    Ok(answers)
}

/// One answer as the person read it, or none where they gave none.
fn answer(field: &FormFieldsItem, value: &FilledValue) -> Result<Option<Answer>, Refusal> {
    use FormFieldsItemAsks as Asks;
    let asks = field.asks.ok_or(MISANSWERED)?;
    match (asks, value) {
        (Asks::Words | Asks::Figure | Asks::Date, FilledValue::Words(words)) => {
            if !is_shown(words) {
                return Err(no::TEXT);
            }
            let text = words.trim();
            if text.is_empty() {
                return Ok(None);
            }
            let reads = match asks {
                Asks::Figure => is_figure(text),
                Asks::Date => is_date(text),
                _ => true,
            };
            if reads {
                Ok(Some(Answer::Words(words.clone())))
            } else {
                Err(MISANSWERED)
            }
        }
        (Asks::One | Asks::Many, FilledValue::Picked(picked)) => {
            let choices = field.choices.as_deref().unwrap_or_default();
            let is_twice = |nth: usize| picked[..nth].contains(&picked[nth]);
            if asks == Asks::One && picked.len() > 1 || (0..picked.len()).any(is_twice) {
                return Err(MISANSWERED);
            }
            let choice = |at: &u64| usize::try_from(*at).ok().and_then(|at| choices.get(at));
            let picked: Option<Vec<String>> = picked.iter().map(|at| choice(at).cloned()).collect();
            let picked = picked.ok_or(MISANSWERED)?;
            Ok((!picked.is_empty()).then_some(Answer::Picked(picked)))
        }
        (Asks::YesOrNo, FilledValue::Yes(yes)) => Ok(Some(Answer::Yes(*yes))),
        _ => Err(MISANSWERED),
    }
}

/// `-12.50`: digits, with a sign before and a point among them at the most.
fn is_figure(text: &str) -> bool {
    let digits = |text: &str| !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit());
    let text = text.strip_prefix('-').unwrap_or(text);
    match text.split_once('.') {
        Some((whole, rest)) => digits(whole) && digits(rest),
        None => digits(text),
    }
}

/// `2026-02-28`, a day there is.
fn is_date(text: &str) -> bool {
    let parts: Vec<&str> = text.split('-').collect();
    let [year, month, day] = parts[..] else {
        return false;
    };
    let number = |text: &str, long: usize| {
        let is_one = text.len() == long && text.bytes().all(|b| b.is_ascii_digit());
        is_one.then(|| text.parse::<u32>().ok()).flatten()
    };
    let (Some(year), Some(month), Some(day)) = (number(year, 4), number(month, 2), number(day, 2))
    else {
        return false;
    };
    let is_leap = year.is_multiple_of(4) && !year.is_multiple_of(100) || year.is_multiple_of(400);
    let days = match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if is_leap => 29,
        2 => 28,
        _ => return false,
    };
    (1..=days).contains(&day)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_figure_and_a_day_are_spelled_one_way() {
        for text in ["0", "-12.50", "007", "1.0"] {
            assert!(is_figure(text), "{text}");
        }
        for text in ["", "-", "1.", ".5", "1e3", "1,5", "+1", "--1", "1.2.3"] {
            assert!(!is_figure(text), "{text}");
        }
        for text in ["2026-12-28", "2024-02-29", "2000-02-29"] {
            assert!(is_date(text), "{text}");
        }
        for text in [
            "2026-02-29",
            "1900-02-29",
            "2026-13-01",
            "2026-00-10",
            "26-01-01",
            "2026-1-1",
            "2026-04-31",
            "2026-04-00",
            "today",
        ] {
            assert!(!is_date(text), "{text}");
        }
    }
}
