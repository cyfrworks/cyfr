#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""K7 and K8 inside the container run-hosting-bench.sh starts:

    python3 -I bench.py run --settle SECONDS --wakes N [--stand-in]
    python3 -I bench.py close HOME

run proves of the homes there, and stops at the first that does not hold:

- Closed, no process is of any home. Opened, each home is two: a cyfrd and a
  teller, all of them different users, each home's two in a group no other is
  in, with no capability, no way to gain one and an empty environment.
- As those users: each reads its own folder and neither reads the other's or
  a neighbour's, nor takes the other's socket away or reaches a neighbour's.
- Each hostname answers, from its own home where that is the stand-in, which
  says which it is.
- Idle, the homes still are the processes that answered (K7: measure.py rss,
  for the cyfrds, the tellers and hostd). Closed, no process of any is left.
- The first home, closed before every request, answers it (K8: measure.py
  wake), and was opened as often as it was asked.

close asks hostd to close HOME, and is what K8 puts it to sleep with. It ends
once no process of it is left, or with 1 when it did not drain cleanly.
"""
import argparse, errno, http.client, json, os, socket, stat, subprocess, sys, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.dont_write_bytecode = True
from measure import OverUnix  # noqa: E402

ADMIN, PORT = "/run/hostd/admin.sock", 4001


def proved(what, held, detail=""):
    if not held:
        sys.exit(f"FAIL: {what}: {detail}")
    print(f"ok: {what}", flush=True)


def operator(method, path):
    """hostd's status, once it did what was asked."""
    hostd = OverUnix(ADMIN, timeout=120)
    hostd.request(method, f"/_admin/{path}")
    answer = hostd.getresponse()
    text = answer.read().decode()
    if answer.status != 200:
        sys.exit(f"hostd answered {path} with {answer.status}: {text}")
    return json.loads(text)


def ask(host):
    home = http.client.HTTPConnection("127.0.0.1", PORT, timeout=60)
    home.request("GET", "/", headers={"Host": host})
    answer = home.getresponse()
    return answer.status, answer.read()


def measure(*command):
    done = subprocess.run([sys.executable, "-I", HERE.parent / "measure.py", *map(str, command)])
    if done.returncode:
        sys.exit(f"FAIL: measure.py {command[0]} exited {done.returncode}")


def processes_of(users):
    """Every process, a zombie too, that runs as one of the users."""
    found = []
    for folder in Path("/proc").iterdir():
        if folder.name.isdigit():
            try:
                if folder.stat().st_uid in users or users & set(identity(folder.name)["Uid"]):
                    found.append(int(folder.name))
            except (FileNotFoundError, ProcessLookupError):
                pass  # It has ended since.
    return found


def identity(pid):
    """What the kernel says a process runs as."""
    lines = (line.split(":", 1) for line in Path(f"/proc/{pid}/status").read_text().splitlines())
    said = {name: value.split() for name, value in lines}
    return {"Uid": [int(uid) for uid in said["Uid"]], "Gid": [int(gid) for gid in said["Gid"]], "Groups": said["Groups"],
            "Caps": {said[name][0] for name in ("CapInh", "CapPrm", "CapEff", "CapAmb")}, "NoNewPrivs": said["NoNewPrivs"]}


def as_user(user, group, attempts):
    """What each attempt comes to as the user, in the group alone: the name of
    the error it is refused with, or None."""
    reads, writes = os.pipe()
    child = os.fork()
    if child == 0:
        os.setgroups([])
        os.setresgid(group, group, group)
        os.setresuid(user, user, user)
        came = []
        for attempt, *args in attempts:
            try:
                attempt(*args)
                came.append(None)
            except OSError as why:
                came.append(errno.errorcode[why.errno])
        os.write(writes, json.dumps(came).encode())
        os._exit(0)
    os.close(writes)
    with os.fdopen(reads) as pipe:
        text = pipe.read()
    os.waitpid(child, 0)
    return json.loads(text)


def reach(path):
    with socket.socket(socket.AF_UNIX) as end:
        end.connect(str(path))


def folders(homes):
    for home in homes:
        place, owners = Path(home["place"]), (home["uid_cyfrd"], home["uid_teller"], 0)
        wanted = {place: (0, 0, 0o711)} | {
            place / name: (owner, home["home_gid"], mode) for name, owner, mode in zip(("home", "teller", "run"), owners, (0o700, 0o700, 0o1770))}
        found = {path: (at.st_uid, at.st_gid, stat.S_IMODE(at.st_mode)) for path in wanted for at in [path.lstat()]}
        if found != wanted:
            sys.exit(f"FAIL: the folders of {home['host']} are {found} and not {wanted}")
    proved(f"{len(homes)} homes have three folders each: home/ and teller/ 0700, run/ 1770 and root's", True)


def identities(homes):
    users, groups = set(), set()
    for home in homes:
        for program in ("cyfrd", "teller"):
            user, group, pid = home[f"uid_{program}"], home["home_gid"], home[program]
            wanted = {"Uid": [user] * 4, "Gid": [group] * 4, "Groups": [], "Caps": {"0" * 16}, "NoNewPrivs": ["1"]}
            if identity(pid) != wanted or Path(f"/proc/{pid}/environ").read_bytes():
                sys.exit(f"FAIL: the {program} of {home['host']} runs as {identity(pid)} and not {wanted}, or was given variables")
            users.add(user)
            groups.add(group)
    proved(f"{2 * len(homes)} processes are {len(users)} users in {len(groups)} groups, with no capability, no new privileges and no variable",
           len(users) == 2 * len(homes) and len(groups) == len(homes) and not users & groups, (users, groups))


