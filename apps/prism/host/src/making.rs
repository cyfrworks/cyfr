// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An account that is made in the app, where the system has a window in which its
//! person makes a passkey (`passkeys`). What is made, signed and sent is what the
//! account's pages make of the same in a browser (`web/account/src/pages/new.js`),
//! byte for byte: `sign_up.json`.
//!
//! **In this order, and in no other.**
//! 1. They choose a name and accept the terms. Nothing is drawn before that.
//! 2. The recovery key is drawn, and signs the entry that the account's log begins
//!    with. So it is known for whom the passkey is to be. The system has them make it
//!    over a number of this app's, which is drawn anew each time: that alone says for
//!    which account a passkey was made.
//! 3. The passkey is held to that number and to the account pages' own site, and the
//!    recovery key signs the entry that lists it.
//! 4. They save the code, and say so. Until then nothing is written down or sent:
//!    whoever stops has lost nothing, and begins anew.
//! 5. Both entries are written down, and only then sent. They are public, and the
//!    recovery key is not there with them. The same two are sent again after an answer
//!    that was lost, and it is made once the log, read back, is these two.
//! 6. The recovery key signs that the terms are accepted and that the name is theirs,
//!    each as it is sent. Then they are in, and the key is gone.
//!
//! **Whoever comes back after a stop signs those two by their passkey,** which says who
//! they are as well: what it signs is held to the account's log before it is sent. So
//! that takes two touches at most. Nobody is in before the name is theirs. So it is after
//! a lock too, once the log was read back: the recovery key is gone by then, since
//! somebody else may be there.
//!
//! **What was begun is not let go of.** From step 5 on there is an account that nobody
//! else finishes, so its two entries stay on the disk until its person is in by it
//! (`Kept::unfinished`), whoever leaves the page meanwhile.
//!
//! **No request to the registry goes out twice.** Where nothing came of one it is asked
//! whose the name is, and that the terms are accepted is signed anew.

use prima::digest::Digest;
use prima::identity::directory::{Name, Unwritten};
use prima::identity::grammar::Address;
use prima::identity::registry::{Operation, Refused, Request, Signed, Terms, Undone, Unoffered};
use prima::identity::web_authn::Registration;
use prima::identity::{
    Change, Entry, Identifier, Signature, Signer, State, recovery, sign_in::PasskeyAnswer,
};
use prima::json::{Members, Value};
use prima::secret::Secret;
use zeroize::Zeroizing;

use crate::curves::Curves;
use crate::keys::{PublicKey, Seed, leaving_no_seed};
use crate::outside::{Draw, Millis, Now, Steady};
use crate::passkeys::{Ask, Given, Made, Make, Ungiven};
use crate::signin::{Called, Directory, Unverified, Verified, is_over, is_signed_by, verified};
use crate::system::page::{MakingStep, Reserved, Signs, TermsFace, Trouble, Unfinished, Unmade};
use crate::wire::{Fields, Private, Unfit};

/// How long until what nothing came of is asked again, and the longest between two
/// tries.
const AGAIN_MS: Millis = 1_000;
const LAST_AGAIN_MS: Millis = 30_000;

/// How often the same terms are accepted again that the registry says are not.
const MOST_ACCEPTED: u8 = 2;

/// The recovery key of an account: the seed that its code spells.
type Recovery = Secret<[u8; 32]>;

/// What is asked of the account service.
#[derive(Debug)]
pub enum Question {
    /// The terms that somebody new accepts.
    Terms,
    /// Whose a name is.
    Holder(Name),
    /// To begin the log of `account` with `entry`.
    Registers {
        account: Identifier,
        entry: Box<Entry>,
    },
    /// To have `entry` come next in it.
    Appends {
        account: Identifier,
        entry: Box<Entry>,
    },
    /// To do what was signed.
    Does(Box<Signed>),
}

/// What came of that.
#[derive(Debug)]
pub enum Answered {
    Terms(Result<Terms, Undone<Unoffered>>),
    /// None where nobody has it.
    Holder(Result<Option<Identifier>, Undone<Refused>>),
    Wrote(Result<(), Undone<Unwritten>>),
    Did(Result<(), Undone<Refused>>),
}

/// What is to be done, in the order given.
#[derive(Debug)]
pub enum Act {
    /// Its page says something else.
    Show,
    /// What was sent from its page is not done, by the name of why.
    Say(&'static str),
    /// `Making::answered` is told what came of it, by that number.
    Asks {
        number: u64,
        question: Question,
    },
    /// The account's log, and what it is called. `Making::read` is told both.
    Read(Identifier),
    Make(Make),
    Ask(Ask),
    /// Written down, in the place of what was of the same account.
    Keep(Box<Begun>),
    /// Nobody can finish that account here, and its person begins anew: nothing of it is
    /// kept.
    LetGo(Identifier),
    Copy(Private),
    /// The name is theirs: whoever the account is of is in.
    IsMade {
        state: Box<State>,
        name: String,
    },
    /// The name is theirs, and nobody showed yet whose that is: they sign in as anybody
    /// does.
    IsTheirs(String),
}

/// What is kept of an account that is being made, once its person saved the code, until
/// they are in by it. None of it is a secret.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Begun {
    pub name: Name,
    /// The version of the terms that they accepted.
    pub terms: String,
    /// Whether the registry has that.
    pub is_accepted: bool,
    /// Whether the name is theirs by now.
    pub is_named: bool,
    /// What the account's log begins with: who it is, and its passkey.
    pub entries: [Entry; 2],
}

