// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The host's own pages, and what a person sends back from each.
//!
//! Both are closed: one shape for each page, and no free map. What the
//! document sends is held to the page that is presented, and a member that
//! is not what it may be is named, so that the page can say which.

use std::collections::BTreeMap;

use prima::dest::{Destination, HostPattern, Method, PathPrefix, Scheme};
use prima::identity::grammar::Home;
use prima::json::Value;
use prima::placement::Placement;
use prima::teller::CredentialKind;
use prima::{EntryId, PersonId, Secret, SharedThreadId};
use serde::Serialize;

use crate::sync::State;
use crate::teller::{Client, Typed};
use crate::wire::{Fields, Unfit, case, is_nothing, text};

/// The most entries of any list the host gives.
pub const MAX_LISTED: usize = 200;

pub const MAX_NAME_CHARS: usize = 80;
pub const MAX_ADDRESS_CHARS: usize = 2_048;
pub const MAX_ENTRIES: usize = 16;
/// A host by its name has no more, and a pattern of more covers none.
pub const MAX_HOST_CHARS: usize = 253;
pub const MAX_PATH_CHARS: usize = 2_048;
pub const MAX_METHOD_CHARS: usize = 8;
pub const MAX_KEY_CHARS: usize = 64;
pub const MAX_VALUE_CHARS: usize = 16_384;
const MAX_CLIENT_ID_CHARS: usize = 255;
const MAX_CLIENT_URL_CHARS: usize = 512;
pub const PIN_DIGITS: usize = 6;
pub const PASSPHRASE_WORDS: usize = 6;
/// The most characters a passphrase or a recovery code has as it is typed.
const MAX_TYPED_CHARS: usize = 512;

/// One labelled fact, as cards have them.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Fact {
    pub label: String,
    pub value: String,
    /// Written by a model, a reagent or an outsider.
    pub untrusted: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PairCredential {
    pub entry: EntryId,
    pub name: String,
    pub platform: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ShareSubject {
    pub kind: String,
    #[serde(rename = "ref")]
    pub reference: String,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct SharePerson {
    pub person: PersonId,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ShareThread {
    pub thread: SharedThreadId,
    pub title: String,
}

/// A device, a standing answer or something suspended.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct SecurityItem {
    pub id: String,
    pub name: String,
    pub facts: Vec<Fact>,
}

fn state_name<S: serde::Serializer>(state: &State, serializer: S) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(state.name())
}

/// One home in the switcher, by the address the host has for it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct HomeRow {
    pub home: String,
    pub name: String,
    pub origin: String,
    #[serde(serialize_with = "state_name")]
    pub state: State,
    /// How many of its cards wait.
    pub waiting: usize,
    /// Whether it is the one the application shows.
    pub shown: bool,
}

/// What opens the key where the system does not.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum UnlockWith {
    Pin,
    Passphrase,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "step", rename_all = "snake_case")]
pub enum SignInPage {
    Start,
    Waiting { name: String, code: String },
    ConfirmAccount { account: String },
    Failed { why: String },
}

/// What the host says of a newer release of the app.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "step", rename_all = "snake_case")]
pub enum UpdatePage {
    /// Its person says whether the app becomes it.
    Asks {
        this: String,
        newer: String,
        /// The homes of an older release than the newer one, by their names.
        older: Vec<String>,
        /// Those that have not said of which they are.
        unknown: Vec<String>,
        /// Why it came to nothing before.
        why: Option<String>,
    },
    /// Closing it leaves everything as it was.
    Fetching { newer: String },
    /// The program ends by itself, and starts as the newer one.
    Installing { newer: String },
    /// It is on this computer, and is what CYFR signed. The system installs
    /// it, by this command of its person's.
    Fetched { newer: String, command: String },
}

/// A page, from the host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "page", rename_all = "snake_case")]
pub enum Page {
    Secret {
        kinds: Vec<CredentialKind>,
    },
    Pair {
        platforms: Vec<String>,
        credentials: Vec<PairCredential>,
    },
    Share {
        subject: ShareSubject,
        people: Vec<SharePerson>,
        threads: Vec<ShareThread>,
    },
    Security {
        devices: Vec<SecurityItem>,
        answers: Vec<SecurityItem>,
        suspended: Vec<SecurityItem>,
        may_invite: bool,
    },
    Homes {
        homes: Vec<HomeRow>,
    },
    Unlock {
        with: UnlockWith,
    },
    SignIn(SignInPage),
    Update(UpdatePage),
}

