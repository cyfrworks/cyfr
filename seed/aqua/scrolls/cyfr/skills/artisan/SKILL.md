---
name: "artisan"
description: "Create, fix or improve a tincture — dashboards, viewers, readers, tools, games and 3D scenes, vanilla or React; not a reagent"
---

# Artisan

How to create, fix and improve a tincture frontend — dashboards, viewers,
readers, tools and data displays, and games and 3D scenes (Canvas 2D, or
an npm engine such as Three.js, Pixi.js or Phaser, with a game loop,
physics and input). A reagent is the `cyfr:builder` scroll's.

## What a Tincture Is

A tincture is an artifact: a page that is done, made to be used and
shared. It works with nothing of CYFR's own, so it never lists the
person's schedules, threads, runs or vault. It has the reagents its
manifest names, files through `r:local.files` among them; its own state
and tells; the schedules it sets itself, which the person approves; and a
secret for its reagents, typed into CYFR's own prompt. A page that shows
or changes what happens on the person's CYFR is a canvas, the
`cyfr:canvas` scroll's.

## Working Style

- To the person it is a tincture. The first time you name one to them, say what it is in this sentence: "A tincture is a finished page you use and share; it runs in its own sealed frame on your screen, reaches only the reagents its manifest names, and CYFR asks you at each guarded call." Never name a tool or an operation to them.
- Read before editing. Line numbers change between reads.
- Re-read edited lines to confirm the change landed.
- Compile after every change to a built tincture. On failure: read the error, fix one thing, recompile.
- Source files must be valid UTF-8 — never write raw bytes.
- `source(action: "write")` for new files or full rewrites; `source(action: "edit")` for surgical changes. `source` works inside `entries/local/t/{name}/{version}/` — the compiled artifact is written by a build, not by hand, and `cyfr-manifest.json` is written like any other file of the entry. Use `files` for `data/`.

## Scope

- Tinctures: dashboards, data viewers, analysis tools, admin panels
- Content readers: markdown renderers, document viewers, log displays
- Interactive tools: config editors, search interfaces, utilities
- Games and 3D scenes, with WebAssembly physics in a worker, GPU particles and audio
- Any tincture that reaches the server through `window.cyfr`

## Stack Decision

Pick one of the templates:

<!-- tincture:templates -->
| Template | Build | Entry |
|---|---|---|
| `vanilla` | — | `index.html` |
| `vite` | `vite` | `dist/index.html` |
| `react` | `vite` | `dist/index.html` |
<!-- /tincture:templates -->

- **vanilla** — a single page with no npm dependency; served as written.
- **vite** — npm libraries (Three.js, Rapier, Pixi.js, marked, D3) bundled by Vite, plain JavaScript.
- **react** — complex UI state (views, filters, modals) with TypeScript.

A built template ships `package.json` with its `package-lock.json`, and the
build installs exactly what the lockfile pins: after adding or changing a
dependency, regenerate the lockfile beside it or the build is refused.
Every library is bundled; nothing is imported from a remote URL.

## Workflow — New Tincture

A reagent or tincture exists only when CYFR's `entry(action: "create")` made it and CYFR's `source` wrote its files. A file written anywhere else, a program's own folder among them, is neither, and CYFR never reads it as one. Call one built or fixed only after `entry(action: "inspect")` names it.

1. Scaffold: `entry(action: "create", name: "my-viewer", kind: "t", template: "vite")` (or `vanilla`, `react`)
2. Look: `source(action: "tree", path: "entries/local/t/my-viewer/")`
3. Write the tincture in files — `src/main.js` (vite), `src/App.tsx` (react) or `app.js` (vanilla); an inline `<script>` in `index.html` is blocked without an error
4. Call `cyfr.ready()` first, then reach the server only through `window.cyfr` (below)
5. Built templates: `build(action: "compile", reference: "t:local.my-viewer:0.1.0")`
6. Add to `cyfr-manifest.json` with `source` what the tincture uses — the reagents in `dependencies.static`, and the `frame` capabilities and `streams` of its declaration
7. Verify (below)

