#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# What a release tag starts, .github/workflows/release.yml, held line by
# line, and the scripts it makes a release by, run for real.
#
# The graph: nothing is published unless every check passed. Each job that
# publishes (one that may write a tag, a release, a package or an
# attestation) needs every one of the checks itself, not through another
# job, under a condition no red or cancelled need passes and only a tag's
# push does; the builds push by digest alone, what no tag names, and the last
# job is the one that gives a tag. The suites it calls are full.yml's, word
# for word and machine for machine, on the images the builds pushed. It can
# neither be cancelled nor let a failure pass, reads no secret but the token
# GitHub makes for the run, and grants each job only what it needs.
#
# The jobs: each is exactly the data below (JOBS): its needs, its
# permissions, its machines and its steps in their order, each by its action
# or its whole script and everything it is given. So a step added, dropped,
# moved, made conditional or let fail is refused, and what the data says is
# what is held: an image is built once for each architecture on that
# architecture's own runner, from no cache, with max-mode provenance; the
# scan reads the loaded image and fails on a finding; the scanned image is
# the pushed one; the image starts; only then is its digest handed on. The
# hosting machine's image is built on the home's of its architecture by the
# digest this run pushed. The merge takes its image's two digests by exact
# name and attests what it printed; the CLI release packs the scaffold and
# writes release.json from the merged digests, validates it, signs it and
# then runs GoReleaser; and the tags name the merged digests.
#
# Beside it: that each job of suites.yml that runs an image of this tree's
# runs the one release.yml pushed when it is a release's, by the artifact the
# merge reads too (.github/actions/candidate-image), and builds none;
# .goreleaser.yml, codex-ci.yml's rehearsal of it, suites.yml's
# publication test, and that every image CI builds, it builds through
# .github/actions/image-build, with the Locus image's upgrade layer keyed on
# Debian's archive (scripts/apt-key.sh, APT_REFRESH) and no other image
# holding a package of Debian's.
#
# A release version is one rule, SEMVER, which
# contracts/vectors/release_manifest.json's versions hold: MAJOR.MINOR.PATCH,
# or the same with a SemVer pre-release (0.6.0-alpha.1).
#
# The checks run on the real files, then on fixtures and on mutants of the
# real files, each of which must be refused, so a check that stops checking
# fails here. Beside reading files, they run the tag check's step with
# scripts/release/version.sh on the tree's Cargo.toml and on planted ones,
# the steps that pack the scaffold and write release.json on a copy of the
# tree with a stand-in `docker`, scripts/release/scaffold.sh and
# scripts/release.sh for each of the vectors' versions, the latter in
# disposable repositories, and check the manifest's rules and SEMVER against
# the vectors. A Bash script that matches a version runs under a locale whose
# ranges admit letters outside ASCII where the host has one, so only its own
# LC_ALL=C keeps its match to ASCII. Needs PyYAML and jq for this mode, and
# runs one case with the real cargo where there is one.
#
# The release job's own mode checks the manifest it wrote, without PyYAML:
# its shape by the vector file's rules (the schema fingerprint among them),
# its version against the tag, its scaffold digest against the tarball's, its
# Caddy and Tailscale digests against the ones docker-compose.yml pins
# (third-party images the release does not build), and the tarball's stack
# against its image digests.
#
# Usage: python3 -I tests/ci-release-graph.py
#        python3 -I tests/ci-release-graph.py --manifest FILE --version VERSION --scaffold TARBALL
import copy
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKFLOWS = os.path.join(ROOT, ".github", "workflows")
RELEASE = os.path.join(WORKFLOWS, "release.yml")
FULL = os.path.join(WORKFLOWS, "full.yml")
SUITES = os.path.join(WORKFLOWS, "suites.yml")
CODEX_CI = os.path.join(WORKFLOWS, "codex-ci.yml")
ACTIONS = os.path.join(ROOT, ".github", "actions")
IMAGE_BUILD = "./.github/actions/image-build"
CANDIDATE = "./.github/actions/candidate-image"
GORELEASER = os.path.join(ROOT, "apps", "codex", ".goreleaser.yml")
COMPOSE = os.path.join(ROOT, "docker-compose.yml")
CARGO_TOML = "Cargo.toml"
VERSION_SH = os.path.join("scripts", "release", "version.sh")
SCAFFOLD_SH = os.path.join("scripts", "release", "scaffold.sh")
SCHEMA_SH = os.path.join("scripts", "release", "schema.sh")
MANIFEST_SH = os.path.join("scripts", "release", "manifest.sh")
VECTORS = os.path.join(ROOT, "contracts", "vectors", "release_manifest.json")

# The checks a release waits for, each a workflow release.yml calls.
CHECKS = ["suites", "codex-ci", "keeper-ci", "license-lint", "security"]
VERIFY = {"./.github/workflows/%s.yml" % n for n in CHECKS}
TERM_OK = re.compile(r"^github\.(repository|ref|event_name)\s*==\s*'[^']*'$")


def read_text(*path):
    with open(os.path.join(ROOT, *path)) as f:
        return f.read()


def together(work, items):
    """work of each item, side by side, in the items' order: each starts
    processes of its own and waits for them. As many at once as there are
    processors this may use, which only Linux says."""
    mine = os.sched_getaffinity(0) if hasattr(os, "sched_getaffinity") else range(os.cpu_count() or 1)
    with ThreadPoolExecutor(max_workers=min(8, len(mine))) as pool:
        return list(pool.map(work, items))


# --- the graph: no publication without the checks ---


def if_allowed(expr):
    """No condition, or a conjunction of repository, ref and event equalities
    with at most one bare success(); never ||, !, always(), failure() or cancelled()."""
    if expr is None:
        return True
    e = str(expr).strip()
    if e.startswith("${{") and e.endswith("}}"):
        e = e[3:-2].strip()
    if "||" in e or "!" in e.replace("!=", "") or "!=" in e:
        return False
    terms = [t.strip() for t in e.split("&&")]
    successes = [t for t in terms if t == "success()"]
    return len(successes) <= 1 and all(t == "success()" or TERM_OK.match(t) for t in terms)


def needs_of(job):
    n = job.get("needs", [])
    return [n] if isinstance(n, str) else list(n)


# A job publishes when it may write to the repository, the registry or an
# attestation, or calls a workflow that may; one with no permissions of its
# own or the workflow's has the repository's default, which may write. An
# image build's push alone is no publication: it pushes by digest only what
# no tag names before the merge (JOBS holds each build's step to exactly
# that).
PUBLISHING = {"contents", "packages", "id-token", "attestations"}


def publishes(wf, j):
    job = wf["jobs"][j]
    granted = job.get("permissions", wf.get("permissions"))
    if granted is None:
        return True
    if not isinstance(granted, dict):
        return str(granted) != "read-all"
    writes = {k for k in PUBLISHING if granted.get(k) == "write"}
    if steps_using(job, "docker/build-push-action"):
        writes.discard("packages")
    return bool(writes)


def check_graph(wf):
    jobs = wf["jobs"]
    verify = {j for j, job in jobs.items() if job.get("uses") in VERIFY}
    if {jobs[j]["uses"] for j in verify} != VERIFY:
        return "the checks are not all called"

    def ancestors(j, seen=None):
        seen = set() if seen is None else seen
        for n in needs_of(jobs[j]):
            if n not in seen:
                seen.add(n)
                ancestors(n, seen)
        return seen

    for j, job in jobs.items():
        missing = [n for n in needs_of(job) if n not in jobs]
        if missing:
            return f"{j} needs {missing}, which are not jobs"
    # A cycle of needs is a workflow GitHub never runs.
    for j in jobs:
        if j in ancestors(j):
            return f"{j} needs itself through its needs, so the workflow never runs"
    # A job that publishes needs each of the checks itself: the builds run
    # beside them, so a check reached only through another job is one a
    # build no longer carries. Its condition, and each of its ancestors',
    # admits no red or cancelled need.
    for j in jobs:
        if j in verify:
            continue
        if publishes(wf, j) and not verify <= set(needs_of(jobs[j])):
            return f"{j} publishes without needing every check itself"
        for k in {j} | (ancestors(j) - verify):
            if not if_allowed(jobs[k].get("if")):
                return f"{k} has a condition outside the allowed forms: {jobs[k].get('if')!r}"
    if wf.get("concurrency", {}).get("cancel-in-progress") not in (False, "false"):
        return "tag runs can be cancelled"
    for j, job in jobs.items():
        if j not in verify and "uses" not in job and "timeout-minutes" not in job:
            return f"{j} has no timeout"
    return None


# --- the jobs, exactly ---

HERE = "github.repository == 'cyfrworks/cyfr'"
# What publishes does so for a tag alone: started by hand, the workflow makes
# a candidate and stops at its checks.
FOR_A_TAG = HERE + " && github.event_name == 'push'"
READS = {"contents": "read"}
# The tags that start the workflow, as GitHub's filter patterns: a release
# version, and one with a pre-release. They admit more than SEMVER does;
# the tag check is the exact one.
TAG_FILTERS = ["[0-9]+.[0-9]+.[0-9]+", "[0-9]+.[0-9]+.[0-9]+-*"]
# The rest of the workflow. Its name on disk is the identity a release is
# verified by, and one publication waits for another, whatever its version.
WORKFLOW = {
    "name": "Release",
    "on": {"push": {"tags": TAG_FILTERS}, "workflow_dispatch": None},
    "permissions": READS,
    "concurrency": {"group": "${{ github.event_name == 'push' && 'publish' || format('candidate-{0}', github.ref) }}", "cancel-in-progress": False},
    "env": {"REGISTRY": "ghcr.io/cyfrworks"},
}

# The tag check: a job of its own, whose checkout has the whole history: that
# the commit may be released (scripts/ci/release-commit.sh), the
# version Cargo.toml declares (scripts/release/version.sh), which a tag has to
# be, and the release's written note.
TAG_JOB = "version"
COMMIT_RUN = 'scripts/ci/release-commit.sh "$GITHUB_SHA"'
# The release job asks it again right before the first thing that is public,
# for GitHub keeps the tag check's answer when a run's failed jobs are run
# again. No job after it does: the release is out by then.
MAY_RELEASE = {"env": {"GH_TOKEN": "${{ github.token }}"}, "run": COMMIT_RUN}
TAG_RUN = """set -euo pipefail
declared=$(scripts/release/version.sh) || {
  echo "::error::Cargo.toml declares no release's version for the workspace"
  exit 1
}
if [ "$GITHUB_EVENT_NAME" = push ] && [ "$GITHUB_REF_NAME" != "$declared" ]; then
  echo "::error::the tag $GITHUB_REF_NAME is not the version $declared that Cargo.toml declares"
  exit 1
fi
echo "This is release $declared, by Cargo.toml."
echo "version=$declared" >> "$GITHUB_OUTPUT"
"""
# The release's written note, the annotated tag's message beneath its
# subject (scripts/release.sh writes it from --notes): the version job
# refuses a tag that carries none, and the release job writes it beside
# release.json for GoReleaser to publish as the release's notes.
NOTE_CHECK_RUN = 'scripts/ci/release-note.sh "$GITHUB_REF_NAME" "$GITHUB_SHA" "$RUNNER_TEMP/release-note.md"'
NOTE_WRITE_RUN = 'scripts/ci/release-note.sh "$GITHUB_REF_NAME" "$GITHUB_SHA" "$RUNNER_TEMP/release/notes.md"'
PRISM_KERNEL_RUN = (
    'python3 -I scripts/ci/release-prism-kernel.py "$REGISTRY/cyfr@$(cat "$RUNNER_TEMP/merged/cyfr/digest")" '
    '"$RUNNER_TEMP/release/prism-kernel.js"'
)

# The images. The home's and Locus's are built from the tree, and the
# hosting machine's on the home's, given the hosting program as a build
# context of its own. No layer cache is read or written.
IMAGES = {"cyfr": "Dockerfile", "cyfr-locus": "Dockerfile.locus"}
ENTERPRISE = "cyfr-enterprise"
MACHINES = [{"arch": "amd64", "runner": "ubuntu-latest"}, {"arch": "arm64", "runner": "ubuntu-24.04-arm"}]
ARCHES = [row["arch"] for row in MACHINES]
# The switch to the containerd image store, which alone can hold an image
# with its attestation. It restarts the daemon, so it precedes buildx's
# builder and every build.
STORE_SWITCH = "sudo scripts/ci/containerd-image-store.sh"
# The upgrade layer's cache key: the archive's (scripts/apt-key.sh), read on
# every run that builds the Locus image, which alone holds Debian's packages.
IS_LOCUS = "matrix.image == 'cyfr-locus'"
APT_KEY_RUN = 'apt_key=$(scripts/apt-key.sh)\necho "key=$apt_key" >> "$GITHUB_OUTPUT"\n'
LOADED = "cyfr-scan/${{ matrix.image }}:${{ matrix.arch }}"
PUSHED = "${{ env.REGISTRY }}/${{ matrix.image }}"
# The image loaded for the scan and the boot, and the same result pushed by
# digest alone: no tag, cache or second destination beside them.
BUILD_OUTPUTS = f"type=docker,name={LOADED}\ntype=image,name={PUSHED},push-by-digest=true,name-canonical=true,push=true\n"

CHECKOUT = {"uses": "actions/checkout"}
STORE = {"run": STORE_SWITCH}
BUILDX = {"uses": "docker/setup-buildx-action"}
LOGIN = {"uses": "docker/login-action", "with": {
    "registry": "ghcr.io", "username": "${{ github.actor }}", "password": "${{ secrets.GITHUB_TOKEN }}"}}
SCAN = {"uses": "aquasecurity/trivy-action", "env": {"TRIVY_IMAGE_SRC": "docker"}, "with": {
    "version": "v0.77.0", "image-ref": LOADED, "format": "table", "exit-code": "1", "severity": "CRITICAL,HIGH",
    "ignore-unfixed": True, "trivyignores": ".trivyignore.yaml"}}
IS_PUSHED = {
    "env": {"SCANNED": LOADED, "PUSHED": PUSHED, "DIGEST": "${{ steps.build.outputs.digest }}", "ARCH": "${{ matrix.arch }}"},
    "run": 'scripts/ci/scanned-is-pushed.sh "$SCANNED" "$PUSHED" "$DIGEST"\nmkdir -p digest\necho "$DIGEST" > "digest/$ARCH"\n'
           'echo "- $ARCH: \\`$PUSHED@$DIGEST\\`" >> "$GITHUB_STEP_SUMMARY"\n'}
BOOTS = {"env": {"IMAGE": "${{ matrix.image }}", "LOADED": LOADED}, "run": 'scripts/ci/image-boots.sh "$IMAGE" "$LOADED"'}

NAMESAKES = {"if": IS_LOCUS, "env": {"LOADED": LOADED},
             "run": 'python3 tests/locus-backends-image/kept_home.py --namesakes "$LOADED"'}


# What a later job reads is there for as long as GitHub lets a run's failed
# jobs be run again.
def artifact_up(name, path):
    return {"uses": "actions/upload-artifact", "with": {
        "name": name, "path": path, "if-no-files-found": "error", "retention-days": 30}}


def artifact_down(name, path):
    return {"uses": "actions/download-artifact", "with": {"name": name, "path": path}}


def build(**given):
    return {"id": "build", "uses": "docker/build-push-action", "with": {
        "context": ".", "platforms": "linux/${{ matrix.arch }}", "provenance": "mode=max", "outputs": BUILD_OUTPUTS, **given}}


HAND_ON = artifact_up("digest-${{ matrix.image }}-${{ matrix.arch }}", "digest/${{ matrix.arch }}")
# The merge hands its printed digest to the CLI release and to the tags.
RECORD_RUN = 'mkdir -p merged\necho "$DIGEST" > merged/digest\n'
MERGE_RUN = (
    'digest=$(scripts/ci/merge-image.sh "$IMAGE" "$(cat digests/amd64)" "$(cat digests/arm64)")\n'
    'echo "digest=$digest" >> "$GITHUB_OUTPUT"\n'
)
NAME_RUN = 'scripts/ci/tag-image.sh "$IMAGE" "$GITHUB_REF_NAME" "$(cat merged/digest)"'
# The CLI release's manifest steps, in this order: the scaffold pinned to
# the merged digests, release.json written once, checked, then signed.
# release.json and its bundle live outside the checkout, in
# $RUNNER_TEMP/release, which GoReleaser's step names to .goreleaser.yml.
# Both signatures run through scripts/ci/retry.sh: a keyless signing is
# safe to repeat, and a transparency log too slow to answer fails one run.
SCAFFOLD_GLOB = "cyfr-scaffold.tar.gz"
PRISM_KERNEL_GLOB = "{{ .Env.RELEASE_MANIFEST_DIR }}/prism-kernel.js"
SCAFFOLD_RUN = """set -euo pipefail
cyfr=$(cat "$RUNNER_TEMP/merged/cyfr/digest")
locus=$(cat "$RUNNER_TEMP/merged/cyfr-locus/digest")
scripts/release/scaffold.sh apps/codex/cyfr-scaffold.tar.gz "$GITHUB_REF_NAME" "$cyfr" "$locus"
"""
# The schema fingerprint is what the release's own home image answers, by the
# merged digest, and the hosting machine's has to answer the same.
MANIFEST_RUN = """set -euo pipefail
mkdir -p "$RUNNER_TEMP/release"
cyfr=$(cat "$RUNNER_TEMP/merged/cyfr/digest")
enterprise=$(cat "$RUNNER_TEMP/merged/cyfr-enterprise/digest")
locus=$(cat "$RUNNER_TEMP/merged/cyfr-locus/digest")
schema=$(scripts/release/schema.sh "$GITHUB_REF_NAME" "$REGISTRY/cyfr@$cyfr" "$REGISTRY/cyfr-enterprise@$enterprise")
scripts/release/manifest.sh apps/codex/cyfr-scaffold.tar.gz "$GITHUB_REF_NAME" "$cyfr" "$enterprise" "$locus" "$schema" > "$RUNNER_TEMP/release/release.json"
"""
VALIDATE_RUN = (
    'python3 -I tests/ci-release-graph.py --manifest "$RUNNER_TEMP/release/release.json" '
    '--version "$GITHUB_REF_NAME" --scaffold apps/codex/cyfr-scaffold.tar.gz'
)
SIGN_RUN = (
    'scripts/ci/retry.sh cosign sign-blob --yes --new-bundle-format '
    '--bundle "$RUNNER_TEMP/release/release.json.sigstore.json" '
    '"$RUNNER_TEMP/release/release.json"'
)
HASH_RUN = """set -euo pipefail
checksum_file=$(echo "$ARTIFACTS" | jq -r '.[] | select(.type=="Checksum") | .path')
echo "hashes=$(cat "apps/codex/$checksum_file" | base64 -w0)" >> "$GITHUB_OUTPUT"
"""
GORELEASER_STEP = {"id": "goreleaser", "uses": "goreleaser/goreleaser-action", "with": {
    "version": "v2.20.4", "args": "release --clean --release-notes ${{ runner.temp }}/release/notes.md", "workdir": "apps/codex"},
    "env": {"GITHUB_TOKEN": "${{ secrets.GITHUB_TOKEN }}", "RELEASE_MANIFEST_DIR": "${{ runner.temp }}/release"}}
# Tag-pinned on purpose: the SLSA verifier resolves the reusable builder by
# its release tag.
PROVENANCE = "slsa-framework/slsa-github-generator/.github/workflows/generator_generic_slsa3.yml@v2.1.0"


def on_a_runner(needs, permissions, steps, runs_on="ubuntu-latest", when=HERE, **more):
    return {**({"needs": needs} if needs else {}), "if": when, "permissions": permissions, "runs-on": runs_on, **more, "steps": steps}


# Every job but the suites, which are full.yml's (check_suites): exactly
# these and what is in each, its bound in minutes apart. A step is without
# its name, and its action without the commit it is pinned to.
JOBS = {
    **{name: {"if": HERE, "uses": f"./.github/workflows/{name}.yml"} for name in CHECKS if name != "suites"},
    TAG_JOB: on_a_runner([], {**READS, "actions": "read"}, [
        {**CHECKOUT, "with": {"fetch-depth": 0}}, MAY_RELEASE,
        {"id": "version", "run": TAG_RUN}, {"if": "github.event_name == 'push'", "run": NOTE_CHECK_RUN},
    ], outputs={"version": "${{ steps.version.outputs.version }}"}),
    "images": on_a_runner([TAG_JOB], {"contents": "read", "packages": "write"}, [
        CHECKOUT, {"run": "scripts/ci/apparmor-profile.sh"}, STORE, BUILDX, LOGIN,
        {"id": "apt-key", "if": IS_LOCUS, "run": APT_KEY_RUN},
        build(file="${{ matrix.file }}", **{
            "build-args": "${{ " + IS_LOCUS + " && format('APT_REFRESH={0}', steps.apt-key.outputs.key) || '' }}"}),
        SCAN, IS_PUSHED, BOOTS, NAMESAKES, HAND_ON,
    ], "${{ matrix.runner }}", strategy={"matrix": {
        "image": list(IMAGES), "arch": ARCHES, "include": MACHINES + [{"image": i, "file": f} for i, f in IMAGES.items()]}}),
    "hosting": on_a_runner([TAG_JOB, "images"], {"contents": "read", "packages": "write"}, [
        CHECKOUT, STORE, BUILDX, LOGIN,
        artifact_down("digest-cyfr-${{ matrix.arch }}", "home"),
        {"id": "home", "env": {"ARCH": "${{ matrix.arch }}"},
         "run": 'digest=$(cat "home/$ARCH")\necho "digest=$digest" >> "$GITHUB_OUTPUT"\n'},
        build(file="scripts/release/enterprise.Dockerfile", **{
            "build-contexts": "hosting=enterprise",
            "build-args": "CYFR=${{ env.REGISTRY }}/cyfr@${{ steps.home.outputs.digest }}\nVERSION=${{ needs.version.outputs.version }}\n"}),
        SCAN, IS_PUSHED, BOOTS, HAND_ON,
    ], "${{ matrix.runner }}", strategy={"matrix": {"image": [ENTERPRISE], "arch": ARCHES, "include": MACHINES}}),
    "merge": on_a_runner(["images", "hosting", *CHECKS], {
        "contents": "read", "packages": "write", "id-token": "write", "attestations": "write"}, [
        CHECKOUT, LOGIN,
        artifact_down("digest-${{ matrix.image }}-amd64", "digests"), artifact_down("digest-${{ matrix.image }}-arm64", "digests"),
        {"id": "manifest", "env": {"IMAGE": PUSHED}, "run": MERGE_RUN},
        {"uses": "actions/attest-build-provenance", "with": {
            "subject-name": PUSHED, "subject-digest": "${{ steps.manifest.outputs.digest }}", "push-to-registry": True}},
        {"env": {"DIGEST": "${{ steps.manifest.outputs.digest }}"}, "run": RECORD_RUN},
        artifact_up("merged-${{ matrix.image }}", "merged/digest"),
    ], when=FOR_A_TAG, strategy={"matrix": {"image": ["cyfr", ENTERPRISE, "cyfr-locus"]}}),
    "release": on_a_runner([TAG_JOB, "merge", *CHECKS], {
        "actions": "read", "contents": "write", "id-token": "write", "attestations": "write"}, [
        {**CHECKOUT, "with": {"fetch-depth": 0}},
        {"uses": "actions/setup-go", "with": {"go-version-file": "apps/codex/go.mod", "cache-dependency-path": "apps/codex/go.sum"}},
        {"uses": "sigstore/cosign-installer", "with": {"cosign-release": "v3.1.7"}},
        *[artifact_down(f"merged-{image}", "${{ runner.temp }}/merged/" + image) for image in ("cyfr", ENTERPRISE, "cyfr-locus")],
        {"run": SCAFFOLD_RUN}, {"run": MANIFEST_RUN}, {"run": VALIDATE_RUN}, MAY_RELEASE, {"run": SIGN_RUN}, {"run": NOTE_WRITE_RUN},
        {"run": PRISM_KERNEL_RUN}, GORELEASER_STEP,
        {"uses": "actions/attest-build-provenance", "with": {"subject-path": "apps/codex/dist/checksums.txt"}},
        {"id": "hash", "env": {"ARTIFACTS": "${{ steps.goreleaser.outputs.artifacts }}"}, "run": HASH_RUN},
    ], when=FOR_A_TAG, outputs={"hashes": "${{ steps.hash.outputs.hashes }}"}),
    "provenance": {
        "if": FOR_A_TAG, "needs": ["release", *CHECKS],
        "permissions": {"actions": "read", "id-token": "write", "contents": "write"}, "uses": PROVENANCE,
        "with": {"base64-subjects": "${{ needs.release.outputs.hashes }}", "upload-assets": True}},
    # The last there is: no public name leads to an image before the release
    # that names it by its digest is published.
    "tags": on_a_runner(["merge", "release", "provenance", *CHECKS], {"contents": "read", "packages": "write"}, [
        CHECKOUT, LOGIN, artifact_down("merged-${{ matrix.image }}", "merged"),
        {"env": {"GH_TOKEN": "${{ github.token }}", "IMAGE": PUSHED}, "run": NAME_RUN},
    ], when=FOR_A_TAG, strategy={"fail-fast": False, "matrix": {"image": ["cyfr", ENTERPRISE, "cyfr-locus"]}}),
}
# The longest a job of its own may be let run, in minutes.
LONGEST = 60


