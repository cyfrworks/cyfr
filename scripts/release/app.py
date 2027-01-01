#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What a release has of the desktop app (apps/prism/), and the key by which
the app knows an update of it.

    python3 -I scripts/release/app.py systems
        Prints the systems it is made for here, as lists of processors that
        desktop.yml reads: macos=[...], windows=[...], linux=[...]. And what those
        alone need: dial=[...], by which each kind of them reaches a CYFR, and
        homes=[...], the processors of the homes that they are proved at. Refuses
        a version that not every system puts in the same order.
    python3 -I scripts/release/app.py names SYSTEM
        Prints what each file of a system is called, a line each.
    python3 -I scripts/release/app.py files
        Prints what each file of it here is called, latest.json among them.
    python3 -I scripts/release/app.py trusts
        Prints the public key that an app compiled here trusts.
    python3 -I scripts/release/app.py packed FOLDER
        Refuses a folder that has not exactly the packages of those systems.
    python3 -I scripts/release/app.py sign FOLDER
        Signs what an update is, and writes latest.json, by which the app
        updates.
    python3 -I scripts/release/app.py held FOLDER
        Refuses a folder that `sign` has not made so here, by no secret.
    python3 -I scripts/release/app.py note FOLDER
        Prints what the release's note says of it: a line for each file, with
        the computers it is for.
    python3 -I scripts/release/app.py new-key FILE
        Makes the release's own key: its secret half in FILE, its public one
        in the tree.

apps/prism/package/released.json is the one place that says which systems a
release has the app for. What it leaves out, it says the reason of, and the
release's note says so too. A release has it for one system at the least.

An app updates to what the key it was compiled with has signed. Where
FOR_RELEASE is `true` in the environment, that is the release's own key: its
public half is apps/prism/package/updates.pub, and `sign` has its secret one
from UPDATES_KEY, which is a secret of the GitHub environment `signing` and is
never one of the repository's, whose every branch could read it. The systems
are those that released.json lets in. Anywhere else it is the test key, which
anybody can make from the words below, every system is made, and each file says
in its name that it is a test's. The test key is never taken for the release's.

What each file is called, for the app that looks for it too, is said in
contracts/vectors/app_packages.json, for one version.

The signatures are minisign's, as the app's updater reads them, and OpenSSL
makes and verifies what is in them.

