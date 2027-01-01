// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person says of a program, and what is made of it: whether it may
//! be run so, what they are warned of, and what the backends service is told
//! to run.

use std::collections::BTreeMap;

use prima::dest::Method;
use prima::digest::Digest;
use prima::placement::Placement;
use prima::teller;
use prima::words::counted;
use prima::{Class, EntryId, Reason, Refusal};
use sanctum::cards::{ProviderAsk, credential_sent, credential_shown};
use serde::{Deserialize, Serialize};

use crate::card::Was;
use crate::core::Url;
use crate::core::egress::EgressPolicy;
use crate::locus::backends::LITERAL_ENV_NAMES;
use crate::locus::backends::message::{self, Unread, Why};
use crate::locus::brain::relay;
use crate::ops::program::{Folder, Key, Provider, Variable, VariableIs, Way};

/// What the backends service calls the one program of each owner.
pub(crate) const PROGRAM: &str = "program";

const NAME: Refusal = refused(
    "program_name",
    "A program's name has lowercase letters, digits and hyphens, and starts and ends with a \
     letter or a digit.",
);
const NO_COMMAND: Refusal = refused("program_command", "A program needs a command.");
const VAULT_IN_COMMAND: Refusal = refused(
    "program_command_credential",
    "Don't put a credential in the command: anything the program starts could read it. Use an \
     environment variable.",
);
const VARIABLE: Refusal = refused(
    "program_variable",
    "A variable's name has capital letters, digits and _, and doesn't start with a digit.",
);
const VARIABLE_TAKEN: Refusal = refused(
    "program_variable_reserved",
    "CYFR sets one of these variables itself for every program, so it can't be given.",
);
const VARIABLE_TWICE: Refusal = refused("program_variable_twice", "Name each variable once.");
const TEXT: Refusal = refused(
    "program_variable_text",
    "Only NODE_ENV, LOG_LEVEL, TZ, LANG, LC_ALL, NO_COLOR and DEBUG can be plain text. Use a \
     credential for any other.",
);
const KEYS_OF_A_BRAIN: Refusal = refused(
    "program_keys_way",
    "Provider keys are only for a program your Aqua uses. For any other program, put the \
     credential in an environment variable.",
);
const NO_KEY_OF_ITS: Refusal = refused(
    "program_key_provider",
    "This program doesn't work with a key for that provider.",
);
const KEY_TWICE: Refusal = refused("program_key_twice", "Use one key for each provider.");
const KEY_ADDRESS: Refusal = refused(
    "program_key_address",
    "Write a provider's address as https://host or https://host/path, with nothing after it, \
     not even a slash.",
);
const KEY_NOWHERE: Refusal = refused(
    "program_key_address_refused",
    "CYFR doesn't send anything to that provider's address.",
);
const KEY_VARIABLE: Refusal = refused(
    "program_key_variable",
    "One of these variables sets the provider's address or key, and the provider key you chose \
     already does that. Leave the variable out.",
);
const HOSTS: Refusal = refused(
    "program_hosts",
    "Write each host once, by its exact name, without a wildcard, IP address, https:// or port. \
     Without any, the program can connect to every public host.",
);
const UNRUNNABLE: Refusal = refused("program_invalid", "A program can't be run like this.");

const fn refused(reason: &'static str, sentence: &'static str) -> Refusal {
    Refusal::new(Class::InvalidArgument, Reason::new(reason), sentence)
}

/// A program as its person signed for it, all but its name and how it is
/// used.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Definition {
    pub(crate) command: String,
    pub(crate) environment: Vec<Variable>,
    /// The keys it asks its providers with, one for each. Of a program with
    /// none nothing is written, and it is the same one it was signed for as.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) keys: Vec<Key>,
    pub(crate) folder: Folder,
    pub(crate) hosts: Option<Vec<String>>,
}

impl Provider {
    /// It as the brain wire has it.
    pub(crate) const fn wire(self) -> relay::Provider {
        match self {
            Self::Anthropic => relay::Provider::Anthropic,
            Self::Openai => relay::Provider::OpenAi,
            Self::Xai => relay::Provider::Xai,
        }
    }

    /// Where in a request its API reads a key.
    pub(crate) fn placed(self) -> Placement {
        Placement::declared(match self {
            Self::Anthropic => "x-api-key: {}",
            Self::Openai | Self::Xai => "authorization: Bearer {}",
        })
    }

