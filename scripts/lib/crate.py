#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What a crate's Cargo.toml says of itself, for the scripts that build, stamp
and test the seed's reagents:

    scripts/lib/crate.py version MANIFEST     the package's version
    scripts/lib/crate.py features MANIFEST    each name its [features] declares, one a line

It needs no toolchain. Exits 1 for a manifest that does not read, or one with no
version where that is asked, and 64 on usage."""

import sys
import tomllib


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in ("version", "features"):
        print(__doc__, file=sys.stderr)
        return 64
    try:
        with open(sys.argv[2], "rb") as file:
            said = tomllib.load(file)
        if sys.argv[1] == "version":
            print(said["package"]["version"])
        else:
            print(*said.get("features", {}), sep="\n", end="\n" if said.get("features") else "")
    except (OSError, tomllib.TOMLDecodeError, KeyError) as error:
        print(f"{sys.argv[2]}: {error!r}", file=sys.stderr)
        return 1
    return 0


sys.exit(main())