impl Begun {
    pub fn account(&self) -> Identifier {
        Identifier::of(&self.entries[0])
    }

    /// The name an authenticator has for its passkey, and that one's public half.
    fn passkey(&self) -> Option<(&[u8], Digest)> {
        match &self.entries[1].change {
            Change::AddKey { key, .. } => Some((&key.credential_id, key.kid())),
            _ => None,
        }
    }

    fn log(&self) -> [Value; 2] {
        self.entries.each_ref().map(Entry::to_json)
    }

    pub fn to_json(&self) -> Value {
        Value::Object(Members::from([
            ("name".to_owned(), self.name.to_string().as_str().into()),
            ("terms".to_owned(), self.terms.as_str().into()),
            ("accepted".to_owned(), Value::Bool(self.is_accepted)),
            ("named".to_owned(), Value::Bool(self.is_named)),
            ("entries".to_owned(), Value::List(self.log().into())),
        ]))
    }

    pub fn read(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "unfinished")?;
        let members = ["name", "terms", "accepted", "named", "entries"];
        fields.only("unfinished", &members, &[])?;
        let entries = |value: &Value| {
            let log = value.as_list()?;
            State::walk(log, &Curves).ok()?;
            let entries: Option<Vec<_>> = log.iter().map(|it| Entry::read(it).ok()).collect();
            <[Entry; 2]>::try_from(entries?).ok()
        };
        let begun = Self {
            name: fields.need("name", |it| Name::parse(it.as_text()?))?,
            terms: fields.need("terms", |it| Some(it.as_text()?.to_owned()))?,
            is_accepted: fields.need("accepted", Value::as_bool)?,
            is_named: fields.need("named", Value::as_bool)?,
            entries: fields.need("entries", entries)?,
        };
        if begun.passkey().is_none() {
            return Err(Unfit("entries"));
        }
        Ok(begun)
    }
}

/// An account whose passkey is being made.
struct Drawn {
    name: Name,
    terms: String,
    recovery: Recovery,
    first: Entry,
    number: [u8; 32],
}

/// An account whose code its person has not said yet that they saved.
struct Saving {
    begun: Begun,
    recovery: Recovery,
    /// Whether the code is out of sight, until they have it shown.
    is_covered: bool,
    is_copied: bool,
    /// Whether they are asked whether they saved it.
    is_asked: bool,
}

/// An account that is on its way to the service.
struct Going {
    begun: Begun,
    /// As long as the process made it. Without, it is for the passkey to sign.
    recovery: Option<Recovery>,
    next: Next,
    /// The account by its log, once that was read back.
    state: Option<Box<State>>,
    /// Whether its person goes on with it: from their press on, after a stop.
    is_on_it: bool,
    /// Whether they showed who they are, by their passkey.
    is_known: bool,
    /// What the passkey is asked to sign.
    signs: Option<Request>,
    /// Why it stopped here last.
    why: Option<Unfinished>,
    /// How often the registry said that these terms are not accepted.
    unaccepted: u8,
}

/// What comes next of it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Next {
    /// It is to be on the disk first.
    Written,
    Registers,
    Appends,
    Reads,
    Accepts,
    Claims,
    /// Whether the name is theirs by now.
    Looks,
    /// Whether there are newer terms.
    Terms,
    /// They choose another name.
    Chooses(Reserved),
    /// They accept the newer terms.
    Agrees,
}

enum Stage {
    /// They choose a name, and read the terms.
    Name(Option<Name>),
    Passkey(Box<Drawn>),
    Saving(Box<Saving>),
    Going(Box<Going>),
    /// It came to nothing, and goes on from there.
    Failed(Unmade, Box<Stage>),
}

/// What is waited for, one thing at a time.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Open {
    Question(u64),
    /// Whose this name is that they sent.
    Chosen(u64, Name),
    Log,
    /// The system's window, over this.
    Window(Digest),
}

/// One account that is being made. There is none beside it.
pub struct Making {
    directory: Address,
    stage: Stage,
    /// What is offered to somebody new.
    terms: Option<Terms>,
    /// The number of the last question.
    last: u64,
    open: Option<Open>,
    again: Option<Steady>,
    wait: Millis,
    trouble: Option<Trouble>,
}

/// A name as a registry would have it, of what somebody typed.
pub fn named(typed: &str) -> Option<Name> {
    let typed = typed.trim();
    Name::parse(&typed.strip_prefix('@').unwrap_or(typed).to_lowercase())
}

fn public(recovery: &Recovery) -> PublicKey {
    leaving_no_seed(|| Seed::new(Zeroizing::new(*recovery.expose_secret())).key())
}

fn signed_by(recovery: &Recovery, message: &str) -> Signature {
    let signs = || {
        let seed = Seed::new(Zeroizing::new(*recovery.expose_secret()));
        seed.sign(message.as_bytes())
    };
    Signature::Ed25519(leaving_no_seed(signs).0)
}

/// `entry` as the recovery key signed it.
fn entered(recovery: &Recovery, mut entry: Entry) -> Entry {
    entry.signature = Some(signed_by(recovery, &entry.signing_bytes()));
    entry
}

impl Going {
    /// What its person goes on with after a stop.
    fn resumes(begun: Begun) -> Self {
        Self {
            begun,
            recovery: None,
            next: Next::Registers,
            state: None,
            is_on_it: false,
            is_known: false,
            signs: None,
            why: None,
            unaccepted: 0,
        }
    }

