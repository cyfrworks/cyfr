// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! HTTP/1.1 as the island's two wires use it, and no more: a request with
//! a body of a declared length, and an answer that is whole or comes in
//! chunks. Every size is bounded before it is read.

use std::time::Duration;

use tokio::io::{
    AsyncBufRead, AsyncBufReadExt, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader,
};
use tokio::net::TcpStream;

/// The most bytes a request's or an answer's head spans.
const MAX_HEAD_BYTES: usize = 16 * 1024;
const MAX_HEADERS: usize = 64;

/// A connection that broke, or bytes that are no HTTP as these wires speak
/// it. Nothing more is read from the connection it came on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Broken;

/// A request's first line and headers, its body unread.
#[derive(Debug)]
pub(crate) struct Head {
    pub(crate) method: String,
    /// Without its query.
    pub(crate) path: String,
    /// Each name in lower case.
    headers: Vec<(String, String)>,
}

/// Every value of the header `name`.
fn given<'h>(headers: &'h [(String, String)], name: &str) -> Vec<&'h str> {
    let named = headers.iter().filter(|(given, _)| given == name);
    named.map(|(_, value)| value.as_str()).collect()
}

/// A length as a header declares it: digits and nothing else.
fn length(text: &str) -> Option<usize> {
    let digits = (1..=10).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_digit());
    digits.then(|| text.parse().ok()).flatten()
}

impl Head {
    /// The header `name`, when it is given exactly once.
    pub(crate) fn header(&self, name: &str) -> Option<&str> {
        match given(&self.headers, name).as_slice() {
            [value] => Some(value),
            _ => None,
        }
    }

    /// The length its body declares: one `content-length`, and no transfer
    /// coding. A request that says how long it is in any other way, or in
    /// two, is not read.
    pub(crate) fn body_bytes(&self) -> Option<usize> {
        if !given(&self.headers, "transfer-encoding").is_empty() {
            return None;
        }
        length(self.header("content-length")?)
    }
}

/// One line without its end, counted against what the head may still span.
/// A line ends in a carriage return and a line feed, and holds neither.
async fn line<R: AsyncBufRead + Unpin>(from: &mut R, left: &mut usize) -> Result<String, Broken> {
    let mut bytes = Vec::new();
    let mut bounded = from.take(*left as u64 + 1);
    let read = bounded.read_until(b'\n', &mut bytes).await;
    let read = read.map_err(|_| Broken)?;
    if read == 0 || read > *left || !bytes.ends_with(b"\r\n") {
        return Err(Broken);
    }
    *left -= read;
    bytes.truncate(bytes.len() - 2);
    if bytes.contains(&b'\r') {
        return Err(Broken);
    }
    String::from_utf8(bytes).map_err(|_| Broken)
}

/// Whether `name` is a header's name: the characters a token is made of.
fn is_token(name: &str) -> bool {
    let token = |b: u8| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b);
    !name.is_empty() && name.bytes().all(token)
}

async fn headers<R: AsyncBufRead + Unpin>(
    from: &mut R,
    left: &mut usize,
) -> Result<Vec<(String, String)>, Broken> {
    let mut headers = Vec::new();
    loop {
        let line = line(from, left).await?;
        if line.is_empty() {
            return Ok(headers);
        }
        // A line that begins with a space continues the one before, which
        // nobody here writes.
        let (name, value) = line.split_once(':').ok_or(Broken)?;
        let value = value.trim_matches([' ', '\t']);
        let shown = !value.chars().any(|c| c.is_control() && c != '\t');
        if headers.len() == MAX_HEADERS || !is_token(name) || !shown {
            return Err(Broken);
        }
        headers.push((name.to_ascii_lowercase(), value.to_owned()));
    }
}

