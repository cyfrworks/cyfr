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
# push does; the builds push by digest alone, what no tag names. What is made of
# the release goes into a draft, and one job shows it, once every other that has
# a part in it is done, and does nothing else (check_shown_once). The suites it calls are full.yml's, word
# for word and machine for machine, on the images the builds pushed. It can
# neither be cancelled nor let a failure pass, reads no secret but the token
# GitHub makes for the run and those it hands to the desktop app's workflow,
# and grants each job only what it needs.
#
# The jobs: each is exactly the data below (JOBS): its needs, its
# permissions, its machines and its steps in their order, each by its action
# or its whole script and everything it is given. So a step added, dropped,
# moved, made conditional or let fail is refused, and what the data says is
# what is held: an image is built once for each architecture on that
# architecture's own runner, from no cache, with max-mode provenance, and
# neither the scanner nor what compiles the CLI is of a cache either; the
# image is pushed by its digest, and what that digest pulls is scanned, which
# fails on a finding, and started; only then is the digest handed on. The
# hosting machine's image is built on the home's of its architecture by the
# digest this run pushed. The merge takes its image's two digests by the
# numbers of what the builds of this run handed on, which no other job can give
# to a digest of its own, and attests what it printed; the CLI release packs the scaffold and
# writes release.json from the merged digests, validates it, signs it and
# then runs GoReleaser, which makes a draft of it; the attestation and the
# provenance of its checksums go into that, and only then is it shown. What its
# images are called comes after, from the release itself (names.yml, which is
# exactly NAMES below). tests/ci-release-cut-test.py runs those jobs and cuts them
# off at every write, and tests/ci-release-proofs-test.py has the proofs' own
# verifiers look.
#
# The desktop app (desktop.yml): Apple's keys are read in one step of one job
# (mac-sign), and the certificate in one of another before it (mac-key), which
# says who signs and signs nothing. Both are held line by line, as the one that
# checks what was signed and the last one, which takes every system's packages,
# are. No other line of that workflow, and no other workflow, reads a signing key,
# has the environment `signing`, or is given every secret at once; but two jobs of
# release.yml's: the one that signs what the app updates by, once every check of
# the release has passed, and the one that asks the profile how long it lasts. Two
# workflows call this one, and hand it these secrets by their names and no other. A package is asked for by the number of the artifact that was made of
# it, and goes on only once its check passed.
#
# Beside it: that each job of suites.yml that runs an image of this tree's
# runs the one release.yml pushed when it is a release's, by the artifact the
# merge reads too (.github/actions/candidate-image), and builds none; that
# the desktop app's job tries the app's windows and runs its proof, and fails
# with either;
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
# tree with a stand-in `docker`, scripts/release/scaffold.sh,
# scripts/release/bump.sh and scripts/release.sh for each of the vectors'
# versions, the two latter in disposable repositories, and check the
# manifest's rules and SEMVER against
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
NAMES_YML = os.path.join(WORKFLOWS, "names.yml")
FULL = os.path.join(WORKFLOWS, "full.yml")
SUITES = os.path.join(WORKFLOWS, "suites.yml")
CODEX_CI = os.path.join(WORKFLOWS, "codex-ci.yml")
DESKTOP_YML = os.path.join(WORKFLOWS, "desktop.yml")
ACTIONS = os.path.join(ROOT, ".github", "actions")
IMAGE_BUILD = "./.github/actions/image-build"
CANDIDATE = "./.github/actions/candidate-image"
GORELEASER = os.path.join(ROOT, "apps", "codex", ".goreleaser.yml")
COMPOSE = os.path.join(ROOT, "docker-compose.yml")
CARGO_TOML = "Cargo.toml"
VERSION_SH = os.path.join("scripts", "release", "version.sh")
SCAFFOLD_SH = os.path.join("scripts", "release", "scaffold.sh")
SCHEMA_SH = os.path.join("scripts", "release", "schema.sh")
APP_PY = os.path.join("scripts", "release", "app.py")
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
# The job that asks how long what signs the app for macOS lasts.
ASKS = "signer"
COMMIT_RUN = 'scripts/ci/release-commit.sh "$GITHUB_SHA"'
# The release job asks it again right before the first thing that is public,
# for GitHub keeps the tag check's answer when a run's failed jobs are run
# again, and scripts/release/publish.py does as it shows the release.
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
NOTE_WRITE_RUN = """set -euo pipefail
scripts/ci/release-note.sh "$GITHUB_REF_NAME" "$GITHUB_SHA" "$RUNNER_TEMP/release/notes.md"
{ echo; python3 -I scripts/release/app.py note "$RUNNER_TEMP/release/app"; } >> "$RUNNER_TEMP/release/notes.md"
"""
# The desktop app: that there is one to release, before anything is built, and
# that what was signed of it is what a release has. Each says for itself that it
# is of a release, whose key no test key is taken for.
OF_A_RELEASE = {"FOR_RELEASE": "true"}
THERE_IS_AN_APP = {"id": "app", "env": OF_A_RELEASE, "run": 'set -euo pipefail\npython3 -I scripts/release/app.py systems | tee -a "$GITHUB_OUTPUT"\n'}
APP_HELD = {"env": OF_A_RELEASE, "run": 'python3 -I scripts/release/app.py held "$RUNNER_TEMP/release/app"'}
# What signs the desktop app for macOS, which its workflow alone reads, each by its
# name, and the team's ID, which is public: it stands in every signature.
PROFILE = "APPLE_PROVISIONING_PROFILE"
APPLE = ["APPLE_CERTIFICATE", "APPLE_CERTIFICATE_PASSWORD", PROFILE, "APPLE_API_KEY", "APPLE_API_KEY_ID", "APPLE_API_ISSUER"]
TEAM = "APPLE_TEAM_ID"
HANDED = {name: "${{ secrets." + name + " }}" for name in (*APPLE, TEAM)}
# What signs it for macOS has to last beyond the release. Its profile says that of
# both, and is asked in one step, by a job that has nothing else.
IT_LASTS = {"if": "needs.version.outputs.macos != '[]'", "env": {**OF_A_RELEASE, PROFILE: HANDED[PROFILE]},
            "run": "python3 -I apps/prism/package/mac/passkeys.py lasts"}
# What signs an update of it, for the one job of a release that does.
UPDATES_KEY = {"UPDATES_KEY": "${{ secrets.UPDATES_KEY }}"}
# The schema's archive, of the image that the release publishes and the
# fingerprint release.json has, before anything is signed.
SCHEMA_RUN = """set -euo pipefail
cyfr=$(cat "$RUNNER_TEMP/merged/cyfr/digest")
schema=$(jq -r .schema_fingerprint "$RUNNER_TEMP/release/release.json")
python3 -I scripts/release/schema-archive.py make . "$GITHUB_REF_NAME" "$REGISTRY/cyfr@$cyfr" "$schema" "$RUNNER_TEMP/release/cyfr-schema.tar.gz"
"""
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
# The upgrade layer's cache key: the archive's (scripts/apt-key.sh), read on
# every run that builds the Locus image, which alone holds Debian's packages.
IS_LOCUS = "matrix.image == 'cyfr-locus'"
APT_KEY_RUN = 'apt_key=$(scripts/apt-key.sh)\necho "key=$apt_key" >> "$GITHUB_OUTPUT"\n'
PUSHED = "${{ env.REGISTRY }}/${{ matrix.image }}"
# Pushed by digest alone: no tag, cache or second destination beside it.
BUILD_OUTPUTS = f"type=image,name={PUSHED},push-by-digest=true,name-canonical=true,push=true"
# What the scan and the start are of: the image that digest pulls, by the name
# it has here alone.
PULLED = "cyfr-pushed/${{ matrix.image }}:${{ matrix.arch }}"

CHECKOUT = {"uses": "actions/checkout"}
# BuildKit itself, by the digest .github/buildkit/Dockerfile names.
BUILDKIT_RUN = 'buildkit=$(scripts/ci/buildkit.sh)\necho "image=$buildkit" >> "$GITHUB_OUTPUT"\n'
BUILDKIT = {"id": "buildkit", "run": BUILDKIT_RUN}
BUILDX = {"uses": "docker/setup-buildx-action", "with": {"driver-opts": "image=${{ steps.buildkit.outputs.image }}"}}
LOGIN = {"uses": "docker/login-action", "with": {
    "registry": "ghcr.io", "username": "${{ github.actor }}", "password": "${{ secrets.GITHUB_TOKEN }}"}}
SCAN = {"uses": "aquasecurity/trivy-action", "env": {"TRIVY_IMAGE_SRC": "docker"}, "with": {
    "version": "v0.77.0", "cache": False, "image-ref": PULLED, "format": "table", "exit-code": "1", "severity": "CRITICAL,HIGH",
    "ignore-unfixed": True, "trivyignores": ".trivyignore.yaml"}}
# Before anything of a release is signed, and for a candidate as well: each
# image is had by whoever is signed in nowhere.
ANYBODY = {"env": {"IMAGE": "${{ matrix.image }}", "DIGEST": "${{ steps.build.outputs.digest }}", "ARCH": "${{ matrix.arch }}"},
           "run": 'python3 -I scripts/release/publish.py pulls "$IMAGE" "$DIGEST" "linux/$ARCH"'}
ANYBODY_BOTH = {"env": {"IMAGE": "${{ matrix.image }}", "DIGEST": "${{ steps.manifest.outputs.digest }}"},
                "run": 'python3 -I scripts/release/publish.py pulls "$IMAGE" "$DIGEST" linux/amd64 linux/arm64'}
PULL = {"env": {"PUSHED": PUSHED, "DIGEST": "${{ steps.build.outputs.digest }}", "SET_OUT": PULLED},
        "run": 'scripts/ci/candidate-image.sh "$PUSHED" "$DIGEST" "$SET_OUT"'}
BOOTS = {"env": {"IMAGE": "${{ matrix.image }}", "SET_OUT": PULLED}, "run": 'scripts/ci/image-boots.sh "$IMAGE" "$SET_OUT"'}
NAMESAKES = {"if": IS_LOCUS, "env": {"SET_OUT": PULLED},
             "run": 'python3 tests/locus-backends-image/kept_home.py --namesakes "$SET_OUT"'}
RECORD = {"env": {"PUSHED": PUSHED, "DIGEST": "${{ steps.build.outputs.digest }}", "ARCH": "${{ matrix.arch }}"},
          "run": 'mkdir -p digest\necho "$DIGEST" > "digest/$ARCH"\necho "- $ARCH: \\`$PUSHED@$DIGEST\\`" >> "$GITHUB_STEP_SUMMARY"\n'}


# What a later job reads is there for as long as GitHub lets a run's failed
# jobs be run again.
def artifact_up(name, path, **more):
    return {"uses": "actions/upload-artifact", "with": {
        "name": name, "path": path, "if-no-files-found": "error", "retention-days": 30, **more}}


def artifact_down(name, path):
    return {"uses": "actions/download-artifact", "with": {"name": name, "path": path}}


def by_number(ids, path):
    """What a later job is handed: the very artifacts another made."""
    return {"uses": "actions/download-artifact", "with": {"artifact-ids": ids, "path": path, "merge-multiple": True}}


def build(**given):
    return {"id": "build", "uses": "docker/build-push-action", "with": {
        "context": ".", "platforms": "linux/${{ matrix.arch }}", "provenance": "mode=max", "outputs": BUILD_OUTPUTS, **given}}


def handed(**when):
    """A matrix job's numbers of what it handed on, each given by the one job WHEN names."""
    return {name.replace("_", "-"): f"${{{{ {its} && steps.handed.outputs.artifact-id || '' }}}}" for name, its in when.items()}


def built(image, arch):
    """The number of the digest that this run pushed of an image, whichever job builds it."""
    return "${{ " + " || ".join(f"needs.{job}.outputs[format('{image}-{arch}', matrix.image)]" for job in ("images", "hosting")) + " }}"


HAND_ON = {"id": "handed", **artifact_up("digest-${{ matrix.image }}-${{ matrix.arch }}", "digest/${{ matrix.arch }}")}
# The merge hands its printed digest to the CLI release.
RECORD_RUN = 'mkdir -p merged\necho "$DIGEST" > merged/digest\n'
MERGE_RUN = (
    'digest=$(scripts/ci/merge-image.sh "$IMAGE" "$(cat digests/amd64)" "$(cat digests/arm64)")\n'
    'echo "digest=$digest" >> "$GITHUB_OUTPUT"\n'
)
# The CLI release's manifest steps, in this order: the scaffold pinned to
# the merged digests, release.json written once, checked, then signed.
# release.json and its bundle live outside the checkout, in
# $RUNNER_TEMP/release, which GoReleaser's step names to .goreleaser.yml.
# Both signatures run through scripts/ci/retry.sh: a keyless signing is
# safe to repeat, and a transparency log too slow to answer fails one run.
SCAFFOLD_GLOB = "cyfr-scaffold.tar.gz"
APP_GLOBS = ["{{ .Env.RELEASE_MANIFEST_DIR }}/app/CYFR-*", "{{ .Env.RELEASE_MANIFEST_DIR }}/app/latest.json"]
PRISM_KERNEL_GLOB = "{{ .Env.RELEASE_MANIFEST_DIR }}/prism-kernel.js"
SCHEMA_GLOB = "{{ .Env.RELEASE_MANIFEST_DIR }}/cyfr-schema.tar.gz"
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
# The draft (scripts/release/publish.py): what an earlier run left is removed
# before it is made, its attestation and provenance are added, and it is shown.
MAY_WRITE = {"GH_TOKEN": "${{ github.token }}"}
CLEAR = {"env": MAY_WRITE, "run": 'python3 -I scripts/release/publish.py clear "$GITHUB_REF_NAME" "$GITHUB_SHA"'}
COMPLETE = {"env": MAY_WRITE, "run": 'python3 -I scripts/release/publish.py add "$GITHUB_REF_NAME" "$GITHUB_SHA" "$RUNNER_TEMP"/last/*'}
GONE = {"if": "failure() && steps.provenance.outcome == 'failure'",
        "run": 'echo "::error::the run keeps the provenance for five days. Where it is older, run all of its jobs again (gh run rerun), and not the failed ones alone: that makes it anew"\n'}
SHOW = {"env": MAY_WRITE, "run": 'python3 -I scripts/release/publish.py publish "$GITHUB_REF_NAME" "$GITHUB_SHA" "$RUNNER_TEMP/proved/proved-against"'}
SUMS = "${{ runner.temp }}/checksums.txt"
ATTESTATION = SUMS + ".attestation.json"
HASH_RUN = 'hashes=$(base64 -w0 < "$RUNNER_TEMP/checksums.txt")\necho "hashes=$hashes" >> "$GITHUB_OUTPUT"\n'
GORELEASER_STEP = {"uses": "goreleaser/goreleaser-action", "with": {
    "version": "v2.20.4", "args": "release --clean --release-notes ${{ runner.temp }}/release/notes.md", "workdir": "apps/codex"},
    "env": {"GITHUB_TOKEN": "${{ secrets.GITHUB_TOKEN }}", "RELEASE_MANIFEST_DIR": "${{ runner.temp }}/release"}}
# Tag-pinned on purpose: the SLSA verifier resolves the reusable builder by
# its release tag.
PROVENANCE = "slsa-framework/slsa-github-generator/.github/workflows/generator_generic_slsa3.yml@v2.1.0"


# And whether the release that the suites were proved against is still the last
# one: GitHub keeps the suites' answer too.
STILL_LAST = {"env": {"GH_TOKEN": "${{ github.token }}"},
              "run": 'scripts/ci/proved-against.sh "$GITHUB_REF_NAME" "$RUNNER_TEMP/proved/proved-against"'}


def on_a_runner(needs, permissions, steps, runs_on="ubuntu-latest", when=HERE, **more):
    return {**({"needs": needs} if needs else {}), "if": when, "permissions": permissions, "runs-on": runs_on, **more, "steps": steps}


