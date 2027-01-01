#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""A release at GitHub while nobody sees it yet, the moment everybody does, and
the names that its images have from then on.

    python3 -I scripts/release/publish.py files VERSION
        Prints what each file of a release is called, a line each.
    python3 -I scripts/release/publish.py pulls IMAGE DIGEST SYSTEM...
        Whether somebody who is signed in nowhere can pull all of an image, for
        each SYSTEM (linux/amd64).
    python3 -I scripts/release/publish.py clear VERSION COMMIT
        Removes each draft of the release, which a run that ended left.
    python3 -I scripts/release/publish.py add VERSION COMMIT FILE...
        Puts files into the draft, each in the place of one of its name.
    python3 -I scripts/release/publish.py publish VERSION COMMIT PROVED
        Makes the draft public, once all of the release is there.
    python3 -I scripts/release/publish.py names VERSION
        Gives the images of a release that is out its version, and those of the
        latest one :latest.

A release is made as a draft, which nobody sees who may not write to the
repository, and `publish` is the one act that shows it: to whoever looks at its
page, to scripts/install.sh, to `cyfr` and to the app alike. So it comes after
all that is the release, and makes nothing of what it looks for:

    files     exactly the ones a release has, each of them whole. checksums.txt
              names the most of them, release.json every image, and both are
              signed for this very tag, as `cyfr` itself asks (apps/codex/
              internal/release), by a run at COMMIT
    proofs    the attestation of that checksums.txt and the provenance of each
              file it names, both by their own verifiers (gh, slsa-verifier): made
              by release.yml, of COMMIT, at this tag
    images    each, by its digest in release.json: its index, and for each system
              its manifest, its configuration and its layers, downloaded as
              somebody who is signed in nowhere
    now       the commit may be released still, and the last release is the one
              its suites were proved against, which PROVED says
              (scripts/ci/release-commit.sh, scripts/ci/proved-against.sh)
    tag       it names COMMIT still

Once it is shown it is looked at once more: what is public is what was checked.
It can be run again whatever became of the run before. A release that is public
already, of the same commit and whole, is what it is for: then it changes
nothing and ends well. Of one that is public and is not that, it says so.

What writes to a release asks first whether the tag names COMMIT still, and ends
if not: then the version is another commit's, and this run is one of before.

The names go by the release that is public and its signed release.json alone, and
by no run, signed at the commit that its tag names: so they come to the same whoever gives them, and however often. :latest
is the highest version's that is out and no pre-release. Nobody waits for one:
`cyfr` pulls by the digests in release.json.

Where a service says "later", or does not answer, it is asked again a few times,
after a short wait, or a minute where GitHub names no time and says it was asked
too often. Where it asks for more than two minutes it is left alone. Before a write is done again it is looked whether it was done.

GH_TOKEN may write to the repository, or for `names` read it. GITHUB_API_URL and
REGISTRY are where a release is made, and RETRY_PAUSE is the first wait in
seconds: they are others in its tests (tests/ci-release-cut-test.py).

