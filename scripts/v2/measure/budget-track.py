#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Whether V2's pull requests still get their answer within its budget.

    python3 -I scripts/v2/measure/budget-track.py [--merges N] [--file-issue]

It takes the last N merges to main (20) whose pull request
v2-fast-product.yml passed, and holds the median of what each one's last
passing run took, from its push to the end of its last job, to the budget
scorecard row K5 has (measure.py). A merge from before the workflow, or
whose pull request it did not run for, is passed over and is none of the N.
It is every merge's run and not the fast lane's alone: whoever waits for the
workflow waits for it in either lane.

With --file-issue, a median over the budget opens an issue of a fixed title,
unless one is open, and one that is within it again closes that issue. Fewer
than N runs are said and are not judged. It asks GitHub with gh, for
GITHUB_REPOSITORY's or this checkout's repository.

Exit 0 when it was measured, over or not; 1 when it could not be; 64 on
usage.
"""
import json, os, statistics, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.dont_write_bytecode = True
from measure import CI_BUDGET, CI_WORKFLOW, Arguments, Unmeasured, count, gh, instant  # noqa: E402

REPOSITORY = f"repos/{os.environ.get('GITHUB_REPOSITORY') or '{owner}/{repo}'}"
TITLE = "V2 fast product takes longer than its budget"
MERGES = 20
# Their runs are among the workflow's last 300 that passed.
PAGES, PER_PAGE = 3, 100


def ask(path):
    return json.loads(gh(f"{REPOSITORY}/{path}"))


def write(*args):
    done = subprocess.run(["gh", "api", *args], capture_output=True, text=True)
    if done.returncode:
        raise Unmeasured(f"gh api {args[0]}: {done.stderr.strip()}")


def merged(runs, most):
    """The last `most` merges to main that have one of `runs`, the last merged
    first. GitHub lists closed pull requests by when each was last touched,
    which is never before it was merged, nor before the run it was merged on
    began: a page that ends before those can be the last one read."""
    if not runs:
        return []
    oldest = min(instant(run["created_at"]) for run in runs.values())
    found, page = {}, 0
    while True:
        page += 1
        pulls = ask(f"pulls?state=closed&base=main&sort=updated&direction=desc&per_page={PER_PAGE}&page={page}")
        found |= {pull["number"]: pull for pull in pulls if pull["merged_at"] and pull["head"]["sha"] in runs}
        last = sorted(found.values(), key=lambda pull: instant(pull["merged_at"]), reverse=True)[:most]
        if len(pulls) < PER_PAGE:
            return last
        until = max(oldest, instant(last[-1]["merged_at"])) if len(last) == most else oldest
        if instant(pulls[-1]["updated_at"]) < until:
            return last


def passed():
    """The last passing run of the workflow for each commit it ran for."""
    last = {}
    for page in range(1, PAGES + 1):
        runs = ask(f"actions/workflows/{CI_WORKFLOW}/runs?event=pull_request&status=success&per_page={PER_PAGE}&page={page}")["workflow_runs"]
        for run in runs:
            if run["run_number"] > last.get(run["head_sha"], {"run_number": 0})["run_number"]:
                last[run["head_sha"]] = run
        if len(runs) < PER_PAGE:
            break
    return last


def took(run, jobs):
    """The seconds a run took: this attempt of it, when it was run again."""
    ended = [instant(job["completed_at"]) for job in jobs if job["completed_at"] and job["conclusion"] != "skipped"]
    if not ended:
        raise Unmeasured(f"run {run['id']} has no job that ended")
    began = run["created_at"] if run["run_attempt"] == 1 else run["run_started_at"]
    return max(ended) - instant(began)


def measured(most):
    """`(pull request, seconds)` of the last `most` merges that have a run."""
    runs = passed()
    found = [(pull["number"], runs[pull["head"]["sha"]]) for pull in merged(runs, most)]
    with ThreadPoolExecutor(8) as pool:
        jobs = list(pool.map(lambda one: ask(f"actions/runs/{one[1]['id']}/jobs?per_page=100")["jobs"], found))
    return [(number, took(run, ran)) for (number, run), ran in zip(found, jobs)]


def report(runs, most):
    """What is said of `runs`, and whether they are over: None when there are too few."""
    said = [f"  {seconds:5.0f}s  #{number}" for number, seconds in runs]
    if len(runs) < most:
        return "\n".join([*said, f"{len(runs)} merges of {most}: too few to judge"]), None
    median = statistics.median(seconds for _, seconds in runs)
    over = median >= CI_BUDGET
    said.append(f"the median of the last {most} merges is {median:.0f}s: {'over' if over else 'within'} its {CI_BUDGET}s")
    return "\n".join(said), over


def file_issue(said, over):
    """Opens the issue, or closes it, and answers what was done."""
    issues = ask("issues?state=open&creator=app%2Fgithub-actions&per_page=100")
    there = [issue["number"] for issue in issues if issue["title"] == TITLE and "pull_request" not in issue]
    if over and not there:
        body = (f"{CI_WORKFLOW} is to answer a pull request in under {CI_BUDGET} seconds. "
                f"What each of the last merges waited for:\n\n```\n{said}\n```\n\n"
                "A budget that is missed is a defect: mend the boundary or the tests, and not the budget. "
                "This closes itself once the median is within it again.")
        write(f"{REPOSITORY}/issues", "-f", f"title={TITLE}", "-f", f"body={body}")
        return "an issue is opened"
    if over:
        return f"#{there[0]} is open for it"
    for number in there:
        write(f"{REPOSITORY}/issues/{number}/comments", "-f", f"body=It is within its budget again.\n\n```\n{said}\n```")
        write(f"{REPOSITORY}/issues/{number}", "-X", "PATCH", "-f", "state=closed")
    return f"#{there[0]} is closed" if there else "no issue is needed"


def main():
    parser = Arguments(prog="budget-track.py")
    parser.add_argument("--merges", type=count, default=MERGES)
    parser.add_argument("--file-issue", action="store_true")
    args = parser.parse_args()
    try:
        said, over = report(measured(args.merges), args.merges)
        print(said)
        if args.file_issue and over is not None:
            print(file_issue(said, over))
    except Unmeasured as why:
        print(f"budget-track: {why}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