# Every job but the suites, which are full.yml's (check_suites): exactly
# these and what is in each, its bound in minutes apart. A step is without
# its name, and its action without the commit it is pinned to.
JOBS = {
    **{name: {"if": HERE, "uses": f"./.github/workflows/{name}.yml"} for name in CHECKS if name != "suites"},
    TAG_JOB: on_a_runner([], {**READS, "actions": "read"}, [
        {**CHECKOUT, "with": {"fetch-depth": 0}}, MAY_RELEASE,
        {"id": "version", "run": TAG_RUN}, {"if": "github.event_name == 'push'", "run": NOTE_CHECK_RUN}, THERE_IS_AN_APP,
    ], outputs={"version": "${{ steps.version.outputs.version }}", "macos": "${{ steps.app.outputs.macos }}"}),
    # Once the commit is known to be main's, and not before, a job has Apple's word.
    ASKS: on_a_runner([TAG_JOB], READS, [CHECKOUT, IT_LASTS], environment="signing"),
    "app": {"if": HERE, "needs": [TAG_JOB, ASKS], "uses": "./.github/workflows/desktop.yml", "with": {"release": True}, "secrets": HANDED},
    "images": on_a_runner([TAG_JOB, ASKS], {"contents": "read", "packages": "write"}, [
        CHECKOUT, {"run": "scripts/ci/apparmor-profile.sh"}, BUILDKIT, BUILDX, LOGIN,
        {"id": "apt-key", "if": IS_LOCUS, "run": APT_KEY_RUN},
        build(file="${{ matrix.file }}", **{
            "build-args": "${{ " + IS_LOCUS + " && format('APT_REFRESH={0}', steps.apt-key.outputs.key) || '' }}"}),
        ANYBODY, PULL, SCAN, BOOTS, NAMESAKES, RECORD, HAND_ON,
    ], "${{ matrix.runner }}", strategy={"matrix": {
        "image": list(IMAGES), "arch": ARCHES, "include": MACHINES + [{"image": i, "file": f} for i, f in IMAGES.items()]}},
        outputs=handed(**{f"{i}-{a}": f"matrix.image == '{i}' && matrix.arch == '{a}'" for i in IMAGES for a in ARCHES})),
    "hosting": on_a_runner([TAG_JOB, "images"], {"contents": "read", "packages": "write"}, [
        CHECKOUT, BUILDKIT, BUILDX, LOGIN,
        by_number("${{ needs.images.outputs[format('cyfr-{0}', matrix.arch)] }}", "home"),
        {"id": "home", "env": {"ARCH": "${{ matrix.arch }}"},
         "run": 'digest=$(cat "home/$ARCH")\necho "digest=$digest" >> "$GITHUB_OUTPUT"\n'},
        build(file="scripts/release/enterprise.Dockerfile", **{
            "build-contexts": "hosting=enterprise",
            "build-args": "CYFR=${{ env.REGISTRY }}/cyfr@${{ steps.home.outputs.digest }}\nVERSION=${{ needs.version.outputs.version }}\n"}),
        ANYBODY, PULL, SCAN, BOOTS, RECORD, HAND_ON,
    ], "${{ matrix.runner }}", strategy={"matrix": {"image": [ENTERPRISE], "arch": ARCHES, "include": MACHINES}},
        outputs=handed(**{f"{ENTERPRISE}-{a}": f"matrix.arch == '{a}'" for a in ARCHES})),
    # What an update of the app is, signed once every check has passed, on a
    # machine that compiles and opens nothing. A candidate's is signed too, so
    # that the key is tried before a tag, and handed to nobody.
    "updates": on_a_runner(["app", *CHECKS], READS, [
        CHECKOUT, by_number("${{ needs.app.outputs.packages }}", "app"),
        {"env": {**OF_A_RELEASE, **UPDATES_KEY}, "run": "set -euo pipefail\npython3 -I scripts/release/app.py sign app\npython3 -I scripts/release/app.py held app\n"},
        {"id": "app", "if": "github.event_name == 'push'", **artifact_up("app", "app/*")},
    ], environment="signing", outputs={"app": "${{ steps.app.outputs.artifact-id }}"}),
    "merge": on_a_runner(["images", "hosting", "updates", *CHECKS], {
        "contents": "read", "packages": "write", "id-token": "write", "attestations": "write"}, [
        CHECKOUT, LOGIN,
        *[by_number(built("{0}", arch), "digests") for arch in ARCHES],
        {"id": "manifest", "env": {"IMAGE": PUSHED}, "run": MERGE_RUN}, ANYBODY_BOTH,
        {"uses": "actions/attest-build-provenance", "with": {
            "subject-name": PUSHED, "subject-digest": "${{ steps.manifest.outputs.digest }}", "push-to-registry": True}},
        {"env": {"DIGEST": "${{ steps.manifest.outputs.digest }}"}, "run": RECORD_RUN},
        {"id": "handed", **artifact_up("merged-${{ matrix.image }}", "merged/digest")},
    ], when=FOR_A_TAG, strategy={"matrix": {"image": ["cyfr", ENTERPRISE, "cyfr-locus"]}},
        outputs=handed(**{i: f"matrix.image == '{i}'" for i in ("cyfr", ENTERPRISE, "cyfr-locus")})),
    "release": on_a_runner([TAG_JOB, "merge", "updates", *CHECKS], {
        "actions": "read", "contents": "write", "id-token": "write", "packages": "read"}, [
        {**CHECKOUT, "with": {"fetch-depth": 0}}, LOGIN,
        {"uses": "actions/setup-go", "with": {"go-version-file": "apps/codex/go.mod", "cache": False}},
        {"uses": "sigstore/cosign-installer", "with": {"cosign-release": "v3.1.7"}},
        *[by_number("${{ needs.merge.outputs." + image + " }}", "${{ runner.temp }}/merged/" + image) for image in ("cyfr", ENTERPRISE, "cyfr-locus")],
        artifact_down("proved-against", "${{ runner.temp }}/proved"), by_number("${{ needs.updates.outputs.app }}", "${{ runner.temp }}/release/app"),
        {"run": SCAFFOLD_RUN}, {"run": MANIFEST_RUN}, {"run": VALIDATE_RUN}, {"run": SCHEMA_RUN}, APP_HELD, MAY_RELEASE, STILL_LAST, {"run": SIGN_RUN}, {"run": NOTE_WRITE_RUN},
        {"run": PRISM_KERNEL_RUN}, CLEAR, GORELEASER_STEP, artifact_up("checksums", "apps/codex/dist/checksums.txt", overwrite=True),
    ], when=FOR_A_TAG),
    "attest": on_a_runner(["release", *CHECKS], {"contents": "read", "id-token": "write", "attestations": "write"}, [
        artifact_down("checksums", "${{ runner.temp }}"),
        {"id": "attestation", "uses": "actions/attest-build-provenance", "with": {"subject-path": SUMS}},
        {"env": {"BUNDLE": "${{ steps.attestation.outputs.bundle-path }}"}, "run": 'cp "$BUNDLE" "$RUNNER_TEMP/checksums.txt.attestation.json"'},
        artifact_up("attestation", ATTESTATION, overwrite=True),
        {"id": "hash", "run": HASH_RUN},
    ], when=FOR_A_TAG, outputs={"hashes": "${{ steps.hash.outputs.hashes }}"}),
    "provenance": {
        "if": FOR_A_TAG, "needs": ["attest", *CHECKS],
        "permissions": {"actions": "read", "id-token": "write", "contents": "write"}, "uses": PROVENANCE,
        "with": {"base64-subjects": "${{ needs.attest.outputs.hashes }}", "upload-assets": False}},
    "complete": on_a_runner(["release", "attest", "provenance", *CHECKS], {"contents": "write"}, [
        CHECKOUT, artifact_down("attestation", "${{ runner.temp }}/last"),
        {"id": "provenance", **artifact_down("${{ needs.provenance.outputs.provenance-name }}", "${{ runner.temp }}/last")}, GONE, COMPLETE,
    ], when=FOR_A_TAG),
    "publish": on_a_runner(["release", "complete", *CHECKS], {"actions": "read", "contents": "write"}, [
        {**CHECKOUT, "with": {"fetch-depth": 0}},
        {"uses": "actions/setup-go", "with": {"go-version-file": "apps/codex/go.mod", "cache": False}},
        artifact_down("proved-against", "${{ runner.temp }}/proved"), SHOW,
    ], when=FOR_A_TAG),
    # A name leads to an image before a release that is not there, were it given
    # any sooner.
    "names": {"if": FOR_A_TAG, "needs": ["publish", *CHECKS], "permissions": {"contents": "read", "packages": "write"},
              "uses": "./.github/workflows/names.yml", "with": {"version": "${{ github.ref_name }}"}},
}
# What gives the names, by a release that is out and by nothing of a run's.
A_VERSION = {"type": "string", "required": True}
NAMES = {
    "name": "Image names",
    "on": {"workflow_call": {"inputs": {"version": A_VERSION}},
           "workflow_dispatch": {"inputs": {"version": {**A_VERSION, "description": "The version of a release that is out"}}}},
    "permissions": READS,
    "jobs": {"names": on_a_runner([], {"contents": "read", "packages": "write"}, [
        CHECKOUT, {"uses": "actions/setup-go", "with": {"go-version-file": "apps/codex/go.mod", "cache": False}}, LOGIN,
        {"env": {**MAY_WRITE, "VERSION": "${{ inputs.version }}"}, "run": 'python3 -I scripts/release/publish.py names "$VERSION"'},
    ], concurrency={"group": "image-names", "cancel-in-progress": False})},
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
# home's image as the job home-image built it, Locus's built here, and the
# hosting machine's made here on the home's.
IN_ITS_PLACE = {
    "cyfr:ci": {"if": NO_CANDIDATE, "uses": "./.github/actions/built-image", "with": {"image": "cyfr", "tag": "cyfr:ci"}},
    "cyfr-locus:ci": {"if": NO_CANDIDATE, "uses": IMAGE_BUILD, "with": {"image": "locus", "write": "false"}},
    "cyfr-enterprise:ci": {"if": NO_CANDIDATE, "run": "scripts/release/hosting-image.sh cyfr:ci cyfr-enterprise:ci"}}
BUILDS_THE_HOME = {"if": NO_CANDIDATE, "uses": IMAGE_BUILD, "with": {"image": "cyfr", "write": "false"}}
TAKES_THE_RUNNER = {"if": CANDIDATE_ALONE, "run": "scripts/runner.sh take cyfr-locus:ci"}
# Which images each job of suites.yml runs in a release. One that is not here
# runs none: it is of sources, or of what no image holds.
HOME, LOCUS, HOSTS = "cyfr:ci", "cyfr-locus:ci", "cyfr-enterprise:ci"
RUNS = {
    **dict.fromkeys(["stack", "custody", "link", "compose-core-a", "compose-core-b", "slice", "desktop", "teller", "shared-thread",
                     "chat", "card", "consent", "real-programs"], {HOME}),
    **dict.fromkeys(["locus-bins", "locus", "builder", "backends-core", "backends-drivers", "backends-machine"], {LOCUS}),
    **dict.fromkeys(["locus-home", "compose-locus", "backends-e2e", "update"], {HOME, LOCUS}),
    "hosting": {HOME, HOSTS}, "homes": {HOSTS}}
# The proofs of the hosting daemon, and where each runs. One that is not given a
# hosting machine's image makes a daemon of its own (tests/multi-home-smoke/hosted.sh).
HOSTING_PROOFS = {
    "tests/release-boot/enterprise.sh": "hosting", "tests/release-boot/enterprise-image.sh": "hosting",
    "tests/multi-home-smoke/run.sh": "homes"}
# The desktop app, whole. What a page is kept from by the windows that the app
# makes is tried on Linux here and nowhere else: `cargo test` passes it over
# there (apps/prism/shell/tests/wall), and says so to nobody who looks for it.
DESKTOP_TEST = {"env": {"RELEASE_BOOT_IMAGE": HOME}, "run": """\
sudo sysctl --quiet kernel.apparmor_restrict_unprivileged_userns=0
tests/prism-app-proof/tries.sh
node tests/prism-app-proof/proof.mjs packages/ours.deb packages "$RUNNER_TEMP/pictures" --x11
"""}
# The same by somebody new, whose account the app makes. The package is made for
# this alone, with a passkey of the proof's own in it (tests/prism-app-proof/newcomer).
NEWCOMER_TEST = {"env": {"RELEASE_BOOT_IMAGE": HOME},
                 "run": 'node tests/prism-app-proof/newcomer.mjs packages/newcomer.deb "$RUNNER_TEMP/pictures/newcomer" --x11'}
RUNS_NONE = {
    "workspace", "workspace-tests", "parts", "prism-native", "prism-native-documents", "prism-native-desktop", "prism-native-systems", "enterprise", "enterprise-moves", "keeper", "home-image", "runner", "runner-release",
    "test-programs", "directlaunch", "directlaunch-builds", "seed", "tooling", "tooling-host", "codex", "hostd", "harness",
    "rings", "update-plan",
    # These two build an older commit's, which is no release's.
    "update-old-home", "update-old-locus"}
# What the update proof wrote down of the last release, which the release job
# reads: once it held, and from the last time that it was run.
PROVED_AGAINST = {"uses": "actions/upload-artifact", "with": {
    "name": "proved-against", "path": "${{ runner.temp }}/proved-against", "if-no-files-found": "error",
    "retention-days": "${{ inputs.candidate && 30 || 1 }}", "overwrite": True}}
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
            if (step.get("uses") in (IMAGE_BUILD, IN_ITS_PLACE[HOME]["uses"], CANDIDATE) or step.get("if") == NO_CANDIDATE
                    or "hosting-image.sh" in str(step.get("run"))):
                if name in RUNS_NONE:
                    if name.startswith("update-old-") or step == BUILDS_THE_HOME or name == "home-image" and step.get("if") == NO_CANDIDATE:
                        continue
                    return f"suites.yml's {name} sets out an image, and RUNS has none for it: {step}"
                tag = next((tag for tag, there in IN_ITS_PLACE.items() if step == there), None)
                if tag is not None and steps[i + 1 : i + 2] == [SET_OUT[tag]] or step in SET_OUT.values():
                    continue
                # The home's is there for the hosting machine's to be made on.
                if tag == HOME and HOME not in RUNS[name] and steps[i + 1 : i + 2] == [IN_ITS_PLACE[HOSTS]]:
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
    proofs = [(proof, name, (step.get("env") or {}).get("HOSTED_IMAGE")) for proof in HOSTING_PROOFS
              for name, job in suites["jobs"].items() for step in job.get("steps", []) if proof in str(step.get("run"))]
    if proofs != [(proof, name, HOSTS) for proof, name in HOSTING_PROOFS.items()]:
        return f"suites.yml proves the hosting daemon by {proofs}, not each of {sorted(HOSTING_PROOFS)} once, on {HOSTS}"
    desktop = suites["jobs"]["desktop"]
    app = [{k: v for k, v in step.items() if k != "name"} for step in desktop["steps"] if str(step.get("name", "")).startswith("Test")]
    if app != [DESKTOP_TEST, NEWCOMER_TEST] or {"defaults", "continue-on-error", "strategy"} & set(desktop) or desktop.get("if") != "contains(format(' {0} ', inputs.suites), ' desktop ')":
        return f"suites.yml's desktop tests the app by {app}, not by its windows' tries, its proof and somebody new, each with a failure that counts"
    its = [{k: v for k, v in step.items() if k != "name"} for step in suites["jobs"]["update"]["steps"]]
    reason = len(its) < 2 or '--record "$RUNNER_TEMP/proved-against"' not in str(its[-2].get("run")) or step_differs(its[-1], PROVED_AGAINST)
    if reason:
        return f"suites.yml's update does not end by handing on which release it was proved against: {reason}"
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


def check_names(names):
    rest, want = ({"on" if key is True else key: value for key, value in its.items() if key != "jobs"} for its in (names, NAMES))
    if rest != want:
        return f"the workflow has {apart(rest, want)}"
    if set(names["jobs"]) != set(NAMES["jobs"]):
        return f"the jobs are {sorted(names['jobs'])}"
    return check_job("names", names["jobs"]["names"], NAMES["jobs"]["names"])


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


# The one secret a job here reads is the token GitHub makes for the run, by its
# name, but for two: the job that signs the app's updates has their key in one
# step, and the one that asks how long the app's signer lasts has Apple's profile
# in one, which signs nothing. The desktop app's workflow alone is handed any, each
# by its name. An
# index into the secrets context is the same read under a spelling SECRET_REF
# does not see, and `inherit` passes every one on.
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


def check_tokens(wf):
    for j, job in wf["jobs"].items():
        if "secrets" in job and (j != "app" or job["secrets"] != HANDED):
            return f"{j} passes secrets on"
    signed = asked = 0
    for path, text in strings_in(wf):
        where = "/".join(str(p) for p in path)
        if SECRET_INDEX.search(text):
            return f"release.yml reads a secret by index at {where}, not by its name"
        for name in SECRET_REF.findall(text):
            if path[:3] == ("jobs", "updates", "steps") and path[4:] == ("env", "UPDATES_KEY") and text == UPDATES_KEY["UPDATES_KEY"]:
                signed += 1
            elif path[:3] == ("jobs", ASKS, "steps") and path[4:] == ("env", PROFILE) and text == HANDED[PROFILE]:
                asked += 1
            elif name != "GITHUB_TOKEN" and path[:3] != ("jobs", "app", "secrets"):
                return f"release.yml reads the secret {name} at {where}"
    if signed > 1:
        return "release.yml gives the key of the app's updates to more than one step"
    if asked > 1:
        return f"release.yml gives {PROFILE} to more than one step"
    return None


# --- the desktop app ---

# Which key the app trusts for its updates and which systems it is made for, how
# long what a later job reads is there, and what the name of one that is no
# release's ends in.
DESKTOP_ENV = {"CARGO_INCREMENTAL": 0, "CARGO_TERM_COLOR": "never",
               "FOR_RELEASE": "${{ inputs.release || false }}", "KEPT_DAYS": "${{ inputs.release && github.event_name == 'push' && 30 || 1 }}",
               "A_TEST": "${{ !inputs.release && '-test' || '' }}"}
KEPT = "${{ env.KEPT_DAYS }}"
DESKTOP = {
    "name": "Desktop app",
    "on": {"workflow_dispatch": None, "workflow_call": {
        "inputs": {"release": {"description": "Whether it is a release's", "type": "boolean", "default": False}},
        "secrets": {name: {"required": True} for name in HANDED},
        "outputs": {"packages": {"description": "The number of the artifact that has every package", "value": "${{ jobs.packages.outputs.packages }}"}}}},
    "permissions": READS,
    "concurrency": {"group": "desktop-${{ github.workflow }}-${{ github.ref }}", "cancel-in-progress": "${{ !inputs.release }}"},
    "env": DESKTOP_ENV,
}
# What was reviewed: main, and a tag in a release alone, whose first job found its
# commit in main. By hand it is started for main.
REVIEWED = "github.ref == 'refs/heads/main' || inputs.release && startsWith(github.ref, 'refs/tags/')"
BARE_CHECKOUT = {**CHECKOUT, "with": {"persist-credentials": False}}


def handed_on(step, name, path):
    return {"id": step, "uses": "actions/upload-artifact", "with": {"name": name, "path": path, "if-no-files-found": "error", "retention-days": KEPT}}


# Every check says itself that it passed, but one of a system that was not made:
# a check that is cut off by its bound is cancelled, and has not failed.
CHECKED = [f"(needs.web.outputs.{kind} == '[]' || needs.{its}-check.result == 'success' && needs.{its}-proof.result == 'success')" for kind, its in (
    ("macos", "mac"), ("windows", "windows"), ("linux", "linux"))]
# The job that says who signs for macOS, the one that signs, the one that checks
# what it signed, and the one that takes every system's packages: exactly these
# and what is in each.
DESKTOP_JOBS = {
    "mac-key": {
        "needs": "web", "if": f"needs.web.outputs.macos != '[]' && ({REVIEWED})", "environment": "signing", "runs-on": "macos-26", "steps": [
            BARE_CHECKOUT,
            {"env": {name: HANDED[name] for name in APPLE[:3]}, "run": "apps/prism/package/mac/package.sh key"}]},
    "mac-sign": {
        "needs": "mac-compile", "if": REVIEWED, "environment": "signing", "runs-on": "macos-26",
        "outputs": {"package": "${{ steps.package.outputs.artifact-id }}"}, "steps": [
            BARE_CHECKOUT, {"uses": "actions/download-artifact", "with": {"name": "unsigned-macos-arm64"}},
            {"env": {"SHA256": "${{ needs.mac-compile.outputs.sha256 }}"}, "run": 'shasum -a 256 -c <<<"$SHA256  CYFR.app.tar"'},
            {"env": {name: HANDED[name] for name in APPLE},
             "run": "set -euo pipefail\nread -r image < <(python3 -I scripts/release/app.py names macos-arm64)\n"
                    'apps/prism/package/mac/package.sh CYFR.app.tar "package/$image"\n'},
            handed_on("package", "cyfr-macos-arm64${{ env.A_TEST }}", "package/*")]},
    "mac-check": {
        "needs": "mac-sign", "runs-on": "macos-26", "steps": [
            BARE_CHECKOUT, by_number("${{ needs.mac-sign.outputs.package }}", "package"),
            {"env": {TEAM: HANDED[TEAM]},
             "run": 'set -euo pipefail\napps/prism/package/mac/check.sh package/*.dmg "$APPLE_TEAM_ID"\n'
                    'shasum -a 256 package/*.dmg | tee -a "$GITHUB_STEP_SUMMARY"\n'}]},
    "packages": {
        "needs": ["web", "mac-sign", "mac-check", "mac-proof", "windows-sign", "windows-check", "windows-proof", "linux-package", "linux-check", "linux-proof"],
        "if": " && ".join(["!cancelled()", *CHECKED, f"({REVIEWED})"]), "runs-on": "ubuntu-24.04",
        "outputs": {"packages": "${{ steps.packages.outputs.artifact-id }}"}, "steps": [
            BARE_CHECKOUT, by_number(", ".join("${{ needs." + one + " }}" for one in (
                "mac-sign.outputs.package", "windows-sign.outputs.package-x64", "windows-sign.outputs.package-arm64",
                "linux-package.outputs.amd64", "linux-package.outputs.arm64")), "app"),
            {"run": 'set -euo pipefail\npython3 -I scripts/release/app.py packed app\n'
                    'python3 -I scripts/release/app.py note app | tee -a "$GITHUB_STEP_SUMMARY"\n'},
            handed_on("packages", "packages${{ env.A_TEST }}", "app/*")]},
}
# Each of the others: what it needs, whose systems it is made for, and what in
# its steps has to be so, once and without a condition.
FOR_WINDOWS, FOR_LINUX = "${{ fromJSON(needs.web.outputs.windows) }}", "${{ fromJSON(needs.web.outputs.linux) }}"
LISTED = "python3 -I apps/prism/package/licences.py licences.txt web/prism/licences.json dial"
OTHERS = {
    "web": ([], None, None, ["python3 -I scripts/release/app.py systems | tee -a \"$GITHUB_OUTPUT\""]),
    "homes": (["web"], None, "${{ fromJSON(needs.web.outputs.homes) }}", ["machine/build.sh"]),
    "dial": (["web"], None, None, ["python3 -I apps/prism/package/dial.py dial $SYSTEMS"]),
    "mac-compile": (["web", "dial", "mac-key"], "${{ !failure() && !cancelled() && needs.mac-key.result != 'cancelled' && needs.web.outputs.macos != '[]' }}", None, ["tauri.sh build", LISTED]),
    "windows-compile": (["web", "dial"], "needs.web.outputs.windows != '[]'", FOR_WINDOWS, ["tauri.sh build", LISTED]),
    "windows-sign": (["web", "dial", "windows-compile"], None, FOR_WINDOWS, [
        "sha256sum -c", 'if ($env:FOR_RELEASE -eq "true") { "signer=nobody", "signing=nobody" >> $env:GITHUB_OUTPUT; exit 0 }',
        # Apart from the step that uses it, where nothing would see it fail.
        'name=$(python3 -I scripts/release/app.py names "windows-$ARCHITECTURE")\n']),
    "windows-check": (["web", "windows-sign"], None, FOR_WINDOWS, ['"$here/check.ps1" package/*.exe "$SIGNER"']),
    "linux-compile": (["web", "dial"], "needs.web.outputs.linux != '[]'", FOR_LINUX, ["tauri.sh build", LISTED]),
    "linux-package": (["web", "dial", "linux-compile"], None, FOR_LINUX, ["sha256sum -c", "linux/package.sh"]),
    "linux-check": (["web", "linux-package"], None, FOR_LINUX, ["linux/check.sh"]),
    # Each takes the very package its system's check does.
    "mac-proof": (["mac-sign", "homes"], None, None, ["mac/names.sh package/*.dmg", "proof.mjs package/*.dmg beside pictures"]),
    "windows-proof": (["web", "windows-sign", "homes"], None, FOR_WINDOWS, ["proof.mjs package/*.exe beside pictures"]),
    "linux-proof": (["web", "linux-package", "linux-compile", "homes"], None, FOR_LINUX, ['proof.mjs package/*."$PACKAGE" beside pictures']),
}


def proof(number, runs, **env):
    return by_number("${{ needs." + number + " }}", "package"), {"run": f"node tests/prism-app-proof/proof.mjs {runs}", "env": env}


# What a system is let into a release by. Each proof is given the very package
# that goes out, by its number, and runs as it is written here: on Linux with
# the package and at the screen that its job is for.
PROOFS = {
    "mac-proof": proof("mac-sign.outputs.package", "package/*.dmg beside pictures", PROOF_MACHINE="homes/machine"),
    "windows-proof": proof("windows-sign.outputs[format('package-{0}', matrix.architecture)]", "package/*.exe beside pictures", PROOF_MACHINE="homes/machine"),
    "linux-proof": proof("linux-package.outputs[matrix.arch]", 'package/*."$PACKAGE" beside pictures "--$SCREEN"', RELEASE_BOOT_IMAGE="cyfr:ci", PACKAGE="${{ matrix.package }}", SCREEN="${{ matrix.screen }}"),
}
# What one job of desktop.yml compiles and another puts in the app goes from hand
# to hand by its digest: each action refuses an archive that is of another than
# it was given, and each job gives it the one that the job which made it says.
def by_digest(artifact, archive, *unpacks):
    return [{"uses": "actions/download-artifact", "with": {"name": artifact}},
            {"shell": "bash", "env": {"SHA256": "${{ inputs.sha256 }}"}, "run": "\n".join([
                "set -euo pipefail", "# Every system's machine has this one.", f"read -r sha256 _ < <(openssl dgst -sha256 -r {archive})",
                f'[ "$sha256" = "$SHA256" ] || {{ echo "{archive} is of $sha256, and not of $SHA256" >&2; exit 1; }}', *unpacks, f"rm {archive}"])}]


BY_DIGEST = {
    "prism-web": by_digest("web", "web.tar", "rm -rf web/prism/native web/prism/licences.json", "tar -xf web.tar -C web/prism"),
    "cyfr-dial": by_digest("dial-${{ inputs.kind }}", "dial.tar", "rm -rf dial", "tar -xf dial.tar"),
}
THE_WEB = {"prism-web": {"sha256": "${{ needs.web.outputs.sha256 }}"}}
DIALS = {kind: {"cyfr-dial": {"kind": kind, "sha256": "${{ needs.dial.outputs.%s }}" % kind}} for kind in ("macos", "windows", "linux")}
TAKES = {
    "mac-compile": {**THE_WEB, **DIALS["macos"]}, "windows-compile": {**THE_WEB, **DIALS["windows"]}, "linux-compile": {**THE_WEB, **DIALS["linux"]},
    "windows-sign": DIALS["windows"], "linux-package": DIALS["linux"],
}
DIALED = ('set -euo pipefail\npython3 -I apps/prism/package/dial.py dial $SYSTEMS | tee -a "$GITHUB_STEP_SUMMARY"\n'
          'tar -cf dial.tar dial\nsha256=$(shasum -a 256 dial.tar)\necho "$KIND=${sha256%% *}" >>"$GITHUB_OUTPUT"')


def check_handed(desktop, actions):
    """What goes from one job of desktop.yml to another by its digest."""
    for name, want in BY_DIGEST.items():
        steps = actions[name]["runs"]["steps"]
        reason = next(filter(None, map(step_differs, steps, want)), None) if len(steps) == len(want) else f"has {len(steps)} steps"
        if reason:
            return f"the action {name}: {reason}"
    for name, job in desktop["jobs"].items():
        took = {step["uses"].removeprefix("./.github/actions/"): step.get("with") for step in job["steps"]
                if str(step.get("uses", "")).removeprefix("./.github/actions/") in BY_DIGEST}
        if took != TAKES.get(name, {}):
            return f"desktop.yml's {name} takes {took} by a digest, not {TAKES.get(name, {})}"
    compiles = next(step for step in desktop["jobs"]["dial"]["steps"] if "dial.py" in str(step.get("run")))
    # For the systems that are in the release, and no other.
    if desktop["jobs"]["dial"]["strategy"] != {"matrix": {"include": "${{ fromJSON(needs.web.outputs.dial) }}"}}:
        return f"desktop.yml's dial is compiled for {desktop['jobs']['dial']['strategy']}, and not for what the app is made for"
    return step_differs(compiles, {"id": "dial", "env": {"KIND": "${{ matrix.kind }}", "SYSTEMS": "${{ matrix.systems }}"}, "run": DIALED})


# What an expression reads of the secrets: any of them, by whatever spelling,
# since GitHub reads names in any case, and all of them at once.
EXPRESSION = re.compile(r"\$\{\{(.*?)\}\}", re.DOTALL)
THE_CONTEXT = re.compile(r"\bsecrets\b", re.IGNORECASE)
BY_ITS_NAME = re.compile(r"\bsecrets\s*\.\s*([A-Za-z0-9_-]+)", re.IGNORECASE)


def reads_in(document):
    """Each place in a workflow that reads a secret, with its text."""
    for path, text in strings_in(document):
        # A condition is an expression without being marked as one.
        read = text if path[-1] == "if" else " ".join(EXPRESSION.findall(text))
        if THE_CONTEXT.search(read):
            yield path, text, read


# The one job beside them that has a key of the app's, and the one that asks how
# long what signs it lasts, both held by JOBS.
SIGNS_UPDATES = ("release.yml", "updates")
ASKS_HOW_LONG = ("release.yml", ASKS)
# Who calls the desktop app's workflow.
CALLS_IT = (("release.yml", "app"), ("release-rehearsal.yml", "app"))


def check_desktop(desktop, workflows):
    """The desktop app's workflow, and that no other reads what signs it."""
    rest = {"on" if key is True else key: value for key, value in desktop.items() if key != "jobs"}
    if rest != DESKTOP:
        return f"desktop.yml has {apart(rest, DESKTOP)}"
    if set(desktop["jobs"]) != set(DESKTOP_JOBS) | set(OTHERS):
        return f"desktop.yml's jobs are {sorted(desktop['jobs'])}, not {sorted(set(DESKTOP_JOBS) | set(OTHERS))}"
    for name, want in DESKTOP_JOBS.items():
        job = {key: " ".join(value.split()) if key == "if" else value for key, value in desktop["jobs"][name].items()
               if key not in ("name", "timeout-minutes")}
        if {key: value for key, value in job.items() if key != "steps"} != {key: value for key, value in want.items() if key != "steps"}:
            return f"desktop.yml's {name} is {apart({**job, 'steps': None}, {**want, 'steps': None})}"
        for step, step_want in zip(job["steps"], want["steps"]):
            reason = step_differs(step, step_want)
            if reason:
                return f"desktop.yml's {name}'s step {reason}"
        if len(job["steps"]) != len(want["steps"]):
            return f"desktop.yml's {name} has {len(job['steps'])} steps, not {len(want['steps'])}"
    for name, (needs, when, systems, holds) in OTHERS.items():
        job = desktop["jobs"][name]
        made_for = next(iter({key: value for key, value in ((job.get("strategy") or {}).get("matrix") or {}).items()
                              if key in ("arch", "architecture")}.values()), None)
        if (needs_of(job), job.get("if"), made_for) != (needs, when, systems):
            return f"desktop.yml's {name} is made after {needs_of(job)}, if {job.get('if')}, for {made_for}; not after {needs}, if {when}, for {systems}"
        for text in holds:
            its = [step for step in job["steps"] if text in str(step.get("run"))]
            if len(its) != 1 or "if" in its[0]:
                return f"desktop.yml's {name} does not run {text!r} once, whatever else holds"
        for key in ("environment", "permissions", "env", "container", "services"):
            if key in job:
                return f"desktop.yml's {name} has {key} of its own"
    for name, (package, runs) in PROOFS.items():
        steps = desktop["jobs"][name]["steps"]
        # Windows' own shell goes on past a failure. Everywhere else it is the one that is there.
        shell, want = desktop["jobs"][name].get("defaults"), {"run": {"shell": "bash"}} if name == "windows-proof" else None
        if shell != want:
            return f"desktop.yml's {name} runs its steps by {shell}, not by {want}"
        taken = [step for step in steps if (step.get("with") or {}).get("path") == "package"]
        proves = [step for step in steps if "proof.mjs" in str(step.get("run"))]
        for its, want in ((taken, package), (proves, runs)):
            reason = step_differs(its[0], want) if len(its) == 1 else f"is there {len(its)} times, not once: {want}"
            if reason:
                return f"desktop.yml's {name}'s step {reason}"
    runs = [str(step.get("run")) for step in desktop["jobs"]["mac-proof"]["steps"]]
    if [it for it in runs if "names.sh" in it or "proof.mjs" in it][0] != "apps/prism/package/mac/names.sh package/*.dmg":
        return "desktop.yml's mac-proof runs the signed app before its log is known to say nothing of who signed it"
    its = {key: value for key, value in desktop["jobs"]["linux-proof"]["strategy"]["matrix"].items() if key != "arch"}
    if its != {"package": ["deb", "rpm"], "screen": ["x11", "wayland"]}:
        return f"desktop.yml's linux-proof is of {its}, not of both packages at both kinds of a Linux screen"
    job = desktop["jobs"]["windows-proof"]
    its = {"runs-on": job["runs-on"], **{key: value for key, value in job["strategy"]["matrix"].items() if key != "architecture"}}
    if its != {"runs-on": "${{ matrix.machine }}", "machine": ["windows-11-arm", "windows-2025"], "exclude": [{"architecture": "arm64", "machine": "windows-2025"}]}:
        return f"desktop.yml's windows-proof is of {its}, not of each installer on a Windows with Hello, and x64's on its own processor"
    for name, job in desktop["jobs"].items():
        if "timeout-minutes" not in job or "continue-on-error" in job:
            return f"desktop.yml's {name} has no bound, or may fail"
        for step in job["steps"]:
            what, uses = f"desktop.yml's {name}, {step.get('name') or step.get('uses')!r}", str(step.get("uses", ""))
            if "continue-on-error" in step or IGNORED.search(str(step.get("run", ""))):
                return f"{what} ignores a failure"
            if uses and not uses.startswith("./") and not re.fullmatch(r"[^@]+@[0-9a-f]{40}", uses):
                return f"{what} uses {uses}, not an action at a commit"
            if "cache" in uses or uses.startswith("actions/setup-node") and step["with"].get("package-manager-cache") is not False \
                    or uses.startswith("actions/setup-go") and step["with"].get("cache") is not False:
                return f"{what} reads or writes a cache"
            if uses.startswith("actions/upload-artifact") and step["with"].get("retention-days") != KEPT:
                return f"{what} keeps what it uploads for {step['with'].get('retention-days')!r}, not {KEPT}"
            if uses.startswith("actions/upload-artifact") and re.match("cyfr-|packages", step["with"]["name"]) and not step["with"]["name"].endswith("${{ env.A_TEST }}"):
                return f"{what} does not say in its name when it is a test's"
            if {"FOR_RELEASE", "KEPT_DAYS", "A_TEST"} & set(step.get("env") or {}):
                return f"{what} says for itself whether it is a release's"
    # The three jobs that are held above read what they are to. Nothing else does.
    for path, text, _ in reads_in(desktop):
        if path[:2] not in (("jobs", "mac-key"), ("jobs", "mac-sign"), ("jobs", "mac-check")):
            return f"desktop.yml reads a secret at {'/'.join(map(str, path))}"
    for name, workflow in sorted(workflows.items()):
        if name == "desktop.yml":
            continue
        for job_name, job in (workflow.get("jobs") or {}).items():
            its = None if (name, job_name) in (SIGNS_UPDATES, ASKS_HOW_LONG) else job.get("environment")
            # GitHub reads its name in any case, and what an expression comes to is not known here.
            if its is not None and ("signing" in str(its).lower() or "${{" in str(its)):
                return f"{name}'s {job_name} has the environment that holds the signing keys, or may have"
            calls = "desktop.yml" in str(job.get("uses"))
            if calls != ((name, job_name) in CALLS_IT) or calls and job.get("secrets") != HANDED:
                return f"{name}'s {job_name} calls desktop.yml and is none that may, or hands it something else than its secrets by their names"
            if job.get("secrets") == "inherit":
                return f"{name}'s {job_name} hands on every secret"
        for path, _, read in reads_in(workflow):
            if len(THE_CONTEXT.findall(read)) != len(BY_ITS_NAME.findall(read)):
                return f"{name} reads the secrets otherwise than by name at {'/'.join(map(str, path))}"
            signs = {it for it in map(str.upper, BY_ITS_NAME.findall(read)) if it.startswith("APPLE_") or it == "UPDATES_KEY"}
            hands = (name, path[1]) in CALLS_IT and path[2:3] == ("secrets",)
            if signs and not hands and (name, path[1]) != SIGNS_UPDATES and not (signs == {PROFILE} and (name, path[1]) == ASKS_HOW_LONG):
                return f"{name} reads {sorted(signs)} at {'/'.join(map(str, path))}"
    rehearsed = workflows["release-rehearsal.yml"]["jobs"].get("app") or {}
    if {key: value for key, value in rehearsed.items() if key != "name"} != {
            "if": "github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main'",
            "uses": "./.github/workflows/desktop.yml", "secrets": HANDED}:
        return f"release-rehearsal.yml makes the desktop app by {rehearsed}, not by desktop.yml when it is started by hand on main, as what is no release"
    return None


# --- a release that is tried again ---

# What makes a release: its manifest signed, and GoReleaser, which makes the
# draft. And the one thing that shows it.
MAKES_IT = ("cosign sign-blob", "goreleaser/goreleaser-action")
SHOWS_IT = "publish.py publish"


def run_again(wf, failed):
    """The jobs that `gh run rerun --failed` runs when this one failed: it, and
    each that waits for it, which was passed over."""
    again = {failed}
    while more := {j for j, job in wf["jobs"].items() if j not in again and again & set(needs_of(job))}:
        again |= more
    return again


def check_shown_once(wf):
    """A release is made in one job and shown in another, by its last step, which
    is all that job does. Nobody sees any of it before: whatever else publishes is
    waited for by that one. And what comes after has no part in the release, so
    that it is run again without showing or making it again."""
    def which(words):
        return [j for j, job in wf["jobs"].items() for step in job.get("steps", [])
                if any(it in str(step.get("run")) + str(step.get("uses")) for it in words)]

    makes, shows = set(which(MAKES_IT)), which((SHOWS_IT,))
    if len(makes) != 1 or len(shows) != 1:
        return f"the release is made in {sorted(makes)} and shown in {shows}, not in one job each"
    maker, shower = makes.pop(), shows[0]
    steps = wf["jobs"][shower]["steps"]
    if SHOWS_IT not in str(steps[-1].get("run")) or any("run" in step for step in steps[:-1]):
        return f"{shower} does more than to show the release"
    after = run_again(wf, shower) - {shower}
    for job in wf["jobs"]:
        if publishes(wf, job) and job != shower and job not in after and shower not in run_again(wf, job):
            return f"{job} publishes, and the release may be shown before it"
        if job in after and (job == maker or wf["jobs"][job].get("permissions", {}).get("contents") == "write"):
            return f"{job} writes to the release once it is shown"
    return None


def refusal(wf, full):
    return check_graph(wf) or check_shown_once(wf) or check_failures_pass_nothing(wf) or check_tokens(wf) or check_workflow(wf, full)


def steps_using(job, action):
    return [s for s in job.get("steps", []) if str(s.get("uses", "")).split("@")[0] == action]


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


# Every image build in CI but release.yml's (JOBS holds those) and the hosting
# machine's (IN_ITS_PLACE), which is made on an image that Docker has, is made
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


# A build whose cache has a layer that cannot be read is made once more, by the
# same step without the cache, and no other failure is.
ACTION_AGAIN = "steps.build.outcome == 'failure'"
ACTION_ASKS = {
    "if": ACTION_AGAIN,
    "shell": "bash",
    "env": {"IMAGE": "${{ inputs.image }}"},
    "run": """\
unread=$(docker buildx history logs 2>&1 | grep 'httpReadSeeker: failed open' | tail -n 1) || exit 1
[ "$IMAGE" = locus ] || exit 1
echo "::warning::a layer could not be read, so the image is built once more, without the layer cache: ${unread#*ERROR: }"
""",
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
    if not builds or not str(steps[builds[0]].get("uses", "")).startswith("docker/build-push-action@") or "if" in steps[builds[0]]:
        return f"{IMAGE_BUILD} does not build once, through build-push-action"
    first = steps[builds[0]]
    without = {key: value for key, value in (first.get("with") or {}).items() if key != "cache-from"}
    again = {"name": "Build it without the layer cache", "if": ACTION_AGAIN, "uses": first["uses"], "with": without}
    if (first.get("id"), first.get("continue-on-error")) != ("build", True) or [steps[i] for i in builds[1:]] != [again]:
        return f"{IMAGE_BUILD} builds a second time otherwise than the first time without the layer cache"
    if len(steps) != builds[0] + 3 or builds[1] != builds[0] + 2:
        return f"{IMAGE_BUILD} does not ask, between its two builds and in one step, whether a layer could not be read, and end with the second"
    reason = step_differs(steps[builds[0] + 1], ACTION_ASKS)
    if reason:
        return f"{IMAGE_BUILD}: {reason}"
    if len(keys) != 1 or keys[0] > builds[0]:
        return f"{IMAGE_BUILD} does not read the archive's key once before it builds"
    reason = step_differs(steps[keys[0]], ACTION_KEY)
    if reason:
        return f"{IMAGE_BUILD}: {reason}"
    with_ = next((i for i, s in enumerate(steps) if str(s.get("uses", "")).startswith(BUILDX["uses"])), None)
    if with_ is None or with_ > builds[0] or steps[with_].get("with") != BUILDX["with"] or step_differs(steps[with_ - 1], {**BUILDKIT, "shell": "bash"}):
        return f"{IMAGE_BUILD} builds with another BuildKit than .github/buildkit/Dockerfile names"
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


# suites.yml's `tooling` job runs the publication test once and as a check.
# full.yml, and so a release, runs it by that word (check_suites).
PUBLISH_TEST, CUT_TEST = "bash tests/ci-publish-test.sh", "python3 -I tests/ci-release-cut-test.py"
PROOFS_TEST = "python3 -I tests/ci-release-proofs-test.py"
TOOLING = "contains(format(' {0} ', inputs.suites), ' tooling ')"


def check_publish_test(suites, full):
    job = suites.get("jobs", {}).get("tooling")
    if job is None:
        return "suites.yml has no tooling job"
    if job.get("if") != TOOLING or "continue-on-error" in job:
        return f"suites.yml's tooling job runs if {job.get('if')!r}, or may fail"
    if not any(" tooling " in f" {row['suites']} " for row in full["jobs"]["suites"]["strategy"]["matrix"]["include"]):
        return "no machine of full.yml runs the suite `tooling`"
    for run in (PUBLISH_TEST, CUT_TEST, PROOFS_TEST):
        tests = [s for s in job.get("steps", []) if str(s.get("run", "")).strip() == run]
        if len(tests) != 1:
            return f"suites.yml's tooling job does not run `{run}` once"
        if "if" in tests[0] or "continue-on-error" in tests[0]:
            return f"suites.yml's `{run}` is conditional or allowed to fail"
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
INSTALLER_GLOB = "../../scripts/install.sh"
ATTACHED = [
    SCAFFOLD_GLOB,
    INSTALLER_GLOB,
    "{{ .Env.RELEASE_MANIFEST_DIR }}/release.json",
    "{{ .Env.RELEASE_MANIFEST_DIR }}/release.json.sigstore.json",
    PRISM_KERNEL_GLOB,
    SCHEMA_GLOB,
    *APP_GLOBS,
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
    # GoReleaser makes a draft, and it stays one: publish.py shows it, once all
    # of it is there. What could say otherwise is not here: files put into one
    # that is there, or one that is taken for it.
    if set(release) != {"github", "draft", "prerelease", "make_latest", "extra_files"} or release["draft"] is not True:
        return f".goreleaser.yml's release has {sorted(release)} and draft {release.get('draft')!r}, so it may be seen before all of it is there"
    attached = [e.get("glob") for e in release.get("extra_files") or []]
    if attached != ATTACHED:
        return f".goreleaser.yml's release attaches {attached}, not exactly {ATTACHED}"
    # The scaffold names the images a CYFR runs, and is fetched by its
    # checksum: it is in the signed checksums. So is whatever else a person may
    # take from the release, its installer first.
    summed = [e.get("glob") for e in (config.get("checksum") or {}).get("extra_files") or []]
    if summed != [SCAFFOLD_GLOB, INSTALLER_GLOB, PRISM_KERNEL_GLOB, SCHEMA_GLOB, *APP_GLOBS]:
        return f".goreleaser.yml's checksums sum {summed}, not the scaffold, the installer, the browser kernel, the schema's archive and the desktop app"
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


# Makes a run's folder in $1 and says where, and puts it away once the run is
# over, which closes what it reads: the system does that for whoever is ended
# too. Something may still write there then, so it is tried more than once. Each
# tool goes by its place, whatever the run's PATH is.
KEEPS_A_FOLDER = """trap '' HUP INT TERM PIPE
folder=$(/usr/bin/mktemp -d "$1/ci-release-graph.XXXXXXXX") || exit
echo "$folder"
/bin/cat >/dev/null
for _ in 1 2 3 4 5; do /bin/rm -rf -- "$folder" && exit; /bin/sleep 1; done"""


def scratch():
    """The run's folder, which goes with the run however that ends (main). Who
    makes it puts it away, in a session of its own, where nothing that ends the
    run ends it: there is none that nobody waits to put away."""
    if not _SCRATCH:
        keeper = subprocess.Popen(["/bin/sh", "-c", KEEPS_A_FOLDER, "sh", tempfile.gettempdir()], stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True)
        path = os.fsdecode(keeper.stdout.readline()).rstrip("\n")
        if not path:
            raise SystemExit("FAIL: no folder could be made for this run")
        _SCRATCH.extend([path, keeper])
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


# --- scripts/release/bump.sh and scripts/release.sh, in disposable repositories ---

RELEASE_SH = os.path.join("scripts", "release.sh")
BUMP_SH = os.path.join("scripts", "release", "bump.sh")
# What the two run of the tree's own.
HELPER_SCRIPTS = [RELEASE_SH, BUMP_SH, VERSION_SH, APP_PY, *[os.path.join("scripts", "ci", name) for name in ("release-commit.sh", "published-releases.sh", "seed-guard.sh")]]
HELPER_BASE = "0.0.0"
# The written note each run of release.sh is given (--notes): a heading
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


def helper_app(why=True):
    """What says that the release has the desktop app, or why it has it for no
    system, and a key for its updates that is not the test's."""
    names = os.path.join("contracts", "vectors", "app_packages.json")
    systems = [it["system"] for it in json.loads(read_text(names))["systems"]]
    return {names: read_text(names), "apps/prism/package/updates.pub": "a key\n",
            "apps/prism/package/released.json": json.dumps({system: why for system in systems})}


def plant(repo, files):
    for path, text in files.items():
        write(os.path.join(repo, path), text)


# A bin directory of stand-ins: a gh that answers each `gh api PATH ... -q
# FILTER` from the JSON the case names for the endpoint (GH_FULL_RUNS,
# GH_CHECK_RUNS, GH_WORKFLOW_RUNS), through jq with the script's own filter,
# or fails where the JSON is not given, and has no release published; and a cargo that has two commands.
# `cargo deny` answers what ADVISORIES says of the workspace it is asked of, 0
# where it says nothing, and as it is asked of apps/prism's runs MEANWHILE,
# what happens beside the release while the advisories are read. `cargo update
# --workspace` writes in the lockfile of the manifest it is given the
# version of each crate of the root's workspace, but in the one LEFT_BEHIND
# names, or has the real cargo do it (REAL_CARGO).
HELPER_GH = r"""#!/usr/bin/env bash
[ "$1 $2 $3" != "api --paginate repos/cyfrworks/cyfr/releases?per_page=100" ] || exit 0
filter= path=$2
while [ "$#" -gt 0 ]; do [ "$1" != -q ] || filter=$2; shift; done
case "$path" in
  */workflows/full.yml/runs*) json=${GH_FULL_RUNS:-} ;;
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
if os.path.normpath(at) == os.environ.get("LEFT_BEHIND"):
    sys.exit(0)
lock = open(at).read()
with open(at, "w") as file:
    file.write(re.sub(crate, lambda it: it[0].replace(f'"{it[2]}"', f'"{version}"') if it[1] in ours else it[0], lock))
"""


def full_runs(*states):
    """What GitHub says of full.yml's runs of a commit, the latest last."""
    return json.dumps({"workflow_runs": [
        {"run_number": number, "event": "push", "head_branch": "main", "status": status, "conclusion": conclusion, "html_url": f"https://example.invalid/{number}"}
        for number, (status, conclusion) in enumerate(states, 1)]})


# HEAD green on GitHub, as gh reads it: its check runs completed, and
# full.yml's run of it green.
HELPER_GREEN_RUNS = json.dumps({"check_runs": [{"status": "completed", "conclusion": "success", "name": "codex"}]})
HELPER_GREEN = {"GH_CHECK_RUNS": HELPER_GREEN_RUNS, "GH_WORKFLOW_RUNS": '{"workflow_runs": []}', "GH_FULL_RUNS": full_runs(("completed", "success"))}
# What moves while the advisories are read, the step between the proof and
# the tag: HEAD, by a commit of another agent's in the checkout.
MOVES_HEAD = "echo moved > moved.txt; git add moved.txt; git commit -qm 'another agent'"

_HELPER_BIN = []


def helper_bin():
    if not _HELPER_BIN:
        path = folder("helper-bin")
        for name, text in (("gh", HELPER_GH), ("cargo", HELPER_CARGO)):
            write(os.path.join(path, name), text, 0o755)
        _HELPER_BIN.append(path)
    return _HELPER_BIN[0]


def helper_env(repo):
    """What the helper runs under: no configuration of the host's git, an
    identity of its own, the range locale, and the stand-in gh and cargo
    (helper_bin) ahead on PATH, gh answering HEAD green on GitHub
    (HELPER_GREEN) unless the caller's environment says otherwise."""
    return {
        "PATH": helper_bin() + ":" + os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": repo,
        "TMPDIR": scratch(),
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "graph",
        "GIT_AUTHOR_EMAIL": "graph@example.invalid",
        "GIT_COMMITTER_NAME": "graph",
        "GIT_COMMITTER_EMAIL": "graph@example.invalid",
        "LC_ALL": range_locale(),
        **HELPER_GREEN,
    }


def helper_git(repo, *args):
    return subprocess.run(
        ["git", *args], cwd=repo, env=helper_env(repo), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60
    ).stdout.decode(errors="replace").strip()


def helper_repo(scripts, declared, more=None):
    """A repository of its own holding the tree's HELPER_SCRIPTS, with
    scripts ({path: text}) in the place of theirs, the files that declare
    declared, and more ({path: text}), committed, with an origin of its own
    (helper_origin) whose main is that commit."""
    repo = folder("helper")
    for path in HELPER_SCRIPTS:
        write(os.path.join(repo, path), scripts.get(path) or read_text(path), 0o755)
    plant(repo, {**helper_version_files(declared), **helper_app(), **(more or {})})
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


def judged_alone(judges, scripts, declared, what):
    """judges(repo, what) in a helper_repo of its own, which goes once it is
    judged: a run has hundreds of them."""
    repo = helper_repo(scripts, declared)
    try:
        return judges(repo, what)
    finally:
        for path in (repo, helper_origin(repo)):
            shutil.rmtree(path, ignore_errors=True)


def run_in(repo, script, args, extra_env=None):
    """A script of repo's, run in it with nothing on its standard input,
    under helper_env(repo) and extra_env. Returns (status, output)."""
    result = subprocess.run(
        ["bash", "--noprofile", "--norc", os.path.join(repo, script), *args],
        cwd=repo,
        env={**helper_env(repo), **(extra_env or {})},
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        timeout=60,
    )
    return result.returncode, result.stdout.decode(errors="replace")


def run_helper(repo, version, args=(), extra_env=None, notes=HELPER_NOTE):
    """scripts/release.sh VERSION ARGS... --notes FILE in repo, FILE outside
    it holding notes (no --notes when notes is None)."""
    if notes is not None:
        args = [*args, "--notes", write(os.path.join(folder("notes"), "notes.md"), notes)]
    return run_in(repo, RELEASE_SH, [version, *args], extra_env)


def helper_state(repo):
    """The repository's commits, tags and changes, which a refusal leaves as they were."""
    return (
        helper_git(repo, "rev-list", "--count", "HEAD"),
        helper_git(repo, "tag", "-l"),
        helper_git(repo, "status", "--porcelain"),
    )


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
    """release.sh, run in disposable repositories whose main declares a
    version already: it tags that commit with the note, and makes no commit
    and no other change; what it refuses, it refuses with nothing made. The
    first failure, or None."""
    accepted, refused = version_vectors()
    at = "0.6.0-alpha.1"

    def tags(repo, version):
        # A file git does not track is nobody's version.
        write(os.path.join(repo, "notes.txt"), "not committed\n")
        head = helper_git(repo, "rev-parse", "HEAD")
        status, output = run_helper(repo, version)
        tagged = helper_git(repo, "rev-parse", f"{version}^{{commit}}")
        if status != 0 or tagged != head or helper_state(repo) != ("1", version, "?? notes.txt"):
            return f"release.sh of {version!r} exits {status}, tagging {tagged!r} and leaving {helper_state(repo)}: {output.strip()[-300:]}"
        if helper_git(helper_origin(repo), "tag", "-l") or f"git push --no-follow-tags origin refs/tags/{version}:refs/tags/{version}" not in output:
            return f"release.sh of {version!r} without --push pushed the tag, or does not say how to: {output.strip()[-300:]}"
        return tag_note_failure(repo, version)

    def refuses(repo, case):
        what, said, change, given = case
        if change:
            change(repo)
        before, ran = helper_state(repo), repo + "-advisories-read"
        given = {"version": at, **given}
        status, output = run_helper(repo, given.pop("version"), extra_env={"MEANWHILE": f"touch '{ran}'", **given.pop("env", {})}, **given)
        if status == 0 or helper_state(repo) != before or said not in output:
            return f"release.sh with {what} exits {status}, or made something, or does not say {said!r}: {output.strip()[-300:]}"
        # The advisories are the last that is asked, and take a while.
        if os.path.exists(ran):
            return f"release.sh with {what} read the advisories before it refused"
        return None

    def git(*args):
        return lambda repo: helper_git(repo, *args)

    def off_main(repo):
        helper_git(repo, "commit", "-q", "--allow-empty", "-m", "not on main")

    cases = [
        (f"the version {version!r}, which is none", "declares 0.6.0-alpha.1, not", None, {"version": version})
        for version in refused if version and not version.startswith("-")
    ] + [
        ("another version than HEAD declares", "Write it with scripts/release/bump.sh", None, {"version": "0.6.0-alpha.2"}),
        ("a file changed and not committed", "is not as HEAD has it",
         lambda repo: plant(repo, {"Cargo.toml": helper_version_files("0.6.0-alpha.2")["Cargo.toml"]}), {"version": "0.6.0-alpha.2"}),
        ("a file staged and not committed", "is not as HEAD has it",
         lambda repo: (plant(repo, {"Cargo.toml": helper_version_files("0.6.0-alpha.2")["Cargo.toml"]}), helper_git(repo, "add", ".")), {}),
        ("a tag that is there", "already exists", git("tag", at), {}),
        # A release without its written note.
        ("no --notes", "usage:", None, {"notes": None}),
        ("an empty notes file", "holds no note", None, {"notes": ""}),
        ("a notes file of blank lines", "holds no note", None, {"notes": " \n\t\n"}),
        ("a notes file that is not there", "cannot be read", None, {"notes": None, "args": ["--notes", os.path.join(scratch(), "no-such-notes.md")]}),
        ("a note one byte over 64 KiB", "more than a release note's", None, {"notes": "x" * 65537}),
        # What the tag's own run would find no desktop app in.
        ("no system that it has the desktop app for", "has no desktop app to release",
         lambda repo: (plant(repo, helper_app("Not yet.")), helper_git(repo, "commit", "-qam", "none")), {}),
        ("no key of its own for the app's updates", "has no desktop app to release",
         lambda repo: (helper_git(repo, "rm", "-q", "apps/prism/package/updates.pub"), helper_git(repo, "commit", "-qm", "none")), {}),
        # The commit, by scripts/ci/release-commit.sh, and every check of it.
        ("a commit that is not on main", "is not on main", off_main, {"args": ["--push"]}),
        ("no origin to read", "main could not be read", git("remote", "remove", "origin"), {}),
        ("a red run of full.yml", "not completed success", None, {"env": {"GH_FULL_RUNS": full_runs(("completed", "success"), ("completed", "failure"))}}),
        ("no run of full.yml", "nothing proves it", None, {"env": {"GH_FULL_RUNS": full_runs()}}),
        ("another workflow's red run", "is not proved green on GitHub", None, {"env": {"GH_CHECK_RUNS": HELPER_GREEN_RUNS.replace("success", "failure")}}),
    ]
    # One that the app and the systems' packages put in another order is a
    # version, and is not released (scripts/release/app.py, IN_ORDER).
    rule = re.compile(re.search(r'IN_ORDER = re\.compile\(r"(.*)"\)', read_text(APP_PY))[1])
    ordered = [version for version in accepted if rule.fullmatch(version)]
    unordered = [(f"the version {version!r}", "is not in the same place among the versions", None, {"version": version}) for version in accepted if version not in ordered]
    if len(ordered) < 2 or len(unordered) < 2:
        return f"the vectors have {len(ordered)} versions in one order and {len(unordered)} that are not"
    reason = next((r for r in together(lambda version: judged_alone(tags, {RELEASE_SH: script}, version, version), ordered)
                   + together(lambda case: judged_alone(refuses, {RELEASE_SH: script}, case[3]["version"], case), unordered)
                   + together(lambda case: judged_alone(refuses, {RELEASE_SH: script}, at, case), cases) if r), None)
    if reason:
        return reason
    for manifest in ("Cargo.toml", "apps/prism/Cargo.toml"):
        repo = helper_repo({RELEASE_SH: script}, at)
        before = helper_state(repo)
        status, output = run_helper(repo, at, extra_env={"ADVISORIES": json.dumps({manifest: 1})})
        if status == 0 or helper_state(repo) != before or "the advisories could not be read, or name a crate" not in output:
            return f"release.sh went on over an advisory of {manifest}'s (exit {status}): {output.strip()[-300:]}"
    # Main may be ahead of the commit, and HEAD may move once it is proved:
    # the tag names what was proved, and --push pushes it alone: not main, and
    # not the tag of a release before it that nobody pushed, which git takes
    # along where it is told to follow tags.
    repo = helper_repo({RELEASE_SH: script}, at)
    helper_git(repo, "config", "push.followTags", "true")
    helper_git(repo, "tag", "-a", "0.5.0", "-m", "Release 0.5.0")
    helper_git(repo, "commit", "-q", "--allow-empty", "-m", "the release")
    head = helper_git(repo, "rev-parse", "HEAD")
    helper_git(repo, "commit", "-q", "--allow-empty", "-m", "merged after")
    helper_git(repo, "push", "-q", "--no-follow-tags", "origin", "HEAD:refs/heads/main")
    main = helper_git(repo, "rev-parse", "HEAD")
    helper_git(repo, "checkout", "-q", "--detach", head)
    status, output = run_helper(repo, at, args=["--push"], extra_env={"MEANWHILE": MOVES_HEAD})
    origin = helper_origin(repo)
    pushed = helper_git(origin, "rev-parse", f"{at}^{{commit}}"), helper_git(origin, "rev-parse", "main"), helper_git(origin, "tag", "-l")
    if status != 0 or "Pushed: " not in output or pushed != (head, main, at):
        return f"release.sh --push of a commit behind main exits {status}, its tag, main and every tag on origin {pushed}, not {(head, main, at)}: {output.strip()[-300:]}"
    repo = helper_repo({RELEASE_SH: script}, at)
    write(os.path.join(helper_origin(repo), "hooks", "update"), "#!/bin/sh\nexit 1\n", 0o755)
    status, output = run_helper(repo, at, args=["--push"])
    if status == 0 or "Pushed: " in output or "the push failed" not in output:
        return f"release.sh --push to an origin that refuses the tag exits {status}: {output.strip()[-300:]}"
    return None


RELEASE_SH_MUTANTS = [
    ("another version tagged", lambda t: t.replace('if [ "$DECLARED" != "$VERSION" ]; then', "if false; then", 1)),
    ("a changed checkout let through", lambda t: t.replace('if [ -n "$(git status --porcelain --untracked-files=no)" ]; then', "if false; then", 1)),
    ("what git does not track refused", lambda t: t.replace("--porcelain --untracked-files=no", "--porcelain", 1)),
    ("the desktop app unasked", lambda t: t.replace("if ! FOR_RELEASE=true python3 -I scripts/release/app.py systems >/dev/null; then", "if false; then", 1)),
    ("the desktop app asked for as what is no release", lambda t: t.replace("if ! FOR_RELEASE=true python3", "if ! python3", 1)),
    ("the commit unasked", lambda t: t.replace('scripts/ci/release-commit.sh "$HEAD_SHA" || exit 1', ":", 1)),
    ("the commit's answer unread", lambda t: t.replace('scripts/ci/release-commit.sh "$HEAD_SHA" || exit 1', 'scripts/ci/release-commit.sh "$HEAD_SHA" || :', 1)),
    ("the other workflows unread", lambda t: t.replace('if [ -n "$NOT_GREEN" ]; then', "if false; then", 1)),
    ("the workspace's advisories unread", lambda t: t.replace("if ! cargo deny --locked check advisories ||", "if", 1)),
    ("the native client's advisories unread",
     lambda t: t.replace("  ! cargo deny --manifest-path apps/prism/Cargo.toml --locked check advisories; then", "  false; then", 1)),
    ("the tag on what HEAD is by then", lambda t: t.replace('"$VERSION" "$HEAD_SHA" -F', '"$VERSION" HEAD -F', 1)),
    ("main pushed beside the tag",
     lambda t: t.replace("PUBLISH=(git push --no-follow-tags origin ", 'PUBLISH=(git push --no-follow-tags --force origin "$HEAD_SHA:refs/heads/main" ', 1)),
    ("another release's tag taken along", lambda t: t.replace("PUBLISH=(git push --no-follow-tags ", "PUBLISH=(git push ", 1)
     .replace('To publish it: ${PUBLISH[*]}', 'To publish it: git push --no-follow-tags ${PUBLISH[*]:2}', 1)),
    ("a failed push that passes", lambda t: t.replace("  echo \"  ${PUBLISH[*]}\"\n  exit 1\n", "  echo \"  ${PUBLISH[*]}\"\n", 1)),
    ("an empty note let through", lambda t: t.replace(""" || ! grep -q '[^[:space:]]' <<<"$NOTE"; then""", "; then", 1)),
    ("the tag without the note", lambda t: t.replace('-F "$TAG_MESSAGE"', '-m "Release $VERSION"')),
    ("the note's size unbounded", lambda t: t.replace('if [ "$(wc -c <"$NOTES")" -gt "$NOTE_LIMIT" ]; then', "if false; then", 1)),
    ("the note's lines cleaned up by git", lambda t: t.replace("git tag -a --cleanup=verbatim", "git tag -a")),
]


def bump_failure(script):
    """bump.sh, run in disposable repositories: each accepted version is
    written in the files that declare it and in no other line, and nothing is
    committed or tagged; what is no release version changes nothing; files
    still behind are brought along; and a lockfile Cargo left behind is named.
    The first failure, or None."""
    accepted, refused = version_vectors()

    def holds(repo, version):
        return all(read_text(os.path.join(repo, path)) == text for path, text in helper_version_files(version).items())

    def writes(repo, version):
        status, output = run_in(repo, BUMP_SH, [version])
        if status != 0 or not holds(repo, version):
            return f"bump.sh of {version!r} exits {status}, or did not write it: {output.strip()[-300:]}"
        changed = [line[3:] for line in helper_git(repo, "status", "--porcelain").splitlines()]
        if [helper_git(repo, "rev-list", "--count", "HEAD"), helper_git(repo, "tag", "-l")] != ["1", ""] or len(changed) != len(HELPER_FILES):
            return f"bump.sh of {version!r} committed, tagged or changed another file: {changed}"
        return None

    def refuses(repo, version):
        before = helper_state(repo)
        status, output = run_in(repo, BUMP_SH, [version])
        return None if status != 0 and helper_state(repo) == before else f"bump.sh of {version!r} exits {status} or changed a file: {output.strip()[-300:]}"

    def other_than(version):
        return "0.0.1" if version == HELPER_BASE else HELPER_BASE

    reason = next((r for r in together(lambda version: judged_alone(writes, {BUMP_SH: script}, other_than(version), version), accepted)
                   + together(lambda version: judged_alone(refuses, {BUMP_SH: script}, HELPER_BASE, version), [*refused, '0.1.0" # ']) if r), None)
    if reason:
        return reason
    for args in ([], ["0.1.0", "0.2.0"]):
        repo = helper_repo({BUMP_SH: script}, HELPER_BASE)
        if run_in(repo, BUMP_SH, args)[0] != 64 or helper_state(repo)[2]:
            return f"bump.sh {' '.join(args)} is no usage error, or changed a file"
    # The workspace and its own lockfile are at the version already.
    behind = HELPER_LOCKS[1:]
    repo = helper_repo({BUMP_SH: script}, HELPER_BASE, {path: text for path, text in helper_version_files("0.1.0").items() if path not in behind})
    status, output = run_in(repo, BUMP_SH, ["0.1.0"])
    if status != 0 or not holds(repo, "0.1.0"):
        return f"bump.sh did not bring the files along that are behind (exit {status}): {output.strip()[-300:]}"
    for lock in HELPER_LOCKS:
        repo = helper_repo({BUMP_SH: script}, HELPER_BASE)
        status, output = run_in(repo, BUMP_SH, ["0.1.0"], {"LEFT_BEHIND": lock})
        if status == 0 or f"{lock} records prima {HELPER_BASE}, not 0.1.0" not in output:
            return f"bump.sh passes over {lock}, which Cargo left behind (exit {status}): {output.strip()[-300:]}"
    return None


def bump_with_cargo(script):
    """bump.sh with the real cargo writing the lockfiles, of crates it
    reads, where this machine has one: it changes the version lines alone,
    and cargo takes every lockfile of it as it is. None where it holds or
    there is no cargo."""
    cargo = shutil.which("cargo")
    if cargo is None:
        return None
    crates = {**helper_crates(), "rust-toolchain.toml": read_text("rust-toolchain.toml")}
    # The locks as cargo writes them, which hold no crate of the registry's.
    without = {path: text.replace("\n" + HELPER_ELSEWHERE, "") for path, text in helper_version_files(HELPER_BASE).items()}
    repo = helper_repo({BUMP_SH: script}, HELPER_BASE, {**crates, **without})
    home = {"HOME": os.environ.get("HOME", repo), "CARGO_NET_OFFLINE": "true"}
    status, output = run_in(repo, BUMP_SH, ["0.1.0-rc.1"], {**home, "REAL_CARGO": cargo})
    if status != 0:
        return f"bump.sh with this machine's cargo exits {status}: {output.strip()[-300:]}"
    changed = helper_git(repo, "diff", "-U0").splitlines()
    lines = {line for line in changed if line[:1] in "+-" and line[:3] not in ("+++", "---")}
    if lines != {f'-version = "{HELPER_BASE}"', '+version = "0.1.0-rc.1"'}:
        return f"bump.sh with this machine's cargo changes {sorted(lines)}"
    for at in ("", *(f"{one}/" for one in HELPER_BESIDE)):
        held = subprocess.run([cargo, "metadata", "--locked", "--format-version", "1", "--manifest-path", at + "Cargo.toml"],
                              cwd=repo, env={**helper_env(repo), **home}, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=60)
        if held.returncode != 0:
            return f"cargo does not take the bumped {at}Cargo.lock: {held.stderr.decode(errors='replace').strip()[-300:]}"
    return None


BUMP_MUTANTS = [
    ("the version unchecked", lambda t: t.replace('declared=$(scripts/release/version.sh "$bumped")', 'declared=$version', 1)),
    ("a version that ends its own line", lambda t: t.replace('[ "$declared" = "$version" ] ||', ": ||", 1)),
    ("a lockfile left out", lambda t: t.replace(" crates/teller/fuzz/Cargo.lock)", ")", 1)),
    ("the lockfiles unread", lambda t: t.replace('sys.exit("\\n".join(wrong) or None)', "", 1)),
    ("the version written in another line", lambda t: t.replace(r"(?m)(^\[workspace\.package\]\n(?:(?!\[).*\n)*?version = ", r"(?m)(^edition = ", 1)),
    ("a commit of its own", lambda t: t + "git commit -qam bump\n"),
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
        ("a scanner from a cache other jobs write", withhold(job, "trivy-action", "cache")),
        ("a scan of its critical findings alone", give(job, "trivy-action", severity="CRITICAL")),
        ("a scan allowed to fail", put_on(job, "trivy-action", **MAY_FAIL)),
        ("a scan run only if", put_on(job, "trivy-action", if_="matrix.arch == 'amd64'")),
        ("the image loaded beside its push", give(job, BUILD, outputs=f"type=docker,name={PULLED}\n{BUILD_OUTPUTS}\n")),
        ("the image set out by a tag", put_on(job, "candidate-image.sh", run='docker pull "$PUSHED:latest" && docker tag "$PUSHED:latest" "$SET_OUT"')),
        ("no image set out", remove_step(job, "candidate-image.sh")),
        ("the image set out once it is scanned", move_step(job, "candidate-image.sh", "image-boots.sh")),
        ("|| : after the image's pull", put_on(job, "candidate-image.sh", run=PULL["run"] + " || :")),
        ("the pull of another digest than the build's", change_step(job, "candidate-image.sh", lambda s: s["env"].update(DIGEST="${{ steps.home.outputs.digest }}"))),
        ("another digest handed on than what was scanned and started",
         change_step(job, "digest/$ARCH", lambda s: s["env"].update(DIGEST="${{ steps.other.outputs.digest }}"))),
        ("no boot of the pushed image", remove_step(job, "image-boots.sh")),
        ("the boot on amd64 alone", put_on(job, "image-boots.sh", if_="matrix.arch == 'amd64'")),
        ("the boot after the digest's upload", move_step(job, "image-boots.sh", None)),
        ("the boot of an image that was not pulled", put_on(job, "image-boots.sh", env={"IMAGE": "${{ matrix.image }}", "SET_OUT": "cyfr:ci"})),
        ("a boot step that runs nothing", put_on(job, "image-boots.sh", run="true")),
        ("a digest upload that may be empty", give(job, "upload-artifact", if_no_files_found="warn")),
        ("BuildKit by a tag that moves", withhold(job, "setup-buildx-action", "driver-opts")),
        ("another BuildKit than the file names", replace_in_step(job, "buildkit.sh", "$(scripts/ci/buildkit.sh)", "moby/buildkit:latest")),
    ]]


KEY = "apt-key.sh"
MUTANTS = [
    # The workflow and its graph.
    ("another name", lambda wf: wf.update(name="Publish")),
    ("no pre-release tag starts the workflow", lambda wf: wf["on" if "on" in wf else True]["push"].update(tags=TAG_FILTERS[:1])),
    ("the workflow started by a push to main", lambda wf: wf["on" if "on" in wf else True]["push"].update(branches=["main"])),
    *[(f"a candidate that goes on to {job}", on_job(job, lambda j: j.update({"if": HERE}))) for job in ("merge", "release", "attest", "provenance", "complete", "publish", "names")],
    ("two publications at a time", lambda wf: wf["concurrency"].update(group="publish-${{ github.ref }}")),
    ("a run that a later one cancels", lambda wf: wf["concurrency"].update({"cancel-in-progress": True})),
    ("broad default permissions", lambda wf: wf.update(permissions={"contents": "write", "packages": "write"})),
    ("another registry", lambda wf: wf["env"].update(REGISTRY="ghcr.io/other")),
    ("a job more that publishes", lambda wf: wf["jobs"].update(notes=copy.deepcopy(PUBLISHES_NOTES))),
    ("a job more that does not", lambda wf: wf["jobs"].update(notes={**copy.deepcopy(PUBLISHES_NOTES), "permissions": dict(READS)})),
    ("a check dropped from the merge's needs", needs_dropped("merge", "security")),
    ("a check dropped from the CLI release's needs", needs_dropped("release", "suites")),
    ("a check dropped from the provenance's needs", needs_dropped("provenance", "keeper-ci")),
    *[(f"a check dropped from the needs of {job}", needs_dropped(job, "suites")) for job in ("complete", "publish", "names")],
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
    ("a signing key handed to the suites", on_job("suites", lambda j: j.update(secrets=UPDATES_KEY))),
    ("a signing key read in the release job", put_on("release", "sign-blob", env=UPDATES_KEY)),
    ("the certificate read where the profile alone is asked", put_on("signer", "passkeys.py lasts", env={**OF_A_RELEASE, "APPLE_CERTIFICATE": HANDED["APPLE_CERTIFICATE"]})),
    ("a release that does not ask how long its signer lasts", remove_step("signer", "passkeys.py lasts")),
    ("the keys' environment before the commit is known", on_job("version", lambda j: j.update(environment="signing"))),
    ("the profile asked before the commit is known", needs_dropped("signer", "version")),
    ("images built before the signer is known to last", needs_dropped("images", "signer")),
    ("the app made before the signer is known to last", needs_dropped("app", "signer")),
    # The desktop app.
    ("no desktop app", lambda wf: wf["jobs"].pop("app")),
    ("the desktop app handed nothing", on_job("app", lambda j: j.pop("secrets"))),
    ("the desktop app handed every secret", on_job("app", lambda j: j.update(secrets="inherit"))),
    ("the desktop app handed one secret for another", on_job("app", lambda j: j["secrets"].update({TEAM: HANDED["APPLE_API_KEY"]}))),
    ("the desktop app handed one secret less", on_job("app", lambda j: j["secrets"].pop(PROFILE))),
    ("the desktop app handed another secret", on_job("app", lambda j: j["secrets"].update(HOMEBREW_TAP_TOKEN="${{ secrets.HOMEBREW_TAP_TOKEN }}"))),
    ("the desktop app handed the key of its updates", on_job("app", lambda j: j["secrets"].update(UPDATES_KEY))),
    ("the desktop app of what is no release", on_job("app", lambda j: j["with"].update(release=False))),
    ("the desktop app of what does not say what it is", on_job("app", lambda j: j.pop("with"))),
    ("the desktop app of another commit", on_job("app", lambda j: j.update(uses="cyfrworks/cyfr/.github/workflows/desktop.yml@main"))),
    ("the desktop app before the tag is checked", on_job("app", lambda j: j.pop("needs"))),
    *[(f"an update signed before {check} has passed", needs_dropped("updates", check)) for check in CHECKS],
    ("an update signed of what nobody checked", needs_dropped("updates", "app")),
    ("an update signed outside the environment", on_job("updates", lambda j: j.pop("environment"))),
    ("an update signed as a test's", put_on("updates", "app.py sign", env=UPDATES_KEY)),
    ("the key of the updates for a whole job", on_job("updates", lambda j: j.update(env=UPDATES_KEY))),
    ("the key of the updates for two steps", put_on("updates", "actions/checkout", env=UPDATES_KEY)),
    ("the key of the updates beside a compiler", add_step("updates", {"name": "x", "uses": "./.github/actions/rust"}, "app.py sign")),
    ("the packages by a name that another job may take", put_on("updates", "download-artifact", **{"with": {"name": "packages", "path": "app"}})),
    ("a candidate's signed app handed out", on_job("updates", lambda j: j["steps"][-1].pop("if"))),
    ("signed updates that nothing holds to what a release has", replace_in_step("updates", "app.py sign", "python3 -I scripts/release/app.py held app\n", "")),
    ("a release without its desktop app", needs_dropped("release", "updates")),
    ("images merged while the desktop app may still be red", needs_dropped("merge", "updates")),
    ("a release that never asks whether it has a desktop app", remove_step(TAG_JOB, "app.py systems")),
    ("a release that asks it as what is none", put_on(TAG_JOB, "app.py systems", env={"FOR_RELEASE": "false"})),
    ("a desktop app that nothing holds to what a release has", remove_step("release", "app.py held")),
    ("a desktop app that is held to the test key", put_on("release", "app.py held", env={})),
    ("a desktop app held to it once the release is signed", move_step("release", "app.py held", "release-note.sh")),
    ("a release's note that is silent of the desktop app", replace_in_step(
        "release", "app.py note", '{ echo; python3 -I scripts/release/app.py note "$RUNNER_TEMP/release/app"; } >> "$RUNNER_TEMP/release/notes.md"', "")),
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
    ("no APT_REFRESH build argument", withhold("images", BUILD, "build-args")),
    ("an APT_REFRESH that is not the archive's key", replace_in_step("images", KEY, "$(scripts/apt-key.sh)", "2026-10-15")),
    ("an APT_REFRESH read for the home's image alone", put_on("images", KEY, if_="matrix.image == 'cyfr'")),
    ("an APT_REFRESH read on amd64 alone", put_on("images", KEY, if_=IS_LOCUS + " && matrix.arch == 'amd64'")),
    ("an APT_REFRESH step after the build", move_step("images", KEY, None)),
    ("an exit before the APT_REFRESH key", replace_in_step("images", KEY, "apt_key=", "exit 0\napt_key=")),
    ("the APT_REFRESH key overwritten after it", replace_in_step("images", KEY, '"$GITHUB_OUTPUT"', '"$GITHUB_OUTPUT"\necho "key=2026-01-01" >> "$GITHUB_OUTPUT"')),
    ("whose programs run in Locus unproved", remove_step("images", "kept_home.py")),
    ("whose programs run in Locus proved on arm64 alone", put_on("images", "kept_home.py", if_=IS_LOCUS + " && matrix.arch == 'arm64'")),
    ("whose programs run in Locus proved on an image that was not pulled", put_on("images", "kept_home.py", env={"SET_OUT": "cyfr-locus:ci"})),
    # The hosting machine's image.
    ("the hosting machine's image beside the home's", needs_dropped("hosting", "images")),
    ("the hosting machine's image on the home's of another release",
     change_step("hosting", BUILD, lambda s: s["with"].update({"build-args": s["with"]["build-args"].replace("@${{ steps.home.outputs.digest }}", ":latest")}))),
    ("the hosting machine's image of no release",
     change_step("hosting", BUILD, lambda s: s["with"].update({"build-args": s["with"]["build-args"].splitlines()[0] + "\n"}))),
    ("the hosting machine's image without its program", withhold("hosting", BUILD, "build-contexts")),
    ("the hosting machine's image from the home's Dockerfile", give("hosting", BUILD, file="Dockerfile")),
    ("the home's digest of one architecture for both", give("hosting", "download-artifact", artifact_ids="${{ needs.images.outputs.cyfr-amd64 }}")),
    ("the home's digest by its name", give("hosting", "download-artifact", artifact_ids="", name="digest-cyfr-${{ matrix.arch }}")),
    ("a digest merged by its name", give("merge", "download-artifact", artifact_ids="", name="digest-${{ matrix.image }}-amd64")),
    ("a digest handed on by another job's number", on_job("images", lambda j: j["outputs"].update({"cyfr-amd64": "${{ steps.handed.outputs.artifact-id }}"}))),
    ("a merged digest by its name", give("release", "download-artifact", artifact_ids="", name="merged-cyfr")),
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
    ("the version named in the merge", add_step("merge", {"name": "x", "run": 'scripts/ci/tag-image.sh "$REGISTRY/cyfr" "$GITHUB_REF_NAME" "$(cat merged/digest)"'})),
    *[(f"{job} of an image that nobody asked for", remove_step(job, "publish.py pulls")) for job in ("images", "hosting", "merge")],
    ("an image asked for once it is attested", move_step("merge", "publish.py pulls", "merged/digest")),
    ("an image asked for on one system alone", replace_in_step("merge", "publish.py pulls", " linux/arm64", "")),
    # The images' names.
    ("no names", lambda wf: wf["jobs"].pop("names")),
    ("an image named before its release is shown", on_job("names", lambda j: j.update(needs=["complete", *CHECKS]))),
    ("the names of another release", on_job("names", lambda j: j.update({"with": {"version": "0.0.1"}}))),
    ("the names by another workflow", on_job("names", lambda j: j.update(uses="./.github/workflows/layer-cache.yml"))),
    ("contents: write on the names", on_job("names", lambda j: j["permissions"].update(contents="write"))),
    ("a digest that is gone when the release is made again", give("merge", "upload-artifact", retention_days=1)),
    ("a build's digest that is gone when the merge is run again", give("images", "upload-artifact", retention_days=1)),
    # The CLI release.
    ("packages: write on the CLI release", on_job("release", lambda j: j["permissions"].update(packages="write"))),
    ("the CLI release without the merge", needs_dropped("release", "merge")),
    ("the merged digests downloaded by pattern", merged_by_pattern),
    ("one merged digest not downloaded", lambda wf: wf["jobs"]["release"]["steps"].remove(
        next(s for s in wf["jobs"]["release"]["steps"] if f"outputs.{ENTERPRISE} " in str(s.get("with", {}).get("artifact-ids"))))),
    ("the CLI compiled from a cache other jobs write", withhold("release", "setup-go", "cache")),
    ("the CLI compiled from a cache other jobs write, said", give("release", "setup-go", cache=True)),
    ("another cosign", give("release", "cosign-installer", cosign_release="v3.0.0")),
    ("the scaffold packed without the digests", put_on("release", "scaffold.sh", run="scripts/release/scaffold.sh apps/codex/cyfr-scaffold.tar.gz\n")),
    ("the scaffold packed again after the validation",
     add_step("release", {"name": "x", "run": "scripts/release/scaffold.sh apps/codex/cyfr-scaffold.tar.gz\n"}, "sign-blob")),
    ("the manifest written before the scaffold", move_step("release", "manifest.sh", "scaffold.sh")),
    ("the schema fingerprint read from a tag", replace_in_step("release", "manifest.sh", '"$REGISTRY/cyfr@$cyfr"', '"$REGISTRY/cyfr:$GITHUB_REF_NAME"')),
    ("the hosting image's schema not asked", replace_in_step("release", "manifest.sh", ' "$REGISTRY/cyfr-enterprise@$enterprise"', "")),
    ("the hosting image's schema read from a tag",
     replace_in_step("release", "manifest.sh", "cyfr-enterprise@$enterprise", "cyfr-enterprise:$GITHUB_REF_NAME")),
    ("the schema not archived", remove_step("release", "schema-archive.py")),
    ("the schema archived of a tag's image", replace_in_step("release", "schema-archive.py", '"$REGISTRY/cyfr@$cyfr"', '"$REGISTRY/cyfr:$GITHUB_REF_NAME"')),
    ("the schema archived once the release is signed", move_step("release", "schema-archive.py", "release-note.sh")),
    ("the schema archived without the manifest's fingerprint", replace_in_step("release", "schema-archive.py", '"$schema"', '"$(scripts/release/schema.sh)"')),
    ("no manifest validation", remove_step("release", "--manifest")),
    ("the manifest validation with an if:", put_on("release", "--manifest", if_="github.event_name == 'push'")),
    ("the manifest validated inside the checkout", replace_in_step("release", "--manifest", '"$RUNNER_TEMP/release/release.json"', "apps/codex/release.json")),
    ("the manifest signed before its validation", move_step("release", "sign-blob", "--manifest")),
    ("a release that is tried again on the answer of its first try", remove_step("release", "release-commit.sh")),
    ("the commit asked about once the manifest is signed", move_step("release", "release-commit.sh", "release-note.sh")),
    ("a release that follows one its suites never saw", remove_step("release", "proved-against.sh")),
    ("the last release asked about once the manifest is signed", move_step("release", "proved-against.sh", "release-note.sh")),
    ("the last release asked about on the first try alone", put_on("release", "proved-against.sh", if_="github.run_attempt == 1")),
    ("continue-on-error on the last release's question", put_on("release", "proved-against.sh", **MAY_FAIL)),
    ("the last release compared with itself", replace_in_step("release", "proved-against.sh", '"$RUNNER_TEMP/proved/proved-against"', '<(scripts/ci/last-schema.sh schema)')),
    ("the commit asked about before the manifest is written", move_step("release", "release-commit.sh", "scaffold.sh")),
    ("the commit asked about again on the first try alone", put_on("release", "release-commit.sh", if_="github.run_attempt == 1")),
    ("continue-on-error on the commit's second proof", put_on("release", "release-commit.sh", **MAY_FAIL)),
    ("the release job without the right to read the runs", on_job("release", lambda j: j["permissions"].pop("actions"))),
    ("the release job without what was released before", withhold("release", "actions/checkout", "fetch-depth")),
    ("the images read as nobody that is signed in", remove_step("release", "docker/login-action")),
    ("the images read without the right to", on_job("release", lambda j: j["permissions"].pop("packages"))),
    ("an earlier run's draft left there", remove_step("release", "publish.py clear")),
    ("a draft removed for another commit's", replace_in_step("release", "publish.py clear", ' "$GITHUB_SHA"', "")),
    ("an earlier run's draft removed once there is another", move_step("release", "publish.py clear", None)),
    ("no manifest signature", remove_step("release", "sign-blob")),
    ("a manifest signature without --bundle", replace_in_step("release", "sign-blob", "--bundle", "--output-signature")),
    ("a manifest signed into the legacy bundle", replace_in_step("release", "sign-blob", " --new-bundle-format", "")),
    ("the manifest signed once", replace_in_step("release", "sign-blob", "scripts/ci/retry.sh ", "")),
    ("the manifest's bundle under another name", replace_in_step("release", "sign-blob", "release.json.sigstore.json", "release.json.bundle")),
    ("the release note not written", remove_step("release", "release-note.sh")),
    ("the release note written after GoReleaser", move_step("release", "release-note.sh", None)),
    ("GoReleaser before the manifest's signature", move_step("release", "goreleaser-action", "sign-blob")),
    ("GoReleaser without the release note", give("release", "goreleaser-action", args="release --clean")),
    ("GoReleaser's notes from another file", give("release", "goreleaser-action", args="release --clean --release-notes ${{ runner.temp }}/release/other.md")),
    ("another GoReleaser", give("release", "goreleaser-action", version="latest")),
    ("no RELEASE_MANIFEST_DIR on GoReleaser", change_step("release", "goreleaser-action", lambda s: s["env"].pop("RELEASE_MANIFEST_DIR"))),
    ("a RELEASE_MANIFEST_DIR that is not the manifest's",
     change_step("release", "goreleaser-action", lambda s: s["env"].update(RELEASE_MANIFEST_DIR="${{ runner.temp }}"))),
    # What completes the release.
    ("the release made once more to attest it", add_step("attest", {"uses": "goreleaser/goreleaser-action@" + "0" * 40})),
    ("the attestation before the release", lambda wf: (needs_dropped("attest", "release")(wf), wf["jobs"]["release"]["needs"].append("attest"))),
    ("the checksums not handed on", remove_step("release", "upload-artifact")),
    ("no attestation of the checksums", remove_step("attest", "attest-build-provenance")),
    ("the checksums of another run", give("attest", "download-artifact", run_id="1")),
    ("the attestation of another file", give("attest", "attest-build-provenance", subject_path="${{ runner.temp }}/other.txt")),
    ("the attestation not kept", remove_step("attest", "upload-artifact")),
    ("a release without its attestation", remove_step("complete", "download-artifact")),
    ("a release complete before its provenance", needs_dropped("complete", "provenance")),
    ("a release complete before its attestation", needs_dropped("complete", "attest")),
    ("nothing that completes the release", remove_step("complete", "publish.py add")),
    ("files added for another commit", replace_in_step("complete", "publish.py add", ' "$GITHUB_SHA"', ' "$(git rev-parse HEAD)"')),
    ("nothing said where the provenance is gone", remove_step("complete", "five days")),
    # The one act that shows it.
    ("a release that is never shown", lambda wf: [wf["jobs"].pop(job) for job in ("publish", "names")]),
    ("a release shown before its attestation and provenance", needs_dropped("publish", "complete")),
    ("a release shown by the job that makes it", add_step("release", {"name": "x", **SHOW})),
    ("a release shown by the job that completes it", add_step("complete", {"name": "x", **SHOW})),
    ("a release shown by hand", replace_in_step("publish", SHOWS_IT, SHOW["run"], 'gh release edit "$GITHUB_REF_NAME" --draft=false')),
    ("more done as it is shown", add_step("publish", {"name": "x", "run": "echo shown"})),
    ("more done before it is shown", add_step("publish", {"name": "x", "run": "echo shown"}, SHOWS_IT)),
    ("a showing that may fail", put_on("publish", SHOWS_IT, **MAY_FAIL)),
    ("a showing of another commit", replace_in_step("publish", SHOWS_IT, '"$GITHUB_SHA"', '"$(git rev-parse HEAD)"')),
    ("packages: write as it is shown", on_job("publish", lambda j: j["permissions"].update(packages="write"))),
    ("a file added once it is shown", lambda wf: (needs_dropped("complete", "release")(wf), needs_dropped("publish", "complete")(wf),
                                                     wf["jobs"]["complete"]["needs"].append("publish"))),
    ("the provenance of other files", replace_in_step("attest", "hashes=", "checksums.txt", "other.txt")),
    ("contents: write on the attestation", on_job("attest", lambda j: j["permissions"].update(contents="write"))),
    ("a check dropped from the attestation's needs", needs_dropped("attest", "security")),
    # The provenance.
    ("the provenance of another job's output", on_job("provenance", lambda j: j["with"].update({"base64-subjects": "x"}))),
    ("another provenance generator", on_job("provenance", lambda j: j.update(uses=PROVENANCE.replace("v2.1.0", "main")))),
    ("the provenance put into the release by its generator", on_job("provenance", lambda j: j["with"].update({"upload-assets": True}))),
]


NAMES_MUTANTS = [
    ("a run that a later one cancels", on_job("names", lambda j: j["concurrency"].update({"cancel-in-progress": True}))),
    ("two at a time", on_job("names", lambda j: j.pop("concurrency"))),
    ("a name that a run gives", replace_in_step("names", "publish.py names", 'scripts/release/publish.py names "$VERSION"', 'scripts/ci/tag-image.sh "$IMAGE" "$VERSION" "$DIGEST"')),
    ("the version in the line itself", replace_in_step("names", "publish.py names", '"$VERSION"', '"${{ inputs.version }}"')),
    ("names that may fail", put_on("names", "publish.py names", **MAY_FAIL)),
    ("contents: write", on_job("names", lambda j: j["permissions"].update(contents="write"))),
    ("a job more", lambda wf: wf["jobs"].update(notes=copy.deepcopy(PUBLISHES_NOTES))),
    ("started by a push", lambda wf: wf["on" if "on" in wf else True].update(push=None)),
]


def desktop_step(job, holds, change):
    def mutate(desktop, _):
        steps = desktop["jobs"][job]["steps"]
        change(next(step for step in steps if holds in json.dumps(step)), steps)

    return mutate


def in_desktop(change):
    return lambda desktop, _: change(desktop)


def desktop_takes(job, action, change):
    return desktop_step(job, f"actions/{action}", lambda step, steps: change(step, steps))


HANDED_MUTANTS = [
    *[(f"{job} takes cyfr-dial whatever its digest", desktop_takes(job, "cyfr-dial", lambda s, _: s["with"].pop("sha256"))) for job in ("mac-compile", "windows-sign", "linux-package")],
    ("cyfr-dial by its name alone", desktop_takes("linux-package", "cyfr-dial", lambda s, _: s.update({"uses": "actions/download-artifact@" + "0" * 40, "with": {"name": "dial-linux"}}))),
    ("a package without cyfr-dial", desktop_takes("windows-sign", "cyfr-dial", lambda s, steps: steps.remove(s))),
    ("the digest of another system's", desktop_takes("mac-compile", "cyfr-dial", lambda s, _: s["with"].update(sha256="${{ needs.dial.outputs.linux }}"))),
    ("what reaches a CYFR compiled for every kind of system", in_desktop(lambda w: w["jobs"]["dial"].update(strategy={"matrix": {"kind": ["macos", "windows", "linux"]}}))),
    ("what reaches a CYFR compiled for every system of its kind", desktop_step("dial", "dial.py", lambda s, _: s.update(run=s["run"].replace("$SYSTEMS", "$KIND")))),
    ("the digest of something else", desktop_step("dial", "dial.py", lambda s, _: s.update(run=s["run"].replace("256 dial.tar", "256 README.md")))),
    ("what the app shows whatever its digest", desktop_takes("linux-compile", "prism-web", lambda s, _: s["with"].pop("sha256"))),
    *[(f"{name} that looks at no digest", lambda _, actions, name=name: actions[name]["runs"]["steps"][1].update(
        run="\n".join(line for line in actions[name]["runs"]["steps"][1]["run"].splitlines() if "exit 1" not in line))) for name in BY_DIGEST],
]


def in_workflow(name, job, value):
    """Another workflow given a job more, or a job's changed."""
    return lambda _, workflows: workflows[name]["jobs"].update({job: value})


A_KEY, UPDATES = HANDED["APPLE_CERTIFICATE"], "${{ secrets.UPDATES_KEY }}"
A_STEP = {"runs-on": "ubuntu-latest", "timeout-minutes": 5}
# Mutants of desktop.yml, and of what else could read a signing key, each
# refused by check_desktop.
DESKTOP_MUTANTS = [
    ("homes that no system in the release is proved at", in_desktop(lambda w: w["jobs"]["homes"]["strategy"]["matrix"].update(arch=["amd64", "arm64"]))),
    ("started by a pull request", in_desktop(lambda d: d["on" if "on" in d else True].update(pull_request=None))),
    ("a release's unless it is said", in_desktop(lambda d: d["on" if "on" in d else True]["workflow_call"]["inputs"]["release"].update(default=True))),
    ("the updates' key asked of who calls it", in_desktop(lambda d: d["on" if "on" in d else True]["workflow_call"]["secrets"].update(UPDATES_KEY={"required": True}))),
    ("a name that whoever calls it may leave out", in_desktop(lambda d: d["on" if "on" in d else True]["workflow_call"]["secrets"][PROFILE].update(required=False))),
    ("the updates' key read where the app is signed", desktop_step("mac-sign", "mac/package.sh", lambda s, _: s["env"].update(KEY=UPDATES))),
    ("another secret of the repository's read", desktop_step("mac-compile", "tauri.sh", lambda s, _: s["env"].update(KEY="${{ secrets.HOMEBREW_TAP_TOKEN }}"))),
    ("a tag signed by hand", in_desktop(lambda d: d["jobs"]["mac-sign"].update({"if": "github.ref == 'refs/heads/main' || startsWith(github.ref, 'refs/tags/')"}))),
    ("who signs a tag asked by hand", in_desktop(lambda d: d["jobs"]["mac-key"].update({"if": "needs.web.outputs.macos != '[]' && (github.ref == 'refs/heads/main' || startsWith(github.ref, 'refs/tags/'))"}))),
    ("an app compiled after the question was cut off", in_desktop(lambda d: d["jobs"]["mac-compile"].update({"if": "${{ !failure() && !cancelled() && needs.web.outputs.macos != '[]' }}"}))),
    ("the signed app run with its name unhidden", desktop_step("mac-proof", "names.sh", lambda s, steps: steps.remove(s))),
    ("the signed app run before its name is hidden", desktop_step("mac-proof", "names.sh", lambda s, steps: steps.append(steps.pop(steps.index(s))))),
    ("that may write", in_desktop(lambda d: d.update(permissions={"contents": "write"}))),
    ("a job that may write", in_desktop(lambda d: d["jobs"]["linux-package"].update(permissions={"contents": "write"}))),
    ("a release's that can be cancelled", in_desktop(lambda d: d["concurrency"].update({"cancel-in-progress": True}))),
    ("the test key for a release", in_desktop(lambda d: d["env"].update(FOR_RELEASE="false"))),
    ("the test key for a release's compile", desktop_step("mac-compile", "tauri.sh", lambda s, _: s.update(env={"FOR_RELEASE": "false"}))),
    ("a job more", in_desktop(lambda d: d["jobs"].update(x={**A_STEP, "steps": []}))),
    # Where a key is read.
    ("a key for the whole workflow", in_desktop(lambda d: d["env"].update(KEY=A_KEY))),
    ("a key for a whole job", in_desktop(lambda d: d["jobs"]["mac-sign"].update(env=dict(HANDED)))),
    ("a key for a whole job that compiles", in_desktop(lambda d: d["jobs"]["linux-compile"].update(env={"KEY": A_KEY}))),
    ("a key in a job's container", in_desktop(lambda d: d["jobs"]["linux-compile"].update(container={"image": "x", "env": {"KEY": A_KEY}}))),
    ("a key handed on", in_desktop(lambda d: d["jobs"]["windows-sign"]["outputs"].update(key=A_KEY))),
    ("a key in a matrix", in_desktop(lambda d: d["jobs"]["linux-check"]["strategy"]["matrix"].update(key=[A_KEY]))),
    ("a key in a condition", desktop_step("web", "npm run build", lambda s, _: s.update({"if": "secrets.APPLE_CERTIFICATE != ''"}))),
    ("a key where the app is compiled", desktop_step("mac-compile", "tauri.sh", lambda s, _: s.update(env={"KEY": A_KEY}))),
    ("a key where the app is opened", desktop_step("mac-check", "check.sh", lambda s, _: s["env"].update(KEY=A_KEY))),
    ("a key for two steps", desktop_step("mac-sign", "shasum", lambda s, _: s["env"].update(KEY=A_KEY))),
    ("a key on a command line", desktop_step("mac-sign", "mac/package.sh", lambda s, _: s.update(run=s["run"] + A_KEY))),
    ("a key by index", desktop_step("linux-package", "package.sh", lambda s, _: s["env"].update(KEY="${{ secrets['APPLE_CERTIFICATE'] }}"))),
    ("a key in small letters", desktop_step("linux-package", "package.sh", lambda s, _: s["env"].update(KEY="${{ secrets.apple_certificate }}"))),
    ("every secret at once", desktop_step("linux-package", "package.sh", lambda s, _: s["env"].update(KEY="${{ toJSON(secrets) }}"))),
    ("another secret", desktop_step("linux-package", "package.sh", lambda s, _: s["env"].update(KEY="${{ secrets.HOMEBREW_TAP_TOKEN }}"))),
    ("the environment of the keys where the app is compiled", in_desktop(lambda d: d["jobs"]["mac-compile"].update(environment="signing"))),
    ("keys outside the environment", in_desktop(lambda d: d["jobs"]["mac-sign"].pop("environment"))),
    # The job that has them.
    ("a branch signed", in_desktop(lambda d: d["jobs"]["mac-sign"].pop("if"))),
    ("a branch that is asked who signs", in_desktop(lambda d: d["jobs"]["mac-key"].update({"if": "needs.web.outputs.macos != '[]'"}))),
    ("an app compiled before it is known who signs", in_desktop(lambda d: d["jobs"]["mac-compile"]["needs"].remove("mac-key"))),
    ("an app compiled that nobody can sign", in_desktop(lambda d: d["jobs"]["mac-compile"].update({"if": "${{ !cancelled() && needs.web.outputs.macos != '[]' }}"}))),
    ("the notary's key where nothing is signed", desktop_step("mac-key", "package.sh key", lambda s, _: s["env"].update(APPLE_API_KEY=HANDED["APPLE_API_KEY"]))),
    ("an app signed that is not the one compiled", desktop_step("mac-sign", "shasum", lambda s, steps: steps.remove(s))),
    ("keys beside a compiler", desktop_step("mac-sign", "mac/package.sh", lambda _, steps: steps.insert(1, {"name": "x", "uses": "./.github/actions/rust"}))),
    ("keys beside what npm brought", desktop_step("mac-sign", "mac/package.sh", lambda _, steps: steps.insert(1, {"name": "x", "run": "npm ci"}))),
    ("keys beside an action more", desktop_step("mac-sign", "mac/package.sh", lambda _, steps: steps.append({"name": "x", "uses": "a/b@" + "0" * 40}))),
    ("a program for Windows signed that is not the one compiled", desktop_step("windows-sign", "sha256sum -c", lambda s, steps: steps.remove(s))),
    ("an installer whose name may fail unseen", desktop_step("windows-sign", "app.py names", lambda s, _: s.update(
        run=s["run"].replace("name=$(python3", "echo $(python3")))),
    ("a release's installer signed by the trial's certificate", desktop_step(
        "windows-sign", "signer=nobody", lambda s, _: s.update(run="\n".join(s["run"].splitlines()[1:])))),
    # What is checked is what was made, and what goes on is what was checked.
    ("a check that does nothing", desktop_step("mac-check", "check.sh", lambda s, _: s.update(run="true"))),
    ("a check that is passed over", desktop_step("mac-check", "check.sh", lambda s, _: s.update({"if": False}))),
    ("a check of Windows that is passed over", desktop_step("windows-check", "check.ps1", lambda s, _: s.update({"if": False}))),
    ("a check of Linux that does nothing", desktop_step("linux-check", "check.sh", lambda s, _: s.update(run="true"))),
    ("a check that may fail", desktop_step("linux-check", "check.sh", lambda s, _: s.update({"continue-on-error": True}))),
    ("a check whose failure is ignored", desktop_step("linux-check", "check.sh", lambda s, _: s.update(run=s["run"].rstrip() + " || true"))),
    ("a package checked that another job put there", desktop_step("mac-check", "download-artifact", lambda s, _: s.update({"with": {"name": "cyfr-macos-arm64", "path": "package"}}))),
    ("a package taken that another job put there", desktop_step("packages", "download-artifact", lambda s, _: s.update({"with": {"pattern": "cyfr-*", "path": "app", "merge-multiple": True}}))),
    ("packages of another run", desktop_step("packages", "download-artifact", lambda s, _: s["with"].update({"run-id": "1"}))),
    ("a system that is not checked", in_desktop(lambda d: d["jobs"]["packages"]["needs"].remove("windows-check"))),
    # Nor does one go on that was not held to its wall and its lock.
    ("a proof of Linux at one kind of screen alone", in_desktop(lambda d: d["jobs"]["linux-proof"]["strategy"]["matrix"].update(screen=["x11"]))),
    ("a proof of Linux of one package alone", in_desktop(lambda d: d["jobs"]["linux-proof"]["strategy"]["matrix"].update(package=["deb"]))),
    ("a proof of Linux that passes over one of its desktops", in_desktop(lambda d: d["jobs"]["linux-proof"]["strategy"]["matrix"].update(exclude=[{"package": "rpm"}]))),
    ("a proof of Windows with no Windows Hello", in_desktop(lambda d: d["jobs"]["windows-proof"]["strategy"]["matrix"].update(machine=["windows-2025"]))),
    ("a proof of Windows on one processor alone", in_desktop(lambda d: d["jobs"]["windows-proof"]["strategy"]["matrix"].update(machine=["windows-11-arm"]))),
    ("a proof of Windows on the same machine, whatever its job is for", in_desktop(lambda d: d["jobs"]["windows-proof"].update({"runs-on": "windows-2025"}))),
    ("a proof of Linux of the same package, whatever its job is for", desktop_step("linux-proof", "proof.mjs", lambda s, _: s["env"].update(PACKAGE="deb"))),
    *[mutant for system in ("mac", "windows", "linux") for mutant in (
        (f"a proof of {system}'s that nobody waits for", in_desktop(lambda d, job=f"{system}-proof": d["jobs"]["packages"]["needs"].remove(job))),
        (f"packages whatever {system}'s proof said", in_desktop(lambda d, word=f" && needs.{system}-proof.result == 'success'": d["jobs"]["packages"].update(
            {"if": " ".join(d["jobs"]["packages"]["if"].split()).replace(word, "")}))),
        (f"a proof of {system}'s that does nothing", desktop_step(f"{system}-proof", "proof.mjs", lambda s, _: s.update(run="true"))),
        (f"a proof of {system}'s that is passed over", desktop_step(f"{system}-proof", "proof.mjs", lambda s, _: s.update({"if": False}))),
        (f"a proof of {system}'s with no app beside it", desktop_step(f"{system}-proof", "proof.mjs", lambda s, _: s.update(run=s["run"].replace("beside pictures", "package pictures")))))],
    *[(f"a proof of {system}'s on a package that another job put there", desktop_step(f"{system}-proof", '"path": "package"', lambda s, _: s.update({"with": {"name": "beside", "path": "package"}})))
      for system in ("mac", "windows", "linux")],
    ("a proof of Linux at an X server's screen, whatever its job is for", desktop_step("linux-proof", "proof.mjs", lambda s, _: s["env"].update(SCREEN="x11"))),
    ("a proof that says nothing of its screen", desktop_step("linux-proof", "proof.mjs", lambda s, _: s.update(run=s["run"].replace(' "--$SCREEN"', "")))),
    *[(f"a proof of {system}'s by a shell that runs nothing", in_desktop(lambda d, system=system: d["jobs"][f"{system}-proof"].update(defaults={"run": {"shell": "true {0}"}})))
      for system in ("mac", "windows", "linux")],
    ("a proof whose failure is the script's own to pass over", desktop_step("mac-proof", "proof.mjs", lambda s, _: s.update(run=f"set +e\n{s['run']}\nexit 0"))),
    ("packages whatever the checks said", in_desktop(lambda d: d["jobs"]["packages"].update({"if": f"always() && ({REVIEWED})"}))),
    ("packages of a check that was cut off by its bound", in_desktop(lambda d: d["jobs"]["packages"].update({"if": f"!failure() && !cancelled() && ({REVIEWED})"}))),
    *[(f"packages of what {check} was cut off from", in_desktop(lambda d, one=one: d["jobs"]["packages"].update(
        {"if": " ".join(d["jobs"]["packages"]["if"].split()).replace(one, one.replace("== 'success'", "!= 'failure'"))})))
      for check, one in zip(("the Mac's checks", "Windows' checks", "Linux's checks"), CHECKED)],
    *[(f"packages without {check}'s own word", in_desktop(lambda d, one=one: d["jobs"]["packages"].update(
        {"if": " ".join(d["jobs"]["packages"]["if"].split()).replace(one + " && ", "")})))
      for check, one in zip(("the Mac's checks", "Windows' checks", "Linux's checks"), CHECKED)],
    ("packages that nothing holds to what a release has", desktop_step("packages", "app.py packed", lambda s, steps: steps.remove(s))),
    ("something else handed on", desktop_step("packages", "upload-artifact", lambda s, _: s["with"].update(path="other/*"))),
    ("the number of something else handed on", in_desktop(lambda d: d["jobs"]["packages"]["outputs"].update(packages="${{ needs.mac-sign.outputs.package }}"))),
    *[(f"a test's package of {job} by a release's name", desktop_step(job, "upload-artifact", lambda s, _: s["with"].update(name=s["with"]["name"].replace("${{ env.A_TEST }}", ""))))
      for job in ("mac-sign", "windows-sign", "linux-package", "packages")],
    ("every package called a release's", in_desktop(lambda d: d["env"].update(A_TEST=""))),
    ("a package gone when a job is run again", desktop_step("linux-package", "upload-artifact", lambda s, _: s["with"].update({"retention-days": 1}))),
    # A release is held up by no system that it leaves out.
    ("a system made that is left out", in_desktop(lambda d: d["jobs"]["windows-compile"].pop("if"))),
    ("every processor whatever is left out", in_desktop(lambda d: d["jobs"]["linux-check"]["strategy"]["matrix"].update(arch=["amd64", "arm64"]))),
    ("the systems not asked for", desktop_step("web", "app.py systems", lambda s, steps: steps.remove(s))),
    # What it is made by.
    ("a cache", desktop_step("mac-compile", "tauri.sh", lambda _, steps: steps.insert(1, {"name": "x", "uses": "actions/cache@" + "0" * 40}))),
    ("a package that lists nothing of others", desktop_step("linux-compile", "licences.py", lambda s, steps: steps.remove(s))),
    ("Go's cache", desktop_step("dial", "setup-go", lambda s, _: s["with"].pop("cache"))),
    ("npm's cache", desktop_step("mac-compile", "setup-node", lambda s, _: s["with"].pop("package-manager-cache"))),
    ("an action by its tag", desktop_step("linux-package", "download-artifact", lambda s, _: s.update(uses="actions/download-artifact@v8"))),
    # Other workflows.
    ("a key in another workflow", in_workflow("full.yml", "x", {**A_STEP, "steps": [{"env": {"KEY": A_KEY}}]})),
    ("the updates' key in another workflow", in_workflow("full.yml", "x", {**A_STEP, "steps": [{"env": {"KEY": UPDATES}}]})),
    ("a key in another workflow, in small letters", in_workflow("full.yml", "x", {**A_STEP, "steps": [{"env": {"KEY": "${{ secrets.updates_key }}"}}]})),
    ("a key in another workflow, by index", in_workflow("full.yml", "x", {**A_STEP, "steps": [{"env": {"KEY": "${{ secrets['UPDATES_KEY'] }}"}}]})),
    ("every secret at once in another workflow", in_workflow("full.yml", "x", {**A_STEP, "steps": [{"env": {"KEY": "${{ toJSON(secrets) }}"}}]})),
    ("the environment of the keys in another workflow", in_workflow("full.yml", "x", {**A_STEP, "environment": {"name": "signing"}, "steps": []})),
    ("the environment of the keys, spelled otherwise", in_workflow("full.yml", "x", {**A_STEP, "environment": "Signing", "steps": []})),
    ("the environment of the keys by an expression", in_workflow("full.yml", "x", {**A_STEP, "environment": "${{ format('sign{0}', 'ing') }}", "steps": []})),
    ("an old key of Apple's in another workflow", in_workflow("full.yml", "x", {**A_STEP, "steps": [{"env": {"KEY": "${{ secrets.APPLE_PASSWORD }}"}}]})),
    ("every secret handed on by another workflow", in_workflow("full.yml", "x", {"uses": "./.github/workflows/suites.yml", "secrets": "inherit"})),
    ("every secret handed to it", in_workflow("full.yml", "x", {"uses": "./.github/workflows/desktop.yml", "secrets": "inherit"})),
    ("every secret handed to it by the rehearsal", lambda _, w: w["release-rehearsal.yml"]["jobs"]["app"].update(secrets="inherit")),
    ("another secret handed to it by the rehearsal", lambda _, w: w["release-rehearsal.yml"]["jobs"]["app"]["secrets"].update(HOMEBREW_TAP_TOKEN="${{ secrets.HOMEBREW_TAP_TOKEN }}")),
    ("the app made by a workflow more", in_workflow("full.yml", "x", {"uses": "./.github/workflows/desktop.yml", "secrets": HANDED})),
    ("a rehearsal that is a release's", lambda _, w: w["release-rehearsal.yml"]["jobs"]["app"].update({"with": {"release": True}})),
    ("a rehearsal for a pull request that is handed the keys", lambda _, w: w["release-rehearsal.yml"]["jobs"]["app"].pop("if")),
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


def action_again(change):
    return on_action(lambda runs: change(ci_step(runs, lambda s: s.get("name") == "Build it without the layer cache")))


def action_asks(change):
    return on_action(lambda runs: change(ci_step(runs, lambda s: "buildx history logs" in str(s.get("run")))))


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
    ("the action's BuildKit by a tag that moves", on_action(lambda runs: ci_step(runs, lambda s: "setup-buildx" in str(s.get("uses"))).pop("with"))),
    ("the action building a second time with no key", on_action(lambda runs: runs["steps"].append(
        {"name": "Build again", "shell": "bash", "run": "docker build -f Dockerfile.locus ."}))),
    ("the action's second build with the cache", action_again(lambda s: s["with"].update({"cache-from": "type=registry,ref=ghcr.io/cyfrworks/cyfr-buildcache:locus"}))),
    ("the action's second build with no key", action_again(lambda s: s["with"].pop("build-args"))),
    ("the action's second build whatever came of the first", action_again(lambda s: s.update({"if": "always()"}))),
    ("the action's second build after any failure", action_asks(lambda s: s.update(run=s["run"].replace("|| exit 1", "|| true")))),
    ("the action's second build though the question was refused", action_asks(lambda s: s.update({"continue-on-error": True}))),
    ("the action's second build with the question answered before it is asked", action_asks(lambda s: s.update(run="exit 0\n" + s["run"]))),
    ("the action's question with no pipefail", action_asks(lambda s: s.update(shell="bash {0}"))),
    ("the action's question asked of the home's image too", action_asks(lambda s: s.update(run=s["run"].replace('[ "$IMAGE" = locus ] || exit 1\n', "")))),
    ("the action with a step after its second build", on_action(lambda runs: runs["steps"].append({"shell": "bash", "run": "true"}))),
    ("the action's second build with nothing asked", on_action(lambda runs: runs["steps"].pop(-2))),
    ("the action's first build failing without a word", action_build(lambda s: s.pop("continue-on-error"))),
    ("the action building a third time", on_action(lambda runs: runs["steps"].append(dict(runs["steps"][-1])))),
]


def on_suite(job, change):
    return lambda suites, action: change(suites["jobs"][job])


def step_of(job, holds):
    return next(s for s in job["steps"] if holds(s))


def app_test(job):
    return step_of(job, lambda s: "tries.sh" in str(s.get("run")))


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
    ("the tries of the app's windows gone", on_suite("desktop", lambda j: app_test(j).update({"run": app_test(j)["run"].replace("tests/prism-app-proof/tries.sh\n", "")}))),
    ("the tries of the app's windows with a failure that does not count", on_suite("desktop", lambda j: app_test(j).update({"run": app_test(j)["run"].replace("tries.sh", "tries.sh || true")}))),
    ("the desktop app's proof gone", on_suite("desktop", lambda j: app_test(j).update({"run": app_test(j)["run"].rsplit("node ", 1)[0]}))),
    ("the desktop app's proof of somebody new gone", on_suite("desktop", lambda j: j["steps"].remove(step_of(j, lambda s: "newcomer.mjs" in str(s.get("run")))))),
    ("the desktop app's proof of somebody new that may fail", on_suite("desktop", lambda j: step_of(j, lambda s: "newcomer.mjs" in str(s.get("run"))).update({"continue-on-error": True}))),
    ("the desktop app's test that may fail", on_suite("desktop", lambda j: app_test(j).update({"continue-on-error": True}))),
    ("the desktop app's test left out", on_suite("desktop", lambda j: app_test(j).update({"if": "false"}))),
    ("the desktop app's test in a shell that runs nothing", on_suite("desktop", lambda j: app_test(j).update({"shell": "true {0}"}))),
    ("the desktop's job in a shell that goes on after a failure", on_suite("desktop", lambda j: j.update({"defaults": {"run": {"shell": "bash {0}"}}}))),
    ("the desktop's job passed over", on_suite("desktop", lambda j: j.update({"if": "false"}))),
    ("the desktop's job that may fail", on_suite("desktop", lambda j: j.update({"continue-on-error": True}))),
    ("the custody of a teller of its own", on_suite("custody", lambda j: step_of(j, lambda s: "proof.py" in str(s.get("run"))).update(
        run="python3 -I crates/teller/tests/custody-proof/proof.py --runs 1"))),
    ("a runner of its own", drop("locus-bins", lambda s: "runner.sh take" in str(s.get("run")))),
    ("a job more that nobody says the images of", lambda suites, action: suites["jobs"].update(more={"steps": []})),
    ("a job of sources that builds an image", add("codex", {"uses": IMAGE_BUILD, "with": {"image": "cyfr", "write": "false"}}, 0)),
    *[(f"{proof} on a daemon of its own", swap(name, lambda s, proof=proof: proof in str(s.get("run")), {
        "name": "Test", "run": proof, "env": {"RELEASE_BOOT_IMAGE": HOME}})) for proof, name in HOSTING_PROOFS.items()],
    ("the home's image pulled where the hosting machine's has it", add("homes", SET_OUT[HOME], 1)),
    ("the home's image as this run built it, for no other to be made on", drop("homes", lambda s: s.get("run") == IN_ITS_PLACE[HOSTS]["run"])),
    ("the homes' browsers on no proof", drop("homes", lambda s: "multi-home-smoke" in str(s.get("run")))),
    ("the hosting machine's image made again for a release", add("homes", {"run": IN_ITS_PLACE[HOSTS]["run"]}, -1)),
    ("the hosting machine's image made for a release, in its place", swap("hosting", lambda s: "hosting-image.sh" in str(s.get("run")), {"run": IN_ITS_PLACE[HOSTS]["run"]})),
    *[(f"the release's hosting image not set out, in {job}", on_suite(job, lambda j: j["steps"].remove(step_of(j, lambda s: HOSTS in str(s.get("with")))))) for job in ("hosting", "homes")],
    ("which release was proved against not handed on", on_suite("update", lambda j: j["steps"].pop())),
    ("which release was proved against not written down", on_suite("update", lambda j: j["steps"][-2].update(
        run=j["steps"][-2]["run"].replace(' --record "$RUNNER_TEMP/proved-against"', "")))),
    ("which release was proved against handed on though the proof failed", on_suite("update", lambda j: j["steps"][-1].update({"if": "always()"}))),
    ("which release was proved against gone when the release is tried again", on_suite("update", lambda j: j["steps"][-1]["with"].update({"retention-days": 1}))),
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
    ("no publication test", remove_step("tooling", PUBLISH_TEST)),
    ("continue-on-error on the publication test", put_on("tooling", PUBLISH_TEST, **MAY_FAIL)),
    ("no test of a release that is cut off", remove_step("tooling", CUT_TEST)),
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
    ("the installer not summed", lambda c: c["checksum"]["extra_files"].pop(1)),
    ("the browser kernel not summed", lambda c: c["checksum"]["extra_files"].pop(2)),
    ("the schema's archive not summed", lambda c: c["checksum"]["extra_files"].pop(3)),
    ("the desktop app not summed", lambda c: c["checksum"]["extra_files"].pop(4)),
    ("what the app updates by not summed", lambda c: c["checksum"]["extra_files"].pop()),
    *[(f"a release with {key}", lambda c, key=key: c["release"].update({key: True})) for key in (
        "skip_upload", "use_existing_draft", "replace_existing_draft", "replace_existing_artifacts", "disable")],
    ("a release that GoReleaser shows", lambda c: c["release"].update(draft=False)),
    ("a release that GoReleaser shows, unsaid", lambda c: c["release"].pop("draft")),
    ("a file more summed", lambda c: c["checksum"]["extra_files"].append({"glob": "dist/other"})),
    ("the changelog disabled", lambda c: c.update(changelog={"disable": True})),
    ("the changelog disabled by a template", lambda c: c.update(changelog={"disable": "{{ true }}"})),
    *[(f"{glob} not attached", attach(lambda files, glob=glob: files.remove({"glob": glob}))) for glob in ATTACHED],
    ("release.json attached from the workdir", attach(lambda files: files[2].update(glob="release.json"))),
    ("the bundle attached by a wildcard", attach(lambda files: files[3].update(glob="{{ .Env.RELEASE_MANIFEST_DIR }}/*"))),
    ("a second release.json attached", attach(lambda files: files.append({"glob": "dist/release.json"}))),
    ("an installer of an app attached that nobody held to anything", attach(lambda files: files.append({"glob": "dist/CYFR-{{ .Version }}-linux-amd64.deb"}))),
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

    real, names, full, suites, codex_ci, desktop, goreleaser = map(loaded, (RELEASE, NAMES_YML, FULL, SUITES, CODEX_CI, DESKTOP_YML, GORELEASER))
    files, ci = dockerfiles(), ci_build_sources()
    candidate, security = (suites, ci[1]["candidate-image"]), ci[0]["security.yml"]
    for name, reason in [
        ("release.yml", refusal(real, full)),
        ("names.yml", check_names(names)),
        ("suites.yml", check_publish_test(suites, full)),
        ("the images the suites run on", check_candidate(*candidate)),
        ("security.yml", check_advisories(security)),
        ("desktop.yml", check_desktop(desktop, ci[0])),
        ("what desktop.yml hands on", check_handed(desktop, ci[1])),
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
    failures += documents_accepted("names.yml", names, NAMES_MUTANTS, check_names)
    failures += documents_accepted("suites.yml", suites, SUITES_MUTANTS, lambda wf: check_publish_test(wf, full))
    failures += documents_accepted("the images the suites run on", candidate, CANDIDATE_MUTANTS, lambda mutant: check_candidate(*mutant))
    failures += documents_accepted("security.yml", security, ADVISORIES_MUTANTS, check_advisories)
    failures += documents_accepted("desktop.yml", (desktop, ci[0]), DESKTOP_MUTANTS, lambda mutant: check_desktop(*mutant))
    failures += documents_accepted("what desktop.yml hands on", (desktop, ci[1]), HANDED_MUTANTS, lambda mutant: check_handed(*mutant))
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
    failures += held(BUMP_SH, BUMP_MUTANTS, bump_failure)
    failures += held(RELEASE_SH, RELEASE_SH_MUTANTS, helper_failure)
    failures += held(RELEASE_NOTE_SH, RELEASE_NOTE_MUTANTS, release_note_failure)
    reason = bump_with_cargo(read_text(BUMP_SH))
    failures += [reason] if reason else []
    found, modes = manifest_mode_failures(version)
    failures += found

    for line in failures:
        print(f"FAIL: {line}")
    if failures:
        return 1
    accepted, no_versions = version_vectors()
    print(
        f"tag pipeline ok: release.yml, desktop.yml, suites.yml's publication test, .goreleaser.yml and its rehearsal, CI's image builds and "
        f"the Dockerfiles; the tag check run in {tags} cases, the scaffold, bump.sh and release.sh for {len(accepted)} versions and against "
        f"{len(no_versions)}, release.json made and refused, the release note, and {modes} manifest-mode cases, under {range_locale()}, "
        f"{'with' if shutil.which('cargo') else 'without'} the real cargo; "
        f"{len(refused)} fixtures refused, and mutants: {len(MUTANTS)} of release.yml, {len(NAMES_MUTANTS)} of names.yml, {len(SUITES_MUTANTS)} of suites.yml, {len(CANDIDATE_MUTANTS)} of the images it runs on, {len(ADVISORIES_MUTANTS)} of security.yml, {len(DESKTOP_MUTANTS)} of desktop.yml, "
        f"{len(REHEARSAL_MUTANTS)} of codex-ci.yml, {len(CI_BUILD_MUTANTS)} of CI's image builds, {len(GORELEASER_MUTANTS)} of .goreleaser.yml, "
        f"{len(layers)} of the Dockerfiles, {len(VERSION_SH_MUTANTS)} of version.sh, {len(SCAFFOLD_MUTANTS)} of scaffold.sh, "
        f"{len(SCHEMA_MUTANTS)} of schema.sh, {len(MANIFEST_MUTANTS)} of manifest.sh, {len(BUMP_MUTANTS)} of bump.sh, {len(RELEASE_SH_MUTANTS)} of release.sh and "
        f"{len(RELEASE_NOTE_MUTANTS)} of release-note.sh; {vectors} manifest vectors and {versions} versions held to the rule, which "
        f"{len(RULE_MUTANTS)} other rules and {len(file_mutants)} mutants of the vector file fail"
    )
    return 0


def main(argv):
    try:
        return manifest_mode(argv) if argv else graph_mode()
    finally:
        for keeper in _SCRATCH[1:]:
            keeper.stdin.close()
            keeper.wait()
            if os.path.exists(_SCRATCH[0]):
                print(f"this run's folder could not be put away: {_SCRATCH[0]}", file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
