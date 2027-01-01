#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What somebody outside sees of a release whose run is cut off, and run again.

The jobs of release.yml from `release` on, and the one before all that asks
whether the commit may be released, are run here by what that file says: their
order, their steps, and each script of theirs that writes to GitHub or to the
registry, which a stand-in is (tests/lib/release_standin.py). What only makes a
file is stood in for, and a step that this does not know fails it.

The run is cut off at each of its writes, twice: once the write is done and its
answer is lost, and half way. Then its failed jobs are run again (`gh run rerun
--failed`), or all of them from the start. After every write of every run the one
outside looks: at the releases that are public, which `cyfr`, the app,
install.sh and the release's page go by, and at what :latest leads to. There is
either nothing of the release or all of it, at every moment.

    python3 -I tests/ci-release-cut-test.py [--every]

It prints each write of a run that nothing cuts off, and what is seen after it.
Of the files that GoReleaser uploads one after another the run is cut off at the
first and at the last, and it is begun from the start only where a write was done:
with --every it is cut off at each, and begun in each way. Needs PyYAML, git and jq. Exit
0, 1 when a case fails, 64 on usage.
"""
import base64, copy, functools, hashlib, json, os, re, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests/lib"))
from release_standin import TOKEN, Standin  # noqa: E402

VERSION = "0.9.0"
IMAGES = ("cyfr", "cyfr-enterprise", "cyfr-locus")
DIGESTS = {image: "sha256:" + hashlib.sha256(image.encode()).hexdigest() for image in IMAGES}
JOBS = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
# What the run does once its images are merged, in the order that it is written in.
MINE = ["version", *list(JOBS)[list(JOBS).index("release"):]]
# The scripts that are run as they are, by a word of each.
REAL = ("scripts/release/publish.py", "scripts/ci/tag-image.sh", "scripts/ci/release-commit.sh", "scripts/ci/proved-against.sh",
        "hashes=$(base64", 'cp "$BUNDLE"')
# Those that only make or check a file, which GoReleaser's stand-in has.
MADE = ("declared=$(scripts/release/version.sh)", "scripts/ci/release-note.sh", "scripts/release/app.py", "scripts/release/scaffold.sh",
        "scripts/release/manifest.sh", "ci-release-graph.py --manifest", "scripts/release/schema-archive.py", "cosign sign-blob",
        "scripts/ci/release-prism-kernel.py")
PASSED_OVER = ("actions/checkout", "actions/setup-go", "docker/login-action", "sigstore/cosign-installer")
STANDINS = {
    # gh api, as the scripts ask it: a page after the other, through jq.
    "gh": """#!/usr/bin/env python3
import json, os, re, subprocess, sys, urllib.request
args = sys.argv[1:]
assert args.pop(0) == "api", args
pages = "--paginate" in args and not args.remove("--paginate")
path = args.pop(0).replace("{owner}/{repo}", "cyfrworks/cyfr")
assert args[0] in ("-q", "--jq") and len(args) == 2, args
for page in range(1, 100 if pages else 2):
    url = os.environ["GITHUB_API_URL"] + "/" + path + (f"&page={page}" if pages else "")
    of = json.load(urllib.request.urlopen(urllib.request.Request(url, headers={"Authorization": "Bearer " + os.environ["GH_TOKEN"]})))
    if pages and not of:
        break
    subprocess.run(["jq", "-r", args[1]], input=json.dumps(of), text=True, check=True)
""",
    "docker": """#!/usr/bin/env python3
import json, os, sys, urllib.request
args = sys.argv[1:]
if args == ["buildx", "version"]:
    sys.exit(0)
assert args[:2] == ["buildx", "imagetools"], args
def at(ref):
    host, _, rest = ref.partition("/")
    image, _, name = rest.rpartition(":")
    return f"http://{host}/v2/{image}/manifests/{name}"
