// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How an entry is kept in an OCI registry: its repository, its image
//! manifest and the media type of each part
//! (`contracts/vectors/registry_wire.json`, `oci`).

use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::json::{self, Value, object};
use prima::{Class, EntryRef, Reason, Refusal, jcs};

pub(super) const IMAGE: &str = "application/vnd.oci.image.manifest.v1+json";
pub(super) const INDEX: &str = "application/vnd.oci.image.index.v1+json";
const ARTIFACT: &str = "application/vnd.cyfr.entry.v1";
const CONFIG: &str = "application/vnd.cyfr.manifest.v1+json";
const REAGENT: &str = "application/vnd.cyfr.reagent.v1+wasm";
const TINCTURE: &str = "application/vnd.cyfr.tincture.v1.tar+gzip";
const SCROLL: &str = "application/vnd.cyfr.scroll.v1.tar+gzip";
const FUNCTIONS: &str = "application/vnd.cyfr.functions.v1+json";
const WIT: &str = "application/vnd.cyfr.wit.v1.tar+gzip";
const README: &str = "application/vnd.cyfr.readme.v1+markdown";
const SOURCE: &str = "application/vnd.cyfr.source.v1.tar+gzip";
/// A signature is a manifest of its own, that names what it is of.
pub(super) const BUNDLE: &str = "application/vnd.dev.sigstore.bundle.v0.3+json";
const EMPTY: &str = "application/vnd.oci.empty.v1+json";
pub(super) const EMPTY_BYTES: &[u8] = b"{}";

pub(super) const MAX_IMAGE_BYTES: usize = 256 * 1024;

const INVALID: Refusal = Refusal::new(
    Class::Corrupt,
    Reason::new("registry_image_invalid"),
    "The registry has something under this name that is no entry.",
);

/// What of these the person of a pull can do something about.
#[cfg(test)]
pub(super) const MET: &[Refusal] = &[INVALID];

/// The repository of an entry: `<namespace>/<kind>/<name>`.
pub(super) fn repository(entry: &EntryRef) -> String {
    format!(
        "{}/{}/{}",
        entry.namespace(),
        entry.kind.letter(),
        entry.name()
    )
}

/// One part of an image, by what it hashes to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Part {
    pub(super) digest: Digest,
    pub(super) size: u64,
}

impl Part {
    fn of(descriptor: &Value) -> Option<Self> {
        let digest = descriptor.get("digest")?.as_text()?;
        Some(Self {
            digest: Digest::parse(digest).ok()?,
            size: descriptor.get("size")?.as_integer()?,
        })
    }

    pub(super) fn to(bytes: &[u8]) -> Self {
        Self {
            digest: Digest::of(bytes),
            size: bytes.len() as u64,
        }
    }

    fn descriptor(self, kind: &str) -> Value {
        object([
            ("mediaType", kind.into()),
            ("digest", self.digest.to_string().as_str().into()),
            ("size", self.size.into()),
        ])
    }
}

/// The media type of what an entry of `kind` is.
const fn content_of(kind: EntryKind) -> &'static str {
    match kind {
        EntryKind::Reagent => REAGENT,
        EntryKind::Tincture => TINCTURE,
        EntryKind::Scroll => SCROLL,
    }
}

/// The parts of an entry's image. A reagent has its functions and its WIT,
/// and nothing else has either.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Image {
    pub(super) config: Part,
    pub(super) content: Part,
    pub(super) reagent: Option<(Part, Part)>,
}

impl Image {
    /// The image of an entry of `kind`, from the bytes of its manifest.
    pub(super) fn read(kind: EntryKind, bytes: &[u8]) -> Result<Self, Refusal> {
        let read = json::read(bytes).map_err(|_| INVALID)?;
        Self::of(kind, &read).map_err(|_| INVALID)
    }

