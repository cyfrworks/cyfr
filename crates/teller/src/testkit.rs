// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A teller inside a test, which is both its users and its upstream, and
//! the parts of one that a fuzz target gives any bytes to.

use std::net::SocketAddr;
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use prima::Secret;
use prima::mask::Forms;
use prima::teller::{Binding, Envelope, TellerRefusal};
use tokio::io::{AsyncReadExt as _, AsyncWrite, AsyncWriteExt as _};
use tokio::net::UnixStream;

use crate::folder::Folder;
use crate::http::{Said, Sending, Upload};
use crate::leaving::{self, Left};
use crate::loci::Loci;
use crate::policy::Policy;
use crate::request::Ready;
use crate::teller::Teller;
use crate::websocket::Guard;
use crate::wire::Home;
use crate::{Config, Stop, envelope, process, transfer};

/// All that was logged in this process, a line after another.
static LOGGED: Mutex<Vec<u8>> = Mutex::new(Vec::new());

pub(crate) fn keep(line: &[u8]) {
    let mut logged = LOGGED.lock().unwrap_or_else(PoisonError::into_inner);
    logged.extend(line);
    logged.push(b'\n');
}

/// What every teller of this process has logged so far.
pub fn logged() -> Vec<u8> {
    LOGGED
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone()
}

/// A teller that is handed its connections.
#[derive(Clone)]
pub struct Handed(Arc<Teller>, Arc<Mutex<Option<Left>>>);

impl Handed {
    /// The teller of the folder `dir`, whose home's Loci are in the file
    /// `loci`. It dials `upstream` in the place of the address a job pinned,
    /// and only after that one was judged: a test's own is one that is never
    /// dialed.
    pub fn open(
        dir: &Path,
        loci: Option<&Path>,
        upstream: Option<SocketAddr>,
    ) -> Result<Self, Stop> {
        let loci = Loci::at(loci.map(Path::to_owned));
        let (teller, left) = teller(dir, loci, upstream)?;
        Ok(Self(Arc::new(teller), Arc::new(Mutex::new(Some(left)))))
    }

    /// Does the one job `stream` brings. The first also begins what stays
    /// with the connections they leave, on the runtime it is done by.
    pub async fn serve(&self, stream: UnixStream) {
        let left = self.1.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(left) = left {
            #[expect(
                clippy::disallowed_methods,
                reason = "a test's teller has no loop of its own: this ends with it"
            )]
            tokio::spawn(left.over());
        }
        self.0.serve(stream).await;
    }

    /// The envelope of an account's tokens, as `exchange` seals what a
    /// provider granted.
    ///
    /// # Panics
    ///
    /// Where the folder has no key yet: no home was opened.
    pub fn granted(&self, account: &Binding, document: &str) -> Envelope {
        let document = Secret::new(document.as_bytes().to_vec());
        let sealed = self.0.sealing(|keyring| {
            envelope::seal(keyring, account, &document).map_err(|_| TellerRefusal::Internal)
        });
        sealed.expect("a key to seal with")
    }

    /// Whether a key was read.
    pub fn is_warm(&self) -> bool {
        self.0.is_warm()
    }
}

fn teller(dir: &Path, loci: Loci, upstream: Option<SocketAddr>) -> Result<(Teller, Left), Stop> {
    let folder = Folder::open(dir, rustix::process::geteuid().as_raw())?;
    transfer::is_over(&folder)?;
    let policy = Policy::load(&folder)?;
    let (leave, left) = leaving::places();
    let mut teller = Teller::new(folder, policy, loci, leave);
    teller.upstream = upstream;
    Ok((teller, left))
}

/// `serve` for a home that is this very user, which `serve` refuses, and
/// with other waits than its own: for a job, and for the jobs under way. It
/// dials `upstream` as `Handed::open` has it.
pub async fn serve_oneself(
    config: &Config,
    upstream: Option<SocketAddr>,
    idle: Duration,
    stop: Duration,
) -> Result<(), Stop> {
    let waits = process::Waits { idle, stop };
    let loci = Loci::at(config.locus_identities.clone());
    let (teller, left) = teller(&config.dir, loci, upstream)?;
    process::accept(config, teller, left, waits).await
}

/// Runs what a fuzz target asks, which waits for nothing but itself.
fn now<T>(asked: impl Future<Output = T>) -> T {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build();
    runtime.expect("a runtime starts").block_on(asked)
}

/// Writes `bytes` a `piece` at a time, and is gone.
async fn written(mut to: impl AsyncWrite + Unpin, bytes: &[u8], piece: usize) {
    for piece in bytes.chunks(piece) {
        if to.write_all(piece).await.is_err() {
            return;
        }
        tokio::task::yield_now().await;
    }
}

/// Reads `bytes` as a home's, until they or the connection are over.
pub fn read_frames(bytes: &[u8], piece: usize) {
    now(async {
        let Ok((theirs, ours)) = UnixStream::pair() else {
            return;
        };
        let mut home = Home::new(ours);
        // Hung up on as soon as they are none, which ends the writing too.
        let read = async move { while home.turn().await.is_ok() {} };
        tokio::join!(written(theirs, bytes, piece), read);
    });
}

/// All that a home is told of an upstream that answers `answer` to a
/// request with `credential` in it: each header's name and value, and the
/// body behind them.
pub fn answer(credential: &str, answer: &[u8], piece: usize) -> Vec<u8> {
    now(async {
        let mask = Forms::of_credentials(&[credential]);
        let (mut theirs, ours) = tokio::io::duplex(1024 * 1024);
        let upload = Upload::of(0);
        upload.end();
        let sending = Sending {
            ready: Ready {
                name: None,
                address: SocketAddr::from(([127, 0, 0, 1], 0)),
                method: hyper::Method::GET,
                target: hyper::Uri::from_static("/"),
                headers: hyper::HeaderMap::new(),
            },
            upload,
            mask: &mask,
            tls: Policy::nothing_more().tls(),
            response_bytes: 1024 * 1024,
            leave: &leaving::places().0,
            goes_out: || Ok(()),
        };
        let (tell, mut heard) = tokio::sync::mpsc::channel(1);
        let talk = async {
            let _ = sending.talk(Box::new(ours), &tell).await;
            drop(tell);
        };
        let mut told = Vec::new();
        let hear = async {
            while let Some(said) = heard.recv().await {
                match said {
                    Said::Head(head) => {
                        for (name, value) in head.headers {
                            told.extend(format!("{name}: {value}\n").into_bytes());
                        }
                    }
                    Said::Data(bytes) => told.extend(bytes),
                    Said::End | Said::Failed(_) => {}
                }
            }
        };
        let upstream = async {
            // Nobody answers what was not asked yet.
            if theirs.read(&mut [0; 1024]).await.is_ok() {
                written(theirs, answer, piece).await;
            }
        };
        tokio::join!(upstream, talk, hear);
        told
    })
}

/// What a home is passed of what a platform sends over a socket to a bot
/// with `token`.
pub fn passed(token: &str, wire: &[u8], piece: usize) -> Vec<u8> {
    let mask = Forms::of_credentials(&[token]);
    let mut guard = Guard::new(&mask);
    let mut passed = Vec::new();
    for piece in wire.chunks(piece) {
        match guard.push(piece) {
            Ok(bytes) => passed.extend(bytes),
            Err(_) => break,
        }
    }
    passed
}
