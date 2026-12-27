#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The scripts that make a release, each on files of its own and with a
`docker` that answers from a table, and the services of deploy/v2's stack that
the released product runs too, which are to be the same in both but for what
is said here.

    python3 -I scripts/v2/release/release_test.py
"""
import hashlib, json, os, re, shutil, subprocess, tarfile, tempfile, unittest
from pathlib import Path

import yaml

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent.parent
CYFR, ENTERPRISE, LOCUS = ("sha256:" + letter * 64 for letter in "abc")
SCHEMA = "5e" * 32


def run(script, *args, **more):
    return subprocess.run([HERE / script, *map(str, args)], capture_output=True, text=True, **more)


class Release(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp(prefix=os.environ.get("PROOF_RUN_PREFIX", "") + "cyfr-v2-release-test."))
        self.addCleanup(shutil.rmtree, self.folder)

    def pack(self, *release, name="scaffold.tar.gz"):
        said = run("scaffold.sh", self.folder / name, *release)
        self.assertEqual(said.returncode, 0, said.stderr)
        return self.folder / name

    def test_version(self):
        for text, says in {
            '[workspace.package]\nversion = "1.2.3"\n': "1.2.3\n",
            '[workspace.package]\nversion = "1.2.3-alpha.4"\n': "1.2.3-alpha.4\n",
            '[package]\nversion = "1.2.3"\n': None,
            '[workspace.package]\nversion = "1.2"\n': None,
            '[workspace.package]\nversion = "01.2.3"\n': None,
            '[workspace.package]\nversion = "1.2.3+build"\n': None,
            '[workspace.package]\nversion = "1.2.3-٣"\n': None,
            '[workspace.package]\nversion = "1.2.3\\n"\n': None,
        }.items():
            with self.subTest(text):
                (self.folder / "Cargo.toml").write_text(text)
                said = run("version.sh", self.folder / "Cargo.toml")
                self.assertEqual((said.returncode, said.stdout), (0, says) if says else (1, ""), said.stderr)
        self.assertRegex(run("version.sh").stdout, r"^\d+\.\d+\.\d+")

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

    def test_manifest(self):
        packed = self.pack("1.2.3", CYFR, LOCUS)
        said = run("manifest.sh", packed, "1.2.3", CYFR, ENTERPRISE, LOCUS, SCHEMA)
        self.assertEqual(said.returncode, 0, said.stderr)
        manifest = json.loads(said.stdout)
        self.assertEqual(list(manifest), ["version", "images", "scaffold", "schema_fingerprint"])
        self.assertEqual(manifest["scaffold"], "sha256:" + hashlib.sha256(packed.read_bytes()).hexdigest())
        self.assertEqual({name: manifest["images"][name] for name in ("cyfr", "cyfr_enterprise", "cyfr_locus")}, {"cyfr": CYFR, "cyfr_enterprise": ENTERPRISE, "cyfr_locus": LOCUS})
        (self.folder / "release.json").write_text(said.stdout)
        # What release.yml holds the released product's own to.
        check = ["python3", "-I", ROOT / "tests/ci-release-graph.py", "--manifest", self.folder / "release.json", "--scaffold", packed, "--version"]
        self.assertEqual(subprocess.run([*check, "1.2.3"], capture_output=True).returncode, 0)
        self.assertNotEqual(subprocess.run([*check, "1.2.4"], capture_output=True).returncode, 0)
        for release in ([CYFR, ENTERPRISE, LOCUS, "short"], ["sha256:abc", ENTERPRISE, LOCUS, SCHEMA], [CYFR, "", LOCUS, SCHEMA]):
            with self.subTest(release):
                said = run("manifest.sh", packed, "1.2.3", *release)
                self.assertEqual((said.returncode, said.stdout), (1, ""))


# What a service that both stacks run has another way in V2's, and why:
ANY = {
    "build": "V2 compiles its Locus nowhere by the stack",
    "container_name": "two stacks run on one machine",
    "image": "one that is tried out is named by .env",
    "profiles": "a checkout's stack may be the home alone",
    "security_opt": "a checkout has its profiles elsewhere",
}
DIFFERS = {
    "locus": {"environment": "its home is at an address of V2's own network"},
    "locus-guard": {"environment": "its home is at an address of V2's own network"},
    "caddy": {
        "depends_on": "its home is another service", "environment": "it reaches its home by a socket", "networks": "it reaches its home by a socket",
        "ports": "one that is tried out has others", "user": "the socket is its home's group's", "volumes": "the socket",
    },
    "tailscale": {
        "depends_on": "it reaches its home by a socket", "networks": "it reaches its home by a socket", "ports": "nothing of V1's proxy for tests",
        "user": "the socket is its home's group's", "volumes": "the socket",
    },
}
# Of what differs whole, the settings that are the same all the same.
ADDRESSES = {"LOCUS_RUNTIME_HOST_API_URL", "CYFR_GUARD_CONTROL_PLANE", "CYFR_GUARD_HOST_API"}


def services(path):
    return yaml.safe_load((ROOT / path).read_text())["services"]


SHIPPED, OWN = services("docker-compose.yml"), services("deploy/v2/docker-compose.yml")


class Carried(unittest.TestCase):
    def test_services(self):
        for name, differs in DIFFERS.items():
            allowed = ANY | differs
            for key in SHIPPED[name].keys() | OWN[name].keys():
                with self.subTest(f"{name}: {key}"):
                    if key not in allowed:
                        self.assertEqual(SHIPPED[name].get(key), OWN[name].get(key))
            # A difference that is none any more is not one to be let.
            for key in differs:
                with self.subTest(f"{name}: {key} differs"):
                    self.assertNotEqual(SHIPPED[name].get(key), OWN[name].get(key))

    def test_settings(self):
        for name in ("locus", "locus-guard"):
            settings = lambda stack: {it for it in stack[name]["environment"] if it.split("=")[0] not in ADDRESSES}
            self.assertEqual(settings(SHIPPED), settings(OWN))
            confined = lambda stack: {it for it in stack[name]["security_opt"] if "seccomp=" not in it}
            self.assertEqual(confined(SHIPPED), confined(OWN))


if __name__ == "__main__":
    unittest.main()
