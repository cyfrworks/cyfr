#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The schema of a release, kept with it for the ones that come after.

    schema-archive.py make TREE VERSION IMAGE FINGERPRINT ARCHIVE
    schema-archive.py read TREE VERSION ARCHIVE IMAGE

ARCHIVE is a .tar.gz of two files:

    schema.json   the release, its schema_fingerprint, the home the database is
                  of, and each migration in the order they are applied in: its
                  domain, its number, its path and the SHA-256 of its file
    home.db       the database that the release's cyfrd made with them. It is of
                  a home that nobody ever had: it holds a setup link's digest,
                  whose link was told to nobody, and no person's rows

`make` has IMAGE, the release VERSION's home, make the database, and writes the
archive once three say the same: the database, the checkout TREE, and
FINGERPRINT, which release.json has.

`read` is for a later tree and its image, once ARCHIVE is known to be the one of
the release VERSION (scripts/ci/last-schema.sh). A migration that shipped never
changes, so each one in ARCHIVE has to be in TREE as it was; and IMAGE's cyfrd
opens the database, applies what is new and finds it whole, and has the
migrations then that a home has which it makes itself.

What a container writes is on a volume that goes with it, and no container has a
network. Needs Docker. Exit 0, 1 when something does not hold, 64 on usage.
"""

import contextlib
import hashlib
import io
import json
import os
import pathlib
import re
import sqlite3
import subprocess
import sys
import tarfile
import tempfile

# A home's id, in the form every one has.
HOME = "a" * 16
FOLDER = "/srv/cyfr/home"
# cyfrd's user, whose alone what is in its folder has to be (Dockerfile).
CYFRD = 10001
NAMES = ["schema.json", "home.db"]
# What a run of a queue's names all it makes by, which its end takes away.
RUN = os.environ.get("PROOF_RUN_PREFIX", "")


class Refused(Exception):
    pass


def fingerprint(migrations):
    """What `cyfrd admin schema` answers of these (arca::schema_fingerprint)."""
    lines = (f"{it['domain']}\n{it['number']}\nsha256:{it['sha256']}\n" for it in migrations)
    return hashlib.sha256("".join(lines).encode()).hexdigest()


def folder_of(domain):
    """Where the migrations of a domain are: Arca's own are beside its code."""
    crate = domain.removesuffix("_").replace("_", "-")
    return "crates/arca/src/schema" if domain == "arca_" else f"crates/{crate}/migrations"


def in_tree(tree, domain, number):
    """The file of the domain's migration by that number, or None."""
    found = sorted((pathlib.Path(tree) / folder_of(domain)).glob(f"{number:04}_*.sql"))
    return found[0] if len(found) == 1 else None


def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def recorded(database):
    """The rows of `migrations`, in the order they were applied in."""
    try:
        with contextlib.closing(sqlite3.connect(f"file:{database}?mode=ro&immutable=1", uri=True)) as db:
            whole = db.execute("PRAGMA integrity_check").fetchone()[0]
            rows = db.execute("SELECT domain, number, digest, release FROM migrations ORDER BY rowid").fetchall()
    except sqlite3.Error as why:
        raise Refused(f"the database does not read: {why}")
    if whole != "ok" or not rows:
        raise Refused(f"the database is not whole, or has no migration: {whole}")
    return rows


