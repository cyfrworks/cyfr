// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Writing an account to the account directory's stand-in
//! (tests/registry-stand-in/standin.py), as an account's own page writes it to
//! a directory: the genesis, and then each entry after the one before it. It
//! is on this machine and speaks plain HTTP/1.0, and nowhere else is written
//! to.

use std::io::{Read as _, Write as _};
use std::net::{SocketAddr, TcpStream, ToSocketAddrs as _};
use std::time::Duration;

use crate::{Failed, failed};

/// How long the stand-in may take to answer.
const WITHIN: Duration = Duration::from_secs(10);

pub(crate) struct StandIn {
    at: SocketAddr,
    host: String,
}

impl StandIn {
    /// The one at `url`, which is `http://<address of this machine>:<port>`.
    pub(crate) fn at(url: &str) -> Result<Self, Failed> {
        let host = url
            .strip_prefix("http://")
            .map(|it| it.trim_end_matches('/'));
        let host = host.ok_or_else(|| Failed(format!("stand_in {url} is no http address")))?;
        let at = host.to_socket_addrs().map_err(failed(url))?;
        // cyfr.run holds real people's accounts, and is never written to.
        let at = at.into_iter().find(|at| at.ip().is_loopback());
        let elsewhere = || Failed(format!("stand_in {url} is not on this machine"));
        Ok(Self {
            at: at.ok_or_else(elsewhere)?,
            host: host.to_owned(),
        })
    }

    /// Has it hold `log`, whole, for the account `identifier`. What it holds
    /// already it answers as it did before.
    pub(crate) fn holds(&self, identifier: &str, log: &[String]) -> Result<(), Failed> {
        for (seq, entry) in log.iter().enumerate() {
            let path = match seq {
                0 => "/directory/v1/register".to_owned(),
                _ => format!("/directory/v1/{identifier}/append"),
            };
            self.post(&path, entry).map_err(failed(format!(
                "the stand-in did not take entry {seq} of {identifier}"
            )))?;
        }
        Ok(())
    }

    fn post(&self, path: &str, body: &str) -> Result<(), Failed> {
        let answered = || -> std::io::Result<String> {
            let mut stream = TcpStream::connect_timeout(&self.at, WITHIN)?;
            stream.set_read_timeout(Some(WITHIN))?;
            stream.set_write_timeout(Some(WITHIN))?;
            let (host, length) = (&self.host, body.len());
            let head = format!(
                "POST {path} HTTP/1.0\r\nHost: {host}\r\nContent-Type: application/json\r\n\
                 Content-Length: {length}\r\n\r\n"
            );
            stream.write_all(head.as_bytes())?;
            stream.write_all(body.as_bytes())?;
            let mut answer = String::new();
            stream.read_to_string(&mut answer)?;
            Ok(answer)
        };
        let answer = answered().map_err(failed(&self.host))?;
        let status = answer.split(' ').nth(1).unwrap_or_default();
        if status == "200" {
            return Ok(());
        }
        let said = answer.rsplit("\r\n\r\n").next().unwrap_or_default();
        Err(Failed(format!("it answered {status} {said}")))
    }
}
