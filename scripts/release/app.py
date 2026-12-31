#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What a release has of the desktop app (apps/prism/), and the key by which
the app knows an update of it.

    python3 -I scripts/release/app.py released
        Prints the systems this tree's release has the app for, or refuses one.
    python3 -I scripts/release/app.py trusts
        Prints the public key that an app compiled here trusts.
    python3 -I scripts/release/app.py set-out PACKAGES FOLDER
        Makes FOLDER of the packages in PACKAGES/cyfr-SYSTEM/: each by the name
        a release gives it, and latest.json, by which the app updates.
    python3 -I scripts/release/app.py held FOLDER
        Refuses a folder that is not what set-out makes here, by no secret.
    python3 -I scripts/release/app.py note FOLDER
        Prints what the release's note says of it.
    python3 -I scripts/release/app.py new-key FILE
        Makes the release's own key: its secret half in FILE, its public one
        in the tree.

apps/prism/package/released.json is the one place that says which systems a
release has the app for. What it leaves out, it says the reason of, and the
release's note says so too. A release has it for one system at the least.

An app updates to what the key it was compiled with has signed. Where
FOR_RELEASE is `true` in the environment, that is the release's own key: its
public half is apps/prism/package/updates.pub, its secret one is UPDATES_KEY
for set-out, and FOLDER has the systems that released.json lets in. Anywhere
else it is the test key, which anybody can make from the words below, and
FOLDER has every system. The test key is never taken for the release's own.

The signatures are minisign's, as the app's updater reads them, and OpenSSL
makes and verifies what is in them.

Exit 0, 1 when something is not as it has to be, 64 on usage.
"""
import base64, hashlib, json, os, shutil, struct, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
PACKAGE = ROOT / "apps/prism/package"
DOWNLOADS = "https://github.com/cyfrworks/cyfr/releases/download"
# Each system the app is for: what a person calls it, the files it is installed
# from, the one an update is, and what the updater calls the system. On Linux
# the system's own package manager updates, by a package a person fetched.
SYSTEMS = {
    "macos-arm64": ("macOS, on Apple silicon", [".dmg"], ".app.tar.gz", "darwin-aarch64"),
    "windows-x64": ("Windows, on x64", [".exe"], ".exe", "windows-x86_64"),
    "windows-arm64": ("Windows, on Arm", [".exe"], ".exe", "windows-aarch64"),
    "linux-amd64": ("Linux, on x64", [".deb", ".rpm"], None, None),
    "linux-arm64": ("Linux, on Arm", [".deb", ".rpm"], None, None),
}
# An Ed25519 key as PKCS #8 has it, before its 32 bytes.
SECRET, PUBLIC = bytes.fromhex("302e020100300506032b657004220420"), bytes.fromhex("302a300506032b6570032100")
TEST = SECRET + hashlib.sha256(b"The test key of CYFR's updates. It is no secret, and no release trusts it.").digest()
# Its public half, which a build says on systems whose OpenSSL is another.
TEST_TRUSTED = "dW50cnVzdGVkIGNvbW1lbnQ6IHRoZSBrZXkgb2YgQ1lGUidzIHVwZGF0ZXMKUldRSjZGZENxTW9GVTJ0N1Y1Y1pYbFR0aGQ3K0ppNFk5VXR4QUhudmxJV0I1cDdVSFZNWXMrcEUK"
# Whom the certificate names that Windows' signing is tried with.
TRIAL = b"A trial of the signing of CYFR"


class Refused(Exception):
    pass


def openssl(*args, **files):
    """Runs openssl with each file's bytes in a file of its own, named {name}."""
    with tempfile.TemporaryDirectory() as folder:
        paths = {}
        for name, data in files.items():
            paths[name] = Path(folder, name)
            paths[name].touch(0o600)
            paths[name].write_bytes(data)
        return subprocess.run(["openssl", *(arg.format(**paths) for arg in args)], capture_output=True)


def public_half(key):
    """The public key of a secret one, as the updater reads it."""
    said = openssl("pkey", "-in", "{key}", "-pubout", "-outform", "DER", key=key)
    if said.returncode or not said.stdout.startswith(PUBLIC) or len(said.stdout) != len(PUBLIC) + 32:
        raise Refused("the key of the updates is no Ed25519 key")
    half = said.stdout[len(PUBLIC):]
    return encoded("untrusted comment: the key of CYFR's updates", b"Ed" + hashlib.blake2b(half, digest_size=8).digest() + half)


