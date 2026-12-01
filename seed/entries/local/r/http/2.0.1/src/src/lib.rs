// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The http reagent: a page read as Markdown, a raw request, a page's
//! links and its metadata, over `cyfr:host/http`.

wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

mod html;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use cyfr::host::http;
use cyfr::host::types::{Error, Refusal};
use exports::api::{Failure, Guest, HeadResponse, Link, Method, Page, PageMetadata, Response};
use wit_bindgen::StreamResult;

/// The most body bytes any operation keeps.
const CAP: usize = 5 * 1024 * 1024;
const MAX_LINKS: u32 = 500;
/// The most bytes one read of the body asks for.
const CHUNK: usize = 64 * 1024;

const DEFAULT_HEADERS: [(&str, &str); 3] = [
    ("user-agent", "Mozilla/5.0 (compatible; CyfrHttp/1.0)"),
    (
        "accept",
        "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
    ),
    ("accept-language", "en-US,en;q=0.5"),
];

/// Headers a caller's list loses: CYFR refuses them, and they were never
/// the caller's to set.
const DROPPED_HEADERS: [&str; 4] = ["host", "transfer-encoding", "content-length", "connection"];

type Headers = Vec<(String, String)>;

struct Reagent;

impl Guest for Reagent {
    async fn read(url: String, headers: Option<Headers>) -> Result<Page, Failure> {
        read(&Host, url, headers).await
    }

    async fn fetch(
        url: String,
        method: Option<Method>,
        headers: Option<Headers>,
        body: Option<String>,
    ) -> Result<Response, Failure> {
        fetch(&Host, url, method, headers, body).await
    }

    async fn head(url: String, headers: Option<Headers>) -> Result<HeadResponse, Failure> {
        head(&Host, url, headers).await
    }

    async fn links(
        url: String,
        headers: Option<Headers>,
        max: Option<u32>,
    ) -> Result<Vec<Link>, Failure> {
        links(&Host, url, headers, max).await
    }

    async fn metadata(url: String, headers: Option<Headers>) -> Result<PageMetadata, Failure> {
        metadata(&Host, url, headers).await
    }
}

export!(Reagent);

/// An answer as the reagent keeps it: its body read to at most the cap.
struct Received {
    status: u16,
    headers: Headers,
    body: Vec<u8>,
    truncated: bool,
}

#[allow(async_fn_in_trait)]
trait Transport {
    /// Send `request` and read its body to at most `cap` bytes; a `head`
    /// request's body is not read.
    async fn send(&self, request: http::Request, cap: usize) -> Result<Received, Error>;
}

/// `cyfr:host/http`.
struct Host;

impl Transport for Host {
    async fn send(&self, request: http::Request, cap: usize) -> Result<Received, Error> {
        let head = matches!(request.method, http::Method::Head);
        let http::Response {
            status,
            headers,
            mut body,
            end,
        } = http::send(request).await?;
        let (bytes, truncated) = if head {
            (Vec::new(), false)
        } else {
            capped(&mut body, cap).await
        };
        // A cut or unread body is dropped with its end unawaited: the
        // request drains in CYFR, and the reagent does not wait for it.
        if !head && !truncated {
            drop(body);
            end.await?;
        }
        Ok(Received {
            status,
            headers,
            body: bytes,
            truncated,
        })
    }
}

#[allow(async_fn_in_trait)]
trait Chunks {
    /// Read into `buf`'s spare room; answers whether the body may hold more.
    async fn read_into(&mut self, buf: Vec<u8>) -> (bool, Vec<u8>);
}

impl Chunks for wit_bindgen::StreamReader<u8> {
    async fn read_into(&mut self, buf: Vec<u8>) -> (bool, Vec<u8>) {
        let (result, buf) = self.read(buf).await;
        (matches!(result, StreamResult::Complete(_)), buf)
    }
}

/// A body read to its end or past `cap` bytes, and whether it was cut at
/// `cap`. It asks for at most one byte past `cap`, which tells a body of
/// exactly `cap` bytes from a longer one.
async fn capped(body: &mut impl Chunks, cap: usize) -> (Vec<u8>, bool) {
    let mut buf = Vec::new();
    loop {
        buf.reserve_exact((cap + 1 - buf.len()).min(CHUNK));
        let (open, read) = body.read_into(buf).await;
        buf = read;
        if buf.len() > cap {
            buf.truncate(cap);
            return (buf, true);
        }
        if !open {
            return (buf, false);
        }
    }
}