    /// Whether it waits for its person to go on with it.
    fn rests(&self) -> bool {
        self.recovery.is_none() && !self.is_on_it
    }

    /// They are asked once more whether they go on.
    fn stops(&mut self, why: Option<Unfinished>) {
        (self.is_on_it, self.why, self.signs) = (false, why, None);
    }

    fn says(&self, trouble: Option<&Trouble>, terms: Option<&Terms>) -> MakingStep {
        let name = self.begun.name.to_string();
        match (self.next, terms) {
            (Next::Chooses(why), _) => return MakingStep::Another { name, why },
            (Next::Agrees, Some(terms)) => {
                let terms = Box::new(TermsFace::of(terms));
                return MakingStep::Terms { name, terms };
            }
            _ => {}
        }
        if let Some(request) = &self.signs {
            let what = match request.operation() {
                Operation::Accept { .. } => Signs::Terms,
                Operation::Claim { .. } => Signs::Name,
            };
            return MakingStep::Passkey { name, what };
        }
        if self.rests() {
            let touches = if self.begun.is_accepted { 1 } else { 2 };
            let why = self.why;
            return MakingStep::Finish { name, touches, why };
        }
        let trouble = trouble.cloned();
        MakingStep::Working { name, trouble }
    }
}

impl Making {
    fn at(directory: Address, stage: Stage, last: u64) -> Self {
        Self {
            directory,
            stage,
            terms: None,
            last,
            open: None,
            again: None,
            wait: AGAIN_MS,
            trouble: None,
        }
    }

    /// Somebody new is to have an account at `directory`. `last` is the number of the last
    /// question that was asked for one here: what comes of that is nothing to this one.
    pub fn begins(directory: Address, last: u64) -> (Self, Vec<Act>) {
        let mut making = Self::at(directory, Stage::Name(None), last);
        let asks = making.asks(Question::Terms);
        (making, vec![asks, Act::Show])
    }

    /// One that is not finished is gone on with: what it was sent to do is sent again by
    /// itself.
    pub fn goes_on_with(directory: Address, begun: Begun, last: u64) -> (Self, Vec<Act>) {
        let going = Going::resumes(begun);
        let mut making = Self::at(directory, Stage::Going(Box::new(going)), last);
        let sends = making.registers();
        (making, sends)
    }

    /// The number of the last question that it asked.
    pub fn last(&self) -> u64 {
        self.last
    }

    /// Whether its person chooses a name for an account that is not drawn yet.
    pub fn is_at_the_name(&self) -> bool {
        matches!(self.stage, Stage::Name(_))
    }

    /// What its page says.
    pub(crate) fn says(&self) -> MakingStep {
        let trouble = self.trouble.as_ref();
        match &self.stage {
            Stage::Name(name) => MakingStep::Name {
                name: name.as_ref().map(Name::to_string),
                terms: self.terms.as_ref().map(|it| Box::new(TermsFace::of(it))),
                trouble: trouble.cloned(),
            },
            Stage::Passkey(drawn) => MakingStep::Passkey {
                name: drawn.name.to_string(),
                what: Signs::New,
            },
            Stage::Saving(saving) => {
                let name = saving.begun.name.to_string();
                if saving.is_asked {
                    return MakingStep::Saved { name };
                }
                let code = (!saving.is_covered).then(|| saving.code());
                let copied = saving.is_copied;
                MakingStep::Code { name, code, copied }
            }
            Stage::Going(going) => going.says(trouble, self.terms.as_ref()),
            Stage::Failed(why, back) => MakingStep::Failed {
                name: match &**back {
                    Stage::Going(going) => Some(going.begun.name.to_string()),
                    Stage::Name(name) => name.as_ref().map(Name::to_string),
                    _ => None,
                },
                why: *why,
            },
        }
    }

    /// Whether the system has a window open for it over `challenge`.
    pub(crate) fn is_asking_for(&self, challenge: &Digest) -> bool {
        matches!(&self.open, Some(Open::Window(its)) if its == challenge)
    }

    fn numbered(&mut self, question: Question) -> (u64, Act) {
        self.last += 1;
        let number = self.last;
        (number, Act::Asks { number, question })
    }

    fn asks(&mut self, question: Question) -> Act {
        let (number, asks) = self.numbered(question);
        (self.open, self.again) = (Some(Open::Question(number)), None);
        asks
    }

    /// It cannot go on for that, and tries again after `wait`.
    fn waits(&mut self, trouble: Trouble, wait: Millis, now: Now) -> Vec<Act> {
        self.trouble = Some(trouble);
        self.again = Some(now.steady.saturating_add(wait));
        vec![Act::Show]
    }

    /// The same where nothing came: after longer each time.
    fn hears_nothing(&mut self, now: Now) -> Vec<Act> {
        let wait = self.wait;
        self.wait = (wait * 2).min(LAST_AGAIN_MS);
        self.waits(Trouble::Unreached {}, wait, now)
    }

    fn asked_too_often(&mut self, after: Option<u64>, now: Now) -> Vec<Act> {
        let wait = after.map(|it| it.saturating_mul(1_000));
        let until = wait.map(|it| now.wall.saturating_add(it));
        let wait = wait.unwrap_or(LAST_AGAIN_MS);
        self.waits(Trouble::TooOften { until }, wait, now)
    }

    /// Something came that it can go on by.
    fn hears(&mut self) {
        (self.trouble, self.wait, self.again) = (None, AGAIN_MS, None);
    }

