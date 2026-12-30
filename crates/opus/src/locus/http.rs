// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! HTTP/1.1 as a home asks its Locus's builds and programs over it, and no
//! more: a request with a body of a declared length, and an answer that is
//! whole or comes in chunks. Every size is bounded before it is read.

use std::time::Duration;

use tokio::io::{
    AsyncBufRead, AsyncBufReadExt, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader,
};
use tokio::net::TcpStream;

use crate::ports::RoleBytes;

/// The most bytes a request's or an answer's head spans.
pub(crate) const MAX_HEAD_BYTES: usize = 16 * 1024;
const MAX_HEADERS: usize = 64;
/// How long a connection takes at most to be made, where what is asked on
/// it may take far longer to be answered.
const CONNECT: Duration = Duration::from_secs(5);

/// A connection that broke, or bytes that are no HTTP as these wires speak
/// it. Nothing more is read from the connection it came on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Broken;

/// Every value of the header `name`.
pub(crate) fn given<'h>(headers: &'h [(String, String)], name: &str) -> Vec<&'h str> {
    let named = headers.iter().filter(|(given, _)| given == name);
    named.map(|(_, value)| value.as_str()).collect()
}

/// A length as a header declares it: digits and nothing else.
pub(crate) fn length(text: &str) -> Option<usize> {
    let digits = (1..=10).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_digit());
    digits.then(|| text.parse().ok()).flatten()
}

