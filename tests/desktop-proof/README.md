# The CYFR app's proofs

Four kinds, by what they need.

**`native/smoke.sh`**, home-free: the installed production app on Linux,
macOS and Windows, with no CYFR and no signing credentials (Codex CI's
`desktop-native` job; its header lists the checks).

**`screen/idle.sh`, the device screen's idle lock**, with no CYFR (Codex
CI's `screen-idle` job, Linux amd64 and arm64): this tree's watches under
Ubuntu 26.04's labwc beside the CYFR app's engine (Electron at the version
its package pins, a window made as the app makes the screen's), with nothing playing,
with a page playing a video a tap started and with a sandboxed frame
playing one; and the suspend watch over the real swayidle and a stand-in logind.
Each video row holds that the watch locks while the control, swayidle's
ordinary timeout, is held off, and that this same control fires once the
playback ends: a page that held no idle inhibitor, or a control that could
not fire, fails rather than show nothing. The frame
stands for a tincture's, with Prism's sandbox for no grant; no CYFR serves
it. Its header names the rest.

**`box/box.sh`, the box's screen with two CYFRs that answer** (the Test
workflow's `desktop-home` jobs, a leg of its own, Linux amd64 and arm64): the package as
the box's screen under Ubuntu 26.04's labwc, This box a folder's CYFR on the
machine's Docker and `x.test` a CYFR elsewhere, both reading their people's
accounts at `dir.test`, the cyfr.run stand-in (`tests/registry-stand-in/`),
pressed as a person presses what the screen shows; the setup page's terms
box is ticked, since the account service names a policy.
It is given the machine's Docker socket, so it runs on a disposable machine
alone. Its header lists its rows, its stand-ins and what stays the installed
box's.

**`*/run.sh`, against a real CYFR**: every tracked `tests/desktop-proof/*/run.sh`,
in sorted order, run by `home.sh` (the Test workflow's `desktop-home` jobs, on
Linux amd64 and arm64, each in two legs that run every other script by
`PROOF_PART=1/2` and `2/2`):

    tests/desktop-proof/home.sh DEB IMAGE

For each script `home.sh` starts afresh, in the pairing proof's topology
(`tests/pairing-proof/README.md`), the CYFR its folder's `home` file names
(`separate` without one):

| Shape | The CYFR |
|---|---|
| `separate` | `x.test`, reading accounts and names at the account service `dir.test` |
| `pair` | `separate`'s `x.test` and a second CYFR, `b.test`, reading accounts at `dir.test` as `x.test` does, with a setup token of its own: two CYFRs of one account. A domain address carries no port (only a proxy's names one), so the two differ by name |
| `link` | `separate`'s `x.test` with its link on: the image's `cyfr-link` beside it on this host's network, with the tunnel key and control secret the first `cyfr up` minted for it, its tunnel listener a socket in a folder of the cell's of mode 0700, and tailcat.dev and its relay stood in for by `tests/link-proof`'s own program (`link-proof relay`) on a network of the run's own, whose authority the link service and the client's system alone trust. The proof's inputs gain the link the CYFR holds and its private address |

Each CYFR has a setup token of the run's own. The account service is the
cyfr.run stand-in (`tests/registry-stand-in/`, `identity_standin` in
`tests/identity-proof/front.sh`), serving this tree's account pages; it
checks no signature. In `pair` the run's two loopback front addresses are
the CYFRs', so `dir.test`'s front stands on Docker's default bridge
gateway, as `box/box.sh`'s does: two `pair` or box runs at once on one
machine meet on its port 443, and the second fails at its front's step.

| Part | What it is |
|---|---|
| the fronts | the identity proof's TLS front for each name (`tests/identity-proof/front.sh`), on the run's own loopback addresses, forwarding WebSocket upgrades too; each records what reached it, by user agent, and can go down on demand |
| the client | a container of the run's client image on the host's network: `ubuntu:24.04` with the DEB installed by apt as a person installs it, its sandbox under the container's own namespaces, a display (Xvfb) and a session bus, the user `proof`, and the run's authority trusted by the system (which `cyfr` reads) and by that user's NSS store (which the app's engine reads); no Docker program or socket, and nothing else configured |

