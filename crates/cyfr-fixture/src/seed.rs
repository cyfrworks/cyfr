// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who is in a home before it is first served, and what they have there.
//!
//! Each person comes by their device, which says hello as it does on its
//! channel and signs what the home asks. That lets them in, makes their
//! athanor and pairs the device, and it opens no session: only a browser that
//! signs in has one, and none is here. What is done as them is then called
//! over that same device's connection.

use std::collections::BTreeMap;
use std::net::{Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use compendium::MANIFEST;
use compendium::ops::source::Content;
use compendium::ops::{
    BuildCompile, BuildCompileArgs, BuildHandlers, EntryActivate, EntryActivateArgs, EntryHandlers,
    EntryInspect, EntryInspectArgs, SourceHandlers, SourceWrite, SourceWriteArgs,
};
use prima::entry::EntryKind;
use prima::identity::Identifier;
use prima::secret::Secret;
use prima::{EntryRef, Peer, PersonId, SharedThreadId, b64};
use sanctum::device::wire::{Admission, Hello, Holder};
use sanctum::ops::{
    DoorAllow, DoorAllowArgs, DoorHandlers, InvitationCreate, InvitationCreateArgs,
    InvitationHandlers, SharedThreadAdd, SharedThreadAddArgs, SharedThreadCreate,
    SharedThreadCreateArgs, SharedThreadHandlers, SharedThreadPair, SharedThreadPairArgs,
};
use sanctum::{Caller, Client, Greeted};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

use crate::accounts::{Account, Accounts};
use crate::cell::Described;
use crate::home::{DOMAINS, Open};
use crate::{Failed, failed};

/// The file a home keeps its rows in.
const FILE: &str = "home.db";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Asked {
    cell: PathBuf,
    accounts: PathBuf,
    administrator: String,
    #[serde(default)]
    people: Vec<String>,
    #[serde(default)]
    allowed: Vec<String>,
    #[serde(default)]
    shared_threads: Vec<Shared>,
    #[serde(default)]
    pairs: Vec<(String, String)>,
    #[serde(default)]
    entries: Vec<Local>,
}

/// A thread several people sit in.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Shared {
    title: String,
    by: String,
    #[serde(default)]
    with: Vec<String>,
}

/// A tincture of somebody's own, made from the folder its source is in.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Local {
    person: String,
    /// Without a version: the source's own manifest says which it makes.
    entry: EntryRef,
    from: PathBuf,
}

/// Somebody the home let in, by the device that brought them.
struct Someone {
    caller: Caller,
    person: PersonId,
    athanor: String,
    account: String,
}

/// The value at `path` of what a call answered.
fn at<T: DeserializeOwned>(answer: &Value, path: &str) -> Result<T, Failed> {
    let found = answer.pointer(path).cloned();
    let found = found.ok_or_else(|| Failed(format!("the answer {answer} has no {path}")))?;
    serde_json::from_value(found).map_err(failed(path))
}

/// A home that is being written.
struct Seeding {
    open: Open,
    described: Described,
    people: BTreeMap<String, Someone>,
}

/// Calls `O` as `caller`, and has the part of `owner` that keeps it answer.
macro_rules! call {
    ($open:expr, $owner:expr, $caller:expr, $op:ty, $args:expr, $handlers:ident::$method:ident) => {{
        let owner = $owner.clone();
        let handler = move |call| -> prima::task::BoxFuture<'static, _> {
            Box::pin(async move { $handlers::$method(&*owner, call).await })
        };
        $open.call::<$op>($caller, &$args, handler)
    }};
}

impl Seeding {
    fn named(&self, name: &str) -> Result<&Someone, Failed> {
        let someone = self.people.get(name);
        someone.ok_or_else(|| Failed(format!("{name} is not in the home")))
    }

    /// Lets the person of `account` in, who brings `admission`.
    async fn comes(
        &mut self,
        name: &str,
        account: &Account,
        admission: Admission,
    ) -> Result<(), Failed> {
        self.open.keeps().await?;
        let (sanctum, described) = (&self.open.sanctum, &self.described);
        // Tries are counted by where they come from, and each device is
        // somewhere of its own.
        let nth = u16::try_from(self.people.len()).map_err(failed("too many people"))?;
        let [high, low] = nth.to_be_bytes();
        let from = SocketAddr::from((Ipv4Addr::new(127, 1, high, low), 1));
        let devices = sanctum.devices().at(Client::from(Peer::Address(from)));
        let identifier = Identifier::parse(&account.identifier);
        let hello = Hello {
            kid: account.device()?,
            identifier: identifier.ok_or_else(|| Failed(format!("{name}'s account")))?,
            holder: Holder::Software,
            display_name: "A proof's device".to_owned(),
            admission: Some(admission),
        };
        let asks = devices.hello(&described.origin, described.ingress, hello);
        let asks = asks.map_err(failed(name))?;
        let answer = account.device_answers(asks.request())?;
        let greeted = devices.answer(asks, &answer).await.map_err(failed(name))?;
        let Greeted::LetIn(let_in) = greeted else {
            return Err(Failed(format!("{name} is in the home already")));
        };
        let someone = Someone {
            person: let_in.caller.person(),
            athanor: let_in.standing.athanor.to_string(),
            account: account.identifier.clone(),
            caller: let_in.caller.into(),
        };
        self.people.insert(name.to_owned(), someone);
        Ok(())
    }

