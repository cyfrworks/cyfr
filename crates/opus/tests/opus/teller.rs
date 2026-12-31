// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A teller at its socket, as far as a run's calls ask it: it discloses one
//! secret and masks by the very rule the real one does. It opens no envelope
//! and proves nothing of custody.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use prima::mask::Forms;
use prima::teller::{
    Answer, Control, End, Exchange, FRAME_HEAD_BYTES, Flow, Frame, FrameKind, Job, MAX_DATA_BYTES,
};
use sanctum::Custody;
use sanctum::testing::recipient::seal;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::watch;

/// What this teller holds, in the place of every credential there is.
pub const SECRET: &str = "sk-live-7f3Aq9";
/// Another, a key file with the line ends of Windows.
pub const KEY_FILE: &str = "-----BEGIN KEY-----\r\nMIIEvQ7f3Aq9\r\n-----END KEY-----\r\n";

pub struct Teller {
    path: PathBuf,
    /// The jobs it was asked, by their names.
    asked: Arc<Mutex<Vec<&'static str>>>,
    /// How many bytes it was handed to mask, each time it was.
    looked: Arc<Mutex<Vec<usize>>>,
    /// Whether it answers nobody.
    away: Arc<AtomicBool>,
    /// Whether it seals what it is asked to disclose, or keeps that back.
    seals: watch::Sender<bool>,
}

impl Teller {
    pub fn serve() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let made = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("cyfr-opus-teller-{}-{made}", std::process::id());
        let path = std::env::temp_dir().join(name);
        let listener = UnixListener::bind(&path).unwrap();
        let (asked, away) = (Arc::default(), Arc::new(AtomicBool::new(false)));
        let looked = Arc::<Mutex<Vec<usize>>>::default();
        let (seals, sealing) = watch::channel(true);
        let teller = Self {
            path,
            asked: Arc::clone(&asked),
            looked: looked.clone(),
            away: away.clone(),
            seals,
        };
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                if away.load(Ordering::SeqCst) {
                    // It has the job, and breaks the wire: nobody asks again.
                    tokio::spawn(breaks(stream));
                } else {
                    let heard = (asked.clone(), looked.clone(), sealing.clone());
                    tokio::spawn(one(stream, heard));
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

    pub fn looked(&self) -> Vec<usize> {
        self.looked.lock().unwrap().clone()
    }

    /// It has what it is asked to disclose and seals none of it from here
    /// on, or seals it all.
    pub fn keeps_back(&self, kept: bool) {
        self.seals.send_replace(!kept);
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

/// What it was asked and handed, and whether it seals.
type Heard = (
    Arc<Mutex<Vec<&'static str>>>,
    Arc<Mutex<Vec<usize>>>,
    watch::Receiver<bool>,
);

async fn one(mut stream: UnixStream, (asked, looked, mut sealing): Heard) {
    let mut exchange = Exchange::new();
    let Some(Frame::Control(control)) = hears(&mut stream, &mut exchange).await else {
        return;
    };
    let Control::Job(job) = *control else {
        panic!("a job comes first")
    };
    match job {
        Job::Disclose {
            generation,
            to,
            values,
        } => {
            asked.lock().unwrap().push("disclose");
            assert_eq!(values.len(), 1);
            let of = &values[0].binding;
            assert!(to.is_of(of.home, of.athanor, generation));
            // Never closed: the teller that seals has the other end.
            let _ = sealing.wait_for(|seals| *seals).await;
            let sealed = seal(of.home, &to, SECRET.as_bytes());
            says(&mut stream, &mut exchange, Answer::Disclosed(sealed).into()).await;
        }
        Job::Mask { disclosed, .. } => {
            asked.lock().unwrap().push("mask");
            assert!(!disclosed.is_empty());
            says(&mut stream, &mut exchange, Answer::Masking.into()).await;
            let forms = Forms::of_credentials(&[SECRET, KEY_FILE]);
            let (mut masks, mut out, mut handed) = (forms.stream(), Vec::new(), 0);
            loop {
                match hears(&mut stream, &mut exchange).await {
                    Some(Frame::Data(bytes)) => {
                        out.extend(masks.push(&bytes));
                        handed += bytes.len();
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
            looked.lock().unwrap().push(handed);
            for piece in out.chunks(MAX_DATA_BYTES) {
                // No more is said than the home has taken of what came before.
                while exchange.room(End::Teller) < piece.len() {
                    if hears(&mut stream, &mut exchange).await.is_none() {
                        return;
                    }
                }
                says(&mut stream, &mut exchange, Frame::Data(piece.to_vec())).await;
            }
            says(&mut stream, &mut exchange, Flow::End.into()).await;
        }
        other => panic!("{other:?} is not asked here"),
    }
}