/// The next request's head, or none when the other side sent nothing.
pub(crate) async fn read_head<R: AsyncBufRead + Unpin>(
    from: &mut R,
) -> Result<Option<Head>, Broken> {
    if from.fill_buf().await.map_err(|_| Broken)?.is_empty() {
        return Ok(None);
    }
    let mut left = MAX_HEAD_BYTES;
    let first = line(from, &mut left).await?;
    let mut parts = first.split(' ');
    let (Some(method), Some(target), Some("HTTP/1.1"), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return Err(Broken);
    };
    let named = (1..=16).contains(&method.len()) && method.bytes().all(|b| b.is_ascii_uppercase());
    let aimed = target.starts_with('/') && target.bytes().all(|b| b.is_ascii_graphic());
    if !named || !aimed {
        return Err(Broken);
    }
    let path = target.split_once('?').map_or(target, |(path, _)| path);
    Ok(Some(Head {
        method: method.to_owned(),
        path: path.to_owned(),
        headers: headers(from, &mut left).await?,
    }))
}

pub(crate) async fn read_exactly<R: AsyncBufRead + Unpin>(
    from: &mut R,
    bytes: usize,
) -> Result<Vec<u8>, Broken> {
    let mut body = vec![0; bytes];
    from.read_exact(&mut body).await.map_err(|_| Broken)?;
    Ok(body)
}

fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        411 => "Length Required",
        413 => "Content Too Large",
        _ => "Error",
    }
}

/// Writes one whole answer, the last of its connection.
pub(crate) async fn write_answer<W: AsyncWrite + Unpin>(
    to: &mut W,
    status: u16,
    content_type: &str,
    body: &[u8],
) -> Result<(), Broken> {
    let head = format!(
        "HTTP/1.1 {status} {}\r\ncontent-type: {content_type}\r\ncontent-length: {}\r\n\
         connection: close\r\n\r\n",
        reason(status),
        body.len()
    );
    let written = async {
        to.write_all(head.as_bytes()).await?;
        to.write_all(body).await?;
        to.flush().await
    };
    written.await.map_err(|_| Broken)
}

/// An answer written piece by piece, as each piece comes.
pub(crate) struct Chunked<'w, W> {
    to: &'w mut W,
}

impl<'w, W: AsyncWrite + Unpin> Chunked<'w, W> {
    /// Begins a 200 of `content_type` whose length nobody knows yet.
    pub(crate) async fn begin(to: &'w mut W, content_type: &str) -> Result<Self, Broken> {
        let head = format!(
            "HTTP/1.1 200 OK\r\ncontent-type: {content_type}\r\ntransfer-encoding: chunked\r\n\
             connection: close\r\n\r\n"
        );
        to.write_all(head.as_bytes()).await.map_err(|_| Broken)?;
        Ok(Self { to })
    }

    pub(crate) async fn piece(&mut self, bytes: &[u8]) -> Result<(), Broken> {
        if bytes.is_empty() {
            return Ok(());
        }
        let written = async {
            self.to
                .write_all(format!("{:x}\r\n", bytes.len()).as_bytes())
                .await?;
            self.to.write_all(bytes).await?;
            self.to.write_all(b"\r\n").await?;
            self.to.flush().await
        };
        written.await.map_err(|_| Broken)
    }

    pub(crate) async fn end(self) -> Result<(), Broken> {
        let written = async {
            self.to.write_all(b"0\r\n\r\n").await?;
            self.to.flush().await
        };
        written.await.map_err(|_| Broken)
    }
}

/// How an answer says where its body ends.
#[derive(Debug, PartialEq, Eq)]
enum Framing {
    Length(usize),
    Chunked,
    /// Everything until the other side is done.
    ToEnd,
}

/// How the answer under `headers` is framed: one length, or the one coding
/// `chunked`, or neither. Both, either one twice, and any other coding say
/// nothing anyone can rely on.
fn framing(headers: &[(String, String)]) -> Result<Framing, Broken> {
    let lengths = given(headers, "content-length");
    let codings = given(headers, "transfer-encoding");
    match (lengths.as_slice(), codings.as_slice()) {
        ([], []) => Ok(Framing::ToEnd),
        ([written], []) => length(written).map(Framing::Length).ok_or(Broken),
        ([], [coding]) if coding.eq_ignore_ascii_case("chunked") => Ok(Framing::Chunked),
        _ => Err(Broken),
    }
}

