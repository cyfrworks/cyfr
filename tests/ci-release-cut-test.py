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
--failed`), or all of them from the start, or the tag is given to another commit,
whose run releases it, and the first run's failed jobs are run again after that.
After every write of every run the one outside looks: at the releases that are
public, which `cyfr`, the app, install.sh and the release's page go by, and at
what the images' names lead to. There is either nothing of the release or all of
it, at every moment, and no name before the release.

Then each write of a run is answered by a service in trouble, and the run ends well
by itself. And what is not as it has to be is refused. The proofs' own verifiers
are stood in for here: tests/ci-release-proofs-test.py has the real ones.

    python3 -I tests/ci-release-cut-test.py [--every]

It prints each write of a run that nothing cuts off, and what is seen after it.
Of the files that GoReleaser uploads one after another the run is cut off at the
first and at the last, and it is begun from the start only where a write was done:
with --every it is cut off at each, and begun in each way. Needs PyYAML, git and jq. Exit
0, 1 when a case fails, 64 on usage.
"""
import base64, copy, functools, hashlib, importlib.util, json, os, re, shutil, subprocess, sys, tempfile, urllib.error
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "tests/lib"))
from release_standin import TOKEN, Standin  # noqa: E402

VERSION = "0.9.0"
IMAGES = ("cyfr", "cyfr-enterprise", "cyfr-locus")
JOBS = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
NAMES = yaml.safe_load((ROOT / ".github/workflows/names.yml").read_text())["jobs"]["names"]
# What the run does once its images are merged, in the order that it is written in.
MINE = ["version", *list(JOBS)[list(JOBS).index("release"):]]
# The scripts that are run as they are, by a word of each.
REAL = ("scripts/release/publish.py", "scripts/ci/release-commit.sh", "scripts/ci/proved-against.sh",
        "hashes=$(base64", 'cp "$BUNDLE"')
# Those that only make or check a file, which GoReleaser's stand-in has.
MADE = ("declared=$(scripts/release/version.sh)", "scripts/ci/release-note.sh", "scripts/release/app.py", "scripts/release/scaffold.sh",
        "scripts/release/manifest.sh", "ci-release-graph.py --manifest", "scripts/release/schema-archive.py", "cosign sign-blob",
        "scripts/ci/release-prism-kernel.py")
PASSED_OVER = ("actions/checkout", "actions/setup-go", "docker/login-action", "sigstore/cosign-installer")
STANDINS = {
    # gh api, as the scripts ask it: a page after the other, through jq. And gh
    # attestation verify, where a signature is the words of who made it and of what.
    "gh": """#!/usr/bin/env python3
import hashlib, json, os, re, subprocess, sys, urllib.request
args = sys.argv[1:]
if args[:2] == ["attestation", "verify"]:
    given = dict(zip(args[3:-1:2], args[4:-1:2]))
    assert args[-1] == "--deny-self-hosted-runners" and given["--cert-identity"].startswith(f"https://github.com/{given['--repo']}/"), args
    assert given["--cert-identity"].endswith("@" + given["--source-ref"]), args
    said = f"{given['--cert-identity']} {given['--source-digest']} {hashlib.sha256(open(args[2], 'rb').read()).hexdigest()}"
    sys.exit([it["sig"] for it in json.load(open(given["--bundle"]))["dsseEnvelope"]["signatures"]] != [said])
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
    # A signature here is the words of whom it is for and of what. And SLSA's
    # verifier, which is of a repository and a tag alone.
    "go": """#!/usr/bin/env python3
import base64, hashlib, json, pathlib, sys
if "/slsa-verifier@v" in sys.argv[2]:
    assert sys.argv[1] == "run" and sys.argv[3] == "verify-artifact", sys.argv
    given = dict(zip(sys.argv[5::2], sys.argv[6::2]))
    envelope = json.load(open(given["--provenance-path"]))
    of = [it["digest"]["sha256"] for it in json.loads(base64.b64decode(envelope["payload"]))["subject"]]
    held = hashlib.sha256(open(sys.argv[4], "rb").read()).hexdigest() in of
    sys.exit(not held or [it["sig"] for it in envelope["signatures"]] != [f"{given['--source-uri']}@{given['--source-tag']} {hashlib.sha256(envelope['payload'].encode()).hexdigest()}"])
assert sys.argv[1:4] == ["run", "./internal/release/fetch", "--signed"], sys.argv
version, commit, file = *sys.argv[4:6], pathlib.Path(sys.argv[6])
said = f"{version} {commit} {hashlib.sha256(file.read_bytes()).hexdigest()}"
sys.exit(pathlib.Path(f"{file}.sigstore.json").read_text() != said)
"""}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def statement(of, **more):
    return base64.b64encode(json.dumps({"subject": [{"name": name, "digest": {"sha256": digest}} for name, digest in of.items()], **more}).encode()).decode()


def attestation(of, commit, by="cyfrworks/cyfr/.github/workflows/release.yml", signed=True):
    """What GitHub's action makes, by that workflow at the tag."""
    signatures = [{"sig": f"https://github.com/{by}@refs/tags/{VERSION} {commit} {digest}"} for digest in of.values()] if signed else []
    return json.dumps({"dsseEnvelope": {"payload": statement(of), "signatures": signatures}}).encode()


def provenance(of, commit, by="cyfrworks/cyfr", workflow=".github/workflows/release.yml", signed=True):
    """What SLSA's generator makes, for that repository at the tag."""
    payload = statement(of, predicate={"invocation": {"configSource": {"digest": {"sha1": commit}, "entryPoint": workflow}}})
    return json.dumps({"payload": payload, "signatures": [{"sig": f"github.com/{by}@{VERSION} {sha(payload.encode())}"}] if signed else []}).encode()


@functools.cache
def template():
    """The tree that a release is made of, as little of it as its scripts read."""
    folder = Path(tempfile.mkdtemp(prefix=os.environ.get("PROOF_RUN_PREFIX", "") + "cyfr-release-cut."))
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
    (tree / "seed/entries/local/a/one/1.0.0").mkdir(parents=True)
    (tree / "seed/entries/local/a/one/1.0.0/entry.json").write_text("{}\n")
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
        for image in IMAGES:
            self.site.images.update({image: {"names": {}, "manifests": {}, "parts": {}}})
            self.site.images[image]["names"]["latest"] = self.site.push(image, "the release before")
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
        # What the merge handed on goes by its number, for which its name stands here.
        self.done, self.outputs = {}, {"merge": {image: f"merged-{image}" for image in IMAGES}}
        self.digests = {image: self.site.push(image, self.commit) for image in IMAGES}
        self.artifacts = {f"merged-{image}": {"digest": f"{digest}\n".encode()} for image, digest in self.digests.items()}
        self.artifacts["proved-against"] = {"proved-against": b"none\n"}

    def outside(self, site, what):
        """What is seen now by whoever is signed in nowhere."""
        public = [it for it in site.public() if it["tag_name"] == VERSION]
        files = [set(it["name"] for it in release["assets"].values() if it["state"] == "uploaded") for release in public]
        latest = {image for image in IMAGES if site.images[image]["names"]["latest"] == self.digests[image]}
        sight = "nothing" if not public else "all of it" if files == [self.whole] else f"{sum(map(len, files))} files of {len(self.whole)}"
        if sight not in ("nothing", "all of it"):
            self.wrong.append(f"after “{what}” somebody sees {sight}")
        if latest and sight != "all of it":
            self.wrong.append(f"after “{what}” :latest leads to {sorted(latest)} of a release of which somebody sees {sight}")
        named = [image for image in IMAGES if VERSION in site.images[image]["names"]]
        if named and sight != "all of it":
            self.wrong.append(f"after “{what}” {named} have the name of a release of which somebody sees {sight}")
        self.seen.append((what, sight, len(named), len(latest)))

    def sh(self, script, env, temp=None):
        said = subprocess.run(["bash", "-eo", "pipefail", "-c", script], cwd=self.tree, capture_output=True, text=True, env={
            "PATH": f"{template() / 'bin'}:{os.environ['PATH']}", "HOME": str(self.folder), "GITHUB_API_URL": self.site.url, "REGISTRY": self.site.registry,
            "GITHUB_REF_NAME": VERSION, "GITHUB_SHA": getattr(self, "commit", ""), "GITHUB_EVENT_NAME": "push", "RUNNER_TEMP": str(temp or self.folder),
            "GITHUB_OUTPUT": str(self.folder / "output"), "RETRY_PAUSE": "0.01", **env})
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
                                           "images": {image.replace("-", "_"): digest for image, digest in self.digests.items()}}).encode()
        made["checksums.txt"] = "".join(f"{sha(made[name])}  {name}\n" for name in of_all).encode()
        for name in ("checksums.txt", "release.json"):
            made[f"{name}.sigstore.json"] = f"{VERSION} {self.commit} {sha(made[name])}".encode()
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
            known = {"runner.temp": str(temp), "github.token": TOKEN, "secrets.GITHUB_TOKEN": TOKEN, "env.REGISTRY": self.site.registry, "matrix.image": matrix,
                     "github.ref_name": VERSION, "inputs.version": VERSION}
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
            file = provenance({line.split("  ")[1]: line.split("  ")[0] for line in sums.splitlines()}, self.commit)
            self.artifacts["multiple.intoto.jsonl"] = {"multiple.intoto.jsonl": file}
            self.outputs[name] = {"provenance-name": "multiple.intoto.jsonl"}
            return True
        if its.get("uses") == "./.github/workflows/names.yml":
            assert its["with"] == {"version": "${{ github.ref_name }}"}, its["with"]
            its = NAMES
        temp, steps = Path(tempfile.mkdtemp(prefix="runner.", dir=self.folder)), {}
        for step in its["steps"]:
            say = lambda text: self.words(text, temp, steps, matrix)  # noqa: E731
            action = str(step.get("uses", "")).partition("@")[0]
            # The app's packages GoReleaser's stand-in has.
            # And one that speaks where another failed has nothing to say here.
            if action in PASSED_OVER or step.get("with", {}).get("artifact-ids") == "${{ needs.updates.outputs.app }}" or str(step.get("if")).startswith("failure()"):
                continue
            given = {key: say(value) for key, value in step.get("with", {}).items()}
            if "artifact-ids" in given:
                given["name"] = given["artifact-ids"]
            if action == "actions/download-artifact" and given["name"] not in self.artifacts:
                return False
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
                bundle.write_bytes(attestation({of.name: sha(of.read_bytes())}, self.commit))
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
        names = {image: (held["names"].get(VERSION), held["names"]["latest"]) for image, held in self.site.images.items()}
        if names != {image: (digest, digest) for image, digest in self.digests.items()}:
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
            # Another commit has the version now, which nobody has seen yet. The
            # first run's failed jobs are run again before the other one's, and
            # once it is out.
            first = release.commit, release.done, release.outputs, release.artifacts, release.digests
            (release.tree / "another").touch()
            git(release.tree, "add", "another")
            git(release.tree, "commit", "-qm", "two")
            release.tagged()

            def pressed():
                second = release.commit, release.done, release.outputs, release.artifacts, release.digests
                release.commit, release.done, release.outputs, release.artifacts, release.digests = first
                git(release.tree, "checkout", "-q", release.commit)
                before, said = len(release.site.writes), len(release.said)
                ends = release.runs()
                wrote = release.site.writes[before:]
                git(release.tree, "checkout", "-q", "main")
                release.commit, release.done, release.outputs, release.artifacts, release.digests = second
                says = ("this run is of before, and changes nothing", f"{VERSION} is published already and is not made again")
                if ends or wrote or not any(of in it for it in release.said[said:] for of in says):
                    return f"{what}: the run of the commit before ends {'well' if ends else 'badly'}, writes {wrote}:\n" + "\n".join(release.said[said:])
            if why := pressed():
                return why
            release.begins()
            if not release.runs():
                return f"{what}: {how} is not released:\n" + "\n".join(release.said[-3:])
            if b"cyfr" in (held := next(iter(release.site.public()))["assets"]) or not all(
                    it["name"].startswith(("checksums", "release.json", "multiple")) or it["data"].endswith(release.commit.encode()) for it in held.values()):
                return f"{what}: {how} has files of the one before"
            if why := pressed():
                return f"once the other is out, {why}"
        return "; ".join(release.wrong) or release.ended_well()
    finally:
        release.close()


def troubled(kind, begins):
    """A run each of whose writes, from one on, a service in trouble answers."""
    release = Release()
    try:
        release.site.trouble(kind, begins)
        if not release.runs():
            return f"a write that is answered {kind}: the run does not go on by itself:\n" + "\n".join(release.said[-2:])
        if len(had := release.site.troubled[2]) < 9:
            return f"only {had} were answered {kind}"
        return "; ".join(release.wrong) or release.ended_well()
    finally:
        release.close()


def busy():
    """Everything that publish.py reads is refused the first time."""
    release = Release()
    try:
        release.site.busy = set()
        if not release.runs():
            return "a service that is busy ends the run:\n" + "\n".join(release.said[-2:])
        return None if len(release.site.busy) > 20 else f"only {len(release.site.busy)} reads were refused"
    finally:
        release.close()


def old_provenance():
    """The run's provenance is gone after five days: its failed jobs say so, and
    all of them make it anew."""
    release = Release()
    try:
        release.site.cut(next(at for at, (what, *_) in enumerate(uncut()) if "attestation.json" in what), False)
        release.runs()
        release.site.mend()
        del release.artifacts["multiple.intoto.jsonl"]
        if release.runs():
            return "a run whose provenance is gone goes on without it"
        release.begins()
        return None if release.runs() else "a run of all jobs does not make the provenance anew"
    finally:
        release.close()


def named_again():
    """The names of a release that is out, given again when they are not right."""
    release = Release()
    try:
        if not release.runs():
            return "a run that nothing cuts off fails"
        names = {image: release.site.images[image]["names"] for image in IMAGES}
        right = copy.deepcopy(names)

        def gives(version, what):
            code, _ = release.sh(f"python3 -I scripts/release/publish.py names {version}", {"GH_TOKEN": TOKEN})
            return None if code == 0 and names == right else f"{what}: exit {code}, {names}, not {right}:\n{release.said[-1]}"
        writes = len(release.site.writes)
        if why := gives(VERSION, "names that are right"):
            return why
        if len(release.site.writes) != writes:
            return "names that are right are given again"
        names["cyfr"].update({VERSION: release.site.push("cyfr", "another"), "latest": release.site.push("cyfr", "another")})
        del names["cyfr-locus"][VERSION]
        if why := gives(VERSION, "a name that is gone, and two that lead elsewhere"):
            return why
        # A later one that is no pre-release, and one that is: each by its own manifest.
        for number, version in ((501, "0.10.0"), (502, "0.11.0-rc.1")):
            digests = {image: release.site.push(image, version) for image in IMAGES}
            manifest = json.dumps({"images": {image.replace("-", "_"): digest for image, digest in digests.items()}}).encode()
            files = {"release.json": manifest, "release.json.sigstore.json": f"{version} {release.commit} {sha(manifest)}".encode()}
            git(release.tree, "tag", "-am", "it", version)
            git(release.tree, "push", "-q", "origin", version)
            release.site.releases[number] = {"id": number, "tag_name": version, "name": "", "body": "", "draft": False, "prerelease": "-" in version,
                                             "published_at": "2027", "assets": {number * 10 + nth: {"id": number * 10 + nth, "name": name, "state": "uploaded",
                                             "size": len(data), "digest": f"sha256:{sha(data)}", "data": data} for nth, (name, data) in enumerate(files.items())}}
            for image in IMAGES:
                right[image] |= {version: digests[image]} | ({} if "-" in version else {"latest": digests[image]})
            if why := gives(version, f"the names of {version}"):
                return why
        if why := gives(VERSION, "the names of one that a later one came after"):
            return why
        writes = len(release.site.writes)
        its = release.site.releases[501]["assets"]
        right_one = its[5011]["data"]
        for of, says, change in (
                ("0.8.0", "0.8.0 is not out", lambda: None),
                ("0.11.0-rc.1", "0.11.0-rc.1 is not out", lambda: release.site.releases[502].update(draft=True)),
                ("0.10.0", "release.json is not signed for 0.10.0 at ", lambda: its[5011].update(data=right_one.replace(release.commit.encode(), b"0" * 40))),
                ("0.10.0", "release.json is not signed for 0.10.0 at ", lambda: its[5011].update(data=b"another's"))):
            change()
            code, _ = release.sh(f"python3 -I scripts/release/publish.py names {of}", {"GH_TOKEN": TOKEN})
            if code != 1 or says not in release.said[-1] or len(release.site.writes) != writes:
                return f"the names of {of}: exit {code}, not “{says}”:\n{release.said[-1]}"
        return None
    finally:
        release.close()


def changed_as_shown():
    """Somebody else writes to the release between the last look and the showing:
    the run is red, says what is another's, and is so again."""
    release = Release()
    try:
        def other(draft):
            old = asset(draft, "install.sh")
            draft["assets"].pop(old["id"])
            draft["assets"][997] = {**old, "id": 997, "data": b"another's", "size": 9, "digest": f"sha256:{sha(b'another' + b's')}"}
        release.site.before_shown = other
        if release.runs() or "is public, and is not what was checked: install.sh" not in release.said[-1]:
            return f"a release that another wrote to as it was shown: {release.said[-1]}"
        if any(VERSION in held["names"] for held in release.site.images.values()):
            return "its images are named for all that"
        return "it ends well when it is run again" if release.runs() else None
    finally:
        release.close()


def waits():
    """How long publish.py waits for what GitHub says, and when it asks no more."""
    spec = importlib.util.spec_from_file_location("publish", ROOT / "scripts/release/publish.py")
    its = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(its)
    slept, its.time = [], type("Time", (), {"sleep": staticmethod(lambda for_: slept.append(round(for_))), "time": staticmethod(lambda: 1000)})

    def no(code, said=b"", **headers):
        why = urllib.error.HTTPError("https://api", code, "no", {name.replace("_", "-"): value for name, value in headers.items()}, None)
        why.said = said
        return why
    often = b'{"message": "You have exceeded a secondary rate limit. Please wait."}'
    for what, answers, want, ends, looks in (
            ("a secondary limit that names no time", [no(403, often)], [60], "done", 1),
            ("one that stays", [no(403, often)] * 9, [60, 120], "no sooner than in 240 s", 2),
            ("too many requests, and no time", [no(429)], [60], "done", 1),
            ("one that names its time", [no(403, often, Retry_After="90")], [90], "done", 1),
            ("one that names more than a job has", [no(429, Retry_After="3600")] * 9, [], "no sooner than in 3600 s", 0),
            ("a limit that is spent", [no(403, X_RateLimit_Remaining="0", X_RateLimit_Reset="1030")], [30], "done", 1),
            ("what may not be done", [no(403, b'{"message": "Resource not accessible by integration"}')] * 9, [], "HTTP Error 403", 0),
            ("a service that is away", [no(502), OSError("gone")], [5, 10], "done", 2)):
        slept.clear()
        left, looked = list(answers), []

        def does():
            if left:
                raise left.pop(0)
            return "done"
        try:
            ended = its.patiently(does, lambda: bool(looked.append(1)))
        except (its.Refused, OSError) as why:
            ended = str(why)
        if slept != want or ends not in ended or len(looked) != looks:
            return f"{what}: it waits {slept}, not {want}, looks {len(looked)} times, and ends: {ended}"
    return None


def private():
    """Found before anything is signed, with what to press."""
    release = Release()
    try:
        release.site.private.add("cyfr-locus")
        for image, code in (("cyfr", 0), ("cyfr-locus", 1)):
            its, _ = release.sh(f"python3 -I scripts/release/publish.py pulls {image} {release.digests[image]} linux/amd64 linux/arm64", {})
            if its != code:
                return f"{image} can be pulled, by exit {its}: {release.said[-1]}"
        says = "Make the package cyfr-locus public in its settings at GitHub, then run this run's failed jobs again"
        return None if says in release.said[-1] else release.said[-1]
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


def image(release, name="cyfr-locus"):
    """An image as the registry has it: its index, and what has all its parts."""
    held = release.site.images[name]
    return held, json.loads(held["manifests"][release.digests[name]])


def layer(release):
    held, index = image(release)
    return held, json.loads(held["manifests"][index["manifests"][1]["digest"]])["layers"][1]["digest"]


def with_a_layer_withheld(release, _):
    """It is told of, by its size too, and nobody is given it."""
    release.site.withheld.add(layer(release)[1])


def with_another_layer(release, _):
    held, digest = layer(release)
    held["parts"][digest] = b"x" * len(held["parts"][digest])


def without_a_system(release, _):
    held, index = image(release)
    del held["manifests"][index["manifests"][1]["digest"]]


def without_a_layer(release, _):
    held, digest = layer(release)
    del held["parts"][digest]


def of_one_system(release, draft):
    digest = release.site.push("cyfr-locus", "amd64 alone", ("linux/amd64",))
    manifest = json.loads(asset(draft, "release.json")["data"])
    manifest["images"]["cyfr_locus"] = digest
    data = json.dumps(manifest).encode()
    other_bytes("release.json", data)(release, draft)
    other_bytes("release.json.sigstore.json", f"{VERSION} {release.commit} {sha(data)}".encode())(release, draft)


def of_the_run_before(name):
    """Signed for this very tag, when it named another commit."""
    return lambda release, draft: other_bytes(f"{name}.sigstore.json", f"{VERSION} {'0' * 40} {sha(asset(draft, name)['data'])}".encode())(release, draft)


def proof(name, makes):
    """Another in the place of a proof, of the same files."""
    def change(release, draft):
        sums = asset(draft, "checksums.txt")["data"]
        of = {"checksums.txt": sha(sums)} if "attestation" in name else {line.split("  ")[1]: line.split("  ")[0] for line in sums.decode().splitlines()}
        other_bytes(name, makes(of, release.commit))(release, draft)
    return change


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
    *[(f"{name} that a run signed which had the tag before", of_the_run_before(name), f"{name} is not signed for 0.9.0 at ") for name in ("checksums.txt", "release.json")],
    *[(f"an attestation {what}", proof("checksums.txt.attestation.json", makes), f"checksums.txt.attestation.json {says}") for what, makes, says in [
        ("that nobody signed", lambda of, commit: attestation(of, commit, signed=False), "has no signature"),
        ("of another repository's", lambda of, commit: attestation(of, commit, by="another/cyfr/.github/workflows/release.yml"), "is not a proof of"),
        ("of another workflow's", lambda of, commit: attestation(of, commit, by="cyfrworks/cyfr/.github/workflows/full.yml"), "is not a proof of"),
        ("of another commit", lambda of, commit: attestation(of, "0" * 40), "is not a proof of"),
        ("of other checksums", lambda of, commit: attestation({"checksums.txt": "0" * 64}, commit), "is not a proof of"),
        ("of more than the checksums", lambda of, commit: json.dumps({"dsseEnvelope": {**json.loads(attestation(of, commit))["dsseEnvelope"],
                                                                     "payload": statement({**of, "other": "0" * 64})}}).encode(), "is not of this checksums.txt")]],
    *[(f"a provenance {what}", proof("multiple.intoto.jsonl", makes), f"multiple.intoto.jsonl {says}") for what, makes, says in [
        ("that nobody signed", lambda of, commit: provenance(of, commit, signed=False), "has no signature"),
        ("of another repository's", lambda of, commit: provenance(of, commit, by="another/cyfr"), "is not a proof of"),
        ("of another workflow's", lambda of, commit: provenance(of, commit, workflow=".github/workflows/full.yml"), "is of .github/workflows/full.yml"),
        ("of another commit", lambda of, commit: provenance(of, "0" * 40), "is of .github/workflows/release.yml at 000000"),
        ("of one file alone", lambda of, commit: provenance({"install.sh": of["install.sh"]}, commit), "is not of the files that checksums.txt names")]],
    ("an image that nobody can pull", lambda release, _: release.site.private.add("cyfr-locus"), "cannot be pulled by somebody who is not signed in"),
    ("an image whose index alone is there", without_a_system, "has no manifests/sha256:"),
    ("an image without a layer of one system's", without_a_layer, "has no blobs/sha256:"),
    ("an image with a layer that is told of and not handed out", with_a_layer_withheld, "answers 503"),
    ("an image with another layer than its digest says", with_another_layer, "gives something else for sha256:"),
    ("an image for one system alone", of_one_system, "is not for linux/arm64"),
    ("a tag that was moved since", lambda release, _: (git(release.tree, "commit", "--allow-empty", "-qm", "two"), git(
        release.tree, "tag", "-fam", "x", VERSION), git(release.tree, "push", "-qf", "origin", VERSION), git(release.tree, "reset", "-q", "--hard", "HEAD~")),
     "this run is of before, and changes nothing"),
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
        # What publish.py and the names write: GoReleaser's are its own to try again.
        cases += [(troubled, (kind, uploads[-1] + 1)) for kind in ("lost", "502", "429")]
        cases += [(does, ()) for does in (busy, old_provenance, named_again, changed_as_shown, private, waits)]
        cases += [(refused, (state, *case)) for case in REFUSED]
        # One that is public and not whole is no good end.
        cases += [(refused, (state, f"{name}, and it is public", change, says, True)) for name, change, says in REFUSED[:5]]
        with ThreadPoolExecutor(min(8, len(os.sched_getaffinity(0)) * 2)) as pool:
            failed = [why for why in pool.map(lambda case: case[0](*case[1]), cases) if why]
        print("\n".join(f"FAIL {why}" for why in failed))
        cuts, in_trouble, not_shown = (sum(does is of for does, _ in cases) for of in (cut, troubled, refused))
        print(f"{len(seen)} writes of a release, {cuts} runs cut off at one of them and begun again, {in_trouble} whose writes a service in trouble answers, "
              f"{not_shown} releases that are not shown, {len(cases) - cuts - in_trouble - not_shown} more: {len(failed)} failed")
        return bool(failed)
    finally:
        shutil.rmtree(template(), ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
