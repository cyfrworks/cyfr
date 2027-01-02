// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Webhooks: what starts something when somebody else sends to them.
//!
//! Whoever sends to one is nobody here. What they sent is their webhook's
//! once its own secret is found to have signed it, and is taken once however
//! often it is sent under one ID, for as long as the webhook is there. The ID is
//! its sender's word: the signature is of the body alone, so the same body under
//! another ID is another delivery (SECURITY.md §1.3).

use arca::{
    AthanorRead, Lane, OutboxRecord, Record, RecordKind, Row, ScopedRead, ScopedTx, Tx, Value,
    WriteTx,
};
use compendium::{DELIVERY_ARGUMENT, takes_delivery};
use prima::digest::{Digest, decode_hex};
use prima::json::{self, object};
use prima::{Class, OpName, Operation, Reason, Refusal, Revision, ScopeSet, StandingId, b64};
use sanctum::asking::{About, Leave};
use sanctum::authority::StandingKind;
use sanctum::cards::Defining;
use sanctum::{Admitted, PresentedMac, Repeat, Verified};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::Opus;
use crate::card::{self, said};
use crate::core::fire;
use crate::locus::random;
use crate::ops::schedule::{Note, Reagent, Starts};
use crate::ops::webhook::{self, Sent, Started, StartedToday, WebhookState};
use crate::ops::{
    WebhookCreate, WebhookCreateAnswer, WebhookCreateArgs, WebhookDelete, WebhookDeleteAnswer,
    WebhookList, WebhookListAnswer,
};
use crate::places::{SESSION_WAITS, Use};
use crate::ports::RunReaders;
use crate::runs::{Begun, Origin, undecided};
use crate::tables::{
    ADD_DELIVERY, ADD_WEBHOOK, DELIVERED, LAST_DELIVERY, OpusTables, SLUG, WEBHOOK, WEBHOOK_CALLED,
    WEBHOOKS,
};
use crate::triggers::{self, Acts, Count, Last, Named, keyed, stored, text};

/// Owed when a delivery to a webhook that starts a note was taken, in its
/// athanor's scope. One that starts a reagent has its run in the commit that
/// takes the delivery.
pub const WEBHOOK_RECEIVED: RecordKind = RecordKind::new("opus.webhook.received");

/// What a `WEBHOOK_RECEIVED` record says. What the note is and where it goes,
/// its owner takes by `Opus::take_note`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct WebhookReceived {
    pub webhook: StandingId,
}

/// What became of a delivery.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Received {
    /// It was taken now.
    New,
    /// It was taken before, and nothing was done.
    Already,
}

/// Everyone whose delivery is not taken is told the same: whether there is
/// such a webhook, whether it was ended, or whether it was signed otherwise.
const NOT_TAKEN: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("delivery_refused"),
    "Nothing here accepts this delivery.",
);
const NOT_TEXT: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("delivery_not_text"),
    "A delivery's body has to be UTF-8 text.",
);
const UNNAMED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("delivery_unnamed"),
    "The header with the delivery's ID is missing or too long.",
);
const NOT_HEADERS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("delivery_headers_invalid"),
    "The signature and the delivery's ID need two different headers.",
);
const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("webhook_not_found"),
    "There is no such webhook here.",
);
const TAKES_NONE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("function_takes_no_delivery"),
    "This function can't be started by a webhook.",
);
const CHANGED_SINCE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("entry_changed"),
    "This reagent has changed since you looked at it. Look at it again.",
);
const TAKEN_BY_IT: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("input_names_webhook"),
    "Leave out the input named webhook: the function gets the delivery itself there.",
);

/// The headers a function is given of a delivery (`wit/host.wit`).
const PASSED: [&str; 6] = [
    "content-type",
    "user-agent",
    "x-github-event",
    "x-github-delivery",
    "x-gitlab-event",
    "x-request-id",
];

const SLUG_BYTES: usize = 18;
const MAC_BYTES: usize = 32;
/// The longest a delivery's own id is.
const MOST_ID_BYTES: usize = 256;

/// A webhook as its athanor's rows have it.
pub(crate) struct Webhook {
    pub(crate) id: StandingId,
    pub(crate) slug: String,
    pub(crate) title: String,
    sent: Sent,
    pub(crate) starts: Starts,
    /// Whether whoever sends to its address finds it.
    pub(crate) is_reached: bool,
}

