// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Has the desktop app's documents be those of an application that was taken
// over: `app.js` beside this stands where the application's own did, and the
// host's own page is as it was. Whatever embeds them then is for the proof
// alone.
//
//   node tests/prism-app-proof/taken/build.mjs web/prism/native

import { copyFile, readdir, rm } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const [folder] = process.argv.slice(2);
const names = await readdir(folder);
if (!names.includes("system.js") || !names.includes("app.js")) throw new Error(`${folder} holds no documents of the desktop app`);
for (const name of names.filter((it) => it.endsWith(".js") && it !== "system.js")) await rm(join(folder, name));
await copyFile(fileURLToPath(new URL("app.js", import.meta.url)), join(folder, "app.js"));
