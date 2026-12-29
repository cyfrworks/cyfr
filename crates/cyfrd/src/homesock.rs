// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The sockets at which whoever hosts a home answers it, and it alone: one
//! question on each connection and its answer, each a text behind how long it
//! is, in four bytes, the greatest first. The next connection finds a host that
//! was started again.

use std::io::{self, ErrorKind};
use std::path::Path;

use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::UnixStream;

/// `text` behind how long it is.
pub(crate) fn framed(text: &[u8]) -> Vec<u8> {
    let length = u32::try_from(text.len()).unwrap_or(u32::MAX);
    [&length.to_be_bytes(), text].concat()
}

/// The text that comes on `from`, of `most` bytes at the most: one that is said
/// to be longer is not waited for.
pub(crate) async fn text(from: &mut (impl AsyncRead + Unpin), most: usize) -> io::Result<Vec<u8>> {
    let length = from.read_u32().await? as usize;
    if length > most {
        return Err(ErrorKind::InvalidData.into());
    }
    let mut text = vec![0; length];
    from.read_exact(&mut text).await?;
    Ok(text)
}

/// The text that is answered at `at` to what was `asked`, which is framed.
pub(crate) async fn exchange(at: &Path, asked: &[u8], most: usize) -> io::Result<Vec<u8>> {
    let mut stream = UnixStream::connect(at).await?;
    stream.write_all(asked).await?;
    text(&mut stream, most).await
}