    /// What a key of it is for, past the provider's base address: asking a model,
    /// and reading the models, each or all. It is for nothing else its account can
    /// do.
    pub(crate) const fn asks(self) -> &'static [ProviderAsk] {
        const fn by(method: Method, path: &'static str, is_of_model: bool) -> ProviderAsk {
            ProviderAsk {
                method,
                path,
                is_of_model,
            }
        }
        match self {
            Self::Anthropic => {
                const ASKS: &[ProviderAsk] = &[
                    by(Method::Post, "/v1/messages", true),
                    by(Method::Post, "/v1/messages/count_tokens", false),
                    by(Method::Get, "/v1/models", false),
                ];
                ASKS
            }
            Self::Openai | Self::Xai => {
                const ASKS: &[ProviderAsk] = &[
                    by(Method::Post, "/responses", true),
                    by(Method::Post, "/responses/compact", false),
                    by(Method::Post, "/chat/completions", true),
                    by(Method::Get, "/models", false),
                ];
                ASKS
            }
        }
    }

    /// Whether a request with this method and path, past the provider's base
    /// address, is one of those.
    pub(crate) fn is_asked_at(self, method: relay::Verb, path: &str) -> bool {
        let method = match method {
            relay::Verb::Get => Method::Get,
            relay::Verb::Post => Method::Post,
        };
        self.asks().iter().any(|ask| ask.is(method, path))
    }
}

/// Whether `url`, written as `text`, is a provider's base address, spelled as it
/// is sent: what is asked there is that and a path after it.
fn is_base(url: &Url, text: &str) -> bool {
    let spelled = url.form();
    let spelled = spelled.strip_suffix('/').unwrap_or(&spelled);
    url.scheme == "https" && url.query().is_none() && spelled == text && !text.ends_with('/')
}

/// Whether `name` is one a program may have.
pub(crate) fn check_name(name: &str) -> Result<(), Refusal> {
    let is_in = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit();
    let stands = name.bytes().all(|b| is_in(b) || b == b'-')
        && name.bytes().next().is_some_and(is_in)
        && name.bytes().next_back().is_some_and(is_in);
    stands.then_some(()).ok_or(NAME)
}

impl Definition {
    /// Whether it may be run, used as `way`, where `egress` is what its keys
    /// are sent by. What the backends service would refuse is refused here, by
    /// the very rule it has.
    pub(crate) fn check(&self, way: Way, egress: &EgressPolicy) -> Result<(), Refusal> {
        self.wire(Some(way)).check().map_err(why)?;
        for Variable { name, is } in &self.environment {
            if let VariableIs::Text(text) = is
                && (!LITERAL_ENV_NAMES.contains(&name.as_str()) || text.contains('\0'))
            {
                return Err(TEXT);
            }
        }
        self.check_keys(way, egress)
    }

    fn check_keys(&self, way: Way, egress: &EgressPolicy) -> Result<(), Refusal> {
        if self.keys.is_empty() {
            return Ok(());
        }
        let driver = Driver::of(&self.command).filter(|_| way == Way::Brain);
        let driver = driver.ok_or(KEYS_OF_A_BRAIN)?;
        for (at, key) in self.keys.iter().enumerate() {
            if !driver.asks.contains(&key.provider) {
                return Err(NO_KEY_OF_ITS);
            }
            if self.keys[..at].iter().any(|it| it.provider == key.provider) {
                return Err(KEY_TWICE);
            }
            let url = Url::parse(&key.url).filter(|url| is_base(url, &key.url));
            if egress.is_nowhere(url.ok_or(KEY_ADDRESS)?.name()) {
                return Err(KEY_NOWHERE);
            }
        }
        let is_its = |it: &Variable| driver.sets.contains(&it.name.as_str());
        if self.environment.iter().any(is_its) {
            return Err(KEY_VARIABLE);
        }
        Ok(())
    }

