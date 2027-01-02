#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# test_seams.py against releases of the test's own: one as it should be, and
# one for each thing that no release has, planted. Nothing is built.
#
# Usage: python3 -I tests/release-boot/test_seams_test.py

import importlib.util
import io
import os
import pathlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
SCRIPT = HERE / "test_seams.py"
# What is loaded below is the tree's, which a test leaves as it is.
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("test_seams", SCRIPT)
seams = importlib.util.module_from_spec(spec)
spec.loader.exec_module(seams)

MANIFEST = """{"kernel": {"document": "index.html", "script": "_k/aa.js"},
 "app": {"root": "_app/cc/", "files": ["index.html", "inventory.json"]}}"""


class Release(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix=os.environ.get("PROOF_RUN_PREFIX", "") + "cyfr-test-seams-test.")
        self.addCleanup(self.scratch.cleanup)
        self.rel = pathlib.Path(self.scratch.name) / "rel"
        prism = self.rel / "share/cyfr/prism"
        for name in ("index.html", "_k/aa.js", "_app/cc/index.html", "_app/cc/inventory.json"):
            (prism / name).parent.mkdir(parents=True, exist_ok=True)
            (prism / name).write_text("")
        (prism / "manifest.json").write_text(MANIFEST)
        shutil.copyfile(seams.ROOT / "web/prism/app/static/OFL.txt", prism / "OFL.txt")
        for part in seams.SEED:
            shutil.copytree(seams.ROOT / part, self.rel / "share/cyfr" / part,
                            ignore=shutil.ignore_patterns("node_modules", "target"))
        shutil.rmtree(self.rel / "share/cyfr" / seams.TINCTURES)
        (self.rel / "bin").mkdir()
        for name, (crate, usage) in seams.PROGRAMS.items():
            (self.rel / "bin" / name).write_bytes(b"\x7fELF\0_RNv" + crate + b"4main\0" + usage + b"\0")

    def audit(self):
        ran = subprocess.run([sys.executable, "-I", str(SCRIPT), str(self.rel)], capture_output=True, text=True)
        return ran.returncode, ran.stdout, ran.stderr

    def refused(self, *why):
        code, out, err = self.audit()
        self.assertEqual((code, out), (1, ""), err)
        self.assertEqual(len(err.splitlines()), len(why), err)
        for one in why:
            self.assertIn(one, err)

    def plant(self, program, data):
        with open(self.rel / "bin" / program, "ab") as file:
            file.write(data)

    def test_a_release_that_has_only_what_it_should_passes(self):
        self.assertEqual(self.audit(), (0, "CYFR_TEST_SEAMS=ok\n", ""))

    def test_a_file_that_is_no_releases_is_named_wherever_it_is(self):
        (self.rel / "bin/cyfr-fixture").write_text("")
        (self.rel / "share/cyfr/prism/_app/cc/probe.js").write_text("")
        self.refused("it has bin/cyfr-fixture", "it has share/cyfr/prism/_app/cc/probe.js")

    def test_the_fonts_licence_is_missed_beside_prism(self):
        (self.rel / "share/cyfr/prism/OFL.txt").unlink()
        self.refused("it has no share/cyfr/prism/OFL.txt")

    def test_the_fonts_licence_is_the_trees_to_the_byte(self):
        with open(self.rel / "share/cyfr/prism/OFL.txt", "ab") as file:
            file.write(b"\n")
        self.refused("its prism/OFL.txt is not the tree's web/prism/app/static/OFL.txt")

    def test_no_other_file_beside_prisms_manifest_is_a_releases(self):
        prism = self.rel / "share/cyfr/prism"
        for name in ("extra.txt", "LICENSE.txt", "_app/cc/OFL.txt"):
            (prism / name).write_bytes((prism / "OFL.txt").read_bytes())
        self.refused(*(f"it has share/cyfr/prism/{name}" for name in ("extra.txt", "LICENSE.txt", "_app/cc/OFL.txt")))

    def test_an_image_has_the_fonts_licence_at_its_own_place(self):
        self.assertIn("usr/share/cyfr/prism/OFL.txt", seams.shipped("usr/share/cyfr", MANIFEST))

    def test_what_is_told_of_aqua_is_this_release_s_and_no_other(self):
        soul = self.rel / "share/cyfr/seed/aqua/aqua.md"
        soul.write_text("Another Aqua's.\n")
        self.refused("its seed/aqua/aqua.md is not the tree's seed/aqua/aqua.md")
        shutil.copyfile(seams.ROOT / "seed/aqua/aqua.md", soul)
        shutil.copytree(seams.ROOT / "seed/entries/local/s/cyfr/1.2.8/skills/web", self.rel / "share/cyfr/seed/aqua/web")
        self.refused("it has share/cyfr/seed/aqua/web/SKILL.md")

    def test_an_entry_that_is_not_there_is_missed(self):
        entry = self.rel / "share/cyfr/seed/entries/local/r/http"
        gone = sorted(str(path.relative_to(self.rel)) for path in entry.rglob("*") if path.is_file())
        shutil.rmtree(entry)
        self.refused(*(f"it has no {name}" for name in gone))

    def test_a_tincture_is_in_no_release(self):
        at = "entries/local/t/weather-lookup/0.5.0/index.html"
        (self.rel / "share/cyfr/seed" / at).parent.mkdir(parents=True)
        shutil.copyfile(seams.ROOT / "seed" / at, self.rel / "share/cyfr/seed" / at)
        self.refused(f"it has share/cyfr/seed/{at}, which no release has")

    def test_a_program_that_is_not_there_is_missed(self):
        (self.rel / "bin/cyfr-teller").unlink()
        self.refused("it has no bin/cyfr-teller")

    def test_a_test_double_is_found_by_its_module_and_by_what_it_says(self):
        self.plant("cyfrd", b"_RNvNtCs_7sanctum7testing7neighbour\0")
        self.plant("cyfr-teller", b"_ZN4arca7testkit7by_hand17h0E\0")
        self.refused("cyfrd has functions of a `testing` module", "cyfr-teller has functions of a `testkit` module")

    def test_a_double_whose_symbols_are_gone_is_found_by_what_it_says(self):
        # One of Sanctum's own doubles says it, and no other source does.
        said = b"the person's rows are written"
        self.assertIn(said, seams.doubles_words())
        self.plant("cyfrd", said)
        self.refused("cyfrd says what only a test double does")

    def test_a_program_that_names_the_fixture_is_refused(self):
        self.plant("cyfrd", b"cyfr-fixture: ")
        self.refused("cyfrd names cyfr-fixture")

    def test_a_program_with_no_symbols_is_not_taken_for_a_clean_one(self):
        (self.rel / "bin/cyfrd").write_bytes(b"\x7fELF\0" + seams.PROGRAMS["cyfrd"][1])
        self.refused("cyfrd has no symbols")

    def audit_image(self, kind, *, replace=None, extra=None):
        fake = self.rel / "bin" / "docker"
        fake.write_text("""#!/bin/sh
case "$1" in
    create) echo fixture ;;
    export) cat "$IMAGE_FIXTURE" ;;
    rm) ;;
    *) exit 64 ;;
esac
""")
        fake.chmod(0o755)
        archive = self.rel / "image.tar"
        programs = {name: b"\x7fELF\0" + marker + b"\0" + usage
                    for name, (marker, usage) in seams.IMAGE_PROGRAMS[kind].items()}
        programs.update(replace or {})
        programs.update(extra or {})
        with tarfile.open(archive, "w") as image:
            for path, data in programs.items():
                member = tarfile.TarInfo(path)
                member.mode = 0o755
                member.size = len(data)
                image.addfile(member, io.BytesIO(data))
        env = dict(os.environ, PATH=f"{fake.parent}:{os.environ['PATH']}", IMAGE_FIXTURE=str(archive))
        return subprocess.run([sys.executable, "-I", str(SCRIPT), "--image-programs", kind, "fixture"],
                              env=env, capture_output=True, text=True)

    def test_image_program_scan_checks_locus_identity_and_test_code(self):
        keeper = b"\x7fELF\0\xff Go buildinf:\tpath\tgithub.com/cyfr/locus/keeper\nbuild\t-tags=directlaunch\n"
        ran = self.audit_image("cyfr-locus", replace={"usr/local/bin/cyfr-locus": keeper, "usr/local/bin/cyfr-runner": keeper})
        self.assertEqual(ran.returncode, 1, ran.stderr)
        self.assertIn("cyfr-locus was built with directlaunch", ran.stderr)
        self.assertIn("cyfr-runner has no symbols, or is not that program", ran.stderr)

    def test_image_program_scan_refuses_unlisted_programs(self):
        control = self.audit_image("cyfr-enterprise")
        self.assertEqual((control.returncode, control.stdout, control.stderr), (0, "CYFR_TEST_SEAMS=ok\n", ""))
        extras = {"usr/local/bin/extra": b"\x7fELF", "usr/bin/cyfr-surprise": b"\x7fELF"}
        ran = self.audit_image("cyfr-enterprise", extra=extras)
        self.assertEqual((ran.returncode, ran.stdout), (1, ""), ran.stderr)
        for path in extras:
            self.assertIn(f"it has an unlisted program: {path}", ran.stderr)


if __name__ == "__main__":
    unittest.main()
