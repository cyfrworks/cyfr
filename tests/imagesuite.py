# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What the image suites' three harnesses share.

tests/builder-image/stack.py, tests/locus-runtime-image/stack.py and
tests/locus-backends-image/harness.py each run the Locus image behind its
guard under docker compose, for a home of the suite's own, with all three of
its roles, and ask one of them. They share the command runner (`run`), the
teardown on a signal (`stop_on_signals`), the temporary directories removed
at exit (`temporary_directory`), the default bridge's gateway
(`bridge_gateway`), the reading of a guard's failure from its inspect record
(`guard_failed`), the bound the keeper sets on each kind of spawn
(`cap_bytes`), the settings that size the pool's work on this machine
(`work_settings`), a home and what each role knows it by (`Home`), the
folder a Locus has with its homes (`LocusFolder`), the pool wire a service
reports its role's use on (`pool_reports`, `pool_refuses_others`), and the
part of a compose stack that does not depend on the service (`Stack`: its
project name, its project directory holding docker-compose.yml and the
seccomp profiles it names, and `down`). What differs between them (compose
files, services, their logs) stays in each harness's own subclass.

Importing this module calls no Docker and binds nothing: CI's static job
imports the runtime harness on every change.
"""

import atexit
import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import signal
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

# Prefixed to every compose project and container of a run, and so to its
# project directory and network, for a host that tells one run's Docker
# objects from another's by name.
PROJECT_PREFIX = os.environ.get("PROOF_RUN_PREFIX", "")

# The name of this tree's AppArmor profile, which a Locus container runs
# under (docker-compose.yml's CYFR_LOCUS_APPARMOR): the file cyfr's package
# apparmor holds it in.
ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
with open(os.path.join(ROOT, "apps", "codex", "internal", "apparmor", "name")) as _name:
    APPARMOR = _name.read().strip()

# The seccomp profiles docker-compose.yml names, each by the name a folder of
# its own holds it under beside that file, at the path this tree tracks it: the
# keeper's, which Locus runs under, and the container profile, which its
# guard and every other service run under.
SECCOMP_PROFILES = {
    "keeper.seccomp.json": os.path.join(ROOT, "apps", "locus", "keeper", "seccomp", "keeper.json"),
    "container.seccomp.json": os.path.join(ROOT, "apps", "locus", "keeper", "seccomp", "container.json"),
}

# The stack the suites run.
COMPOSE_FILE = os.path.join(ROOT, "docker-compose.yml")


def network():
    """The first three bytes of the stack's networks, docker-compose.yml's CYFR_NET."""
    return os.environ.get("CYFR_NET") or "172.16.241"


def release_of(release):
    """The role table's `release`, with the addresses docker-compose.yml fixes on its networks."""
    net = network()
    return {
        **release,
        "endpoint_address": f"{net}.130",
        "home_address": f"{net}.2",
        "subnet": f"{net}.0/25",
    }


def materialize_compose(project_dir):
    """Writes docker-compose.yml into `project_dir` as scripts/release/scaffold.sh lays it down in a folder of its own:
    with the seccomp profiles beside it, without a checkout's project name, and with Locus in no profile. CYFR's
    own image, which Compose asks for whatever it starts, is CYFRD_IMAGE, or a name no image has for a suite that
    starts Locus alone. Answers the file's path."""
    dest = os.path.join(project_dir, "docker-compose.yml")
    with open(COMPOSE_FILE, encoding="utf-8") as source, open(dest, "w", encoding="utf-8") as copy:
        for line in source:
            if line in ("name: cyfr-checkout\n", '    profiles: ["locus"]\n'):
                continue
            line = line.replace("seccomp=./apps/locus/keeper/seccomp/container.json", "seccomp=./container.seccomp.json")
            line = line.replace("seccomp=./apps/locus/keeper/seccomp/keeper.json", "seccomp=./keeper.seccomp.json")
            line = line.replace("${CYFRD_IMAGE:?names the image, which docker build -f Dockerfile makes}", "${CYFRD_IMAGE:-cyfr:unused}")
            copy.write(line)
    return dest


# The pool's fixed numbers, from their vector file: each place's kind and its
# class, a build's memory bound, a runner's and a session's least bound, how
# many fresh runners the warm floor keeps, each class's allowance, what the
# pool is charged for each place's relay beside what the place holds, a person's
# VM's own, which the start that boots it holds beside its session's, and how
# long a start waits for room before it is refused. The keeper sets every
# spawn's bound by its kind, and no client names one.
with open(os.path.join(ROOT, "contracts", "vectors", "locus_pool.json")) as _pool:
    _POOL = json.load(_pool)
