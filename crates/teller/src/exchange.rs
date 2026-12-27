// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `exchange`: an account's grant at its provider (RFC 6749, with PKCE as
//! RFC 7636 has it). The client's secret, the attempt's verifier and the
//! tokens are here and at the provider's token endpoint, which the client's
//! binding names, and nowhere between.

use std::collections::{HashMap, VecDeque};
use std::net::SocketAddr;
use std::ops::Range;
use std::sync::{Arc, PoisonError};

use prima::dest::Method;
use prima::json::MAX_SAFE_INTEGER;
use prima::mask::Forms;
use prima::teller::{
    Answer, Binding, CredentialKind, Envelope, Grant, Held, OauthBinding, RequestHead,
    TellerRefusal,
};
use prima::{EntryId, Generation, Secret, b64};
use serde::{Deserialize, Deserializer};
use sha2::{Digest as _, Sha256};
use tokio::time::{Instant, timeout_at};
use zeroize::Zeroizing;

use crate::document::{self, ACCESS_TOKEN, CLIENT_SECRET, CODE_VERIFIER, Document, REFRESH_TOKEN};
use crate::envelope;
use crate::http::{self, Failed};
use crate::keyring::{self, random};
use crate::request::{self, Carries, escaped};
use crate::teller::{Sent, Teller};

/// The most an answer with tokens in it spans.
const MAX_ANSWER_BYTES: usize = 64 * 1024;

/// Of how many entries they are remembered.
const MAX_REFRESHES: usize = 256;

/// An account's tokens, sealed.
#[derive(Clone)]
struct Granted {
    envelope: Envelope,
    expires_at: Option<u64>,
    scopes: Option<Vec<String>>,
}

/// Why a step of a grant gave nothing.
#[derive(Debug)]
struct NotGranted {
    why: Failed,
    /// Whether the provider may have taken what it was asked with all the
    /// same: it had some of the request, and did not say that it did not.
    is_spent: bool,
}

impl From<TellerRefusal> for NotGranted {
    /// By a rule of the request's own, before any of it went out.
    fn from(why: TellerRefusal) -> Self {
        Self {
            why: why.into(),
            is_spent: false,
        }
    }
}

/// What the last refreshes of each entry came to, by the envelope each was
/// asked with. A provider may take a refresh token once and end the grant
/// when it sees it again, so one refresh of an entry is under way at a
/// time, whichever envelopes are asked with, and whoever asks with one of
/// the last again, at once or after a home that lost the answer, is
/// answered from here.
///
/// What is remembered is what may have spent the token: its new tokens, and
/// a failure behind which the provider may have taken it. One that never
/// reached the provider, or that the provider itself said no to, is
/// forgotten, and the same is asked again. Tokens that are kept since,
/// by a new sign-in or by another entry, are in another envelope, and none
/// of this is theirs.
#[derive(Default)]
pub(crate) struct Refreshes(std::sync::Mutex<Entries>);

#[derive(Default)]
struct Entries {
    /// Each with when it was last asked for, in `asked`'s count.
    all: HashMap<EntryId, (u64, Arc<Refreshed>)>,
    asked: u64,
}

/// One entry's: the digest of the envelope that was asked with, and what
/// came of it, the last one last. Held while a refresh is under way.
type Refreshed = tokio::sync::Mutex<VecDeque<([u8; 32], Result<Granted, Failed>)>>;

/// How many of an entry's are remembered: the last one, and the one before
/// it, which who asked behind the last may still ask with.
const REMEMBERED: usize = 2;

impl Refreshes {
    /// An entry's, which from now on is the last one asked for. One more
    /// than may be remembered takes the place of the one that was asked for
    /// longest ago, of those nobody waits for.
    fn of(&self, entry: EntryId) -> Arc<Refreshed> {
        let mut entries = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let Entries { all, asked } = &mut *entries;
        *asked += 1;
        if all.len() >= MAX_REFRESHES && !all.contains_key(&entry) {
            let idle = all
                .iter()
                .filter(|(_, (_, refreshed))| Arc::strong_count(refreshed) == 1);
            let oldest = idle.min_by_key(|(_, (last, _))| *last);
            if let Some(oldest) = oldest.map(|(entry, _)| *entry) {
                all.remove(&oldest);
            }
        }
        let (last, refreshed) = all.entry(entry).or_default();
        *last = *asked;
        refreshed.clone()
    }