impl Record for Webhook {
    fn read(row: &Row<'_>) -> Result<Self, arca::StoreError> {
        Ok(Self {
            id: triggers::standing(row)?,
            slug: row.text("slug")?.to_owned(),
            title: row.text("title")?.to_owned(),
            sent: triggers::parsed(row, "sent")?,
            starts: triggers::parsed(row, "starts")?,
            is_reached: row.get("taken")? != Value::Null,
        })
    }
}

impl Webhook {
    /// What a turn's person is asked before it is ended. It is never changed,
    /// so it is what it was made as.
    fn ending(&self, opus: &Opus, rows: &AthanorRead<'_, '_>) -> Result<About, arca::StoreError> {
        let called = triggers::titled(&self.title, self.id);
        let of = (self.id, (self.id.to_string(), Some(called)));
        let starts = triggers::named(opus, rows, &self.starts);
        triggers::ending(of, ("Name", &self.title), &starts, ())
    }
}

pub(crate) fn find(
    rows: &impl ScopedRead,
    id: StandingId,
) -> Result<Option<Webhook>, arca::StoreError> {
    let id = id.to_string();
    rows.one(WEBHOOK, [("standing_id", Value::Text(&id))])
}

/// The last delivery a webhook took.
struct Took(Last);

impl Record for Took {
    fn read(row: &Row<'_>) -> Result<Self, arca::StoreError> {
        triggers::last(row)?.ok_or(triggers::CORRUPT).map(Self)
    }
}

/// Where a webhook's deliveries are sent, under any address of the home.
pub(crate) fn path(slug: &str) -> String {
    format!("/hooks/{slug}")
}

/// Whether `name` is one a header has (RFC 9110).
fn is_header(name: &str) -> bool {
    let token = |b: u8| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b);
    !name.is_empty() && name.bytes().all(token)
}

/// How a delivery says who sent it, with each header's name as it is
/// compared.
fn sent(said: &Sent) -> Result<Sent, Refusal> {
    let (header, delivery) = (
        said.header.to_ascii_lowercase(),
        said.delivery.to_ascii_lowercase(),
    );
    let prefix = said.prefix.clone().filter(|prefix| !prefix.is_empty());
    let shown = |prefix: &String| prefix.bytes().all(|b| (b' '..=b'~').contains(&b));
    let read = is_header(&header)
        && is_header(&delivery)
        && header != delivery
        && prefix.as_ref().is_none_or(shown);
    let sent = Sent {
        delivery,
        header,
        prefix,
    };
    read.then_some(sent).ok_or(NOT_HEADERS)
}

/// The one value the header `name` has. None where it is not there, or is
/// there twice: two readers could take it two ways.
fn only<'h>(headers: &'h [(String, String)], name: &str) -> Option<&'h str> {
    let mut values = headers
        .iter()
        .filter(|(given, _)| given.eq_ignore_ascii_case(name));
    let (_, value) = values.next()?;
    values.next().is_none().then_some(value.trim())
}

/// The signature `headers` hold, where `sent` says it stands.
fn presented(sent: &Sent, headers: &[(String, String)]) -> Option<PresentedMac> {
    let value = only(headers, &sent.header)?;
    let hex = value.strip_prefix(sent.prefix.as_deref().unwrap_or_default())?;
    let mac: [u8; MAC_BYTES] = decode_hex(&hex.to_ascii_lowercase())?;
    Some(PresentedMac::new(mac.to_vec()))
}

/// What a webhook starts, as every trigger's row says it.
fn starts(said: &webhook::Starts) -> Starts {
    match said {
        webhook::Starts::Reagent(reagent) => Starts::Reagent(Reagent {
            entry: reagent.entry.clone(),
            function: reagent.function.clone(),
            input: reagent.input.clone(),
        }),
        webhook::Starts::Thread(note) => Starts::Thread(Note {
            note: note.note.clone(),
            thread: note.thread,
        }),
    }
}

