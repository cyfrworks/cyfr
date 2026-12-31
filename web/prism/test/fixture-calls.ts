// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import { readFileSync } from "node:fs";

const vault = JSON.parse(readFileSync(new URL("../../../contracts/generated/conformance/vault.json", import.meta.url), "utf8"));
export const VAULT_PUT = vault.operations["vault.put"].calls[0].args;
