// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a teller that serves is asked of its own files, by this program run
//! again as its own user (`transfer.rs`). It is a socket in the teller's own
//! folder, which nobody else enters, and the kernel says who is at the other
//! end: never the home, which has no job for any of it.
//!
//! One line of JSON is asked. What is answered are the lines the one that
//! asks says itself, and then `DONE`, or why there are none.

use std::io;
use std::time::Duration;

use prima::teller::IntakeKey;
use prima::{HomeId, json};
use rustix::fs::Mode;
use serde::{Deserialize, Serialize};
use tokio::io::{
    AsyncBufRead, AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _, BufReader,
};
use tokio::net::{UnixListener, UnixStream};
use tokio::time::{Instant, sleep, timeout_at};

use crate::folder::Folder;
use crate::teller::Teller;
use crate::transfer::{Why, bundle, said};
use crate::{Refused, Stop, log, policy};

pub(crate) const SOCKET: &str = "control.sock";

/// The teller's own user, and nobody of its group, where the home is.
const UMASK: Mode = Mode::from_raw_mode(0o177);

/// The most that ask at once, and the most of them that follow, who stay. The
/// rest wait to be accepted.
pub(crate) const MAX_ASKING: usize = 4;
pub(crate) const MAX_FOLLOWING: usize = 2;

/// How long whoever asks one thing has until it is answered whole, and each
/// change that is told whoever follows.
pub(crate) const WITHIN: Duration = Duration::from_secs(5);

/// The most of a line that is asked, or told of a change, and the most of all
/// that is answered to one thing: more than a bundle.
const MAX_LINE_BYTES: u64 = 4096;
const MAX_ANSWER_BYTES: u64 = 2 * bundle::MAX_BYTES as u64;

/// How often the policy is looked at while somebody follows: its operator
/// changes that, and tells nobody.
const LOOKS: Duration = Duration::from_secs(1);

/// What a refusal's words follow, and what is said last of what is none.
const REFUSED: &str = "REFUSED ";
const DONE: &str = "DONE";

#[derive(Serialize, Deserialize)]
pub(crate) struct Asked {
    pub(crate) home: HomeId,
    pub(crate) transfer: String,
    /// Whom the files are to be sealed to, if they are.
    pub(crate) to: Option<IntakeKey>,
    /// To be told of each change from then on.
    pub(crate) follow: bool,
}

/// Listens in `folder`, which this process holds: a socket that is there is a
/// teller's that ended without a word.
pub(crate) fn listen(folder: &Folder) -> Result<UnixListener, Stop> {
    let removed = folder.remove(SOCKET);
    rustix::process::umask(UMASK);
    let bound = removed.and_then(|()| UnixListener::bind(folder.at(SOCKET)));
    bound.map_err(Stop::failed("binding control.sock"))
}

/// The next line of `from`, whole and within `most`, or none where it ends
/// before one begins.
async fn heard(from: &mut (impl AsyncBufRead + Unpin), most: u64) -> io::Result<Option<String>> {
    let mut line = String::new();
    let read = from.take(most).read_line(&mut line).await?;
    match line.pop() {
        None if read == 0 => Ok(None),
        Some('\n') => Ok(Some(line)),
        _ => Err(io::ErrorKind::InvalidData.into()),
    }
}

/// Whether `uid` is the teller's `own`, which is never the machine's own user.
fn is_own(uid: Option<u32>, own: u32) -> bool {
    own != 0 && uid == Some(own)
}

