#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The scorecard's numbers (docs/plans/v2/plan/IMPLEMENTATION-PLAN.md §3.1).

    python3 -I scripts/v2/measure/measure.py time K... [-n RUNS] [--cold]
        [--edit FILE FROM TO] [--json FILE]
    python3 -I scripts/v2/measure/measure.py ci (--sha SHA | --run ID)... [--json FILE]
    python3 -I scripts/v2/measure/measure.py links LOG
    python3 -I scripts/v2/measure/measure.py rss (PID | --match NAME)...
    python3 -I scripts/v2/measure/measure.py wake --url URL [--host HOST] [--unix SOCKET]
        [--before COMMAND] [-n RUNS]
    python3 -I scripts/v2/measure/measure.py bundle FILE...

time measures k1, k2, k3, k4 and k6 on this host, RUNS times each (10), and
says the median run's seconds in five buckets that add up to its whole:

    compile      rustc and clippy, without the links
    link         the linker (linker.sh)
    test_exec    the tests themselves, as each harness reports them
    infra_boot   everything a test run waits for beside them: Cargo's look at
                 what is built, each program's start, a stage's other rows
    ci_overhead  what is no part of a check: a stage's queue and its planning

It measures HEAD, in a worktree of its own that it removes, so no file of
this checkout is edited or built. Before each run it makes a one-line edit
in that worktree: an item added to the measured file, another each time,
or with --edit FILE's text FROM becomes TO and back again, which takes the
place of the edit of the crate FILE is in. One run that is not counted comes
first. With --cold there is no edit, and every run starts with nothing
built. k1, k2, k3 and k6 take one quarter of the machine together
(scripts/heavy-check.sh), and k4 is a stage, which queues for its own.

ci is k5: the buckets of a run on GitHub, by its last job to end and what
its steps are called (STEPS), and beside it every other workflow that ran for
the same commit. It asks GitHub with gh. links is what a job says of its own
linker for it: `link_seconds=`, from the log linker.sh kept.

rss is k7, each process's private memory; wake is k8, the time from a
request to the first line of its answer, after COMMAND has put the home to
sleep, 100 times; bundle is k9, the files' size gzipped.