may = {"Authorization": "Bearer """ + TOKEN + """"}
if args[2:4] == ["create", "--tag"]:
    urllib.request.urlopen(urllib.request.Request(at(args[4]), method="PUT", data=args[5].partition("@")[2].encode(), headers=may))
elif args[2] == "inspect" and args[4:] == ["--format", "{{json .Manifest}}"]:
    print(json.dumps({"digest": urllib.request.urlopen(urllib.request.Request(at(args[3]), headers=may)).headers["Docker-Content-Digest"]}))
else:
    sys.exit(f"docker {args} is not stood in for")
""",
    # A signature here is the words of whom it is for and of what.
    "go": """#!/usr/bin/env python3
import hashlib, pathlib, sys
assert sys.argv[1:4] == ["run", "./internal/release/fetch", "--signed"], sys.argv
version, file = sys.argv[4], pathlib.Path(sys.argv[5])
said = f"{version} {hashlib.sha256(file.read_bytes()).hexdigest()}"
sys.exit(pathlib.Path(f"{file}.sigstore.json").read_text() != said)
"""}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def statement(of):
    return base64.b64encode(json.dumps({"subject": [{"name": name, "digest": {"sha256": digest}} for name, digest in of.items()]}).encode()).decode()


@functools.cache
def template():
    """The tree that a release is made of, as little of it as its scripts read."""
    folder = Path(tempfile.mkdtemp(prefix="cyfr-release-cut."))
    tree = folder / "tree"
    for path in ("scripts/release", "scripts/ci"):
        shutil.copytree(ROOT / path, tree / path)
    for path in ("contracts/vectors/app_packages.json", "apps/prism/package/released.json"):
        (tree / path).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(ROOT / path, tree / path)
    systems = json.loads((tree / "apps/prism/package/released.json").read_text())
    (tree / "apps/prism/package/released.json").write_text(json.dumps({**systems, "macos-arm64": True}))
    (tree / "apps/prism/package/updates.pub").write_text("a key\n")
    (tree / "apps/codex").mkdir()
    (tree / "apps/codex/.gitkeep").touch()
    (tree / "Cargo.toml").write_text(f'[workspace.package]\nversion = "{VERSION}"\n')
    (folder / "bin").mkdir()
    for name, text in STANDINS.items():
        (folder / "bin" / name).write_text(text)
        (folder / "bin" / name).chmod(0o755)
    git(tree, "init", "-q", "-b", "main")
    git(tree, "add", "-A")
    git(tree, "commit", "-qm", "one")
    return folder


def git(tree, *args):
    return subprocess.run(["git", "-c", "user.name=a", "-c", "user.email=a@b", "-c", "commit.gpgsign=false", *args], cwd=tree, check=True,
                          capture_output=True, text=True).stdout.strip()