/// The body of an answer whose head is read, of at most `most` bytes.
async fn answer_body<R: AsyncBufRead + Unpin>(
    from: &mut R,
    headers: &[(String, String)],
    most: usize,
) -> Result<Vec<u8>, Broken> {
    match framing(headers)? {
        Framing::Length(length) if length > most => Err(Broken),
        Framing::Length(length) => read_exactly(from, length).await,
        Framing::ToEnd => {
            let mut body = Vec::new();
            let mut bounded = from.take(most as u64 + 1);
            bounded.read_to_end(&mut body).await.map_err(|_| Broken)?;
            (body.len() <= most).then_some(body).ok_or(Broken)
        }
        Framing::Chunked => {
            let mut body = Vec::new();
            loop {
                let mut left = MAX_HEAD_BYTES;
                let size = line(from, &mut left).await?;
                let hex =
                    (1..=8).contains(&size.len()) && size.bytes().all(|b| b.is_ascii_hexdigit());
                let size = hex.then(|| usize::from_str_radix(&size, 16).ok()).flatten();
                let size = size.ok_or(Broken)?;
                // The bound is held before a byte of the chunk is made room
                // for.
                let whole = body.len().checked_add(size).filter(|whole| *whole <= most);
                whole.ok_or(Broken)?;
                if size == 0 {
                    // No trailer is read: the empty line ends the answer.
                    return line(from, &mut left)
                        .await?
                        .is_empty()
                        .then_some(body)
                        .ok_or(Broken);
                }
                body.extend(read_exactly(from, size).await?);
                if !line(from, &mut left).await?.is_empty() {
                    return Err(Broken);
                }
            }
        }
    }
}

/// The status an answer's first line gives: `HTTP/1.1`, three digits, and
/// perhaps a reason after a space.
fn status(first: &str) -> Option<u16> {
    let rest = first.strip_prefix("HTTP/1.1 ")?;
    let (code, reason) = rest.split_at_checked(3)?;
    let written = code.bytes().all(|b| b.is_ascii_digit());
    let ended = reason.is_empty() || reason.starts_with(' ');
    (written && ended).then(|| code.parse().ok()).flatten()
}

/// Posts `body` to `path` of the server at `authority` (`host:port`) and
/// reads its answer whole: its status and at most `most` bytes. Anything
/// else within `within`, and nothing at all, is `Broken`.
pub(crate) async fn post(
    authority: &str,
    path: &str,
    headers: &[(&str, &str)],
    body: &[u8],
    most: usize,
    within: Duration,
) -> Result<(u16, Vec<u8>), Broken> {
    let asked = async {
        let stream = TcpStream::connect(authority).await.map_err(|_| Broken)?;
        let mut stream = BufReader::new(stream);
        let mut head = format!(
            "POST {path} HTTP/1.1\r\nhost: {authority}\r\ncontent-length: {}\r\nconnection: close\r\n",
            body.len()
        );
        for (name, value) in headers {
            head.push_str(&format!("{name}: {value}\r\n"));
        }
        head.push_str("\r\n");
        let written = async {
            stream.write_all(head.as_bytes()).await?;
            stream.write_all(body).await?;
            stream.flush().await
        };
        written.await.map_err(|_| Broken)?;
        let mut left = MAX_HEAD_BYTES;
        let first = line(&mut stream, &mut left).await?;
        let status = status(&first).ok_or(Broken)?;
        let headers = self::headers(&mut stream, &mut left).await?;
        let body = answer_body(&mut stream, &headers, most).await?;
        Ok((status, body))
    };
    tokio::time::timeout(within, asked)
        .await
        .map_err(|_| Broken)?
}