    fn fails(&mut self, why: Unmade) -> Vec<Act> {
        self.hears();
        self.open = None;
        let stage = std::mem::replace(&mut self.stage, Stage::Name(None));
        let back = match stage {
            Stage::Passkey(drawn) => Stage::Name(Some(drawn.name)),
            stage => stage,
        };
        self.stage = Stage::Failed(why, Box::new(back));
        vec![Act::Show]
    }

    // ----- The name and the terms.

    /// What is to be asked as somebody typed this, or that it is no name.
    pub fn looks(&mut self, typed: &str) -> Option<(Name, u64, Act)> {
        let name = named(typed)?;
        let (number, asks) = self.numbered(Question::Holder(name.clone()));
        Some((name, number, asks))
    }

    /// They sent this name. It is theirs to go on with where nobody has it.
    fn chooses(&mut self, typed: &str) -> Vec<Act> {
        let Some((name, number, asks)) = self.looks(typed) else {
            return vec![Act::Say("name_none")];
        };
        self.open = Some(Open::Chosen(number, name));
        vec![asks]
    }

    /// *That's me*: with the terms of this version, which they have before them.
    pub fn makes(&mut self, typed: &str, terms: &str) -> Vec<Act> {
        if !matches!(self.stage, Stage::Name(_)) {
            return Vec::new();
        }
        if self.terms.as_ref().is_none_or(|it| it.version != terms) {
            return vec![Act::Say("terms_newer"), Act::Show];
        }
        self.chooses(typed)
    }

    /// *Use this name*, in the place of one that the account did not get.
    pub fn renames(&mut self, typed: &str) -> Vec<Act> {
        match &self.stage {
            Stage::Going(going) if matches!(going.next, Next::Chooses(_)) => self.chooses(typed),
            _ => Vec::new(),
        }
    }

    /// The account is drawn, and the system has them make a passkey for it.
    fn draws(&mut self, name: Name, draw: &dyn Draw, now: Now) -> Vec<Act> {
        let Some(terms) = self.terms.as_ref().map(|it| it.version.clone()) else {
            return vec![Act::Show];
        };
        let recovery = Recovery::written(|seed| {
            draw.fill(seed);
            Ok::<_, std::convert::Infallible>(())
        });
        let Ok(recovery) = recovery;
        let key = public(&recovery);
        let first = entered(
            &recovery,
            Entry {
                prev: None,
                seq: 0,
                at: now.wall,
                signer: Signer::Recovery(key.kid()),
                change: Change::Genesis {
                    directory: self.directory.clone(),
                    recovery: vec![key.0],
                },
                signature: None,
            },
        );
        let number = draw.bytes();
        let make = Make {
            site: self.directory.home().host().to_owned(),
            challenge: number,
            user_id: *Identifier::of(&first).bytes(),
            name: format!("@{name}"),
        };
        self.stage = Stage::Passkey(Box::new(Drawn {
            name,
            terms,
            recovery,
            first,
            number,
        }));
        self.open = Some(Open::Window(Digest::from_bytes(number)));
        vec![Act::Show, Act::Make(make)]
    }

    /// The passkey was made, or it was not.
    pub fn made(&mut self, challenge: &Digest, came: Result<Made, Ungiven>, now: Now) -> Vec<Act> {
        if !self.is_asking_for(challenge) {
            return Vec::new();
        }
        self.open = None;
        let stage = std::mem::replace(&mut self.stage, Stage::Name(None));
        let Stage::Passkey(drawn) = stage else {
            self.stage = stage;
            return Vec::new();
        };
        let made = match came {
            Ok(made) => made,
            Err(why) => {
                self.stage = Stage::Name(Some(drawn.name));
                return match why {
                    Ungiven::Closed => vec![Act::Show],
                    Ungiven::Nothing | Ungiven::Failed => self.fails(Unmade::NoWindow),
                };
            }
        };
        let Made {
            credential_id,
            attestation,
            client_data,
        } = made;
        let registration = Registration {
            credential_id,
            attestation,
            client_data,
        };
        let home = self.directory.home();
        let Ok(made) = registration.verify(&drawn.number, &home, &Curves) else {
            self.stage = Stage::Name(Some(drawn.name));
            return self.fails(Unmade::Unfit);
        };
        let Drawn {
            name,
            terms,
            recovery,
            first,
            ..
        } = *drawn;
        let second = entered(
            &recovery,
            Entry {
                prev: Some(first.hash()),
                seq: 1,
                at: now.wall,
                signer: first.signer,
                change: Change::AddKey {
                    key: made.key,
                    aaguid: made.aaguid,
                },
                signature: None,
            },
        );
        self.stage = Stage::Saving(Box::new(Saving {
            begun: Begun {
                name,
                terms,
                is_accepted: false,
                is_named: false,
                entries: [first, second],
            },
            recovery,
            is_covered: false,
            is_copied: false,
            is_asked: false,
        }));
        vec![Act::Show]
    }

    /// The system's window gave nothing, for that reason.
    pub fn not_given(&mut self, challenge: &Digest, why: Ungiven, now: Now) -> Vec<Act> {
        match self.stage {
            Stage::Passkey(_) => self.made(challenge, Err(why), now),
            _ => self.given(challenge, Err(why), now),
        }
    }

    /// The device could have no key of its own for them, so nothing is begun.
    pub fn cannot_be_in(&mut self) -> Vec<Act> {
        self.fails(Unmade::NoKey)
    }

