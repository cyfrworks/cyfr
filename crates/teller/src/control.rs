// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a teller that serves is asked of its own files, by this program run
//! again as its own user (`transfer.rs`). It is a socket in the teller's own
//! folder, which nobody else enters, and the kernel says who is at the other
//! end: never the home, which has no job for any of it.
//!
//! One line of JSON is asked. What is answered are the lines the one that
//! asks says itself, and then `DONE`, or why there are none.

use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::os::unix::net::UnixStream as StdStream;
use std::time::Duration;

use prima::teller::IntakeKey;
use prima::{HomeId, json};
use rustix::fs::Mode;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{UnixListener, UnixStream};
use tokio::time::{sleep, timeout};

use crate::folder::Folder;
use crate::teller::Teller;
use crate::transfer::{Why, bundle, said};
use crate::{Refused, Stop, log, policy};

pub(crate) const SOCKET: &str = "control.sock";

/// The teller's own user, and nobody of its group, where the home is.
const UMASK: Mode = Mode::from_raw_mode(0o177);

/// The most that ask at once. The rest wait to be accepted.
pub(crate) const MAX_ASKING: usize = 4;

/// How long either end has for each line.
const WITHIN: Duration = Duration::from_secs(10);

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

/// Answers the one thing `stream` asks, if it is of this process's own user.
pub(crate) async fn answers(teller: &Teller, mut stream: UnixStream) {
    let uid = stream.peer_cred().ok().map(|peer| peer.uid());
    if uid != Some(rustix::process::geteuid().as_raw()) {
        return log::stranger("not_the_teller", uid);
    }
    let mut line = String::new();
    let mut reads = tokio::io::BufReader::new((&mut stream).take(4096));
    let read = timeout(WITHIN, reads.read_line(&mut line)).await;
    let asked = read.is_ok().then(|| serde_json::from_str::<Asked>(&line));
    let Some(Ok(asked)) = asked else {
        return;
    };
    if asked.follow {
        return follows(teller, &asked, &mut stream).await;
    }
    let said = teller.custody(asked.home).and_then(|it| said(&it, &asked));
    if asked.to.is_some() {
        log::exported(said.as_ref().err());
    }
    let answer = said.map_or_else(
        |why| format!("{REFUSED}{}", why.0),
        |lines| [&lines[..], &[DONE.to_owned()]].concat().join("\n"),
    );
    say(&mut stream, &answer).await;
}

async fn say(stream: &mut UnixStream, line: &str) -> bool {
    let line = format!("{line}\n");
    let written = timeout(WITHIN, stream.write_all(line.as_bytes())).await;
    matches!(written, Ok(Ok(())))
}

/// Says which files the teller has, and again each time that is another, until
/// whoever asked is gone. A teller that has none yet, or whose policy is being
/// written, has nothing to say until it has.
async fn follows(teller: &Teller, asked: &Asked, stream: &mut UnixStream) {
    let mut greeted = teller.served.subscribe();
    let policy = || teller.folder.read(policy::FILE).ok().flatten();
    let mut told = Vec::new();
    loop {
        // Before anything is read: a change that comes after is one more turn.
        greeted.mark_unchanged();
        let read = policy();
        match teller.custody(asked.home).and_then(|it| said(&it, asked)) {
            Ok(said) if said != told => {
                if !say(stream, &said.join("\n")).await {
                    return;
                }
                told = said;
            }
            Err(why @ Why::OTHER_HOME) => {
                say(stream, &format!("{REFUSED}{}", why.0)).await;
                return;
            }
            _ => {}
        }
        let is_another = async {
            while policy() == read {
                sleep(LOOKS).await;
            }
        };
        // Whoever asked says nothing more: what is read next is their end.
        let mut end = [0; 1];
        tokio::select! {
            _ = greeted.changed() => {}
            () = is_another => {}
            _ = stream.read(&mut end) => return,
        }
    }
}