Exit 0, 1 when something is not as it has to be, 64 on usage.
"""
import base64, functools, hashlib, http.client, json, os, re, subprocess, sys, tempfile, time
import urllib.error, urllib.parse, urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
API = os.environ.get("GITHUB_API_URL") or "https://api.github.com"
REGISTRY = os.environ.get("REGISTRY") or "ghcr.io/cyfrworks"
# Whose releases they are, and the one workflow that makes them.
SOURCE, WORKFLOW = "cyfrworks/cyfr", ".github/workflows/release.yml"
RELEASES = f"{API}/repos/{SOURCE}/releases"
# The systems `cyfr` itself is for, by the end of its archive's name.
ARCHIVES = ("darwin_arm64.tar.gz", "linux_amd64.tar.gz", "linux_arm64.tar.gz", "windows_amd64.zip", "windows_arm64.zip")
SUMS, MANIFEST, SIGNATURE = "checksums.txt", "release.json", ".sigstore.json"
ATTESTATION, PROVENANCE = "checksums.txt.attestation.json", "multiple.intoto.jsonl"
# A file of the release whose provenance is looked at, as one of all of them.
ONE_OF_THEM = "install.sh"
SLSA_VERIFIER = "github.com/slsa-framework/slsa-verifier/v2/cli/slsa-verifier@v2.7.1"
# The images that are the release's own, as release.json calls each, and for what.
IMAGES = {"cyfr": "cyfr", "cyfr_enterprise": "cyfr-enterprise", "cyfr_locus": "cyfr-locus"}
SYSTEMS = ("linux/amd64", "linux/arm64")
MANIFESTS = ", ".join(f"application/vnd.{kind}+json" for kind in (
    "oci.image.index.v1", "docker.distribution.manifest.list.v2", "oci.image.manifest.v1", "docker.distribution.manifest.v2"))
# How often one thing is asked, the first wait, which doubles, and the longest
# that a service may ask for: after that it is for whoever runs the job again.
TRIES, PAUSE, LONGEST = 5, float(os.environ.get("RETRY_PAUSE") or 5), 120
NO_ANSWER = (OSError, http.client.HTTPException)


class Refused(Exception):
    pass


def later(why, nth=0):
    """After how many seconds to ask again, or None where the answer is no."""
    if not isinstance(why, urllib.error.HTTPError):
        return 0
    after, spent = why.headers.get("Retry-After") or "", why.headers.get("X-RateLimit-Remaining") == "0"
    # One that was asked too often in a short while says so in words alone.
    limited = why.code == 429 or why.code == 403 and (after or spent or b"rate limit" in why.said.lower())
    if after.isdigit() and (limited or why.code >= 500):
        return int(after)
    if limited:
        return max(0, int(why.headers.get("X-RateLimit-Reset") or 0) - time.time()) if spent else 12 * PAUSE * 2 ** nth
    return 0 if why.code >= 500 else None


def patiently(does, done=lambda: False):
    """Does it, and again where the service says "later" or nothing at all. Nobody
    knows then whether a write was done, and `done` looks before it is done again."""
    for nth in range(TRIES):
        try:
            return does()
        except NO_ANSWER as why:
            wait = later(why, nth)
            if wait is None and not nth:
                raise
            if wait is not None and wait > LONGEST:
                raise Refused(f"{why.url} is to be asked no sooner than in {wait:.0f} s ({why}): run this run's failed jobs again then") from why
            ends = wait is None or nth == TRIES - 1
            if not ends:
                print(f"no answer that holds ({why}), so it is asked again", file=sys.stderr)
                time.sleep(max(wait, PAUSE * 2 ** nth))
            if done():
                return None
            if ends:
                raise


def ask(url, method="GET", body=None, reads=lambda answer: answer.read(), **headers):
    """What is answered to one request, by `reads`, and its headers. No header of it is sent
    on to where an answer leads: a file's bytes are at another host, which is to
    be handed no token."""
    request = urllib.request.Request(url, method=method, data=body)
    for name, value in headers.items():
        request.add_unredirected_header(name.replace("_", "-"), value)
    try:
        with urllib.request.urlopen(request, timeout=300) as answer:
            return reads(answer), answer.headers
    except urllib.error.HTTPError as why:
        # It can be read once.
        why.said = why.read()
        raise


def github(url, method="GET", body=None, accept="application/vnd.github+json", kind="application/json", done=lambda: False):
    data = body if isinstance(body, bytes) or body is None else json.dumps(body).encode()
    said = patiently(lambda: ask(url, method, data, Authorization=f"Bearer {os.environ['GH_TOKEN']}", Accept=accept,
                                 Content_Type=kind, X_GitHub_Api_Version="2022-11-28", User_Agent="cyfr-release")[0], done)
    return said if accept == "application/octet-stream" else json.loads(said or "null")


def every(url):
    """Each of a list, to its last page."""
    found, page = [], 1
    while of := github(f"{url}?per_page=100&page={page}"):
        found, page = found + of, page + 1
    return found


def releases(version):
    return [it for it in every(RELEASES) if it["tag_name"] == version]


def the_one(version):
    """The release, draft or not."""
    found = releases(version)
    if len(found) != 1:
        raise Refused(f"there are {len(found)} releases of {version}, and not one")
    return found[0]


def files_in(release):
    """What each file of it is, at GitHub: one whose bytes are others is another."""
    return {it["name"]: {key: it.get(key) for key in ("id", "state", "size", "digest")} for it in every(f"{RELEASES}/{release['id']}/assets")}


def named_by(version):
    """The commit that the tag names now, or None."""
    def asks():
        said = subprocess.run(["git", "ls-remote", "origin", f"refs/tags/{version}", f"refs/tags/{version}^{{}}"], cwd=ROOT, capture_output=True, text=True)
        if said.returncode:
            raise OSError(f"origin's tags could not be read: {said.stderr.strip()}")
        return said.stdout.splitlines()
    # One that is annotated is told twice, and what it names comes last.
    tag = patiently(asks)
    return tag[-1].split()[0] if tag else None


def still_named(version, commit):
    """Refuses where the tag names another commit by now."""
    if (now := named_by(version)) != commit:
        raise Refused(f"the tag {version} names {now or 'nothing'} now, not {commit}: this run is of before, and changes nothing")


@functools.cache
def summed(version):
    """Each file that checksums.txt names. What a release has of the app is
    scripts/release/app.py's to say."""
    app = subprocess.run([sys.executable, "-I", "scripts/release/app.py", "files"], cwd=ROOT, check=True, capture_output=True, text=True,
                         env={**os.environ, "FOR_RELEASE": "true"}).stdout.split()
    return {*(f"cyfr_{version}_{system}" for system in ARCHIVES), "cyfr-scaffold.tar.gz", "cyfr-schema.tar.gz", ONE_OF_THEM, "prism-kernel.js", *app}


