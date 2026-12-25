// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Prism's development loop: the stub home on a fixed address, rebuilt into
// on every save. An open page's socket is dropped at each build, and the
// kernel that connects again loads the application the new build names, so
// an edit to the application or the SDK is on the screen by itself. An
// edit to the kernel is one reload of the page away.
//
//   node dev.mjs [port]

import { watch } from "node:fs";
import { fileURLToPath } from "node:url";

import { build } from "./build.mjs";
import { stubHome } from "./kernel/test/stub-home.ts";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const port = Number(process.argv[2] ?? 4780);

await build();
const home = await stubHome({ dist: at("dist"), tincture: at("../../seed/entries/local/t/weather-lookup/0.5.0"), port, accountPort: port + 1 });
console.log(`Prism on the stub home: ${home.origin}/`);

let building = false;
let again = false;
async function rebuild() {
  if (building) return void (again = true);
  building = true;
  const started = performance.now();
  try {
    await build();
    await home.reload();
    console.log(`rebuilt in ${Math.round(performance.now() - started)} ms`);
  } catch (why) {
    console.error(why.message);
  }
  building = false;
  if (again) {
    again = false;
    void rebuild();
  }
}

let timer;
for (const directory of ["kernel/src", "kernel/static", "app/src", "app/static", "sdk/src"]) {
  watch(at(directory), { recursive: true }, () => {
    clearTimeout(timer);
    timer = setTimeout(rebuild, 20);
  });
}
