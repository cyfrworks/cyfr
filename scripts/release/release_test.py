#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The scripts that make a release, each on files of its own and with a
`docker` that answers from a table.

    python3 -I scripts/release/release_test.py
"""
import base64, hashlib, json, os, re, shutil, struct, subprocess, sys, tarfile, tempfile, unittest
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

    SYSTEMS = ["macos-arm64", "windows-x64", "windows-arm64", "linux-amd64", "linux-arm64"]
    TRIAL = b"A trial of the signing of CYFR"

    def setUp(self):
        self.folder = Path(tempfile.mkdtemp(prefix=os.environ.get("PROOF_RUN_PREFIX", "") + "cyfr-release-test."))
        self.addCleanup(shutil.rmtree, self.folder)
        self.tree = self.folder / "tree"
        (self.tree / "scripts/release").mkdir(parents=True)
        (self.tree / "apps/prism/package").mkdir(parents=True)
        for script in ("app.py", "version.sh"):
            shutil.copy(HERE / script, self.tree / "scripts/release")
        (self.tree / "contracts/vectors").mkdir(parents=True)
        shutil.copy(ROOT / "contracts/vectors/app_packages.json", self.tree / "contracts/vectors")
        (self.tree / "Cargo.toml").write_text('[workspace.package]\nversion = "1.2.3"\n')
        self.let_in(*self.SYSTEMS)
        self.packages, self.out = self.folder / "packages", self.folder / "out"
        for system in self.SYSTEMS:
            (self.packages / f"cyfr-{system}").mkdir(parents=True)
        for path in ("macos-arm64/CYFR.dmg", "macos-arm64/CYFR.app.tar.gz", *(f"linux-{arch}/{name}" for arch in ("amd64", "arm64") for name in ("a.deb", "a.rpm"))):
            (self.packages / f"cyfr-{path}").write_text(path)
        for arch in ("x64", "arm64"):
            self.program(arch, b"")

    def let_in(self, *systems):
        said = {system: True if system in systems else f"Not {system} yet." for system in self.SYSTEMS}
        (self.tree / "apps/prism/package/released.json").write_text(json.dumps(said))

    def program(self, arch, signature):
        """An installer that is no more than its header, and its signature."""
        header = bytearray(512)
        struct.pack_into("<I", header, 0x3C, 64)
        struct.pack_into("<H", header, 64 + 24, 0x20B)
        struct.pack_into("<II", header, 64 + 24 + 112 + 32, len(header) if signature else 0, len(signature))
        (self.packages / f"cyfr-windows-{arch}/setup.exe").write_bytes(header + signature)

    def app(self, *args, **env):
        return subprocess.run([sys.executable, "-I", self.tree / "scripts/release/app.py", *map(str, args)], capture_output=True, text=True,
                              env={**{k: v for k, v in os.environ.items() if k not in ("FOR_RELEASE", "UPDATES_KEY")}, **env})

    def own(self):
        """The release's own key, made as its owner makes it."""
        said = self.app("new-key", self.folder / "key")
        self.assertEqual(said.returncode, 0, said.stderr)
        return {"FOR_RELEASE": "true", "UPDATES_KEY": (self.folder / "key").read_text()}

    def refused(self, why, *args, **env):
        said = self.app(*args, **env)
        self.assertEqual((said.returncode, said.stdout), (1, ""), said)
        self.assertRegex(said.stderr, why)

    def test_the_tree_s_own_setting(self):
        said = json.loads((ROOT / "apps/prism/package/released.json").read_text())
        self.assertEqual(list(said), self.SYSTEMS)
        said = subprocess.run([sys.executable, "-I", HERE / "app.py", "trusts"], capture_output=True, text=True)
        self.assertEqual(said.returncode, 0, said.stderr)
        # What the build says, that has no OpenSSL to ask, is the test key's.
        self.assertEqual(self.app("set-out", self.packages, self.out).returncode, 0)
        self.assertEqual(self.app("trusts").stdout, said.stdout)

    def test_the_names(self):
        """Every system that is let in or left out has its names, and each is
        of that system and of the version alone."""
        names = json.loads((ROOT / "contracts/vectors/app_packages.json").read_text())
        self.assertEqual([it["system"] for it in names["systems"]], self.SYSTEMS)
        self.assertRegex(names["version"], r"^\d+\.\d+\.\d+-")
        for it in names["systems"]:
            for name in (*it["installed"], *it["updates"].values()):
                self.assertRegex(name, "^" + re.escape(f"CYFR-{names['version']}-{it['system']}") + r"(\.[a-z]+)+$")
        (self.tree / "Cargo.toml").write_text(f'[workspace.package]\nversion = "{names["version"]}"\n')
        self.assertEqual(self.app("set-out", self.packages, self.out).returncode, 0)
        self.assertEqual({it.name for it in self.out.iterdir()}, {"latest.json", *(name for it in names["systems"] for name in (*it["installed"], *it["updates"].values()))})
        self.assertEqual(self.app("held", self.out).returncode, 0)
        for it in names["refused"]:
            with self.subTest(it["why"]):
                (self.out / it["name"]).write_text("x")
                self.refused(re.escape(it["name"]), "held", self.out)
                (self.out / it["name"]).unlink()

    def test_a_release(self):
        own = self.own()
        self.assertEqual((self.folder / "key").stat().st_mode & 0o777, 0o600)
        self.let_in("macos-arm64", "windows-x64", "linux-amd64")
        self.program("x64", b"a signature")
        self.assertEqual(self.app("released", **own).stdout.split(), ["macos-arm64", "windows-x64", "linux-amd64"])
        said = self.app("set-out", self.packages, self.out, **own)
        self.assertEqual(said.returncode, 0, said.stderr)
        names = ["CYFR-1.2.3-linux-amd64.deb", "CYFR-1.2.3-linux-amd64.rpm", "CYFR-1.2.3-macos-arm64.app.tar.gz", "CYFR-1.2.3-macos-arm64.dmg", "CYFR-1.2.3-windows-x64.exe", "latest.json"]
        self.assertEqual(sorted(it.name for it in self.out.iterdir()), names)
        self.assertEqual((self.out / names[2]).read_text(), "macos-arm64/CYFR.app.tar.gz")
        latest = json.loads((self.out / "latest.json").read_text())
        self.assertEqual(latest["version"], "1.2.3")
        self.assertEqual({target: it["url"] for target, it in latest["platforms"].items()}, {
            "darwin-aarch64": f"https://github.com/cyfrworks/cyfr/releases/download/1.2.3/{names[2]}",
            "windows-x86_64": f"https://github.com/cyfrworks/cyfr/releases/download/1.2.3/{names[4]}",
            "linux-x86_64-deb": f"https://github.com/cyfrworks/cyfr/releases/download/1.2.3/{names[0]}",
            "linux-x86_64-rpm": f"https://github.com/cyfrworks/cyfr/releases/download/1.2.3/{names[1]}"})
        # The updater binds a signature to its version by this field.
        self.assertIn(f"trusted comment: file:{names[2]}\tversion:1.2.3\n", base64.b64decode(latest["platforms"]["darwin-aarch64"]["signature"]).decode())
        self.assertEqual(self.app("held", self.out, FOR_RELEASE="true").returncode, 0)
        said = self.app("note", self.out).stdout
        self.assertIn(f"- **Windows, on x64:** `{names[4]}`\n", said)
        self.assertIn(f"`{names[0]}` or `{names[1]}`", said)
        self.assertIn("- **Windows, on Arm:** not in this release. Not windows-arm64 yet.\n", said)
        self.assertNotIn("app.tar.gz", said)
        # What anybody could have put in its place.
        for what, change in {
                "another package": lambda: (self.out / names[2]).write_text("other"),
                "one of another system": lambda: (self.out / "CYFR-1.2.3-windows-arm64.exe").write_text("x"),
                "one gone": lambda: (self.out / names[0]).unlink(),
                "another version": lambda: (self.out / "latest.json").write_text(json.dumps({**latest, "version": "1.2.4"}, indent=2) + "\n"),
                "nothing": lambda: (self.out / "latest.json").write_text("{}"),
                "no signature": lambda: (self.out / "latest.json").write_text((self.out / "latest.json").read_text().replace('"signature": "', '"signature": "A')),
                "another address": lambda: (self.out / "latest.json").write_text((self.out / "latest.json").read_text().replace("cyfrworks", "others"))}.items():
            with self.subTest(what):
                kept = self.folder / "kept"
                shutil.copytree(self.out, kept)
                change()
                self.refused("refused: ", "held", self.out, FOR_RELEASE="true")
                shutil.rmtree(self.out)
                kept.rename(self.out)

    def test_an_update_is_of_its_version(self):
        """What the key once signed as another version is no update of this one,
        whatever is written over it."""
        own = self.own()
        self.let_in("macos-arm64")
        manifest, other = self.tree / "Cargo.toml", self.folder / "other"
        manifest.write_text('[workspace.package]\nversion = "1.2.2"\n')
        self.assertEqual(self.app("set-out", self.packages, other, **own).returncode, 0)
        manifest.write_text('[workspace.package]\nversion = "1.2.3"\n')
        self.assertEqual(self.app("set-out", self.packages, self.out, **own).returncode, 0)
        latest = json.loads((self.out / "latest.json").read_text())
        update = latest["platforms"]["darwin-aarch64"]
        older = json.loads((other / "latest.json").read_text())["platforms"]["darwin-aarch64"]["signature"]
        rewritten = base64.b64encode(base64.b64decode(older).replace(b"1.2.2", b"1.2.3")).decode()
        for signature, why in ((older, "is of 'file:CYFR-1.2.2-macos-arm64.app.tar.gz"), (rewritten, "not the updates' key's")):
            with self.subTest(why):
                update["signature"] = signature
                (self.out / "latest.json").write_text(json.dumps(latest, indent=2) + "\n")
                self.refused(why, "held", self.out, FOR_RELEASE="true")

    def test_the_test_key_makes_no_release(self):
        self.refused("no key of its own", "released", FOR_RELEASE="true")
        self.refused("no key of its own", "trusts", FOR_RELEASE="true")
        test = self.app("trusts").stdout
        self.assertEqual(self.app("set-out", self.packages, self.out).returncode, 0)
        self.assertEqual(len(json.loads((self.out / "latest.json").read_text())["platforms"]), 7)
        self.assertEqual(self.app("held", self.out).returncode, 0)
        own = self.own()
        self.assertNotEqual(self.app("trusts", FOR_RELEASE="true").stdout, test)
        self.refused("not the updates' key's", "held", self.out, FOR_RELEASE="true")
        self.refused("not the other half", "set-out", self.packages, self.folder / "x", **{**own, "UPDATES_KEY": self.other()})
        self.refused("no Ed25519 key", "set-out", self.packages, self.folder / "x", FOR_RELEASE="true")
        (self.tree / "apps/prism/package/updates.pub").write_text(test)
        for args in (["released"], ["trusts"], ["held", self.out], ["set-out", self.packages, self.folder / "x"]):
            with self.subTest(args):
                self.refused("the test key's", *args, **own)
        self.refused("neither true nor false", "trusts", FOR_RELEASE="yes")
        self.assertFalse((self.folder / "x").exists())

    def other(self):
        return subprocess.run(["openssl", "genpkey", "-algorithm", "ed25519"], capture_output=True, text=True, check=True).stdout

    def test_a_key_is_made_once(self):
        self.own()
        before = (self.folder / "key").read_text()
        self.refused("a key already", "new-key", self.folder / "key")
        self.refused("a key already", "new-key", self.folder / "another")
        self.assertEqual((self.folder / "key").read_text(), before)
        self.assertFalse((self.folder / "another").exists())

    def test_what_is_no_release(self):
        own = self.own()
        self.let_in()
        self.refused("leaves out every system", "released", **own)
        setting = self.tree / "apps/prism/package/released.json"
        whole = {system: True for system in self.SYSTEMS}
        for text in (json.dumps({**whole, "linux-arm64": False}), json.dumps({**whole, "linux-arm64": " "}), json.dumps({**whole, "plan9": True}),
                     json.dumps(dict(list(whole.items())[1:])), json.dumps(whole)[:-1] + ', "linux-arm64": "No."}'):
            with self.subTest(text):
                setting.write_text(text)
                self.refused("released.json", "released", **own)
        self.let_in(*self.SYSTEMS)
        for what, name, why in (("more", "windows-x64/b.exe", "2 files that end in .exe"), ("a stranger", "linux-amd64/a.txt", "a.txt, which is no package")):
            with self.subTest(what):
                (self.packages / f"cyfr-{name}").write_text("x")
                self.refused(why, "set-out", self.packages, self.folder / "x", **own)
                (self.packages / f"cyfr-{name}").unlink()
                shutil.rmtree(self.folder / "x")
        (self.packages / "cyfr-macos-arm64/CYFR.app.tar.gz").unlink()
        self.refused("0 files that end in .app.tar.gz", "set-out", self.packages, self.folder / "x", **own)

    def test_windows_signature(self):
        own = self.own()
        self.let_in("windows-x64", "windows-arm64")
        self.program("arm64", b"by " + self.TRIAL)
        self.assertEqual(self.app("set-out", self.packages, self.out, **own).returncode, 0)
        self.refused("windows-arm64.exe is signed by the certificate of the trial", "held", self.out, FOR_RELEASE="true")
        self.assertIn("windows-x64.exe`. It is not signed yet", self.app("note", self.out).stdout)


if __name__ == "__main__":
    unittest.main()