class Release:
    """One release, its runs and what is seen of them."""

    def __init__(self):
        self.folder = Path(tempfile.mkdtemp(prefix="case.", dir=template()))
        self.tree = self.folder / "tree"
        shutil.copytree(template() / "tree", self.tree, symlinks=True)
        git(self.folder, "clone", "-q", "--bare", "tree", "origin")
        git(self.tree, "remote", "add", "origin", str(self.folder / "origin"))
        self.seen, self.said, self.wrong = [], [], []
        self.site = Standin(self.outside)
        self.site.images = {image: {"latest": "sha256:" + "0" * 64} for image in IMAGES}
        self.tagged()
        self.whole = set(self.sh("python3 -I scripts/release/publish.py files " + VERSION, {})[1].split())
        self.begins()

    def tagged(self):
        """The tag, moved to what is checked out."""
        git(self.tree, "tag", "-f", "-a", "-m", "it\n\nits note", VERSION)
        git(self.tree, "push", "-qf", "origin", "main", VERSION)
        self.commit = git(self.tree, "rev-parse", "HEAD")

    def begins(self):
        """A run from the start: of what came before nothing is done."""
        self.done, self.outputs = {}, {}
        self.artifacts = {f"merged-{image}": {"digest": f"{digest}\n".encode()} for image, digest in DIGESTS.items()}
        self.artifacts["proved-against"] = {"proved-against": b"none\n"}

    def outside(self, site, what):
        """What is seen now by whoever is signed in nowhere."""
        public = [it for it in site.public() if it["tag_name"] == VERSION]
        files = [set(it["name"] for it in release["assets"].values() if it["state"] == "uploaded") for release in public]
        latest = {image for image in IMAGES if site.images[image]["latest"] == DIGESTS[image]}
        sight = "nothing" if not public else "all of it" if files == [self.whole] else f"{sum(map(len, files))} files of {len(self.whole)}"
        if sight not in ("nothing", "all of it"):
            self.wrong.append(f"after “{what}” somebody sees {sight}")
        if latest and sight != "all of it":
            self.wrong.append(f"after “{what}” :latest leads to {sorted(latest)} of a release of which somebody sees {sight}")
        named = [image for image in IMAGES if VERSION in site.images[image]]
        self.seen.append((what, sight, len(named), len(latest)))

    def sh(self, script, env, temp=None):
        said = subprocess.run(["bash", "-eo", "pipefail", "-c", script], cwd=self.tree, capture_output=True, text=True, env={
            "PATH": f"{template() / 'bin'}:{os.environ['PATH']}", "HOME": str(self.folder), "GITHUB_API_URL": self.site.url, "REGISTRY": self.site.registry,
            "GITHUB_REF_NAME": VERSION, "GITHUB_SHA": getattr(self, "commit", ""), "GITHUB_EVENT_NAME": "push", "RUNNER_TEMP": str(temp or self.folder),
            "GITHUB_OUTPUT": str(self.folder / "output"), **env})
        self.said.append(f"$ {script.strip()}\n{said.stdout}{said.stderr}")
        return said.returncode, said.stdout

    def goreleaser(self, temp):
        """What GoReleaser does of a release, by GitHub's own doors: a draft, its
        files one after another, and where its configuration says so, no more
        (tests/ci-release-rehearsal.sh has the real one do it)."""
        import urllib.request
        made = {name: f"{name} of {self.commit}".encode() for name in self.whole - {"checksums.txt.attestation.json", "multiple.intoto.jsonl"}}
        of_all = sorted(name for name in made if not name.startswith(("checksums.txt", "release.json")))
        made["release.json"] = json.dumps({"version": VERSION, "scaffold": "sha256:" + sha(made["cyfr-scaffold.tar.gz"]),
                                           "images": {image.replace("-", "_"): digest for image, digest in DIGESTS.items()}}).encode()
        made["checksums.txt"] = "".join(f"{sha(made[name])}  {name}\n" for name in of_all).encode()
        for name in ("checksums.txt", "release.json"):
            made[f"{name}.sigstore.json"] = f"{VERSION} {sha(made[name])}".encode()
        dist = self.tree / "apps/codex/dist"
        shutil.rmtree(dist, ignore_errors=True)
        dist.mkdir()
        (dist / "checksums.txt").write_bytes(made["checksums.txt"])
        stays = yaml.safe_load((ROOT / "apps/codex/.goreleaser.yml").read_text())["release"].get("draft")

        def asks(method, url, body):
            return json.load(urllib.request.urlopen(urllib.request.Request(url, method=method, data=body, headers={"Authorization": f"token {TOKEN}"})))
        try:
            at = f"{self.site.url}/repos/cyfrworks/cyfr/releases"
            draft = asks("POST", at, json.dumps({"tag_name": VERSION, "name": VERSION, "draft": True}).encode())
            for name, data in sorted(made.items()):
                asks("POST", draft["upload_url"].partition("{")[0] + f"?name={name}", data)
            if not stays:
                asks("PATCH", f"{at}/{draft['id']}", b'{"draft": false}')
        except OSError:
            return 1
        return 0

    def words(self, text, temp, steps, matrix):
        """What stands for each ${{ }} that these jobs have."""
        def means(found):
            word = found[1].strip()
            known = {"runner.temp": str(temp), "github.token": TOKEN, "secrets.GITHUB_TOKEN": TOKEN, "env.REGISTRY": self.site.registry, "matrix.image": matrix}
            if word in known:
                return known[word]
            if of := re.fullmatch(r"steps\.([\w-]+)\.outputs\.([\w-]+)", word):
                return steps[of[1]][of[2]]
            if of := re.fullmatch(r"needs\.([\w-]+)\.outputs\.([\w-]+)", word):
                return self.outputs[of[1]][of[2]]
            raise KeyError(f"{word} is not stood in for")
        return re.sub(r"\$\{\{(.*?)\}\}", means, str(text))

    def job(self, name, matrix):
        """Runs one job, as its steps say. Whether it is green."""
        its = JOBS[name]
        if its.get("uses", "").startswith("slsa-framework/"):
            # It keeps what it signed with the run, and would make a release of
            # its own where it finds none to upload into.
            sums = base64.b64decode(self.words(its["with"]["base64-subjects"], None, {}, None)).decode()
            assert its["with"]["upload-assets"] is False, "SLSA's generator writes to the release"
            file = json.dumps({"payload": statement({line.split("  ")[1]: line.split("  ")[0] for line in sums.splitlines()})})
            self.artifacts["multiple.intoto.jsonl"] = {"multiple.intoto.jsonl": file.encode()}
            self.outputs[name] = {"provenance-name": "multiple.intoto.jsonl"}
            return True
        temp, steps = Path(tempfile.mkdtemp(prefix="runner.", dir=self.folder)), {}
        for step in its["steps"]:
            say = lambda text: self.words(text, temp, steps, matrix)  # noqa: E731
            action = str(step.get("uses", "")).partition("@")[0]
            # The app's packages are asked for by their number, and GoReleaser's
            # stand-in has them.
            if action in PASSED_OVER or "artifact-ids" in step.get("with", {}):
                continue
            given = {key: say(value) for key, value in step.get("with", {}).items()}
            if action == "actions/download-artifact":
                Path(self.tree, given["path"]).mkdir(parents=True, exist_ok=True)
                for file, data in self.artifacts[given["name"]].items():
                    Path(self.tree, given["path"], file).write_bytes(data)
            elif action == "actions/upload-artifact":
                file = Path(self.tree, given["path"])
                self.artifacts[given["name"]] = {file.name: file.read_bytes()}
            elif action == "actions/attest-build-provenance":
                of = Path(given["subject-path"])
                bundle = temp / "attestation.json"
                bundle.write_text(json.dumps({"dsseEnvelope": {"payload": statement({of.name: sha(of.read_bytes())})}}))
                steps[step["id"]] = {"bundle-path": str(bundle)}
            elif action == "goreleaser/goreleaser-action":
                if self.goreleaser(temp):
                    return False
            elif action:
                raise AssertionError(f"{name} uses {action}, which this does not know")
            elif any(word in step["run"] for word in REAL):
                (self.folder / "output").write_text("")
                code, _ = self.sh(step["run"], {key: say(value) for key, value in step.get("env", {}).items()}, temp)
                if code:
                    return False
                steps[step.get("id")] = dict(line.split("=", 1) for line in (self.folder / "output").read_text().splitlines())
            elif not any(word in step["run"] for word in MADE):
                raise AssertionError(f"{name} runs {step['run']!r}, which this does not know")
        self.outputs[name] = {key: self.words(value, temp, steps, matrix) for key, value in its.get("outputs", {}).items() if name != "version"}
        return True

    def runs(self):
        """What is not done yet, as GitHub runs a run's failed jobs again: each
        row of a matrix by itself, and a job once all that it waits for is green."""
        for name in MINE:
            its = JOBS[name]
            needs = [its["needs"]] if isinstance(its.get("needs"), str) else its.get("needs", [])
            for matrix in its.get("strategy", {}).get("matrix", {}).get("image", [None]):
                waits = [done for (of, _), done in self.done.items() if of in needs]
                if not self.done.get((name, matrix)) and all(waits) and {of for of in needs if of in MINE} <= {of for of, _ in self.done}:
                    self.done[name, matrix] = self.job(name, matrix)
        return all(self.done.get((name, matrix)) for name in MINE
                   for matrix in JOBS[name].get("strategy", {}).get("matrix", {}).get("image", [None]))

    def ended_well(self):
        """Why the release is not out, once, whole and named, or None."""
        public = [it for it in self.site.releases.values() if it["tag_name"] == VERSION]
        if [it["draft"] for it in public] != [False]:
            return f"there are {[('a draft' if it['draft'] else 'public') for it in public]} of it"
        names = {image: (held.get(VERSION), held["latest"]) for image, held in self.site.images.items()}
        if names != {image: (digest, digest) for image, digest in DIGESTS.items()}:
            return f"the images are named {names}"
        return None

    def close(self):
        self.site.close()
        shutil.rmtree(self.folder, ignore_errors=True)


