#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The scripts that make a release, each on files of its own and with a
`docker` that answers from a table.

    python3 -I scripts/release/release_test.py
"""
import base64, hashlib, itertools, json, os, re, shutil, struct, subprocess, sys, tarfile, tempfile, unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
CYFR, ENTERPRISE, LOCUS = ("sha256:" + letter * 64 for letter in "abc")
SCHEMA = "5e" * 32
# What is a release's version, for whoever makes one or reads one.
VERSIONS = json.loads((ROOT / "contracts/vectors/release_manifest.json").read_text())["versions"]


def run(script, *args, **more):
    return subprocess.run([HERE / script, *map(str, args)], capture_output=True, text=True, **more)


class Release(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp(prefix=os.environ.get("PROOF_RUN_PREFIX", "") + "cyfr-release-test."))
        self.addCleanup(shutil.rmtree, self.folder)

    def pack(self, *release, name="scaffold.tar.gz"):
        said = run("scaffold.sh", self.folder / name, *release)
        self.assertEqual(said.returncode, 0, said.stderr)
        return self.folder / name

    def test_version(self):
        """The workspace's version is a release's, by the one rule."""
        def said(text):
            (self.folder / "Cargo.toml").write_text(text)
            return run("version.sh", self.folder / "Cargo.toml")

        self.assertGreater(min(len(VERSIONS["accepted"]), len(VERSIONS["refused"])), 9)
        # A basic string of TOML's has the escapes of JSON's.
        workspace = lambda version: f"[workspace.package]\nversion = {json.dumps(version)}\n"
        for version in VERSIONS["accepted"]:
            with self.subTest(version):
                got = said(workspace(version))
                self.assertEqual((got.returncode, got.stdout), (0, version + "\n"), got.stderr)
        for text in [*map(workspace, VERSIONS["refused"]), '[package]\nversion = "1.2.3"\n', "[workspace]\n", "[workspace.package]\nversion = 1\n"]:
            with self.subTest(text):
                got = said(text)
                self.assertEqual((got.returncode, got.stdout), (1, ""), got.stderr)
        self.assertIn(run("version.sh").stdout.strip(), (ROOT / "Cargo.toml").read_text())

    def test_scaffold_version(self):
        """A scaffold is packed of a release's version, by the same rule."""
        for version in VERSIONS["accepted"]:
            with self.subTest(version), tarfile.open(self.pack(version, CYFR, LOCUS)) as packed:
                self.assertIn(f"ghcr.io/cyfrworks/cyfr:{version}@{CYFR}\n", packed.extractfile("docker-compose.yml").read().decode())
        for version in VERSIONS["refused"]:
            with self.subTest(version):
                self.assertEqual(run("scaffold.sh", self.folder / "refused", version, CYFR, LOCUS).returncode, 64)
                self.assertFalse((self.folder / "refused").exists())

    def test_schema(self):
        table = {
            "cyfr": f"CYFR_SCHEMA={SCHEMA}\nCYFR_RELEASE=1.2.3\n",
            "same": f"CYFR_SCHEMA={SCHEMA}\nCYFR_RELEASE=1.2.3\n",
            "older": f"CYFR_SCHEMA={SCHEMA}\nCYFR_RELEASE=1.2.2\n",
            "other": f"CYFR_SCHEMA={'a0' * 32}\nCYFR_RELEASE=1.2.3\n",
            "twice": f"CYFR_SCHEMA={SCHEMA}\nCYFR_SCHEMA={SCHEMA}\nCYFR_RELEASE=1.2.3\n",
            "silent": "CYFR_RELEASE=1.2.3\n",
        }
        for name, answer in table.items():
            (self.folder / name).write_text(answer)
        docker = self.folder / "docker"
        docker.write_text(f'#!/bin/sh\necho "$*" >>{self.folder}/calls\nfor it in "$@"; do [ -f "{self.folder}/$it" ] && exec cat "{self.folder}/$it"; done\nexit 125\n')
        docker.chmod(0o755)
        env = {**os.environ, "PATH": f"{self.folder}:{os.environ['PATH']}"}
        said = run("schema.sh", "1.2.3", "cyfr", "same", env=env)
        self.assertEqual((said.returncode, said.stdout), (0, SCHEMA + "\n"), said.stderr)
        self.assertEqual((self.folder / "calls").read_text().splitlines()[0], "run --rm --network none --entrypoint /usr/local/bin/cyfrd cyfr admin schema")
        for images in (["older"], ["cyfr", "other"], ["twice"], ["silent"], ["gone"]):
            with self.subTest(images):
                said = run("schema.sh", "1.2.3", *images, env=env)
                self.assertNotEqual(said.returncode, 0)
                self.assertEqual(said.stdout, "")
        self.assertEqual(run("schema.sh", "1.2.3").returncode, 64)

    def test_scaffold(self):
        one = self.pack("1.2.3", CYFR, LOCUS)
        self.assertEqual(one.read_bytes(), self.pack("1.2.3", CYFR, LOCUS, name="again.tar.gz").read_bytes(), "two packings of one tree differ")
        with tarfile.open(one) as packed:
            names = {it.name.removeprefix("./") for it in packed}
            stack = packed.extractfile(next(it for it in packed if it.name.endswith("docker-compose.yml"))).read().decode()
        for name in ("docker-compose.yml", "Caddyfile", ".env.example", "keeper.seccomp.json", "container.seccomp.json", "LICENSE"):
            self.assertIn(name, names)
        images = set(re.findall(r"(?m)^\s*image: (\S+)", stack))
        self.assertLessEqual({f"ghcr.io/cyfrworks/cyfr:1.2.3@{CYFR}", f"ghcr.io/cyfrworks/cyfr-locus:1.2.3@{LOCUS}"}, images)
        for image in images:
            self.assertRegex(image, r"@sha256:[0-9a-f]{64}$")
        self.assertNotIn("CYFR_CRYPTO_KEYRING", stack)
        for release in (["1.2.3"], ["1.2", CYFR, LOCUS], ["1.2.3", "sha256:abc", LOCUS], ["1.2.3", CYFR, LOCUS.upper()]):
            with self.subTest(release):
                self.assertEqual(run("scaffold.sh", self.folder / "refused", *release).returncode, 64)
                self.assertFalse((self.folder / "refused").exists())

    def test_scaffold_of_any_system(self):
        """A person packs one of a checkout on macOS too, whose tar, find and
        realpath are others: the script runs with none of them, names its output
        from where it was started, through a link, and says of each file what it
        says anywhere."""
        tools, there = self.folder / "tools", self.folder / "there"
        for folder in (tools, there / "deep"):
            folder.mkdir(parents=True)
        for name in ("bash", "cp", "dirname", "gzip", "ls", "mktemp", "rm", "wc"):
            (tools / name).symlink_to(shutil.which(name))
        (tools / "python3").symlink_to(sys.executable)
        (self.folder / "link").symlink_to(there / "deep")
        said = run("scaffold.sh", "link/../a pack.tar.gz", cwd=self.folder, env={"PATH": str(tools), "TMPDIR": str(self.folder)})
        self.assertEqual((said.returncode, said.stderr), (0, ""))
        packed = there / "a pack.tar.gz"
        self.assertEqual(said.stdout, f"packed 9 items into {packed.resolve()}\n")
        self.assertEqual(packed.read_bytes(), self.pack().read_bytes())
        with tarfile.open(packed) as items:
            for it in items:
                self.assertEqual((it.uid, it.gid, it.uname, it.gname, it.mtime), (0, 0, "", "", 1767225600), it.name)
                self.assertEqual(it.mode, 0o755 if it.isdir() else 0o644, it.name)
                self.assertEqual(it.pax_headers, {}, it.name)

    def test_manifest(self):
        packed = self.pack("1.2.3", CYFR, LOCUS)
        said = run("manifest.sh", packed, "1.2.3", CYFR, ENTERPRISE, LOCUS, SCHEMA)
        self.assertEqual(said.returncode, 0, said.stderr)
        manifest = json.loads(said.stdout)
        self.assertEqual(list(manifest), ["version", "images", "scaffold", "schema_fingerprint"])
        self.assertEqual(manifest["scaffold"], "sha256:" + hashlib.sha256(packed.read_bytes()).hexdigest())
        self.assertEqual({name: manifest["images"][name] for name in ("cyfr", "cyfr_enterprise", "cyfr_locus")}, {"cyfr": CYFR, "cyfr_enterprise": ENTERPRISE, "cyfr_locus": LOCUS})
        (self.folder / "release.json").write_text(said.stdout)
        # What release.yml holds its own to.
        check = ["python3", "-I", ROOT / "tests/ci-release-graph.py", "--manifest", self.folder / "release.json", "--scaffold", packed, "--version"]
        self.assertEqual(subprocess.run([*check, "1.2.3"], capture_output=True).returncode, 0)
        self.assertNotEqual(subprocess.run([*check, "1.2.4"], capture_output=True).returncode, 0)
        for release in ([CYFR, ENTERPRISE, LOCUS, "short"], ["sha256:abc", ENTERPRISE, LOCUS, SCHEMA], [CYFR, "", LOCUS, SCHEMA]):
            with self.subTest(release):
                said = run("manifest.sh", packed, "1.2.3", *release)
                self.assertEqual((said.returncode, said.stdout), (1, ""))


