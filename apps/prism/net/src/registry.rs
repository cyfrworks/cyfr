// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the account service is asked as somebody is new, beside their log
//! (`directory`): the terms, whose a name is, and the two requests that the
//! host signs. All of it is asked at the service's own host, whatever it names
//! itself, and a signed request is sent once: after an answer that was lost,
//! whose the name is then says what became of it.

use hyper::StatusCode;
use hyper::header::{HeaderMap, RETRY_AFTER};
use prism_host::making::{Answered, Question};
use prism_host::prima::identity::Identifier;
use prism_host::prima::identity::directory::{
    MAX_NAME_BYTES, Name, holder, holder_path, is_nameless,
};
use prism_host::prima::identity::registry::{
    MAX_OFFER_BYTES, MAX_TERMS_BYTES, OFFER_PATH, Offered, Refused, Signed, Terms, Undone,
    Unoffered,
};

use crate::directory::Service;
use crate::http::{Answer, As};
use crate::{JSON, WORD};

/// The longest that somebody is told to wait: a day, over which an account's
/// changes are counted.
const MAX_WAIT_S: u64 = 24 * 60 * 60;

/// After how many seconds a service that was asked too often may be asked
/// again, where its answer says so.
pub(crate) fn wait(headers: &HeaderMap) -> Option<u64> {
    let said = headers.get(RETRY_AFTER)?.to_str().ok()?;
    let is_number = said.bytes().all(|byte| byte.is_ascii_digit());
    let seconds = said.parse().ok().filter(|_| is_number)?;
    (1..=MAX_WAIT_S).contains(&seconds).then_some(seconds)
}

/// Why `answer` of a registry's is none that something was done. One of 500 and
/// above is never certain, whatever it says.
fn undone(answer: &Answer) -> Undone<Refused> {
    let refuses = answer.status.is_client_error();
    match Refused::read(&answer.body).filter(|_| refuses) {
        Some(Refused::TooOften) => Undone::TooOften(wait(&answer.headers)),
        Some(why) => Undone::Refused(why),
        None => Undone::Nothing,
    }
}

impl Service {
    /// What comes of a question that the host has as an account is made.
    pub(crate) async fn answers(&self, question: Question) -> Answered {
        match question {
            Question::Terms => Answered::Terms(self.terms().await),
            Question::Holder(name) => Answered::Holder(self.holder(&name).await),
            Question::Registers { account, entry } => {
                Answered::Wrote(self.registers(&account, &entry).await)
            }
            Question::Appends { account, entry } => {
                Answered::Wrote(self.appends(&account, &entry).await)
            }
            Question::Does(signed) => Answered::Did(self.does(*signed).await),
        }
    }

    /// The terms that somebody new accepts.
    pub(crate) async fn terms(&self) -> Result<Terms, Undone<Unoffered>> {
        let offered = self.says(OFFER_PATH, MAX_OFFER_BYTES).await?;
        let offered = match Offered::read(&offered, &self.directory) {
            Err(Unoffered::Unread) => return Err(Undone::Nothing),
            read => read.map_err(Undone::Refused)?,
        };
        let text = self.says(&offered.path, MAX_TERMS_BYTES).await?;
        Terms::read(&text, offered.version).ok_or(Undone::Nothing)
    }

    /// What is at `path`, where it is answered.
    async fn says<W>(&self, path: &str, bytes: usize) -> Result<Vec<u8>, Undone<W>> {
        let answer = self.asks(path, bytes).await.ok_or(Undone::Nothing)?;
        if answer.status == StatusCode::OK {
            return Ok(answer.body);
        }
        Err(match undone(&answer) {
            Undone::TooOften(wait) => Undone::TooOften(wait),
            Undone::Refused(_) | Undone::Nothing => Undone::Nothing,
        })
    }

    /// Whose `name` is, and none where it is free.
    pub(crate) async fn holder(&self, name: &Name) -> Result<Option<Identifier>, Undone<Refused>> {
        let answer = self.asks(&holder_path(name), MAX_NAME_BYTES).await;
        let answer = answer.ok_or(Undone::Nothing)?;
        match answer.status {
            StatusCode::OK => {
                let holder = holder(&answer.body, name, &self.directory);
                holder.map(Some).ok_or(Undone::Nothing)
            }
            StatusCode::NOT_FOUND if is_nameless(&answer.body) => Ok(None),
            _ => Err(undone(&answer)),
        }
    }

