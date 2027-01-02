// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Meta posts and answers, read as far as this bridge uses it, and what
//! it is told.

use prima::chat::{BridgeError, BridgeResponse, Button, Inbound, Platform, Press, Pushed, Said};
use prima::json::{self, Value, object};

/// The most one message holds, and the most one with buttons does.
pub(crate) const MAX_MESSAGE_CHARS: usize = 4_096;
pub(crate) const MAX_CARD_CHARS: usize = Platform::WhatsApp.card_room();

/// Meta's own number for a message to someone who wrote more than 24 hours
/// ago: it takes none but those it approved before.
const WROTE_TOO_LONG_AGO: u64 = 131_047;

/// A chat is one person's with one number of the business, and is named by
/// both: whoever answers there has to say from which.
fn chat(number: &str, whom: &str) -> String {
    format!("{number}:{whom}")
}

/// The number and the person `chat` is named by. Each is of characters that
/// are one path's own.
pub(crate) fn parties(chat: &str) -> Option<(&str, &str)> {
    let (number, whom) = chat.split_once(':')?;
    let is_number = !number.is_empty() && number.bytes().all(|b| b.is_ascii_digit());
    (is_number && !whom.is_empty()).then_some((number, whom))
}

/// Everything in one delivery that is for a chat, in its order: whatever a
/// person wrote or pressed, and what became of what they were sent. A delivery
/// has as many as Meta likes, of any kind, and one nobody here knows holds
/// none of the others back.
pub(crate) fn pushed(body: &[u8]) -> Result<Vec<Pushed>, BridgeError> {
    let delivery = json::read(body).map_err(|_| BridgeError::Malformed)?;
    let of = delivery.get("object").and_then(Value::as_text);
    if of != Some("whatsapp_business_account") {
        return Err(BridgeError::Malformed);
    }
    let each = |of: &Value, name: &str| {
        let list = of.get(name).and_then(Value::as_list);
        list.map(<[Value]>::to_vec).unwrap_or_default()
    };
    let mut pushed = Vec::new();
    for entry in each(&delivery, "entry") {
        for change in each(&entry, "changes") {
            let Some(value) = change.get("value") else {
                continue;
            };
            if change.get("field").and_then(Value::as_text) != Some("messages") {
                continue;
            }
            let number = value
                .get("metadata")
                .and_then(|it| it.get("phone_number_id"));
            if let Some(number) = number.and_then(Value::as_text) {
                let said = each(value, "messages").into_iter();
                pushed.extend(said.filter_map(|it| said_to(number, &it)));
            }
            let statuses = each(value, "statuses").into_iter();
            pushed.extend(statuses.filter_map(|it| became(&it)));
        }
    }
    Ok(pushed)
}

/// What a person wrote to `number` alone, or a button of a card they pressed
/// there. None for anything else: what a group says, an edit, a picture.
fn said_to(number: &str, message: &Value) -> Option<Pushed> {
    let member = |name| message.get(name).and_then(Value::as_text);
    message.get("group_id").is_none().then_some(())?;
    // Whoever goes by a name has no number to be known by.
    let whom = member("from").or_else(|| member("from_user_id"))?;
    let said = match member("type")? {
        "text" => {
            let body = message.get("text")?.get("body")?.as_text()?;
            Said::Text((!body.is_empty()).then(|| body.to_owned())?)
        }
        "interactive" => {
            let pressed = message.get("interactive")?.get("button_reply")?;
            Said::Pressed(Press::parse(pressed.get("id")?.as_text()?)?)
        }
        _ => return None,
    };
    // In whole seconds.
    let at: u64 = member("timestamp")?.parse().ok()?;
    let message = Inbound {
        chat: chat(number, whom),
        user: whom.to_owned(),
        message: member("id")?.to_owned(),
        said,
    };
    Some(Pushed::Said(message, at.saturating_mul(1_000)))
}

/// What became of a message Meta had taken: it arrived, or it did not. Meta
/// delivers it once the person writes again, where that is why, and never for
/// any other reason. None for one that is on its way still.
fn became(status: &Value) -> Option<Pushed> {
    let id = status.get("id")?.as_text()?.to_owned();
    match status.get("status")?.as_text()? {
        "delivered" | "read" => return Some(Pushed::Arrived(id)),
        "failed" => {}
        _ => return None,
    }
    let too_long_ago = |why: &Value| {
        let code = why.get("code").and_then(Value::as_integer);
        code == Some(WROTE_TOO_LONG_AGO)
    };
    let errors = status.get("errors").and_then(Value::as_list);
    Some(if errors.unwrap_or_default().iter().any(too_long_ago) {
        Pushed::Undelivered(id)
    } else {
        Pushed::Refused(id)
    })
}

fn button(button: &Button) -> Value {
    let reply = object([
        ("id", button.press.to_string().as_str().into()),
        ("title", button.label.into()),
    ]);
    object([("type", "reply".into()), ("reply", reply)])
}

/// One message to `whom`, and the buttons below it.
pub(crate) fn message(whom: &str, text: &str, buttons: &[Button]) -> Value {
    let is_number = whom.bytes().all(|b| b.is_ascii_digit());
    let (to, whom) = if is_number {
        ("to", format!("+{whom}"))
    } else {
        ("recipient", whom.to_owned())
    };
    let (kind, content) = if buttons.is_empty() {
        let text = [("preview_url", Value::Bool(false)), ("body", text.into())];
        ("text", object(text))
    } else {
        let buttons = Value::List(buttons.iter().map(button).collect());
        let card = [
            ("type", "button".into()),
            ("body", object([("text", text.into())])),
            ("action", object([("buttons", buttons)])),
        ];
        ("interactive", object(card))
    };
    object([
        ("messaging_product", "whatsapp".into()),
        ("recipient_type", "individual".into()),
        (to, whom.as_str().into()),
        ("type", kind.into()),
        (kind, content),
    ])
}

/// The id of a message that was sent, or why it was not. Nothing a failure
/// says is kept: it may repeat what was asked.
pub(crate) fn sent(response: &BridgeResponse) -> Result<String, BridgeError> {
    let answer = json::read(&response.body).ok();
    let member = |name| answer.as_ref().and_then(|answer| answer.get(name));
    if response.status == 200 {
        let sent = member("messages").and_then(Value::as_list);
        let id = sent.and_then(|sent| sent.first()?.get("id")?.as_text());
        return id.map(str::to_owned).ok_or(BridgeError::Malformed);
    }
    // It says neither that it did this nor that it did not.
    if (201..=299).contains(&response.status) {
        return Err(BridgeError::Malformed);
    }
    // Meta says to go by the number, and not by the status.
    let code = member("error").and_then(|it| it.get("code")?.as_integer());
    Err(match (code, response.status) {
        (Some(WROTE_TOO_LONG_AGO), _) => BridgeError::CannotWriteNow,
        // The token, or what it may.
        (Some(0 | 3 | 10 | 190 | 200..=299), _) | (None, 401) => BridgeError::Unauthorized,
        // Too many of them, or trouble of its own.
        (Some(1 | 2 | 4 | 80_007 | 130_429 | 131_000 | 131_016 | 131_048 | 131_056), _)
        | (_, 429 | 500..) => BridgeError::Unavailable,
        _ => BridgeError::Refused,
    })
}