/// The reagent's defaults, each unless the caller names its own in any
/// case, then the caller's headers in their order, repeats kept.
fn merge_headers(given: Option<Headers>) -> Headers {
    let given: Headers = given
        .unwrap_or_default()
        .into_iter()
        .filter(|(name, _)| !DROPPED_HEADERS.iter().any(|d| name.eq_ignore_ascii_case(d)))
        .collect();
    let mut headers: Headers = DEFAULT_HEADERS
        .iter()
        .filter(|(default, _)| {
            !given
                .iter()
                .any(|(name, _)| name.eq_ignore_ascii_case(default))
        })
        .map(|(name, value)| (name.to_string(), value.to_string()))
        .collect();
    headers.extend(given);
    headers
}

fn request(
    method: http::Method,
    url: String,
    headers: Option<Headers>,
    body: Vec<u8>,
) -> http::Request {
    http::Request {
        method,
        url,
        headers: merge_headers(headers),
        body,
        connection: None,
    }
}

fn header<'a>(headers: &'a Headers, name: &str) -> Option<&'a str> {
    headers
        .iter()
        .find(|(n, _)| n.eq_ignore_ascii_case(name))
        .map(|(_, v)| v.as_str())
}

fn sentence(refusal: Refusal) -> String {
    format!("{} ({})", refusal.message, refusal.kind)
}

fn failure(error: Error) -> Failure {
    match error {
        Error::Refused(refusal) => Failure::Refused(sentence(refusal)),
        Error::Failed(refusal) => Failure::Failed(sentence(refusal)),
        Error::Uncertain(operation) => Failure::Failed(operation),
    }
}

/// A body as text: UTF-8 when it is, each byte as its Latin-1 character
/// when it is not. A body cut at the cap loses a character split by the
/// cut, not its UTF-8 reading.
fn text(body: Vec<u8>, truncated: bool) -> String {
    match String::from_utf8(body) {
        Ok(text) => text,
        Err(error) if truncated && error.utf8_error().error_len().is_none() => {
            let valid = error.utf8_error().valid_up_to();
            let mut bytes = error.into_bytes();
            bytes.truncate(valid);
            String::from_utf8(bytes).unwrap_or_default()
        }
        Err(error) => error.into_bytes().into_iter().map(char::from).collect(),
    }
}

/// A page fetched with GET: its content type and its text, or the status
/// it answered outside 200 to 299.
async fn page(
    transport: &impl Transport,
    url: &str,
    headers: Option<Headers>,
) -> Result<(String, String), Failure> {
    let got = transport
        .send(
            request(http::Method::Get, url.to_string(), headers, Vec::new()),
            CAP,
        )
        .await
        .map_err(failure)?;
    if !(200..=299).contains(&got.status) {
        return Err(Failure::Status(got.status));
    }
    let content_type = header(&got.headers, "content-type")
        .unwrap_or_default()
        .to_string();
    Ok((content_type, text(got.body, got.truncated)))
}

async fn read(
    transport: &impl Transport,
    url: String,
    headers: Option<Headers>,
) -> Result<Page, Failure> {
    let (content_type, body) = page(transport, &url, headers).await?;
    let (title, content) = if content_type.contains("html") {
        let converter = htmd::HtmlToMarkdown::builder()
            .skip_tags(vec!["script", "style", "noscript"])
            .build();
        let markdown = converter
            .convert(&body)
            .unwrap_or_else(|_| html::strip_tags(&body));
        (html::title(&body), markdown)
    } else {
        (String::new(), body)
    };
    let word_count = u32::try_from(content.split_whitespace().count()).unwrap_or(u32::MAX);
    Ok(Page {
        url,
        title,
        content,
        word_count,
    })
}

async fn fetch(
    transport: &impl Transport,
    url: String,
    method: Option<Method>,
    headers: Option<Headers>,
    body: Option<String>,
) -> Result<Response, Failure> {
    let body = match body {
        Some(encoded) => STANDARD
            .decode(encoded)
            .map_err(|e| Failure::Refused(format!("The body is not padded base64: {e}.")))?,
        None => Vec::new(),
    };
    let method = match method.unwrap_or(Method::Get) {
        Method::Get => http::Method::Get,
        Method::Head => http::Method::Head,
        Method::Post => http::Method::Post,
        Method::Put => http::Method::Put,
        Method::Patch => http::Method::Patch,
        Method::Delete => http::Method::Delete,
        Method::Options => http::Method::Options,
    };
    let got = transport
        .send(request(method, url, headers, body), CAP)
        .await
        .map_err(failure)?;
    Ok(Response {
        status: got.status,
        content_type: header(&got.headers, "content-type")
            .unwrap_or_default()
            .to_string(),
        body: STANDARD.encode(&got.body),
        headers: got.headers,
        truncated: got.truncated,
    })
}

