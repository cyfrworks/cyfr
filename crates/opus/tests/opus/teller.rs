// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A teller at its socket, as far as a run's calls ask it: it discloses one
//! secret and masks by the very rule the real one does. It opens no envelope
//! and proves nothing of custody.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use prima::locus::envelope::write_ok;
use prima::mask::Forms;
use prima::teller::{
    Answer, Control, End, Exchange, FRAME_HEAD_BYTES, Flow, Frame, FrameKind, Job, MAX_FRAME_BYTES,
};
use sanctum::Custody;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};

/// What this teller holds, in the place of every credential there is.
pub const SECRET: &str = "sk-live-7f3Aq9";

pub struct Teller {
    path: PathBuf,
    /// The jobs it was asked, by their names.
    asked: Arc<Mutex<Vec<&'static str>>>,
    /// Whether it answers nobody.
    away: Arc<AtomicBool>,
}

impl Teller {
    pub fn serve() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let made = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("cyfr-opus-teller-{}-{made}", std::process::id());
        let path = std::env::temp_dir().join(name);
        let listener = UnixListener::bind(&path).unwrap();
        let (asked, away) = (Arc::default(), Arc::new(AtomicBool::new(false)));
        let teller = Self {
            path,
            asked: Arc::clone(&asked),
            away: away.clone(),
        };
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                if away.load(Ordering::SeqCst) {
                    // It has the job, and breaks the wire: nobody asks again.
                    tokio::spawn(breaks(stream));
                } else {
                    tokio::spawn(one(stream, asked.clone()));
                }
            }
        });
        teller
    }

    pub fn custody(&self) -> Custody {
        Custody::new(Path::new(&self.path))
    }

    pub fn asked(&self) -> Vec<&'static str> {
        self.asked.lock().unwrap().clone()
    }

    /// It masks nothing and discloses nothing from here on, or does again.
    pub fn goes_away(&self, away: bool) {
        self.away.store(away, Ordering::SeqCst);
    }
}

impl Drop for Teller {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

async fn breaks(mut stream: UnixStream) {
    let mut exchange = Exchange::new();
    let _ = hears(&mut stream, &mut exchange).await;
    let _ = stream.write_all(&[0xff; FRAME_HEAD_BYTES]).await;
}

async fn hears(stream: &mut UnixStream, exchange: &mut Exchange) -> Option<Frame> {
    let mut head = [0; FRAME_HEAD_BYTES];
    stream.read_exact(&mut head).await.ok()?;
    let (kind, length) = FrameKind::read(head).unwrap();
    let mut payload = vec![0; length];
    stream.read_exact(&mut payload).await.ok()?;
    let frame = Frame::read(kind, payload).unwrap();
    exchange.pass(End::Home, &frame).unwrap();
    Some(frame)
}

async fn says(stream: &mut UnixStream, exchange: &mut Exchange, frame: Frame) {
    exchange.pass(End::Teller, &frame).unwrap();
    let _ = stream.write_all(&frame.write().unwrap()).await;
}

async fn one(mut stream: UnixStream, asked: Arc<Mutex<Vec<&'static str>>>) {
    let mut exchange = Exchange::new();
    let Some(Frame::Control(control)) = hears(&mut stream, &mut exchange).await else {
        return;
    };
    let Control::Job(job) = *control else {
        panic!("a job comes first")
    };
    match job {
        Job::Disclose { to, values, .. } => {
            asked.lock().unwrap().push("disclose");
            assert_eq!(values.len(), 1);
            let mut iv = [0; 12];
            getrandom::fill(&mut iv).unwrap();
            let sealed = to.seal(write_ok(&SECRET.into()).as_bytes(), &iv);
            let answer = Answer::Disclosed {
                sealed: sealed.unwrap(),
            };
            says(&mut stream, &mut exchange, answer.into()).await;
        }
        Job::Mask { disclosed, .. } => {
            asked.lock().unwrap().push("mask");
            assert!(!disclosed.is_empty());
            says(&mut stream, &mut exchange, Answer::Masking.into()).await;
            let forms = Forms::of_credentials(&[SECRET]);
            let (mut masks, mut out) = (forms.stream(), Vec::new());
            loop {
                match hears(&mut stream, &mut exchange).await {
                    Some(Frame::Data(bytes)) => {
                        out.extend(masks.push(&bytes));
                        let bytes = bytes.len() as u64;
                        says(&mut stream, &mut exchange, Flow::Ack { bytes }.into()).await;
                    }
                    Some(Frame::Control(control)) => {
                        out.extend(match *control {
                            Control::Flow(Flow::End) => masks.finish(),
                            Control::Flow(Flow::Cut) => masks.cut(),
                            _ => continue,
                        });
                        break;
                    }
                    None => return,
                }
            }
            for piece in out.chunks(MAX_FRAME_BYTES) {
                says(&mut stream, &mut exchange, Frame::Data(piece.to_vec())).await;
            }
            says(&mut stream, &mut exchange, Flow::End.into()).await;
        }
        other => panic!("{other:?} is not asked here"),
    }
}
