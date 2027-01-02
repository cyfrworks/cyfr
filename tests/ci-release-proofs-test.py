#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""How scripts/release/publish.py looks at a release's two proofs, by the real
verifiers on proofs that were really signed.

CYFR's own are made by a release alone, so these are of others, made by the same
two: the attestation of the checksums.txt of nektos/act v0.2.99, by GitHub's
action in a release.yml on a tag (tests/release-proofs), and a provenance that
comes with SLSA's verifier, which its generator v2.1.0 made on a tag. Each is held
to whose it is, and then to everything that it is not.

    python3 -I tests/ci-release-proofs-test.py

Needs gh and Go, and the network: both verifiers ask Sigstore for its keys. Exit 0,
1 when a case fails.
"""
import base64, importlib.util, json, os, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.dont_write_bytecode = True


def publisher(source, workflow):
    """publish.py, as if the releases were that repository's."""
    spec = importlib.util.spec_from_file_location("publish", ROOT / "scripts/release/publish.py")
    its = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(its)
    its.SOURCE, its.WORKFLOW = source, workflow
    return its


def changed(file, folder, name, change):
    """The proof, with something in its envelope changed."""
    it = json.loads(file.read_bytes())
    change(it.get("dsseEnvelope", it))
    to = Path(folder, name)
    to.write_text(json.dumps(it))
    return to


def other_subject(envelope):
    said = json.loads(base64.b64decode(envelope["payload"]))
    said["subject"] = said["subject"][:1]
    envelope["payload"] = base64.b64encode(json.dumps(said).encode()).decode()


def main():
    act = ROOT / "tests/release-proofs"
    ACT = ("nektos/act", ".github/workflows/release.yml", act / "checksums.txt.attestation.json", act / "checksums.txt", "v0.2.99", "9ae6f10002ba61c3af7112d2a2df1458e22d872a")
    verifier = publisher("", "").SLSA_VERIFIER
    module, _, at = verifier.partition("/cli/")
    held = json.loads(subprocess.run(["go", "mod", "download", "-json", f"{module}@{at.partition('@')[2]}"], cwd=ROOT / "apps/codex", check=True, capture_output=True).stdout)
    subprocess.run(["go", "run", verifier, "version"], cwd=ROOT / "apps/codex", check=True, capture_output=True)
    slsa = Path(held["Dir"], "cli/slsa-verifier/testdata/gha_generic/v2.1.0/binary-linux-amd64-push-v14.2")
    SLSA = ("slsa-framework/example-package", ".github/workflows/verifier-e2e.all.workflow_dispatch.main.all.slsa3.yml",
            slsa.with_name(slsa.name + ".intoto.jsonl"), slsa, "v14.2", "4d329c75e7ec1725f7c9ce917a8799d408d06be3")
    with tempfile.TemporaryDirectory(prefix=os.environ.get("PROOF_RUN_PREFIX", "") + "cyfr-release-proofs.") as folder:
        other = Path(folder, "other")
        other.write_text("other\n")
        cases = []
        for kind, asks, (source, workflow, file, of, version, commit) in (("attestation", "attested", ACT), ("provenance", "proven", SLSA)):
            mine = (source, workflow, file, of, version, commit)

            def but(what, says, asks=asks, kind=kind, mine=mine, **given):
                cases.append((f"{kind}: {what}", asks, tuple(given.get(key, it) for key, it in zip(("source", "workflow", "file", "of", "version", "commit"), mine)), says))
            but("what was signed, as it is", None)
            # So that what is changed below is not refused for how it is written.
            but("what was signed, written again", None, file=changed(file, folder, f"{kind}-again.json", lambda it: None))
            but("no signature", "has no signature", file=changed(file, folder, f"{kind}-none.json", lambda it: it.update(signatures=[])))
            but("an empty signature", "has no signature", file=changed(file, folder, f"{kind}-empty.json", lambda it: it["signatures"][0].update(sig="")))
            but("another's signature", "is not a proof of", file=changed(file, folder, f"{kind}-others.json", lambda it: it["signatures"][0].update(sig=base64.b64encode(b"another").decode())))
            but("something else signed", "is not a proof of", file=changed(file, folder, f"{kind}-changed.json", other_subject if kind == "attestation" else
                                                                          lambda it: it.update(payload=base64.b64encode(base64.b64decode(it["payload"]).replace(b"v14.2", b"v14.3")).decode())))
            but("of a repository that is not it", "is not a proof of", source="cyfrworks/cyfr")
            but("of a workflow that is not it", "is not a proof of" if kind == "attestation" else "not of .github/workflows/other.yml", workflow=".github/workflows/other.yml")
            but("of a tag that is not it", "is not a proof of", version="v0.0.1")
            but("of a commit that is not it", "is not a proof of" if kind == "attestation" else f"not of {workflow} at {'0' * 40}", commit="0" * 40)
            but("of a file that is not it", "is not a proof of", of=other)

        def told(case):
            what, asks, (source, workflow, file, of, version, commit), says = case
            its = publisher(source, workflow)
            try:
                subjects = getattr(its, asks)(file, of, version, commit)
            except its.Refused as why:
                return None if says and says in str(why) else f"{what}: refused: {why}"
            return f"{what}: taken, of {len(subjects)} files" if says else None if subjects else f"{what}: it is of nothing"
        # One of a kind at a time: a verifier keeps Sigstore's keys in a folder of
        # its own, and two that write there get in each other's way.
        with ThreadPoolExecutor(2) as pool:
            failed = [why for its in pool.map(lambda kind: [told(case) for case in cases if case[0].startswith(kind)], ("attestation", "provenance")) for why in its if why]
    print("\n".join(f"FAIL {why}" for why in failed))
    print(f"{len(cases)} looks at a real proof: {len(failed)} failed")
    return bool(failed)


if __name__ == "__main__":
    sys.exit(main())