impl Page {
    /// Whether each of its lists is one a page holds.
    pub fn is_bounded(&self) -> bool {
        let lists: &[usize] = match self {
            Self::Secret { kinds } => &[kinds.len()],
            Self::Pair {
                platforms,
                credentials,
            } => &[platforms.len(), credentials.len()],
            Self::Share {
                people, threads, ..
            } => &[people.len(), threads.len()],
            Self::Security {
                devices,
                answers,
                suspended,
                ..
            } => &[devices.len(), answers.len(), suspended.len()],
            Self::Homes { homes } => &[homes.len()],
            Self::Update(UpdatePage::Asks { older, unknown, .. }) => &[older.len(), unknown.len()],
            Self::Unlock { .. } | Self::SignIn(_) | Self::Update(_) => &[],
        };
        lists.iter().all(|length| *length <= MAX_LISTED)
    }
}

/// What was typed for a credential. The host names the entry it makes.
pub struct SecretForm {
    pub name: String,
    pub provider: Option<String>,
    pub destination: Destination,
    pub placement: Option<Placement>,
    pub disclosable: bool,
    pub typed: Typed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Audience {
    Person(PersonId),
    Thread(SharedThreadId),
    Everyone,
}

/// What a person says of a device that waits to be let in.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DeviceVerdict {
    Approve,
    Deny,
}

impl DeviceVerdict {
    /// What the home catalog calls this decision.
    pub fn catalog_verdict(&self) -> &'static str {
        match self {
            Self::Approve => "admit",
            Self::Deny => "refuse",
        }
    }

    fn parse(text: &str) -> Option<Self> {
        match text {
            "approve" => Some(Self::Approve),
            "deny" => Some(Self::Deny),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SecurityAct {
    SettleDevice { id: String, verdict: DeviceVerdict },
    Readmit { id: String },
    Forget { id: String },
    Broaden { id: String },
    Reenable { id: String },
    Invite,
    SignOut,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HomesAct {
    Show {
        home: Home,
    },
    /// An address, or an invitation's link.
    Add {
        address: String,
    },
    Rename {
        home: Home,
        name: String,
    },
    Remove {
        home: Home,
    },
}

pub enum SignInAct {
    Start,
    Cancel,
    Confirm,
    Recover { code: Secret<String> },
}

/// What a person sends from a page.
pub enum Submit {
    Secret(Box<SecretForm>),
    Pair {
        platform: String,
        entry: EntryId,
        opened_with: Option<EntryId>,
        signed_with: Option<EntryId>,
    },
    Share(Audience),
    Security(SecurityAct),
    Homes(HomesAct),
    Unlock(Secret<String>),
    SignIn(SignInAct),
    /// To begin the update or, once it is fetched for the system to install,
    /// to have the command on the clipboard.
    Update,
}

/// Which page it is of, and nothing that was typed.
impl std::fmt::Debug for Submit {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Secret(_) => "a credential",
            Self::Pair { .. } => "a chat to pair",
            Self::Share(_) => "an audience",
            Self::Security(_) => "a change of who may act",
            Self::Homes(_) => "a change of the homes",
            Self::Unlock(_) => "what opens the key",
            Self::SignIn(_) => "a step of a sign-in",
            Self::Update => "an update",
        })
    }
}

/// One of the exact words `given` holds.
fn one_of<'a>(value: &Value, given: &'a [String]) -> Option<&'a String> {
    let text = value.as_text()?;
    given.iter().find(|it| *it == text)
}

/// A list of at most `MAX_ENTRIES` texts of at most `max` characters.
fn list<T>(value: &Value, max: usize, read: impl Fn(&str) -> Option<T>) -> Option<Vec<T>> {
    let items = value.as_list().filter(|items| items.len() <= MAX_ENTRIES)?;
    items.iter().map(|item| read(text(item, max)?)).collect()
}

fn secret(value: &Value, max: usize) -> Option<Secret<String>> {
    text(value, max).map(|text| Secret::new(text.to_owned()))
}

fn entry(value: &Value) -> Option<EntryId> {
    EntryId::parse(value.as_text()?).ok()
}