    /// It as the backends service runs it.
    pub(crate) fn wire(&self, way: Option<Way>) -> message::Program {
        let is_brain = way == Some(Way::Brain);
        let driver = Driver::of(&self.command).filter(|_| is_brain);
        let folder = match &self.folder {
            Folder::Scratch(_) => message::Folder::Scratch,
            Folder::Kept(kept) => message::Folder::Kept {
                max_bytes: Some(kept.megabytes << 20),
                // What a person works with side by side is on one computer.
                // Their servers of tools are each alone.
                shared: is_brain,
            },
        };
        message::Program {
            name: PROGRAM.to_owned(),
            command: self.command.clone(),
            env_names: self.environment.iter().map(|it| it.name.clone()).collect(),
            // A person's packs are on the disk their kept folders are on, and
            // go with it.
            packs: driver.is_some_and(|it| it.packs) && folder != message::Folder::Scratch,
            folder,
            hosts: self.hosts.clone(),
        }
    }

    /// Whether it takes something away from the program that `was`, beside what
    /// it was given of its person's vault: what it ran, a host it could reach,
    /// or room in a folder that was kept.
    pub(crate) fn takes_from(&self, was: &Self) -> bool {
        let room = |of: &Self| match &of.folder {
            Folder::Scratch(_) => 0,
            Folder::Kept(kept) => kept.megabytes,
        };
        self.command != was.command || was.reaches_past(self) || room(self) < room(was)
    }

    /// Whether it may reach a host that `other` may not.
    fn reaches_past(&self, other: &Self) -> bool {
        match (&self.hosts, &other.hosts) {
            // Without a list it is every public one.
            (_, None) => false,
            (None, Some(_)) => true,
            (Some(hosts), Some(others)) => !hosts.iter().all(|host| others.contains(host)),
        }
    }

    /// How each part of it was that `now` has otherwise: what a variable or a
    /// provider's key of the same name was, and the names of those it has no
    /// more. What `now` has beside them was not there. A credential is called as
    /// it is `named`.
    pub(crate) fn was(&self, now: &Self, named: &dyn Fn(EntryId) -> String) -> Vec<Was> {
        let mut parts = Vec::new();
        let mut says = |label: &str, said: String, wrote: Option<&String>| {
            parts.push(Was {
                label: label.to_owned(),
                said,
                wrote: wrote.cloned(),
            });
        };
        if self.command != now.command {
            says("Command", String::new(), Some(&self.command));
        }
        let mut gone = Vec::new();
        for Variable { name, is } in &self.environment {
            match now.environment.iter().find(|it| it.name == *name) {
                None => gone.push(name.as_str()),
                Some(it) if it.is == *is => {}
                Some(_) => match is {
                    VariableIs::Text(text) => says(name, String::new(), Some(text)),
                    VariableIs::Credential(shown) => match &shown.field {
                        None => says(name, credential_shown(&named(shown.entry), None), None),
                        field => {
                            let of = format!("credential {}, its field ", named(shown.entry));
                            says(name, of, field.as_ref());
                        }
                    },
                },
            }
        }
        if !gone.is_empty() {
            says("Also had the environment variables", gone.join(", "), None);
        }
        let mut gone = Vec::new();
        for key in &self.keys {
            let provider = key.provider.said();
            match now.keys.iter().find(|it| it.provider == key.provider) {
                None => gone.push(provider),
                Some(it) if it == key => {}
                Some(_) => {
                    let label = format!("The key for {provider}");
                    says(&label, credential_sent(&named(key.entry), &key.url), None);
                }
            }
        }
        if !gone.is_empty() {
            says("Also had a key for", gone.join(", "), None);
        }
        if self.folder != now.folder {
            let folder = match &self.folder {
                Folder::Scratch(_) => "not kept".to_owned(),
                Folder::Kept(kept) => format!("{} kept", counted(kept.megabytes, "megabyte")),
            };
            says("Folder", folder, None);
        }
        if self.reaches_past(now) || now.reaches_past(self) {
            let every = || "every public host".to_owned();
            let hosts = self.hosts.as_ref();
            says(
                "Can connect to",
                hosts.map_or_else(every, |it| it.join(", ")),
                None,
            );
        }
        parts
    }

    pub(crate) fn is_kept(&self) -> bool {
        matches!(self.folder, Folder::Kept(_))
    }

    /// The providers it asks with a key.
    pub(crate) fn providers(&self) -> impl Iterator<Item = Provider> {
        self.keys.iter().map(|key| key.provider)
    }

    /// What of its person's vault its environment holds, in its order: the variable,
    /// the credential, and the field of that where one is named.
    pub(crate) fn shown(&self) -> impl Iterator<Item = (&str, EntryId, Option<&str>)> {
        self.environment.iter().filter_map(|it| match &it.is {
            VariableIs::Text(_) => None,
            VariableIs::Credential(shown) => {
                Some((it.name.as_str(), shown.entry, shown.field.as_deref()))
            }
        })
    }