/// One line without its end, counted against what the head may still span.
/// A line ends in a carriage return and a line feed, and holds neither.
pub(crate) async fn line<R: AsyncBufRead + Unpin>(
    from: &mut R,
    left: &mut usize,
) -> Result<String, Broken> {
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

pub(crate) async fn headers<R: AsyncBufRead + Unpin>(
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

pub(crate) async fn read_exactly<R: AsyncBufRead + Unpin>(
    from: &mut R,
    bytes: usize,
) -> Result<Vec<u8>, Broken> {
    let mut body = vec![0; bytes];
    from.read_exact(&mut body).await.map_err(|_| Broken)?;
    Ok(body)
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

/// The bytes of the next chunk, as the line before it says.
async fn chunk_size<R: AsyncBufRead + Unpin>(from: &mut R) -> Result<usize, Broken> {
    let mut left = MAX_HEAD_BYTES;
    let size = line(from, &mut left).await?;
    let hex = (1..=8).contains(&size.len()) && size.bytes().all(|b| b.is_ascii_hexdigit());
    let size = hex.then(|| usize::from_str_radix(&size, 16).ok()).flatten();
    size.ok_or(Broken)
}

/// Takes the empty line that ends a chunk.
async fn chunk_end<R: AsyncBufRead + Unpin>(from: &mut R) -> Result<(), Broken> {
    let mut left = MAX_HEAD_BYTES;
    let ended = line(from, &mut left).await?.is_empty();
    ended.then_some(()).ok_or(Broken)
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
                let size = chunk_size(from).await?;
                // The bound is held before a byte of the chunk is made room
                // for.
                let whole = body.len().checked_add(size).filter(|whole| *whole <= most);
                whole.ok_or(Broken)?;
                body.extend(read_exactly(from, size).await?);
                // The empty line after a chunk. After the last, which has
                // nothing in it, it ends the answer: no trailer is read.
                chunk_end(from).await?;
                if size == 0 {
                    return Ok(body);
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

/// Why there is no next line.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NoLine {
    /// The connection broke, or the body ended within a line.
    Broken,
    /// The line goes on past the most one may span.
    TooLong,
}

impl From<Broken> for NoLine {
    fn from(Broken: Broken) -> Self {
        Self::Broken
    }
}

/// What is left of a body that is read as it comes.
#[derive(Debug, Clone, Copy)]
enum Left {
    /// So many bytes, and then the end.
    Bytes(usize),
    /// So many of a chunk, its empty line, and then another chunk.
    OfChunk(usize),
    /// A chunk that is not begun.
    Chunk,
    /// Everything until the other side is done.
    ToEnd,
}

/// The body of an answer, read a line at a time as each comes. What is held
/// of it is one line.
pub(crate) struct Lines<R> {
    from: R,
    left: Left,
}

impl<R: AsyncBufRead + Unpin> Lines<R> {
    fn new(from: R, headers: &[(String, String)]) -> Result<Self, Broken> {
        let left = match framing(headers)? {
            Framing::Length(length) => Left::Bytes(length),
            Framing::Chunked => Left::Chunk,
            Framing::ToEnd => Left::ToEnd,
        };
        Ok(Self { from, left })
    }

    /// How many bytes may be read next, which is none at the body's end. A
    /// chunk's end is read with the next one's beginning, so a line is there
    /// as soon as its last byte is.
    async fn room(&mut self) -> Result<usize, Broken> {
        if let Left::OfChunk(0) = self.left {
            chunk_end(&mut self.from).await?;
            self.left = Left::Chunk;
        }
        if let Left::Chunk = self.left {
            self.left = match chunk_size(&mut self.from).await? {
                0 => {
                    chunk_end(&mut self.from).await?;
                    Left::Bytes(0)
                }
                size => Left::OfChunk(size),
            };
        }
        Ok(match self.left {
            Left::Bytes(left) | Left::OfChunk(left) => left,
            Left::ToEnd => usize::MAX,
            Left::Chunk => 0,
        })
    }

    /// The next line without the newline that ends it, of at most `most`
    /// bytes with it, or none once the body has ended after one.
    pub(crate) async fn next(&mut self, most: usize) -> Result<Option<Vec<u8>>, NoLine> {
        let mut read = Vec::new();
        loop {
            let room = self.room().await?.min(most - read.len());
            let mut part = (&mut self.from).take(room as u64);
            let got = part.read_until(b'\n', &mut read).await;
            let got = got.map_err(|_| NoLine::Broken)?;
            match &mut self.left {
                Left::Bytes(left) | Left::OfChunk(left) => *left -= got,
                Left::Chunk | Left::ToEnd => {}
            }
            if read.ends_with(b"\n") {
                read.pop();
                return Ok(Some(read));
            }
            if read.len() == most {
                return Err(NoLine::TooLong);
            }
            if got == 0 {
                let ended = matches!(self.left, Left::Bytes(0) | Left::ToEnd) && read.is_empty();
                return if ended { Ok(None) } else { Err(NoLine::Broken) };
            }
        }
    }
}

/// Posts `body` to `path` over `stream` and reads the head of its answer:
/// the status, and the headers.
async fn ask<S: AsyncBufRead + AsyncWrite + Unpin>(
    stream: &mut S,
    (authority, path): (&str, &str),
    headers: &[(&str, &str)],
    body: &[u8],
) -> Result<(u16, Vec<(String, String)>), Broken> {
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
    let first = line(stream, &mut left).await?;
    let status = status(&first).ok_or(Broken)?;
    Ok((status, self::headers(stream, &mut left).await?))
}

/// Posts `body` to `path` of the server at `authority` (`host:port`), on the
/// connection that `connects` makes, and answers the lines of its answer, unread,
/// whatever its status: its last line says more. How long all of it may take is
/// its caller's to say.
pub(crate) async fn open(
    connects: impl Future<Output = Result<RoleBytes, Broken>>,
    authority: &str,
    path: &str,
    headers: &[(&str, &str)],
    body: &[u8],
) -> Result<Lines<BufReader<RoleBytes>>, Broken> {
    let connected = tokio::time::timeout(CONNECT, connects);
    let stream = connected.await.map_err(|_| Broken)??;
    let mut stream = BufReader::new(stream);
    let (_, headers) = ask(&mut stream, (authority, path), headers, body).await?;
    Lines::new(stream, &headers)
}

/// A connection to `authority` in the clear.
pub(crate) async fn plain(authority: &str) -> Result<RoleBytes, Broken> {
    let stream = TcpStream::connect(authority).await.map_err(|_| Broken)?;
    Ok(Box::new(stream))
}

/// Posts `body` to `path` of the server at `authority` (`host:port`), on the
/// connection that `connects` makes, and reads its answer whole: its status and at
/// most `most` bytes. Anything else within `within`, and nothing at all, is
/// `Broken`.
pub(crate) async fn post(
    connects: impl Future<Output = Result<RoleBytes, Broken>>,
    (authority, path): (&str, &str),
    headers: &[(&str, &str)],
    body: &[u8],
    most: usize,
    within: Duration,
) -> Result<(u16, Vec<u8>), Broken> {
    let asked = async {
        let mut stream = BufReader::new(connects.await?);
        let (status, headers) = ask(&mut stream, (authority, path), headers, body).await?;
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

    #[tokio::test]
    async fn a_header_that_is_none_or_past_its_bound_is_broken() {
        async fn read(bytes: &[u8]) -> Result<Vec<(String, String)>, Broken> {
            headers(&mut BufReader::new(bytes), &mut { MAX_HEAD_BYTES }).await
        }
        let given = read(b"A-B: 1\r\nc:\td \r\n\r\nhi").await.unwrap();
        assert_eq!(given, pairs(&[("a-b", "1"), ("c", "d")]));
        for bytes in [
            // A line ends in both characters, and holds neither.
            &b"a: b\n\n"[..],
            b"a: b\rc\r\n\r\n",
            b"no colon\r\n\r\n",
            b"na me: 1\r\n\r\n",
            b": 1\r\n\r\n",
            // A folded line.
            b"a: 1\r\n b\r\n\r\n",
            b"a: \x01\r\n\r\n",
            b"a: 1\r\nhalf",
            b"",
        ] {
            let text = String::from_utf8_lossy(bytes);
            assert_eq!(read(bytes).await, Err(Broken), "{text}");
        }
        let long = format!("a: {}\r\n\r\n", "x".repeat(MAX_HEAD_BYTES));
        assert_eq!(read(long.as_bytes()).await, Err(Broken));
    }

    #[test]
    fn a_length_is_digits_and_nothing_else() {
        assert_eq!(length("7"), Some(7));
        for other in ["", "+1", "1, 1", "0x1", "99999999999", " 1"] {
            assert_eq!(length(other), None, "{other:?}");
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
        let body = b"6\r\nhello \r\n5\r\nworld\r\n0\r\n\r\n";
        assert_eq!(chunks(body, 11).await.unwrap(), b"hello world");
        assert_eq!(chunks(body, 10).await, Err(Broken));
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

    /// Every line of a body framed so, each within `most` bytes, and how it
    /// ended.
    async fn lines(
        framed: &[(&str, &str)],
        body: &[u8],
        most: usize,
    ) -> (Vec<String>, Result<(), NoLine>) {
        // Read a few bytes at a time, as they may come.
        let from = BufReader::with_capacity(3, body);
        let mut lines = Lines::new(from, &pairs(framed)).unwrap();
        let mut read = Vec::new();
        loop {
            match lines.next(most).await {
                Ok(Some(line)) => read.push(String::from_utf8(line).unwrap()),
                Ok(None) => return (read, Ok(())),
                Err(why) => return (read, Err(why)),
            }
        }
    }

    const CHUNKED: (&str, &str) = ("transfer-encoding", "chunked");

    #[tokio::test]
    async fn a_body_is_read_a_line_at_a_time_however_it_is_framed() {
        let both = vec!["one".to_owned(), String::new(), "three".to_owned()];
        let length = ("content-length", "11");
        for (framed, body) in [
            (&[][..], &b"one\n\nthree\n"[..]),
            (&[length], b"one\n\nthree\nand more"),
            // A line's end is no chunk's end.
            (&[CHUNKED], b"5\r\none\n\n\r\n6\r\nthree\n\r\n0\r\n\r\n"),
            (
                &[CHUNKED],
                b"2\r\non\r\n3\r\ne\n\n\r\n1\r\nt\r\n5\r\nhree\n\r\n0\r\n\r\n",
            ),
        ] {
            let read = lines(framed, body, 6).await;
            assert_eq!(read, (both.clone(), Ok(())), "{framed:?}");
        }
        assert_eq!(lines(&[], b"", 6).await, (Vec::new(), Ok(())));
    }

    #[tokio::test]
    async fn a_line_past_its_bound_is_let_go_and_one_cut_short_is_no_line() {
        let one = vec!["one".to_owned()];
        for (framed, body, why) in [
            // The bound counts the newline.
            (&[][..], &b"one\nthree\n"[..], NoLine::TooLong),
            (
                &[CHUNKED],
                b"4\r\none\n\r\nffffffff\r\nthree and on",
                NoLine::TooLong,
            ),
            (&[], b"one\ntw", NoLine::Broken),
            (&[("content-length", "6")], b"one\ntw", NoLine::Broken),
            (&[("content-length", "9")], b"one\n", NoLine::Broken),
            (&[CHUNKED], b"4\r\none\n", NoLine::Broken),
            (&[CHUNKED], b"4\r\none\n\r\n", NoLine::Broken),
            (&[CHUNKED], b"4\r\none\n\r\n0\r\n", NoLine::Broken),
            (&[CHUNKED], b"4\r\none\nX\r\n", NoLine::Broken),
            (&[CHUNKED], b"4\r\none\n\r\n+1\r\n", NoLine::Broken),
            (&[CHUNKED], b"6\r\none\ntw\r\n0\r\n\r\n", NoLine::Broken),
        ] {
            let read = lines(framed, body, 5).await;
            let text = String::from_utf8_lossy(body);
            assert_eq!(read, (one.clone(), Err(why)), "{framed:?} {text:?}");
        }
    }
}
