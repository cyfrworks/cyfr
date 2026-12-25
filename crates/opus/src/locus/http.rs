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

/// A connection that broke, or bytes that are no HTTP.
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

impl Head {
    /// The header `name`, when it is given exactly once.
    pub(crate) fn header(&self, name: &str) -> Option<&str> {
        let mut given = self.headers.iter().filter(|(given, _)| given == name);
        let (_, value) = given.next()?;
        given.next().is_none().then_some(value.as_str())
    }

    /// The length its body declares. A body that declares none, or comes in
    /// chunks, is not read.
    pub(crate) fn body_bytes(&self) -> Option<usize> {
        if self.header("transfer-encoding").is_some() {
            return None;
        }
        self.header("content-length")?.parse().ok()
    }

    /// Whether the connection is kept once this request is answered.
    pub(crate) fn keeps(&self) -> bool {
        !self
            .header("connection")
            .is_some_and(|value| value.eq_ignore_ascii_case("close"))
    }
}

/// One line without its end, counted against what the head may still span.
async fn line<R: AsyncBufRead + Unpin>(from: &mut R, left: &mut usize) -> Result<String, Broken> {
    let mut bytes = Vec::new();
    let mut bounded = from.take(*left as u64 + 1);
    let read = bounded.read_until(b'\n', &mut bytes).await;
    let read = read.map_err(|_| Broken)?;
    if read == 0 || read > *left || bytes.pop() != Some(b'\n') {
        return Err(Broken);
    }
    *left -= read;
    if bytes.last() == Some(&b'\r') {
        bytes.pop();
    }
    String::from_utf8(bytes).map_err(|_| Broken)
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
        let (name, value) = line.split_once(':').ok_or(Broken)?;
        if headers.len() == MAX_HEADERS || name.is_empty() || name.contains(' ') {
            return Err(Broken);
        }
        headers.push((name.to_ascii_lowercase(), value.trim().to_owned()));
    }
}

/// The next request's head, or none when the other side is done.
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

/// Writes one whole answer.
pub(crate) async fn write_answer<W: AsyncWrite + Unpin>(
    to: &mut W,
    status: u16,
    content_type: &str,
    body: &[u8],
    keep: bool,
) -> Result<(), Broken> {
    let connection = if keep { "keep-alive" } else { "close" };
    let head = format!(
        "HTTP/1.1 {status} {}\r\ncontent-type: {content_type}\r\ncontent-length: {}\r\n\
         connection: {connection}\r\n\r\n",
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
             connection: keep-alive\r\n\r\n"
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

/// The body of an answer whose head is read: of its declared length, in
/// chunks, or everything until the other side is done.
async fn answer_body<R: AsyncBufRead + Unpin>(
    from: &mut R,
    headers: &[(String, String)],
    most: usize,
) -> Result<Vec<u8>, Broken> {
    let header = |name: &str| headers.iter().find(|(given, _)| given == name);
    if header("transfer-encoding").is_some() {
        let mut body = Vec::new();
        loop {
            let mut left = MAX_HEAD_BYTES;
            let size = line(from, &mut left).await?;
            let size = size.split(';').next().unwrap_or_default().trim();
            let size = usize::from_str_radix(size, 16).map_err(|_| Broken)?;
            if body.len() + size > most {
                return Err(Broken);
            }
            if size == 0 {
                // Trailers, which nobody reads, and the empty line.
                while !line(from, &mut left).await?.is_empty() {}
                return Ok(body);
            }
            body.extend(read_exactly(from, size).await?);
            if !line(from, &mut left).await?.is_empty() {
                return Err(Broken);
            }
        }
    }
    match header("content-length") {
        Some((_, length)) => {
            let length = length.parse().ok().filter(|length| *length <= most);
            read_exactly(from, length.ok_or(Broken)?).await
        }
        None => {
            let mut body = Vec::new();
            let mut bounded = from.take(most as u64 + 1);
            bounded.read_to_end(&mut body).await.map_err(|_| Broken)?;
            (body.len() <= most).then_some(body).ok_or(Broken)
        }
    }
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
        let mut parts = first.splitn(3, ' ');
        let (Some("HTTP/1.1"), Some(status)) = (parts.next(), parts.next()) else {
            return Err(Broken);
        };
        let status: u16 = status.parse().map_err(|_| Broken)?;
        let headers = self::headers(&mut stream, &mut left).await?;
        let body = answer_body(&mut stream, &headers, most).await?;
        Ok((status, body))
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
        let bytes = b"POST /host/v1/renew?x=1 HTTP/1.1\r\nX-Cyfr-Auth: v1 a=b\r\nContent-Length: 2\r\n\r\nhi";
        let mut from = BufReader::new(&bytes[..]);
        let head = read_head(&mut from).await.unwrap().unwrap();
        assert_eq!(
            (head.method.as_str(), head.path.as_str()),
            ("POST", "/host/v1/renew")
        );
        assert_eq!(head.header("x-cyfr-auth"), Some("v1 a=b"));
        assert_eq!(head.body_bytes(), Some(2));
        assert!(head.keeps());
        assert_eq!(read_exactly(&mut from, 2).await.unwrap(), b"hi");
        // Nothing more is a connection that is done.
        assert!(read_head(&mut from).await.unwrap().is_none());
    }

    #[tokio::test]
    async fn a_head_that_is_no_http_or_past_its_bound_is_broken() {
        for bytes in [
            &b"POST /x HTTP/1.0\r\n\r\n"[..],
            b"POST /x\r\n\r\n",
            b"POST /x HTTP/1.1\r\nno colon\r\n\r\n",
            b"POST /x HTTP/1.1\r\nhalf",
        ] {
            assert_eq!(head(bytes).await.map(drop), Err(Broken));
        }
        let long = format!(
            "POST /x HTTP/1.1\r\na: {}\r\n\r\n",
            "x".repeat(MAX_HEAD_BYTES)
        );
        assert_eq!(head(long.as_bytes()).await.map(drop), Err(Broken));
        // A header given twice is no header, and a body in chunks has no
        // length.
        let twice = b"POST /x HTTP/1.1\r\na: 1\r\na: 2\r\ntransfer-encoding: chunked\r\ncontent-length: 1\r\n\r\n";
        let head = head(twice).await.unwrap().unwrap();
        assert_eq!((head.header("a"), head.body_bytes()), (None, None));
    }

    #[tokio::test]
    async fn an_answer_in_chunks_is_read_whole_within_its_bound() {
        let mut written = Vec::new();
        let mut chunked = Chunked::begin(&mut written, "text/plain").await.unwrap();
        chunked.piece(b"hello ").await.unwrap();
        chunked.piece(b"").await.unwrap();
        chunked.piece(b"world").await.unwrap();
        chunked.end().await.unwrap();
        let mut from = BufReader::new(&written[..]);
        let mut left = MAX_HEAD_BYTES;
        assert_eq!(line(&mut from, &mut left).await.unwrap(), "HTTP/1.1 200 OK");
        let headers = headers(&mut from, &mut left).await.unwrap();
        let read = |most| {
            let mut from = BufReader::new(from.buffer());
            let headers = headers.clone();
            async move { answer_body(&mut from, &headers, most).await }
        };
        assert_eq!(read(11).await.unwrap(), b"hello world");
        assert_eq!(read(10).await, Err(Broken));
    }
}
