// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home's image is made of and how its two programs are started
//! (teller §2.1, cyfr-host §4.1 and §5): the image holds nothing that is for
//! development, and each program is a user of its own, holds no right and
//! has no folder of the other's. And that nothing builds an image of a release
//! but what its file names by a digest.

use std::path::Path;

use serde_yaml_ng::Value;

use crate::manifest;

const IMAGE: &str = "Dockerfile";
/// What builds every image, BuildKit and the frontend, where they are kept up to
/// date.
const BUILDERS: &str = ".github/buildkit/Dockerfile";
/// The files a release's images are built by, a home's first, and what builds
/// them.
const IMAGES: [&str; 4] = [
    IMAGE,
    "Dockerfile.locus",
    "scripts/release/enterprise.Dockerfile",
    BUILDERS,
];
/// The one base that whoever builds an image names: a home's image, which a
/// release gives by the digest it pushed (tests/ci-release-graph.py holds
/// release.yml to it).
const GIVEN: (&str, &str) = ("scripts/release/enterprise.Dockerfile", "${CYFR}");
const COMPOSE: &str = "docker-compose.yml";
const TOOLCHAIN: &str = "rust-toolchain.toml";

/// What no image has: the crates no release is built from, and test doubles.
const NEVER_SHIPPED: [&str; 4] = [
    "cyfr-fixture",
    "contracts-gen",
    "workspace-check",
    "testkit",
];

const LICENSE: &str = "org.opencontainers.image.licenses=\"Apache-2.0\"";

/// Who the home's Locus is, as the teller is given it: to read, by itself and
/// not by what the home tells it.
const IDENTITIES: &str = "./data/locus/public:/run/cyfr-locus:ro";
const READS_IDENTITIES: [&str; 2] = ["--locus-identities", "/run/cyfr-locus/locus.json"];

/// The home's folder, the teller's and the one both reach, as each program
/// has them.
const HOME: &str = "/srv/cyfr/home";
const TELLER: &str = "/srv/cyfr/teller";
const RUN: &str = "/run/cyfr";

pub fn broken(root: &Path) -> Result<Vec<String>, String> {
    let read = |path: &str| {
        std::fs::read_to_string(root.join(path)).map_err(|why| format!("{path}: {why}"))
    };
    let mut broken = image(&read(IMAGE)?, &channel(root)?);
    let builders = read(BUILDERS)?;
    for path in IMAGES {
        let text = read(path)?;
        broken.extend(unpinned(path, &text));
        broken.extend(another_frontend(path, &text, &builders));
    }
    broken.extend(services(&read(COMPOSE)?)?);
    Ok(broken)
}

fn channel(root: &Path) -> Result<String, String> {
    let table = manifest::table(root, TOOLCHAIN)?;
    let channel = table.get("toolchain").and_then(|it| it.get("channel"));
    let channel = channel.and_then(toml::Value::as_str);
    channel
        .map(str::to_owned)
        .ok_or_else(|| format!("{TOOLCHAIN}: no channel"))
}

/// The instructions of a Dockerfile, each on one line, without comments.
fn instructions(text: &str) -> Vec<String> {
    let mut instructions = Vec::new();
    let mut open = String::new();
    for line in text.lines().map(str::trim) {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let more = line.strip_suffix('\\');
        open += more.unwrap_or(line);
        if more.is_none() {
            instructions.push(std::mem::take(&mut open));
        }
    }
    instructions.extend((!open.is_empty()).then_some(open));
    instructions
}

/// The image a file's first comments name for BuildKit to read it by.
fn frontend(text: &str) -> Option<&str> {
    let comments = text.lines().map_while(|line| line.trim().strip_prefix('#'));
    comments
        .filter_map(|comment| comment.split_once('='))
        .find(|(name, _)| name.trim().eq_ignore_ascii_case("syntax"))
        .map(|(_, image)| image.trim())
}

