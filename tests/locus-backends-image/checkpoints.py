# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The volume a person's VM is saved on, as an operator makes one: a real dm-crypt device of this machine's kernel.

`cryptsetup` maps a file through dm-crypt under a key drawn for the run and
kept nowhere, as an operator maps a disk whose content no restart is to
outlive; the device has a filesystem, and Docker mounts that as a volume by
its device. The tools run in a container of their own with every privilege,
since this machine need have none of them: the loop device, the mapping and
the volume are this machine's, and `remove` takes each away again. A machine
whose kernel or Docker gives no dm-crypt device fails the suite by that name:
nothing stands in for one.
"""

import atexit
import os
import secrets
import shlex
import sys

from imagesuite import PROJECT_PREFIX, image_pin, run

HERE = os.path.dirname(os.path.abspath(__file__))
# The image of the tools (checkpoints.Dockerfile).
TOOLS = "cyfr-checkpoint-volume-tools"
# The file under the device: sparse, so it takes what is written.
SIZE = "8G"

_made = []


class Volume:
    """`name` is the Docker volume on the device; `cipher` holds the file under it, every byte as dm-crypt wrote it."""

    def __init__(self):
        tag = secrets.token_hex(4)
        self.name = f"{PROJECT_PREFIX}checkpoints-{tag}"
        self.cipher = f"{self.name}-cipher"
        self.mapping = f"cyfr-ck-{tag}"
        run("docker", "build", "--quiet", "--build-arg", f"BASE={image_pin('Dockerfile.locus', 'debian')}", "--tag", TOOLS,
            "--file", os.path.join(HERE, "checkpoints.Dockerfile"), HERE)
        run("docker", "volume", "create", self.cipher)
        _made.append(self)
        mapping = shlex.quote(self.mapping)
        # DM_DISABLE_UDEV: no udev answers in the container, so the tools
        # make the device's node themselves.
        made = self.tools(
            f"truncate -s {SIZE} /cipher/file && loop=$(losetup --find --show /cipher/file) && "
            f"cryptsetup open --type plain --cipher aes-xts-plain64 --key-size 512 --key-file /dev/urandom $loop {mapping} && "
            f"mkfs.ext4 -q -m 0 /dev/mapper/{mapping} && dmsetup info -c --noheadings -o uuid {mapping}", check=False)
        if made.returncode != 0 or not made.stdout.strip().startswith("CRYPT-PLAIN-"):
            sys.exit("FAIL: this machine gives no dm-crypt device (its kernel's dm_crypt, loop devices and a privileged "
                     f"container are needed): {made.stdout}{made.stderr}")
        run("docker", "volume", "create", "--driver", "local", "--opt", "type=ext4",
            "--opt", f"device=/dev/mapper/{self.mapping}", self.name)

    def tools(self, script, check=True):
        return run("docker", "run", "--rm", "--privileged", "--network", "none", "--env", "DM_DISABLE_UDEV=1",
                   "--volume", "/dev:/dev", "--mount", f"type=volume,source={self.cipher},target=/cipher",
                   TOOLS, "sh", "-c", script, check=check)

    def holds(self, text):
        """Whether the file under the device, which is what a disk would hold, has `text` in it anywhere."""
        found = self.tools(f"sync; grep --quiet --binary-files=text --fixed-strings {shlex.quote(text)} /cipher/file", check=False)
        if found.returncode not in (0, 1):
            sys.exit(f"FAIL: the file under the checkpoint volume does not read: {found.stderr}")
        return found.returncode == 0

    def remove(self):
        """Takes the volume, the mapping, the loop device and the file away, once no container has the volume."""
        run("docker", "volume", "rm", "--force", self.name)
        mapping = shlex.quote(self.mapping)
        self.tools(f"if [ -e /dev/mapper/{mapping} ]; then cryptsetup close {mapping}; fi; "
                   "losetup --associated /cipher/file --noheadings --output NAME | xargs --no-run-if-empty losetup --detach")
        run("docker", "volume", "rm", "--force", self.cipher)
        _made.remove(self)


@atexit.register
def _leftovers():
    # A run that ended before it removed its volume: its containers went with
    # its stack.
    for volume in list(_made):
        volume.remove()