    // ----- The code.

    fn saving(&mut self) -> Option<&mut Saving> {
        match &mut self.stage {
            Stage::Saving(saving) => Some(saving),
            _ => None,
        }
    }

    /// Somebody else may be there by now, as behind a lock. The code goes out of sight. Of
    /// an account whose log was read back the recovery key goes for good: its passkey signs
    /// what is left.
    pub fn locks(&mut self) -> Vec<Act> {
        let stage = match &mut self.stage {
            Stage::Failed(_, back) => &mut **back,
            stage => stage,
        };
        let is_news = match stage {
            Stage::Saving(saving) => !std::mem::replace(&mut saving.is_covered, true),
            Stage::Going(going) if going.state.is_some() => going.recovery.take().is_some(),
            _ => false,
        };
        is_news.then_some(Act::Show).into_iter().collect()
    }

    /// It is before them again, or still.
    pub fn shows(&mut self) -> Vec<Act> {
        self.saving().map_or_else(Vec::new, |it| {
            (it.is_covered, it.is_asked) = (false, false);
            vec![Act::Show]
        })
    }

    pub fn copies(&mut self) -> Vec<Act> {
        let saving = self.saving().filter(|it| !it.is_covered && !it.is_asked);
        saving.map_or_else(Vec::new, |it| vec![Act::Copy(it.code())])
    }

    pub fn copied(&mut self) -> Vec<Act> {
        self.saving().map_or_else(Vec::new, |it| {
            it.is_copied = true;
            vec![Act::Show]
        })
    }

    /// *I saved it.* They are asked once whether they did.
    pub fn saved(&mut self) -> Vec<Act> {
        self.saving().map_or_else(Vec::new, |it| {
            it.is_asked = true;
            vec![Act::Show]
        })
    }

    /// They did: it is written down, and sent once it is.
    pub fn goes(&mut self) -> Vec<Act> {
        let stage = std::mem::replace(&mut self.stage, Stage::Name(None));
        let saving = match stage {
            Stage::Saving(saving) if saving.is_asked => *saving,
            stage => {
                self.stage = stage;
                return Vec::new();
            }
        };
        let begun = Box::new(saving.begun.clone());
        self.stage = Stage::Going(Box::new(Going {
            recovery: Some(saving.recovery),
            next: Next::Written,
            ..Going::resumes(saving.begun)
        }));
        vec![Act::Keep(begun), Act::Show]
    }

    /// It is on the disk, or there is no room for it yet.
    pub fn is_written(&mut self, is: bool) -> Vec<Act> {
        match &self.stage {
            Stage::Going(going) if going.next == Next::Written => {}
            _ => return Vec::new(),
        }
        if is {
            self.hears();
            self.registers()
        } else {
            self.trouble = Some(Trouble::Disk {});
            vec![Act::Show]
        }
    }

    // ----- On its way.

    fn going(&mut self) -> Option<&mut Going> {
        match &mut self.stage {
            Stage::Going(going) => Some(going),
            _ => None,
        }
    }

    /// The log begins, and has its second entry: both again, whatever became of them
    /// before.
    fn registers(&mut self) -> Vec<Act> {
        self.writes(Next::Registers)
    }

    fn writes(&mut self, next: Next) -> Vec<Act> {
        let Some(going) = self.going() else {
            return Vec::new();
        };
        going.next = next;
        let account = going.begun.account();
        let [first, second] = going.begun.entries.clone().map(Box::new);
        let question = if next == Next::Registers {
            Question::Registers {
                account,
                entry: first,
            }
        } else {
            Question::Appends {
                account,
                entry: second,
            }
        };
        let asks = self.asks(question);
        vec![asks, Act::Show]
    }

    fn reads(&mut self) -> Vec<Act> {
        let Some(going) = self.going() else {
            return Vec::new();
        };
        going.next = Next::Reads;
        let account = going.begun.account();
        (self.open, self.again) = (Some(Open::Log), None);
        vec![Act::Read(account)]
    }

    /// The log of `account` came, or it did not. One that nobody waits for says
    /// nothing.
    pub fn read(
        &mut self,
        account: &Identifier,
        directory: &Directory,
        draw: &dyn Draw,
        now: Now,
    ) -> Vec<Act> {
        let Stage::Going(going) = &mut self.stage else {
            return Vec::new();
        };
        if self.open != Some(Open::Log) || going.begun.account() != *account {
            return Vec::new();
        }
        self.open = None;
        let Verified { state, log, called } = match verified(directory, account, None) {
            Ok(account) => account,
            // Its first entry was taken just now.
            Err(Unverified::Unreachable | Unverified::Unknown) => return self.hears_nothing(now),
            Err(Unverified::Closed | Unverified::NotTrusted | Unverified::Newer) => {
                return self.fails(Unmade::Refused);
            }
        };
        let has_passkey = |(_, kid): (&[u8], Digest)| state.key(&kid).is_some();
        let is_its = log.starts_with(&going.begun.log())
            // Nobody but this process could have added to it.
            && (going.recovery.is_none() || log.len() == going.begun.entries.len())
            && going.begun.passkey().is_some_and(has_passkey);
        if !is_its {
            return self.fails(Unmade::Refused);
        }
        going.state = Some(Box::new(state));
        self.hears();
        match called {
            // It has a name: what was asked for came to be, or they got one elsewhere.
            Called::Held(name) => self.has_name(name),
            Called::Nothing | Called::Unread => self.signs(draw, now),
        }
    }