/// A file that is read by another image than the builders' file names, which is
/// the one that is kept up to date.
fn another_frontend(path: &str, text: &str, builders: &str) -> Option<String> {
    let image = frontend(text)?;
    let named = |line: &str| {
        line.strip_prefix("FROM ")
            .is_some_and(|it| it.split(' ').next() == Some(image))
    };
    (!builders.lines().any(named))
        .then(|| format!("{path} is read by {image}, which is not the one {BUILDERS} names"))
}

/// What a file has built by, or on, an image it names by no digest: the one
/// BuildKit reads the file by, and each base. The first comments may name the
/// former, which BuildKit fetches and runs, and which then decides what is
/// built of the rest; a file that names none is read by BuildKit itself. A base
/// by an argument has no digest here, whatever the argument is by itself, and is
/// refused but for the one there is (`GIVEN`).
fn unpinned(path: &str, text: &str) -> Vec<String> {
    let frontend = frontend(text).map(|image| ("read by", image.to_owned()));
    let mut stages = vec!["scratch".to_owned()];
    let mut bases = Vec::new();
    for instruction in instructions(text) {
        let Some(from) = instruction.strip_prefix("FROM ") else {
            continue;
        };
        let words: Vec<&str> = from.split_whitespace().collect();
        let base = words.first().copied().unwrap_or_default().to_owned();
        if !stages.contains(&base) && (path, &*base) != GIVEN {
            bases.push(("built from", base));
        }
        if let [.., name, stage] = words[..]
            && name.eq_ignore_ascii_case("as")
        {
            stages.push(stage.to_owned());
        }
    }
    frontend
        .into_iter()
        .chain(bases)
        .filter(|(_, image)| !image.contains("@sha256:"))
        .map(|(how, image)| format!("{path} is {how} {image}, which names no digest"))
        .collect()
}

fn image(text: &str, channel: &str) -> Vec<String> {
    let instructions = instructions(text);
    let mut broken = Vec::new();
    let mut refuse = |why: String| broken.push(format!("{IMAGE} {why}"));
    let mut rust = false;
    let mut last = 0;
    for (at, instruction) in instructions.iter().enumerate() {
        for name in NEVER_SHIPPED {
            if instruction.contains(name) {
                refuse(format!("names {name}, which no image has"));
            }
        }
        let Some(from) = instruction.strip_prefix("FROM ") else {
            continue;
        };
        last = at;
        let base = from.split_whitespace().next().unwrap_or_default();
        if let Some(release) = base.strip_prefix("rust:") {
            rust = true;
            if !release.starts_with(&format!("{channel}-")) {
                refuse(format!(
                    "builds with rust:{release}, and {TOOLCHAIN} says {channel}"
                ));
            }
        }
    }
    if !rust {
        refuse("builds with no Rust image, so its release was not read".to_owned());
    }
    let shipped = &instructions[last.min(instructions.len())..];
    if shipped.first().is_none_or(|from| from != "FROM scratch") {
        refuse("ships more than its programs: its last stage is not FROM scratch".to_owned());
    }
    if !shipped
        .iter()
        .any(|it| it.starts_with("LABEL ") && it.contains(LICENSE))
    {
        refuse(format!("ships no label {LICENSE}"));
    }
    let user = shipped.iter().rev().find_map(|it| it.strip_prefix("USER "));
    if user != Some("10001:10001") {
        refuse("does not run as the home's user, 10001:10001".to_owned());
    }
    broken
}