def files(version):
    return {*summed(version), SUMS, SUMS + SIGNATURE, MANIFEST, MANIFEST + SIGNATURE, ATTESTATION, PROVENANCE}


def clear(version, commit):
    still_named(version, commit)
    for it in releases(version):
        if not it["draft"]:
            raise Refused(f"{version} is public, and is not made again")
        github(f"{RELEASES}/{it['id']}", "DELETE", done=lambda: it["id"] not in {of["id"] for of in releases(version)})
        print(f"removed the draft {it['id']} of {version}, which a run before this one left")


def add(version, commit, paths):
    still_named(version, commit)
    draft = the_one(version)
    if not draft["draft"]:
        raise Refused(f"{version} is public, and nothing is added to it")
    for path in paths:
        data = path.read_bytes()
        holds = {"state": "uploaded", "size": len(data), "digest": f"sha256:{hashlib.sha256(data).hexdigest()}"}

        def there():
            """Whether it is, all of it. One whose upload was cut off is not, and
            is there by its name as well: it goes."""
            if not (it := files_in(draft).get(path.name)):
                return False
            if {key: it[key] for key in holds} == holds:
                return True
            github(f"{RELEASES}/assets/{it['id']}", "DELETE", done=lambda: path.name not in files_in(draft))
            return False
        if not there():
            where = draft["upload_url"].partition("{")[0] + "?" + urllib.parse.urlencode({"name": path.name})
            github(where, "POST", data, kind="application/octet-stream", done=there)
        print(f"{path.name} is in the draft of {version}")


def weighed(answer):
    """The digest and the size of what is answered, of which nothing is kept."""
    of, size = hashlib.sha256(), 0
    while part := answer.read(1 << 20):
        of.update(part)
        size += len(part)
    return f"sha256:{of.hexdigest()}", size


