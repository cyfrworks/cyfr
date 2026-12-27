# Prism

The browser's three rings, as `docs/plans/v2/modules/prism.md` draws them.

| Package | Ring | What it is |
|---|---|---|
| `kernel/` | 1 | The kernel document at the home's own address: the `/sync` socket, the System Layer, the kernel's forms, and the frame manager. No runtime dependency. |
| `app/` | 2 | The application, in a sandboxed frame with one `MessagePort` to the kernel: threads, entries, automation, files, settings, and the frames around them. TypeScript and no runtime dependency. |
| `sdk/` | 3 | `window.cyfr` for a tincture's frame, over the one `MessagePort` its parent hands it. No runtime dependency. |

The three share no source. `kernel/src/gen/` and `app/src/gen/` are written by `contracts-gen` from the catalog and never by hand.

## Commands

Run from `web/prism/`, after `npm ci`.

| Command | Does |
|---|---|
| `npm run build` | Builds `dist/`, and fails over a budget: the kernel under 20,000 bytes gzipped, generated lists and all, and at most 2,600 lines of source written by hand (the lists in `kernel/src/gen/allow/` are generated, and not counted), the SDK at most 10 kB gzipped. It fails too over what a ring may import, for its types alone or not: the kernel and the SDK are made of their own files, the application of its own and npm packages, and neither the application nor a package in it names a way to a network (`fetch`, `WebSocket`, `EventSource`, `XMLHttpRequest`, `WebTransport`, `RTCPeerConnection`, `sendBeacon`). |
| `npm run check` | `tsc --noEmit` over every package and test. |
| `npm test` | Each package's tests, then the rings together against the stub home (`test/rings.test.ts`). Plain Node. |
| `npm run proof` | The slice in this machine's Chrome against the stub home (`test/proof.mjs`), then every page of the application (`test/app.mjs`), then the five shipped tinctures in frames, their built files as they are (`test/tinctures.mjs`), then the rings kept apart, with a hostile package in the application (`test/isolation.mjs`). Each needs nothing of the others, so they may run side by side. Each ends its home and its browser however it goes: done, failed, told to stop, or out of time. |
| `npm run isolation` | The rings kept apart, alone: every way out planted in the application's frame and a tincture's, judged by what reaches the stub home and another origin, with each lower ring's policy held to the letter of `prism.md` §4.3 and §4.4 and `Connection-Allowlist` on a frame's page. `ENGINE=firefox` or `ENGINE=webkit` runs it in Playwright's browser, where a lane has installed `playwright` and its browsers; each engine is held to its column of `prism.md` §5. |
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
- **A device's ticket.** At `/auth/device/complete#<ticket>` (`tests/fixtures/device_unlock.json`) the kernel clears the fragment, drops whatever the tab had left for and all it kept of whoever was there before, and posts the ticket, 32 bytes as 43 characters of unpadded base64url, as the one field `ticket` of a form (`application/x-www-form-urlencoded`) to `POST /auth/device/complete`, which sets the session cookie. A ticket that is none, or that the home refuses, is answered "Not unlocked": no socket is opened, so a session an older cookie holds is not taken for the one asked for. The carried page was written by the home with a `_csrf_token` in it; the kernel document is a static file (`ShellAssets`) and has none, so the door is held by the exact `Origin` of `SECURITY.md` §8.1 instead. The ticket is still redeemed as the page loads, as the device's shell and Glass count on. What that carries over is that a link with someone else's ticket signs its visitor in as them: `Origin` says which page asked, and not that its person meant to. Binding a ticket to the browser it was made for is Emissary's to settle.
- **The end of a session.** On `revoke` the kernel closes every frame, form and card, drops what the tab kept (the calls that waited for a signature), and shows sign-in. Signing out is the kernel's button: it posts `{}` to `POST /api/v2/call/session.end`, whose answer takes the cookie away, and goes by the `revoke` that follows.
- **The kernel's own page.** Security, in the kernel's bar, is what only the kernel may change: devices that wait (`pairing.settle`) or were removed (`pairing.readmit`), what was answered for good (`system.answers`, `system.forget`, `system.broaden`), and an invitation (`invitation.create`, for an administrator). The application can neither open it nor ask for any of it.
- **A card to sign.** A `fresh_confirmation` card's `signing` is the `cyfr-sign-in/v1` confirm request as its fragment, whose `return` is `/login`. The kernel opens `<account origin>/account/sign#<signing>`, and sends the fragment that comes back as `signed` in `system.settle`. It then makes the call the card was raised for again, with the same `idem` and `confirmation` naming the card. Only the tab that made the call signs and settles its card; any other says so and may still cancel it.
- **Cards.** A new subscription to `system.cards` is sent every card that waits, `open` or `left`. A card's `kind` is `line`, `ask`, `frame_request`, `fresh_confirmation` or `restore_checklist`, and its `verdicts` are of its kind's own row: `deny`, `allow_once`, `allow_always` for a line or an ask, of which a line that is asked each time offers the first two; `deny`, `approve` for an app's request; `cancel`, `sign` for a confirmation; `dismiss` for a restore's checklist, whose `facts` list what was suspended. A card of another kind, or one that offers another kind's answer, is not shown, and neither is one that offers none. Only an answer closes a card: one a browser closes on Escape is shown again at once, its approving answers waiting their guard anew. Beside `title`, `sentence` and `facts`, a card may carry `line` (which line it is: `secret` is marked), `app` (the tincture whose app asks, on every `frame_request` and on a confirmation one raised), `operation` (what a `frame_request` asks for) and `payload` (what exactly would be done, shown whole as text). An `ask` and a `frame_request` carry their `payload`, and a `frame_request` its `app` and `operation`: one that does not is not shown. A confirmation that names an `app` is signed in whichever tab shows it and settled, and the kernel makes no call for it: its call is the home's.
- **A share.** The share form calls `share.create {subject, audience}`, where `audience` is `{person}`, `{thread}` or `{ everyone: {} }`. The application opens it with `host {act: "share_form"}`, fills in nothing of it, and learns only how it ended.
- **What the application asks of the browser.** `host {act: "open_link", arg: <address>}` and `host {act: "copy", arg: <text>}` are asked of the person in the kernel's bar, which names the host the link goes to or shows the text, takes no click within 400 ms of anything that opened, closed or moved, and asks one thing at a time: a question stands until it is answered, and the application's next is refused (`question_open`), as a tincture's link is let go. Its buttons stand first, in one place whatever is asked, and text of several lines or over 120 characters says how much it is before it begins. They answer `{opened: {}}`, `{copied: {}}` or `{cancelled: {}}`. `host {act: "download", arg: {kind: "file", path}}` reads the file of the person's own with `file.read`, whole and of one revision, asks in the bar by its name and size before it reads past the first piece, and saves it as bytes of no type under the last part of its path, cleaned of what is no letter of a name: `{saved: {}}` or `{cancelled: {}}`. One over 64 MB is refused (`too_large`). An address that is no web page's or has a name in it, a path over 1,024 characters and a text over 65,536 are `malformed`.
- **Bots.** The pairing form offers the live chat credentials `vault.list` names, whichever tab stored them.
- **A frame on a thread.** `open_frame` with a binding of `{thread}` or `{shared}` is `frame.open` with that `thread`. Whether it opens is the home's to say.
- **Forms and cards.** The application's `host`, whatever it asks for, is refused (`conflict`) while a card waits (`card_open`) or a form is open (`form_open`): nothing is asked over either, and no form takes another's place. A call whose card the tab could not keep is refused as `not_kept`: the home has it, and its card is there to be cancelled. A form's answer is that form's alone: one that was closed hears nothing of it, and a secret form cancelled before its secret was sent sends none.
- **A call answered once.** An operation the catalog marks `replay: never` (`channel.create`, `channel.pair`, `invitation.create`, `session.unlock`, `vault.authorize`) is sent a single time. When the socket is lost before its answer, the kernel says the outcome is uncertain and offers to start again, and never sends it twice. Every other call is made again over the new socket with the same `idem`.
- **A destination.** Paths are sent as `prima::dest` holds them: without the slash they end in, unless the path is `/`.
- **A secret.** The sealed plaintext is the canonical JSON of `{"value": "<secret>"}`.
- **A frame's messages.** Inside `frame {frame_id, msg}`, the kernel sends what the table below lists and `{t: "close"}`, and takes `{t: "event", id, event}`, `{t: "result", id, ok}` or `{t: "result", id, refusal}`, `{t: "told", value, from?, at?, revision?}`, `{t: "told", on, value}` and `{t: "closed"}`. It takes an answer or an event only for a number that frame waits on. A frame outlasts the socket while `ready` names the same activation: the calls it made that were not answered are answered `uncertain` by the kernel, and it asks again over the new socket. Under another activation the kernel closes it. A `request` is carried only for an operation the catalog marks `requestable`, a list of its own that is no part of what the application may call; the catalog marks none, so every `request` is refused by the kernel (`forbidden`, `not_requestable`) and none is sent. A frame's message that is none of these is answered `invalid_argument` by its `id`. The application's is too, but for a `sub`, which is ended (`end`, `refused`), and `unsub` and `credit`, which wait for no answer.
- **What a frame is opened on.** The kernel hands a frame's page its port with the frame's id and, from the answer of `frame.open`, its `canvas`, `thread` and `subject`, each null where the answer has none. `told` with `on` as `canvas`, `subject` or `installed` says one of them anew. `posture`, `covered` and `state` are the kernel's own to say, from where the application puts the frame.
- **Streams.** A stream opened with no `credit` is of lane 0. Any other is sent against its credit, which is at most 4,294,967,295 at once: an `ev` past it ends the stream at the kernel as a `gap`. The application's cursor is the digits of a place, written the one way, as far as 64 bits count (`"0"` to `"18446744073709551615"`); an `ev`'s `seq` is that or a number, and one that is neither is passed over. The application is told every `seq` as text, so it hands one back as a cursor as it is. After a reconnect the kernel asks for lane 0's streams first, then makes the calls that wait, then asks for the rest, each from its cursor and with the credit it has left.
- **What is sent.** Nothing the home would close the socket for is kept to be sent: a call that is more than a frame of 256 KiB holds is made at `POST /api/v2/call/<op>`, up to 1 MiB, with its key as `idempotency-key`. One that has to be signed for is kept, and made again there with `cyfr-confirmation` naming its card. Any larger, a stream or a frame's message that is more than a frame, and what holds what JSON has no text for, or half of a surrogate pair is refused (`invalid_argument`, `unsendable`) or ended before it is held. An `ev` without `data` and a `frame` without `msg` are passed over, and a `ret` with both `ok` and `refusal` is read as neither (`corrupt`).
- **Coming back.** A lost socket is dialled again after 250 ms, then twice as long each time up to 8 s, each wait between half of itself and all of it. The wait starts over only once a socket has held for 10 s after `ready`. A call made once the session is over is refused at once.
- **The account directory.** The kernel goes to sign at the origin of `data-account-directory` only where the CYFR app would take that address (`tests/fixtures/login_directory.json`): `https`, written the one way, with no credentials, query or fragment. It ends in no slash. Beyond the app's rule, a kernel document that is itself served over plain `http` at `127.0.0.1`, a home tried on one machine, may name plain `http` at `127.0.0.1`; no other does.