    /// Has the registry do what was `signed`.
    pub(crate) async fn does(&self, signed: Signed) -> Result<(), Undone<Refused>> {
        let (request, bytes) = signed.into_parts();
        let to = (request.path(), As::Nobody);
        let answer = self.way.posts(to, (JSON, bytes), Vec::new(), WORD).await;
        let answer = answer.ok_or(Undone::Nothing)?;
        if answer.status.is_success() {
            return request
                .is_done(&answer.body)
                .then_some(())
                .ok_or(Undone::Nothing);
        }
        Err(undone(&answer))
    }
}

/// What comes of it where there is no way to the account service.
pub(crate) fn unasked(question: &Question) -> Answered {
    match question {
        Question::Terms => Answered::Terms(Err(Undone::Nothing)),
        Question::Holder(_) => Answered::Holder(Err(Undone::Nothing)),
        Question::Registers { .. } | Question::Appends { .. } => {
            Answered::Wrote(Err(Undone::Nothing))
        }
        Question::Does(_) => Answered::Did(Err(Undone::Nothing)),
    }
}

#[cfg(test)]
#[expect(
    clippy::disallowed_methods,
    reason = "a test's own service, which ends with its runtime"
)]
mod tests {
    use std::collections::{BTreeMap, VecDeque};
    use std::sync::{Arc, Mutex};

