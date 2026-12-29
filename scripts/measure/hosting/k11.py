#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""One home's own Locus, started, timed and weighed for measure-k11.sh.

The stack is tests/locus-runtime-image's: docker-compose.yml's services with
the image named, the guard's port published on the loopback and a stand-in for
the home. It is given the other two roles' keys beside the home's file, so
every role runs, and each setting that compose file asks for at
what the runtime takes when nobody sets it. No device is given it, as on a
machine that runs no VM: an idle home has none of those either.

Each start is from nothing but the image, whose files the machine has read
before, and its times count from `docker compose up`:

    guard     the guard is healthy, which Compose starts Locus on
    started   Locus's container runs
    answers   every role answers its health probe
    warm      and the runtime's floor of runners is up, each at its program
    healthy   Docker says so, whose probe comes round every few seconds

`warm` is the start's time. Idle, every process of both containers is read
from the machine's own /proc. The keeper puts each role, and the runners it
keeps warm, in a group of its own, and that group is what a process is counted
under. `private` is Private_Clean and Private_Dirty of smaps_rollup, as K7
counts it; `rss` counts a page as often as it is mapped, and `pss` divides it
among those that map it. `cgroup` is what the kernel charges the containers,
their tmpfs and its own structures with it.
"""
import argparse, json, re, secrets, statistics, sys, threading, time
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tests/locus-runtime-image"))
sys.dont_write_bytecode = True
import stack  # noqa: E402
from control_plane import ControlPlane  # noqa: E402
from imagesuite import FLOOR_RUNNERS, run  # noqa: E402

START_WITHIN = 120
MILESTONES = ("guard", "started", "answers", "warm", "healthy")
FIELDS = {"private": ("Private_Clean", "Private_Dirty"), "rss": ("Rss",), "pss": ("Pss",)}
# What a runner's group holds once it runs: its two stages and its program.
RUNNER = "/usr/local/bin/cyfr-runner"


class Locus(stack.Stack):
    """The whole of one home's: the runtime, the builds and the backends."""

    def __init__(self, image, plane):
        super().__init__("cyfr-k11", image, plane, idle_ttl_ms=900_000, watchdog_grace_ms=5_000, release_grace_ms=2_000)
        # Held while Compose starts it, and whether it is to be removed.
        self.making, self.removed = threading.Lock(), False
        self.keys = {name: secrets.token_hex(32) for name in ("CYFR_LOCUS_BUILDS_KEY", "CYFR_LOCUS_BACKENDS_KEY")}

    def env(self):
        return {**super().env(), **self.keys}

    def start_timed(self):
        """Starts it, and answers the seconds until each milestone."""
        self.known()
        began, wall = time.monotonic(), time.time()
        said = {}

        def make():
            with self.making:
                if not self.removed:
                    said.update(up=self.compose("up", "--detach", "--no-build", stack.COMPOSE_SERVICE, check=False))

        making = threading.Thread(target=make)
        making.start()
        times = {}

        def until(milestone, reached):
            while not reached():
                if time.monotonic() - began > START_WITHIN or said and said["up"].returncode:
                    sys.exit(f"FAIL: it never came to `{milestone}`: {said}\n{self.logs()}")
                time.sleep(0.02)
            times[milestone] = time.monotonic() - began

        def container(service):
            found = self.compose("ps", "--quiet", service, check=False).stdout.split()
            return found[0] if found else None

        def runs():
            self.container = self.container or container(stack.COMPOSE_SERVICE)
            return self.container and inspect(self.container)["State"]["Running"]

        until("started", runs)
        until("answers", lambda: run("docker", "exec", self.container, "locus-health", check=False).returncode == 0)
        self.guard = container(stack.GUARD)
        # The runtime says how many runners it has to its home alone.
        self.wait_listener()
        until("warm", self.is_warm)
        until("healthy", lambda: inspect(self.container)["State"]["Health"]["Status"] == "healthy")
        making.join()
        # These two happened before the machine was asked for them.
        checks = [check for check in inspect(self.guard)["State"]["Health"]["Log"] if check["ExitCode"] == 0]
        times["guard"] = instant(checks[0]["End"]) - wall
        times["started"] = instant(inspect(self.container)["State"]["StartedAt"]) - wall
        return {milestone: round(times[milestone], 3) for milestone in MILESTONES}

    def down(self):
        """Removes the stack, once nothing more is being made of it: Compose
        still starting it would make anew what is removed, and one that has
        yet to start never does. It is waited for and not killed, which would
        leave the engine to finish what it asked: it ends with the guard
        healthy or given up on, or as interrupted."""
        with self.making:
            self.removed = True
        super().down()

    def is_warm(self):
        """Every runner of the floor is counted, and runs its program: one is
        counted from its spawn."""
        counts = self.runners()
        if not counts or counts["fresh"] < FLOOR_RUNNERS:
            return False
        return sum(process["cmd"] == RUNNER for process in self.host_processes()) >= FLOOR_RUNNERS


def inspect(container):
    return json.loads(run("docker", "inspect", container).stdout)[0]


def instant(text):
    """Docker's, whose nanoseconds or zone may be of any length."""
    whole, fraction, zone = re.fullmatch(r"([^.]+?)(\.\d+)?(Z|[+-]\d\d:\d\d)", text).groups()
    return datetime.fromisoformat(whole + zone.replace("Z", "+00:00")).timestamp() + float(fraction or 0)


def cgroup(container):
    """The container's group in the machine's own tree."""
    first = Path(f"/proc/{inspect(container)['State']['Pid']}/cgroup").read_text().strip().removeprefix("0::")
    return Path("/sys/fs/cgroup" + first[: first.index(container) + len(container)] + (".scope" if ".scope" in first else ""))


