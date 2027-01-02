#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

"""Set out the same browser kernel that both home release images serve."""

import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

PRISM = "/usr/share/cyfr/prism"


def kernel(image, arch, scratch):
    platform = f"linux/{arch}"
    subprocess.run(["docker", "pull", "--platform", platform, image], check=True)
    container = subprocess.check_output(
        ["docker", "create", "--pull", "never", "--platform", platform, image], text=True
    ).strip()
    try:
        manifest = scratch / "manifest.json"
        subprocess.run(["docker", "cp", f"{container}:{PRISM}/manifest.json", str(manifest)], check=True)
        script = json.loads(manifest.read_text())["kernel"]["script"]
        hashed = re.fullmatch(r"_k/([0-9a-f]{16})\.js", script)
        if not hashed:
            sys.exit(f"{arch} Prism manifest names no content-hashed kernel script")
        staged = scratch / "kernel.js"
        subprocess.run(["docker", "cp", f"{container}:{PRISM}/{script}", str(staged)], check=True)
        data = staged.read_bytes()
        if hashlib.sha256(data).hexdigest()[:16] != hashed[1]:
            sys.exit(f"{arch} browser kernel does not match its filename hash")
        return data
    finally:
        subprocess.run(["docker", "rm", "--volumes", container], check=True, stdout=subprocess.DEVNULL)


def main():
    if len(sys.argv) != 3 or not re.fullmatch(r"[^@\s]+@sha256:[0-9a-f]{64}", sys.argv[1]):
        sys.exit("usage: release-prism-kernel.py IMAGE@sha256:DIGEST OUTPUT")
    image, output = sys.argv[1:]
    with tempfile.TemporaryDirectory(prefix=os.environ.get("PROOF_RUN_PREFIX", "") + "cyfr-release-prism.") as work:
        scratch = pathlib.Path(work)
        amd64 = kernel(image, "amd64", scratch)
        if kernel(image, "arm64", scratch) != amd64:
            sys.exit("the home release images have different browser kernels")
        pathlib.Path(output).write_bytes(amd64)


if __name__ == "__main__":
    main()