def uncut():
    release = Release()
    try:
        if not release.runs() or release.wrong or release.ended_well():
            raise SystemExit("\n".join([*release.said, *release.wrong, str(release.ended_well()), "FAIL: a run that nothing cuts off"]))
        return release.seen
    finally:
        release.close()


def cut(at, half, how):
    """One run, cut off at a write and run again. What went wrong, or None."""
    release = Release()
    try:
        release.site.cut(at, half)
        if release.runs():
            return "the run was not cut off"
        what = release.seen[-1][0]
        release.site.mend()
        out = bool(release.site.public())
        if how == "its failed jobs":
            if not release.runs():
                return f"{what}: its failed jobs, run again, fail:\n" + "\n".join(release.said[-3:])
        elif how == "all of it":
            release.begins()
            if release.runs() != (not out):
                return f"{what}: begun again from the start, it is {'done once more' if out else 'not done'}:\n" + "\n".join(release.said[-3:])
            if out:
                # It is out, and the run that made it goes on by itself.
                return "; ".join(release.wrong) or None
        else:
            # Another commit has the version now, which nobody has seen yet.
            (release.tree / "another").touch()
            git(release.tree, "add", "another")
            git(release.tree, "commit", "-qm", "two")
            release.tagged()
            release.begins()
            if not release.runs():
                return f"{what}: {how} is not released:\n" + "\n".join(release.said[-3:])
            if b"cyfr" in (held := next(iter(release.site.public()))["assets"]) or not all(
                    it["name"].startswith(("checksums", "release.json", "multiple")) or it["data"].endswith(release.commit.encode()) for it in held.values()):
                return f"{what}: {how} has files of the one before"
        return "; ".join(release.wrong) or release.ended_well()
    finally:
        release.close()