async fn head(
    transport: &impl Transport,
    url: String,
    headers: Option<Headers>,
) -> Result<HeadResponse, Failure> {
    let got = transport
        .send(request(http::Method::Head, url, headers, Vec::new()), 0)
        .await
        .map_err(failure)?;
    Ok(HeadResponse {
        status: got.status,
        content_type: header(&got.headers, "content-type").map(str::to_string),
        content_length: header(&got.headers, "content-length").and_then(|v| v.trim().parse().ok()),
        headers: got.headers,
    })
}

async fn links(
    transport: &impl Transport,
    url: String,
    headers: Option<Headers>,
    max: Option<u32>,
) -> Result<Vec<Link>, Failure> {
    let (_, body) = page(transport, &url, headers).await?;
    let base = html::base_url(&body, &url);
    let max = usize::try_from(max.unwrap_or(MAX_LINKS)).unwrap_or(usize::MAX);
    Ok(html::links(&body, &base, max)
        .into_iter()
        .map(|(href, text)| Link { href, text })
        .collect())
}

async fn metadata(
    transport: &impl Transport,
    url: String,
    headers: Option<Headers>,
) -> Result<PageMetadata, Failure> {
    let (_, body) = page(transport, &url, headers).await?;
    Ok(PageMetadata {
        title: html::title(&body),
        description: html::description(&body),
        canonical: html::canonical(&body),
        og: html::open_graph(&body),
        url,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::collections::VecDeque;
    use std::pin::pin;
    use std::task::{Context, Poll, Waker};

    /// Runs a future whose every await is ready at once, as the mocks' are.
    fn block_on<F: Future>(future: F) -> F::Output {
        let mut future = pin!(future);
        let mut cx = Context::from_waker(Waker::noop());
        match future.as_mut().poll(&mut cx) {
            Poll::Ready(value) => value,
            Poll::Pending => panic!("a mock future was pending"),
        }
    }

    /// Answers one request with `answer` and keeps the request and its cap.
    struct Mock {
        answer: RefCell<Option<Result<Received, Error>>>,
        seen: RefCell<Option<(http::Request, usize)>>,
    }

    impl Mock {
        fn answering(status: u16, headers: &[(&str, &str)], body: &[u8]) -> Self {
            Self::with(Ok(Received {
                status,
                headers: pairs(headers),
                body: body.to_vec(),
                truncated: false,
            }))
        }

        fn with(answer: Result<Received, Error>) -> Self {
            Mock {
                answer: RefCell::new(Some(answer)),
                seen: RefCell::new(None),
            }
        }

        fn request(&self) -> (http::Request, usize) {
            self.seen.borrow_mut().take().expect("no request was sent")
        }
    }

    impl Transport for Mock {
        async fn send(&self, request: http::Request, cap: usize) -> Result<Received, Error> {
            *self.seen.borrow_mut() = Some((request, cap));
            self.answer.borrow_mut().take().expect("one request only")
        }
    }

    fn pairs(list: &[(&str, &str)]) -> Headers {
        list.iter()
            .map(|(n, v)| (n.to_string(), v.to_string()))
            .collect()
    }

    fn html_page(body: &str) -> Mock {
        Mock::answering(
            200,
            &[("Content-Type", "text/html; charset=utf-8")],
            body.as_bytes(),
        )
    }

    fn refusal(kind: &str, message: &str) -> Refusal {
        Refusal {
            kind: kind.into(),
            message: message.into(),
            remediation: None,
        }
    }

    #[test]
    fn defaults_yield_to_the_callers_headers_in_any_case() {
        assert_eq!(merge_headers(None), pairs(&DEFAULT_HEADERS));
        let given = pairs(&[
            ("User-Agent", "mine"),
            ("x-a", "1"),
            ("Host", "evil"),
            ("Content-Length", "9"),
            ("x-a", "2"),
            ("CONNECTION", "close"),
            ("transfer-encoding", "chunked"),
        ]);
        assert_eq!(
            merge_headers(Some(given)),
            pairs(&[
                DEFAULT_HEADERS[1],
                DEFAULT_HEADERS[2],
                ("User-Agent", "mine"),
                ("x-a", "1"),
                ("x-a", "2"),
            ])
        );
    }

    #[test]
    fn read_converts_html_to_markdown() {
        let mock = html_page(
            "<html><head><title>T &amp; U</title><style>p{}</style></head>\
             <body><script>alert(1)</script><h1>Hello</h1><p>two words</p></body></html>",
        );
        let page = block_on(read(&mock, "https://e.example/".into(), None)).unwrap();
        assert_eq!(
            (page.url.as_str(), page.title.as_str()),
            ("https://e.example/", "T & U")
        );
        assert!(page.content.contains("Hello") && page.content.contains("two words"));
        assert!(!page.content.contains("alert") && !page.content.contains("p{}"));
        assert_eq!(
            page.word_count,
            page.content.split_whitespace().count() as u32
        );
        let (sent, cap) = mock.request();
        assert!(matches!(sent.method, http::Method::Get));
        assert_eq!(
            (sent.url.as_str(), cap, sent.body.len()),
            ("https://e.example/", CAP, 0)
        );
        assert_eq!(sent.headers, pairs(&DEFAULT_HEADERS));
        assert!(sent.connection.is_none());
    }

    #[test]
    fn read_of_other_text_keeps_it_and_reads_latin1() {
        let mock = Mock::answering(200, &[("content-type", "text/plain")], b"caf\xe9 au lait");
        let page = block_on(read(&mock, "u".into(), None)).unwrap();
        assert_eq!(
            (page.title.as_str(), page.content.as_str(), page.word_count),
            ("", "café au lait", 3)
        );
    }

    #[test]
    fn a_cut_body_keeps_its_utf8_reading() {
        assert_eq!(text("añb".as_bytes()[..2].to_vec(), true), "a");
        assert_eq!(text("añb".as_bytes()[..2].to_vec(), false), "a\u{c3}");
        assert_eq!(text(b"\xff\xfe".to_vec(), true), "\u{ff}\u{fe}");
    }

    #[test]
    fn page_operations_fail_on_a_status_outside_2xx() {
        for status in [301, 404, 500, 199] {
            let r = block_on(read(
                &Mock::answering(status, &[("location", "/x")], b""),
                "u".into(),
                None,
            ));
            assert!(matches!(r, Err(Failure::Status(s)) if s == status));
            let r = block_on(links(
                &Mock::answering(status, &[], b""),
                "u".into(),
                None,
                None,
            ));
            assert!(matches!(r, Err(Failure::Status(s)) if s == status));
            let r = block_on(metadata(
                &Mock::answering(status, &[], b""),
                "u".into(),
                None,
            ));
            assert!(matches!(r, Err(Failure::Status(s)) if s == status));
        }
    }

    #[test]
    fn host_errors_become_failures() {
        let cases = [
            (
                Error::Refused(refusal("domain_blocked", "Not granted.")),
                "refused: Not granted. (domain_blocked)",
            ),
            (
                Error::Failed(refusal("timeout", "Timed out.")),
                "failed: Timed out. (timeout)",
            ),
            (Error::Uncertain("http.send".into()), "failed: http.send"),
        ];
        for (error, expected) in cases {
            let got = match block_on(fetch(&Mock::with(Err(error)), "u".into(), None, None, None)) {
                Err(Failure::Refused(s)) => format!("refused: {s}"),
                Err(Failure::Failed(s)) => format!("failed: {s}"),
                other => panic!("{other:?}"),
            };
            assert_eq!(got, expected);
        }
    }

    #[test]
    fn fetch_carries_bytes_as_base64_both_ways() {
        let mock = Mock::answering(
            418,
            &[
                ("X-One", "1"),
                ("Content-Type", "application/octet-stream"),
                ("x-one", "2"),
            ],
            &[0, 0xff, 0xfe, b'a'],
        );
        let got = block_on(fetch(
            &mock,
            "https://e.example/p".into(),
            Some(Method::Patch),
            Some(pairs(&[("Accept", "application/json")])),
            Some("AP8=".into()),
        ))
        .unwrap();
        assert_eq!(
            (got.status, got.content_type.as_str()),
            (418, "application/octet-stream")
        );
        assert_eq!((got.body.as_str(), got.truncated), ("AP/+YQ==", false));
        assert_eq!(
            got.headers,
            pairs(&[
                ("X-One", "1"),
                ("Content-Type", "application/octet-stream"),
                ("x-one", "2")
            ])
        );
        let (sent, cap) = mock.request();
        assert!(matches!(sent.method, http::Method::Patch));
        assert_eq!((sent.body, cap), (vec![0, 0xff], CAP));
        assert_eq!(
            sent.headers,
            pairs(&[
                DEFAULT_HEADERS[0],
                DEFAULT_HEADERS[2],
                ("Accept", "application/json")
            ])
        );
    }

    #[test]
    fn fetch_defaults_to_get_with_no_body_and_says_when_cut() {
        let mock = Mock::with(Ok(Received {
            status: 200,
            headers: vec![],
            body: b"ab".to_vec(),
            truncated: true,
        }));
        let got = block_on(fetch(&mock, "u".into(), None, None, None)).unwrap();
        assert_eq!(
            (got.content_type.as_str(), got.body.as_str(), got.truncated),
            ("", "YWI=", true)
        );
        let (sent, _) = mock.request();
        assert!(matches!(sent.method, http::Method::Get) && sent.body.is_empty());
    }

    #[test]
    fn fetch_refuses_a_body_that_is_not_padded_base64() {
        for body in ["AP8", "AP8=\n", "A P8=", "AP9=", "!!!!"] {
            let mock = Mock::answering(200, &[], b"");
            let got = block_on(fetch(
                &mock,
                "u".into(),
                Some(Method::Post),
                None,
                Some(body.into()),
            ));
            assert!(matches!(got, Err(Failure::Refused(_))), "{body:?}");
            assert!(mock.seen.borrow().is_none(), "{body:?} was sent");
        }
    }

    #[test]
    fn head_answers_any_status_without_a_body() {
        let mock = Mock::answering(
            301,
            &[("Location", "/x"), ("Content-Length", " 1234 ")],
            b"",
        );
        let got = block_on(head(&mock, "u".into(), None)).unwrap();
        assert_eq!(
            (got.status, got.content_type, got.content_length),
            (301, None, Some(1234))
        );
        assert_eq!(got.headers.len(), 2);
        let (sent, cap) = mock.request();
        assert!(matches!(sent.method, http::Method::Head));
        assert_eq!(cap, 0);
        let mock = Mock::answering(
            200,
            &[("content-type", "text/html"), ("content-length", "many")],
            b"",
        );
        let got = block_on(head(&mock, "u".into(), None)).unwrap();
        assert_eq!(
            (got.content_type.as_deref(), got.content_length),
            (Some("text/html"), None)
        );
    }

    #[test]
    fn links_and_metadata_read_the_page() {
        let body = r#"<title>Home</title><meta name="description" content="D">
            <meta property="og:url" content="https://e.example/">
            <a href="a">A</a><a href="/b">B</a><a href="mailto:x">M</a>"#;
        let got = block_on(links(
            &html_page(body),
            "https://e.example/d/i".into(),
            None,
            Some(1),
        ))
        .unwrap();
        assert_eq!(
            got.iter()
                .map(|l| (l.href.as_str(), l.text.as_str()))
                .collect::<Vec<_>>(),
            [("https://e.example/d/a", "A")]
        );
        let got = block_on(links(
            &html_page(body),
            "https://e.example/d/i".into(),
            None,
            None,
        ))
        .unwrap();
        assert_eq!(got.len(), 2);
        let got = block_on(metadata(
            &html_page(body),
            "https://e.example/".into(),
            None,
        ))
        .unwrap();
        assert_eq!(
            (got.url.as_str(), got.title.as_str()),
            ("https://e.example/", "Home")
        );
        assert_eq!(
            (got.description.as_deref(), got.canonical),
            (Some("D"), None)
        );
        assert_eq!(got.og, pairs(&[("og:url", "https://e.example/")]));
    }

    /// A body arriving in the pieces given, then ending.
    struct Pieces(VecDeque<Vec<u8>>);

    impl Chunks for Pieces {
        async fn read_into(&mut self, mut buf: Vec<u8>) -> (bool, Vec<u8>) {
            let Some(mut piece) = self.0.pop_front() else {
                return (false, buf);
            };
            let room = buf.capacity() - buf.len();
            if piece.len() > room {
                self.0.push_front(piece.split_off(room));
            }
            buf.extend_from_slice(&piece);
            (true, buf)
        }
    }

    fn pieces(sizes: &[usize]) -> Pieces {
        Pieces(sizes.iter().map(|n| vec![7; *n]).collect())
    }

    #[test]
    fn a_body_is_cut_one_byte_past_the_cap() {
        let (body, cut) = block_on(capped(&mut pieces(&[10, 6]), 16));
        assert_eq!((body.len(), cut), (16, false));
        let (body, cut) = block_on(capped(&mut pieces(&[10, 7]), 16));
        assert_eq!((body.len(), cut), (16, true));
        let (body, cut) = block_on(capped(&mut pieces(&[]), 16));
        assert_eq!((body.len(), cut), (0, false));
        let (body, cut) = block_on(capped(&mut pieces(&[CAP, 1]), CAP));
        assert_eq!((body.len(), cut), (CAP, true));
        let (body, cut) = block_on(capped(&mut pieces(&[CAP / 2, CAP / 2]), CAP));
        assert_eq!((body.len(), cut), (CAP, false));
    }
}
