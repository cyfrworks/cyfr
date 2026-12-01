# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Locus's runtime role under docker compose, for the runtime image tests.

A Stack runs docker-compose.yml's `locus` service behind its guard with the
runtime's key alone, layered with compose.runtime.yml, which adds only the
image under test, a loopback port on the guard,
the host gateway the scripted control plane (control_plane.py, on this
machine) is reached through and the runner settings a test chooses; its project directory holds the seccomp
profiles the services name, as a scaffolded project does. A Stack made
with `work_bytes` sizes the pool's work, which every runner's bound is half
of, to exactly that on this machine, through the reserve and share
docker-compose.yml reads (`imagesuite.work_settings`). The pool keeps the
warm floor's fresh runners ahead (`imagesuite.FLOOR_RUNNERS`); no setting
sizes it.
Everything else — cyfr-locus's capabilities, the security options, the
read-only root, `ipc: none`, the tmpfs mounts, the limits, the restart
policy — is the shipped service. A Stack made with
`writable_cgroups=False` also layers compose.no-writable-cgroups.yml, as a
deployment without that security option runs it. What the container's
processes, home root, cgroups and CPU accounting show is read as root
inside it.

The runtime role's facts and the release's (its compose service, pool,
port, user and directories) are read from the role table's vector file,
tests/fixtures/locus_roles.json (`Prima.LocusRoles`), when this module is
loaded: the suites take them from here and spell none.

