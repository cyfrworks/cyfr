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
// The kernel and the SDK are held to their budgets here, and each ring to
// what it may import: a build over one, or past the other, fails.
//
//   node build.mjs

import { createHash } from "node:crypto";
import { mkdir, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";

import { build as bundle, transform } from "esbuild";

const ROOT = fileURLToPath(new URL(".", import.meta.url));

/**
 * The most the kernel may be: lines of the source that is written by hand,
 * and bytes gzipped of all of it. What the catalog generates into
 * `kernel/src/gen/`, its lists and its digest, is read by nobody line for
 * line: it counts towards the bytes alone. Nothing else is set apart,
 * whatever folder it is in.
 */
export const KERNEL_LINES = 2600;
const GENERATED = "kernel/src/gen/";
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

/**
 * What reaches a network from a page, by each name the application's code
 * could call it by. A frame's policy is what stops one. That none is written
 * is held here, in the application and in every package it bundles.
 */
const NETWORK = ["fetch", "WebSocket", "EventSource", "XMLHttpRequest", "WebTransport", "RTCPeerConnection", "navigator.sendBeacon"];
const OWNERS = ["", "window.", "self.", "globalThis.", "top.", "parent.", "frames."];
const mark = (name) => `__reaches_${name.replace(".", "_")}__`;
const marked = Object.fromEntries(NETWORK.flatMap((name) => OWNERS.map((owner) => [`${owner}${name}`, mark(name)])));

/** An import as it is written: at the start of a line, for its types alone or not, or in the midst of one. */
const IMPORTED = /(?:^\s*(?:import|export)\b(?:[^"'`;]*?\bfrom)?\s*|\bimport\s*\(\s*)["']([^"'\n]+)["']/gm;

/** The release all of it is of: the one the home's own programs are built as. */
const RELEASE = /^\[workspace\.package\]\n(?:(?!\[).*\n)*?version = "([^"\n]+)"$/m.exec(await readFile(new URL("../../Cargo.toml", import.meta.url), "utf8"))?.[1];
if (!RELEASE) throw new Error("Cargo.toml names no release");

/**
 * One ring's script, from its `src/main.ts`. A ring is made of its own
 * files, and the application of npm packages beside: whatever else was
 * bundled, by whichever way it was named, fails the build. What is imported
 * for its types alone is in no bundle, and is read from the source.
 */
async function script(root, ring, format, plugins = []) {
  const isApp = ring === "app";
  const { outputFiles, metafile } = await bundle({
    absWorkingDir: root,
    entryPoints: [`${ring}/src/main.ts`],
    bundle: true,
    format,
    minify: true,
    target: "es2023",
    legalComments: "none",
    banner: { js: "// SPDX-License-Identifier: Apache-2.0\n// Copyright 2026 CYFR Works Inc." },
    plugins,
    define: isApp ? marked : { CYFR_RELEASE: JSON.stringify(RELEASE) },
    metafile: true,
    write: false,
    logLevel: "silent",
  });
  const mayHold = (file) => file.startsWith(`${ring}/src/`) || (isApp && file.startsWith("node_modules/"));
  const wrong = Object.keys(metafile.inputs)
    .map((file) => (file.startsWith("gathered:") ? relative(root, file.slice("gathered:".length)) : file))
    .filter((file) => !mayHold(file))
    .map((file) => `${ring}/ bundles ${file}`);
  for (const { path, text } of await sources(root, `${ring}/src/`)) {
    for (const [, named] of text.matchAll(IMPORTED)) {
      const file = named.startsWith(".") ? relative(root, resolve(dirname(path), named)) : undefined;
      if (file === undefined ? !isApp && !named.startsWith("gathered:") : !file.startsWith(`${ring}/src/`)) wrong.push(`${relative(root, path)} imports ${named}`);
    }
  }
  const code = outputFiles[0].text;
  if (isApp) wrong.push(...NETWORK.filter((name) => code.includes(mark(name))).map((name) => `app/ reaches a network by ${name}`));
  if (wrong.length > 0) throw new Error(`out of its ring:\n${[...new Set(wrong)].join("\n")}`);
  return outputFiles[0].contents;
}

/** Every TypeScript file under `directory`. */
async function sources(root, directory) {
  const found = (await readdir(join(root, directory), { recursive: true, withFileTypes: true })).filter((entry) => entry.isFile() && entry.name.endsWith(".ts"));
  return Promise.all(found.map(async ({ parentPath, name }) => ({ path: join(parentPath, name), text: await readFile(join(parentPath, name), "utf8") })));
}

/** Builds everything under `root` into `out`, and resolves to the manifest it wrote. */
export async function build(out = join(ROOT, "dist/"), root = ROOT) {
  const at = (path) => join(root, path);
  const [kernel, sdk, app, appStyle, appPage, kernelPage, kernelSource] = await Promise.all([
    script(root, "kernel", "iife", [styleText, gathered]),
    script(root, "sdk", "iife"),
    script(root, "app", "esm"),
    readFile(at("app/static/app.css"), "utf8").then((css) => transform(css, { loader: "css", minify: true })),
    readFile(at("app/static/index.html")),
    readFile(at("kernel/static/index.html"), "utf8"),
    sources(root, "kernel/src/"),
  ]);
  const kernelLines = kernelSource.filter(({ path }) => !path.startsWith(at(GENERATED))).reduce((total, { text }) => total + text.split("\n").length - 1, 0);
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
