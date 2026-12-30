// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a credential is made of: named texts, in the canonical JSON (RFC
//! 8785) of one object. It is read here and nowhere else, one spelling and
//! no other, and each text it holds is zeroed with it.
//!
//! | Kind | Fields |
//! |---|---|
//! | `api_key`, `registry`, `chat`, `signing` | `value` |
//! | `bundle` | 1 to 32, of any names |
//! | `oauth` | `access_token`, and `refresh_token` where there is one |
//! | `oauth_client` | `client_secret`, or none for a client that has no secret |
//! | an `oauth_client`'s attempt | `code_verifier` |

use std::collections::BTreeMap;

use prima::Secret;
use prima::mask::{Forms, MASK, MIN_SESSION_VALUE_BYTES};
use prima::teller::{Binding, CredentialKind, MAX_VALUE_BYTES};
use zeroize::Zeroizing;

use crate::disclose;

/// The longest credential: one two of which fit in a job.
const MAX_DOCUMENT_BYTES: usize = 16 * 1024;

const MAX_FIELDS: usize = 32;

/// The longest name a runner may ask a field by.
const MAX_NAME_BYTES: usize = 256;

const VALUE: &str = "value";
pub(crate) const ACCESS_TOKEN: &str = "access_token";
pub(crate) const REFRESH_TOKEN: &str = "refresh_token";
pub(crate) const CLIENT_SECRET: &str = "client_secret";
pub(crate) const CODE_VERIFIER: &str = "code_verifier";

/// One credential, read.
pub(crate) struct Document {
    kind: CredentialKind,
    fields: Vec<(String, Zeroizing<String>)>,
}

/// What a header takes, and what no JSON escapes.
const fn is_visible(b: u8) -> bool {
    b.is_ascii_graphic() && b != b'"' && b != b'\\'
}

const fn is_printable(b: u8) -> bool {
    matches!(b, 0x20..=0x7e)
}

/// What one segment of a path takes.
fn is_in_segment(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b"-._~!$&'()*+,=:@".contains(&b)
}

/// Whether masking `text` would leave it as it was: it is what stands where a
/// credential was, or has that for its last word (`forms_of`). No credential is
/// that. So whoever has a text masked and has it back unchanged knows that none
/// was in it, unless several together do that: pieces of the mask that spell it.
fn is_the_mask(text: &str) -> bool {
    text.rsplit(' ').next() == Some(MASK)
}

/// Whether a runner may ask a field by `name`.
fn is_name(name: &str) -> bool {
    (1..=MAX_NAME_BYTES).contains(&name.len()) && !name.bytes().any(|b| b.is_ascii_control())
}

/// Whether a credential of `kind` may be disclosed at all.
const fn is_disclosed(kind: CredentialKind) -> bool {
    match kind {
        CredentialKind::ApiKey | CredentialKind::Bundle | CredentialKind::Oauth => true,
        CredentialKind::OauthClient
        | CredentialKind::Registry
        | CredentialKind::Chat
        | CredentialKind::Signing => false,
    }
}

/// Whether what `binding` is of may be disclosed.
pub(crate) const fn is_disclosable(binding: &Binding) -> bool {
    binding.disclosable && is_disclosed(binding.kind)
}

/// The character an escape spells, if it is the only spelling the canonical
/// form has of it.
fn escaped(chars: &mut std::str::Chars<'_>) -> Option<char> {
    let short = |c| match c {
        '"' | '\\' => Some(c),
        'b' => Some('\u{8}'),
        't' => Some('\t'),
        'n' => Some('\n'),
        'f' => Some('\u{c}'),
        'r' => Some('\r'),
        _ => None,
    };
    let c = chars.next()?;
    if c != 'u' {
        return short(c);
    }
    let mut code = 0;
    for _ in 0..4 {
        let digit = chars.next()?;
        if digit.is_ascii_uppercase() {
            return None;
        }
        code = code * 16 + digit.to_digit(16)?;
    }
    let has_short = matches!(code, 0x08..=0x0a | 0x0c | 0x0d);
    char::from_u32(code).filter(|c| *c < ' ' && !has_short)
}