class App(unittest.TestCase):
    """What a release has of the desktop app, in a tree of its own."""

    NAMES = json.loads((ROOT / "contracts/vectors/app_packages.json").read_text())
    SYSTEMS = [it["system"] for it in NAMES["systems"]]
    TRIAL = b"A trial of the signing of CYFR"

    def setUp(self):
        self.folder = Path(tempfile.mkdtemp(prefix=os.environ.get("PROOF_RUN_PREFIX", "") + "cyfr-release-test."))
        self.addCleanup(shutil.rmtree, self.folder)
        self.tree, self.app_folder = self.folder / "tree", self.folder / "app"
        for folder in ("scripts/release", "apps/prism/package", "contracts/vectors"):
            (self.tree / folder).mkdir(parents=True)
        for file in ("scripts/release/app.py", "scripts/release/version.sh", "contracts/vectors/app_packages.json"):
            shutil.copy(ROOT / file, self.tree / file)
        self.of("1.2.3")
        self.let_in(*self.SYSTEMS)

    def of(self, version):
        (self.tree / "Cargo.toml").write_text(f'[workspace.package]\nversion = "{version}"\n')

    def let_in(self, *systems):
        said = {system: True if system in systems else f"Not {system} yet." for system in self.SYSTEMS}
        (self.tree / "apps/prism/package/released.json").write_text(json.dumps(said))

    def files(self, version, systems=SYSTEMS):
        """What the shared names say that a version has, for some systems."""
        its = [it for it in self.NAMES["systems"] if it["system"] in systems]
        return sorted({name.replace(self.NAMES["version"], version) for it in its for name in (*it["installed"], *it["updates"].values())})

    def pack_app(self, version, systems=SYSTEMS, signature=b""):
        """A folder with a stand-in of each: for Windows no more than the
        header of a program, and its signature."""
        shutil.rmtree(self.app_folder, ignore_errors=True)
        self.app_folder.mkdir()
        for name in self.files(version, systems):
            header = bytearray(512)
            struct.pack_into("<I", header, 0x3C, 64)
            struct.pack_into("<H", header, 64 + 24, 0x20B)
            struct.pack_into("<II", header, 64 + 24 + 112 + 32, len(header) if signature else 0, len(signature))
            (self.app_folder / name).write_bytes(header + signature if name.endswith(".exe") else name.encode())

    def app(self, *args, **env):
        return subprocess.run([sys.executable, "-I", self.tree / "scripts/release/app.py", *map(str, args)], capture_output=True, text=True,
                              env={**{k: v for k, v in os.environ.items() if k not in ("FOR_RELEASE", "UPDATES_KEY")}, **env})

    def own(self):
        """The release's own key, made as its owner makes it."""
        said = self.app("new-key", self.folder / "key")
        self.assertEqual(said.returncode, 0, said.stderr)
        self.assertIn("--env signing", said.stdout)
        self.assertNotIn("PRIVATE KEY", said.stdout)
        return {"FOR_RELEASE": "true", "UPDATES_KEY": (self.folder / "key").read_text()}

    def passes(self, *args, **env):
        said = self.app(*args, **env)
        self.assertEqual(said.returncode, 0, said.stderr)
        return said.stdout

    def refused(self, why, *args, **env):
        said = self.app(*args, **env)
        self.assertEqual((said.returncode, said.stdout), (1, ""), said)
        self.assertRegex(said.stderr, "^refused: .*" + why)

    def made_for(self, **env):
        """What desktop.yml reads: the processors of each kind, each system that
        something is compiled for, and the homes."""
        said = {name: json.loads(of) for name, of in (line.split("=", 1) for line in self.passes("systems", **env).splitlines())}
        self.assertTrue(all(system.startswith(it["kind"] + "-") for it in said["dial"] for system in it["systems"].split()))
        return said["macos"], said["windows"], said["linux"], {system for it in said["dial"] for system in it["systems"].split()}, said["homes"]

    def test_what_is_left_out_is_not_made(self):
        """Nothing is compiled, and no home made, for a system that is not in the
        release: whatever became of that, the others would wait for it."""
        self.own()
        for size in range(1, len(self.SYSTEMS) + 1):
            for let_in in itertools.combinations(self.SYSTEMS, size):
                with self.subTest(let_in):
                    self.let_in(*let_in)
                    *kinds, compiled, homes = self.made_for(FOR_RELEASE="true")
                    self.assertEqual({f"{kind}-{it}" for kind, its in zip(("macos", "windows", "linux"), kinds) for it in its}, set(let_in))
                    self.assertEqual(compiled, set(let_in))
                    self.assertEqual(homes, sorted({"arm64" if it.endswith("arm64") else "amd64" for it in let_in}))

    def test_a_version_is_in_one_order_everywhere(self):
        """The app goes by SemVer and a package by its system's own rule. Of the
        versions that are let in both put any two in the same order; of others
        they do not, and nothing is made."""
        def semver(version):
            number, _, pre = version.partition("-")
            parts = [(0, int(it), "") if it.isdigit() else (1, 0, it) for it in pre.split(".") if it]
            return [int(it) for it in number.split(".")], not pre, parts

        versions = [f"{number}{pre}" for number in ("0.5.0", "0.5.1", "0.10.0", "1.0.0")
                    for pre in ("", *(f"-{kind}.{nth}" for kind in ("alpha", "beta", "rc") for nth in (0, 1, 2, 9, 10, 11, 100)))]
        packed = lambda version: version.replace("-", "~", 1)
        later = {}
        if shutil.which("dpkg"):
            later["dpkg"] = lambda one, other: subprocess.run(["dpkg", "--compare-versions", packed(one), "gt", packed(other)]).returncode == 0
        if shutil.which("rpm"):
            later["rpm"] = lambda one, other: subprocess.run(["rpm", "--eval", f'%{{lua:print(rpm.vercmp("{packed(one)}", "{packed(other)}"))}}'],
                                                             capture_output=True, text=True, check=True).stdout.strip() == "1"
        ordered = sorted(versions, key=semver)
        for name, is_later in later.items():
            for one, other in itertools.pairwise(ordered):
                with self.subTest(name, one=one, other=other):
                    self.assertTrue(is_later(other, one) and not is_later(one, other))
            # As the one that the rule is for is.
            self.assertTrue(is_later("0.5.0-alpha10", "0.5.0-alpha2") and semver("0.5.0-alpha10") < semver("0.5.0-alpha2"), name)
        self.own()
        for version in versions:
            self.of(version)
            self.passes("systems", FOR_RELEASE="true")
        for version in ("0.5.0-alpha10", "0.5.0-alpha", "0.5.0-alpha.1.2", "0.5.0-1", "0.5.0-Alpha.1", "0.5.0-rc.1-1", "0.5.0-x-y-z.--"):
            with self.subTest(version):
                self.of(version)
                self.refused("is not in the same place among the versions", "systems", FOR_RELEASE="true")
                self.refused("is not in the same place among the versions", "systems")

    def test_each_linux_that_is_promised_is_run(self):
        """The oldest of each that a release names is a row that its package is
        installed and opened on."""
        rows = re.search(r"(?m)^        system: \[(.*)\]$", (ROOT / ".github/workflows/desktop.yml").read_text())[1].split(", ")
        named = re.findall(r"(\w+) ([\d.]+) or later", (ROOT / "scripts/release/app.py").read_text().partition("FILES = ")[2].splitlines()[0])
        linux = [f"{name} {of}" for name, of in named if name != "macOS"]
        self.assertEqual(sorted(name for name, _ in named), ["Debian", "Fedora", "Ubuntu", "macOS"])
        for it in linux:
            self.assertIn(it, rows)
            self.assertIn(f"{it} or later", (ROOT / "README.md").read_text())

    def test_how_a_person_checks_one(self):
        """The README's own lines hold the one file that they name to the signed
        list, and the command after them installs that file, whatever else lies
        beside it."""
        readme = (ROOT / "README.md").read_text().partition("### Check it and install it")[2].partition("### Sign in")[0]
        lines = {name: text for name, text in re.findall(r"```(powershell|bash)\n(.*?)```", readme, re.DOTALL)}
        home, tools = self.folder / "home", self.folder / "tools"
        downloads = home / "Downloads"
        downloads.mkdir(parents=True)
        tools.mkdir()
        for name in ("cosign", "sudo"):
            (tools / name).write_text(f'#!/bin/sh\nprintf "%s " "$@" >"{self.folder}/{name}"\n[ {name} = sudo ] || exit "$(cat "{self.folder}/signed")"\necho "Verified OK" >&2\n')
            (tools / name).chmod(0o755)
        run = {"bash": ["bash", "-c"]}
        if shutil.which("pwsh"):
            run["powershell"] = ["pwsh", "-NoProfile", "-Command"]
        for shell, ours, others in (("bash", "CYFR-0.5.0-alpha.1-linux-amd64.deb", ["CYFR-0.4.0-linux-amd64.deb", "CYFR-0.5.0-alpha.1-linux-arm64.deb"]),
                                    ("bash", "CYFR-0.5.0-linux-arm64.rpm", ["CYFR-0.5.0-linux-amd64.rpm"]),
                                    ("powershell", "CYFR-0.5.0-alpha.1-windows-x64.exe", ["CYFR-0.5.0-alpha.1-windows-arm64.exe"])):
            if shell not in run:
                continue
            sums = lambda *names: "".join(f"{hashlib.sha256(name.encode()).hexdigest()}  {name}\n" for name in names)
            release = re.fullmatch(r"CYFR-(.+)-(?:linux|windows)-.+", ours)[1]
            for what, held, signed, listed, good in (
                    ("its own", ours, 0, sums(*others, ours), True), ("changed", "changed", 0, sums(*others, ours), False),
                    ("one that is not in the list, beside some that are", ours, 0, sums(*others), False),
                    ("with the bytes of another", others[0], 0, sums(*others, ours), False),
                    ("in a list that nobody signed", ours, 1, sums(*others, ours), False)):
                with self.subTest(ours, what=what):
                    for file in (*downloads.iterdir(), self.folder / "sudo"):
                        file.unlink(missing_ok=True)
                    for name in others:
                        (downloads / name).write_text(name)
                    (downloads / ours).write_text(held)
                    (downloads / "checksums.txt").write_text(listed)
                    (self.folder / "signed").write_text(str(signed))
                    text = re.sub(r"CYFR-0\.5\.0-[a-z]+-[a-z0-9]+\.[a-z]+", ours, lines[shell])
                    self.assertIn(ours, text)
                    said = subprocess.run([*run[shell], text], cwd=home, capture_output=True, text=True, env={**os.environ, "HOME": str(home), "PATH": f"{tools}:{os.environ['PATH']}"})
                    self.assertIn(f"/release.yml@refs/tags/{release} ", (self.folder / "cosign").read_text())
                    self.assertEqual([line for line in said.stdout.splitlines() if line.endswith(": OK")], [f"{ours}: OK"] if good else [], said)
            if shell == "bash":
                command = re.search(r"`(sudo %s install \"\./.*?)`" % {"deb": "apt", "rpm": "dnf"}[ours[-3:]], readme)[1]
                subprocess.run(["bash", "-c", f"{text}\n{command}"], cwd=home, env={**os.environ, "HOME": str(home), "PATH": f"{tools}:{os.environ['PATH']}"}, capture_output=True)
                self.assertEqual((self.folder / "sudo").read_text().split()[1:], ["install", f"./{ours}"])

    def test_the_tree_s_own_setting(self):
        said = json.loads((ROOT / "apps/prism/package/released.json").read_text())
        self.assertEqual(list(said), self.SYSTEMS)
        self.assertEqual(subprocess.run([sys.executable, "-I", HERE / "app.py", "trusts"], capture_output=True, text=True).returncode, 0)

    def test_the_names(self):
        """Each is of its system and of the version alone, and what is refused
        is none of them."""
        version = self.NAMES["version"]
        self.assertRegex(version, r"^\d+\.\d+\.\d+-")
        for it in self.NAMES["systems"]:
            for name in (*it["installed"], *it["updates"].values()):
                self.assertRegex(name, "^" + re.escape(f"CYFR-{version}-{it['system']}") + r"(\.[a-z]+)+$")
        self.of(version)
        release = {**self.own(), "UPDATES_KEY": ""}
        self.assertEqual(sorted(name for system in self.SYSTEMS for name in self.passes("names", system, **release).split()), self.files(version))
        self.pack_app(version)
        self.passes("packed", self.app_folder, **release)
        for it in self.NAMES["refused"]:
            with self.subTest(it["why"]):
                (self.app_folder / it["name"]).write_text("x")
                self.refused(re.escape(it["name"]), "packed", self.app_folder, **release)
                (self.app_folder / it["name"]).unlink()

    def test_a_release(self):
        own, let_in = self.own(), ["macos-arm64", "windows-x64", "linux-amd64"]
        self.assertEqual((self.folder / "key").stat().st_mode & 0o777, 0o600)
        self.let_in(*let_in)
        self.assertEqual(self.made_for(FOR_RELEASE="true"), (["arm64"], ["x64"], ["amd64"], {"macos-arm64", "windows-x64", "linux-amd64"}, ["amd64", "arm64"]))
        self.pack_app("1.2.3", let_in, b"a signature")
        self.passes("packed", self.app_folder, FOR_RELEASE="true")
        self.passes("sign", self.app_folder, **own)
        self.assertEqual(sorted(it.name for it in self.app_folder.iterdir()), [*self.files("1.2.3", let_in), "latest.json"])
        text = (self.app_folder / "latest.json").read_text()
        latest = json.loads(text)
        self.assertEqual(latest["version"], "1.2.3")
        self.assertEqual({target: it["url"].rpartition("/") for target, it in latest["platforms"].items()}, {
            target: ("https://github.com/cyfrworks/cyfr/releases/download/1.2.3", "/", f"CYFR-1.2.3-{name}") for target, name in {
                "darwin-aarch64": "macos-arm64.app.tar.gz", "windows-x86_64": "windows-x64.exe",
                "linux-x86_64-deb": "linux-amd64.deb", "linux-x86_64-rpm": "linux-amd64.rpm"}.items()})
        # The updater binds a signature to its version by the second field, and
        # the app one to its file by the first.
        self.assertIn("trusted comment: file:CYFR-1.2.3-macos-arm64.app.tar.gz\tversion:1.2.3\n",
                      base64.b64decode(latest["platforms"]["darwin-aarch64"]["signature"]).decode())
        self.passes("held", self.app_folder, FOR_RELEASE="true")
        said = self.passes("note", self.app_folder, FOR_RELEASE="true")
        # Each file has a line, and each says for whom it is.
        self.assertEqual([line for line in said.splitlines() if line.startswith("- ")], [
            "- **Mac, macOS 14 or later, with Apple silicon, not Intel:** `CYFR-1.2.3-macos-arm64.dmg`",
            "- **Windows, on most PCs (Intel or AMD):** `CYFR-1.2.3-windows-x64.exe`",
            "- **Windows, on an Arm processor:** not in this release. Not windows-arm64 yet.",
            "- **Ubuntu 24.04 or later and Debian 13 or later, on most PCs (Intel or AMD):** `CYFR-1.2.3-linux-amd64.deb`",
            "- **Fedora 44 or later, on most PCs (Intel or AMD):** `CYFR-1.2.3-linux-amd64.rpm`",
            "- **Ubuntu 24.04 or later and Debian 13 or later, on an Arm processor:** not in this release. Not linux-arm64 yet.",
            "- **Fedora 44 or later, on an Arm processor:** not in this release. Not linux-arm64 yet.",
        ])
        self.assertTrue(said.endswith("\n\nAnywhere else, open your CYFR in a browser. It needs no app.\n"))
        self.assertIn("\n\nA few computers with Windows 10 need Microsoft Edge WebView2 first.", said)
        (self.app_folder / "CYFR-1.2.3-windows-x64.exe").rename(self.folder / "left out")
        self.assertNotIn("WebView2", self.passes("note", self.app_folder, FOR_RELEASE="true"))
        (self.folder / "left out").rename(self.app_folder / "CYFR-1.2.3-windows-x64.exe")
        oldest = json.loads((ROOT / "apps/prism/shell/tauri.conf.json").read_text())["bundle"]["macOS"]["minimumSystemVersion"]
        self.assertIn(f"macOS {oldest.removesuffix('.0')} or later", said)
        self.assertNotIn("app.tar.gz", said)
        self.assertNotIn("test", said)
        # What anybody could have put in its place.
        update, manifest = self.app_folder / "CYFR-1.2.3-macos-arm64.app.tar.gz", self.app_folder / "latest.json"
        for what, change in {
                "another package": lambda: update.write_text("other"),
                "one of a system that is left out": lambda: (self.app_folder / "CYFR-1.2.3-windows-arm64.exe").write_text("x"),
                "one gone": lambda: update.unlink(),
                "another version": lambda: manifest.write_text(text.replace('"version": "1.2.3"', '"version": "1.2.4"')),
                "nothing said": lambda: manifest.write_text("{}"),
                "no signature": lambda: manifest.write_text(text.replace('"signature": "', '"signature": "A')),
                "another address": lambda: manifest.write_text(text.replace("cyfrworks", "others"))}.items():
            with self.subTest(what):
                kept = self.folder / "kept"
                shutil.copytree(self.app_folder, kept)
                change()
                self.refused("", "held", self.app_folder, FOR_RELEASE="true")
                shutil.rmtree(self.app_folder)
                kept.rename(self.app_folder)

    def test_an_update_is_of_its_version(self):
        """What the key once signed as another version is no update of this one,
        whatever is written over it."""
        own = self.own()
        self.let_in("macos-arm64")
        self.of("1.2.2")
        self.pack_app("1.2.2", ["macos-arm64"])
        self.passes("sign", self.app_folder, **own)
        older = json.loads((self.app_folder / "latest.json").read_text())["platforms"]["darwin-aarch64"]["signature"]
        content = (self.app_folder / "CYFR-1.2.2-macos-arm64.app.tar.gz").read_bytes()
        self.of("1.2.3")
        self.pack_app("1.2.3", ["macos-arm64"])
        (self.app_folder / "CYFR-1.2.3-macos-arm64.app.tar.gz").write_bytes(content)
        self.passes("sign", self.app_folder, **own)
        latest = json.loads((self.app_folder / "latest.json").read_text())
        rewritten = base64.b64encode(base64.b64decode(older).replace(b"1.2.2", b"1.2.3")).decode()
        for signature, why in ((older, "is of 'file:CYFR-1.2.2-macos-arm64.app.tar.gz"), (rewritten, "not the updates' key's")):
            with self.subTest(why):
                latest["platforms"]["darwin-aarch64"]["signature"] = signature
                (self.app_folder / "latest.json").write_text(json.dumps(latest, indent=2) + "\n")
                self.refused(why, "held", self.app_folder, FOR_RELEASE="true")

    def test_a_test_is_no_release(self):
        """Without the release's own key there is none, and what the test key
        signed is not one, in any file's name or by any signature."""
        for args in (["systems"], ["trusts"]):
            self.refused("no key of its own", *args, FOR_RELEASE="true")
        test = self.passes("trusts")
        self.assertEqual(self.made_for(), (["arm64"], ["x64", "arm64"], ["amd64", "arm64"], set(self.SYSTEMS), ["amd64", "arm64"]))
        self.let_in("macos-arm64")
        self.pack_app("1.2.3-test")
        for args in (["packed"], ["sign"], ["held"]):
            self.passes(*args, self.app_folder)
        self.assertEqual(json.loads((self.app_folder / "latest.json").read_text())["version"], "1.2.3-test")
        self.assertIn("It is no release, and never updates itself to one.", self.passes("note", self.app_folder))
        self.let_in(*self.SYSTEMS)
        own = self.own()
        self.assertNotEqual(self.passes("trusts", FOR_RELEASE="true"), test)
        for command in ("packed", "sign", "held"):
            self.refused("1.2.3-test-", command, self.app_folder, **own)
        # Called as a release's are, by the test key all the same.
        signed = json.loads((self.app_folder / "latest.json").read_text())
        self.pack_app("1.2.3")
        self.passes("sign", self.app_folder, **own)
        latest = json.loads((self.app_folder / "latest.json").read_text())
        latest["platforms"]["darwin-aarch64"]["signature"] = signed["platforms"]["darwin-aarch64"]["signature"]
        (self.app_folder / "latest.json").write_text(json.dumps(latest, indent=2) + "\n")
        self.refused("not the updates' key's", "held", self.app_folder, FOR_RELEASE="true")

    def test_the_key(self):
        own = self.own()
        self.pack_app("1.2.3")
        other = subprocess.run(["openssl", "genpkey", "-algorithm", "ed25519"], capture_output=True, text=True, check=True).stdout
        self.refused("not the other half", "sign", self.app_folder, **{**own, "UPDATES_KEY": other})
        self.refused("no Ed25519 key", "sign", self.app_folder, FOR_RELEASE="true")
        self.assertFalse((self.app_folder / "latest.json").exists())
        test = self.passes("trusts")
        (self.tree / "apps/prism/package/updates.pub").write_text(test)
        for args in (["systems"], ["trusts"], ["held", self.app_folder], ["sign", self.app_folder]):
            with self.subTest(args):
                self.refused("test key's|no signature of|latest.json", *args, **own)
        self.refused("neither true nor false", "trusts", FOR_RELEASE="yes")

    def test_a_key_is_made_once(self):
        self.own()
        before = (self.folder / "key").read_text()
        self.refused("a key already", "new-key", self.folder / "key")
        self.refused("a key already", "new-key", self.folder / "another")
        self.assertEqual((self.folder / "key").read_text(), before)
        self.assertFalse((self.folder / "another").exists())

    def test_the_setting(self):
        own = self.own()
        self.let_in()
        self.refused("leaves out every system", "systems", **own)
        setting, whole = self.tree / "apps/prism/package/released.json", {system: True for system in self.SYSTEMS}
        for text in (json.dumps({**whole, "linux-arm64": False}), json.dumps({**whole, "linux-arm64": " "}), json.dumps({**whole, "plan9": True}),
                     json.dumps(dict(list(whole.items())[1:])), json.dumps(whole)[:-1] + ', "linux-arm64": "No."}'):
            with self.subTest(text):
                setting.write_text(text)
                self.refused("released.json", "systems", **own)

    def test_windows_signature(self):
        self.own()
        self.let_in("windows-x64")
        self.pack_app("1.2.3", ["windows-x64"], b"by " + self.TRIAL)
        self.refused("signed by the certificate of the trial", "packed", self.app_folder, FOR_RELEASE="true")
        self.pack_app("1.2.3", ["windows-x64"])
        self.passes("packed", self.app_folder, FOR_RELEASE="true")
        self.assertIn("windows-x64.exe`. It is not signed yet", self.passes("note", self.app_folder, FOR_RELEASE="true"))
        (self.app_folder / "CYFR-1.2.3-windows-x64.exe").write_text("no program")
        self.refused("is no program for Windows", "packed", self.app_folder, FOR_RELEASE="true")


if __name__ == "__main__":
    unittest.main()