/// What a webhook that is asked for starts, how its deliveries say who sent
/// them, and the entry it is of, if `rows` have all it takes and room for it.
fn judged(
    rows: &impl ScopedRead,
    args: &WebhookCreateArgs,
) -> Result<(Sent, Starts, Option<String>), Refusal> {
    let (sent, starts) = (sent(&args.sent)?, starts(&args.starts));
    if let (Some(seen), Starts::Reagent(reagent)) = (&args.digest, &starts) {
        match compendium::content(rows, &reagent.entry) {
            Ok(now) if now.to_string() != *seen => return Err(CHANGED_SINCE),
            // What is wrong with it is said below.
            Ok(_) | Err(_) => {}
        }
    }
    let reagent = triggers::reagent(rows, &starts)?;
    if let Some((reagent, function)) = &reagent {
        if reagent.input.value().get(DELIVERY_ARGUMENT).is_some() {
            return Err(TAKEN_BY_IT);
        }
        if !takes_delivery(function) {
            return Err(TAKES_NONE);
        }
    }
    let entry = reagent.map(|(reagent, _)| reagent.entry.unversioned().to_string());
    triggers::has_room(rows)?;
    Ok((sent, starts, entry))
}

/// What a confirmation of `webhook.create` shows first: the thread it writes
/// in, by what that is called. Nothing of any other operation. A call that
/// would be refused once its person had signed is refused here, by the same
/// rules. What it is signed with is Sanctum's to judge.
pub(crate) fn shows(
    readers: &dyn RunReaders,
    rows: &AthanorRead<'_, '_>,
    operation: &OpName,
    args: &str,
) -> Result<Option<Defining>, Refusal> {
    if *operation != WebhookCreate::NAME {
        return Ok(None);
    }
    let (_, starts, _) = judged(rows, &said(args)?)?;
    let first = match &starts {
        Starts::Reagent(_) => Vec::new(),
        Starts::Thread(note) => {
            let thread = triggers::place_shown(readers, rows, note.thread);
            vec![card::text(
                "starts_thread_thread",
                "Writes in the thread",
                &thread,
            )]
        }
    };
    Ok(Some(Defining {
        first,
        ..Defining::default()
    }))
}

/// What came in one request, beside its body.
struct Request {
    headers: Vec<(String, String)>,
    body: String,
    /// The home's own id for it, and when it came.
    id: String,
    received_at: u64,
}

impl Request {
    /// The delivery as `wit/host.wit` types it: the headers a function is
    /// given, and never the one that signs it.
    fn document(&self, webhook: &Webhook) -> json::Value {
        let passed = |(name, value): &(String, String)| {
            let name = name.to_ascii_lowercase();
            let passes = PASSED.contains(&name.as_str()) && name != webhook.sent.header;
            let pair = [name.as_str().into(), value.as_str().into()];
            passes.then(|| json::Value::List(pair.into()))
        };
        let headers = self.headers.iter().filter_map(passed).collect();
        let body = json::Value::from(self.body.as_str());
        let as_json = match json::read(self.body.as_bytes()) {
            Ok(_) => body.clone(),
            Err(_) => json::Value::Null,
        };
        object([
            ("headers", json::Value::List(headers)),
            ("body-json", as_json),
            ("body", body),
            ("webhook-slug", webhook.slug.as_str().into()),
            ("webhook-name", webhook.title.as_str().into()),
            ("received-at", fire::utc(self.received_at).as_str().into()),
            ("request-id", self.id.as_str().into()),
        ])
    }
}

/// A delivery that is signed as its webhook has it.
struct Delivery {
    webhook: Webhook,
    /// Its sender's own id for it.
    id: String,
    /// Of its body.
    digest: Digest,
    /// The arguments of the function it starts, itself among them. A note is
    /// given none.
    input: json::Value,
}

/// What a webhook starts, and nothing of what that is given.
fn started(starts: &Starts) -> Started {
    match starts {
        Starts::Reagent(reagent) => Started::Reagent(reagent.entry.clone()),
        Starts::Thread(note) => note
            .thread
            .map_or(Started::Today(StartedToday {}), Started::Thread),
    }
}

/// What became of a delivery, in the transaction it was claimed in.
enum Claimed {
    /// Taken, with the run it started, if it starts one.
    New(Option<Box<Begun>>),
    Already,
    /// Its webhook takes none any more.
    Gone,
}

