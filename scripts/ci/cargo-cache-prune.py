#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Leave in a Cargo target folder only what the workspace depends on:
scripts/ci/cargo-cache-prune.py TARGET, from the workspace's root.

It is what fast-product.yml saves as Cargo's cache. A crate of the workspace
is built again on every checkout, since Cargo goes by its files' dates, so
what was built of one is never used and is most of the folder. A package of a
registry goes by its version and is used for as long as Cargo.lock names it.

In each folder of a profile, wherever it is under TARGET (trybuild has one of
its own), `build/<package>/` stays for each package Cargo.lock has from a
registry, unless the workspace has one of that name too, and all else goes:
the workspace's crates, trybuild's projects and the programs.

Exit 0 having said what is left, 1 where TARGET is no target folder or
nothing would be left of it (Cargo's layout is another then), 64 on usage."""

import shutil
import stat
import sys
import tomllib
from pathlib import Path

# Cargo's own at the root: what it knows of rustc, and that this is a cache.
# Cargo writes the second only into a folder it made itself, so either one
# says the folder is its.
OF_CARGO = {".rustc_info.json", "CACHEDIR.TAG"}


def is_real(path, kind):
    try:
        return kind(path.lstat().st_mode)
    except OSError:
        return False


def is_real_dir(path):
    """Whether the path is a folder itself, and no link to one."""
    return is_real(path, stat.S_ISDIR)


def is_real_file(path):
    """Whether the path is a file itself, and no link to one."""
    return is_real(path, stat.S_ISREG)


def of_cargo(target):
    """Whether the folder is one Cargo builds into."""
    return is_real_dir(target) and any(is_real_file(target / name) for name in OF_CARGO)


def dependencies(lock):
    packages = tomllib.loads(lock.read_text())["package"]
    own = {package["name"] for package in packages if "source" not in package}
    return {package["name"] for package in packages if "source" in package} - own


def remove(path):
    if is_real_dir(path):
        shutil.rmtree(path)
    else:
        path.unlink()


def prune(folder, wanted):
    """How many packages are left under the folder."""
    build = folder / "build"
    if is_real_dir(build):
        for path in folder.iterdir():
            if path != build:
                remove(path)
        for path in build.iterdir():
            if path.name not in wanted:
                remove(path)
        return sum(1 for _ in build.iterdir())
    left = 0
    for path in folder.iterdir():
        kept = prune(path, wanted) if is_real_dir(path) else 0
        if not kept:
            remove(path)
        left += kept
    return left


def main():
    if len(sys.argv) != 2:
        print(f"usage: {sys.argv[0]} TARGET", file=sys.stderr)
        return 64
    target = Path(sys.argv[1])
    if not of_cargo(target):
        print(f"::error::{target} is no target folder of Cargo's", file=sys.stderr)
        return 1
    wanted, left = dependencies(Path("Cargo.lock")), 0
    for path in target.iterdir():
        if path.name in OF_CARGO and is_real_file(path):
            continue
        kept = prune(path, wanted) if is_real_dir(path) else 0
        if not kept:
            remove(path)
        left += kept
    if not left:
        print(f"::error::nothing in {target} is a dependency's: Cargo's layout is not the one this reads", file=sys.stderr)
        return 1
    print(f"{left} folders of dependencies are left in {target}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
