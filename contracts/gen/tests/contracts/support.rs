// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where the contracts are, and the three ways a home is called from
//! outside.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::time::Duration;

use contracts_gen::stub_home::Rejection;
use contracts_gen::stub_home::sync::{FromHome, FromKernel, Hello, VERSION};
use contracts_gen::stub_home::websocket::{self, End, Incoming, Reader};
use serde_json::Value;
use serde_json::value::RawValue;

/// How long anything here may take to be answered.
const WITHIN: Duration = Duration::from_secs(20);

/// The workspace's root.
pub fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

pub fn text(path: &str) -> String {
    let at = root().join(path);
    std::fs::read_to_string(at).unwrap_or_else(|why| panic!("{path}: {why}"))
}

/// The JSON file at `path`, from the root.
pub fn read(path: &str) -> Value {
    serde_json::from_str(&text(path)).unwrap_or_else(|why| panic!("{path}: {why}"))
}

/// The tables of authority, which also sign each of `signed` for under its
/// row: an operation of a family that is no home's.
pub fn authority(signed: &[(&str, &str)]) -> Value {
    let mut tables = read(contracts_gen::load::AUTHORITY);
    for (name, row) in signed {
        let rows = tables["fresh"].as_array_mut().unwrap();
        let held = rows.iter_mut().find(|held| held["row"] == *row).unwrap();
        let signed = serde_json::json!({ "name": name, "kernel_only": true });
        held["operations"].as_array_mut().unwrap().push(signed);
    }
    tables
}

/// The names of the files in `folder`, from the root, in their order.
pub fn files(folder: &str) -> Vec<String> {
    let entries = std::fs::read_dir(root().join(folder));
    let entries = entries.unwrap_or_else(|why| panic!("{folder}: {why}"));
    let mut names: Vec<String> = entries
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect();
    names.sort_unstable();
    names
}

/// What a request presents.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum As {
    Person,
    Key,
    Nobody,
}

/// One connection that asks one thing after another.
pub struct Http {
    pub from: BufReader<TcpStream>,
    host: SocketAddr,
}

pub struct Response {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: String,
}

impl Response {
    pub fn header(&self, name: &str) -> Option<&str> {
        let mut headers = self.headers.iter();
        headers
            .find(|(held, _)| held == name)
            .map(|(_, value)| value.as_str())
    }
}

impl Http {
    pub fn connects(host: SocketAddr) -> Self {
        let stream = TcpStream::connect(host).unwrap();
        stream.set_read_timeout(Some(WITHIN)).unwrap();
        stream.set_nodelay(true).unwrap();
        Self {
            from: BufReader::new(stream),
            host,
        }
    }

    pub fn asks(&mut self, who: As, line: &str, headers: &[(&str, &str)], body: &str) -> Response {
        let host = self.host;
        let mut request = format!("{line} HTTP/1.1\r\nhost: {host}\r\n");
        request += &match who {
            As::Person => format!("cookie: cyfr_session=one\r\norigin: http://{host}\r\n"),
            As::Key => "authorization: Bearer key\r\n".to_owned(),
            As::Nobody => String::new(),
        };
        for (name, value) in headers {
            request += &format!("{name}: {value}\r\n");
        }
        request += &format!("content-length: {}\r\n\r\n{body}", body.len());
        self.from.get_mut().write_all(request.as_bytes()).unwrap();
        self.answered()
    }

    pub fn posts(&mut self, who: As, path: &str, headers: &[(&str, &str)], body: &str) -> Response {
        let typed = [&[("content-type", "application/json")], headers].concat();
        self.asks(who, &format!("POST {path}"), &typed, body)
    }

    fn line(&mut self) -> String {
        let mut line = String::new();
        self.from.read_line(&mut line).unwrap();
        line.trim_end().to_owned()
    }

    fn answered(&mut self) -> Response {
        let status = self.line();
        let status = status.split(' ').nth(1).and_then(|it| it.parse().ok());
        let mut headers = Vec::new();
        loop {
            let line = self.line();
            let Some((name, value)) = line.split_once(": ") else {
                break;
            };
            headers.push((name.to_owned(), value.to_owned()));
        }
        let mut response = Response {
            status: status.expect("an answer has a status"),
            headers,
            body: String::new(),
        };
        let length = response.header("content-length");
        let length = length.map_or(0, |length| length.parse().unwrap());
        let mut body = vec![0; length];
        self.from.read_exact(&mut body).unwrap();
        response.body = String::from_utf8(body).unwrap();
        response
    }
}

/// A kernel's socket.
pub struct Kernel(Reader<BufReader<TcpStream>>);

impl Kernel {
    /// Opens one and says hello.
    pub fn connects(host: SocketAddr, who: As) -> Self {
        let mut kernel = Self::opens(host, who);
        kernel.says(&FromKernel::Hello(Hello::of(VERSION, None)));
        kernel
    }

    /// Opens one, and says nothing yet.
    pub fn opens(host: SocketAddr, who: As) -> Self {
        let mut http = Http::connects(host);
        let asks = [
            ("connection", "Upgrade"),
            ("upgrade", "websocket"),
            ("sec-websocket-version", "13"),
            ("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="),
        ];
        let switched = http.asks(who, "GET /sync", &asks, "");
        assert_eq!(switched.status, 101);
        let accept = switched.header("sec-websocket-accept");
        assert_eq!(accept, Some("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="));
        Self(Reader::new(http.from, End::Client))
    }

    pub fn says(&mut self, frame: &FromKernel) {
        websocket::say(self.wire(), End::Client, &frame.write()).unwrap();
    }

    /// The connection, to write what no kernel would.
    pub fn wire(&mut self) -> &mut TcpStream {
        self.0.other().get_mut()
    }

    /// What comes next, or none once the connection is over.
    pub fn next(&mut self) -> Option<Incoming> {
        self.0.hears().ok()
    }

    pub fn hears(&mut self) -> Incoming {
        self.next().expect("something comes")
    }

    /// The next frame of the home's.
    pub fn frame(&mut self) -> FromHome {
        match self.hears() {
            Incoming::Text(text) => {
                FromHome::read(&text).unwrap_or_else(|| panic!("no frame of a home's: {text}"))
            }
            other => panic!("no frame: {other:?}"),
        }
    }
}

/// The rejection that `value` is.
pub fn rejection(value: &Value) -> Rejection {
    let raw = RawValue::from_string(value.to_string()).unwrap();
    Rejection::read(&raw).unwrap_or_else(|| panic!("no rejection: {value}"))
}