## What a frame asks

A page calls `window.cyfr`; the SDK sends one message for each call over the frame's port, and the kernel reads its shape and its size (`kernel/src/wire/port.ts`). What is no JSON as it stands (undefined, NaN, a date, half of a surrogate pair, a list with a name in it) or goes more than 64 deep is no part of one. A message that is none is answered `invalid_argument` by its `id`. Each `id` is higher than the one before it, so the SDK numbers a call as it sends it, and an `unsub` names its stream's: one used again is refused (`number_reused`), so that the home's answer to one ask is never taken for its answer to another.

The kernel answers these itself, and tells the application of a verb as `frame_verb`:

| Message | Answer |
|---|---|
| `{t: "verb", verb: "ready" \| "title" \| "close" \| "settings" \| "show", args}` | None. `settings` and `show` of a frame out of sight are dropped. |
| `{t: "verb", verb: "open", id, args: {ref, subject?}}` | `{opened: {}}` once the application is told: nothing says what the application then did. |
| `{t: "credential", id, name}` | `{saved}`, once it is stored or will not be. The kernel's own form says which tincture asks. `vault.put` needs a signature: where its card is signed on another of the person's screens, the kernel makes the call again and answers `true`; where they leave this page to sign, the page and its frames are gone, and nobody is left to answer. `false` at once for a frame out of sight, while a card waits, while its person has a form open, or once they closed the form three times for that frame, and when `system.cards` ends or falls behind while its card waits. |