The command runner, the teardown on a signal and the part of the Stack that
does not depend on the service come from tests/imagesuite.py.
"""

import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
if os.path.join(ROOT, "tests") not in sys.path:
    sys.path.append(os.path.join(ROOT, "tests"))

import imagesuite  # noqa: E402
import worker_auth as auth  # noqa: E402
from imagesuite import listing, read_output, required, run  # noqa: E402

imagesuite.stop_on_signals()
# The keeper's seccomp profile, which the image carries too.
PROFILE = imagesuite.SECCOMP_PROFILES["keeper.seccomp.json"]

with open(os.path.join(ROOT, "tests", "fixtures", "locus_roles.json"), encoding="utf-8") as _roles:
    _TABLE = json.load(_roles)

RELEASE = _TABLE["release"]
ROLE = next((role for role in _TABLE["roles"] if role["name"] == "runtime"), None)
if ROLE is None:
    sys.exit("FAIL: tests/fixtures/locus_roles.json names no runtime role")

# The worker service id the scripted control plane knows the service by.
SERVICE = "wrk_image"
# The compose service that runs Locus, its guard, which holds the runtime's
# port, and the port the runtime role listens on.
COMPOSE_SERVICE = RELEASE["service"]
GUARD = RELEASE["guard"]
PORT = ROLE["port"]
POOL_FIRST, POOL_LAST = ROLE["first_uid"], ROLE["last_uid"]
# The runtime role's process: its user and uid, its spawns' homes' root and
# its run folder.
SERVICE_UID = ROLE["uid"]


def runtime_role(cmd):
    """Whether a process's command line, its arguments joined by spaces, is the runtime role's: the keeper's own
    executable as `role runtime`, which it starts for its --self-role."""
    argv = cmd.split()
    return len(argv) == 3 and os.path.basename(argv[0]) == "cyfr-locus" and argv[1:] == ["role", "runtime"]
SERVICE_USER = ROLE["user"]
HOME_ROOT = ROLE["home_root"]
RUN_DIR = ROLE["run_dir"]
KEEPER_CAPS = "00000000000000e0"


def expect(condition, message, detail=None):
    if not condition:
        text = detail if isinstance(detail, str) else json.dumps(detail, indent=2, default=str)
        sys.exit(f"FAIL: {message}\n{(text or '')[:8000]}")
    print(f"ok: {message}", flush=True)


def wait_until(predicate, timeout, what, interval=0.05):
    """The first truthy value of `predicate` within `timeout` seconds, or a failure naming `what`."""
    deadline = time.monotonic() + timeout
    while True:
        value = predicate()
        if value:
            return value
        if time.monotonic() > deadline:
            sys.exit(f"FAIL: timed out after {timeout}s waiting for {what}")
        time.sleep(interval)


class Stack(imagesuite.Stack):
    def __init__(self, project, image, plane, idle_ttl_ms=30_000, watchdog_grace_ms=1_000, release_grace_ms=1_500,
                 writable_cgroups=True, work_bytes=None):
        super().__init__(project)
        self.writable_cgroups = writable_cgroups
        self.image = image
        self.plane = plane
        # The pool's work `up` sizes, or None for the shipped reserve and share, and the settings it made for it.
        self.work_bytes = work_bytes
        self.pool_settings = {}
        # Each runner's processors (LOCUS_RUNTIME_RUNNER_PROCESSORS), or None for the keeper's default.
        self.runner_processors = None
        # The count of runners (LOCUS_RUNTIME_RUNNERS), or None for the keeper's default.
        self.runner_count = None
        self.idle_ttl_ms = idle_ttl_ms
        self.watchdog_grace_ms = watchdog_grace_ms
        self.release_grace_ms = release_grace_ms
        self.container = None
        self.base = None
        self.boot = None

    def env(self):
        return {
            **os.environ,
            "LOCUS_RUNTIME_IMAGE": self.image,
            "CYFR_LOCUS_APPARMOR": imagesuite.APPARMOR,
            "LOCUS_RUNTIME_SERVICE_ID": SERVICE,
            "LOCUS_RUNTIME_KEY": self.plane.worker_key.hex(),
            "LOCUS_RUNTIME_HOST_API_URL": self.plane.container_url,
            "LOCUS_RUNTIME_IDLE_TTL_MS": str(self.idle_ttl_ms),
            "LOCUS_RUNTIME_WATCHDOG_GRACE_MS": str(self.watchdog_grace_ms),
            "LOCUS_RUNTIME_RELEASE_GRACE_MS": str(self.release_grace_ms),
            "LOCUS_RUNTIME_RUNNER_PROCESSORS": "" if self.runner_processors is None else str(self.runner_processors),
            "LOCUS_RUNTIME_RUNNERS": "" if self.runner_count is None else str(self.runner_count),
            **self.pool_settings,
        }

    def compose(self, *args, check=True):
        files = [os.path.join(ROOT, "docker-compose.yml"), os.path.join(HERE, "compose.runtime.yml")]
        if not self.writable_cgroups:
            files.append(os.path.join(HERE, "compose.no-writable-cgroups.yml"))
        return run(
            "docker", "compose", "--project-name", self.project, "--project-directory", self.project_dir,
            *[arg for path in files for arg in ("-f", path)],
            *args,
            env=self.env(), check=check,
        )

    def up(self, wait_pool=True):
        """(Re)creates the service, its pool's work sized as `work_bytes` says, waits for its listener and, unless told not
        to, for its pool to fill."""
        self.pool_settings = imagesuite.work_settings(self.image, self.work_bytes) if self.work_bytes else {}
        self.compose("up", "--detach", "--no-build", "--force-recreate", COMPOSE_SERVICE)
        self.container = self.compose("ps", "--quiet", COMPOSE_SERVICE).stdout.strip()
        self.wait_listener()
        if wait_pool:
            self.wait_pool()

    def wait_listener(self, timeout=90):
        """The listener answers an unsigned status 401 (the image's liveness), then a signed one 200.

        The published port is read within the same deadline until compose
        names it: a container is given its port only as it starts, so one
        not yet started has none to name."""
        self.base = None
        published = None
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.base is None:
                published = self.compose("port", GUARD, str(PORT), check=False)
                address = published.stdout.strip().splitlines()[0] if published.returncode == 0 and published.stdout.strip() else None
                if address is None:
                    time.sleep(0.5)
                    continue
                self.base = f"http://{address}"
            try:
                urllib.request.urlopen(urllib.request.Request(f"{self.base}/worker/v1/status", data=b"{}", method="POST"), timeout=2)
            except urllib.error.HTTPError as error:
                if error.code == 401:
                    code, answer = self.status()
                    if code == 200:
                        self.boot = answer["ok"]["boot"]
                        return answer["ok"]
            except (OSError, ValueError):
                pass
            time.sleep(0.5)
        if self.base is None:
            sys.exit(f"FAIL: compose never published port {PORT} of the {COMPOSE_SERVICE} service within {timeout}s: "
                     f"`docker compose port` exited {published.returncode}\n{published.stdout}{published.stderr}\n" + self.logs())
        sys.exit(f"FAIL: the {COMPOSE_SERVICE} service never answered its status\n" + self.logs())

    def wait_pool(self, timeout=90):
        """Every fresh runner of the warm floor is up."""
        return wait_until(
            lambda: (lambda r: r if r and r["fresh"] >= imagesuite.FLOOR_RUNNERS else None)(self.runners()),
            timeout, f"the pool to hold its floor of {imagesuite.FLOOR_RUNNERS} fresh runner(s)", interval=0.25,
        )

    def logs(self):
        return read_output(self.compose("logs", "--no-color", COMPOSE_SERVICE, check=False), "the runtime service's log")

    # ------------------------------------------------------------------
    # The service's requests
    # ------------------------------------------------------------------

    def status(self):
        """The service's status request: its HTTP status and answer; a 200 whose answer `Prima.WorkerAPI.read_status/1` refuses raises."""
        code, answer = self.plane.status(self.base)
        if code == 200 and auth.read_status(answer.get("ok")) is None:
            raise AssertionError(f"the service answered a status the contract refuses\n{json.dumps(answer, indent=2)}")
        return code, answer

    def runners(self):
        code, answer = self.status()
        return answer["ok"]["runners"] if code == 200 else None

    def attempts(self):
        code, answer = self.status()
        return answer["ok"]["attempts"] if code == 200 else None

    def start(self, attempt):
        return self.plane.start(self.base, attempt)

    def kill(self, execution_id):
        return self.plane.kill(self.base, execution_id)

    # ------------------------------------------------------------------
    # Inside the container
    # ------------------------------------------------------------------

    def host_gateway(self):
        """The address the container reaches this machine at, the default
        bridge's gateway the control plane listens on, as the IPv4 literal a
        pin names; the engine resolves nothing itself."""
        return self.plane.host

    def exec(self, script, user=None):
        user_args = ["-u", user] if user else []
        return run("docker", "exec", *user_args, self.container, "sh", "-c", script, check=False)

    def processes(self):
        """Every process in the container as pid, uids, effective capabilities and command line."""
        script = r"""
          for d in /proc/[0-9]*; do
            s="$(cat "$d/status" 2>/dev/null)" || { [ -e "$d" ] && echo "${d#/proc/}|unread||"; continue; }
            uids="$(printf '%s\n' "$s" | awk '/^Uid:/ {print $2","$3","$4","$5}')"
            eff="$(printf '%s\n' "$s" | awk '/^CapEff:/ {print $2}')"
            cmd="$(tr '\0\n|' '   ' < "$d/cmdline" 2>/dev/null)"
            printf '%s|%s|%s|%s\n' "${d#/proc/}" "$uids" "$eff" "$cmd"
          done"""
        out = []
        for line in listing(self.exec(script), "the process listing").splitlines():
            if line.count("|") < 3:
                continue
            pid, uids, eff, cmd = line.split("|", 3)
            if pid.isdigit():
                # A process still there whose status did not read is no process to drop: its uids are required.
                required(uids, r"[0-9]+(,[0-9]+){3}", f"process {pid}'s uids")
                out.append({"pid": int(pid), "uids": [int(u) for u in uids.split(",")], "cap_eff": eff, "cmd": cmd.strip()})
        return out

    def host_processes(self):
        """Every process in the container as the host lists it (`docker top`): host pid and uids.

        Nothing joins the container to list them. A `docker exec` puts
        runc's own processes, which live in the host's pid namespace, in
        the container's cgroup root while it enters; one that lands as the
        container restarts in place leaves them there when the new keeper
        drains that root, where they show as pid 0 and cannot be moved, and
        the keeper refuses memory bounds. A case that watches processes
        across a restart lists them here. A container that is not running
        holds no process."""
        out = []
        top = run("docker", "top", self.container, "-eo", "pid,ruid,euid,suid,fsuid,args", check=False)
        for line in listing(top, "docker top").splitlines()[1:]:
            fields = line.split(None, 5)
            if len(fields) >= 5 and all(f.isdigit() for f in fields[:5]):
                out.append({"pid": int(fields[0]), "uids": [int(u) for u in fields[1:5]], "cmd": fields[5] if len(fields) > 5 else ""})
        return out

    def observe(self, script):
        """`script` run in the container with every capability (`docker exec --privileged`), the observer's alone.

        A runner's environ and descriptors are readable only by its own uid
        from inside its user namespace, or with CAP_SYS_PTRACE there and
        CAP_DAC_READ_SEARCH over its 0500 /proc entries: the runner's uid
        in the container's namespace may not read them, and neither may the
        container's root, which holds neither capability. Only the
        observer's own process is privileged: the service and its runners
        keep the shipped settings."""
        return run("docker", "exec", "--privileged", self.container, "sh", "-c", script, check=False)

    def runner_processes(self):
        """The runners: each pooled uid's cyfr-runner with the runner id and home its environment names, read by the observer (`observe`).

        A runner that exits between the listing's reads is no runner: once
        its memory is released its environment reads empty or fails. Its
        exit is read from the kernel after the environment: its /proc entry
        gone, or PF_EXITING (0x4) in its stat's flags, which do_exit sets
        before it releases the memory and which no live process carries.
        Any other environment that did not read, or a stat that did not
        read while the entry stands, is a runner that was not read, and
        fails the listing."""
        script = r"""
          for d in /proc/[0-9]*; do
            s="$(cat "$d/status" 2>/dev/null)" || continue
            uid="$(printf '%s\n' "$s" | awk '/^Uid:/ {print $2}')"
            [ "$uid" -ge FIRST ] && [ "$uid" -le LAST ] || continue
            tr '\0' ' ' < "$d/cmdline" 2>/dev/null | grep -q 'cyfr-runner' || continue
            env="$(tr '\0' '\n' < "$d/environ" 2>/dev/null)" || env=""
            runner="$(printf '%s\n' "$env" | sed -n 's/^RUNTIME_RUNNER_ID=//p')"
            home="$(printf '%s\n' "$env" | sed -n 's/^HOME=//p')"
            if [ -z "$runner" ] || [ -z "$home" ]; then
              if stat="$(cat "$d/stat" 2>/dev/null)"; then
                set -- ${stat##*) }
                [ $(( ${7:-0} & 4 )) -ne 0 ] && continue
              elif [ ! -e "$d" ]; then
                continue
              fi
              runner=unread home=unread
            fi
            printf '%s|%s|%s|%s\n' "${d#/proc/}" "$uid" "$runner" "$home"
          done""".replace("FIRST", str(POOL_FIRST)).replace("LAST", str(POOL_LAST))
        out = []
        for line in listing(self.observe(script), "the runner listing").splitlines():
            if line.count("|") < 3:
                continue
            pid, uid, runner, home = line.split("|", 3)
            if pid.isdigit() and uid.isdigit():
                # The runner id and the home every proof keys a runner by are required readings: an unread
                # environment would leave both empty, which matches every process and no home.
                required(runner, r"[A-Za-z0-9_-]+", f"runner {pid}'s id (uid {uid})")
                required(home, re.escape(HOME_ROOT) + r"/[^/]+", f"runner {pid}'s home (uid {uid})")
                out.append({"pid": int(pid), "uid": int(uid), "runner": runner, "home": home})
        return out

    def runner_left(self, runner):
        """What is left of a runner (`runner_processes`' entry): its process
        by pid, and every process whose command line names its home or whose
        environment's HOME is it, as every child the runner started
        inherited. Its uid is no measure: the pool hands a freed uid to a
        fresh runner as soon as it is free."""
        script = r"""
          for d in /proc/[0-9]*; do
            [ -r "$d/cmdline" ] || continue
            home="$(tr '\0' '\n' < "$d/environ" 2>/dev/null | sed -n 's/^HOME=//p')"
            cmd="$(tr '\0\n|' '   ' < "$d/cmdline" 2>/dev/null)"
            printf '%s|%s|%s\n' "${d#/proc/}" "$home" "$cmd"
          done"""
        left = []
        for line in listing(self.observe(script), "the runner's processes").splitlines():
            if line.count("|") < 2:
                continue
            pid, home, cmd = line.split("|", 2)
            if pid.isdigit() and (int(pid) == runner.get("pid") or home == runner["home"] or runner["home"] in cmd):
                left.append({"pid": int(pid), "home": home, "cmd": cmd.strip()})
        return left

    def runner_process(self, runner_id):
        return next((p for p in self.runner_processes() if p["runner"] == runner_id), None)

    def uid_processes(self, uid):
        return [p for p in self.processes() if uid in p["uids"]]

    def service_pid(self):
        """The runtime role's process under its uid (`runtime_role`), None when none is listed."""
        return next((p["pid"] for p in self.processes() if p["uids"][0] == SERVICE_UID and runtime_role(p["cmd"])), None)

    def homes(self):
        """The entries of the home root, read as root inside the container."""
        return listing(self.exec(f"ls -A {HOME_ROOT}"), "the home root's listing").split()

    def cpu_usec(self):
        """The container's CPU time from its cgroup, in microseconds, read from a command that exits 0."""
        out = read_output(self.exec("awk '/^usage_usec/ {print $2}' /sys/fs/cgroup/cpu.stat"),
                          "the container's CPU time").strip()
        return int(out)

    def cpu_share(self, window_s):
        """The container's CPU use over `window_s` seconds as a share of one CPU."""
        before = self.cpu_usec()
        t0 = time.monotonic()
        time.sleep(window_s)
        after = self.cpu_usec()
        return (after - before) / 1_000_000 / (time.monotonic() - t0)

    def container_state(self):
        """The container's state and restart count, from one inspection so the two describe the same moment."""
        inspected = json.loads(run("docker", "inspect", self.container).stdout)[0]
        state = inspected["State"]
        return {"running": state["Running"], "restarting": state["Restarting"], "status": state["Status"],
                "started_at": state["StartedAt"], "restarts": inspected["RestartCount"]}

    def wait_restarted(self, before, timeout):
        """The container's state once its restart policy has started it again after `before`, or a failure.

        Docker counts the restart and reports the container running, with
        `Restarting` set, from the moment its process exits: the container
        is started again, and its port published, only after the policy's
        delay. The restart is done when the count has risen and the
        container runs without `Restarting`."""
        return wait_until(
            lambda: (lambda s: s if s["restarts"] > before["restarts"] and s["running"] and not s["restarting"] else None)(
                self.container_state()),
            timeout, "the container to restart in place")


class StatusSampler:
    """Polls the service's status back to back from a few threads, keeping every sample: a runner is tainted only from its kill to its retirement, some tens of milliseconds."""

    def __init__(self, stack, interval=0.0, threads=4):
        import threading

        self.stack = stack
        self.interval = interval
        self.samples = []
        self.error = None
        self.stopping = threading.Event()
        self.threads = [threading.Thread(target=self.poll, daemon=True) for _ in range(threads)]

    def start(self):
        for thread in self.threads:
            thread.start()
        return self

    def poll(self):
        while not self.stopping.is_set():
            try:
                code, answer = self.stack.status()
            except AssertionError as error:
                self.error = error
                return
            if code == 200:
                self.samples.append((time.monotonic(), answer["ok"]["runners"], answer["ok"]["attempts"]))
            self.stopping.wait(self.interval)

    def stop(self):
        """Every sample, oldest first; a status the contract refused, heard while sampling, fails the run."""
        self.stopping.set()
        for thread in self.threads:
            thread.join(5)
        if self.error:
            sys.exit(f"FAIL: {self.error}")
        self.samples.sort(key=lambda sample: sample[0])
        return self.samples

    def max_of(self, state):
        return max((s[1][state] for s in self.samples), default=0)
