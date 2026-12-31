#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

"""The browser kernel staged for release must come from both platform images."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
IMAGE = "ghcr.io/cyfrworks/cyfr@sha256:" + "a" * 64


class ReleaseKernel(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        docker = self.root / "docker"
        docker.write_text("""#!/usr/bin/env python3
import os
from pathlib import Path
import shutil
import sys

cmd, *args = sys.argv[1:]
root = Path(os.environ["KERNEL_FIXTURE"])
if cmd == "pull":
    assert args[0] == "--platform" and args[-1] == os.environ["KERNEL_IMAGE"]
elif cmd == "create":
    assert args[:3] == ["--pull", "never", "--platform"] and args[-1] == os.environ["KERNEL_IMAGE"]
    print(args[3].removeprefix("linux/"))
elif cmd == "cp":
    container, location = args[0].split(":", 1)
    shutil.copyfile(root / container / location.removeprefix("/usr/share/cyfr/prism/"), args[1])
elif cmd == "rm":
    assert args == ["--volumes", "amd64"] or args == ["--volumes", "arm64"]
else:
    sys.exit(f"unexpected docker command {cmd}")
""")
        docker.chmod(0o755)
        self.output = self.root / "prism-kernel.js"
        self.assets = {}
        for arch in ("amd64", "arm64"):
            self.assets[arch] = self.image(arch, b"same browser kernel")

    def image(self, arch, data):
        location = self.root / arch
        name = "_k/" + hashlib.sha256(data).hexdigest()[:16] + ".js"
        asset = location / name
        asset.parent.mkdir(parents=True, exist_ok=True)
        (location / "manifest.json").write_text(json.dumps({"kernel": {"script": name}}))
        asset.write_bytes(data)
        return asset

    def stage(self, image=IMAGE):
        env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}",
                   KERNEL_FIXTURE=str(self.root), KERNEL_IMAGE=IMAGE)
        return subprocess.run(
            [sys.executable, "-I", ROOT / "scripts/ci/release-prism-kernel.py", image, self.output],
            env=env, capture_output=True, text=True,
        )

    def test_the_release_uses_the_browser_kernel_shared_by_both_platforms(self):
        ran = self.stage()
        self.assertEqual(ran.returncode, 0, ran.stderr)
        self.assertEqual(self.output.read_bytes(), b"same browser kernel")

    def test_a_kernel_under_the_wrong_hash_is_refused(self):
        self.assets["arm64"].write_bytes(b"changed")
        ran = self.stage()
        self.assertNotEqual(ran.returncode, 0)
        self.assertIn("arm64 browser kernel does not match its filename hash", ran.stderr)
        self.assertFalse(self.output.exists())

    def test_platforms_that_serve_different_kernels_are_refused(self):
        self.image("arm64", b"a different valid kernel")
        ran = self.stage()
        self.assertNotEqual(ran.returncode, 0)
        self.assertIn("different browser kernels", ran.stderr)
        self.assertFalse(self.output.exists())

    def test_a_movable_image_tag_is_refused(self):
        ran = self.stage("ghcr.io/cyfrworks/cyfr:latest")
        self.assertNotEqual(ran.returncode, 0)
        self.assertIn("IMAGE@sha256:DIGEST", ran.stderr)
        self.assertFalse(self.output.exists())


if __name__ == "__main__":
    unittest.main()
