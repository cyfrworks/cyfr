// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Builds Prism's three rings into dist/, as a home serves them:
//
//   dist/index.html             the kernel document (GET /, /login)
//   dist/_k/<hash>.js           the kernel's script, and the SDK's
//   dist/_app/<hash>/           the application
//   dist/manifest.json          which is which, and what each weighs
//
// The kernel document names its account directory as the one token
// {{account_directory}}, which a home writes its own into, HTML-escaped.
// The kernel and the SDK are held to their budgets here: a build over one
// fails.
//
//   node build.mjs

import { createHash } from "node:crypto";
import { mkdir, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";

import { build as bundle, transform } from "esbuild";

const root = new URL(".", import.meta.url);
const at = (path) => fileURLToPath(new URL(path, root));

/**
 * The most the kernel may be: lines of the source that is written by hand,
 * and bytes gzipped of all of it. The lists the catalog generates into
 * `kernel/src/gen/allow/` grow with the catalog and are read by nobody line
 * for line: they count towards the bytes alone. Nothing else is set apart,
 * whatever folder it is in.
 */
export const KERNEL_LINES = 2000;
const GENERATED = "kernel/src/gen/allow/";
export const KERNEL_GZIP_BYTES = 20_000;
export const SDK_GZIP_BYTES = 10_000;

const hashOf = (...parts) => {
  const hash = createHash("sha256");
  for (const part of parts) hash.update(part);
  return hash.digest("hex").slice(0, 16);
};
const gzipped = (bytes) => gzipSync(bytes, { level: 9 }).length;

/** A stylesheet's text, minified, for the script that adopts it. */
const styleText = {
  name: "style-text",
  setup(build) {
    build.onLoad({ filter: /\.css$/ }, async ({ path }) => {
      const { code } = await transform(await readFile(path, "utf8"), { loader: "css", minify: true });
      return { contents: code, loader: "text" };
    });
  },
};

/** The modules of a folder, in the order of their names: `gathered:<folder>`, from beside whatever imports it. */
const gathered = {
  name: "gathered",
  setup(build) {
    build.onResolve({ filter: /^gathered:/ }, ({ path, resolveDir }) => ({ path: join(resolveDir, path.slice("gathered:".length)), namespace: "gathered" }));
    build.onLoad({ filter: /.*/, namespace: "gathered" }, async ({ path }) => {
      const names = (await readdir(path)).filter((name) => name.endsWith(".ts")).sort();
      const imports = names.map((name, nth) => `import * as m${nth} from ${JSON.stringify(`./${name}`)};`);
      return { resolveDir: path, loader: "js", contents: `${imports.join("\n")}\nexport default [${names.map((_, nth) => `m${nth}`)}];` };
    });
  },
};

async function script(entry, format, plugins = []) {
  const { outputFiles } = await bundle({
    entryPoints: [at(entry)],
    bundle: true,
    format,
    minify: true,
    target: "es2023",
    legalComments: "none",
    banner: { js: "// SPDX-License-Identifier: Apache-2.0\n// Copyright 2026 CYFR Works Inc." },
    plugins,
    write: false,
  });
  return outputFiles[0].contents;
}

/** The lines of the TypeScript under `directory`, but for what is under `apart`. */
async function lines(directory, apart) {
  let total = 0;
  for (const entry of await readdir(at(directory), { recursive: true, withFileTypes: true })) {
    if (!entry.isFile() || !entry.name.endsWith(".ts")) continue;
    if (`${entry.parentPath}/`.startsWith(at(apart))) continue;
    const text = await readFile(`${entry.parentPath}/${entry.name}`, "utf8");
    total += text.split("\n").length - 1;
  }
  return total;
}

/** Builds everything into `out`, and resolves to the manifest it wrote. */
export async function build(out = at("dist/")) {
  const [kernel, sdk, app, appStyle, appPage, kernelPage, kernelLines] = await Promise.all([
    script("kernel/src/main.ts", "iife", [styleText, gathered]),
    script("sdk/src/main.ts", "iife"),
    script("app/src/main.ts", "esm"),
    readFile(at("app/static/app.css"), "utf8").then((css) => transform(css, { loader: "css", minify: true })),
    readFile(at("app/static/index.html")),
    readFile(at("kernel/static/index.html"), "utf8"),
    lines("kernel/src/", GENERATED),
  ]);
  const appFiles = { "app.css": Buffer.from(appStyle.code), "app.js": app, "index.html": appPage };
  const appHash = hashOf(...Object.entries(appFiles).flat());

  const manifest = {
    kernel: {
      document: "index.html",
      account_directory: "{{account_directory}}",
      script: `_k/${hashOf(kernel)}.js`,
      gzip_bytes: gzipped(kernel),
      source_lines: kernelLines,
    },
    sdk: { script: `_k/${hashOf(sdk)}.js`, gzip_bytes: gzipped(sdk) },
    app: { hash: appHash, root: `_app/${appHash}/`, files: Object.keys(appFiles) },
  };
  const over = [
    [manifest.kernel.gzip_bytes, KERNEL_GZIP_BYTES, "the kernel's script, gzipped bytes, which stay under it", true],
    [manifest.kernel.source_lines, KERNEL_LINES, "the kernel's source written by hand, lines"],
    [manifest.sdk.gzip_bytes, SDK_GZIP_BYTES, "the SDK's script, gzipped bytes"],
  ].filter(([is, most, , strictly]) => (strictly ? is >= most : is > most));
  if (over.length > 0) {
    throw new Error(over.map(([is, most, what]) => `over budget: ${what}: ${is} of ${most}`).join("\n"));
  }

  await rm(out, { recursive: true, force: true });
  await mkdir(`${out}/_k`, { recursive: true });
  await mkdir(`${out}/${manifest.app.root}`, { recursive: true });
  await Promise.all([
    writeFile(`${out}/index.html`, kernelPage.replace("{{kernel_script}}", manifest.kernel.script)),
    writeFile(`${out}/${manifest.kernel.script}`, kernel),
    writeFile(`${out}/${manifest.sdk.script}`, sdk),
    ...Object.entries(appFiles).map(([name, bytes]) => writeFile(`${out}/${manifest.app.root}${name}`, bytes)),
    writeFile(`${out}/manifest.json`, `${JSON.stringify(manifest, null, 2)}\n`),
  ]);
  return manifest;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const started = performance.now();
  const { kernel, sdk, app } = await build();
  const kB = (bytes) => `${(bytes / 1000).toFixed(2)} kB`;
  console.log(`kernel  ${kernel.script}  ${kB(kernel.gzip_bytes)} gzip of ${kB(KERNEL_GZIP_BYTES)}, ${kernel.source_lines} lines of ${KERNEL_LINES}`);
  console.log(`sdk     ${sdk.script}  ${kB(sdk.gzip_bytes)} gzip of ${kB(SDK_GZIP_BYTES)}`);
  console.log(`app     ${app.root}`);
  console.log(`built in ${Math.round(performance.now() - started)} ms`);
}