/// The text `rest` begins with, and `rest` after it.
fn text(rest: &mut &str) -> Option<Zeroizing<String>> {
    let body = rest.strip_prefix('"')?;
    let mut at = 0;
    loop {
        match body.as_bytes().get(at)? {
            b'"' => break,
            // Whatever is escaped ends nothing.
            b'\\' => at += 2,
            _ => at += 1,
        }
    }
    // Room for all of it, so that no part is left where it grew from, and for
    // no more: a document's texts have less between them than it is long.
    let mut out = Zeroizing::new(String::with_capacity(at));
    let mut chars = body[..at].chars();
    while let Some(c) = chars.next() {
        out.push(match c {
            '\\' => escaped(&mut chars)?,
            '\0'..='\u{1f}' => return None,
            c => c,
        });
    }
    *rest = &body[at + 1..];
    Some(out)
}

/// The fields `document` spells, each name once and in order. One over `most`,
/// or whose name is none that `is_name`, is refused before its text is read. No
/// part of a text is anywhere that is not zeroed, whether or not all of it
/// reads.
pub(crate) fn fields(
    document: &str,
    most: usize,
    is_name: impl Fn(&str) -> bool,
) -> Option<Vec<(String, Zeroizing<String>)>> {
    let mut rest = document.strip_prefix('{')?;
    let mut fields: Vec<(String, Zeroizing<String>)> = Vec::new();
    while rest != "}" {
        if fields.len() == most {
            return None;
        }
        if !fields.is_empty() {
            rest = rest.strip_prefix(',')?;
        }
        let name = std::mem::take(&mut *text(&mut rest)?);
        let follows = |(last, _): &(String, _)| last.encode_utf16().lt(name.encode_utf16());
        if !is_name(&name) || !fields.last().is_none_or(follows) {
            return None;
        }
        rest = rest.strip_prefix(':')?;
        fields.push((name, text(&mut rest)?));
    }
    Some(fields)
}

/// The canonical document of `fields`, of which each has a name of its own, in
/// ASCII.
pub(crate) fn written(fields: &[(&str, &str)]) -> Secret<Vec<u8>> {
    let fields: BTreeMap<_, _> = fields.iter().copied().collect();
    let text = disclose::written(&fields, usize::MAX);
    let mut text = text.expect("a document is written to memory");
    Secret::new(std::mem::take(&mut *text))
}

impl Document {
    /// The credential in `document`, if it has the fields of `kind` and in
    /// them what a credential of that kind can be.
    pub(crate) fn read(kind: CredentialKind, document: &Secret<Vec<u8>>) -> Option<Self> {
        let bytes = document.expose_secret();
        if bytes.len() > MAX_DOCUMENT_BYTES {
            return None;
        }
        let fields = fields(std::str::from_utf8(bytes).ok()?, MAX_FIELDS, is_name)?;
        let names: Vec<_> = fields.iter().map(|(name, _)| name.as_str()).collect();
        let is_one_of = match (kind, names.as_slice()) {
            (CredentialKind::ApiKey | CredentialKind::Registry, [VALUE])
            | (CredentialKind::Oauth, [ACCESS_TOKEN] | [ACCESS_TOKEN, REFRESH_TOKEN])
            | (CredentialKind::OauthClient, [CODE_VERIFIER]) => is_visible,
            (CredentialKind::Chat, [VALUE]) => is_in_segment,
            (CredentialKind::Signing, [VALUE])
            | (CredentialKind::OauthClient, [] | [CLIENT_SECRET]) => is_printable,
            (CredentialKind::Bundle, [_, ..]) => |_| true,
            _ => return None,
        };
        let fits =
            |text: &str| (1..=MAX_VALUE_BYTES).contains(&text.len()) && text.bytes().all(is_one_of);
        fields
            .iter()
            .all(|(_, text)| fits(text) && !is_the_mask(text))
            .then_some(Self { kind, fields })
    }

    pub(crate) fn field(&self, name: &str) -> Option<&str> {
        let found = self.fields.iter().find(|(field, _)| field == name);
        found.map(|(_, text)| text.as_str())
    }

