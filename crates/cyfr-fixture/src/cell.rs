// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The folders of one home, as whoever installs one makes them: `home`, which
//! is its own, `teller`, which is its teller's, `run`, where both have their
//! sockets, and beside them `home.json`, which describes it.
//!
//! The teller's folder has its policy and nothing else. It makes its keys and
//! its floor when it first starts, and they are nobody else's to have.

use std::fs::{OpenOptions, Permissions};
use std::io::Write as _;
use std::os::unix::fs::{OpenOptionsExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};

use prima::identity::grammar::{Address, Home};
use prima::{HomeId, Ingress};
use serde::Deserialize;
use serde_json::{Map, Value, json};

use crate::{Failed, failed, random};

const DESCRIPTION: &str = "home.json";

/// The members of a description that follow from where the home is.
const FIXED: [&str; 5] = ["version", "home_id", "folder", "teller", "directory"];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Asked {
    cell: PathBuf,
    directory: String,
    #[serde(default)]
    description: Map<String, Value>,
    #[serde(default)]
    policy: Map<String, Value>,
}

/// Writes `text` to `path`, a new file of the mode `mode`.
pub(crate) fn write(path: &Path, text: &str, mode: u32) -> Result<(), Failed> {
    let mut options = OpenOptions::new();
    options.write(true).create_new(true).mode(mode);
    let written = options.open(path).and_then(|mut file| {
        file.write_all(text.as_bytes())?;
        file.sync_all()
    });
    written.map_err(failed(path.display()))
}

pub(crate) fn make(asked: &Asked) -> Result<Value, Failed> {
    let cell = &asked.cell;
    if !cell.is_absolute() {
        return Err(Failed("cell is not a path from the root".to_owned()));
    }
    if Address::parse(&asked.directory).is_none() {
        return Err(Failed(format!(
            "directory {} is no address",
            asked.directory
        )));
    }
    if let Some(name) = FIXED
        .iter()
        .find(|name| asked.description.contains_key(**name))
    {
        return Err(Failed(format!(
            "description says {name}, which the cell does"
        )));
    }
    let mut description = asked.description.clone();
    let id = HomeId::mint(random()?).to_string();
    let fixed = [
        json!(1),
        json!(id),
        json!(cell.join("home")),
        json!(cell.join("run/teller.sock")),
        json!(asked.directory),
    ];
    description.extend(FIXED.map(str::to_owned).into_iter().zip(fixed));
    let described = Described::of(cell, &description)?;

    std::fs::create_dir_all(cell).map_err(failed(cell.display()))?;
    // Whoever is in the group has a socket in `run`, and takes nobody else's
    // away.
    for (folder, mode) in [("home", 0o700), ("teller", 0o700), ("run", 0o1770)] {
        let path = cell.join(folder);
        let made = std::fs::create_dir(&path);
        // As it is said here, whatever this user's umask is.
        let made =
            made.and_then(|()| std::fs::set_permissions(&path, Permissions::from_mode(mode)));
        made.map_err(failed(path.display()))?;
    }
    let policy = Value::Object(asked.policy.clone()).to_string();
    write(&cell.join("teller/policy.json"), &policy, 0o600)?;
    let path = cell.join(DESCRIPTION);
    // `cyfrd` reads one that is its user's alone to read, and no other.
    write(&path, &Value::Object(description).to_string(), 0o400)?;
    Ok(json!({ "home": id, "description": path, "origin": described.origin }))
}

/// What of a home's description says where it is and who finds it there.
/// `cyfrd` alone reads the whole of one, and holds it to its rules.
pub(crate) struct Described {
    pub(crate) home: HomeId,
    pub(crate) folder: PathBuf,
    pub(crate) teller: PathBuf,
    pub(crate) directory: String,
    /// Where a browser finds the home, as `cyfrd admin setup-link` says it.
    pub(crate) origin: String,
    pub(crate) ingress: Ingress,
}

impl Described {
    /// The description of the home in `cell`.
    pub(crate) fn read(cell: &Path) -> Result<Self, Failed> {
        let path = cell.join(DESCRIPTION);
        let text = std::fs::read_to_string(&path).map_err(failed(path.display()))?;
        let read = serde_json::from_str(&text).map_err(failed(path.display()))?;
        Self::of(cell, &read)
    }

    fn of(cell: &Path, description: &Map<String, Value>) -> Result<Self, Failed> {
        let text = |name: &str| {
            let said = description.get(name).and_then(Value::as_str);
            said.ok_or_else(|| Failed(format!("the description says no {name}")))
        };
        let home = HomeId::parse(text("home_id")?).map_err(failed("home_id"))?;
        let folder = PathBuf::from(text("folder")?);
        if !folder.starts_with(cell) {
            return Err(Failed(format!("{} is not in the cell", folder.display())));
        }
        let (origin, ingress) = front(description.get("listeners"))
            .ok_or_else(|| Failed("the description has no listener a browser finds".to_owned()))?;
        Ok(Self {
            home,
            folder,
            teller: text("teller")?.into(),
            directory: text("directory")?.to_owned(),
            origin,
            ingress,
        })
    }
}

/// The address of the home a browser is sent to: by the name whoever is
/// before it answers to, or on this machine.
fn front(listeners: Option<&Value>) -> Option<(String, Ingress)> {
    let host = |of: &Value| of["hosts"][0].as_str().map(str::to_owned);
    let ahead = [("home", Ingress::HomeSocket), ("proxy", Ingress::Proxy)];
    let mut ahead = ahead.into_iter().filter_map(|(name, ingress)| {
        let host = host(listeners?.get(name)?)?;
        Some((format!("https://{host}"), ingress))
    });
    let here = || {
        let loopback = listeners?.get("loopback")?;
        let (_, port) = loopback["bind"].as_str()?.rsplit_once(':')?;
        let port = Some(port).filter(|port| *port != "80");
        let port = port.map(|port| format!(":{port}")).unwrap_or_default();
        let origin = format!("http://{}{port}", host(loopback)?);
        Some((origin, Ingress::Loopback))
    };
    ahead
        .next()
        .or_else(here)
        .filter(|(origin, _)| Home::parse(origin).is_some())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_browser_is_sent_to_whoever_is_before_the_home_and_else_to_this_machine() {
        let loopback = json!({ "bind": "127.0.0.1:4000", "hosts": ["localhost"] });
        let proxy = json!({ "bind": "127.0.0.1:4001", "hosts": ["cyfr.test"] });
        let home = json!({ "socket": "/run/http.sock", "hosts": ["home.test"] });
        let port_80 = json!({ "bind": "127.0.0.1:80", "hosts": ["localhost"] });
        for (listeners, origin) in [
            (json!({ "loopback": loopback }), "http://localhost:4000"),
            (json!({ "loopback": port_80 }), "http://localhost"),
            (
                json!({ "loopback": loopback, "proxy": proxy }),
                "https://cyfr.test",
            ),
            (json!({ "proxy": proxy, "home": home }), "https://home.test"),
        ] {
            assert_eq!(front(Some(&listeners)).unwrap().0, origin);
        }
        for none in [json!({}), json!({ "tunnel": home }), json!({ "proxy": {} })] {
            assert!(front(Some(&none)).is_none(), "{none}");
        }
        assert!(front(None).is_none());
    }
}