    fn has_name(&mut self, name: &str) -> Vec<Act> {
        let (Some(going), Some(name)) = (self.going(), Name::parse(name)) else {
            return self.fails(Unmade::Refused);
        };
        going.begun.name = name;
        if going.recovery.is_some() || going.is_known {
            return self.is_made();
        }
        going.begun.is_named = true;
        let name = going.begun.name.to_string();
        vec![
            Act::Keep(Box::new(going.begun.clone())),
            Act::IsTheirs(name),
        ]
    }

    fn is_made(&mut self) -> Vec<Act> {
        let Some(going) = self.going() else {
            return Vec::new();
        };
        let Some(state) = going.state.take() else {
            return self.fails(Unmade::Refused);
        };
        going.begun.is_named = true;
        let name = going.begun.name.to_string();
        // It is there until they are in, which may fail here.
        let keeps = Act::Keep(Box::new(going.begun.clone()));
        vec![keeps, Act::IsMade { state, name }]
    }

    /// What is still to be signed comes next: the terms, and then the name.
    fn signs(&mut self, draw: &dyn Draw, now: Now) -> Vec<Act> {
        if self.going().is_some_and(|it| it.begun.is_accepted) {
            self.claims(draw, now)
        } else {
            self.accepts(draw, now)
        }
    }

    fn accepts(&mut self, draw: &dyn Draw, now: Now) -> Vec<Act> {
        let Some(going) = self.going() else {
            return Vec::new();
        };
        going.next = Next::Accepts;
        match Operation::accept(&going.begun.terms) {
            Some(operation) => self.has_signed(operation, draw, now),
            None => self.fails(Unmade::Refused),
        }
    }

    fn claims(&mut self, draw: &dyn Draw, now: Now) -> Vec<Act> {
        let Some(going) = self.going() else {
            return Vec::new();
        };
        going.next = Next::Claims;
        let name = going.begun.name.clone();
        self.has_signed(Operation::Claim { name }, draw, now)
    }

    /// Has `operation` signed, by the recovery key as long as that is there, and sent.
    fn has_signed(&mut self, operation: Operation, draw: &dyn Draw, now: Now) -> Vec<Act> {
        let home = self.directory.home();
        let Some(going) = self.going() else {
            return Vec::new();
        };
        let Some((credential_id, kid)) = going.begun.passkey() else {
            return self.fails(Unmade::Refused);
        };
        let signer = match &going.recovery {
            Some(recovery) => Signer::Recovery(public(recovery).kid()),
            None => Signer::Key(kid),
        };
        let account = going.begun.account();
        let request = Request::new(&home, operation, account, signer, draw.bytes(), now.wall);
        if let Some(recovery) = &going.recovery {
            let signature = signed_by(recovery, &request.signing_bytes());
            return self.sends(request, &signature);
        }
        if !going.is_on_it {
            return vec![Act::Show];
        }
        let ask = Ask {
            site: home.host().to_owned(),
            challenge: request.challenge(),
            by: Some(credential_id.to_vec()),
            elsewhere: false,
        };
        going.signs = Some(request);
        (self.open, self.again) = (Some(Open::Window(ask.challenge)), None);
        vec![Act::Show, Act::Ask(ask)]
    }

    fn sends(&mut self, request: Request, signature: &Signature) -> Vec<Act> {
        match request.signed(signature) {
            Some(signed) => vec![self.asks(Question::Does(Box::new(signed))), Act::Show],
            None => self.fails(Unmade::Refused),
        }
    }

    /// Their passkey signed what it was asked for, or it did not. What it signed says
    /// who is there, by the account's log.
    pub fn given(
        &mut self,
        challenge: &Digest,
        came: Result<Given, Ungiven>,
        now: Now,
    ) -> Vec<Act> {
        if !self.is_asking_for(challenge) {
            return Vec::new();
        }
        self.open = None;
        let Stage::Going(going) = &mut self.stage else {
            return Vec::new();
        };
        let (Some(request), Some(state)) = (going.signs.take(), &going.state) else {
            return Vec::new();
        };
        let answer = came.map(|given| given.answers(*challenge.as_bytes()));
        let is_theirs = |it: &PasskeyAnswer| is_signed_by(state, it, challenge);
        let why = match answer {
            Ok(answer) => match answer.filter(is_theirs) {
                Some(_) if is_over(request.expires_at(), now.wall) => None,
                Some(answer) => {
                    going.is_known = true;
                    return self.sends(request, &Signature::Passkey(answer.assertion));
                }
                None => Some(Unfinished::UnknownPasskey),
            },
            Err(Ungiven::Closed) => None,
            Err(Ungiven::Nothing) => Some(Unfinished::NoPasskey),
            Err(Ungiven::Failed) => Some(Unfinished::WindowFailed),
        };
        going.stops(why);
        vec![Act::Show]
    }

    // ----- What came.

    /// What came of the question of that `number`. One that is asked no more says
    /// nothing.
    pub fn answered(&mut self, number: u64, came: Answered, draw: &dyn Draw, now: Now) -> Vec<Act> {
        let open = match self.open.take() {
            Some(Open::Question(its)) if its == number => None,
            Some(Open::Chosen(its, name)) if its == number => Some(name),
            other => {
                self.open = other;
                return Vec::new();
            }
        };
        match (came, open) {
            (Answered::Holder(came), Some(name)) => self.whose_chosen(name, &came, draw, now),
            (Answered::Terms(came), None) => self.offers(came, draw, now),
            (Answered::Holder(came), None) => self.whose(&came, draw, now),
            (Answered::Wrote(came), None) => self.wrote(&came, now),
            (Answered::Did(came), None) => self.did(&came, draw, now),
            (_, Some(_)) => Vec::new(),
        }
    }

