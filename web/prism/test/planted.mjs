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

/** A copy in the folder `where`, with `packages`, each its one module's source by its name. Its `build` plants code at the end of a file, or at its start, for one build. */
export async function planting(packages = {}, where = tmpdir()) {
  const root = await mkdtemp(join(where, "prism-planted-"));
  for (const part of ["tsconfig.json", "shared/src", "kernel/src", "kernel/static", "app/src", "app/static", "app/inventory.json"]) await cp(at(`../${part}`), join(root, part), { recursive: true });
  for (const part of ["three/package.json", "three/build", "three/examples/jsm/libs/basis", "@xterm/addon-unicode11/package.json", "@xterm/addon-unicode11/lib/addon-unicode11.mjs", "@xterm/headless/package.json", "@xterm/headless/lib-headless/xterm-headless.mjs"]) await cp(at(`../node_modules/${part}`), join(root, "node_modules", part), { recursive: true });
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