class Home:
    """A home's folder on a volume, and what an image's cyfrd does with it."""

    def __init__(self, image):
        self.image = image
        self.name = f"{RUN}cyfr-schema-{os.getpid()}-{os.urandom(4).hex()}"

    def __enter__(self):
        return self

    def __exit__(self, *_):
        for what in (["rm", "--force", self.name], ["volume", "rm", "--force", self.name]):
            subprocess.run(["docker", *what], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def admin(self, what, *given, files=()):
        """What `cyfrd admin WHAT` says, once `files` are in the folder."""
        subprocess.run(["docker", "rm", "--force", self.name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        run(["docker", "create", "--name", self.name, "--network", "none", "--read-only", "--cap-drop", "ALL",
             "--volume", f"{self.name}:{FOLDER}", "--entrypoint", "/usr/local/bin/cyfrd", self.image, "admin", what, *given])
        if files:
            packed = io.BytesIO()
            with tarfile.open(fileobj=packed, mode="w") as tar:
                for name, mode, data in files:
                    its = tarfile.TarInfo(name)
                    its.uid = its.gid = CYFRD
                    its.mode, its.size = mode, len(data)
                    tar.addfile(its, io.BytesIO(data))
            run(["docker", "cp", "--archive", "-", f"{self.name}:{FOLDER}"], packed.getvalue())
        return run(["docker", "start", "--attach", self.name]).decode()

    def opens(self, database=None):
        """Has the home opened by whoever changes it while nobody serves it,
        which makes a database where there is none, and applies to one that is
        there what it has not had. The setup link it prints is told to nobody."""
        description = {
            "version": 1, "home_id": HOME, "folder": FOLDER, "teller": "/run/cyfr/teller.sock", "directory": "https://cyfr.run",
            "listeners": {"loopback": {"bind": "127.0.0.1:4000", "hosts": ["localhost"]}},
            "prism": "/usr/share/cyfr/prism", "seed": "/usr/share/cyfr/seed"}
        files = [("home.json", 0o400, json.dumps(description).encode())]
        if database is not None:
            files.append(("home.db", 0o600, database))
        self.admin("setup-link", "--description", f"{FOLDER}/home.json", files=files)

    def database(self, to):
        """Its database, once cyfrd has ended and with it the journal."""
        with tarfile.open(fileobj=io.BytesIO(run(["docker", "cp", f"{self.name}:{FOLDER}", "-"]))) as tar:
            held = {pathlib.PurePath(it.name).name: it for it in tar if it.isfile()}
            if "home.db" not in held or "home.db-wal" in held:
                raise Refused(f"{self.image}'s cyfrd left {sorted(held)}, not one whole database")
            to.write_bytes(tar.extractfile(held["home.db"]).read())


def run(command, given=None):
    done = subprocess.run(command, input=given, capture_output=True)
    if done.returncode != 0:
        raise Refused(f"{' '.join(command[:2])} ended with {done.returncode}: {done.stderr.decode(errors='replace').strip()}")
    return done.stdout


def pack(archive, said, database):
    """The two files, everybody's to read and of no user of here."""
    with open(archive, "wb") as out, contextlib.closing(tarfile.open(fileobj=out, mode="w:gz", format=tarfile.USTAR_FORMAT)) as tar:
        for name, data in zip(NAMES, [json.dumps(said, indent=2).encode() + b"\n", database]):
            its = tarfile.TarInfo(name)
            its.mode, its.size = 0o644, len(data)
            tar.addfile(its, io.BytesIO(data))


def made(image, database):
    """The migrations of a home that `image` makes, whose file `database` is then."""
    with Home(image) as home:
        home.opens()
        home.database(database)
    return recorded(database)


def make(tree, version, image, wanted, archive):
    with tempfile.TemporaryDirectory(prefix=RUN + "cyfr-schema.") as work:
        database, migrations = pathlib.Path(work) / "home.db", []
        for domain, number, its, release in made(image, database):
            file = in_tree(tree, domain, number)
            if file is None or f"sha256:{digest(file)}" != its:
                raise Refused(f"{image} is made with a migration {number} of {domain} that is not the checkout's")
            if release != version:
                raise Refused(f"{image} is of {release}, not of {version}")
            migrations.append({"domain": domain, "number": number, "path": str(file.relative_to(tree)), "sha256": its.removeprefix("sha256:")})
        for domain in {it["domain"] for it in migrations}:
            files = {str(file.relative_to(tree)) for file in (pathlib.Path(tree) / folder_of(domain)).glob("*.sql")}
            if more := files - {it["path"] for it in migrations}:
                raise Refused(f"{image} is made without {sorted(more)}, which the checkout has")
        if fingerprint(migrations) != wanted:
            raise Refused(f"the migrations of {image} come to the schema {fingerprint(migrations)}, not to {wanted}")
        said = {"version": version, "schema_fingerprint": wanted, "home_id": HOME, "migrations": migrations}
        pack(archive, said, database.read_bytes())
    print(f"{archive} has the schema {wanted[:12]} of {version}: {len(migrations)} migrations and the database they make")


def read(tree, version, archive, image):
    try:
        with tarfile.open(archive, "r:gz") as tar:
            held = {it.name: tar.extractfile(it).read() for it in tar if it.isfile()}
        if list(held) != NAMES:
            raise Refused(f"it holds {list(held)}, not {NAMES}")
        said = json.loads(held["schema.json"])
        migrations = said["migrations"]
        if said["version"] != version:
            raise Refused(f"{archive} is of the release {said['version']}, not of {version}")
        rows = [(it["domain"], it["number"], f"sha256:{it['sha256']}", version) for it in migrations]
        if said["home_id"] != HOME or fingerprint(migrations) != said["schema_fingerprint"]:
            raise Refused("its migrations do not come to its schema, or its home is another")
    except (OSError, tarfile.TarError, ValueError, KeyError, TypeError) as why:
        raise Refused(f"{archive} is no archive of a schema: {why!r}")
    with tempfile.TemporaryDirectory(prefix=RUN + "cyfr-schema.") as work, Home(image) as home:
        database = pathlib.Path(work) / "home.db"
        database.write_bytes(held["home.db"])
        if recorded(database) != rows:
            raise Refused(f"the database in {archive} had other migrations than its schema.json says")
        for it in migrations:
            file = pathlib.Path(tree) / it["path"]
            if in_tree(tree, it["domain"], it["number"]) != file or digest(file) != it["sha256"]:
                raise Refused(f"{it['path']} is not as {version} shipped it, and a home of {version} cannot be opened: add another migration")
        home.opens(held["home.db"])
        home.admin("check", "--description", f"{FOLDER}/home.json")
        home.database(database)
        # One that is applied later comes after those that were there.
        has = {row[:3] for row in recorded(database)}
        fresh = made(image, database)
        if has != {row[:3] for row in fresh}:
            raise Refused(f"a home of {version} has other migrations once {image} opened it than one that {image} makes")
    came = len(fresh) - len(migrations)
    print(f"a home of {version} opens on this tree: its {len(migrations)} migrations are as they shipped, {came} came after, and it is whole")


def main(args):
    if len(args) == 6 and args[0] == "make" and re.fullmatch("[0-9a-f]{64}", args[4]):
        does = make
    elif len(args) == 5 and args[0] == "read":
        does = read
    else:
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 64
    try:
        does(*args[1:])
    except Refused as why:
        print(f"::error::{why}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