def complete():
    """What is there once everything is done but to show the release."""
    release = Release()
    try:
        for job in MINE[:MINE.index("publish")]:
            for matrix in JOBS[job].get("strategy", {}).get("matrix", {}).get("image", [None]):
                if not release.job(job, matrix):
                    raise SystemExit("\n".join([*release.said, f"FAIL: {job}"]))
        return release.site.releases, release.site.images
    finally:
        release.close()


def refused(state, name, change, says, shown=False):
    """`publish`, where something is not as it has to be: what it says, and that
    nobody sees anything new."""
    release = Release()
    try:
        release.site.releases, release.site.images = copy.deepcopy(state)
        draft = next(it for it in release.site.releases.values() if it["tag_name"] == VERSION)
        draft["draft"] = not shown
        change(release, draft)
        before = [it["id"] for it in release.site.public()]
        if release.job("publish", None):
            return f"{name}: it is shown"
        if says not in release.said[-1]:
            return f"{name}: it says {release.said[-1]}"
        if [it["id"] for it in release.site.public()] != before:
            return f"{name}: it is refused, and seen"
        return None
    finally:
        release.close()


def asset(draft, name):
    return next(it for it in draft["assets"].values() if it["name"] == name)


def another_release(release, _):
    release.site.releases[999] = {"id": 999, "tag_name": "0.8.9", "name": "", "body": "", "draft": False, "prerelease": False, "published_at": "2026", "assets": {}}


def without(name):
    return lambda _, draft: draft["assets"].pop(asset(draft, name)["id"])


def other_bytes(name, data=b"other"):
    return lambda _, draft: asset(draft, name).update(data=data, size=len(data), digest=f"sha256:{sha(data)}")