def encoded(*lines):
    text = "".join((line if isinstance(line, str) else base64.b64encode(line).decode()) + "\n" for line in lines)
    return base64.b64encode(text.encode()).decode()


def digest(path):
    summed = hashlib.blake2b()
    with open(path, "rb") as file:
        while part := file.read(1 << 20):
            summed.update(part)
    return summed.digest()


def sign(key, path, version):
    """The signature of a file, and that it is of this version."""
    def signed(data):
        said = openssl("pkeyutl", "-sign", "-inkey", "{key}", "-rawin", "-in", "{data}", key=key, data=data)
        if said.returncode or len(said.stdout) != 64:
            raise Refused(f"{path.name} was not signed: {said.stderr.decode(errors='replace').strip()}")
        return said.stdout

    comment, made = f"file:{path.name}\tversion:{version}", signed(digest(path))
    held = base64.b64decode(base64.b64decode(public_half(key)).splitlines()[1])[2:10]
    return encoded("untrusted comment: a signature of CYFR's updates", b"ED" + held + made, f"trusted comment: {comment}", signed(made + comment.encode()))


def verify(public, path, version, signature):
    """Refuses a signature that the app would, and one of another version."""
    key = base64.b64decode(base64.b64decode(public).splitlines()[1])
    try:
        _, made, comment, whole = base64.b64decode(signature).decode().splitlines()
        made, comment, whole = base64.b64decode(made), comment.removeprefix("trusted comment: "), base64.b64decode(whole)
    except (TypeError, ValueError):
        raise Refused(f"the signature of {path.name} is none")
    for data, over in ((digest(path), made[10:]), (made[10:] + comment.encode(), whole)):
        said = openssl("pkeyutl", "-verify", "-pubin", "-inkey", "{key}", "-rawin", "-in", "{data}", "-sigfile", "{over}", key=PUBLIC + key[10:], data=data, over=over)
        if said.returncode or made[:2] != b"ED" or made[2:10] != key[2:10]:
            raise Refused(f"the signature of {path.name} is not the updates' key's")
    if comment != f"file:{path.name}\tversion:{version}":
        raise Refused(f"the signature of {path.name} is of {comment!r}")


def version():
    return subprocess.run([ROOT / "scripts/release/version.sh"], check=True, capture_output=True, text=True).stdout.strip()


def for_release():
    said = os.environ.get("FOR_RELEASE", "false")
    if said not in ("true", "false"):
        raise Refused(f"FOR_RELEASE is {said!r}, neither true nor false")
    return said == "true"


def trusted():
    """The public key an app that is compiled here trusts."""
    if not for_release():
        return TEST_TRUSTED
    try:
        key = (PACKAGE / "updates.pub").read_text().strip()
    except FileNotFoundError:
        raise Refused("a release has no key of its own for its updates yet: scripts/release/app.py new-key makes it")
    if key == TEST_TRUSTED:
        raise Refused("apps/prism/package/updates.pub is the test key's, which no release trusts")
    return key


def released():
    """Why a release has the app for a system, True, or has it not, in words."""
    def once(pairs):
        if len(dict(pairs)) != len(pairs):
            raise Refused("released.json names a system twice")
        return dict(pairs)

    said = json.loads((PACKAGE / "released.json").read_text(), object_pairs_hook=once)
    if list(said) != list(SYSTEMS) or not all(why is True or isinstance(why, str) and why.strip() for why in said.values()):
        raise Refused(f"released.json has to say of each of {', '.join(SYSTEMS)}, in that order, true or why it is left out")
    return said


def carried():
    """The systems that FOLDER has."""
    systems = [system for system, why in released().items() if why is True or not for_release()]
    if not systems:
        raise Refused("a release has the desktop app, and released.json leaves out every system")
    return systems


def windows_signature(path):
    """The signature in a program for Windows, empty where it has none."""
    data = path.read_bytes()
    start = struct.unpack_from("<I", data, 0x3C)[0] + 24
    where, size = struct.unpack_from("<II", data, start + {0x10B: 96, 0x20B: 112}[struct.unpack_from("<H", data, start)[0]] + 4 * 8)
    return data[where:where + size]


