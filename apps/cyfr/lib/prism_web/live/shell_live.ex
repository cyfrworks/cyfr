# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellLive do
  use PrismWeb, :live_view

  # The desktop is no route's: the `:athanor` session's root layout
  # renders it beside the page, so it establishes the session and its
  # athanor itself, the person's own (`PrismWeb.Focus` with no athanor
  # named), as the session's pages do.
  on_mount({CyfrWeb.ContextGuard, :protected})
  on_mount({PrismWeb.Focus, :assign})

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount(PrismWeb.SystemLayer.Hook)

  @gesture_events ~w(frame_move frame_resize frame_tile frame_full frame_minimise frame_raise
                     frame_close app_restore)

  # What an item of the open tinctures sends (`PrismWeb.CanvasLive`'s
  # dock and a full tincture's More), marked `from: "dock"`.
  @dock_presses ~w(frame_raise app_restore select_tincture open_visit door_open)

  # A canvas's verbs that move the person's screen, which it sends only
  # while it is shown to the person: under no Dashboard page.
  @moves_the_screen [:open, :settings, :show]
  # How long one thread's canvas, opened again for a denied stream, waits
  # before a denial opens it again.
  @reopen_interval_ms 60_000

  # How long after the first gesture not yet written the layout is
  # written: every gesture made meanwhile folds into that one write.
  @write_after_ms 500
  @write_retry_ms 5_000
  @write_retries 5
  @conflict_replays 3
  # The writes a page's end makes of the gestures still waiting
  # (`flush_layout/1`): the first, and one more after a newer revision.
  @flush_writes 2

  @moduledoc """
  The Prism shell, the person's screen: the canvas of each of their
  threads, the tinctures opened over them, the system layer, the strip
  and the panel and, when no canvas runs, the tincture picker. It fills
  the screen after the strip, and after the panel while it is pinned.

  It is no route's page. The `:athanor` session's root layout renders it
  as a LiveView of its own (`PrismWeb.Layouts`, `desktop`) beside the
  page's, so it mounts once per document load and stays while the person
  moves between the session's pages, each of which draws over it
  (`PrismWeb.DesktopLive` draws nothing): those moves replace the page's
  LiveView alone, and no frame the shell holds is moved or reloaded. It
  establishes the session itself (`CyfrWeb.ContextGuard`) and focuses on
  the person's own athanor (`PrismWeb.Focus` with no athanor named).

  At the screen's left edge is the frame's left side
  (`PrismWeb.AquaPanelLive`): the strip of the person's threads and
  chats, with the tabs Aqua and Chats over them and Settings at its foot,
  and the one panel that holds what is picked, a thread of the person's
  own or a chat. It is this view's nested LiveView, so it too stays while
  the pages change. It gets no frame's port, and no message body enters a
  frame.

  The document's end ends the shell: `terminate/2` writes any gesture
  still waiting to be written (once more on the newer layout when another
  screen published one meanwhile), then revokes every credential it
  minted. Nothing of the arrangement is lost: the layout holds every app's
  placement, and the shell opens the apps from it again at the next load.

  ## The threads and their canvases

  What the person moves between are their threads: the daily thread,
  first, and then every workspace thread of their athanor not archived,
  latest activity first, as `Aqua.workspace_threads/1` lists them, read
  whole once the layout is read and again after each change of the
  layout, and again whenever a thread of the list is announced
  (`Cyfr.Bus.ThreadListed` on the person's own `Cyfr.Bus.threads/2`
  topic), so its order is always the store's, as a shell opened now
  draws it. A thread no longer listed (archived, or gone) leaves the list
  with every frame of it, the daily thread shown in its place when it
  was shown.

  Each thread runs one canvas, which the shell never decides itself: the
  daily thread the one `Aqua.thread_canvas/2` answers for it, the layout's
  `daily`, and a workspace thread the one its listing names, its own or
  else the layout's `workspace`. The shell shows one thread, the daily
  thread at mount (`Prism.Frames.visible_canvas/1` answers its subject:
  `daily`, or a workspace thread's id). It opens that thread's canvas at
  its working version (`Compendium.canvas_versions/2`) as a frame keyed
  `{:canvas, subject}`, whose credential's row names the thread and whose
  handshake carries its kind, id and title (`Prism.Frames.open_thread/4`;
  the daily thread's title is `Today`, and a workspace thread's is its
  own, each control character dropped and cut at 120 code points, or
  `Workspace thread` when nothing is left), and holds the apps the
  thread's arrangement places over it, each as a window, a tile or full
  (`Prism.Frames.show_thread/6`): the daily thread's from the layout
  (`Compendium.layout/2`), a workspace thread's from its own row, read
  through the layout tool's `get` with the thread when it is first shown.
  A canvas of any publisher whose newest installed
  version is not its working version, its kept version or its recorded
  failure is validated first (`Prism.CanvasValidation`): only `ready`
  activates it. When a validation ends, the shell compares again: a newer
  version written meanwhile that needs validating is validated in its
  turn, each such version once, and otherwise the working version opens.
  The canvas on screen is decided again at once when the version CYFR
  ships of it is installed, the frame it stands in kept until the new
  version opens; any other version written waits until its thread is next
  shown.
  The shell reads its listing (`Prism.TinctureRegistry`) again each time it decides
  a thread's canvas with no frame held, and decides against that one read, so a
  tincture, a canvas or a version installed or removed while the shell is
  open is decided as the registry lists it now. A thread whose canvas is
  not installed shows no canvas, and validates nothing; its apps still
  open, and the picker is drawn.

  A layout published anywhere for this person (`Cyfr.Bus.LayoutPublished`
  on their own topic) is read again: one naming no thread is the layout,
  read with the list of threads and the daily thread's canvas, and each
  thread whose canvas changed lets its frame go, and its fallback, so the
  canvas it now runs is decided as it is next shown; one naming a workspace thread is that thread's
  arrangement, read again when the shell holds it. A thread whose
  listing names another canvas is let go the same way.

  A thread's playground is the one page Aqua wrote for it
  (`data/playground/<thread>/index.html`, `Prima.TinctureUrl.playground_file/1`).
  While the canvas shown declares `playground` and the thread has that
  page, the canvas layer draws it in a window of its own over the canvas,
  where the thread's arrangement (the layout, for the daily thread)
  places it, or else where the canvas declares it, framed from the page's
  route under a playground credential the shell mints for the thread
  (`Sanctum.TinctureAuth.mint_playground_credential/2`). The shell reads
  whether the page stands when it comes to show a thread
  (`Cyfr.Providers.Files.file/2`) and then follows the athanor's files
  topic (`Cyfr.Bus.FileListed`): each write of the shown thread's page
  mints the credential again and reloads the frame, once per write, and
  its removal, or its folder's, takes the window away. The window takes the
  browser view's gestures, written to the arrangement as the browser
  view's are.

  The thread on screen is the person's pick, which this view holds apart
  from the canvas it draws: `daily`, a workspace thread's id, or the id
  of a shared thread they hold a seat in. A shared pick draws the
  thread's page, read through the person's seat (`Aqua.thread_canvas/2`)
  and drawn for every member whatever they installed
  (`Prism.Frames.page_card/1`, `Prism.Frames.open_thread/4`), with no app
  placed and no playground window over it; a thread with no page shows
  no canvas. Its handshake's title is the thread's one name as the
  person's seat reads it, and the page opens again when that name moves.
  Only a pick changes
  it: a refresh of the arrangement, or a page closing over the canvas,
  draws the pick's canvas again.

  The person moves between threads with `Ctrl+Alt+ArrowLeft` and
  `Ctrl+Alt+ArrowRight`, or a horizontal swipe on the canvas's edge strip,
  each sent as `switch_canvas`, with no wrap at either end and no move
  from a pick the list does not hold; the same keys
  pressed inside a frame act as they do on the page, the frame's bridge
  handing them to the page's chord (the frame's `key` verb, which reaches
  no view). A thread's address (`/a/<athanor>/workspace/<id>`,
  `PrismWeb.DesktopLive`), a shared thread's as a workspace thread's,
  names its thread, which the shell's page hook sends as `switch_canvas`
  where the shell begins and each time the person moves the page to it
  (Back, Forward, a link), never for an address this view sent the page
  to; one the page reached before it took this view's latest move of it
  is stale and moves nothing (`seen`), so the address and the screen end
  on the same thread whatever crosses within a round trip, and Aqua's
  panel picks the thread a press in it reaches, or one a
  turn of Aqua's shows (`{:show_thread, subject}`); Aqua may name
  `previous`, the pick before the one shown, a shared thread too,
  which the view holds and stores nowhere. A workspace thread, named or
  the one a direction reaches, is shown only as the lookup by its id finds it
  (`Aqua.workspace_thread/2`), never as the list held it; an archived
  workspace thread of the person's own, named, is shown and held beside
  the list, which it never joins, so the keys and the swipe pass it by.
  A shared thread is picked only as the person's own seat reads it when
  it is asked (`Sanctum.SharedThreads.get/3`): one closed is refused
  with "That thread has been archived.", and one with no seat of theirs
  answers as a missing workspace thread. Naming the
  thread picked places it as it now stands. Nothing else switches the
  screen. After a move by a direction or the panel the page's address
  names the thread then picked, in place of the one before it; Aqua's
  panel is told each thread picked (`{:shown, subject}`) and follows it.
  A seat that ends or a shared thread closed reaches this view on the
  person's `Cyfr.Bus.shared_threads/1` topic (`Cyfr.Bus.SharedThreadChanged`):
  a shared pick or `previous` no longer seated or closed is let go, the
  screen showing `previous` when it still stands and the daily thread
  otherwise, and `previous` no longer names it.
  A Dashboard page's close pushes
  `show_canvas` to this view: the thread picked is asked as a press in
  Aqua's panel asks it, so the page closes onto its canvas at its
  address, and a reload shows that thread.
  Which thread is shown is this view's alone. Its hook keeps a mirror in
  the page's history entry, the thread's id and nothing else,
  written only from what this view tells it (`thread_shown`), and hands
  it back as `switch_canvas` marked `held` when the shell begins, at a
  reload or a rejoin, on a Dashboard page's address, which names no
  thread: decided as any switch is, so the page stays over the thread it
  was opened over and its close returns there. A page opened into a new
  tab has no entry of its own to read, so the daily thread's canvas is
  under it.
  A page a turn of Aqua's opens for the person, the Schedules form it
  filled, reaches this view from Aqua's panel (`{:open_page, href}`) and
  opens over the canvas as any of Prism's pages does.

  A workspace thread's canvas carries Aqua's browser view of that thread
  (`PrismWeb.ShellLive.BrowserLive`, rendered here under the person's
  context and the thread's id) in a window of the canvas layer, placed by
  the thread's arrangement (`Prism.Arrangement.browser/1`) and moved,
  resized, minimised and restored through it. A switch freezes the canvas it leaves, whatever it
  declares, and its apps unless they declare `background`; a canvas
  once opened stays held until the shell ends, its thread runs another
  canvas or leaves the list, or it falls back, and showing it again thaws it, unless its versions now name
  a newer version to validate or another working version: then the held
  frame is let go and the canvas is decided again, as one with no frame
  held is.

  ## Keys

  The key `threads` opens the person's threads, from a desktop's
  `settings` and from a desktop address with `?shell=threads&ref=<id>`
  (the palette's threads), handed here as `shell_key`: this view sends
  Aqua's panel `{:open, :list, ref}`, and the panel picks the thread a
  `ref` names, a shared thread or one of the person's own, read as any
  pick is. An address's `ref` is answered with the pick's own address in
  its place, so a reload replays no pick the person has left. A
  canvas's `settings` of `aqua` and of `chat` send the panel
  `{:open, :aqua, ref}` and `{:open, :chat, ref}`; what the panel then
  shows is its own, and this view never reads it.

  A canvas frame is a page like any tincture's: its messages over the
  port its bridge hands it are the shell verbs of `Prima.TinctureWire`,
  as `frame_verb`. Its handshake hands it its bearer and its `canvas`
  block (`Prima.TinctureWire.canvas_handshake/5`); `installed` (every
  listed tincture that is not a canvas, by name) is pushed to each held
  canvas frame after its handshake and whenever the listing changes, and
  `posture`, `covered` and `state` come from the glass. From the live,
  visible canvas, `ready` keeps it standing, `failed` before `ready`
  falls it back (below), `open` is the person's open of a listed
  tincture, placed where the layout has it or as
  `Prism.Arrangement.open/4` places it, on a subject of a kind the app
  declares when it names one, which the app is handed at its handshake
  or, open already, as it is opened again; `prefs` writes the person's preferences for the canvas over
  the revision this view handed the frame or last answered it
  (`Compendium.put_desktop_prefs/5`); `card` runs the canvas's acts on cards as
  `card.act` through the gate as the person, once the Compendium has held
  them to the frame's thread, its credential's standing on the release,
  the version's declared acts, the cards and choices the thread's
  stream publishes now and each act's fields
  (`Compendium.desktop_card/4`), and is answered `card` with its outcome
  and the index of an entry refused, and a change refused `stale` with
  the card's revision that stands now; the act's context carries the
  frame's thread, the reference of its tincture and its credential's id
  (`frame_credential`). `open` of a card's link (`card`, `revision`,
  `url`) opens `url` only when the card is one the frame's thread
  publishes now, at that revision (`Compendium.desktop_link/3`), its text
  holds the link (`Prima.Links.of/1`) and the link is an address of the
  web, of no origin of this CYFR (`Prima.Links.kind/2`, against
  `Sanctum.addresses/1`); the canvas hook opens it in a new tab with no
  opener and no referrer while the shell's page holds the person's
  activation, and otherwise this view draws it as its own link over the
  canvas, opening nothing. A visit address (`{:visit, share}`) in the
  card opens only when the share's audience is the frame's thread and the
  person is seated there, read in one statement with the seat
  (`Sanctum.Shares.visit_in/3`), the person's own share to that thread
  among them: no new tab and nothing drawn, the view moves its own page to the
  visit's address through its hook's `navigate`, a live move that needs
  no activation, and the address opens it there (below). Every other
  refusal of a card's link is `not_found`, and the refusal of a visit
  address in the card also tells the person, on this view, that the
  tincture is no longer shared with them, as a refused visit does, or, of
  a share they revoked themselves, that they ended it.
  `show` opens a file of a card of the
  thread the frame's credential is bound to, a picture in the shell's
  large view over the canvas and any other file as a download, and is
  answered nothing (`Prism.Frames.show_file/3`); and `settings` opens one of the Dashboard's pages
  for the person's UI mode (`PrismWeb.Nav`) as the overlay over the
  desktop: the view pushes `navigate` to its own hook (`ShellPage`, on
  `#shell-page`), which moves the page's LiveView there, so the canvas
  that asked keeps running under it; `chat` opens the panel in place
  on a chat and `aqua` on Aqua, each at the thread a `ref`
  names when the person's own seat reads it there (a shared thread they
  sit in, a thread of their own), and a Dashboard page ignores a `ref` but
  Executions, which opens at the run it names in either UI mode. A
  canvas runs no operation and asks the person for none: its `request`
  is dropped, told `cancelled` from a hidden canvas as its other acts
  are. An open, a write and a send of acts on cards are answered over the frame's port
  (`canvas_answer`) with their typed outcome, `cancelled` when this view
  did not act on them (an app's open too, `opened`, and a `card` from any
  frame but the canvas shown live). No verb of a canvas's waits on an
  input of the person's.

  ## Visits

  A visit's address, `/visit/<share>` (`PrismWeb.DesktopLive`), reaches
  this view from its hook as `open_visit`, as does a press of a visit's
  item on the dock, and is used once: the answer names the address of
  the thread shown, which the hook puts in its place, so a reload reopens
  nothing and the next press of the same link opens it again. The share is read as the person
  may visit it now (`Sanctum.TinctureAccess.get_shared/3` at `:active`):
  admitted, the visit opens as the active full launch, the frame
  `Prism.Frames.visit/4` mints, its credential naming the share; the
  share's owner gets their own window of the tincture, as a pick of
  their list opens it (`focus_named/3`), with no frame naming the share
  and no use of it; and every refusal, whatever its cause, opens nothing
  and says "This tincture is no longer shared with you.". A held visit
  whose frame credential is revoked ends and says so, once, naming the
  tincture, or how many and their names when several end together: at the
  news (`Cyfr.Bus.FrameCredential`), or when a suspend, a resume or a
  renewal finds it revoked (`Prism.Frames.end_visit/3`). A
  visit's frame asks the person nothing: its `request` and `credential`
  are dropped as a hidden frame's are (`app_ask/3`).

  The view lists the tinctures shared with the person
  (`Sanctum.Shares.offered/1`, read at its connected mount and again at
  every share's change, `Cyfr.Bus.shares/0`, and every change of a
  shared thread they sit in), each "‹tincture›, ‹owner›'s", its press
  opening the visit, in a list the strip's Shared opens: a share revoked leaves the list at once. A window of
  the person's own tincture offers Share (`share_tincture`), which opens
  the sharing sheet on the desktop's layer; only the person's confirm of
  the sheet makes a share.

  ## The door

  Every tincture the person may open stands in one grid, the door
  (`PrismWeb.ShellLive.Door`, a popover a button opens by naming it):
  their own, which the listing holds, canvases apart, and those shared
  with them. A press of one of their own (`door_open`) opens it where the
  arrangement of the thread shown places it, by the gesture a canvas's
  own `open` makes, so as a window or a tile at the desk and full in the
  hand; where that thread is not arranged now, with no canvas running,
  on a shared thread's page or under a full launch, it opens as the
  picker's launch. A press of a shared one opens its visit (`open_visit`).
  A tincture that arrives in the listing at a change of the athanor's
  tinctures while this view is open is marked New in the door, and the
  mark is the person's (one key of `users.prefs` for each,
  `door_new:<athanor>:<reference>`, set and taken away alone), so every
  screen of theirs draws it, read again each time the door is shown,
  until that tincture has opened once, by the door, the picker, its
  address or a canvas, or is no longer listed; an open refused leaves the
  mark. A tincture that arrives while no screen of the person's is open
  carries no mark, and neither does one shared with the person. A shared
  canvas is not listed.

  A canvas frame bound to a shared thread (`sth_`) runs that thread's
  page, which no person's preferences or listing reach: its handshake
  carries no preferences, it is pushed no `installed`, its `prefs` writes
  are refused, and its `open` of a tincture is refused `not_found`
  whatever the person installed; a card's link is opened as anywhere.

  A canvas frame's handshake carries the person's preferences for that
  canvas, reduced to the version's schema, with their revision; the
  screen's appearance (`Prism.Appearance.block/2`, from what the browser
  reported at connect); and the person's display name. The appearance's
  zone is the person's: when another of their screens moves it
  (`Cyfr.Bus.ReadingChanged`), the view takes the new one and has every
  open canvas told it (`canvas_appearance`), so one screen says one day,
  the person's, as the panel does. While a canvas
  with a chrome declaration is the visible canvas and has not fallen
  back, the view has the canvas hook wear its tokens (`chrome`), and
  Prism's default otherwise.
  `ready` and `failed` report how a canvas's page loaded and runs, so they
  count from a hidden canvas too, frozen or not the one shown: its `ready`
  makes it ready, and its `failed` before that marks it died, which falls
  it back once the canvas is shown. A `failed` from a canvas
  this view recorded as ready, shown or hidden, changes nothing: a page
  error after `ready` is not a crash. From a validation frame only `ready` and `failed`
  act. A canvas's other verbs from a canvas the glass does not show
  live, and a canvas's verbs from a frame that is not a canvas's, are
  dropped and counted.

  ## Arranging

  The canvas hook sends one event per gesture, once the gesture settles:
  the end of a drag or a resize, never while it runs, or one press of a
  control or a key. Each names the frame the shell handed the app
  (`frame`) or a listed tincture (`ref`):

  | event | payload | the app |
  |---|---|---|
  | `frame_move` | `frame`, `geometry` | stands as a window at `geometry` |
  | `frame_resize` | `frame`, `geometry` or `share` | a window takes `geometry`, a tile `share` |
  | `frame_tile` | `frame`, `side`, `share` | stands as a tile at `side` |
  | `frame_full` | `frame` | takes the whole area |
  | `frame_minimise` | `frame` | leaves the screen, keeping its place |
  | `frame_raise` | `frame` | goes above every other |
  | `frame_close` | `frame` | leaves the canvas |
  | `app_restore` | `ref` | a minimised app comes back, raised |

  `geometry` is `{x, y, w, h}` and `share` a whole number, in hundredths
  of a percent of the canvas, `side` is `left` or `right`, each within the
  layout's bounds (`Prima.Layout`): `x` and `y` from 0 and `w`, `h` and
  `share` from 1, each to 10000. An event changes nothing for a frame
  this view does not hold, an app of a thread not shown, a canvas behind
  a launch from the picker, a payload of another shape, a placement in
  the hand, where every app is full, an app the layout does not place or
  a document the layout refuses; no event is answered. A gesture
  is made at once on the frames, keeping every frame still placed, and
  on the arrangement of the thread shown as this view holds it
  (`Prism.Arrangement`): the daily thread's in the person's layout, a
  workspace thread's its own. `installed` is pushed again to every
  canvas frame.

  Each thread's arrangement is written whole, as the person
  (`PrismWeb.Ops`), over the revision this view last read or wrote: the
  daily thread's as the layout, through the layout tool's `edit`, and a
  workspace thread's through its `arrange`. The writes go 500 ms after
  the first gesture not yet written, with every gesture made meanwhile
  folded into its thread's one write. A write refused for a newer
  revision reads that arrangement again, makes the gestures that waited
  on it again, each that still applies, and writes again, up to three
  times; one refused for a thread no longer found lets that thread's
  gestures go; a write the store cannot answer is tried again every five
  seconds, up to five times, the frames left as they are. A thread whose
  write is let go so has its last saved arrangement back, and the writes
  of the other threads go on. An
  arrangement read while gestures wait to be written to it leaves the
  view as it is; a read of the revision this view last read or wrote,
  its own write announced among them, changes nothing; any other read is
  taken whole.

  ## The fallback

  A canvas the glass shows that has not sent `ready` within ten seconds of
  being shown — its frame's open, for one that opens shown — that sent
  `failed` before it, or that could not be opened, falls back
  (`Prism.Fallback`, `not_ready`); so does one whose frame dies while the
  glass shows it (`gone`: the page loaded a second time), a hidden canvas
  that failed before its `ready`, once it is shown (a hidden canvas whose
  frame dies is discarded, and opens anew once shown), and a canvas whose
  new version did not start and which has no earlier version to show
  (`not_validated`). A hidden canvas runs no ready deadline, since it
  reads and acts on nothing: one not ready yet has the whole ten seconds
  from the moment it is shown, and one ready before it was hidden stays
  ready.

  Falling back discards that canvas's frame, and a validation of it, with
  their credentials, and opens the shipped canvas (`t:local.canvas`) in its place on this glass,
  with no validation and no write, still bound to that thread. Every app
  over it, every other thread's canvas and the assistant's panel stay as
  they are, and the person goes on
  arranging. While the glass shows it, the system layer draws one line in
  at the canvas's top offering to try again and, while the canvas keeps one,
  the last working version. A canvas fallen back stays so: its late
  `ready` changes nothing, and the shipped canvas dying in turn is torn
  down with its credential and not opened again until the person tries
  again, the line standing. The
  fallback ends only on the person's choice — the thread's canvas opened
  again, the kept version once the system layer restored it —
  or when its thread runs another canvas or leaves the list; a
  publication that only arranges keeps it, so saving a gesture never
  opens the failed canvas again.

  ## What waits

  The view counts what waits for the person
  (`PrismWeb.ShellLive.Waiting`): their confirmations, questions and
  frames' requests, the files offered to them, the passkeys that wait
  to be added, and a newer version of the canvas their threads are drawn
  on. The dock tells each (`PrismWeb.CanvasLive`), and its
  count's press reads the count again (`count_answers`). The newer
  canvas's press opens Preferences at Canvases (`canvas_newer`), and its
  second control puts it away for that version (`canvas_newer_close`).

  ## The picker

  The picker is preview-first: a large 16:9 preview stage with vertical
  capsule navigation, a compact info bar and keyboard navigation (←/→
  tinctures, ↑/↓ previews, Enter launches). It is drawn when no canvas
  runs: a thread whose canvas is not installed, or a layout that could
  not be read. Launching a tincture opens its frame
  as the active full frame above everything the canvas draws; closing it,
  from inside the tincture or through its capsule, shows the next open one
  or returns to the canvas.

  ## Prompts

  A frame never asks for a secret. Its `credential` verb, honoured only
  from a live, visible frame whose version declares `vault.create`, sends
  the system layer a credential-entry prompt naming the tincture that
  asked; when the prompt closes the
  frame is told, through `frame_credential` and its bridge, whether an
  entry was saved and nothing else.

  ## Requests

  An app asks the person for one of their own acts with `request`, only
  from a frame they see; a canvas asks for none. The Compendium
  reads it (`Compendium.desktop_request/3`) as a call with the preview
  CYFR built of exactly it, which the system
  layer's request prompt shows above every frame naming the frame that
  asked and runs once they approve it, as the person framed with the
  frame's thread and tincture, so what it starts is the frame's
  (`Opus.Record`). The frame performs
  nothing. A request waits under the person (`Cyfr.Requests`, which their
  attention lists) and is answered `requested` with its id, then
  `decided` once the person approves, refuses or dismisses it, the gate
  refuses its call, or it waits five minutes undecided (`expired`, its
  prompt withdrawn). An approved call that needs a fresh confirmation is
  decided once that confirmation ends, whatever time it takes: `approved`
  when it is proven and the call runs, `cancelled` when it is cancelled
  or voided, `cancelled` `expired` when it expires. One request of a
  frame waits at a time: another
  meanwhile is answered `cancelled` `busy` and asks nothing; one the
  domain refuses is answered `refused` with its class, the person never
  asked, and a grant, of which there is none to give, `refused`
  `conflict`; one whose frame this view stops holding is withdrawn, told
  nowhere. A decided request leaves this view, so no later report of its
  prompt runs or answers anything.

  ## Frames

  The shell holds its frames as a `Prism.Frames` value in its assigns:
  that module opens, places, freezes, discards and attributes every
  frame, and reaches each frame credential only through
  `Sanctum.TinctureAuth`. The canvas (`PrismWeb.CanvasLive`) draws them,
  and sends the shell each arrangement of the person's layout it reads;
  the shell holds the frames that arrangement places. It is the shell's
  first element and the picker its last, so nothing whose presence varies
  is drawn before the canvas layer, and drawing or hiding the picker moves
  no element: no patch of the page reloads a frame the canvas holds or
  takes the system layer's open dialog out of the top layer. No element
  around the frames pushes an event, since the page locks the element an
  event is pushed from until its reply, and a patch made meanwhile would
  bring back a frame the layer discarded: the shell's keys (`keynav`) are
  heard by the shell's own hook (`ShellPage`, on `#shell-page`, an empty
  element of its own), which hands this view a key typed on the desktop as
  `keynav`, Escape naming the window shown (the element's `data-frame`) as
  a Close press does, and keeps every key typed into a field or inside what stands
  over the desktop (a Dashboard page, the strip, the panel) for
  that, so no key typed there launches or closes an app. The system layer
  (`PrismWeb.SystemLayer`) is mounted above them.

  The `IframeBridge` hook hands a frame a `MessagePort` on its first load,
  and the frame credential over that port only (`frame_handshake`,
  answered once per frame). The frame's SDK sends data to the endpoint
  under that bearer; the port carries the shell verbs of
  `Prima.TinctureWire`, which reach this view as `frame_verb`. A message
  that does not decode, that names a frame this view does not hold live
  (a frozen canvas's `ready` and `failed` excepted), or that asks for what
  its frame may not, is dropped and counted; no
  verb places, sizes or raises a frame. When a frame freezes or goes live
  again the view pushes `frame_state`, which the canvas hook relays to the
  frame's bridge.

  A live frame that is not a validation's, a shown canvas's included, has
  its credential renewed before its deadline while this view holds it
  (`Prism.Frames.renew/4`), and every frame, a canvas's included, is
  resumed under a new bearer when it is shown again: the view pushes each
  new bearer as `frame_bearer`, which the canvas hook relays to that
  frame's bridge alone, ahead of the frame's `frame_state`, and keeps
  none. A frozen frame is not renewed; one hidden past its deadline is
  resumed under a new deadline when it is shown again, while the person's
  session or key stands.

  A full frame fills the apps' area, and
  the canvas makes every layer under it `inert`. The strip, the dock,
  the full frame and its capsule, the system layer and the assistant's
  panel stay reachable.

  Activation, a press and the system layer's restore run in this view's
  own callbacks; it starts no task for them. Every credential this view
  minted is revoked on each path that ends it: `terminate/2` (the socket
  closed, the person navigated away, the view redirected) and the
  archived-athanor notice before it redirects. A new socket is a new open:
  nothing minted under an earlier one carries over.
  """

  require Logger

  alias Prism.CanvasValidation
  alias Prism.Frames
  alias Prism.Fallback
  alias Sanctum.TinctureAuth

  # How long a canvas has, from the moment the glass shows it, to send
  # `ready` before the shell falls it back (`ready_deadlines/2`): from
  # its frame's open, for one that opens shown, so a page that never
  # loads, and so never handshakes, falls back as one that loads
  # and dies.
  @canvas_ready_ms 10_000

  # The daily thread's title, as its canvas's handshake carries it; the
  # title of a workspace thread whose own reads as nothing; and the bound
  # of a title on the handshake (`Prima.TinctureWire`).
  @daily_title "Today"
  @no_longer_shared "This tincture is no longer shared with you."
  @stopped_sharing "You ended this share."
  @workspace_title "Workspace thread"
  @max_handshake_title 120

  # A workspace thread's arrangement before it is read: nothing placed.
  @unarranged %{postures: %{}, browser: nil, playground: nil}

  # A frame credential is renewed this long before its deadline, or at
  # half its life when that life is shorter than twice this; never sooner
  # than the retry interval after it was armed.
  @renew_ahead_ms 300_000

  # How often a renewal the store could not answer is tried
  # again, while the deadline is further away than this.
  @renew_retry_ms 30_000

  # ============================================================================
  # Mount
  # ============================================================================

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Canvas")
      |> assign(:active_nav, "canvas")
      |> assign(:frames, Frames.new())
      # The visits the standing notice says ended, and its words
      # (`visits_ended/3`).
      |> assign(:ended_visits, {[], nil})
      |> assign(:renewals, %{})
      |> assign(:posture, "desk")
      |> assign(:arrangement, nil)
      |> assign(:layout_base, nil)
      |> assign(:document, nil)
      |> assign(:daily_canvas, nil)
      |> assign(:threads, nil)
      |> assign(:archived, %{})
      |> assign(:arrangements, %{})
      |> assign(:pending, [])
      |> assign(:write_timer, nil)
      |> assign(:write_retries, 0)
      |> assign(:told, %{})
      |> assign(:link_admitted, nil)
      |> assign(:shared, nil)
      |> assign(:link_drawn, nil)
      |> assign(:showing, :pending)
      |> assign(:canvas_ready, MapSet.new())
      |> assign(:canvas_died, MapSet.new())
      |> assign(:canvas_deadlines, %{})
      |> assign(:trialled, %{})
      |> assign(:fallbacks, %{})
      |> assign(:noticed, nil)
      |> assign(:spent, MapSet.new())
      |> assign(:reopened, %{})
      |> assign(:credential_prompts, %{})
      |> assign(:requests, %{})
      |> assign(:large_view, nil)
      |> assign(:prompt_seq, 0)
      |> assign(:tinctures, [])
      |> assign(:canvases, [])
      |> assign(:focused_index, 0)
      |> assign(:current_preview_index, 0)
      |> assign(:theme, nil)
      |> assign(:scheme, nil)
      |> assign(:report, %{})
      |> assign(:appearance, Prism.Appearance.block(%{}, Prism.Appearance.mode(nil, nil)))
      |> assign(:person, %{"name" => nil})
      |> assign(:prefs_held, %{})
      |> assign(:chrome, nil)
      |> assign(:aqua_panel, nil)
      |> assign(:browser_shown, %{})
      |> assign(:playground_pages, %{})
      |> assign(:shown, nil)
      |> assign(:previous, nil)
      |> assign(:moves, 0)
      |> assign(:covered, false)
      # The path the page is at, as its hook last said.
      |> assign(:path, nil)
      |> assign(:shared_tinctures, [])
      |> assign(:dock_autohide, false)
      |> PrismWeb.ShellLive.Waiting.init()
      |> assign(:door_query, "")
      |> assign(:door_new, MapSet.new())
      |> assign(:door_shared, [])
      |> assign(:listed, false)

    socket =
      if connected?(socket) do
        # Subscribe to archive notifications so the shell stops using
        # a context whose athanor is no longer active, to the athanor's
        # tinctures so an install or a removal is listed and each canvas
        # decided again, to the person's own layout topic so a layout
        # published anywhere is read again, to their list of threads,
        # so a thread new, renamed, given another canvas or archived is
        # read again, to their shared threads, so a seat that ends or a
        # thread closed leaves the screen, to their frame credentials, so
        # a visit whose right ended closes at once, and to every share's
        # change, so what is shared with them is read again.
        ctx = socket.assigns.context

        if ctx.athanor_id do
          actor = Sanctum.Context.actor(ctx)
          Cyfr.Bus.subscribe(actor, Cyfr.Bus.notify(actor))
          Cyfr.Bus.subscribe(actor, Cyfr.Bus.tinctures(actor))

          if Prima.PersonId.person?(ctx.user_id) do
            Cyfr.Bus.subscribe(actor, Cyfr.Bus.layouts(actor, ctx.user_id))
            Cyfr.Bus.subscribe(actor, Cyfr.Bus.threads(actor, ctx.user_id))
            Cyfr.Bus.subscribe(actor, Cyfr.Bus.files(actor))
            Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.shared_threads(ctx.user_id))
            Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.frame_credentials(ctx.user_id))
            Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.shares())
            Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.reading(ctx.user_id))
          end
        end

        params = get_connect_params(socket) || %{}

        # The browser's zone reads the person's day (`Aqua.Day`), and with
        # its language, the pages Aqua's browser shows: one write of both,
        # each kept when it reads and differs from the stored one
        # (`Aqua.Reading`). A refused one leaves the stored one standing.
        if Prima.PersonId.person?(ctx.user_id),
          do:
            Aqua.put_reading(ctx.instance, ctx.user_id, Map.take(params, ["time_zone", "locale"]))

        socket
        |> assign(:covered, covered_at?(params["_path"]))
        |> assign(:report, params)
        |> assign(:scheme, params["scheme"])
        |> assign(:person, %{"name" => Prism.Appearance.person_name(ctx.instance, ctx.user_id)})
        |> load_tinctures()
        |> load_shared()
        |> load_prefs()
        |> PrismWeb.ShellLive.Waiting.start()
        |> load_door()
        |> then(&assign(&1, :appearance, appearance(&1)))
        |> then(&push_event(&1, "theme", %{theme: &1.assigns.theme}))
      else
        # The page as the server first sends it already carries the
        # person's choice of light or dark, so it never paints the other.
        load_prefs(socket)
      end

    {:ok, socket, layout: false}
  end

  # `ui.tincture.focus` and the palette move the page to the desktop with
  # `?publisher=&tincture_name=` (`PrismWeb.DesktopLive`), which this view's
  # hook reads from the page's address and hands here as `focus_named`, once
  # (`handle_event/3`'s answer). The pair is resolved against the list the shell holds, and the tincture it
  # names is focused in the picker and opened, by the launch a person's own
  # pick makes, so it opens over a canvas as without one and passes every
  # check that launch passes. A pair matching nothing opens nothing and
  # leaves the current selection alone rather than snapping the person to
  # the first card.
  defp focus_named(socket, publisher, name) when is_binary(publisher) and is_binary(name) do
    case Enum.find_index(
           socket.assigns.tinctures,
           &(&1.publisher == publisher and &1.name == name)
         ) do
      nil ->
        socket

      idx ->
        socket = focus_tincture(socket, idx)
        launch_tincture(socket, Enum.at(socket.assigns.tinctures, idx).id)
    end
  end

  defp focus_named(socket, _publisher, _name), do: socket

  # ============================================================================
  # Picker navigation events
  # ============================================================================

  @impl true
  # The named address is used once: whatever it opened, or nothing, the
  # answer names the address of the thread shown (`shown_path/1`), which
  # the hook puts in its place, so a reconnect, a reload or Back finds
  # nothing to open again and a reload shows that thread.
  def handle_event("focus_named", %{"publisher" => publisher, "name" => name}, socket) do
    socket = focus_named(socket, publisher, name)
    {:reply, %{desktop: shown_path(socket)}, socket}
  end

  # A press on an item of the open tinctures is made as the same press
  # anywhere else; once the tincture it names is the one shown
  # (`dock_shown/3`), a Dashboard page over the desktop is left, as the
  # shell's own navigation leaves it (`show_canvas`), and the keyboard
  # moves into the tincture's window (`frame_focus`), so Escape typed next
  # closes it. A press refused leaves the page and the focus where they
  # are. Leaving the page loses what an unsaved form there held, as any
  # other link of the shell does; nothing is asked.
  def handle_event(event, %{"from" => "dock"} = params, socket) when event in @dock_presses do
    params = Map.delete(params, "from")

    socket =
      case handle_event(event, params, socket) do
        {:noreply, socket} -> socket
        {:reply, _answer, socket} -> socket
      end

    {:noreply, dock_shown(socket, event, params)}
  end

  # Whether a Dashboard page is drawn over the desktop now: the page's
  # address, as the desktop's own hook reads it after each move and at a
  # rejoin, read as the join's is (`covered_at?/1`).
  # Aqua's panel, which the page covers too, is told.
  def handle_event("page_shown", %{"path" => path}, socket) when is_binary(path) do
    covered = covered_at?(path)
    if pid = socket.assigns.aqua_panel, do: send(pid, {:covered, covered})
    {:noreply, assign(socket, covered: covered, path: path)}
  end

  # What the person's system shows moved between light and dark while the
  # page is open (the desktop's own hook): where they left the choice to
  # the system, the canvases are told.
  def handle_event("scheme", %{"scheme" => scheme}, socket) when scheme in ["light", "dark"],
    do: {:noreply, socket |> assign(:scheme, scheme) |> appear()}

  # The thread this screen shows, asked by a page's close or the brand:
  # the pick asked as a press in Aqua's panel asks it (`shown_asked/2`),
  # so a page over it moves to its address, as a new entry, and closes.
  # A screen that shows no thread yet sends the page to the desktop's.
  def handle_event("show_canvas", _params, socket) do
    case socket.assigns.shown do
      nil -> {:noreply, move_page(socket, shown_path(socket))}
      subject -> {:noreply, shown_asked(socket, subject)}
    end
  end

  # A visit's address, `/visit/<share>`, which the hook hands here each
  # time the page reaches it, or the dock's item of a visit
  # (`open_visit/2`). The address is used once, as a named one is: the
  # answer names the address of the thread shown, which the hook puts in
  # its place, so a reload opens nothing and the next press of the same
  # link reaches the page as a move.
  def handle_event("open_visit", %{"share" => share_id}, socket) when is_binary(share_id) do
    socket = open_visit(socket, share_id)
    {:reply, %{desktop: shown_path(socket)}, socket}
  end

  # Share on a window of the person's own tincture: the sharing sheet on
  # the desktop's layer, which alone makes a share when the person
  # confirms it (`PrismWeb.SystemLayer.Share`). A visit's window, a canvas
  # and a frame this view does not hold offer none and open nothing.
  def handle_event("share_tincture", %{"frame" => frame_id}, socket) when is_binary(frame_id) do
    with %{key: key, share: nil, reference: reference} <-
           Frames.find_frame(socket.assigns.frames, frame_id),
         false <- Frames.canvas_key?(key) do
      show_prompt(
        PrismWeb.SystemLayer.Share.prompt(
          %{tincture: Frames.ref_of(reference), name: reference.name},
          PrismWeb.SystemLayer.Share.threads(socket)
        )
      )
    end

    {:noreply, socket}
  end

  def handle_event("focus_tincture", %{"index" => idx_str}, socket) do
    case Integer.parse(to_string(idx_str)) do
      {idx, _} -> {:noreply, focus_tincture(socket, idx)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("next_preview", _params, socket) do
    {:noreply, cycle_preview(socket, +1)}
  end

  def handle_event("prev_preview", _params, socket) do
    {:noreply, cycle_preview(socket, -1)}
  end

  # A key typed into a prompt the shell opened, or over its large view,
  # is that one's: it moves no picker and closes no frame.
  def handle_event("keynav", %{"key" => key} = params, socket) do
    if prompting?(socket.assigns) or socket.assigns.large_view,
      do: {:noreply, socket},
      else: {:noreply, handle_keynav(socket, key, params["frame"])}
  end

  # A Close press names the window it was made on (`PrismWeb.CanvasLive`).
  def handle_event("close_active_tincture", %{"frame" => frame_id}, socket),
    do: {:noreply, close_named(socket, frame_id)}

  # Shell events

  # A press of one of the person's own tinctures in the door
  # (`PrismWeb.ShellLive.Door`): it opens where the thread shown arranges
  # it, as a canvas's own `open` does, and as the picker's launch where no
  # thread is arranged.
  def handle_event("door_open", %{"tincture" => tincture_id}, socket) do
    socket = assign(socket, :door_query, "")

    case Enum.find(socket.assigns.tinctures, &(&1.id == tincture_id)) do
      nil -> {:noreply, socket}
      card -> {:noreply, open_own(socket, card)}
    end
  end

  # The door is shown: its marks are read again, as the store holds them.
  def handle_event("door_shown", _params, socket), do: {:noreply, load_door(socket)}

  # The empty door's one press.
  def handle_event("door_ask_aqua", _params, socket),
    do: {:noreply, settings(socket, "aqua", nil)}

  def handle_event("door_search", %{"query" => query}, socket) when is_binary(query),
    do: {:noreply, assign(socket, :door_query, String.slice(query, 0, 100))}

  def handle_event("select_tincture", %{"tincture" => tincture_id}, socket) do
    if Enum.any?(socket.assigns.tinctures, &(&1.id == tincture_id)) do
      {:noreply, launch_tincture(socket, tincture_id)}
    else
      {:noreply, socket}
    end
  end

  # The athanor's tinctures read again into the shell's registry, off the
  # LiveView process, one at a time per athanor. A click while a rescan
  # runs rides the running one instead of stacking another.
  def handle_event("refresh_tinctures", _params, socket) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    lv = self()
    scan_key = Arca.Cache.Keys.tincture_scan_running(Sanctum.Context.actor(ctx))

    case Arca.Cache.get(scan_key) do
      {:ok, _} ->
        {:noreply, put_flash(socket, :info, "A refresh is already running")}

      :miss ->
        Arca.Cache.put(scan_key, true, :timer.seconds(60))
        logger_metadata = Prima.LoggerContext.capture()

        Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
          Prima.LoggerContext.restore(logger_metadata)

          try do
            Prism.TinctureRegistry.reload_athanor(ctx.instance, ctx.athanor_id)
          after
            Arca.Cache.delete_match(scan_key)
          end

          send(lv, {:deliver, tag, :tinctures_refreshed})
        end)

        {:noreply, put_flash(socket, :info, "Refreshing tinctures…")}
    end
  end

  def handle_event("open_report", %{"tincture" => tincture_id}, socket) do
    case Enum.find(socket.assigns.tinctures, &(&1.id == tincture_id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "Tincture not found; refresh and try again.")}

      tincture ->
        ref =
          Prima.EntryRef.build(
            "t",
            tincture.publisher,
            tincture.name,
            tincture.version
          )

        PrismWeb.ReportComponent.open("report", ref)
        {:noreply, socket}
    end
  end

  # The bridge asks for the frame's credential once, on the frame's first
  # load, and posts it over the port it hands the frame — a canvas frame's
  # beside its `canvas` block. The bearer leaves this process once: a second ask —
  # a reload, a navigation inside the frame, another script on the page —
  # is answered with nothing.
  def handle_event("frame_handshake", %{"frame" => frame_id}, socket) do
    desktop = desktop_block(socket, Frames.find_frame(socket.assigns.frames, frame_id))

    case Frames.handshake(socket.assigns.frames, frame_id, desktop) do
      {:ok, reply, frame, frames} ->
        socket = socket |> assign(:frames, frames) |> hold_prefs(frame, desktop)
        {:reply, reply, handshaken(socket, frame)}

      :error ->
        {:reply, %{error: "no_credential"}, socket}
    end
  end

  def handle_event("frame_handshake", _params, socket),
    do: {:reply, %{error: "no_credential"}, socket}

  # A card's link the shell admitted, which the canvas hook did not open
  # since the page's activation had passed: drawn as the shell's own link
  # over the canvas, the address this view admitted and nothing the page
  # names. It holds no address the browser opens by itself: its press is
  # checked again as the canvas's `open` was (`admit_link/3`), against the
  # card and the frame as they stand at the press, and only then is the
  # address handed to the canvas hook, within the press's activation; a
  # card changed since or a frame ended opens nothing and lets the link
  # go. Pressed or dismissed, it goes.
  def handle_event("canvas_link_draw", _params, socket),
    do: {:noreply, assign(socket, :link_drawn, socket.assigns.link_admitted)}

  def handle_event("canvas_link_open", _params, socket) do
    %{context: ctx, frames: frames, link_drawn: drawn} = socket.assigns
    socket = assign(socket, :link_drawn, nil)

    with %{frame: frame_id, url: url} <- drawn,
         {:ok, frame} <- Frames.attribute(frames, frame_id),
         :web <- admit_link(ctx, frame, drawn) do
      {:noreply, push_event(socket, "canvas_link", %{frame: frame_id, url: url})}
    else
      _refused -> {:noreply, assign(socket, :link_admitted, nil)}
    end
  end

  # The dock's count of what waits, pressed.
  def handle_event("count_answers", _params, socket),
    do: {:noreply, PrismWeb.ShellLive.Waiting.count(socket)}

  # The dock's line of a newer version of the person's canvas, pressed:
  # Preferences at Canvases, where its Update stands.
  def handle_event("canvas_newer", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      {:noreply,
       move_page(
         socket,
         PrismWeb.Nav.href("/settings/preferences#canvases", socket.assigns.athanor_route)
       )}
    end)
  end

  # That line put away by the person, for the version it tells.
  def handle_event("canvas_newer_close", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      {:noreply, PrismWeb.ShellLive.Waiting.put_away(socket)}
    end)
  end

  def handle_event("canvas_link_dismiss", _params, socket),
    do: {:noreply, assign(socket, link_drawn: nil, link_admitted: nil)}

  # A frame's own arrow (its `key`, which the canvas hook sends marked
  # `from: "frame"`) moves nothing while a Dashboard page covers the
  # desktop: the person is on the page, not on what runs under it. The
  # person's own chord is theirs, page or not.
  def handle_event(event, %{"from" => "frame"}, %{assigns: %{covered: true}} = socket)
      when event in ["frame_tile", "switch_canvas"],
      do: {:noreply, socket}

  # An arrangement gesture the canvas hook sends once the gesture settles
  # (`@gesture_events`): applied to the frames and the person's layout at
  # once, and written with the next write (`schedule_write/1`); one that
  # cannot be made changes nothing.
  def handle_event(event, params, socket) when event in @gesture_events and is_map(params) do
    socket = switched_from_launch(socket, event, params)

    case launch_minimised(socket, event, params) do
      {:ok, socket} -> {:noreply, socket}
      :not_a_launch -> {:noreply, made_gesture(socket, event, params)}
    end
  end

  # A shell verb the frame posted over its port. The bridge names the frame
  # whose port it came from, and the message must name the same one, which
  # this view holds live, or, for a canvas's `ready` or `failed`, holds
  # live or frozen (`reporting/3`). A canvas or validation frame's verb is
  # a canvas's; any other frame's is a tincture's, its request and its
  # credential asked only from a frame the person sees (`app_ask/3`). A
  # visit's frame frozen when its verb arrives, posted while it showed, is
  # answered as not run: no call of a visit's page waits forever.
  def handle_event("frame_verb", %{"frame" => frame_id, "message" => message}, socket)
      when is_binary(frame_id) do
    with {:ok, %{frame: ^frame_id} = decoded} <- Prima.TinctureWire.decode_shell_message(message),
         {:ok, %{key: key} = frame} <- reporting(socket.assigns.frames, frame_id, decoded) do
      cond do
        Frames.canvas_key?(key) ->
          {:noreply, canvas_verb(socket, frame, decoded)}

        decoded.verb in [:request, :credential] ->
          {:noreply, app_ask(socket, frame, decoded)}

        true ->
          {:noreply, shell_verb(socket, frame, decoded)}
      end
    else
      {:not_run, frame, decoded} ->
        {:noreply, socket |> drop_message() |> not_run(frame, decoded)}

      _ ->
        {:noreply, drop_message(socket)}
    end
  end

  def handle_event("frame_verb", _params, socket), do: {:noreply, drop_message(socket)}

  # A canvas frame loaded a second time: its port is closed and it is
  # spent. A validation frame's death is the validation's outcome `died`;
  # the visible canvas's falls it back (`gone`); the shipped canvas's, in
  # a fallback's place, is torn down and spent (`spend/2`); any other
  # hidden canvas's is torn down, its credential revoked and its frame
  # forgotten, so showing that canvas again opens it anew.
  def handle_event("frame_gone", %{"frame" => frame_id}, socket) when is_binary(frame_id) do
    %{context: ctx, frames: frames} = socket.assigns

    case Enum.find(Frames.list(frames), &(&1.id == frame_id and Frames.canvas_key?(&1.key))) do
      %{key: {:validation, subject}} ->
        {:noreply, validation_ended(socket, subject, :gone)}

      %{key: {:canvas, subject} = key} ->
        cond do
          Map.has_key?(socket.assigns.fallbacks, subject) ->
            {:noreply,
             socket |> spend(subject) |> frames(&Frames.discard(ctx, &1, key)) |> sync_notice()}

          subject == Frames.visible_canvas(frames) ->
            {:noreply, enter_fallback(socket, :gone)}

          true ->
            {:noreply, frames(socket, &Frames.discard(ctx, &1, key))}
        end

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("frame_gone", _params, socket), do: {:noreply, socket}

  # A thread's address names its thread, which the shell's hook hands
  # here: it is shown as the lookup admits it. The hook mounts after this
  # view's connected mount, which reads the layout and the list of threads
  # first. The person moves to another thread by the chord or the edge
  # strip, which name a direction, nothing past either end, and the page's
  # address follows the thread then shown (`follow_address/1`). A thread
  # the lookup refuses (no thread, deleted, another athanor's, a shared
  # thread the person holds no seat in) moves nothing: the person is told
  # so, and the address follows the thread still shown; a shared thread
  # closed is refused in Chat's words. The address the page opened at
  # (`first`) names the screen's first thread, no move from the daily
  # thread its mount placed, so it leaves no `previous`.
  #
  # The thread the page's history entry held (`held`), handed back as the
  # shell begins under a page, is taken only while a page covers the
  # canvas: an address of the canvas's own names its thread itself. A
  # thread refused while a page covers the canvas changes nothing and says
  # nothing: the page stays over the canvas shown.
  #
  # Each address the hook hands names the number of this view's last move
  # of the page it had taken when the page reached it (`seen`, the
  # `navigate` push's `move`, of `moves`). One
  # reached before the latest of them is stale and changes nothing: the
  # page is on its way to the address of that move, which this view shows,
  # so a person's Back or Forward crossing a move of the shell's within
  # one round trip gives way to it, and the address and the screen end on
  # the same thread. A hand-over naming no `seen` is no address's.
  def handle_event(
        "switch_canvas",
        %{"canvas" => _named, "seen" => seen},
        %{assigns: %{moves: moves}} = socket
      )
      when is_integer(seen) and seen < moves,
      do: {:noreply, socket}

  def handle_event(
        "switch_canvas",
        %{"held" => true, "seen" => _},
        %{assigns: %{covered: false}} = socket
      ),
      do: {:noreply, socket}

  def handle_event("switch_canvas", %{"canvas" => _named, "seen" => seen} = params, socket)
      when is_integer(seen) do
    case switch_target(socket, params) do
      {%{assigns: %{covered: true}} = socket, refused} when not is_binary(refused) ->
        {:noreply, socket}

      {%{assigns: %{arrangement: [_ | _]}} = socket, nil} ->
        {:noreply,
         socket |> put_flash(:error, "This workspace thread is not here.") |> follow_address()}

      {socket, {:refused, sentence}} ->
        {:noreply, socket |> put_flash(:error, sentence) |> follow_address()}

      target ->
        {:noreply, target |> switch_canvas() |> first_shown(params)}
    end
  end

  def handle_event("switch_canvas", %{"direction" => _} = params, socket),
    do: {:noreply, switch_followed(socket, params)}

  def handle_event("switch_canvas", _params, socket), do: {:noreply, socket}

  # The person's threads, by the key `threads` from a canvas address
  # (`?shell=threads&ref=<id>`, the palette's), as the `settings` of
  # `threads` opens them. The hook sends the address's ask again at each
  # mount, so one with a `ref` is answered with the pick's own address in
  # its place, as a switch the address did not ask for is: a reload
  # replays no pick the person has left.
  def handle_event("shell_key", %{"key" => "threads", "ref" => ref}, socket)
      when is_binary(ref),
      do: {:noreply, socket |> settings("threads", ref) |> follow_address()}

  def handle_event("shell_key", %{"key" => "threads"}, socket),
    do: {:noreply, settings(socket, "threads", nil)}

  def handle_event("close_large_view", _params, socket),
    do: {:noreply, assign(socket, :large_view, nil)}

  defp made_gesture(socket, event, params) do
    case gestured(socket, event, params) do
      {:ok, socket} -> socket
      {:error, _refused} -> socket
    end
  end

  # A launch from the picker stands in no layout, so its minimise is no
  # gesture: it leaves the screen with its frame kept, and the canvas, or
  # the picker, shows (`Prism.Frames.minimise_launch/3`).
  defp launch_minimised(socket, "frame_minimise", %{"frame" => frame_id})
       when is_binary(frame_id) do
    case Enum.find(Frames.list(socket.assigns.frames), &(&1.id == frame_id)) do
      %{key: {:full, _} = key} ->
        {:ok, frames(socket, &Frames.minimise_launch(socket.assigns.context, &1, key))}

      _app_or_none ->
        :not_a_launch
    end
  end

  defp launch_minimised(_socket, _event, _params), do: :not_a_launch

  # A press on the dock's item of an app over the canvas switches to it:
  # once the app is found to be one the thread shown can raise or restore,
  # a launch shown above the canvas is minimised, its frame kept, so the
  # app is what shows. A press on what is gone moves nothing.
  defp switched_from_launch(socket, event, params)
       when event in ["frame_raise", "app_restore"] do
    with %{key: {:full, _} = key} <- Frames.active(socket.assigns.frames),
         subject when is_binary(subject) <- Frames.visible_canvas(socket.assigns.frames),
         %{} <- arranged(socket.assigns, subject),
         {:ok, _subject, _gesture} <- read_gesture(socket, event, params) do
      frames(socket, &Frames.minimise_launch(socket.assigns.context, &1, key))
    else
      _not_switched -> socket
    end
  end

  defp switched_from_launch(socket, _event, _params), do: socket

  # ============================================================================
  # Tracking + loading
  # ============================================================================

  defp handle_keynav(socket, "ArrowLeft"),
    do: focus_tincture(socket, socket.assigns.focused_index - 1)

  defp handle_keynav(socket, "ArrowRight"),
    do: focus_tincture(socket, socket.assigns.focused_index + 1)

  defp handle_keynav(socket, "ArrowUp"), do: cycle_preview(socket, -1)
  defp handle_keynav(socket, "ArrowDown"), do: cycle_preview(socket, +1)

  defp handle_keynav(socket, "Enter") do
    if not picker?(socket.assigns) do
      socket
    else
      case Enum.at(socket.assigns.tinctures, socket.assigns.focused_index) do
        nil -> socket
        tincture -> launch_tincture(socket, tincture.id)
      end
    end
  end

  defp handle_keynav(socket, _key), do: socket

  # Escape is a Close press: it names the window the page showed as it was
  # typed (`#shell-page`'s `data-frame`).
  defp handle_keynav(socket, "Escape", frame_id), do: close_named(socket, frame_id)
  defp handle_keynav(socket, key, _frame_id), do: handle_keynav(socket, key)

  # A press naming a window closes that window while it is the one shown
  # and nothing else, so a press on its way when a revocation took that
  # window away closes none.
  defp close_named(socket, frame_id) do
    case Frames.active(socket.assigns.frames) do
      %{id: ^frame_id} when is_binary(frame_id) -> close_active_tincture(socket)
      _gone -> socket
    end
  end

  defp focus_tincture(socket, idx) do
    case length(socket.assigns.tinctures) do
      0 ->
        assign(socket, focused_index: 0, current_preview_index: 0)

      len ->
        clamped = max(0, min(idx, len - 1))
        assign(socket, focused_index: clamped, current_preview_index: 0)
    end
  end

  defp cycle_preview(socket, step) do
    case Enum.at(socket.assigns.tinctures, socket.assigns.focused_index) do
      nil ->
        socket

      tincture ->
        len = length(tincture.preview_urls)

        if len < 2 do
          socket
        else
          new_idx = Integer.mod(socket.assigns.current_preview_index + step, len)
          assign(socket, :current_preview_index, new_idx)
        end
    end
  end

  defp launch_tincture(socket, tincture_id) do
    case Enum.find(socket.assigns.tinctures, &(&1.id == tincture_id)) do
      nil ->
        socket

      card ->
        socket
        |> frames(&Frames.launch(socket.assigns.context, &1, card))
        |> opened_once({:full, card.id}, card.id)
    end
  end

  # The person's own tincture `card` opened in the arrangement of the
  # thread shown, placed as `open_gesture/3` says; where that thread is
  # not arranged now (no canvas runs, a shared thread's page, a full
  # launch over it) it opens as the picker's launch.
  defp open_own(socket, card) do
    subject = Frames.visible_canvas(socket.assigns.frames)

    with :ok <- arranging(socket),
         false <- shared?(subject) or socket.assigns.showing == :none,
         {:ok, arranged} <- gesture(socket, subject, open_gesture(socket, subject, card)) do
      opened_once(arranged, {:app, subject, card.id}, card.id)
    else
      _not_arranged -> launch_tincture(socket, card.id)
    end
  end

  # The tinctures the door marks New, the person's: one key of
  # `users.prefs` for each, `door_new:<athanor>:<reference>`, so a mark is
  # set or taken away alone, against what the store holds at that moment
  # (`Sanctum.Tenancy.Users.put_prefs/3` merges under the row's lock), and
  # never from the set a screen holds. That set is only what this view
  # last read: at its mount, after each write of its own, and each time
  # the door is shown (`door_shown`), so a mark another screen took away
  # is gone here by the door's next drawing.
  defp load_door(%{assigns: %{context: ctx}} = socket) do
    with prefix when is_binary(prefix) <- door_prefix(ctx),
         {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id) do
      marked =
        for {key, true} <- Sanctum.Tenancy.Users.prefs(user),
            String.starts_with?(key, prefix),
            into: MapSet.new(),
            do: String.replace_prefix(key, prefix, "")

      assign(socket, :door_new, marked)
    else
      _unread -> socket
    end
  end

  defp door_prefix(%{athanor_id: id}) when is_binary(id), do: "door_new:" <> id <> ":"
  defp door_prefix(_ctx), do: nil

  # Each tincture of `marks` marked New (`true`) or no longer (`nil`), one
  # key each, and the marks read again. A mark to take away is written
  # only where the store holds it. A write that fails changes nothing.
  defp mark_door(socket, marks) when map_size(marks) == 0, do: socket

  defp mark_door(%{assigns: %{context: ctx}} = socket, marks) do
    with prefix when is_binary(prefix) <- door_prefix(ctx),
         {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id) do
      stored = Sanctum.Tenancy.Users.prefs(user)

      patch =
        for {ref, mark} <- marks,
            key = prefix <> ref,
            mark == true or Map.has_key?(stored, key),
            into: %{},
            do: {key, mark}

      if patch != %{}, do: Sanctum.Tenancy.Users.put_prefs(ctx.instance, user, patch)
      load_door(socket)
    else
      _unread -> socket
    end
  end

  # The tincture is new no more once it has opened: the frame under `key`
  # stands and was not refused.
  defp opened_once(socket, key, id) do
    case Frames.get(socket.assigns.frames, key) do
      %{state: state} when state != :refused -> socket |> mark_door(%{id => nil}) |> canvas_side()
      _not_opened -> socket
    end
  end

  # A tincture opened: the panel, which in the hand shows a thread's
  # messages or its canvas, turns to the canvas it stands on.
  defp canvas_side(socket) do
    if pid = socket.assigns.aqua_panel, do: send(pid, :canvas)
    socket
  end

  # The listing was read again, by whichever reader: what it holds now and
  # did not hold `before` is new, and a mark of what it no longer holds is
  # forgotten.
  defp arrived(socket, before) do
    listed = MapSet.new(socket.assigns.tinctures, & &1.id)
    new = for ref <- MapSet.difference(listed, before), into: %{}, do: {ref, true}

    left =
      for ref <- MapSet.difference(socket.assigns.door_new, listed), into: %{}, do: {ref, nil}

    mark_door(socket, Map.merge(left, new))
  end

  # The window shown, which a press of Escape names.
  defp shown_frame_id(frames) do
    case Frames.active(frames) do
      %{id: id} -> id
      nil -> nil
    end
  end

  # A launch is closed; an app full over its canvas is closed as the
  # person's gesture, which leaves the layout too.
  defp close_active_tincture(socket) do
    case Frames.active(socket.assigns.frames) do
      nil ->
        socket

      %{key: {:app, subject, ref}} ->
        case gesture(socket, subject, {:close, ref}) do
          {:ok, socket} -> socket
          {:error, _refused} -> socket
        end

      %{key: key} ->
        frames(socket, &Frames.discard(socket.assigns.context, &1, key))
    end
  end

  # Every change to the frames goes through here, so each frame whose
  # state moved between live and frozen is signalled after the credential
  # transition that moved it, a canvas's ready deadline runs only while it
  # is shown (`ready_deadlines/2`), and a canvas that failed while hidden
  # falls back the moment it is shown.
  defp frames(socket, fun), do: put_frames(socket, fun.(socket.assigns.frames))

  defp put_frames(socket, later) do
    before = socket.assigns.frames
    # A rotated bearer reaches its frame ahead of the signal that makes the
    # frame live, and is never kept in the assigns.
    {replacements, later} = Frames.take_replacements(later)
    # The visits ended because their credential was found revoked
    # (`Prism.Frames.end_visit/3`), however the shell found them, are told
    # once, by name (`visits_ended/3`).
    {ended, later} = Frames.take_ended(later)
    socket = if ended == [], do: socket, else: visits_ended(socket, before, ended)

    socket =
      replacements
      |> Enum.reduce(socket, &push_event(&2, "frame_bearer", &1))
      |> assign(:frames, later)
      |> arm_renewals(before, later)
      |> ready_deadlines(later)

    socket =
      Enum.reduce(
        Frames.signals(before, later),
        socket,
        &push_event(&2, "frame_state", &1)
      )

    socket = drop_orphan_requests(socket)

    # A canvas that failed while hidden is shown: it falls back, as its
    # failure would have had it been shown then.
    died = socket.assigns.canvas_died

    socket =
      if Enum.any?(Frames.list(later), &(&1.visible and MapSet.member?(died, &1.id))),
        do: enter_fallback(socket, :not_ready),
        else: socket

    wear_chrome(socket)
  end

  # The chrome the screen wears: the visible desktop's tokens, applied as
  # Prism's own variables by the canvas hook, while that desktop's frame is
  # shown live and it has not fallen back; Prism's default otherwise, a
  # full app over it among them. Pushed only when it changes.
  defp wear_chrome(socket) do
    chrome = worn_chrome(socket)

    if chrome == socket.assigns.chrome,
      do: socket,
      else: socket |> assign(:chrome, chrome) |> push_event("chrome", %{chrome: chrome})
  end

  defp worn_chrome(%{assigns: %{frames: frames, fallbacks: fallbacks}} = socket) do
    with subject when is_binary(subject) <- Frames.visible_canvas(frames),
         false <- Map.has_key?(fallbacks, subject),
         %{state: :live, visible: true, asset: asset, chrome: %{} = tokens, reference: version}
         when is_binary(asset) <-
           Frames.get(frames, {:canvas, subject}) do
      Prism.Appearance.chrome(
        tokens,
        &Frames.asset_path(asset, version, String.split(&1, "/")),
        socket.assigns.appearance["mode"]
      )
    else
      _default -> nil
    end
  end

  # Every listed card: the tinctures the picker lists and the canvases.
  defp cards(socket), do: socket.assigns.tinctures ++ socket.assigns.canvases

  # ============================================================================
  # Shell verbs
  # ============================================================================

  # A failure and a canvas's other verbs are a canvas's alone
  # (`Prima.TinctureWire.canvas_verbs/0`); a send of acts on cards from
  # any other frame is told it did not run.
  defp shell_verb(socket, frame, %{verb: verb} = decoded) do
    cond do
      verb == :card -> socket |> drop_message() |> not_run(frame, decoded)
      verb in Prima.TinctureWire.canvas_verbs() -> drop_message(socket)
      true -> tincture_verb(socket, frame, decoded)
    end
  end

  # An app that closes itself is closed as the person's close is, on the
  # layout too, so the next arrangement does not open it again; a launch
  # from the picker is only discarded.
  defp tincture_verb(socket, %{key: {:app, subject, ref}}, %{verb: :close}) do
    case gesture(socket, subject, {:close, ref}) do
      {:ok, socket} -> socket
      {:error, _not_placed} -> drop_message(socket)
    end
  end

  defp tincture_verb(socket, %{key: key}, %{verb: :close}),
    do: frames(socket, &Frames.discard(socket.assigns.context, &1, key))

  defp tincture_verb(socket, _frame, %{verb: :ready}), do: socket

  # A secret is typed into the shell's own prompt, never into a frame, and
  # only for a frame the person can see whose version declares the vault
  # write the prompt makes (`app_ask/3`).
  # The prompt names the frame that asked. One prompt per frame at a time.
  defp tincture_verb(socket, %{id: id, visible: true} = frame, %{
         verb: :credential,
         args: %{"name" => name}
       }) do
    if Frames.declares?(frame, "vault.create") and
         not Enum.any?(socket.assigns.credential_prompts, &match?({_, ^id}, &1)) do
      {prompt_id, socket} = next_prompt_id(socket, "credential")

      show_prompt(%{
        id: prompt_id,
        kind: :credential_entry,
        action: :credential_entry,
        subject: %{name: name, asker: asker(socket, frame)}
      })

      update(socket, :credential_prompts, &Map.put(&1, prompt_id, id))
    else
      drop_message(socket)
    end
  end

  defp tincture_verb(socket, _frame, %{verb: :credential}), do: drop_message(socket)

  defp tincture_verb(socket, %{tincture_id: tincture_id}, %{
         verb: :title,
         args: %{"title" => title}
       }) do
    tinctures =
      Enum.map(socket.assigns.tinctures, fn
        %{id: ^tincture_id} = card -> %{card | title: title}
        card -> card
      end)

    assign(socket, :tinctures, tinctures)
  end

  # `open` names a tincture this shell lists, versionless or at the
  # version it lists; anything else opens nothing. Either way the frame is
  # answered under the open's call.
  defp tincture_verb(socket, frame, %{verb: :open, args: %{"ref" => ref} = args}) do
    subject = Map.get(args, "subject")

    with %{id: id} = card <- listed(socket, ref),
         :ok <- accepts(card, subject) do
      socket = launch_tincture(socket, id)
      socket = if subject, do: give_subject(socket, {:full, id}, subject), else: socket
      opened(socket, frame, args["call"], "opened")
    else
      refused -> socket |> drop_message() |> open_refused(frame, args["call"], refused, false)
    end
  end

  # The listed tincture `ref` names, versionless or at the version listed.
  defp listed(socket, ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %Prima.EntryRef{kind: "t"} = parsed} ->
        Enum.find(socket.assigns.tinctures, &lists?(&1, parsed))

      _ ->
        nil
    end
  end

  defp lists?(card, parsed) do
    card.publisher == parsed.namespace and card.name == parsed.name and
      parsed.version in [nil, card.version]
  end

  defp drop_message(socket) do
    Logger.debug("[ShellLive] frame message dropped")
    assign(socket, :frames, Frames.drop_message(socket.assigns.frames))
  end

  # ============================================================================
  # Canvas verbs
  # ============================================================================

  # The frame a verb is attributed to: the live frame `frame_id` names; or,
  # for a canvas's `ready` or `failed`, which report how its page loaded
  # and runs rather than act, a canvas frame held frozen too, since a
  # hidden canvas's page still loads and can fail; and for its `card`,
  # which a frozen canvas is told did not run. A visit's frame held frozen
  # is `{:not_run, frame, decoded}`: whatever it posted is answered as not
  # run.
  defp reporting(frames, frame_id, %{verb: verb} = decoded) do
    case Frames.attribute(frames, frame_id) do
      {:ok, frame} ->
        {:ok, frame}

      :error ->
        case Enum.find(Frames.list(frames), &(&1.id == frame_id)) do
          %{key: {:canvas, _}, state: :frozen} = frame when verb in [:ready, :failed, :card] ->
            {:ok, frame}

          %{share: share, state: :frozen} = frame when is_binary(share) ->
            {:not_run, frame, decoded}

          _another ->
            :error
        end
    end
  end

  # From a validation frame, only its `ready` and its failure act.
  defp canvas_verb(socket, %{key: {:validation, subject}}, %{verb: :ready}),
    do: validation_ended(socket, subject, :ready)

  defp canvas_verb(socket, %{key: {:validation, subject}}, %{verb: :failed}),
    do: validation_ended(socket, subject, :failed)

  defp canvas_verb(socket, %{key: {:validation, _}} = frame, %{verb: :card} = decoded),
    do: socket |> drop_message() |> not_run(frame, decoded)

  defp canvas_verb(socket, %{key: {:validation, _}}, _verb), do: drop_message(socket)

  # From the canvas the glass shows, live, `ready`, a failure at either
  # stage, `open`, `card`, `prefs`, `settings` and `show` act; a
  # canvas runs no operation and asks the person for none, so its
  # `request`, or any other verb, is dropped unanswered. A hidden canvas,
  # frozen or not the one shown, acts on nothing, its open, write, send or
  # request told `cancelled`, but its `ready` makes it ready and its failure
  # marks it died, which falls it back once it is shown (`put_frames/2`).
  # Under a Dashboard page (`covered`) the canvas is not shown to the
  # person either: what would move their screen, its `open`, `settings`
  # and `show`, is dropped as a hidden canvas's is, while its
  # sends of acts and writes of its preferences, which move nothing, run.
  defp canvas_verb(socket, %{key: {:canvas, subject}} = frame, %{verb: :denied}),
    do: canvas_denied(socket, frame, subject)

  defp canvas_verb(socket, %{key: {:canvas, subject}, state: state} = frame, decoded) do
    shown =
      state == :live and subject == Frames.visible_canvas(socket.assigns.frames) and
        not (socket.assigns.covered and decoded.verb in @moves_the_screen)

    case decoded do
      _any when shown -> live_canvas_verb(socket, frame, decoded)
      %{verb: :ready} -> update(socket, :canvas_ready, &MapSet.put(&1, frame.id))
      %{verb: :failed} -> if ready?(socket, frame), do: socket, else: died(socket, frame)
      _acts -> socket |> drop_message() |> not_run(frame, decoded)
    end
  end

  # A canvas whose renewal answered that its credential ran out is opened
  # again, as a frame whose credential ran out is (`Arca.FrameCredentials`):
  # the shown canvas by its own open path and under the one bound a denied
  # canvas is opened again by (`opened_again/3`), so a credential that
  # lives shorter than a renewal's wait cannot reload the canvas at every
  # renewal; a hidden one is let go, so it opens anew once shown. A
  # tincture in a window keeps its frame: reloading it would lose what the
  # person had in it.
  defp expired_canvas(socket, frame_id) do
    frames = socket.assigns.frames

    case Enum.find(Frames.list(frames), &(&1.id == frame_id)) do
      %{key: {:canvas, subject}} = frame ->
        if subject == Frames.visible_canvas(frames),
          do: socket |> opened_again(frame, subject) |> elem(1),
          else: open_again(socket, subject)

      _not_a_canvas ->
        socket
    end
  end

  # A canvas told the shell a stream of it was denied. The message names
  # only the moment: what is opened again is read from what the shell
  # holds, and only the canvas of the person's own thread whose frame it
  # holds live and shows, never a shared thread's page or a fallback's,
  # and at most once a minute for one thread's canvas; past that the
  # canvas stays as its page draws it. The denial itself is recorded where
  # the CYFR refused the stream (`Emissary.Web.FrameSocket`, the gate).
  # A person who is out never comes back by it: this event runs only once
  # `CyfrWeb.ContextGuard` holds the page's session standing, and the
  # frame the open mints is refused without standing
  # (`Sanctum.TinctureAuth`).
  defp canvas_denied(socket, frame, subject) do
    case opened_again(socket, frame, subject) do
      {true, socket} -> socket
      {false, socket} -> drop_message(socket)
    end
  end

  # The one bound on the shell opening a canvas again by itself, for a
  # stream denied and for a credential run out alike: the canvas of the
  # person's own thread whose frame the shell holds live and shows, never
  # a shared thread's page or a fallback's, and at most once a minute for
  # one thread's canvas. Answers whether it opened it.
  defp opened_again(socket, %{id: id}, subject) do
    %{frames: frames, reopened: reopened, fallbacks: fallbacks} = socket.assigns
    now = System.monotonic_time(:millisecond)

    held =
      match?(%{id: ^id, state: :live, share: nil}, Frames.get(frames, {:canvas, subject})) and
        subject == Frames.visible_canvas(frames) and not shared?(subject) and
        not Map.has_key?(fallbacks, subject)

    recent = match?(%{^subject => at} when now - at < @reopen_interval_ms, reopened)

    if held and not recent,
      do: {true, socket |> update(:reopened, &Map.put(&1, subject, now)) |> open_again(subject)},
      else: {false, socket}
  end

  # Thread `subject`'s canvas frame let go with its credential; shown, the
  # canvas is decided again as it stands and opens anew.
  defp open_again(socket, subject) do
    socket = frames(socket, &Frames.discard(socket.assigns.context, &1, {:canvas, subject}))

    if subject == Frames.visible_canvas(socket.assigns.frames),
      do: show_canvas(socket),
      else: socket
  end

  defp live_canvas_verb(socket, %{id: id}, %{verb: :ready}),
    do: update(socket, :canvas_ready, &MapSet.put(&1, id))

  # A page error after the canvas reported ready is not a crash: only a
  # canvas that fails before its `ready` falls back.
  defp live_canvas_verb(socket, frame, %{verb: :failed}) do
    if ready?(socket, frame), do: socket, else: enter_fallback(socket, :not_ready)
  end

  defp live_canvas_verb(socket, %{key: {:canvas, subject}} = frame, %{
         verb: :open,
         args: %{"ref" => ref} = args
       }) do
    if shared?(subject),
      do: socket |> drop_message() |> opened(frame, args["call"], "refused", "not_found"),
      else: open_from_canvas(socket, frame, subject, ref, args)
  end

  defp live_canvas_verb(socket, frame, %{verb: :open, args: %{"card" => _card} = args}),
    do: open_link(socket, frame, args)

  defp live_canvas_verb(socket, frame, %{verb: :card, args: args}),
    do: send_acts(socket, frame, args)

  defp live_canvas_verb(socket, frame, %{verb: :prefs, args: %{"document" => document} = args}),
    do: write_prefs(socket, frame, document, args["call"])

  # A shared thread's page puts nothing before the viewer's own Aqua or
  # their settings: its `settings` is dropped, whatever it names, as its
  # prefs and open are refused.
  defp live_canvas_verb(socket, %{key: {:canvas, subject}}, %{
         verb: :settings,
         args: %{"page" => page} = args
       }) do
    if shared?(subject),
      do: drop_message(socket),
      else: settings(socket, page, Map.get(args, "ref"))
  end

  defp live_canvas_verb(socket, frame, %{verb: :show, args: %{"file" => file_id}}),
    do: show_file(socket, frame, file_id)

  defp live_canvas_verb(socket, _frame, _another_verb), do: drop_message(socket)

  # An open, a write of the preferences, a request, a send of acts on
  # cards or a credential prompt the shell did not act on is answered so,
  # never left waiting: it did not run, the prompt closing with nothing
  # saved, as one never drawn does (`credential_closed/4`).
  defp not_run(socket, frame, %{verb: :open, args: %{"call" => call}}),
    do: opened(socket, frame, call, "cancelled")

  defp not_run(socket, frame, %{verb: :prefs, args: %{"call" => call}}),
    do: answer_prefs(socket, frame, call, "cancelled")

  defp not_run(socket, frame, %{verb: :request, args: %{"call" => call}}),
    do: decided(socket, frame, call, "cancelled")

  defp not_run(socket, frame, %{verb: :card, args: %{"call" => call}}),
    do: answer(socket, frame, "card", Prima.TinctureWire.card_answer(call, "cancelled"))

  defp not_run(socket, %{id: frame_id}, %{verb: :credential}),
    do: push_event(socket, "frame_credential", %{frame: frame_id, saved: false})

  defp not_run(socket, _frame, _decoded), do: socket

  # The answer a canvas is told over its port, through the canvas hook and
  # its bridge, once and never held for a later handshake.
  defp answer(socket, %{id: frame_id}, verb, args),
    do: push_event(socket, "canvas_answer", %{frame: frame_id, verb: verb, args: args})

  defp opened(socket, frame, call, outcome, reason \\ nil),
    do: answer(socket, frame, "opened", Prima.TinctureWire.opened(call, outcome, reason))

  # An open the shell does not act on: a tincture it does not list, a
  # subject the app does not take, or the person rearranging the desktop.
  # A refusal about a reference tells the frame nothing it could not list
  # itself: only a canvas whose `installed` names the tincture (`lists`)
  # hears that its subject is not taken; every other frame hears
  # `not_found`, as for a tincture the shell does not list.
  defp open_refused(socket, frame, call, :refused, true = _lists),
    do: opened(socket, frame, call, "refused", "invalid_argument")

  defp open_refused(socket, frame, call, refused, _lists) when refused in [nil, :refused],
    do: opened(socket, frame, call, "refused", "not_found")

  defp open_refused(socket, frame, call, _not_now, _lists),
    do: opened(socket, frame, call, "cancelled")

  # Whether the `installed` the shell told thread `subject`'s canvas names the
  # tincture `ref` lists.
  defp told_lists?(socket, subject, ref) do
    case listed(socket, ref) do
      %{} = card ->
        told = Map.get(socket.assigns.told, subject, [])
        Enum.any?(told, &(&1.ref == Frames.ref_of(card)))

      nil ->
        false
    end
  end

  # ---- a canvas's acts on cards -------------------------------------------------

  # A send of acts on cards from the canvas shown live, with no input of
  # the person's. The Compendium holds the list to the frame's thread,
  # then to its credential still standing on the release it was minted
  # for, compared as a frame's admission compares it, so a canvas kept
  # live across a changed release acts on nothing under the old one, then to the acts the served version declares, the cards and choices the
  # thread's stream publishes now and each act's fields, the same for
  # every canvas. Then it runs as `card.act` through the gate as the
  # person, under the context that carries the frame's thread and the
  # reference of its tincture, which makes it that canvas's send; its
  # outcome is told to the canvas as it came, with the index of the entry
  # refused. Nothing is tried again.
  defp send_acts(socket, frame, %{"acts" => acts, "call" => call}) do
    outcome =
      with {:ok, binding} <- binding(socket.assigns.context, frame),
           ctx = bound(socket.assigns.context, binding, frame),
           {:ok, acts} <- Compendium.desktop_card(ctx, frame.desktop, acts, binding),
           {:ok, _sent} <- call_tool(ctx, "card.act", %{"acts" => acts}) do
        Prima.TinctureWire.card_answer(call, "accepted")
      else
        {:error, {:entry, at, reason}} when is_integer(at) and at >= 0 ->
          card_refused(call, reason, at)

        {:error, reason} ->
          card_refused(call, reason, 0)
      end

    answer(socket, frame, "card", outcome)
  end

  # A send refused, by its class: a change on an older revision than the
  # card's names the revision that stands now, so the page reads again
  # and edits over it.
  defp card_refused(call, reason, at) do
    case Prima.Refusal.classify(reason) do
      %Prima.Refusal{class: :stale, reason: {:stale, revision}} ->
        Prima.TinctureWire.card_answer(call, "refused", "stale", at, revision)

      %Prima.Refusal{class: class} ->
        Prima.TinctureWire.card_answer(call, "refused", Atom.to_string(class), at)
    end
  end

  # ---- a card's link ------------------------------------------------------------

  # A canvas's `open` of a link it draws from a card's text. The shell
  # opens only an address standing in a stored card the frame's thread
  # publishes now, at the revision the canvas read, found there by the
  # shell's own grammar: an address of the web, or a visit of a share
  # whose audience is that thread and holds the person (`visit_link/3`);
  # never one the page composed or any other address of this CYFR.
  # Admitted, a web address goes to the canvas hook, which opens it within
  # the page's activation or asks for it drawn (`canvas_link_draw`), and a
  # visit moves the page to its address; the frame hears `opened` either
  # way and `not_found` for every refusal, whatever failed.
  defp open_link(socket, frame, %{
         "card" => card,
         "revision" => revision,
         "url" => url,
         "call" => call
       }) do
    link = %{frame: frame.id, card: card, revision: revision, url: url}

    case admit_link(socket.assigns.context, frame, link) do
      :web ->
        socket
        |> assign(:link_admitted, link)
        |> assign(:link_drawn, nil)
        |> push_event("canvas_link", %{frame: frame.id, url: url})
        |> opened(frame, call, "opened")

      {:visit, share_id} ->
        socket
        |> move_page(visit_path(share_id))
        |> opened(frame, call, "opened")

      {:visit_refused, share_id} ->
        socket
        |> drop_message()
        |> put_flash(:error, refused_sentence(socket.assigns.context, share_id))
        |> opened(frame, call, "refused", "forbidden")

      :refused ->
        socket |> drop_message() |> opened(frame, call, "refused", "not_found")
    end
  end

  # A visit address refused, whichever check refuses it first, is
  # `:visit_refused`, so the person is told alike (`refused_sentence/2`) and
  # the canvas hears one class, which says nothing of the card or the share.
  defp admit_link(ctx, frame, %{card: card, revision: revision, url: url}) do
    kind = Prima.Links.kind(url, Sanctum.addresses(ctx.instance))

    with {:ok, framed} <- framed(ctx, frame),
         {:ok, item} <- Compendium.desktop_link(framed, card, revision),
         true <- url in Prima.Links.of(card_text(item)) do
      case kind do
        :web -> :web
        {:visit, share_id} -> visit_link(ctx, framed.frame_thread, share_id)
        :none -> :refused
      end
    else
      _refused ->
        case kind do
          {:visit, share_id} -> {:visit_refused, share_id}
          _no_visit -> :refused
        end
    end
  end

  # A card's visit link, read with the person's seat in the share's
  # audience in one statement: admitted only for a share to the card's own
  # thread, `thread`, that the person sits in now, never from the address
  # alone, so a share to everyone or to another thread, the person's own
  # among them, is no card's to open. The share's owner moves to its
  # address too, which opens their own window (`open_visit/2`); a visit
  # is admitted again there.
  defp visit_link(ctx, thread, share_id) when is_binary(thread) do
    case Sanctum.Shares.visit_in(ctx, share_id, thread) do
      admitted when admitted in [:visit, :own] -> {:visit, share_id}
      {:error, _refused} -> {:visit_refused, share_id}
    end
  end

  defp visit_link(_ctx, _unbound, share_id), do: {:visit_refused, share_id}

  # The visit `share_id` as the person may visit it now: its frame opened
  # as the active full launch; the owner's own window of the tincture, as
  # their list opens it, with no frame naming the share and no use of it;
  # or nothing, in one sentence whatever refused it, the read, the
  # frame's opening after it or a held frame's resume, which forgets it.
  defp open_visit(socket, share_id) do
    ctx = socket.assigns.context

    with {:ok, visit} <- Sanctum.TinctureAccess.get_shared(ctx, share_id, :active) do
      later = Frames.visit(ctx, socket.assigns.frames, share_id, visit)
      socket = put_frames(socket, later)

      if Frames.get(later, {:full, share_id}),
        do: socket,
        else: visit_refused(socket, share_id)
    else
      {:own, %{publisher: publisher, name: name}} -> focus_named(socket, publisher, name)
      _refused -> visit_refused(socket, share_id)
    end
  end

  # After a press of an item, the window it names, if that is now shown:
  # the page over the desktop left and the window focused.
  defp dock_shown(socket, event, params) do
    case pressed(socket.assigns.frames, event, params) do
      %{id: id} -> socket |> page_left() |> push_event("frame_focus", %{frame: id})
      nil -> socket
    end
  end

  # The frame a press of an item names, while it is shown; nil otherwise.
  defp pressed(frames, "frame_raise", %{"frame" => id}) when is_binary(id),
    do: shown(Frames.find_frame(frames, id))

  defp pressed(frames, "app_restore", %{"ref" => ref}) when is_binary(ref),
    do: shown(Frames.get(frames, {:app, Frames.visible_canvas(frames), ref}))

  defp pressed(frames, event, params) when event in ["select_tincture", "open_visit"] do
    id = params["tincture"] || params["share"]

    case Frames.active(frames) do
      %{key: {:full, ^id}} = launch when is_binary(id) -> launch
      _other -> nil
    end
  end

  defp pressed(frames, "door_open", %{"tincture" => id}) when is_binary(id) do
    shown(Frames.get(frames, {:app, Frames.visible_canvas(frames), id})) ||
      pressed(frames, "select_tincture", %{"tincture" => id})
  end

  defp pressed(_frames, _event, _params), do: nil

  defp shown(%{visible: true, minimised: false} = frame), do: frame
  defp shown(_frame), do: nil

  defp page_left(%{assigns: %{covered: true}} = socket), do: move_page(socket, shown_path(socket))
  defp page_left(socket), do: socket

  # A visit refused is gone for the person: a frame still held for it is
  # let go, its credential revoked, what is shared with them is read again
  # from the store, so neither list names it or its owner, and they are
  # told once.
  defp visit_refused(socket, share_id) do
    %{context: ctx} = socket.assigns
    key = {:full, share_id}
    before = Frames.active(socket.assigns.frames)

    socket
    |> frames(&Frames.discard(ctx, Frames.minimise_launch(ctx, &1, key), key))
    |> canvas_after(before)
    |> load_shared()
    |> put_flash(:error, @no_longer_shared)
  end

  # Once the visit that was in front has ended, the canvas itself shows: an
  # app of the canvas that fills its area, which the visit covered, is
  # minimised as its own Minimise does it, so no window, the person's own of
  # the same name among them, comes up in the visit's place.
  defp canvas_after(socket, %{share: share, key: key} = ended) when is_binary(share) do
    with nil <- Frames.get(socket.assigns.frames, key),
         %{key: {:app, subject, ref}} <- Frames.active(socket.assigns.frames),
         {:ok, minimised} <- gesture(socket, subject, {:minimise, ref}) do
      canvas_after(minimised, ended)
    else
      _canvas_shown_or_not_ended -> socket
    end
  end

  defp canvas_after(socket, _no_visit), do: socket

  # What a card's refused visit link tells the person: a share they made and
  # revoked is said as theirs, every other refusal in one sentence, whatever
  # its cause.
  defp refused_sentence(ctx, share_id) do
    with {:ok, %{shares: shares}} <- PrismWeb.Ops.call_tool(ctx, "share.list", %{}),
         true <- Enum.any?(shares, &(&1.id == share_id and &1.status == "revoked")) do
      @stopped_sharing
    else
      _not_theirs -> @no_longer_shared
    end
  end

  # The notice of visits that ended: the share opened ended, and another of
  # the same tincture may still stand. Each is named with whose it is, since
  # the person may hold a tincture of their own of the same name; several
  # by how many too. Each revocation reaches the shell on its own news, so a
  # notice still standing that told earlier ends is told again with these
  # added. A visit's frame is read as the frames stood before the change
  # that ended it; it keeps whose the visit is (`owner`).
  defp visits_ended(socket, before, ended) do
    {told, said} = socket.assigns.ended_visits

    earlier =
      if said != nil and Phoenix.Flash.get(socket.assigns.flash, :error) == said,
        do: told,
        else: []

    visits =
      ended
      |> Enum.map(&Frames.get(before, &1))
      |> Enum.flat_map(fn
        %{key: key, reference: %{name: name}, owner: owner} ->
          [%{key: key, name: name, owner: owner}]

        _gone ->
          []
      end)
      |> Enum.concat(earlier)
      |> Enum.uniq_by(& &1.key)

    sentence = ended_sentence(visits, socket.assigns.context)

    socket
    |> assign(:ended_visits, {visits, sentence})
    |> put_flash(:error, sentence)
  end

  defp ended_sentence([], _ctx), do: @no_longer_shared

  defp ended_sentence([visit], ctx),
    do: "The share of #{owned_name(visit, ctx)} you opened has ended."

  defp ended_sentence(visits, ctx) do
    named = visits |> Enum.map(&owned_name(&1, ctx)) |> Enum.sort()
    "#{length(visits)} shares you opened have ended: #{and_list(named)}."
  end

  defp owned_name(%{name: name, owner: owner}, ctx) when is_binary(owner),
    do: "#{PrismWeb.People.label(owner, ctx)}'s #{name}"

  defp owned_name(%{name: name}, _ctx), do: name

  defp and_list(names) do
    {init, [last]} = Enum.split(names, -1)
    Enum.join(init, ", ") <> " and " <> last
  end

  defp visit_path(share_id), do: "/visit/" <> URI.encode(share_id, &URI.char_unreserved?/1)

  # The tinctures shared with the person; a read that fails keeps the list.
  defp load_shared(socket) do
    case Sanctum.Shares.offered(socket.assigns.context) do
      {:ok, shared} ->
        ctx = socket.assigns.context

        socket
        |> assign(:shared_tinctures, shared)
        |> assign(:door_shared, Enum.reject(shared, &shared_canvas?(ctx, &1)))

      {:error, _unanswered} ->
        socket
    end
  end

  # Whether what a share offers is a canvas, read as a visit reads it,
  # once for each reading of what is shared. The door lists no canvas: a
  # visit opens none.
  defp shared_canvas?(ctx, %{id: share_id}) do
    case Sanctum.TinctureAccess.get_shared(ctx, share_id, :active) do
      {:ok, %{tincture: tincture}} -> Frames.canvas?(tincture)
      _own_or_refused -> false
    end
  end

  # How Prism shows itself to the person (`users.prefs`): whether their
  # dock hides by itself (`dock_autohide`) and their choice of light or
  # dark (`Prism.Appearance.choice/1`). A row that cannot be read leaves
  # what the screen shows.
  defp load_prefs(%{assigns: %{context: ctx}} = socket) do
    case is_binary(ctx.user_id) && Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id) do
      {:ok, user} ->
        prefs = Sanctum.Tenancy.Users.prefs(user)

        socket
        |> assign(:dock_autohide, prefs["dock_autohide"] == true)
        |> assign(:theme, Prism.Appearance.choice(prefs))

      _unread ->
        socket
    end
  end

  # The screen's appearance as its mode now stands: the person's choice,
  # else what their browser says the system shows.
  defp appearance(%{assigns: %{theme: theme, scheme: scheme, report: report}}),
    do: Prism.Appearance.block(report, Prism.Appearance.mode(theme, scheme))

  # The appearance moved while the screen is open: the canvases are told,
  # and the visible one's chrome is worn again for it.
  defp appear(socket) do
    appearance = appearance(socket)

    if appearance == socket.assigns.appearance do
      socket
    else
      socket
      |> assign(:appearance, appearance)
      |> push_event("canvas_appearance", %{appearance: appearance})
      |> wear_chrome()
    end
  end

  defp card_text(%{"text" => text}) when is_binary(text), do: text
  defp card_text(_item), do: ""

  # The person's context for a call an app's request or a canvas's send
  # makes: it carries the thread the frame's credential row is bound
  # to (`:unbound` for a row of none), the pinned reference of the
  # frame's tincture and the row's id, read from that row by the id this server holds for
  # the frame, never from the frame or what it sent. The bearer is the
  # bridge's alone once it is handed over. A credential that no longer
  # opens anything makes no call.
  defp framed(%Sanctum.Context{} = ctx, frame) do
    with {:ok, binding} <- binding(ctx, frame), do: {:ok, bound(ctx, binding, frame)}
  end

  defp binding(%Sanctum.Context{} = ctx, %{credential_id: id}) when is_binary(id),
    do: Sanctum.TinctureAuth.frame_binding(ctx, id)

  defp binding(%Sanctum.Context{}, _frame), do: {:error, :invalid_credential}

  defp bound(ctx, %{thread: thread, reference: ref}, %{credential_id: id}),
    do: %{ctx | frame_thread: thread || :unbound, frame_ref: ref, frame_credential: id}

  defp refusal_class(reason),
    do: reason |> Prima.Refusal.classify() |> Map.fetch!(:class) |> Atom.to_string()

  # ---- a desktop's preferences ------------------------------------------------

  # The desktop's handshake block: the person's preferences for this
  # canvas as the version's schema reads them, the screen's appearance and
  # the person's name. A document the store cannot read is handed empty.
  # The preferences are the canvas's, by its key, whichever thread runs
  # it.
  defp desktop_block(socket, %{key: {kind, subject}, desktop: %{} = desktop} = frame)
       when kind in [:canvas, :validation] do
    if shared?(subject),
      do: %{"appearance" => socket.assigns.appearance, "person" => socket.assigns.person},
      else: own_desktop_block(socket, frame, desktop)
  end

  defp desktop_block(_socket, _frame), do: nil

  defp own_desktop_block(socket, frame, desktop) do
    prefs =
      case Compendium.desktop_prefs(socket.assigns.context, canvas_key(frame), desktop) do
        {:ok, %{document: document, revision: revision}} ->
          %{"document" => document, "revision" => revision}

        {:error, _unread} ->
          %{"document" => Prima.CanvasPrefs.empty(), "revision" => 0}
      end

    %{
      "prefs" => prefs,
      "appearance" => socket.assigns.appearance,
      "person" => socket.assigns.person
    }
  end

  defp hold_prefs(socket, %{id: id}, %{
         "prefs" => %{"document" => document, "revision" => revision}
       }),
       do:
         update(socket, :prefs_held, &Map.put(&1, id, %{document: document, revision: revision}))

  defp hold_prefs(socket, _frame, _desktop), do: socket

  # A write of the desktop's preferences, over the revision this view
  # handed the frame or last answered it: written, or stale with the
  # current document, which the frame is handed so it may write again
  # over it; nothing is merged across a stale revision. A shared thread's
  # page holds no person's preferences, and its writes are refused.
  defp write_prefs(
         socket,
         %{key: {:canvas, subject}, desktop: %{} = desktop} = frame,
         document,
         call
       ) do
    if shared?(subject),
      do: answer_prefs(socket, frame, call, "refused", "invalid_argument"),
      else: write_own_prefs(socket, frame, desktop, document, call)
  end

  defp write_prefs(socket, frame, _document, call),
    do: answer_prefs(socket, frame, call, "refused", "invalid_argument")

  defp write_own_prefs(socket, frame, desktop, document, call) do
    %{revision: revision} = held_prefs(socket, frame)

    case Compendium.put_desktop_prefs(
           socket.assigns.context,
           canvas_key(frame),
           desktop,
           document,
           revision
         ) do
      {:ok, stored} ->
        socket |> put_held_prefs(frame, stored) |> answer_prefs(frame, call, "saved")

      {:error, {:stale, stored}} ->
        socket |> put_held_prefs(frame, stored) |> answer_prefs(frame, call, "stale")

      {:error, reason} ->
        answer_prefs(socket, frame, call, "refused", refusal_class(reason))
    end
  end

  defp canvas_key(%{reference: %{publisher: publisher, name: name}}),
    do: Prima.EntryRef.canvas_key(publisher, name)

  defp held_prefs(socket, %{id: id}),
    do:
      Map.get(socket.assigns.prefs_held, id, %{document: Prima.CanvasPrefs.empty(), revision: 0})

  defp put_held_prefs(socket, %{id: id}, %{document: document, revision: revision}),
    do: update(socket, :prefs_held, &Map.put(&1, id, %{document: document, revision: revision}))

  defp answer_prefs(socket, frame, call, outcome, reason \\ nil) do
    %{document: document, revision: revision} = held_prefs(socket, frame)

    answer(
      socket,
      frame,
      "prefs",
      Prima.TinctureWire.prefs_answer(call, outcome, document, revision, reason)
    )
  end

  # ---- a frame's requests -----------------------------------------------------

  # How long a request waits for the person before it ends undecided.
  @request_ttl_ms 300_000

  # An app's request and its credential ask the person, so they are asked
  # only from a frame the person sees, and never from a visit's, which
  # runs another person's tincture on its owner's means.
  defp app_ask(socket, %{share: share} = frame, decoded) when is_binary(share),
    do: socket |> drop_message() |> not_run(frame, decoded)

  defp app_ask(socket, %{visible: true} = frame, %{verb: :request, args: args}),
    do: request(socket, frame, args)

  defp app_ask(socket, %{visible: true} = frame, %{verb: :credential} = decoded),
    do: shell_verb(socket, frame, decoded)

  defp app_ask(socket, frame, decoded), do: socket |> drop_message() |> not_run(frame, decoded)

  # The one class every request refused before the person is asked
  # answers its frame: why it was refused (an offer missing, declined,
  # an argument the declaration does not take) is the person's to read,
  # never a fact the frame learns about their data.
  @refused_unasked "invalid_argument"

  # A frame asked the person for one of their own acts: the Compendium
  # reads it as a call with CYFR's preview of it, and the system layer
  # asks the person above every frame, naming the frame. Nothing runs here
  # until they decide. One request of a frame waits at a time; another
  # meanwhile is cancelled `busy`, and one the domain refuses is refused
  # with one class whatever the cause (`@refused_unasked`), the person
  # never asked.
  defp request(socket, frame, %{"operation" => operation, "args" => args} = request) do
    call = request["call"]

    if waiting?(socket, frame) do
      unasked(socket, frame, call, "cancelled", "busy")
    else
      with {:ok, {:asks, ask}} <-
             Compendium.desktop_request(socket.assigns.context, operation, args),
           {:ok, ctx} <- framed(socket.assigns.context, frame) do
        ask_person(socket, frame, call, ask, ctx)
      else
        {:error, _reason} -> unasked(socket, frame, call, "refused", @refused_unasked)
      end
    end
  end

  defp waiting?(socket, %{id: frame_id}),
    do: Enum.any?(socket.assigns.requests, fn {_id, request} -> request.frame == frame_id end)

  # One of the person's own acts, on the preview CYFR built of exactly the
  # call that runs once they approve it, which the system layer runs. An
  # app's request carries the frame's thread and
  # tincture read from its credential's row as it asked (`framed/2`), which
  # the layer sets on the context it runs the call under, so what the call
  # starts is the frame's (`Opus.Record`).
  defp ask_person(socket, frame, call, ask, %Sanctum.Context{} = ctx) do
    {prompt_id, socket} = next_prompt_id(socket, "request")
    id = Prima.UUID7.request_id()

    show_prompt(%{
      id: prompt_id,
      kind: :request,
      action: :approval,
      subject: %{
        operation: ask.operation,
        args: ask.args,
        bound: ask.bound,
        described: ask.described,
        preview: Prima.Confirmation.Preview.encode(ask.preview),
        asker: asker(socket, frame),
        request: id,
        frame_thread: ctx.frame_thread,
        frame_ref: ctx.frame_ref
      }
    })

    open_request(socket, frame, call, prompt_id, id, ask.operation)
  end

  # The frame that asked, as the person's listing names its tincture.
  defp asker(socket, frame) do
    name =
      case Enum.find(cards(socket), &(&1.id == frame.tincture_id)) do
        %{name: name} when is_binary(name) and name != "" -> name
        _unlisted -> frame.reference.name
      end

    %{name: String.slice(name, 0, 128), ref: Frames.ref_of(frame.reference)}
  end

  # The request waits: held under the person in the athanor it was asked
  # in (`Cyfr.Requests`, which tells their attention and is the one
  # authority on whether it still waits), answered `requested`, and ended
  # `expired` at its bound. Its prompt names it, so the system layer
  # decides it there before it acts.
  defp open_request(socket, frame, call, prompt_id, id, label) do
    :ok = Cyfr.Requests.open(socket.assigns.context, id, label)
    timer = Process.send_after(self(), {:request_expired, id}, @request_ttl_ms)
    request = %{id: id, frame: frame.id, call: call, prompt: prompt_id, timer: timer}

    socket
    |> update(:requests, &Map.put(&1, id, request))
    |> requested(frame, call, id)
  end

  defp request_of(socket, prompt_id),
    do: Enum.find_value(socket.assigns.requests, fn {_id, r} -> r.prompt == prompt_id && r end)

  # The system layer's report on a request's prompt, which the layer
  # decided at the registry before it acted (`Cyfr.Requests.decide/3`); a
  # prompt never drawn is decided here. The frame is told how it ended.
  defp request_closed(socket, request, outcome) do
    _decided = Cyfr.Requests.decide(socket.assigns.context.instance, request.id, :resolved)

    {outcome, reason} =
      case outcome do
        :confirmed -> {"approved", nil}
        :dismissed -> {"cancelled", "dismissed"}
        {:refused, :declined} -> {"refused", Prima.TinctureWire.declined()}
        {:refused, reason} -> {"refused", refusal_class(reason)}
        {:cancelled, :expired} -> {"cancelled", "expired"}
        {:cancelled, _kind} -> {"cancelled", nil}
      end

    socket
    |> end_request(request)
    |> decided_request(request, outcome, reason)
  end

  # A request that waited past its bound: ended `expired` at the registry
  # first, and only when nothing decided it before, its prompt withdrawn
  # after and the frame told it expired. One the person decided already
  # is that decision's to answer, as is one they approved whose call waits
  # for its fresh confirmation: it is decided when that confirmation ends.
  defp request_expired(socket, id) do
    with {:ok, request} <- Map.fetch(socket.assigns.requests, id),
         :ok <- Cyfr.Requests.decide(socket.assigns.context.instance, id, :expired) do
      withdraw_prompt(request.prompt)

      socket
      |> end_request(request)
      |> decided_request(request, "cancelled", "expired")
    else
      _decided -> socket
    end
  end

  # Requests whose frame this view no longer holds: each still waiting is
  # ended `withdrawn` at the registry and its prompt withdrawn after,
  # nothing told, since no frame is left to tell. One the person already
  # decided runs on to its end, its answer going nowhere.
  defp drop_orphan_requests(socket) do
    held = MapSet.new(Frames.list(socket.assigns.frames), & &1.id)

    socket.assigns
    |> Map.get(:requests, %{})
    |> Map.values()
    |> Enum.reject(&MapSet.member?(held, &1.frame))
    |> Enum.reduce(socket, fn request, socket ->
      if Cyfr.Requests.decide(socket.assigns.context.instance, request.id, :withdrawn) == :ok,
        do: withdraw_prompt(request.prompt)

      end_request(socket, request)
    end)
  end

  defp end_request(socket, request) do
    Process.cancel_timer(request.timer)
    update(socket, :requests, &Map.delete(&1, request.id))
  end

  defp decided_request(socket, request, outcome, reason) do
    case Enum.find(Frames.list(socket.assigns.frames), &(&1.id == request.frame)) do
      %{} = frame -> decided(socket, frame, request.call, outcome, reason)
      nil -> socket
    end
  end

  # A request's answers, under its call. A request that names no call is
  # answered nothing, and one that asked no one is counted as a dropped
  # message.
  defp requested(socket, _frame, nil, _id), do: socket

  defp requested(socket, frame, call, id),
    do: answer(socket, frame, "requested", Prima.TinctureWire.requested(call, id))

  defp unasked(socket, _frame, nil, _outcome, _reason), do: drop_message(socket)

  defp unasked(socket, frame, call, outcome, reason),
    do: decided(socket, frame, call, outcome, reason)

  defp decided(socket, frame, call, outcome, reason \\ nil)
  defp decided(socket, _frame, nil, _outcome, _reason), do: socket

  defp decided(socket, frame, call, outcome, reason),
    do: answer(socket, frame, "decided", Prima.TinctureWire.decided(call, outcome, reason))

  # ---- files, and Prism's pages ----------------------------------------------

  # A file of a card of the thread the frame's credential is bound to: a
  # picture opens in the shell's own large view over the canvas, the one
  # the chat draws, and any other file downloads through the attachment
  # address, which answers every file as a download. A file of another
  # thread or of no card, or one asked by a frame bound to no thread, is
  # dropped; nothing is answered.
  defp show_file(socket, frame, file_id) do
    case Frames.show_file(socket.assigns.context, frame, file_id) do
      {:ok, {:picture, file}} ->
        assign(socket, :large_view, %{
          name: file.name || file.stored_name,
          url: file_url(socket, file)
        })

      {:ok, {:download, file}} ->
        push_event(socket, "download", %{url: file_url(socket, file)})

      {:error, _refused} ->
        drop_message(socket)
    end
  end

  defp file_url(socket, %{post: post, stored_name: stored_name}),
    do: PrismWeb.ThreadPaneLive.attachment_path(socket.assigns.athanor_route, post, stored_name)

  # Aqua's panel, CYFR's own on the desktop, which opens in place, the
  # canvas running under it: `aqua` on Aqua and `chat` on the chat,
  # on the thread shown, or at the thread `ref` names, which the
  # panel picks (`{:show_thread, ref}`), read under the person's own
  # seat. The panel's tab is its own: this view never reads it.
  defp settings(%{assigns: %{aqua_panel: pid}} = socket, tab, ref)
       when tab in ["aqua", "chat"] and is_pid(pid) do
    send(pid, {:open, String.to_existing_atom(tab), ref})
    socket
  end

  # The person's threads: the panel on its list, or with a `ref` on the
  # thread it names alone, a shared thread or one of the person's own
  # alike, read as any pick is.
  defp settings(%{assigns: %{aqua_panel: pid}} = socket, "threads", ref) when is_pid(pid) do
    send(pid, {:open, :list, ref})
    socket
  end

  # A run's page, Executions at the run `ref` names, as its address focuses
  # one, where its sentence is: in either UI mode, since the run's sentence
  # is read nowhere else. What the page shows of it is the page's, under
  # the person's own reads.
  defp settings(socket, "executions", ref) when is_binary(ref) do
    move_page(
      socket,
      PrismWeb.Nav.href(
        "/executions?" <> URI.encode_query(%{"id" => ref}),
        socket.assigns.athanor_route
      )
    )
  end

  # One of Prism's own pages, by its key in Settings' list: it opens as the overlay over the desktop, the page's
  # LiveView moved there by this view's hook, so the canvas keeps running.
  # A page opens at its top: no other Dashboard page takes a record to
  # open at.
  defp settings(socket, page, _ref) do
    items = PrismWeb.Nav.items(socket.assigns.context.platform_admin)

    case Enum.find(items, &(&1.key == page)) do
      %{} = item ->
        move_page(socket, PrismWeb.Nav.href(item, socket.assigns.athanor_route))

      nil ->
        drop_message(socket)
    end
  end

  defp ready?(socket, %{id: id}), do: MapSet.member?(socket.assigns.canvas_ready, id)

  defp died(socket, %{id: id}), do: update(socket, :canvas_died, &MapSet.put(&1, id))

  # A listed tincture the canvas opens is the person's open: placed where
  # the thread's arrangement has it, or opened as
  # `Prism.Arrangement.open/4` places it, and written to that arrangement
  # with the next write.
  defp open_from_canvas(socket, frame, subject, ref, args) do
    app_subject = Map.get(args, "subject")

    with :ok <- arranging(socket),
         %{} = card <- listed(socket, ref),
         :ok <- accepts(card, app_subject),
         {:ok, arranged} <- gesture(socket, subject, open_gesture(socket, subject, card)) do
      arranged = opened_once(arranged, {:app, subject, Frames.ref_of(card)}, card.id)

      arranged =
        if app_subject,
          do: give_subject(arranged, {:app, subject, Frames.ref_of(card)}, app_subject),
          else: arranged

      opened(arranged, frame, args["call"], "opened")
    else
      refused ->
        socket
        |> drop_message()
        |> open_refused(frame, args["call"], refused, told_lists?(socket, subject, ref))
    end
  end

  # The app under `key` is opened on `subject`: handed it at its handshake
  # when it has not had one, and told it through its bridge when it runs
  # already (`frame_subject`), so an app opened again on another subject
  # hears the new one.
  defp give_subject(socket, key, subject) do
    socket = frames(socket, &Frames.put_subject(&1, key, subject))
    frame = Frames.get(socket.assigns.frames, key)

    if Frames.subject_due?(frame),
      do: push_event(socket, "frame_subject", %{frame: frame.id, subject: subject}),
      else: socket
  end

  # An app is opened on a subject only of a kind its declaration accepts
  # (`tincture.subjects`); the subject is handed to it, and opening it does
  # nothing more: what the subject names is the app's to read under its
  # own manifest.
  defp accepts(_card, nil), do: :ok

  defp accepts(card, %{"kind" => kind}) do
    case Compendium.tincture_declaration(card.manifest) do
      {:ok, %{subjects: subjects}} -> if kind in subjects, do: :ok, else: :refused
      {:error, _refused} -> :refused
    end
  end

  # A frame took its credential: a canvas or validation frame is sent the
  # tinctures it may open.
  defp handshaken(socket, %{key: {kind, _}, id: frame_id}) when kind in [:canvas, :validation],
    do: push_installed(socket, [frame_id])

  defp handshaken(socket, _frame), do: socket

  # A canvas's ready deadline runs only while the glass shows it, since a
  # hidden canvas reads and acts on nothing and so owes no `ready`. A shown
  # canvas that is not ready and holds no deadline is given the whole
  # period from now: from its open, when it opens shown, or from the
  # moment it is shown again. The deadline of a canvas no longer shown —
  # hidden, refused or gone — is cancelled, so one hidden before it was
  # ready is given the whole period again once shown, and one ready
  # before it was hidden stays ready and is given none. One deadline per
  # frame at a time, held with the token its message carries, so the
  # message of a cancelled timer already sent changes nothing.
  defp ready_deadlines(socket, frames) do
    %{canvas_deadlines: held, canvas_ready: ready} = socket.assigns
    shown = shown_canvases(frames)

    {kept, cancelled} = Map.split_with(held, fn {id, _} -> MapSet.member?(shown, id) end)
    Enum.each(cancelled, fn {_id, {timer, _token}} -> Process.cancel_timer(timer) end)

    shown
    |> Enum.reject(&(Map.has_key?(kept, &1) or MapSet.member?(ready, &1)))
    |> Enum.reduce(assign(socket, :canvas_deadlines, kept), &arm_ready_deadline(&2, &1))
  end

  defp arm_ready_deadline(socket, frame_id) do
    token = make_ref()
    timer = Process.send_after(self(), {:canvas_deadline, frame_id, token}, @canvas_ready_ms)
    update(socket, :canvas_deadlines, &Map.put(&1, frame_id, {timer, token}))
  end

  # The ids of the canvas frames the glass shows: live and visible.
  defp shown_canvases(frames) do
    for %{key: {:canvas, _}, state: :live, visible: true, id: id} <- Frames.list(frames),
        into: MapSet.new(),
        do: id
  end

  # A renewal is armed for each frame the view renews whose deadline is new
  # to it: a frame just opened, one shown again, or one whose renewal moved
  # its deadline later. A renewal that answered no later deadline arms
  # nothing more, so a credential capped by its session's end runs out. A
  # frame the view no longer renews has its renewal cancelled.
  defp arm_renewals(socket, before, later) do
    socket =
      Enum.reduce(Frames.list(later), socket, fn frame, socket ->
        with true <- Frames.renewable?(frame),
             true <- new_deadline?(Frames.get(before, frame.key), frame),
             {:ok, delay} <- renewal_delay(frame.deadline) do
          arm_renewal(socket, frame.id, frame.deadline, delay)
        else
          _not_armed -> socket
        end
      end)

    renewed =
      for frame <- Frames.list(later), Frames.renewable?(frame), into: MapSet.new(), do: frame.id

    {kept, gone} =
      Map.split_with(socket.assigns.renewals, fn {id, _} -> MapSet.member?(renewed, id) end)

    Enum.each(gone, fn {_id, {timer, _token}} -> Process.cancel_timer(timer) end)
    assign(socket, :renewals, kept)
  end

  defp new_deadline?(%{id: id, deadline: %DateTime{} = held} = before, %{
         id: id,
         deadline: deadline
       }),
       do: not Frames.renewable?(before) or DateTime.compare(deadline, held) == :gt

  defp new_deadline?(_before, _frame), do: true

  # Five minutes before the deadline, or half the life left when that is
  # under ten minutes; never sooner than the retry interval, and nothing
  # for a deadline already past.
  defp renewal_delay(deadline) do
    left = DateTime.diff(deadline, DateTime.utc_now(), :millisecond)

    cond do
      left <= 0 -> :none
      left >= 2 * @renew_ahead_ms -> {:ok, left - @renew_ahead_ms}
      true -> {:ok, max(div(left, 2), @renew_retry_ms)}
    end
  end

  defp retry_renewal(socket, frame_id, deadline) do
    if DateTime.diff(deadline, DateTime.utc_now(), :millisecond) > @renew_retry_ms,
      do: arm_renewal(socket, frame_id, deadline, @renew_retry_ms),
      else: socket
  end

  # One renewal per frame: arming one cancels the one before it, and the
  # message carries a token the view matches, so a timer cancelled too
  # late changes nothing.
  defp arm_renewal(socket, frame_id, deadline, delay) do
    case socket.assigns.renewals do
      %{^frame_id => {timer, _token}} -> Process.cancel_timer(timer)
      _none -> :ok
    end

    token = make_ref()
    timer = Process.send_after(self(), {:frame_renewal, frame_id, deadline, token}, delay)
    update(socket, :renewals, &Map.put(&1, frame_id, {timer, token}))
  end

  # What `installed` carries to thread `subject`'s canvas: every listed
  # tincture that is not a canvas, as a versionless reference, its name,
  # its emoji (none for one the wire does not carry) and whether the
  # thread's arrangement places it over that canvas, minimised included, sorted by name, within the bounds
  # the canvas's reader holds it to (`Prima.TinctureWire`).
  defp installed(socket, subject) do
    max_name = Prima.TinctureWire.max_installed_name()
    max_icon = Prima.TinctureWire.max_installed_icon()

    placed =
      case Enum.find(socket.assigns.arrangement || [], &(&1.id == subject)) do
        %{apps: apps} -> Enum.map(apps, & &1.tincture)
        nil -> []
      end

    socket.assigns.tinctures
    |> Enum.map(fn card ->
      ref = Frames.ref_of(card)
      icon = card.icon_emoji

      %{
        ref: ref,
        name: card.name,
        icon: if(is_binary(icon) and code_points(icon) <= max_icon, do: icon),
        open: ref in placed
      }
    end)
    |> Enum.filter(&(code_points(&1.name) in 1..max_name))
    |> Enum.sort_by(& &1.name)
    |> Enum.take(Prima.TinctureWire.max_installed())
  end

  # The wire bounds names and icons in code points, as the canvas's reader
  # counts them, not in graphemes.
  defp code_points(text), do: text |> String.codepoints() |> length()

  # `installed`, to each canvas frame named, with the marks of its own
  # canvas.
  defp push_installed(socket, frame_ids) do
    frames = Frames.list(socket.assigns.frames)

    Enum.reduce(frame_ids, socket, fn frame_id, socket ->
      case Enum.find(frames, &(&1.id == frame_id)) do
        %{key: key} -> push_installed_to(socket, frame_id, Frames.canvas_of(key))
        nil -> socket
      end
    end)
  end

  # A shared thread's page is told nothing of what the person installed.
  defp push_installed_to(socket, frame_id, canvas) do
    if shared?(canvas) do
      socket
    else
      tinctures = installed(socket, canvas)

      socket
      |> push_event("canvas_installed", %{frame: frame_id, tinctures: tinctures})
      |> update(:told, &Map.put(&1, canvas, tinctures))
    end
  end

  defp canvas_frame_ids(frames),
    do: for(%{key: key, id: id} <- Frames.list(frames), Frames.canvas_key?(key), do: id)

  # ============================================================================
  # Arrangement gestures and the arrangements' writes
  # ============================================================================

  # A gesture event read into a gesture on an app of the thread shown:
  # one naming a frame names an app frame this view holds over the canvas
  # the glass shows live; one naming a reference names a listed tincture.
  # The frame or the reference `browser` names the browser view of the
  # workspace thread shown (`Prism.Arrangement`), which the daily thread
  # has none of.
  defp gestured(socket, event, params) do
    with :ok <- arranging(socket),
         {:ok, subject, gesture} <- read_gesture(socket, event, params) do
      gesture(socket, subject, gesture)
    end
  end

  # The thread shown is arranged while the glass shows it and this view
  # holds its arrangement: under one of its own full apps, as in the hand,
  # but not under a launch from the picker.
  defp arranging(%{assigns: %{frames: frames} = assigns}) do
    subject = Frames.visible_canvas(frames)

    cond do
      is_nil(subject) -> {:error, :no_canvas}
      is_nil(arranged(assigns, subject)) -> {:error, :no_layout}
      match?(%{key: {:full, _}}, Frames.active(frames)) -> {:error, :hidden}
      true -> :ok
    end
  end

  defp read_gesture(socket, "app_restore", %{"ref" => "browser"}),
    do: browser_gesture(socket, {:ok, {:restore, :browser}})

  defp read_gesture(socket, event, %{"frame" => "browser"} = params),
    do: browser_gesture(socket, frame_gesture(event, :browser, params))

  defp read_gesture(socket, "app_restore", %{"ref" => "playground"}),
    do: playground_gesture(socket, {:ok, {:restore, :playground}})

  defp read_gesture(socket, event, %{"frame" => "playground"} = params),
    do: playground_gesture(socket, frame_gesture(event, :playground, params))

  defp read_gesture(socket, "app_restore", %{"ref" => ref}) do
    subject = Frames.visible_canvas(socket.assigns.frames)

    case listed(socket, ref) do
      %{} = card ->
        {:ok, subject, {:restore, Frames.ref_of(card)}}

      nil ->
        {:error, :not_listed}
    end
  end

  defp read_gesture(socket, event, %{"frame" => frame_id} = params) when is_binary(frame_id) do
    frames = socket.assigns.frames
    subject = Frames.visible_canvas(frames)

    case Enum.find(Frames.list(frames), &(&1.id == frame_id)) do
      %{key: {:app, ^subject, ref}} ->
        with {:ok, gesture} <- frame_gesture(event, ref, params), do: {:ok, subject, gesture}

      %{key: {:app, _another, _ref}} ->
        {:error, :hidden}

      _none ->
        {:error, :not_held}
    end
  end

  defp read_gesture(_socket, _event, _params), do: {:error, :malformed}

  defp browser_gesture(socket, {:ok, gesture}) do
    case Frames.visible_canvas(socket.assigns.frames) do
      "daily" -> {:error, :not_held}
      subject -> {:ok, subject, gesture}
    end
  end

  defp browser_gesture(_socket, refused), do: refused

  # A gesture on the playground window is made on the thread shown while
  # the window is drawn for it.
  defp playground_gesture(socket, {:ok, gesture}) do
    case playground_window(socket.assigns) do
      %{thread: subject} -> {:ok, subject, gesture}
      nil -> {:error, :not_held}
    end
  end

  defp playground_gesture(_socket, refused), do: refused

  defp frame_gesture("frame_move", ref, %{"geometry" => geometry}) do
    with {:ok, geometry} <- geometry(geometry), do: {:ok, {:move, ref, geometry}}
  end

  defp frame_gesture("frame_resize", ref, %{"geometry" => geometry}) do
    with {:ok, geometry} <- geometry(geometry), do: {:ok, {:resize, ref, geometry}}
  end

  defp frame_gesture("frame_resize", ref, %{"share" => share}) when is_integer(share),
    do: {:ok, {:resize, ref, share}}

  defp frame_gesture("frame_tile", ref, %{"side" => side, "share" => share})
       when side in ["left", "right"] and is_integer(share),
       do: {:ok, {:tile, ref, String.to_existing_atom(side), share}}

  defp frame_gesture("frame_full", ref, _params), do: {:ok, {:full, ref}}
  defp frame_gesture("frame_minimise", ref, _params), do: {:ok, {:minimise, ref}}
  defp frame_gesture("frame_raise", ref, _params), do: {:ok, {:raise, ref}}
  defp frame_gesture("frame_close", ref, _params), do: {:ok, {:close, ref}}
  defp frame_gesture(_event, _ref, _params), do: {:error, :malformed}

  # Whole numbers only: their bounds are the layout's (`Prima.Layout`).
  defp geometry(%{"x" => x, "y" => y, "w" => w, "h" => h} = geometry)
       when map_size(geometry) == 4 and is_integer(x) and is_integer(y) and is_integer(w) and
              is_integer(h),
       do: {:ok, %{x: x, y: y, w: w, h: h}}

  defp geometry(_other), do: {:error, :malformed}

  # How the canvas opens `card` when the thread's arrangement does not
  # place it: the tincture's own size hint, read from the declaration the
  # rules hold.
  defp open_gesture(socket, subject, card) do
    ref = Frames.ref_of(card)
    posture = socket.assigns.posture

    size =
      case Compendium.tincture_declaration(card.manifest) do
        {:ok, declaration} -> declaration.frame.size
        {:error, _refused} -> nil
      end

    placed = socket.assigns |> arranged(subject) |> posture_apps(posture) |> length()
    {:open, ref, Prism.Arrangement.open(ref, size, posture, placed)}
  end

  # The gesture made on the arrangement of thread `subject` as this view
  # holds it: the frames follow it at once (`Prism.Frames.show_thread/6`,
  # which keeps every frame still placed), every canvas is told what is
  # open, and the gesture waits for the next write.
  defp gesture(socket, subject, gesture) do
    %{posture: posture, pending: pending} = socket.assigns

    with %{} = document <- arranged(socket.assigns, subject),
         document = with_playground(socket.assigns, subject, gesture, document),
         {:ok, document} <- Prism.Arrangement.apply(document, posture, gesture) do
      {:ok,
       socket
       |> put_arranged(subject, document)
       |> assign(:pending, pending ++ [{subject, posture, gesture}])
       |> rearranged()
       |> schedule_write()}
    else
      nil -> {:error, :no_layout}
      {:error, _refused} = refused -> refused
    end
  end

  # A playground the document does not place yet stands where the canvas
  # declares it (`Prism.Arrangement.playground/2`), so a gesture on it is
  # made from there.
  defp with_playground(assigns, subject, gesture, document) do
    case {Prism.Arrangement.ref(gesture), declared_playground(assigns, subject)} do
      {:playground, %{} = declared} ->
        %{document | playground: Prism.Arrangement.playground(document, declared)}

      _other ->
        document
    end
  end

  # The document a gesture on thread `subject` is made on, as this view
  # holds it: the layout for the daily thread, a workspace thread's own
  # arrangement once read; nil for one not read.
  defp arranged(%{document: document}, "daily"), do: document

  defp arranged(%{arrangements: held}, thread) do
    case Map.get(held, thread) do
      %{arrangement: arrangement, base: %{}} -> arrangement
      _unread -> nil
    end
  end

  defp put_arranged(socket, "daily", document), do: assign(socket, :document, document)

  defp put_arranged(socket, thread, arrangement),
    do:
      update(
        socket,
        :arrangements,
        &Map.update!(&1, thread, fn held -> %{held | arrangement: arrangement} end)
      )

  # The apps `document`, the layout or a thread's arrangement, places in
  # `posture`.
  defp posture_apps(%{postures: postures}, posture), do: get_in(postures, [posture, :apps]) || []
  defp posture_apps(nil, _posture), do: []

  # The browser view of the workspace thread shown, where its arrangement
  # places it, once that arrangement is read; none on the daily thread.
  defp browser_window(%{frames: frames} = assigns) do
    with subject when subject not in [nil, "daily"] <- Frames.visible_canvas(frames),
         %{arrangement: arrangement, base: %{}} <- Map.get(assigns.arrangements, subject) do
      %{
        thread: subject,
        placement: Prism.Arrangement.browser(arrangement),
        shown: Map.get(assigns.browser_shown, subject, false)
      }
    else
      _none -> nil
    end
  end

  # The playground window of the thread shown: where its document places
  # it, or where its canvas declares it, while the canvas declares one and
  # the thread has a page; nil otherwise, and while the pick is a shared
  # thread, whose canvas is another thread's.
  defp playground_window(%{frames: frames, shown: pick} = assigns) do
    with subject when is_binary(subject) <- Frames.visible_canvas(frames),
         ^pick <- subject,
         %{} = declared <- declared_playground(assigns, subject),
         %{} = document <- arranged(assigns, subject),
         %{credential: credential, reload: reload} <-
           Map.get(assigns.playground_pages, subject) do
      %{
        thread: subject,
        placement: Prism.Arrangement.playground(document, declared),
        src: Prima.TinctureUrl.playground_path(credential),
        reload: reload
      }
    else
      _none -> nil
    end
  end

  # The window the canvas of thread `subject` declares for its playground.
  defp declared_playground(%{frames: frames}, subject) do
    case Frames.get(frames, {:canvas, subject}) do
      %{desktop: %{playground: %{} = declared}} -> declared
      _none -> nil
    end
  end

  # Whether thread `subject` has a playground page, read when the screen
  # comes to show it, with a credential minted for it when it has. A
  # subject no playground is kept for, a shared thread, has none to read.
  defp read_playground(%{assigns: %{shown: subject}} = socket, subject), do: socket

  defp read_playground(socket, subject) do
    if Prima.TinctureUrl.playground_thread?(subject),
      do: read_page(socket, subject),
      else: socket
  end

  defp read_page(socket, subject) do
    actor = Sanctum.Context.actor(socket.assigns.context)
    path = Enum.join(Prima.TinctureUrl.playground_file(subject), "/")

    case Cyfr.Providers.Files.file(actor, path) do
      {:ok, [%{kind: :file}]} -> playground_page(socket, subject)
      {:ok, _none} -> put_playground(socket, subject, nil)
      {:error, _unanswered} -> socket
    end
  end

  # The page of thread `subject` stands: a credential minted for it again,
  # and the frame told to load once more.
  defp playground_page(socket, subject) do
    case Sanctum.TinctureAuth.mint_playground_credential(socket.assigns.context, subject) do
      {:ok, %{credential: credential}} ->
        reload =
          case Map.get(socket.assigns.playground_pages, subject) do
            %{reload: reload} -> reload + 1
            _none -> 0
          end

        put_playground(socket, subject, %{credential: credential, reload: reload})

      {:error, _refused} ->
        put_playground(socket, subject, nil)
    end
  end

  defp put_playground(socket, subject, page),
    do: update(socket, :playground_pages, &Map.put(&1, subject, page))

  # A file event that names a playground page: the shown thread's written,
  # it loads again (another thread's is read when the screen comes to show
  # it, `read_playground/2`, so no credential is minted for a window not
  # drawn); removed, it or a folder above it, its window goes.
  defp playground_changed(
         %{assigns: %{shown: shown}} = socket,
         %Cyfr.Bus.FileListed{kind: :file, id: id}
       ) do
    case String.split(id, "/") do
      ["data", "playground", ^shown, "index.html"] -> playground_page(socket, shown)
      _other -> socket
    end
  end

  defp playground_changed(socket, %Cyfr.Bus.FileListed{kind: :removed, id: id})
       when is_binary(id) do
    gone =
      for {subject, %{}} <- socket.assigns.playground_pages,
          page = Enum.join(Prima.TinctureUrl.playground_file(subject), "/"),
          page == id or String.starts_with?(page, id <> "/"),
          do: subject

    Enum.reduce(gone, socket, &put_playground(&2, &1, nil))
  end

  defp playground_changed(socket, _offer), do: socket

  # The thread arrangement `Prism.Frames.show_thread/6` places for
  # `subject`: the daily thread's apps are the layout's.
  defp thread_arrangement(%{document: %{postures: postures}}, "daily"),
    do: %{postures: postures, browser: nil, playground: nil}

  defp thread_arrangement(%{arrangements: held}, thread) do
    case Map.get(held, thread) do
      %{arrangement: arrangement} -> arrangement
      nil -> @unarranged
    end
  end

  # The frames held for the arrangements as this view holds them, and
  # every canvas told what is open.
  defp rearranged(socket) do
    socket
    |> entries()
    |> arrange()
    |> then(&push_installed(&1, canvas_frame_ids(&1.assigns.frames)))
  end

  defp schedule_write(%{assigns: %{write_timer: nil}} = socket),
    do: assign(socket, :write_timer, Process.send_after(self(), :write_layout, @write_after_ms))

  defp schedule_write(socket), do: socket

  # Each thread's arrangement with gestures waiting, as this view holds
  # it, written whole through the layout tool as the person over the
  # revision it was read or last written at, one thread after another in
  # the order their first gestures were made. A newer revision reads that
  # arrangement again and makes its waiting gestures again on it, each
  # that still applies; a thread no longer found lets its gestures go; a
  # store that cannot answer is tried again a few times, the frames left
  # as they are.
  defp write_layout(%{assigns: %{pending: []}} = socket, _round), do: socket

  defp write_layout(%{assigns: %{pending: [{subject, _posture, _gesture} | _]}} = socket, round) do
    case write_arrangement(socket, subject) do
      {:ok, socket} -> socket |> assign(:write_retries, 0) |> write_layout(1)
      {:error, :conflict} -> replay(socket, subject, round)
      {:error, :not_found} -> socket |> forget_pending(subject) |> write_layout(1)
      {:error, _unavailable} -> retry_write(socket, subject)
    end
  end

  # One thread's arrangement written: the daily thread's as the layout,
  # through `edit`, a workspace thread's through `arrange`. What it wrote
  # becomes the base of the next write, and its gestures are no longer
  # waiting.
  defp write_arrangement(socket, "daily") do
    %{document: document, layout_base: layout} = socket.assigns
    args = %{"document" => Prima.Layout.to_json(document), "revision" => layout.revision}

    with {:ok, %{revision: revision, digest: digest}} <- write(socket, "layout.edit", args) do
      base = %{document: document, revision: revision, digest: digest}
      {:ok, socket |> assign(:layout_base, base) |> forget_pending("daily")}
    end
  end

  defp write_arrangement(socket, thread) do
    case Map.get(socket.assigns.arrangements, thread) do
      %{arrangement: arrangement, base: %{revision: revision}} ->
        args = %{
          "thread" => thread,
          "arrangement" => Prima.Layout.thread_arrangement_to_json(arrangement),
          "revision" => revision
        }

        with {:ok, %{revision: written}} <- write(socket, "layout.arrange", args) do
          base = %{arrangement: arrangement, revision: written}

          {:ok,
           socket
           |> update(:arrangements, &Map.put(&1, thread, %{arrangement: arrangement, base: base}))
           |> forget_pending(thread)}
        end

      _gone ->
        {:error, :not_found}
    end
  end

  defp write(socket, tool, args) do
    case PrismWeb.Ops.call_tool(socket, tool, args) do
      {:ok, written} -> {:ok, written}
      {:error, reason} -> {:error, refused_as(reason)}
    end
  end

  # What a refusal of the layout tool asks of this view: a newer revision
  # to read, a thread no longer found, or a store to try again.
  defp refused_as({:conflict, _sentence}), do: :conflict
  defp refused_as(%Prima.Refusal{class: :conflict}), do: :conflict
  defp refused_as({:not_found, _what, _id}), do: :not_found
  defp refused_as(%Prima.Refusal{class: :not_found}), do: :not_found
  defp refused_as(_reason), do: :unavailable

  defp forget_pending(socket, subject),
    do: update(socket, :pending, &Enum.reject(&1, fn {on, _, _} -> on == subject end))

  defp gestures_wait?(socket, subject),
    do: Enum.any?(socket.assigns.pending, &match?({^subject, _, _}, &1))

  defp retry_write(%{assigns: %{write_retries: retries}} = socket, _subject)
       when retries < @write_retries do
    timer = Process.send_after(self(), :write_layout, @write_retry_ms)
    assign(socket, write_timer: timer, write_retries: retries + 1)
  end

  defp retry_write(socket, subject), do: give_up(socket, subject)

  # The gestures waiting on thread `subject` are let go: its arrangement
  # as last read or written is the one its frames follow again, the person
  # is told their arrangement was not saved, every later publication of
  # it is read as any other, and the writes of every other thread go on.
  defp give_up(socket, subject) do
    Logger.warning("[PrismWeb.ShellLive] an arrangement was not saved and is let go")

    socket
    |> saved_back(subject)
    |> forget_pending(subject)
    |> assign(write_retries: 0, write_timer: nil)
    |> put_flash(:error, "Your arrangement could not be saved, so the last saved one is back.")
    |> rearranged()
    |> write_layout(1)
  end

  defp saved_back(%{assigns: %{layout_base: layout}} = socket, "daily"),
    do: assign(socket, :document, layout.document)

  defp saved_back(socket, thread) do
    case Map.get(socket.assigns.arrangements, thread) do
      %{base: %{arrangement: arrangement}} = held ->
        update(socket, :arrangements, &Map.put(&1, thread, %{held | arrangement: arrangement}))

      _unread ->
        socket
    end
  end

  # The arrangement of `subject` read again after a write it refused for
  # a newer revision, the gestures waiting on it made on it, each that
  # still applies — an app another screen closed is not moved — and
  # written again, a bounded number of times. A layout read so is a
  # publication like any other (`read_threads/1`).
  defp replay(socket, subject, round) do
    case read_arrangement(socket, subject) do
      {:ok, read} when round < @conflict_replays ->
        socket = socket |> rebase(subject, read) |> taken(subject) |> rearranged()
        write_layout(socket, if(gestures_wait?(socket, subject), do: round + 1, else: 1))

      {:ok, read} ->
        socket |> rebase(subject, read) |> taken(subject) |> give_up(subject)

      {:error, :not_found} ->
        socket |> forget_pending(subject) |> write_layout(1)

      {:error, _unavailable} ->
        retry_write(socket, subject)
    end
  end

  defp taken(socket, "daily"), do: read_threads(socket)
  defp taken(socket, _thread), do: socket

  # The arrangement of `subject` as stored now: the layout, for the daily
  # thread, or a workspace thread's own, through the layout tool's `get`.
  defp read_arrangement(socket, "daily") do
    %{context: ctx, posture: posture} = socket.assigns

    case Compendium.layout(ctx, posture) do
      {:ok, read} -> {:ok, read}
      {:error, _unavailable} -> {:error, :unavailable}
    end
  end

  defp read_arrangement(socket, thread) do
    case PrismWeb.Ops.call_tool(socket, "layout.get", %{"thread" => thread}) do
      {:ok, %{document: json, revision: revision}} ->
        case Prima.Layout.validate_thread_arrangement(json) do
          {:ok, arrangement} -> {:ok, %{arrangement: arrangement, revision: revision}}
          {:error, _invalid} -> {:error, :unavailable}
        end

      {:error, reason} ->
        {:error, refused_as(reason)}
    end
  end

  # `read`, the arrangement of `subject` as stored now, taken as the base
  # of the next write, with the gestures waiting on it made on it again,
  # each that still applies, and the rest let go.
  defp rebase(socket, subject, read) do
    {waiting, others} = Enum.split_with(socket.assigns.pending, &match?({^subject, _, _}, &1))
    {document, kept} = remade(stored(subject, read), waiting)
    socket |> put_base(subject, read, document) |> assign(:pending, kept ++ others)
  end

  defp stored("daily", read), do: read.document
  defp stored(_thread, read), do: read.arrangement

  defp put_base(socket, "daily", read, document),
    do: assign(socket, layout_base: base(read), document: document)

  defp put_base(socket, thread, read, arrangement),
    do:
      update(socket, :arrangements, &Map.put(&1, thread, %{arrangement: arrangement, base: read}))

  defp base(read), do: %{document: read.document, revision: read.revision, digest: read.digest}

  defp remade(document, pending) do
    Enum.reduce(pending, {document, []}, fn {_subject, posture, gesture} = made, {doc, kept} ->
      case Prism.Arrangement.apply(doc, posture, gesture) do
        {:ok, doc} -> {doc, kept ++ [made]}
        {:error, _no_longer} -> {doc, kept}
      end
    end)
  end

  # ============================================================================
  # The canvases
  # ============================================================================

  # The entry of the thread the glass shows, or nil.
  defp visible_entry(%{arrangement: arrangement, frames: frames}) when is_list(arrangement) do
    canvas = Frames.visible_canvas(frames)
    Enum.find(arrangement, &(&1.id == canvas))
  end

  defp visible_entry(_assigns), do: nil

  # The thread shown placed, and then each canvas told what is open over
  # it if that changed (`tell_changed/1`).
  defp place(socket), do: socket |> arrange() |> tell_changed()

  # Hold the frames the arrangement of the pick's canvas places, and that
  # canvas: the pick is kept, a shared thread's too; the daily thread is
  # shown before any pick, and once the thread picked leaves the list.
  defp arrange(%{assigns: %{arrangement: nil}} = socket), do: socket

  defp arrange(%{assigns: %{arrangement: entries, shown: pick}} = socket) do
    if shared?(pick) or Enum.any?(entries, &(&1.id == pick)),
      do: show_subject(socket, pick),
      else: show_subject(socket, "daily")
  end

  # Thread `subject` picked: its canvas, a workspace thread's arrangement
  # read when it is not held yet (`read_held/2`), the apps it places held
  # and every other thread's canvas and apps hidden
  # (`Prism.Frames.show_thread/6`), and that canvas decided
  # (`show_canvas/1`).
  defp show_subject(socket, subject) do
    socket = socket |> read_held(subject) |> read_playground(subject)
    %{context: ctx, posture: posture} = socket.assigns
    arrangement = thread_arrangement(socket.assigns, subject)

    socket
    |> frames(&Frames.show_thread(ctx, &1, subject, arrangement, cards(socket), posture))
    |> show_canvas()
    |> tell_panel(subject)
  end

  defp shared?(subject), do: Prima.UUID7.id?(subject, "sth")

  # Aqua's panel speaks to the thread shown: it is told each thread the
  # screen comes to show, and the one shown when it reports in. The pick
  # left, a shared thread too, is this screen's `previous`, kept nowhere
  # but here, so a reload starts with none.
  # The page's history entry is told too (`thread_shown`, the thread's
  # id, nil for the daily thread), which the hook keeps there as a mirror
  # of this view's own.
  defp tell_panel(%{assigns: %{shown: subject}} = socket, subject), do: socket

  defp tell_panel(%{assigns: %{aqua_panel: pid}} = socket, subject) when is_pid(pid) do
    send(pid, {:shown, subject})
    now_shown(socket, subject)
  end

  defp tell_panel(socket, subject), do: now_shown(socket, subject)

  # The panel's pick this screen did not show: the panel is told the
  # thread it shows instead.
  defp answer_unshown(%{assigns: %{shown: shown, aqua_panel: pid}} = socket, subject)
       when is_binary(shown) and shown != subject and is_pid(pid) do
    send(pid, {:shown, shown})
    socket
  end

  defp answer_unshown(socket, _subject), do: socket

  defp now_shown(socket, subject) do
    socket
    |> assign(shown: subject, previous: socket.assigns.shown)
    |> push_event("thread_shown", %{canvas: if(subject != "daily", do: subject)})
  end

  # A switch the page's address did not ask for.
  defp switch_followed(socket, params),
    do: followed(socket, &(&1 |> switch_target(params) |> switch_canvas()))

  # News that may take the thread shown away (it left the list, a seat
  # ended): under a Dashboard page nothing moves the page, which the person
  # is reading, and its close shows the thread then picked.
  defp news(%{assigns: %{covered: true}} = socket, change), do: change.(socket)
  defp news(socket, change), do: followed(socket, change)

  # A change the page's address did not ask for: when it picks another
  # thread, the address follows it.
  defp followed(socket, change) do
    leaving = socket.assigns.shown
    socket = change.(socket)

    if socket.assigns.shown == leaving,
      do: socket,
      else: follow_address(socket)
  end

  # A thread asked to be shown (`{:show_thread, subject}`), switched to as
  # a switch is; asked while a page covers the canvas of that very thread,
  # the page moves to that thread's address as a new entry, so the page
  # closes, its canvas shows and Back opens the page again. A replace
  # would leave the entry under the page, that same address, twice, and
  # LiveView takes no Back to the address it is at. Asked again for the
  # thread shown already, the address names it once more where the person's
  # Back had left it.
  defp shown_asked(socket, subject) do
    leaving = socket.assigns.shown
    socket = switch_followed(socket, %{"canvas" => subject})
    again? = leaving == subject and socket.assigns.shown == subject

    cond do
      again? and socket.assigns.covered -> move_page(socket, shown_path(socket))
      again? and not addressed?(socket.assigns.path, subject) -> follow_address(socket)
      true -> socket
    end
  end

  # Whether the page's path names the thread `subject`; one not told yet is
  # the address the shell began at.
  defp addressed?(nil, _subject), do: true
  defp addressed?(path, "daily"), do: not String.contains?(path, "/workspace/")

  defp addressed?(path, subject),
    do: String.ends_with?(URI.decode(path), "/workspace/" <> subject)

  # The page moves to the address of the thread picked, in the current
  # address's place, so a reload shows that thread, and a Dashboard page
  # over the canvas closes.
  defp follow_address(socket) do
    case socket.assigns.shown do
      nil -> socket
      _subject -> move_page(socket, shown_path(socket), replace: true)
    end
  end

  # The page's LiveView moved to `to` by this view's hook (`navigate`), as
  # a new entry of the history or, with `replace`, in the current one's
  # place: every move of the page this view makes goes through here,
  # numbered (`moves`) and named by its number (`move`), which the hook
  # keeps and hands back with each address the page reports
  # (`switch_canvas`'s `seen`), so one reached before this view's latest
  # move is known.
  defp move_page(socket, to, opts \\ []) do
    move = socket.assigns.moves + 1
    payload = %{to: to, move: move}
    payload = if opts[:replace], do: Map.put(payload, :replace, true), else: payload

    socket
    |> assign(:moves, move)
    |> push_event("navigate", payload)
  end

  # The address of the thread this screen picked (`PrismWeb.DesktopLive`'s
  # `thread_path/2`), a shared thread's as a workspace thread's, the
  # desktop's own before it shows one.
  defp shown_path(socket) do
    case socket.assigns.shown do
      nil -> PrismWeb.DesktopLive.path(socket.assigns.athanor_route)
      subject -> PrismWeb.DesktopLive.thread_path(socket.assigns.athanor_route, subject)
    end
  end

  # A workspace thread's arrangement, read through the layout tool the
  # first time the thread is shown, and again at a showing after a read
  # that failed: until one succeeds it places nothing and takes no
  # gesture.
  defp read_held(socket, "daily"), do: socket

  defp read_held(socket, thread) do
    if shared?(thread), do: socket, else: read_held_workspace(socket, thread)
  end

  defp read_held_workspace(socket, thread) do
    case Map.get(socket.assigns.arrangements, thread) do
      %{base: %{}} ->
        socket

      _unread ->
        held =
          case read_arrangement(socket, thread) do
            {:ok, read} -> %{arrangement: read.arrangement, base: read}
            {:error, _unread} -> %{arrangement: @unarranged, base: nil}
          end

        socket |> update(:arrangements, &Map.put(&1, thread, held)) |> entries()
    end
  end

  # What the canvas layer and the shell's decisions read, one entry per
  # thread in the list's order, the daily thread first and an archived
  # thread picked last: its subject (`id`), its title, the canvas it runs
  # (`tincture`) and the apps its arrangement places in the posture, none
  # for a thread whose arrangement is not read. Nil until the layout is
  # read.
  defp entries(%{assigns: %{document: nil}} = socket), do: assign(socket, :arrangement, nil)

  defp entries(socket) do
    %{document: document, posture: posture, daily_canvas: daily} = socket.assigns

    held = socket.assigns.arrangements

    workspace =
      for %{id: id, title: title, canvas: canvas} <- held_threads(socket.assigns) do
        apps =
          case Map.get(held, id) do
            %{arrangement: arrangement} -> posture_apps(arrangement, posture)
            nil -> []
          end

        %{id: id, title: title, tincture: canvas, apps: apps}
      end

    daily = %{
      id: "daily",
      title: @daily_title,
      tincture: daily,
      apps: posture_apps(document, posture)
    }

    assign(socket, :arrangement, [daily | workspace] ++ shared_entry(socket.assigns))
  end

  # The shared thread last picked under the person's seat, whose page its
  # canvas is (`open_page/2`): it places no app.
  defp shared_entry(%{shared: %{id: id, title: title}}),
    do: [%{id: id, title: title, tincture: nil, apps: [], shared: true}]

  defp shared_entry(_assigns), do: []

  # The thread a canvas frame is opened for, as its handshake carries it.
  defp thread_of(%{id: "daily"}), do: %{kind: "daily", id: "daily", title: @daily_title}

  defp thread_of(%{id: id, title: title}),
    do: %{kind: "workspace", id: id, title: handshake_title(title)}

  # A title as the canvas's handshake takes one (`Prima.TinctureWire`):
  # each control character dropped and cut at 120 code points; one left
  # empty is named for its kind.
  defp handshake_title(title) when is_binary(title) do
    fitted =
      title
      |> String.replace(~r/[\x{0}-\x{1F}\x{7F}-\x{9F}]/u, "")
      |> String.codepoints()
      |> Enum.take(@max_handshake_title)
      |> Enum.join()

    if fitted == "", do: @workspace_title, else: fitted
  end

  defp handshake_title(_none), do: @workspace_title

  # The visible canvas, as it now stands: a validation or a canvas frame
  # held for it is kept, unless the frame runs a tincture its thread no
  # longer runs, which is torn down with no call — a trial's
  # credential revoked and nothing activated; otherwise the shell decides
  # what to open. The system layer then draws the notice of the canvas
  # shown, if it fell back (`sync_notice/1`).
  defp show_canvas(socket), do: socket |> show_visible() |> sync_notice()

  defp show_visible(socket) do
    %{context: ctx, frames: frames} = socket.assigns

    case visible_entry(socket.assigns) do
      nil ->
        assign(socket, :showing, :none)

      %{id: id} = entry ->
        case Frames.get(frames, {:validation, id}) || Frames.get(frames, {:canvas, id}) do
          nil ->
            decide(socket, entry)

          %{key: key} = frame ->
            if runs?(socket, frame, entry),
              do: assign(socket, :showing, :canvas),
              else: socket |> frames(&Frames.discard(ctx, &1, key)) |> show_visible()
        end
    end
  end

  # A shared thread's page frame stands until a change of the page ends
  # its credential (`Sanctum.SharedThreads`): one revoked is let go, so
  # the page that stands now opens in its place. A store that does not
  # answer keeps it.
  defp runs?(socket, frame, %{shared: true}),
    do: binding(socket.assigns.context, frame) != {:error, :revoked}

  defp runs?(socket, %{reference: reference}, entry) do
    running = Prima.EntryRef.build("t", reference.publisher, reference.name)

    if Map.has_key?(socket.assigns.fallbacks, entry.id),
      do: running == Fallback.shipped_canvas(),
      else: running == entry.tincture
  end

  # What a canvas with no frame held opens: the shipped canvas, for one
  # fallen back; nothing for a tincture nobody installed; the fallback for
  # one installed as anything but a canvas; otherwise its versions decide,
  # whoever published it, whether its newest version is validated first
  # or its working version opens. The listing is read again first
  # (`reread_listing/1`), and every branch is decided against that one
  # read: what is installed, and as what, is the registry's now, never the
  # listing's from when the shell mounted. What earlier trials of the
  # canvas were started at a validation's end is forgotten.
  defp decide(socket, entry) do
    socket
    |> reread_listing()
    |> update(:trialled, &Map.delete(&1, entry.id))
    |> decide_canvas(entry)
  end

  defp decide_canvas(socket, %{shared: true} = entry), do: open_page(socket, entry)

  defp decide_canvas(socket, entry) do
    cond do
      MapSet.member?(socket.assigns.spent, entry.id) ->
        assign(socket, :showing, :canvas)

      Map.has_key?(socket.assigns.fallbacks, entry.id) ->
        open_shipped(socket, entry)

      card = Frames.resolve(entry.tincture, socket.assigns.canvases) ->
        versions(socket, entry, card)

      Frames.resolve(entry.tincture, socket.assigns.tinctures) ->
        enter_fallback(socket, :not_ready)

      true ->
        assign(socket, :showing, :none)
    end
  end

  # A shared thread's page, read through the person's seat
  # (`Aqua.thread_canvas/2`), drawn for every member whatever they
  # installed (`Prism.Frames.page_card/1`); a thread with no page shows
  # no canvas.
  defp open_page(socket, %{id: id, title: title}) do
    ctx = socket.assigns.context
    thread = %{kind: "shared", id: id, title: handshake_title(title)}

    with {:ok, page} <- Aqua.thread_canvas(ctx, id),
         {:ok, card} <- Frames.page_card(page) do
      socket
      |> frames(&Frames.open_thread(ctx, &1, thread, card))
      |> assign(:showing, :canvas)
    else
      _no_page -> assign(socket, :showing, :none)
    end
  end

  defp versions(socket, entry, card) do
    case Compendium.canvas_versions(socket.assigns.context, Frames.ref_of(card)) do
      {:ok, %{document: document}} ->
        if CanvasValidation.needed?(document, card.version),
          do: validate(socket, entry, card),
          else: open_working(socket, entry, card, document.working, :else_fallback)

      {:error, _refused} ->
        enter_fallback(socket, :not_ready)
    end
  end

  # The candidate's validation frame. Refused at its open, it holds no
  # credential and is torn down at once: the working version opens, or
  # the canvas shows the refusal.
  defp validate(socket, %{id: id} = entry, card) do
    ctx = socket.assigns.context
    socket = frames(socket, &CanvasValidation.open(ctx, &1, id, card))

    case Frames.get(socket.assigns.frames, {:validation, id}) do
      %{state: :refused, refusal: refusal} ->
        socket
        |> frames(&CanvasValidation.cancel(ctx, &1, id))
        |> show_working(entry, {:else_refuse, refusal})

      _validating ->
        assign(socket, :showing, :canvas)
    end
  end

  # A validation ended for `event`: its frame is torn down, `canvas.activate`
  # is called once unless the trial is abandoned (`CanvasValidation.conclude/5`),
  # and the shell goes on as the answer says.
  defp validation_ended(socket, subject, event) do
    %{context: ctx, frames: frames} = socket.assigns
    trial = trial(frames, subject)
    tried = trial && trial.version
    call = fn tool, args -> call_tool(socket, tool, args) end
    {later, next} = CanvasValidation.conclude(ctx, frames, subject, event, call)
    socket = put_frames(socket, later)

    case visible_entry(socket.assigns) do
      %{id: ^subject} = entry when next != :none ->
        socket
        |> after_activation(entry, next, tried)
        |> did_not_start(subject, event, trial)

      _another_or_none ->
        socket
    end
  end

  # A trial that ended other than ready, on the thread shown: the person is
  # told the version tried did not start, and what the thread's place
  # holds now (`shown/2`). Each canvas is named by the frame the shell
  # opened for it, the trial by its own, so a name and a version said
  # together are one canvas's. In a fallback the fallback's line says what
  # its place holds.
  defp did_not_start(socket, _subject, :ready, _trial), do: socket
  defp did_not_start(socket, _subject, _event, nil), do: socket

  defp did_not_start(socket, subject, _event, trial) do
    said = "#{named(trial)} did not start"

    line =
      if Map.has_key?(socket.assigns.fallbacks, subject) do
        said <> "."
      else
        case shown(socket.assigns.frames, subject) do
          {:showing, ^trial} ->
            nil

          {:showing, reference} ->
            "#{said}; showing #{named(reference)}"

          {:refused, reference} ->
            "#{said}. #{named(reference)} cannot be opened."

          :none ->
            said <> "."
        end
      end

    if line, do: put_flash(socket, :info, line), else: socket
  end

  defp named(%{name: name, version: version}), do: "#{name} #{version}"

  # What thread `subject`'s place holds, by the canvas frame held there and
  # that frame's reference: one showing, one refused, or none.
  defp shown(frames, subject) do
    case Frames.get(frames, {:canvas, subject}) do
      %{state: :refused, reference: reference} -> {:refused, reference}
      %{reference: reference} -> {:showing, reference}
      nil -> :none
    end
  end

  # The reference thread `subject`'s validation frame trials, while held.
  defp trial(frames, subject) do
    case Frames.get(frames, {:validation, subject}) do
      %{reference: reference} -> reference
      nil -> nil
    end
  end

  # The end of a validation is a moment the glass is to show the canvas,
  # so it compares again against the listing and the versions read now: a
  # newest version written meanwhile that needs validating
  # (`CanvasValidation.needed?/2`), and is neither the version just tried
  # nor one this path trialled since the canvas was last decided, is
  # validated in its turn; otherwise the working version opens. Each
  # version is trialled from here once per decision, so an outcome that
  # records nothing cannot loop.
  defp after_activation(socket, entry, {:show_working, fallback}, tried) do
    socket = reread_listing(socket)

    case Frames.resolve(entry.tincture, socket.assigns.canvases) do
      nil ->
        assign(socket, :showing, :none)

      card ->
        versions = Compendium.canvas_versions(socket.assigns.context, Frames.ref_of(card))
        trialled = Map.get(socket.assigns.trialled, entry.id, MapSet.new())

        if newer?(trialled, card, tried, versions),
          do:
            socket
            |> update(:trialled, &Map.put(&1, entry.id, MapSet.put(trialled, card.version)))
            |> validate(entry, card),
          else: working_of(socket, entry, card, versions, fallback)
    end
  end

  defp after_activation(socket, entry, {:refuse, refusal}, _tried),
    do: refuse_canvas(socket, entry, refusal)

  defp newer?(trialled, card, tried, {:ok, %{document: document}}) do
    card.version != tried and not MapSet.member?(trialled, card.version) and
      CanvasValidation.needed?(document, card.version)
  end

  defp newer?(_trialled, _card, _tried, {:error, _refused}), do: false

  # Read the canvas's versions again and open its working version, or,
  # without one, `fallback`: the fallback `not_validated`, or the canvas's
  # refusal.
  defp show_working(socket, entry, fallback) do
    case Frames.resolve(entry.tincture, socket.assigns.canvases) do
      nil ->
        assign(socket, :showing, :none)

      card ->
        versions = Compendium.canvas_versions(socket.assigns.context, Frames.ref_of(card))
        working_of(socket, entry, card, versions, fallback)
    end
  end

  defp working_of(socket, entry, card, {:ok, %{document: %{working: working}}}, fallback),
    do: open_working(socket, entry, card, working, fallback)

  defp working_of(socket, entry, card, {:error, _refused}, fallback),
    do: open_working(socket, entry, card, nil, fallback)

  defp open_working(socket, _entry, _card, nil, :else_fallback),
    do: enter_fallback(socket, :not_validated)

  defp open_working(socket, entry, _card, nil, {:else_refuse, refusal}),
    do: refuse_canvas(socket, entry, refusal)

  defp open_working(socket, entry, card, working, _fallback) do
    case card_at(socket.assigns.context, card, working) do
      {:ok, card} -> open_live(socket, entry, card)
      :error -> enter_fallback(socket, :not_ready)
    end
  end

  # The live canvas, opened unless a frame of this version is held already:
  # that frame, live or refused, stands, and nothing of it is read as this
  # open's answer. A frame of another version is let go with its
  # credential. A refusal at its own open falls it back (`not_ready`).
  defp open_live(socket, %{id: subject} = entry, %{version: version} = card) do
    if match?(
         %{reference: %{version: ^version}},
         Frames.get(socket.assigns.frames, {:canvas, subject})
       ) do
      assign(socket, :showing, :canvas)
    else
      ctx = socket.assigns.context

      socket =
        frames(socket, fn frames ->
          frames
          |> then(&Frames.discard(ctx, &1, {:canvas, subject}))
          |> then(&Frames.open_thread(ctx, &1, thread_of(entry), card))
        end)

      case Frames.get(socket.assigns.frames, {:canvas, subject}) do
        %{state: :refused} ->
          enter_fallback(socket, :not_ready)

        # Opened: shown, with its ready deadline armed (`ready_deadlines/2`),
        # or frozen behind a full frame, with none until it is shown. Or
        # opened frozen and dropped when its suspension could not be
        # recorded: no frame is held, and the canvas is drawn empty.
        _opened_or_dropped ->
          assign(socket, :showing, :canvas)
      end
    end
  end

  # The canvas shows its refusal, never the fallback, held as it is.
  defp refuse_canvas(socket, entry, refusal) do
    card =
      Frames.resolve(entry.tincture, socket.assigns.canvases) ||
        Frames.resolve(entry.tincture, socket.assigns.tinctures)

    case card do
      nil ->
        assign(socket, :showing, :none)

      card ->
        socket
        |> assign(:frames, Frames.refuse_canvas(socket.assigns.frames, entry.id, card, refusal))
        |> assign(:showing, :canvas)
    end
  end

  # The listed card at `version`: the listed one, or that version's own
  # manifest read from its entry row.
  defp card_at(_ctx, %{version: version} = card, version), do: {:ok, card}

  defp card_at(ctx, card, version) do
    ref = Prima.EntryRef.build("t", card.publisher, card.name, version)

    with {:ok, %{"manifest" => stored}} <- Compendium.inspect_entry(ctx, ref),
         {:ok, manifest} <- Prima.Manifest.decode_strict(stored) do
      {:ok, %{card | version: version, manifest: manifest} |> version_chrome(ctx, version)}
    else
      _unreadable -> :error
    end
  end

  # A card at another version wears that version's chrome, read from its
  # own files.
  defp version_chrome(%{segments: [_ | _] = segments} = card, ctx, version) do
    segments = List.replace_at(segments, -1, version)

    %{
      card
      | segments: segments,
        chrome: Prism.TinctureRegistry.chrome(ctx, card.manifest, segments)
    }
  end

  defp version_chrome(card, _ctx, _version), do: Map.put(card, :chrome, nil)

  # The fallback's shipped canvas, on this glass alone: the newest version
  # the install media ships, opened live with no validation and no write.
  # One that cannot be read leaves the place empty beside the notice.
  defp open_shipped(socket, entry) do
    ctx = socket.assigns.context
    name = shipped_name()

    with {:ok, [version | _older]} <- Compendium.shipped_versions(ctx.instance, "t", name),
         {:ok, card} <- shipped_card(socket, name, version) do
      open_live(socket, entry, card)
    else
      _unavailable ->
        Logger.info("[ShellLive] the shipped canvas could not be read for #{ctx.athanor_id}")
        assign(socket, :showing, :none)
    end
  end

  defp shipped_name do
    {:ok, %Prima.EntryRef{name: name}} = Prima.EntryRef.parse(Fallback.shipped_canvas())
    name
  end

  defp shipped_card(socket, name, version) do
    base =
      Frames.resolve(Fallback.shipped_canvas(), socket.assigns.canvases) ||
        %{
          id: Fallback.shipped_canvas(),
          publisher: Prima.EntryPath.default_publisher(),
          name: name,
          version: nil,
          manifest: nil,
          entry: nil
        }

    card_at(socket.assigns.context, base, version)
  end

  # ---- switching -------------------------------------------------------------

  # The thread a switch names, with the view that names it: the daily
  # thread, a workspace or a shared thread by its id, or the one before
  # or after the pick in the list of threads, nothing past either end and
  # nothing from a pick that list does not hold, a shared or an archived
  # thread. A workspace thread, named or the one a direction reaches, is
  # shown only as the lookup finds it (`looked_up/3`), and a shared thread
  # only as the person's own seat reads it (`seated/2`). A refusal to
  # tell the person is `{:refused, sentence}`.
  defp switch_target(%{assigns: %{arrangement: nil}} = socket, _params), do: {socket, nil}

  defp switch_target(socket, %{"canvas" => "daily"}), do: {socket, "daily"}

  defp switch_target(socket, %{"canvas" => id}) when is_binary(id) do
    if shared?(id), do: seated(socket, id), else: looked_up(socket, id, :named)
  end

  defp switch_target(%{assigns: %{threads: threads, shown: pick}} = socket, %{
         "direction" => direction
       })
       when direction in ["previous", "next"] do
    ids = ["daily" | Enum.map(threads || [], & &1.id)]
    step = if direction == "next", do: 1, else: -1

    case Enum.find_index(ids, &(&1 == pick)) do
      nil -> {socket, nil}
      index when index + step < 0 -> {socket, nil}
      index -> walked(socket, Enum.at(ids, index + step))
    end
  end

  defp switch_target(socket, _params), do: {socket, nil}

  defp walked(socket, "daily"), do: {socket, "daily"}
  defp walked(socket, nil), do: {socket, nil}
  defp walked(socket, id), do: looked_up(socket, id, :walked)

  # A workspace thread read by its id under the person's context
  # (`Aqua.workspace_thread/2`), never taken from the list as held: one
  # found as this view holds it is shown; one archived and named is held
  # beside the list (`archived`), out of the walk of the keys and the
  # swipe, and shown; one found otherwise, new to the list, with another
  # title or canvas, or archived and reached by a direction, has the list
  # read whole again (`read_threads/1`) and is shown from it; one of
  # another athanor, of another CYFR or of no thread is shown nowhere and
  # leaves the list if it held it.
  defp looked_up(socket, id, how) do
    %{threads: threads, archived: archived} = socket.assigns
    held = Enum.find(threads, &(&1.id == id)) || Map.get(archived, id)

    case Aqua.workspace_thread(socket.assigns.context, id) do
      {:ok, ^held} ->
        {socket, id}

      {:ok, %{archived: true} = thread} when how == :named ->
        {socket |> update(:archived, &Map.put(&1, id, thread)) |> read_threads() |> entries(), id}

      {:ok, _new_or_changed} ->
        socket = socket |> read_threads() |> entries()
        {socket, if(Enum.any?(socket.assigns.threads, &(&1.id == id)), do: id)}

      {:error, :not_found} when held != nil ->
        {socket |> drop_thread(id) |> entries() |> place(), nil}

      {:error, _not_shown} ->
        {socket, nil}
    end
  end

  # A shared thread read under the person's own seat each time it is
  # asked (`Sanctum.SharedThreads.get/3`), never as a list held it: an
  # open one is picked; a closed one is refused in Chat's words; one they
  # hold no seat in, or no thread, answers as a missing workspace thread.
  defp seated(socket, id) do
    %{instance: instance, user_id: user_id} = socket.assigns.context

    case Sanctum.SharedThreads.get(instance, user_id, id) do
      {:ok, %{status: "active"} = thread} ->
        title = PrismWeb.SharedThreadLive.title(thread)
        {socket |> assign(:shared, %{id: id, title: title}) |> entries(), id}

      {:ok, _closed} ->
        {socket, {:refused, "That thread has been archived."}}

      {:error, _unseated} ->
        {socket, nil}
    end
  end

  # The address the page opened at shows the screen's first thread, which
  # it came to from no other.
  defp first_shown(socket, %{"first" => true}), do: assign(socket, :previous, nil)
  defp first_shown(socket, _params), do: socket

  defp switch_canvas({socket, nil}), do: socket

  defp switch_canvas({socket, {:refused, sentence}}), do: put_flash(socket, :error, sentence)

  # The thread picked, named again, is placed as it now stands, so a
  # canvas it runs since it was drawn opens at once. A pick of the canvas
  # drawn now moves the pick alone.
  defp switch_canvas({socket, subject}) do
    %{context: ctx, frames: frames, shown: pick} = socket.assigns
    leaving = Frames.visible_canvas(frames)

    cond do
      subject == pick ->
        place(socket)

      subject == leaving ->
        show_subject(socket, subject)

      true ->
        socket
        |> frames(&CanvasValidation.cancel(ctx, &1, leaving))
        |> read_held(subject)
        |> drop_outdated(subject)
        |> show_subject(subject)
    end
  end

  # A canvas held from an earlier showing runs the version it opened with.
  # Showing it again compares that with its versions now: a newer version
  # to validate, or another working version, lets the held frame go with
  # its credential, so the canvas is decided again (`decide/2`) as a canvas
  # with no frame held is. A canvas fallen back keeps the shipped canvas.
  defp drop_outdated(socket, subject) do
    %{context: ctx, frames: frames, arrangement: arrangement} = socket.assigns

    with false <- Map.has_key?(socket.assigns.fallbacks, subject),
         %{tincture: tincture} <- Enum.find(arrangement || [], &(&1.id == subject)),
         %{reference: %{version: held}} <- Frames.get(frames, {:canvas, subject}) do
      socket = reread_listing(socket)
      card = Frames.resolve(tincture, socket.assigns.canvases)

      if card && outdated?(ctx, card, held),
        do: frames(socket, &Frames.discard(ctx, &1, {:canvas, subject})),
        else: socket
    else
      _not_held -> socket
    end
  end

  # The canvas on screen, once the version CYFR ships of it is taken, from
  # any page or screen: decided against its versions beside the frame it
  # stands in, which `open_live/3` replaces when the new version opens and
  # which stays when it does not start. A version written any other way,
  # Aqua's among them, waits until the thread is next shown
  # (`drop_outdated/2`), so it never takes a page the person writes in.
  defp take_shipped(socket) do
    %{context: ctx, frames: frames, fallbacks: fallbacks, canvases: canvases} = socket.assigns

    with %{id: id, tincture: tincture} = entry <- visible_entry(socket.assigns),
         false <- Map.has_key?(fallbacks, id),
         nil <- Frames.get(frames, {:validation, id}),
         %{reference: %{version: held}} <- Frames.get(frames, {:canvas, id}),
         %{version: version} = card when version != held <- Frames.resolve(tincture, canvases),
         true <- card.publisher == Prima.EntryPath.default_publisher(),
         {:ok, [^version | _older]} <-
           Compendium.shipped_versions(ctx.instance, "t", card.name),
         true <- outdated?(ctx, card, held) do
      versions(socket, entry, card)
    else
      _current_or_not_shipped -> socket
    end
  end

  defp outdated?(ctx, card, held) do
    case Compendium.canvas_versions(ctx, Frames.ref_of(card)) do
      {:ok, %{document: document}} ->
        CanvasValidation.needed?(document, card.version) or document.working != held

      {:error, _unreadable} ->
        false
    end
  end

  # ---- the list of threads --------------------------------------------------

  # The list of threads and the daily thread's canvas, read whole, as
  # every layout read taken reads them: a thread no longer listed leaves
  # with its frames (`drop_thread/2`), and one whose canvas changed lets
  # its frame go and its fallback end (`let_canvas_go/2`). A publication
  # that keeps each thread's canvas and only arranges keeps every
  # fallback, so saving a gesture never opens the canvas that failed
  # again. A read that fails keeps what this view holds.
  defp read_threads(socket) do
    ctx = socket.assigns.context
    before = running(socket.assigns)

    socket =
      case Aqua.thread_canvas(ctx, :daily) do
        {:ok, canvas} -> assign(socket, :daily_canvas, canvas)
        {:error, _unread} -> socket
      end

    socket =
      case Aqua.workspace_threads(ctx) do
        {:ok, threads} ->
          socket
          |> assign(:threads, threads)
          |> update(:archived, &Map.drop(&1, Enum.map(threads, fn t -> t.id end)))

        {:error, _unread} ->
          update(socket, :threads, &(&1 || []))
      end

    now = running(socket.assigns)

    Enum.reduce(before, socket, fn {subject, canvas}, socket ->
      case Map.fetch(now, subject) do
        {:ok, ^canvas} -> socket
        {:ok, _another} -> let_canvas_go(socket, subject)
        :error -> drop_thread(socket, subject)
      end
    end)
  end

  # The canvas each thread runs, by subject, an archived thread picked
  # among them, so a read of the list keeps it.
  defp running(%{daily_canvas: daily} = assigns),
    do: assigns |> held_threads() |> Map.new(&{&1.id, &1.canvas}) |> Map.put("daily", daily)

  # The workspace threads this view holds: the list, then each archived
  # thread picked, which never joins it.
  defp held_threads(%{threads: threads, archived: archived}),
    do: List.wrap(threads) ++ Map.values(archived)

  # A workspace thread the list announced, new, active, renamed, given
  # another canvas, archived or gone: the list is read whole again, so its
  # order is the store's, latest activity first, as a shell opened now
  # draws it. Before the list is first read nothing is announced to it.
  defp thread_announced(%{assigns: %{threads: nil}} = socket), do: socket
  defp thread_announced(socket), do: socket |> read_threads() |> entries() |> place()

  # Thread `subject` runs another canvas: its canvas's frame and a trial
  # of it are let go with their credentials, and its fallback ends, so the
  # canvas it runs now is decided as the thread is next shown. Its apps
  # stay.
  defp let_canvas_go(socket, subject) do
    ctx = socket.assigns.context

    socket
    |> update(:fallbacks, &Map.delete(&1, subject))
    |> update(:spent, &MapSet.delete(&1, subject))
    |> frames(fn frames ->
      frames
      |> then(&CanvasValidation.cancel(ctx, &1, subject))
      |> then(&Frames.discard(ctx, &1, {:canvas, subject}))
    end)
  end

  # Thread `thread` left the list: every frame of it ends with its
  # credential, and its fallback, its arrangement and the gestures
  # waiting on it are let go. The daily thread is shown in its place when
  # it was shown (`arrange/1`).
  defp drop_thread(socket, thread) do
    socket
    |> update(:threads, &Enum.reject(&1 || [], fn t -> t.id == thread end))
    |> update(:archived, &Map.delete(&1, thread))
    |> update(:fallbacks, &Map.delete(&1, thread))
    |> update(:spent, &MapSet.delete(&1, thread))
    |> update(:arrangements, &Map.delete(&1, thread))
    |> forget_pending(thread)
    |> frames(&Frames.discard_thread(socket.assigns.context, &1, thread))
  end

  # A shared thread `id` changed: as the pick or `previous`, read again
  # under the person's seat. One no longer seated or closed is let go: as
  # `previous` it is forgotten; as the pick, `previous` is picked in its
  # place when it still stands, else the daily thread, and neither names
  # it after. One that stands, as the pick, has its canvas shown as it now
  # stands (`show_canvas/1`), so a page placed since is drawn, and one
  # placed over the page drawn replaces it. A read the store does not
  # answer keeps it.
  defp seat_changed(%{assigns: %{shown: pick, previous: previous}} = socket, id)
       when id in [pick, previous] do
    %{instance: instance, user_id: user_id} = socket.assigns.context

    case Sanctum.SharedThreads.get(instance, user_id, id) do
      {:ok, %{status: "active"}} -> if id == pick, do: show_canvas(socket), else: socket
      {:error, {:unavailable, _what}} -> socket
      _closed_or_unseated -> unseat(socket, id)
    end
  end

  defp seat_changed(socket, _id), do: socket

  # Any change of a thread the person sits in may move the one name of
  # the shared thread last picked (`Sanctum.SharedThreads.get/3`'s
  # `name`): its own rename, or another of their chats taking its title.
  # A name that moved is held, and the page's frame, whose handshake
  # carries the name once, is let go, so the page opens again under it
  # when shown.
  defp renamed(%{assigns: %{shared: %{id: id, title: title}}} = socket) do
    %{instance: instance, user_id: user_id} = socket.assigns.context

    with {:ok, %{status: "active"} = thread} <- Sanctum.SharedThreads.get(instance, user_id, id),
         name when name != title <- PrismWeb.SharedThreadLive.title(thread) do
      socket = socket |> assign(:shared, %{id: id, title: name}) |> let_canvas_go(id) |> entries()
      if socket.assigns.shown == id, do: show_canvas(socket), else: socket
    else
      _same_or_closed -> socket
    end
  end

  defp renamed(socket), do: socket

  defp unseat(%{assigns: %{shown: id, previous: previous}} = socket, id) do
    {socket, back} =
      case previous && switch_target(socket, %{"canvas" => previous}) do
        {socket, back} when is_binary(back) -> {socket, back}
        {socket, _refused} -> {socket, "daily"}
        nil -> {socket, "daily"}
      end

    {socket, back} |> switch_canvas() |> assign(:previous, nil)
  end

  defp unseat(socket, _previous), do: assign(socket, :previous, nil)

  # ---- the fallback ----------------------------------------------------------

  # The visible canvas falls back (`Prism.Fallback`): its frame, and a
  # validation of it, are discarded with their credentials, and the
  # shipped canvas opens in its place.
  # Every app, every other canvas and the assistant stay as they are. A
  # canvas already fallen back stays so: a second death, or the shipped
  # canvas failing in turn, changes nothing.
  defp enter_fallback(socket, reason) do
    case visible_entry(socket.assigns) do
      %{id: id} = entry ->
        if Map.has_key?(socket.assigns.fallbacks, id),
          do: socket,
          else: fall_back(socket, entry, reason)

      nil ->
        socket
    end
  end

  defp fall_back(socket, %{id: subject} = entry, reason) do
    ctx = socket.assigns.context
    {notice_id, socket} = next_prompt_id(socket, "fallback")

    fallback =
      Fallback.enter(reason, %{
        canvas: subject,
        tincture: entry.tincture,
        kept: kept(socket, entry)
      })

    socket
    |> update(:fallbacks, &Map.put(&1, subject, %{id: notice_id, fallback: fallback}))
    |> frames(fn frames ->
      frames
      |> then(&CanvasValidation.cancel(ctx, &1, subject))
      |> then(&Frames.discard(ctx, &1, {:canvas, subject}))
    end)
    |> show_canvas()
  end

  # The version the canvas's versions document keeps, read as it falls
  # back; none when it cannot be read.
  defp kept(socket, entry) do
    with %{} = card <- Frames.resolve(entry.tincture, socket.assigns.canvases),
         {:ok, %{document: %{kept: kept}}} <-
           Compendium.canvas_versions(socket.assigns.context, Frames.ref_of(card)) do
      kept
    else
      _none -> nil
    end
  end

  # A way back chosen on the notice: the fallback ends, its shipped frame
  # is discarded, and the thread's canvas is decided again as it
  # stands — the kept version, once restored, is its working one.
  defp leave_fallback(socket, subject) do
    socket
    |> update(:fallbacks, &Map.delete(&1, subject))
    |> update(:spent, &MapSet.delete(&1, subject))
    |> frames(&Frames.discard(socket.assigns.context, &1, {:canvas, subject}))
    |> show_canvas()
  end

  # The shipped canvas in a fallback's place died in turn: its frame is
  # torn down with its credential and renewal, the fallback and its line
  # stand, and nothing opens in the canvas's place again until the person
  # tries again, so a canvas that keeps dying never loops.
  defp spend(socket, subject), do: update(socket, :spent, &MapSet.put(&1, subject))

  # What the fallback's place holds, as its line says it: the shipped
  # canvas showing, or nothing.
  defp standard({:showing, _reference}), do: :showing
  defp standard(_refused_or_none), do: :none

  # The canvas fallen back whose notice is `notice_id`, if any.
  defp fallen_back(fallbacks, notice_id) do
    Enum.find_value(fallbacks, fn
      {subject, %{id: ^notice_id}} -> subject
      _other -> nil
    end)
  end

  # The system layer draws the notice of the canvas the glass shows, if it
  # fell back, and none otherwise; it is told only when that changes.
  defp sync_notice(socket) do
    notice =
      with %{id: id} <- visible_entry(socket.assigns),
           %{} = fallback <- Map.get(socket.assigns.fallbacks, id) do
        Map.put(fallback, :standard, standard(shown(socket.assigns.frames, id)))
      else
        _none -> nil
      end

    if notice == socket.assigns.noticed do
      socket
    else
      send_update(PrismWeb.SystemLayer,
        id: PrismWeb.SystemLayer.desktop_layer_id(),
        notice: notice
      )

      assign(socket, :noticed, notice)
    end
  end

  # ============================================================================
  # System layer prompts
  # ============================================================================

  defp show_prompt(prompt),
    do:
      send_update(PrismWeb.SystemLayer,
        id: PrismWeb.SystemLayer.desktop_layer_id(),
        prompt: prompt
      )

  defp withdraw_prompt(prompt_id),
    do:
      send_update(PrismWeb.SystemLayer,
        id: PrismWeb.SystemLayer.desktop_layer_id(),
        withdraw: prompt_id
      )

  defp next_prompt_id(socket, kind) do
    seq = socket.assigns.prompt_seq + 1
    {"#{kind}-#{seq}", assign(socket, :prompt_seq, seq)}
  end

  # A Dashboard page drawn over the desktop covers it (`covered`, told by
  # the desktop's hook as `page_shown`): its layer then draws none of the
  # prompts a frame can raise, a frame's credential entry or request, so
  # nothing of a frame's stands modal over the page's own asks.
  # An app keeps running under the page and its bridge forwards a verb
  # without the person's input, so the rule is the layer's, and none of
  # the desktop's handlers decides it.
  # Whether the page's address, at the desktop's join and after each move,
  # is a Dashboard page's: anything but the desktop's own addresses
  # (`PrismWeb.DesktopLive.own?/1`, the router's answer). A join that names
  # none, as a test's, is the desktop's own.
  defp covered_at?(path) when is_binary(path), do: not PrismWeb.DesktopLive.own?(path)

  defp covered_at?(_path), do: false

  defp closed(socket, id, outcome) do
    %{fallbacks: fallbacks, credential_prompts: credentials} = socket.assigns

    cond do
      request = request_of(socket, id) ->
        request_closed(socket, request, outcome)

      subject = fallen_back(fallbacks, id) ->
        case outcome do
          {:confirmed, offer} when offer in [:retry, :kept] -> leave_fallback(socket, subject)
          _other -> socket
        end

      Map.has_key?(credentials, id) ->
        credential_closed(socket, id, Map.fetch!(credentials, id), outcome)

      true ->
        socket
    end
  end

  # The frame is told only that its prompt closed and whether an entry was
  # saved. A refused confirmation leaves the prompt open for the person to
  # try again or dismiss, so it closes nothing; one that was never drawn
  # closes it unsaved.
  defp credential_closed(socket, _id, _frame_id, {:refused, reason})
       when reason != :invalid_prompt,
       do: socket

  defp credential_closed(socket, id, frame_id, outcome) do
    socket = update(socket, :credential_prompts, &Map.delete(&1, id))

    if Enum.any?(Frames.list(socket.assigns.frames), &(&1.id == frame_id)),
      do:
        push_event(socket, "frame_credential", %{frame: frame_id, saved: outcome == :confirmed}),
      else: socket
  end

  defp load_tinctures(socket), do: socket |> read_listing() |> follow_listing()

  # The listing read again for a decision. A read that changes what
  # `installed` carries is pushed to every held canvas frame, as
  # `follow_listing/1` pushes it; nothing is placed.
  defp reread_listing(socket), do: socket |> read_listing() |> tell_changed()

  # Every held canvas frame is told what it may open, when that changed
  # for a held canvas since it was last told (`push_installed/2` keeps what
  # each canvas was told). A canvas not told yet is told at its handshake.
  defp tell_changed(socket) do
    told = socket.assigns.told
    now = Map.take(to_tell(socket), Map.keys(told))

    if now == Map.take(told, Map.keys(now)),
      do: socket,
      else: push_installed(socket, canvas_frame_ids(socket.assigns.frames))
  end

  # What `installed` tells each held canvas frame, by canvas.
  defp to_tell(socket) do
    for %{key: key} <- Frames.list(socket.assigns.frames),
        Frames.canvas_key?(key),
        canvas = Frames.canvas_of(key),
        into: %{},
        do: {canvas, installed(socket, canvas)}
  end

  # The listing, read once: every card the registry lists, the canvases
  # split from the tinctures the picker lists. It places nothing.
  defp read_listing(socket) do
    ctx = socket.assigns.context

    # Use the cached registry, which scans lazily and follows tincture
    # change notifications. The refresh button forces a rescan.
    cards = Enum.map(Prism.TinctureRegistry.list_tinctures(ctx), &card(ctx, &1))

    # A canvas is opened by the shell for a thread, never launched or
    # listed for the picker.
    {canvases, tinctures} = Enum.split_with(cards, &Frames.canvas?/1)

    # Clamp focused_index if the list shrank, reset preview cursor.
    focused = min(socket.assigns.focused_index || 0, max(length(tinctures) - 1, 0))

    # Every read after this view's first marks what it newly lists
    # (`arrived/2`), whichever reader sees an arrival first.
    before = socket.assigns.listed && MapSet.new(socket.assigns.tinctures, & &1.id)

    socket =
      socket
      |> assign(:tinctures, tinctures)
      |> assign(:canvases, canvases)
      |> assign(:focused_index, focused)
      |> assign(:current_preview_index, 0)
      |> assign(:listed, true)

    # Every read after the first also reads what the dock tells of a newer
    # version of the person's canvas, which the first read's caller does
    # (`PrismWeb.ShellLive.Waiting.start/1`).
    if before,
      do: socket |> arrived(before) |> PrismWeb.ShellLive.Waiting.canvas(),
      else: socket
  end

  # The card of a tincture the registry lists. Its id is its versionless
  # reference, so two publishers' tinctures of one name are two cards.
  defp card(ctx, t) do
    ref = Frames.ref_of(t)

    card = %{
      id: ref,
      name: t.name,
      publisher: t.publisher,
      athanor_id: t.athanor_id,
      version: t.version,
      title: t.title,
      tagline: t.tagline,
      icon: t.icon,
      icon_emoji: emoji_from_hint(t.icon),
      entry: t.entry,
      manifest: t.manifest,
      chrome: Map.get(t, :chrome),
      segments: Map.get(t, :segments)
    }

    media = media_base(ctx, card)

    Map.merge(card, %{
      icon_url: media_url(media, t.media_icon),
      preview_urls: t.media_previews |> Enum.map(&media_url(media, &1)) |> Enum.reject(&is_nil/1)
    })
  end

  # A frame whose tincture the registry no longer lists is discarded with
  # its credential, the thread shown is placed again against the new
  # listing, and every canvas frame is sent what it may open when that
  # changed.
  defp follow_listing(socket) do
    %{context: ctx} = socket.assigns

    socket
    |> frames(&Frames.prune(ctx, &1, cards(socket)))
    |> place()
  end

  # The picker is for when no canvas runs: a thread whose canvas is not
  # installed, or a layout that could not be read. It is under an active
  # full frame like everything else.
  defp picker?(%{frames: frames, showing: showing}) do
    Frames.active(frames) == nil and showing == :none
  end

  # The canvas the thread shown names when it is not installed, by its
  # name, and its publisher's beside it unless that is the default; nil
  # when it is installed, the thread names none or no thread is shown.
  defp missing_canvas(assigns) do
    with %{tincture: ref} when is_binary(ref) <- visible_entry(assigns),
         nil <- Frames.resolve(ref, assigns.canvases),
         nil <- Frames.resolve(ref, assigns.tinctures),
         {:ok, %Prima.EntryRef{namespace: publisher, name: name}} <- Prima.EntryRef.parse(ref) do
      if publisher == Prima.EntryPath.default_publisher(),
        do: name,
        else: "#{name} by #{publisher}"
    else
      _installed_or_none -> nil
    end
  end

  defp prompting?(%{credential_prompts: credentials}), do: credentials != %{}

  # Where a card's icon and previews are read from: the version's files
  # under the person's asset credential. A digest or credential that
  # cannot be had shows no images, never a URL with anything else in it.
  defp media_base(ctx, card) do
    with {:ok, digest} <- Frames.version_digest(ctx, card),
         {:ok, %{credential: credential}} <- TinctureAuth.mint_asset_credential(ctx, digest) do
      {credential, card}
    else
      {:error, _reason} -> :none
    end
  end

  # Only image paths the serve gate would answer: the fast reject and the
  # server-side validators read one rule map
  # (`Compendium.tincture_asset_rules/0`).
  defp media_url(:none, _path), do: nil

  defp media_url(base, path) when is_binary(path) and path != "" do
    if safe_asset_path?(path), do: served_url(base, String.split(path, "/"))
  end

  defp media_url(_base, _path), do: nil

  defp served_url({credential, card}, segments),
    do: Frames.asset_path(credential, card, segments)

  defp safe_asset_path?(path) do
    ext = path |> Path.extname() |> String.downcase()

    Prima.PathSafety.validate_relative_path(path) == :ok and
      ext in Compendium.tincture_asset_rules().image_extensions
  end

  defp emoji_from_hint(hint) when is_binary(hint) do
    if Regex.match?(~r/\p{Extended_Pictographic}/u, hint), do: hint, else: nil
  end

  defp emoji_from_hint(_), do: nil

  # Every prompt the shell shows is its own: the fallback's notice,
  # a credential entry, a frame's request.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_report(id, outcome, socket) when is_binary(id),
    do: {:noreply, closed(socket, id, outcome)}

  def system_layer_report(_id, _outcome, _socket), do: :pass

  # The browser view of a thread says whether it has anything to show:
  # its window is drawn around it only then.
  @impl true
  def handle_info({:browser_shown, thread, shown}, socket)
      when is_binary(thread) and is_boolean(shown),
      do: {:noreply, update(socket, :browser_shown, &Map.put(&1, thread, shown))}

  # Aqua's panel reports in once connected: a desktop's `settings` of
  # `aqua`, `chat` or `threads` opens it.
  def handle_info({:aqua_panel, pid}, socket) when is_pid(pid) do
    send(pid, {:covered, socket.assigns.covered})
    if subject = socket.assigns.shown, do: send(pid, {:shown, subject})
    {:noreply, assign(socket, :aqua_panel, pid)}
  end

  # Aqua's panel picks a thread, `daily`, a workspace thread's id or a
  # shared thread's, on the person's press or for Aqua's turn: shown as
  # the lookup admits it, and the page moves to its address. This screen
  # alone moves. The thread already picked, asked while a page covers its
  # canvas, moves the page to its address too, which closes the page
  # (`shown_asked/2`). Aqua may also name `previous`, the pick before the
  # one shown, held in this view alone and picked as the lookup still
  # admits it; a screen that showed none stays. A pick the lookup refuses
  # is answered with the thread this screen shows (`{:shown, subject}`),
  # so the panel lets go of the pick it held waiting.
  def handle_info({:show_thread, "previous"}, socket) do
    case socket.assigns.previous do
      nil -> {:noreply, socket}
      subject -> {:noreply, shown_asked(socket, subject)}
    end
  end

  def handle_info({:show_thread, subject}, socket) when is_binary(subject),
    do: {:noreply, socket |> shown_asked(subject) |> answer_unshown(subject)}

  # A page a turn of Aqua's opened for the person through the pane and
  # Aqua's panel (`{:open_page, href}`, the Schedules form it filled): it
  # opens over the canvas as any of Prism's pages does.
  def handle_info({:open_page, href}, socket) when is_binary(href),
    do: {:noreply, move_page(socket, href)}

  def handle_info({:deliver, tag, message}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &handle_info(message, &1))

  def handle_info({:request_expired, id}, socket), do: {:noreply, request_expired(socket, id)}

  def handle_info({:report_component, :submitted}, socket) do
    {:noreply, put_flash(socket, :info, "Report submitted. Thanks.")}
  end

  # The canvas read the layout for the posture the client reported. While
  # gestures wait to be written to the daily thread's arrangement, this
  # view keeps the layout as it holds it, and their write meets any newer
  # revision (`write_layout/2`). A read of the revision this view last
  # read or wrote, its own write announced among them, changes nothing it
  # holds. Any other read is taken, with the list of threads read again
  # (`read_threads/1`), then the thread shown is placed in the posture.
  def handle_info({PrismWeb.CanvasLive, :layout, posture, read}, socket) do
    %{layout_base: layout} = socket.assigns

    own =
      layout != nil and layout.revision == read.revision and layout.digest == read.digest

    socket =
      if gestures_wait?(socket, "daily") or own,
        do: socket,
        else:
          socket
          |> assign(layout_base: base(read), document: read.document)
          |> read_threads()

    {:noreply, socket |> assign(:posture, posture) |> entries() |> place()}
  end

  # The first gesture not yet written waited its window: the layout is
  # written now, with every gesture made since.
  def handle_info(:write_layout, socket) do
    {:noreply, socket |> assign(:write_timer, nil) |> write_layout(1)}
  end

  # The layout could not be read. At mount, with no canvas known, the
  # picker is drawn until a read succeeds; otherwise the glass keeps what
  # it shows, and a layout change waits for a read that succeeds.
  def handle_info({PrismWeb.CanvasLive, :layout_unavailable}, socket) do
    if socket.assigns.showing == :pending,
      do: {:noreply, assign(socket, :showing, :none)},
      else: {:noreply, socket}
  end

  # The person's zone moved on another of their screens: the day this
  # screen says is the person's one day, so its canvases are told it.
  def handle_info(%Cyfr.Bus.ReadingChanged{user_id: user_id, time_zone: zone}, socket) do
    %{context: %{user_id: own}, appearance: appearance} = socket.assigns

    if user_id == own and appearance["time_zone"] != zone and
         Prima.TinctureWire.time_zone?(zone) do
      appearance = Map.put(appearance, "time_zone", zone)

      {:noreply,
       socket
       |> update(:report, &Map.put(&1, "time_zone", zone))
       |> assign(:appearance, appearance)
       |> push_event("canvas_appearance", %{appearance: appearance})}
    else
      {:noreply, socket}
    end
  end

  # The person changed, on any of their screens, how Prism shows itself.
  def handle_info(%Cyfr.Bus.LayoutPublished{user_id: user_id, kind: :prefs}, socket) do
    if user_id == socket.assigns.context.user_id,
      do:
        {:noreply,
         socket
         |> load_prefs()
         |> appear()
         |> then(&push_event(&1, "theme", %{theme: &1.assigns.theme}))},
      else: {:noreply, socket}
  end

  # The person's layout was published — through the layout tool's edit, by
  # the CLI, the API, a glass paired with them or the assistant: read it
  # again. The change is applied only once that read succeeds
  # (`read_threads/1`).
  def handle_info(%Cyfr.Bus.LayoutPublished{user_id: user_id, thread: nil}, socket) do
    if user_id == socket.assigns.context.user_id do
      send_update(PrismWeb.CanvasLive, id: "canvas", reload: true)
      {:noreply, PrismWeb.ShellLive.Waiting.canvas(socket)}
    else
      {:noreply, socket}
    end
  end

  # A workspace thread's arrangement was published: read again when this
  # view holds it and no gesture waits to be written to it, whose write
  # meets any newer revision. A read of the revision this view holds, its
  # own write announced among them, changes nothing.
  def handle_info(%Cyfr.Bus.LayoutPublished{user_id: user_id, thread: thread}, socket) do
    with true <- user_id == socket.assigns.context.user_id,
         false <- gestures_wait?(socket, thread),
         %{base: %{revision: held}} <- Map.get(socket.assigns.arrangements, thread),
         {:ok, %{revision: revision} = read} when revision != held <-
           read_arrangement(socket, thread) do
      {:noreply,
       socket
       |> update(
         :arrangements,
         &Map.put(&1, thread, %{arrangement: read.arrangement, base: read})
       )
       |> entries()
       |> place()}
    else
      _unheld_waiting_or_same -> {:noreply, socket}
    end
  end

  # A thread of the person's list was announced: a workspace thread, or
  # one that left the list, has the list read whole again
  # (`thread_announced/1`), and the address follows when the thread shown
  # left it.
  def handle_info(%Cyfr.Bus.ThreadListed{kind: :workspace}, socket),
    do: {:noreply, news(socket, &thread_announced/1)}

  # A thread gone: an archived thread picked goes with it.
  def handle_info(%Cyfr.Bus.ThreadListed{kind: :removed, id: id}, socket) do
    socket = update(socket, :archived, &Map.delete(&1, id))
    {:noreply, news(socket, &thread_announced/1)}
  end

  # A shared thread the person sat in changed (`:changed`: its title, its
  # status or its people): a shared pick or `previous` is read again under
  # their seat, and one no longer seated or closed is let go
  # (`seat_changed/2`), the address following the pick; the shared thread
  # last picked follows its name (`renamed/1`).
  # What is shared with the person is read again too: a seat gained or
  # ended offers more or less with nothing written to any share.
  def handle_info(%Cyfr.Bus.SharedThreadChanged{kind: :changed, thread_id: id}, socket),
    do: {:noreply, socket |> news(&(&1 |> seat_changed(id) |> renamed())) |> load_shared()}

  def handle_info(%Cyfr.Bus.SharedThreadChanged{}, socket), do: {:noreply, socket}

  # A share changed somewhere on this CYFR: the announcement names it and
  # nothing else, so what is shared with the person is read again under
  # their own context.
  def handle_info(%Cyfr.Bus.ShareChanged{}, socket), do: {:noreply, load_shared(socket)}

  def handle_info(%Cyfr.Bus.ThreadListed{}, socket), do: {:noreply, socket}

  # A shown canvas's ready deadline, armed under `token` the whole period
  # ago (`ready_deadlines/2`): without its `ready` the canvas falls back.
  # One cancelled or superseded since, or whose frame is no longer shown,
  # changes nothing.
  def handle_info({:canvas_deadline, frame_id, token}, socket) do
    %{canvas_deadlines: held, canvas_ready: ready, frames: frames} = socket.assigns

    case held do
      %{^frame_id => {_timer, ^token}} ->
        socket = assign(socket, :canvas_deadlines, Map.delete(held, frame_id))

        if MapSet.member?(shown_canvases(frames), frame_id) and
             not MapSet.member?(ready, frame_id),
           do: {:noreply, enter_fallback(socket, :not_ready)},
           else: {:noreply, socket}

      _cancelled_or_superseded ->
        {:noreply, socket}
    end
  end

  # A frame's renewal, armed for one deadline. One superseded by a later
  # arm, or for a frame no longer held live at that deadline, changes
  # nothing; one the store could not answer is tried again while the
  # deadline allows. A renewal refused for good leaves the frame showing
  # its refusal, so a fallback's notice is said again of what shows.
  def handle_info({:frame_renewal, frame_id, deadline, token}, socket) do
    case socket.assigns.renewals do
      %{^frame_id => {_timer, ^token}} ->
        socket = update(socket, :renewals, &Map.delete(&1, frame_id))

        {outcome, later} =
          Frames.renew(socket.assigns.context, socket.assigns.frames, frame_id, deadline)

        before = Frames.active(socket.assigns.frames)
        socket = socket |> put_frames(later) |> canvas_after(before) |> sync_notice()

        case outcome do
          :retry -> {:noreply, retry_renewal(socket, frame_id, deadline)}
          :expired -> {:noreply, expired_canvas(socket, frame_id)}
          _renewed_or_refused -> {:noreply, socket}
        end

      _superseded ->
        {:noreply, socket}
    end
  end

  # A visit's frame credential revoked by the end of its right (the
  # share's revocation or audience, the seat or the thread it names, a
  # denial): its window ends at once, as any finding of that revocation
  # ends it (`Prism.Frames.end_visit/3`). News of a frame no longer held,
  # the shell's own revokes among it, changes nothing.
  def handle_info(%Cyfr.Bus.FrameCredential{kind: :revoked, id: id}, socket) do
    case Enum.find(Frames.list(socket.assigns.frames), &(&1.share && &1.credential_id == id)) do
      %{key: key} ->
        before = Frames.active(socket.assigns.frames)
        socket = frames(socket, &Frames.end_visit(socket.assigns.context, &1, key))
        {:noreply, canvas_after(socket, before)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_info(%Cyfr.Bus.FrameCredential{}, socket), do: {:noreply, socket}

  # A validation's deadline. One for a frame no longer held changes nothing.
  def handle_info({:validation_deadline, frame_id}, socket) do
    case CanvasValidation.canvas_of(socket.assigns.frames, frame_id) do
      {:ok, subject} -> {:noreply, validation_ended(socket, subject, :deadline)}
      :none -> {:noreply, socket}
    end
  end

  def handle_info(:tinctures_refreshed, socket) do
    {:noreply,
     socket
     |> load_tinctures()
     |> put_flash(:info, "Tinctures refreshed")}
  end

  # The athanor's tinctures changed, a version installed or removed: the
  # listing is read again and each canvas placed again against it.
  def handle_info(%Cyfr.Bus.Tinctures{kind: :changed}, socket),
    do: {:noreply, socket |> read_listing() |> follow_listing() |> take_shipped()}

  def handle_info(%Cyfr.Bus.Tinctures{}, socket), do: {:noreply, socket}

  # An archived athanor must let go of already-mounted shells — every
  # ingress gate refuses it, and a socket invoking tinctures from before
  # the archive must not be the exception.
  def handle_info(%Cyfr.Bus.Notify{athanor_id: athanor_id, kind: :athanor_changed}, socket) do
    ctx = socket.assigns.context

    if athanor_id == ctx.athanor_id and
         not Sanctum.Tenancy.Athanors.active?(ctx.instance, athanor_id) do
      {:noreply,
       socket
       |> assign(:frames, Frames.revoke_all(ctx, socket.assigns.frames))
       |> put_flash(:error, "This athanor was archived.")
       |> redirect(to: "/")}
    else
      {:noreply, socket}
    end
  end

  # A passkey's news moves the dock's count; other traffic on the
  # athanor's topic is not the shell's.
  def handle_info(%Cyfr.Bus.Notify{kind: :passkey_waiting} = news, socket) do
    {:ok, socket} = PrismWeb.ShellLive.Waiting.heard(news, socket)
    {:noreply, socket}
  end

  def handle_info(%Cyfr.Bus.Notify{}, socket), do: {:noreply, socket}

  def handle_info(%Cyfr.Bus.FileListed{} = listed, socket),
    do: {:noreply, playground_changed(socket, listed)}

  # What moves a count of what waits for the person, which the dock tells.
  def handle_info(msg, socket) do
    case PrismWeb.ShellLive.Waiting.heard(msg, socket) do
      {:ok, socket} ->
        {:noreply, socket}

      :pass ->
        Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
        {:noreply, socket}
    end
  end

  # Every frame credential this view minted is revoked as it ends — the
  # socket closed, the person left or navigated away, the view redirected
  # — revoked ones included, since revoking is idempotent. A view that
  # dies without reaching here leaves each row to its deadline.
  # Gestures still waiting to be written when the page ends are written
  # first (`flush_layout/1`): a switch to the Dashboard made inside the
  # write window loses nothing.
  @impl true
  def terminate(_reason, socket) do
    case socket.assigns do
      %{context: %Sanctum.Context{} = ctx, frames: %Frames{} = frames} ->
        flush_layout(socket)
        Frames.revoke_all(ctx, frames)
        :ok

      _unmounted ->
        :ok
    end
  end

  # The page's last writes, one per thread with gestures waiting, each
  # made at most twice so the page still ends promptly: one refused for a
  # newer revision reads that arrangement again and makes the waiting
  # gestures that still apply on it, as a save does (`replay/3`), before
  # the second. A second refusal, or one of any other
  # kind, lets the gestures go with the page, as an exhausted retry does,
  # and says so in the log.
  defp flush_layout(%{assigns: %{pending: pending}} = socket) do
    pending
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.each(&flush_arrangement(socket, &1, 1))
  end

  defp flush_arrangement(socket, subject, attempt) do
    case write_arrangement(socket, subject) do
      {:ok, _written} -> :ok
      {:error, :conflict} when attempt < @flush_writes -> flush_again(socket, subject, attempt)
      {:error, reason} -> flush_let_go(reason)
    end
  end

  defp flush_again(socket, subject, attempt) do
    case read_arrangement(socket, subject) do
      {:ok, read} ->
        socket = rebase(socket, subject, read)

        if gestures_wait?(socket, subject),
          do: flush_arrangement(socket, subject, attempt + 1),
          else: :ok

      {:error, reason} ->
        flush_let_go(reason)
    end
  end

  defp flush_let_go(reason) do
    Logger.warning(
      "[PrismWeb.ShellLive] an arrangement waiting as the page ended was not saved and is " <>
        "let go: " <> inspect(reason)
    )
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    ~H"""
    <div id="shell" data-theme={@theme} class="h-full relative bg-surface-base">
      <%!-- The canvas layer comes first: an element whose presence varies
           drawn before it would have the page's patch move it, and every
           frame it holds would reload. --%>
      <.live_component
        module={PrismWeb.CanvasLive}
        id="canvas"
        context={@context}
        frames={@frames}
        tinctures={@tinctures}
        arrangement={@arrangement}
        autohide={@dock_autohide}
        waiting={@waiting}
        notice={@noticed && @noticed.fallback.reason}
        athanor_route={@athanor_route}
        shared={@shared_tinctures}
        browser={browser_window(assigns)}
        playground={playground_window(assigns)}
      >
        <:browser_view :let={thread}>
          {live_render(@socket, PrismWeb.ShellLive.BrowserLive,
            id: "shell-browser-" <> thread,
            session:
              Map.merge(
                %{
                  "athanor_id" => @context.athanor_id,
                  "thread_id" => thread,
                  "entry" => @request_entry,
                  "peer" => @request_peer
                },
                CyfrWeb.ContextGuard.view_session(@instance)
              )
          )}
        </:browser_view>
      </.live_component>

      <%!-- The shell's own chrome: no frame draws it or reaches it. --%>
      <div
        :if={@link_drawn}
        id="shell-link"
        data-test="shell-link"
        class="absolute top-2 left-1/2 z-[67] flex max-w-[90%] -translate-x-1/2 items-center gap-2 rounded-2xl bg-surface-raised py-2 pr-2 pl-4 text-note font-medium text-text-primary shadow-lg"
      >
        <a
          role="link"
          tabindex="0"
          phx-click="canvas_link_open"
          phx-keydown="canvas_link_open"
          phx-key="Enter"
          class="cursor-pointer truncate underline"
        >
          {@link_drawn.url}
        </a>
        <button
          type="button"
          phx-click="canvas_link_dismiss"
          aria-label="Dismiss"
          class="icon-button"
        >
          <.icon name="close" />
        </button>
      </div>
      <PrismWeb.ShellLive.Door.door
        tinctures={@tinctures}
        shared={@door_shared}
        new={@door_new}
        query={@door_query}
      />

      <%!-- The strip, the lists and the panel: a nested view of the
           desktop, so a move between pages leaves it as it is. Its
           container adds no box: everything in it is fixed to the window. --%>
      {live_render(@socket, PrismWeb.AquaPanelLive,
        id: "aqua-panel",
        container: {:div, class: "contents"},
        session:
          Map.merge(
            %{
              "entry" => @request_entry,
              "peer" => @request_peer
            },
            CyfrWeb.ContextGuard.view_session(@instance)
          )
      )}

      <%!-- The shell's own hook, on an empty element of its own (the page
           locks the element an event is pushed from until its reply, and a
           locked element around the frames would keep a frame the layer
           discards while it waits): it moves the page's LiveView where the
           `settings` verb names, hands this view the tincture a desktop
           address names (`focus_named`) and the keys typed on the desktop
           (`keynav`). --%>
      <div id="shell-page" phx-hook="ShellPage" data-frame={shown_frame_id(@frames)} hidden></div>

      <.flash_group flash={@flash} place={:desk} />

      <%!-- The desktop's own layer: its prompts above every frame, and the
           outcomes of the confirmations its own changes asked for. The
           person's confirmations are the page's layer's to draw, the
           desktop page's included (`PrismWeb.DesktopLive`). While a
           Dashboard page covers the desktop it draws none of the prompts
           a frame can raise and keeps each as it stands. --%>
      <.live_component
        module={PrismWeb.SystemLayer}
        id={PrismWeb.SystemLayer.desktop_layer_id()}
        context={@context}
        listen={:own}
        covered={@covered}
        athanor_route={@athanor_route}
        athanor_name={@athanor && @athanor.name}
      />

      <%!-- The card that shows a person round, over the canvas and
            Settings alike; it holds nothing back under it. --%>
      <.live_component
        module={PrismWeb.SystemLayer.Walkthrough}
        id={PrismWeb.SystemLayer.Walkthrough.id()}
        context={@context}
        athanor_route={@athanor_route}
      />

      <.live_component
        module={PrismWeb.ReportComponent}
        id="report"
        context={@context}
        athanor_route={@athanor_route}
      />

      <%!-- Picker: drawn when no canvas runs, while no tincture is
           active. It is the shell's last element, so
           drawing or hiding it moves no other one, the system layer's
           open dialog included, which a move would take out of the top
           layer. Its z-index keeps it above the canvas layer and under
           the chrome. --%>
      <div
        :if={picker?(assigns)}
        id="shell-picker"
        class="absolute inset-0 z-10 flex h-full flex-col"
      >
        <p
          :if={missing_canvas(assigns)}
          data-test="picker-missing-canvas"
          class="px-12 pt-6 text-center text-note text-text-muted"
        >
          {missing_canvas(assigns)} is not installed, so no canvas shows here.
        </p>
        <%= if @tinctures == [] do %>
          <.picker_empty_state />
        <% else %>
          <% focused = Enum.at(@tinctures, @focused_index) %>
          <% preview_count = length(focused.preview_urls) %>
          <% safe_idx =
            if preview_count > 0, do: min(@current_preview_index, preview_count - 1), else: 0 %>
          <% current_preview_url =
            if preview_count > 0, do: Enum.at(focused.preview_urls, safe_idx), else: nil %>

          <.refresh_corner />

          <div class="flex flex-1 flex-col items-center justify-center gap-6 px-12 pb-6">
            <.preview_stage
              tincture={focused}
              preview_url={current_preview_url}
              preview_index={safe_idx}
              preview_count={preview_count}
            />

            <.info_bar tincture={focused} />

            <.tincture_dots
              :if={length(@tinctures) > 1}
              tinctures={@tinctures}
              focused_index={@focused_index}
            />

            <p data-glossary="tincture" class="max-w-md text-center text-note">
              {Prima.Glossary.sentence(:tincture)}
            </p>
          </div>

          <.side_arrows
            :if={length(@tinctures) > 1}
            focused_index={@focused_index}
            count={length(@tinctures)}
          />
        <% end %>
      </div>

      <%!-- The large view of a picture a thread's canvas showed, after the
           picker, so drawing or hiding it moves no other element. --%>
      <div
        :if={@large_view}
        id="shell-large-view"
        role="dialog"
        aria-modal="true"
        aria-label={@large_view.name}
        phx-click="close_large_view"
        phx-window-keydown="close_large_view"
        phx-key="Escape"
        class="absolute inset-0 z-[75] flex flex-col items-center justify-center gap-2 bg-scrim/85 p-4"
      >
        <img
          src={@large_view.url}
          alt={@large_view.name}
          class="max-h-[90%] max-w-full object-contain"
        />
        <button
          type="button"
          phx-click="close_large_view"
          class="btn min-h-11 rounded-full bg-surface-raised px-5 font-semibold text-text-primary"
        >
          Close
        </button>
      </div>
    </div>
    """
  end

  # ============================================================================
  # Function components — local to this LiveView, no separate module needed
  # ============================================================================

  attr(:tincture, :map, required: true)
  attr(:preview_url, :string, default: nil)
  attr(:preview_index, :integer, required: true)
  attr(:preview_count, :integer, required: true)

  defp preview_stage(assigns) do
    ~H"""
    <div class="relative w-full max-w-3xl">
      <button
        phx-click="select_tincture"
        phx-value-tincture={@tincture.id}
        class="group relative block aspect-video w-full overflow-hidden rounded-2xl bg-surface-overlay shadow-xl"
      >
        <%= if @preview_url do %>
          <%!-- Blurred backdrop fill so any letterbox bars look intentional --%>
          <img
            src={@preview_url}
            alt=""
            aria-hidden="true"
            class="absolute inset-0 h-full w-full scale-110 object-cover opacity-60 blur-2xl"
          />
          <%!-- Foreground preview, contained — never cropped regardless of aspect ratio --%>
          <img src={@preview_url} alt="" class="relative h-full w-full object-contain" />
        <% else %>
          <.preview_fallback tincture={@tincture} />
        <% end %>
      </button>

      <%!-- Vertical capsule on the right edge: ↑ / counter / ↓ --%>
      <%= if @preview_count > 1 do %>
        <div
          class="absolute right-4 top-1/2 z-10 flex -translate-y-1/2 flex-col items-stretch overflow-hidden rounded-full bg-surface-raised text-text-secondary shadow-lg"
          role="group"
          aria-label="Preview navigation"
        >
          <button
            phx-click="prev_preview"
            class="flex h-9 w-9 items-center justify-center transition-colors hover:bg-surface-overlay hover:text-text-primary"
            title="Previous preview (↑)"
            aria-label="Previous preview"
          >
            <svg
              class="h-4 w-4"
              fill="none"
              viewBox="0 0 24 24"
              stroke="currentColor"
              stroke-width="2.5"
            >
              <path stroke-linecap="round" stroke-linejoin="round" d="m4.5 15.75 7.5-7.5 7.5 7.5" />
            </svg>
          </button>
          <span class="h-px w-full bg-border-default" aria-hidden="true"></span>
          <span class="flex h-7 w-9 items-center justify-center text-label font-medium">
            {@preview_index + 1}/{@preview_count}
          </span>
          <span class="h-px w-full bg-border-default" aria-hidden="true"></span>
          <button
            phx-click="next_preview"
            class="flex h-9 w-9 items-center justify-center transition-colors hover:bg-surface-overlay hover:text-text-primary"
            title="Next preview (↓)"
            aria-label="Next preview"
          >
            <svg
              class="h-4 w-4"
              fill="none"
              viewBox="0 0 24 24"
              stroke="currentColor"
              stroke-width="2.5"
            >
              <path stroke-linecap="round" stroke-linejoin="round" d="m19.5 8.25-7.5 7.5-7.5-7.5" />
            </svg>
          </button>
        </div>
      <% end %>
    </div>
    """
  end

  attr(:tincture, :map, required: true)

  defp preview_fallback(assigns) do
    ~H"""
    <div class="flex h-full w-full items-center justify-center bg-surface-overlay">
      <%= cond do %>
        <% @tincture.icon_url -> %>
          <img
            src={@tincture.icon_url}
            alt=""
            class="h-48 w-48 select-none object-contain"
          />
        <% @tincture.icon_emoji -> %>
          <span class="tincture-emoji">
            {@tincture.icon_emoji}
          </span>
        <% true -> %>
          <.flask name={@tincture.name} class="h-48 w-48" />
      <% end %>
    </div>
    """
  end

  attr(:tincture, :map, required: true)

  defp info_bar(assigns) do
    ~H"""
    <div class="flex w-full max-w-3xl items-center gap-4">
      <%!-- Small icon tile (image > emoji > flask) --%>
      <div class="flex h-12 w-12 shrink-0 items-center justify-center overflow-hidden rounded-lg bg-surface-raised p-1">
        <%= cond do %>
          <% @tincture.icon_url -> %>
            <img src={@tincture.icon_url} alt="" class="h-full w-full object-contain" />
          <% @tincture.icon_emoji -> %>
            <span class="text-title leading-none">{@tincture.icon_emoji}</span>
          <% true -> %>
            <.flask name={@tincture.name} />
        <% end %>
      </div>

      <%!-- Title + tagline --%>
      <div class="min-w-0 flex-1">
        <div class="flex items-center gap-2">
          <span class="truncate text-heading font-bold text-text-primary">{@tincture.name}</span>
        </div>
        <div :if={@tincture.tagline || @tincture.title} class="truncate text-label text-text-muted">
          {@tincture.tagline || @tincture.title}
        </div>
      </div>

      <%!-- Action buttons --%>
      <div class="flex shrink-0 gap-2">
        <.button phx-click="select_tincture" phx-value-tincture={@tincture.id}>Launch</.button>
        <.button
          variant="secondary"
          phx-click="open_report"
          phx-value-tincture={@tincture.id}
          title="Report this tincture to the registry's moderators"
        >
          Report
        </.button>
      </div>
    </div>
    """
  end

  attr(:tinctures, :list, required: true)
  attr(:focused_index, :integer, required: true)

  defp tincture_dots(assigns) do
    ~H"""
    <div class="flex items-center">
      <%!-- Each dot sits in a 24 CSS px touch target: the handheld
           viewport's smallest control (tests/browser/handheld.mjs). --%>
      <%= for {_t, i} <- Enum.with_index(@tinctures) do %>
        <button
          phx-click="focus_tincture"
          phx-value-index={i}
          class="flex h-6 min-w-6 items-center justify-center px-0.5"
          aria-label={"Tincture #{i + 1} of #{length(@tinctures)}"}
        >
          <span class={[
            "block rounded-full transition-all duration-300",
            if(i == @focused_index,
              do: "h-1.5 w-6 bg-accent-primary",
              else: "h-1.5 w-1.5 bg-text-muted/30 hover:bg-text-muted/50"
            )
          ]}></span>
        </button>
      <% end %>
    </div>
    """
  end

  attr(:focused_index, :integer, required: true)
  attr(:count, :integer, required: true)

  defp side_arrows(assigns) do
    ~H"""
    <button
      phx-click="focus_tincture"
      phx-value-index={@focused_index - 1}
      disabled={@focused_index == 0}
      class="absolute left-6 top-1/2 z-10 flex h-10 w-10 -translate-y-1/2 items-center justify-center rounded-full bg-surface-raised text-text-secondary shadow-lg transition-all hover:bg-surface-overlay hover:text-text-primary disabled:cursor-not-allowed disabled:text-text-muted disabled:shadow-none"
      title="Previous tincture (←)"
    >
      <svg class="h-5 w-5" fill="none" viewBox="0 0 24 24" stroke="currentColor" stroke-width="2">
        <path stroke-linecap="round" stroke-linejoin="round" d="M15.75 19.5 8.25 12l7.5-7.5" />
      </svg>
    </button>
    <button
      phx-click="focus_tincture"
      phx-value-index={@focused_index + 1}
      disabled={@focused_index >= @count - 1}
      class="absolute right-6 top-1/2 z-10 flex h-10 w-10 -translate-y-1/2 items-center justify-center rounded-full bg-surface-raised text-text-secondary shadow-lg transition-all hover:bg-surface-overlay hover:text-text-primary disabled:cursor-not-allowed disabled:text-text-muted disabled:shadow-none"
      title="Next tincture (→)"
    >
      <svg class="h-5 w-5" fill="none" viewBox="0 0 24 24" stroke="currentColor" stroke-width="2">
        <path stroke-linecap="round" stroke-linejoin="round" d="m8.25 4.5 7.5 7.5-7.5 7.5" />
      </svg>
    </button>
    """
  end

  defp refresh_corner(assigns) do
    ~H"""
    <button
      phx-click="refresh_tinctures"
      class="absolute right-6 top-6 z-10 rounded-full p-2 text-text-muted transition-colors hover:bg-surface-raised hover:text-text-secondary"
      title="Refresh tinctures"
      aria-label="Refresh tinctures"
    >
      <svg class="h-4 w-4" fill="none" viewBox="0 0 24 24" stroke="currentColor" stroke-width="2">
        <path
          stroke-linecap="round"
          stroke-linejoin="round"
          d="M16.023 9.348h4.992v-.001M2.985 19.644v-4.992m0 0h4.992m-4.993 0 3.181 3.183a8.25 8.25 0 0 0 13.803-3.7M4.031 9.865a8.25 8.25 0 0 1 13.803-3.7l3.181 3.182"
        />
      </svg>
    </button>
    """
  end

  defp picker_empty_state(assigns) do
    ~H"""
    <div class="flex h-full flex-col items-center justify-center gap-3 text-text-muted">
      <.icon name="flask" class="h-12 w-12" />
      <p class="text-read">No tinctures installed</p>
      <p data-glossary="tincture" class="max-w-md text-center text-note">
        {Prima.Glossary.sentence(:tincture)}
      </p>
      <p class="text-note">
        Run <code class="font-mono">cyfr build compile &lt;path&gt;</code> to add one.
      </p>
    </div>
    """
  end
end