    fn whose_chosen(
        &mut self,
        name: Name,
        came: &Result<Option<Identifier>, Undone<Refused>>,
        draw: &dyn Draw,
        now: Now,
    ) -> Vec<Act> {
        let whose = match came {
            Ok(whose) => *whose,
            Err(Undone::Refused(Refused::NoName)) => return vec![Act::Say("name_none")],
            Err(Undone::TooOften(_)) => return vec![Act::Say("too_often")],
            Err(Undone::Refused(_) | Undone::Nothing) => return vec![Act::Say("unreached")],
        };
        self.hears();
        match &mut self.stage {
            Stage::Name(_) if whose.is_none() => self.draws(name, draw, now),
            Stage::Going(going) if whose.is_none_or(|it| it == going.begun.account()) => {
                going.begun.name = name;
                going.is_on_it = true;
                let keeps = Act::Keep(Box::new(going.begun.clone()));
                let goes_on = if whose.is_some() {
                    self.is_made()
                } else {
                    self.claims(draw, now)
                };
                std::iter::once(keeps).chain(goes_on).collect()
            }
            _ => vec![Act::Say("name_taken")],
        }
    }

    /// The terms that are offered now.
    fn offers(
        &mut self,
        came: Result<Terms, Undone<Unoffered>>,
        draw: &dyn Draw,
        now: Now,
    ) -> Vec<Act> {
        let terms = match came {
            Ok(terms) => terms,
            Err(Undone::TooOften(after)) => return self.asked_too_often(after, now),
            Err(Undone::Refused(Unoffered::Closed)) => {
                return self.waits(Trouble::Closed {}, LAST_AGAIN_MS, now);
            }
            Err(Undone::Refused(_) | Undone::Nothing) => return self.hears_nothing(now),
        };
        self.hears();
        let version = terms.version.clone();
        self.terms = Some(terms);
        let Some(going) = self.going() else {
            return vec![Act::Show];
        };
        if going.begun.terms != version {
            going.next = Next::Agrees;
            return vec![Act::Show];
        }
        // They are the ones that were accepted, which the registry has not heard.
        if going.unaccepted >= MOST_ACCEPTED {
            return self.fails(Unmade::Refused);
        }
        going.unaccepted += 1;
        going.begun.is_accepted = false;
        self.accepts(draw, now)
    }

    /// They accept the newer terms, of this version.
    pub fn agrees(&mut self, terms: &str, draw: &dyn Draw, now: Now) -> Vec<Act> {
        let is_it = self.terms.as_ref().is_some_and(|it| it.version == terms);
        let going = self.going().filter(|it| it.next == Next::Agrees && is_it);
        let Some(going) = going else {
            return Vec::new();
        };
        going.begun.terms = terms.to_owned();
        (going.begun.is_accepted, going.unaccepted) = (false, 0);
        going.is_on_it = true;
        let keeps = Act::Keep(Box::new(going.begun.clone()));
        let signs = self.accepts(draw, now);
        std::iter::once(keeps).chain(signs).collect()
    }

    /// Whose the name is, as nothing came of having it given to them.
    fn whose(
        &mut self,
        came: &Result<Option<Identifier>, Undone<Refused>>,
        draw: &dyn Draw,
        now: Now,
    ) -> Vec<Act> {
        let Some(going) = self.going() else {
            return Vec::new();
        };
        let whose = match came {
            Ok(whose) => *whose,
            Err(Undone::TooOften(after)) => return self.asked_too_often(*after, now),
            Err(Undone::Refused(_) | Undone::Nothing) => return self.hears_nothing(now),
        };
        let account = going.begun.account();
        if whose.is_some_and(|it| it != account) {
            going.next = Next::Chooses(Reserved::Taken);
            self.hears();
            return vec![Act::Show];
        }
        if whose.is_some() {
            self.hears();
            return self.is_made();
        }
        // It did not come to that, and what was sent is over.
        if going.recovery.is_none() {
            going.stops(Some(Unfinished::Unreached));
        }
        self.hears();
        self.claims(draw, now)
    }

    fn wrote(&mut self, came: &Result<(), Undone<Unwritten>>, now: Now) -> Vec<Act> {
        let next = self.going().map(|it| it.next);
        match came {
            Ok(()) => {
                self.hears();
                if next == Some(Next::Registers) {
                    self.writes(Next::Appends)
                } else {
                    self.reads()
                }
            }
            Err(Undone::Refused(Unwritten::Full)) => {
                self.waits(Trouble::Full {}, LAST_AGAIN_MS, now)
            }
            Err(Undone::Refused(_)) => self.fails(Unmade::Refused),
            Err(Undone::TooOften(after)) => self.asked_too_often(*after, now),
            Err(Undone::Nothing) => self.hears_nothing(now),
        }
    }