    /// What `account`'s envelope came to, or comes to now by `ask`, which
    /// ends by `until`. It is not dropped before it ends: a request that is
    /// under way would be forgotten with it.
    async fn once(
        &self,
        account: &Held,
        until: Instant,
        sent: &Sent,
        ask: impl Future<Output = Result<Granted, NotGranted>>,
    ) -> Result<Granted, Failed> {
        let asked_with: [u8; 32] = Sha256::digest(&account.envelope.0).into();
        let refreshed = self.of(account.binding.entry);
        let last = timeout_at(until, refreshed.lock()).await;
        let mut last = last.map_err(|_| TellerRefusal::Timeout)?;
        if let Some((_, came)) = last.iter().find(|(with, _)| *with == asked_with) {
            if came.is_err() {
                sent.set();
            }
            return came.clone();
        }
        let came = match ask.await {
            Err(NotGranted {
                why,
                is_spent: false,
            }) => return Err(why),
            Err(NotGranted { why, .. }) => Err(why),
            Ok(granted) => Ok(granted),
        };
        if last.len() >= REMEMBERED {
            last.pop_front();
        }
        last.push_back((asked_with, came.clone()));
        came
    }
}

/// A text of the provider's, zeroed once it was read.
struct Token(Zeroizing<String>);

impl<'de> Deserialize<'de> for Token {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        String::deserialize(deserializer).map(|text| Self(Zeroizing::new(text)))
    }
}

/// How many seconds a token is good for: a number, which some providers
/// write as a text.
#[derive(Deserialize)]
#[serde(untagged)]
enum Seconds {
    Number(u64),
    Text(String),
}

/// What a token endpoint says, of what is read here.
#[derive(Deserialize)]
struct Said {
    access_token: Option<Token>,
    refresh_token: Option<Token>,
    expires_in: Option<Seconds>,
    scope: Option<String>,
    error: Option<serde::de::IgnoredAny>,
}

/// `fields` as a form's body. Each text in it is escaped, and the whole is
/// made in one buffer.
fn form(fields: &[(&str, &str)]) -> Zeroizing<Vec<u8>> {
    let length: usize = fields
        .iter()
        .map(|(name, text)| name.len() + 3 * text.len() + 2)
        .sum();
    let mut out = Zeroizing::new(Vec::with_capacity(length));
    for (at, (name, text)) in fields.iter().enumerate() {
        if at > 0 {
            out.push(b'&');
        }
        out.extend(name.as_bytes());
        out.push(b'=');
        out.extend(escaped(text).as_bytes());
    }
    out
}

/// The provider's account a client's credential is of. A token endpoint is
/// asked over TLS and no other way (RFC 6749 §3.2), whatever the binding
/// allows: all that a grant is made of goes there.
fn account_of(client: &Held) -> Result<&OauthBinding, TellerRefusal> {
    let is_client = client.binding.kind == CredentialKind::OauthClient;
    let oauth = client.binding.oauth.as_ref().filter(|_| is_client);
    let oauth = oauth.ok_or(TellerRefusal::KindRefused)?;
    if oauth.token_endpoint.starts_with("https://") {
        Ok(oauth)
    } else {
        Err(TellerRefusal::DestinationMismatch)
    }
}

/// Holds `account` to being one of `client`'s. The two may be of two
/// athanors: a client is registered once, for everyone on a home.
fn pair(client: &Held, account: &Binding) -> Result<(), TellerRefusal> {
    if account.kind != CredentialKind::Oauth {
        Err(TellerRefusal::KindRefused)
    } else if account.home != client.binding.home || account.oauth != client.binding.oauth {
        Err(TellerRefusal::BindingMismatch)
    } else {
        Ok(())
    }
}

/// What the provider said, if it said tokens. What is no answer of the
/// request's own making, a provider that is down or asks to wait, is no
/// refusal: the same may be asked again.
fn tokens(status: u16, body: &Secret<Vec<u8>>) -> Result<(Token, Said), TellerRefusal> {
    if matches!(status, 400..500) && !matches!(status, 408 | 429) {
        return Err(TellerRefusal::GrantRefused);
    }
    let said: Said =
        serde_json::from_slice(body.expose_secret()).map_err(|_| TellerRefusal::GrantFailed)?;
    if said.error.is_some() && matches!(status, 200..300) {
        return Err(TellerRefusal::GrantRefused);
    }
    let Said { access_token, .. } = said;
    let access = access_token
        .filter(|_| matches!(status, 200..300))
        .ok_or(TellerRefusal::GrantFailed)?;
    Ok((
        access,
        Said {
            access_token: None,
            ..said
        },
    ))
}

/// Whether a provider that granted nothing by `why`, with this status, may
/// have taken what it was asked with. It took nothing where it said no or
/// sent the request elsewhere. Of any other answer nobody can say, a 503
/// among them: whoever is in front of a provider says that of it too.
fn may_have_taken(status: u16, why: TellerRefusal) -> bool {
    why != TellerRefusal::GrantRefused && !matches!(status, 300..500)
}

