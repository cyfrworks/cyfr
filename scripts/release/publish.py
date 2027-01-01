#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""A release at GitHub while nobody sees it yet, and the moment everybody does.

    python3 -I scripts/release/publish.py files VERSION
        Prints what each file of a release is called, a line each.
    python3 -I scripts/release/publish.py clear VERSION
        Removes each draft of the release, which a run that ended left.
    python3 -I scripts/release/publish.py add VERSION FILE...
        Puts files into the draft, each in the place of one of its name.
    python3 -I scripts/release/publish.py publish VERSION COMMIT PROVED
        Makes the draft public, once all of the release is there.

A release is made as a draft, which nobody sees who may not write to the
repository, and `publish` is the one act that shows it: to whoever looks at its
page, to scripts/install.sh, to `cyfr` and to the app alike. So it is the last
there is, and it makes nothing of what it looks for:

    files     exactly the ones a release has, each of them whole. checksums.txt
              names the most of them, release.json every image, and both are
              signed for this very tag, as `cyfr` itself asks (apps/codex/
              internal/release). The attestation is of that checksums.txt, and
              the provenance of each file that it names
    images    each of this release's has the version's name at the registry, by
              the digest in release.json, for whoever pulls it signed in nowhere
    tag       it names COMMIT still
    now       the commit may be released still, and the last release is the one
              its suites were proved against, which PROVED says
              (scripts/ci/release-commit.sh, scripts/ci/proved-against.sh)

It can be run again whatever became of the run before. A release that is public
already, of the same commit and whole, is what it is for: then it changes
nothing and ends well. Of one that is public and is not that, it says so.

GH_TOKEN may write to the repository. GITHUB_API_URL and REGISTRY are where a
release is made, and are others in its test (tests/ci-release-cut-test.py).

Exit 0, 1 when something is not as it has to be, 64 on usage.
"""
import base64, hashlib, json, os, re, subprocess, sys, tempfile
import urllib.error, urllib.parse, urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
API = os.environ.get("GITHUB_API_URL") or "https://api.github.com"
REGISTRY = os.environ.get("REGISTRY") or "ghcr.io/cyfrworks"
RELEASES = f"{API}/repos/cyfrworks/cyfr/releases"
# The systems `cyfr` itself is for, by the end of its archive's name.
ARCHIVES = ("darwin_arm64.tar.gz", "linux_amd64.tar.gz", "linux_arm64.tar.gz", "windows_amd64.zip", "windows_arm64.zip")
SUMS, MANIFEST, SIGNATURE = "checksums.txt", "release.json", ".sigstore.json"
ATTESTATION, PROVENANCE = "checksums.txt.attestation.json", "multiple.intoto.jsonl"
# The images that are the release's own, as release.json calls each.
IMAGES = {"cyfr": "cyfr", "cyfr_enterprise": "cyfr-enterprise", "cyfr_locus": "cyfr-locus"}
INDEX = "application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json"


class Refused(Exception):
    pass


def ask(url, method="GET", body=None, **headers):
    """What is answered to one request, and its headers. No header of it is sent
    on to where an answer leads: a file's bytes are at another host, which is to
    be handed no token."""
    request = urllib.request.Request(url, method=method, data=body)
    for name, value in headers.items():
        request.add_unredirected_header(name.replace("_", "-"), value)
    with urllib.request.urlopen(request, timeout=300) as answer:
        return answer.read(), answer.headers


def github(url, method="GET", body=None, accept="application/vnd.github+json", kind="application/json"):
    data = body if isinstance(body, bytes) or body is None else json.dumps(body).encode()
    said, _ = ask(url, method, data, Authorization=f"Bearer {os.environ['GH_TOKEN']}", Accept=accept,
                  Content_Type=kind, X_GitHub_Api_Version="2022-11-28", User_Agent="cyfr-release")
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


def summed(version):
    """Each file that checksums.txt names. What a release has of the app is
    scripts/release/app.py's to say."""
    app = subprocess.run([sys.executable, "-I", "scripts/release/app.py", "files"], cwd=ROOT, check=True, capture_output=True, text=True,
                         env={**os.environ, "FOR_RELEASE": "true"}).stdout.split()
    return {*(f"cyfr_{version}_{system}" for system in ARCHIVES), "cyfr-scaffold.tar.gz", "cyfr-schema.tar.gz", "install.sh", "prism-kernel.js", *app}


def files(version):
    return {*summed(version), SUMS, SUMS + SIGNATURE, MANIFEST, MANIFEST + SIGNATURE, ATTESTATION, PROVENANCE}


def clear(version):
    for it in releases(version):
        if not it["draft"]:
            raise Refused(f"{version} is public, and is not made again")
        github(f"{RELEASES}/{it['id']}", "DELETE")
        print(f"removed the draft {it['id']} of {version}, which a run before this one left")


def add(version, paths):
    draft = the_one(version)
    if not draft["draft"]:
        raise Refused(f"{version} is public, and nothing is added to it")
    for path in paths:
        # One whose upload was cut off is there by its name as well.
        for it in every(f"{RELEASES}/{draft['id']}/assets"):
            if it["name"] == path.name:
                github(f"{RELEASES}/assets/{it['id']}", "DELETE")
        where = draft["upload_url"].partition("{")[0] + "?" + urllib.parse.urlencode({"name": path.name})
        github(where, "POST", path.read_bytes(), kind="application/octet-stream")
        print(f"{path.name} is in the draft of {version}")


def subjects(document):
    """What a statement is of, by each file's name: a bundle of Sigstore's has it
    in an envelope, and the provenance is such an envelope itself."""
    envelope = json.loads(document)
    statement = json.loads(base64.b64decode(envelope.get("dsseEnvelope", envelope)["payload"]))
    return {it["name"]: it["digest"]["sha256"] for it in statement["subject"]}


