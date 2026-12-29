<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# runtime image tests

These suites run the Locus image (`Dockerfile.locus`) as
`docker-compose.yml`'s `locus` service behind its guard, with one home's
file and all three roles, of which they ask the runtime, layered with
`compose.runtime.yml` for the image under test, a loopback port, a folder of homes of the project's own
and the pool settings a case chooses, against a scripted control plane on
this machine: a home, which dials that port and keeps its stream to its
Locus as CYFR does. They read what only
the image shows: the runners' processes, uids, homes, memory groups and
memory, and the runtime's CPU and the container's log. The `locus` job of
`.github/workflows/suites.yml` runs `runners.py` (which runs
`memory.py`'s cases), `namespace.py` and `canary.py`, each as a step of
its own, and `.github/workflows/full.yml` runs `canary_test.py`, which
needs no image; `memory.py --measure` stays a manual measurement.

| Suite | What it shows |
|---|---|
| `runners.py` | as compose runs it: nine runs at once each given a runner, runners ended at their bounds, settlement and cleanup, a home gone for a moment and one gone for good, a home whose file is removed, no packet of Locus's at the home's address, a run's two computing children on a runner of one processor and of two, the relay, pinned egress, attached requests and the shipped model reagents' requests, the service's own memory within its count under a burst of answers and a fetch, the queue age of a fresh runner, and `memory.py`'s cases |
| `memory.py` | every runner in a memory group of its own at the service's bound, and no runner at all without `writable-cgroups=true`; `--measure` prints each workload's group peak |
| `namespace.py` | each runner in a user and network namespace of its own, with no route out; it fails before its first step where `user.max_user_namespaces` is 0, or where `kernel.apparmor_restrict_unprivileged_userns` is 1 and `docker info` lists no `name=apparmor` security option |
| `canary.py` | the credential canary: a credential CYFR attaches to a guest's request reaches neither the runner nor the worker service |

The suites share `stack.py` (the service under compose, and the observer
that reads inside the container), `control_plane.py` (a home as the tests
script it) and `worker_auth.py` (the worker wire's keys, headers and seals,
held to the vectors of `contracts/vectors/`). The control plane's end of the
stream is a small Go program over the keeper's own package,
`apps/locus/keeper/internal/runtime/runtimetest/home`, which a suite builds
as it starts and no image carries;
`stack.py` builds on `tests/imagesuite.py`, which the builder and
backends image suites share too, and which `tests/imagesuite_test.py`
checks without Docker. The guests are the runner's own test reagents
under `tests/wasm/`: the probe (`tests/wasm/probe/`), whose calls hold
memory, fetch, read the vault and run children, and `echo` and `spin`.

## Running

```sh
tag=$(scripts/image.sh locus)
python3 tests/locus-runtime-image/runners.py "$tag"
python3 tests/locus-runtime-image/canary.py "$tag"
python3 -I tests/locus-runtime-image/namespace.py "$tag"
python3 tests/locus-runtime-image/memory.py "$tag" --measure
```

`scripts/image.sh locus` builds the Locus image from this checkout's tree,
or reuses the build of any worktree at the same inputs, and prints its
tag; its header says what the tag hashes, and `scripts/janitor.sh`'s when
the image goes.

On the verification host each suite, and `memory.py --measure`, takes one
quarter of the machine,
`scripts/heavy-check.sh -- python3 tests/locus-runtime-image/runners.py "$tag"`.
The quarter bounds the suite's own processes. The service's containers
are started by Compose without the quarter's processors and run where
Docker puts them, so `memory.py --measure` is measured beside whatever
else the host runs.
`PROOF_RUN_PREFIX` prefixes every compose project, container and
temporary directory a run makes (`tests/browser/README.md`, Run names). A TERM or INT ends a suite with its compose project and its
temporary directories removed.
They need Docker Engine 28 or later with Compose on a cgroup v2 host that
allows unprivileged user namespaces (`docker-compose.yml`'s `locus` service says
why), Python 3, and Go as `apps/locus/keeper/go.mod` says. Each case prints an `ok:` line per assertion and
stops at the first `FAIL:`.

## The credential canary

`canary.py`'s scenario `credential_canary` runs the probe reagent
(`tests/wasm/probe/`), whose call names its connection on one request to
an upstream on this machine that reflects the request's headers and body,
asks its vault for the attached field, and writes everything it saw to an
event and its output. The control plane attaches
a canary value as CYFR does and masks it out of the answer. While the
attempt's close is held, the observer reads the runner's process memory
(`/proc/PID/mem`, every readable mapping), the worker service's, and the
runner's tmpfs home, recursively: every entry's name, every symlink's target
and every regular file's contents; the attempt is then killed so the service reports the
runner's exit. The canary must be in none of these, nor in the container's
log, the exit report, the attach answer, the event, the output or anything
sent to the control plane, and must be in the upstream's log.

Its positive control plants another canary in a disclosed field on
another athanor's runner, which its guest reads and writes out, and the
same dump must find it, so a clean dump reads what it claims to. Before
that runner's home is read, values are planted in it as a directory's
name, a file's contents inside it, a file's name and a symlink's target,
and the home dump must find each. The control's verdicts are given before
the canary's.