Every CYFR is the release inside `IMAGE`, the app image of the DEB's
architecture, run as this user on the host's network with each cell's own
settings (`tests/release-boot/release.sh` cells, whose `bin/cyfr` here runs
the image's). The app is given the CYFR's address and the trust alone: the
script and its proof get `FIXTURE_DIR/inputs.json` (the CYFR's and its
account service's addresses, the setup token, the port the CYFR asks
its worker service at, where nothing listens unless a proof answers, and
each front's control address) and `authority.pem`.

A script whose folder holds a `proof.js` runs it as the app's entry, on what
every such proof shares (`lib.js`: the run, the second client, the fronts,
the app's windows, what a stopped proof records; `bound.mjs`: a timed
row's clock, which starts with its cause; `launch.sh`: one launch of
the app a phase; `account.js`: the app's one sign-in and the person's
account, on the second client): `pack.mjs`
bundles it as the production entry is bundled, carrying the proof-only
marker the package guard refuses (`apps/codex/desktop/test/check-package.test.mjs`
proves each such bundle is refused), and the client installs it in place of
the installed `app.asar`, in that container alone. The proof runs the
production `startApp` with the installed `cyfr` and drives the app from
inside its own main process through each window's `webContents`; no port
opens. What the proof shares with the shipped app: the Electron, the
`cyfr`, the package and its sandbox profile as installed, and the main
process's code, `startApp` and everything it runs. What it does not: the
entry file, which here starts `startApp` and then drives it, and one window
of the proof's own beside the app's, the person's second client.

The client image is the one thing the scripts share: `home.sh` makes it
once a run, before the first script (`client.sh`'s `fetch` and `install`),
named for the run and the DEB's digest. Its fetch from the archive is
tried up to three times, each with a fresh index, and names the fetch that
failed; the install from what it fetched runs once, in a container with no
network. Each script's client is a fresh container of it, whose user,
trust, bundle and writes are its own.

Everything a script's run starts, the CYFRs, the account service, fronts, client and scratch
directory with the run's authority key and setup token, is removed when it
ends, and the client image when the run ends; an image that could not be
removed fails the run. A script's record (`out/`) is copied to
`PROOF_OUT`. The run needs 127.0.0.1:7340 free on this machine.

`client-image-test.sh` runs `home.sh` and `client.sh` with every CYFR and
front, Docker, and the client's apt and system commands stood in. It
proves the order of what `home.sh` asks of Docker: one image a run; a
first fetch the archive fails, tried again; the install once, in a
container with no network; each script's client started from that image
with only its own user and trust added; the scripts after a failed one
still run; and the image removed, its removal refused failing the run.
It does not prove what apt or Docker themselves do.

The fronts' control (`tests/identity-proof/front.mjs`) breaks or bends a
CYFR on purpose: `down` (unreachable, with every open connection cut
where asked, as by a server restarting), `hold` (each request waits
unanswered, and one its client gives up is recorded so), `directory` (the
sign-in page names another account directory) and `redirect` (a path is
answered with a redirect elsewhere).

The app signs in as Linux does, its key under a passphrase of six words
asked first: by an approval on the person's second client, or by a recovery
code typed on the app's own page. The system's key store and its prompt,
which take the passphrase's place on macOS and Windows, are a person's to
show there.

## `connect/`: the one sign-in and a CYFR

The person's second client is a browser window of the proof's own, with the
account's passkey on Chromium's virtual authenticator (CDP through its
`webContents.debugger`), as their phone would hold it. The proof's entry
gives the app's engine a fake camera and microphone, so a page the app let
have them would get them. Each row is a claim about the running app and
fails when the behaviour it names is broken; the proof stops at the first
that fails. The app is launched twice (`run.sh`): `connect`, then
`remembered` on what that left on this computer.

| Row | What holds | What the row observes |
|---|---|---|
| `docker_absent` | the client has no Docker program or socket | the client's own environment |
| `account`, `setup` | the person's account made at `dir.test` with the passkey, and `x.test` set up with it, on the second client | the account pages and the CYFR answering |
| `media_control` | this run's camera and microphone are there to grant | the second client, which grants them, gets both |
| `signed_out` | with nobody signed in the app is its sign-in, the whole width of the window, over the app's foot, which offers Check for updates alone | the page's ways, its bounds, the foot's words, and nobody signed in |
| `enrolment_page` | with a passphrase given, the enrolment page shows the key's code beside the account service's address | the enrolment page alone; that the key is made under the passphrase is the Go holder's tests' to show, not this row's |
| `admission_refused` | "I approved it" before any approval is refused, and says so | the sign-in's page |
| `approved` | the second client shows the same code and adds the key with the passkey | the account pages |
| `signed_in` | approved, the app is signed in at once, its six words asked no more: the account at the rail's foot, no CYFR, and Connect with nothing to tell; nothing has reached `x.test` | the rail; the chooser, whose first request goes before main heard of its page; `x.test`'s front |
| `foot` | with no CYFR in its list the app is Connect to CYFR Server, one column, over its foot, which holds the account's @name, Sign out and Check for updates, and no list | the page's title, the foot's words, the bounds of the page and of the foot |
| `code_reader` | a picture of a CYFR's code (`tests/fixtures/link_code.json`), or of an invitation at a CYFR's browser address as its page draws it (`tests/fixtures/invitation_qr.json`), dropped on Connect puts its link in the field and connects nothing; a picture with no code is refused beside the reader | the chooser's field, its reader's sentence and its requests |
| `camera` | Use the camera gets this run's camera, video alone, at Connect, and the microphone is refused to it; closed there, the camera's tracks end | the chooser's preview and its tracks |
| `other_service` | a CYFR whose people's accounts are at another account service is refused by name and is not listed | the chooser's sentence, with the front standing in for such a CYFR (fault `directory`); the rail |
| `prism` | Connect opens Prism signed in, with no page between that asks anything, and the rail lists it as CYFR | every address the app's pages went to; the session cookie; the rail |
| `list` | the first CYFR joined, the rail is the list at the window's left, the page beside it, the person's round icon of one letter at its foot | the bounds of the list and of the page; the icon's letter and its name to a screen reader |
| `passkeys` | both passkey calls, in Prism's page and in a frame of it, are refused by the app's permissions policy (Prism's own policy names neither call) | each call's refusal, which names the denied feature, and the reported feature policy |
| `media` | the camera and the microphone are refused to Prism's page and to a frame it allows them to | each request's `NotAllowedError` |
| `navigation` | main refuses the top frame sent elsewhere, a window elsewhere and a frame moving the top frame (asked from inside the frame, so the engine's initiator is the frame); Prism's page and the frame allow each | main's decision on each navigation's event and on the window request, read from its window handler |
| `prism_frame_rules` | Prism's own frame rules hold in the app: a frame Prism serves (a canvas) is given no window and cannot move the top frame. This is Prism's sandbox refusing, not the app | the engine's answers in the frame |
| `chooser_refused` | Prism's page cannot send the window to the chooser with a notice, by a navigation or a redirect of a load of the CYFR's, and its history holds no chooser's entry to go back to | main's decision on each, the redirect answered by the content session's request hook in the CYFR's place; the same document staying; every entry of the view's history the CYFR's |
| `confirm` | an API key asked for in Prism waits on the device's own window: a wrong passphrase is refused and asked again, the right one confirms it | the refusal and the same confirmation asked again, no key in Prism; then the key shown in Prism |
| `lock` | Prism's Lock closes Prism at once, ends its session, and the app asks for its six words | the content closed before anything is awaited; the session's cookie opening a page before and refused after; no sign-out posted by the app (`cyfr`'s lock ends the session through the device's channel); the app's locked page, with nobody on the rail |
| `reconnect` | the six words open the app, and it opens the CYFR again by itself under a new session | a new session cookie |
| `computer_lock` | the computer's lock and sleep are not the app's | main's `lock-screen` and `suspend` events, as the system sends them, and for two seconds after: the same window, page and cookie, still opening a page; no chooser; no sign-out |
| `renderer_killed` | Prism's page's process ended by the kill signal (as the kernel ends one when memory runs out) is shown again, signed in as before | the engine's report; the same window loaded again and connected; the same cookie; no lock and no sign-out |
| `unanswered` | a page of the CYFR that did not load gives way to the chooser, which says the CYFR did not answer and that the app keeps trying, and opens it again by itself once it answers, nothing asked | main saying the failure and the front, taking `down`, the request of the page asked for; the sentence; Prism connected again |
| `offline_lock` | with the CYFR unreachable, Prism's Lock still closes Prism at once and shows the locked app | the front taking `down`; the passphrase asked; no sign-out; the cookie refused, looked for from the press on and seen within one minute of it |
| `process_loss` | `cyfr` killed while Prism holds a session: the app closes its content for good and tells the person, and the session ends with the device's channel | the app's message, saying nothing of a sign-out; none posted; the cookie opening a page before and refused, looked for from the kill on and seen within one minute of it (`bound.mjs`) |
| `system_quit_lost` | ended by the system after `cyfr`'s loss, the app quits, and never from inside the engine's `before-quit`, from which a quit is lost | SIGTERM to the app's own process; the app's own quit asked after that event returned; the engine's `quit` within 20 s; the process then gone by itself within 30 s (`launch.sh`) |
| `asks_again` | launched again, the app keeps no session, shows no CYFR and asks for its six words | the locked page, nobody on the rail and no cookie |
| `name_whole` | the unlock page keeps the @name, its hyphen and all, on one line | the heading's @name, `desk-a`, in a span that does not wrap |
| `remembered` | its six words given, the app opens the CYFR selected last by itself | Prism, with nothing more asked |

After `renderer_killed` the proof crashes Prism's page the engine's own
way (`forcefullyCrashRenderer`) and records, without asserting, whether
and how soon the engine reported the page gone. When it has not within
15 s, the record keeps that process's state and the machine's core pattern
(also kept whenever a proof stops), and the proof ends the process with the
kill signal and goes on. This shows a limit of the app: when a page's
process starts to crash and does not exit, the engine reports nothing, and
the window stays open and unanswering until the person closes it. A
process reported gone has its page shown again. On GitHub's Linux runners the engine reported nothing for
over a minute; on the machine this proof was written on it reported the
page gone within a tenth of a second.

A script that failed keeps what each CYFR refused too (`refused-CELL.txt`,
`refused.sh`; the setup proof keeps its folder's), so that a wait that ran
out can name its cause: fields alone, when, the refusal's class and the
operation's name, each one of a fixed set. Beside it the app's output says,
in fixed words (refused, reset, timed out, a status), why the app's cyfr
could not reach a CYFR. Neither holds a word anybody wrote, so neither needs
a scrub.

What a proof records holds no credential: headings and notices, never a
page's text, and addresses cut at their fragment or query and without the
credential some carry in their path (a sign-in's ticket, a canvas's or a
served file's asset credential). One scrub does it for everything written,
the app's own output too, before it is written (`scrub.mjs`). The setup
proof builds what it uploads once, at its end (`scrub-kept.mjs`): every
file it kept through that scrub, with every secret of the folders it set
up withheld, which the scrub cuts wherever it stands and counts.

## `media/`: camera and microphone

The shipped app refuses both to a CYFR's pages, and Prism draws no control that captures.
The composer's hook holds the capture all the same (`cyfr:capture`,
`apps/cyfr/assets/js/hooks/aqua_chat.js`), and this proof drives it with
the engine's fake devices and no automatic grant. The grant is the proof
entry's alone: it wraps each session's two permission handlers as the
app sets them, and allows `media` to the one content window it pins, for
that window's top frame when the asking document's security origin is the
CYFR's. An ask that names no security origin is refused, whatever address
it names. A send needs a worker
service that answers its status, so the entry answers that alone, from
`tests/fixtures/worker_api.json`. No brain's turn runs in this proof:
that a brain is told it cannot read the clip is the Elixir test's to
show (`apps/cyfr/test/aqua/crew_test.exs`).

| Row | What holds | What the row observes |
|---|---|---|
| `grant_chooser` | the chooser, in the content window while it is pinned, has only the app's own grant to Connect: the camera, and no microphone | the microphone's `NotAllowedError`; the camera's stream |
| `media_shipped` | with nothing granted, Prism's page and the composer's own capture are refused both devices, and no file is made | each request's `NotAllowedError`; the empty draft |
| `no_control` | Prism draws no control that captures | the composer's controls, exactly; no control on the page naming a camera, a microphone or a recording |
| `media_granted` | granted by the entry, the CYFR's top page in the content window gets both | each request's answer |
| `grant_security_origin` | an ask with no security origin is refused | both installed handlers, asked directly: refused without one though the address is the CYFR's, allowed with the CYFR's |
| `grant_frame` | a frame of the page's own origin, allowed both by the page, is refused | each request's `NotAllowedError` |
| `grant_window` | the CYFR's page in another window of the same session is refused | the same, at the CYFR's origin |
| `grant_kind` | the grant is for media alone | another permission still denied, to the page and by both handlers |
| `screen_refused` | screen capture is refused | the refusal naming Prism's `display-capture` policy; `getUserMedia`'s road to a screen refused |
| `capture_sends_nothing` | a still and a clip wait in the draft | two uploads waiting, nothing in the thread |
| `capture_files` | sent, both are stored, fetched back and decoded | a patterned PNG; sound of over nine and at most ten seconds |
| `capture_released` | a finished capture keeps no device | every track given, ended |
| `cancel` | a cancel stops a recording at once and attaches nothing | the track ended; the draft empty |
| `composer_closed` | the composer closing stops a recording | the track ended |
| `lock` | no recording outlives the way to the device's Lock, on Settings' first screen | the clip recording before Settings opens and ended once it has, as any live navigation ends one; then, at the Lock, the window destroyed and its page's process gone |

Limits: the clip's timer is the page's, so a page that stalls can run a
clip over ten seconds. A recording is not tied to the computer's lock:
it ends by itself within its bound. A thread switched inside the open
panel keeps the composer, so a clip under way lands in the draft shown.
An unanswered browser prompt can outlast the composer: its end doesn't
withdraw the prompt, and whatever the prompt then gives is stopped at
once and makes no file.

## `account/`: the passkey's page and the recovery code (shape `separate`)

The account service's own page signs the app in by a passkey, shown in the
app's window in place of the sign-in and showing nothing else. `cyfr` on
Linux offers no passkey, so the proof sends the form the sign-in shows where
the app uses them. Each page is given, before its document is requested, a
virtual authenticator (CDP through its own `webContents.debugger`) standing
in for the computer's platform authenticator, since the page asks as it
opens; the person's answer in the app's "Sign in as" dialog is stood in for,
with what it offered recorded, and held while the proof reads the page. One
launch.

| Row | What holds | What the row observes |
|---|---|---|
| `unavailable` | with the account service unreachable the passkey's page does not open and the sign-in says so; once it answers, the same press opens it | the service's front taking `down`; the sentence; the page |
| `in_window` | the passkey's page is the account service's own, opened with the app's fragment, in the app's window over the sign-in, which stays as it stands under it, whole, alone naming the app, and asks as it opens | the page's address, its view the top of the window's two and its bounds; no window of its own; each page's user agent; the question asked with nothing pressed |
| `choose_account` | with two accounts' passkeys the app asks which, and Cancel signs no one in: the sign-in says no passkey was used | what the dialog offered; the sign-in's words; nobody on the rail |
| `held` | the page shows this opening's page alone: a frame there loads nothing and ends nothing; the CYFR's page by a navigation or a redirect, the account service's other pages, its recovery page among them, and the same page for another attempt each close it, with nobody signed in | the engine's report of the policy main adds refusing the frame's address, apart from the account service's own; main's decision on the redirect; the page gone and the sign-in's words; nothing at either front |
| `back` | Back on the page ends it, and the sign-in says no passkey was used | the sign-in's words; the page gone |
| `escape` | Escape pressed on the page, which waits on its question, ends it as main's own, the sign-in says no passkey was used, and its next press opens the page again | the sign-in's words; the page gone, then shown again |
| `no_passkey` | with no passkey on this computer the page ends, the sign-in says no passkey was used, and nothing is added | the sign-in's words; the account's log |
| `passkey` | a passkey adds this computer's key to its account and signs the app in as it, nothing pressed on the page, and the CYFR opens with nothing more asked | the account's log at the directory, one key longer; the rail's account; every address the app's pages went to |
| `matched_code` | a browser's passkey is approved here: the app and the device's own window show the browser's code, and with the passphrase the passkey is added | the code in each; the account's log, without that key before and with it after |
| `rail_mode` | **Light** or **Dark** chosen under **Preferences** shows on the rail beside the page too, and **System** gives both back to the system | the rail's page: what main told it and the scheme it draws in, after each choice |
| `recovery` | signed out, the recovery code typed on the app's own page signs the same account in with a key made fresh, the page saying "Signing you in…" and its field emptied in the turn it is sent, no page of the account service's opened, and its CYFR is listed as before and opens by itself | the log, one key longer; the page as the code is sent; the account service's front, by the requests that name the app; the rail; every address the app's pages went to |
| `named_alone` | in the whole launch the app's name in a user agent reached the account service alone | each front's requests, by agent |

## `link/`: joining a CYFR by its link (shape `link`)

One launch. Nobody has set `x.test` up: the app, signed in, is given its setup
link and joins it. Forgotten there, the app is an installation that CYFR does
not know, and is given the link that only reaches it; last, forgotten again,
it is given an invitation's link that CYFR made. Each row is a claim
about the running app; the proof stops at the first that fails.

| Row | What holds | What the row observes |
|---|---|---|
| `setup_link` | Connect at a setup link joins as the account signed in, saying so while it works, and opens Prism at the CYFR's private address, with nothing more asked | the chooser's words at the press; Prism; every address the app's pages went to; the rail's row |
| `forgotten` | Forget names the CYFR's address, leaves it and takes it off the rail | the dialog's words; the rail |
| `request` | given the link that only reaches it, Connect shows this computer's request to the CYFR's private address, with its code in groups of four, its check and its QR code, and the rail lists that address | the chooser's request section; the rail's rows |
| `refused` | until its request is allowed the CYFR does not let this computer in: asked again, twice and more, the app shows the same request | the chooser's own Connect requests and the section after them |
| `approved` | **Devices** in Prism at `x.test`'s browser address, which the same key opens, takes the pasted request, the allowing confirmed in the device's own window with the passphrase, and lists the installation by the code the chooser showed | the Devices list's **CYFR app** row, named by that code |
| `prism` | once allowed, the private address pressed on the rail opens Prism with nothing asked; its session sends that address to the app's proxy and keeps the app's own pages direct; nothing of the app's reaches `x.test`'s front meanwhile | every address the app's pages went to; the session's proxy for the private address and for the app's loopback; `x.test`'s front |
| `routed_alone` | Prism's session reaches the private address through the link alone: neither the CYFR's own loopback listener on this host at its port, which the engine's own rule would give the private name, nor another private name, while the app's unrouted network reaches that listener | requests of the content's session and of the app's default one |
| `invitation` | **People** in Prism at the private address makes an invitation for anyone, shown once as this CYFR's link with `/invite#` and its code, with its QR code, and **Copy QR code** shows, since the engine can copy a picture | the invitation's box on the page |
| `invited` | forgotten here with its installation key and given that link, the app joins with a key the CYFR never saw and opens Prism at the private address with nothing asked, where without an invitation it was refused until its request was allowed | Prism; every address the app's pages went to |
| `not_open_now` | that installation removed under **Devices** at x.test's browser address, confirmed on this device, and the private address pressed on the rail: the page says it is opening while the app tries it, then that the CYFR there does not open for you now, each case with its step (off or out of reach, it opens once back; blocked or no longer in it, whoever runs it can say and invite you again; only this device taken off it, let it in again), with the request and its QR code under it, and **Cancel** says the same | the chooser's page and its notice |
| `browser_invitation` | **People** at x.test's browser address makes another invitation; its link for a browser or a phone, that address with `/invite#` and the code, given on Connect with x.test's browser address forgotten here, opens Prism at that address with nothing asked, the code in no request x.test's front saw | Prism; every address the app's pages went to; x.test's front |
| `refused_invitation` | an invitation cancelled under **People**, given on Connect while another is open, is refused by the CYFR's hello: that CYFR, forgotten here before, is not listed again, and the rail answers at once, its **+** showing Connect with nothing in its field | the refusal's words, the rail's rows, and the next chooser's field and notice, both empty |

## `pair/`: two CYFRs in one window (shape `pair`)

One sign-in and two CYFRs: A, `x.test`, and B, `b.test`, both reading
accounts at `dir.test` and both set up by one account on the second client.
Each front records the names of the cookies each request carried, never
their values, and when each upgrade's connection closed. Three launches:
`pair`, ended by a kill while B is being selected; `selected`, signed out at
its end; `returned`, ended by the system.

| Row | What holds | What the row observes |
|---|---|---|
| `two_set_up` | one account sets up both CYFRs | the second client at each CYFR's own page |
| `one_sign_in` | signed in once, the app opens both with nothing more asked, and lists them as CYFR and CYFR 2, in the order of their names | every address the app's pages went to since the sign-in; each session's cookie; the rail |
| `a_socket_first` | A's live sockets are closed at A's server before the app's first request reaches B | A's front: each upgrade open at the press and when it closed; B's front: the app's first request after the press |
| `apart` | B's pages keep a store of their own with nothing of A's, neither CYFR is sent a cookie of the other's, and the session at A ends as A is left | B's store: cookies by name and site, local storage at both origins; the cookie names each front saw; A's cookie refused |
| `a_again` | A on the rail opens A again with nothing asked, under a new session in a fresh store | the session's cookie; A's store, without the proof's marks |
| `restarted` | a CYFR whose connections end and that does not answer, as one restarting, is tried again by the app and opens by itself once it answers | A's front taking `down` with every open connection cut; the chooser's sentence; Prism, with nothing pressed or asked |
| `read_only` | the rail's page keeps its read credential alone, in no address, and `cyfr` refuses it every change | the rail's own requests with that credential, each 403 where the run token goes (the chooser's header) and each 400 in a body, where cyfr reads none; its session storage's keys; its address |
| `renamed` | Rename in a row's menu takes the person's own name in its place | the pointer's other button, the typed name and Return, as the engine's own input events; the rail |
| `kill_selecting` | killed while B is being selected, the app asks for its six words once, opens A again by itself, and lists both as they were called | every address the app's pages went to; the rail |
| `signed_out` | Sign out on the rail's foot closes everything at once, ends the session and leaves the sign-in in the window, the app's foot under it naming nobody | the content closed before anything is awaited; the cookie refused; no sign-out posted; the page shown, with nobody on the rail |
| `stays_out` | launched again after a sign-out, the app shows no CYFR, no name and no list | the page's text; nobody on the rail |
| `another_account` | another account signed in to the same app finds none of the first one's CYFRs | the rail; nothing of the app's at either front |
| `same_returns` | the first account back by its name and six words brings both its CYFRs as it left them, each open with nothing more asked | the rail; every address the app's pages went to |
| `forgotten` | Forget, confirmed for the address it names, leaves the CYFR open and takes it off the rail; A stays | the dialog's words; the rail |
| `unleft` | a `cyfr` that does not let go of the CYFR left in 20 s is ended, and a fresh one opens nothing and says why once the six words are given | the locked page no sooner than 20 s after the press; a fresh `cyfr` process; the chooser's sentence; no load of A after the press |
| `system_quit` | ended by the system at the chooser, the app quits, and never from inside the engine's `before-quit` | as `connect/`'s `system_quit_lost` |

A late or a second `left`, which a `cyfr` that keeps to the wire never
sends, are the app's own tests' (main.test.mjs, states.test.mjs), as are
two CYFRs that differ by port alone.

Every script with a `proof.js` has one row more, `unprinted`, in its
`app-NAME.log`: nothing the app printed carries an address's fragment or
query, or a credential. `scrub-lines.mjs` reads that output raw, and a
line the scrub would have cut fails the script. `unanswered` fails its
load at an address with a marker in its query and fragment, which the
engine's warning of that failure would print.

What the app takes for a CYFR's page not loaded is the engine's report of
a top frame's load of the CYFR failing, never a load given up (code -3);
that exception and a failure in each of main's states are held by the
app's own tests, on the engine stood in for. A page that loads and then
stops answering is reported by nothing, and stays.

A notice not yet read is lost when the person quits.

Not here: the computer's real lock and sleep, Touch ID and Windows Hello (a
person at the machine), and macOS and Windows (`desktop-native`).