    /// Its environment as whoever seals it is told of it: a text as it is,
    /// and a credential by its place among those it is shown.
    pub(crate) fn sealed_as(&self) -> BTreeMap<String, BTreeMap<String, teller::Variable>> {
        let mut shown = 0;
        let variables = self.environment.iter().map(|it| {
            let holds = match &it.is {
                VariableIs::Text(text) => teller::Variable::Text(text.clone()),
                VariableIs::Credential(_) => {
                    shown += 1;
                    teller::Variable::Value(shown - 1)
                }
            };
            (it.name.clone(), holds)
        });
        BTreeMap::from([(PROGRAM.to_owned(), variables.collect())])
    }

    /// Of all of it and of how it is used: another is another program to
    /// whoever gave it a credential.
    pub(crate) fn digest(&self, way: Option<Way>) -> Result<Digest, serde_json::Error> {
        let written = serde_json::to_vec(&(way, self))?;
        Ok(Digest::of(&written))
    }

    /// What whoever wrote its command is told of it: where a credential of
    /// its environment gets onto a command line, which everything the program
    /// starts can read. It reads the command's own text, and nothing of what
    /// a program it starts does.
    pub(crate) fn warnings(&self) -> Vec<String> {
        // A line that goes on in the next is one before the shell reads it.
        let command = self.command.replace("\\\n", "");
        let bound = self.environment.iter().filter_map(|it| {
            let is_shown = matches!(it.is, VariableIs::Credential(_));
            is_shown.then_some(it.name.as_str())
        });
        let mut bound: Vec<&str> = bound.collect();
        bound.sort_unstable();
        let (named, beside): (Vec<_>, Vec<_>) =
            bound.into_iter().partition(|name| expands(&command, name));
        let mut warnings: Vec<String> = named
            .iter()
            .map(|name| {
                format!(
                    "The command contains {name}, which puts its credential on a command line, \
                     where anything the program starts can read it. Let the program read the \
                     environment variable itself."
                )
            })
            .collect();
        let computes = COMPUTES.iter().find(|form| command.contains(**form));
        if let Some(form) = computes.filter(|_| !beside.is_empty()) {
            let form = form.trim();
            warnings.push(format!(
                "The command contains {form}, which can put the credential of any variable on a \
                 command line, where anything the program starts can read it."
            ));
        }
        warnings
    }
}

/// What a shell computes as it runs a command, which can name any variable.
const COMPUTES: [&str; 8] = ["$(", "`", "$[", "${!", "${ ", "${\t", "${\n", "${|"];

/// Whether a shell puts the variable `name` into `command`.
fn expands(command: &str, name: &str) -> bool {
    command.match_indices('$').any(|(at, _)| {
        let named = &command[at + 1..];
        let named = named.strip_prefix('{').unwrap_or(named);
        let after = named.strip_prefix(name);
        let goes_on = |after: &str| {
            let next = after.bytes().next();
            next.is_some_and(|b| b.is_ascii_alphanumeric() || b == b'_')
        };
        after.is_some_and(|after| !goes_on(after))
    })
}

/// What is wrong with a program that no message carries, as a sentence.
fn why(unread: Unread) -> Refusal {
    match (unread.of, unread.why) {
        ("command", Why::VaultReference) => VAULT_IN_COMMAND,
        ("command", _) => NO_COMMAND,
        ("env_names", Why::Duplicate) => VARIABLE_TWICE,
        ("env_names", Why::ReservedEnvName) => VARIABLE_TAKEN,
        ("env_names", _) => VARIABLE,
        ("hosts", _) => HOSTS,
        _ => UNRUNNABLE,
    }
}

/// A driver of a program that is used as a brain, as Locus ships it
/// (`drivers.json`). What holds of one holds of whatever command names it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Driver {
    pub(crate) word: &'static str,
    /// Whether its program loads its person's packs.
    pub(crate) packs: bool,
    /// The most of one tool's description its program takes, in UTF-16 code
    /// units, and the most bytes of all of a turn's tools.
    pub(crate) max_description: Option<usize>,
    pub(crate) max_tools: Option<usize>,
    /// The providers its program asks with a key it is never shown,
    pub(crate) asks: &'static [Provider],
    /// and the variables the driver sets to have it do so.
    pub(crate) sets: &'static [&'static str],
}