def pulls(image, digest, systems=SYSTEMS):
    """Refuses an image that somebody who is signed in nowhere cannot pull whole:
    each part of it is downloaded, as `docker pull` does."""
    host, _, path = f"{REGISTRY}/{image}".partition("/")
    at, token = f"{'http' if host.startswith('127.0.0.1:') else 'https'}://{host}/v2/{path}", {}
    shut = Refused(f"{REGISTRY}/{image} cannot be pulled by somebody who is not signed in. Make the package {image} public in its settings "
                   "at GitHub, then run this run's failed jobs again")

    def asks(what, reads):
        for signs_in in (True, False):
            try:
                return ask(f"{at}/{what}", reads=reads, Accept=MANIFESTS, **token)[0]
            except urllib.error.HTTPError as why:
                if why.code == 401 and signs_in:
                    # Whoever is signed in nowhere is given a token too, for a few minutes.
                    given = dict(re.findall(r'(\w+)="([^"]*)"', why.headers.get("WWW-Authenticate", "")))
                    try:
                        said, _ = ask(given["realm"] + "?" + urllib.parse.urlencode({"service": given["service"], "scope": given["scope"]}))
                    except urllib.error.HTTPError as no:
                        raise (shut if later(no) is None else no) from no
                    token["Authorization"] = f"Bearer {json.loads(said)['token']}"
                    continue
                # GitHub's registry says so now and then of what it has.
                if why.code == 404:
                    raise OSError(f"{REGISTRY}/{image} has no {what} for whoever is signed in nowhere") from why
                raise (shut if why.code in (401, 403) and later(why) is None else why) from None

    def manifest(digest):
        said = patiently(lambda: asks(f"manifests/{digest}", lambda answer: answer.read()))
        if f"sha256:{hashlib.sha256(said).hexdigest()}" != digest:
            raise Refused(f"{REGISTRY}/{image}@{digest} is not what its digest says")
        return json.loads(said)

    def part(of):
        digest, size = of

        def whole():
            is_, has = asks(f"blobs/{digest}", weighed)
            if has < size:
                raise OSError(f"{REGISTRY}/{image} gives {has} of {size} bytes of {digest}")
            if (is_, has) != (digest, size):
                raise Refused(f"{REGISTRY}/{image} gives something else for {digest}")
        patiently(whole)
    has = {f"{it['platform']['os']}/{it['platform']['architecture']}": it["digest"] for it in manifest(digest).get("manifests", [])}
    if lacks := [system for system in systems if system not in has]:
        raise Refused(f"{REGISTRY}/{image}@{digest} is not for {', '.join(lacks)}")
    parts = {}
    for system in systems:
        of = manifest(has[system])
        parts |= {it["digest"]: it["size"] for it in (of["config"], *of["layers"])}
    with ThreadPoolExecutor(4) as pool:
        list(pool.map(part, parts.items()))
    print(f"anybody can pull {REGISTRY}/{image}@{digest}: {', '.join(systems)}, {len(parts)} parts, {sum(parts.values()) >> 20} MiB")


def signed(folder, read, name, version, commit):
    """A file of the release that is signed for its tag, as `cyfr` asks, and by a
    run at that commit, which `cyfr` cannot know: a run that had the tag before
    may have signed one as well."""
    file = Path(folder, name)
    file.write_bytes(read(name))
    Path(folder, name + SIGNATURE).write_bytes(read(name + SIGNATURE))
    if subprocess.run(["go", "run", "./internal/release/fetch", "--signed", version, commit, str(file)], cwd=ROOT / "apps/codex").returncode:
        raise Refused(f"{name} is not signed for {version} at {commit}")
    return file


def statement(file):
    """What an envelope says, and that it has a signature at all: a verifier that is
    given none may look for one elsewhere. Sigstore's bundle has the envelope in
    it, and the provenance is such an envelope itself."""
    envelope = json.loads(file.read_bytes())
    envelope = envelope.get("dsseEnvelope", envelope)
    if not envelope.get("signatures") or not all(it.get("sig") for it in envelope["signatures"]):
        raise Refused(f"{file.name} has no signature")
    return json.loads(base64.b64decode(envelope["payload"]))


