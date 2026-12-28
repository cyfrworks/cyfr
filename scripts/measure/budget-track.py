#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Whether V2's pull requests still get their answer within its budget.

    python3 -I scripts/v2/measure/budget-track.py [--merges N] [--file-issue]

It takes the last N merges to main (20) whose pull request
v2-fast-product.yml had passed by then, and holds the median of what the last
run that had took, from its push to the end of its last job, to the budget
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
PER_PAGE = 100


def ask(path):
    return json.loads(gh(f"{REPOSITORY}/{path}"))


def write(*args):
    done = subprocess.run(["gh", "api", *args], capture_output=True, text=True)
    if done.returncode:
        raise Unmeasured(f"gh api {args[0]}: {done.stderr.strip()}")


def seconds(run, jobs):
    """When an attempt of a run began and when its last job ended."""
    ended = [instant(job["completed_at"]) for job in jobs if job["completed_at"] and job["conclusion"] != "skipped"]
    if not ended:
        raise Unmeasured(f"run {run['id']} has no job that ended")
    return instant(run["created_at"] if run["run_attempt"] == 1 else run["run_started_at"]), max(ended)


def attempts(run):
    """Each attempt of a run that passed, the last first, with its jobs. They
    are asked for by its number: the run's own are those of whichever attempt
    is its last by then, which may have begun since the run was listed."""
    for number in range(run["run_attempt"], 0, -1):
        of = f"actions/runs/{run['id']}/attempts/{number}"
        attempt = run if number == run["run_attempt"] else ask(of)
        if attempt["conclusion"] == "success":
            yield attempt, ask(f"{of}/jobs?per_page=100")["jobs"]


def waited(pull):
    """What the last run took that had passed the pull request when it was
    merged, or None. One that ended after held nobody up, whenever it began."""
    merged = instant(pull["merged_at"])
    runs = ask(f"actions/workflows/{CI_WORKFLOW}/runs?head_sha={pull['head']['sha']}&event=pull_request&per_page=100")["workflow_runs"]
    begun = [run for run in runs if instant(run["created_at"]) <= merged]
    for run in sorted(begun, key=lambda run: run["run_number"], reverse=True):
        for attempt, jobs in attempts(run):
            began, ended = seconds(attempt, jobs)
            if ended <= merged:
                return ended - began
    return None


def measured(most):
    """`(pull request, seconds)` of the last `most` merges to main that waited
    for the workflow, the last merged first.

    GitHub lists closed pull requests by when each was last touched, which is
    never before it was merged. So the page to end at is one whose last was
    touched before the earliest merge that counts: the last of `most`, or,
    while there are fewer, any since there is such a workflow."""
    since = instant(ask(f"actions/workflows/{CI_WORKFLOW}")["created_at"])
    pulls, took, page = {}, {}, 0
    with ThreadPoolExecutor(8) as pool:
        while True:
            page += 1
            listed = ask(f"pulls?state=closed&base=main&sort=updated&direction=desc&per_page={PER_PAGE}&page={page}")
            pulls |= {pull["number"]: pull for pull in listed if pull["merged_at"] and instant(pull["merged_at"]) >= since}
            ordered = sorted(pulls.values(), key=lambda pull: instant(pull["merged_at"]), reverse=True)
            found = []
            for at in range(0, len(ordered), most):
                some = ordered[at : at + most]
                unasked = [pull for pull in some if pull["number"] not in took]
                took |= {pull["number"]: it for pull, it in zip(unasked, pool.map(waited, unasked))}
                found += [pull for pull in some if took[pull["number"]] is not None]
                if len(found) >= most:
                    break
            found = found[:most]
            until = instant(found[-1]["merged_at"]) if len(found) == most else since
            if len(listed) < PER_PAGE or instant(listed[-1]["updated_at"]) < until:
                return [(pull["number"], took[pull["number"]]) for pull in found]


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