impl Delivery {
    fn of(webhook: Webhook, id: &str, request: &Request) -> Self {
        let input = match &webhook.starts {
            Starts::Reagent(reagent) => {
                let mut input = reagent.input.value().clone();
                if let json::Value::Object(arguments) = &mut input {
                    arguments.insert(DELIVERY_ARGUMENT.to_owned(), request.document(&webhook));
                }
                input
            }
            Starts::Thread(_) => json::Value::Null,
        };
        Self {
            webhook,
            id: id.to_owned(),
            digest: Digest::of(request.body.as_bytes()),
            input,
        }
    }

    /// Takes the delivery `verified` is of, once: its row, and the run or the
    /// record it starts, are one commit. One that no run could be given is
    /// refused, and nothing is written of it.
    fn claim(
        &self,
        opus: &Opus,
        tx: &WriteTx<'_>,
        verified: &Verified,
    ) -> Result<Claimed, Refusal> {
        let id = self.webhook.id;
        if (verified.standing(), verified.digest()) != (id, self.digest) {
            return Ok(Claimed::Gone);
        }
        let Some(live) = triggers::acting(opus, tx, id)? else {
            triggers::silence(&tx.home::<OpusTables>(), id)?;
            return Ok(Claimed::Gone);
        };
        let acts = Acts::new(opus, tx, id, &live);
        let (rows, named) = (&acts.rows, id.to_string());
        let which = [
            ("standing_id", Value::Text(&named)),
            ("delivery_id", Value::Text(&self.id)),
        ];
        let before: Option<Count> = rows.one(DELIVERED, which)?;
        if before.is_some_and(|before| before.0 > 0) {
            return Ok(Claimed::Already);
        }
        let begun = match &self.webhook.starts {
            Starts::Reagent(reagent) => {
                let (entry, function) = (&reagent.entry, &reagent.function);
                match acts.begins(Origin::Webhook, entry, function, &self.input)? {
                    // What it starts is gone, and it is paused with that.
                    None => return Ok(Claimed::Gone),
                    begun => begun,
                }
            }
            Starts::Thread(note) => {
                let received = WebhookReceived { webhook: id };
                let record = OutboxRecord {
                    kind: WEBHOOK_RECEIVED,
                    // Its sender's id for it is theirs to choose, and no
                    // record repeats what somebody wrote.
                    source_id: format!("{id}/{}", Digest::of(self.id.as_bytes()).hex()),
                    source_revision: Revision(1),
                    payload: json!(received),
                };
                // A person alone sets one, and says its note themselves.
                triggers::says(
                    rows,
                    (id, live.revision()),
                    (note, &ScopeSet::new()),
                    record,
                )?;
                None
            }
        };
        let (digest, run) = (
            self.digest.to_string(),
            begun.as_ref().map(|begun| begun.id.to_string()),
        );
        let [standing, delivery] = which;
        let taken = [
            standing,
            delivery,
            ("digest", Value::Text(&digest)),
            ("received_at", stored(tx.now().0)),
            ("run_id", text(&run)),
        ];
        ScopedTx::run(rows, ADD_DELIVERY, taken)?;
        Ok(Claimed::New(begun.map(Box::new)))
    }
}

pub struct Webhooks<'o> {
    pub(crate) opus: &'o Opus,
}

