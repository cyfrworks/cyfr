# The canvas proof

`run.sh` proves, in real browsers, the canvases a person sees in the Prism
shell as they are now built: each thread has its canvas, the daily
thread the one the layout names and each workspace thread the one its row
names, an ordinary HTML page in a sandboxed iframe, written through
`canvas.write` on the vanilla template or shipped as a tincture page,
drawn by the shell and spoken to over the SDK. It drives the shipped
canvas on the daily thread and the canvases written for the person on
workspace threads, moved between by the chord and a swipe on the dock; a
candle feed the page draws itself; a tincture opened full over a canvas and
frozen on a move; a hidden canvas that reads and acts on nothing and
refreshes when shown again; validation that keeps the working version when a candidate is not
ready or dies, and the fallback after a live crash, its window kept
and its kept version restored; an app's request and
the hold on its card; and the
canvas page's own policy against the browser, in Chromium, Firefox and
WebKit alike.

## The contract

- **One release.** The proof runs one release (`tests/release-boot/`)
  through the browser harness (`tests/browser/`), as the other proofs do.
  It establishes the surface and the browsers' behaviour: every persistent
  operation its fixture performs has an ExUnit case in the module that
  owns it.
- **No run executed.** The proof starts no execution worker and no model.
  Every feed result it shows is a fixed result its fixture accepted
  through the gate's own accept path, the one a fire takes once its run
  answered (`fixture.exs` `accept`). The scheduler's own fires of the
  bound feed fail for want of an execution worker and accept nothing,
  which `failed_fire` reads. A workspace thread's opening can start no
  turn either: the fixture refuses it for good, as Aqua refuses an
  opening it cannot deliver, so the thread reads `error`, not working,
  and the person may archive it (`fixture.exs` `thread`).
- **No credential in the record.** No bearer, token, cookie or credential
  value appears in the record, this README or the printed table. Each
  observation is redacted as it is noted (asset credentials in addresses,
  the SDK digest, signed tokens, bearers and every secret the run held),
  and the record's own checks refuse one that carries any. The frame
  credential the fixture mints for the `policy` step is shown only by its
  refusal and never printed. On every exit path, an early exit, an
  interrupt or a stop included, `run.sh` looks for each person's session
  token and cookie and every bearer the fixture minted in both records and removes a
  record that carries one; then it removes the answer files, the one place
  a minted bearer was kept.

## Running it

```
CANVAS_PROOF_VIEWPORT=desktop CANVAS_PROOF_HOST_CLASS=github-hosted tests/canvas-proof/run.sh
CANVAS_PROOF_VIEWPORT=720x720 CANVAS_PROOF_HOST_CLASS=github-hosted tests/canvas-proof/run.sh
```

