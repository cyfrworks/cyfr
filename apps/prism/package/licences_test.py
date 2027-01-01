#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What licences.py lets into a package's list, and what it refuses by its name:
python3 -I apps/prism/package/licences_test.py"""
import contextlib, importlib.util, io, os, tempfile, unittest
from pathlib import Path

at = importlib.util.spec_from_file_location("licences", Path(__file__).resolve().with_name("licences.py"))
licences = importlib.util.module_from_spec(at)
at.loader.exec_module(licences)
MIT = licences.kept("nsis-tauri-utils")
POINTS = "This project is dual-licensed under the Unlicense and MIT licenses.\n\nYou may use this code under the terms of either license.\n"


class Case(unittest.TestCase):
    def takes(self, *texts, licence="MIT", **how):
        with contextlib.redirect_stderr(io.StringIO()) as self.said:
            return licences.held([licences.part("one", "1.0", licence, "https://example.com", list(texts))], **how)

    def refuses(self, why, *texts, **how):
        with self.assertRaisesRegex(SystemExit, f"refused: .*{why}"):
            self.takes(*texts, **how)


class Held(Case):
    def test_a_text_that_was_read_wherever_its_lines_break_and_of_any_year(self):
        [one] = self.takes("\n  ".join(MIT.split()).replace("2020", "2031"))
        self.assertEqual((one["who"], one["licence"]), ("one 1.0", "MIT"))

    def test_what_a_part_does_not_say_is_what_its_texts_were_read_as(self):
        [one] = self.takes(MIT, licence="")
        self.assertEqual(one["licence"], "MIT")

    def test_a_known_text_with_more_in_it_or_less(self):
        for text in (
            MIT + "\nThe Software is provided to you under the License with the Commons Clause: you may not Sell it.\n",
            MIT + "\nThe Software shall be used for Good, not Evil.\n",
            MIT[: len(MIT) // 2],
        ):
            self.refuses("nobody has read", text)
            self.assertIn(f"{licences.digest(text)}  LICENCE  one", self.said.getvalue())

    def test_a_text_that_nobody_read_beside_one_that_somebody_did(self):
        for text in ("Business Source License 1.1\n", "GNU GENERAL PUBLIC LICENSE\n Version 3\n", "All rights reserved.\n"):
            self.refuses("nobody has read 1 of", MIT, text)

    def test_a_part_without_terms_or_that_only_says_where_they_are(self):
        self.refuses("no terms")
        self.refuses("no terms", " \n")
        self.assertEqual(licences.read_whole()[licences.digest(POINTS)], "points")
        self.refuses("no terms", POINTS)

    def test_a_part_that_says_it_is_under_something_else_than_its_text(self):
        self.refuses("BUSL-1.1 is not known", MIT, licence="BUSL-1.1")
        self.refuses("GPL-3.0-only is not known", MIT, licence="MIT AND GPL-3.0-only")

    def test_a_crate_of_gnu_s(self):
        self.refuses("GNU's", MIT, "GNU GENERAL PUBLIC LICENSE\n Version 3\n", is_read=False)


class Once(Case):
    def test_a_crate_that_the_app_and_rust_s_library_both_have_is_one(self):
        self.assertEqual([one["who"] for one in licences.once(self.takes(MIT), self.takes(MIT))], ["one 1.0"])


class Library(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.system = Path(folder.name)
        self.put("bin/rustc", f'#!/bin/sh\ncase "$*" in *sysroot) echo "{self.system}" ;; *) echo "rustc 1.0.0 (of a test)" ;; esac\n').chmod(0o755)
        path = os.environ["PATH"]
        self.addCleanup(os.environ.__setitem__, "PATH", path)
        os.environ["PATH"] = f"{self.system}/bin:{path}"
        for name in ("Apache-2.0", "MIT", "Unicode-3.0"):
            self.put(f"share/doc/rust/licenses/{name}.txt", name)
        self.crate("std", "0.0.0")
        self.crate("vendor/miniz_oxide-0.9.1", "0.9.1", name="miniz_oxide")
        self.crate("vendor/not-in-it-1.0.0", "1.0.0", name="not-in-it")
        self.has("std", "miniz_oxide")

    def put(self, name, text=""):
        file = self.system / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text, encoding="utf-8")
        return file

    def crate(self, folder, version, name=None):
        source = f"lib/rustlib/src/rust/library/{folder}"
        self.put(f"{source}/Cargo.toml", f'[package]\nname = "{name or folder}"\nversion = "{version}"\nlicense = "MIT"\n')
        self.put(f"{source}/LICENSE", MIT)

    def has(self, *names):
        for name in names:
            self.put(f"lib/rustlib/a-system/lib/lib{name}-0a1b2c.rlib")

    def test_each_of_others_that_it_has_is_named_with_its_version_and_terms(self):
        own, other = licences.library("a-system")
        self.assertEqual((own["name"], own["version"]), ("Rust's standard library", "1.0.0"))
        self.assertEqual((other["name"], other["version"], other["licence"], other["texts"]), ("miniz_oxide", "0.9.1", "MIT", [MIT]))

    def test_one_that_is_neither_rust_s_own_nor_named_by_its_source(self):
        self.has("stranger")
        with self.assertRaisesRegex(SystemExit, "refused: .*library stranger for a-system"):
            list(licences.library("a-system"))

    def test_one_of_which_the_source_has_two(self):
        self.crate("vendor/miniz_oxide", "0.8.0", name="miniz_oxide")
        with self.assertRaisesRegex(SystemExit, "refused: .*names 2 of it"):
            list(licences.library("a-system"))

    def test_a_toolchain_without_its_source_or_without_the_system(self):
        with self.assertRaisesRegex(SystemExit, "refused: .*no library for another"):
            list(licences.library("another"))
        (self.system / "lib/rustlib/src").rename(self.system / "gone")
        with self.assertRaisesRegex(SystemExit, "rustup component add rust-src"):
            list(licences.library("a-system"))


if __name__ == "__main__":
    unittest.main()
