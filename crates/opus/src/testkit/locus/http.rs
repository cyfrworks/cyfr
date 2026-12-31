// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! HTTP/1.1 as a role of a Locus answers it, for those a test plays.

use tokio::io::{AsyncBufRead, AsyncBufReadExt, AsyncWrite, AsyncWriteExt};

use crate::locus::http::{Broken, MAX_HEAD_BYTES, given, headers, length, line};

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