KINDS = _POOL["kinds"]
BUILD_CAP_BYTES = _POOL["cap_bytes"]["build"]
LEAST_CAP_BYTES = _POOL["least_cap_bytes"]
FLOOR_RUNNERS = _POOL["floor_runners"]
FLOOR_BYTES = _POOL["floor_bytes"]
RELAY_BYTES = _POOL["relay_bytes"]
ALLOWANCE_BYTES = _POOL["allowance_bytes"]
MACHINE_BYTES = _POOL["machine_bytes"]
ROOM_WAIT_MS = _POOL["room_wait_ms"]
ALLOWANCE_MS = _POOL["allowance_ms"]

# The pool wire, from the same file: the route a service with a listener
# serves its role's report on, the header its requests are signed in, and
# each place's kind by the role whose places they are. The runtime is asked
# over its home's stream, whose question and answer are the same.
POOL_WIRE = _POOL["wire"]
# The kinds of each role's counters: its places' kinds, and the backends role's a person's computer too, the VM its
# sessions run in (the file's counter_kinds).
ROLE_KINDS = {"runtime": {"warm", "run"}, "builds": {"build"}, "backends": {"program", "terminal", "computer"}}
# A report's wall values: the keeper's own decision at its start.
POOL_WALLS = ("given", "no_room", "lacking")


def pool_body(after=0):
    """A question for a role's report after the rev `after`."""
    return json.dumps({"v": POOL_WIRE["version"], "after": after}, separators=(",", ":"))


class Home:
    """A home a suite's Locus runs for: its id, and the one secret it shares with that Locus, each drawn unless given."""

    def __init__(self, id=None, secret=None):
        self.id = id or base64.b32encode(secrets.token_bytes(10)).decode().lower()
        self.secret = secret or secrets.token_bytes(32)

    def key(self, role):
        """What `role` (builds or backends) is given of this home, the one key the keeper makes for it from the home's
        secret, as the home makes it (contracts/vectors/locus_homes.json's keys)."""
        return hmac.new(self.secret, f"cyfr-locus/v1/{role}".encode(), hashlib.sha256).digest()

    def unseen(self, role):
        """What no spawn of `role`'s may come by, in hex: the home's secret, and the role's own key of it."""
        return [self.secret.hex(), self.key(role).hex()]


def pool_key(service, key):
    """The pool key of `service` (builds or backends) for a home, from `key`, what that service holds of it, as CYFR
    derives it (crates/opus/src/locus/pool.rs): the HMAC-SHA256 over its pool label."""
    return hmac.new(key, f"cyfr-locus/v1/{service}/pool".encode(), hashlib.sha256).digest()


def pool_header(service, home, key, ts, body):
    """The x-cyfr-auth header of the home `home`'s (its id) pool request of `body` to `service` at `ts`, signed with
    the pool key `key`."""
    body_hash = hashlib.sha256(body).hexdigest()
    canonical = f"cyfr-locus/v1/{service}/pool/pool\n{home}\n{ts}\n{body_hash}".encode()
    mac = base64.urlsafe_b64encode(hmac.new(key, canonical, hashlib.sha256).digest()).rstrip(b"=").decode()
    return f"v1 kind=pool home={home} ts={ts} body={body_hash} mac={mac}"


# Takes whatever certificate a role shows: it is signed by its Locus's own key,
# which no authority has. Whose it is, the image's health probe says.
ANYBODY = ssl.create_default_context()
ANYBODY.minimum_version = ssl.TLSVersion.TLSv1_3
ANYBODY.check_hostname = False
ANYBODY.verify_mode = ssl.CERT_NONE


def pool_ask(base, service, home, after=0, signer=None):
    """Asks `service` at `base` as the Home `home` for its role's report after the rev `after`, signed with the home's
    pool key at `signer`, the service itself by default: (HTTP status, the decoded answer)."""
    body, signer = pool_body(after).encode(), signer or service
    header = pool_header(signer, home.id, pool_key(signer, home.key(signer)), int(time.time() * 1000), body)
    request = urllib.request.Request(base + POOL_WIRE["route"], data=body, method="POST",
                                     headers={"content-type": "application/json", POOL_WIRE["auth_header"]: header})
    try:
        with urllib.request.urlopen(request, timeout=30, context=ANYBODY) as response:
            return response.status, json.loads(response.read())
    except urllib.error.HTTPError as error:
        return error.code, error.read().decode(errors="replace")


def pool_asks(base, service, home):
    """How `service` at `base` is asked by `home` for its role's report after a rev, for `pool_reports`: with each counter's
    athanor as the home knows it. A report calls it by its home's id before its own, and one of another home's fails the suite."""
    def ask(after):
        status, answer = pool_ask(base, service, home, after)
        for counter in answer["report"]["counters"] if status == 200 else ():
            if "athanor" in counter:
                of, _, counter["athanor"] = counter["athanor"].partition("/")
                if of != home.id:
                    sys.exit(f"FAIL: {service} tells {home.id} what {of}/{counter['athanor']} used")
        return status, answer
    return ask