fn home(value: &Value) -> Option<Home> {
    Home::parse(value.as_text()?)
}

impl Submit {
    /// What `value` sends from `page`, the one that is presented. The
    /// member at fault is named where it is not that page's submission.
    pub fn read(page: &Page, value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "submit")?;
        let of = |name: &'static str| {
            fields.need("page", |it| (it.as_text() == Some(name)).then_some(()))
        };
        match page {
            Page::Secret { kinds } => {
                of("secret")?;
                secret_form(fields, kinds).map(|form| Self::Secret(Box::new(form)))
            }
            Page::Pair {
                platforms,
                credentials,
            } => {
                of("pair")?;
                fields.only(
                    "submit",
                    &["page", "platform", "entry"],
                    &["opened_with", "signed_with"],
                )?;
                let platform = fields.need("platform", |it| one_of(it, platforms))?;
                let listed = |it: &Value| {
                    let id = entry(it)?;
                    credentials.iter().any(|it| it.entry == id).then_some(id)
                };
                Ok(Self::Pair {
                    platform: platform.clone(),
                    entry: fields.need("entry", listed)?,
                    opened_with: fields.may("opened_with", listed)?,
                    signed_with: fields.may("signed_with", listed)?,
                })
            }
            Page::Share {
                people, threads, ..
            } => {
                of("share")?;
                fields.only("submit", &["page", "audience"], &[])?;
                let audience = |it: &Value| {
                    Some(match case(it)? {
                        ("person", it) => {
                            let id = PersonId::parse(it.as_text()?).ok()?;
                            people.iter().find(|it| it.person == id)?;
                            Audience::Person(id)
                        }
                        ("thread", it) => {
                            let id = SharedThreadId::parse(it.as_text()?).ok()?;
                            threads.iter().find(|it| it.thread == id)?;
                            Audience::Thread(id)
                        }
                        ("everyone", it) if is_nothing(it) => Audience::Everyone,
                        _ => return None,
                    })
                };
                Ok(Self::Share(fields.need("audience", audience)?))
            }
            Page::Security {
                devices,
                answers,
                suspended,
                may_invite,
            } => {
                of("security")?;
                fields.only("submit", &["page", "act"], &[])?;
                let act = fields.need("act", |it| {
                    security_act(it, [devices, answers, suspended], *may_invite)
                })?;
                Ok(Self::Security(act))
            }
            Page::Homes { homes } => {
                of("homes")?;
                fields.only("submit", &["page", "act"], &[])?;
                Ok(Self::Homes(homes_act(fields.need("act", case)?, homes)?))
            }
            Page::Unlock { with } => {
                of("unlock")?;
                fields.only("submit", &["page", "secret"], &[])?;
                let secret = fields.need("secret", |it| {
                    let typed = text(it, MAX_TYPED_CHARS)?;
                    let whole = match with {
                        UnlockWith::Pin => {
                            typed.len() == PIN_DIGITS && typed.bytes().all(|b| b.is_ascii_digit())
                        }
                        UnlockWith::Passphrase => {
                            typed.split_whitespace().count() == PASSPHRASE_WORDS
                        }
                    };
                    whole.then(|| Secret::new(typed.to_owned()))
                })?;
                Ok(Self::Unlock(secret))
            }
            Page::SignIn(step) => {
                of("sign_in")?;
                fields.only("submit", &["page", "act"], &[])?;
                Ok(Self::SignIn(
                    fields.need("act", |it| sign_in_act(it, step))?,
                ))
            }
            Page::Update(UpdatePage::Asks { .. } | UpdatePage::Fetched { .. }) => {
                of("update")?;
                fields.only("submit", &["page"], &[])?;
                Ok(Self::Update)
            }
            // While it goes on the page takes nothing: it is only closed.
            Page::Update(_) => Err(Unfit("page")),
        }
    }
}