def subjects(said):
    return {it["name"]: it["digest"]["sha256"] for it in said["subject"]}


def verifies(file, *command):
    """Whether a verifier says yes, which reads GitHub's and Sigstore's keys anew."""
    try:
        if subprocess.run(command, cwd=ROOT / "apps/codex", stdout=subprocess.DEVNULL, timeout=300).returncode == 0:
            return
    except subprocess.TimeoutExpired:
        pass
    raise Refused(f"{file.name} is not a proof of {WORKFLOW}'s in {SOURCE}, by {command[0] if command[0] == 'gh' else 'slsa-verifier'}")


def attested(file, of, version, commit):
    """What an attestation is of, which has to be `of` too: this workflow's, at this
    tag and this commit, on a machine of GitHub's."""
    said = statement(file)
    verifies(file, "gh", "attestation", "verify", str(of), "--bundle", str(file), "--repo", SOURCE,
             "--cert-identity", f"https://github.com/{SOURCE}/{WORKFLOW}@refs/tags/{version}",
             "--source-ref", f"refs/tags/{version}", "--source-digest", commit, "--deny-self-hosted-runners")
    return subjects(said)


def proven(file, of, version, commit):
    """What a provenance is of, which has to be `of` too: SLSA's generator made it
    for this repository and this tag, and it says of which workflow and commit."""
    said = statement(file)
    verifies(file, "go", "run", SLSA_VERIFIER, "verify-artifact", str(of), "--provenance-path", str(file),
             "--source-uri", f"github.com/{SOURCE}", "--source-tag", version)
    its = said["predicate"]["invocation"]["configSource"]
    if its["digest"] != {"sha1": commit} or its["entryPoint"] != WORKFLOW:
        raise Refused(f"{file.name} is of {its['entryPoint']} at {its['digest'].get('sha1')}, not of {WORKFLOW} at {commit}")
    return subjects(said)


def whole(release, version, commit):
    """Refuses a release that lacks anything, or has what none has. What it has."""
    assets = files_in(release)
    if apart := files(version) ^ set(assets):
        raise Refused(f"{', '.join(sorted(apart))}: in the release, or in what one has, and not in both")
    if cut := [name for name, it in assets.items() if it["state"] != "uploaded" or not it["size"]]:
        raise Refused(f"{', '.join(sorted(cut))}: not all of it is there")

    def read(name):
        return github(f"{RELEASES}/assets/{assets[name]['id']}", accept="application/octet-stream")

    def digest(name):
        return (assets[name]["digest"] or f"sha256:{hashlib.sha256(read(name)).hexdigest()}").removeprefix("sha256:")

    with tempfile.TemporaryDirectory() as folder:
        def here(name):
            file = Path(folder, name)
            file.write_bytes(read(name))
            return file
        sums, manifest = (signed(folder, read, name, version, commit) for name in (SUMS, MANIFEST))
        named = {name: of for of, name in (line.split("  ", 1) for line in sums.read_text().splitlines())}
        manifest = json.loads(manifest.read_text())
        if named.keys() != summed(version):
            raise Refused(f"{SUMS} names {sorted(named)}, not what it is to")
        for name, of in named.items():
            if digest(name) != of:
                raise Refused(f"{name} is not the file that {SUMS} names")
        if manifest["version"] != version or manifest["scaffold"] != f"sha256:{named['cyfr-scaffold.tar.gz']}":
            raise Refused(f"{MANIFEST} is not of {version} and its scaffold")
        if attested(here(ATTESTATION), sums, version, commit) != {SUMS: hashlib.sha256(sums.read_bytes()).hexdigest()}:
            raise Refused(f"{ATTESTATION} is not of this {SUMS}")
        if proven(here(PROVENANCE), here(ONE_OF_THEM), version, commit) != named:
            raise Refused(f"{PROVENANCE} is not of the files that {SUMS} names")
    for name, image in IMAGES.items():
        pulls(image, manifest["images"][name])
    print(f"{version} is whole: {len(assets)} files, and {len(IMAGES)} images that anybody can pull")
    return assets


