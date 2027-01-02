// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The proofs' one redaction for what is no program of Node's: its input, as
// `redact` (lib.mjs) has it printed. REDACT_SECRETS names the values that are
// known to be secret, one a line, since an argument is read by everybody on the
// machine; one of fewer than four characters is none.

import { readFileSync } from "node:fs";

import { redact } from "./lib.mjs";

// Longest first, so a value that holds another goes whole.
const known = [...new Set((process.env.REDACT_SECRETS ?? "").split("\n"))].filter((value) => value.length >= 4).sort((a, b) => b.length - a.length);
process.stdout.write(redact(readFileSync(0, "utf8"), known));
