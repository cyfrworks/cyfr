// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The teller's client against the teller itself: the program that is
//! shipped, over its own socket and as a user of its own (`teller.rs`).
//! What a teller does frame by frame when it breaks, falls silent or fills
//! up is `teller_socket.rs`'s, which has one that does as it is told.

mod account;
mod crowd;
mod teller;

use std::net::{SocketAddr, SocketAddrV4};
use std::time::Duration;

use prima::dest::{Destination, HostPattern, Method, Scheme};
use prima::locus::host_api::CallFields;
use prima::locus::worker::Attempt;
use prima::placement::Placement;
use prima::teller::{
    Answer, Binding, CredentialKind, Envelope, Held, IntakeKey, MAX_IN_FLIGHT_BYTES, OauthBinding,
    Opening, RequestHead, SendLimits, SessionOwner, Template, Variable,
};
use prima::{
    Activation, AthanorId, Class, EntryId, Generation, HomeId, Mark, Refusal, RunId, StandingId,
    b64,
};
use sanctum::testing::recipient::{Locus, Reads, seal_as_a_browser};
use sanctum::testing::{FakeKept, Listed, custody as jobs};
use sanctum::{
    Attach, Custody, GrantCode, GrantStep, MacScheme, PresentedMac, Raw, Reader, Recipient, Source,
    Upgrade,
};
use teller::{Authority, LOCI, Teller, UPSTREAM, locus, own_address};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{TcpListener, TcpStream};

const OPENING: Generation = Generation::FIRST;

fn home() -> HomeId {
    HomeId::mint([1; 10])
}

fn opening(generation: Generation) -> Option<Opening> {
    Some(Opening {
        activation: Activation::mint(1, [1; 10]),
        generation,
        authority_rev: 0,
    })
}

/// A teller that serves the home's first opening.
struct Rig {
    teller: Teller,
    intake: IntakeKey,
}

impl Rig {
    async fn start(roots: &[&str]) -> Self {
        let teller = Teller::start(roots);
        let custody = Custody::new(&teller.socket());
        let floor = custody.hello(home(), opening(OPENING)).await.unwrap();
        assert_eq!(floor.floor, None);
        Self {
            teller,
            intake: floor.intake,
        }
    }

    fn custody(&self) -> Custody {
        Custody::new(&self.teller.socket())
    }

    /// A client whose home keeps this.
    fn keeping(&self, kept: FakeKept) -> Custody {
        let custody = self.custody();
        jobs::keeps(&custody, kept);
        custody
    }

    /// `document` on its way from a browser into the teller's keeping.
    async fn hold(&self, binding: &Binding, document: &str) -> Held {
        let sealed = seal_as_a_browser(&self.intake, binding, document);
        let custody = self.custody();
        let kept = jobs::seal(&custody, OPENING, binding.clone(), sealed);
        Held {
            binding: Box::new(binding.clone()),
            envelope: kept.await.unwrap(),
        }
    }
}

/// A binding to `UPSTREAM` over plain HTTP at `port`, which it says itself.
fn binding(kind: CredentialKind, port: u16) -> Binding {
    Binding {
        home: home(),
        athanor: AthanorId::mint(1, [2; 10]),
        entry: EntryId::mint(1, [3; 10]),
        revision: 1,
        kind,
        destination: Destination {
            hosts: vec![HostPattern::parse(UPSTREAM).unwrap()],
            scheme: Scheme::Http,
            port,
            methods: vec![Method::Get, Method::Post],
            paths: Vec::new(),
        },
        placement: Some(Placement::declared(match kind {
            CredentialKind::Chat => "socket /d/token + authorization: Bot {}",
            _ => "authorization: Bearer {}",
        })),
        disclosable: false,
        oauth: None,
    }
}

fn disclosable(binding: Binding) -> Binding {
    Binding {
        disclosable: true,
        ..binding
    }
}

fn named(refusal: &Refusal) -> (Class, &str) {
    (refusal.class, refusal.reason.as_str())
}