/// Answers the one thing `stream` asks, if it is of this process's own user.
pub(crate) async fn answers(teller: &Teller, stream: UnixStream) {
    let uid = stream.peer_cred().ok().map(|peer| peer.uid());
    if !is_own(uid, rustix::process::geteuid().as_raw()) {
        return log::stranger("not_the_teller", None);
    }
    let (until, mut stream) = (Instant::now() + WITHIN, BufReader::new(stream));
    let line = timeout_at(until, heard(&mut stream, MAX_LINE_BYTES)).await;
    let line = line.ok().and_then(|line| line.ok().flatten());
    let Some(Ok(asked)) = line.map(|line| serde_json::from_str::<Asked>(&line)) else {
        return;
    };
    if asked.follow {
        // One that finds no place asks again, as of a teller that is gone.
        if let (None, Ok(_place)) = (&asked.to, teller.followers.try_acquire()) {
            follows(teller, &asked, &mut stream).await;
        }
        return;
    }
    let said = teller.custody(asked.home).and_then(|it| said(&it, &asked));
    if asked.to.is_some() {
        log::exported(said.as_ref().err());
    }
    let answer = said.map_or_else(
        |why| format!("{REFUSED}{}", why.0),
        |lines| [&lines[..], &[DONE.to_owned()]].concat().join("\n"),
    );
    say(&mut stream, &answer, until).await;
}

async fn say(stream: &mut BufReader<UnixStream>, line: &str, until: Instant) -> bool {
    let line = format!("{line}\n");
    let written = timeout_at(until, stream.write_all(line.as_bytes())).await;
    matches!(written, Ok(Ok(())))
}

/// Says that whoever asked is followed by what they are told, and then which
/// files the teller has, and again each time that is another, until they are
/// gone. A teller that has none yet, or whose policy is being written, has
/// nothing to say until it has.
async fn follows(teller: &Teller, asked: &Asked, stream: &mut BufReader<UnixStream>) {
    let mut greeted = teller.served.subscribe();
    let mut told = String::new();
    if !say(stream, DONE, Instant::now() + WITHIN).await {
        return;
    }
    loop {
        // Before anything is read: a change that comes after is one more turn.
        greeted.mark_unchanged();
        let custody = teller.custody(asked.home);
        // The policy of what is said, and not one read beside it. None where
        // nothing reads: that is looked at again whatever is there then.
        let policy = custody.as_ref().ok().map(|it| it.policy.clone());
        let next = match custody.and_then(|it| said(&it, asked)) {
            Ok(said) => said.join("\n"),
            Err(why @ Why::OTHER_HOME) => format!("{REFUSED}{}", why.0),
            Err(_) => told.clone(),
        };
        if next != told && !say(stream, &next, Instant::now() + WITHIN).await {
            return;
        }
        told = next;
        let read = || teller.folder.read(policy::FILE).ok();
        let is_another = async {
            sleep(LOOKS).await;
            while policy.is_some() && read() == policy {
                sleep(LOOKS).await;
            }
        };
        // Whoever asked says nothing more: what is read next is their end.
        let mut end = [0; 1];
        tokio::select! {
            _ = stream.read(&mut end) => return,
            _ = greeted.changed() => {}
            () = is_another => {}
        }
    }
}