    use prism_host::prima::identity::directory::Unwritten;
    use prism_host::prima::identity::grammar::{Address, Home};
    use prism_host::prima::identity::registry::{LIFETIME_MS, Operation, Request};
    use prism_host::prima::identity::{Entry, Signature};
    use prism_host::prima::{b64, json};
    use tokio::io::{AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{TcpListener, TcpStream};
    use tokio::runtime::Handle;

    use super::*;
    use crate::dial::{Place, Trust};
    use crate::http::{Way, held};

    type Json = serde_json::Value;

    /// The account of `sign_up.json`, as it is made and sent.
    fn vectors() -> Json {
        let text = include_str!("../../../../contracts/vectors/sign_up.json");
        serde_json::from_str(text).unwrap()
    }

    fn text(json: &Json) -> &str {
        json.as_str().unwrap()
    }

    fn account(vectors: &Json) -> Identifier {
        Identifier::parse(text(&vectors["identifier"])).unwrap()
    }

    fn entry(text: &str) -> Entry {
        Entry::read(&json::read(text.as_bytes()).unwrap()).unwrap()
    }

    /// What is answered: a status, more of the head, and a body. None for a
    /// request that is read and not answered.
    type Says = Option<(u16, &'static str, String)>;

    /// An account service that answers what it was given, in its order.
    struct Fake {
        home: Home,
        says: Mutex<VecDeque<Says>>,
        /// Each request's first line, its type and its body.
        asked: Mutex<Vec<(String, String, String)>>,
    }

    impl Fake {
        async fn opens() -> Arc<Self> {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let fake = Arc::new(Self {
                home: Home::parse(&format!("http://localhost:{port}")).unwrap(),
                says: Mutex::default(),
                asked: Mutex::default(),
            });
            let serves = fake.clone();
            tokio::spawn(async move {
                while let Ok((stream, _)) = listener.accept().await {
                    let fake = serves.clone();
                    tokio::spawn(async move { fake.serves(stream).await });
                }
            });
            fake
        }

        async fn serves(&self, stream: TcpStream) -> std::io::Result<()> {
            let mut stream = BufReader::new(stream);
            loop {
                let mut head = Vec::new();
                while !head.ends_with(b"\r\n\r\n") {
                    head.push(stream.read_u8().await?);
                }
                let head = String::from_utf8(head).unwrap();
                let mut lines = head.lines();
                let line = lines.next().unwrap().trim_end_matches(" HTTP/1.1");
                let headers: BTreeMap<&str, &str> =
                    lines.filter_map(|it| it.split_once(": ")).collect();
                // Nobody says who they are, or where they come from.
                assert!(!headers.contains_key("cookie") && !headers.contains_key("origin"));
                let of = |name| headers.get(name).copied().unwrap_or_default().to_owned();
                let mut body = vec![0; of("content-length").parse().unwrap_or(0)];
                stream.read_exact(&mut body).await?;
                let body = String::from_utf8(body).unwrap();
                held(&self.asked).push((line.to_owned(), of("content-type"), body));
                let says = held(&self.says).pop_front().expect("one more was asked");
                let Some((status, more, body)) = says else {
                    return Ok(());
                };
                let length = body.len();
                let said = format!(
                    "HTTP/1.1 {status} Said\r\ncontent-length: {length}\r\n{more}\r\n{body}"
                );
                stream.write_all(said.as_bytes()).await?;
            }
        }

        fn service(&self) -> Service {
            let place = Place::of(&self.home, false).unwrap();
            let trust = Arc::new(Trust::of_the_system());
            Service {
                way: Way::to((place, None), trust, Handle::current()),
                directory: Address::parse(self.home.as_str()).unwrap(),
            }
        }

        fn says(&self, all: impl IntoIterator<Item = Says>) {
            held(&self.says).extend(all);
        }

        /// What was asked since this was asked last, each answer given.
        fn asked(&self) -> Vec<(String, String, String)> {
            assert!(held(&self.says).is_empty());
            std::mem::take(&mut *held(&self.asked))
        }

        fn lines(&self) -> Vec<String> {
            self.asked().into_iter().map(|it| it.0).collect()
        }

        fn offer(&self) -> String {
            let home = self.home.as_str();
            format!(
                r#"{{"directory":"{home}","registry":"{home}","policy":{{"version":"v1","url":"{home}/v1/legal/terms/v1"}}}}"#
            )
        }
    }

    fn says(status: u16, body: impl Into<String>) -> Says {
        Some((status, "", body.into()))
    }

    fn refuses(status: u16, more: &'static str, code: &str) -> Says {
        let body = format!(r#"{{"errors":[{{"code":"{code}","message":"no"}}]}}"#);
        Some((status, more, body))
    }

    const TERMS: &str = r##"{"name":"terms","title":"Terms","content_markdown":"# One"}"##;

    /// What is no word of an account service's, whatever was asked: a page of
    /// something else on the way, one that leads elsewhere, one that is too
    /// large, a refusal in an answer that none is given in, and none at all.
    fn nothing(large: usize) -> Vec<Says> {
        let refusal = r#"{"errors":[{"code":"SLUG_TAKEN","message":"no"}],"error":"gone"}"#;
        vec![
            None,
            says(200, "<html>"),
            says(200, refusal),
            says(302, refusal),
            says(502, refusal),
            says(503, refusal),
            says(500, r#"{"error":"capacity","exhausted":"identities"}"#),
            says(200, " ".repeat(large)),
            says(502, "Bad Gateway"),
            says(404, "<html>"),
            says(500, r#"{"error":"corrupt"}"#),
            says(503, r#"{"errors":[{"code":"UNAVAILABLE","message":"no"}]}"#),
            Some((302, "location: http://localhost:1/\r\n", String::new())),
            Some((307, "location: /elsewhere\r\n", String::new())),
        ]
    }

    #[tokio::test]
    async fn the_terms_are_the_services_own() {
        let fake = Fake::opens().await;
        let service = fake.service();
        fake.says([says(200, fake.offer()), says(200, TERMS)]);
        let terms = service.terms().await.unwrap();
        assert_eq!(
            (&*terms.version, &*terms.title, &*terms.text),
            ("v1", "Terms", "# One")
        );
        assert_eq!(
            fake.lines(),
            ["GET /account/config.json", "GET /v1/legal/terms/v1"]
        );

        // Nothing is asked where it leads elsewhere.
        let elsewhere = fake
            .offer()
            .replace("http://localhost:", "http://127.0.0.1:");
        let mut other = fake.offer();
        other = other.replace("/v1/legal", ".evil.example/v1/legal");
        for (offer, why) in [
            (elsewhere, Undone::Refused(Unoffered::Elsewhere)),
            (other, Undone::Nothing),
            (
                format!(
                    r#"{{"directory":"{0}","registry":"{0}","policy":null}}"#,
                    fake.home.as_str()
                ),
                Undone::Refused(Unoffered::Closed),
            ),
        ] {
            fake.says([says(200, offer)]);
            assert_eq!(service.terms().await, Err(why));
            assert_eq!(fake.lines(), ["GET /account/config.json"]);
        }
        for none in nothing(MAX_OFFER_BYTES + 1) {
            fake.says([none.clone()]);
            assert_eq!(service.terms().await, Err(Undone::Nothing), "{none:?}");
            assert_eq!(fake.asked().len(), 1);
        }
        for none in nothing(MAX_TERMS_BYTES + 1) {
            fake.says([says(200, fake.offer()), none.clone()]);
            assert_eq!(service.terms().await, Err(Undone::Nothing), "{none:?}");
            assert_eq!(fake.asked().len(), 2);
        }
        fake.says([refuses(429, "retry-after: 7\r\n", "RATE_LIMITED")]);
        assert_eq!(service.terms().await, Err(Undone::TooOften(Some(7))));
    }

    #[tokio::test]
    async fn a_name_is_free_or_somebodys() {
        let fake = Fake::opens().await;
        let service = fake.service();
        let name = Name::parse("ada").unwrap();
        let account = account(&vectors());
        let home = fake.home.as_str();
        let held = |handle: &str, registry: &str| {
            says(
                200,
                format!(
                    r#"{{"protocol":"cyfr-handle/v1","registry":"{registry}","handle":"{handle}","identifier":"{account}","directory":"{home}"}}"#
                ),
            )
        };
        // An account of another directory is nobody here.
        let elsewhere = held("ada", "localhost").map(|(status, more, body)| {
            let named = format!(r#""directory":"{home}""#);
            (
                status,
                more,
                body.replace(&named, r#""directory":"https://evil.example""#),
            )
        });
        for (answer, came) in [
            (held("ada", "localhost"), Ok(Some(account))),
            (refuses(404, "", "HANDLE_NOT_FOUND"), Ok(None)),
            (held("bob", "localhost"), Err(Undone::Nothing)),
            (held("ada", "evil.example"), Err(Undone::Nothing)),
            (elsewhere, Err(Undone::Nothing)),
            (
                refuses(429, "retry-after: 60\r\n", "RATE_LIMITED"),
                Err(Undone::TooOften(Some(60))),
            ),
        ] {
            fake.says([answer.clone()]);
            assert_eq!(service.holder(&name).await, came, "{answer:?}");
            assert_eq!(fake.lines(), ["GET /v1/handles/ada"]);
        }
        for none in nothing(MAX_NAME_BYTES + 1) {
            fake.says([none.clone()]);
            assert_eq!(
                service.holder(&name).await,
                Err(Undone::Nothing),
                "{none:?}"
            );
        }
    }

    /// A request of the vectors', signed with what they say signed it.
    fn signed(vectors: &Json, case: &Json, operation: &Operation) -> Signed {
        let whole: Json = serde_json::from_str(text(&case["bytes"])).unwrap();
        let of = |name: &str| b64::decode_url(text(&whole[name])).unwrap();
        let home = Home::parse(text(&vectors["directory"])).unwrap();
        let signer = entry(text(&vectors["entries"][0])).signer;
        let now = whole["expires_at"].as_u64().unwrap() - LIFETIME_MS;
        let nonce = of("nonce").try_into().unwrap();
        let account = account(vectors);
        let request = Request::new(&home, operation.clone(), account, signer, nonce, now);
        let signature = Signature::Ed25519(of("sig").try_into().unwrap());
        request.signed(&signature).unwrap()
    }

    #[tokio::test]
    async fn a_signed_request_is_sent_once_as_it_was_signed() {
        let fake = Fake::opens().await;
        let service = fake.service();
        let name = Name::parse("ada").unwrap();
        let vectors = vectors();
        let version = text(&vectors["policy_version"]);
        for (case, operation, done) in [
            (
                &vectors["requests"][0],
                Operation::accept(version).unwrap(),
                format!(r#"{{"policy_version":"{version}"}}"#),
            ),
            (
                &vectors["requests"][1],
                Operation::Claim { name: name.clone() },
                format!(r#"{{"handle":"ada","identifier":"{}"}}"#, account(&vectors)),
            ),
        ] {
            let path = format!("POST {}", text(&case["path"]));
            // Before each there is a connection that is kept, by which a request
            // that was lost could go again.
            let free = || refuses(404, "", "HANDLE_NOT_FOUND");
            let mut cases = vec![
                (says(201, &*done), Ok(())),
                (says(200, &*done), Ok(())),
                (
                    refuses(409, "", "SLUG_TAKEN"),
                    Err(Undone::Refused(Refused::Taken)),
                ),
                (
                    refuses(403, "", "NAMESPACE_RESERVED"),
                    Err(Undone::Refused(Refused::Reserved)),
                ),
                (
                    refuses(412, "", "POLICY_ACCEPTANCE_REQUIRED"),
                    Err(Undone::Refused(Refused::PolicyRequired)),
                ),
                (
                    refuses(503, "retry-after: 30\r\n", "DIRECTORY_UNAVAILABLE"),
                    Err(Undone::Nothing),
                ),
                (
                    refuses(429, "retry-after: 12\r\n", "RATE_LIMITED"),
                    Err(Undone::TooOften(Some(12))),
                ),
                (
                    refuses(429, "", "RATE_LIMITED"),
                    Err(Undone::TooOften(None)),
                ),
            ];
            let large = WORD.bytes + 1;
            cases.extend(
                nothing(large)
                    .into_iter()
                    .map(|it| (it, Err(Undone::Nothing))),
            );
            // What was done for somebody else, or is of something else.
            let others = format!(
                r#"{{"handle":"ada","identifier":"per_{}"}}"#,
                "0".repeat(64)
            );
            for other in [
                &*others,
                r#"{"handle":"ada"}"#,
                r#"{"policy_version":"v0"}"#,
            ] {
                cases.push((says(200, other), Err(Undone::Nothing)));
            }
            for (answer, came) in cases {
                fake.says([free(), answer.clone()]);
                assert_eq!(service.holder(&name).await, Ok(None));
                let signed = signed(&vectors, case, &operation);
                assert_eq!(service.does(signed).await, came, "{answer:?}");
                let asked = fake.asked();
                let sent = (
                    path.clone(),
                    JSON.to_owned(),
                    text(&case["bytes"]).to_owned(),
                );
                assert_eq!(asked[1..], [sent], "{answer:?}");
            }
        }
    }

    #[tokio::test]
    async fn an_entry_is_done_once_the_directory_has_it() {
        let fake = Fake::opens().await;
        let service = fake.service();
        let vectors = vectors();
        let account = account(&vectors);
        let sent = [0, 1].map(|at| text(&vectors["entries"][at]));
        let [first, second] = sent.map(entry);
        let wrote = |entry: &Entry, result: &str| {
            let (seq, hash) = (entry.seq, entry.hash());
            says(
                200,
                format!(
                    r#"{{"identifier":"{account}","seq":{seq},"entry_hash":"{hash}","result":"{result}"}}"#
                ),
            )
        };
        let both = |answer: Says| [answer.clone(), answer];
        let of = |result: &str| [wrote(&first, result), wrote(&second, result)];
        let mut cases = vec![
            (of("created"), Ok(())),
            (of("accepted"), Ok(())),
            // It was lost before, and the same is sent again.
            (of("exists"), Ok(())),
            (
                of("created").map(|it| it.map(|(_, more, body)| (502, more, body))),
                Err(Undone::Nothing),
            ),
            (of("gone"), Err(Undone::Nothing)),
            // Each is answered with what was done of the other.
            (
                [wrote(&second, "exists"), wrote(&first, "exists")],
                Err(Undone::Nothing),
            ),
            (
                both(says(409, r#"{"error":"stale_head","head":"sha256:0"}"#)),
                Err(Undone::Refused(Unwritten::StaleHead)),
            ),
            (
                both(says(
                    503,
                    r#"{"error":"capacity","exhausted":"identities"}"#,
                )),
                Err(Undone::Refused(Unwritten::Full)),
            ),
            (
                both(Some((
                    429,
                    "retry-after: 3\r\n",
                    r#"{"error":"rate_limited","retry_after":3}"#.to_owned(),
                ))),
                Err(Undone::TooOften(Some(3))),
            ),
        ];
        let large = WORD.bytes + 1;
        cases.extend(
            nothing(large)
                .into_iter()
                .map(|it| (both(it), Err(Undone::Nothing))),
        );
        for (answers, came) in cases {
            fake.says(answers.clone());
            let registers = service.registers(&account, &first).await;
            assert_eq!(registers, came, "{answers:?}");
            let appends = service.appends(&account, &second).await;
            assert_eq!(appends, came, "{answers:?}");
            let paths = ["register".to_owned(), format!("{account}/append")];
            let posts = paths.iter().zip(sent).map(|(path, entry)| {
                let line = format!("POST /directory/v1/{path}");
                (line, JSON.to_owned(), entry.to_owned())
            });
            assert_eq!(fake.asked(), posts.collect::<Vec<_>>());
        }
    }

    #[test]
    fn a_wait_is_whole_seconds_of_a_day_at_most() {
        let of = |said: &'static str| {
            let value = hyper::header::HeaderValue::from_static(said);
            wait(&HeaderMap::from_iter([(RETRY_AFTER, value)]))
        };
        assert_eq!((of("1"), of("86400")), (Some(1), Some(86_400)));
        for none in [
            "",
            "0",
            "86401",
            "-1",
            "+1",
            "1.5",
            "Sat, 02 Jan 2027 00:00:00 GMT",
        ] {
            assert_eq!(of(none), None, "{none}");
        }
        assert_eq!(wait(&HeaderMap::new()), None);
    }
}