REFUSED = [
    ("a release without its provenance", without("multiple.intoto.jsonl"), "multiple.intoto.jsonl: in the release, or in what one has, and not in both"),
    ("a release without its attestation", without("checksums.txt.attestation.json"), "checksums.txt.attestation.json: in the release, or in what one has"),
    ("a release without an archive", without(f"cyfr_{VERSION}_windows_arm64.zip"), "windows_arm64.zip: in the release, or in what one has"),
    ("a release with a file that none has", lambda _, draft: asset(draft, "install.sh").update(name="other.sh"), "install.sh, other.sh: in the release"),
    ("a file whose upload was cut off", lambda _, draft: asset(draft, "release.json").update(state="starter"), "release.json: not all of it is there"),
    ("a file that the checksums do not name so", other_bytes("install.sh"), "install.sh is not the file that checksums.txt names"),
    ("one whose digest GitHub does not say", lambda _, draft: asset(draft, "install.sh").update(data=b"other", digest=None), "install.sh is not the file that"),
    ("checksums that are signed for another release", other_bytes("checksums.txt.sigstore.json"), "checksums.txt is not signed for 0.9.0"),
    ("a manifest that is signed for another release", other_bytes("release.json.sigstore.json"), "release.json is not signed for 0.9.0"),
    ("an attestation of other checksums", other_bytes("checksums.txt.attestation.json", json.dumps(
        {"dsseEnvelope": {"payload": statement({"checksums.txt": "0" * 64})}}).encode()), "checksums.txt.attestation.json is not of this checksums.txt"),
    ("a provenance of other files", other_bytes("multiple.intoto.jsonl", json.dumps({"payload": statement({"install.sh": "0" * 64})}).encode()),
     "multiple.intoto.jsonl is not of the files that checksums.txt names"),
    ("an image that nobody can pull", lambda release, _: release.site.private.add("cyfr-locus"), "401"),
    ("an image without its name", lambda release, _: release.site.images["cyfr-locus"].pop(VERSION), "404"),
    ("an image whose name leads to another", lambda release, _: release.site.images["cyfr"].update({VERSION: "sha256:" + "1" * 64}), "as release.json has it"),
    ("a tag that was moved since", lambda release, _: (git(release.tree, "commit", "--allow-empty", "-qm", "two"), git(
        release.tree, "tag", "-fam", "x", VERSION), git(release.tree, "push", "-qf", "origin", VERSION), git(release.tree, "reset", "-q", "--hard", "HEAD~")),
     "the tag 0.9.0 does not name"),
    ("another release that came between", another_release, "refused: 0.9.0 may not be released now"),
    ("two drafts of it", lambda release, draft: release.site.releases.update({998: {**draft, "id": 998}}), "there are 2 releases of 0.9.0"),
]


def main(argv):
    if argv not in ([], ["--every"]):
        print(__doc__, file=sys.stderr)
        return 64
    try:
        seen = uncut()
        for nth, (what, sight, named, latest) in enumerate(seen, 1):
            print(f"{nth:3}. {what:58} outside: {sight}; images by the version {named}, by :latest {latest}", flush=True)
        # The draft is made, its files are uploaded, and those of `complete` are the last two.
        uploads = [at for at, (what, *_) in enumerate(seen) if what.endswith(" is uploaded")][:-2]
        alike = set() if argv else set(uploads[1:-1])
        cases = [(cut, (at, half, how)) for at in range(len(seen)) if at not in alike for half in (False, True) for how in ("its failed jobs", "all of it", "another commit")
                 # Another commit has the version only where the first one's was never out.
                 if (how != "another commit" or seen[at][1] == "nothing") and (argv or how == "its failed jobs" or not half)]
        state = complete()
        cases += [(refused, (state, *case)) for case in REFUSED]
        # One that is public and not whole is no good end.
        cases += [(refused, (state, f"{name}, and it is public", change, says, True)) for name, change, says in REFUSED[:5]]
        with ThreadPoolExecutor(min(8, len(os.sched_getaffinity(0)) * 2)) as pool:
            failed = [why for why in pool.map(lambda case: case[0](*case[1]), cases) if why]
        print("\n".join(f"FAIL {why}" for why in failed))
        cuts = sum(does is cut for does, _ in cases)
        print(f"{len(seen)} writes of a release, {cuts} runs cut off at one of them and begun again, {len(cases) - cuts} releases that are not shown: {len(failed)} failed")
        return bool(failed)
    finally:
        shutil.rmtree(template(), ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
