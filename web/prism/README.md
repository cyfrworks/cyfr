# Prism

The browser's three rings, as `docs/plans/v2/modules/prism.md` draws them.

| Package | Ring | What it is |
|---|---|---|
| `kernel/` | 1 | The kernel document at the home's own address: the `/sync` socket, the System Layer, the kernel's forms, and the frame manager. No runtime dependency. |
| `app/` | 2 | The application, in a sandboxed frame with one `MessagePort` to the kernel. |
| `sdk/` | 3 | `window.cyfr` for a tincture's frame, over the one `MessagePort` its parent hands it. No runtime dependency. |

The three share no source. `kernel/src/gen/` and `app/src/gen/` are written by `contracts-gen` from the catalog and never by hand.

## Commands

Run from `web/prism/`, after `npm ci`.

| Command | Does |
|---|---|
| `npm run build` | Builds `dist/`, and fails over a budget: the kernel at 20 kB gzipped and 2,000 source lines, the SDK at 10 kB gzipped. |
| `npm run check` | `tsc --noEmit` over every package and test. |
| `npm test` | Each package's tests, then the rings together against the stub home (`test/rings.test.ts`). Plain Node. |
| `npm run proof` | The slice in this machine's Chrome against the stub home (`test/proof.mjs`). |
| `npm run measure` | Bundle weights, build time, and the time from an edit to its reloaded screen. |
| `npm run dev` | The stub home on `127.0.0.1:4780`, rebuilt into on every save. |

## What a home serves

`dist/manifest.json` names each file. A home serves them under the headers of `docs/plans/v2/modules/emissary.md` §4.5, as `kernel/test/stub-home.ts` does.

| File | Route |
|---|---|
| `dist/index.html` | `GET /`, `/login`. Its one `{{account_directory}}` is replaced with the home's account directory, HTML-escaped. |
| `dist/_k/<hash>.js` | The kernel's script and the SDK's (`manifest.kernel.script`, `manifest.sdk.script`). The kernel adopts its stylesheet from its script, so it has no stylesheet route. |
| `dist/_app/<hash>/*` | The application. `ready.app` on `/sync` is `manifest.app.hash`. |

A frame's entry page is served with `<script src="/<manifest.sdk.script>"></script>` before its own scripts, and its other files as they are.

## What the kernel expects of a home

Beyond `/sync` as `emissary.md` §4.2 frames it:

- **Sign-in.** `POST /auth/sign-in` with `{}` answers `{"request": …}`, the `cyfr-sign-in/v1` request as its fragment; with `{"signed": …}`, the fragment the account's pages returned, it sets the session cookie. The request's `return` is the kernel document.
- **A card to sign.** A `fresh_confirmation` card's `signing` is the `cyfr-sign-in/v1` confirm request as its fragment, whose `return` is the kernel document. The kernel opens `<account origin>/account/sign#<signing>`, and sends the fragment that comes back as `signed` in `system.settle`. It then makes the call the card was raised for again, with the same `idem` and `confirmation` naming the card.
- **Cards.** A new subscription to `system.cards` is sent every open card.
- **A secret.** The sealed plaintext is the canonical JSON of `{"value": "<secret>"}`.
- **A frame's messages.** Inside `frame {frame_id, msg}`, the kernel sends `{t: "invoke", id, ref, fn, args}` and `{t: "close"}`, and takes `{t: "event", id, event}`, `{t: "result", id, ok}` or `{t: "result", id, refusal}`, and `{t: "closed"}`.