def anonymous(image, name):
    """The digest of what `name` leads to, as anybody is told who pulls it."""
    host, _, path = f"{REGISTRY}/{image}".partition("/")
    url = f"{'http' if host.startswith('127.0.0.1:') else 'https'}://{host}/v2/{path}/manifests/{name}"
    try:
        _, said = ask(url, "HEAD", Accept=INDEX)
    except urllib.error.HTTPError as why:
        # A registry has whoever is signed in nowhere ask for a token first.
        if why.code != 401:
            raise
        asks = dict(re.findall(r'(\w+)="([^"]*)"', why.headers.get("WWW-Authenticate", "")))
        token, _ = ask(asks["realm"] + "?" + urllib.parse.urlencode({"service": asks["service"], "scope": asks["scope"]}))
        _, said = ask(url, "HEAD", Accept=INDEX, Authorization=f"Bearer {json.loads(token)['token']}")
    return said.get("Docker-Content-Digest")


def whole(release, version, commit):
    """Refuses a release that lacks anything, or has what none has."""
    assets = {it["name"]: it for it in every(f"{RELEASES}/{release['id']}/assets")}
    if apart := files(version) ^ set(assets):
        raise Refused(f"{', '.join(sorted(apart))}: in the release, or in what one has, and not in both")
    if cut := [name for name, it in assets.items() if it["state"] != "uploaded" or not it["size"]]:
        raise Refused(f"{', '.join(sorted(cut))}: not all of it is there")

    def read(name):
        return github(f"{RELEASES}/assets/{assets[name]['id']}", accept="application/octet-stream")

    def digest(name):
        return (assets[name].get("digest") or f"sha256:{hashlib.sha256(read(name)).hexdigest()}").removeprefix("sha256:")

    with tempfile.TemporaryDirectory() as folder:
        for name in (SUMS, MANIFEST):
            Path(folder, name).write_bytes(read(name))
            Path(folder, name + SIGNATURE).write_bytes(read(name + SIGNATURE))
            said = subprocess.run(["go", "run", "./internal/release/fetch", "--signed", version, str(Path(folder, name))], cwd=ROOT / "apps/codex")
            if said.returncode:
                raise Refused(f"{name} is not signed for {version}")
        sums = Path(folder, SUMS).read_bytes()
        manifest = json.loads(Path(folder, MANIFEST).read_text())
    named = {name: of for of, name in (line.split("  ", 1) for line in sums.decode().splitlines())}
    if named.keys() != summed(version):
        raise Refused(f"{SUMS} names {sorted(named)}, not what it is to")
    for name, of in named.items():
        if digest(name) != of:
            raise Refused(f"{name} is not the file that {SUMS} names")
    if manifest["version"] != version or manifest["scaffold"] != f"sha256:{named['cyfr-scaffold.tar.gz']}":
        raise Refused(f"{MANIFEST} is not of {version} and its scaffold")
    if subjects(read(ATTESTATION)) != {SUMS: hashlib.sha256(sums).hexdigest()}:
        raise Refused(f"{ATTESTATION} is not of this {SUMS}")
    if subjects(read(PROVENANCE)) != named:
        raise Refused(f"{PROVENANCE} is not of the files that {SUMS} names")
    for name, image in IMAGES.items():
        if (is_ := anonymous(image, version)) != manifest["images"][name]:
            raise Refused(f"{REGISTRY}/{image}:{version} is {is_}, not {manifest['images'][name]}, as {MANIFEST} has it")
    tag = subprocess.run(["git", "ls-remote", "origin", f"refs/tags/{version}", f"refs/tags/{version}^{{}}"], cwd=ROOT, check=True, capture_output=True, text=True).stdout
    # One that is annotated is told twice, and what it names comes last.
    if not tag or tag.splitlines()[-1].split()[0] != commit:
        raise Refused(f"the tag {version} does not name {commit}")
    print(f"{version} is whole: {len(assets)} files, and {len(IMAGES)} images that anybody can pull")


def publish(version, commit, proved):
    release = the_one(version)
    whole(release, version, commit)
    if not release["draft"]:
        print(f"{version} is public already, of this commit and whole")
        return
    for asks in (["scripts/ci/release-commit.sh", commit], ["scripts/ci/proved-against.sh", version, proved]):
        if subprocess.run(asks, cwd=ROOT).returncode:
            raise Refused(f"{version} may not be released now, by {asks[0]}")
    try:
        # GitHub's own mark of the latest is on none: `cyfr` and install.sh go by the versions.
        github(f"{RELEASES}/{release['id']}", "PATCH", {"draft": False, "prerelease": "-" in version, "make_latest": "false"})
    except OSError as why:
        print(f"GitHub's answer did not come ({why}), so it is asked how the release stands", file=sys.stderr)
    if github(f"{RELEASES}/{release['id']}")["draft"]:
        raise Refused(f"{version} is a draft still")
    print(f"{version} is public")


def main(argv):
    match argv:
        case ["files", version]:
            print("\n".join(sorted(files(version))))
        case ["clear", version]:
            clear(version)
        case ["add", version, *paths] if paths:
            add(version, [Path(path) for path in paths])
        case ["publish", version, commit, proved]:
            publish(version, commit, os.path.abspath(proved))
        case _:
            print(__doc__, file=sys.stderr)
            return 64
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Refused as why:
        sys.exit(f"refused: {why}")
    except urllib.error.HTTPError as why:
        sys.exit(f"refused: {why.url} answers {why.code}: {why.read(2000).decode(errors='replace')}")
    except OSError as why:
        sys.exit(f"refused: {why}")