impl Webhooks<'_> {
    /// Takes what somebody sent to `/hooks/<slug>`: its body as it came,
    /// byte for byte, and every header of the request in the order they
    /// came, whatever their case. The webhook's own row says which of them
    /// holds the signature and which names the delivery.
    ///
    /// The webhook's secret is asked about the body before any transaction
    /// takes it. A delivery that was taken before changes nothing. Whoever
    /// sends to no webhook, to one that was ended or paused, or without its
    /// signature is told the same, as `unauthenticated`. One that is larger
    /// than a run can be given is `invalid_argument`, however often it comes.
    /// `unavailable` is the home's own trouble: the sender tries again.
    pub async fn receive(
        &self,
        slug: &str,
        body: Vec<u8>,
        headers: Vec<(String, String)>,
    ) -> Result<Received, Refusal> {
        let body = String::from_utf8(body).map_err(|_| NOT_TEXT)?;
        let store = self.opus.sanctum.store();
        let found = store.write(Lane::Normal, {
            let (opus, slug) = (self.opus.clone(), slug.to_owned());
            move |tx| {
                let home = tx.home::<OpusTables>();
                let found: Option<Named> = home.one(SLUG, [("slug", Value::Text(&slug))])?;
                let Some(Named(id)) = found else {
                    return Ok(None);
                };
                let Some(live) = triggers::acting(&opus, tx, id)? else {
                    triggers::silence(&home, id)?;
                    return Ok(None);
                };
                let webhook = find(&tx.athanor(live.grant()), id)?;
                Ok::<_, Refusal>(webhook.map(|webhook| (live.person(), webhook)))
            }
        });
        // It is never changed, so what it says now is so until it is ended.
        let (whose, webhook) = found.await?.ok_or(NOT_TAKEN)?;
        let given = presented(&webhook.sent, &headers).ok_or(NOT_TAKEN)?;
        let place = self.opus.place(whose, Use::Ask, SESSION_WAITS).await?;
        let verified = place.verifies(webhook.id, body.as_bytes(), &given);
        let alike = |why| if undecided(&why) { why } else { NOT_TAKEN };
        let verified = verified.await.map_err(alike)?;
        // Whoever signed it is told what it lacks.
        let named = only(&headers, &webhook.sent.delivery);
        let named = named.filter(|id| (1..=MOST_ID_BYTES).contains(&id.len()));
        let named = named.ok_or(UNNAMED)?.to_owned();
        let request = Request {
            headers,
            body,
            id: format!("req_{}", b64::encode_url(&random::<16>()?)),
            received_at: store.now().0,
        };
        let delivery = Delivery::of(webhook, &named, &request);
        let opus = self.opus.clone();
        let claimed = store.write(Lane::Normal, move |tx| delivery.claim(&opus, tx, &verified));
        match claimed.await? {
            Claimed::New(begun) => {
                if let Some(begun) = begun {
                    self.opus.hand_out(*begun);
                }
                Ok(Received::New)
            }
            Claimed::Already => Ok(Received::Already),
            Claimed::Gone => Err(NOT_TAKEN),
        }
    }

    pub(crate) async fn create(
        &self,
        op: Admitted<WebhookCreate>,
    ) -> Result<WebhookCreateAnswer, Refusal> {
        let (slug, opus) = (b64::encode_url(&random::<SLUG_BYTES>()?), self.opus.clone());
        let created = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            drop(op.consume_confirmation(tx)?);
            let (grant, args) = (op.enter(tx)?, op.args());
            let rows = tx.athanor(&grant);
            let (sent, starts, entry) = judged(&rows, args)?;
            let standings = opus.sanctum.standings();
            let id = standings.mint(tx, &grant, StandingKind::Webhook)?;
            standings.sign_with(tx, &grant, id, args.signed_with)?;
            let (named, key) = (id.to_string(), op.key().map(keyed));
            let (sent, starts) = (triggers::written(&sent)?, triggers::written(&starts)?);
            let made = [
                ("standing_id", Value::Text(&named)),
                ("slug", Value::Text(&slug)),
                ("title", Value::Text(&args.title)),
                ("sent", Value::Text(&sent)),
                ("starts", Value::Text(&starts)),
                ("entry", text(&entry)),
                ("call_key", text(&key)),
            ];
            ScopedTx::run(&rows, ADD_WEBHOOK, made)?;
            triggers::reached_at(&rows, id, &slug)?;
            Ok(WebhookCreateAnswer::Created {
                path: path(&slug),
                webhook: id,
            })
        });
        created.await
    }

    /// The webhook the first call made.
    pub(crate) async fn was_created(
        &self,
        op: Repeat<WebhookCreate>,
    ) -> Result<WebhookCreateAnswer, Refusal> {
        const GONE: Refusal = Repeat::<WebhookCreate>::unanswerable();
        let found = self.opus.sanctum.store().read(move |tx| {
            let (rows, key) = (op.read(tx)?, keyed(op.key()));
            let made: Option<Named> =
                rows.one(WEBHOOK_CALLED, [("call_key", Value::Text(&key))])?;
            let Named(webhook) = made.ok_or(GONE)?;
            let found = find(&rows, webhook)?.ok_or(GONE)?;
            Ok(WebhookCreateAnswer::Created {
                path: path(&found.slug),
                webhook,
            })
        });
        found.await
    }

    pub(crate) async fn list(
        &self,
        op: Admitted<WebhookList>,
    ) -> Result<WebhookListAnswer, Refusal> {
        let listed = self.opus.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let after = op.args().after.map(|id| id.to_string());
            let found = triggers::after(&rows, WEBHOOKS, &after.unwrap_or_default())?;
            let (found, more) = triggers::page(found);
            let shown = |it: Webhook| {
                let id = it.id.to_string();
                let last = rows.one(LAST_DELIVERY, [("standing_id", Value::Text(&id))])?;
                Ok(webhook::Webhook {
                    webhook: it.id,
                    state: match it.is_reached {
                        true => WebhookState::Active,
                        false => WebhookState::Paused,
                    },
                    path: path(&it.slug),
                    title: it.title,
                    starts: started(&it.starts),
                    last: last.map(|Took(Last { at, run })| webhook::Last { at, run }),
                })
            };
            let webhooks = found.into_iter().map(shown);
            let webhooks: Vec<_> = webhooks.collect::<Result<_, Refusal>>()?;
            let next = webhooks.last().filter(|_| more).map(|it| it.webhook);
            Ok(WebhookListAnswer::Webhooks { webhooks, next })
        });
        listed.await
    }

    /// Ends a webhook for good, and stops what it started that still runs.
    /// The person of a turn is asked first.
    pub(crate) async fn delete(
        &self,
        op: Admitted<WebhookDelete>,
    ) -> Result<WebhookDeleteAnswer, Refusal> {
        let opus = self.opus.clone();
        let ended = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let (grant, webhook) = (op.enter(tx)?, op.args().webhook);
            let found = find(&tx.athanor(&grant), webhook)?.ok_or(NOT_FOUND)?;
            let about = found.ending(&opus, &tx.read_athanor(&grant))?;
            if let Leave::Asked(card) = opus.sanctum.cards().turn(tx, &op, about)? {
                return Ok(WebhookDeleteAnswer::Asked { card });
            }
            triggers::end(&opus, tx, &grant, webhook)?;
            Ok(WebhookDeleteAnswer::Deleted { webhook })
        });
        ended.await
    }
}

