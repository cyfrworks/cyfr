// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A teller of the test's own, over the socket a home reaches one by. It
//! holds no key: what it seals for a program says which revision of the
//! credential it was asked for, and it masks that wherever a program writes
//! it, however it is cut. It renews an account for as long as the test says.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use prima::teller::{
    Answer, Control, Disclosing, Envelope, FRAME_HEAD_BYTES, Flow, Frame, FrameKind, Grant, Job,
    Recipient, TellerRefusal, Variable,
};
use sanctum::Custody;
use sanctum::testing::recipient::seal;
use serde_json::{Map, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::task::AbortHandle;

/// What the teller has for the credential at `revision`.
pub fn secret(revision: u64) -> String {
    format!("sk-canary-{revision:010}")
}

/// The same as a program may write it, which nobody but the teller knows it
/// by.
pub fn encoded(revision: u64) -> String {
    format!("c2stY2FuYXJ5-{revision:010}")
}

const MASK: &str = "[REDACTED]";

#[derive(Default)]
struct Said {
    /// What each stream was masked of: how many credentials.
    masks: Mutex<Vec<usize>>,
    /// All that was handed over to be masked.
    raw: Mutex<Vec<u8>>,
    /// Whether it masks nothing any more.
    is_down: AtomicBool,
    /// The revision of each account it was asked to renew.
    renews: Mutex<Vec<u64>>,
    /// Until when what it renews one to is good. None while the provider
    /// renews nothing.
    good_until: Mutex<Option<u64>>,
}

pub struct Teller {
    at: PathBuf,
    said: Arc<Said>,
    listens: AbortHandle,
}

impl Drop for Teller {
    fn drop(&mut self) {
        self.listens.abort();
        let _ = std::fs::remove_file(&self.at);
    }
}

impl Teller {
    pub fn serve() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("opus-teller-{}-{nth}.sock", std::process::id());
        let at = std::env::temp_dir().join(name);
        let _ = std::fs::remove_file(&at);
        let listener = UnixListener::bind(&at).unwrap();
        let said = Arc::<Said>::default();
        let serving = said.clone();
        let listens = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(serves(stream, serving.clone()));
            }
        });
        Self {
            at,
            said,
            listens: listens.abort_handle(),
        }
    }

    pub fn custody(&self) -> Custody {
        Custody::new(&self.at)
    }

    /// Whether it can mask nothing from here on.
    pub fn is_down(&self, is_down: bool) {
        self.said.is_down.store(is_down, Ordering::Relaxed);
    }

    /// What an account is renewed to is good until `at` from here on, or the
    /// provider renews none.
    pub fn renews_until(&self, at: Option<u64>) {
        *self.said.good_until.lock().unwrap() = at;
    }

    /// The revision of each account it was asked to renew.
    pub fn renews(&self) -> Vec<u64> {
        self.said.renews.lock().unwrap().clone()
    }

    /// Of how many credentials each stream so far was masked.
    pub fn masks(&self) -> Vec<usize> {
        self.said.masks.lock().unwrap().clone()
    }

    /// All it was handed to mask.
    pub fn raw(&self) -> String {
        String::from_utf8(self.said.raw.lock().unwrap().clone()).unwrap()
    }
}

async fn hears(stream: &mut UnixStream) -> Option<Frame> {
    let mut head = [0; FRAME_HEAD_BYTES];
    stream.read_exact(&mut head).await.ok()?;
    let (kind, length) = FrameKind::read(head).unwrap();
    let mut payload = vec![0; length];
    stream.read_exact(&mut payload).await.ok()?;
    Some(Frame::read(kind, payload).unwrap())
}

async fn says(stream: &mut UnixStream, frame: impl Into<Frame>) {
    // Whoever left hears nothing.
    let _ = stream.write_all(&frame.into().write().unwrap()).await;
}

async fn serves(mut stream: UnixStream, said: Arc<Said>) {
    let Some(Frame::Control(control)) = hears(&mut stream).await else {
        return;
    };
    match *control {
        Control::Job(Job::Disclose {
            generation,
            values,
            to,
        }) => {
            let its = |it: &Disclosing| {
                let of = &it.binding;
                to.is_of(of.home, of.athanor, generation)
            };
            assert!(values.iter().all(its));
            let Recipient::Session { programs, .. } = &to else {
                panic!("it is asked for a program");
            };
            let value = |variable: &Variable| match variable {
                Variable::Text(text) => text.clone(),
                Variable::Value(at) => secret(values[*at].binding.revision),
            };
            let programs = programs.iter().map(|(name, variables)| {
                let variables = variables.iter();
                let variables = variables.map(|(name, it)| (name.clone(), value(it).into()));
                (name.clone(), Value::Object(variables.collect()))
            });
            let environment = Value::Object(programs.collect::<Map<_, _>>()).to_string();
            let sealed = seal(values[0].binding.home, &to, environment.as_bytes());
            says(&mut stream, Answer::Disclosed(sealed)).await;
        }
        Control::Job(Job::Exchange {
            grant: Grant::Refresh { account, .. },
            ..
        }) => {
            said.renews.lock().unwrap().push(account.binding.revision);
            let good_until = *said.good_until.lock().unwrap();
            let answer = match good_until {
                Some(at) => Answer::Granted {
                    envelope: Envelope("renewed".to_owned()),
                    expires_at: Some(at),
                    scopes: None,
                },
                None => Answer::Refused {
                    why: TellerRefusal::GrantRefused,
                    sent: true,
                },
            };
            says(&mut stream, answer).await;
        }
        Control::Job(Job::Mask { disclosed, .. }) if !said.is_down.load(Ordering::Relaxed) => {
            said.masks.lock().unwrap().push(disclosed.len());
            let known = disclosed.iter().map(|it| it.binding.revision);
            let known: Vec<_> = known.flat_map(|it| [secret(it), encoded(it)]).collect();
            says(&mut stream, Answer::Masking).await;
            let mut held = String::new();
            while let Some(frame) = hears(&mut stream).await {
                let is_over = match frame {
                    Frame::Data(bytes) => {
                        let took = bytes.len() as u64;
                        said.raw.lock().unwrap().extend(&bytes);
                        held.push_str(std::str::from_utf8(&bytes).unwrap());
                        says(&mut stream, Flow::Ack { bytes: took }).await;
                        false
                    }
                    Frame::Control(_) => true,
                };
                for secret in &known {
                    held = held.replace(secret, MASK);
                }
                // What may be the beginning of one waits for the rest.
                let begins = |at: &usize| known.iter().any(|it| it.starts_with(&held[*at..]));
                let waits = (0..held.len()).find(begins).filter(|_| !is_over);
                let rest = held.split_off(waits.unwrap_or(held.len()));
                let whole = std::mem::replace(&mut held, rest);
                if !whole.is_empty() {
                    says(&mut stream, Frame::Data(whole.into_bytes())).await;
                }
                if is_over {
                    says(&mut stream, Flow::End).await;
                    return;
                }
            }
        }
        _ => {}
    }
}