/// What is wrong with the two services that are a home's programs.
fn services(text: &str) -> Result<Vec<String>, String> {
    let mut file: Value =
        serde_yaml_ng::from_str(text).map_err(|why| format!("{COMPOSE}: {why}"))?;
    file.apply_merge()
        .map_err(|why| format!("{COMPOSE}: {why}"))?;
    let services = file.get("services").and_then(Value::as_mapping);
    let services = services.ok_or_else(|| format!("{COMPOSE}: no services"))?;
    let mut broken = Vec::new();
    for (name, user, restart, own, others) in [
        ("cyfrd", "10001:10001", "unless-stopped", HOME, TELLER),
        ("teller", "10002:10001", "always", TELLER, HOME),
    ] {
        let service = services
            .get(name)
            .ok_or_else(|| format!("{COMPOSE}: no service {name}"))?;
        let mut refuse = |why: String| broken.push(format!("{COMPOSE}: {name} {why}"));
        let text = |field: &str| service.get(field).and_then(Value::as_str);
        if text("user") != Some(user) {
            refuse(format!("is not user {user}"));
        }
        if text("restart") != Some(restart) {
            refuse(format!("is not restarted `{restart}`"));
        }
        if service.get("read_only").and_then(Value::as_bool) != Some(true) {
            refuse("can write its root".to_owned());
        }
        if list(service, "cap_drop") != ["ALL"] {
            refuse("does not drop ALL capabilities".to_owned());
        }
        for field in [
            "cap_add",
            "devices",
            "group_add",
            "network_mode",
            "pid",
            "privileged",
            "userns_mode",
        ] {
            if service.get(field).is_some() {
                refuse(format!("is given `{field}`"));
            }
        }
        let options = list(service, "security_opt");
        if !options.contains(&"no-new-privileges:true") {
            refuse("may gain a privilege".to_owned());
        }
        if options.iter().any(|it| it.ends_with("unconfined")) {
            refuse("is unconfined".to_owned());
        }
        // teller.md §5: no key of its is ever in a swap file.
        let limits = ["mem_limit", "memswap_limit"].map(text);
        if name == "teller" && limits != [Some("128m"); 2] {
            refuse("is not held to 128m of memory without swap".to_owned());
        }
        // teller.md §4.6: a secret is sealed to a key that this file's Locus
        // signed for.
        if name == "teller" {
            let command = list(service, "command");
            let is_told = command.windows(2).any(|two| two == READS_IDENTITIES);
            if !is_told || !list(service, "volumes").contains(&IDENTITIES) {
                refuse("does not read who its Locus is by itself".to_owned());
            }
        }
        let mounts: Vec<(&str, &str)> = list(service, "volumes")
            .into_iter()
            .map(|it| {
                let mut parts = it.split(':');
                (
                    parts.next().unwrap_or_default(),
                    parts.next().unwrap_or_default(),
                )
            })
            .collect();
        let given = service.get("volumes").and_then(Value::as_sequence);
        if given.map_or(0, Vec::len) != mounts.len() {
            refuse("has a volume in the long form, which is not read here".to_owned());
        }
        for (what, at) in [("its own folder", own), ("the folder of sockets", RUN)] {
            let from = at.rsplit('/').next().unwrap_or_default();
            let from = if at == RUN { "run" } else { from };
            if !mounts.contains(&(&*format!("./data/{from}"), at)) {
                refuse(format!("does not have {what}, ./data/{from}, at {at}"));
            }
        }
        // Neither the other's folder by its place nor one that holds it.
        let other = format!("./data/{}", others.rsplit('/').next().unwrap_or_default());
        for (from, at) in &mounts {
            let holds = |folder: &str| other == folder || other.starts_with(&format!("{folder}/"));
            let folder = from.trim_end_matches('/');
            if folder.starts_with(&other) || holds(folder) || folder == "/" {
                refuse(format!("has the other's folder: {from}"));
            } else if from.starts_with('/') || from.contains("..") || at.is_empty() {
                refuse(format!("has {from}, which is no folder of the home's"));
            }
        }
    }
    Ok(broken)
}