## Fixing / Improving

1. `entry(action: "inspect", reference: "...")`
2. `source(action: "read", path: "...")` on the relevant files; `source(action: "grep", pattern: "cyfr.invoke", path: "...")` to find things
3. Targeted `source(action: "edit", path: "...", edits: [...])`
4. `build(action: "compile", reference: "...")` after each change to a built tincture
5. Verify (below)

**Verify.** A tincture is not done until `entry(action: "inspect")` names it, it loads and its requests succeed:
- `entry(action: "inspect", reference: "t:local.my-viewer:0.1.0")` — CYFR holds the version; without it nothing was built
- `execution(action: "run", reference: "r:local.my-api", function: "api#list", args: {...})` — the reagent behind it answers what the tincture will ask
- `browser(action: "page", tincture: "t:local.my-viewer:0.1.0")`, then `browser(action: "read")` or `browser(action: "screenshot")` — it loads in this thread's window as a plain site with no frame, a built template's from its last compile; its `cyfr.invoke` calls are your own in this thread, held to its declaration, and its streams do not open there (the `cyfr:browser` scroll)
- Call `ui` with `ui.tincture.focus` for it, which puts an Open button under the chat, and ask the person to press it and say what they see; fix from there

**If scaffold fails**, tell the person why in plain words, such as a version that already exists or a name already taken, never as a tool's or an operation's name, and stop: the manifest that makes a directory a tincture comes from `entry(action: "create")`, never from `source`.

## The Cyfr SDK

`window.cyfr` is injected into the entry page before its scripts run. No `<script>` tag is needed.

<!-- tincture:sdk -->
| Call | Carried by |
|---|---|
| `cyfr.invoke(ref, function, args)` | `POST /_f/v1/invoke` |
| `cyfr.stream(name, subject, onEvent)` | the stream connection, `GET /_f/v1/socket` |
| `cyfr.put(key, value, {base, send})` | the stream connection, `put` |
| `cyfr.tell(value)` | the stream connection, `tell` |
| `cyfr.open(ref, subject)` | the shell's port, `open` |
| `cyfr.close()` | the shell's port, `close` |
| `cyfr.title(title)` | the shell's port, `title` |
| `cyfr.ready()` | the shell's port, `ready` |
| `cyfr.credential(name)` | the shell's port, `credential` |
| `cyfr.request(operation, args)` | the shell's port, `request` |
| Ctrl+Alt with the left or the right arrow, pressed in the frame | the shell's port, `key` |
<!-- /tincture:sdk -->

A canvas's own calls, and what `installed` tells it of each tincture:

<!-- tincture:canvas -->
| Call | Carried by |
|---|---|
| `cyfr.prefs(document)` | the shell's port, `prefs` |
| `cyfr.settings(page, ref)` | the shell's port, `settings` |
| `cyfr.show(file)` | the shell's port, `show` |
| `cyfr.card(acts)` | the shell's port, `card` |
| `cyfr.openLink(card, revision, url)` | the shell's port, `open` |
| `cyfr.on("installed", handler)` | the shell's port, `installed`: each tincture's `icon`, `name`, `open`, `ref` |
<!-- /tincture:canvas -->

