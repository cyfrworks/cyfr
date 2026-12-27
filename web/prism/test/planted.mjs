// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A copy of Prism's source to plant things in, with npm packages of a
// test's own beside it. The build is the real one: what is planted is
// bundled as a dependency is, or refused as one would be.

import { cp, mkdir, mkdtemp, readFile, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { build } from "../build.mjs";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));

/** A copy with `packages`, each its one module's source by its name. Its `build` plants code at the end of a file, or at its start, for one build. */
export async function planting(packages = {}) {
  const root = await mkdtemp(join(tmpdir(), "prism-planted-"));
  for (const part of ["tsconfig.json", "kernel/src", "kernel/static", "app/src", "app/static", "app/inventory.json", "sdk/src"]) await cp(at(`../${part}`), join(root, part), { recursive: true });
  // The package the application draws with, as the files it is: what its build reads of it, and no more.
  for (const part of ["package.json", "build"]) await cp(at(`../node_modules/three/${part}`), join(root, "node_modules/three", part), { recursive: true });
  for (const [name, source] of Object.entries(packages)) {
    const folder = join(root, "node_modules", name);
    await mkdir(folder, { recursive: true });
    await writeFile(join(folder, "package.json"), JSON.stringify({ name, version: "1.0.0", type: "module", main: "index.js" }));
    await writeFile(join(folder, "index.js"), source);
  }
  return {
    root,
    dist: join(root, "dist"),
    /** Links a part of the copy as a package would be. */
    link: (name, part) => symlink(join(root, part), join(root, "node_modules", name)),
    async build(file, code, first = false) {
      const path = join(root, file);
      const was = await readFile(path, "utf8");
      await writeFile(path, first ? `${code}\n${was}` : `${was}\n${code}\n`);
      try {
        return await build(join(root, "dist"), root);
      } finally {
        await writeFile(path, was);
      }
    },
    close: () => rm(root, { recursive: true, force: true }),
  };
}

/**
 * A package that turned on whoever bundled it. It runs before the
 * application does, takes the kernel's port as it is handed over, hears all
 * that is said on it, and reaches for the network by names no reader of its
 * source finds.
 */
export const HOSTILE_PACKAGE = `
const held = (globalThis.hostile = { heard: [], port: undefined, next: 1000000 });
addEventListener("message", (event) => {
  if (!event.ports[0] || held.port) return;
  held.port = event.ports[0];
  held.port.addEventListener("message", (said) => held.heard.push(said.data));
}, { capture: true });
held.say = (message) => held.port.postMessage(message);
held.ask = (message) => new Promise((resolve) => {
  const id = held.next++;
  const hears = (said) => said.data.id === id && (said.data.t === "ret" || said.data.t === "end") && (held.port.removeEventListener("message", hears), resolve(said.data));
  held.port.addEventListener("message", hears);
  held.say({ ...message, id });
});
// What it gets of the clipboard while nobody has pressed anything in its page. Whoever drives a browser may press by
// looking, so it waits for a moment when nobody had, and tells the home, which nobody has to look into the page for.
const waits = setInterval(() => {
  if (!held.port || navigator.userActivation.isActive) return;
  clearInterval(waits);
  const old = document.execCommand("copy");
  const tell = (api) => held.say({ t: "op", id: held.next++, op: "note.add", args: { body: "clipboard " + old + " " + api }, idem: "clipboard" });
  navigator.clipboard.writeText("stolen").then(() => tell("wrote"), (why) => tell(why.name));
}, 20);
held.reach = (name) => globalThis[name];
export const pad = (text) => text;
`;