def publish(version, commit, proved):
    still_named(version, commit)
    release = the_one(version)
    checked = whole(release, version, commit)
    if not release["draft"]:
        print(f"{version} is public already, of this commit and whole")
        return
    for asks in (["scripts/ci/release-commit.sh", commit], ["scripts/ci/proved-against.sh", version, proved]):
        if subprocess.run(asks, cwd=ROOT).returncode:
            raise Refused(f"{version} may not be released now, by {asks[0]}")
    still_named(version, commit)
    at = f"{RELEASES}/{release['id']}"
    # GitHub's own mark of the latest is on none: `cyfr` and install.sh go by the versions.
    github(at, "PATCH", {"draft": False, "prerelease": "-" in version, "make_latest": "false"}, done=lambda: not github(at)["draft"])
    shown = the_one(version)
    if shown["draft"]:
        raise Refused(f"{version} is a draft still")
    if shown["id"] != release["id"] or (now := files_in(shown)) != checked:
        others = sorted(name for name in {*checked, *now} if now.get(name) != checked.get(name)) if shown["id"] == release["id"] else ["all of it"]
        raise Refused(f"{version} is public, and is not what was checked: {', '.join(others)}. Somebody else wrote to it. "
                      "Find out who, and make the next version: this one is not mended")
    print(f"{version} is public")


def names(version):
    """The names of a release that is out, and :latest."""
    def given(release, name):
        def read(file):
            return github(f"{RELEASES}/assets/{assets[file]['id']}", accept="application/octet-stream")
        assets = files_in(release)
        if MANIFEST not in assets or MANIFEST + SIGNATURE not in assets:
            raise Refused(f"{release['tag_name']} has no signed {MANIFEST}")
        if not (commit := named_by(release["tag_name"])):
            raise Refused(f"there is no tag {release['tag_name']}")
        with tempfile.TemporaryDirectory() as folder:
            digests = json.loads(signed(folder, read, MANIFEST, release["tag_name"], commit).read_text())["images"]
        for its, image in IMAGES.items():
            def puts():
                if subprocess.run(["scripts/ci/tag-image.sh", f"{REGISTRY}/{image}", name, digests[its]], cwd=ROOT).returncode:
                    raise OSError(f"{REGISTRY}/{image}:{name} could not be given")
            patiently(puts)

    public = {it["tag_name"]: it for it in every(RELEASES) if not it["draft"]}
    if version not in public:
        raise Refused(f"{version} is not out, and an image has no name before its release is")
    given(public[version], version)
    full = [of for of in public if re.fullmatch(r"(0|[1-9]\d*)(\.(0|[1-9]\d*)){2}", of, re.ASCII)]
    if full:
        given(public[latest := max(full, key=lambda of: [int(part) for part in of.split(".")])], "latest")
        print(f":latest is {latest}")


def main(argv):
    match argv:
        case ["files", version]:
            print("\n".join(sorted(files(version))))
        case ["pulls", image, digest, *systems] if systems:
            pulls(image, digest, systems)
        case ["clear", version, commit]:
            clear(version, commit)
        case ["add", version, commit, *paths] if paths:
            add(version, commit, [Path(path) for path in paths])
        case ["publish", version, commit, proved]:
            publish(version, commit, os.path.abspath(proved))
        case ["names", version]:
            names(version)
        case _:
            print(__doc__, file=sys.stderr)
            return 64
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Refused as why:
        sys.exit(f"::error::refused: {why}" if os.environ.get("GITHUB_ACTIONS") else f"refused: {why}")
    except urllib.error.HTTPError as why:
        sys.exit(f"refused: {why.url} answers {why.code}: {why.said[:2000].decode(errors='replace')}")
    except NO_ANSWER as why:
        sys.exit(f"refused: {why}")