/// As `post`, to a server that may refuse a request by its head: an answer
/// is heard as it comes, and what is left of the body is then not sent.
pub(crate) async fn post_heard_early(
    authority: &str,
    path: &str,
    headers: &[(&str, &str)],
    body: &[u8],
    most: usize,
    within: Duration,
) -> Result<(u16, Vec<u8>), Broken> {
    let asked = async {
        let mut stream = TcpStream::connect(authority).await.map_err(|_| Broken)?;
        let (from, mut to) = stream.split();
        let mut head = format!(
            "POST {path} HTTP/1.1\r\nhost: {authority}\r\ncontent-length: {}\r\nconnection: close\r\n",
            body.len()
        );
        for (name, value) in headers {
            head.push_str(&format!("{name}: {value}\r\n"));
        }
        head.push_str("\r\n");
        let sends = async {
            to.write_all(head.as_bytes()).await?;
            to.write_all(body).await?;
            to.flush().await
        };
        let hears = async {
            let mut from = BufReader::new(from);
            let mut left = MAX_HEAD_BYTES;
            let first = line(&mut from, &mut left).await?;
            let status = status(&first).ok_or(Broken)?;
            let headers = self::headers(&mut from, &mut left).await?;
            Ok((status, answer_body(&mut from, &headers, most).await?))
        };
        tokio::pin!(sends, hears);
        tokio::select! {
            heard = &mut hears => heard,
            // Whoever hangs up on the rest of a body may have answered first,
            // so that it was not all sent is no word of theirs.
            _ = &mut sends => hears.await,
        }
    };
    tokio::time::timeout(within, asked)
        .await
        .map_err(|_| Broken)?
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn head(bytes: &[u8]) -> Result<Option<Head>, Broken> {
        read_head(&mut BufReader::new(bytes)).await
    }

    #[tokio::test]
    async fn a_request_is_read_to_its_blank_line_and_no_further() {
        let bytes =
            b"POST /host/v1/renew?x=1 HTTP/1.1\r\nX-Cyfr-Auth: v1 a=b\r\nContent-Length: 2\r\n\r\nhi";
        let mut from = BufReader::new(&bytes[..]);
        let head = read_head(&mut from).await.unwrap().unwrap();
        assert_eq!(
            (head.method.as_str(), head.path.as_str()),
            ("POST", "/host/v1/renew")
        );
        assert_eq!(head.header("x-cyfr-auth"), Some("v1 a=b"));
        assert_eq!(head.body_bytes(), Some(2));
        assert_eq!(read_exactly(&mut from, 2).await.unwrap(), b"hi");
        // Nothing sent is no request.
        // Nothing sent is no request.
        let mut nothing = BufReader::new(&b""[..]);
        assert!(read_head(&mut nothing).await.unwrap().is_none());
    }

    #[tokio::test]
    async fn a_head_that_is_no_http_or_past_its_bound_is_broken() {
        for bytes in [
            &b"POST /x HTTP/1.0\r\n\r\n"[..],
            b"POST /x\r\n\r\n",
            b"POST  /x HTTP/1.1\r\n\r\n",
            b"post /x HTTP/1.1\r\n\r\n",
            b"POST x HTTP/1.1\r\n\r\n",
            b"POST /x HTTP/1.1 \r\n\r\n",
            // A line ends in both characters, and holds neither.
            b"POST /x HTTP/1.1\n\n",
            b"POST /x HTTP/1.1\r\na: b\rc\r\n\r\n",
            b"POST /x HTTP/1.1\r\nno colon\r\n\r\n",
            b"POST /x HTTP/1.1\r\nna me: 1\r\n\r\n",
            b"POST /x HTTP/1.1\r\n: 1\r\n\r\n",
            // A folded line.
            b"POST /x HTTP/1.1\r\na: 1\r\n b\r\n\r\n",
            b"POST /x HTTP/1.1\r\na: \x01\r\n\r\n",
            b"POST /x HTTP/1.1\r\nhalf",
        ] {
            let read = head(bytes).await.map(drop);
            assert_eq!(read, Err(Broken), "{}", String::from_utf8_lossy(bytes));
        }
        let long = format!(
            "POST /x HTTP/1.1\r\na: {}\r\n\r\n",
            "x".repeat(MAX_HEAD_BYTES)
        );
        assert_eq!(head(long.as_bytes()).await.map(drop), Err(Broken));
    }

    #[tokio::test]
    async fn a_request_s_body_has_one_length_and_no_coding() {
        let framed = |framing: &str| {
            let bytes = format!("POST /x HTTP/1.1\r\n{framing}\r\n");
            async move { head(bytes.as_bytes()).await.unwrap().unwrap().body_bytes() }
        };
        assert_eq!(framed("content-length: 7\r\n").await, Some(7));
        for ambiguous in [
            "",
            "content-length: 1\r\ncontent-length: 1\r\n",
            "content-length: 1\r\nContent-Length: 2\r\n",
            "content-length: 1\r\ntransfer-encoding: chunked\r\n",
            "transfer-encoding: chunked\r\n",
            "transfer-encoding: gzip\r\n",
            "content-length: +1\r\n",
            "content-length: 1, 1\r\n",
            "content-length: 0x1\r\n",
            "content-length: 99999999999\r\n",
            "content-length:\r\n",
        ] {
            assert_eq!(framed(ambiguous).await, None, "{ambiguous:?}");
        }
    }

    fn pairs(headers: &[(&str, &str)]) -> Vec<(String, String)> {
        let owned = |(name, value): &(&str, &str)| ((*name).to_owned(), (*value).to_owned());
        headers.iter().map(owned).collect()
    }

    #[test]
    fn an_answer_is_framed_one_way_or_it_is_broken() {
        let framed = |headers: &[(&str, &str)]| framing(&pairs(headers));
        assert_eq!(framed(&[]), Ok(Framing::ToEnd));
        assert_eq!(framed(&[("content-length", "5")]), Ok(Framing::Length(5)));
        let chunked = ("transfer-encoding", "Chunked");
        assert_eq!(framed(&[chunked]), Ok(Framing::Chunked));
        for ambiguous in [
            &[("content-length", "5"), ("content-length", "5")][..],
            &[("content-length", "5"), chunked],
            &[chunked, chunked],
            // Another coding is not chunks.
            &[("transfer-encoding", "gzip")],
            &[("transfer-encoding", "gzip, chunked")],
            &[("content-length", "five")],
            &[("content-length", "-5")],
        ] {
            assert_eq!(framed(ambiguous), Err(Broken), "{ambiguous:?}");
        }
        assert_eq!(status("HTTP/1.1 200 OK"), Some(200));
        assert_eq!(status("HTTP/1.1 503"), Some(503));
        for line in [
            "HTTP/1.0 200 OK",
            "HTTP/1.1 20 OK",
            "HTTP/1.1 2000",
            "HTTP/1.1 2x0 OK",
            "200 OK",
        ] {
            assert_eq!(status(line), None, "{line}");
        }
    }

    async fn chunks(body: &[u8], most: usize) -> Result<Vec<u8>, Broken> {
        let headers = pairs(&[("transfer-encoding", "chunked")]);
        answer_body(&mut BufReader::new(body), &headers, most).await
    }

    #[tokio::test]
    async fn an_answer_in_chunks_is_read_whole_within_its_bound() {
        let mut written = Vec::new();
        let mut chunked = Chunked::begin(&mut written, "text/plain").await.unwrap();
        chunked.piece(b"hello ").await.unwrap();
        chunked.piece(b"").await.unwrap();
        chunked.piece(b"world").await.unwrap();
        chunked.end().await.unwrap();
        let body = written
            .split(|b| *b == b'\n')
            .skip(5)
            .collect::<Vec<_>>()
            .join(&b'\n');
        assert_eq!(chunks(&body, 11).await.unwrap(), b"hello world");
        assert_eq!(chunks(&body, 10).await, Err(Broken));
    }

    #[tokio::test]
    async fn a_chunk_that_is_not_what_it_says_is_broken_before_room_is_made_for_it() {
        for body in [
            // A size past every bound, and one that would wrap a count.
            &b"ffffffff\r\n"[..],
            b"5\r\nhello\r\nffffffffffffffff\r\n",
            b"fffffffffffffffff\r\n",
            b"\r\n",
            b"5;ext=1\r\nhello\r\n0\r\n\r\n",
            b"+5\r\nhello\r\n0\r\n\r\n",
            b"5\r\nhelloX\r\n0\r\n\r\n",
            b"5\r\nhel",
            // A trailer nobody reads.
            b"0\r\nx: 1\r\n\r\n",
            b"5\r\nhello\r\n",
        ] {
            let read = chunks(body, 1 << 20).await;
            assert_eq!(read, Err(Broken), "{}", String::from_utf8_lossy(body));
        }
        assert_eq!(chunks(b"0\r\n\r\n", 0).await.unwrap(), b"");
    }
}