    /// Whether this is what a browser may seal. An account's tokens are what
    /// the teller redeemed itself, and a client's attempt is its own to draw a
    /// verifier for.
    pub(crate) fn is_a_persons(&self) -> bool {
        match self.kind {
            CredentialKind::Oauth => false,
            CredentialKind::OauthClient => self.field(CODE_VERIFIER).is_none(),
            CredentialKind::ApiKey
            | CredentialKind::Bundle
            | CredentialKind::Registry
            | CredentialKind::Chat
            | CredentialKind::Signing => true,
        }
    }

    /// The one text that a request is given or checked with. A bundle has
    /// none: nothing it is sealed for says which of its fields that is.
    pub(crate) fn attached(&self) -> Option<&str> {
        match self.kind {
            CredentialKind::Oauth => self.field(ACCESS_TOKEN),
            CredentialKind::ApiKey
            | CredentialKind::Registry
            | CredentialKind::Chat
            | CredentialKind::Signing => self.field(VALUE),
            CredentialKind::Bundle | CredentialKind::OauthClient => None,
        }
    }

    /// The text of the field `name`, if it is one that is ever disclosed. A
    /// refresh token is not: it is spent here alone.
    pub(crate) fn disclosed(&self, name: &str) -> Option<&str> {
        let is_kept = !is_disclosed(self.kind)
            || (self.kind == CredentialKind::Oauth && name != ACCESS_TOKEN);
        self.field(name).filter(|_| !is_kept)
    }

    fn texts(&self) -> impl Iterator<Item = &str> {
        self.fields.iter().map(|(_, text)| text.as_str())
    }

    /// The texts that are ever disclosed.
    fn disclosed_texts(&self) -> impl Iterator<Item = &str> {
        let names = self.fields.iter().map(|(name, _)| name.as_str());
        names.filter_map(|name| self.disclosed(name))
    }
}

/// Each text, and the last word of one that has several: a value kept with
/// its scheme comes back without it too.
fn forms_of<'a>(texts: impl Iterator<Item = &'a str>) -> Forms {
    let with_last_word = |text: &'a str| {
        let last = text.rsplit(' ').next().unwrap_or_default();
        let is_long = last.len() >= MIN_SESSION_VALUE_BYTES;
        [Some(text), is_long.then_some(last)]
    };
    let texts: Vec<_> = texts.flat_map(with_last_word).flatten().collect();
    Forms::of_credentials(&texts)
}

/// What to look for in what an upstream answers that was given any of
/// `documents`: all they hold.
pub(crate) fn forms<'a>(documents: impl IntoIterator<Item = &'a Document>) -> Forms {
    forms_of(documents.into_iter().flat_map(Document::texts))
}