/// Asks the teller that holds `folder`, and has each line that it answers
/// said once the answer is whole. Whether it was, by `until`: a teller that
/// began or ended meanwhile is asked again. Whoever follows is told each
/// change from then on, until the teller ends between two of them.
pub(crate) async fn ask(
    folder: &Folder,
    asked: &Asked,
    until: Instant,
    say: impl Fn(&str) -> Result<(), Stop>,
) -> Result<bool, Stop> {
    let answer = async {
        let mut stream = BufReader::new(UnixStream::connect(folder.at(SOCKET)).await?);
        let text = json::text(asked).unwrap_or_default() + "\n";
        stream.write_all(text.as_bytes()).await?;
        // Whoever follows is first said to follow, in one line and no other.
        let most = if asked.follow {
            MAX_LINE_BYTES
        } else {
            MAX_ANSWER_BYTES
        };
        let (mut lines, mut all) = (Vec::new(), (&mut stream).take(most));
        while let Some(line) = heard(&mut all, most).await? {
            if line == DONE {
                return Ok((stream, lines));
            } else if line.starts_with(REFUSED) {
                return Ok((stream, vec![line]));
            } else if asked.follow {
                break;
            }
            lines.push(line);
        }
        Err(io::Error::from(io::ErrorKind::UnexpectedEof))
    };
    let Ok(Ok((mut stream, lines))) = timeout_at(until, answer).await else {
        return Ok(false);
    };
    let say = |line: &str| match line.strip_prefix(REFUSED) {
        Some(why) => Err(Refused::Transfer(why.to_owned()).into()),
        None => say(line),
    };
    lines.iter().try_for_each(|line| say(line))?;
    let mut goes_on = asked.follow;
    while goes_on {
        let next = heard(&mut stream, MAX_LINE_BYTES).await;
        let next = next.map_err(Stop::failed("following the teller"))?;
        goes_on = next.is_some();
        next.iter().try_for_each(|line| say(line))?;
    }
    Ok(true)
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::io::{BufRead as _, Read as _, Write as _};
    use std::os::unix::net::{UnixListener as StdListener, UnixStream as StdStream};

    use super::*;
    use crate::loci::Loci;
    use crate::policy::Policy;
    use crate::testing::{Scratch, home};
    use crate::{leaving, process};

    fn asked(follow: bool) -> Asked {
        Asked {
            home: home(),
            transfer: String::new(),
            to: None,
            follow,
        }
    }

    /// What comes of asking `stub`, which has the one connection there is, and
    /// what was said of it.
    fn asks(
        follow: bool,
        within: Duration,
        stub: impl FnOnce(StdStream) + Send,
    ) -> (Result<bool, String>, Vec<String>) {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let listener = StdListener::bind(folder.at(SOCKET)).unwrap();
        let said = RefCell::new(Vec::new());
        let done = std::thread::scope(|scope| {
            scope.spawn(|| {
                let (stream, _) = listener.accept().unwrap();
                let mut line = String::new();
                let mut reads = std::io::BufReader::new(&stream);
                reads.read_line(&mut line).unwrap();
                assert_eq!(serde_json::from_str::<Asked>(&line).unwrap().follow, follow);
                stub(stream);
            });
            process::runtime().unwrap().block_on(async {
                let until = Instant::now() + within;
                let say = |line: &str| {
                    said.borrow_mut().push(line.to_owned());
                    Ok(())
                };
                ask(&folder, &asked(follow), until, say).await
            })
        });
        (done.map_err(|why| why.to_string()), said.into_inner())
    }

    fn told(answer: &[u8], follow: bool) -> (Result<bool, String>, Vec<String>) {
        asks(follow, WITHIN, |mut stream| {
            let _ = stream.write_all(answer);
        })
    }

    /// Half an answer is none: it is asked for again, and nothing was said.
    #[test]
    fn an_answer_is_said_whole_or_not_at_all() {
        let nothing = (Ok(false), Vec::new());
        for half in [
            &b""[..],
            b"CYFR_CUSTODY={}\n",
            b"CYFR_CUSTODY={}\nCYFR_BUNDLE={\"v\"",
            b"CYFR_CUSTODY={}\nCYFR_BUNDLE={}\nDON",
            b"CYFR_CUSTODY={}\nCYFR_BUNDLE={}\nDONE",
            b"CYFR_CUSTODY={}\nREFUSED never_served: wh",
            b"CYFR_CUSTODY=\xff\nDONE\n",
        ] {
            assert_eq!(told(half, false), nothing);
        }
        let both = vec!["CYFR_CUSTODY={}".to_owned(), "CYFR_BUNDLE={}".to_owned()];
        let whole = told(b"CYFR_CUSTODY={}\nCYFR_BUNDLE={}\nDONE\n", false);
        assert_eq!(whole, (Ok(true), both));
        let refused = told(b"CYFR_CUSTODY={}\nREFUSED never_served: why\n", false);
        assert_eq!(refused, (Err("never_served: why".to_owned()), Vec::new()));
        // No more is read of one than there can be.
        let endless = vec![b'x'; 1 + 2 * bundle::MAX_BYTES];
        assert_eq!(told(&endless, false), nothing);
    }

    /// Whoever follows is told each as it comes, whole, and ends well where the
    /// teller ends between two of them alone.
    #[test]
    fn who_follows_is_told_whole_lines_until_the_teller_ends() {
        // One that ends before it took this on is asked again.
        let long = [&b"REFUSED "[..], &[b'x'; 5_000], b"\n"].concat();
        for before in [
            &b""[..],
            b"DON",
            b"DONE",
            b"CYFR_CUSTODY={}\n",
            // So is one that says anything before it, or more than a line has.
            b"CYFR_CUSTODY={}\nDONE\n",
            b"CYFR_CUSTODY={}\nREFUSED other_home: why\n",
            b"\nDONE\n",
            &long,
        ] {
            assert_eq!(told(before, true), (Ok(false), Vec::new()));
        }
        let refused = told(b"REFUSED other_home: why\n", true);
        assert_eq!(refused, (Err("other_home: why".to_owned()), Vec::new()));
        assert_eq!(told(b"DONE\n", true), (Ok(true), Vec::new()));
        let one = || vec!["CYFR_CUSTODY={}".to_owned()];
        assert_eq!(told(b"DONE\nCYFR_CUSTODY={}\n", true), (Ok(true), one()));
        let long = [&b"DONE\nCYFR_CUSTODY={}\n"[..], &[b'x'; 5_000], b"\n"].concat();
        for broken in [
            &b"DONE\nCYFR_CUSTODY={}\nCYFR_CUST"[..],
            b"DONE\nCYFR_CUSTODY={}\nCYFR_CUSTODY=\xff\n",
            &long,
        ] {
            let (done, said) = told(broken, true);
            assert!(done.unwrap_err().starts_with("following the teller: "));
            assert_eq!(said, one());
        }
        let refused = told(b"DONE\nCYFR_CUSTODY={}\nREFUSED other_home: why\n", true);
        assert_eq!(refused, (Err("other_home: why".to_owned()), one()));
        // However much it comes to in all.
        let line = "x".repeat(4_000);
        let count = 2 * bundle::MAX_BYTES / line.len() + 2;
        let all = format!("DONE\n{}", format!("{line}\n").repeat(count));
        let (done, said) = told(all.as_bytes(), true);
        assert_eq!((done, said.len()), (Ok(true), count));
    }

    /// One bound is on all of it: a teller that takes the question and says
    /// nothing, or that never comes to an end, is given up on in time. Whoever
    /// follows waits for no second line.
    #[test]
    fn a_teller_that_does_not_end_its_answer_is_not_waited_for() {
        for follow in [false, true] {
            for says in [&b""[..], b"x", b"x\n"] {
                // The one that is given up on before its bound has a long one.
                let early = follow && says == b"x\n";
                let within = Duration::from_millis(if early { 60_000 } else { 300 });
                let began = std::time::Instant::now();
                let came = asks(follow, within, |mut stream| {
                    // Until whoever asked is gone.
                    stream
                        .set_read_timeout(Some(Duration::from_millis(20)))
                        .unwrap();
                    while !matches!(stream.read(&mut [0]), Ok(0)) {
                        if stream.write_all(says).is_err() {
                            break;
                        }
                    }
                });
                assert_eq!(came, (Ok(false), Vec::new()));
                let took = began.elapsed();
                assert_eq!(took < within, early, "{took:?}");
                assert!(took < Duration::from_secs(30), "{took:?}");
            }
        }
        // Nor is one that takes no more connections.
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let _listener = StdListener::bind(folder.at(SOCKET)).unwrap();
        let asks = || async {
            let until = Instant::now() + Duration::from_millis(1);
            ask(&folder, &asked(false), until, |_| panic!("it is said")).await
        };
        let began = std::time::Instant::now();
        process::runtime().unwrap().block_on(async {
            let mut waiting = Vec::new();
            while let Ok(stream) = UnixStream::connect(folder.at(SOCKET)).await {
                waiting.push(stream);
                assert!(waiting.len() < 10_000, "it is never full");
            }
            assert!(!asks().await.unwrap());
        });
        assert!(began.elapsed() < WITHIN);
    }

    #[test]
    fn a_teller_that_is_not_there_answers_nothing() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let done = process::runtime().unwrap().block_on(async {
            let until = Instant::now() + WITHIN;
            ask(&folder, &asked(true), until, |_| panic!("it is said")).await
        });
        assert!(!done.unwrap());
    }

    #[test]
    fn the_machines_own_user_is_nobodys_teller() {
        let others = [
            (Some(0), 0),
            (Some(0), 7),
            (Some(7), 0),
            (Some(8), 7),
            (None, 7),
            (None, 0),
        ];
        assert!(is_own(Some(7), 7));
        assert_eq!(others.map(|(uid, own)| is_own(uid, own)), [false; 6]);
    }

    fn teller(scratch: &Scratch) -> Teller {
        let policy = Policy::read(None).unwrap();
        Teller::new(
            scratch.folder(),
            policy,
            Loci::default(),
            leaving::places().0,
        )
    }

    /// What is answered to `text`, after which nothing more is asked.
    async fn answered(teller: &Teller, text: &[u8]) -> String {
        let (mut ours, theirs) = UnixStream::pair().unwrap();
        let asks = async {
            let _ = ours.write_all(text).await;
            let _ = ours.shutdown().await;
            let mut answer = String::new();
            // One that was not read to its end is reset.
            let _ = ours.read_to_string(&mut answer).await;
            answer
        };
        tokio::join!(asks, answers(teller, theirs)).0
    }

    #[tokio::test]
    async fn what_is_no_whole_question_is_answered_nothing() {
        let scratch = Scratch::new();
        let teller = teller(&scratch);
        let text = serde_json::to_string(&asked(false)).unwrap();
        let whole = answered(&teller, format!("{text}\n").as_bytes()).await;
        assert!(whole.starts_with("REFUSED never_served: "), "{whole}");
        let padded = |length: usize| format!("{text:length$}\n");
        let fits = answered(&teller, padded(4_095).as_bytes()).await;
        assert_eq!(fits, whole);
        let key = crate::keyring::Intake::drawn().public();
        let both = Asked {
            to: Some(key),
            ..asked(true)
        };
        let both = serde_json::to_string(&both).unwrap() + "\n";
        for none in [
            "",
            "\n",
            "{}\n",
            // As it was cut off, though it reads.
            &text,
            &padded(4_096),
            // Who follows is given no file.
            &both,
        ] {
            assert_eq!(answered(&teller, none.as_bytes()).await, "", "{none:.60}");
        }
    }

    /// Those that stay leave places for who asks once.
    #[tokio::test]
    async fn no_more_follow_than_leave_room_for_who_asks_once() {
        const { assert!(MAX_FOLLOWING < MAX_ASKING) };
        let scratch = Scratch::new();
        let teller = teller(&scratch);
        let text = serde_json::to_string(&asked(true)).unwrap() + "\n";
        let mut following = Vec::new();
        let mut held: Vec<std::pin::Pin<Box<dyn Future<Output = ()>>>> = Vec::new();
        for _ in 0..MAX_FOLLOWING {
            let (ours, theirs) = UnixStream::pair().unwrap();
            let mut ours = BufReader::new(ours);
            ours.write_all(text.as_bytes()).await.unwrap();
            let mut answers = Box::pin(answers(&teller, theirs));
            let line = tokio::select! {
                () = &mut answers => panic!("it does not stay"),
                line = heard(&mut ours, 99) => line.unwrap(),
            };
            assert_eq!(line.as_deref(), Some(DONE));
            following.push(ours);
            held.push(answers);
        }
        assert_eq!(answered(&teller, text.as_bytes()).await, "");
        let once = serde_json::to_string(&asked(false)).unwrap() + "\n";
        assert_ne!(answered(&teller, once.as_bytes()).await, "");
        // One that goes leaves its place.
        following.pop();
        held.pop().unwrap().await;
        assert_eq!(answered(&teller, text.as_bytes()).await, "DONE\n");
    }
}