fn list<'a>(service: &'a Value, field: &str) -> Vec<&'a str> {
    let items = service.get(field).and_then(Value::as_sequence);
    items
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn real(path: &str) -> String {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        std::fs::read_to_string(root.join(path)).unwrap()
    }

    fn release() -> String {
        channel(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")).unwrap()
    }

    /// The text with `from`, which it holds, as `to`.
    fn with(text: &str, from: &str, to: &str) -> String {
        assert!(text.contains(from), "{from} is not there");
        text.replacen(from, to, 1)
    }

    #[test]
    fn the_image_and_the_stack_are_what_they_have_to_be() {
        assert_eq!(image(&real(IMAGE), &release()), [] as [String; 0]);
        assert_eq!(services(&real(COMPOSE)).unwrap(), [] as [String; 0]);
    }

    #[test]
    fn an_image_that_is_more_or_other_is_refused() {
        let real = real(IMAGE);
        let release = release();
        for (from, to, said) in [
            (
                "-p teller --bins",
                "-p teller -p cyfr-fixture --bins",
                "names cyfr-fixture, which no image has",
            ),
            (
                "-p teller --bins",
                "-p teller --features testkit --bins",
                "names testkit, which no image has",
            ),
            (
                "\nFROM scratch\n",
                "\nFROM busybox@sha256:0\n",
                "ships more than its programs: its last stage is not FROM scratch",
            ),
            (
                "USER 10001:10001",
                "USER 0",
                "does not run as the home's user, 10001:10001",
            ),
            (
                "licenses=\"Apache-2.0\"",
                "licenses=\"MIT\"",
                "ships no label org.opencontainers.image.licenses=\"Apache-2.0\"",
            ),
        ] {
            assert_eq!(
                image(&with(&real, from, to), &release),
                [format!("{IMAGE} {said}")]
            );
        }
        assert_eq!(image(&real, "0.0.0").len(), 1);
        // The label and the user of an earlier stage are not the image's.
        let early = with(&real, "USER 10001:10001\n", "");
        let early = with(
            &early,
            "\nFROM scratch\n",
            "\nUSER 10001:10001\nFROM scratch\n",
        );
        assert_eq!(image(&early, &release).len(), 1);
        assert_eq!(image("", &release).len(), 4);
        // A comment ships nothing.
        let said = format!("# cyfr-fixture\n{real}");
        assert!(image(&said, &release).is_empty());
    }

    #[test]
    fn an_image_that_is_built_by_what_may_move_is_refused() {
        let refused_in =
            |path: &str, how: &str| [format!("{path} is {how}, which names no digest")];
        let refused = |how: &str| refused_in("a file", how);
        for path in IMAGES {
            let real = real(path);
            assert_eq!(unpinned(path, &real), [] as [String; 0], "{path}");
            // Each base that has a digest, without it.
            for line in real
                .lines()
                .filter(|it| it.starts_with("FROM ") && it.contains('@'))
            {
                let named = line.split(' ').nth(1).unwrap();
                let moves = named.split('@').next().unwrap();
                assert_eq!(
                    unpinned(path, &with(&real, line, &line.replace(named, moves))),
                    refused_in(path, &format!("built from {moves}"))
                );
                // An argument in its place moves as well.
                let argument = format!("ARG BASE={moves}\n{}", line.replace(named, "${BASE}"));
                assert_eq!(
                    unpinned(path, &with(&real, line, &argument)),
                    refused_in(path, "built from ${BASE}")
                );
            }
        }
        // The home's image is given to the hosting machine's file, and to no other.
        let (path, base) = GIVEN;
        assert!(real(path).contains(&format!("\nFROM {base}\n")));
        let given = with(
            &real(IMAGE),
            "FROM node:",
            "FROM ${CYFR} AS given\nFROM node:",
        );
        assert_eq!(
            unpinned(IMAGE, &given),
            refused_in(IMAGE, "built from ${CYFR}")
        );
        // What BuildKit reads a file by, as BuildKit finds it: in any case and
        // with spaces, after another line of the kind, and in the first comments
        // alone.
        for line in ["# syntax=x:1", "#SYNTAX = x:1", "# escape=`\n# syntax=x:1"] {
            let text = format!("{line}\nFROM scratch\n");
            assert_eq!(unpinned("a file", &text), refused("read by x:1"), "{line}");
        }
        // And it is the one that is kept up to date.
        let (locus, builders) = (real("Dockerfile.locus"), real(BUILDERS));
        assert_eq!(another_frontend("a file", &locus, &builders), None);
        assert_eq!(another_frontend("a file", &real(IMAGE), &builders), None);
        let newer = with(
            &builders,
            "FROM docker/dockerfile:",
            "FROM docker/dockerfile:9",
        );
        assert!(another_frontend("a file", &locus, &newer).is_some());
        for text in [
            "# syntax=x:1@sha256:0\nFROM scratch\n",
            "FROM scratch\n# syntax=x:1\n",
            "# A comment\nFROM x@sha256:0 AS made\nFROM made\n",
        ] {
            assert_eq!(unpinned("a file", text), [] as [String; 0], "{text}");
        }
    }

    #[test]
    fn a_program_that_could_reach_the_others_is_refused() {
        let real = real(COMPOSE);
        for (from, to, said) in [
            (
                "user: \"10002:10001\"",
                "user: \"10001:10001\"",
                "teller is not user 10002:10001",
            ),
            (
                "user: \"10001:10001\"",
                "privileged: true\n    user: \"10001:10001\"",
                "cyfrd is given `privileged`",
            ),
            (
                "user: \"10002:10001\"",
                "cap_add: [CHOWN]\n    user: \"10002:10001\"",
                "teller is given `cap_add`",
            ),
            (
                "restart: always",
                "restart: on-failure",
                "teller is not restarted `always`",
            ),
            (
                "mem_limit: 128m",
                "mem_limit: 256m",
                "teller is not held to 128m of memory without swap",
            ),
            (
                "    memswap_limit: 128m\n",
                "",
                "teller is not held to 128m of memory without swap",
            ),
            (
                ", \"--locus-identities\", \"/run/cyfr-locus/locus.json\"]",
                "]",
                "teller does not read who its Locus is by itself",
            ),
            (
                "to. It\n      # reads that itself: the home could tell it anything.\n      - ./data/locus/public:/run/cyfr-locus:ro",
                "to.\n      - ./data/locus/public:/run/cyfr-locus",
                "teller does not read who its Locus is by itself",
            ),
            (
                "- ./data/home:/srv/cyfr/home",
                "- ./data/home:/srv/cyfr/home\n      - ./data/teller:/x",
                "cyfrd has the other's folder: ./data/teller",
            ),
            (
                "- ./data/teller:/srv/cyfr/teller",
                "- ./data/teller:/srv/cyfr/teller\n      - ./data:/x",
                "teller has the other's folder: ./data",
            ),
            (
                "- ./data/teller:/srv/cyfr/teller",
                "- ./data/teller:/srv/cyfr/teller\n      - /etc:/x",
                "teller has /etc, which is no folder of the home's",
            ),
            (
                "- ./data/teller:/srv/cyfr/teller",
                "- ./data/teller:/srv/cyfr/teller\n      - {type: bind, source: ./data/home, target: /x}",
                "teller has a volume in the long form, which is not read here",
            ),
            (
                "      - ./data/teller:/srv/cyfr/teller\n",
                "",
                "teller does not have its own folder, ./data/teller, at /srv/cyfr/teller",
            ),
        ] {
            assert_eq!(
                services(&with(&real, from, to)).unwrap(),
                [format!("{COMPOSE}: {said}")],
                "{to}"
            );
        }
        // What both have by one line is lost by both.
        for (from, to, said) in [
            ("read_only: true", "read_only: false", "can write its root"),
            ("    - ALL", "    - CHOWN", "does not drop ALL capabilities"),
            (
                "    - no-new-privileges:true",
                "    - no-new-privileges:false",
                "may gain a privilege",
            ),
            (
                "seccomp=./apps/locus/keeper/seccomp/container.json",
                "seccomp=unconfined",
                "is unconfined",
            ),
        ] {
            assert_eq!(
                services(&with(&real, from, to)).unwrap(),
                ["cyfrd", "teller"].map(|name| format!("{COMPOSE}: {name} {said}")),
                "{to}"
            );
        }
    }

    #[test]
    fn a_stack_without_a_teller_is_an_error() {
        let renamed = with(
            &real(COMPOSE),
            "\n  teller:\n    <<:",
            "\n  other:\n    <<:",
        );
        assert_eq!(
            services(&renamed).unwrap_err(),
            format!("{COMPOSE}: no service teller")
        );
    }
}