/// What to look for in what a run or a session writes that was disclosed
/// any of `documents`: what may be disclosed, and nothing else they hold.
/// The home chooses what is masked, and learns from what is held back how
/// each form begins.
pub(crate) fn disclosed_forms(documents: &[Document]) -> Forms {
    forms_of(documents.iter().flat_map(Document::disclosed_texts))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(kind: CredentialKind, text: &str) -> Option<Document> {
        Document::read(kind, &Secret::new(text.as_bytes().to_vec()))
    }

    #[test]
    fn a_document_has_its_kinds_fields_and_no_other() {
        use CredentialKind::{ApiKey, Bundle, Chat, Oauth, OauthClient, Registry, Signing};
        for (kind, text, held) in [
            (ApiKey, r#"{"value":"sk-a/b+c="}"#, true),
            (Registry, r#"{"value":"dXNlcjpwYXNz"}"#, true),
            (Chat, r#"{"value":"123:AB-c_d"}"#, true),
            (Signing, r#"{"value":"a \"quoted\" one"}"#, true),
            (Oauth, r#"{"access_token":"ya29.a"}"#, true),
            (
                Oauth,
                r#"{"access_token":"ya29.a","refresh_token":"1//0g"}"#,
                true,
            ),
            (OauthClient, "{}", true),
            (OauthClient, r#"{"client_secret":"GOCSPX-a"}"#, true),
            (OauthClient, r#"{"code_verifier":"abc"}"#, true),
            (
                Bundle,
                r#"{"id":"AKIA","key":"-----BEGIN\nx\u0001é"}"#,
                true,
            ),
            (ApiKey, r#"{"api_key":"sk"}"#, false),
            (ApiKey, r#"{"value":""}"#, false),
            (ApiKey, r#"{"value": "sk"}"#, false),
            (ApiKey, r#"{"value":"sk","x":"y"}"#, false),
            (ApiKey, r#"{"value":"s\u006b"}"#, false),
            (ApiKey, r#"{"value":"s k"}"#, false),
            (ApiKey, "{\"value\":\"sk\r\nx: y\"}", false),
            (ApiKey, r#"{"value":"sk\r\nx: y"}"#, false),
            (ApiKey, r#"{"value":"é"}"#, false),
            (ApiKey, r#"{"value":"sk"}x"#, false),
            (ApiKey, r#"{"value":"sk""#, false),
            (ApiKey, r#"{"value":7}"#, false),
            (ApiKey, "sk", false),
            (Chat, r#"{"value":"12/3"}"#, false),
            (Chat, r#"{"value":"123/../x"}"#, false),
            (Chat, r#"{"value":"123?x"}"#, false),
            (Chat, r#"{"value":"123%2f"}"#, false),
            (Signing, r#"{"value":"a\nb"}"#, false),
            (Oauth, r#"{"refresh_token":"1//0g"}"#, false),
            (
                OauthClient,
                r#"{"client_secret":"a","code_verifier":"b"}"#,
                false,
            ),
            (Bundle, "{}", false),
            (Bundle, r#"{"b":"1","a":"2"}"#, false),
            (Bundle, r#"{"a":"1","a":"2"}"#, false),
            (Bundle, r#"{"a":"1",}"#, false),
            (Bundle, r#"{"":"1"}"#, false),
            (Bundle, r#"{"a\n":"1"}"#, false),
            (Bundle, r#"{"a":"\/"}"#, false),
            (Bundle, r#"{"a":"\u000A"}"#, false),
            (Bundle, r#"{"a":"\u000a"}"#, false),
            (Bundle, r#"{"a":"\u001F"}"#, false),
        ] {
            assert_eq!(read(kind, text).is_some(), held, "{text}");
        }
    }

    /// Wherever a credential is found in a text, the text comes back another. What
    /// would not is no credential, whichever kind it is given as and also behind
    /// a scheme.
    #[test]
    fn no_credential_is_the_mask_itself() {
        use CredentialKind::{ApiKey, Bundle, Oauth, OauthClient, Signing};
        for (kind, document) in [
            (ApiKey, r#"{"value":"[REDACTED]"}"#),
            (Oauth, r#"{"access_token":"[REDACTED]"}"#),
            (
                Oauth,
                r#"{"access_token":"ya29.a","refresh_token":"[REDACTED]"}"#,
            ),
            (OauthClient, r#"{"client_secret":"[REDACTED]"}"#),
            (Signing, r#"{"value":"Bearer [REDACTED]"}"#),
            (Bundle, r#"{"id":"AKIA","key":"[REDACTED]"}"#),
            (Bundle, r#"{"header":"Basic a [REDACTED]"}"#),
        ] {
            assert!(read(kind, document).is_none(), "{document}");
        }
        // What holds the mask, or is a part of it, is found as any other is.
        for text in [
            "REDACTED",
            "[REDACTED",
            "[redacted]",
            "[REDACTED]x",
            "[REDACTED] x",
            "[REDACTED][REDACTED]",
        ] {
            let bundle = Document::read(CredentialKind::Bundle, &written(&[("key", text)]));
            let forms = disclosed_forms(&[bundle.expect(text)]);
            let (said, mut stream) = (format!("it is {text}, they say"), forms.stream());
            let mut masked = stream.push(said.as_bytes());
            masked.extend(stream.finish());
            assert_ne!(masked, said.as_bytes(), "{text}");
        }
    }

    #[test]
    fn a_document_is_bounded() {
        let long = |bytes| {
            read(
                CredentialKind::ApiKey,
                &format!("{{\"value\":\"{}\"}}", "k".repeat(bytes)),
            )
        };
        assert!(long(MAX_VALUE_BYTES).is_some() && long(MAX_VALUE_BYTES + 1).is_none());
        let bundle = |fields: usize, bytes: usize| {
            let names: Vec<_> = (0..fields).map(|at| format!("f{at:02}")).collect();
            let text = "v".repeat(bytes);
            let fields: Vec<_> = names.iter().map(|name| (&**name, &*text)).collect();
            Document::read(CredentialKind::Bundle, &written(&fields))
        };
        assert!(bundle(MAX_FIELDS, 1).is_some() && bundle(MAX_FIELDS + 1, 1).is_none());
        assert!(bundle(2, 8000).is_some() && bundle(3, 8000).is_none());
    }

    /// However many fields a document has, all that is set aside for them is
    /// less than it is long.
    #[test]
    fn what_is_read_takes_no_more_room_than_the_document() {
        let spelt = |at: usize| format!(r#""f{at:04}":"v\n{}""#, "w".repeat(at % 40));
        let document = format!(
            "{{{}}}",
            (0..2_000).map(spelt).collect::<Vec<_>>().join(",")
        );
        let read = fields(&document, 2_000, is_name).unwrap();
        let room = |(name, text): &(String, Zeroizing<String>)| name.capacity() + text.capacity();
        assert!(read.iter().map(room).sum::<usize>() < document.len());
        assert!(fields(&document, 1_999, is_name).is_none());
        assert!(fields(&document, 2_000, |name| name != "f1999").is_none());
    }

    /// An account's tokens are redeemed here. The verifier's name is a
    /// client's attempt's, and any other's own to use.
    #[test]
    fn an_account_and_a_client_s_verifier_are_nothing_a_person_seals() {
        let account = read(CredentialKind::Oauth, r#"{"access_token":"ya29.a"}"#);
        assert!(!account.unwrap().is_a_persons());
        let document = r#"{"code_verifier":"sample"}"#;
        assert!(
            read(CredentialKind::Bundle, document)
                .unwrap()
                .is_a_persons()
        );
        assert!(
            !read(CredentialKind::OauthClient, document)
                .unwrap()
                .is_a_persons()
        );
    }

    /// What is written is the one spelling that is read.
    #[test]
    fn what_is_written_reads_back() {
        let every: String = (0..0x250)
            .filter_map(char::from_u32)
            .chain(['\u{1f600}'])
            .collect();
        let read = Document::read(
            CredentialKind::Bundle,
            &written(&[("a", every.as_str()), ("b", "2")]),
        )
        .unwrap();
        assert!(read.field("a") == Some(every.as_str()) && read.field("b") == Some("2"));
        let document = written(&[("a", every.as_str()), ("b", "2")]);
        let value = prima::json::read(document.expose_secret()).unwrap();
        let canonical = prima::jcs::canonical(&value).unwrap();
        assert!(canonical.as_bytes() == document.expose_secret());
    }

    #[test]
    fn a_refresh_token_is_attached_and_disclosed_nowhere() {
        let account = read(
            CredentialKind::Oauth,
            r#"{"access_token":"ya29.a","refresh_token":"1//0g"}"#,
        )
        .unwrap();
        assert_eq!(account.attached(), Some("ya29.a"));
        assert_eq!(account.disclosed("access_token"), Some("ya29.a"));
        assert_eq!(account.disclosed("refresh_token"), None);
        let masked = disclosed_forms(&[account]).whole(b"ya29.a 1//0g");
        assert_eq!(masked, b"[REDACTED] 1//0g");
        let bundle = read(CredentialKind::Bundle, r#"{"id":"AKIA","key":"s3"}"#).unwrap();
        assert_eq!(bundle.attached(), None);
        assert_eq!(bundle.disclosed("id"), Some("AKIA"));
        let bot = read(CredentialKind::Chat, r#"{"value":"1:a"}"#).unwrap();
        assert_eq!(
            (bot.attached(), bot.disclosed("value")),
            (Some("1:a"), None)
        );
    }
}