/// What was granted, but for any part of what spells one of the
/// credentials: a scope is told to the home as it is. The credentials are
/// looked for before it is split, since one may hold what it is split at.
fn scopes(scope: &str, mask: &Forms) -> Vec<String> {
    // By where they begin, and none that ends inside the one before it: both
    // go up along with the parts, and each is passed once.
    let mut spelled: Vec<Range<usize>> = mask.spelled_in(scope).collect();
    spelled.sort_by_key(|it| it.start);
    spelled.dedup_by(|next, last| next.end <= last.end);
    let mut spelled = spelled.into_iter().peekable();
    let mut ends = 0;
    let parts = scope.split([' ', ',']).filter(|part| {
        let begins = ends;
        ends = begins + part.len() + 1;
        while spelled.next_if(|it| it.end <= begins).is_some() {}
        let is_part = |it: &Range<usize>| it.start < begins + part.len();
        !part.is_empty() && !spelled.peek().is_some_and(is_part)
    });
    parts.map(str::to_owned).collect()
}

impl Teller {
    /// Takes one step of a grant, by `until`.
    pub(crate) async fn exchange(
        &self,
        generation: Generation,
        client: &Held,
        grant: &Grant,
        until: Instant,
        sent: &Sent,
    ) -> Result<Answer, Failed> {
        let secrets = self.opened(generation, client)?;
        let of = account_of(client)?;
        if !secrets.is_a_persons() {
            return Err(TellerRefusal::KindRefused.into());
        }
        let granted = match grant {
            Grant::Begin => return Ok(self.begin(generation, client)?),
            Grant::Code {
                code,
                attempt,
                redirect_uri,
                account,
                address,
            } => {
                pair(client, account)?;
                let attempt = self.opened(
                    generation,
                    &Held {
                        binding: client.binding.clone(),
                        envelope: attempt.clone(),
                    },
                )?;
                let verifier = attempt.field(CODE_VERIFIER);
                let verifier = verifier.ok_or(TellerRefusal::KindRefused)?;
                let fields = [
                    ("grant_type", "authorization_code"),
                    ("code", &code.0),
                    ("redirect_uri", redirect_uri),
                    ("client_id", &of.client_id),
                    (CODE_VERIFIER, verifier),
                ];
                let asked = Asked {
                    generation,
                    client,
                    secrets: [&secrets, &attempt],
                    address: *address,
                    until,
                    sent,
                };
                let granted = self.ask(asked, &fields, account, None).await;
                granted.map_err(|not| not.why)?
            }
            Grant::Refresh { account, address } => {
                pair(client, &account.binding)?;
                let held = self.opened(generation, account)?;
                // Without one, only its person's allowing it again helps.
                let refresh = held.field(REFRESH_TOKEN);
                let refresh = refresh.ok_or(TellerRefusal::GrantRefused)?;
                let mut next = account.binding.clone();
                next.revision += 1;
                let fields = [
                    ("grant_type", "refresh_token"),
                    (REFRESH_TOKEN, refresh),
                    ("client_id", &of.client_id),
                ];
                let asked = Asked {
                    generation,
                    client,
                    secrets: [&secrets, &held],
                    address: *address,
                    until,
                    sent,
                };
                let ask = self.ask(asked, &fields, &next, Some(refresh));
                self.refreshes.once(account, until, sent, ask).await?
            }
        };
        Ok(Answer::Granted {
            envelope: granted.envelope,
            expires_at: granted.expires_at,
            scopes: granted.scopes,
        })
    }

    /// An attempt's verifier, sealed as the client's, and its challenge.
    fn begin(&self, generation: Generation, client: &Held) -> Result<Answer, TellerRefusal> {
        let verifier = Zeroizing::new(b64::encode_url(random::<32>().as_slice()));
        let challenge = b64::encode_url(&Sha256::digest(verifier.as_bytes()));
        let document = document::written(&[(CODE_VERIFIER, &verifier)]);
        let attempt = self.admitted(client.binding.home, generation, |keyring| {
            envelope::seal(keyring, &client.binding, &document).map_err(|_| TellerRefusal::Internal)
        })?;
        Ok(Answer::Begun { attempt, challenge })
    }