def attempts_of(program, home, neighbour):
    """What the program's user tries, and the error each is to be refused
    with, None where it is not. An only home has no neighbour."""
    place = Path(home["place"])
    own, other, theirs = {"cyfrd": ("home", "teller", "teller.sock"), "teller": ("teller", "home", "http.sock")}[program]
    attempts = {
        f"reads {own}/": (None, os.listdir, place / own),
        "reads run/": (None, os.listdir, place / "run"),
        f"reads {other}/": ("EACCES", os.listdir, place / other),
        f"removes {theirs}": ("EPERM", os.unlink, place / "run" / theirs),
        "lists the homes": ("EACCES", os.listdir, place.parent),
    }
    if neighbour:
        next_door = Path(neighbour["place"])
        attempts |= {f"reads a neighbour's {name}/": ("EACCES", os.listdir, next_door / name) for name in ("home", "teller", "run")}
        attempts["reaches a neighbour's teller"] = ("EACCES", reach, next_door / "run/teller.sock")
        attempts["reaches a neighbour's home"] = ("EACCES", reach, next_door / "run/http.sock")
    return attempts


def isolation(homes):
    asked = 0
    neighbours = homes[1:] + homes[:1] if len(homes) > 1 else [None]
    for home, neighbour in zip(homes, neighbours):
        for program in ("cyfrd", "teller"):
            attempts = attempts_of(program, home, neighbour)
            came = as_user(home[f"uid_{program}"], home["home_gid"], [attempt[1:] for attempt in attempts.values()])
            for (what, (wanted, *_)), got in zip(attempts.items(), came):
                if got != wanted:
                    sys.exit(f"FAIL: the {program} user of {home['host']} {what}: {got or 'done'}, not {wanted or 'done'}")
            asked += len(attempts)
    others = "neither the other's nor a neighbour's" if len(homes) > 1 else "not the other's"
    proved(f"each user reads its own folder and {others}: {asked} attempts came to what they should", True)


def nothing_runs(homes, when):
    users = {home[f"uid_{program}"] for home in homes for program in ("cyfrd", "teller")}
    left = processes_of(users)
    proved(f"{when}, no process is of any home, and so no memory", not left and all(home["state"] == "closed" and "cyfrd" not in home for home in homes), (left, homes))


def run(args):
    for _ in range(200):
        if Path(ADMIN).exists():
            break
        time.sleep(0.05)
    homes = operator("GET", "status")["homes"]
    folders(homes)
    nothing_runs(homes, "Before any is asked for")

    opened = operator("POST", "open-all")
    homes = opened["homes"]
    proved(f"{len(homes)} homes are open at once", all(home["state"] == "open" for home in homes), homes)
    for home in homes:
        status, body = ask(home["host"])
        if status != 200 or args.stand_in and json.loads(body)["home_id"] != home["home_id"]:
            sys.exit(f"FAIL: {home['host']} was answered {status}: {body[:300]}")
    proved(f"{len(homes)} hostnames answer" + (", each from its own home" if args.stand_in else ""), True)
    identities(homes)
    isolation(homes)

    print(f"\nK7: {len(homes)} open homes, idle for {args.settle} s", flush=True)
    time.sleep(args.settle)
    settled = operator("GET", "status")
    if [home["cyfrd"] for home in settled["homes"]] != [home["cyfrd"] for home in homes] or not all(home.get("teller") for home in settled["homes"]):
        sys.exit(f"FAIL: a home did not stay as it was: {settled}")
    for what, pids in (("cyfrd, whose budget it is", [home["cyfrd"] for home in settled["homes"]]),
                       ("cyfr-teller", [home["teller"] for home in settled["homes"]]), ("cyfr-hostd", [settled["pid"]])):
        print(f"\n{what}:", flush=True)
        measure("rss", *pids)
    print(flush=True)
    homes = operator("POST", "close-all")["homes"]
    nothing_runs(homes, "Closed again")

    first = homes[0]
    print(f"\nK8: {first['host']}, closed before each request", flush=True)
    close = f"python3 -I {HERE / 'bench.py'} close {first['home_id']}"
    measure("wake", "--url", f"http://127.0.0.1:{PORT}/", "--host", first["host"], "--sleep", close, "-n", args.wakes)
    homes = operator("POST", "close-all")["homes"]
    proved(f"it was opened {args.wakes} times", homes[0]["generation"] - first["generation"] == args.wakes, homes[0])
    nothing_runs(homes, "In the end")


def main():
    parser = argparse.ArgumentParser(prog="bench.py")
    commands = parser.add_subparsers(required=True)
    running = commands.add_parser("run")
    running.add_argument("--settle", type=int, required=True)
    running.add_argument("--wakes", type=int, required=True)
    running.add_argument("--stand-in", action="store_true")
    running.set_defaults(handler=run)
    closing = commands.add_parser("close")
    closing.add_argument("home")
    closing.set_defaults(handler=lambda args: operator("POST", f"close/{args.home}"))
    args = parser.parse_args()
    args.handler(args)


if __name__ == "__main__":
    main()