def run_lines(step):
    return [line.strip() for line in str(step.get("run", "")).splitlines() if line.strip()]


def apart(got, want):
    """`got`, not `want`: of two maps what differs between them alone."""
    if isinstance(got, dict) and isinstance(want, dict):
        keys = [key for key in {**want, **got} if got.get(key) != want.get(key)]
        got, want = {key: got.get(key) for key in keys}, {key: want.get(key) for key in keys}
    return f"{got!r}, not {want!r}"


def step_differs(step, want):
    """Why `step` is not `want`, or None. A script is told by its lines, an
    action by its name, pinned to a commit."""
    what = repr(step.get("name") or step.get("uses") or step.get("run"))
    if set(step) - {"name"} != set(want):
        return f"{what} has {sorted(set(step) - {'name'})}, not {sorted(want)}"
    for key, value in want.items():
        if key == "uses":
            name, _, commit = str(step["uses"]).partition("@")
            if name != value or not re.fullmatch("[0-9a-f]{40}", commit):
                return f"{what} uses {step['uses']}, not {value} at a commit"
        elif key == "run":
            if run_lines(step) != run_lines({"run": value}):
                return f"{what} runs {step['run']!r}, not {value!r}"
        elif step[key] != value:
            return f"{what} has {key} {apart(step[key], value)}"
    return None


def check_job(name, job, want):
    for key in sorted(set(want) | set(job)):
        if key == "steps":
            continue
        if key == "timeout-minutes" and "uses" not in want:
            continue
        got, wanted = job.get(key), want.get(key)
        if key == "needs":
            got, wanted = sorted(needs_of(job)), sorted(wanted or [])
        if got != wanted:
            return f"{name}'s {key} is {apart(got, wanted)}"
    if "uses" in want:
        return None
    bound = job.get("timeout-minutes")
    if not isinstance(bound, int) or not 0 < bound <= LONGEST:
        return f"{name} is bounded at {bound!r} minutes, not at {LONGEST} at the most"
    steps = job.get("steps", [])
    for step, step_want in zip(steps, want["steps"]):
        reason = step_differs(step, step_want)
        if reason:
            return f"{name}'s step {reason}"
    if len(steps) != len(want["steps"]):
        return f"{name} has {len(steps)} steps, not {len(want['steps'])}"
    return None


def check_suites(wf, full):
    """The suites job is full.yml's: the same words on the same machines, so
    what a tag is held to is what each merge to main is. All it has of its own
    is that they run on the images this run pushed, which it waits for."""
    theirs = full["jobs"]["suites"]
    if set(theirs) != {"name", "strategy", "uses", "with"} or theirs["uses"] != "./.github/workflows/suites.yml":
        return f"full.yml's suites job is {sorted(theirs)} of {theirs.get('uses')}, which this does not read"
    machines = [row["runner"] for row in theirs["strategy"]["matrix"]["include"]]
    if sorted(machines) != sorted(row["runner"] for row in MACHINES):
        return f"full.yml's suites run on {machines}, not on each architecture an image is for"
    want = {**theirs, "if": HERE, "needs": ["images", "hosting"], "with": {**theirs["with"], "candidate": True}}
    if wf["jobs"].get("suites") != want:
        return f"the suites are {apart(wf['jobs'].get('suites'), want)}, as full.yml's are, on the images this run pushed"
    return None


# --- the images the suites run on ---

CANDIDATE_ALONE, NO_CANDIDATE = "inputs.candidate", "${{ !inputs.candidate }}"
# Each image of this tree's that a suite runs, by the name it runs it by, and
# the step that sets a release's out: the one its run pushed, by its digest.
SET_OUT = {f"{image}:ci": {"if": CANDIDATE_ALONE, "uses": CANDIDATE, "with": {"image": image, "tag": f"{image}:ci"}}
           for image in (*IMAGES, ENTERPRISE)}
# What is in a release's place where there is none, right before that step: the
# home's image as the job home-image built it, and Locus's built here. The
# hosting machine's is made by its own proof (HOSTING_PROOF), where it is
# given none.
IN_ITS_PLACE = {
    "cyfr:ci": {"if": NO_CANDIDATE, "uses": "./.github/actions/built-image", "with": {"image": "cyfr", "tag": "cyfr:ci"}},
    "cyfr-locus:ci": {"if": NO_CANDIDATE, "uses": IMAGE_BUILD, "with": {"image": "locus", "write": "false"}}}
BUILDS_THE_HOME = {"if": NO_CANDIDATE, "uses": IMAGE_BUILD, "with": {"image": "cyfr", "write": "false"}}
HOSTING_PROOF = "tests/release-boot/enterprise-image.sh ${{ inputs.candidate && 'cyfr-enterprise:ci cyfr:ci' || '' }}"
TAKES_THE_RUNNER = {"if": CANDIDATE_ALONE, "run": "scripts/runner.sh take cyfr-locus:ci"}
# Which images each job of suites.yml runs in a release. One that is not here
# runs none: it is of sources, or of what no image holds.
HOME, LOCUS, HOSTS = "cyfr:ci", "cyfr-locus:ci", "cyfr-enterprise:ci"
RUNS = {
    **dict.fromkeys(["stack", "custody", "link", "compose-core-a", "compose-core-b", "slice", "teller", "shared-thread",
                     "chat", "card", "consent", "real-programs", "homes"], {HOME}),
    **dict.fromkeys(["locus-bins", "locus", "builder", "backends-core", "backends-drivers", "backends-machine"], {LOCUS}),
    **dict.fromkeys(["locus-home", "compose-locus", "backends-e2e", "update"], {HOME, LOCUS}),
    "hosting": {HOME, HOSTS}}
RUNS_NONE = {
    "workspace", "workspace-tests", "parts", "prism-native", "enterprise", "keeper", "home-image", "runner", "runner-release",
    "test-programs", "directlaunch", "directlaunch-builds", "seed", "tooling", "tooling-host", "codex", "hostd", "harness",
    "rings", "update-plan",
    # These two build an older commit's, which is no release's.
    "update-old-home", "update-old-locus"}
# The steps of those jobs that test something and name no image: what they
# read is no program of ours, or what the step before took out of the image.
NAMES_NONE = {
    "tests/proxy-hsts/run.sh", 'enterprise/test/boot.sh "$RUNNER_TEMP/programs"',
    "bash tests/update-proof/choose-test.sh\nbash tests/update-proof/lib-test.sh"}
# The digest is the one the merge reads too (HAND_ON).
ARCH_HERE = "${{ runner.arch == 'ARM64' && 'arm64' || 'amd64' }}"
CANDIDATE_STEPS = [
    artifact_down("digest-${{ inputs.image }}-" + ARCH_HERE, "${{ runner.temp }}/digest-${{ inputs.image }}"),
    {"shell": "bash", "env": {"IMAGE": "${{ inputs.image }}", "ARCH": ARCH_HERE, "TAG": "${{ inputs.tag }}"},
     "run": 'scripts/ci/candidate-image.sh "ghcr.io/cyfrworks/$IMAGE" "$(cat "$RUNNER_TEMP/digest-$IMAGE/$ARCH")" "$TAG"'},
]


def check_candidate(suites, action):
    """A release's suites run on the images its run pushed, and on no other.
    Each job runs the images RUNS says and each of its tests names one, the
    first step that names an image is the one that sets it out, a step that
    builds or loads one stands right before that and is passed over in a
    release, and nothing gives its name to another."""
    given = suites.get("on", suites.get(True))["workflow_call"]["inputs"].get("candidate", {})
    if (given.get("type"), given.get("default")) != ("boolean", False):
        return f"suites.yml's input candidate is {given}, not a boolean that is false unless it is said"
    if set(suites["jobs"]) != set(RUNS) | RUNS_NONE:
        return f"suites.yml's jobs {sorted(set(suites['jobs']) ^ (set(RUNS) | RUNS_NONE))} are in one of RUNS and suites.yml alone"
    for name, job in suites["jobs"].items():
        steps = [{key: value for key, value in step.items() if key != "name"} for step in job.get("steps", [])]
        for i, step in enumerate(steps):
            # What is left out in a release is what stands in its images' place.
            if step.get("uses") in (IMAGE_BUILD, IN_ITS_PLACE[HOME]["uses"], CANDIDATE) or step.get("if") == NO_CANDIDATE:
                if name in RUNS_NONE:
                    if name.startswith("update-old-") or step == BUILDS_THE_HOME or name == "home-image" and step.get("if") == NO_CANDIDATE:
                        continue
                    return f"suites.yml's {name} sets out an image, and RUNS has none for it: {step}"
                tag = next((tag for tag, there in IN_ITS_PLACE.items() if step == there), None)
                if tag is not None and steps[i + 1 : i + 2] == [SET_OUT[tag]] or step in SET_OUT.values():
                    continue
                if name == "update" and str((step.get("with") or {}).get("tag", "")).split(":")[-1].startswith("old-"):
                    continue
                return f"suites.yml's {name} has an image that no step sets the release's out in place of: {step}"
        if name in RUNS_NONE:
            continue
        in_a_release = [step for step in steps if step.get("if") != NO_CANDIDATE]
        named = {tag for tag in SET_OUT if any(tag in json.dumps(step) for step in in_a_release)}
        if named != RUNS[name]:
            return f"suites.yml's {name} runs {sorted(named)} in a release, not {sorted(RUNS[name])}"
        for tag in named:
            first = next(step for step in in_a_release if tag in json.dumps(step))
            if first != SET_OUT[tag]:
                return f"suites.yml's {name} runs {tag} without setting the release's out: {first}"
            if any(re.search(rf"docker (image )?tag \S+ [\"']?{tag}", str(step.get("run"))) for step in steps):
                return f"suites.yml's {name} gives the name {tag} to another image"
        for step in job["steps"]:
            tests = str(step.get("name", "")).startswith("Test") and str(step.get("run", "")).strip() not in NAMES_NONE
            if tests and not any(tag in json.dumps(step) for tag in RUNS[name]):
                return f"suites.yml's {name} tests what it names no image for: {step['name']}"
    if TAKES_THE_RUNNER not in [{k: v for k, v in step.items() if k != "name"} for step in suites["jobs"]["locus-bins"]["steps"]]:
        return "suites.yml's locus-bins builds the runner that a release's proofs run, and does not take the release's"
    proofs = [step["run"] for job in suites["jobs"].values() for step in job.get("steps", []) if "enterprise-image.sh" in str(step.get("run"))]
    if proofs != [HOSTING_PROOF]:
        return f"suites.yml proves the hosting machine's image by {proofs}, not {HOSTING_PROOF!r}"
    steps = action["runs"]["steps"]
    for step, want in zip(steps, CANDIDATE_STEPS):
        reason = step_differs(step, want)
        if reason:
            return f"{CANDIDATE}'s step {reason}"
    if len(steps) != len(CANDIDATE_STEPS):
        return f"{CANDIDATE} has {len(steps)} steps, not {len(CANDIDATE_STEPS)}"
    return None


# The advisories are read each week, and for whatever release.yml makes: a
# tag's release, and a candidate that is started by hand.
ADVISORIES = "github.event_name == 'schedule' || github.event_name == 'workflow_dispatch' || startsWith(github.ref, 'refs/tags/')"


def check_advisories(security):
    job = security["jobs"].get("workspace-advisories") or {}
    if job.get("if") != ADVISORIES:
        return f"security.yml reads the advisories if {job.get('if')!r}, not {ADVISORIES!r}"
    asked = [str(step["run"]).strip() for step in job["steps"] if "check advisories" in str(step.get("run"))]
    if asked != ["cargo deny --locked check advisories", "cargo deny --manifest-path apps/prism/Cargo.toml --locked check advisories"]:
        return f"security.yml reads the advisories by {asked}"
    return None


def check_workflow(wf, full):
    # PyYAML reads the key `on` as YAML 1.1's true.
    rest = {"on" if key is True else key: value for key, value in wf.items() if key != "jobs"}
    if rest != WORKFLOW:
        return f"the workflow has {apart(rest, WORKFLOW)}"
    if set(wf["jobs"]) != set(JOBS) | {"suites"}:
        return f"the jobs are {sorted(wf['jobs'])}, not {sorted(set(JOBS) | {'suites'})}"
    for name, want in JOBS.items():
        reason = check_job(name, wf["jobs"][name], want)
        if reason:
            return reason
    return check_suites(wf, full)


# A failure turned into success: `|| true` or `|| :`.
IGNORED = re.compile(r"\|\|\s*(true|:)(?=\s|;|\)|$)", re.MULTILINE)


def check_failures_pass_nothing(wf):
    for j, job in wf["jobs"].items():
        if "continue-on-error" in job:
            return f"{j} has a job-level continue-on-error"
        for s in job.get("steps", []):
            if "continue-on-error" in s:
                return f"{j}'s step {s.get('name') or s.get('uses')!r} has continue-on-error"
            if IGNORED.search(str(s.get("run", ""))):
                return f"{j}'s step {s.get('name')!r} ignores a failure"
    return None


# The one secret there is: the token GitHub makes for the run, read by its
# name. An index into the secrets context is the same read under a spelling
# SECRET_REF does not see, and `inherit` passes every one on.
SECRET_REF = re.compile(r"secrets\.([A-Za-z_][A-Za-z0-9_]*)")
SECRET_INDEX = re.compile(r"\bsecrets\s*\[")


def strings_in(node, path=()):
    if isinstance(node, dict):
        for key, value in node.items():
            yield from strings_in(value, path + (key,))
    elif isinstance(node, list):
        for i, value in enumerate(node):
            yield from strings_in(value, path + (i,))
    elif isinstance(node, str):
        yield path, node


def check_secrets(wf):
    for j, job in wf["jobs"].items():
        if "secrets" in job:
            return f"{j} passes secrets on"
    for path, text in strings_in(wf):
        where = "/".join(str(p) for p in path)
        if SECRET_INDEX.search(text):
            return f"release.yml reads a secret by index at {where}, not by its name"
        for name in SECRET_REF.findall(text):
            if name != "GITHUB_TOKEN":
                return f"release.yml reads the secret {name} at {where}"
    return None


def refusal(wf, full):
    return check_graph(wf) or check_failures_pass_nothing(wf) or check_secrets(wf) or check_workflow(wf, full)


def steps_using(job, action):
    return [s for s in job.get("steps", []) if str(s.get("uses", "")).split("@")[0] == action]


def step_index(job, predicate):
    return next((i for i, s in enumerate(job.get("steps", [])) if predicate(s)), None)


# --- the images CI builds, and what is Debian's in them ---

# The upgrade layer's RUN, continued lines and all, runs the key's guard on
# APT_REFRESH before it upgrades.
APT_UPGRADE = re.compile(
    r"^RUN --mount=type=bind,source=scripts/apt-key\.sh,target=(\S+) \\\n"
    r"\s+bash \1 --update \"\$\{APT_REFRESH\}\" && apt-get upgrade",
    re.MULTILINE,
)
# The Dockerfile whose image holds Debian's packages, and the ones whose
# images hold none, so that no key is read for them.
OF_DEBIAN = "Dockerfile.locus"
NOT_OF_DEBIAN = ["Dockerfile", "scripts/release/enterprise.Dockerfile"]


# The ARG must be declared in the upgrade layer's own stage, between its
# FROM and the RUN: an ARG above the FROM, or in another stage, leaves
# ${APT_REFRESH} empty there, and the layer is served from cache forever.
def check_apt_layers(dockerfiles):
    text = dockerfiles[OF_DEBIAN]
    layer = APT_UPGRADE.search(text)
    if layer is None:
        return f"{OF_DEBIAN} has no apt-get upgrade layer that guards ${{APT_REFRESH}} with scripts/apt-key.sh"
    stage = [m.end() for m in re.finditer(r"^FROM\b.*$", text[: layer.start()], re.MULTILINE)]
    if not stage or not re.search(r"^ARG APT_REFRESH\b", text[stage[-1] : layer.start()], re.MULTILINE):
        return f"{OF_DEBIAN}'s apt-get upgrade layer does not read an ARG APT_REFRESH of its own stage"
    for path in NOT_OF_DEBIAN:
        if re.search(r"\b(apt|apt-get|dpkg)\b", re.sub(r"^\s*#.*$", "", dockerfiles[path], flags=re.MULTILINE)):
            return f"{path} runs apt, and its image is built without the archive's key"
    return None


# Every image build in CI but release.yml's (JOBS holds those) is made
# through the one action, .github/actions/image-build, whose Locus build
# reads APT_REFRESH from the archive's key as release.yml's does: no step
# of another workflow or composite action uses build-push-action or
# bake-action or runs a build of its own.
BUILD_ACTIONS = ("docker/build-push-action", "docker/bake-action")
BUILD_RUN = re.compile(r"\b(docker\s+(buildx\s+)?build|docker\s+image\s+build|buildx\s+bake)\b")
ACTION_IS_LOCUS = "inputs.image == 'locus'"
ACTION_KEY = {"id": "apt-key", "if": ACTION_IS_LOCUS, "shell": "bash", "run": APT_KEY_RUN}
ACTION_BUILD = {
    "context": ".",
    "file": "${{ " + ACTION_IS_LOCUS + " && 'Dockerfile.locus' || 'Dockerfile' }}",
    "build-args": "${{ " + ACTION_IS_LOCUS + " && format('APT_REFRESH={0}', steps.apt-key.outputs.key) || '' }}",
}


def builds_an_image(step):
    return any(a in str(step.get("uses", "")) for a in BUILD_ACTIONS) or bool(BUILD_RUN.search(str(step.get("run", ""))))


def check_ci_builds(workflows, actions):
    for name, doc in sorted(workflows.items()):
        if name == "release.yml":
            continue
        for job_name, job in (doc.get("jobs") or {}).items():
            for step in job.get("steps") or []:
                if builds_an_image(step):
                    where = f"{name} {job_name}: '{step.get('name', step.get('uses', 'a step'))}'"
                    return f"{where} builds an image other than through {IMAGE_BUILD}"
    for name, doc in sorted(actions.items()):
        for step in (doc.get("runs") or {}).get("steps") or []:
            if name != "image-build" and builds_an_image(step):
                return f"the {name} action's '{step.get('name', 'a step')}' builds an image other than through {IMAGE_BUILD}"
    if "image-build" not in actions:
        return f"there is no {IMAGE_BUILD} action"
    steps = (actions["image-build"].get("runs") or {}).get("steps") or []
    builds = [i for i, s in enumerate(steps) if builds_an_image(s)]
    keys = [i for i, s in enumerate(steps) if s.get("id") == ACTION_KEY["id"]]
    if len(builds) != 1 or not str(steps[builds[0]].get("uses", "")).startswith("docker/build-push-action@") or "if" in steps[builds[0]]:
        return f"{IMAGE_BUILD} does not build once, through build-push-action"
    if len(keys) != 1 or keys[0] > builds[0]:
        return f"{IMAGE_BUILD} does not read the archive's key once before it builds"
    reason = step_differs(steps[keys[0]], ACTION_KEY)
    if reason:
        return f"{IMAGE_BUILD}: {reason}"
    given = steps[builds[0]].get("with") or {}
    if {key: given.get(key) for key in ACTION_BUILD} != ACTION_BUILD or "build-contexts" in given:
        return f"{IMAGE_BUILD} builds from {given}, not {ACTION_BUILD}"
    return None


def ci_build_sources():
    import yaml

    workflows, actions = {}, {}
    for entry in sorted(os.listdir(WORKFLOWS)):
        if entry.endswith((".yml", ".yaml")):
            workflows[entry] = plain(yaml.safe_load(read_text(WORKFLOWS, entry)) or {})
    for entry in sorted(os.listdir(ACTIONS)):
        for file in ("action.yml", "action.yaml"):
            path = os.path.join(ACTIONS, entry, file)
            if os.path.exists(path):
                actions[entry] = plain(yaml.safe_load(read_text(path)) or {})
    return workflows, actions


def plain(node):
    """The document with nothing in it twice: a step that two jobs name by
    one anchor is a step of each, so a mutant of one leaves the other."""
    if isinstance(node, dict):
        return {key: plain(value) for key, value in node.items()}
    if isinstance(node, list):
        return [plain(value) for value in node]
    return node


