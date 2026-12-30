#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""One Locus container serves the three roles, each apart and bounded as its container was.

Run as docker-compose.yml's locus service behind its guard, with the file of
one home (compose.backends.yml, compose.roles.yml), and driven by requests
signed as CYFR signs them and, the runtime, over the stream the proof's home
makes to it:

- The image carries no Erlang runtime: no BEAM, no epmd and no release
  under its root.
- The container turns healthy, which the image's probe (apps/locus/health.sh)
  says only once every role answers; a run of the runtime completes, a build
  of the builds role succeeds and a program of the backends role answers.
- Each role is a process of its own user, in namespaces of its own: no two
  roles, and no role and the container, share a pid, IPC, mount, network or
  user namespace. A role's process, cyfr-locus's own `role NAME`, serves its
  own port alone; its view of the files holds its own run folder and no
  other role's, no home root, no kept homes' root and not the folder of
  homes; its environment holds neither the home's secret nor a key made of
  it.
- From a build and from a program, another role's environment, processes,
  IPC objects, port, homes and run folder are each out of reach; a runner
  has no network at all (tests/locus-runtime-image/runners.py).
- Each role's live process runs in its role's leaf, outside the pool's
  work, and is held to its service's bounds, read from its own group up: no
  memory bound and no swap, one processor of the runtime's, half of one of
  the builds' (the backends' have no processor bound).
- At the shipped settings work is bounded at the machine's memory less
  compose's reserve and share, and rest at that less the floor's memory
  (contracts/vectors/locus_pool.json), the container having no limit of its
  own.