fn secret_form(fields: Fields<'_>, kinds: &[CredentialKind]) -> Result<SecretForm, Unfit> {
    // What was typed is taken first, into buffers of its own that are
    // zeroed whatever becomes of the rest.
    let mut typed = fields.need("fields", typed_fields)?;
    fields.only(
        "submit",
        &[
            "page",
            "name",
            "kind",
            "hosts",
            "paths",
            "methods",
            "disclosable",
            "fields",
        ],
        &["provider", "client", "placement"],
    )?;
    let kind = fields.need("kind", |it| {
        let kind = kind(it.as_text()?)?;
        kinds.contains(&kind).then_some(kind)
    })?;
    let client = fields.may("client", client)?;
    let mut only = |name: &str| {
        let value = typed.remove(name).ok_or(Unfit("fields"))?;
        if typed.is_empty() {
            Ok(value)
        } else {
            Err(Unfit("fields"))
        }
    };
    let typed = match (kind, client) {
        (CredentialKind::ApiKey, None) => Typed::ApiKey(only("value")?),
        (CredentialKind::Chat, None) => Typed::Chat(only("value")?),
        (CredentialKind::Signing, None) => Typed::Signing(only("value")?),
        (CredentialKind::Registry, None) => Typed::Registry(only("value")?),
        (CredentialKind::Bundle, None) => Typed::Bundle(typed),
        (CredentialKind::OauthClient, Some(client)) => Typed::OauthClient {
            client,
            client_secret: only("client_secret")?,
        },
        // Only a client is one, and an account its person signs in to is
        // entered by nobody.
        (_, _) => return Err(Unfit("client")),
    };
    // A bundle is for code to be shown and a secret that signs is compared:
    // neither is sent anywhere, and every other is.
    let is_sent = !matches!(kind, CredentialKind::Bundle | CredentialKind::Signing);
    // Where in a request it goes is said of each that is sent, but of a
    // client's secret: the teller sends that in what it asks a provider itself.
    let placement = fields.may("placement", |it| {
        let placement = Placement::parse(it.as_text()?).ok()?;
        placement.takes(kind).then_some(placement)
    })?;
    if placement.is_none() && is_sent && kind != CredentialKind::OauthClient {
        return Err(Unfit("placement"));
    }
    let method = |it: &str| serde_json::from_value::<Method>(it.into()).ok();
    Ok(SecretForm {
        name: fields
            .need("name", |it| text(it, MAX_NAME_CHARS))?
            .to_owned(),
        provider: fields
            .may("provider", |it| text(it, MAX_NAME_CHARS))?
            .map(str::to_owned),
        destination: Destination {
            hosts: fields.need("hosts", |it| {
                let hosts = list(it, MAX_HOST_CHARS, |host| HostPattern::parse(host).ok())?;
                (hosts.is_empty() != is_sent).then_some(hosts)
            })?,
            scheme: Scheme::Https,
            port: 443,
            methods: fields.need("methods", |it| {
                let methods = list(it, MAX_METHOD_CHARS, method)?;
                (methods.is_empty() != is_sent).then_some(methods)
            })?,
            paths: fields.need("paths", |it| {
                let paths = list(it, MAX_PATH_CHARS, |path| PathPrefix::parse(path).ok())?;
                (is_sent || paths.is_empty()).then_some(paths)
            })?,
        },
        placement,
        disclosable: fields.need("disclosable", |it| {
            let disclosable = it.as_bool()?;
            let is_fit = match kind {
                CredentialKind::ApiKey => true,
                CredentialKind::Bundle => disclosable,
                _ => !disclosable,
            };
            is_fit.then_some(disclosable)
        })?,
        typed,
    })
}

/// The kinds a person enters.
fn kind(word: &str) -> Option<CredentialKind> {
    Some(match word {
        "api_key" => CredentialKind::ApiKey,
        "bundle" => CredentialKind::Bundle,
        "oauth_client" => CredentialKind::OauthClient,
        "registry" => CredentialKind::Registry,
        "chat" => CredentialKind::Chat,
        "signing" => CredentialKind::Signing,
        _ => return None,
    })
}

/// What was typed, by its key: each key once, of at least one.
fn typed_fields(value: &Value) -> Option<BTreeMap<String, Secret<String>>> {
    let items = value
        .as_list()
        .filter(|items| (1..=MAX_ENTRIES).contains(&items.len()))?;
    let mut typed = BTreeMap::new();
    for item in items {
        let fields = Fields::of(item, "field").ok()?;
        fields.only("field", &["key", "value"], &[]).ok()?;
        let key = text(fields.get("key")?, MAX_KEY_CHARS).filter(|key| key.is_ascii())?;
        let value = secret(fields.get("value")?, MAX_VALUE_CHARS)?;
        if typed.insert(key.to_owned(), value).is_some() {
            return None;
        }
    }
    Some(typed)
}