Exit 0, 1 when something is not as it has to be, 64 on usage.
"""
import base64, hashlib, json, os, re, shutil, struct, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
PACKAGE = ROOT / "apps/prism/package"
NAMES = json.loads((ROOT / "contracts/vectors/app_packages.json").read_text())
# Each system the app is for, by the processor as a person knows it, and what
# each file that it is installed from is for, with the oldest that takes it
# (architecture/modules/prism.md §4.15). On Linux that one is a row of
# desktop.yml's linux-check.
SYSTEMS = {
    "macos-arm64": "with Apple silicon, not Intel",
    "windows-x64": "on most PCs (Intel or AMD)",
    "windows-arm64": "on an Arm processor",
    "linux-amd64": "on most PCs (Intel or AMD)",
    "linux-arm64": "on an Arm processor",
}
FILES = {".dmg": "Mac, macOS 14 or later", ".exe": "Windows", ".deb": "Ubuntu 24.04 or later and Debian 13 or later", ".rpm": "Fedora 44 or later"}
# A version that the app, which goes by SemVer, and the packages' systems, dpkg
# and RPM, put in the same place among all the others that are so. Most others
# are not: 0.5.0-alpha10 is later than 0.5.0-alpha2 to dpkg, and earlier to
# SemVer, and a person would be offered an update that their system calls older.
IN_ORDER = re.compile(r"\d+\.\d+\.\d+(-(alpha|beta|rc)\.\d+)?")
# An Ed25519 key as PKCS #8 has it, and its public half as SPKI does, before the
# 32 bytes of each.
PKCS8, SPKI = bytes.fromhex("302e020100300506032b657004220420"), bytes.fromhex("302a300506032b6570032100")
TEST = PKCS8 + hashlib.sha256(b"The test key of CYFR's updates. It is no secret, and no release trusts it.").digest()
# Its public half, which a build says on systems whose OpenSSL is another.
TEST_PUBLIC = "dW50cnVzdGVkIGNvbW1lbnQ6IHRoZSBrZXkgb2YgQ1lGUidzIHVwZGF0ZXMKUldRSjZGZENxTW9GVTJ0N1Y1Y1pYbFR0aGQ3K0ppNFk5VXR4QUhudmxJV0I1cDdVSFZNWXMrcEUK"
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
    if said.returncode or not said.stdout.startswith(SPKI) or len(said.stdout) != len(SPKI) + 32:
        raise Refused("the key of the updates is no Ed25519 key")
    half = said.stdout[len(SPKI):]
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
        said = openssl("pkeyutl", "-verify", "-pubin", "-inkey", "{key}", "-rawin", "-in", "{data}", "-sigfile", "{over}", key=SPKI + key[10:], data=data, over=over)
        if said.returncode or made[:2] != b"ED" or made[2:10] != key[2:10]:
            raise Refused(f"the signature of {path.name} is not the updates' key's")
    if comment != f"file:{path.name}\tversion:{version}":
        raise Refused(f"the signature of {path.name} is of {comment!r}")


def declared():
    # By the shell that is first on the path: Windows starts no script by
    # itself, and has a shell of its own that is another.
    return subprocess.run([shutil.which("bash"), "scripts/release/version.sh"], cwd=ROOT, check=True, capture_output=True, text=True).stdout.strip()


def version():
    """The version in the names, which a test's is not a release's in."""
    return declared() if for_release() else f"{declared()}-test"


def for_release():
    said = os.environ.get("FOR_RELEASE", "false")
    if said not in ("true", "false"):
        raise Refused(f"FOR_RELEASE is {said!r}, neither true nor false")
    return said == "true"


def public_key():
    """The public key an app that is compiled here trusts."""
    if not for_release():
        return TEST_PUBLIC
    try:
        key = (PACKAGE / "updates.pub").read_text().strip()
    except FileNotFoundError:
        raise Refused("a release has no key of its own for its updates yet: scripts/release/app.py new-key makes it")
    if key == TEST_PUBLIC:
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


def systems():
    """What desktop.yml makes the app for, and what it makes for those: nothing
    that is for a system that is left out, which could hold the others back."""
    public_key()
    if not IN_ORDER.fullmatch(of := declared()):
        raise Refused(f"{of} is not in the same place among the versions to every system: a pre-release is MAJOR.MINOR.PATCH-alpha.N, -beta.N or -rc.N")
    its = {kind: [system.partition("-")[2] for system in carried() if system.startswith(f"{kind}-")] for kind in ("macos", "windows", "linux")}
    its["dial"] = [{"kind": kind, "systems": " ".join(f"{kind}-{processor}" for processor in of)} for kind, of in its.items() if of]
    its["homes"] = sorted({"arm64" if system.endswith("arm64") else "amd64" for system in carried()})
    return its


def windows_signature(path):
    """The signature in a program for Windows, empty where it has none."""
    data = path.read_bytes()
    try:
        start = struct.unpack_from("<I", data, 0x3C)[0] + 24
        where, size = struct.unpack_from("<II", data, start + {0x10B: 96, 0x20B: 112}[struct.unpack_from("<H", data, start)[0]] + 4 * 8)
    except (struct.error, KeyError):
        raise Refused(f"{path.name} is no program for Windows")
    return data[where:where + size]


def named(system, of):
    """What a release has for a system: the files it is installed from, and the
    ones an update is, by what latest.json calls each."""
    its = next(it for it in NAMES["systems"] if it["system"] == system)
    now = lambda name: name.replace(NAMES["version"], of)
    return [now(name) for name in its["installed"]], {target: now(name) for target, name in its["updates"].items()}


def every(system, of):
    installed, updates = named(system, of)
    return list(dict.fromkeys([*installed, *updates.values()]))


def latest(of, signatures):
    """What the app reads an update from: Tauri's updater has the form of it."""
    updates = {target: name for system in carried() for target, name in named(system, of)[1].items()}
    platforms = {target: {"signature": signatures[name], "url": f"{NAMES['downloads']}/{of}/{name}"} for target, name in updates.items()}
    return json.dumps({"version": of, "platforms": platforms}, indent=2) + "\n"