def pool_reports(ask, service):
    """Every counter `service`'s role reports to the home of `ask`, which answers a rev with the status and the decoded answer, paged
    by rev from 0, and the keeper's boot each page named, checked as the wire says: each page within its bound and in ascending rev, each counter once, of the role's kinds alone, and
    a page naming the last rev when more follow. Fails the suite otherwise."""
    counters, boots, after = [], set(), 0
    while True:
        status, answer = ask(after)
        if status != 200 or not isinstance(answer, dict) or answer.get("v") != POOL_WIRE["version"]:
            sys.exit(f"FAIL: {service} answers {status} where its report is asked for: {answer}")
        report = answer["report"]
        page = report["counters"]
        revs = [c["rev"] for c in page]
        if len(page) > _POOL["counters"]["report_counters"] or revs != sorted(set(revs)) or any(r <= after for r in revs):
            sys.exit(f"FAIL: {service}'s report page after {after} is not in ascending rev within its bound: {revs}")
        if not re.fullmatch(r"[0-9a-f]{32}", report["boot"]):
            sys.exit(f"FAIL: {service}'s report names no keeper boot: {report['boot']!r}")
        if report.get("wall") not in POOL_WALLS:
            sys.exit(f"FAIL: {service}'s report names no wall the keeper gives: {report.get('wall')!r}")
        boots.add(report["boot"])
        counters.extend(page)
        if "next" not in report:
            break
        if report["next"] != revs[-1]:
            sys.exit(f"FAIL: {service}'s report names next {report['next']}, not its page's last rev {revs[-1]}")
        after = report["next"]
    keys = [(c["day"], c.get("athanor"), c["kind"], c.get("subject")) for c in counters]
    if len(set(keys)) != len(keys):
        sys.exit(f"FAIL: {service} reports a counter more than once: {keys}")
    others = [c for c in counters if c["kind"] not in ROLE_KINDS[service]]
    if others:
        sys.exit(f"FAIL: {service} reports counters of another role's kinds: {others}")
    if len(boots) != 1:
        sys.exit(f"FAIL: {service}'s report pages name more than one keeper boot: {boots}")
    return boots.pop(), counters


def pool_refuses_others(base, service, home):
    """`service`'s pool route refuses, 401, a request signed with the pool key the same home has at another service.
    Fails the suite otherwise."""
    for signer in sorted(set(POOL_WIRE["services"]) - {service}):
        status, answer = pool_ask(base, service, home, signer=signer)
        if status != 401:
            sys.exit(f"FAIL: {service} answers {status} to a pool request signed with {signer}'s pool key: {answer}")