    /// The same, or the name of what is wrong with it.
    fn of(kind: EntryKind, image: &Value) -> Result<Self, &'static str> {
        const MALFORMED: &str = "malformed";
        if image.get("schemaVersion").and_then(Value::as_integer) != Some(2) {
            return Err("schema_version_not_2");
        }
        let is = |value: Option<&Value>, member: &str, named: &str| {
            let said = value.and_then(|value| value.get(member));
            said.and_then(Value::as_text) == Some(named)
        };
        let config = image.get("config");
        let whole = is(Some(image), "artifactType", ARTIFACT) && is(config, "mediaType", CONFIG);
        let layers = image.get("layers").and_then(Value::as_list);
        let layers = layers.ok_or(MALFORMED)?;
        let mut kinds = Vec::new();
        for layer in layers {
            let kind = layer.get("mediaType").and_then(Value::as_text);
            kinds.push((kind.ok_or(MALFORMED)?, Part::of(layer).ok_or(MALFORMED)?));
        }
        let parts = |named: &[&str]| -> Vec<(&str, Part)> {
            let of = kinds.iter().filter(|(kind, _)| named.contains(kind));
            of.copied().collect()
        };
        let content = match parts(&[REAGENT, TINCTURE, SCROLL])[..] {
            [] => return Err("no_content_layer"),
            [content] => content,
            _ => return Err("two_content_layers"),
        };
        let (functions, wit) = (parts(&[FUNCTIONS]), parts(&[WIT]));
        if functions.len() > 1 || wit.len() > 1 {
            return Err("two_reagent_layers");
        }
        let reagent = match (content.0, functions.first(), wit.first()) {
            (REAGENT, Some((_, functions)), Some((_, wit))) => Some((*functions, *wit)),
            (REAGENT, ..) => return Err("reagent_layer_missing"),
            (_, None, None) => None,
            (SCROLL, ..) => return Err("scroll_with_reagent_layer"),
            _ => return Err("tincture_with_reagent_layer"),
        };
        if parts(&[README]).len() > 1 || parts(&[SOURCE]).len() > 1 {
            return Err("two_optional_layers");
        }
        if content.0 != content_of(kind) {
            return Err("kind_not_the_paths");
        }
        let known = [REAGENT, TINCTURE, SCROLL, FUNCTIONS, WIT, README, SOURCE];
        if !whole || kinds.iter().any(|(kind, _)| !known.contains(kind)) {
            return Err(MALFORMED);
        }
        Ok(Self {
            config: config.and_then(Part::of).ok_or(MALFORMED)?,
            content: content.1,
            reagent,
        })
    }

    /// The image manifest of `entry`, described as `description`. The same
    /// parts are the same bytes, so what is signed before it is pushed is
    /// what is pushed.
    pub(super) fn write(&self, entry: &EntryRef, description: &str) -> Result<Vec<u8>, Refusal> {
        let mut layers = vec![self.content.descriptor(content_of(entry.kind))];
        if let Some((functions, wit)) = self.reagent {
            layers.extend([functions.descriptor(FUNCTIONS), wit.descriptor(WIT)]);
        }
        let version = entry.version().unwrap_or_default();
        let named = |name: &str| format!("org.opencontainers.image.{name}");
        let annotations = [
            (named("title"), entry.name()),
            (named("version"), version),
            (named("description"), description),
        ];
        let said = annotations.into_iter().filter(|(_, said)| !said.is_empty());
        let annotations = said.map(|(name, said)| (name, said.into())).collect();
        let image = object([
            ("schemaVersion", 2_u64.into()),
            ("mediaType", IMAGE.into()),
            ("artifactType", ARTIFACT.into()),
            ("config", self.config.descriptor(CONFIG)),
            ("layers", Value::List(layers)),
            ("annotations", Value::Object(annotations)),
        ]);
        let image = jcs::canonical(&image).map_err(|_| INVALID)?;
        Ok(image.into_bytes())
    }
}

/// The manifest that says `bundle` is a signature of `image`.
pub(super) fn signature(bundle: Part, image: Part) -> Result<Vec<u8>, Refusal> {
    let manifest = object([
        ("schemaVersion", 2_u64.into()),
        ("mediaType", IMAGE.into()),
        ("artifactType", BUNDLE.into()),
        ("config", Part::to(EMPTY_BYTES).descriptor(EMPTY)),
        ("layers", Value::List(vec![bundle.descriptor(BUNDLE)])),
        ("subject", image.descriptor(IMAGE)),
    ]);
    let manifest = jcs::canonical(&manifest).map_err(|_| INVALID)?;
    Ok(manifest.into_bytes())
}