def arg_above_stage(text):
    layer = APT_UPGRADE.search(text)
    stage = list(re.finditer(r"^FROM\b.*$", text[: layer.start()], re.MULTILINE))[-1]
    without = text.replace("\nARG APT_REFRESH=0\n", "\n", 1)
    return without.replace(stage.group(0), "ARG APT_REFRESH=0\n" + stage.group(0), 1)


def dockerfiles():
    return {path: read_text(path) for path in [OF_DEBIAN, *NOT_OF_DEBIAN]}


# suites.yml's `tooling` job runs the publication test once and as a check,
# after the switch: the test builds as release.yml does. full.yml, and so a
# release, runs it by that word (check_suites).
PUBLISH_TEST = "bash tests/ci-publish-test.sh"
TOOLING = "contains(format(' {0} ', inputs.suites), ' tooling ')"


def check_publish_test(suites, full):
    job = suites.get("jobs", {}).get("tooling")
    if job is None:
        return "suites.yml has no tooling job"
    if job.get("if") != TOOLING or "continue-on-error" in job:
        return f"suites.yml's tooling job runs if {job.get('if')!r}, or may fail"
    if not any(" tooling " in f" {row['suites']} " for row in full["jobs"]["suites"]["strategy"]["matrix"]["include"]):
        return "no machine of full.yml runs the suite `tooling`"
    tests = [s for s in job.get("steps", []) if str(s.get("run", "")).strip() == PUBLISH_TEST]
    if len(tests) != 1:
        return "suites.yml's tooling job does not run the publication test once"
    if "if" in tests[0] or "continue-on-error" in tests[0]:
        return "suites.yml's publication test is conditional or allowed to fail"
    return check_store_switch(job, lambda s: str(s.get("run", "")).strip() == PUBLISH_TEST, "the publication test")


def check_store_switch(job, before, what):
    steps = job.get("steps", [])
    at = [i for i, s in enumerate(steps) if "containerd-image-store.sh" in str(s.get("run", ""))]
    if len(at) != 1:
        return f"not one step switches to the containerd image store before {what}"
    step = steps[at[0]]
    if str(step.get("run", "")).strip() != STORE_SWITCH:
        return f"the store switch runs {step.get('run')!r}, not {STORE_SWITCH!r}"
    if "if" in step:
        return f"the store switch runs only if {step['if']}"
    if "continue-on-error" in step:
        return "the store switch has continue-on-error"
    first = step_index(job, before)
    if first is None or at[0] > first:
        return f"the store switch does not come before {what}"
    return None


# codex-ci.yml's rehearsal of the release's packaging
# (tests/ci-release-rehearsal.sh) runs the release's own GoReleaser.
REHEARSAL_RUN = "bash tests/ci-release-rehearsal.sh"


def check_rehearsal(codex_ci, release_wf):
    job = (codex_ci.get("jobs") or {}).get("release-rehearsal") or {}
    # The job's own conditions as well as its steps': no if and no
    # continue-on-error.
    extra = set(job) - {"name", "runs-on", "timeout-minutes", "steps"}
    if extra:
        return f"codex-ci.yml's release-rehearsal carries {sorted(extra)}"
    steps = job.get("steps", [])
    runs = [s for s in steps if str(s.get("run", "")).strip() == REHEARSAL_RUN]
    if len(runs) != 1 or set(runs[0]) - {"name", "run"}:
        return "codex-ci.yml's release-rehearsal does not run the rehearsal once, unconditionally"
    tools = [s for s in steps if str(s.get("uses", "")).startswith("goreleaser/goreleaser-action")]
    theirs = next(s for s in release_wf["jobs"]["release"]["steps"] if str(s.get("uses", "")).startswith("goreleaser/goreleaser-action"))
    if len(tools) != 1 or tools[0].get("uses") != theirs["uses"] or tools[0].get("with") != {
        "version": theirs["with"]["version"], "install-only": True
    }:
        return "codex-ci.yml's rehearsal installs another GoReleaser than the release's"
    if steps.index(tools[0]) > steps.index(runs[0]):
        return "codex-ci.yml's rehearsal runs before GoReleaser is installed"
    return None


# --- .goreleaser.yml ---

# Each build's one hook: scripts/ci/release-binary-check.sh on the binary
# it built, which refuses one built with a build tag or holding the
# release proof (apps/codex/cmd/release_proof.go), so the release fails
# before any archive or upload. Held exactly on every build: a build's
# hooks are its own, and GoReleaser refuses hooks in a per-target override.
RELEASE_BINARY_HOOKS = {"post": [{"cmd": '../../scripts/ci/release-binary-check.sh "{{ .Path }}"', "output": True}]}
# GoReleaser's signature over checksums.txt, as the protobuf bundle, with
# retry.sh's path from GoReleaser's workdir, apps/codex.
CHECKSUM_SIGN_CMD = "../../scripts/ci/retry.sh"
CHECKSUM_SIGN_ARGS = ["cosign", "sign-blob", "--new-bundle-format", "--bundle=${signature}", "${artifact}", "--yes"]
# What the release attaches beside its archives and their checksums: the
# scaffold from its workdir, apps/codex, the installer, and the manifest and
# its bundle from RELEASE_MANIFEST_DIR alone. An unset variable or a missing
# file fails the release.
ATTACHED = [
    SCAFFOLD_GLOB,
    "../../scripts/install.sh",
    "{{ .Env.RELEASE_MANIFEST_DIR }}/release.json",
    "{{ .Env.RELEASE_MANIFEST_DIR }}/release.json.sigstore.json",
    PRISM_KERNEL_GLOB,
]
# GoReleaser refuses a dirty tree, so what the job writes into the
# checkout before it runs is ignored by git.
CHECKOUT_WRITES = ["apps/codex/" + SCAFFOLD_GLOB]


def check_goreleaser(config):
    builds = config.get("builds") or []
    if not builds:
        return ".goreleaser.yml has no builds"
    for build in builds:
        if build.get("hooks") != RELEASE_BINARY_HOOKS:
            return (
                f".goreleaser.yml's build {build.get('binary')!r} has hooks {build.get('hooks')!r}, "
                f"not exactly {RELEASE_BINARY_HOOKS!r}"
            )
    # The changelog step is what reads --release-notes (GoReleaser's
    # changelog pipe): disabled, it publishes an empty body.
    if "disable" in (config.get("changelog") or {}):
        return f".goreleaser.yml's changelog sets disable ({config.get('changelog')!r}), so the release note is never read"
    release = config.get("release") or {}
    # A tag with a pre-release publishes a GitHub pre-release, and
    # GoReleaser marks no release the repository's latest.
    if release.get("prerelease") != "auto":
        return f".goreleaser.yml's release has prerelease {release.get('prerelease')!r}, not auto"
    if release.get("make_latest") is not False:
        return f".goreleaser.yml's release has make_latest {release.get('make_latest')!r}, not false"
    attached = [e.get("glob") for e in release.get("extra_files") or []]
    if attached != ATTACHED:
        return f".goreleaser.yml's release attaches {attached}, not exactly {ATTACHED}"
    # The scaffold names the images a CYFR runs, and is fetched by its
    # checksum: it is in the signed checksums.
    summed = [e.get("glob") for e in (config.get("checksum") or {}).get("extra_files") or []]
    if summed != [SCAFFOLD_GLOB, PRISM_KERNEL_GLOB]:
        return f".goreleaser.yml's checksums sum {summed}, not the scaffold and browser kernel"
    # A release has nothing for Homebrew, whose tap this workflow holds no
    # token of.
    for key in ("homebrew_casks", "brews"):
        if key in config:
            return f".goreleaser.yml writes a Homebrew {key}"
    # checksums.txt is signed into the protobuf bundle sigstore-go reads:
    # cosign 2 writes its legacy bundle without --new-bundle-format, which
    # `cyfr up` and `cyfr update` refuse.
    signs = config.get("signs") or []
    if [(s.get("cmd"), s.get("artifacts"), s.get("signature"), s.get("args")) for s in signs] != [
        (CHECKSUM_SIGN_CMD, "checksum", "${artifact}.sigstore.json", CHECKSUM_SIGN_ARGS)
    ]:
        return (
            f".goreleaser.yml's signs are {signs}, not {CHECKSUM_SIGN_CMD} over checksums.txt "
            f"with {CHECKSUM_SIGN_ARGS}"
        )
    return None


