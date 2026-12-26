// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Every family's list of what a frame may name, gathered as the build
// gathers them: each file of the folder, in the order of their names.
// Importing this is what a test's kernel has of them.

import { readdirSync } from "node:fs";

import { type Lists, gather } from "../src/allow.ts";

const folder = new URL("../src/gen/allow/", import.meta.url);

/** The files the lists are in. */
export const files = readdirSync(folder).filter((name) => name.endsWith(".ts")).sort();
export const families: Lists[] = await Promise.all(files.map((name) => import(new URL(name, folder).href)));

gather(families);