/// The manifests an index of an image's referrers lists as signatures, up to
/// `most`. None where it is no such index: what lists nothing is one, and
/// what does not read is none.
pub(super) fn signatures(index: &[u8], most: usize) -> Option<Vec<Part>> {
    let read = json::read(index).ok()?;
    let listed = read.get("manifests")?.as_list()?;
    let is_bundle = |it: &&Value| {
        let kind = it.get("artifactType").and_then(Value::as_text);
        kind.is_some_and(|kind| kind.starts_with("application/vnd.dev.sigstore.bundle"))
    };
    let listed = listed.iter().filter(is_bundle);
    Some(listed.filter_map(Part::of).take(most).collect())
}

/// The bundle a signature's manifest holds, if it is of `image`, and none if
/// it is of another. It fails where the manifest is none that says what it
/// signs and holds one bundle.
pub(super) fn bundle(manifest: &[u8], image: Digest) -> Result<Option<Part>, ()> {
    let manifest = json::read(manifest).map_err(drop)?;
    let of = manifest.get("subject").and_then(Part::of).ok_or(())?;
    let layers = manifest.get("layers").and_then(Value::as_list);
    let [layer] = layers.ok_or(())? else {
        return Err(());
    };
    let bundle = Part::of(layer).ok_or(())?;
    Ok((of.digest == image).then_some(bundle))
}

/// The versions a list of tags names.
pub(super) fn tags(list: &[u8]) -> Vec<String> {
    let read = json::read(list).ok();
    let tags = read.as_ref().and_then(|it| it.get("tags")?.as_list());
    let tags = tags.unwrap_or_default().iter().filter_map(Value::as_text);
    tags.map(str::to_owned).collect()
}

#[cfg(test)]
mod tests {
    use prima::testkit::vectors;

    use super::*;

    fn value(of: &serde_json::Value) -> Value {
        json::read(of.to_string().as_bytes()).unwrap()
    }