    /// The registry did what was signed, or it did not.
    fn did(&mut self, came: &Result<(), Undone<Refused>>, draw: &dyn Draw, now: Now) -> Vec<Act> {
        let Some(going) = self.going() else {
            return Vec::new();
        };
        let accepts = going.next == Next::Accepts;
        let is_theirs_to_sign = going.recovery.is_none();
        match came {
            Ok(()) if accepts => {
                going.begun.is_accepted = true;
                let keeps = Act::Keep(Box::new(going.begun.clone()));
                self.hears();
                let claims = self.claims(draw, now);
                std::iter::once(keeps).chain(claims).collect()
            }
            Ok(()) => {
                self.hears();
                self.is_made()
            }
            Err(Undone::Nothing) if accepts && is_theirs_to_sign => {
                // It may have it, and takes the same terms twice: they hear that it is two
                // touches yet.
                going.stops(Some(Unfinished::Unreached));
                vec![Act::Show]
            }
            Err(Undone::Nothing) => {
                if !accepts {
                    going.next = Next::Looks;
                }
                self.hears_nothing(now)
            }
            Err(Undone::TooOften(after)) => {
                if is_theirs_to_sign {
                    going.stops(Some(Unfinished::TooOften));
                }
                self.asked_too_often(*after, now)
            }
            Err(Undone::Refused(why)) => self.is_refused(*why),
        }
    }

    fn is_refused(&mut self, why: Refused) -> Vec<Act> {
        let Some(going) = self.going() else {
            return Vec::new();
        };
        let why = match why {
            Refused::PolicyRequired => {
                going.next = Next::Terms;
                return vec![self.asks(Question::Terms), Act::Show];
            }
            // By what the log's directory calls it now.
            Refused::HasOther => return self.reads(),
            Refused::Taken => Reserved::Taken,
            Refused::Reserved | Refused::NoName => Reserved::Reserved,
            Refused::Expired | Refused::ExpiryTooFar => return self.fails(Unmade::Clock),
            _ => return self.fails(Unmade::Refused),
        };
        going.next = Next::Chooses(why);
        self.hears();
        vec![Act::Show]
    }

    // ----- Going on.

    /// What comes next is done, or asked again.
    fn goes_on(&mut self, draw: &dyn Draw, now: Now) -> Vec<Act> {
        self.again = None;
        let next = match &self.stage {
            Stage::Name(_) => return vec![self.asks(Question::Terms)],
            Stage::Going(going) => going.next,
            Stage::Passkey(_) | Stage::Saving(_) | Stage::Failed(..) => return Vec::new(),
        };
        match next {
            Next::Registers | Next::Appends => self.writes(next),
            Next::Reads => self.reads(),
            Next::Accepts => self.accepts(draw, now),
            Next::Claims => self.claims(draw, now),
            Next::Looks => {
                let name = self.going().map(|it| it.begun.name.clone());
                let asks = name.map(|name| self.asks(Question::Holder(name)));
                asks.into_iter().collect()
            }
            Next::Terms => vec![self.asks(Question::Terms)],
            Next::Written | Next::Chooses(_) | Next::Agrees => Vec::new(),
        }
    }

    /// *Continue*: whoever comes back goes on with it.
    pub fn continues(&mut self, draw: &dyn Draw, now: Now) -> Vec<Act> {
        let is_held = self.again.is_some_and(|at| now.steady < at);
        let Some(going) = self.going().filter(|it| it.rests()) else {
            return Vec::new();
        };
        // They would sign for what is refused again.
        if is_held && going.why == Some(Unfinished::TooOften) {
            return vec![Act::Say("too_often")];
        }
        (going.is_on_it, going.why) = (true, None);
        let goes_on = if self.open.is_none() {
            self.goes_on(draw, now)
        } else {
            Vec::new()
        };
        goes_on.into_iter().chain([Act::Show]).collect()
    }

    /// *Try again*, after it came to nothing.
    pub fn tries_again(&mut self, draw: &dyn Draw, now: Now) -> Vec<Act> {
        let stage = std::mem::replace(&mut self.stage, Stage::Name(None));
        let Stage::Failed(_, back) = stage else {
            self.stage = stage;
            return Vec::new();
        };
        self.stage = *back;
        let goes_on = match &self.stage {
            Stage::Name(_) if self.terms.is_some() => Vec::new(),
            _ => self.goes_on(draw, now),
        };
        goes_on.into_iter().chain([Act::Show]).collect()
    }

    /// *Get a different @name*: for somebody else than whose this is, who still finds it
    /// here (`Kept::unfinished`). Where its passkey is gone it is theirs who began it, and
    /// who may have the same name for another account.
    pub fn begins_anew(&mut self) -> Vec<Act> {
        let is_gone = |it: &&mut Going| it.why == Some(Unfinished::NoPasskey);
        let gone = self.going().filter(is_gone);
        let lets_go = gone.map(|it| Act::LetGo(it.begun.account()));
        let (anew, acts) = Self::begins(self.directory.clone(), self.last);
        *self = anew;
        lets_go.into_iter().chain(acts).collect()
    }

    /// When `tick` has something to do, if nothing happens before.
    pub fn due(&self) -> Option<Steady> {
        self.again
    }

    pub fn tick(&mut self, draw: &dyn Draw, now: Now) -> Vec<Act> {
        if self.again.is_none_or(|at| now.steady < at) {
            return Vec::new();
        }
        self.goes_on(draw, now)
    }
}

impl Saving {
    /// The code that spells the account and its recovery key.
    fn code(&self) -> Private {
        let code = recovery::compose(&self.begun.account(), self.recovery.expose_secret());
        Private::of(code.expose_secret())
    }
}

#[cfg(test)]
mod tests;
