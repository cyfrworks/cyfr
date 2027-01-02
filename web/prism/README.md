# Prism

`kernel/` is the browser document at the home's origin. It owns the `/sync`
connection, the System Layer, and the application frame. It has no runtime
dependencies.

`app/` contains the workspace, threads and their declarative Canvas, entries,
automation, files, and settings. The same application runs in a sandboxed
browser frame or in the native Prism WebView.

`shared/` is the source both read from: what has to be said, named or read the
same way in the kernel and in the app, such as how a list is typed into a field.
It imports nothing.

The two packages share a wire contract. Each has its own catalog bindings in
`src/gen/`, written by `contracts-gen`.

## Commands

Run from `web/prism/` after `npm ci`.

| Command | Does |
|---|---|
| `npm run build` | Builds `dist/`, and `native/` for the desktop app, and takes the kernel's release from the workspace's `Cargo.toml`. The app can load at most 300,000 gzipped bytes at startup and 800,000 on demand. |
| `npm run check` | Type-checks both packages and their tests. |
| `npm test` | Runs the kernel and application unit tests, builds the bundles, and runs the integration and build tests. |
| `npm run proof` | Builds the bundles and runs the sign-in and system proof, the proof that Chrome offers to keep no typed secret, the application and live Canvas proof, the proof of a hand on the board, the isolation proof, and the proof of what a screen reader on Linux is told in headless Chrome against the stub home. |
| `npm run isolation` | Builds the bundles and runs the browser isolation proof on its own. `ENGINE=firefox` or `ENGINE=webkit` selects that browser where Playwright and its browser are installed. |
| `npm run measure` | Measures bundle weights, build time, and the time from an edit to its reloaded screen. |
| `npm run dev` | Starts the stub home on `127.0.0.1:4780` and rebuilds the bundles on save. |

The build checks import boundaries, including type imports. Each package reads
its own source and `shared/`. The app may also bundle npm packages, and what the
faces of a crew are drawn from, which `drawings.mjs` reads from the seed. Every app chunk is
checked for network APIs. The 3D renderer loads on demand, and any bundled
WebAssembly or worker source must be named by digest in `app/inventory.json`.

## Browser delivery

`dist/manifest.json` names the files a home serves.

| File | Route |
|---|---|
| `dist/index.html` | The kernel document at `/`, `/login`, `/setup`, `/invite`, and `/auth/oauth/callback`. The home replaces `{{account_directory}}` with its HTML-escaped account directory. |
| `dist/_k/<hash>.js` | The kernel's script at `manifest.kernel.script`. It contains the kernel stylesheet. |
| `dist/_app/<hash>/*` | The application at `manifest.app.root`. The `ready` message on `/sync` names `manifest.app.hash`. |

`contracts/vectors/frame_policy.json` pins the browser documents' content
policies and the application iframe's `sandbox` and `allow` attributes. The app
bundle permits cross-origin reads for its opaque frame. The kernel alone
uses the home's session.

## HostBridge

`app/src/kernel.ts` asks its host through `app/src/bridge.ts`, by the HostBridge
messages that `contracts/vectors/host_bridge.json` pins. The browser kernel transfers one
`MessagePort`. The native host offers one Tauri command and one channel.
Both transports carry the same session epoch, operations, subscriptions,
asset requests, and host actions.

Each thread draws its Canvas from the home's document. The bridge reports
home state so the Canvas can show when editing is unavailable. The browser
kernel reads assets through `canvas.asset` and transfers their binary buffers
in the matching response. Native binary responses carry the buffers on the
Tauri channel. Pane arrangement is local to the application.