- On a machine with no memory for work (the reserve the whole machine's),
  work and rest are bounded at 0 and the container still turns healthy, its
  three roles running and answering, and stays so.
- A program's session is over within 5 seconds of its home's file being
  gone or saying another secret, whatever its lease, and runs again once the
  file is back.
- A role killed starts again alone: the other two keep their processes and
  a program's session keeps running; the container started again serves
  all three.
- A slow startup Rust probe ends the builds role. Its next start reports
  Rust without a health request starting another probe.
- The builds and the backends role each serve their own report on the pool
  wire under the pool key the home has at that role and refuse the other's,
  and the runtime answers its home over the stream: the three reports name one keeper boot, each holds its role's kinds alone and
  each counter once, the run under its athanor and the program under its
  owner's athanor and row. A role killed and started again reports under
  the same boot every counter it had, with a rev and totals no smaller, and
  a program opened after the backends' restart takes a rev past every one
  before it; the container started again, its keeper with it, reports
  under another boot.

A request on a role's channel naming another role's pool, spawn, place or
home is refused by the keeper itself, and a role's environment holds its
own variables alone, as the keeper's tests prove
(apps/locus/keeper/internal/serve/roles_linux_test.go,
TestARoleNamesOnlyItsOwn, and config_test.go,
TestRoleEnvironHoldsTheRolesOwnAndNothingOfAnothers): no client of this
suite holds a role's channel, and a role's environment is not readable
from outside its space.

It serves nothing on the host's port 4000 (every role's port is published
on a loopback port of Docker's choosing) and reaches no cyfr.run: the
runtime's home is a control plane on this machine, and no program
fetches anything.

Prerequisites: harness.py's. Usage: tests/locus-backends-image/roles.py IMAGE
"""

import importlib.util
import json
import os
import re
import secrets
import sys
import time

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from harness import (  # noqa: E402
    GUARD, KEPT_ROOT, RELEASE, ROOT, SERVICE, Stack, eventually, expect, owner_of, post, probe, require_docker, run,
    wait_healthy, wire_json,
)
import imagesuite  # noqa: E402
from kept_home import sh  # noqa: E402

with open(os.path.join(ROOT, "contracts", "vectors", "locus_roles.json"), encoding="utf-8") as _roles:
    ROLES = {role["name"]: role for role in json.load(_roles)["roles"]}


def load(name, path):
    """A suite module of another directory, under a name of its own: each image suite has its own `stack`."""
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.path.insert(0, os.path.dirname(path))
    spec.loader.exec_module(module)
    return module


builder = load("builder_stack", os.path.join(ROOT, "tests", "builder-image", "stack.py"))
plane_module = load("runtime_control_plane", os.path.join(ROOT, "tests", "locus-runtime-image", "control_plane.py"))

# The roles a home asks at their own ports, each under its own key of the home: the runtime is asked over the home's
# stream.
ASKED = ("builds", "backends")
OWNER = owner_of("roles")
SERVICE_ID = "wrk_roles"
ECHO = os.path.join(ROOT, "tests", "wasm", "echo.wasm")
ECHO_REF = "r:local.echo:0.1.0"
# Each role's process's bounds in its leaf, outside the pool's work: no
# memory bound, no swap, and its service's share of the role's processors as
# cgroup v2's `cpu.max` reads them (the lesser of half the role's
# LOCUS_<ROLE>_CPU_LIMIT and one processor for the runtime, the floor's role,
# half of one for the builds; the backends' have none).
BOUNDS = {
    "runtime": ("max", "0", "100000 100000"),
    "builds": ("max", "0", "50000 100000"),
    "backends": ("max", "0", "max 100000"),
}
# What a build and a program try of the other roles, from their own spaces,
# each printing `<what>:<answer>`: the other roles' run folders, homes and the
# kept root, the role processes and their environments, IPC objects, and each role's
# port at Locus's address. Beside each its positive control, what the same read
# finds of the space's own: its home listed, its own processes' command lines
# and environments read, and the three IPC tables' headers.
REACH = (
    'if ls -A "$HOME" >/dev/null 2>&1; then echo "own:listed"; else echo "own:refused"; fi\n'
    "for p in " + " ".join([role["run_dir"] for role in ROLES.values()] + [role["home_root"] for role in ROLES.values()]
                           + [ROLES["backends"]["kept_root"]]) + "; do\n"
    '  if ls -A "$p" >/dev/null 2>&1; then echo "path $p:listed"; else echo "path $p:refused"; fi\n'
    "done\n"
    'echo "roles:$(for f in /proc/[0-9]*/cmdline; do tr "\\0" " " 2>/dev/null < "$f"; echo; done '
    '| grep -c "cyfr-locus rol[e] ")"\n'
    "echo \"settings:$(cat /proc/[0-9]*/environ 2>/dev/null | tr '\\0' '\\n' | grep -cE '^(LOCUS|KEEPER)_')\"\n"
    "echo \"ipc:$(cat /proc/sysvipc/shm /proc/sysvipc/sem /proc/sysvipc/msg 2>/dev/null | grep -vc '^ *key')\"\n"
    'echo "cmdlines:$(for f in /proc/[0-9]*/cmdline; do tr "\\0" " " 2>/dev/null < "$f"; echo; done | grep -c .)"\n'
    "echo \"environ:$(cat /proc/[0-9]*/environ 2>/dev/null | tr '\\0' '\\n' | grep -c .)\"\n"
    "echo \"ipc_headers:$(cat /proc/sysvipc/shm /proc/sysvipc/sem /proc/sysvipc/msg 2>/dev/null | grep -c '^ *key')\"\n"
    "for port in " + " ".join(str(role["port"]) for role in ROLES.values()) + "; do\n"
    f'  if curl -s -o /dev/null --max-time 3 "http://{RELEASE["service"]}:$port/"; then echo "port $port:reached"; '
    'else echo "port $port:refused"; fi\n'
    "done\n"
)


class RolesStack(Stack):
    """The backends suite's stack for the home `plane` is, every role's port published."""

    overlays = (os.path.join(HERE, "compose.roles.yml"),)

    def __init__(self, project, image, plane):
        super().__init__(project, image, homes=[imagesuite.Home(plane.home, plane.root)])
        self.plane = plane

    def up(self):
        super().up()
        public = eventually(self.folder.public, "Locus to say who it is", timeout_s=60)
        self.plane.join(self.port("runtime").removeprefix("http://"), public)

    def env(self, **extra):
        return super().env(**{
            "LOCUS_RUNTIME_SERVICE_ID": SERVICE_ID,
            **extra,
        })

    def port(self, role):
        scheme = "https" if role == "builds" else "http"
        return f"{scheme}://" + self.compose("port", GUARD, str(ROLES[role]["port"])).stdout.strip().splitlines()[0]

    def role_pids(self):
        """The role processes, by role, each under the role's uid: cyfr-locus's own `role NAME`
        (`imagesuite.self_role`), which the backends overlay starts for every role."""
        uids = {role["uid"]: name for name, role in ROLES.items()}
        return {uids[p["uids"][0]]: p["pid"] for p in self.processes() if p["uids"][0] in uids
                and imagesuite.self_role(p["cmd"], uids[p["uids"][0]])}

    def healthy(self, timeout_s=180):
        def health():
            state = run("docker", "inspect", "--format", "{{.State.Health.Status}}", self.container, check=False)
            return state.stdout.strip() == "healthy"
        return eventually(health, "the container to be healthy", timeout_s=timeout_s)


NAMESPACES = ("pid", "ipc", "mnt", "net", "user")


def test_no_erlang(stack):
    """The image carries no Erlang runtime: every role is cyfr-locus's own, and nothing of a release is left. The
    observer searches, as root, what no role's user may read. Its word is printed only after a search that ended
    well, and the observer's own status is read, so a search that failed, saying anything or nothing, fails the
    proof rather than hiding a release from it."""
    found = stack.observe("find / -xdev \\( -name beam.smp -o -name epmd -o -name 'erts-*' \\) -print -quit 2>&1 && "
                          "{ if [ -e /app ]; then echo /app; fi; echo searched; }")
    expect(found.returncode == 0 and found.stdout.split() == ["searched"],
           "the image holds no BEAM, no epmd, no Erlang runtime and no /app", [found.returncode, found.stdout, found.stderr])


def namespaces(stack, pid):
    """Process `pid`'s namespaces by name, each its link's identity (`net:[4026532123]`): one readlink of the five
    links that must succeed and print each identity, or the proof fails naming what was not read."""
    out = imagesuite.read_output(stack.exec("readlink " + " ".join(f"/proc/{pid}/ns/{ns}" for ns in NAMESPACES)),
                                 f"the namespaces of {pid}").split()
    read = dict(zip(NAMESPACES, out))
    unread = [ns for ns in NAMESPACES if not re.fullmatch(rf"{ns}:\[[0-9]+\]", read.get(ns, ""))]
    if unread or len(out) != len(NAMESPACES):
        sys.exit(f"FAIL: the {', '.join(unread) or 'five'} namespace(s) of {pid} were not read: {out}")
    return read


def test_apart(stack, pids):
    """Each role process in namespaces of its own, told no key and seeing its own run folder alone."""
    own = namespaces(stack, "self")
    seen = {name: namespaces(stack, pid) for name, pid in pids.items()}
    for ns in NAMESPACES:
        values = [own[ns]] + [seen[name][ns] for name in ROLES]
        expect(len(set(values)) == len(values), f"no two roles, and no role and the container, share a {ns} namespace",
               {"container": own[ns], **{name: seen[name][ns] for name in ROLES}})
    for name, pid in pids.items():
        role = ROLES[name]
        user = imagesuite.read_output(stack.exec(f"stat -c %u /proc/{pid}"), f"{name}'s uid").strip()
        expect(user == str(role["uid"]), f"the {name} role runs as {role['user']}", user)
        # What the keeper told it is there to be read, by the observer alone, and no word of the home is among it: a
        # role asks its keeper for the one key it has of a home, and the keeper alone reads a home's file.
        environ = imagesuite.read_output(stack.observe(f"tr '\\0' '\\n' < /proc/{pid}/environ"), f"{name}'s environment")
        expect(f"KEEPER_RUN_DIR={role['run_dir']}" in environ.split("\n")
               and not any(word in environ for asked in ASKED for word in stack.home.unseen(asked)),
               f"the {name} role is started with its own settings, and with no secret or key of the home's",
               re.findall(r"^[A-Z_]+", environ, re.M))
        # It listens on its own port alone. Its namespace's table is read from outside.
        listening = imagesuite.read_output(
            stack.exec(f"awk '$4 == \"0A\" {{print $2}}' /proc/{pid}/net/tcp /proc/{pid}/net/tcp6"), f"{name}'s sockets")
        ports = sorted({int(address.rsplit(":", 1)[1], 16) for address in listening.split()
                        if not address.startswith("0B00007F:")})
        expect(ports == [role["port"]], f"the {name} role serves its own port, {role['port']}, and no other role's",
               listening)
        mounts = imagesuite.read_output(stack.exec(f"cat /proc/{pid}/mountinfo"), f"{name}'s mounts")
        points = {line.split()[4] for line in mounts.splitlines()}
        others = [ROLES[other]["run_dir"] for other in ROLES if other != name]
        held = [path for path in others + [ROLES[o]["home_root"] for o in ROLES] + [KEPT_ROOT, imagesuite.LocusFolder.PATH]
                if path in points]
        expect(role["run_dir"] in points and held == [],
               f"the {name} role sees its own run folder and no other role's, no home root, no kept root and no folder of homes",
               sorted(points))


def reach_lines(text):
    return dict(line.rsplit(":", 1) for line in text.splitlines() if ":" in line)


def judge_reach(where, got, own):
    """`got` from a spawn of the role `own`, which sees its own home under its role's home root and nothing else."""
    expect(got.get("own") == "listed" and int(got.get("cmdlines") or 0) >= 1 and int(got.get("environ") or 0) >= 1
           and got.get("ipc_headers") == "3",
           f"from {where}, the reads find the space's own: its home, its processes and environments, the IPC tables", got)
    paths = {key: value for key, value in got.items() if key.startswith("path ")}
    others = {key: value for key, value in paths.items() if key != f"path {ROLES[own]['home_root']}"}
    expect(len(paths) == 7 and all(value == "refused" for value in others.values()),
           f"from {where}, no role's run folder, no other role's home root and no kept root is reachable", got)
    expect(got.get("roles") == "0" and got.get("settings") == "0",
           f"from {where}, no role's process and nothing of a role's environment is in sight", got)
    expect(got.get("ipc") == "0", f"from {where}, no IPC object of another is in sight", got)
    ports = {key: value for key, value in got.items() if key.startswith("port ")}
    expect(len(ports) == 3 and all(value == "refused" for value in ports.values()),
           f"from {where}, no role's port is reached", got)


def test_reach(stack, c):
    ran = sh(c, OWNER, REACH, program="scratch")
    judge_reach("a program", reach_lines(ran["stdout"]), "backends")
    b = builder.Stack.__new__(builder.Stack)
    b.base, b.home = stack.port("builds"), stack.home
    status, answer = b.build(builder.tincture(f"mkdir -p dist\n{{ {REACH} }} > dist/index.html\n"), "javascript", "tincture")
    expect(status == 200, "a build of the builds role succeeds", builder.brief(answer))
    judge_reach("a build", reach_lines(builder.output_file(answer, "index.html") or ""), "builds")


def counted_build(stack):
    """A build of the builds role that lasts past the keeper's readings, so its role has a counter: test_reach's ends
    before any reading."""
    b = builder.Stack.__new__(builder.Stack)
    b.base, b.home = stack.port("builds"), stack.home
    status, answer = b.build(builder.tincture("sleep 4\nmkdir -p dist\necho counted > dist/index.html\n"),
                             "javascript", "tincture", athanor_id="ath_roles-build")
    expect(status == 200, "a build that lasts a few seconds succeeds", builder.brief(answer))
    eventually(lambda: [k for k in reports(stack)["builds"][1] if k.get("athanor") == "ath_roles-build"],
               "the builds role to count the build", timeout_s=30)


def test_run(stack, plane):
    status = eventually(lambda: (lambda s: s if s[0] == 200 else None)(plane.status()),
                        "the runtime to answer a status over its home's stream", timeout_s=90)
    boot = status[1]["ok"]["boot"]
    with open(ECHO, "rb") as f:
        attempt = plane.mint(boot, ECHO_REF, f.read(), {"function": "compute", "args": {"input": "one"}}, "ath_roles", 30_000)
    expect(plane.start(attempt)[1] == {"v": 5, "ok": True}, "a run starts in the runtime role")
    complete = plane.wait_seen("complete", attempt["execution_id"], 90)[0]
    expect(complete["args"]["outcome"]["output"] == "one", "the run completes with echo's answer, its input", complete)


def effective_bounds(chain):
    """A process's bounds from its group's chain, its own group first: each memory file's least value and the
    processors' least share, as the kernel holds the process to them, in cgroup v2's own words."""
    def least(file):
        values = [int(entry[file]) for entry in chain if entry[file] != "max"]
        return str(min(values)) if values else "max"
    cpus = [entry["cpu.max"] for entry in chain if not entry["cpu.max"].startswith("max")]
    cpu = min(cpus, key=lambda v: int(v.split()[0]) / int(v.split()[1])) if cpus else "max 100000"
    return [least("memory.max"), least("memory.swap.max"), cpu]


def test_bounds(stack, pids):
    """Each role's live process is in its role's leaf, outside the pool's work, and the bounds the kernel holds that
    process to, read from its own group up to the container's, are its service's: no memory bound, no swap, and its
    share of the role's processors."""
    files = ("memory.max", "memory.swap.max", "cpu.max")
    for name, want in BOUNDS.items():
        # Its own group, then each group up to the container's, at most eight.
        # Each limit is a required reading in every group up to the container's own, where the keeper refuses to
        # boot without them: a file that does not read is `unread` and fails, never the unlimited it expects.
        script = (f"g=$(sed -n 's/^0:://p' /proc/{pids[name]}/cgroup); echo \"$g\"; d=/sys/fs/cgroup${{g%/}}\n"
                  "for _ in 1 2 3 4 5 6 7 8; do for f in " + " ".join(files) + "; do\n"
                  "  v=$(cat \"$d/$f\" 2>/dev/null) || v=unread\n"
                  "  printf '%s=%s;' \"$f\" \"$v\"; done; echo\n"
                  "  [ \"$d\" = /sys/fs/cgroup ] && break; d=$(dirname \"$d\"); done")
        lines = imagesuite.read_output(stack.exec(script), f"{name}'s process's groups").strip().split("\n")
        group, chain = lines[0], [dict(kv.split("=", 1) for kv in line.strip(";").split(";")) for line in lines[1:]]
        for depth, entry in enumerate(chain):
            for file in files:
                limit = r"max [0-9]+|[0-9]+ [0-9]+" if file == "cpu.max" else r"max|[0-9]+"
                imagesuite.required(entry.get(file), limit, f"{file} of {name}'s group {depth} above its own")
        leaf = imagesuite.service_leaf(ROLES[name]).removeprefix(imagesuite.CGROUP)
        expect(group == leaf, f"the {name} role's process runs in the {name} role's leaf, {leaf}", group)
        expect(effective_bounds(chain) == list(want),
               f"the {name} role's process is held to its service's bounds: memory {want[0]}, swap {want[1]}, "
               f"cpu {want[2]}", [group, chain])


def test_restart_alone(stack, c, victim):
    before = stack.role_pids()
    session = c.mcp(OWNER, "scratch", key="steady")
    steady = session.call("whoami", {})
    expect(steady[0] == 200, "a program's session runs before a role is killed", steady)
    imagesuite.kill_role(stack, before.get(victim), f"the {victim} role killed")
    after = eventually(lambda: (lambda p: p if p.get(victim) not in (None, before[victim]) else None)(stack.role_pids()),
                       f"the {victim} role to start again", timeout_s=60)
    for name in ROLES:
        if name != victim:
            expect(after[name] == before[name], f"killing the {victim} role leaves the {name} role's process", [before, after])
    stack.healthy()
    # The container's health is read every ten seconds: the backends' own
    # answer says the role started again listens, and the image's probe that
    # every role answers again, the one started again among them, before
    # anything asks it more.
    wait_healthy(stack.base)
    stack.answering(f"the {victim} role started again")
    if victim != "backends":
        again = c.mcp(OWNER, "scratch", key="steady").call("whoami", {})
        expect(again[0] == 200 and json.loads(again[1]["result"]["content"][0]["text"])["pid"]
               == json.loads(steady[1]["result"]["content"][0]["text"])["pid"],
               f"a program's session keeps running while the {victim} role starts again", [steady, again])
    return after


def test_builds_probe_recovers(image):
    stack = Stack("builds-probe-recovery", image)
    override = os.path.join(stack.project_dir, "compose.probe.yml")
    script = os.path.join(stack.project_dir, "rustc")
    attempts = ROLES["builds"]["run_dir"] + "/probe-attempts"
    stack.overlays = (RolesStack.overlays[0], override)
    try:
        with open(override, "w", encoding="utf-8") as handle:
            handle.write("""services:
  locus:
    healthcheck:
      disable: true
    volumes:
      - ./rustc:/probe-tools/rustc:ro
    environment:
      PATH: /probe-tools:/usr/local/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
""")
        with open(script, "w", encoding="utf-8") as handle:
            handle.write(f"""#!/bin/sh
set -eu
if [ ! -e {attempts} ]; then
    echo first >{attempts}
    exec /bin/sleep 90
fi
answer=$(/usr/local/cargo/bin/rustc "$@")
echo ready >>{attempts}
printf '%s\\n' "$answer"
""")
        os.chmod(script, 0o755)
        stack.up()

        def probes():
            return stack.observe(f"cat {attempts}").stdout.splitlines()

        eventually(lambda: probes() == ["first", "ready"],
                   "the keeper to restart builds and finish its second Rust probe", timeout_s=65)
        expect("the Rust toolchain probe did not complete: context deadline exceeded" in stack.logs(),
               "the first builds role failed startup at its probe deadline")
        at = stack.compose("port", GUARD, str(ROLES["builds"]["port"])).stdout.strip().splitlines()[0]
        url = "https://" + at + builder.ROUTES["health"]
        for _ in range(2):
            status, answer, _ = post(url, {"Content-Type": "application/json"},
                                     wire_json({"version": builder.VERSION}), timeout=5)
            expect(status == 200 and answer["toolchains"]["rust"]["available"],
                   "the restarted builds role reports Rust available", answer)
        expect(probes() == ["first", "ready"], "health requests do not probe again")
    finally:
        stack.down()


def test_home_gone(stack, c, plane):
    """A program's session, whose lease has long to run, is over within 5 seconds of its home's file being gone, and
    none is opened from then on. With the file back the home has its programs again, and those are over as soon where
    the file says another secret."""
    def sessions():
        role = ROLES["backends"]
        return [p for p in stack.processes() if role["first_uid"] <= p["uids"][0] <= role["last_uid"]]
    held = c.mcp(OWNER, "scratch", key="held")
    expect(held.call("whoami", {})[0] == 200 and sessions(), "a program's session runs while its home is known", sessions())
    def over(what):
        began = time.monotonic()
        eventually(lambda: not sessions(), f"the session to be over once {what}", timeout_s=30)
        took = time.monotonic() - began
        expect(took <= 5, f"it is over {took:.1f} s after {what}, within 5 s", took)
    stack.folder.forgets(plane.home)
    over("its home's file is gone")
    refused = c.mcp(OWNER, "scratch", key="refused").call("whoami", {})
    expect(refused[0] != 200 and not sessions(), "no program of a home that is known no more is started", refused)
    stack.folder.knows(plane.home, plane.root.hex())
    # The home greets the role and tells it of its programs again, as one that is opened anew.
    back = stack.controller(generation=2)
    expect(back.hello()[0] == 200 and back.sync(OWNER, [probe("scratch")])[0] == 200
           and back.mcp(OWNER, "scratch", key="back").call("whoami", {})[0] == 200 and sessions(),
           "a program of the home runs again once its file is back", sessions())
    stack.folder.knows(plane.home, secrets.token_hex(32))
    over("the only home's file says another secret")
    stack.folder.knows(plane.home, plane.root.hex())


def serving(stack):
    """The stack up with all three roles: healthy by the image's probe, the backends role greeted and its owner
    synced. Answers the controller."""
    stack.up()
    stack.healthy()
    expect(imagesuite.read_output(stack.exec("locus-health && echo answered"), "the image's probe").strip() == "answered",
           "the image's probe answers for all three roles")
    c = stack.controller()
    expect(c.hello()[0] == 200, "the backends role is greeted")
    status, answer, _ = c.sync(OWNER, [probe("scratch"), probe(home="kept")])
    expect(status == 200, "an owner of a pooled and a kept program is synced", answer)
    return c


def reports(stack):
    """Each role's report to the home, read whole: {role: (boot, counters)}."""
    asks = {role: imagesuite.pool_asks(stack.port(role), role, stack.home) for role in ASKED}
    return {role: imagesuite.pool_reports(ask, role) for role, ask in {"runtime": stack.plane.pool, **asks}.items()}


def test_reports(stack):
    read = reports(stack)
    boots = {boot for boot, _ in read.values()}
    expect(len(boots) == 1, "the three roles' reports name one keeper boot", boots)
    runs = [c for c in read["runtime"][1] if c["kind"] == "run" and c.get("athanor") == stack.plane.id("ath_roles")]
    expect(len(runs) == 1, "the runtime reports the run once, under its athanor", read["runtime"][1])
    programs = [c for c in read["backends"][1]
                if (c.get("athanor"), c.get("subject")) == (OWNER["athanor"], OWNER["server"])]
    expect(len(programs) == 1 and programs[0]["kind"] == "program",
           "the backends report the program once, under its owner's athanor and row", read["backends"][1])
    for role in ASKED:
        imagesuite.pool_refuses_others(stack.port(role), role, stack.home)
    return read


def last_rev(counters):
    return max((c["rev"] for c in counters), default=0)


# What a counter only gains: its time, its use, its processor time, its peak and its kills.
GAINED = ("mib_ms", "measured_ms", "cpu_ms", "peak_bytes", "cap", "machine", "either")


def kept_on(before, after, role):
    """A role started again reports under the same boot every counter it had, with a rev and totals no smaller."""
    (boot, old), (again, new) = before, after
    expect(again == boot, f"the {role} role started again reports under the same boot", [boot, again])
    by_key = {(c["day"], c.get("athanor"), c["kind"], c.get("subject")): c for c in new}
    for counter in old:
        now = by_key.get((counter["day"], counter.get("athanor"), counter["kind"], counter.get("subject")))
        expect(now is not None and now["rev"] >= counter["rev"] and all(now[k] >= counter[k] for k in GAINED),
               f"the {role} role started again still counts {counter['kind']} of {counter.get('athanor')}, "
               "with a rev and totals no smaller", [counter, now])


def mem_total(stack):
    """The machine's memory, in bytes, as the container's /proc/meminfo reads it."""
    out = imagesuite.read_output(stack.exec("awk '$1 == \"MemTotal:\" {print $2}' /proc/meminfo"), "MemTotal").strip()
    expect(out.isdigit(), "/proc/meminfo names the machine's memory", out)
    return int(out) * 1024


def compose_default(name):
    """The default docker-compose.yml gives the locus service's variable name, `${name:-<default>}`."""
    source = imagesuite.COMPOSE_FILE
    with open(source) as compose:
        found = re.findall(r"- " + name + r"=\$\{" + name + r":-([0-9]+)\}", compose.read())
    expect(len(found) == 1, f"{source} gives {name} one default", found)
    return int(found[0])


def test_pool_bounds(stack):
    """At the shipped settings work is the machine's memory less the reserve and the share, the container having no
    limit of its own, and rest is work less the floor's memory, which the runtime role keeps."""
    with open(os.path.join(ROOT, "contracts", "vectors", "locus_pool.json")) as pool:
        floor = json.load(pool)["floor_bytes"]
    total = mem_total(stack)
    reserve, share = compose_default("LOCUS_CORE_RESERVE_BYTES"), compose_default("LOCUS_SERVICE_BYTES")
    container, work, rest = imagesuite.read_output(stack.exec(
        f"cat {imagesuite.CGROUP}/memory.max {imagesuite.CGROUP}/work/memory.max {imagesuite.CGROUP}/work/rest/memory.max"),
        "the pool's memory.max files").split()
    expect(container == "max", "the Locus container has no memory limit of its own", container)
    want = max(0, total - reserve - share)
    expect(work == str(want), f"work is the machine's {total} bytes less the reserve, {reserve}, and the share, {share}",
           {"work": work, "want": want})
    expect(rest == str(max(0, want - floor)), f"rest is work less the floor's {floor} bytes",
           {"rest": rest, "want": max(0, want - floor)})


def test_no_work(stack):
    """With the whole machine its reserve the pool holds no memory for work: every group is made before work's and
    rest's bounds of 0 are written, so the keeper boots, every role starts outside work, and the container turns
    healthy and stays so."""
    env = stack.env(LOCUS_CORE_RESERVE_BYTES=str(mem_total(stack)))
    stack.compose("up", "--detach", "--no-build", "--force-recreate", SERVICE, env=env)
    stack.container = stack.compose("ps", "--quiet", SERVICE, env=env).stdout.strip()
    stack.healthy()
    bounds = imagesuite.read_output(
        stack.exec(f"cat {imagesuite.CGROUP}/work/memory.max {imagesuite.CGROUP}/work/rest/memory.max"),
        "work's and rest's memory.max").split()
    expect(bounds == ["0", "0"], "with no memory for work, work and rest are bounded at 0", bounds)
    expect(sorted(stack.role_pids()) == sorted(ROLES), "every role runs at no work", stack.role_pids())
    for _ in range(30):
        state = run("docker", "inspect", "--format", "{{.State.Health.Status}}", stack.container, check=False)
        expect(state.stdout.strip() == "healthy", "the container stays healthy at no work", state.stdout)
        time.sleep(1)  # sleep-ok: the health probe's own interval is what this watches across


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: roles.py IMAGE")
    require_docker()
    test_builds_probe_recovers(sys.argv[1])
    plane = plane_module.ControlPlane(secrets.token_bytes(32), SERVICE_ID).serve()
    stack = RolesStack("locus-roles", sys.argv[1], plane)
    try:
        c = serving(stack)
        ran = sh(c, OWNER, "echo answered", program="scratch")
        expect(ran["stdout"] == "answered\n", "a program of the backends role answers", ran)
        pids = stack.role_pids()
        expect(sorted(pids) == sorted(ROLES), "one process runs for each role", pids)
        test_no_erlang(stack)
        test_pool_bounds(stack)
        test_apart(stack, pids)
        test_run(stack, plane)
        test_reports(stack)
        test_reach(stack, c)
        counted_build(stack)
        # Every role has counted by now: the build that lasts, the run, the
        # program and the floor's runner.
        before = reports(stack)
        expect(all(before[role][1] for role in ROLES), "every role has counters before its restart",
               {role: len(counters) for role, (_, counters) in before.items()})
        test_bounds(stack, pids)
        for victim in ("builds", "runtime", "backends"):
            test_restart_alone(stack, c, victim)
        after = reports(stack)
        for role in ROLES:
            kept_on(before[role], after[role], role)
        # A program opened after the backends' restart is counted on, its
        # rev past every rev before the restart.
        c = stack.controller()
        expect(c.hello()[0] == 200, "the backends role started again is greeted")
        status, answer, _ = c.sync(OWNER, [probe("scratch"), probe(home="kept")])
        expect(status == 200, "the owner is synced again", answer)
        expect(c.mcp(OWNER, "scratch", key="after").call("whoami", {})[0] == 200,
               "a program opens after the backends' restart")
        old = last_rev(after["backends"][1])
        eventually(lambda: [k for k in reports(stack)["backends"][1] if k["rev"] > old],
                   "a change of the backends' counters past every rev before its restart", timeout_s=30)
        test_home_gone(stack, c, plane)
        run("docker", "restart", stack.container)
        stack.published()
        stack.healthy()
        expect(sorted(stack.role_pids()) == sorted(ROLES), "the container started again runs every role",
               stack.role_pids())
        again = eventually(lambda: (lambda r: r if all(r[role][1] for role in ("runtime",)) else None)(reports(stack)),
                           "the keeper started again to count", timeout_s=60)
        expect(len({boot for boot, _ in again.values()}) == 1
               and next(iter(again.values()))[0] != next(iter(before.values()))[0],
               "the keeper started again reports under another boot, the same for every role",
               {role: boot for role, (boot, _) in again.items()})
        test_no_work(stack)
    finally:
        stack.down()
        plane.stop()


if __name__ == "__main__":
    main()