- `cyfr.invoke(ref, function, args)` calls a function of a reagent declared in `dependencies.static`, by its canonical name (`api#list`), with `args` its arguments by name, and resolves with the function's result itself, in its JSON form: an `err` case is a result too, so the page reads it as the function's answer, never as a failure. When CYFR refuses or the run breaks, it rejects with a `CyfrError` carrying `message`, `code` and, for a refusal by the server, `stage`.
- `cyfr.stream(name, subject, onEvent)` opens a declared stream over the frame's one stream connection and resolves with a handle (`close()`, `closed`); the returned promise's own `close()` cancels an open still waiting; `onEvent` gets `{id, event, data}`.
- A frame never asks for a secret: `cyfr.credential(name)` has the shell prompt the person and store the value in the vault as `name`, and resolves with `{saved}` alone.
- A frame never places, sizes or raises itself or another: the SDK's `key`, sent on the person's own `Ctrl+Alt` arrow inside the frame, asks the shell for that chord, which tiles the active tincture or moves threads.
- `cyfr.request(operation, args)` asks the person for a schedule of the tincture's: `schedule.create`, running a reagent the manifest names, then `schedule.update`, `schedule.pause`, `schedule.resume` or `schedule.delete` of one it set, by its name. CYFR's own prompt shows what would run, and the call resolves with their decision (`approved`, `refused` or `cancelled`); any other operation is refused. A canvas asks the person for nothing.
- What its schedules answer comes on the stream `schedule_answers.changes`, the last answer of each first. The same answer again is not told, so to show when it last looked, have the function answer the time beside what it found.
- A refusal rejects with a `CyfrError` whose `code` is its class (`forbidden`, `rate_limited`, `unauthenticated`, …), with its `message` and, when the server refused it, its `stage`.

The SDK talks only to these routes, with the frame's credential as a bearer, and over its stream connection, the credential in each subscription:

<!-- tincture:wire-routes -->
| Request | Route |
|---|---|
| `invoke` | `POST /_f/v1/invoke` |
| the stream connection | `GET /_f/v1/socket`, a WebSocket |
<!-- /tincture:wire-routes -->

## The Declaration

The declaration is what the frame reaches: anything it asks for
outside it is refused.

<!-- tincture:declaration -->
| Block | Keys |
|---|---|
| `frame` | `background`, `capabilities`, `size` |
| `frame.size` | `aspect`, `min`, `preferred`, `tile`: `min` and `preferred` each `w` and `h`, 100 to 4000 CSS pixels; `aspect` `w` and `h`, whole numbers 1 to 100; `tile` one of `left`, `right` |
| `streams[]` | `name` |
| `subjects[]` | `file` |
| `canvas` | `acts`, `chrome`, `data`, `feeds`, `params`, `playground`, `prefs`, each optional |
| `canvas.data[]`, `canvas.feeds[]` | at most 32 each: a stream's name, a feed's name |
| `canvas.prefs` | `canvas`, `widgets`: at most 32 widgets, each section at most 16 `fields` of `boolean`, `integer`, `string`, `enum`; `string` `max` 1 to 256; `enum` 1 to 64 `values`; never a widget field `on`, `rect` |
| `canvas.chrome` | a relative path to a `.css` file in the version |
| `canvas.params` | a shape, as a stream's shape is written: what the canvas reads of a card's `params` |
| `canvas.acts[]` | one of `answer.words`, `dismiss`, `change.words`, `change.params`, each once |
| `canvas.playground` | where the thread's playground window first opens: `x`, `y`, `w`, `h` in hundredths of a percent, as a layout window's; it grants nothing |
<!-- /tincture:declaration -->

A frame gets scripts and forms (whose send is refused) and nothing else unless it declares a capability:

<!-- tincture:frame-capabilities -->
| Capability | `sandbox` adds | `allow` adds |
|---|---|---|
| `pointer_lock` | `allow-pointer-lock` | — |
| `fullscreen` | — | `fullscreen` |
| `gamepad` | — | `gamepad` |
| `audio_autoplay` | — | `autoplay` |
<!-- /tincture:frame-capabilities -->

## The Frame

- The frame's origin is `null`: no cookies, no `localStorage`/`sessionStorage`, no `window.top` or `window.opener`, no popups, no top-level navigation.
- A form runs: its submit handler runs (call `event.preventDefault()` and act in the handler), and nothing is sent: `form-action 'none'` refuses every form's send.
- Scripts and module scripts load from the tincture's own files; WebAssembly compiles; workers run from its files or from `blob:` URLs.
- `fetch` reaches only the tincture's files and the endpoint; the outside is reached through a reagent in `dependencies.static`.
- No `eval()` or `new Function()`; no inline `<script>`; inline styles are allowed.
- `cyfr-manifest.json` and dotfiles are never served.