fn client(value: &Value) -> Option<Client> {
    let fields = Fields::of(value, "client").ok()?;
    let all = ["id", "sign_in_url", "exchange_url"];
    fields.only("client", &all, &[]).ok()?;
    let said = |name: &str, max: usize| Some(text(fields.get(name)?, max)?.to_owned());
    Some(Client {
        id: said("id", MAX_CLIENT_ID_CHARS)?,
        sign_in_url: said("sign_in_url", MAX_CLIENT_URL_CHARS)?,
        exchange_url: said("exchange_url", MAX_CLIENT_URL_CHARS)?,
    })
}

fn security_act(
    value: &Value,
    [devices, answers, suspended]: [&[SecurityItem]; 3],
    may_invite: bool,
) -> Option<SecurityAct> {
    let (act, held) = case(value)?;
    // An act names something of the list it is about.
    let id = |list: &[SecurityItem], more: &[&'static str]| {
        let fields = Fields::of(held, "act").ok()?;
        fields.only("act", &[&["id"], more].concat(), &[]).ok()?;
        let id = fields.get("id")?.as_text()?;
        list.iter().find(|it| it.id == id).map(|it| it.id.clone())
    };
    Some(match act {
        "settle_device" => SecurityAct::SettleDevice {
            id: id(devices, &["verdict"])?,
            verdict: DeviceVerdict::parse(held.get("verdict")?.as_text()?)?,
        },
        "readmit" => SecurityAct::Readmit {
            id: id(devices, &[])?,
        },
        "forget" => SecurityAct::Forget {
            id: id(answers, &[])?,
        },
        "broaden" => SecurityAct::Broaden {
            id: id(answers, &[])?,
        },
        "reenable" => SecurityAct::Reenable {
            id: id(suspended, &[])?,
        },
        "invite" if may_invite && is_nothing(held) => SecurityAct::Invite,
        "sign_out" if is_nothing(held) => SecurityAct::SignOut,
        _ => return None,
    })
}

fn homes_act((act, held): (&str, &Value), homes: &[HomeRow]) -> Result<HomesAct, Unfit> {
    let fields = Fields::of(held, "act")?;
    let listed = |it: &Value| {
        let named = home(it)?;
        let is_listed = homes.iter().any(|it| it.home == named.as_str());
        is_listed.then_some(named)
    };
    let own = |names: &[&'static str]| fields.only("act", names, &[]).map(|_| ());
    Ok(match act {
        "show" => {
            own(&["home"])?;
            HomesAct::Show {
                home: fields.need("home", listed)?,
            }
        }
        "add" => {
            own(&["address"])?;
            let address = fields.need("address", |it| text(it, MAX_ADDRESS_CHARS))?;
            HomesAct::Add {
                address: address.to_owned(),
            }
        }
        "rename" => {
            own(&["home", "name"])?;
            HomesAct::Rename {
                home: fields.need("home", listed)?,
                name: fields
                    .need("name", |it| text(it, MAX_NAME_CHARS))?
                    .to_owned(),
            }
        }
        "remove" => {
            own(&["home"])?;
            HomesAct::Remove {
                home: fields.need("home", listed)?,
            }
        }
        _ => return Err(Unfit("act")),
    })
}

/// An act the step that is shown offers.
fn sign_in_act(value: &Value, step: &SignInPage) -> Option<SignInAct> {
    let (act, held) = case(value)?;
    let begins = matches!(step, SignInPage::Start | SignInPage::Failed { .. });
    let confirms = matches!(step, SignInPage::ConfirmAccount { .. });
    Some(match act {
        "start" if begins && is_nothing(held) => SignInAct::Start,
        "cancel" if !begins && is_nothing(held) => SignInAct::Cancel,
        "confirm" if confirms && is_nothing(held) => SignInAct::Confirm,
        "recover" if begins => {
            let fields = Fields::of(held, "act").ok()?;
            fields.only("act", &["code"], &[]).ok()?;
            SignInAct::Recover {
                code: secret(fields.get("code")?, MAX_TYPED_CHARS)?,
            }
        }
        _ => return None,
    })
}

#[cfg(test)]
mod tests;
