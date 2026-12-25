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
| `npm run build` | Builds `dist/`, and fails over a budget: the kernel under 20,000 bytes gzipped and at most 2,000 source lines, the SDK at most 10 kB gzipped. |
| `npm run check` | `tsc --noEmit` over every package and test. |
| `npm test` | Each package's tests, then the rings together against the stub home (`test/rings.test.ts`). Plain Node. |
| `npm run proof` | The slice in this machine's Chrome against the stub home (`test/proof.mjs`), then the rings kept apart (`test/isolation.mjs`). |
| `npm run isolation` | The rings kept apart, alone: every way out planted in the application's frame and a tincture's, judged by what reaches the stub home. `ENGINE=firefox` or `ENGINE=webkit` runs it in Playwright's browser, where a lane has installed `playwright` and its browsers; each engine is held to its column of `prism.md` §5. |
| `npm run measure` | Bundle weights, build time, and the time from an edit to its reloaded screen. |
| `npm run dev` | The stub home on `127.0.0.1:4780`, rebuilt into on every save. |

## What a home serves

`dist/manifest.json` names each file. A home serves them under the headers of `docs/plans/v2/modules/emissary.md` §4.5, as `kernel/test/stub-home.ts` does.

| File | Route |
|---|---|
| `dist/index.html` | `GET /`, `/login`, `/auth/device/complete`. Its one `{{account_directory}}` is replaced with the home's account directory, HTML-escaped. |
| `dist/_k/<hash>.js` | The kernel's script and the SDK's (`manifest.kernel.script`, `manifest.sdk.script`). The kernel adopts its stylesheet from its script, so it has no stylesheet route. |
| `dist/_app/<hash>/*` | The application. `ready.app` on `/sync` is `manifest.app.hash`. |

A frame's entry page is served with `<script src="/<manifest.sdk.script>"></script>` before its own scripts, and its other files as they are.

## What the kernel expects of a home

Beyond `/sync` as `emissary.md` §4.2 frames it:

- **Sign-in.** `POST /auth/sign-in` with `{}` answers `{"request": …}`, the `cyfr-sign-in/v1` request as its fragment; with `{"signed": …}`, the fragment the account's pages returned, it sets the session cookie. The request's `return` is `/login`, which serves the kernel document. Once `/sync` says `ready`, the kernel makes the page's address `/`.
- **A device's ticket.** At `/auth/device/complete#<ticket>` (`tests/fixtures/device_unlock.json`) the kernel clears the fragment and posts the ticket, 43 characters of unpadded base64url, as the one field `ticket` of a form (`application/x-www-form-urlencoded`) to `POST /auth/device/complete`, which sets the session cookie. It sends no `_csrf_token`: the door is held by its `Origin`.
- **The end of a session.** On `revoke` the kernel closes every frame, form and card, drops what the tab kept (the calls that waited for a signature, and which entries it stored), and shows sign-in.
- **A card to sign.** A `fresh_confirmation` card's `signing` is the `cyfr-sign-in/v1` confirm request as its fragment, whose `return` is `/login`. The kernel opens `<account origin>/account/sign#<signing>`, and sends the fragment that comes back as `signed` in `system.settle`. It then makes the call the card was raised for again, with the same `idem` and `confirmation` naming the card. Only the tab that made the call signs and settles its card; any other says so and may still cancel it.
- **Cards.** A new subscription to `system.cards` is sent every card that waits, `open` or `left`. A card's `kind` is `line`, `ask`, `frame_request`, `fresh_confirmation` or `restore_checklist`, and its `verdicts` are of its kind's own row: `deny`, `allow_once`, `allow_always` for a line or an ask; `deny`, `approve` for an app's request; `cancel`, `sign` for a confirmation; `dismiss` for a restore's checklist, whose `facts` list what was suspended. A card of another kind, or one that offers another kind's answer, is not shown, and neither is one that offers none. Beside `title`, `sentence` and `facts`, a card may carry `line` (which line it is: `secret` is marked), `app` (the tincture whose app asks, on every `frame_request` and on a confirmation one raised), `operation` (what a `frame_request` asks for) and `payload` (what exactly would be done, shown whole as text). A confirmation that names an `app` is signed in whichever tab shows it and settled, and the kernel makes no call for it: its call is the home's.
- **A share.** The share form calls `share.create {subject, audience}`, where `audience` is `{person}`, `{thread}` or `"everyone"`. The application opens it with `host {act: "share_form", arg?: {subject}}`, and learns only how it ended.
- **A call answered once.** An operation the catalog marks `replay: never` (`channel.pair`) is sent a single time. When the socket is lost before its answer, the kernel says the outcome is uncertain and offers to start again, and never sends it twice. Every other call is made again over the new socket with the same `idem`.
- **A destination.** Paths are sent as `prima::dest` holds them: without the slash they end in, unless the path is `/`.
- **A secret.** The sealed plaintext is the canonical JSON of `{"value": "<secret>"}`.
- **A frame's messages.** Inside `frame {frame_id, msg}`, the kernel sends `{t: "invoke", id, ref, fn, args}`, `{t: "request", id, operation, args}` and `{t: "close"}`, and takes `{t: "event", id, event}`, `{t: "result", id, ok}` or `{t: "result", id, refusal}`, and `{t: "closed"}`. A frame outlasts the socket while `ready` names the same activation: the calls it made that were not answered are answered `uncertain` by the kernel, and it asks again over the new socket. Under another activation the kernel closes it. A `request` that names what a lower ring may not call is refused by the kernel and never sent; whether one that is sent is on the list of what an app may ask is the home's to say. A frame's message that is none of these is answered `invalid_argument` by its `id`, and so is the application's.
- **Streams.** A stream opened with no `credit` is of lane 0. Any other is sent against its credit: an `ev` past it ends the stream at the kernel as a `gap`. After a reconnect the kernel asks for lane 0's streams first, then makes the calls that wait, then asks for the rest, each from its cursor and with the credit it has left.