def check_ignored(paths):
    for path in paths:
        result = subprocess.run(
            ["git", "-C", ROOT, "check-ignore", "-q", "--no-index", "--", path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            timeout=60,
        )
        if result.returncode == 1:
            return f"{path} is not ignored by git, so GoReleaser finds the tree dirty"
        if result.returncode != 0:
            return f"git check-ignore {path} failed: {result.stderr.decode(errors='replace').strip()}"
    return None


# --- the manifest's rules, shared with contracts/vectors/release_manifest.json ---

DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
FINGERPRINT = re.compile(r"[0-9a-f]{64}")
# The one rule for a release version: MAJOR.MINOR.PATCH without leading
# zeros, optionally a SemVer pre-release, no build metadata, ASCII only.
# Always used with fullmatch, since $ also matches before a final newline,
# and spelled with [0-9], since \d admits digits outside ASCII.
SEMVER = re.compile(
    r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(-(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?"
)
RELEASE_VERSION = "release version (MAJOR.MINOR.PATCH, or with a pre-release)"
IMAGE_LINE = re.compile(r"^(\s*image:\s*)(\S+)\s*$")
CYFR_REPO = "ghcr.io/cyfrworks/cyfr"
LOCUS_REPO = "ghcr.io/cyfrworks/cyfr-locus"
# The third-party images the stack pins and the manifest names by the
# stack's digest: each manifest key and the repository its image line
# names.
PINNED_REPOS = {"caddy": "caddy", "tailscale": "tailscale/tailscale"}


def strict_json(data):
    def pairs(items):
        keys = [k for k, _ in items]
        if len(keys) != len(set(keys)):
            raise ValueError(f"duplicate keys in {keys}")
        return dict(items)

    def constant(name):
        raise ValueError(f"{name} is not JSON")

    return json.loads(data.decode("utf-8"), object_pairs_hook=pairs, parse_constant=constant)


def validate_manifest(obj, rule=SEMVER):
    """None when obj is a release manifest, else the reason it is not:
    exactly version, images, scaffold and schema_fingerprint; images exactly
    cyfr, cyfr_enterprise, cyfr_locus, caddy and tailscale; every digest sha256:<64 lowercase
    hex>; the schema fingerprint 64 lowercase hex; the version a release
    version by rule."""
    if not isinstance(obj, dict):
        return f"the manifest is {type(obj).__name__}, not an object"
    if set(obj) != {"version", "images", "scaffold", "schema_fingerprint"}:
        return f"the manifest's keys are {sorted(obj)}, not images, scaffold, schema_fingerprint and version"
    fingerprint = obj["schema_fingerprint"]
    if not isinstance(fingerprint, str) or not FINGERPRINT.fullmatch(fingerprint):
        return f"the schema fingerprint {fingerprint!r} is not 64 lowercase hex"
    version = obj["version"]
    if not isinstance(version, str) or not rule.fullmatch(version):
        return f"the version {version!r} is not a {RELEASE_VERSION}"
    images = obj["images"]
    if not isinstance(images, dict) or set(images) != {"cyfr", "cyfr_enterprise", "cyfr_locus", *PINNED_REPOS}:
        return f"the images are {images!r}, not exactly caddy, cyfr, cyfr_enterprise, cyfr_locus and tailscale"
    for name, digest in [*sorted(images.items()), ("scaffold", obj["scaffold"])]:
        if not isinstance(digest, str) or not DIGEST.fullmatch(digest):
            return f"{name}'s digest {digest!r} is not sha256:<64 lowercase hex>"
    return None


def vector_failures(vectors, rule=SEMVER):
    """The vector file's valid release and pre-release manifests accepted,
    every refused one refused, every accepted version matched by rule and
    every refused one not. Returns (failures, manifests, versions)."""
    failures = []
    for key, manifest, prerelease in (
        ("valid", vectors.get("valid"), False),
        ("valid_prerelease", vectors.get("valid_prerelease"), True),
    ):
        reason = validate_manifest(manifest, rule)
        if reason:
            failures.append(f"the vector file's {key} manifest is refused: {reason}")
        elif ("-" in manifest["version"]) != prerelease:
            failures.append(f"the vector file's {key} manifest names {manifest['version']!r}")
    refused = vectors.get("refused")
    if not isinstance(refused, list) or not refused:
        failures.append("the vector file has no refused manifests")
        refused = []
    for case in refused:
        if not isinstance(case, dict) or set(case) != {"name", "manifest"}:
            failures.append(f"a refused vector is not {{name, manifest}}: {case!r}")
        elif validate_manifest(case["manifest"], rule) is None:
            failures.append(f"a refused manifest vector was accepted: {case['name']}")
    versions = vectors.get("versions")
    counted = 0
    for key, accepted in (("accepted", True), ("refused", False)):
        values = versions.get(key) if isinstance(versions, dict) else None
        if not isinstance(values, list) or not values or not all(isinstance(v, str) for v in values):
            failures.append(f"the vector file's versions.{key} is not a list of versions")
            continue
        counted += len(values)
        for version in values:
            if bool(rule.fullmatch(version)) != accepted:
                failures.append(
                    f"the rule {'refuses' if accepted else 'accepts'} {version!r}, which versions.{key} holds"
                )
    return failures, len(refused), counted


def check_vectors(path=VECTORS):
    with open(path, "rb") as f:
        return vector_failures(strict_json(f.read()))


# Rules that are not SEMVER: the vectors must tell each from it.
RULE_MUTANTS = [
    ("MAJOR.MINOR.PATCH alone", r"[0-9]+\.[0-9]+\.[0-9]+"),
    ("leading zeros", SEMVER.pattern.replace("(0|[1-9][0-9]*)", "[0-9]+")),
    ("build metadata", SEMVER.pattern + r"(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?"),
    (
        "word characters for letters",
        SEMVER.pattern.replace("[0-9A-Za-z-]", r"[\w-]").replace("[A-Za-z-]", r"(?:[^\W\d]|-)"),
    ),
    ("empty pre-release identifiers", SEMVER.pattern.replace("[0-9A-Za-z-]*)", "[0-9A-Za-z-]*|)")),
    ("a v prefix", "v?" + SEMVER.pattern),
    ("digits outside ASCII", SEMVER.pattern.replace("[1-9][0-9]*", r"[1-9]\d*").replace("(0|", r"(\d|")),
]


def vector_mutants(vectors):
    """Vector files a check of the vectors must refuse, each with its name."""

    def changed(name, mutate):
        v = copy.deepcopy(vectors)
        mutate(v)
        return name, v

    def move(source, target):
        def mutate(v):
            v["versions"][target].append(v["versions"][source].pop(0))

        return mutate

    return [
        changed("valid_prerelease dropped", lambda v: v.pop("valid_prerelease")),
        changed("valid_prerelease naming a release", lambda v: v["valid_prerelease"].update(version="1.2.3")),
        changed("versions dropped", lambda v: v.pop("versions")),
        changed("versions.accepted emptied", lambda v: v["versions"].update(accepted=[])),
        changed("a refused version among the accepted", move("refused", "accepted")),
        changed("an accepted version among the refused", move("accepted", "refused")),
    ]


def image_ref(line):
    match = IMAGE_LINE.match(line)
    return (match.group(1), match.group(2)) if match else (None, None)


def repository(ref):
    name = ref.split("@", 1)[0]
    head, sep, tail = name.rpartition(":")
    return head if sep and "/" not in tail else name


def compose_pinned(text, key):
    """The one digest docker-compose.yml's image lines pin PINNED_REPOS[key] at."""
    digests = []
    for line in text.splitlines():
        _, ref = image_ref(line)
        if ref is not None and repository(ref) == PINNED_REPOS[key]:
            digests.append(ref.split("@", 1)[1] if "@" in ref else None)
    if len(digests) < 1 or len(set(digests)) != 1 or not DIGEST.fullmatch(digests[0] or ""):
        return None, f"docker-compose.yml's {key} images name {digests}, not one digest"
    return digests[0], None


def check_scaffold_compose(text, manifest):
    """The scaffold's stack names exactly the manifest's images: every
    cyfr and cyfr-locus image at the release's version and digest, Caddy
    and Tailscale each at its digest, and no other image."""
    version, images = manifest["version"], manifest["images"]
    want = {
        CYFR_REPO: f"{CYFR_REPO}:{version}@{images['cyfr']}",
        LOCUS_REPO: f"{LOCUS_REPO}:{version}@{images['cyfr_locus']}",
    }
    pinned = {repo: key for key, repo in PINNED_REPOS.items()}
    seen = {CYFR_REPO: 0, LOCUS_REPO: 0, **{repo: 0 for repo in pinned}}
    for line in text.splitlines():
        if not re.match(r"^\s*image:", line):
            continue
        _, ref = image_ref(line)
        repo = repository(ref) if ref else None
        if repo in want and ref != want[repo]:
            return f"the scaffold's stack names {ref}, not {want[repo]}"
        if repo in pinned and not ref.endswith("@" + images[pinned[repo]]):
            return f"the scaffold's stack names {ref}, not {repo} at {images[pinned[repo]]}"
        if repo not in seen:
            return f"the scaffold's stack names {line.strip()!r}, which the manifest does not cover"
        seen[repo] += 1
    if 0 in seen.values():
        return f"the scaffold's stack names images {seen}, not each of cyfr, cyfr-locus, caddy and tailscale"
    return None


def tar_member(tarball, name):
    with tarfile.open(tarball, "r:gz") as tar:
        found = [m for m in tar.getmembers() if m.name == name]
        if len(found) != 1 or not found[0].isfile():
            return None
        return tar.extractfile(found[0]).read()


def check_manifest(data, version, scaffold, compose_text):
    try:
        manifest = strict_json(data)
    except ValueError as e:
        return f"release.json is not one strict JSON value: {e}"
    reason = validate_manifest(manifest)
    if reason:
        return reason
    if not SEMVER.fullmatch(version):
        return f"the tag {version!r} is not a {RELEASE_VERSION}"
    if manifest["version"] != version:
        return f"release.json is release {manifest['version']}, the tag {version}"
    with open(scaffold, "rb") as f:
        digest = "sha256:" + hashlib.sha256(f.read()).hexdigest()
    if manifest["scaffold"] != digest:
        return f"release.json's scaffold is {manifest['scaffold']}, the tarball's digest {digest}"
    for key in PINNED_REPOS:
        digest, reason = compose_pinned(compose_text, key)
        if reason:
            return reason
        if manifest["images"][key] != digest:
            return f"release.json's {key} is {manifest['images'][key]}, docker-compose.yml's {digest}"
    try:
        staged = tar_member(scaffold, "docker-compose.yml")
    except (tarfile.TarError, OSError) as e:
        return f"the scaffold is not a readable tarball: {e}"
    if staged is None:
        return "the scaffold holds no one docker-compose.yml at its root"
    return check_scaffold_compose(staged.decode("utf-8"), manifest)


def manifest_mode(argv):
    """--manifest FILE --version VERSION --scaffold TARBALL, each once."""
    args = {}
    rest = list(argv)
    while rest:
        flag = rest.pop(0)
        if flag not in ("--manifest", "--version", "--scaffold") or flag in args or not rest:
            print("usage: ci-release-graph.py [--manifest FILE --version VERSION --scaffold TARBALL]", file=sys.stderr)
            return 64
        args[flag] = rest.pop(0)
    if len(args) != 3:
        print("usage: ci-release-graph.py [--manifest FILE --version VERSION --scaffold TARBALL]", file=sys.stderr)
        return 64
    with open(args["--manifest"], "rb") as f:
        data = f.read()
    compose = read_text(COMPOSE)
    reason = check_manifest(data, args["--version"], args["--scaffold"], compose)
    if reason:
        print(f"FAIL: {reason}")
        return 1
    print(f"release manifest ok: {args['--manifest']} is release {args['--version']} and names its scaffold and images")
    return 0


# --- the tag check: nothing builds or publishes under a tag Cargo.toml does not declare ---


def declared_version(text):
    """The one line that gives the workspace its version, and that version."""
    found = re.findall(r'(?m)^\[workspace\.package\]\n(?:(?!\[).*\n)*?(version = "([^"\n]*)")$', text)
    if len(found) != 1 or not SEMVER.fullmatch(found[0][1]):
        raise SystemExit(f"FAIL: {CARGO_TOML} declares {found}, not one {RELEASE_VERSION}")
    return found[0]


def real_version():
    return declared_version(read_text(CARGO_TOML))[1]


def other_version(version):
    """The version with the next PATCH, its pre-release kept."""
    core, sep, pre = version.partition("-")
    major, minor, patch = core.split(".")
    return f"{major}.{minor}.{int(patch) + 1}{sep}{pre}"


def other_prerelease(version):
    """The version's MAJOR.MINOR.PATCH with a pre-release it does not carry."""
    core, _, pre = version.partition("-")
    return core + "-" + ("rc.9" if pre != "rc.9" else "rc.8")


def version_vectors():
    """The vector file's accepted and refused versions; check_vectors holds
    their shape."""
    with open(VECTORS, "rb") as f:
        versions = strict_json(f.read()).get("versions")
    if not isinstance(versions, dict):
        return [], []
    return [list(v) if isinstance(v, list) else [] for v in (versions.get("accepted"), versions.get("refused"))]


_SCRATCH = []
_LOCALE = []


def scratch():
    if not _SCRATCH:
        _SCRATCH.append(tempfile.mkdtemp(prefix="ci-release-graph."))
    return _SCRATCH[0]


def folder(name):
    """A new folder of the run's."""
    return tempfile.mkdtemp(prefix=name + "-", dir=scratch())


def write(path, text, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, mode)
    return path


def range_locale():
    """A locale under which bash's [A-Za-z] admits a letter outside ASCII,
    as some UTF-8 locales' collation does, so a script that matches a
    version without LC_ALL=C of its own is refused; else C.UTF-8, the
    runner's own."""
    if not _LOCALE:
        found = "C.UTF-8"
        for candidate in ("en_US.UTF-8", "en_US.utf8", "en_GB.UTF-8", "de_DE.UTF-8"):
            probe = subprocess.run(
                ["bash", "--noprofile", "--norc", "-c", '[[ "$1" =~ ^[A-Za-z]$ ]]', "bash", "\u00e5"],
                env={"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "LC_ALL": candidate},
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=60,
            )
            if probe.returncode == 0:
                found = candidate
                break
        _LOCALE.append(found)
    return _LOCALE[0]


def matches_in_c_locale(lines):
    """Whether `export LC_ALL=C` comes before the first =~ match."""
    first = next((i for i, line in enumerate(lines) if "=~" in line), len(lines))
    return C_LOCALE in [line.strip() for line in lines[:first]]


def run_step(script, cwd, env, path=None):
    """The step's script as the runner runs it: bash -e with pipefail, its
    script a file, the working directory the checkout, and nothing in the
    environment but PATH, range_locale() and env."""
    step = write(os.path.join(folder("step"), "step.sh"), script)
    result = subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", step],
        cwd=cwd,
        env={"PATH": path or os.environ.get("PATH", "/usr/bin:/bin"), "LC_ALL": range_locale(), **env},
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        timeout=60,
    )
    return result.returncode, result.stdout.decode(errors="replace")


def planted_cargo(text, version_sh):
    """A tree holding only Cargo.toml and the script that reads it."""
    tree = folder("cargo")
    write(os.path.join(tree, CARGO_TOML), text)
    write(os.path.join(tree, VERSION_SH), version_sh, 0o755)
    return tree


def tag_cases(version_sh):
    """(description, tree, tag, expected) cases the comparison is run on, in
    trees that read their version by version_sh: the real Cargo.toml, ones
    planted around it, and one declaring each of the vector file's
    versions."""
    text = read_text(CARGO_TOML)
    line, real = declared_version(text)
    other = other_version(real)

    def tree(changed):
        return planted_cargo(changed, version_sh)

    def declaring(version):
        # A basic string of TOML's has the escapes of JSON's.
        return tree(text.replace(line, "version = " + json.dumps(version), 1))

    here = tree(text)
    moved = declaring(other)
    core = real.partition("-")[0]
    cases = [
        ("the declared version", here, real, True),
        ("another version", here, other, False),
        ("the declared version with a v", here, "v" + real, False),
        ("the declared version with a suffix", here, real + "-rc.1", False),
        ("the declared version with build metadata", here, real + "+build.5", False),
        ("another pre-release of the declared version", here, other_prerelease(real), False),
        ("an empty tag", here, "", False),
        ("the real tag on a tree that declares another version", moved, real, False),
        ("the tag a tree that declares another version names", moved, other, True),
        ("a tree that declares two versions", tree(text.replace(line, line + f'\nversion = "{other}"', 1)), real, False),
        ("a tree that declares none", tree(text.replace(line + "\n", "", 1)), real, False),
        ("a tree whose version is a package's and not the workspace's",
         tree(f'[package]\nname = "one"\nversion = "{real}"\n'), real, False),
        ("a tree that declares no text", tree(text.replace(line, "version = 1", 1)), "1", False),
        ("a tree with no Cargo.toml that can be read", tree("[workspace.package\n"), real, False),
    ]
    if core != real:
        cases.append(("the declared version without its pre-release", here, core, False))
    accepted, refused = version_vectors()
    for version in accepted:
        its = declaring(version)
        version_core, pre = version.partition("-")[::2]
        cases.append((f"a tree declaring {version} under its tag", its, version, True))
        cases.append((f"a tree declaring {version} under another pre-release", its, other_prerelease(version), False))
        if pre:
            cases.append((f"a tree declaring {version} under {version_core}", its, version_core, False))
    # A tag of more than one line is none that git has.
    cases += [(f"a tree declaring {version!r}, no release version, under that tag", declaring(version), version, False)
              for version in refused if "\n" not in version]
    return cases


def tag_failure(version_sh):
    """The tag check's step (JOBS) with version_sh, on each of tag_cases: the
    first that does not go as it has to, or None, and how many there are."""
    cases = tag_cases(version_sh)

    def told(tree, name, event="push"):
        """How the step ends, what it says, and the version it hands on."""
        output = write(os.path.join(folder("output"), "output"), "")
        ended = run_step(TAG_RUN, tree, {"GITHUB_EVENT_NAME": event, "GITHUB_REF_NAME": name, "GITHUB_OUTPUT": output})
        return (*ended, read_text(output))

    ran = together(lambda case: told(*case[1:3]), cases)
    for (what, _, tag, passes), (status, output, handed) in zip(cases, ran):
        if passes and status != 0:
            return f"the tag check refuses {what} ({tag!r}): exit {status}: {output.strip()[-300:]}", len(cases)
        if not passes and status == 0:
            return f"the tag check accepts {what} ({tag!r})", len(cases)
        if not passes and "::error::" not in output:
            return f"the tag check refuses {what} ({tag!r}) without an ::error:: line: {output.strip()[-300:]}", len(cases)
        if handed != (f"version={tag}\n" if passes else ""):
            return f"the tag check hands on {handed!r} for {what} ({tag!r})", len(cases)
    # A mismatch names both the tag and the declared version.
    real, other = cases[0][2], cases[1][2]
    error = next((line for line in ran[1][1].splitlines() if line.startswith("::error::")), "")
    if other not in error or real not in error:
        return f"the tag check's refusal of {other!r} does not name it and {real!r}: {error!r}", len(cases)
    # A candidate has no tag: it is started on a branch, of the version its
    # tree declares.
    status, output, handed = told(cases[0][1], "main", "workflow_dispatch")
    if status != 0 or handed != f"version={real}\n":
        return f"the tag check of a candidate exits {status} and hands on {handed!r}: {output.strip()[-300:]}", len(cases)
    return None, len(cases)


VERSION_SH_MUTANTS = [
    ("a rule without pre-releases", lambda t: t.replace(r'(?:-{part}(?:\.{part})*)?"', '"', 1)),
    ("a rule unanchored at its end", lambda t: t.replace("re.fullmatch(", "re.match(", 1)),
    ("the version unchecked against the rule", lambda t: t.replace("    sys.exit(f", "    0 and sys.exit(f", 1)),
    ("a package's version taken for the workspace's",
     lambda t: t.replace('.get("workspace", {}).get("package", {})', '.get("package", {})', 1)),
]


def tag_failures():
    """The real check, and each mutant of version.sh refused by it."""
    script = read_text(VERSION_SH)
    reason, cases = tag_failure(script)
    failures = [reason] if reason else []
    # In the checkout itself too, whose tree the workflow runs it in.
    status, output = run_step(TAG_RUN, ROOT, {"GITHUB_EVENT_NAME": "push", "GITHUB_REF_NAME": real_version(), "GITHUB_OUTPUT": os.devnull})
    if status != 0:
        failures.append(f"the tag check refuses this tree's own version: exit {status}: {output.strip()[-300:]}")
    return failures + mutants_accepted("version.sh", script, VERSION_SH_MUTANTS, lambda mutant: tag_failure(mutant)[0]), cases


def mutants_accepted(name, script, mutants, check):
    """A line for each mutant of script that changed nothing, or that check
    finds nothing wrong with."""
    failures = []
    for what, mutate in mutants:
        mutant = mutate(script)
        if mutant == script:
            failures.append(f"a mutant changed nothing: {name}, {what}")
        elif check(mutant) is None:
            failures.append(f"a mutant of {name} was accepted: {what}")
    return failures


# --- the scaffold and release.json, made for real ---

FAKE_CYFR = "sha256:" + hashlib.sha256(b"cyfr").hexdigest()
FAKE_LOCUS = "sha256:" + hashlib.sha256(b"cyfr-locus").hexdigest()
FAKE_ENTERPRISE = "sha256:" + hashlib.sha256(b"cyfr-enterprise").hexdigest()
C_LOCALE = "export LC_ALL=C"
# SEMVER as the Bash scripts spell it, anchored: the mutants replace it.
BASH_RULE = "'^" + SEMVER.pattern + "$'"
BARE_RULE = r"'^[0-9]+\.[0-9]+\.[0-9]+$'"
# What a scaffold and a manifest are made of, by whom.
PACKED = [
    "LICENSE", "LICENSES", "wit", "Caddyfile", ".env.example", ".env.locus.example", "docker-compose.yml",
    "apps/locus/keeper/seccomp/container.json", "apps/locus/keeper/seccomp/keeper.json", "scripts/release",
]


def release_tree(changed=None):
    """A copy of all that a scaffold and a manifest are made of, with each
    file of changed ({path: text}) in the place of the tree's."""
    tree = folder("tree")
    for path in PACKED:
        target = os.path.join(tree, path)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        (shutil.copytree if os.path.isdir(os.path.join(ROOT, path)) else shutil.copy2)(os.path.join(ROOT, path), target)
    for path, text in (changed or {}).items():
        write(os.path.join(tree, path), text, 0o755 if path.endswith(".sh") else 0o644)
    os.makedirs(os.path.join(tree, "apps", "codex"))
    return tree


def run_scaffold(root, args):
    result = subprocess.run(
        ["bash", os.path.join(root, SCAFFOLD_SH), *args],
        env={**os.environ, "LC_ALL": range_locale(), "TMPDIR": scratch()},
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        timeout=300,
    )
    return result.returncode, result.stdout.decode(errors="replace")


def tar_names(tarball):
    with tarfile.open(tarball, "r:gz") as tar:
        return tar.getnames()


# An image line of CYFR's own that a release names by its digest: the
# variable of .env's that names it where the stack is no release's.
OWN_IMAGE = re.compile(r"^(\s*image: )\$\{(CYFR\w*)_IMAGE:")


def compare_pinned(plain_text, staged_text, version, cyfr, locus):
    """The release's stack is the one packed of no release with each of
    CYFR's own image lines naming VERSION@its digest, and every image line
    pinned."""
    plain_lines, staged_lines = plain_text.split("\n"), staged_text.split("\n")
    if len(plain_lines) != len(staged_lines):
        return f"the scaffold's stack has {len(staged_lines)} lines, and without a release {len(plain_lines)}"
    count = {CYFR_REPO: 0, LOCUS_REPO: 0}
    for number, (old, new) in enumerate(zip(plain_lines, staged_lines), 1):
        own = OWN_IMAGE.match(old)
        want = old
        if own:
            repo, digest = (LOCUS_REPO, locus) if own.group(2) == "CYFR_LOCUS" else (CYFR_REPO, cyfr)
            want = f"{own.group(1)}{repo}:{version}@{digest}"
            count[repo] += 1
        if new != want:
            return f"the scaffold's stack line {number} is {new!r}, not {want!r}"
        if re.match(r"^\s*image:", new) and not re.search(r"@sha256:[0-9a-f]{64}$", new):
            return f"the scaffold's stack line {number} names no digest: {new.strip()!r}"
    if 0 in count.values():
        return f"the scaffold's stack pins {count}, not at least one cyfr and one cyfr-locus image"
    return None


def refused_scaffold_args(o, version):
    a, b = FAKE_CYFR, FAKE_LOCUS
    return [
        ("no output", []),
        ("an empty output alone", [""]),
        ("a version without digests", [o, version]),
        ("one digest", [o, version, a]),
        ("five arguments", [o, version, a, b, b]),
        ("a v-prefixed version", [o, "v" + version, a, b]),
        ("a version with build metadata", [o, version + "+build.5", a, b]),
        ("an upper-case digest", [o, version, "sha256:" + a[7:].upper(), b]),
        ("a short digest", [o, version, a, b[:-1]]),
        ("a sha512 digest", [o, version, a, "sha512:" + "0" * 128]),
        ("a tag for a digest", [o, version, "latest", b]),
        ("an empty output", ["", version, a, b]),
    ]


def planted_composes(text):
    """Stacks the pinned scaffold must refuse."""
    caddy = re.search(r"^(\s*image:\s*caddy:[^@\s]*)@sha256:[0-9a-f]{64}\s*$", text, re.MULTILINE)
    tailscale = re.search(r"^(\s*image:\s*tailscale/tailscale:[^@\s]*)@sha256:[0-9a-f]{64}\s*$", text, re.MULTILINE)
    own = {bool(m.group(2) == "CYFR_LOCUS"): m for m in (OWN_IMAGE.match(line) for line in text.split("\n")) if m}
    extra = "\n  extra:\n    image: %s\n"

    def without(m):
        return re.sub(re.escape(m.group(0)) + r".*", m.group(1) + "scratch@sha256:" + "0" * 64, text) if m else text

    return [
        ("an unpinned caddy", text.replace(caddy.group(0), caddy.group(1) + "\n") if caddy else text),
        ("an unpinned tailscale", text.replace(tailscale.group(0), tailscale.group(1) + "\n") if tailscale else text),
        ("another unpinned image", text + extra % "postgres:18"),
        ("another image of CYFR's by a tag", text + extra % (LOCUS_REPO + "-extra:latest")),
        ("no image of the home's", without(own.get(False))),
        ("no image of Locus's", without(own.get(True))),
        ("a path of the checkout left in it", text + "    volumes:\n      - ./apps/locus:/locus\n"),
    ]


def scaffold_failure(script, version):
    """scaffold.sh, on a copy of the tree: the first thing that does not go
    as it has to, or None. A scaffold of no release and one pinned at the
    version have the same files, and stacks that differ by CYFR's own image
    lines alone; the tree's stack stays as it was; each of the vectors'
    accepted versions is pinned as the first, and each refused one and each
    refused form of the arguments is a usage error, 64, with nothing
    written; and a stack it cannot pin whole is refused."""
    if not matches_in_c_locale(script.splitlines()):
        return f"scaffold.sh matches the version before {C_LOCALE!r}"
    tree = release_tree({SCAFFOLD_SH: script})
    before = read_text(tree, "docker-compose.yml")
    out = folder("scaffold")
    plain_out, pinned = os.path.join(out, "plain.tar.gz"), os.path.join(out, "pinned.tar.gz")
    for args in ([plain_out], [pinned, version, FAKE_CYFR, FAKE_LOCUS]):
        status, output = run_scaffold(tree, args)
        if status != 0:
            return f"scaffold.sh with {len(args)} arguments exits {status}: {output.strip()[-300:]}"
    if read_text(tree, "docker-compose.yml") != before:
        return "scaffold.sh changed the tree's docker-compose.yml"
    if tar_names(plain_out) != tar_names(pinned):
        return "the pinned scaffold's entries are not the plain scaffold's, in the same order"
    stack = tar_member(plain_out, "docker-compose.yml")
    if stack is None:
        return "the scaffold holds no one docker-compose.yml at its root"
    stack = stack.decode()

    def pins(at):
        packed = os.path.join(folder("pins"), "scaffold.tar.gz")
        status, output = run_scaffold(tree, [packed, at, FAKE_CYFR, FAKE_LOCUS])
        if status != 0 or not os.path.isfile(packed):
            return f"scaffold.sh exits {status} on the release version {at!r}: {output.strip()[-300:]}"
        staged = tar_member(packed, "docker-compose.yml")
        if staged is None:
            return f"the scaffold pinned at {at!r} holds no one docker-compose.yml at its root"
        reason = compare_pinned(stack, staged.decode(), at, FAKE_CYFR, FAKE_LOCUS)
        return f"the scaffold pinned at {at!r}: {reason}" if reason else None

    def refuses(case):
        what, args = case
        packed = os.path.join(folder("refuses"), "scaffold.tar.gz")
        status, _ = run_scaffold(tree, [packed if arg is OUTPUT else arg for arg in args])
        if status != 64 or os.path.exists(packed):
            return f"scaffold.sh exits {status} on {what}, not 64 with nothing written"
        return None

    def refuses_stack(case):
        what, compose = case
        if compose == before:
            return f"a planted stack changed nothing: {what}"
        its = release_tree({SCAFFOLD_SH: script, "docker-compose.yml": compose})
        packed = os.path.join(its, "out.tar.gz")
        status, _ = run_scaffold(its, [packed, version, FAKE_CYFR, FAKE_LOCUS])
        return f"scaffold.sh pinned a stack with {what}" if status == 0 or os.path.exists(packed) else None

    accepted, refused = version_vectors()
    forms = refused_scaffold_args(OUTPUT, version)
    forms += [(f"{one!r}, no release version", [OUTPUT, one, FAKE_CYFR, FAKE_LOCUS]) for one in refused]
    found = together(pins, [version, *accepted]) + together(refuses, forms) + together(refuses_stack, planted_composes(before))
    return next((reason for reason in found if reason), None)


# The place of an output in refused_scaffold_args.
OUTPUT = "the output"
SCAFFOLD_RULE = "release=" + BASH_RULE
SCAFFOLD_MUTANTS = [
    ("the rule without pre-releases", lambda t: t.replace(SCAFFOLD_RULE, "release=" + BARE_RULE, 1)),
    ("the rule unanchored at its end", lambda t: t.replace(SCAFFOLD_RULE, SCAFFOLD_RULE.replace("?$'", "?'"), 1)),
    ("no LC_ALL=C", lambda t: t.replace("\n" + C_LOCALE + "\n", "\n", 1)),
    ("the version unchecked", lambda t: t.replace("[[ $version =~ $release && ", "[[ ", 1)),
    ("an image left unpinned let through", lambda t: t.replace("    if loose:\n", "    if False:\n", 1)),
    ("a stack without one of CYFR's images let through", lambda t: t.replace("    if found != times:\n", "    if False:\n", 1)),
    ("the checkout's paths let through", lambda t: t.replace("\nif left:\n", "\nif False:\n", 1)),
]


# A `docker` that answers `cyfrd admin schema` for an image named by the
# very reference SCHEMAS has, a line an image ("REFERENCE VERSION
# FINGERPRINT"), and knows no other.
SCHEMA_DOCKER = r"""#!/usr/bin/env bash
[ "$1 $2 $3 $4 $5 $6 ${*: -2}" = "run --rm --network none --entrypoint /usr/local/bin/cyfrd admin schema" ] || { echo "stand-in: $*" >&2; exit 2; }
image=$7
while read -r name version fingerprint; do
  [ "$name" = "$image" ] || continue
  printf 'CYFR_SCHEMA=%s\nCYFR_RELEASE=%s\n' "$fingerprint" "$version"
  exit 0
done <<<"$SCHEMAS"
echo "stand-in: no image $image" >&2
exit 125
"""
SCHEMA = "5e" * 32


def manifest_steps_failure(changed, version):
    """The release's steps that pack the scaffold and write release.json
    (JOBS), run one after the other as the runner runs them, on a copy of the
    tree with changed in it: the first thing that does not go as it has to,
    or None. What they write is a manifest the release would sign, of the
    merged digests and of the schema both images answer by those digests; and
    where the hosting machine's image answers another schema, is of another
    version or is not there, and where the home's says nothing, no
    release.json is left to sign."""
    tools = write(os.path.join(folder("docker"), "docker"), SCHEMA_DOCKER, 0o755)
    path = os.path.dirname(tools) + ":" + os.environ.get("PATH", "/usr/bin:/bin")
    home, hosting = f"{CYFR_REPO}@{FAKE_CYFR}", f"ghcr.io/cyfrworks/{ENTERPRISE}@{FAKE_ENTERPRISE}"

    def runs(case):
        what, images, passes = case
        tree, temp = release_tree(changed), folder("runner")
        for image, digest in (("cyfr", FAKE_CYFR), (ENTERPRISE, FAKE_ENTERPRISE), ("cyfr-locus", FAKE_LOCUS)):
            write(os.path.join(temp, "merged", image, "digest"), digest + "\n")
        env = {**WORKFLOW["env"], "RUNNER_TEMP": temp, "GITHUB_REF_NAME": version, "SCHEMAS": "\n".join(" ".join(i) for i in images)}
        for script in (SCAFFOLD_RUN, MANIFEST_RUN):
            status, output = run_step(script, tree, env, path)
            if status != 0:
                break
        made = os.path.join(temp, "release", "release.json")
        if not passes:
            wrote = os.path.exists(made) and os.path.getsize(made)
            return f"the manifest's step ends with {status} and wrote {wrote} bytes with {what}" if status == 0 or wrote else None
        if status != 0:
            return f"the manifest's steps exit {status} with {what}: {output.strip()[-300:]}"
        with open(made, "rb") as f:
            data = f.read()
        reason = check_manifest(data, version, os.path.join(tree, "apps", "codex", SCAFFOLD_GLOB), read_text(tree, "docker-compose.yml"))
        if reason:
            return f"release.json, with {what}: {reason}"
        said = json.loads(data)
        want = {"cyfr": FAKE_CYFR, "cyfr_enterprise": FAKE_ENTERPRISE, "cyfr_locus": FAKE_LOCUS}
        if {key: said["images"][key] for key in want} != want or said["schema_fingerprint"] != SCHEMA:
            return f"release.json names {said}, not {want} with the schema {SCHEMA}"
        return None

    cases = [
        ("both images of the release", [(home, version, SCHEMA), (hosting, version, SCHEMA)], True),
        ("a hosting image of another schema", [(home, version, SCHEMA), (hosting, version, "a0" * 32)], False),
        ("a hosting image of another version", [(home, version, SCHEMA), (hosting, other_version(version), SCHEMA)], False),
        ("no hosting image by its digest", [(home, version, SCHEMA)], False),
        ("a home's image that says no schema", [(home, version, ""), (hosting, version, "")], False),
        ("no home's image by its digest", [(hosting, version, SCHEMA)], False),
    ]
    return next((reason for reason in together(runs, cases) if reason), None)


SCHEMA_MUTANTS = [
    ("the images' schemas not compared", lambda t: t.replace('[ "${schema:=$its}" = "$its" ] ||', 'schema=${schema:-$its}; true ||', 1)),
    ("the images' version not read", lambda t: t.replace("""= "$version" ] || {""", """!= "" ] || {""", 1)),
    ("the last image asked alone", lambda t: t.replace('for image in "$@"; do', 'for image in "${@: -1}"; do', 1)),
]
MANIFEST_MUTANTS = [
    ("the hosting image and Locus's swapped",
     lambda t: t.replace('"cyfr_enterprise": enterprise, "cyfr_locus": locus', '"cyfr_enterprise": locus, "cyfr_locus": enterprise', 1)),
    ("Caddy's digest given for Tailscale's", lambda t: t.replace('pinned("tailscale")', 'pinned("caddy")', 1)),
    ("the scaffold's digest of its stack alone",
     lambda t: t.replace('hashlib.sha256(open(scaffold, "rb").read())', "hashlib.sha256(stack.encode())", 1)),
    ("the schema left out", lambda t: t.replace(', "schema_fingerprint": schema}', "}", 1)),
]


# --- scripts/release.sh: the release helper, in disposable repositories ---

RELEASE_SH = os.path.join("scripts", "release.sh")
HELPER_BASE = "0.0.0"
# The written note each run of the helper is given (--notes): a heading
# whose # git's default cleanup would strip, so the tag must keep it as
# written.
HELPER_NOTE = "# Start on an empty database\n\nThe schema changed: run cyfr uninstall, then install this release.\n"
# The workspaces of a planted repository, as the real one has them: the
# root's, whose crates take its version, and three beside it, each with a
# crate of its own that is at another version and always stays there. Each
# crate with the ones it is built with.
HELPER_OURS = {"cyfrd": ["prima", "teller"], "prima": [], "teller": ["prima"]}
HELPER_BESIDE = {
    "apps/prism": ("prism", ["prima"]),
    "crates/prima/fuzz": ("prima-fuzz", ["prima"]),
    "crates/teller/fuzz": ("teller-fuzz", ["prima", "teller"]),
}
HELPER_LOCKS = ["Cargo.lock"] + [f"{at}/Cargo.lock" for at in HELPER_BESIDE]
HELPER_FILES = ["Cargo.toml", *HELPER_LOCKS]
# A crate of the registry's, which happens to be at the workspace's own
# version: a bump leaves it.
HELPER_ELSEWHERE = (
    '[[package]]\nname = "elsewhere"\nversion = "%s"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n'
    'checksum = "%s"\n' % (HELPER_BASE, "0" * 64)
)


def helper_locked(crates):
    """A lockfile of crates, each (name, version, what it is built with)."""
    text = "# This file is automatically @generated by Cargo.\n# It is not intended for manual editing.\nversion = 4\n"
    for name, version, built_with in sorted(crates):
        text += f'\n[[package]]\nname = "{name}"\nversion = "{version}"\n'
        text += "dependencies = [\n" + "".join(f' "{one}",\n' for one in built_with) + "]\n" if built_with else ""
    return text


def helper_version_files(version):
    """The files that declare version in a planted repository, by path."""
    ours = [(name, version, built_with) for name, built_with in HELPER_OURS.items()]
    files = {
        "Cargo.toml": '[workspace]\nresolver = "2"\nmembers = [%s]\nexclude = ["apps", "crates/prima/fuzz", "crates/teller/fuzz"]\n\n'
        '[workspace.package]\nversion = "%s"\nedition = "2021"\nrust-version = "1.80"\n'
        % (", ".join(f'"crates/{name}"' for name in HELPER_OURS), version),
        "Cargo.lock": helper_locked(ours) + "\n" + HELPER_ELSEWHERE,
    }
    for at, (name, built_with) in HELPER_BESIDE.items():
        beside = [one for one in ours if one[0] in built_with]
        files[f"{at}/Cargo.lock"] = helper_locked([(name, "0.0.0-own", built_with), *beside]) + "\n" + HELPER_ELSEWHERE
    return files


def helper_crates():
    """The crates themselves, which Cargo reads: a manifest and a library each."""
    files = {}
    for name, built_with in HELPER_OURS.items():
        needs = "".join(f'{one} = {{ path = "../{one}" }}\n' for one in built_with)
        files[f"crates/{name}/Cargo.toml"] = f'[package]\nname = "{name}"\nversion.workspace = true\nedition.workspace = true\n\n[dependencies]\n{needs}'
        files[f"crates/{name}/src/lib.rs"] = ""
    for at, (name, built_with) in HELPER_BESIDE.items():
        needs = "".join(f'{one} = {{ path = "{"../" * len(at.split("/"))}crates/{one}" }}\n' for one in built_with)
        files[f"{at}/Cargo.toml"] = f'[workspace]\n\n[package]\nname = "{name}"\nversion = "0.0.0-own"\nedition = "2021"\n\n[dependencies]\n{needs}'
        files[f"{at}/src/lib.rs"] = ""
    return files


def plant(repo, files):
    for path, text in files.items():
        write(os.path.join(repo, path), text)


# A bin directory of stand-ins: a gh that answers each `gh api PATH ... -q
# FILTER` from the JSON the case names for the endpoint (GH_CHECK_RUNS,
# GH_WORKFLOW_RUNS), through jq with the helper's own filter, or fails where
# the JSON is not given; and a cargo that has two commands. `cargo deny`
# answers what ADVISORIES says of the workspace it is asked of, 0 where it
# says nothing, and as it is asked of apps/prism's runs MEANWHILE, what
# happens beside the release while the advisories are read. `cargo update
# --workspace` writes in the lockfile of the manifest it is given the
# version of each crate of the root's workspace, or has the real cargo do
# it (REAL_CARGO).
HELPER_GH = r"""#!/usr/bin/env bash
filter= path=$2
while [ "$#" -gt 0 ]; do [ "$1" != -q ] || filter=$2; shift; done
case "$path" in
  */check-runs*) json=${GH_CHECK_RUNS:-} ;;
  */actions/runs*) json=${GH_WORKFLOW_RUNS:-} ;;
  *) json= ;;
esac
[ -n "$json" ] || { echo "stand-in: no answer for $path" >&2; exit 1; }
printf '%s' "$json" | jq -r "$filter"
"""
HELPER_CARGO = r"""#!/usr/bin/env -S python3 -I
import json, os, re, subprocess, sys

asked = sys.argv[1:]
if asked == ["deny", "--locked", "check", "advisories"]:
    sys.exit(json.loads(os.environ.get("ADVISORIES", "{}")).get("Cargo.toml", 0))
if asked == ["deny", "--manifest-path", "apps/prism/Cargo.toml", "--locked", "check", "advisories"]:
    subprocess.run(["bash", "-euc", os.environ.get("MEANWHILE", "")], check=True)
    sys.exit(json.loads(os.environ.get("ADVISORIES", "{}")).get("apps/prism/Cargo.toml", 0))
if asked[:4] != ["update", "--quiet", "--workspace", "--manifest-path"] or len(asked) != 5:
    sys.exit(f"stand-in: cargo {asked}")
if os.environ.get("REAL_CARGO"):
    os.execv(os.environ["REAL_CARGO"], ["cargo", *asked])
version = re.search(r'(?m)^version = "(.*)"$', open("Cargo.toml").read())[1]
crate = r'\[\[package\]\]\nname = "([^"]+)"\nversion = "([^"]+)"\n(?!source)'
ours = {name for name, _ in re.findall(crate, open("Cargo.lock").read())}
at = os.path.join(os.path.dirname(asked[4]), "Cargo.lock")
lock = open(at).read()
with open(at, "w") as file:
    file.write(re.sub(crate, lambda it: it[0].replace(f'"{it[2]}"', f'"{version}"') if it[1] in ours else it[0], lock))
"""
# HEAD green on GitHub, as gh reads it: its check runs completed, and
# full.yml's latest run on it completed green.
HELPER_GREEN_RUNS = json.dumps({"check_runs": [{"status": "completed", "conclusion": "success", "name": "codex"}]})
HELPER_GREEN_FULL = json.dumps({"workflow_runs": [
    {"path": ".github/workflows/full.yml", "status": "completed", "conclusion": "success", "created_at": "2026-11-04T00:00:00Z"}
]})
# What moves while the advisories are read, the step between the proof and
# the tag: HEAD, by a commit of another agent's in the checkout; origin's
# main, by another merge, HEAD left where it was; and HEAD by another
# agent's bump to the very version asked for.
MOVES_HEAD = "echo moved > moved.txt; git add moved.txt; git commit -qm 'another agent'"
MOVES_MAIN = """merged=$(git commit-tree "HEAD^{tree}" -p HEAD -m 'another merge'); git push -q origin "$merged:refs/heads/main\""""
BUMPS_HEAD = "sed -i 's/version = \"0.0.1\"/version = \"0.1.0\"/' %s; git commit -qam 'another agent'" % " ".join(HELPER_FILES)

_HELPER_BIN = []


def helper_bin():
    if not _HELPER_BIN:
        path = folder("helper-bin")
        for name, text in (("gh", HELPER_GH), ("cargo", HELPER_CARGO)):
            write(os.path.join(path, name), text, 0o755)
        _HELPER_BIN.append(path)
    return _HELPER_BIN[0]


def helper_env(repo, bin_dir=None):
    """What the helper runs under: no configuration of the host's git, an
    identity of its own, the range locale, and the stand-in gh and cargo
    (helper_bin) ahead on PATH, gh answering HEAD green on GitHub with its
    run of full.yml (HELPER_GREEN_RUNS, HELPER_GREEN_FULL) unless the
    caller's environment says otherwise; bin_dir, when given, ahead of
    them."""
    path = helper_bin() + ":" + os.environ.get("PATH", "/usr/bin:/bin")
    return {
        "PATH": f"{bin_dir}:{path}" if bin_dir else path,
        "HOME": repo,
        "TMPDIR": scratch(),
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "graph",
        "GIT_AUTHOR_EMAIL": "graph@example.invalid",
        "GIT_COMMITTER_NAME": "graph",
        "GIT_COMMITTER_EMAIL": "graph@example.invalid",
        "LC_ALL": range_locale(),
        "GH_CHECK_RUNS": HELPER_GREEN_RUNS,
        "GH_WORKFLOW_RUNS": HELPER_GREEN_FULL,
    }


def helper_git(repo, *args):
    return subprocess.run(
        ["git", *args], cwd=repo, env=helper_env(repo), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60
    ).stdout.decode(errors="replace").strip()


def helper_repo(script, declared, more=None):
    """A repository of its own holding script as scripts/release.sh, the
    files that declare declared, and more ({path: text}), committed, with an
    origin of its own (helper_origin) whose main is that commit."""
    repo = folder("helper")
    write(os.path.join(repo, RELEASE_SH), script)
    plant(repo, {**helper_version_files(declared), **(more or {})})
    helper_git(repo, "init", "-q")
    helper_git(repo, "add", ".")
    helper_git(repo, "commit", "-qm", "baseline")
    helper_git(repo, "init", "-q", "--bare", helper_origin(repo))
    helper_git(repo, "remote", "add", "origin", helper_origin(repo))
    helper_git(repo, "push", "-q", "origin", "HEAD:refs/heads/main")
    return repo


def helper_origin(repo):
    """The bare repository beside repo that is its origin."""
    return repo + "-origin.git"


def run_helper(repo, version, answer=None, args=(), bin_dir=None, extra_env=None, notes=HELPER_NOTE):
    """scripts/release.sh VERSION ARGS... --notes FILE in repo, FILE outside
    it holding notes (no --notes when notes is None), its standard input a
    terminal holding answer when one is given (the dirty-tree prompt asks
    only on a terminal), else nothing, under helper_env(repo, bin_dir)
    and extra_env. Returns (status, output)."""
    if notes is not None:
        args = [*args, "--notes", write(os.path.join(folder("notes"), "notes.md"), notes)]
    master = slave = None
    stdin = subprocess.DEVNULL
    if answer is not None:
        master, slave = os.openpty()
        os.write(master, answer.encode())
        stdin = slave
    try:
        result = subprocess.run(
            ["bash", "--noprofile", "--norc", os.path.join(repo, "scripts", "release.sh"), version, *args],
            cwd=repo,
            env={**helper_env(repo, bin_dir), **(extra_env or {})},
            stdin=stdin,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=60,
        )
    finally:
        for fd in (master, slave):
            if fd is not None:
                os.close(fd)
    return result.returncode, result.stdout.decode(errors="replace")


def helper_state(repo):
    """The repository's commits, tags and changes, which a refusal leaves as they were."""
    return (
        helper_git(repo, "rev-list", "--count", "HEAD"),
        helper_git(repo, "tag", "-l"),
        helper_git(repo, "status", "--porcelain"),
    )


def declares_at(repo, ref, version):
    """Whether the version files at ref are exactly the ones that declare
    version, the registry's crate and the crates beside the workspace left
    as they were."""
    return all(helper_git(repo, "show", f"{ref}:{path}") == text.strip() for path, text in helper_version_files(version).items())


def tag_note_failure(repo, version):
    """Why the tag version in repo is not annotated with the subject
    `Release <version>` and HELPER_NOTE beneath it as written, or None."""
    ref = f"refs/tags/{version}"
    kind = helper_git(repo, "for-each-ref", "--format=%(objecttype)", ref)
    subject = helper_git(repo, "for-each-ref", "--format=%(contents:subject)", ref)
    body = helper_git(repo, "for-each-ref", "--format=%(contents:body)", ref)
    if kind != "tag" or subject != f"Release {version}" or body != HELPER_NOTE.strip():
        return f"release.sh's tag {version} is a {kind!r} with subject {subject!r} and note {body!r}, not its written note"
    return None


def helper_failure(script):
    """release.sh, run in disposable repositories: each accepted version is
    bumped, committed and tagged; each refused one is refused with nothing
    changed; a HEAD that declares the version already is tagged without a
    commit, with another file left uncommitted too; a version edited into
    the version files and not committed is refused, nothing tagged; a bump
    made over another change already staged commits the version files alone
    and leaves that change staged; then the proof on GitHub, the advisories,
    the tag held to the proved commit and the pushes (helper_proof_failure,
    helper_advisories_failure, helper_bump_failure, helper_push_failure). The
    first failure, or None."""
    lines = script.splitlines()
    if not any("=~ $RELEASE" in line and "LC_ALL=C" in line for line in lines):
        return "release.sh does not match the version under LC_ALL=C"
    accepted, refused = version_vectors()

    def bumps(version):
        repo = helper_repo(script, "0.0.1" if version == HELPER_BASE else HELPER_BASE)
        status, output = run_helper(repo, version)
        if status != 0:
            return f"release.sh exits {status} on the release version {version!r}: {output.strip()[-300:]}"
        if helper_git(repo, "tag", "-l") != version or not declares_at(repo, version, version):
            return f"release.sh on {version!r} tagged {helper_git(repo, 'tag', '-l')!r}, not a commit declaring it"
        if helper_git(repo, "rev-list", "--count", "HEAD") != "2":
            return f"release.sh on {version!r} made no bump commit"
        return tag_note_failure(repo, version)

    reason = next((r for r in together(bumps, accepted) if r), None)
    if reason:
        return reason
    repo = helper_repo(script, HELPER_BASE)
    before = helper_state(repo)
    for version, (status, _) in zip(refused, together(lambda version: run_helper(repo, version), refused)):
        if status == 0:
            return f"release.sh exits 0 on {version!r}, no release version"
    if helper_state(repo) != before:
        return "release.sh changed the repository for what is no release version"
    # A release without its written note is refused before anything is made.
    for what, notes, args in (
        ("no --notes", None, ()),
        ("an empty notes file", "", ()),
        ("a notes file of blank lines", " \n\t\n", ()),
        ("a notes file that is not there", None, ("--notes", os.path.join(scratch(), "no-such-notes.md"))),
        ("a note one byte over 64 KiB", "x" * 65537, ()),
    ):
        status, output = run_helper(repo, "0.1.0", args=args, notes=notes)
        if status == 0 or helper_state(repo) != before:
            return f"release.sh with {what} exits {status} or changed the repository: {output.strip()[-300:]}"
    for answer, dirty in ((None, False), ("y\n", True)):
        repo = helper_repo(script, "0.6.0-alpha.1")
        head = helper_git(repo, "rev-parse", "HEAD")
        if dirty:
            write(os.path.join(repo, "notes.txt"), "not committed\n")
        status, output = run_helper(repo, "0.6.0-alpha.1", answer)
        tagged = helper_git(repo, "rev-list", "-n", "1", "0.6.0-alpha.1")
        if status != 0 or tagged != head or helper_git(repo, "rev-list", "--count", "HEAD") != "1":
            return (
                f"release.sh on a HEAD declaring 0.6.0-alpha.1 (another file uncommitted: {dirty}) exits {status}, "
                f"tagging {tagged!r} rather than HEAD without a commit: {output.strip()[-300:]}"
            )
        reason = tag_note_failure(repo, "0.6.0-alpha.1")
        if reason:
            return reason
    # A bump over a staged unrelated change, let through at the prompt (the
    # terminal then answers the commit message's prompt too): the tagged
    # commit is the version lines alone, and the change stays staged.
    repo = helper_repo(script, HELPER_BASE)
    write(os.path.join(repo, "unrelated.txt"), "staged, not the release's\n")
    helper_git(repo, "add", "unrelated.txt")
    status, output = run_helper(repo, "0.1.0", "y\n0.1.0\n")
    changed = sorted(helper_git(repo, "diff-tree", "--no-commit-id", "--name-only", "-r", "HEAD").splitlines())
    if status != 0 or helper_git(repo, "tag", "-l") != "0.1.0" or changed != sorted(HELPER_FILES):
        return (
            f"release.sh bumped 0.1.0 over a staged unrelated file with exit {status}, tags "
            f"{helper_git(repo, 'tag', '-l')!r} and a commit changing {changed!r}, not the version files alone: "
            f"{output.strip()[-300:]}"
        )
    if helper_git(repo, "status", "--porcelain") != "A  unrelated.txt":
        return f"release.sh did not leave the unrelated staged file staged: {helper_git(repo, 'status', '--porcelain')!r}"
    for edited in (HELPER_FILES, HELPER_FILES[-1:]):
        repo = helper_repo(script, "0.6.0-alpha.1")
        plant(repo, {path: helper_version_files("0.6.0-alpha.2")[path] for path in edited})
        status, output = run_helper(repo, "0.6.0-alpha.2", "y\n0.6.0-alpha.2\n")
        if status == 0 or helper_git(repo, "tag", "-l") or helper_git(repo, "rev-list", "--count", "HEAD") != "1":
            return (
                f"release.sh tagged 0.6.0-alpha.2 over version files edited and not committed (exit {status}, "
                f"tags {helper_git(repo, 'tag', '-l')!r}): {output.strip()[-300:]}"
            )
        if "differ from HEAD" not in output:
            return f"release.sh refuses uncommitted version edits without saying why: {output.strip()[-300:]}"
    return next((reason for reason in together(lambda check: check(script), [
        helper_proof_failure, helper_advisories_failure, helper_bump_failure, helper_push_failure]) if reason), None)


def helper_proof_failure(script):
    """The proof on GitHub: green check runs pass only with full.yml's
    latest run on HEAD completed green; with none, a failed latest run over
    a green older one, or one still running, nothing is tagged."""
    def runs(*states):
        return json.dumps({"workflow_runs": [
            {"path": ".github/workflows/full.yml", "status": status, "conclusion": conclusion,
             "created_at": f"2026-11-04T0{i}:00:00Z"} for i, (status, conclusion) in enumerate(states)
        ] + [{"path": ".github/workflows/fast-product.yml", "status": "completed", "conclusion": "success",
              "created_at": "2026-11-04T09:00:00Z"}]})

    cases = [
        ("an older failed run of full.yml and a green latest one", runs(("completed", "failure"), ("completed", "success")), True),
        ("no run of full.yml", runs(), False),
        ("a green run of full.yml and a failed latest one", runs(("completed", "success"), ("completed", "failure")), False),
        ("a run of full.yml in progress", runs(("in_progress", None)), False),
    ]
    for name, workflow_runs, accepted in cases:
        repo = helper_repo(script, "0.6.0-alpha.1")
        head = helper_git(repo, "rev-parse", "HEAD")
        status, output = run_helper(repo, "0.6.0-alpha.1", extra_env={"GH_WORKFLOW_RUNS": workflow_runs})
        tagged = helper_git(repo, "rev-list", "-n", "1", "0.6.0-alpha.1") if helper_git(repo, "tag", "-l") else ""
        if accepted and (status != 0 or tagged != head):
            return f"release.sh refused green check runs with {name} (exit {status}): {output.strip()[-300:]}"
        if not accepted and (status == 0 or tagged):
            return f"release.sh tagged green check runs with {name} (exit {status}): {output.strip()[-300:]}"
    return None


def helper_advisories_failure(script):
    """An advisory against a crate of the workspace's, or of the native
    client's, is refused with nothing made."""
    for manifest in ("Cargo.toml", "apps/prism/Cargo.toml"):
        repo = helper_repo(script, HELPER_BASE)
        before = helper_state(repo)
        status, output = run_helper(repo, "0.1.0", extra_env={"ADVISORIES": json.dumps({manifest: 1})})
        if status == 0 or helper_state(repo) != before or "the advisories could not be read, or name a crate" not in output:
            return f"release.sh went on over an advisory of {manifest}'s (exit {status}): {output.strip()[-300:]}"
    return None


def helper_bump_failure(script):
    """The tag names the proved commit: a HEAD moved after the proof, while
    the advisories are read, is refused, nothing tagged and no bump
    committed, whether the proved commit declares the version already, needs
    the bump, or the move is another agent's bump to that version; a bump
    commit that is not the proved commit plus version lines declaring the
    version (a hook adding another line, another file or another version, or
    changing a file's mode, or another commit landing under it) is not
    tagged; a bump of the files still behind, the workspace itself already
    at the version, is tagged."""
    for declared, version, meanwhile in (
        ("0.6.0-alpha.1", "0.6.0-alpha.1", MOVES_HEAD),
        (HELPER_BASE, "0.1.0", MOVES_HEAD),
        ("0.0.1", "0.1.0", BUMPS_HEAD),
    ):
        repo = helper_repo(script, declared)
        status, output = run_helper(repo, version, extra_env={"MEANWHILE": meanwhile})
        tags = helper_git(repo, "tag", "-l")
        moved = helper_git(repo, "log", "-1", "--format=%s")
        if status == 0 or tags or moved != "another agent" or "HEAD moved from the proved" not in output:
            return (
                f"release.sh asked for {version} on a commit declaring {declared} went on after HEAD moved during the proof "
                f"(exit {status}, tags {tags!r}, last commit {moved!r}): {output.strip()[-300:]}"
            )
    # A hook that changes the bump as it is committed.
    for name, change in (
        ("a line other than the version", "echo '# not a version line' >> apps/prism/Cargo.lock; git add apps/prism/Cargo.lock"),
        ("another version", "sed -i 's/version = \"0.1.0\"/version = \"9.9.9\"/' crates/teller/fuzz/Cargo.lock; git add crates/teller/fuzz/Cargo.lock"),
        ("a mode change", "chmod +x Cargo.toml; git add Cargo.toml"),
        ("another file", "echo 'version = \"0.1.0\"' > beside.toml; git add beside.toml"),
        ("another file's version", "echo 'version = \"0.1.0\"' > other.toml; git add other.toml"),
    ):
        repo = helper_repo(script, HELPER_BASE, {"other.toml": f'version = "{HELPER_BASE}"\n'})
        write(os.path.join(repo, ".git", "hooks", "pre-commit"), f"#!/bin/sh\n{change}\n", 0o755)
        head = helper_git(repo, "rev-parse", "HEAD")
        status, output = run_helper(repo, "0.1.0")
        if status == 0 or helper_git(repo, "tag", "-l") or helper_git(repo, "rev-parse", "HEAD") != head:
            return f"release.sh tagged a bump commit a hook gave {name} (exit {status}): {output.strip()[-300:]}"
    # A git that lands another commit on HEAD right before the bump's.
    real = shutil.which("git")
    wrap = folder("landing")
    write(os.path.join(wrap, "git"), f"""#!/usr/bin/env bash
if [ "$1" = commit ] && [ "$2" = --only ]; then
  landed=$("{real}" commit-tree "HEAD^{{tree}}" -p HEAD -m landed) && "{real}" update-ref HEAD "$landed" || exit 1
fi
exec "{real}" "$@"
""", 0o755)
    repo = helper_repo(script, HELPER_BASE)
    status, output = run_helper(repo, "0.1.0", bin_dir=wrap)
    if status == 0 or helper_git(repo, "tag", "-l"):
        return f"release.sh tagged a bump commit whose parent is not the proved commit (exit {status}): {output.strip()[-300:]}"
    # What a pull request that bumped the workspace and its own lockfile left.
    repo = helper_repo(script, HELPER_BASE)
    behind = HELPER_LOCKS[1:]
    plant(repo, {path: text for path, text in helper_version_files("0.1.0").items() if path not in behind})
    helper_git(repo, "commit", "-qam", "the workspace first")
    helper_git(repo, "push", "-q", "origin", "HEAD:refs/heads/main")
    head = helper_git(repo, "rev-parse", "HEAD")
    status, output = run_helper(repo, "0.1.0")
    changed = sorted(helper_git(repo, "diff-tree", "--no-commit-id", "--name-only", "-r", "0.1.0").splitlines())
    if status != 0 or not declares_at(repo, "0.1.0", "0.1.0") or changed != sorted(behind) or helper_git(repo, "rev-parse", "0.1.0^{commit}^") != head:
        return f"release.sh did not tag a bump of the files still behind the version (exit {status}, changed {changed!r}): {output.strip()[-300:]}"
    return None


def helper_push_failure(script):
    """--push from a detached HEAD at main's head moves origin's main to
    the bump and pushes the tag, by full refs; on a HEAD that declares the
    version already it pushes the tag and leaves main; an origin that
    refuses the tag takes neither, the push being atomic, and it fails
    without saying Pushed!. A HEAD that is not main's head on origin
    (behind it, ahead of it, or with no origin to read) is refused with
    nothing made, with or without --push, before its proof or the advisories
    are read; a main that moves after the proof, while the advisories are
    read, is refused before the commit."""
    for declared, version in ((HELPER_BASE, "0.1.0"), ("0.6.0-alpha.1", "0.6.0-alpha.1")):
        repo = helper_repo(script, declared)
        head = helper_git(repo, "rev-parse", "HEAD")
        helper_git(repo, "checkout", "-q", "--detach")
        status, output = run_helper(repo, version, args=["--push"])
        tagged = helper_git(repo, "rev-parse", f"{version}^{{commit}}")
        main = helper_git(helper_origin(repo), "rev-parse", "main")
        remote_tag = helper_git(helper_origin(repo), "rev-parse", f"{version}^{{commit}}")
        expected_main = head if declared == version else tagged
        if status != 0 or "Pushed!" not in output or main != expected_main or remote_tag != tagged:
            return (
                f"release.sh --push of {version} from a detached HEAD declaring {declared} exits {status}, origin's main "
                f"{main!r} (expected {expected_main!r}), its tag {remote_tag!r} (expected {tagged!r}): {output.strip()[-300:]}"
            )
    repo = helper_repo(script, HELPER_BASE)
    head = helper_git(repo, "rev-parse", "HEAD")
    write(os.path.join(helper_origin(repo), "hooks", "update"), '#!/bin/sh\ncase "$1" in refs/tags/*) exit 1 ;; esac\n', 0o755)
    status, output = run_helper(repo, "0.1.0", args=["--push"])
    main = helper_git(helper_origin(repo), "rev-parse", "main")
    if status == 0 or "Pushed!" in output or main != head or helper_git(helper_origin(repo), "tag", "-l"):
        return (
            f"release.sh --push to an origin refusing the tag exits {status}, origin's main {main!r} "
            f"(expected {head!r}, untouched), its tags {helper_git(helper_origin(repo), 'tag', '-l')!r}: {output.strip()[-300:]}"
        )

    def behind(repo):
        helper_git(repo, "commit", "-q", "--allow-empty", "-m", "merged after")
        helper_git(repo, "push", "-q", "origin", "HEAD:refs/heads/main")
        helper_git(repo, "checkout", "-q", "--detach", "HEAD~1")

    def ahead(repo):
        helper_git(repo, "commit", "-q", "--allow-empty", "-m", "not on main")

    def no_origin(repo):
        helper_git(repo, "remote", "remove", "origin")

    for name, move, args, said in (
        ("behind main", behind, ["--push"], "is not main's head on origin"),
        ("ahead of main", ahead, [], "is not main's head on origin"),
        ("with no origin", no_origin, ["--push"], "origin's main could not be read"),
    ):
        repo = helper_repo(script, HELPER_BASE)
        move(repo)
        before = helper_state(repo)
        ran = repo + "-advisories-read"
        status, output = run_helper(repo, "0.1.0", args=args, extra_env={"MEANWHILE": f"touch '{ran}'"})
        if status == 0 or helper_state(repo) != before or said not in output or os.path.exists(ran):
            return (
                f"release.sh on a HEAD {name} ({' '.join(args) or 'no flags'}) exits {status}, changed the repository "
                f"{helper_state(repo) != before} or read the advisories {os.path.exists(ran)}: {output.strip()[-300:]}"
            )
    repo = helper_repo(script, HELPER_BASE)
    before = helper_state(repo)
    status, output = run_helper(repo, "0.1.0", extra_env={"MEANWHILE": MOVES_MAIN})
    if status == 0 or helper_state(repo) != before or "Main moved during the proof" not in output:
        return f"release.sh went on after main moved after the proof (exit {status}): {output.strip()[-300:]}"
    return None


def helper_with_cargo(script):
    """The bump with the real cargo writing the lockfiles, of crates it
    reads, where this machine has one: the tagged commit changes the version
    lines alone, and cargo takes every lockfile of it as it is. None where it
    holds or there is no cargo."""
    cargo = shutil.which("cargo")
    if cargo is None:
        return None
    crates = {**helper_crates(), "rust-toolchain.toml": read_text("rust-toolchain.toml")}
    # The locks as cargo writes them, which hold no crate of the registry's.
    without = {path: text.replace("\n" + HELPER_ELSEWHERE, "") for path, text in helper_version_files(HELPER_BASE).items()}
    repo = helper_repo(script, HELPER_BASE, {**crates, **without})
    home = {"HOME": os.environ.get("HOME", repo), "CARGO_NET_OFFLINE": "true"}
    status, output = run_helper(repo, "0.1.0-rc.1", extra_env={**home, "REAL_CARGO": cargo})
    if status != 0:
        return f"release.sh with this machine's cargo exits {status}: {output.strip()[-300:]}"
    changed = helper_git(repo, "diff", "-U0", "HEAD~1", "0.1.0-rc.1").splitlines()
    lines = {line for line in changed if line[:1] in "+-" and line[:3] not in ("+++", "---")}
    if lines != {f'-version = "{HELPER_BASE}"', '+version = "0.1.0-rc.1"'}:
        return f"release.sh with this machine's cargo tagged a commit changing {sorted(lines)}"
    for at in ("", *(f"{one}/" for one in HELPER_BESIDE)):
        held = subprocess.run([cargo, "metadata", "--locked", "--format-version", "1", "--manifest-path", at + "Cargo.toml"],
                              cwd=repo, env={**helper_env(repo), **home}, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=60)
        if held.returncode != 0:
            return f"cargo does not take the bumped {at}Cargo.lock: {held.stderr.decode(errors='replace').strip()[-300:]}"
    return None


RELEASE_RULE = "RELEASE=" + BASH_RULE
RELEASE_SH_MUTANTS = [
    ("the rule without pre-releases", lambda t: t.replace(RELEASE_RULE, "RELEASE=" + BARE_RULE, 1)),
    ("the rule unanchored at its end", lambda t: t.replace(RELEASE_RULE, RELEASE_RULE.replace("?$'", "?'"), 1)),
    ("no LC_ALL=C", lambda t: t.replace('(LC_ALL=C; [[ "$VERSION" =~ $RELEASE ]])', '[[ "$VERSION" =~ $RELEASE ]]', 1)),
    (
        "the version unchecked",
        lambda t: t.replace('(LC_ALL=C; [[ "$VERSION" =~ $RELEASE ]])', '(LC_ALL=C; [[ "$VERSION" =~ $RELEASE ]] || :)', 1),
    ),
    (
        "uncommitted version edits let through",
        lambda t: t.replace('if [ -n "$(git status --porcelain -- "${VERSION_FILES[@]}")" ]; then', "if false; then", 1),
    ),
    ("full.yml's run unread", lambda t: t.replace('if [ "$FULL_RUN" != "completed success" ]; then', "if false; then", 1)),
    ("the workspace's advisories unread", lambda t: t.replace("if ! cargo deny --locked check advisories ||", "if", 1)),
    ("the native client's advisories unread",
     lambda t: t.replace("  ! cargo deny --manifest-path apps/prism/Cargo.toml --locked check advisories; then", "  false; then", 1)),
    ("a lockfile left behind", lambda t: t.replace(" crates/teller/fuzz/Cargo.lock)", ")", 1)),
    ("a bump on a moved HEAD", lambda t: t.replace('if [ "$(git rev-parse HEAD)" != "$HEAD_SHA" ]; then', "if false; then", 1)),
    ("the bump's lines unread", lambda t: t.replace("""  ! grep -vxF "+version = """, """  : || ! grep -vxF "+version = """, 1)),
    ("the bump's versions unread", lambda t: t.replace(' || ! all_declare "$BUMP"; then', "; then", 1)
        .replace("""grep -vxF "+version = \\"$VERSION\\"" <<<""", """grep -vE '^[+]version = "[^"]*"$' <<<""", 1)),
    ("the bump's modes unread", lambda t: t.replace("""  [ -z "$(awk '!(substr($1, 2) == $2 && $5 == "M")' <<< "$raw")" ] || return 1\n""", "", 1)),
    ("the bump's files unread",
     lambda t: t.replace("""  [ -z "$(grep -vxF -f <(printf '%s\\n' "${VERSION_FILES[@]}") <<< "$names")" ] || return 1\n""", "", 1)),
    (
        "the bump's parent unread",
        lambda t: t.replace('if [ "$(git rev-parse "$BUMP^")" != "$HEAD_SHA" ] || ! version_only', "if ! version_only", 1),
    ),
    (
        "the bump held to every version file",
        lambda t: t.replace(
            '[ -n "$names" ] || return 1',
            """[ "$(LC_ALL=C sort <<< "$names")" = "$(printf '%s\\n' "${VERSION_FILES[@]}" | LC_ALL=C sort)" ] || return 1""",
            1,
        ),
    ),
    ("the push not atomic", lambda t: t.replace("git push --atomic origin", "git push origin", 1)),
    ("the push naming HEAD", lambda t: t.replace('"$TAGGED:refs/heads/main"', "HEAD", 1)),
    ("main's head unread before the proof", lambda t: t.replace("main_is_head || exit 1", ":", 1)),
    ("main's head unread after the proof", lambda t: t.replace("if ! main_is_head; then", "if false; then", 1)),
    ("an empty note let through", lambda t: t.replace(""" || ! grep -q '[^[:space:]]' <<<"$NOTE"; then""", "; then", 1)),
    ("the tag without the note", lambda t: t.replace('-F "$TAG_MESSAGE"', '-m "Release $VERSION"')),
    ("the note's size unbounded", lambda t: t.replace('if [ "$(wc -c <"$NOTES")" -gt "$NOTE_LIMIT" ]; then', "if false; then", 1)),
    ("the note's lines cleaned up by git", lambda t: t.replace("git tag -a --cleanup=verbatim", "git tag -a")),
]


# --- scripts/ci/release-note.sh: the tag's written note ---

RELEASE_NOTE_SH = os.path.join("scripts", "ci", "release-note.sh")


# Tags on the note repository's origin: an annotated tag with the note, a
# lightweight tag and an annotated tag whose message is its subject alone,
# each on the run's commit, and an annotated tag with the note moved to the
# commit after it.
NOTE_TAGS = {"1.0.0": "note", "1.0.1": "lightweight", "1.0.2": "subject only", "1.0.3": "moved"}


def note_repo():
    """A repository whose origin holds NOTE_TAGS, holding each of them
    itself as a lightweight tag of the run's commit, as a checkout of a tag
    push may: the script must fetch the tag to read its note. Answers the
    repository and the run's commit."""
    repo = folder("note")
    helper_git(repo, "init", "-q")
    # The commit's message has a body, which a lightweight tag reads as its
    # contents: only the annotation tells it from a note.
    helper_git(repo, "commit", "-q", "--allow-empty", "-m", "release\n\nA commit's body, not a release note.")
    run = helper_git(repo, "rev-parse", "HEAD")
    helper_git(repo, "commit", "-q", "--allow-empty", "-m", "after the release")
    for tag, kind in NOTE_TAGS.items():
        if kind == "moved":
            helper_git(repo, "tag", "-a", "--cleanup=verbatim", tag, "HEAD", "-m", f"Release {tag}\n\n{HELPER_NOTE}")
        elif kind == "note":
            helper_git(repo, "tag", "-a", "--cleanup=verbatim", tag, run, "-m", f"Release {tag}\n\n{HELPER_NOTE}")
        elif kind == "subject only":
            helper_git(repo, "tag", "-a", tag, run, "-m", f"Release {tag}")
        else:
            helper_git(repo, "tag", tag, run)
    helper_git(repo, "init", "-q", "--bare", helper_origin(repo))
    helper_git(repo, "remote", "add", "origin", helper_origin(repo))
    helper_git(repo, "push", "-q", "origin", "HEAD:refs/heads/main", "--tags")
    for tag in NOTE_TAGS:
        helper_git(repo, "tag", "-f", tag, run)
    return repo, run


def release_note_failure(script):
    """release-note.sh against note_repo's tags for the run's commit: the
    annotated tag's note written to OUT as written, and the lightweight,
    subject-only and moved tags refused with an ::error:: line and OUT
    unwritten. The first failure, or None."""
    repo, run = note_repo()
    path = write(os.path.join(folder("release-note"), "release-note.sh"), script)
    for tag, kind in NOTE_TAGS.items():
        out = os.path.join(os.path.dirname(path), f"note-{tag}.md")
        result = subprocess.run(
            ["bash", "--noprofile", "--norc", path, tag, run, out],
            cwd=repo, env=helper_env(repo), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60,
        )
        output = result.stdout.decode(errors="replace")
        if kind == "note":
            written = read_text(out) if os.path.exists(out) else None
            if result.returncode != 0 or written != HELPER_NOTE:
                return f"release-note.sh on an annotated tag with a note exits {result.returncode}, writing {written!r}: {output.strip()[-300:]}"
        elif result.returncode == 0 or "::error::" not in output or os.path.exists(out):
            return f"release-note.sh on a {kind} tag exits {result.returncode} or writes the note, or says no ::error::: {output.strip()[-300:]}"
    return None


RELEASE_NOTE_MUTANTS = [
    ("a lightweight tag let through", lambda t: t.replace('!= tag ]; then', '= nothing ]; then', 1)),
    ("an empty note let through", lambda t: t.replace("""if ! grep -q '[^[:space:]]' <<<"$note"; then""", "if false; then", 1)),
    ("the tag not fetched", lambda t: t.replace('git fetch --quiet --force --no-tags origin "refs/tags/$tag:refs/tags/$tag"', ":", 1)),
    ("the tag not bound to the run's commit", lambda t: t.replace('if [ "$(git rev-parse "refs/tags/$tag^{commit}")" != "$commit" ]; then', "if false; then", 1)),
    ("the note not written", lambda t: t.replace(""">"$out"\n""", """>/dev/null\n""", 1)),
]


def manifest_mode_failures(version):
    """The workflow's --manifest mode, run as the workflow runs it, on
    manifests written for a scaffold pinned at the version, and on a
    release's and a pre-release's of the same MAJOR.MINOR.PATCH, each with its
    own."""
    compose = read_text(COMPOSE)
    caddy, reason = compose_pinned(compose, "caddy")
    tailscale, other = compose_pinned(compose, "tailscale")
    if reason or other:
        return [reason or other], 0

    def manifest_for(at, tarball):
        with open(tarball, "rb") as f:
            scaffold = "sha256:" + hashlib.sha256(f.read()).hexdigest()
        return {
            "version": at,
            "images": {"cyfr": FAKE_CYFR, "cyfr_enterprise": FAKE_ENTERPRISE, "cyfr_locus": FAKE_LOCUS, "caddy": caddy, "tailscale": tailscale},
            "scaffold": scaffold,
            "schema_fingerprint": "5e" * 32,
        }

    core = version.partition("-")[0]
    pre = version if core != version else other_prerelease(version)
    scaffolds = {}
    for at in (core, pre):
        scaffolds[at] = os.path.join(folder("pinned"), SCAFFOLD_GLOB)
        status, output = run_scaffold(ROOT, [scaffolds[at], at, FAKE_CYFR, FAKE_LOCUS])
        if status != 0:
            return [f"scaffold.sh exits {status} on {at}: {output.strip()[-300:]}"], 0
    pinned = scaffolds[version]
    good = manifest_for(version, pinned)
    other = other_version(version)
    wrong = "sha256:" + "0" * 64

    def with_(**changes):
        m = copy.deepcopy(good)
        for key, value in changes.items():
            if key in m["images"]:
                m["images"][key] = value
            else:
                m[key] = value
        return json.dumps(m).encode()

    good_bytes = json.dumps(good).encode()
    released = json.dumps(manifest_for(core, scaffolds[core])).encode()
    prereleased = json.dumps(manifest_for(pre, scaffolds[pre])).encode()
    # (name, release.json, tag, scaffold, exit status, text the output holds)
    mismatch = "release.json is release"
    cases = [
        ("the manifest of the release", good_bytes, version, pinned, 0, ""),
        ("a release's manifest under its tag", released, core, scaffolds[core], 0, ""),
        ("a pre-release's manifest under its tag", prereleased, pre, scaffolds[pre], 0, ""),
        ("a release's manifest under a pre-release's tag", released, pre, scaffolds[core], 1, mismatch),
        ("a pre-release's manifest under its release's tag", prereleased, core, scaffolds[pre], 1, mismatch),
        ("a tag with build metadata", good_bytes, version + "+build.5", pinned, 1, RELEASE_VERSION),
    ]
    cases += [(name, data, tag, pinned, want, "") for name, data, tag, want in [
        ("another tag", good_bytes, other, 1),
        ("a v-prefixed tag", good_bytes, "v" + version, 1),
        ("another release's manifest", with_(version=other), other, 1),
        ("another scaffold digest", with_(scaffold=wrong), version, 1),
        ("another caddy digest", with_(caddy=wrong), version, 1),
        ("another tailscale digest", with_(tailscale=wrong), version, 1),
        ("the tailscale digest dropped", json.dumps({**good, "images": {k: v for k, v in good["images"].items() if k != "tailscale"}}).encode(), version, 1),
        ("another cyfr digest", with_(cyfr=wrong), version, 1),
        ("the image digests swapped", with_(cyfr=FAKE_LOCUS, cyfr_locus=FAKE_CYFR), version, 1),
        ("an extra key", json.dumps({**good, "latest": True}).encode(), version, 1),
        ("the schema fingerprint dropped", json.dumps({k: v for k, v in good.items() if k != "schema_fingerprint"}).encode(), version, 1),
        ("an empty schema fingerprint", with_(schema_fingerprint=""), version, 1),
        ("a duplicate key", good_bytes[:-1] + b', "version": "' + version.encode() + b'"}', version, 1),
        ("trailing data", good_bytes + b"{}", version, 1),
    ]]
    failures = []
    path = os.path.join(scratch(), "release.json")
    for name, data, tag, scaffold, want, text in cases:
        with open(path, "wb") as f:
            f.write(data)
        result = subprocess.run(
            [sys.executable, "-I", os.path.abspath(__file__)]
            + ["--manifest", path, "--version", tag, "--scaffold", scaffold],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=60,
        )
        output = result.stdout.decode(errors="replace").strip()
        if result.returncode != want or text not in output:
            failures.append(
                f"the manifest mode exits {result.returncode} on {name}, not {want}"
                + (f" naming {text!r}" if text else "")
                + f": {output[-300:]}"
            )
    usage = subprocess.run(
        [sys.executable, "-I", os.path.abspath(__file__), "--manifest", path, "--version", version],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=60,
    )
    if usage.returncode != 64:
        failures.append(f"the manifest mode exits {usage.returncode} without --scaffold, not 64")
    return failures, len(cases)


# --- fixtures and mutants, each of which must be refused ---


def graph_fixtures():
    v = {f"v{i}": {"uses": u} for i, u in enumerate(sorted(VERIFY))}

    def job(**kw):
        return {"runs-on": "x", "timeout-minutes": 5, **kw}

    def wf(jobs):
        return {"concurrency": {"cancel-in-progress": False}, "jobs": jobs}

    refused = [
        ("publish needs only an independent job", wf({**v, "provenance": job(), "publish": job(needs=["provenance"])})),
        ("publish runs always()", wf({**v, "publish": job(needs=list(v), **{"if": "${{ always() }}"})})),
        ("publish runs !success()", wf({**v, "publish": job(needs=list(v), **{"if": "${{ !success() }}"})})),
        ("publish runs failure() || success()", wf({**v, "publish": job(needs=list(v), **{"if": "failure() || success()"})})),
        ("a job without a timeout", wf({**v, "build": job(needs=list(v)), "publish": {"runs-on": "x", "needs": ["build"] + list(v)}})),
        ("publish reaching the checks only through a build", wf({**v, "build": job(needs=list(v)), "publish": job(needs=["build"])})),
        ("publish reaching one check only through a build",
         wf({**v, "build": job(needs=list(v)), "publish": job(needs=["build"] + list(v)[1:])})),
        ("a build that writes beside the checks", wf({**v, "build": job(permissions={"contents": "write"}), "publish": job(needs=["build"] + list(v))})),
        ("a build with the repository's default permissions beside the checks", wf({**v, "build": job(), "publish": job(needs=["build"] + list(v))})),
    ]
    allowed = wf({
        **v,
        "build": job(permissions={"contents": "read"}),
        "publish": job(needs=["build"] + list(v), **{"if": "${{ github.repository == 'cyfrworks/cyfr' && success() }}"}),
    })
    return refused, allowed


def job_step(wf, job, needle):
    """The step of `job` whose action or script names `needle`."""
    return next(s for s in wf["jobs"][job]["steps"] if needle in str(s.get("uses", "")) + str(s.get("run", "")))


def change_step(job, needle, change):
    return lambda wf: change(job_step(wf, job, needle))


def give(job, needle, **given):
    """The step's inputs changed: `with` keys, a hyphen written _."""
    return change_step(job, needle, lambda s: s.setdefault("with", {}).update({k.replace("_", "-"): v for k, v in given.items()}))


def withhold(job, needle, key):
    return change_step(job, needle, lambda s: s["with"].pop(key))


def put_on(job, needle, **keys):
    """Keys put on the step itself, a hyphen written _."""
    return change_step(job, needle, lambda s: s.update({k.rstrip("_").replace("_", "-"): v for k, v in keys.items()}))


def replace_in_step(job, needle, old, new):
    return change_step(job, needle, lambda s: s.update(run=s["run"].replace(old, new)))


def remove_step(job, needle):
    return lambda wf: wf["jobs"][job]["steps"].remove(job_step(wf, job, needle))


def move_step(job, needle, before):
    """The step naming `needle` moved before the one naming `before`, or to
    the end where that is None."""
    def mutate(wf):
        steps = wf["jobs"][job]["steps"]
        step = job_step(wf, job, needle)
        steps.remove(step)
        steps.insert(len(steps) if before is None else steps.index(job_step(wf, job, before)), step)

    return mutate


def add_step(job, step, before=None):
    def mutate(wf):
        steps = wf["jobs"][job]["steps"]
        steps.insert(len(steps) if before is None else steps.index(job_step(wf, job, before)), step)

    return mutate


def on_job(job, change):
    return lambda wf: change(wf["jobs"][job])


def needs_dropped(job, need):
    return on_job(job, lambda j: j.update(needs=[n for n in needs_of(j) if n != need]))


def checks_through_the_build(wf):
    """The merge reaching the checks only through the image build, which then
    waits for them: every check is still an ancestor of the merge."""
    jobs = wf["jobs"]
    jobs["images"]["needs"] = needs_of(jobs["images"]) + CHECKS
    jobs["merge"]["needs"] = [n for n in needs_of(jobs["merge"]) if n not in CHECKS]


def no_image_jobs(wf):
    gone = ("images", "hosting", "merge")
    for job in gone:
        del wf["jobs"][job]
    for job in wf["jobs"].values():
        if "needs" in job:
            job["needs"] = [n for n in needs_of(job) if n not in gone]


def no_tag_job(wf):
    del wf["jobs"][TAG_JOB]
    for job in wf["jobs"].values():
        if TAG_JOB in needs_of(job):
            job["needs"] = [n for n in needs_of(job) if n != TAG_JOB]


def digests_by_pattern(wf):
    for s in wf["jobs"]["merge"]["steps"]:
        if "download-artifact" in str(s.get("uses")):
            s["with"] = {"pattern": "digest-${{ matrix.image }}-*", "path": "digests", "merge-multiple": True}


def merged_by_pattern(wf):
    steps = wf["jobs"]["release"]["steps"]
    at = steps.index(job_step(wf, "release", "download-artifact"))
    download = {**steps[at], "with": {"pattern": "merged-*", "path": "${{ runner.temp }}/merged"}}
    wf["jobs"]["release"]["steps"] = [s for s in steps if "download-artifact" not in str(s.get("uses"))]
    wf["jobs"]["release"]["steps"].insert(at, download)


def loaded_under_the_registry(wf):
    build_ = job_step(wf, "images", "build-push-action")["with"]
    build_["outputs"] = build_["outputs"].replace("name=cyfr-scan/", "name=ghcr.io/cyfrworks/")
    job_step(wf, "images", "trivy-action")["with"]["image-ref"] = "ghcr.io/cyfrworks/${{ matrix.image }}:${{ matrix.arch }}"


def row(wf, image):
    return next(r for r in wf["jobs"]["images"]["strategy"]["matrix"]["include"] if r.get("image") == image)


BUILD = "build-push-action"
MAY_FAIL = {"continue_on_error": True}
PUBLISHES_NOTES = {
    "needs": ["version", *CHECKS], "if": FOR_A_TAG, "timeout-minutes": 5, "permissions": {"contents": "write"},
    "runs-on": "ubuntu-latest", "steps": [{"run": "gh release create x"}]}


# What holds of a step of each of the two jobs that build images.
def image_job_mutants(job):
    return [(f"{what}, in {job}", mutate) for what, mutate in [
        ("contents: write", on_job(job, lambda j: j["permissions"].update(contents="write"))),
        ("the tag check dropped from its needs", needs_dropped(job, TAG_JOB)),
        ("the checks added to its needs", on_job(job, lambda j: j.update(needs=needs_of(j) + CHECKS))),
        ("continue-on-error on the job", on_job(job, lambda j: j.update({"continue-on-error": True}))),
        ("a concurrency of its own", on_job(job, lambda j: j.update(concurrency={"group": "x", "cancel-in-progress": True}))),
        ("a failed build that does not stop the others", on_job(job, lambda j: j["strategy"].update({"fail-fast": False}))),
        ("arm64 built on amd64's runner", on_job(job, lambda j: j["strategy"]["matrix"]["include"][1].update(runner="ubuntu-latest"))),
        ("amd64 alone", on_job(job, lambda j: j["strategy"]["matrix"].update(arch=["amd64"]))),
        ("no bound", on_job(job, lambda j: j.pop("timeout-minutes"))),
        ("a bound of six hours", on_job(job, lambda j: j.update({"timeout-minutes": 360}))),
        ("a step added", add_step(job, {"uses": "actions/github-script@v7", "with": {"script": "return 0"}})),
        ("an action at a tag", change_step(job, BUILD, lambda s: s.update(uses="docker/build-push-action@v7"))),
        ("a registry cache written", give(job, BUILD, cache_to="type=registry,ref=ghcr.io/cyfrworks/cyfr:buildcache,mode=max")),
        ("a registry cache read", give(job, BUILD, cache_from="type=registry,ref=ghcr.io/cyfrworks/cyfr-buildcache:locus")),
        ("a tag pushed beside the outputs", give(job, BUILD, tags="x:amd64", push=True)),
        ("no max-mode provenance", withhold(job, BUILD, "provenance")),
        ("the build's id changed", put_on(job, BUILD, id="renamed_build")),
        ("a scan that may fetch from a registry", change_step(job, "trivy-action", lambda s: s.pop("env"))),
        ("a scan whose findings never fail it", give(job, "trivy-action", exit_code="0")),
        ("a scan of another image", give(job, "trivy-action", image_ref=PUSHED)),
        ("a scan of its critical findings alone", give(job, "trivy-action", severity="CRITICAL")),
        ("a scan allowed to fail", put_on(job, "trivy-action", **MAY_FAIL)),
        ("a scan run only if", put_on(job, "trivy-action", if_="matrix.arch == 'amd64'")),
        ("no scanned-is-pushed step", remove_step(job, "scanned-is-pushed")),
        ("|| : after the scanned-is-pushed check", replace_in_step(job, "scanned-is-pushed", '"$DIGEST"\n', '"$DIGEST" || :\n')),
        ("no boot of the loaded image", remove_step(job, "image-boots.sh")),
        ("the boot on amd64 alone", put_on(job, "image-boots.sh", if_="matrix.arch == 'amd64'")),
        ("the boot after the digest's upload", move_step(job, "image-boots.sh", None)),
        ("the boot of an image the build did not load", put_on(job, "image-boots.sh", env={"IMAGE": "${{ matrix.image }}", "LOADED": PUSHED})),
        ("a boot step that runs nothing", put_on(job, "image-boots.sh", run="true")),
        ("a digest upload that may be empty", give(job, "upload-artifact", if_no_files_found="warn")),
        ("no switch to the containerd image store", remove_step(job, STORE_SWITCH)),
        ("the store switch after buildx's setup", move_step(job, STORE_SWITCH, "login-action")),
        ("the store switch after the build", move_step(job, STORE_SWITCH, "trivy-action")),
        ("the store switch with an if:", put_on(job, STORE_SWITCH, if_="runner.arch == 'X64'")),
        ("continue-on-error on the store switch", put_on(job, STORE_SWITCH, **MAY_FAIL)),
        ("|| true after the store switch", put_on(job, STORE_SWITCH, run=STORE_SWITCH + " || true\n")),
        ("a store switch that only checks", put_on(job, STORE_SWITCH, run=STORE_SWITCH + " --check\n")),
    ]]


KEY = "apt-key.sh"
MUTANTS = [
    # The workflow and its graph.
    ("another name", lambda wf: wf.update(name="Publish")),
    ("no pre-release tag starts the workflow", lambda wf: wf["on" if "on" in wf else True]["push"].update(tags=TAG_FILTERS[:1])),
    ("the workflow started by a push to main", lambda wf: wf["on" if "on" in wf else True]["push"].update(branches=["main"])),
    *[(f"a candidate that goes on to {job}", on_job(job, lambda j: j.update({"if": HERE}))) for job in ("merge", "release", "provenance", "tags")],
    ("two publications at a time", lambda wf: wf["concurrency"].update(group="publish-${{ github.ref }}")),
    ("a run that a later one cancels", lambda wf: wf["concurrency"].update({"cancel-in-progress": True})),
    ("broad default permissions", lambda wf: wf.update(permissions={"contents": "write", "packages": "write"})),
    ("another registry", lambda wf: wf["env"].update(REGISTRY="ghcr.io/other")),
    ("a job more that publishes", lambda wf: wf["jobs"].update(notes=copy.deepcopy(PUBLISHES_NOTES))),
    ("a job more that does not", lambda wf: wf["jobs"].update(notes={**copy.deepcopy(PUBLISHES_NOTES), "permissions": dict(READS)})),
    ("a check dropped from the merge's needs", needs_dropped("merge", "security")),
    ("a check dropped from the CLI release's needs", needs_dropped("release", "suites")),
    ("a check dropped from the provenance's needs", needs_dropped("provenance", "keeper-ci")),
    ("a check dropped from the tags' needs", needs_dropped("tags", "suites")),
    ("the merge reaching the checks only through the build", checks_through_the_build),
    ("the merge without the hosting machine's image", needs_dropped("merge", "hosting")),
    ("the merge runs always()", on_job("merge", lambda j: j.update({"if": "${{ always() }}"}))),
    ("a need that goes round", on_job("images", lambda j: j["needs"].append("merge"))),
    ("no image jobs", no_image_jobs),
    *[mutant for job in ("images", "hosting") for mutant in image_job_mutants(job)],
    # The checks.
    ("secrets: inherit", on_job("codex-ci", lambda j: j.update(secrets="inherit"))),
    ("a check of another repository's", on_job("security", lambda j: j.update(uses="cyfrworks/cyfr/.github/workflows/security.yml@main"))),
    ("a check run only if", on_job("keeper-ci", lambda j: j.update({"if": "false"}))),
    ("a check given something", on_job("codex-ci", lambda j: j.update({"with": {"required": True}}))),
    ("no suites on arm64", on_job("suites", lambda j: j["strategy"]["matrix"]["include"].pop())),
    ("arm64's suites on amd64", on_job("suites", lambda j: j["strategy"]["matrix"]["include"][1].update(runner="ubuntu-latest"))),
    ("a suite left out", on_job("suites", lambda j: j["strategy"]["matrix"]["include"][0].update(
        suites=j["strategy"]["matrix"]["include"][0]["suites"].replace(" seed", "")))),
    ("suites given to no machine of their own", on_job("suites", lambda j: j["with"].pop("runner"))),
    ("the suites allowed to fail", on_job("suites", lambda j: j.update({"continue-on-error": True}))),
    ("the suites on images of their own", on_job("suites", lambda j: j["with"].pop("candidate"))),
    ("the suites on images of their own, said", on_job("suites", lambda j: j["with"].update(candidate=False))),
    ("the suites beside the builds of what they run", needs_dropped("suites", "images")),
    ("the suites beside the hosting machine's build", needs_dropped("suites", "hosting")),
    # The secrets.
    ("another secret read", put_on("release", "goreleaser-action", env={
        **GORELEASER_STEP["env"], "HOMEBREW_TAP_TOKEN": "${{ secrets.HOMEBREW_TAP_TOKEN }}"})),
    ("the token read by index", change_step("release", "goreleaser-action", lambda s: s["env"].update(
        GITHUB_TOKEN="${{ secrets['GITHUB_TOKEN'] }}"))),
    ("a secret in an image's build", give("images", BUILD, secrets="npm=${{ secrets.NPM_TOKEN }}")),
    # The tag check.
    ("the tag check dropped from the CLI release's needs", needs_dropped("release", TAG_JOB)),
    ("no tag check job", no_tag_job),
    ("the tag comparison with an if:", put_on(TAG_JOB, "version.sh", if_="startsWith(github.ref_name, 'v')")),
    ("|| true in the tag comparison", replace_in_step(TAG_JOB, "version.sh", "$(scripts/release/version.sh)", "$(scripts/release/version.sh || true)")),
    ("continue-on-error on the tag comparison", put_on(TAG_JOB, "version.sh", **MAY_FAIL)),
    ("continue-on-error on the tag check job", on_job(TAG_JOB, lambda j: j.update({"continue-on-error": True}))),
    ("an inexact tag comparison", replace_in_step(TAG_JOB, "version.sh", '"$GITHUB_REF_NAME" != ', '"${GITHUB_REF_NAME#v}" != ')),
    ("a tag taken for a candidate's branch", replace_in_step(TAG_JOB, "version.sh", '"$GITHUB_EVENT_NAME" = push', '"$GITHUB_EVENT_NAME" = tag')),
    ("a commit that nothing proves", remove_step(TAG_JOB, "release-commit.sh")),
    ("the commit's proof after the tag's comparison", move_step(TAG_JOB, "release-commit.sh", "release-note.sh")),
    ("the commit's proof of main's head and not of the tag's", put_on(TAG_JOB, "release-commit.sh", run='scripts/ci/release-commit.sh origin/main')),
    ("the commit's proof with an if:", put_on(TAG_JOB, "release-commit.sh", if_="github.event_name == 'push'")),
    ("continue-on-error on the commit's proof", put_on(TAG_JOB, "release-commit.sh", **MAY_FAIL)),
    ("the commit alone checked out, without what was released before", withhold(TAG_JOB, "actions/checkout", "fetch-depth")),
    ("another version handed on", on_job(TAG_JOB, lambda j: j["outputs"].update(version="${{ github.ref_name }}"))),
    ("a tag mismatch that exits 0", replace_in_step(TAG_JOB, "version.sh", "exit 1\nfi", "exit 0\nfi")),
    ("the version read from another file", replace_in_step(TAG_JOB, "version.sh", "$(scripts/release/version.sh)", "$(scripts/release/version.sh apps/prism/Cargo.toml)")),
    ("GITHUB_REF_NAME fixed on the tag comparison", put_on(TAG_JOB, "version.sh", env={"GITHUB_REF_NAME": "1.2.3"})),
    ("the tag check's job with an environment", on_job(TAG_JOB, lambda j: j.update(env={"GITHUB_REF_NAME": "1.2.3"}))),
    ("the tag check checking out main", give(TAG_JOB, "actions/checkout", ref="main")),
    ("a step added to the tag check", add_step(TAG_JOB, {"name": "x", "run": "echo published"})),
    ("packages: write on the tag check", on_job(TAG_JOB, lambda j: j["permissions"].update(packages="write"))),
    ("no note check in the tag check", remove_step(TAG_JOB, "release-note.sh")),
    ("continue-on-error on the note check", put_on(TAG_JOB, "release-note.sh", **MAY_FAIL)),
    ("the note check's refusal ignored", put_on(TAG_JOB, "release-note.sh", run=NOTE_CHECK_RUN + " || true")),
    # The images.
    ("no cyfr-locus row", on_job("images", lambda j: j["strategy"]["matrix"].update(image=["cyfr"]))),
    ("the home's image from another file", lambda wf: row(wf, "cyfr").update(file="scripts/release/enterprise.Dockerfile")),
    ("no AppArmor profile loaded for the Locus image", remove_step("images", "apparmor-profile.sh")),
    ("the home's image given the hosting program", give("images", BUILD, build_contexts="hosting=enterprise")),
    ("the loaded image named under the registry", loaded_under_the_registry),
    ("no APT_REFRESH build argument", withhold("images", BUILD, "build-args")),
    ("an APT_REFRESH that is not the archive's key", replace_in_step("images", KEY, "$(scripts/apt-key.sh)", "2026-10-15")),
    ("an APT_REFRESH read for the home's image alone", put_on("images", KEY, if_="matrix.image == 'cyfr'")),
    ("an APT_REFRESH read on amd64 alone", put_on("images", KEY, if_=IS_LOCUS + " && matrix.arch == 'amd64'")),
    ("an APT_REFRESH step after the build", move_step("images", KEY, None)),
    ("an exit before the APT_REFRESH key", replace_in_step("images", KEY, "apt_key=", "exit 0\napt_key=")),
    ("the APT_REFRESH key overwritten after it", replace_in_step("images", KEY, '"$GITHUB_OUTPUT"', '"$GITHUB_OUTPUT"\necho "key=2026-01-01" >> "$GITHUB_OUTPUT"')),
    ("whose programs run in Locus unproved", remove_step("images", "kept_home.py")),
    ("whose programs run in Locus proved on arm64 alone", put_on("images", "kept_home.py", if_=IS_LOCUS + " && matrix.arch == 'arm64'")),
    # The hosting machine's image.
    ("the hosting machine's image beside the home's", needs_dropped("hosting", "images")),
    ("the hosting machine's image on the home's of another release",
     change_step("hosting", BUILD, lambda s: s["with"].update({"build-args": s["with"]["build-args"].replace("@${{ steps.home.outputs.digest }}", ":latest")}))),
    ("the hosting machine's image of no release",
     change_step("hosting", BUILD, lambda s: s["with"].update({"build-args": s["with"]["build-args"].splitlines()[0] + "\n"}))),
    ("the hosting machine's image without its program", withhold("hosting", BUILD, "build-contexts")),
    ("the hosting machine's image from the home's Dockerfile", give("hosting", BUILD, file="Dockerfile")),
    ("the home's digest of one architecture for both", give("hosting", "download-artifact", name="digest-cyfr-amd64")),
    ("the home's digest by a pattern", give("hosting", "download-artifact", pattern="digest-cyfr-*")),
    ("the home's digest read from elsewhere", replace_in_step("hosting", 'cat "home/', 'cat "home/$ARCH"', "cat digest")),
    # The merge.
    ("digests downloaded by pattern", digests_by_pattern),
    ("the merge without the hosting machine's image row", on_job("merge", lambda j: j["strategy"]["matrix"]["image"].remove(ENTERPRISE))),
    ("|| true on the merge", replace_in_step("merge", "merge-image.sh", '"$(cat digests/arm64)")', '"$(cat digests/arm64)" || true)')),
    ("an attestation of another digest", give("merge", "attest-build-provenance", subject_digest="${{ needs.images.outputs.digest }}")),
    ("no attestation", remove_step("merge", "attest-build-provenance")),
    ("no merged digest upload", remove_step("merge", "upload-artifact")),
    ("the merged digest uploaded under another name", give("merge", "upload-artifact", name="merged")),
    ("a merged digest upload that may be empty", give("merge", "upload-artifact", if_no_files_found="warn")),
    ("a merged digest that is not merge-image.sh's", put_on("merge", "merged/digest", env={"DIGEST": "${{ needs.images.outputs.digest }}"})),
    ("the merged digest recorded before the merge", move_step("merge", "merged/digest", "merge-image.sh")),
    ("the merge given the version's name", replace_in_step("merge", "merge-image.sh", '"$IMAGE" ', '"$IMAGE" "$GITHUB_REF_NAME" ')),
    ("the version named in the merge", add_step("merge", {"name": "x", "env": {"IMAGE": PUSHED}, "run": NAME_RUN})),
    # The tags.
    ("no tags", lambda wf: wf["jobs"].pop("tags")),
    ("the tags moved before the release is signed", needs_dropped("tags", "release")),
    ("the tags moved before the provenance", needs_dropped("tags", "provenance")),
    ("the tags of an image that was built apart", put_on("tags", "tag-image.sh", run='scripts/ci/tag-image.sh "$IMAGE" "$GITHUB_REF_NAME" "$(cat digests/amd64)"')),
    ("the tags by another run's digest", give("tags", "download-artifact", run_id="1")),
    ("no tag of the hosting machine's image", on_job("tags", lambda j: j["strategy"]["matrix"]["image"].remove(ENTERPRISE))),
    ("a digest that is gone when the tags are given again", give("merge", "upload-artifact", retention_days=1)),
    ("a build's digest that is gone when the merge is run again", give("images", "upload-artifact", retention_days=1)),
    ("a tag that may fail", put_on("tags", "tag-image.sh", **MAY_FAIL)),
    ("contents: write on the tags", on_job("tags", lambda j: j["permissions"].update(contents="write"))),
    # The CLI release.
    ("packages: write on the CLI release", on_job("release", lambda j: j["permissions"].update(packages="write"))),
    ("the CLI release without the merge", needs_dropped("release", "merge")),
    ("the merged digests downloaded by pattern", merged_by_pattern),
    ("one merged digest not downloaded", lambda wf: wf["jobs"]["release"]["steps"].remove(
        next(s for s in wf["jobs"]["release"]["steps"] if s.get("with", {}).get("name") == f"merged-{ENTERPRISE}"))),
    ("another cosign", give("release", "cosign-installer", cosign_release="v3.0.0")),
    ("the scaffold packed without the digests", put_on("release", "scaffold.sh", run="scripts/release/scaffold.sh apps/codex/cyfr-scaffold.tar.gz\n")),
    ("the scaffold packed again after the validation",
     add_step("release", {"name": "x", "run": "scripts/release/scaffold.sh apps/codex/cyfr-scaffold.tar.gz\n"}, "sign-blob")),
    ("the manifest written before the scaffold", move_step("release", "manifest.sh", "scaffold.sh")),
    ("the schema fingerprint read from a tag", replace_in_step("release", "manifest.sh", '"$REGISTRY/cyfr@$cyfr"', '"$REGISTRY/cyfr:$GITHUB_REF_NAME"')),
    ("the hosting image's schema not asked", replace_in_step("release", "manifest.sh", ' "$REGISTRY/cyfr-enterprise@$enterprise"', "")),
    ("the hosting image's schema read from a tag",
     replace_in_step("release", "manifest.sh", "cyfr-enterprise@$enterprise", "cyfr-enterprise:$GITHUB_REF_NAME")),
    ("no manifest validation", remove_step("release", "--manifest")),
    ("the manifest validation with an if:", put_on("release", "--manifest", if_="github.event_name == 'push'")),
    ("the manifest validated inside the checkout", replace_in_step("release", "--manifest", '"$RUNNER_TEMP/release/release.json"', "apps/codex/release.json")),
    ("the manifest signed before its validation", move_step("release", "sign-blob", "--manifest")),
    ("a release that is tried again on the answer of its first try", remove_step("release", "release-commit.sh")),
    ("the commit asked about once the manifest is signed", move_step("release", "release-commit.sh", "release-note.sh")),
    ("the commit asked about before the manifest is written", move_step("release", "release-commit.sh", "scaffold.sh")),
    ("the commit asked about again on the first try alone", put_on("release", "release-commit.sh", if_="github.run_attempt == 1")),
    ("continue-on-error on the commit's second proof", put_on("release", "release-commit.sh", **MAY_FAIL)),
    ("the release job without the right to read the runs", on_job("release", lambda j: j["permissions"].pop("actions"))),
    ("the release job without what was released before", withhold("release", "actions/checkout", "fetch-depth")),
    ("the tags held back by a red run once the release is out",
     add_step("tags", {"name": "x", "env": {"GH_TOKEN": "${{ github.token }}"}, "run": COMMIT_RUN})),
    ("no manifest signature", remove_step("release", "sign-blob")),
    ("a manifest signature without --bundle", replace_in_step("release", "sign-blob", "--bundle", "--output-signature")),
    ("a manifest signed into the legacy bundle", replace_in_step("release", "sign-blob", " --new-bundle-format", "")),
    ("the manifest signed once", replace_in_step("release", "sign-blob", "scripts/ci/retry.sh ", "")),
    ("the manifest's bundle under another name", replace_in_step("release", "sign-blob", "release.json.sigstore.json", "release.json.bundle")),
    ("the release note not written", remove_step("release", "release-note.sh")),
    ("the release note written after GoReleaser", move_step("release", "release-note.sh", "attest-build-provenance")),
    ("GoReleaser before the manifest's signature", move_step("release", "goreleaser-action", "sign-blob")),
    ("GoReleaser without the release note", give("release", "goreleaser-action", args="release --clean")),
    ("GoReleaser's notes from another file", give("release", "goreleaser-action", args="release --clean --release-notes ${{ runner.temp }}/release/other.md")),
    ("another GoReleaser", give("release", "goreleaser-action", version="latest")),
    ("no RELEASE_MANIFEST_DIR on GoReleaser", change_step("release", "goreleaser-action", lambda s: s["env"].pop("RELEASE_MANIFEST_DIR"))),
    ("a RELEASE_MANIFEST_DIR that is not the manifest's",
     change_step("release", "goreleaser-action", lambda s: s["env"].update(RELEASE_MANIFEST_DIR="${{ runner.temp }}"))),
    ("no attestation of the checksums", remove_step("release", "attest-build-provenance")),
    ("the provenance of other files", replace_in_step("release", "checksum_file", '"Checksum"', '"Archive"')),
    # The provenance.
    ("the provenance of another job's output", on_job("provenance", lambda j: j["with"].update({"base64-subjects": "x"}))),
    ("another provenance generator", on_job("provenance", lambda j: j.update(uses=PROVENANCE.replace("v2.1.0", "main")))),
    ("the provenance not uploaded", on_job("provenance", lambda j: j["with"].update({"upload-assets": False}))),
]


# Mutants of CI's image builds, each refused by check_ci_builds.
def ci_step(where, holds):
    return next(s for s in where["steps"] if holds(s))


def built_otherwise(workflow, job, **step):
    """The step of the job that builds through the action, made the given one."""
    def mutate(workflows, actions):
        its = ci_step(workflows[workflow]["jobs"][job], lambda s: s.get("uses") == IMAGE_BUILD)
        its.clear()
        its.update(step)

    return mutate


def on_action(change):
    return lambda workflows, actions: change(actions["image-build"]["runs"])


def action_build(change):
    return on_action(lambda runs: change(ci_step(runs, lambda s: "build-push-action" in str(s.get("uses")))))


def action_key(change):
    return on_action(lambda runs: change(ci_step(runs, lambda s: s.get("id") == "apt-key")))


CI_BUILD_MUTANTS = [
    ("the suites' home image made with a plain docker build", built_otherwise("suites.yml", "home-image", run="docker build -t cyfr:ci .")),
    ("the suites' Locus image made with build-push-action", built_otherwise(
        "suites.yml", "locus", uses="docker/build-push-action@c3c9e263c25d99ce0380d002d59b67737d91b0dc", **{"with": {"file": "Dockerfile.locus"}})),
    ("the older home's image made with a plain docker build", built_otherwise(
        "suites.yml", "update-old-home", run="docker build -t cyfr:old .")),
    ("the arm64 Locus image made with docker buildx build", built_otherwise(
        "locus-arm64.yml", "image", run="docker buildx build --load -f Dockerfile.locus -t cyfr-locus:ci .")),
    ("another action that builds an image", lambda workflows, actions: actions.update(
        planted={"runs": {"using": "composite", "steps": [{"uses": "docker/build-push-action@v7"}]}})),
    ("the action's key the UTC date", action_key(lambda s: s.update(run=s["run"].replace("$(scripts/apt-key.sh)", "$(date -u +%F)")))),
    ("the action's key read for the home's image alone", action_key(lambda s: s.update({"if": "inputs.image == 'cyfr'"}))),
    ("the action's key read after its build", on_action(lambda runs: runs["steps"].append(runs["steps"].pop(
        runs["steps"].index(ci_step(runs, lambda s: s.get("id") == "apt-key")))))),
    ("the action's build without APT_REFRESH", action_build(lambda s: s["with"].pop("build-args"))),
    ("the action's Locus image from the home's Dockerfile", action_build(lambda s: s["with"].update(file="Dockerfile"))),
    ("the action's home image given the hosting program", action_build(lambda s: s["with"].update({"build-contexts": "hosting=enterprise"}))),
    ("the action building a second time with no key", on_action(lambda runs: runs["steps"].append(
        {"name": "Build again", "shell": "bash", "run": "docker build -f Dockerfile.locus ."}))),
]


def on_suite(job, change):
    return lambda suites, action: change(suites["jobs"][job])


def step_of(job, holds):
    return next(s for s in job["steps"] if holds(s))


def swap(job, holds, step):
    """The job's step that `holds`, made `step`."""
    def change(its):
        found = step_of(its, holds)
        found.clear()
        found.update(copy.deepcopy(step))

    return on_suite(job, change)


def drop(job, holds):
    return on_suite(job, lambda j: j["steps"].remove(step_of(j, holds)))


def add(job, step, at):
    return on_suite(job, lambda j: j["steps"].insert(at, copy.deepcopy(step)))


def builds_here(step):
    return step.get("uses") == IMAGE_BUILD


def loads_the_home(step):
    return step.get("uses") == IN_ITS_PLACE[HOME]["uses"]


def sets_out(step):
    return step.get("uses") == CANDIDATE


def on_candidate(change):
    return lambda suites, action: change(action["runs"]["steps"])


# Each puts another image in the place of the one a release's run pushed, and
# is refused by check_candidate.
CANDIDATE_MUTANTS = [
    ("Locus's image built for a release's proofs", swap("backends-machine", builds_here, {k: v for k, v in IN_ITS_PLACE[LOCUS].items() if k != "if"})),
    ("the release's Locus image not set out", drop("builder", sets_out)),
    ("the home's image as this run built it for a release's proofs",
     swap("teller", loads_the_home, {k: v for k, v in IN_ITS_PLACE[HOME].items() if k != "if"})),
    ("the release's home image not set out", drop("chat", sets_out)),
    ("the home's image set out as Locus's", swap("compose-locus", sets_out, {**SET_OUT[LOCUS], "with": {"image": "cyfr", "tag": LOCUS}})),
    ("another image given the home's name", add("chat", {"run": "docker tag alpine cyfr:ci"}, -1)),
    ("the slice on programs of its own", on_suite("slice", lambda j: step_of(j, lambda s: "proof.mjs" in str(s.get("run"))).pop("env"))),
    ("the home beside a Locus on programs of its own", on_suite("slice", lambda j: step_of(j, lambda s: "locus.sh" in str(s.get("run")))["env"].pop("RELEASE_BOOT_IMAGE"))),
    ("the custody of a teller of its own", on_suite("custody", lambda j: step_of(j, lambda s: "proof.py" in str(s.get("run"))).update(
        run="python3 -I crates/teller/tests/custody-proof/proof.py --runs 1"))),
    ("a runner of its own", drop("locus-bins", lambda s: "runner.sh take" in str(s.get("run")))),
    ("a job more that nobody says the images of", lambda suites, action: suites["jobs"].update(more={"steps": []})),
    ("a job of sources that builds an image", add("codex", {"uses": IMAGE_BUILD, "with": {"image": "cyfr", "write": "false"}}, 0)),
    ("the hosting machine's image made again for a release", swap("hosting", lambda s: "enterprise-image.sh" in str(s.get("run")), {
        "name": "Test", "run": "tests/release-boot/enterprise-image.sh", "env": {"RELEASE_BOOT_IMAGE": HOME, "RELEASE_BOOT_HOSTING_IMAGE": HOSTS}})),
    ("the release's hosting image not set out", on_suite("hosting", lambda j: j["steps"].remove(step_of(j, lambda s: HOSTS in str(s.get("with")))))),
    ("suites that are a release's unless they are not", lambda suites, action: suites["on" if "on" in suites else True]["workflow_call"]["inputs"]["candidate"].update(default=True)),
    ("the candidate by a tag of the registry's", on_candidate(lambda steps: steps[1].update(run='docker pull "ghcr.io/cyfrworks/$IMAGE:latest" && docker tag "ghcr.io/cyfrworks/$IMAGE:latest" "$TAG"'))),
    ("the candidate by amd64's digest on both", on_candidate(lambda steps: steps[0]["with"].update(name="digest-${{ inputs.image }}-amd64"))),
    ("the candidate by a digest the merge does not read", on_candidate(lambda steps: steps[0]["with"].update(name="proved-${{ inputs.image }}-" + ARCH_HERE))),
    ("the candidate that may not be there", on_candidate(lambda steps: steps[1].update({"continue-on-error": True}))),
]


ADVISORIES_MUTANTS = [
    ("a candidate whose advisories nobody reads", on_job("workspace-advisories", lambda j: j.update({"if": j["if"].replace(" || github.event_name == 'workflow_dispatch'", "")}))),
    ("a tag whose advisories nobody reads", on_job("workspace-advisories", lambda j: j.update({"if": "github.event_name == 'schedule'"}))),
    ("the native client's advisories unread", lambda wf: wf["jobs"]["workspace-advisories"]["steps"].pop()),
]


# Mutants of suites.yml's tooling job, each refused by check_publish_test.
SUITES_MUTANTS = [
    ("no switch to the containerd image store", remove_step("tooling", STORE_SWITCH)),
    ("the store switch after the publication test", move_step("tooling", STORE_SWITCH, None)),
    ("the store switch with an if:", put_on("tooling", STORE_SWITCH, if_="runner.arch == 'X64'")),
    ("continue-on-error on the store switch", put_on("tooling", STORE_SWITCH, **MAY_FAIL)),
    ("|| true after the store switch", put_on("tooling", STORE_SWITCH, run=STORE_SWITCH + " || true\n")),
    ("a store switch that only checks", put_on("tooling", STORE_SWITCH, run=STORE_SWITCH + " --check\n")),
    ("no publication test", remove_step("tooling", PUBLISH_TEST)),
    ("continue-on-error on the publication test", put_on("tooling", PUBLISH_TEST, **MAY_FAIL)),
    ("the tooling job by another word", on_job("tooling", lambda j: j.update({"if": TOOLING.replace("tooling", "tools")}))),
    ("the tooling job allowed to fail", on_job("tooling", lambda j: j.update({"continue-on-error": True}))),
]


REHEARSAL_MUTANTS = [
    ("no rehearsal", lambda wf: wf["jobs"].pop("release-rehearsal")),
    ("the rehearsal allowed to fail", put_on("release-rehearsal", REHEARSAL_RUN, **MAY_FAIL)),
    ("another GoReleaser", give("release-rehearsal", "goreleaser-action", version="latest")),
    ("the rehearsal before its GoReleaser", move_step("release-rehearsal", REHEARSAL_RUN, "goreleaser-action")),
    ("the rehearsal job switched off", on_job("release-rehearsal", lambda j: j.update({"if": False}))),
    ("the rehearsal job allowed to fail", on_job("release-rehearsal", lambda j: j.update({"continue-on-error": True}))),
]


def sign_args(args):
    return lambda config: config["signs"][0].update(args=args)


def attach(change):
    return lambda config: change(config["release"]["extra_files"])


GORELEASER_MUTANTS = [
    ("the scaffold not summed", lambda c: c["checksum"].pop("extra_files")),
    ("the browser kernel not summed", lambda c: c["checksum"]["extra_files"].pop()),
    ("a file more summed", lambda c: c["checksum"]["extra_files"].append({"glob": "dist/other"})),
    ("the changelog disabled", lambda c: c.update(changelog={"disable": True})),
    ("the changelog disabled by a template", lambda c: c.update(changelog={"disable": "{{ true }}"})),
    *[(f"{glob} not attached", attach(lambda files, glob=glob: files.remove({"glob": glob}))) for glob in ATTACHED],
    ("release.json attached from the workdir", attach(lambda files: files[2].update(glob="release.json"))),
    ("the bundle attached by a wildcard", attach(lambda files: files[3].update(glob="{{ .Env.RELEASE_MANIFEST_DIR }}/*"))),
    ("a second release.json attached", attach(lambda files: files.append({"glob": "dist/release.json"}))),
    ("an installer of an app attached", attach(lambda files: files.append({"glob": "dist/cyfr-app_{{ .Version }}.deb"}))),
    ("checksums.txt signed into the legacy bundle", sign_args([a for a in CHECKSUM_SIGN_ARGS if a != "--new-bundle-format"])),
    ("checksums.txt signed without a bundle", sign_args(["cosign", "sign-blob", "--new-bundle-format", "${artifact}", "--yes"])),
    ("checksums.txt signed once", lambda c: c["signs"][0].update(cmd="cosign", args=CHECKSUM_SIGN_ARGS[1:])),
    ("checksums.txt not signed", lambda c: c.pop("signs")),
    ("no prerelease: auto", lambda c: c["release"].pop("prerelease")),
    ("every release a pre-release", lambda c: c["release"].update(prerelease=True)),
    ("no release a pre-release", lambda c: c["release"].update(prerelease=False)),
    ("no make_latest: false", lambda c: c["release"].pop("make_latest")),
    ("make_latest: true", lambda c: c["release"].update(make_latest=True)),
    ("the release binary check removed", lambda c: c["builds"][0].pop("hooks")),
    ("the release binary check on one of two builds",
     lambda c: c["builds"].append({k: v for k, v in copy.deepcopy(c["builds"][0]).items() if k != "hooks"} | {"id": "second"})),
    ("a Homebrew cask", lambda c: c.update(homebrew_casks=[{"binaries": ["cyfr"], "skip_upload": True}])),
    ("a Homebrew formula", lambda c: c.update(brews=[{"name": "cyfr"}])),
    ("the release binary check's command changed",
     lambda c: c["builds"][0]["hooks"]["post"][0].update(cmd='../../scripts/ci/release-binary-check.sh "{{ .Name }}"')),
]


def dockerfile_mutants(files):
    text = files[OF_DEBIAN]
    return [(f"{OF_DEBIAN}, {what}", {**files, OF_DEBIAN: mutant}) for what, mutant in [
        ("no ARG APT_REFRESH", text.replace("\nARG APT_REFRESH", "\n# ARG APT_REFRESH")),
        ("an upgrade that does not read it", text.replace("${APT_REFRESH}", "refresh")),
        ("an upgrade without the key's guard", text.replace("--update", "--of")),
        ("the ARG above the upgrade stage's FROM", arg_above_stage(text)),
    ]] + [(f"{path}, a package of Debian's", {**files, path: files[path] + "RUN apt-get update && apt-get install -y curl\n"})
          for path in NOT_OF_DEBIAN]


def documents_accepted(name, real, mutants, check):
    """A line for each mutant of the document that changed nothing, or that
    check finds nothing wrong with."""
    failures = []
    for what, mutate in mutants:
        mutant = copy.deepcopy(real)
        mutate(mutant) if not isinstance(mutant, tuple) else mutate(*mutant)
        if mutant == real:
            failures.append(f"a mutant changed nothing: {name}, {what}")
        elif check(mutant) is None:
            failures.append(f"a mutant of {name} was accepted: {what}")
    return failures


def graph_mode():
    # Imported here: the release job's manifest mode runs without PyYAML.
    import yaml

    def loaded(path):
        return plain(yaml.safe_load(read_text(path)))

    real, full, suites, codex_ci, goreleaser = map(loaded, (RELEASE, FULL, SUITES, CODEX_CI, GORELEASER))
    files, ci = dockerfiles(), ci_build_sources()
    candidate, security = (suites, ci[1]["candidate-image"]), ci[0]["security.yml"]
    for name, reason in [
        ("release.yml", refusal(real, full)),
        ("suites.yml", check_publish_test(suites, full)),
        ("the images the suites run on", check_candidate(*candidate)),
        ("security.yml", check_advisories(security)),
        ("the Dockerfiles", check_apt_layers(files)),
        ("CI's image builds", check_ci_builds(*ci)),
        (".goreleaser.yml", check_goreleaser(goreleaser) or check_ignored(CHECKOUT_WRITES)),
        ("codex-ci.yml", check_rehearsal(codex_ci, real)),
    ]:
        if reason is not None:
            print(f"FAIL: {name}: {reason}")
            return 1

    failures = []
    refused, allowed = graph_fixtures()
    failures += [f"the graph check accepted a fixture: {name}" for name, wf in refused if check_graph(wf) is None]
    if check_graph(allowed) is not None:
        failures.append("the graph check refused an allowed condition")
    failures += documents_accepted("release.yml", real, MUTANTS, lambda wf: refusal(wf, full))
    failures += documents_accepted("suites.yml", suites, SUITES_MUTANTS, lambda wf: check_publish_test(wf, full))
    failures += documents_accepted("the images the suites run on", candidate, CANDIDATE_MUTANTS, lambda mutant: check_candidate(*mutant))
    failures += documents_accepted("security.yml", security, ADVISORIES_MUTANTS, check_advisories)
    failures += documents_accepted("codex-ci.yml", codex_ci, REHEARSAL_MUTANTS, lambda wf: check_rehearsal(wf, real))
    failures += documents_accepted("CI's image builds", ci, CI_BUILD_MUTANTS, lambda mutant: check_ci_builds(*mutant))
    failures += documents_accepted(".goreleaser.yml", goreleaser, GORELEASER_MUTANTS, check_goreleaser)
    # What full.yml runs decides what a release does: a suite taken from it
    # alone is a difference.
    fewer = copy.deepcopy(full)
    fewer["jobs"]["suites"]["strategy"]["matrix"]["include"][0]["suites"] = "workspace"
    if check_suites(real, fewer) is None or check_publish_test(suites, fewer) is None:
        failures.append("a full.yml that runs one suite was accepted")
    # The ignore check's positive control: a tracked source is not ignored.
    if check_ignored(["apps/codex/go.mod"]) is None:
        failures.append("the ignore check reports apps/codex/go.mod as ignored")
    layers = dockerfile_mutants(files)
    for name, mutant in layers:
        if mutant == files:
            failures.append(f"a mutant changed nothing: {name}")
        elif check_apt_layers(mutant) is None:
            failures.append(f"a mutant was accepted: {name}")

    try:
        with open(VECTORS, "rb") as f:
            vector_file = strict_json(f.read())
    except (OSError, ValueError) as e:
        print(f"FAIL: the manifest vectors cannot be read: {e}")
        return 1
    found, vectors, versions = vector_failures(vector_file)
    failures += found
    # Each rule that is not SEMVER, and each vector file that drops or
    # misfiles a vector, is told from the real ones.
    for name, pattern in RULE_MUTANTS:
        if not vector_failures(vector_file, re.compile(pattern))[0]:
            failures.append(f"the vectors accept a rule with {name}")
    file_mutants = vector_mutants(vector_file)
    for name, mutant in file_mutants:
        if mutant == vector_file:
            failures.append(f"a mutant changed nothing: the vector file, {name}")
        elif not vector_failures(mutant)[0]:
            failures.append(f"a mutant of the vector file was accepted: {name}")

    version = real_version()
    found, tags = tag_failures()
    failures += found

    # Each script on its own, and with each of its mutants.
    def held(path, mutants, check):
        script = read_text(path)
        reasons = together(check, [script, *(mutate(script) for _, mutate in mutants)])
        lines = [reasons[0]] if reasons[0] else []
        for (what, mutate), reason in zip(mutants, reasons[1:]):
            if mutate(script) == script:
                lines.append(f"a mutant changed nothing: {path}, {what}")
            elif reason is None:
                lines.append(f"a mutant of {path} was accepted: {what}")
        return lines

    failures += held(SCAFFOLD_SH, SCAFFOLD_MUTANTS, lambda script: scaffold_failure(script, version))
    failures += held(SCHEMA_SH, SCHEMA_MUTANTS, lambda script: manifest_steps_failure({SCHEMA_SH: script}, version))
    failures += held(MANIFEST_SH, MANIFEST_MUTANTS, lambda script: manifest_steps_failure({MANIFEST_SH: script}, version))
    failures += held(RELEASE_SH, RELEASE_SH_MUTANTS, helper_failure)
    failures += held(RELEASE_NOTE_SH, RELEASE_NOTE_MUTANTS, release_note_failure)
    reason = helper_with_cargo(read_text(RELEASE_SH))
    failures += [reason] if reason else []
    found, modes = manifest_mode_failures(version)
    failures += found

    for line in failures:
        print(f"FAIL: {line}")
    if failures:
        return 1
    accepted, no_versions = version_vectors()
    print(
        f"tag pipeline ok: release.yml, suites.yml's publication test, .goreleaser.yml and its rehearsal, CI's image builds and "
        f"the Dockerfiles; the tag check run in {tags} cases, the scaffold and release.sh for {len(accepted)} versions and against "
        f"{len(no_versions)}, release.json made and refused, the release note, and {modes} manifest-mode cases, under {range_locale()}, "
        f"{'with' if shutil.which('cargo') else 'without'} the real cargo; "
        f"{len(refused)} fixtures refused, and mutants: {len(MUTANTS)} of release.yml, {len(SUITES_MUTANTS)} of suites.yml, {len(CANDIDATE_MUTANTS)} of the images it runs on, {len(ADVISORIES_MUTANTS)} of security.yml, "
        f"{len(REHEARSAL_MUTANTS)} of codex-ci.yml, {len(CI_BUILD_MUTANTS)} of CI's image builds, {len(GORELEASER_MUTANTS)} of .goreleaser.yml, "
        f"{len(layers)} of the Dockerfiles, {len(VERSION_SH_MUTANTS)} of version.sh, {len(SCAFFOLD_MUTANTS)} of scaffold.sh, "
        f"{len(SCHEMA_MUTANTS)} of schema.sh, {len(MANIFEST_MUTANTS)} of manifest.sh, {len(RELEASE_SH_MUTANTS)} of release.sh and "
        f"{len(RELEASE_NOTE_MUTANTS)} of release-note.sh; {vectors} manifest vectors and {versions} versions held to the rule, which "
        f"{len(RULE_MUTANTS)} other rules and {len(file_mutants)} mutants of the vector file fail"
    )
    return 0


def main(argv):
    if argv:
        return manifest_mode(argv)
    try:
        return graph_mode()
    finally:
        for path in _SCRATCH:
            shutil.rmtree(path, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