def packages():
    """Each package of this version, of every system that is carried."""
    return [name for system in carried() for name in every(system, version())]


def packed(folder, *more):
    """Refuses what is not the packages of this version, and those alone."""
    want = {*more, *packages()}
    apart = want ^ {it.name for it in folder.iterdir()}
    if apart:
        raise Refused(f"{', '.join(sorted(apart))}: in the folder, or in what a release is to have, and not in both")
    for name in want:
        if name.endswith(".exe") and TRIAL in windows_signature(folder / name) and for_release():
            raise Refused(f"{name} is signed by the certificate of the trial")


def sign_updates(folder):
    key = os.environ.get("UPDATES_KEY", "").encode() if for_release() else TEST
    if public_half(key) != public_key():
        raise Refused("UPDATES_KEY is not the other half of apps/prism/package/updates.pub")
    packed(folder)
    of = version()
    updates = [name for system in carried() for name in named(system, of)[1].values()]
    (folder / "latest.json").write_text(latest(of, {name: sign(key, folder / name, of) for name in updates}))


def held(folder):
    of, signatures = version(), {}
    packed(folder, "latest.json")
    said = (folder / "latest.json").read_text()
    for system in carried():
        for target, name in named(system, of)[1].items():
            try:
                signatures[name] = json.loads(said)["platforms"][target]["signature"]
            except (KeyError, TypeError, ValueError):
                raise Refused(f"latest.json has no signature of {name}")
            verify(public_key(), folder / name, of, signatures[name])
    if said != latest(of, signatures):
        raise Refused(f"latest.json is not of {of} and these packages")


def note(folder):
    of, said = version(), released()
    print("## The CYFR app\n" if for_release() else "## A test of the CYFR app\n\nIt is no release, and never updates itself to one.\n")
    for system, processor in SYSTEMS.items():
        for file in named(system, of)[0]:
            path = folder / file
            has = f"`{file}`" if path.exists() else f"not in this release. {said[system]}"
            unsigned = path.exists() and path.suffix == ".exe" and not windows_signature(path)
            print(f"- **{FILES[path.suffix]}, {processor}:** {has}" + (". It is not signed yet, so Windows warns you before it opens it." if unsigned else ""))
    if any((folder / file).exists() for system in SYSTEMS for file in named(system, of)[0] if file.endswith(".exe")):
        print("\nA few computers with Windows 10 need Microsoft Edge WebView2 first. The installer says so there, and opens Microsoft's page for it.")
    print("\nAnywhere else, open your CYFR in a browser. It needs no app.")


def new_key(file):
    if file.exists() or (PACKAGE / "updates.pub").exists():
        raise Refused("there is a key already, and an app that is out trusts no other")
    said = openssl("genpkey", "-algorithm", "ed25519")
    if said.returncode:
        raise Refused(said.stderr.decode(errors="replace").strip())
    file.touch(0o600)
    file.write_bytes(said.stdout)
    (PACKAGE / "updates.pub").write_text(public_half(said.stdout) + "\n")
    print(f"""{file} is the secret half. Keep a copy that is on no computer: an app that is out
trusts no other key. At GitHub it is a secret of the environment signing alone:
  gh secret set UPDATES_KEY --env signing <{file}
apps/prism/package/updates.pub is the public half, and goes to main.""")


def main(argv):
    match argv:
        case ["systems"]:
            for name, of in systems().items():
                print(f"{name}={json.dumps(of)}")
        case ["names", system] if system in SYSTEMS:
            print("\n".join(every(system, version())))
        case ["files"]:
            print("\n".join([*packages(), "latest.json"]))
        case ["trusts"]:
            print(public_key())
        case ["packed", folder]:
            packed(Path(folder))
        case ["sign", folder]:
            sign_updates(Path(folder))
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