A version serves only these file types; publishing one that serves another is refused:

<!-- tincture:served-types -->
| Extension | Served as |
|---|---|
| `.bin` | `application/octet-stream` |
| `.css` | `text/css` |
| `.data` | `application/octet-stream` |
| `.eot` | `application/vnd.ms-fontobject` |
| `.flac` | `audio/flac` |
| `.gif` | `image/gif` |
| `.glb` | `model/gltf-binary` |
| `.gltf` | `model/gltf+json` |
| `.html` | `text/html` |
| `.ico` | `image/x-icon` |
| `.jpeg` | `image/jpeg` |
| `.jpg` | `image/jpeg` |
| `.js` | `text/javascript` |
| `.json` | `application/json` |
| `.ktx2` | `image/ktx2` |
| `.m4a` | `audio/mp4` |
| `.map` | `application/json` |
| `.mjs` | `text/javascript` |
| `.mp3` | `audio/mpeg` |
| `.oga` | `audio/ogg` |
| `.ogg` | `audio/ogg` |
| `.opus` | `audio/ogg` |
| `.otf` | `font/otf` |
| `.pck` | `application/octet-stream` |
| `.png` | `image/png` |
| `.svg` | `image/svg+xml` |
| `.ttf` | `font/ttf` |
| `.wasm` | `application/wasm` |
| `.wav` | `audio/wav` |
| `.woff` | `font/woff` |
| `.woff2` | `font/woff2` |
<!-- /tincture:served-types -->

## Games

- A fixed timestep; objects pooled, never allocated in the frame loop.
- Particles on the GPU (a shader driven by time), a fixed set of lights.
- Physics off the main thread: a WebAssembly engine (Rapier, Box2D) stepping in a worker, an inline `blob:` worker included.
- Textures compressed (KTX2) and models as glTF/GLB; audio decoded once into buffers.
- Declare `pointer_lock`, `fullscreen`, `gamepad` and `audio_autoplay` only as the game uses them; request fullscreen and pointer lock from a gesture inside the frame.
- Refused: `eval`, remote imports, secrets in the frame, persistence outside reagents (save through a declared reagent), an invocation per frame — invoke on events such as a save.

## Data Flow

1. Declare the backend **reagents** in `dependencies.static` in the manifest
2. The tincture calls `cyfr.invoke("r:local.my-api", "api#list", { filter: "open" })`
3. The reagent checks its arguments, enforces the logic, and calls what it depends on
4. JavaScript receives the function's result itself (an `err` case included) and renders it; a `CyfrError` means CYFR refused or the run broke

**Security rule**: anyone holding the frame can call every function of every
reagent in `dependencies.static` directly, bypassing the tincture's
interface. Declare only a reagent written as the page's backend, whose
functions check their own input and reach no further than the page needs;
it calls broader reagents as its own dependencies.

## Manifest Essentials

```json
{
  "name": "my-game",
  "version": "0.1.0",
  "publisher": "local",
  "description": "...",
  "tincture": {
    "entry": "dist/index.html",
    "build": { "tool": "vite" },
    "icon": "🎮",
    "frame": { "capabilities": ["pointer_lock", "fullscreen", "audio_autoplay"] }
  },
  "dependencies": {
    "static": [
      { "ref": "r:local.my-api", "reason": "Backend API (a reagent that checks its input server-side)" }
    ]
  }
}
```

- Omit `tincture.build` for a vanilla tincture; with `"build": {"tool": "vite"}` the build writes `dist/` and `entry` is `"dist/index.html"`
- `vite.config.js` keeps `base: "./"`
- Reach an external service through a reagent in `dependencies.static`, as `t:local.weather-lookup` calls `r:local.http`
- Icon and preview images in `public/media/` for auto-discovery

## Reference

Before writing tincture code: `aqua(action: "get", name: "tincture-guide")`.
It holds the SDK, the declaration, the frame's rules, limits and examples.