def named(system, of):
    """What a release has for a system: each file by its ending."""
    _, installed, update, _ = SYSTEMS[system]
    return {ending: f"CYFR-{of}-{system}{ending}" for ending in dict.fromkeys([*installed, *filter(None, [update])])}


def latest(of, signatures):
    """What the app reads an update from: Tauri's updater has the form of it."""
    platforms = {}
    for system, signature in signatures.items():
        _, _, update, target = SYSTEMS[system]
        platforms[target] = {"signature": signature, "url": f"{DOWNLOADS}/{of}/{named(system, of)[update]}"}
    return json.dumps({"version": of, "platforms": platforms}, indent=2) + "\n"


def set_out(packages, folder):
    of, key = version(), os.environ.get("UPDATES_KEY", "").encode() if for_release() else TEST
    if public_half(key) != trusted():
        raise Refused("UPDATES_KEY is not the other half of apps/prism/package/updates.pub")
    folder.mkdir()
    signatures = {}
    for system in carried():
        there = sorted(it.name for it in (packages / f"cyfr-{system}").iterdir())
        for ending, name in named(system, of).items():
            found = [it for it in there if it.endswith(ending)]
            if len(found) != 1:
                raise Refused(f"cyfr-{system} has {len(found)} files that end in {ending}, not one")
            there.remove(found[0])
            shutil.copyfile(packages / f"cyfr-{system}" / found[0], folder / name)
            if ending == SYSTEMS[system][2]:
                signatures[system] = sign(key, folder / name, of)
        if there:
            raise Refused(f"cyfr-{system} has {', '.join(there)}, which is no package of it")
    (folder / "latest.json").write_text(latest(of, signatures))


def held(folder):
    of, signatures = version(), {}
    want = {"latest.json", *(name for system in carried() for name in named(system, of).values())}
    apart = want ^ {it.name for it in folder.iterdir()}
    if apart:
        raise Refused(f"{', '.join(sorted(apart))}: in the folder, or in what a release is to have, and not in both")
    said = (folder / "latest.json").read_text()
    for system in carried():
        _, _, update, target = SYSTEMS[system]
        if update:
            name = named(system, of)[update]
            try:
                signatures[system] = json.loads(said)["platforms"][target]["signature"]
            except (KeyError, TypeError, ValueError):
                raise Refused(f"latest.json has no signature of {name}")
            verify(trusted(), folder / name, of, signatures[system])
            if for_release() and name.endswith(".exe") and TRIAL in windows_signature(folder / name):
                raise Refused(f"{name} is signed by the certificate of the trial")
    if said != latest(of, signatures):
        raise Refused(f"latest.json is not of {of} and these packages")


def note(folder):
    of, said = version(), released()
    print("## The CYFR app\n")
    for system, (name, installed, _, _) in SYSTEMS.items():
        files = [named(system, of)[ending] for ending in installed]
        if not (folder / files[0]).exists():
            print(f"- **{name}:** not in this release. {said[system]}")
            continue
        unsigned = files[0].endswith(".exe") and not windows_signature(folder / files[0])
        print(f"- **{name}:** {' or '.join(f'`{it}`' for it in files)}" + (". It is not signed yet, so Windows warns you before it opens it." if unsigned else ""))


def new_key(file):
    if file.exists() or (PACKAGE / "updates.pub").exists():
        raise Refused("there is a key already, and an app that is out trusts no other")
    said = openssl("genpkey", "-algorithm", "ed25519")
    if said.returncode:
        raise Refused(said.stderr.decode(errors="replace").strip())
    file.touch(0o600)
    file.write_bytes(said.stdout)
    (PACKAGE / "updates.pub").write_text(public_half(said.stdout) + "\n")


def main(argv):
    match argv:
        case ["released"]:
            trusted()
            print("\n".join(carried()))
        case ["trusts"]:
            print(trusted())
        case ["set-out", packages, folder]:
            set_out(Path(packages), Path(folder))
        case ["held", folder]:
            held(Path(folder))
        case ["note", folder]:
            note(Path(folder))
        case ["new-key", file]:
            new_key(Path(file))
        case _:
            print(__doc__, file=sys.stderr)
            return 64
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Refused as why:
        sys.exit(f"refused: {why}")