impl Driver {
    pub(crate) const ALL: [Self; 5] = [
        Self {
            word: "cyfr-claude-code",
            packs: true,
            max_description: Some(16_384),
            max_tools: None,
            asks: &[Provider::Anthropic],
            sets: &[
                "ANTHROPIC_BASE_URL",
                "ANTHROPIC_AUTH_TOKEN",
                "ANTHROPIC_API_KEY",
            ],
        },
        Self {
            word: "cyfr-codex",
            packs: true,
            max_description: None,
            max_tools: None,
            asks: &[Provider::Openai],
            sets: &[],
        },
        Self {
            word: "cyfr-antigravity",
            packs: false,
            max_description: None,
            max_tools: Some(57_000),
            asks: &[],
            sets: &[],
        },
        Self {
            word: "cyfr-opencode",
            packs: false,
            max_description: None,
            max_tools: None,
            asks: &[Provider::Anthropic, Provider::Openai, Provider::Xai],
            sets: &["OPENCODE_CONFIG_CONTENT"],
        },
        Self {
            word: "cyfr-grok",
            packs: false,
            max_description: None,
            max_tools: None,
            asks: &[Provider::Xai],
            sets: &["GROK_XAI_API_BASE_URL", "XAI_API_KEY"],
        },
    ];

    /// The driver `command` starts, by its word or by where Locus has it.
    pub(crate) fn of(command: &str) -> Option<Self> {
        let first = command.split_whitespace().next()?;
        let first = first.strip_prefix("/opt/cyfr/bin/").unwrap_or(first);
        Self::ALL.into_iter().find(|it| it.word == first)
    }
}

#[cfg(test)]
mod tests {
    use serde_json::{Value, json};

    use super::*;

    const ENTRY: &str = "ent_01a09fee-07cc-791f-a598-e7f90608c9e2";