    #[test]
    fn a_signatures_manifest_is_the_one_the_registry_takes() {
        let wire = vectors("registry_wire").section("oci");
        let wire = &wire["signature"];
        let bytes = |of: &serde_json::Value| of.as_str().unwrap().as_bytes().to_vec();
        assert_eq!(wire["artifact_type"], BUNDLE);
        assert_eq!(wire["config_media_type"], EMPTY);
        assert_eq!(bytes(&wire["config_bytes"]), EMPTY_BYTES);
        let most = super::super::signature::MAX_BUNDLE_BYTES as u64;
        assert_eq!(wire["bundle_max_bytes"], most);
        let example = &wire["example"];
        let (bundle, release) = (bytes(&example["bundle"]), bytes(&example["release"]));
        let manifest = signature(Part::to(&bundle), Part::to(&release)).unwrap();
        assert_eq!(manifest, bytes(&example["manifest"]));
        assert_eq!(example["digest"], Digest::of(&manifest).to_string());
        // It is read back as the signature of that release, and of no other.
        let of = |image: &[u8]| super::bundle(&manifest, Digest::of(image));
        assert_eq!(of(&release), Ok(Some(Part::to(&bundle))));
        assert_eq!(of(&bundle), Ok(None));
        // What is no such manifest fails, and what is no index is none, which
        // an index of nothing is not.
        for unread in ["", "<html>", "{}", r#"{"subject":{},"layers":[]}"#] {
            assert_eq!(
                super::bundle(unread.as_bytes(), Digest::of(&release)),
                Err(()),
                "{unread}"
            );
        }
        for none in ["", "<html>", "[]", r#"{"manifests":{}}"#] {
            assert_eq!(signatures(none.as_bytes(), 8), None, "{none}");
        }
        assert_eq!(signatures(br#"{"manifests":[]}"#, 8), Some(Vec::new()));
    }

    #[test]
    fn an_entrys_image_is_the_one_the_registry_reads() {
        let wire = vectors("registry_wire").section("oci");
        let content = &wire["content_media_types"];
        for (named, ours) in [
            (&wire["manifest_media_type"], IMAGE),
            (&wire["artifact_type"], ARTIFACT),
            (&wire["config_media_type"], CONFIG),
            (&content["r"], REAGENT),
            (&content["t"], TINCTURE),
            (&content["s"], SCROLL),
            (&wire["functions_media_type"], FUNCTIONS),
            (&wire["wit_media_type"], WIT),
            (&wire["readme_media_type"], README),
            (&wire["source_media_type"], SOURCE),
        ] {
            assert_eq!(named, ours);
        }
        let kind = |case: &serde_json::Value| {
            let path = case["repository"].as_str().unwrap();
            match path.split('/').nth(1) {
                Some("r") => EntryKind::Reagent,
                Some("t") => EntryKind::Tincture,
                Some("s") => EntryKind::Scroll,
                _ => panic!("{path}"),
            }
        };
        for case in wire["manifests"]["valid"].as_array().unwrap() {
            let image = Image::of(kind(case), &value(&case["manifest"])).unwrap();
            let layers = &case["layers"];
            let digest = |part: Option<Part>| {
                part.map_or(serde_json::Value::Null, |it| it.digest.to_string().into())
            };
            assert_eq!(digest(Some(image.content)), layers["content"]);
            assert_eq!(digest(image.reagent.map(|it| it.0)), layers["functions"]);
            assert_eq!(digest(image.reagent.map(|it| it.1)), layers["wit"]);
        }
        for case in wire["manifests"]["invalid"].as_array().unwrap() {
            let refused = Image::of(kind(case), &value(&case["manifest"])).unwrap_err();
            assert_eq!(
                refused,
                case["refusal"].as_str().unwrap(),
                "{}",
                case["why"]
            );
        }
        assert_eq!(content.as_object().unwrap().len(), 3);
        for case in wire["repositories"]["valid"].as_array().unwrap() {
            let part = |name: &str| case[name].as_str().unwrap();
            let named = format!("{}:{}.{}", part("kind"), part("namespace"), part("name"));
            assert_eq!(
                repository(&EntryRef::parse(&named).unwrap()),
                part("repository")
            );
        }
    }

    #[test]
    fn what_is_written_is_read_back_and_is_the_same_each_time() {
        let entry = EntryRef::parse("r:alice.weather:1.0.0").unwrap();
        let image = Image {
            config: Part::to(b"config"),
            content: Part::to(b"wasm"),
            reagent: Some((Part::to(b"functions"), Part::to(b"wit"))),
        };
        let written = image.write(&entry, "Weather").unwrap();
        assert_eq!(Image::read(EntryKind::Reagent, &written), Ok(image.clone()));
        assert_eq!(image.write(&entry, "Weather").unwrap(), written);
        assert_eq!(Image::read(EntryKind::Tincture, &written), Err(INVALID));
        // One of files alone is of the kind it is written for, and no other.
        for (named, kind, other) in [
            (
                "t:alice.weather:1.0.0",
                EntryKind::Tincture,
                EntryKind::Scroll,
            ),
            (
                "s:alice.weather:1.0.0",
                EntryKind::Scroll,
                EntryKind::Tincture,
            ),
        ] {
            let files = Image {
                reagent: None,
                ..image
            };
            let written = files.write(&EntryRef::parse(named).unwrap(), "").unwrap();
            assert_eq!(Image::read(kind, &written), Ok(files));
            assert_eq!(Image::read(other, &written), Err(INVALID));
        }

        let of = Part::to(&written);
        let signed = signature(Part::to(b"bundle"), of).unwrap();
        assert_eq!(bundle(&signed, of.digest), Ok(Some(Part::to(b"bundle"))));
        assert_eq!(bundle(&signed, Digest::of(b"another")), Ok(None));
        // An entry's own image signs nothing.
        assert_eq!(bundle(&written, of.digest), Err(()));
    }
}
