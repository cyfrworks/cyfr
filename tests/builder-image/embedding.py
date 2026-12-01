#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""A reagent that embeds libraries is built and composed with them in the image.

Run against docker-compose.yml's locus service serving its builds role, as
the other builder image suites are: tests/wasm/embed's embedder, its own
Cargo.toml and lock, built with its two libraries, indicators and stats,
each its bytes and its own package's WIT, answers a reagent.wasm the
image's wac composed: each library's bytes stand as a component nested at
its top level, found by their digest, and the build's WIT folder holds each
library's WIT where the builder laid it, wit/deps/embeds-1/ and
wit/deps/embeds-2/ in the request's order.

Usage: tests/builder-image/embedding.py IMAGE
"""

import hashlib
import os
import shutil
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from stack import POOL_FIRST, POOL_LAST, ROOT, Stack, brief, build_canary, expect, output_bytes, output_file  # noqa: E402

EMBED = os.path.join(ROOT, "tests", "wasm", "embed")


def read(path, mode="r"):
    with open(os.path.join(EMBED, path), mode) as f:
        return f.read()


def nested_digests(wasm):
    """The digests of the components nested at a component's top level, in section order (Prima.Wasm's components):
    each section of id 4 after the 8-byte preamble, its size a LEB128 before its bytes."""
    digests, at = [], 8
    while at < len(wasm):
        section, at = wasm[at], at + 1
        size = shift = 0
        while True:
            byte, at = wasm[at], at + 1
            size |= (byte & 0x7F) << shift
            shift += 7
            if not byte & 0x80:
                break
        if section == 4:
            digests.append("sha256:" + hashlib.sha256(wasm[at:at + size]).hexdigest())
        at += size
    return digests


def test_embedder_is_composed(stack):
    sources = {path: read(os.path.join("embedder", path)) for path in
               ("src/lib.rs", "wit/embedder.wit", "Cargo.toml", "Cargo.lock")}
    libraries = [{"reference": f"r:local.{name}:0.1.0", "wasm": read(f"{name}.wasm", "rb"),
                  "wit": {f"{name}.wit": read(os.path.join(name, "wit", f"{name}.wit"))}}
                 for name in ("indicators", "stats")]
    status, answer = stack.build(sources, "rust", "reagent", libraries=libraries)
    expect(status == 200, "a reagent that embeds two libraries builds", brief(answer))

    for n, library in enumerate(libraries, 1):
        (name, text), = library["wit"].items()
        expect(output_file(answer, f"wit/deps/embeds-{n}/{name}") == text,
               f"its WIT folder holds the library's WIT at wit/deps/embeds-{n}/", brief(answer))

    wasm = output_bytes(answer, "reagent.wasm") or b""
    nested = nested_digests(wasm) if wasm.startswith(b"\0asm\x0d\x00\x01\x00") else []
    for library in libraries:
        digest = "sha256:" + hashlib.sha256(library["wasm"]).hexdigest()
        expect(digest in nested, f"its reagent.wasm nests {library['reference']} by its digest",
               {"digest": digest, "nested": nested})


def main(image):
    canary = build_canary()
    stack = Stack("locus-builds-embedding", image, canary)
    try:
        stack.up(pool=f"{POOL_FIRST}-{POOL_LAST}")
        test_embedder_is_composed(stack)
    finally:
        stack.down()
        shutil.rmtree(canary, ignore_errors=True)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
