#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The scripts that make a release, each on files of its own and with a
`docker` that answers from a table.

    python3 -I scripts/release/release_test.py
"""
import hashlib, json, os, re, shutil, subprocess, sys, tarfile, tempfile, unittest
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


if __name__ == "__main__":
    unittest.main()