    /// The code of an invitation of `administrator`'s for `name`, as the link
    /// they would send has it.
    async fn invites(&self, administrator: &str, name: &str) -> Result<Secret<String>, Failed> {
        let by = &self.named(administrator)?.caller;
        let label = name.to_owned();
        let args = InvitationCreateArgs { label };
        let sanctum = &self.open.sanctum;
        let invited = call!(
            self.open,
            sanctum,
            by,
            InvitationCreate,
            args,
            InvitationHandlers::create
        );
        at(&invited.await?, "/invited/code").map(Secret::new)
    }

    /// Has the door let in the account `identifier`, whenever it comes.
    async fn allows(&self, administrator: &str, identifier: &str) -> Result<(), Failed> {
        let by = &self.named(administrator)?.caller;
        let account = identifier.to_owned();
        let args = DoorAllowArgs { account };
        let sanctum = &self.open.sanctum;
        let allowed = call!(self.open, sanctum, by, DoorAllow, args, DoorHandlers::allow);
        allowed.await.map(drop)
    }

    async fn shares(&mut self, asked: &Shared) -> Result<SharedThreadId, Failed> {
        self.open.keeps().await?;
        let (sanctum, by) = (&self.open.sanctum, &self.named(&asked.by)?.caller);
        let title = asked.title.clone();
        let args = SharedThreadCreateArgs { title };
        let made = call!(
            self.open,
            sanctum,
            by,
            SharedThreadCreate,
            args,
            SharedThreadHandlers::create
        );
        let thread = at(&made.await?, "/created/thread")?;
        for name in &asked.with {
            let person = self.named(name)?.person;
            let args = SharedThreadAddArgs { person, thread };
            call!(
                self.open,
                sanctum,
                by,
                SharedThreadAdd,
                args,
                SharedThreadHandlers::add
            )
            .await?;
        }
        Ok(thread)
    }

    async fn pairs(&mut self, one: &str, other: &str) -> Result<SharedThreadId, Failed> {
        self.open.keeps().await?;
        let (sanctum, by) = (&self.open.sanctum, &self.named(one)?.caller);
        let person = self.named(other)?.person;
        let args = SharedThreadPairArgs { person };
        let made = call!(
            self.open,
            sanctum,
            by,
            SharedThreadPair,
            args,
            SharedThreadHandlers::pair
        );
        at(&made.await?, "/paired/thread")
    }

    /// Writes a tincture's source, makes the version its manifest names and
    /// has that be the one its person opens.
    async fn makes(&mut self, asked: &Local) -> Result<EntryRef, Failed> {
        let entry = &asked.entry;
        if entry.kind != EntryKind::Tincture || entry.version().is_some() {
            return Err(Failed(format!(
                "{entry} is not a tincture without a version"
            )));
        }
        let mut revision = 0;
        for (path, bytes) in files(&asked.from)? {
            self.open.keeps().await?;
            let content = match String::from_utf8(bytes) {
                Ok(text) => Content::Text(text),
                Err(bytes) => Content::Base64(b64::encode(bytes.as_bytes())),
            };
            let args = SourceWriteArgs {
                at: revision,
                content: Some(content),
                entry: entry.clone(),
                path,
                remove: None,
            };
            let (compendium, by) = (&self.open.compendium, &self.named(&asked.person)?.caller);
            let written = call!(
                self.open,
                compendium,
                by,
                SourceWrite,
                args,
                SourceHandlers::write
            );
            revision = at(&written.await?, "/written/revision")?;
        }
        let (compendium, by) = (&self.open.compendium, &self.named(&asked.person)?.caller);
        let args = BuildCompileArgs {
            entry: entry.clone(),
            libraries: None,
        };
        let ordered = call!(
            self.open,
            compendium,
            by,
            BuildCompile,
            args,
            BuildHandlers::compile
        );
        let made: EntryRef = at(&ordered.await?, "/build/entry")?;
        self.open.settles().await;

        let args = EntryInspectArgs {
            after: None,
            entry: entry.clone(),
            file: None,
            from: None,
            functions: None,
            log: None,
        };
        let held = call!(
            self.open,
            compendium,
            by,
            EntryInspect,
            args,
            EntryHandlers::inspect
        );
        let built: Value = at(&held.await?, "/entry/build")?;
        if built["state"] != "built" {
            return Err(Failed(format!("{made} was not made: {built}")));
        }
        let args = EntryActivateArgs {
            changes: None,
            entry: made.clone(),
        };
        call!(
            self.open,
            compendium,
            by,
            EntryActivate,
            args,
            EntryHandlers::activate
        )
        .await?;
        Ok(made)
    }
}

