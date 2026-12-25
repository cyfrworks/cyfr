#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Take a merge back that turned main red, when that is safe to do alone.

    python3 -I scripts/v2/revert.py --red SHA --before SHA [--push]

v2-full.yml runs it when a run of its own on main fails, and only where the
repository's variable CYFR_V2_AUTO_REVERT is `true`. SHA is the commit that
run was of. It is reverted only when all of this holds, and otherwise it is
left alone for a person:

  it came to main alone: --before is where main was before the push that
  brought it, and is the commit before it. Of several merges in one push any
  may be to blame, whatever is known of those between;
  it is on main's own line, and is no revert this made and none that main has
  reverted since;
  v2-full.yml passed the commit before it, so that it is this one that turned
  main red. One whose run has not ended yet, or that has none, says nothing,
  and nobody is blamed;
  every file it changed is V2's alone (OURS). The released product's files
  are on the same main, and so are those both are built from: a change with
  one of them is not taken back here, and neither is a workflow's, which the
  token of a run may not write;
  its revert applies to main as it is now.

What is pushed is one commit more, never a rewritten line, and a main that
moved meanwhile is fetched and tried again. Without --push it says what it
would do and changes nothing but this checkout's HEAD, which is to be a
clean clone with main's history. Either way it says so on the pull request
the commit came by, which tells its author. A push made with a run's token
starts no workflow, so v2-full.yml is started for the reverted main by name.

Git's and GitHub's words are asked with `git` and `gh`, for the repository
GITHUB_REPOSITORY. Exit 0 when it was reverted, or would be; 3 when it was
left alone; 1 when something failed; 64 on usage.
"""
import argparse, json, os, re, subprocess, sys

WORKFLOW = "v2-full.yml"
MAIN = "main"
TRAILER = "Reverts-Merge"
# What nothing of the released product is built from or tested with.
OURS = ("crates/", "contracts/", "web/prism/", "scripts/v2/", "deploy/v2/", "apps/codex/internal/ops/v2/",
        "Dockerfile.cyfrd", "Cargo.toml", "Cargo.lock", "clippy.toml")
BOT = ("-c", "user.name=github-actions[bot]", "-c", "user.email=41898282+github-actions[bot]@users.noreply.github.com")
TRIES = 3


class Failed(Exception):
    pass


class LeftAlone(Exception):
    pass


def run(*command, check=True):
    done = subprocess.run(command, capture_output=True, text=True)
    if check and done.returncode:
        raise Failed(f"{' '.join(command[:3])}: {(done.stderr or done.stdout).strip()}")
    return done


def git(*args, check=True):
    done = run("git", *args, check=check)
    return done.stdout.strip() if check else done


def api(path, *more):
    return run("gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}/{path}", *more).stdout


def is_ours(path):
    return any(path == ours or ours.endswith("/") and path.startswith(ours) for ours in OURS) or path == "Dockerfile.cyfrd.dockerignore"


def standing(commit):
    """How v2-full.yml ended for `commit`: its last run's conclusion, or none."""
    runs = json.loads(api(f"actions/workflows/{WORKFLOW}/runs?head_sha={commit}&branch={MAIN}&per_page=100"))["workflow_runs"]
    last = max(runs, key=lambda one: (one["run_number"], one["run_attempt"]), default=None)
    return last and last["conclusion"]


def judge(red, pushed_on):
    """Fails with why `red`, pushed on top of `pushed_on`, is to be left alone, when it is."""
    line = git("rev-list", "--first-parent", f"origin/{MAIN}").split()
    if red not in line:
        raise LeftAlone(f"it is not on {MAIN}'s own line")
    trailer = f"--format=%(trailers:key={TRAILER},valueonly,separator=%x2C)"
    if git("show", "--no-patch", trailer, red):
        raise LeftAlone("it is a revert this made, and what it left is red too")
    since = git("log", "--first-parent", trailer, f"{red}..origin/{MAIN}").split()
    if red in since:
        raise LeftAlone(f"{MAIN} has reverted it already")
    before = line[line.index(red) + 1 :][:1]
    if not before:
        raise LeftAlone("there is no commit before it")
    if before[0] != pushed_on:
        raise LeftAlone(f"it did not come alone: {MAIN} was at {pushed_on[:10]} before that push, and the commit before it is {before[0][:10]}")
    passed = standing(before[0])
    if passed != "success":
        raise LeftAlone(f"{WORKFLOW} did not pass {before[0][:10]}, the commit before it ({passed or 'no run that ended'}), "
                        "so it is not known to be what turned it red")
    changed = git("diff", "--name-only", "--no-renames", "-z", before[0], red).split("\0")
    changed = [path for path in changed if path]
    if not changed:
        raise LeftAlone("it changed no file")
    others = [path for path in changed if not is_ours(path)]
    if others:
        some = ", ".join(others[:5]) + (f" and {len(others) - 5} more" if len(others) > 5 else "")
        raise LeftAlone(f"it changed what is not V2's alone: {some}")
    return before[0]


