# CYFR's licences: an open source core and Fair Source hosting

The CYFR core, including authentication, policy and the vault, is open
source under Apache-2.0. The hosting application, which runs many CYFRs
for others, will be Fair Source.

This document answers common questions about that split. The authoritative
texts are [`LICENSES/Apache-2.0.txt`](LICENSES/Apache-2.0.txt) and
[`LICENSES/FSL-1.1-Apache-2.0.txt`](LICENSES/FSL-1.1-Apache-2.0.txt), the
latter the **canonical, unmodified** Functional Source License 1.1 (Apache
2.0 future license). This file is plain-language guidance only; where it
differs from the license texts, the license texts control.

## The boundary

| Where | License | What it holds |
|-------|---------|---------------|
| `apps/enterprise/**` (not in the repository yet) | FSL-1.1-Apache-2.0 | The hosting application: the index of the CYFRs one machine serves, opening one on its first request or its next due time, closing it when idle, and the operator's functions (create, back up, restore, remove). |
| Everything else | Apache-2.0 | The CYFR core and everything around it: `apps/prima`, `apps/arca`, `apps/sanctum` (authentication, tenancy, policy, the vault, audit and the gate), `apps/cyfr`, `apps/locus`, `apps/codex`, the web UIs, the seed entries CYFR writes, scripts and docs. |

The rule is the application directory: everything under `apps/enterprise/`
will be FSL-1.1-Apache-2.0, and everything else in the repository is
Apache-2.0. Until `apps/enterprise/` exists, every file in the repository
is Apache-2.0. The ordinary CYFR release and the public images are built
from the core and carry none of the hosting application. Source files
carry an in-band `SPDX-License-Identifier` header (there is no
`REUSE.toml`), and the [license-lint CI](.github/workflows/license-lint.yml)
enforces the boundary mechanically.

What this does not claim: third-party code and media keep their own
licenses and notices (vendored browser libraries, fonts, the system
packages in the images, SQLite in the public domain), so "open source"
describes CYFR's own core, not every byte of every image or installer.

## The core: Apache-2.0

You may run, study, change, redistribute and offer the CYFR core, for any
purpose, under the Apache License 2.0, keeping its license and notices.
That includes running CYFR for others, commercially, and writing your own
software that hosts many CYFRs on the core's interfaces.

## The hosting application: Fair Source

Once it exists, the hosting application is licensed under the FSL, which
prohibits exactly one thing: a **Competing Use**, making the software
available to others in a commercial product or service that

1. substitutes for the software;
2. substitutes for any other product or service CYFR Works Inc. offers using
   the software; or
3. offers the same or substantially similar functionality as the software.

A **Permitted Purpose** is any purpose other than a Competing Use. The
license calls out specifically:

- **Internal use and access**: running it for yourself or your own
  organization.
- **Non-commercial education.**
- **Non-commercial research.**
- **Professional services** you provide to a licensee who is using it
  under these terms.

You may also copy, modify, create derivative works of, and redistribute it
for any Permitted Purpose, provided you keep the license and copyright
notices intact.

The FSL **irrevocably** grants an additional Apache 2.0 license to each
version of an FSL file, effective on the **second anniversary of the date
that version was made available**. Each release of the hosting application
becomes Apache-2.0 two years later.

## Earlier versions

Versions of CYFR published while `apps/sanctum/` was FSL-1.1-Apache-2.0
stay licensed as they were issued: their Sanctum files are FSL, and each
such version becomes available under Apache 2.0 on the second anniversary
of its own release. Versions published after the change are Apache-2.0
throughout their core.

## Common questions

**Can I deploy CYFR for my team, my company or its departments?** Yes,
under Apache-2.0, and with the hosting application too, once it exists:
that is internal use.

**Can I run CYFR for my paying customers?** The core, yes: Apache-2.0
permits it. The hosting application, only where that is not a Competing
Use.

**Can I contribute to CYFR?** Yes. Every contribution is made under
Apache-2.0; [`CONTRIBUTING.md`](CONTRIBUTING.md) holds the rule.

**Does the FSL "infect" Apache code?** No. FSL is not a copyleft license.
Apache files that call into or use FSL files do not become FSL.

**Is FSL OSI-approved?** No. FSL is in the "Fair Source" category, and it
applies to the hosting application alone. The 2-year Apache conversion
brings each of its versions into OSI-approved territory on a delay.