/// Asks the teller that holds `folder`, and has `say` say each line it
/// answers. It is false where that one is not there, or is gone before it
/// answered, and nothing was said then.
pub(crate) fn ask(
    folder: &Folder,
    asked: &Asked,
    say: impl Fn(&str) -> Result<(), Stop>,
) -> Result<bool, Stop> {
    let asks = || {
        let mut stream = StdStream::connect(folder.at(SOCKET))?;
        stream.set_read_timeout((!asked.follow).then_some(WITHIN))?;
        let text = json::text(asked).unwrap_or_default() + "\n";
        stream.write_all(text.as_bytes())?;
        std::io::Result::Ok(stream)
    };
    let Ok(stream) = asks() else {
        return Ok(false);
    };
    let answers = BufReader::new(stream.take(2 * bundle::MAX_BYTES as u64));
    let mut lines = Vec::new();
    for line in answers.lines().map_while(Result::ok) {
        if let Some(why) = line.strip_prefix(REFUSED) {
            return Err(Refused::Transfer(why.to_owned()).into());
        } else if line == DONE {
            let said = lines.iter().try_for_each(|it: &String| say(it));
            return said.map(|()| true);
        } else if asked.follow {
            say(&line)?;
        } else {
            lines.push(line);
        }
    }
    // Whoever follows a teller does so until that ends.
    Ok(asked.follow)
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::os::unix::net::UnixListener as StdListener;

    use super::*;
    use crate::testing::{Scratch, home};

    /// What comes of an answer of these bytes, and what was said of it.
    fn told(answer: &[u8], follow: bool) -> (Result<bool, String>, Vec<String>) {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let listener = StdListener::bind(folder.at(SOCKET)).unwrap();
        let asked = Asked {
            home: home(),
            transfer: String::new(),
            to: None,
            follow,
        };
        let said = RefCell::new(Vec::new());
        let done = std::thread::scope(|scope| {
            scope.spawn(|| {
                let (stream, _) = listener.accept().unwrap();
                let mut line = String::new();
                BufReader::new(&stream).read_line(&mut line).unwrap();
                assert_eq!(serde_json::from_str::<Asked>(&line).unwrap().follow, follow);
                (&stream).write_all(answer).unwrap();
            });
            ask(&folder, &asked, |line| {
                said.borrow_mut().push(line.to_owned());
                Ok(())
            })
        });
        (done.map_err(|why| why.to_string()), said.into_inner())
    }

    /// Half an answer is none: it is asked for again, and nothing was said.
    #[test]
    fn an_answer_is_said_whole_or_not_at_all() {
        let nothing = (Ok(false), Vec::new());
        assert_eq!(told(b"", false), nothing);
        assert_eq!(told(b"CYFR_CUSTODY={}\n", false), nothing);
        assert_eq!(told(b"CYFR_CUSTODY={}\nCYFR_BUNDLE={\"v\"", false), nothing);
        assert_eq!(
            told(b"CYFR_CUSTODY={}\nCYFR_BUNDLE={}\nDON", false),
            nothing
        );
        let both = vec!["CYFR_CUSTODY={}".to_owned(), "CYFR_BUNDLE={}".to_owned()];
        let whole = told(b"CYFR_CUSTODY={}\nCYFR_BUNDLE={}\nDONE\n", false);
        assert_eq!(whole, (Ok(true), both));
        let refused = told(b"CYFR_CUSTODY={}\nREFUSED never_served: why\n", false);
        assert_eq!(refused, (Err("never_served: why".to_owned()), Vec::new()));
        // Whoever follows is told each as it comes, and ends with the teller.
        let followed = told(b"CYFR_CUSTODY={}\n", true);
        assert_eq!(followed, (Ok(true), vec!["CYFR_CUSTODY={}".to_owned()]));
    }

    #[test]
    fn a_teller_that_is_not_there_answers_nothing() {
        let scratch = Scratch::new();
        let asked = Asked {
            home: home(),
            transfer: String::new(),
            to: None,
            follow: true,
        };
        let done = ask(&scratch.folder(), &asked, |_| panic!("it is said"));
        assert!(!done.unwrap());
    }
}