It carries these to the home, where the frame's row decides. An outcome is an `ok` of one member, the outcome's name, holding what else there is to say of it; a refusal is the outcome `refused`, its class the `reason`.

| Message | The home's answer |
|---|---|
| `{t: "invoke", id, ref, fn, args}` | `event`s of its run, then what it returned. |
| `{t: "action", id, name, args}` | What the action returned. |
| `{t: "request", id, operation, args}` | An `event` of `{requested: <id>}` once its person is asked, then `{approved: {}}` or `{cancelled: {}}`. The SDK waits half a minute for the first of them and ten minutes once they are asked. |
| `{t: "sub", id, stream, subject}` | `event`s as `tests/fixtures/tincture_wire.json` has them, without `v` and `sub`: `subscribed`, `event`, `snapshot`, `resync`, `stale`, `ended`. A refusal ends the stream. A `cards.changes` item of the kind `reset` is no item: the SDK lets the stream go, reads it again a quarter of a second later, and its page hears a `resync` and a fresh picture. |
| `{t: "unsub", id}` | None. It is carried for a stream that is read, and dropped for any other number. |
| `{t: "put", id, key, value, base, send}` | `{saved: {revision}}` or `{refused: {reason, revision?, value?}}`. It is sent once. |
| `{t: "tell", value}` | None. The other frames of its binding are told `{t: "told", value}`, with `from`, `at` and `revision` where the home says who told it and when, whether or not their page listens: `frame.told` is no stream the home is asked for. |
| `{t: "card", id, acts}` | `{accepted: {}}` or `{refused: {reason, at, revision?}}`. |
| `{t: "prefs", id, document, base}` | `{saved: {document, revision}}` or `{stale: {document, revision}}`. |
| `{t: "open_link", id, card, revision, url}` | `{found: {}}`, and only that, where the card's text at that revision holds the link; otherwise a refusal, or `{refused: {reason}}`. Once it is found the kernel asks its person in its bar, naming the host, and answers the page `{opened: {}}` or `{cancelled: {}}`. A link is let go, and answered `{cancelled: {}}`, 25 s after it was asked for, and as soon as its frame is out of sight or closed or the socket is lost. |