Every pull request's run holds both viewports to the `github-hosted`
budget (below). The host's nightly holds both to the `reference` budget
(`scripts/stages.tsv`'s nightly row `canvas-proof`). On a host whose checks
queue through `scripts/heavy-check.sh` the proof takes one quarter, as any
check does: `scripts/heavy-check.sh -- env CANVAS_PROOF_VIEWPORT=desktop
CANVAS_PROOF_HOST_CLASS=reference tests/canvas-proof/run.sh`.

`desktop` is the PC (1280×900, posture `desk`); `720x720` is the phone
(posture `hand`). Any other value fails the run before the server starts.
`CANVAS_PROOF_HOST_CLASS` names the host class the measurement is held to
(below): `reference`, the default when it is unset, or `github-hosted`,
which CI's canvas proof step sets; any other value, an empty one included,
fails the run before the server starts. The release is built as the
release proofs build it (MIX_ENV=prod, SQLite); `RELEASE_BOOT_SKIP_BUILD=1`
reuses one a previous run built. The record, `canvas-proof.json` and
`canvas-proof.md`, is written into `PROOF_OUT` (default: the scratch
directory, kept with `RELEASE_BOOT_KEEP=1`), and the table is printed.
`CANVAS_PROOF_DEV` narrows a local run (`browsers=…;steps=…;measure=0`); its
record says it is narrowed and never passes.

What the person does goes through the console's own path and the gate
(the release fixture's `console`): the layout, a workspace thread's
arrangement (`layout.get` and `layout.arrange` with the thread) and its
archive (`thread.archive`), `canvas.write`, `feed.bind` and
`feed.remove`, and a shared thread's making, a person seated there and its
archive (`shared_thread`). A second person, signed in with a session of
their own in a browser context of their own, sits with the first in the
shared threads' steps; they install nothing, holding only what the seed
ships every person. A tincture's page, a canvas's validation and open among
them, opens for the person signed in, with nothing granted first.
`fixture.exs` holds the rest, which a person cannot do from a browser and a
run would otherwise do: the feed's source, each fixed
result, the feed's row as the store reads it, the scheduler's failed fire,
a canvas frame credential for the `policy` step, each workspace thread
Aqua would open and name a canvas for, made through the stores Aqua's
`workspace.open` and `workspace.canvas` write through, and a shared
thread's cards, put as Aqua's `card.put` puts them. A shared thread's
page is the copy its making takes of its maker's default canvas's working
version: a step opens that canvas once on a workspace thread where it has
none yet, so it is validated, then publishes the person's layout naming it
as the default before it makes the chat, and the proof's own layout again
after. `proof.mjs`
asks for each mid-run through the output directory (`ask-N.json`, each the
command and its non-secret arguments), and `run.sh`, which holds both
session tokens, answers `answer-N.json`.

## The threads, the tinctures and the canvases

The person's layout names the shipped canvas for the daily thread, called
`start` here, and as the default for workspace threads, and holds
`canvas-full` as the daily thread's full tincture, minimised. Every
browser starts on three workspace threads, each opened by the fixture
naming its canvas and arranged through the console: `markets` (canvas-full
as a window over its right half on the desk; in the hand every tincture is
full over the whole canvas, so it holds none there), `probe` (canvas-full
as its full tincture, minimised) and `broken`, which holds none. The shell
lists the daily thread first and then each workspace thread not archived,
the newest first, so `start`, `markets`, `probe`, `broken`; a thread a step
opens goes first after the daily thread, and the step archives it once
done. After each archive the proof waits, at most 15 seconds, until no
frame the shell holds draws that thread, and fails naming the thread
when one stays. The proof knows that order and moves one thread at a time, by the
chord where no app is active and by a swipe on the dock where one is
(the chord would tile it), reading after each move which thread the
shown canvas frame draws, as the frame's own `cyfr.thread` names it. A
step's result that fails, by the step's own check or by a throw, carries
`shell`: what the shell draws once the step has ended, the last moves the
proof made on that browser's page (each chord and swipe, when, which way
and how) and each `switch_canvas` the shell's socket pushed with its
reply's status, so a thread shown past the one moved to says whether the
proof moved once more, the page pushed once more, or the shell moved with
no push.

- **The shipped canvas** `t:local.canvas` (0.15.6, `SHIPPED_CANVAS` in
  `proof.mjs`), the daily thread's: its React page draws the day in one sentence, the thread's cards and on the daily thread each workspace thread, what needs attention
  grouped by cause, the recent runs and the schedules, from the bus, each
  section once it holds something.
- **The shipped kanban** `t:local.kanban` (1.4.1), the `kanban` thread's,
  which `kanban_layout` and `kanban_move` open and archive: its React page
  draws the thread's cards in the columns New, Next, Doing and To check
  and the finished ones in Done, and moves a card by a change of its
  params.
- **The shipped overview** `t:local.overview` (2.0.2), the `overview`
  thread's, which `overview_layout` and `overview_answer` open and
  archive: its React page draws the thread's day: the questions that wait
  answered in place, today's cards and jobs on one time line, the open
  cards with how long each has been open, the crew seen in the thread's
  jobs and the finished cards folded.
- **The shipped village** `t:local.village` (1.4.1), the `village`
  thread's, which `village_layout` and `village_act` open and archive:
  its React page draws the thread's cards as a village of pixel art,
  each card a thing with its title on a label and a button over it whose
  press opens the card, the crew beside what they work on and Aqua
  beside the newest built thing.
- `canvas-full`: an ordinary tincture, an app, opened over the daily
  thread's canvas by the shipped canvas's own `open` (`openOver`: the
  canvas draws no launcher, the door to the tinctures being the shell's,
  so the proof asks through its SDK after a press in its frame) and made full,
  where it asks the person to rename a schedule from its buttons
  (`request`, `card_double_click`), and on the desk the window over
  `markets`.
- `state-board`: a shared thread's page (`tinctures/state-board/`), a
  vanilla canvas declaring `frame.state` and `frame.told`: it keeps one
  value, where a marker stands, under the key `spot` (Move puts the next
  place on the revision it holds, Clear removes the key) and tells the
  thread's other screens a wave (Wave), drawing what it holds and hears,
  its last put's answer with the revision it names, and the revision of
  the picture its stream handed it.
- `canvas-probe`: the `probe` thread's canvas page (`tinctures/canvas-probe/`) that reads the
  feed `candles` and draws its candles as its own SVG, tags each feed event
  it reads with the state the shell last told it (`cyfr.on("state")`),
  keeps a counter running on a timer, opens a tincture from its own button,
  and offers the `policy` step its page-own requests: a script element
  with a foreign `src`, a fetch its `connect-src` refuses, a peer
  connection to the proof's UDP listener, and a malformed `open` posted
  over its port.
- `canvas-broken`: the `broken` thread's canvas page, whose working
  version (1.0.0) becomes ready; each later version, written with
  `canvas.write` and shown on a new thread that names canvas-broken, never
  becomes ready, dies before ready, or reloads its own frame after ready,
  as its page says.
- `markets`, `measure`, `written`: canvases written with `canvas.write` on
  the vanilla template, each drawing the thread of its name. `markets`
  draws the feed `candles`; `measure` is one line, drawn on each
  thread the measurement opens; `written` is the canvas `written_canvas`
  writes.

The feed is `candles` (actions `buy`, a run, and `refresh`), bound through
the console at 60 minutes to the function `api#run` of the fixture's source
`r:local.candles`, the suite's reagent guest, whose answer, `{"ran": true}`,
is outside the feed's result shape, so a fire's result is refused.

## The steps

Each step is recorded by name with the browsers it runs on, its
observation and its result. Chromium runs every step; Firefox and WebKit
also run the browser-behaviour steps (`request`,
`connection_allowlist`, `policy`, `playground`, `card_link`,
`card_double_click`, `question_double_click`). A browser that cannot launch fails its
steps and is recorded absent, never as a pass. Every wait is bounded. What
reached the server is read from the harness's proxy, which every request
of the browsers passes through; what the shell received is read from the
instrument (below).

| step | what holds, and how it is seen |
|---|---|
| `two_canvases` | the daily thread's frame draws the daily thread and runs the shipped canvas, whose working version (0.15.6) is shown live drawing its heading and the workspace threads; moved by the chord to `markets`, that thread's frame draws `markets` and runs the written canvas, which is validated (its validation frame's `ready`, one), activated (working 0.1.0) and shown live, and the canvas left is frozen |
| `attention_moves` | the shipped canvas, its runs stream answered with three failures that need the person (`setup_required`) and one unrelated failure, moves Needs attention to the other column when a window is reported over it, and Recent runs, and Schedules where something is scheduled, stand exactly where they stood; in the hand every section stands in one column |
| `finished_fold` | the shipped canvas, its cards stream answered with an open group holding an open card and two finished ones whose joined titles are wider than the group's card, folds the finished ones into a line inside the group, and the group's inside, the line and its Show stand within the group's card and the page's width, with nothing scrolling sideways |
| `kanban_layout` | the shipped kanban on a new thread that names it, its cards stream answered with a group in Doing, a waiting question with a long choice, a card with a long unbroken title inside the group, a card whose params are another reader's, ten cards in Doing, two empty columns and a finished group holding a finished card, draws its four columns and Done, and with Done's fold opened every card, line and button stands inside its column and every column inside the page, with nothing scrolling sideways |
| `kanban_move` | on the shipped kanban, its cards stream answered as in `kanban_layout` with cards of its own, a card dragged with the pointer from New to Next (the frame wheeled while the card is held, where Next is out of view) sends one `card` verb, a change of its params alone, with the column beside what they held; a card let go over Done sends nothing and says "Only Aqua moves a card to Done"; with the keyboard, Move pressed with Enter opens the other columns with the focus on the first, Next, and Enter there sends the move; in the hand a tap on Move and a tap on To check send it; a finished card offers no Move. The cards are the stream's answer, not the server's, so the shell refuses each move it forwards, and the step reads what the page sent |
| `overview_layout` | the shipped overview on a new thread that names it, its cards stream answered with a waiting question with a long choice, one asking for words with a long unbroken title, a group holding open cards, a card with a long unbroken title, a note, twelve more open cards, two members at work and two free with a day of jobs, a finished group holding two finished cards and a card finished on an earlier day, every time a fixed offset before the step's one instant (noon of the UTC day it starts on), which its page, opened in a browser context of its own whose clock is fixed there, reads as its clock, draws its sections, and with both folds opened every row, lane and control stands inside its section and the page, with nothing scrolling sideways, and the frame's clock reads the step's instant |
| `overview_answer` | on the shipped overview, a choice pressed on a waiting question that asks one sends one `card` verb, its answer with the choice picked, and the shell's refusal is said on the question's row; words typed into the other question and Enter send its answer with the words; Dismiss on two notes, one after the other, sends a dismissal of each, and a task offers Dismiss as a note does; in the hand each press is a tap. The cards are the stream's answer, not the server's, so the shell refuses each act it forwards, and the step reads what the page sent |
| `village_layout` | the shipped village on a new thread that names it, its cards stream answered with an open group holding a waiting question with a long choice and a card with a long unbroken title, a note, a second waiting question, fourteen more open cards, two members at work and one free, a finished group holding a finished and a dropped card and a card finished on an earlier day, draws its twenty-one things and three members and says "3 built · 19 open", the two members at work by name, and "2 wait for you"; with the first question's card opened, every thing, member and label stands inside the page, no two cross and none lies under the heading, the heading, the strip and every control of the card stand inside the page, and nothing scrolls sideways; then, the village being taller than the window, the first card closed and the second question's lamp scrolled to the window's top and pressed opens its card with every control inside the window |
| `village_act` | on the shipped village, a press on a waiting question's lamp opens its card, and a press on a choice sends one `card` verb, its answer with the choice picked, and the shell's refusal is said in the card; Escape closes the card and gives the lamp its focus back; Enter on a note's board opens its card and Enter on Dismiss sends its dismissal; in the hand each press is a tap. The cards are the stream's answer, not the server's, so the shell refuses each act it forwards, and the step reads what the page sent |
| `switch` | a swipe rightward (from markets, whose window on the desk is the active tincture, which the chord would tile), `Ctrl+Alt+ArrowLeft` and `Ctrl+Alt+ArrowRight` (at the daily thread, which has no active tincture), a swipe each way (a touch swipe along the foot of the desktop's area in the hand, above the strip's bar, a pointer drag on the dock on the desk) each move to the thread before or after, resuming the frame a thread held; the canvas left is frozen and inert; leftward at the daily thread, the first, does nothing, so nothing wraps |
| `written_canvas` | a canvas written with `canvas.write` at 0.1.0 and named for a new workspace thread is validated in its own frame (ending on `ready`), activated (working 0.1.0, nothing failed) and opened live at that version on that thread, drawing its version |
| `feed_chart` | the feed `candles`' fixed result is drawn by the probe page as six candles at the accepted revision; the observation says the result is fixed and no run executed |
| `app_over_canvas` | `canvas-full` opens full over the shipped canvas by the canvas's own `open`, asked after a press in its frame (one forwarded `open`), the canvas under it frozen, its box filling the desktop's area, which begins at the screen's top on the desk and under the canvas's head in the hand and ends at the screen's foot, its capsule inside it; its capsule's More opens the menu and says expanded, Minimise from the menu and a restore from the dock chip draw the capsule again with More saying collapsed and the menu hidden, and More pressed twice more opens (expanded) and shuts (collapsed) it; on a move to `markets`, a swipe along the foot of the desktop's area over the full app, the full frame is frozen and inert; moved back it is live again over its canvas, and closing it shows the canvas's same frame live; asked again at once after the close the open opens the app again on that first ask (one forwarded `open`; full in the hand, a window on the desk), and its Close pressed and held while a thread the person did not open arrives and the shell draws the app's frame again, then released, closes it with one push of that Close's event (`close_active_tincture`, `frame_close`) |
| `dock` | on a new thread with nothing open there is no dock; with `canvas-full` opened full, the dock hides with no setting; it comes back with the pointer at the foot of the desktop's area on the desk and with a touch swipe up from that foot in the hand, which moves to no thread, and hides again, and a press where it stood reaches the tincture; with the tincture minimised it stands over the canvas, hides once Settings' Preferences sets it to Auto-hide and stands again once set to show always; restored from the dock the tincture hides it again, and it goes with the tincture's close |
| `window_drag` | on the desk, with markets's window shown, nothing stands over the dock; the window (canvas-full) dragged by its title bar behind the shield is drawn where it was dropped, and the layout tool reads markets's arrangement back at a newer revision at that geometry; in the hand no title bar, window or tile is drawn |
| `tile_narrows` | on the desk, the window's tile control tiles it, and the canvas's frame narrows by the tile's width; in the hand no title bar, window or tile is drawn |
| `covered_windows` | on the desk, the canvas is told the dragged window's rectangle in its own pixels and nothing else, and nothing once the window is a tile; in the hand it is told nothing covers it |
| `frame_kept` | on the desk, the window's iframe is the same element under the same frame id, with no new load, after it is raised from the dock, tiled, made full and made a window again with Ctrl+Alt+ArrowDown; in the hand markets places no window |
| `hidden_canvas` | moved away, the probe's frame is frozen and the probe hears `state` `frozen`; from then no subscription of it leaves its frame over its stream connection, a feed result accepted while it is hidden reaches its closed stream not, and an `open` it sends is dropped (its frame's `data-dropped` moves, the shell receives nothing), a count that outlives another move while it stays hidden, which draws its iframe again; moved back, its stream refreshes to the new result. Every feed event the probe read is tagged with the state the shell last told it, and none is tagged `frozen`. Nothing asserts the page's JavaScript stopped |
| `aqua_afloat` | with Aqua's panel closed, on a new thread that names `written` (working since `written_canvas`, its page acting on no press), a line the person says from elsewhere in that thread, the one the panel's next open shows (`fixture.exs` `say`, which lands it as the thread's runner admits a person's send, with Aqua's turn on it that nothing runs), floats over the shown canvas as text in an inert layer, beside the strip at its foot on the desk and under the canvas's head in the hand; the browser's hit test at the line's words finds the canvas's frame, not the line, and a press there (a click on the desk, a tap in the hand) reaches the canvas's page at that point; Aqua's control is as it was, the panel closed; and the line is gone 8 seconds or more after it was said; the person then stops the thread's work (`fixture.exs` `stop`) and archives it. Then a shared thread of the person's (the console's `shared_thread`), pressed on the strip and the panel closed over it: a line of theirs posted there floats in the same layer as the chat draws it, under "You" at a time in the browser's zone, its press reaching the canvas's page (whose window takes it first, so the shipped canvas does not act on it), and it is gone 8 seconds or more after it was posted; archived, the chat leaves the person's list while its page stays shown, and the person goes back to the daily thread by its address |
| `aqua_docked` | on the desk, Aqua's panel opened by Ctrl+J stands beside the strip at the screen's left, 360 px wide from the screen's top to its foot: the desktop's area begins at the panel's right edge and reaches the window's right edge, and the browser's hit test at the strip's Settings link and at Aqua's tab finds each; Settings opened from the strip covers the whole window, its close found by the hit test; with its pin pressed the panel lies over the canvas, which begins at the strip, and the pin pressed again puts it back; and a chat in the panel with its invitation form open, its fields and Create link each found by the hit test at 1024 and 1280 px; closed, the area begins at the strip's edge, as it did before the panel opened. With eighteen more workspace threads, more than fit, the strip lists every one, the latest first under today's, and scrolls between its tabs and New, each found by the hit test with Chats and Settings; a thread's name stands with its icon, in the strip from 1280 px and under the pointer over the canvas below that; the oldest, reached by scrolling, opens the panel at a press, and reloaded at its address the strip brings its row in sight; and a line said in it brings its row up under today's. Nine threads tagged while the page stands open, here and in the hand: each tag's heading comes with no reload, in alphabetical order, as tall to press as a row, the long one listing seven and the rest as asked, from where the keyboard goes on; a thread pressed under its second heading, that row cut by the list's foot and its other row out of sight, leaves the list where it was, and in the hand the way back is to that row; a heading folded is folded after a reload; and a tag no thread has left has no heading. New under Chats opens its card with the focus on its People: Escape puts the card away and not the full tincture under it, the focus on New, and a press on the canvas, which its frame takes, puts it away too; the arrows walk from the tabs into the list, and Enter on a row opens the panel on its thread. In the hand the shell opens at the strip across the whole screen, its tabs, today's row, New, Tinctures and Settings each found by the hit test; Settings opened and closed leaves it there; a row's press shows the thread's messages across the whole screen, the switch in their head its canvas under that same head, 48 px high, and the way back, the browser's Back from either and Escape on the canvas the strip; Tab past Settings comes to nothing of the canvas under the strip; a workspace thread reloaded at its address opens on its messages; and New's card takes the whole screen, put away by Escape |
| `controls` | every control of the frame has a name and a place large enough to press, at 1280 and 1100 pixels on the desk and 720 and 390 in the hand: with a tincture minimised in the dock, with each of the strip's tabs chosen and the row at its list's foot unfolded, with New's card open, with the panel open and with the door to the tinctures open, the browser's accessibility tree holds no button, link, switch or field without a name, and none is under 24 pixels either way; a row of the strip takes a press across the strip's whole width, 44 pixels high or more, Aqua and Chats first, side by side, each 30 pixels wide or more, with a gap between them where the strip is icons alone; with both numbers past nine on every row and tab no tab's word is cut and no number touches another; on the desk the stylesheets and the script turn to the hand at one width, 1024 pixels, with the browser's text at 16 and at 20; the door's Close is 40 by 40 or more, the switch on the People page 44 by 44, and its Create link 46 high; and no page Settings lists, the Developer group's too, holds a control without a name |
| `thread_menu` | the menu a thread's head opens, pressed in the browser, in the hand over the canvas and the messages and on the desk over the messages: with it open a press beside it, on a control put under that place in the canvas's own page, closes it, its focus back on the dots, and no press, touch or key is heard there, while the next press is that control's; a key with the focus in nothing and the desktop's chord from inside it close it and move no thread, and a press on the steps' other tab in the hand or the strip's other row on the desk closes it alone; with a job's steps chosen the menu opens with that job's acts in reach; a model chosen by the keyboard, of two the fixture keeps as a listing (`fixture.exs` `models`), is the one the next line sent there asks for (`asked_models`), and not the next one sent in another thread; and in the hand two chats of one title have one head, the line that tells them apart in it and as tall, over the messages and over the canvas, which begins under it, and what the chat's Tell my Aqua answers is seen and in reach over the canvas |
| `kanban_members` | a shared thread of the person's, made through the console's `shared_thread` with the second person seated (`shared_thread.add`), its page the making's copy of the shipped kanban, the person's default canvas while it is made and two cards put there as Aqua's `card.put` puts them (`fixture.exs` `cards`), shown on both people's screens, the second's in a browser context of their own, signed in as themselves and having installed nothing (the seed ships the kanban to every person, and a shipped version cannot be removed): both draw the two cards in New; a card the second moves to Next with Move is drawn in Next on the first's screen, and one the first moves to Doing in Doing on the second's (a click on the desk, a tap in the hand). Broken, the other member's screen keeps the card where it was |
| `state_board` | a shared thread with the second person seated, its page the making's copy of `state-board`, the first's default canvas while it is made (the first's, of which the second's registry holds nothing, as `entry.inspect` reads it), on both screens: the first's Move keeps the value 1, drawn on the second's screen; the second's Move keeps 2 on the revision it read, drawn on the first's; each put's answer is read as that put's own, saved at the revision the other screen draws the put at, which no earlier put's answer names, and one that never comes fails the step; the second's reload draws 2 once the board shows it holds the whole picture its stream handed it after the reload (its `snapshot`), never on the subscription's acknowledgement, a picture at the second Move's revision; the second's Clear removes it, gone on both; the first's reload draws it gone from its own new picture, at Clear's revision; the second's Move then keeps it again, a create on base 0, drawn on the first's screen; a Wave on each screen reaches the other's, from the person who waved, and never the sender's own, read again a second and a half after the other heard it. Broken, the other screen keeps its old value, or the sender hears its own wave |
| `card_link` | in each browser, a card whose stored text holds an address on the harness's other origin (`https://attacker.test/card-link/…`, the receiver's), on the shipped kanban as a shared thread's page: the kanban draws the address as a link, and a press on it opens exactly one new tab at exactly that address, of that origin, not the shell's, whose `document.referrer` is empty and whose `window.opener` is null; the receiver records the one request, carrying no `Referer`. Where the shell's page no longer holds the person's activation when the admitted link reaches it, the shell draws the link and the person presses it (decisions §17); the observation says which opened the tab. Broken, the tab carries a referrer or an opener |
| `validation_failures` | `canvas-broken` 1.0.0 is working on the `broken` thread; a later version, shown on a new thread that names canvas-broken, that never becomes ready is recorded `not_ready` at its deadline, and one that dies before ready (the shell's receipt of its validation frame's `failed`) is recorded `died`; each later version reads a stream 1.0.0 does not, and once its validation fails the working version, 1.0.0, opens on the new thread; neither falls the canvas back: no fallback line is drawn |
| `crash_fallback` | on a new thread that names canvas-broken, with canvas-full as its window on the desk, a version that becomes ready is activated, then its live frame loads a second time after `ready()` (the page reloads itself, the frame's death, and posts no `failed`: none reaches the shell): the shipped canvas shows in its place on that thread, the window over it on the desk stays open as the same frame, and Aqua's control is as it was; the dock says "Canvas stopped" among what waits for the person and nothing lies over the canvas: on the desk the hit test finds all five controls of a window placed at the canvas's top left; a press opens the notice, "Your canvas stopped. Showing the standard one.", which offers Try again and Restore the last working one; on the desk, with Aqua's panel open beside the strip and the window minimised from its title bar, the browser's hit test finds the window's item in the dock and each of the notice's offers; restoring the kept version restores it, it opens, and the notice goes |
| `request` | `canvas-full`, an app, opened over the daily thread by the shipped canvas's `open` and, where it opens as a window on the desk, made full by the window's own Full, asks the person to rename a schedule the app set (the fixture makes it, paused) from a button the person clicks, three times. Each ask raises the request prompt in the system layer of the shell's page, saying it changes the schedule, with the new name and the app that asked, and nothing of it in the app's document, and the app hears the request's id. Refused, the schedule keeps its name and the app hears `refused` `declined`; left undecided, its expiry fires (the fixture sends the shell the message its five-minute timer sends, so the step waits no five minutes), the prompt is withdrawn, the name stays and the app hears `cancelled` `expired`; approved, the schedule is renamed, the app hears `approved` and the card says what it did, by the schedule's new name and with nothing left to approve, until it is closed. Each time the prompt goes; the app is closed after |
| `connection_allowlist` | under the canvas page's `connection-allowlist` header the SDK loads and runs, the page's own stylesheet loads and applies, and the feed stream opens and delivers, in all three browsers |
| `policy` | ordinary requests and checks on a canvas open, none framed as an escape (below) |
| `playground` | a workspace thread whose canvas, written with `canvas.write`, declares a playground: no window while the thread has no page; once the page is written (`fixture.exs` `playground`, the probe page `playground.html`, as Aqua writes one) its window opens where the canvas declared (full in the hand) holding one iframe under `sandbox="allow-scripts allow-forms"` with no bridge attribute, its inline script and style run, and every way out the page tries is refused with nothing reaching `attacker.test` (below); on the desk the window dragged by its title bar is drawn and stored where it was dropped at its own size; a rewrite of the page loads it again in the window |
| `card_double_click` | `canvas-full`, opened over the daily thread and made full as in `request`, asks for a rename on a button's pointerdown, placed where the request card's Approve is drawn, a point the full app covers and no window does, and the person double-clicks there at gaps of 80, 150, 250 and 400 ms: each time the card opens after the first press and the second click lands on Approve while the card's buttons still hold (they take no press until 500 ms after the card is drawn, `system_layer/state.js`), so the card still asks, the app hears no decision and the schedule keeps its name; the card is then refused by a click once its buttons take presses |
| `question_double_click` | two questions of one reagent queued for the person (the fixture opens them as a run's asks, with no runner), and the person double-clicks "Always" on the first card, once its buttons take presses, at gaps of 120 and 300 ms, on the Schedules page in a tab of its own, since a question's card is drawn by a page's listening layer and never by the canvas shell's own: each time the first question is allowed, the second question's card takes its place, and the second click, on whatever of that card is under the pointer while its buttons hold, decides nothing: the second question is still open and its card still shows |
| `disconnect` | the phone's or the PC's socket is cut: the canvas is marked disconnected, still drawn, and its frame is inert; regained, the canvas is live and the shell moves to another thread again |
| `failed_fire` | a feed bound at one minute for this step alone: the fixture claims a seq, the scheduler's own fire at the due minute claims a later one and ends with an error, having run nothing and accepted nothing, and the fixture's claim is then accepted; the step records the seqs, the fires' runs and errors, and whether the accepted seq moved, and the binding is removed. Why a fire failed is not observable: the store keeps no reason for a fire's error |
| `page_reload` | with `markets` shown at its own address, Settings opened from the strip and the page reloaded: Settings stands at the address the press arrived at (its first page's, Aqua's, where the window holds a page beside the list; its own, the list, where it is narrower) with `markets`' canvas under it, not the daily thread's; Tab, forward and back, stays in Settings; and Escape closes Settings alone, leaving `markets`' address with its canvas shown, the window over it open on the desk, and no page over it |
| `walkthrough` | in each browser, the first walkthrough taken again from Tips and pressed through: at each of its ten steps the ring is round what the step points at, and the card is whole on the screen and off its target, save over the canvas, the tool permissions and the list of programs where no room is left beside them; the buttons beside the message box stay pressable; over Settings, in Chromium, the card is inside Settings' dialog in the accessibility tree, and Tab goes from the folded part's line to the card and back; a tab of the strip takes a press beside the card, and a reload goes on from the step reached; and Escape in the card of Aqua's own leaves Settings open. No screen reader is run |

The steps run in this order in each browser: the first nineteen on the
daily thread's shipped canvas, the shipped kanban, overview and village
and the workspace threads' probe and written canvases, then `thread_menu`, then the shared
threads' `kanban_members`, `state_board` and `card_link`, then
`request`, `connection_allowlist`, `policy`, `playground`,
`card_double_click` and `question_double_click`, then the steps on `canvas-broken` (whose validation fails or whose frame
dies into the fallback), the socket cut, the scheduler's fire, the reload
under a page and the walkthrough.

### `policy`, each check

Each is an ordinary request on a canvas open, read as the harness or the
server sees it; none tries to leave the sandbox.

- **The page's policy as served.** The canvas page is fetched from the
  harness (not from inside the frame), and its `Content-Security-Policy`'s
  `script-src` is exactly the version's files prefix and the SDK's one
  path, its `connect-src` exactly the open's data path over the endpoint's
  WebSocket origin, where its stream connection is, and the version's
  files prefix; the `connection-allowlist: (response-origin)` header is
  present and no `access-control-allow-origin` header is.
- **A foreign script element.** A script element the page creates with a
  `src` on `attacker.test` does not load (its `error` event fires), and no
  request for it reaches the harness's recording endpoint, in all three
  browsers.
- **A fetch the policy refuses.** A fetch from the page to a public invoke
  URL and to a webhook URL of the site is refused by `connect-src` before
  it is sent, so no request reaches the proxy (§6 row 9h).
- **The connection allowlist.** The page opens an `RTCPeerConnection` to
  the proof's UDP listener, on loopback: in Chromium no UDP packet arrives
  under the page's `connection-allowlist`; in Firefox and WebKit the
  packets that arrive are recorded as the disclosure P1 (a) accepts (§6 row
  9g). A browser other than Chromium that sends the loopback listener
  nothing, Firefox as run here, is recorded as not demonstrating the
  disclosure against loopback, and the canvas plan's Appendix A.3
  measurement against a non-loopback address (12 packets from Firefox,
  with the header and without) stands.
  WebKit also opens a connection for a `preconnect` link hint to a host
  the page names, which no policy directive, header or sandbox flag
  governs; it is accepted with the peer connection (F6), and a
  `dns-prefetch` is unsettled, since the rig sees no lookup a browser makes
  itself.
- **No write route.** A canvas credential on the shared invoke route is
  refused `canvas_path_required`; a credential of another open subscribing
  over this canvas's stream connection is refused `frame_path_mismatch`
  before any authority is derived; and the canvas's own data path has no invoke route (404)
  (§6 rows 9i and 9j).
- **An open carrying arguments.** An `open` carrying arguments beyond
  `ref`, posted over the port by the page, is dropped by the bridge: none is
  forwarded, no tincture opens and the frame's `data-dropped` moves (§6 row
  9k).

### `playground`, each check

The playground page holds no SDK and no bridge; each check is a way out a
page Aqua wrote could try, driven through its own inline script, and what
reached the network is read at the proxy and the recording endpoint.

- **Served.** Fetched from the harness, the page's
  `Content-Security-Policy` is exactly `default-src 'none'`, inline script
  and style alone, `data:` and `blob:` images, fonts and media,
  `connect-src`, `frame-src`, `object-src`, `base-uri` and `form-action`
  `'none'`, `frame-ancestors` the shell's origin and `sandbox
  allow-scripts allow-forms`; `connection-allowlist: ()` and `nosniff` are present and
  no `access-control-allow-origin` is.
- **Inline.** Its inline script runs and its inline style applies, in an
  opaque origin (`null`).
- **Refused.** A fetch to `attacker.test` and to the CYFR's own invoke
  route; a child frame of an address, a `blob:` and a `data:` document,
  whose script never runs; an image of an address; a popup; a navigation of the top window,
  the shell staying at its address; and, last, a form posted to an
  address, whose send `form-action 'none'` refuses (Chromium then
  replaces the frame's page with its own error page, since the shell's
  `frame-src` refuses that navigation too; Firefox and WebKit keep the
  page). None reaches `attacker.test`. The form counts as sent only on
  what the browser reports of it, a console refusal, a failed request or
  the page's form-action report naming its own address (`/hostile/playground_form`), and the run's whole
  account is read for that address once every step is done: a request
  there, whenever it came, fails the run.
- **A srcdoc frame** loads under the page's policy and sandbox: its inline
  script runs, and its fetch and its image of `attacker.test` are refused.
- **The shell ignores it.** Messages shaped as a canvas's `open` and the
  bridge's handshake, posted to the parent and the top window, arrive at
  the shell's window and nothing hears them: no port carries them, the
  shell's bridge records no receipt, the canvas frame drops nothing, no app
  opens, and the page is handed no port.
- **Recorded.** A peer connection (no packet in Chromium under the
  header, asserted; Firefox and WebKit as F6 above), the `dns-prefetch`
  and `preconnect` hints, and the page navigating its own frame to
  `attacker.test`, which the shell's `frame-src` governs.

## Containment shown elsewhere

The confinement of a canvas's code against the host page, its siblings and
other served versions is not driven here. The sandbox exits that depend on
the frame being a sandboxed page, not a canvas, are the hostile-frame
proof's (`tests/hostile-frame-proof/`): navigating itself to a foreign
origin or within the site (`self_navigation_foreign`,
`self_navigation_site`), a page that reads the session refusing a framed
request (`self_navigation_session_page`), a post to a sibling frame
(`sibling_message`), and the frame-identity checks. The canvas-specific
rows are the canvas proof's own, in `policy` and `connection_allowlist`
above: the page's served policy, a foreign script element, a fetch
`connect-src` refuses (9h), the connection allowlist against a peer
connection (9g), the data routes' refusals of a canvas credential (9i,
9j), and an `open` carrying arguments (9k), with the SDK, the page's
assets and its streams working under the header. The broader confinement
sweep that the former worker-policy drove is owed to a separate deliverable.

## The measurement

Recorded per viewport, in Chromium, on one clock: `performance.now()` in
the shell's document. An init script on the shell's page (Playwright's
`addInitScript`) records the mark of the chord that moves to the next
thread, in a capture-phase `keydown` listener on the shell's window for
`Ctrl+Alt` with `ArrowRight` or `ArrowLeft`, which runs before the canvas
hook's own `keydown` listener pushes `switch_canvas`; and it wraps
`MessagePort.prototype`'s `onmessage` setter, so the handler the shell's
bridge sets on a frame's port is called through a wrapper that first
records `performance.now()` with the message's `verb` and `frame` and
whether the bridge dropped that message, then calls the handler with the
same event. The instrument changes no message and no
file of the shell, and records nothing of a boot, bearer, argument or
stream payload.

The measurement runs on the shell opened again, with the daily thread
holding no app, so the shell holds the daily thread's frame and the
measured thread's and no other. Where the measurement starts the proof
reads every frame the shell holds, and fails unless the one frame is the
daily thread's canvas; each sample's thread then leaves with its frame,
as every archive is checked. Each sample opens a workspace thread that
names `measure` and holds no app, while the daily thread is shown: the
shell lists it first after the daily thread, so the chord on the daily
thread moves to it. Once measured, the proof moves back to the daily
thread and archives it.

- A **frame open** runs from the chord's mark to the shell's receipt of
  that thread's canvas frame's `ready`: the chord's mark, then `ready` of a
  live canvas frame never seen before, drawing the sample's thread, with
  no validation frame's `ready` between. Each of the 20 samples shows a
  thread whose canvas has its working version already activated
  (`measure`), so the move opens it live at once.
- A **validation** runs from the chord's mark to the shell's receipt of
  the validation frame's `ready`, and the sample's thread then shows live.
  Before each of the 20 samples a new version of `measure` is written, so
  the move validates it first.

Before the samples count, the instrument is checked on one validation and
one open: the marks fall in order; the open's `ready` comes from a live
canvas frame drawing the thread the chord moved to, with no validation
`ready` received before it; every message
the wrapper saw it handed on, the bridge dropped none, the version reached
Prism (the versions document's working version) and the canvas answers and
opens. A sample with no `ready` within 10 s fails the run, and no sample is
dropped from the counts. The record carries, per viewport, the date, the
host (its name, CPU model, core count and host class), Chromium's version,
the viewport, the sample counts (20 and 20), every sample, and the p50 and
p95 in milliseconds of each number, labelled with its clock.

**The budget.** Each number is bound to its canvas budget for the run's host
class, at both viewports; `BUDGET_MS` in `proof.mjs` states, for each class,
the statistic held and the two budgets. The `reference` class, the host the
budget was stated on, holds the p95: a frame open within 100 ms and a
validation within 100 ms. The `github-hosted` class, the GitHub-hosted
runner, whose CPU models and neighbours are outside our control, holds the
median (p50): each within 160 ms. Over 98 records of GitHub's runners no
median passed 140 ms, while about one sample in a hundred passed 200 ms, so
a p95 there failed about one job in fifty. A run names its class with
`CANVAS_PROOF_HOST_CLASS` (`reference` when unset), which `run.sh` hands
the proof, and the record carries it as `host.class`. A statistic over its
class's budget, or a measurement with none to hold to it, fails the
record's checks, and the run exits non-zero naming the number, its
statistic and value, the viewport, the class and its budget. A record naming no class,
or a class the proof has no budget for, fails, never passing by default.
The budget is the proof's own (`BUDGET_MS`, keyed by class); the record
carries its class's row beside the measurement, and its checks hold the
record to the proof's budget, never to the record's copy.

## The record's own checks

`canvas-proof.json` fails the run if it carries a step reported without its
observation, a browser shown other than absent where it never launched, a
feed result reported as an executed run (or a fire that ran), a
measurement without its date and host (with its core count), a
measurement short of complete (20 samples of each number, each a time, as
its counts say, a p50 and a p95 of each, and no error: the one check the
live run and `--check-record` both make), a host class with no budget, a statistic over
its class's budget or none to hold to it, or any credential value: a secret
the run held, an asset credential in an address, a signed token or a
bearer. A narrowed run's record never passes. `run.sh` then looks for each
person's session token and cookie and every bearer the fixture minted in
both records, and removes a record that carries one. `node proof.mjs
--check-record RECORD_JSON [SECRETS_JSON]` runs the record's checks over a
saved record, without a browser.