def groups(locus):
    """What each process of the two containers is counted under, by its pid."""
    found = {}
    for container in (locus.guard, locus.container):
        top = cgroup(container)
        for listing in top.rglob("cgroup.procs"):
            where = listing.parent.relative_to(top).parts
            for pid in listing.read_text().split():
                if container == locus.guard:
                    found[int(pid)] = "guard"
                elif where[0] == "service":
                    found[int(pid)] = where[1]
                else:
                    found[int(pid)] = "warm floor"
    return found


def rollups(pids, reader):
    """Each process's smaps_rollup, in bytes, which takes the right to trace
    it, and its command line."""
    script = 'for p; do echo "pid $p"; tr "\\0" " " </proc/$p/cmdline; echo; cat /proc/$p/smaps_rollup || exit 1; done'
    text = run("docker", "run", "--rm", "--user", "0:0", "--network", "none", "--pid", "host", "--cap-drop", "ALL", "--cap-add", "SYS_PTRACE",
               "--security-opt", "apparmor=unconfined", reader, "sh", "-c", script, "sh", *map(str, pids)).stdout
    found = {}
    for part in re.split(r"^pid ", text, flags=re.M)[1:]:
        pid, command, *lines = part.split("\n")
        sizes = {name: 1024 * int(kilobytes) for name, kilobytes in re.findall(r"^(\w+): +(\d+) kB$", "\n".join(lines), re.M)}
        found[int(pid)] = {"command": command.strip()[:60], **{field: sum(sizes[name] for name in names) for field, names in FIELDS.items()}}
    if set(found) != set(pids):
        sys.exit(f"FAIL: of the processes {pids} only {sorted(found)} were read")
    return found


def weigh(locus, reader):
    under = groups(locus)
    if set(under.values()) != {"guard", "keeper", "runtime", "builds", "backends", "warm floor"}:
        sys.exit(f"FAIL: the stack's processes are of {sorted(set(under.values()))}")
    read = rollups(sorted(under), reader)
    if groups(locus) != under:
        sys.exit("FAIL: a process came or went while they were read")
    roles = {}
    for pid, role in sorted(under.items()):
        entry = roles.setdefault(role, {"processes": 0, **dict.fromkeys(FIELDS, 0)})
        entry["processes"] += 1
        for field in FIELDS:
            entry[field] += read[pid][field]
    total = {key: sum(role[key] for role in roles.values()) for key in ("processes", *FIELDS)}
    charged = {}
    for name, container in (("locus", locus.container), ("guard", locus.guard)):
        top = cgroup(container)
        counted = dict(line.split() for line in (top / "memory.stat").read_text().splitlines())
        charged[name] = {"current": int((top / "memory.current").read_text()), **{key: int(counted[key]) for key in ("anon", "file", "shmem", "kernel")}}
    return {"roles": roles, "total": total, "cgroup": charged, "processes": [{"pid": pid, "role": under[pid], **read[pid]} for pid in sorted(read)]}


def main():
    parser = argparse.ArgumentParser(prog="k11.py")
    parser.add_argument("--image", required=True)
    parser.add_argument("--reader", required=True)
    parser.add_argument("--runs", type=int, required=True)
    parser.add_argument("--settle", type=int, required=True)
    parser.add_argument("--json")
    args = parser.parse_args()

    # Pages shared with another container of the image would not count as this one's.
    others = run("docker", "ps", "--quiet", "--filter", f"ancestor={args.image}").stdout.split()
    if others:
        sys.exit(f"FAIL: {len(others)} containers of {args.image} run already, and would share its pages")
    starts, idle = [], None
    for number in range(1, args.runs + 1):
        plane = ControlPlane(secrets.token_bytes(32), stack.SERVICE).serve()
        locus = Locus(args.image, plane)
        try:
            starts.append(locus.start_timed())
            print(f"start {number}: " + ", ".join(f"{name} {seconds:.2f} s" for name, seconds in starts[-1].items()), flush=True)
            if number == args.runs:
                time.sleep(args.settle)
                idle = weigh(locus, args.reader)
        finally:
            locus.down()
            plane.stop()

    warm = [start["warm"] for start in starts]
    own = [start["warm"] - start["started"] for start in starts]
    print(f"\n{'idle':<12}{'processes':>10}" + "".join(f"{field + ' MB':>12}" for field in FIELDS))
    for role, entry in [*idle["roles"].items(), ("together", idle["total"])]:
        print(f"{role:<12}{entry['processes']:>10}" + "".join(f"{entry[field] / 1e6:>12.2f}" for field in FIELDS))
    for name, entry in idle["cgroup"].items():
        print(f"cgroup {name}: {entry['current'] / 1e6:.2f} MB charged, " + ", ".join(f"{key} {entry[key] / 1e6:.2f}" for key in ("anon", "file", "shmem", "kernel")))
    print(f"\nk11  one home's own Locus: {idle['total']['private'] / 1e6:.2f} MB private when idle, {idle['total']['rss'] / 1e6:.2f} MB rss; "
          f"warm {statistics.median(warm):.2f} s after `compose up` ({min(warm):.2f}-{max(warm):.2f}, {len(warm)} starts), "
          f"{statistics.median(own):.2f} s of it once its container runs")
    if args.json:
        Path(args.json).write_text(json.dumps({"metric": "k11", "image": args.image, "settle_seconds": args.settle, "starts": starts, "idle": idle}, indent=2) + "\n")


if __name__ == "__main__":
    main()