    /// Asks the token endpoint with `fields` and the client's secret, and
    /// seals what it grants as `account`'s, with the refresh token `kept`
    /// where it gives no other.
    async fn ask(
        &self,
        asked: Asked<'_>,
        fields: &[(&str, &str)],
        account: &Binding,
        kept: Option<&str>,
    ) -> Result<Granted, NotGranted> {
        let Asked {
            generation,
            client,
            secrets,
            address,
            until,
            sent,
        } = asked;
        let mut fields = fields.to_vec();
        fields.extend(
            secrets[0]
                .field(CLIENT_SECRET)
                .map(|text| (CLIENT_SECRET, text)),
        );
        let header = |name: &str, value: &str| (name.to_owned(), value.to_owned());
        let head = RequestHead {
            method: Method::Post,
            url: account_of(client)?.token_endpoint.clone(),
            headers: vec![
                header("content-type", "application/x-www-form-urlencoded"),
                header("accept", "application/json"),
            ],
        };
        let carries = Carries::Nothing;
        let ready = request::ready(&client.binding, &self.policy, carries, &head, address)?;
        let began = keyring::now();
        let tls = self.policy.tls();
        let fetched = http::fetch(
            self.dialed(ready),
            form(&fields),
            &tls,
            MAX_ANSWER_BYTES,
            &sent.leave,
            || self.goes_out(client.binding.home, generation, sent),
        );
        let fetched = timeout_at(until, fetched).await;
        let fetched = fetched.unwrap_or(Err(TellerRefusal::Timeout.into()));
        let (status, body) = fetched.map_err(|why| NotGranted {
            why,
            is_spent: sent.is_set(),
        })?;

        let status = status.as_u16();
        let (access, said) = tokens(status, &body).map_err(|why| NotGranted {
            why: why.into(),
            is_spent: may_have_taken(status, why),
        })?;
        // From here on the provider has taken what it was asked with.
        let lost = |why: TellerRefusal| NotGranted {
            why: why.into(),
            is_spent: true,
        };
        let refresh = said.refresh_token.as_ref().map(|token| token.0.as_str());
        let mut texts = vec![(ACCESS_TOKEN, access.0.as_str())];
        texts.extend(refresh.or(kept).map(|token| (REFRESH_TOKEN, token)));
        let document = document::written(&texts);
        let read = Document::read(CredentialKind::Oauth, &document);
        let read = read.ok_or(lost(TellerRefusal::GrantFailed))?;
        // Sealed whichever opening is served by now: the provider may have
        // taken the last refresh token for these.
        let envelope = self.sealing(|keyring| {
            envelope::seal(keyring, account, &document).map_err(|_| TellerRefusal::Internal)
        });
        let envelope = envelope.map_err(lost)?;
        let seconds = match said.expires_in {
            Some(Seconds::Number(seconds)) => Some(seconds),
            Some(Seconds::Text(text)) => text.parse().ok(),
            None => None,
        };
        let ends = |seconds: u64| began.saturating_add(seconds).saturating_mul(1000);
        let [own, given] = secrets;
        let mask = document::forms([own, given, &read]);
        Ok(Granted {
            envelope,
            expires_at: seconds.map(|seconds| ends(seconds).min(MAX_SAFE_INTEGER)),
            scopes: said.scope.as_deref().map(|scope| scopes(scope, &mask)),
        })
    }
}