def revert(red, before):
    """Makes the revert on main as it is, in this checkout."""
    git("checkout", "--quiet", "--detach", f"origin/{MAIN}")
    parents = git("rev-list", "--parents", "--max-count=1", red).split()[1:]
    mainline = ["--mainline", "1"] if len(parents) > 1 else []
    done = git(*BOT, "revert", "--no-commit", *mainline, red, check=False)
    if done.returncode:
        git("reset", "--quiet", "--hard", f"origin/{MAIN}")
        raise LeftAlone(f"its revert does not apply to {MAIN} as it is now")
    if not git("status", "--porcelain", "--untracked-files=no"):
        raise LeftAlone(f"{MAIN} has none of it any more")
    subject = git("show", "--no-patch", "--format=%s", red)
    message = (f"Revert: {subject}\n\n{WORKFLOW} passed {before} and did not pass {red}, the commit after it.\n\n{TRAILER}: {red}\n")
    git(*BOT, "commit", "--quiet", "--message", message)
    return git("rev-parse", "HEAD")


def push(red, before, pushed_on):
    for _ in range(TRIES):
        made = revert(red, before)
        done = git("push", "origin", f"{made}:refs/heads/{MAIN}", check=False)
        if done.returncode == 0:
            return made
        was = git("rev-parse", f"origin/{MAIN}")
        git("fetch", "--quiet", "origin", MAIN)
        if git("rev-parse", f"origin/{MAIN}") == was:
            raise Failed(f"git push: {done.stderr.strip()}")
        judge(red, pushed_on)
    raise Failed(f"{MAIN} moved each of the {TRIES} times it was tried")


def tell(red, said):
    """Says so on the pull request `red` came by, whose author hears of it."""
    pulls = [pull["number"] for pull in json.loads(api(f"commits/{red}/pulls")) if pull["merge_commit_sha"] == red]
    link = f"{os.environ.get('GITHUB_SERVER_URL', 'https://github.com')}/{os.environ['GITHUB_REPOSITORY']}/actions/runs/{os.environ.get('GITHUB_RUN_ID', '')}"
    for number in pulls:
        api(f"issues/{number}/comments", "-f", f"body={WORKFLOW} did not pass {red} on {MAIN} ({link}). {said}")


def main():
    parser = argparse.ArgumentParser(prog="revert.py", exit_on_error=False)
    parser.add_argument("--red", required=True)
    parser.add_argument("--before", required=True)
    parser.add_argument("--push", action="store_true")
    try:
        args, more = parser.parse_known_args()
    except argparse.ArgumentError as why:
        more = [str(why)]
    except SystemExit:
        more = ["--red"]
    if more or not all(re.fullmatch(r"[0-9a-f]{40}", sha) for sha in (args.red, args.before)) or not os.environ.get("GITHUB_REPOSITORY"):
        print("usage: GITHUB_REPOSITORY=OWNER/NAME revert.py --red SHA --before SHA [--push]", file=sys.stderr)
        return 64
    red = args.red
    try:
        git("fetch", "--quiet", "origin", MAIN)
        try:
            before = judge(red, args.before)
            if not args.push:
                print(f"{red} would be reverted by {revert(red, before)}, which is not pushed")
                return 0
            made = push(red, before, args.before)
        except LeftAlone as why:
            print(f"{red} is left alone: {why}")
            if args.push:
                tell(red, f"It is not reverted by itself: {why}. Somebody has to look.")
            return 3
        print(f"{red} is reverted by {made}")
        tell(red, f"It is reverted by {made}, and can come again once it is mended.")
        api(f"actions/workflows/{WORKFLOW}/dispatches", "-f", f"ref={MAIN}")
    except (Failed, OSError, ValueError, KeyError) as why:
        print(f"revert: {why}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