/// Every file below `folder` by its path there, its manifest first and the
/// rest in order.
fn files(folder: &Path) -> Result<Vec<(String, Vec<u8>)>, Failed> {
    let (mut found, mut folders) = (Vec::new(), vec![folder.to_owned()]);
    while let Some(next) = folders.pop() {
        for entry in std::fs::read_dir(&next).map_err(failed(next.display()))? {
            let path = entry.map_err(failed(next.display()))?.path();
            let kind = path.symlink_metadata().map_err(failed(path.display()))?;
            if kind.is_dir() {
                folders.push(path);
                continue;
            }
            if !kind.is_file() {
                return Err(Failed(format!("{} is no file", path.display())));
            }
            let bytes = std::fs::read(&path).map_err(failed(path.display()))?;
            let below = path.strip_prefix(folder).map_err(failed(path.display()))?;
            let below = below
                .to_str()
                .ok_or_else(|| Failed(format!("{below:?} is no text")))?;
            found.push((below.to_owned(), bytes));
        }
    }
    found.sort_by(|(a, _), (b, _)| (a != MANIFEST, a).cmp(&(b != MANIFEST, b)));
    Ok(found)
}

async fn writes(asked: &Asked) -> Result<Value, Failed> {
    let described = Described::read(&asked.cell)?;
    let accounts = Arc::new(Accounts::read(&asked.accounts)?);
    if described.directory != accounts.directory {
        let (home, theirs) = (&described.directory, &accounts.directory);
        let why = format!("the home asks {home} of accounts, which are at {theirs}");
        return Err(Failed(why));
    }
    // One that was served is its own, and nothing is put in it from outside.
    if described.folder.join(FILE).exists() {
        return Err(Failed("there is a home here already".to_owned()));
    }
    let (home, folder, origin) = (
        described.home,
        described.folder.clone(),
        described.origin.clone(),
    );
    let (open, token) = Open::new(&described, accounts.clone()).await?;
    let mut seeding = Seeding {
        open,
        described,
        people: BTreeMap::new(),
    };
    let first = &asked.administrator;
    let account = accounts.named(first)?;
    seeding
        .comes(first, account, Admission::Setup(token))
        .await?;
    for name in &asked.people {
        let code = seeding.invites(first, name).await?;
        let account = accounts.named(name)?;
        seeding
            .comes(name, account, Admission::Invitation(code))
            .await?;
    }
    for name in &asked.allowed {
        let identifier = &accounts.named(name)?.identifier;
        seeding.allows(first, identifier).await?;
    }
    let mut shared_threads = Vec::new();
    for thread in &asked.shared_threads {
        shared_threads.push(seeding.shares(thread).await?);
    }
    let mut pairs = Vec::new();
    for (one, other) in &asked.pairs {
        pairs.push(seeding.pairs(one, other).await?);
    }
    let mut entries = Vec::new();
    for entry in &asked.entries {
        entries.push(seeding.makes(entry).await?);
    }
    let Seeding { open, people, .. } = seeding;
    let people: serde_json::Map<String, Value> = people
        .into_iter()
        .map(|(name, someone)| {
            let Someone {
                person,
                athanor,
                account,
                ..
            } = someone;
            let said = json!({ "person": person, "athanor": athanor, "account": account });
            (name, said)
        })
        .collect();
    open.closes().await?;
    // What a home's operator would be told of it: it is whole.
    let whole = arca::Store::check(&folder, home, DOMAINS);
    whole.map_err(|why| Failed(format!("the home that was written is not whole: {why:?}")))?;
    Ok(json!({
        "home": home.to_string(),
        "origin": origin,
        "people": people,
        "shared_threads": shared_threads,
        "pairs": pairs,
        "entries": entries,
    }))
}

pub(crate) fn seed(asked: &Asked) -> Result<Value, Failed> {
    let own = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build();
    own.map_err(failed("no runtime"))?.block_on(writes(asked))
}