def cap_bytes(kind, work):
    """The memory bound the keeper sets on a spawn of `kind` in a pool of `work` bytes (admission.LimitsOf): a build's
    fixed, a runner's and a session's half of the work, never under its least."""
    if KINDS[kind] == "build":
        return BUILD_CAP_BYTES
    return max(work // 2, LEAST_CAP_BYTES[KINDS[kind]])


def seccomp_profile_named(inline):
    """The name, of SECCOMP_PROFILES, of the profile Docker reports inline as
    `inline` (its JSON); exits naming the failure when it is none of them."""
    profile = json.loads(inline)
    for name, path in SECCOMP_PROFILES.items():
        with open(path) as f:
            if json.load(f) == profile:
                return name
    sys.exit("FAIL: a container runs under a seccomp profile that is none of " + ", ".join(SECCOMP_PROFILES))


def home_file(secret):
    """What a Locus knows a home by, whose secret is `secret`: its file in the Locus's folder of homes."""
    return json.dumps({"memory_bytes": None, "processors": None, "secret": secret, "v": 1}, separators=(",", ":"))


class LocusFolder:
    """The folder a Locus has with its homes, as the volume `volume` of a suite's project that its overlay mounts at
    /srv/locus: root's own, as the shipped folder is, whose keeper reads a home's file from it and writes there who it
    is. What a suite does to it, and reads of it, goes through a container of `image`."""

    PATH = "/srv/locus"

    def __init__(self, image, project, volume="locus-folder"):
        self.image, self.name = image, f"{project}_{volume}"
        # Labelled as Compose labels one of its own, which it then takes for one and removes with the project.
        run("docker", "volume", "create", "--label", f"com.docker.compose.project={project}",
            "--label", f"com.docker.compose.volume={volume}", self.name)

    def _do(self, script, given=None):
        return subprocess.run(["docker", "run", "--rm", "--interactive", *run_name(f"{self.name}-{time.monotonic_ns()}"),
                               "--network", "none", "--volume", f"{self.name}:{self.PATH}", "--entrypoint", "sh", self.image,
                               "-c", script], input=given, capture_output=True, text=True)

    def knows(self, home, secret):
        """The home `home`, whose secret is `secret` in hex, has its file there, root's alone to read, written whole or
        not at all."""
        read_output(self._do(f"umask 077 && mkdir -p {self.PATH}/homes && cat > {self.PATH}/homes/.new && "
                             f"chmod 0400 {self.PATH}/homes/.new && "
                             f"mv {self.PATH}/homes/.new {self.PATH}/homes/{home}.json", home_file(secret)), f"writing {home}'s file")

    def forgets(self, home):
        """The home `home` has no file there."""
        read_output(self._do(f"rm {self.PATH}/homes/{home}.json"), f"removing {home}'s file")

    def public(self):
        """The file the homes know the Locus by, or None before it is written."""
        return self._do(f"cat {self.PATH}/public/locus.json").stdout or None

    def mounted(self):
        """The folder at its place in a container a suite starts, as `docker run` arguments."""
        return ["--volume", f"{self.name}:{self.PATH}"]

    @classmethod
    def empty(cls):
        """A folder at its place that no home has a file in yet, as `docker run` arguments: a container with it starts
        its roles, or refuses its boot for another reason than that it is not there."""
        return ["--tmpfs", f"{cls.PATH}:mode=0711,size=1m", "--tmpfs", f"{cls.PATH}/homes:mode=0700,size=1m"]

    def down(self):
        """Removes the volume of a folder no compose project removes with itself."""
        run("docker", "volume", "rm", "--force", self.name, check=False)


def run_name(name):
    """`--name NAME` for a one-off container a suite starts, under
    PROOF_RUN_PREFIX (NAME carries PROJECT_PREFIX, or a stack's project),
    or no argument without it, so the container runs unnamed as CI runs
    it."""
    return ["--name", name] if PROJECT_PREFIX else []

# How long `docker compose down` gives each container to stop once the
# suite was signalled. heavy-check sends TERM at its hold deadline and KILL
# its grace later (30 s by default); a down that waited out Locus's own
# stop_grace_period (40 s) would be killed midway and leave the project
# behind.
SIGNALLED_STOP_S = 10

# How many times `down` runs `docker compose down` on a project before it
# reports the teardown failed, and how long it waits between attempts: a
# daemon that answers again within a few seconds loses no project.
DOWN_ATTEMPTS = 3
DOWN_RETRY_S = 2

# The signal the suite was stopped by, once one arrived.
_signalled = []
# Every stack not yet torn down and every temporary directory not yet
# removed, oldest first, for the exit hook. A stack stays here until its
# `docker compose down` succeeds.
_stacks = []
_guards = []
_directories = []
# Set while the exit hook runs: a teardown that fails there is reported by
# the exit status, not by a SystemExit an exit hook cannot raise.
_exiting = []


def run(*args, check=True, env=None, timeout=None):
    result = subprocess.run(args, capture_output=True, text=True, env=env, timeout=timeout)
    if check and result.returncode != 0:
        sys.exit(f"FAIL: {' '.join(args)} exited {result.returncode}\n{result.stdout}\n{result.stderr}")
    return result


def _on_signal(signum, _frame):
    # The first signal unwinds the suite, so every `finally` runs its
    # teardown. A later one arrives while that teardown runs (a cancel sent
    # twice, or heavy-check's TERM to the rest of the session) and must not
    # abort it midway: it is ignored, and KILL is what ends a teardown that
    # hangs.
    if _signalled:
        return
    _signalled.append(signum)
    raise SystemExit(128 + signum)


def stop_on_signals():
    """TERM and INT end the suite as `sys.exit(128 + signal)` does, so its teardown runs.

    Installed from the main thread only, as Python requires; each harness
    calls it when it is imported.
    """
    if threading.current_thread() is threading.main_thread():
        for signum in (signal.SIGTERM, signal.SIGINT):
            signal.signal(signum, _on_signal)


def signalled():
    """Whether a TERM or INT has arrived."""
    return bool(_signalled)


def image_pin(dockerfile, name):
    """The image of that name a Dockerfile of this checkout begins from (scripts/lib/image-pin.sh)."""
    return run(os.path.join(ROOT, "scripts", "lib", "image-pin.sh"), dockerfile, name).stdout.strip()


def temporary_directory(prefix, mode=None):
    """A new temporary directory, removed at exit if the suite has not removed it by then."""
    path = tempfile.mkdtemp(prefix=PROJECT_PREFIX + prefix)
    _directories.append(path)
    if mode is not None:
        os.chmod(path, mode)
    return path


def remove_directory(path):
    shutil.rmtree(path, ignore_errors=True)
    if path in _directories:
        _directories.remove(path)


def bridge_gateway():
    """The default bridge's gateway address: the address compose's `host-gateway` resolves to.

    A listener a container reaches binds it, so nothing beyond this
    machine and its containers reaches the listener. It is read before
    any container exists, since a container's environment names it.
    """
    gateway = run("docker", "network", "inspect", "bridge", "-f", "{{(index .IPAM.Config 0).Gateway}}").stdout.strip()
    if not gateway:
        sys.exit("FAIL: docker network inspect bridge names no gateway")
    return gateway


def mem_total(image):
    """The machine's memory in bytes, MemTotal as /proc/meminfo reads it in a throwaway container of `image`, as the
    keeper reads it in its own."""
    out = read_output(run("docker", "run", "--rm", *run_name(f"{PROJECT_PREFIX}meminfo-{os.getpid()}-{time.monotonic_ns()}"),
                          "--network", "none", "--entrypoint", "awk", image, '$1 == "MemTotal:" {print $2}', "/proc/meminfo",
                          check=False), "the machine's MemTotal").strip()
    if not out.isdigit():
        sys.exit(f"FAIL: /proc/meminfo names no MemTotal: {out!r}")
    return int(out) * 1024


def work_settings(image, work):
    """The pool settings, as compose interpolates them, that make the pool's work `work` bytes on this machine: the
    reserve its whole memory (`mem_total`) less `work`, and no share. A container with no limit of its own, as the
    shipped service runs, then holds every spawn of every role within exactly that."""
    total = mem_total(image)
    if total <= work:
        sys.exit(f"FAIL: this machine's {total} bytes do not hold a pool of {work} bytes")
    return {"LOCUS_CORE_RESERVE_BYTES": str(total - work), "LOCUS_SERVICE_BYTES": "0"}


def guard_failed(inspected):
    """Whether `docker inspect`'s record of an egress guard says it never turned healthy and failed.

    Its health is not healthy, and its process exited 1 or Docker has
    restarted it. RestartCount is the record's own field beside State,
    not State's: a guard inspected between one exit and the next start
    reports State running and restarting with ExitCode 0, and only the
    count says it failed.
    """
    state = inspected["State"]
    return state.get("Health", {}).get("Status") != "healthy" and (state.get("ExitCode") == 1 or inspected["RestartCount"] >= 1)


# Docker's refusals of a call on a container whose main process is not running: the container is stopped, or it is
# between one exit of its main process and the next start.
NO_PROCESS_REFUSALS = ("is not running", "is restarting, wait until the container is running")


def listing(done, what):
    """The stdout of `done`, a docker call on a container made with check=False, read as what the container holds.

    A failed call answers nothing about the container's processes or its home
    root, so it fails the observation. The one exception is Docker's refusal
    of the call itself: a container whose main process is not running holds
    no process, and its home root, a tmpfs mount of each role, goes with it.
    The refusal is read from the call, since an inspection made afterwards
    may find the restart already over.
    """
    if done.returncode == 0:
        return done.stdout
    if any(refusal in done.stderr for refusal in NO_PROCESS_REFUSALS):
        return ""
    sys.exit(f"FAIL: {what} exited {done.returncode}\n{done.stderr.strip()}")


def required(reading, shape, what):
    """A fact a proof compares or counts, as it was read: `reading` is a command's result, which must have exited
    0, or text a successful command printed, and the whole of it, stripped, has the fact's shape (`shape`, a regular
    expression). Anything else fails the proof naming what was not read, so no proof passes on a fact it could not
    read: an empty value is not a namespace of its own, and a failed read is not the limit a fallback would give.
    Answers the match."""
    if isinstance(reading, subprocess.CompletedProcess):
        if reading.returncode != 0:
            sys.exit(f"FAIL: {what} was not read: its command exited {reading.returncode}\n{reading.stderr.strip()}")
        reading = reading.stdout
    text = "" if reading is None else str(reading).strip()
    match = re.fullmatch(shape, text)
    if match is None:
        sys.exit(f"FAIL: {what} was not read: {text[:300]!r} is not of the shape {shape}")
    return match


def read_word(done, words, what):
    """The word a probe printed in a successful exec, which must be one of `words`; anything else fails.

    A probe such as `test -e PATH && echo present || echo absent` answers in
    its output, so a failed exec is no answer whatever its status, and output
    of neither word is none either.
    """
    answer = done.stdout.strip()
    if done.returncode != 0 or answer not in words:
        sys.exit(f"FAIL: {what} answered {answer!r} with status {done.returncode}\n{done.stderr.strip()}")
    return answer


def read_output(done, what):
    """The stdout of a command that exits 0: a table or a listing is an answer only when its command ran to the end.

    Any other status, a failed docker exec's included, fails the observation.
    """
    if done.returncode != 0:
        sys.exit(f"FAIL: {what} exited {done.returncode}\n{done.stderr.strip()}")
    return done.stdout


def kill_role(stack, pid, what):
    """Ends the role process `pid` by SIGKILL in `stack`'s container, by a command that must succeed: a role that
    is not listed (`pid` None) or a signal that was not delivered fails `what`, so no restart is read from a kill
    that did not happen."""
    if not isinstance(pid, int) or pid <= 0:
        sys.exit(f"FAIL: {what}: no role process is listed to end ({pid!r})")
    read_output(stack.exec(f"kill -9 {pid}"), f"{what}: the kill of process {pid}")


def read_listing(done, what):
    """The rows of a listing in word form, from a command that exits 0: `present` and its rows, or `absent` alone.

    Absence is the word `absent` from a successful exec. A failed exec, and
    output that answers neither word, or `present` with no rows, are no answer.
    """
    lines = read_output(done, what).splitlines()
    if lines == ["absent"]:
        return []
    if lines and lines[0] == "present" and len(lines) > 1:
        return lines[1:]
    sys.exit(f"FAIL: {what} printed no listing in word form\n{done.stdout!r}")


def parse_counters(text, names, what):
    """The `name count` lines of a cgroup file, as a dict, with each of `names` among them.

    A counter that is not there is no answer, so it fails rather than being
    read as zero.
    """
    counters = {}
    for line in text.splitlines():
        fields = line.split()
        if len(fields) != 2 or not fields[1].isdigit():
            sys.exit(f"FAIL: {what} printed a line that is no counter: {line!r}")
        counters[fields[0]] = int(fields[1])
    missing = [name for name in names if name not in counters]
    if missing:
        sys.exit(f"FAIL: {what} holds no counter {missing}: {counters}")
    return counters


def read_counters(done, names, what):
    """The counters of a cgroup file from a command that exits 0 (parse_counters)."""
    return parse_counters(read_output(done, what), names, what)


def no_kills(events):
    """Whether a cgroup's events count no OOM and no OOM kill: both counters must be read, never defaulted."""
    return events["oom"] == 0 and events["oom_kill"] == 0


MARKER = "[secret]"


def redact_diagnostics(text, masked=()):
    """What tests/browser/lib.mjs's `redact` prints of a text, where no suite has Node: both are held to
    tests/lib/redaction.json."""
    out = str(text)
    for item in sorted(filter(None, masked), key=len, reverse=True):
        out = out.replace(item, MARKER)
        for n in range(len(item) - 1, 3, -1):
            if out.endswith(item[:n]):
                out = out[:-n] + MARKER
                break
    out = re.sub(r"(/(?:setup|invite|open|device)#)[^\s\"'\\]+", rf"\1{MARKER}", out)
    out = re.sub(r"(cyfr://)[^\s\"'\\]+", rf"\1{MARKER}", out)
    out = re.sub(r"(?im)^([ \t]*(?:set-cookie|cookie)[ \t]*:).*$", rf"\1 {MARKER}", out)
    out = re.sub(r"((?:__Host-)?cyfr_session=)[^;\s\"'\\&,}]+", rf"\1{MARKER}", out)
    out = re.sub(r"(?m)^.*[█▀▄].*(?:\n|$)", "", out)
    out = re.sub(r'((?:\\)?"(?:session|token|proof|cookie|setup_token)(?:\\)?"\s*:\s*(?:\\)?")(?:[^"\\]|\\(?!"))*', rf"\1{MARKER}", out)
    return re.sub(r"(?i)(Bearer\s+)(?!\[secret\])[^\s\"'\\]+", rf"\1{MARKER}", out)


class Stack:
    """A compose project of the suite's own: its name, its project directory and its teardown.

    The project is named from `PROOF_RUN_PREFIX` and `project`; its
    directory is a new temporary directory holding docker-compose.yml
    (`materialize_compose`) and beside it the seccomp profiles by the names
    it reads them by there. A subclass gives `compose` and `logs`, the
    `image` under test and `served`, the homes its Locus runs for (each a Home).
    """

    def __init__(self, project):
        self.project = PROJECT_PREFIX + project
        # The folder the Locus has with its homes, made as the service first comes up (`known`).
        self.folder = None
        self.project_dir = tempfile.mkdtemp(prefix=f"{self.project}-")
        self._masked = []
        _stacks.append(self)
        for name, path in SECCOMP_PROFILES.items():
            shutil.copyfile(path, os.path.join(self.project_dir, name))
        # The folder docker-compose.yml mounts at /srv/locus: Docker would make one that is not there, as root's, which
        # no suite could then remove.
        os.makedirs(os.path.join(self.project_dir, "data", "locus"))
        # The project's own docker-compose.yml, which each suite's overlays are layered over.
        self.base_compose = materialize_compose(self.project_dir)

    def compose(self, *args, check=True):
        raise NotImplementedError

    def logs(self):
        raise NotImplementedError

    def known(self):
        """The stack's homes have their files in its Locus's folder, which is made the first time: what a suite does to
        it from then on stands."""
        if self.folder is None:
            self.folder = LocusFolder(self.image, self.project)
            for home in self.served:
                self.folder.knows(home.id, home.secret.hex())

    def redact_in_logs(self, value):
        """Register a value to mask from diagnostic logs printed during teardown."""
        if value and value not in self._masked:
            self._masked.append(value)

    def _scrub(self, text):
        return redact_diagnostics(text, getattr(self, "_masked", ()))

    def before_remove_dir(self):
        """Optional subclass hook run after `docker compose down` succeeds and before removing `project_dir`."""

    def down(self):
        """Removes the project, its volumes and its directory, whether or not the stack came up.

        `docker compose down` runs up to DOWN_ATTEMPTS times until it
        succeeds. The directory goes only after compose has succeeded, since
        compose reads the project's docker-compose.yml from it; until then the stack stays
        registered, so a down that fails or that a signal interrupts is run
        again at exit. A teardown that fails every attempt says so on stderr
        and fails the run: by SystemExit when nothing else is failing it,
        and by the exit status when it fails again at exit.
        """
        if os.environ.get("CI"):
            try:
                print(self._scrub(self.logs()))
            except SystemExit as unread:
                # A failed read of the logs is reported here, and the teardown goes on.
                print(self._scrub(unread), file=sys.stderr, flush=True)
        stop = ["--timeout", str(SIGNALLED_STOP_S)] if signalled() else []
        for attempt in range(1, DOWN_ATTEMPTS + 1):
            result = self.compose("down", "--volumes", "--remove-orphans", *stop, check=False)
            if result.returncode == 0:
                self.before_remove_dir()
                try:
                    shutil.rmtree(self.project_dir)
                except FileNotFoundError:
                    pass
                except OSError as err:
                    message = f"FAIL: could not remove project directory {self.project_dir}: {err}"
                    print(message, file=sys.stderr, flush=True)
                    if not _exiting and sys.exc_info()[0] is None:
                        sys.exit(message)
                    return
                if self in _stacks:
                    _stacks.remove(self)
                return
            detail = self._scrub(f"{result.stdout}{result.stderr}")
            print(f"docker compose down of {self.project} exited {result.returncode} "
                  f"(attempt {attempt} of {DOWN_ATTEMPTS})\n{detail}", file=sys.stderr, flush=True)
            if attempt < DOWN_ATTEMPTS:
                time.sleep(DOWN_RETRY_S)
        message = (f"FAIL: docker compose down of {self.project} failed {DOWN_ATTEMPTS} times; "
                   "its containers, networks and volumes may be left behind")
        print(message, file=sys.stderr, flush=True)
        if not _exiting and sys.exc_info()[0] is None:
            sys.exit(message)


# What cyfr-locus says as it refuses its boot where it can make no cgroup
# group: a container started without `writable-cgroups=true`.
NO_GROUPS = "refusing to start: every role and spawn is held in a cgroup group of its own, and none can be made here"


def refused_unbounded(container, logs, timeout_s=60):
    """Waits until the container's keeper has refused its boot for want of a cgroup group, the container exited or
    restarting: answers its logs. Fails the suite past `timeout_s`, or where a spawn was ever started."""
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        text = logs()
        if NO_GROUPS in text:
            inspected = json.loads(run("docker", "inspect", container).stdout)[0]
            if inspected["RestartCount"] >= 1 or not inspected["State"]["Running"]:
                if re.search(r"spawn \S+: uid \d+", text):
                    sys.exit(f"FAIL: a spawn started where no bound can be made\n{text[-3000:]}")
                return text
        time.sleep(0.5)
    sys.exit(f"FAIL: cyfr-locus did not refuse its boot for want of a cgroup group within {timeout_s} s\n{logs()[-3000:]}")


def role_spec(role):
    """A role of the role table, as a harness reads it, as cyfr-locus's `--role` takes it:
    `<name>:<uid>:<port>:<pool>`, then `:private`, `:kept` and `:floor` where the role is each."""
    return (f"{role['name']}:{role['uid']}:{role['port']}:{role['pool']}"
            + (":private" if role["private"] else "") + (":kept" if role["kept_root"] else "")
            + (":floor" if role["floor"] else ""))


def self_role(cmd, name):
    """Whether a process's command line, its arguments joined by spaces, is role `name`'s own process: the keeper's
    own executable as `role NAME`, which it starts for each --self-role."""
    argv = cmd.split()
    return len(argv) == 3 and os.path.basename(argv[0]) == "cyfr-locus" and argv[1:] == ["role", name]


# Where a container's cgroup namespace is mounted, and the pool's tree the
# keeper makes in it (apps/locus/keeper/internal/cgroup): each role's leaf
# in service holds its process and its relays, and its spawns' groups lie in
# its group in work, the floor's role's beside rest and every other's in it.
CGROUP = "/sys/fs/cgroup"


def service_leaf(role):
    """The role's leaf: its process and its relays."""
    return f"{CGROUP}/service/{role['name']}"


def work_group(role):
    """The role's group in work, which holds its spawns' groups."""
    return f"{CGROUP}/work/{role['name']}" if role["floor"] else f"{CGROUP}/work/rest/{role['name']}"


def bound_group(role):
    """The group whose memory.max bounds the role's spawns together: work for the floor's role, rest for the rest."""
    return f"{CGROUP}/work" if role["floor"] else f"{CGROUP}/work/rest"


def role_mounts(release, role, home_size=None):
    """The tmpfs mounts a keeper serving `role` alone needs, as `docker run` arguments: the release's run
    directory, root's and 0711, the role's own run folder, its uid's and 0700, and its spawns' homes' root, 1733."""
    return ["--tmpfs", f"{release['run_dir']}:mode=0711,size={release['run_size']}",
            "--tmpfs", f"{role['run_dir']}:uid={role['uid']},gid={role['uid']},mode=0700,size={role['run_size']}",
            "--tmpfs", f"{role['home_root']}:mode=1733,exec,size={home_size or role['home_size']}"]


class Guard:
    """An egress guard of the suite's own, for a keeper a suite starts from the image by `docker run`: cyfr-locus
    requires one (`--guard`) to route each role process's space. The guard runs on a network of its own, healthy
    before `__init__` returns, and serves its control on a volume of its own; `keeper_args` puts a container in the
    guard's network namespace with the control mounted read-only, and `down` removes all three. The container is
    named only under PROOF_RUN_PREFIX (`run_name`) and known by its id; `runner` is the `run` its calls go through."""

    CONTROL_DIR = "/run/cyfr-guard-control"
    CONTROL = f"{CONTROL_DIR}/guard.sock"

    def __init__(self, image, name, env=(), extra=(), runner=None):
        self.run = runner or run
        self.name = PROJECT_PREFIX + name
        self.network = f"{self.name}-net"
        self.volume = f"{self.name}-control"
        self.id = None
        _guards.append(self)
        self.run("docker", "network", "create", self.network)
        self.run("docker", "volume", "create", self.volume)
        gateway = self.run("docker", "network", "inspect", self.network, "--format",
                           "{{(index .IPAM.Config 0).Gateway}}").stdout.strip()
        self.id = self.run(
            "docker", "run", "--detach", *run_name(self.name), "--init", "--cap-drop", "ALL", "--cap-add", "NET_ADMIN",
            "--security-opt", "no-new-privileges:true", "--read-only", "--ipc", "none",
            "--sysctl", "net.ipv4.ip_forward=1", "--sysctl", "net.ipv4.icmp_ratelimit=0",
            "--tmpfs", "/run/cyfr-guard:mode=0755,size=1m",
            "-e", f"CYFR_GUARD_CONTROL_PLANE={gateway}", "-e", "CYFR_PRIVATE_EGRESS_TARGETS=",
            "-e", f"CYFR_GUARD_CONTROL={self.CONTROL}", *[arg for pair in env for arg in ("-e", pair)],
            "-v", f"{self.volume}:{self.CONTROL_DIR}", "--network", self.network,
            "--health-cmd", "cyfr-locus guard-check", "--health-interval", "1s", "--health-timeout", "3s",
            "--health-retries", "3", *extra, "--entrypoint", "cyfr-locus", image, "guard-control").stdout.strip()
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            health = self.run("docker", "inspect", "--format", "{{.State.Health.Status}}", self.id, check=False)
            if health.stdout.strip() == "healthy":
                return
            time.sleep(0.5)
        logs = self.run("docker", "logs", "--tail", "40", self.id, check=False)
        sys.exit(f"FAIL: the guard {self.name} was not healthy within 60 s\n{logs.stdout}{logs.stderr}")

    def keeper_args(self):
        return ["--network", f"container:{self.id}", "-v", f"{self.volume}:{self.CONTROL_DIR}:ro"]

    def down(self):
        if self.id:
            self.run("docker", "rm", "--force", self.id, check=False)
        self.run("docker", "network", "rm", self.network, check=False)
        self.run("docker", "volume", "rm", self.volume, check=False)
        if self in _guards:
            _guards.remove(self)


@atexit.register
def _leftovers():
    # A stack made before its `try` began, or one whose `down` a signal
    # interrupted, and a directory made before the `try` that removes it,
    # are removed here, however the suite ends short of os._exit. A first
    # signal arriving here interrupts one stack's teardown, which runs once
    # more: every later signal is ignored. A stack whose down still fails
    # fails the run's exit status: the suite cannot pass with a project left
    # behind.
    _exiting.append(True)
    failed = []
    for stack in reversed(list(_stacks)):
        for attempt in (1, 2):
            try:
                stack.down()
                break
            except (Exception, SystemExit) as error:
                if attempt == 2:
                    print(f"teardown of {stack.project} failed: {error!r}", file=sys.stderr)
        if stack in _stacks:
            failed.append(stack.project)
            _stacks.remove(stack)
            shutil.rmtree(stack.project_dir, ignore_errors=True)
    for guard in reversed(list(_guards)):
        guard.down()
    for path in list(_directories):
        remove_directory(path)
    if failed:
        print(f"FAIL: the teardown of {', '.join(failed)} failed; the run fails", file=sys.stderr, flush=True)
        sys.stdout.flush()
        os._exit(128 + _signalled[0] if _signalled else 1)
