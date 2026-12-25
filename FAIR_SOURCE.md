# CYFR's licences: an open source core and Fair Source hosting

The CYFR core, including authentication, policy and the vault, is open
source under Apache-2.0. The hosting application and the hosting daemon,
each of which runs many CYFRs for others, are Fair Source.

This document answers common questions about that split. The authoritative
texts are [`LICENSES/Apache-2.0.txt`](LICENSES/Apache-2.0.txt) and
[`LICENSES/FSL-1.1-Apache-2.0.txt`](LICENSES/FSL-1.1-Apache-2.0.txt), the
latter the **canonical, unmodified** Functional Source License 1.1 (Apache
2.0 future license). This file is plain-language guidance only; where it
differs from the license texts, the license texts control.

## The boundary

| Where | License | What it holds |
|-------|---------|---------------|
| `apps/enterprise/**` | FSL-1.1-Apache-2.0 | The hosting application: the index of the CYFRs one machine serves, opening one on its first request or its next due time, closing it when idle, and the operator's functions for creating and removing a CYFR. |
| `enterprise/**` | FSL-1.1-Apache-2.0 | The hosting daemon, `cyfr-hostd`: many CYFRs on one machine, each a process, users and folders of its own, woken by a request for its name and closed when it is quiet. |
| CYFR's own code and documentation everywhere else | Apache-2.0 | The CYFR core and everything around it: `apps/prima`, `apps/arca`, `apps/sanctum` (authentication, tenancy, policy, the vault, audit and the gate), `apps/cyfr`, `apps/locus`, `apps/codex`, the web UIs, the seed entries, scripts and docs. |

The rule is the directory: CYFR's own code and documentation under
`apps/enterprise/` and under `enterprise/` is FSL-1.1-Apache-2.0, and
everywhere else it is Apache-2.0. Nothing under Apache-2.0 depends on
either. The ordinary CYFR release (`cyfr`) and the public images are built
from the core and carry none of the hosting application or the daemon; the
`cyfr_enterprise` release carries the core and the hosting application, with
both licences' notices. No release carries the daemon. The source files the
[license-lint CI](.github/workflows/license-lint.yml) checks carry an
in-band `SPDX-License-Identifier` header (there is no `REUSE.toml`), and
that workflow enforces the boundary mechanically.

Third parties' code and media in the tree, such as the vendored browser
libraries and the fonts, keep the licences they carry, as do the system
packages in the images and SQLite, which is in the public domain. So "open
source" describes CYFR's own core, not every file in the repository or
every byte of every image or installer.

## The core: Apache-2.0

You may run, study, change, redistribute and offer the CYFR core, for any
purpose, under the Apache License 2.0, keeping its license and notices.
That includes running CYFR for others, commercially, and writing your own
software that hosts many CYFRs on the core's interfaces.

## The hosting application and the hosting daemon: Fair Source

The hosting application and the hosting daemon are licensed under the FSL.
What it permits is defined in
[`LICENSES/FSL-1.1-Apache-2.0.txt`](LICENSES/FSL-1.1-Apache-2.0.txt),
whose "Permitted Purpose" section reads:

> A Permitted Purpose is any purpose other than a Competing Use. A
> Competing Use means making the Software available to others in a
> commercial product or service that:
>
> 1. substitutes for the Software;
>
> 2. substitutes for any other product or service we offer using the
>    Software that exists as of the date we make the Software available; or
>
> 3. offers the same or substantially similar functionality as the
>    Software.
>
> Permitted Purposes specifically include using the Software:
>
> 1. for your internal use and access;
>
> 2. for non-commercial education;
>
> 3. for non-commercial research; and
>
> 4. in connection with professional services that you provide to a
>    licensee using the Software in accordance with these Terms and
>    Conditions.

What you may do for a Permitted Purpose, and on what conditions, is the
text's "License Grant", "Patents", "Redistribution" and "Trademarks"
sections.

The FSL **irrevocably** grants an additional Apache 2.0 license to each
version of an FSL file, effective on the **second anniversary of the date
that version was made available**. Each version of the hosting application
and of the hosting daemon is also available under Apache 2.0 two years
later.

## Common questions

**Can I deploy CYFR for my team or my company?** The core, yes, under
Apache-2.0. The hosting application and the hosting daemon, for a Permitted
Purpose, which includes "your internal use and access".

**Can I run CYFR for my paying customers?** The core, yes: Apache-2.0
permits it. The hosting application and the hosting daemon, only where that
is not a Competing Use as their license text defines it.

**Can I contribute to CYFR?** Yes. Every contribution is made under
Apache-2.0; [`CONTRIBUTING.md`](CONTRIBUTING.md) holds the rule.

**Does the FSL "infect" Apache code?** No. FSL is not a copyleft license.
Apache files that call into or use FSL files do not become FSL.

**Is FSL OSI-approved?** No. FSL is in the "Fair Source" category, and it
applies to the hosting application and the hosting daemon alone. The 2-year
Apache conversion brings each of their versions into OSI-approved territory on a delay.