fn refused<T>(came_to: Result<T, Refusal>) -> (Class, String) {
    let why = came_to.map(drop).unwrap_err();
    (why.class, why.reason.as_str().to_owned())
}

fn because(class: Class, reason: &str) -> (Class, String) {
    (class, reason.to_owned())
}

fn pieces(pieces: impl IntoIterator<Item = Raw>) -> Source<Raw> {
    Source::new(Listed(pieces.into_iter().collect()))
}

async fn read(body: &mut Source<Result<Vec<u8>, Refusal>>) -> String {
    let mut read = Vec::new();
    while let Some(piece) = body.next().await {
        read.extend(piece.unwrap());
    }
    String::from_utf8(read).unwrap()
}

#[tokio::test]
async fn a_floor_only_rises_and_is_one_homes() {
    let teller = Teller::start(&[]);
    let custody = Custody::new(&teller.socket());
    let generation = |n| Generation::new(n).unwrap();
    let floor = async |home, opening| Ok((custody.hello(home, opening).await?).floor);

    assert_eq!(floor(home(), None).await, Ok(None));
    assert_eq!(floor(home(), opening(generation(7))).await, Ok(None));
    assert_eq!(floor(home(), None).await, Ok(Some(Mark::of(generation(7)))));
    let stale = because(Class::NotOwner, "stale_generation");
    assert_eq!(refused(floor(home(), opening(generation(6))).await), stale);
    let another = because(Class::Internal, "teller_of_another_home");
    assert_eq!(refused(floor(HomeId::mint([9; 10]), None).await), another);

    // Every other job is of an opening too.
    let intake = custody.hello(home(), None).await.unwrap().intake;
    let binding = binding(CredentialKind::ApiKey, 80);
    let sealed = || seal_as_a_browser(&intake, &binding, r#"{"value":"sk-1"}"#);
    let old = jobs::seal(&custody, generation(6), binding.clone(), sealed()).await;
    assert_eq!(refused(old), stale);
    let now = jobs::seal(&custody, generation(8), binding.clone(), sealed()).await;
    assert!(now.is_ok());
}

/// RFC 4231's second case: a key, what is signed and its HMAC-SHA-256.
const SHARED: &str = "Jefe";
const SIGNED: &[u8] = b"what do ya want for nothing?";
const SIGNATURE: &str = "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843";

fn unhex(text: &str) -> Vec<u8> {
    let digits = text.as_bytes().chunks(2);
    digits
        .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
        .collect()
}

#[tokio::test]
async fn a_secret_is_kept_and_read_by_nobody_it_was_not_sealed_for() {
    let rig = Rig::start(&[]).await;
    let custody = rig.custody();
    let wide = disclosable(binding(CredentialKind::ApiKey, 80));
    let held = rig.hold(&wide, r#"{"value":"sk-canary-1"}"#).await;

    // What was shown when it was sealed is what it is kept for.
    let sealed = seal_as_a_browser(&rig.intake, &wide, r#"{"value":"sk-canary-1"}"#);
    let other = jobs::seal(
        &custody,
        OPENING,
        Binding {
            revision: 2,
            ..wide.clone()
        },
        sealed,
    );
    let mismatch = because(Class::InvalidArgument, "binding_mismatch");
    assert_eq!(refused(other.await), mismatch);

    // Sealed again for less, and never for more.
    let mut narrow = Binding {
        revision: 2,
        disclosable: false,
        ..wide.clone()
    };
    narrow.destination.methods = vec![Method::Post];
    let narrowed = jobs::rewrap(&custody, OPENING, held.clone(), narrow.clone()).await;
    let narrowed = Held {
        binding: Box::new(narrow),
        envelope: narrowed.unwrap(),
    };
    assert_ne!(narrowed.envelope, held.envelope);
    let widened = Binding {
        revision: 3,
        ..wide.clone()
    };
    let widened = jobs::rewrap(&custody, OPENING, narrowed.clone(), widened).await;
    assert_eq!(
        refused(widened),
        because(Class::Forbidden, "binding_widened")
    );

    let reads = Reads::new();
    let call = CallFields {
        attempt: Attempt {
            athanor_id: format!("{}/{}", wide.home, wide.athanor),
            execution_id: format!("{}/{}", wide.home, RunId::mint(1, [1; 10])),
            attempt: "att_1".to_owned(),
            fence: OPENING.get(),
            generation: OPENING.get(),
            service: "wrk_1".to_owned(),
        },
        boot: "boot_1".to_owned(),
        runner: "run_1".to_owned(),
        member: "cyfr@10.0.0.1".to_owned(),
        ts: 1,
        nonce: "n_1".to_owned(),
    };
    let unvouched = Recipient::Runner {
        key: reads.key(),
        call: Box::new(call),
    };
    let runner = locus().vouches_for(unvouched.clone());
    let mut later = unvouched.clone();
    if let Recipient::Runner { call, .. } = &mut later {
        call.attempt.generation += 1;
    }
    let value = |held: &Held, field: &str| jobs::disclosing(OPENING, held, field, &reader());
    let disclosed = custody.disclose(vec![value(&held, "value")], runner.clone());
    let sealed = disclosed.await.unwrap();
    let opened = reads.opens(home(), &runner, &sealed);
    assert_eq!(opened.as_deref(), Some(&b"sk-canary-1"[..]));

    // To a key that the home's Locus did not sign for nothing is sealed, nor
    // to any while nobody says who that is.
    let nobodys = because(Class::Forbidden, "recipient_refused");
    let asked = custody.disclose(vec![value(&held, "value")], unvouched);
    assert_eq!(refused(asked.await), nobodys);
    // Nor to one of another opening of the home's, though the Locus did.
    let later = locus().vouches_for(later);
    let asked = custody.disclose(vec![value(&held, "value")], later);
    assert_eq!(refused(asked.await), nobodys);
    let loci = rig.teller.shared.join(LOCI);
    std::fs::rename(&loci, loci.with_extension("gone")).unwrap();
    let asked = custody.disclose(vec![value(&held, "value")], runner.clone());
    assert_eq!(refused(asked.await), nobodys);
    std::fs::rename(loci.with_extension("gone"), &loci).unwrap();

    // The narrowed one is disclosed no more, and no other field is there.
    let never = custody.disclose(vec![value(&narrowed, "value")], runner.clone());
    let never = refused(never.await);
    assert_eq!(never, because(Class::Forbidden, "not_disclosable"));
    let absent = custody.disclose(vec![value(&held, "id")], runner);
    let absent = refused(absent.await);
    assert_eq!(absent, because(Class::InvalidArgument, "field_absent"));

    // A session's environment, of two values at once.
    let bundle = disclosable(binding(CredentialKind::Bundle, 80));
    let bundle = rig.hold(&bundle, r#"{"id":"AKIA","key":"s3cr3t"}"#).await;
    let owner = SessionOwner {
        athanor: wide.athanor,
        server: "mcp_1".to_owned(),
        generation: OPENING.get(),
        epoch: 7,
        boot: "bb_1".to_owned(),
    };
    let session = |owner: &SessionOwner| {
        locus().vouches_for(Recipient::Session {
            key: reads.key(),
            service: Locus::NAME.to_owned(),
            owner: owner.clone(),
            programs: [(
                "fetch".to_owned(),
                [
                    ("KEY".to_owned(), Variable::Value(0)),
                    ("ID".to_owned(), Variable::Value(1)),
                ]
                .into(),
            )]
            .into(),
        })
    };
    let values = |owner: &SessionOwner| {
        let reader = Reader::Session(owner.clone());
        let value = |field: &str| jobs::disclosing(OPENING, &bundle, field, &reader);
        vec![value("key"), value("id")]
    };
    let sealed = custody.disclose(values(&owner), session(&owner)).await;
    let opened = reads.opens(home(), &session(&owner), &sealed.unwrap());
    assert_eq!(
        opened.unwrap(),
        br#"{"fetch":{"ID":"AKIA","KEY":"s3cr3t"}}"#
    );
    let theirs = SessionOwner {
        athanor: AthanorId::mint(1, [8; 10]),
        ..owner
    };
    let theirs = custody.disclose(values(&theirs), session(&theirs));
    let theirs = refused(theirs.await);
    assert_eq!(theirs, because(Class::Forbidden, "recipient_refused"));

    // A sender's signature, under the secret it shares with a standing.
    let shared = binding(CredentialKind::Signing, 80);
    let signing = rig
        .hold(&shared, &format!(r#"{{"value":"{SHARED}"}}"#))
        .await;
    let custody = rig.keeping(FakeKept {
        signing,
        ..FakeKept::default()
    });
    let standing = StandingId::mint(1, [3; 10]);
    let verify = async |body: &[u8], given: Vec<u8>| {
        let given = PresentedMac::new(given);
        let verified = custody.verify(standing, MacScheme::HmacSha256, body, &given);
        verified.await.map(|it| it.standing())
    };
    assert_eq!(verify(SIGNED, unhex(SIGNATURE)).await, Ok(standing));
    let forged = because(Class::Unauthenticated, "signature_refused");
    assert_eq!(refused(verify(b"another", unhex(SIGNATURE)).await), forged);
    let short = unhex(SIGNATURE)[..16].to_vec();
    assert_eq!(refused(verify(SIGNED, short).await), forged);
    // A credential of another kind signs nothing.
    let custody = rig.keeping(FakeKept {
        signing: held,
        ..FakeKept::default()
    });
    let given = PresentedMac::new(unhex(SIGNATURE));
    let other = custody.verify(standing, MacScheme::HmacSha256, SIGNED, &given);
    assert_eq!(
        refused(other.await),
        because(Class::Forbidden, "kind_refused")
    );
}

fn reader() -> Reader {
    Reader::Attempt {
        run: RunId::mint(1, [1; 10]),
        attempt: OPENING,
    }
}

/// The most masks and sockets a teller has open at once (`teller.md` §3.1).
const MAX_SESSIONS: usize = 256;

#[tokio::test]
async fn what_was_disclosed_is_masked_wherever_it_is_written() {
    const SECRET: &str = "sk-canary-0123456789";
    let rig = Rig::start(&[]).await;
    let key = disclosable(binding(CredentialKind::ApiKey, 80));
    let held = rig.hold(&key, &format!(r#"{{"value":"{SECRET}"}}"#)).await;
    let custody = rig.keeping(FakeKept {
        disclosed: vec![held],
        ..FakeKept::default()
    });
    let masked = async |raw: Vec<Raw>| {
        let mut out = custody.mask(reader(), pieces(raw)).await.unwrap();
        read(&mut out.masked).await
    };
    let data = |text: &str| Raw::Data(text.as_bytes().to_vec());

    // Split at every place there is, and encoded.
    for at in 1..SECRET.len() {
        let (before, after) = SECRET.split_at(at);
        let split = vec![data(&format!("a {before}")), data(&format!("{after} b"))];
        assert_eq!(masked(split).await, "a [REDACTED] b", "at {at}");
    }
    let encoded = b64::encode_url(SECRET.as_bytes());
    assert_eq!(masked(vec![data(&encoded)]).await, "[REDACTED]");
    // The beginning of it is told where the whole ends, and not where what
    // was written stops short.
    let begun = || data("a sk-canary");
    assert_eq!(masked(vec![begun()]).await, "a sk-canary");
    let cut = masked(vec![begun(), Raw::Cut]).await;
    assert!(!cut.contains("sk-canary"), "{cut}");

    // Far more than is in flight at once, with one across every seam.
    let filler = "x".repeat(40_000);
    let half = SECRET.len() / 2;
    let count = 4 * MAX_IN_FLIGHT_BYTES / filler.len();
    let piece = format!("{}{filler}{}", &SECRET[half..], &SECRET[..half]);
    let long = masked(vec![data(&piece); count]).await;
    assert!(!long.contains(SECRET));
    assert_eq!(long.matches("[REDACTED]").count(), count - 1);
    assert_eq!(long.matches(&filler).count(), count);

    // As many are open as may be, and one that ends makes room.
    let mut open = Vec::new();
    for _ in 0..MAX_SESSIONS {
        let stays = std::future::pending::<Option<Raw>>;
        open.push(
            custody
                .mask(reader(), Source::new(Asks(stays)))
                .await
                .unwrap(),
        );
    }
    let busy = because(Class::RateLimited, "teller_busy");
    assert_eq!(refused(custody.mask(reader(), pieces([])).await), busy);
    drop(open.pop());
    let began = std::time::Instant::now();
    while let Err(why) = custody.mask(reader(), pieces([])).await {
        assert_eq!(named(&why), (Class::RateLimited, "teller_busy"));
        assert!(began.elapsed() < Duration::from_secs(5));
    }

    // What nobody was disclosed is masked for nobody.
    let secret = binding(CredentialKind::ApiKey, 80);
    let secret = rig.hold(&secret, r#"{"value":"sk-2"}"#).await;
    let custody = rig.keeping(FakeKept {
        disclosed: vec![secret],
        ..FakeKept::default()
    });
    let never = refused(custody.mask(reader(), pieces([])).await);
    assert_eq!(never, because(Class::Forbidden, "not_disclosable"));
}

/// Items made by asking.
struct Asks<F>(F);

impl<T, F, W> sanctum::Items<T> for Asks<F>
where
    F: Fn() -> W + Send,
    W: Future<Output = Option<T>> + Send + 'static,
{
    fn next(&mut self) -> prima::task::BoxFuture<'_, Option<T>> {
        Box::pin((self.0)())
    }
}

fn request(scheme: &str, port: u16, address: SocketAddr, body: &str) -> Attach {
    Attach {
        line: prima::digest::Digest::of(b"the leave says which"),
        head: RequestHead {
            method: Method::Post,
            url: format!("{scheme}://{UPSTREAM}:{port}/v1/chat"),
            headers: Vec::new(),
        },
        address,
        limits: SendLimits {
            request_bytes: 1024,
            response_bytes: 1024,
            timeout_ms: 10_000,
        },
        body: body.as_bytes().to_vec(),
    }
}

fn answer(status: &str, body: &str) -> String {
    let length = body.len();
    format!("HTTP/1.1 {status}\r\ncontent-length: {length}\r\nconnection: close\r\n\r\n{body}")
}

/// An address of this machine's that nobody listens at.
async fn free_address() -> (SocketAddr, SocketAddrV4) {
    let free = TcpListener::bind((own_address(), 0)).await.unwrap();
    let address = free.local_addr().unwrap();
    let SocketAddr::V4(at) = address else {
        panic!("{address}")
    };
    (address, at)
}

#[tokio::test]
async fn a_request_goes_out_over_tls_with_its_credential_and_comes_back_without() {
    const SECRET: &str = "sk-canary-0123456789";
    let authority = Authority::new();
    let rig = Rig::start(&[&authority.root()]).await;
    // For the server that is started below.
    let (address, at) = free_address().await;
    let mut https = binding(CredentialKind::ApiKey, address.port());
    https.destination.scheme = Scheme::Https;
    let held = rig
        .hold(&https, &format!(r#"{{"value":"{SECRET}"}}"#))
        .await;
    let custody = rig.custody();
    let send = async |attach: Attach| {
        let allowed = jobs::allowed(OPENING, &held);
        jobs::sends(&custody, allowed, attach).await
    };
    let to = |address| request("https", https.destination.port, address, "{}");

    // Not to an address that is never dialed, nor past what it is bound to.
    let loopback = SocketAddr::from(([127, 0, 0, 1], address.port()));
    let never = because(Class::Forbidden, "address_refused");
    assert_eq!(refused(send(to(loopback)).await), never);
    let mut elsewhere = to(address);
    elsewhere.head.url = "https://other.example/".to_owned();
    let outside = because(Class::Forbidden, "destination_mismatch");
    assert_eq!(refused(send(elsewhere).await), outside);
    let nobody = because(Class::Unavailable, "connect_failed");
    assert_eq!(refused(send(to(address)).await), nobody);

    let mut server = authority.serves(at, 1);
    let echo = answer("200 OK", &format!("you sent Bearer {SECRET}."));
    let served = tokio::task::spawn_blocking(move || server.answers(&echo));
    let sent = send(request("https", at.port(), address, "ping"));
    let mut sent = sent.await.unwrap();
    assert_eq!(sent.status, 200);
    assert_eq!(read(&mut sent.body).await, "you sent Bearer [REDACTED].");
    let came = served.await.unwrap();
    assert!(came.starts_with("POST /v1/chat HTTP/1.1\r\n"), "{came}");
    let placed = format!("authorization: Bearer {SECRET}\r\n");
    assert!(came.contains(&placed), "{came}");
}

/// A request's head and body: its length is said, or it comes in chunks,
/// which are left as they are.
async fn taken(stream: &mut TcpStream) -> String {
    let mut came = String::new();
    loop {
        let mut piece = [0; 4096];
        let read = stream.read(&mut piece).await.unwrap();
        assert!(read > 0, "it hung up: {came}");
        came.push_str(std::str::from_utf8(&piece[..read]).unwrap());
        let Some((head, body)) = came.split_once("\r\n\r\n") else {
            continue;
        };
        let length = head
            .lines()
            .find_map(|line| line.strip_prefix("content-length: "));
        let is_whole = match length {
            Some(length) => body.len() == length.parse::<usize>().unwrap(),
            None => !head.contains("chunked") || body.ends_with("0\r\n\r\n"),
        };
        if is_whole {
            return came;
        }
    }
}

#[tokio::test]
async fn an_account_is_connected_and_renewed_at_its_provider() {
    let authority = Authority::new();
    let rig = Rig::start(&[&authority.root()]).await;
    // A token endpoint is asked over TLS and no other way.
    let (address, at) = free_address().await;
    let oauth = |kind| {
        let mut binding = disclosable(binding(kind, address.port()));
        binding.destination.scheme = Scheme::Https;
        binding.oauth = Some(OauthBinding {
            token_endpoint: format!("https://{UPSTREAM}:{}/token", address.port()),
            client_id: "client-1".to_owned(),
        });
        binding
    };
    let client = oauth(CredentialKind::OauthClient);
    let client = rig.hold(&client, r#"{"client_secret":"GOCSPX-1"}"#).await;
    let mut provider = authority.serves(at, 4);
    let served = tokio::task::spawn_blocking(move || {
        let says = [
            (
                "200 OK",
                r#"{"access_token":"ya29.first","refresh_token":"1//r","expires_in":3600,"scope":"mail.read"}"#,
            ),
            ("200 OK", r#"{"access_token":"ya29.second"}"#),
            ("400 Bad Request", r#"{"error":"invalid_grant"}"#),
            ("503 Service Unavailable", ""),
        ];
        says.map(|(status, body)| provider.answers(&answer(status, body)))
    });

    let account = oauth(CredentialKind::Oauth);
    let entry = account.entry;
    let mut kept = FakeKept {
        client,
        account: Held {
            binding: Box::new(account.clone()),
            envelope: Envelope(String::new()),
        },
        ..FakeKept::default()
    };
    let step =
        async |kept: &FakeKept, step| jobs::exchange(&rig.keeping(kept.clone()), entry, step).await;
    let begin = GrantStep::Begin;
    let Ok((Answer::Begun { attempt, challenge }, None)) = step(&kept, begin).await else {
        panic!("it is begun")
    };
    assert_eq!(b64::decode_url(&challenge).unwrap().len(), 32);
    kept.attempt = attempt;

    let trade = async |kept: &FakeKept, address| {
        let code = GrantCode("4/0A".to_owned());
        jobs::trade(&rig.keeping(kept.clone()), kept, code, address).await
    };
    let loopback = SocketAddr::from(([127, 0, 0, 1], address.port()));
    let never = because(Class::Forbidden, "address_refused");
    assert_eq!(refused(trade(&kept, loopback).await), never);
    let (granted, binding) = trade(&kept, address).await.unwrap();
    let Answer::Granted {
        envelope,
        expires_at,
        scopes,
    } = granted
    else {
        panic!("{granted:?}")
    };
    assert_eq!(binding, Some(account.clone()));
    assert!(expires_at.is_some());
    assert_eq!(scopes, Some(vec!["mail.read".to_owned()]));
    kept.account.envelope = envelope;

    // Asked twice with one envelope, the provider is asked once.
    let revision = account.revision;
    let refresh = || GrantStep::Refresh { revision, address };
    let renewed = step(&kept, refresh()).await.unwrap();
    assert_eq!(step(&kept, refresh()).await.unwrap(), renewed);
    let (Answer::Granted { envelope, .. }, Some(next)) = renewed else {
        panic!("{renewed:?}")
    };
    assert_eq!(next.revision, account.revision + 1);
    kept.account = Held {
        binding: Box::new(next),
        envelope,
    };
    // What it was renewed to opens under the binding it was said to be
    // sealed for: what is masked is that very token.
    let custody = rig.keeping(FakeKept {
        disclosed: vec![kept.account.clone()],
        ..FakeKept::default()
    });
    let raw = pieces([Raw::Data(b"ya29.first ya29.second".to_vec())]);
    let mut masked = custody.mask(reader(), raw).await.unwrap();
    assert_eq!(read(&mut masked.masked).await, "ya29.first [REDACTED]");

    // The provider says no, and then nothing of use: it may have taken the
    // token it was asked with, and the teller says so however often it is
    // asked.
    let no = because(Class::SetupRequired, "grant_refused");
    assert_eq!(refused(step(&kept, refresh()).await), no);
    let unknown = because(Class::Uncertain, "send_uncertain");
    assert_eq!(refused(step(&kept, refresh()).await), unknown);
    assert_eq!(refused(step(&kept, refresh()).await), unknown);
    let asked = served.await.unwrap();
    assert!(asked[0].contains("code=4%2F0A") && asked[0].contains("code_verifier="));
    assert!(asked[1].contains("refresh_token=1%2F%2Fr"), "{}", asked[1]);
}

/// A server's text frame.
fn text(said: &str) -> Vec<u8> {
    [&[0x81, u8::try_from(said.len()).unwrap()], said.as_bytes()].concat()
}

/// The text of the next frame of a client's.
async fn message(stream: &mut TcpStream) -> String {
    let mut head = [0; 2];
    stream.read_exact(&mut head).await.unwrap();
    assert_eq!((head[0], head[1] & 0x80), (0x81, 0x80));
    let mut rest = vec![0; 4 + usize::from(head[1] & 0x7f)];
    stream.read_exact(&mut rest).await.unwrap();
    let (key, said) = rest.split_at(4);
    let said = said.iter().zip(key.iter().cycle());
    String::from_utf8(said.map(|(byte, key)| byte ^ key).collect()).unwrap()
}

const OPENED: &str = "HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\n\
                      upgrade: websocket\r\nsec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n";

#[tokio::test]
async fn a_bot_signs_in_over_a_socket_and_its_token_never_comes_back() {
    const TOKEN: &str = "MTk4.canary-token";
    let rig = Rig::start(&[]).await;
    let platform = TcpListener::bind((own_address(), 0)).await.unwrap();
    let address = platform.local_addr().unwrap();
    let bot = binding(CredentialKind::Chat, address.port());
    let bot = rig.hold(&bot, &format!(r#"{{"value":"{TOKEN}"}}"#)).await;
    let upgrade = |address| {
        let header = |name: &str, value: &str| (name.to_owned(), value.to_owned());
        Upgrade {
            head: RequestHead {
                method: Method::Get,
                url: format!("http://{UPSTREAM}:{}/?v=10", bot.binding.destination.port),
                headers: vec![
                    header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="),
                    header("sec-websocket-version", "13"),
                ],
            },
            address,
            message: Template::parse(r#"{"op":2,"d":{"token":"{}"}}"#).unwrap(),
            timeout_ms: 10_000,
        }
    };
    let served = tokio::spawn(async move {
        let mut said = Vec::new();
        for _ in 0..2 {
            let (mut stream, _) = platform.accept().await.unwrap();
            assert!(!taken(&mut stream).await.contains(TOKEN));
            stream.write_all(OPENED.as_bytes()).await.unwrap();
            stream.write_all(&text("hello")).await.unwrap();
            said.push(message(&mut stream).await);
            if said.len() == 1 {
                said.push(message(&mut stream).await);
                // Until the home ends its side, and a word after.
                assert_eq!(stream.read(&mut [0; 9]).await.unwrap(), 0);
                stream.write_all(&text("bye")).await.unwrap();
            } else {
                stream.write_all(&text(TOKEN)).await.unwrap();
                assert_eq!(stream.read(&mut [0; 9]).await.unwrap_or(0), 0);
            }
        }
        // And one it does not open.
        let (mut stream, _) = platform.accept().await.unwrap();
        taken(&mut stream).await;
        let no = answer("403 Forbidden", "");
        stream.write_all(no.as_bytes()).await.unwrap();
        said
    });

    let custody = rig.custody();
    let open = async |upgrade| {
        let allowed = jobs::allowed(OPENING, &bot);
        custody.socket(allowed, upgrade).await
    };
    let loopback = SocketAddrV4::new([127, 0, 0, 1].into(), address.port());
    let never = because(Class::Forbidden, "address_refused");
    assert_eq!(refused(open(upgrade(loopback.into())).await), never);
    let mut nowhere = upgrade(address);
    nowhere.message = Template::parse(r#"{"op":2,"d":{"token":{}}}"#).unwrap();
    let no_place = because(Class::InvalidArgument, "template_refused");
    assert_eq!(refused(open(nowhere).await), no_place);

    let hello = text("hello");
    let exactly = async |socket: &mut sanctum::Relayed, bytes: usize| {
        let mut came = Vec::new();
        while came.len() < bytes {
            came.extend(socket.next().await.unwrap().unwrap());
        }
        came
    };
    let mut socket = open(upgrade(address)).await.unwrap();
    assert_eq!(socket.status, 101);
    assert_eq!(exactly(&mut socket, hello.len()).await, hello);
    socket.inject().await.unwrap();
    // A frame of the home's own, whose key is nothing.
    let beat = [&[0x81, 0x84, 0, 0, 0, 0], b"beat".as_slice()].concat();
    socket.send(beat).await.unwrap();
    socket.end().await.unwrap();
    assert_eq!(exactly(&mut socket, 5).await, text("bye"));
    assert_eq!(socket.next().await, None);

    // A platform that says the token back is hung up on. The message went
    // out by then, so nobody is told more than that.
    let mut echoed = open(upgrade(address)).await.unwrap();
    echoed.inject().await.unwrap();
    let mut came = Vec::new();
    let why = loop {
        match echoed.next().await.unwrap() {
            Ok(bytes) => came.extend(bytes),
            Err(why) => break why,
        }
    };
    assert_eq!(named(&why), (Class::Uncertain, "send_uncertain"));
    assert!(!String::from_utf8_lossy(&came).contains(TOKEN));

    let mut closed = open(upgrade(address)).await.unwrap();
    assert_eq!((closed.status, closed.next().await), (403, None));
    let identify = format!(r#"{{"op":2,"d":{{"token":"{TOKEN}"}}}}"#);
    let said = served.await.unwrap();
    assert_eq!(said, [identify.as_str(), "beat", identify.as_str()]);
}