#[cfg(test)]
mod tests {
    use sanctum::MacScheme;

    use super::*;
    use crate::triggers::tests::Home;

    /// What the teller found signed is held to the standing whose secret
    /// signed it, to the very body, and to what that standing is by the time
    /// it is taken.
    #[tokio::test]
    async fn what_was_signed_is_taken_as_it_was_signed_and_while_its_webhook_acts() {
        let home = Home::open().await;
        let id = home.webhook().await;
        let given = PresentedMac::new(vec![0; MAC_BYTES]);
        let signed = async |body: &str| {
            let custody = home.sanctum.custody();
            let verified = custody.verify(id, MacScheme::HmacSha256, body.as_bytes(), &given);
            verified.await.unwrap()
        };
        let claims = async |body: &str, verified: Verified| {
            let request = Request {
                headers: Vec::new(),
                body: body.to_owned(),
                id: "req_1".to_owned(),
                received_at: 1,
            };
            let webhook = home.among(move |rows| Ok(find(rows, id)?)).await;
            let delivery = Delivery::of(webhook.unwrap(), "one", &request);
            let opus = home.opus.clone();
            let claimed = home
                .store()
                .write(Lane::Normal, move |tx| delivery.claim(&opus, tx, &verified));
            claimed.await.unwrap()
        };
        let another = claims("{\"sum\":2}", signed("{\"sum\":1}").await).await;
        assert!(matches!(another, Claimed::Gone));
        let verified = signed("{}").await;
        assert!(matches!(
            claims("{}", signed("{}").await).await,
            Claimed::New(Some(_))
        ));
        assert!(matches!(
            claims("{}", signed("{}").await).await,
            Claimed::Already
        ));
        // It was paused while the teller looked.
        let (opus, athanor) = (home.opus.clone(), home.athanor());
        let paused = home.store().write(Lane::Control, move |tx| {
            triggers::pause(&opus, tx, &arca::testkit::athanor(tx, athanor), id)
        });
        paused.await.unwrap();
        assert!(matches!(claims("{}", verified).await, Claimed::Gone));
    }
}