/// Who asks a token endpoint, at which address, and for how long.
#[derive(Clone, Copy)]
struct Asked<'a> {
    generation: Generation,
    client: &'a Held,
    /// The client's own, and the attempt's or the account's: all that the
    /// endpoint is given.
    secrets: [&'a Document; 2],
    address: SocketAddr,
    until: Instant,
    sent: &'a Sent,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_form_is_escaped_whole() {
        let form = form(&[("a", "x y&z=é"), ("b", "-._~")]);
        assert_eq!(*form, b"a=x%20y%26z%3D%C3%A9&b=-._~");
    }

    #[test]
    fn what_a_provider_says_is_tokens_a_no_or_neither() {
        use TellerRefusal::{GrantFailed, GrantRefused};
        for (status, body, why) in [
            (200, r#"{"access_token":"a","token_type":"bearer"}"#, None),
            (200, r#"{"access_token":"a","expires_in":"3600"}"#, None),
            (
                200,
                r#"{"error":"bad_verification_code"}"#,
                Some(GrantRefused),
            ),
            (400, r#"{"error":"invalid_grant"}"#, Some(GrantRefused)),
            (401, "", Some(GrantRefused)),
            (429, r#"{"error":"slow_down"}"#, Some(GrantFailed)),
            (408, "", Some(GrantFailed)),
            (503, r#"{"access_token":"a"}"#, Some(GrantFailed)),
            (302, "", Some(GrantFailed)),
            (200, "{}", Some(GrantFailed)),
            (200, "<html>", Some(GrantFailed)),
            (200, r#"{"access_token":7}"#, Some(GrantFailed)),
        ] {
            let body_read = Secret::new(body.as_bytes().to_vec());
            assert_eq!(tokens(status, &body_read).err(), why, "{status} {body}");
        }
    }

    #[test]
    fn a_scope_that_spells_a_credential_is_not_told() {
        let mask = Forms::of_credentials(&["GOCSPX-secret"]);
        assert_eq!(
            scopes("mail.read,GOCSPX-secret  profile x-gocspx-secret", &mask),
            ["mail.read", "profile"]
        );
    }

    /// A client's secret may hold what a scope is split at, and be said back
    /// in another case or beside a scope.
    #[test]
    fn no_part_of_a_credential_with_a_delimiter_in_it_is_told_as_a_scope() {
        let mask = Forms::of_credentials(&["one two,three", "4,5"]);
        for (scope, told) in [
            ("mail one two,three profile", vec!["mail", "profile"]),
            ("mail ONE TWO,Three profile", vec!["mail", "profile"]),
            ("x-one two,three-x,profile", vec!["profile"]),
            ("one%20two%2Cthree a", vec!["a"]),
            ("4,5", vec![]),
            // One credential in several forms, and one after another.
            ("one%20two%2Cthree 4,5,a 4,54,5 b", vec!["a", "b"]),
            ("one two three", vec!["one", "two", "three"]),
            (" ,, ", vec![]),
        ] {
            assert_eq!(scopes(scope, &mask), told, "{scope}");
        }
    }

    /// Sixteen times the scopes, each of them a credential, take about
    /// sixteen times as long, and not the square of it.
    #[test]
    fn what_scopes_cost_goes_up_with_their_number_and_no_faster() {
        let mask = Forms::of_credentials(&["one two"]);
        let took = |many: usize| {
            let scope = "one two mail ".repeat(many);
            let began = std::time::Instant::now();
            assert_eq!(scopes(&scope, &mask).len(), many);
            began.elapsed()
        };
        // The least of some, since the machine has others to run.
        let least = |many| (0..5).map(|_| took(many)).min().unwrap();
        let (few, many) = (least(1_000), least(16_000));
        assert!(many < 80 * few, "{many:?} for {few:?}");
    }

    /// One entry more than are remembered costs the one that was asked for
    /// longest ago its place, and no other.
    #[tokio::test]
    async fn the_entry_asked_for_longest_ago_makes_room() {
        let refreshes = Refreshes::default();
        let sent = std::cell::Cell::new(0);
        let refresh = async |at: usize| {
            let mut binding = crate::testing::binding();
            binding.entry = EntryId::mint(at as u64, [0; 10]);
            let account = Held {
                binding: Box::new(binding),
                envelope: Envelope(format!("envelope {at}")),
            };
            let ask = async {
                sent.set(sent.get() + 1);
                Ok(Granted {
                    envelope: Envelope(format!("granted {at}")),
                    expires_at: None,
                    scopes: None,
                })
            };
            let until = Instant::now() + std::time::Duration::from_secs(60);
            let reached = Sent::by(crate::leaving::of_a_job().0);
            let granted = refreshes.once(&account, until, &reached, ask).await;
            assert!(granted.is_ok_and(|it| it.envelope.0 == format!("granted {at}")));
            sent.get()
        };
        for at in 1..=MAX_REFRESHES {
            assert_eq!(refresh(at).await, at);
        }
        // The first is asked for again, and so is no longer the oldest.
        assert_eq!(refresh(1).await, MAX_REFRESHES);
        let more = MAX_REFRESHES + 1;
        assert_eq!(refresh(more).await, more);
        for kept in [MAX_REFRESHES, 1, 3, more] {
            assert_eq!(refresh(kept).await, more, "entry {kept} is remembered");
        }
        assert_eq!(refresh(2).await, more + 1, "the oldest is not");
        assert_eq!(refreshes.0.lock().unwrap().all.len(), MAX_REFRESHES);
    }

    /// One whose refresh is under way keeps its place, however old it is:
    /// two of one entry's never run beside each other.
    #[tokio::test]
    async fn an_entry_that_is_being_renewed_keeps_its_place() {
        let refreshes = Refreshes::default();
        let entry = |at: usize| EntryId::mint(at as u64, [0; 10]);
        let under_way = refreshes.of(entry(0));
        for at in 1..=2 * MAX_REFRESHES {
            refreshes.of(entry(at));
        }
        assert!(Arc::ptr_eq(&under_way, &refreshes.of(entry(0))));
    }
}