A frame is out of sight when the application hides it, when none of it is on the stage, and when the rects in `covered` together cover the whole of it. Its `open`, `open_link`, `card`, `prefs` and `request` are then answered `{cancelled: {}}` and go nowhere. A canvas out of sight lets its streams go and opens them again, each with a `resync`, once it is seen. When the socket is lost each stream is refused as `uncertain`, as each call is: the SDK says `unavailable` and opens it again.

## What the application does

`app/src/catalog.ts` names every family, `kernel.ts` is the one way out, and `workspace.ts` puts the pages together. A page is made of `parts.ts`, whose buttons and forms take their words from the catalog.

- **Nothing is kept here.** A thread is read with no cursor, which replays what the home holds, and is read so again after a `gap`. The arrangement of tinctures is the home's layout (`layout.changes`, `layout.put`), a document for a desk and one for a hand; a change another screen beat is made again to what that one left.
- **No HTML.** `dom.ts` makes elements and text, and refuses an attribute that could run or load something. `markdown.ts` reads Markdown into a tree and draws that: markup in it is letters, an image is a link to it, and a link is a button that asks the kernel. A picture is shown only from bytes that came over the port, at a `blob:` address let go with its page.
- **Frames.** A frame of the kernel's lies over all the application draws, so no two are placed where they meet, and one that something of the application's covers is placed out of sight with the part covered said. One that ended by itself, or with a home that restarted, is put out of sight and is a press away.
- **What a hostile package in it may do.** Whatever the session may do unasked, and what an engine lets any page do: once its person has pressed something in the application, a page may write the clipboard for a moment in Chromium, Firefox and WebKit alike, and no policy or sandbox forbids it.