Exit 0 when every number was measured, whether or not it is within its
budget, which is said beside it; 1 when one could not be; 64 on usage.
"""
import argparse, gzip, http.client, json, math, os, re, shutil, socket, statistics, subprocess, sys, tempfile, time
from datetime import datetime
from pathlib import Path
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
BUCKETS = ("compile", "link", "test_exec", "infra_boot", "ci_overhead")

RULE = "crates/aqua-core/src/turn.rs"
# Each measurement: its budget in seconds, and what it runs.
TIMED = {
    "k1": (1, [("the rules of aqua-core", "test", "aqua-core", None)]),
    "k2": (10, [("a rule of aqua-core, its tests", "test", "aqua-core", RULE),
                ("a line of aqua, its tests", "test", "aqua", "crates/aqua/src/lib.rs")]),
    "k3": (60, [("a rule of aqua-core, cyfrd", "build", "cyfrd", RULE),
                ("a line of aqua, cyfrd", "build", "cyfrd", "crates/aqua/src/lib.rs")]),
    "k4": (180, [("a rule of aqua-core, handoff", "stage", None, RULE),
                 ("thread.stop, handoff", "stage", None, "contracts/catalog/thread.yaml"),
                 ("message.send, handoff", "stage", None, "contracts/catalog/message.yaml")]),
    "k6": (60, [("a line of opus, its tests", "test", "opus", "crates/opus/src/lib.rs")]),
}
CI_BUDGET, RSS_BUDGET, WAKE_BUDGET, BUNDLE_BUDGET = 300, 25_000_000, 0.150, 20_000

# The first word of a step's name in the v2 workflows, and its bucket. What
# GitHub adds to a job (Set up job, Post ..., Complete job) and a step with
# no name of its own (Run actions/...) set it up or take it down.
STEPS = {"Compile": "compile", "Lint": "compile", "Test": "test_exec", "Check": "test_exec",
         "Set": "infra_boot", "Post": "infra_boot", "Complete": "infra_boot", "Run": "infra_boot"}


class Unmeasured(Exception):
    pass


# --- arithmetic --------------------------------------------------------------

def union(spans):
    """The seconds covered by at least one of `spans`."""
    covered, end = 0.0, -math.inf
    for start, stop in sorted(spans):
        covered += max(0.0, stop - max(start, end))
        end = max(end, stop)
    return covered


def median_run(runs):
    """The buckets of the run whose whole is the median: of an even number of
    runs, the mean of the two in the middle, so they still add up to it."""
    ordered = sorted(runs, key=lambda run: sum(run.values()))
    middle = ordered[(len(ordered) - 1) // 2 : len(ordered) // 2 + 1]
    return {bucket: statistics.fmean(run[bucket] for run in middle) for bucket in BUCKETS}


def percentile(values, share):
    """The smallest value that `share` of them do not exceed."""
    return sorted(values)[max(0, math.ceil(share * len(values)) - 1)]


def buckets(**seconds):
    return {bucket: max(0.0, seconds.get(bucket, 0.0)) for bucket in BUCKETS}


# --- what cargo says ---------------------------------------------------------

def spans(path):
    """The `<start> <end>` pairs that end each line of a log."""
    if not Path(path).exists():
        return []
    return [tuple(map(float, line.split("\t")[-2:])) for line in Path(path).read_text().splitlines()]


def cargo_test(said, wall, links, building):
    """The buckets of one `cargo test` that took `wall` seconds, `links` of
    them in the linker. `building` is whether its own build is part of it."""
    ran = sum(map(float, re.findall(r"^test result: .* finished in ([\d.]+)s", said, re.M)))
    if not re.search(r"^test result: ok\. ", said, re.M):
        raise Unmeasured("cargo test reported no test")
    built = sum(map(float, re.findall(r"merged doctests compilation took ([\d.]+)s", said)))
    if building:
        found = re.search(r"^ *Finished .* in (?:(\d+)m )?([\d.]+)s$", said, re.M)
        if not found:
            raise Unmeasured("cargo test did not say how long its build took")
        built += int(found[1] or 0) * 60 + float(found[2])
    return buckets(compile=built - links, link=links, test_exec=ran, infra_boot=wall - max(built, links) - ran)


def stage(rows, wall, links, tests):
    """The buckets of a handoff that took `wall` seconds. `rows` are its
    times.tsv, by check, and `tests` what its tests row said."""
    of_cargo = [rows[name] for name in ("tools", "clippy", "tests") if name in rows]
    timed = buckets(compile=union(of_cargo) - links, link=links)
    if "tests" in rows:
        start, end = rows["tests"]
        of_tests = cargo_test(tests, end - start, 0.0, True)
        timed["test_exec"] = of_tests["test_exec"]
        timed["infra_boot"] = of_tests["infra_boot"]
        timed["compile"] = max(0.0, timed["compile"] - of_tests["test_exec"] - of_tests["infra_boot"])
    # The other rows run beside Cargo's: they cost what they outlast it by.
    timed["infra_boot"] += union(rows.values()) - union(of_cargo)
    timed["ci_overhead"] = max(0.0, wall - union(rows.values()))
    return timed


# --- this host ---------------------------------------------------------------

class Worktree:
    """HEAD, in a folder of its own."""

    def __init__(self, folder, edit=None):
        self.folder = Path(folder)
        # The edit --edit gives, and the crate whose own it takes the place of.
        self.given = edit
        self.made = 0
        self.edits = {}
        host = re.search(r"^host: (.*)$", self.run("rustc", "-vV")[0], re.M)[1]
        self.links = self.folder / "target" / "links.log"
        self.env = {**os.environ, "CYFR_LINK_LOG": str(self.links),
                    f"CARGO_TARGET_{host.upper().replace('-', '_')}_LINKER": str(HERE / "linker.sh")}

    def run(self, *command, env=None):
        """What `command` says, and the seconds it took."""
        began = time.perf_counter()
        ran = subprocess.run(command, cwd=self.folder, env=env or getattr(self, "env", None), text=True,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        took = time.perf_counter() - began
        if ran.returncode:
            raise Unmeasured(f"{' '.join(command)} exited {ran.returncode}:\n{ran.stdout[-4000:]}")
        return ran.stdout, took

    def linked(self):
        """The seconds in the linker since this was last asked."""
        seconds = union(spans(self.links))
        self.links.unlink(missing_ok=True)
        return seconds

    def edit(self, path):
        """One more one-line edit of `path`, and of what is generated from it."""
        self.made += 1
        at = self.folder / path
        original = self.edits.setdefault(path, at.read_text())
        if self.given and path.split("/src/")[0] == self.given[0].split("/src/")[0]:
            path, before, after = self.given
            at = self.folder / path
            text = self.edits.setdefault(path, at.read_text())
            if text.count(before) != 1:
                raise Unmeasured(f"{path} holds {before!r} {text.count(before)} times, not once")
            at.write_text(text.replace(before, after) if self.made % 2 else text)
        elif path.endswith(".yaml"):
            at.write_text(re.sub(r"^(    summary: .*)$", rf"\1 {self.made}", original, count=1, flags=re.M))
            self.run(self.folder / "target/debug/contracts-gen", "write")
        else:
            # Above the file's tests, where Clippy wants an item to be.
            code, tests, rest = original.partition("#[cfg(test)]\nmod tests")
            at.write_text(f"{code}#[used]\nstatic MEASURED: u32 = {self.made};\n\n{tests}{rest}".rstrip("\n") + "\n")

    def restore(self):
        self.run("git", "checkout", "--quiet", "--", ".")
        self.edits.clear()


def run_test(tree, package, _):
    _, building = tree.run("cargo", "test", "--locked", "--package", package, "--no-run")
    links = tree.linked()
    said, testing = tree.run("cargo", "test", "--locked", "--package", package)
    of_tests = cargo_test(said, testing, tree.linked(), False)
    of_tests["compile"] += building - links
    of_tests["link"] += links
    return of_tests


def run_rules(tree, package, _):
    said, took = tree.run("cargo", "test", "--locked", "--package", package)
    return cargo_test(said, took, tree.linked(), False)


def run_build(tree, package, _):
    _, building = tree.run("cargo", "build", "--locked", "--package", package)
    links = tree.linked()
    # It runs: with nothing to serve it says how it is used, and ends.
    began = time.perf_counter()
    ran = subprocess.run([tree.folder / "target/debug" / package], capture_output=True, text=True)
    if "usage" not in ran.stderr:
        raise Unmeasured(f"{package} does not run: exit {ran.returncode}: {ran.stderr}")
    return buckets(compile=building - links, link=links, infra_boot=time.perf_counter() - began)


def run_stage(tree, _, path):
    logs = tree.folder / "target" / "handoff"
    shutil.rmtree(logs, ignore_errors=True)
    env = {**tree.env, "STAGE_BASE": "HEAD"}
    _, took = tree.run("scripts/v2/stage.sh", "-l", str(logs), "handoff", env=env)
    lane = (logs / "lane.log").read_text().splitlines()
    if path and "fast" not in lane:
        raise Unmeasured(f"the edit of {path} is not the fast lane's:\n" + "\n".join(lane))
    rows = {line.split("\t")[0]: tuple(map(float, line.split("\t")[1:]))
            for line in (logs / "times.tsv").read_text().splitlines()}
    tests = logs / "tests.log"
    return stage(rows, took, tree.linked(), tests.read_text() if tests.exists() else "")


def measured(tree, metric, runs, cold):
    """Each thing `metric` measures, with the buckets of every run of it."""
    measures = TIMED[metric][1]
    if cold:
        # With nothing built the edits are one and the same.
        measures = dict.fromkeys((f"{package or 'the handoff'}, with nothing built", how, package, None)
                                 for _, how, package, _ in measures)
    for title, how, package, path in measures:
        run = {"test": run_test if path or cold else run_rules, "build": run_build, "stage": run_stage}[how]
        kept = []
        if how == "stage":
            # A handoff of no change is refused, and the generator writes the
            # edit's fragments: with nothing built, a new file is the change.
            tree.run("cargo", "build", "--quiet", "--locked", "--package", "contracts-gen")
        for number in range(runs + 1):
            if cold:
                if number == 0:
                    continue
                shutil.rmtree(tree.folder / "target", ignore_errors=True)
                (tree.folder / "target").mkdir()
                if how == "stage":
                    (tree.folder / "crates/aqua-core/README.md").write_text(f"{number}\n")
            elif path:
                tree.edit(path)
            tree.linked()
            timed = run(tree, package, path)
            if number:
                kept.append(timed)
            print(f"{metric} {title}: run {number} of {runs}: {sum(timed.values()):.2f}s", file=sys.stderr)
        tree.restore()
        yield {"metric": metric, "title": title, "budget": TIMED[metric][0], "cold": cold, "runs": kept}


def time_here(args):
    tree = Worktree(args.worktree, args.edit)
    return [found for metric in args.metrics for found in measured(tree, metric, args.runs, args.cold)]


def time_command(args):
    if args.worktree:
        # Inside the quarter the call below took.
        Path(args.json).write_text(json.dumps(time_here(args)))
        return
    root = subprocess.run(["bash", "-c", ". scripts/lib/run-names.sh && run_names_root"], cwd=ROOT, check=True,
                          capture_output=True, text=True).stdout.strip()
    folder = Path(tempfile.mkdtemp(prefix="cyfr-measure.", dir=root))
    args.worktree = folder / "tree"
    git = ["git", "-C", str(ROOT), "worktree"]
    found = []
    try:
        subprocess.run([*git, "add", "--quiet", "--detach", str(args.worktree), "HEAD"], check=True)
        (args.worktree / "target").mkdir()
        quartered = [metric for metric in args.metrics if metric != "k4"]
        if quartered:
            command = [sys.executable, "-I", __file__, "time", *quartered, "-n", str(args.runs),
                       "--worktree", str(args.worktree), "--json", str(folder / "found.json")]
            command += ["--cold"] * args.cold + (["--edit", *args.edit] if args.edit else [])
            held = [] if os.environ.get("HEAVY_CHECK_HELD") else [str(ROOT / "scripts/heavy-check.sh"), "-t", "7200", "--"]
            if subprocess.run([*held, *command], stdout=sys.stderr).returncode:
                raise Unmeasured("the measurement above did not end")
            found += json.loads((folder / "found.json").read_text())
        if "k4" in args.metrics:
            args.metrics = ["k4"]
            found += time_here(args)
    finally:
        subprocess.run([*git, "remove", "--force", str(args.worktree)], check=False)
        shutil.rmtree(folder, ignore_errors=True)
    say(found, args.json)


# --- GitHub ------------------------------------------------------------------

def gh(path):
    ran = subprocess.run(["gh", "api", path], capture_output=True, text=True, cwd=ROOT)
    if ran.returncode:
        raise Unmeasured(f"gh api {path}: {ran.stderr.strip()}")
    return ran.stdout


def instant(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()


def ci_run(run, jobs, links):
    """The buckets of a GitHub run. `links` answers the seconds a job said it
    was in the linker."""
    ran = [job for job in jobs if job["conclusion"] not in (None, "skipped")]
    if not ran or run["status"] != "completed":
        raise Unmeasured(f"run {run['id']} of {run['name']} has not ended")
    last = max(ran, key=lambda job: instant(job["completed_at"]))
    timed = buckets()
    for step in last["steps"]:
        if step["conclusion"] == "skipped" or not step["completed_at"]:
            continue
        word = step["name"].split()[0]
        if word not in STEPS:
            raise Unmeasured(f"no bucket is given for the step {step['name']!r}")
        timed[STEPS[word]] += instant(step["completed_at"]) - instant(step["started_at"])
    timed["link"] = min(links(last), timed["compile"])
    timed["compile"] -= timed["link"]
    whole = instant(last["completed_at"]) - instant(run["created_at"])
    timed["ci_overhead"] = max(0.0, whole - sum(timed.values()))
    return timed


def ci_command(args):
    def links(job):
        found = re.findall(r"link_seconds=([\d.]+)", gh(f"repos/{{owner}}/{{repo}}/actions/jobs/{job['id']}/logs"))
        return float(found[-1]) if found else 0.0

    runs = [json.loads(gh(f"repos/{{owner}}/{{repo}}/actions/runs/{run}")) for run in args.run]
    for sha in args.sha:
        runs += json.loads(gh(f"repos/{{owner}}/{{repo}}/actions/runs?head_sha={sha}&per_page=100"))["workflow_runs"]
    found = {}
    print("the runs:")
    for run in runs:
        jobs = json.loads(gh(f"repos/{{owner}}/{{repo}}/actions/runs/{run['id']}/jobs?per_page=100"))["jobs"]
        ended = [instant(job["completed_at"]) for job in jobs if job["completed_at"]]
        whole = max(ended) - instant(run["created_at"]) if ended else 0.0
        print(f"  {whole:7.0f}s  {run['conclusion'] or run['status']:<10}  {run['name']}  {run['head_sha'][:10]}  {run['event']}")
        if run["path"].split("/")[-1].startswith("v2-") and run["conclusion"] == "success":
            entry = {"metric": "k5", "title": run["name"], "budget": CI_BUDGET, "cold": False, "runs": []}
            found.setdefault(run["name"], entry)["runs"].append(ci_run(run, jobs, links))
    if not found:
        raise Unmeasured("none of them is a green run of a v2 workflow")
    print()
    say(list(found.values()), args.json)


def links_command(args):
    print(f"link_seconds={union(spans(args.log)):.2f}")


# --- a home ------------------------------------------------------------------

def private_bytes(pid):
    text = Path(f"/proc/{pid}/smaps_rollup").read_text()
    return 1024 * sum(int(kilobytes) for kilobytes in re.findall(r"^Private_(?:Clean|Dirty): +(\d+) kB$", text, re.M))


def rss_command(args):
    pids = list(args.pids)
    for name in args.match:
        for folder in Path("/proc").iterdir():
            if folder.name.isdigit():
                try:
                    if os.path.basename(os.readlink(folder / "exe")) == name:
                        pids.append(int(folder.name))
                except OSError:
                    pass  # It has ended, or is another user's.
    if not pids:
        raise Unmeasured("no process is named, or none runs")
    try:
        sizes = {pid: private_bytes(pid) for pid in sorted(set(pids))}
    except OSError as why:
        raise Unmeasured(f"{why}: read another user's process as root") from why
    for pid, size in sizes.items():
        print(f"  {pid:>8}  {size / 1e6:7.2f} MB")
    print(f"k7  {len(sizes)} processes: the largest {max(sizes.values()) / 1e6:.2f} MB of {RSS_BUDGET / 1e6:.0f}, "
          f"median {statistics.median(sizes.values()) / 1e6:.2f} MB, together {sum(sizes.values()) / 1e6:.2f} MB")


class OverUnix(http.client.HTTPConnection):
    def __init__(self, path, **rest):
        super().__init__("localhost", **rest)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)


def answered(args):
    """The seconds from asking to the first line of the answer."""
    url = urlsplit(args.url)
    if args.unix:
        home = OverUnix(args.unix, timeout=30)
    else:
        kind = http.client.HTTPSConnection if url.scheme == "https" else http.client.HTTPConnection
        home = kind(url.hostname, url.port, timeout=30)
    began = time.perf_counter()
    try:
        home.request("GET", url.path or "/", headers={"Host": args.host or url.netloc})
        status = home.getresponse().status
    except OSError as why:
        raise Unmeasured(f"{args.url}: {why}") from why
    finally:
        took = time.perf_counter() - began
        home.close()
    if status >= 500:
        raise Unmeasured(f"{args.url} answered {status}: that is not the home")
    return took


def wake_command(args):
    took = []
    for _ in range(args.runs):
        if args.before:
            subprocess.run(["bash", "-c", args.before], check=True, stdout=subprocess.DEVNULL)
        took.append(answered(args))
    print(f"k8  {len(took)} wakes: p50 {percentile(took, 0.5) * 1000:.1f} ms, "
          f"p95 {percentile(took, 0.95) * 1000:.1f} ms of {WAKE_BUDGET * 1000:.0f}")


def bundle_command(args):
    size = sum(len(gzip.compress(Path(path).read_bytes(), 9, mtime=0)) for path in args.files)
    print(f"k9  {size / 1000:.2f} kB of {BUNDLE_BUDGET / 1000:.0f}, gzipped")


# --- the command line --------------------------------------------------------

def say(found, path):
    print(f"{'':<4}{'':<36}{'median':>8}{'budget':>8}  " + "".join(f"{bucket:>12}" for bucket in BUCKETS) + f"{'range':>16}")
    for entry in found:
        run = median_run(entry["runs"])
        whole = [sum(run.values()) for run in entry["runs"]]
        middle = sum(run.values())
        over = "" if middle < entry["budget"] else "  over"
        print(f"{entry['metric']:<4}{entry['title']:<36}{middle:>7.2f}s{entry['budget']:>7}s  "
              + "".join(f"{run[bucket]:>11.2f}s" for bucket in BUCKETS)
              + f"{min(whole):>8.2f}-{max(whole):.2f}s{over}")
        entry["median"] = run
    if path:
        Path(path).write_text(json.dumps(found, indent=2) + "\n")


class Arguments(argparse.ArgumentParser):
    def error(self, message):
        self.print_usage(sys.stderr)
        print(message, file=sys.stderr)
        sys.exit(64)


def count(text):
    if not re.fullmatch(r"[1-9][0-9]{0,3}", text):
        raise argparse.ArgumentTypeError("RUNS is a number of runs")
    return int(text)


def main():
    parser = Arguments(prog="measure.py", description="The scorecard's numbers")
    commands = parser.add_subparsers(required=True, parser_class=Arguments)
    timed = commands.add_parser("time")
    timed.add_argument("metrics", nargs="+", choices=sorted(TIMED))
    timed.add_argument("-n", dest="runs", type=count, default=10)
    timed.add_argument("--cold", action="store_true")
    timed.add_argument("--edit", nargs=3, metavar=("FILE", "FROM", "TO"))
    timed.add_argument("--json")
    timed.add_argument("--worktree", help=argparse.SUPPRESS)
    timed.set_defaults(handler=time_command)
    ci = commands.add_parser("ci")
    ci.add_argument("--sha", action="append", default=[])
    ci.add_argument("--run", dest="run", action="append", default=[])
    ci.add_argument("--json")
    ci.set_defaults(handler=ci_command)
    links = commands.add_parser("links")
    links.add_argument("log")
    links.set_defaults(handler=links_command)
    rss = commands.add_parser("rss")
    rss.add_argument("pids", nargs="*", type=int)
    rss.add_argument("--match", action="append", default=[])
    rss.set_defaults(handler=rss_command)
    wake = commands.add_parser("wake")
    wake.add_argument("--url", required=True)
    wake.add_argument("--host")
    wake.add_argument("--unix")
    wake.add_argument("--before")
    wake.add_argument("-n", dest="runs", type=count, default=100)
    wake.set_defaults(handler=wake_command)
    bundle = commands.add_parser("bundle")
    bundle.add_argument("files", nargs="+")
    bundle.set_defaults(handler=bundle_command)
    args = parser.parse_args()
    try:
        args.handler(args)
    except Unmeasured as why:
        print(f"measure: {why}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