    /// What a key may be attached to at a provider is what its driver may ask there,
    /// and the page that a key is chosen on knows by which of that a model is asked.
    #[test]
    fn a_key_is_for_asking_models_and_for_nothing_else() {
        use relay::Verb::{Get, Post};
        for (provider, method, path, is_asked) in [
            (Provider::Anthropic, Post, "/v1/messages", true),
            (Provider::Anthropic, Post, "/v1/messages/count_tokens", true),
            (Provider::Anthropic, Get, "/v1/models/one", true),
            (Provider::Anthropic, Get, "/v1/messages", false),
            (Provider::Anthropic, Post, "/v1/messages/batches", false),
            (Provider::Anthropic, Get, "/v1/modelsmore", false),
            (Provider::Openai, Post, "/responses", true),
            (Provider::Openai, Post, "/chat/completions", true),
            (Provider::Openai, Get, "/models", true),
            (Provider::Openai, Get, "/responses/one", false),
            (Provider::Xai, Post, "/files", false),
        ] {
            let case = format!("{method:?} {path}");
            assert_eq!(provider.is_asked_at(method, path), is_asked, "{case}");
        }
        let page = include_str!("../../../../web/prism/app/src/programs.ts");
        for provider in [Provider::Anthropic, Provider::Openai, Provider::Xai] {
            let models = provider.asks().iter().filter(|ask| ask.is_of_model);
            let models: Vec<_> = models
                .map(|ask| {
                    assert_eq!(ask.method, Method::Post, "{}", ask.path);
                    format!(r#""{}""#, ask.path)
                })
                .collect();
            let models = format!("[{}]", models.join(", "));
            assert!(page.contains(&models), "{models}");
        }
    }

    fn said(command: &str, environment: Value) -> Definition {
        let said = json!({
            "command": command, "environment": environment,
            "folder": {"kept": {"megabytes": 512}}, "hosts": null,
        });
        serde_json::from_value(said).unwrap()
    }

    fn shown(name: &str) -> Value {
        json!({"name": name, "is": {"credential": {"entry": ENTRY}}})
    }

    fn text(name: &str, text: &str) -> Value {
        json!({"name": name, "is": {"text": text}})
    }

    #[test]
    fn a_program_is_called_by_a_word_of_its_own() {
        for name in ["a", "7", "claude-code", "a--b", "0-0"] {
            assert_eq!(check_name(name), Ok(()), "{name}");
        }
        for name in ["", "-", "-a", "a-", "A", "a_b", "a b", "é", "a.b"] {
            assert_eq!(check_name(name), Err(NAME), "{name:?}");
        }
    }

    #[test]
    fn a_program_that_may_do_less_takes_from_the_one_it_was() {
        let of = |command: &str, folder: Value, hosts: Value| {
            let said = json!({
                "command": command, "environment": [], "folder": folder, "hosts": hosts,
            });
            serde_json::from_value::<Definition>(said).unwrap()
        };
        let kept = |megabytes: u64| json!({"kept": {"megabytes": megabytes}});
        let scratch = || json!({"scratch": {}});
        let was = of("run", kept(64), json!(["a", "b"]));
        for (is, takes) in [
            (was.clone(), false),
            (of("run", kept(64), json!(["b", "a", "c"])), false),
            (of("run", kept(65), json!(null)), false),
            (of("run", kept(64), json!(["a"])), true),
            (of("run", kept(64), json!(["a", "c"])), true),
            (of("run", kept(63), json!(["a", "b"])), true),
            (of("run", scratch(), json!(["a", "b"])), true),
            (of("other", kept(64), json!(["a", "b"])), true),
        ] {
            assert_eq!(is.takes_from(&was), takes, "{:?}", json!(is));
        }
        let every = of("run", scratch(), json!(null));
        assert!(of("run", scratch(), json!(["a"])).takes_from(&every));
        assert!(!of("run", kept(1), json!(null)).takes_from(&every));
        // What it was given of a vault is the vault's to say.
        let given = Definition {
            environment: said("run", json!([shown("A")])).environment,
            ..every.clone()
        };
        assert!(!every.takes_from(&given));
    }

    #[test]
    fn a_program_that_could_not_be_run_is_refused_by_what_is_wrong() {
        let whole = said("npx server", json!([shown("API_TOKEN"), text("TZ", "UTC")]));
        let checked = |it: &Definition, way| it.check(way, &EgressPolicy::default());
        assert_eq!(checked(&whole, Way::Mcp), Ok(()));
        for (command, environment, expected) in [
            (" \t\n", json!([]), NO_COMMAND),
            ("a\0b", json!([]), NO_COMMAND),
            ("run Vault:key", json!([]), VAULT_IN_COMMAND),
            ("run", json!([shown("api_token")]), VARIABLE),
            ("run", json!([shown("1A")]), VARIABLE),
            ("run", json!([shown("HOME")]), VARIABLE_TAKEN),
            ("run", json!([shown("CYFR_X")]), VARIABLE_TAKEN),
            ("run", json!([shown("A"), shown("A")]), VARIABLE_TWICE),
            ("run", json!([text("API_TOKEN", "hunter2")]), TEXT),
            ("run", json!([text("TERM", "dumb")]), TEXT),
            ("run", json!([text("DEBUG", "a\0")]), TEXT),
        ] {
            let said = said(command, environment);
            assert_eq!(checked(&said, Way::Mcp), Err(expected));
        }
        let hosts = |hosts: &[&str]| Definition {
            hosts: Some(hosts.iter().map(|&host| host.to_owned()).collect()),
            ..whole.clone()
        };
        let named = hosts(&["api.example.com", "b"]);
        assert_eq!(checked(&named, Way::Brain), Ok(()));
        for wrong in [
            &[][..],
            &["a", "a"],
            &["*.example.com"],
            &["https://a"],
            &["a:443"],
            &["10.0.0.1"],
            &["A.example"],
            &["a."],
        ] {
            assert_eq!(checked(&hosts(wrong), Way::Brain), Err(HOSTS), "{wrong:?}");
        }
    }

    /// A folder of its own is held to what its person said, a brain works
    /// beside its person's others, and only one that loads their packs and
    /// keeps a folder has them.
    #[test]
    fn a_program_is_run_as_its_way_and_its_driver_say() {
        let kept = |shared| message::Folder::Kept {
            max_bytes: Some(512 << 20),
            shared,
        };
        let of = |command: &str, way| said(command, json!([])).wire(Some(way));
        assert_eq!(of("cyfr-codex codex", Way::Brain).folder, kept(true));
        assert_eq!(of("cyfr-codex codex", Way::Terminal).folder, kept(false));
        for (command, way, packs) in [
            ("cyfr-codex codex", Way::Brain, true),
            (" /opt/cyfr/bin/cyfr-claude-code claude", Way::Brain, true),
            ("cyfr-codex codex", Way::Terminal, false),
            ("cyfr-grok grok", Way::Brain, false),
            ("codex", Way::Brain, false),
            ("env cyfr-codex", Way::Brain, false),
        ] {
            assert_eq!(of(command, way).packs, packs, "{command}");
        }
        let scratch = Definition {
            folder: serde_json::from_value(json!({"scratch": {}})).unwrap(),
            ..said("cyfr-codex codex", json!([]))
        };
        let run = scratch.wire(Some(Way::Brain));
        assert_eq!((run.folder, run.packs), (message::Folder::Scratch, false));
    }

    #[test]
    fn an_environment_is_told_by_its_texts_and_the_places_of_its_credentials() {
        let field = json!({"name": "B", "is": {"credential": {"entry": ENTRY, "field": "id"}}});
        let program = said("run", json!([shown("C"), text("TZ", "UTC"), field]));
        let entry = EntryId::parse(ENTRY).unwrap();
        let fields: Vec<_> = program.shown().collect();
        assert_eq!(fields, [("C", entry, None), ("B", entry, Some("id"))]);
        let sealed = &program.sealed_as()[PROGRAM];
        assert_eq!(sealed["C"], teller::Variable::Value(0));
        assert_eq!(sealed["B"], teller::Variable::Value(1));
        assert_eq!(sealed["TZ"], teller::Variable::Text("UTC".to_owned()));
        assert_eq!(sealed.len(), 3);
        // Any other is another, also by how it is used.
        let of = |it: &Definition, way| it.digest(Some(way)).unwrap();
        assert_eq!(of(&program, Way::Mcp), of(&program.clone(), Way::Mcp));
        assert_ne!(of(&program, Way::Mcp), of(&program, Way::Brain));
        assert_ne!(
            of(&program, Way::Mcp),
            of(&said("run", json!([])), Way::Mcp)
        );
    }

    #[test]
    fn a_credential_on_a_command_line_is_warned_of() {
        let warns = |command: &str| {
            let environment = json!([shown("TOKEN"), shown("KEY"), text("TZ", "UTC")]);
            said(command, environment).warnings()
        };
        for command in [
            "run --token $TOKEN",
            "run ${TOKEN}",
            "run \"${TOKEN:-x}\"",
            "run '$TOKEN'",
            "run $TO\\\nKEN",
        ] {
            let warned = warns(command);
            assert_eq!(warned.len(), 1, "{command}");
            assert!(
                warned[0].starts_with("The command contains TOKEN,"),
                "{warned:?}"
            );
        }
        assert_eq!(warns("run $TOKEN $KEY").len(), 2);
        for form in COMPUTES {
            let warned = warns(&format!("run {form}x"));
            assert_eq!(warned.len(), 1, "{form:?}");
        }
        // One it names itself, and one it may compute.
        assert_eq!(warns("run $TOKEN `x`").len(), 2);
        for command in [
            "run",
            "run $TOKENS $TZ",
            "printenv TOKEN | run",
            "run $ TOKEN",
        ] {
            assert_eq!(warns(command), [] as [&str; 0], "{command}");
        }
        let none = said("run $(date)", json!([text("TZ", "UTC")]));
        assert_eq!(none.warnings(), [] as [&str; 0]);
    }

    /// The drivers are the ones Locus ships, each with what its program
    /// takes.
    #[test]
    fn the_drivers_are_those_locus_ships() {
        let folder = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
        let file = "../../apps/locus/keeper/internal/drivers/drivers.json";
        let shipped = std::fs::read(folder.join(file)).unwrap();
        let shipped: Value = serde_json::from_slice(&shipped).unwrap();
        let ours = Driver::ALL.map(|it| {
            let mut tools = json!({});
            for (name, most) in [
                ("max_description", it.max_description),
                ("max_bytes", it.max_tools),
            ] {
                if let Some(most) = most {
                    tools[name] = json!(most);
                }
            }
            let keys = json!({ "providers": it.asks, "sets": it.sets });
            json!([it.word, it.packs, tools, keys])
        });
        let of = |it: &Value| json!([it["driver"], it["packs"], it["tools"], it["keys"]]);
        let shipped = shipped["drivers"].as_array().unwrap().iter().map(of);
        assert_eq!(shipped.collect::<Vec<_>>(), ours);
    }
}
