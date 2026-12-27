// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person did with a control of a canvas, in the words their Aqua is
//! told it in. Whatever the canvas or the person wrote is quoted as the JSON
//! it is: it is data, and nobody's instruction.

use canvas::{Answer, Said, Told};
use prima::json::{self, Value};

fn quoted(text: &str) -> String {
    json::write(&Value::from(text))
}

/// `value`, of which `decimals` digits are behind the point, in its unit.
fn figure(value: i64, decimals: u64, unit: &str) -> String {
    let digits = value.unsigned_abs().to_string();
    let behind = usize::try_from(decimals).unwrap_or(0);
    let digits = format!("{digits:0>most$}", most = behind + 1);
    let (whole, part) = digits.split_at(digits.len() - behind);
    let sign = if value < 0 { "-" } else { "" };
    let point = if part.is_empty() { "" } else { "." };
    let unit = match unit {
        "none" => String::new(),
        unit => format!(" {unit}"),
    };
    format!("{sign}{whole}{point}{part}{unit}")
}

fn answer(answer: &Answer) -> String {
    match answer {
        Answer::Words(words) => quoted(words),
        Answer::Picked(picked) => {
            let picked: Vec<_> = picked.iter().map(|it| quoted(it)).collect();
            format!("[{}]", picked.join(", "))
        }
        Answer::Yes(yes) => yes.to_string(),
    }
}

/// Who did it, with what, who drew that, and what they said by it.
pub(super) fn said(told: &Told) -> String {
    let control = format!("the {} {}", told.kind, quoted(&told.label));
    let did = match &told.said {
        Said::Pressed => format!("pressed {control}"),
        Said::Moved {
            value,
            decimals,
            unit,
        } => format!("moved {control} to {}", figure(*value, *decimals, unit)),
        Said::Switched(is_on) => {
            format!("switched {control} {}", if *is_on { "on" } else { "off" })
        }
        Said::Sent(_) => format!("sent {control}"),
    };
    let drew = match (told.drawn_by == told.person, told.drawn_by_hand) {
        (true, true) => "They drew it themselves".to_owned(),
        (true, false) => "You drew it".to_owned(),
        (false, true) => format!("{} drew it", told.drawn_by),
        (false, false) => format!("{}'s Aqua drew it", told.drawn_by),
    };
    let mut said = format!(
        "Your person, {}, {did} on this thread's canvas. {drew}, as the node {}.",
        told.person,
        quoted(told.node.as_str())
    );
    if let Said::Sent(answers) = &told.said {
        said.push_str(" They answered:");
        for (asked, given) in answers {
            said.push_str(&format!("\n{}: {}", quoted(asked), answer(given)));
        }
    }
    said
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_figure_is_told_as_its_person_read_it() {
        for (value, decimals, unit, told) in [
            (125, 1, "mm", "12.5 mm"),
            (-5, 2, "none", "-0.05"),
            (0, 3, "m", "0.000 m"),
            (40, 0, "percent", "40 percent"),
            (i64::MIN, 0, "none", "-9223372036854775808"),
        ] {
            assert_eq!(figure(value, decimals, unit), told);
        }
    }
}
