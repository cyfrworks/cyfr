# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.TinctureWire do
  @moduledoc """
  The wire between a tincture's frame and the server, and between the
  frame and the shell that holds it.

  ## Frame to endpoint

  Two requests, each an HTTP `POST` of a JSON body to its route
  (`route/1`) carrying the frame credential as a bearer
  (`authorization: Bearer <credential>`, `bearer_header/0`), never in the
  URL or the body:

    * `invoke` — call a reagent the tincture declares: `ref` (a reagent's
      reference, `Prima.EntryRef`), `function` (its canonical name,
      `function_name?/1`) and `args` (an object of its arguments by
      name). The reagent runs the call document
      `{"function": <function>, "args": <args>}` (`Prima.Call`);
    * `action` — run a system action the tincture declares: `operation`
      (`tool.action`) and `args`.

  A tincture's page opened at its address as a top-level page, as Aqua's
  browser opens one, has no frame credential: its requests carry no
  bearer and name the tincture instead, as
  `public: {"athanor", "publisher", "name"}` (the athanor's URL segment,
  the publisher and the name, `public_identity?/1`). Aqua's browser
  answers them as Aqua's calls (`Aqua.PageCalls`); the endpoint admits
  none.

  An `invoke` whose page hears its run's events may carry `ev`, the event
  token the SDK mints for that invoke (`event_token?/1`). A page in Aqua's
  browser is answered one object, so its run's events reach it apart from
  the answer, each under that token (`Opus.Browser.event/6`), and the SDK
  hands each to the invoke the token names.

  A body carries `v`, the wire version; one at no version or another is
  refused before anything else is read. An answer is
  `{"v", "ok": true, "result"}`, and for a refusal
  `{"v", "ok": false, "error": {"class", "message", "stage"}}`: the
  projection of a `Prima.Refusal` a frame may read, never its reason
  term, at the HTTP status its class answers with.

  A frame's `invoke` whose run the gate admitted is answered `200` as a
  stream of lines (`stream_type/0`), one JSON object per line, each
  ended by a newline (`line/1`). Every line but the last is an event of
  the run that invoke started, exactly as the run's execution stream
  carries it, its `sequence` `<durable>` or `<durable>.<n>`: in that
  stream's order, each once, every event up to the run's terminal one.
  The last line is the answer, the only line that carries `ok`. Any
  other answer, a refusal before admission, a public page's invoke or
  an action, is the one answer object, which reads as a stream of that
  one line (`decode_stream/2`).

  ## The stream connection

  A frame reads every stream it opens over one WebSocket, its stream
  connection: at `socket_path/0` (`/_f/v1/socket`) for a tincture, and at
  `socket_path/1` (`/_f/v1/o/<frame id>/socket`), on its own data path
  alone, for a canvas. Each message is one JSON text message carrying `v`,
  at most `max_message_bytes/0` payload bytes from the frame, counted
  across every WebSocket frame it arrives in. A public page holds no
  frame credential and opens no stream.

  The frame sends (`decode_message/1`):

    * `subscribe` — exactly `v`, `type`, `sub` (the frame's own number for
      the subscription, `subscription?/1`, never one of its live ones),
      `credential` (the frame credential, the newest the shell handed it),
      `stream` (a provider stream's name) and `subject` (a literal, or
      null for a stream that takes none). The credential travels in the
      message and never in the connection's URL;
    * `unsubscribe` — exactly `v`, `type` and `sub`: the subscription ends
      at once, admitted or still waiting for its answer, and nothing more
      of it is sent;
    * `put` (`put/5`) — exactly `v`, `type`, `call` (the frame's number for
      it, `call?/1`), `key` (a string, whose grammar is the store's),
      `value` (any JSON; null removes the key), `base` (the key's revision
      the edit began on, 0 for a key never there) and `send` (a boolean):
      one key of its scope's state (`frame.state`), answered by `call`;
    * `tell` (`tell/1`) — exactly `v`, `type` and `value` (any JSON): the
      scope's other frames that hear `frame.told` are told it, and nothing
      answers it.

  The endpoint answers each subscription by its `sub`:

    * `subscribed` (`subscribed/1`) — exactly `v`, `type` and `sub`: the
      stream is open. Its current state follows first, where the stream
      declares one, each item's `data` marked `"refresh": true`;
    * `event` (`event/5`) — exactly `v`, `type`, `sub`, `stream`,
      `subject`, `id` (the payload's sequence number where the topic
      carries one, else null) and `data` (the payload projected to the
      grant's fields);
    * `snapshot` (`snapshot/2`) — exactly `v`, `type`, `sub` and `at`, an
      ISO 8601 time: the items since `subscribed`, or since the last
      `resync`, are the stream's whole picture as its read at `at` found
      it;
    * `resync` (`resync/1`) — exactly `v`, `type` and `sub`: a fresh
      picture follows, its items and then `snapshot`, and replaces the
      one the frame holds;
    * `stale` (`stale/2`) — exactly `v`, `type`, `sub` and `at`, the time
      of the picture the frame holds: it is the stream's bound old and no
      fresh picture came, until the next `resync`;
    * `ended` (`ended/2`) — exactly `v`, `type` and `sub`, and `error`, a
      refusal's projection, when the endpoint ended it for a reason the
      frame should know, and `reason` beside it when that reason is one
      the frame acts on (`ended_reasons/0`): `frame_suspended`, its frame
      is hidden and its credential suspended until it is shown again. One
      that comes before `subscribed` is the subscription's refusal: it
      never opened. A tincture's handler hears an `error` after `subscribed`
      as its last event, named `refusal_event/0`, as it heard a stream's
      end before.

  A `put` is answered by its `call`: `saved` (`saved/2`), exactly `v`,
  `type`, `call` and `revision`, the key's stored revision; or `refused`
  (`refused/2`), exactly `v`, `type`, `call` and `reason`
  (`put_refusals/0`), and for `stale` the key's `revision` and, when the
  key stands, its `value`. A `snapshot` of a stream whose refresh answers
  its picture's revision carries it as `revision`, an empty picture's
  included.

  `snapshot`, `resync` and `stale` belong to a canvas-readable stream
  alone, and what they mean, with how a canvas hears an `ended` (its
  `unavailable`, `suspended` and `denied`), is the delivery contract
  (`Compendium.Canvas.catalog/1`).

  One connection carries at most `max_subscriptions/0` subscriptions at
  once, each counted from its `subscribe` until it ends. A frame holds
  one connection: a newer one of the same frame credential closes the
  older. The connection closes (WebSocket close codes, `close_code/1`)
  on a message that does not read as the wire's (`unreadable`, 4400), on
  one over `max_message_bytes/0` (`too_big`, 1009, the protocol's own),
  when replaced (`replaced`, 4409), when it has held no subscription
  for `idle_ms/0` (`idle`, 1000), and when its CYFR's opening is closing
  (`closing`, 1001, the protocol's going-away): the frame connects again,
  and that CYFR's gate admits or refuses it. Every subscription it
  carried ends with it, and a reconnect is a new connection whose
  subscriptions are new opens under the gate.

  The frame's document is sandboxed without `allow-same-origin`, so its
  origin is `null` and every request is cross-origin to the endpoint.

  ## Frame to shell

  Messages over the frame's `MessagePort`, each `{"v", "verb", "frame",
  "args"}`, `frame` the frame id the shell minted:

    * `open` — open a tincture: `args.ref`, a tincture reference,
      optionally `args.subject`, exactly `kind` (one of
      `Prima.Manifest.Tincture.subject_kinds/0`) and `id` (`subject_id?/1`),
      what the tincture is opened on, and `args.call`, the number its answer,
      `opened` (`opened/3`), carries back (`call?/1`); or open a card's
      link: exactly `args.card` (`subject_id?/1`), `args.revision`, the
      card's revision whose text the page read it from, `args.url`, a
      non-empty string, and `args.call`. The shell opens `url` only when
      `Prima.Links.of/1` finds it in that card's stored text at that
      revision;
    * `title` — set the frame's title: `args.title`;
    * `credential` — ask the person for a secret through the shell's own
      prompt: `args.name`, the vault entry name to store it under, a
      non-empty string as the vault takes it. The value is typed into the
      shell and goes to the vault; the frame is told only that the prompt
      closed and whether an entry was saved;
    * `prefs` — write the desktop's preferences: `args.document`, an
      object (what it may hold is `Prima.CanvasPrefs`'), and `args.call`,
      the number its answer carries back;
    * `ask` — ask Aqua about a widget: `args.widget`, a widget id
      (`widget?/1`). The sentence Aqua's panel opens with is Prism's;
    * `settings` — open one of Prism's pages: `args.page`, a page's key
      (`page?/1`), and optionally `args.ref` (`subject_id?/1`), the record
      on that page to open at; which pages exist, and which take a record,
      are Prism's;
    * `request` — an app's: ask the person for an act only they may do:
      `args.operation`, an operation's name (`tool.action`,
      `request_operation?/1`), `args.args`, its arguments (an object),
      and `args.call`, the number its answers carry back (`call?/1`).
      Which operations an app may ask for, what the person is shown and
      what runs are the shell's: the frame performs nothing;
    * `failed` — the page failed: `args.stage`, `load` or `runtime`
      (`stages/0`);
    * `show` — show a file of a card of the thread the canvas draws:
      `args.file`, the file item's id, `<post id>/<stored name>`, opaque
      text of 1 to 512 code points with no rule on its characters, and
      nothing else; whether it names a file is the shell's lookup to say.
      It is answered nothing;
    * `card` — act on cards of the thread the canvas draws: `args.acts`, a
      list of one or more entries, each one act on one card, no card named
      twice, and `args.call`, the number its answer, `card`
      (`card_answer/4`), carries back. An entry is exactly `card`, the
      card's id (`subject_id?/1`), and `act` with that act's fields:
      `answer` with `question`, a string, and `picked`, a list of at
      most eight places of the card's choices counted from 0, `words`, a
      string of at most 4,096 code points (`Prima.Card.words_max/0`), or both; `dismiss` with nothing more; or `change` with
      `set`, one or more of `title`, `text` and `params` and nothing else, each the
      field's new value whole, and `base`, the card's revision the page read
      when the edit began, which the SDK never fills in. The list has no
      count: what bounds it is the shell's socket. What each value may hold, and whether the act
      stands, are the shell's; whether Aqua is told of it is `told?/1`'s;
    * `key` — the person pressed Ctrl+Alt with the left or the right
      arrow inside the frame: `args.direction`, `previous` or `next`,
      and nothing else. The SDK sends it itself on
      that key press, in every frame, and the shell's page acts as the same
      keys pressed on it do: with a tincture active it tiles it to that
      side, and otherwise moves to the previous or the next thread;
    * `ready`, `close` — no arguments.

  No verb lets a frame place, size or raise itself or another: `key`
  asks the shell for the person's own chord, which tiles the active
  tincture or moves threads, and which frame is shown is otherwise the
  shell's and the person's. Which verbs the shell acts on is the shell's,
  by the frame's kind: `failed`, `prefs`, `ask`, `settings`, `show` and
  `card` only from a canvas (`canvas_verbs/0`), `request` only from an
  app, and `key` from any frame. A canvas runs no operation and asks the
  person for none.

  The shell answers an app's `request` over the frame's port under the
  call's number: `requested` (`requested/2`), exactly
  `call` and `request`, the request's id (`request_id?/1`), once the
  person is asked; then `decided` (`decided/3`), exactly `call` and
  `outcome` (`request_outcomes/0`), with `reason` exactly when the
  outcome names one: a refused request names `declined` when the person
  refused it, or a refusal's class (`Prima.Refusal.classes/0`) when CYFR
  refused it, before asking or after the person approved; a cancelled
  one may name one of `request_cancel_reasons/0`. A request refused or
  cancelled before the person was asked is answered `decided` alone.

  An app opened with a subject is answered it at its handshake beside its
  credential, `frame_handshake/2`: exactly `credential` and `subject`.

  The shell answers every frame's `open` over its port under the call's
  number: `opened` (`opened/3`), exactly `call` and `outcome`
  (`open_outcomes/0`), with `reason` exactly when the outcome names one:
  a refused open names a refusal's class (`Prima.Refusal.classes/0`); a
  cancelled one names no reason.

  ## A canvas

  A canvas (a tincture that declares the `tincture.canvas` block) is opened at its page,
  `page_path/2` (`/_c/v1/<asset credential>/<frame id>`, under
  `page_prefix/0`), and reads its streams at its open's data path alone:
  `data_path/1` (`/_f/v1/o/<frame id>/`) and its one route under it,
  `socket_path/1`, its stream connection. The version's own files stay under
  `Prima.TinctureUrl`'s served prefix.

  The shell answers a canvas frame's handshake with
  `canvas_handshake/5`: exactly `credential`, the frame credential, and
  `canvas`, exactly `mode` (`live` or `validation`, `canvas_modes/0`),
  `data_path`, the frame's own, `streams`, the version's declared
  streams, at most `max_canvas_streams/0` distinct objects of exactly
  `name` (a stream name, as `subscribe` holds it) and `subject` (a
  string or null), `prefs`, exactly `document` (an object) and
  `revision` (a whole number from 0), `appearance`, exactly `mode`
  (`appearance_modes/0`), `accent` (`#rrggbb`), `locale` (`locale?/1`),
  `time_zone` (`time_zone?/1`) and `safe_areas` (exactly `top`, `right`,
  `bottom` and `left`, whole CSS pixels to `max_safe_area/0`), and
  `person`, exactly `name`, the person's display name of 1 to
  `max_person_name/0` code points or null, never an identifier; and, for a
  frame bound to a thread, `thread`, exactly `kind` (`daily`, `workspace`
  or `shared`), `id` (`subject_id?/1`) and `title`, 1 to 120 code points
  with no control character. A shared thread's canvas carries no
  `prefs`. Prism builds `streams` from the stored declaration of the version it serves,
  and `thread` from the frame's credential, never from anything a frame or
  a page sends. The
  shell's later messages to a canvas over its port (`canvas`, `posture`,
  `covered`, `installed`, `state`, `prefs` and `card`) are JavaScript
  on both ends; `prefs` answers a `prefs` write, exactly its `call`, `outcome`
  (`prefs_outcomes/0`), `document` and `revision` (the stored document as
  the shell now holds it), with `reason` exactly when refused; `card`
  answers a `card` send, exactly its `call` and `outcome` (`accepted`,
  `refused` or `cancelled`), with `reason`, a refusal's class, and `at`, the
  index of the entry refused, exactly when refused, and `revision`, the
  card's standing revision, exactly when that class is `stale`. The
  shell's end of the port forwards a canvas's verbs from the shown, live canvas, with no
  input of the person's asked, and answers a write or a send it drops
  `cancelled`, naming no reason. A frame numbers its opens, its
  writes and its sends upward, one count for all, and the
  shell's end of its port drops one numbered no higher than the last,
  unanswered; the frame matches each answer to the call it is still
  waiting on by `call` and the answer's verb, never by order, and an
  answer to no such call moves nothing;
  `installed` names at most `max_installed/0` tinctures, each exactly the
  keys `installed_keys/0`: its `ref`, a tincture reference; its `name`, 1
  to `max_installed_name/0` code points; its `icon`, an emoji of 1 to
  `max_installed_icon/0` code points or null; and `open`, whether the
  tincture is open over the canvas.

  An app's frame is answered `requested` and `decided` over its port, and
  none of a canvas's messages.

  `tests/fixtures/tincture_wire.json` holds one example of each request,
  one public request, one refusal, the stream connection's messages each
  way and the messages refused, a scope's state and tells (`state`: each
  `put` with each answer, a `tell`, an item of `frame.state` and of
  `frame.told`, and pictures' `snapshot` with their revision), a shared
  thread's canvas (`shared`: its handshake, and its `cards.changes`
  items), how the SDK rejects a subscription that
  opens no stream, every shell verb's message and the messages refused,
  and a canvas's handshake replies, the shell's messages to a canvas and
  its paths; this module's test and the SDK's and the bridge's JavaScript
  tests read it.
  """

  @version 1
  @bearer_header "authorization"
  @stream_type "application/x-ndjson"

  @routes %{
    invoke: "/_f/v1/invoke",
    action: "/_f/v1/action"
  }

  @socket_path "/_f/v1/socket"
  @socket_route "socket"
  @max_subscriptions 32
  @max_message_bytes 4_096
  @idle_ms 60_000
  @close_codes %{unreadable: 4400, too_big: 1009, replaced: 4409, idle: 1000, closing: 1001}

  @verbs ~w(open close title ready credential failed prefs ask settings request show card key)a
  @canvas_verbs ~w(failed prefs ask settings show card)a
  @stages ~w(load runtime)
  @key_directions ~w(previous next)

  @refusal_event "refusal"

  @page_prefix "/_c/v1/"
  @data_prefix "/_f/v1/o/"

  @canvas_modes ~w(live validation)
  @max_canvas_streams 64
  @max_installed 512
  @max_installed_name 128
  @max_installed_icon 16
  @installed_keys ~w(icon name open ref)

  @appearance_modes ~w(light dark)
  @max_safe_area 512
  @max_person_name 128
  @max_file_id 512
  @max_call 2_147_483_647
  @open_outcomes ~w(opened refused cancelled)
  @prefs_outcomes ~w(saved stale refused cancelled)
  @card_outcomes ~w(accepted refused cancelled)
  @card_set_fields ~w(title text params)
  @thread_kinds ~w(daily workspace shared)
  @shared "shared"
  @request_outcomes ~w(approved refused cancelled)
  @request_cancel_reasons ~w(busy expired dismissed)
  @declined "declined"
  @ended_reasons ~w(frame_suspended)
  @put_refusals ~w(stale full too_big invalid_argument not_found archived rate_limited unavailable)

  @frame_id ~r/\A[A-Za-z0-9_-]{8,64}\z/
  @athanor_segment ~r/\A@[a-z0-9]+(-[a-z0-9]+)*\z/
  # A function's canonical name in WIT's own grammar: an exported
  # interface's name, plain (`api`) or qualified
  # (`model:chat/chat@1.0.0`), then `#`, then the function; or a function
  # the world exports itself, alone. A word is lower-case or upper-case
  # letters and digits led by a letter, words joined by `-`.
  @wit_label "(?:[a-z][a-z0-9]*|[A-Z][A-Z0-9]*)(?:-(?:[a-z][a-z0-9]*|[A-Z][A-Z0-9]*))*"
  @wit_version "[0-9]+\\.[0-9]+\\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\\+[0-9A-Za-z.-]+)?"
  @function_name Regex.compile!(
                   "\\A(?:(?:#{@wit_label}(?::#{@wit_label})+/#{@wit_label}(?:@#{@wit_version})?" <>
                     "|#{@wit_label})#)?#{@wit_label}\\z"
                 )
  # CYFR's own ceiling on a canonical name, not WIT's.
  @max_function_name_bytes 512
  # A widget's id, as the canvas block spells it.
  @desktop_id ~r/\A[a-z][a-z0-9_-]{0,62}\z/
  @page ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @subject_id ~r/\A[A-Za-z0-9][A-Za-z0-9_.:@\/-]{0,255}\z/
  @request_id ~r/\Areq_[A-Za-z0-9_-]{16,64}\z/
  @event_token ~r/\A[0-9a-f]{32}\z/
  @accent ~r/\A#[0-9a-f]{6}\z/
  @locale ~r/\A[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8}){0,7}\z/
  @time_zone ~r/\A[A-Za-z][A-Za-z0-9_+-]{0,31}(\/[A-Za-z0-9][A-Za-z0-9_+-]{0,31}){0,2}\z/
  @control_characters ~r/[\x{0}-\x{1F}\x{7F}-\x{9F}]/u
  @max_title 120

  @typedoc "A request the frame makes of the endpoint."
  @type kind :: :invoke | :action
  @typedoc "Why a stream connection ends (`close_code/1`)."
  @type close_reason :: :unreadable | :too_big | :replaced | :idle | :closing

  @typedoc "A message the frame sends the shell."
  @type verb ::
          :open
          | :close
          | :title
          | :ready
          | :credential
          | :failed
          | :prefs
          | :ask
          | :settings
          | :request
          | :show
          | :card
          | :key

  @typedoc "The tincture a page at its address names in place of a bearer."
  @type public_identity :: %{athanor: String.t(), publisher: String.t(), name: String.t()}

  @typedoc """
  A decoded request: the kind's fields, atom-keyed, with `public` only
  when the body names a tincture by its address. An invoke names a reagent's
  function and its arguments; an action names a system operation.
  """
  @type request :: invoke_request() | action_request()

  @typedoc "A decoded invoke: the reagent, its function and the arguments."
  @type invoke_request :: %{
          required(:ref) => String.t(),
          required(:function) => String.t(),
          required(:args) => map(),
          optional(:ev) => String.t(),
          optional(:public) => public_identity()
        }

  @typedoc "A decoded action: the system operation and its arguments."
  @type action_request :: %{
          required(:operation) => String.t(),
          required(:args) => map(),
          optional(:public) => public_identity()
        }

  @typedoc "What a frame may read of a refusal."
  @type refusal_projection :: %{class: String.t(), message: String.t(), stage: String.t()}

  @typedoc "A decoded shell message."
  @type shell_message :: %{verb: verb(), frame: String.t(), args: map()}

  @doc "The wire version every body, answer and message carries as `v`."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "The request header the frame credential travels in, lowercase."
  @spec bearer_header() :: String.t()
  def bearer_header, do: @bearer_header

  @doc "The route of each request kind."
  @spec routes() :: %{kind() => String.t()}
  def routes, do: @routes

  @doc "The route `kind` is posted to."
  @spec route(kind()) :: String.t()
  def route(kind) when is_map_key(@routes, kind), do: Map.fetch!(@routes, kind)

  @doc "The request kinds."
  @spec kinds() :: [kind()]
  def kinds, do: Map.keys(@routes) |> Enum.sort()

  @doc "The shell verbs."
  @spec verbs() :: [verb()]
  def verbs, do: @verbs

  @doc """
  The shell verbs the shell takes from a canvas alone, `failed`, `prefs`,
  `ask`, `settings`, `show` and `card`: from any other frame it drops them.
  """
  @spec canvas_verbs() :: [verb()]
  def canvas_verbs, do: @canvas_verbs

  @doc "The stages a `failed` message names: the page's load, or its run after it."
  @spec stages() :: [String.t()]
  def stages, do: @stages

  @doc "Whether `id` is a widget's id, as the canvas block's `prefs` spells one."
  @spec widget?(term()) :: boolean()
  def widget?(id), do: is_binary(id) and Regex.match?(@desktop_id, id)

  @doc "Whether `page` is a page's key as Prism names its pages: a lowercase name."
  @spec page?(term()) :: boolean()
  def page?(page), do: is_binary(page) and Regex.match?(@page, page)

  @doc """
  Whether `call` numbers a frame's open, write, send or request: a whole
  number from 1 to #{@max_call}, which the answer to it carries back.
  """
  @spec call?(term()) :: boolean()
  def call?(call), do: is_integer(call) and call >= 1 and call <= @max_call

  @doc """
  Whether `id` names what a tincture is opened on: 1 to 256 characters of
  letters, digits and `_ . : @ / -`, the first a letter or a digit.
  """
  @spec subject_id?(term()) :: boolean()
  def subject_id?(id), do: is_binary(id) and Regex.match?(@subject_id, id)

  @doc """
  Whether `subject` is what a tincture is opened on: exactly `kind`, one of
  `Prima.Manifest.Tincture.subject_kinds/0`, and `id` (`subject_id?/1`).
  """
  @spec subject?(term()) :: boolean()
  def subject?(%{"kind" => kind, "id" => id} = subject) when map_size(subject) == 2,
    do: kind in Prima.Manifest.Tincture.subject_kinds() and subject_id?(id)

  def subject?(_subject), do: false

  @doc "Whether `locale` is a language tag: a BCP 47 shape of at most 8 subtags."
  @spec locale?(term()) :: boolean()
  def locale?(locale),
    do: is_binary(locale) and byte_size(locale) <= 64 and Regex.match?(@locale, locale)

  @doc "Whether `zone` is an IANA time zone's name, such as `Europe/Lisbon` or `UTC`."
  @spec time_zone?(term()) :: boolean()
  def time_zone?(zone), do: is_binary(zone) and Regex.match?(@time_zone, zone)

  @doc """
  The kinds of thread a canvas frame is bound to: a person's `daily` or
  `workspace` thread, or a `shared` one, a chat of several people whose
  canvas carries no preferences.
  """
  @spec thread_kinds() :: [String.t()]
  def thread_kinds, do: @thread_kinds

  @doc "The modes a desktop's appearance names."
  @spec appearance_modes() :: [String.t()]
  def appearance_modes, do: @appearance_modes

  @doc "The most CSS pixels a safe-area inset of the appearance names."
  @spec max_safe_area() :: pos_integer()
  def max_safe_area, do: @max_safe_area

  @doc "The most code points the person's name in a canvas's handshake takes."
  @spec max_person_name() :: pos_integer()
  def max_person_name, do: @max_person_name

  @doc """
  What an `open` comes to, as `opened` tells the frame: the shell opened
  the tincture (`opened`), refused it (`refused`, with the refusal's
  class: a subject the tincture does not take is `invalid_argument` only
  to a canvas whose `installed` names the tincture, and every other
  refusal is `not_found`, so a frame learns nothing of what is installed
  that it could not list), or did not act on it (`cancelled`).
  """
  @spec open_outcomes() :: [String.t()]
  def open_outcomes, do: @open_outcomes

  @doc """
  What a `prefs` write comes to, as `prefs` tells the canvas: written
  (`saved`), not written because another write came first (`stale`, with
  the stored document), refused (`refused`, with the refusal's class), or
  not acted on (`cancelled`).
  """
  @spec prefs_outcomes() :: [String.t()]
  def prefs_outcomes, do: @prefs_outcomes

  @doc """
  What a request comes to, as `decided` tells the frame: the person
  approved it and it ran (`approved`); it was refused, by the person
  (`declined`) or by CYFR (a refusal's class), before the person was
  asked or once they approved it (`refused`); or it ended undecided
  (`cancelled`), naming why when the shell knows (`request_cancel_reasons/0`).
  """
  @spec request_outcomes() :: [String.t()]
  def request_outcomes, do: @request_outcomes

  @doc """
  Why a request was cancelled, when `decided` says: sent while another
  request of the same frame waited (`busy`), left undecided until it
  expired (`expired`), or dismissed by the person (`dismissed`).
  """
  @spec request_cancel_reasons() :: [String.t()]
  def request_cancel_reasons, do: @request_cancel_reasons

  @doc "The reason a request the person refused names: `declined`."
  @spec declined() :: String.t()
  def declined, do: @declined

  @doc """
  Whether `name` is a function's canonical name: an exported interface's
  name as the component gives it, plain or qualified, then `#`, then the
  function (`api#ema`, `model:chat/chat@1.0.0#chat`), or a function the
  world exports itself, alone; in WIT's own grammar and at most
  #{@max_function_name_bytes} bytes, a ceiling of CYFR's own.

      iex> Prima.TinctureWire.function_name?("api#ema")
      true

      iex> Prima.TinctureWire.function_name?("model:chat/chat@1.0.0#chat")
      true

      iex> Prima.TinctureWire.function_name?("api#read_text")
      false
  """
  @spec function_name?(term()) :: boolean()
  def function_name?(name) when is_binary(name),
    do: byte_size(name) <= @max_function_name_bytes and Regex.match?(@function_name, name)

  def function_name?(_name), do: false

  @doc """
  The longest canonical function name, in bytes, that `function_name?/1`
  admits: CYFR's own ceiling, not WIT's. A reader that bounds a field
  holding a function name declares its bound from this.
  """
  @spec max_function_name_bytes() :: pos_integer()
  def max_function_name_bytes, do: @max_function_name_bytes

  @doc """
  Whether `operation` is one a request may name by its form: an
  operation's name (`tool.action`). Which of them the shell asks the
  person for is the shell's.
  """
  @spec request_operation?(term()) :: boolean()
  def request_operation?(operation),
    do: is_binary(operation) and Prima.Manifest.Tincture.operation_name?(operation)

  @doc """
  Whether `id` is a request's id: `req_` and 16 to 64 URL-safe characters,
  as `Prima.UUID7.request_id/0` mints one.
  """
  @spec request_id?(term()) :: boolean()
  def request_id?(id), do: is_binary(id) and Regex.match?(@request_id, id)

  @doc """
  Why the endpoint ended a subscription, when its `ended` says beside its
  `error`: `frame_suspended`, the frame is hidden and its credential
  suspended, so the stream opens again once the frame is shown. The
  refusal's projection never carries its reason; these are the reasons a
  frame acts on.
  """
  @spec ended_reasons() :: [String.t()]
  def ended_reasons, do: @ended_reasons

  @doc "Whether `id` is a frame id: 8 to 64 URL-safe characters."
  @spec frame_id?(term()) :: boolean()
  def frame_id?(id), do: is_binary(id) and Regex.match?(@frame_id, id)

  @doc """
  Whether `identity` names a tincture by its address: an athanor URL segment
  (`@<namespace>`), a publisher and a name, and nothing else.
  """
  @spec public_identity?(term()) :: boolean()
  def public_identity?(%{athanor: athanor, publisher: publisher, name: name} = identity)
      when map_size(identity) == 3 and is_binary(athanor) do
    Regex.match?(@athanor_segment, athanor) and
      Prima.EntryRef.validate_ref_parts(publisher, name) == :ok
  end

  def public_identity?(_identity), do: false

  @doc """
  The name of the last event a page's handler hears of a stream the
  endpoint ended with a refusal (`ended` carrying `error`).
  """
  @spec refusal_event() :: String.t()
  def refusal_event, do: @refusal_event

  # ---- the bearer ------------------------------------------------------------

  @doc "The header value that carries `credential`."
  @spec bearer(String.t()) :: String.t()
  def bearer(credential) when is_binary(credential) and credential != "",
    do: "Bearer " <> credential

  @doc """
  The credential a header value carries, or `:error` for a value that is
  not `Bearer <credential>` with a credential free of whitespace.
  """
  @spec read_bearer(term()) :: {:ok, String.t()} | :error
  def read_bearer("Bearer " <> credential) do
    if credential != "" and not String.match?(credential, ~r/\s/),
      do: {:ok, credential},
      else: :error
  end

  def read_bearer(_value), do: :error

  # ---- requests --------------------------------------------------------------

  @doc """
  The JSON body of a `kind` request with `fields` (atom-keyed, as
  `decode_request/2` answers), naming the tincture by its address when
  `fields` carry `public`.
  """
  @spec request(kind(), map()) :: map()
  def request(kind, %{public: %{athanor: athanor, publisher: publisher, name: name}} = fields) do
    kind
    |> request(Map.delete(fields, :public))
    |> Map.put("public", %{"athanor" => athanor, "publisher" => publisher, "name" => name})
  end

  def request(:invoke, %{ev: ev} = fields),
    do: fields |> Map.delete(:ev) |> then(&request(:invoke, &1)) |> Map.put("ev", ev)

  def request(:invoke, %{ref: ref, function: function, args: args}),
    do: %{"v" => @version, "ref" => ref, "function" => function, "args" => args}

  def request(:action, %{operation: operation, args: args}),
    do: %{"v" => @version, "operation" => operation, "args" => args}

  @doc """
  A decoded `kind` request body, or `{:error, sentence}`: a body at no
  version or another, a missing or malformed field, a field the kind
  does not carry, an invoke's `ev` that is no event token, or a `public`
  that names no tincture by its address.
  """
  @spec decode_request(kind(), term()) :: {:ok, request()} | {:error, String.t()}
  def decode_request(kind, %{"v" => @version} = body) when is_map_key(@routes, kind) do
    with :ok <- only(body, ["public" | fields(kind)]),
         {:ok, fields} <- fields(kind, body) do
      public(fields, body)
    end
  end

  def decode_request(kind, %{}) when is_map_key(@routes, kind),
    do: {:error, "the body carries no wire version #{@version}"}

  def decode_request(kind, _body) when is_map_key(@routes, kind),
    do: {:error, "the body must be an object"}

  defp fields(:invoke), do: ~w(v ref function args ev)
  defp fields(:action), do: ~w(v operation args)

  defp fields(:invoke, body) do
    with {:ok, ref} <- reagent_ref(body["ref"]),
         {:ok, function} <- function(body["function"]),
         {:ok, args} <- args(body) do
      ev(%{ref: ref, function: function, args: args}, body)
    end
  end

  defp fields(:action, body) do
    with {:ok, operation} <- system_operation(body["operation"]),
         {:ok, args} <- args(body) do
      {:ok, %{operation: operation, args: args}}
    end
  end

  defp ev(fields, %{"ev" => ev}) do
    if event_token?(ev),
      do: {:ok, Map.put(fields, :ev, ev)},
      else: {:error, "ev must be an event token: 32 lowercase hexadecimal digits"}
  end

  defp ev(fields, _body), do: {:ok, fields}

  @doc """
  Whether `value` is an event token: what the SDK mints for an invoke
  whose page hears its run's events, 32 lowercase hexadecimal digits.
  """
  @spec event_token?(term()) :: boolean()
  def event_token?(value) when is_binary(value), do: Regex.match?(@event_token, value)
  def event_token?(_value), do: false

  @public_refusal "public must name a tincture by its address: athanor, publisher and name"

  defp public(fields, %{"public" => %{} = public}) when map_size(public) == 3 do
    identity = %{
      athanor: public["athanor"],
      publisher: public["publisher"],
      name: public["name"]
    }

    if public_identity?(identity),
      do: {:ok, Map.put(fields, :public, identity)},
      else: {:error, @public_refusal}
  end

  defp public(_fields, %{"public" => _other}), do: {:error, @public_refusal}
  defp public(fields, _body), do: {:ok, fields}

  defp reagent_ref(ref) do
    case is_binary(ref) and Prima.EntryRef.parse(ref) do
      {:ok, %{kind: "r"}} -> {:ok, ref}
      _other -> {:error, "ref must be a reagent's reference"}
    end
  end

  defp function(function) do
    if function_name?(function),
      do: {:ok, function},
      else: {:error, "function must be a function's canonical name"}
  end

  defp system_operation(operation) do
    if Prima.Manifest.Tincture.operation_name?(operation),
      do: {:ok, operation},
      else: {:error, "operation must be an operation name (tool.action)"}
  end

  defp args(body) do
    case Map.get(body, "args", %{}) do
      %{} = args -> {:ok, args}
      _other -> {:error, "args must be an object"}
    end
  end

  # ---- answers ---------------------------------------------------------------

  @doc "The answer to an `invoke` or `action` request that succeeded."
  @spec result(term()) :: map()
  def result(value), do: %{"v" => @version, "ok" => true, "result" => value}

  @doc "The answer to a request that was refused: the refusal's class, message and stage."
  @spec refusal(Prima.Refusal.t()) :: map()
  def refusal(%Prima.Refusal{} = refusal),
    do: %{"v" => @version, "ok" => false, "error" => projection(refusal)}

  defp projection(%Prima.Refusal{} = refusal) do
    %{
      "class" => Atom.to_string(refusal.class),
      "message" => refusal.message,
      "stage" => Atom.to_string(refusal.stage)
    }
  end

  @doc """
  An answer read back: `{:ok, result}`, `{:refused, projection}` for a
  refusal whose class is one of `Prima.Refusal`'s, and
  `{:error, :invalid_answer}` for anything else.
  """
  @spec decode_answer(kind(), term()) ::
          {:ok, term()} | {:refused, refusal_projection()} | {:error, :invalid_answer}
  def decode_answer(kind, %{"v" => @version, "ok" => true, "result" => value} = answer)
      when is_map_key(@routes, kind) and map_size(answer) == 3,
      do: {:ok, value}

  def decode_answer(kind, %{"v" => @version, "ok" => false, "error" => error} = answer)
      when is_map_key(@routes, kind) and map_size(answer) == 3 do
    case read_projection(error) do
      {:ok, projection} -> {:refused, projection}
      :error -> {:error, :invalid_answer}
    end
  end

  def decode_answer(kind, _answer) when is_map_key(@routes, kind), do: {:error, :invalid_answer}

  defp read_projection(%{"class" => class, "message" => message, "stage" => stage} = error)
       when map_size(error) == 3 and is_binary(message) and stage in ["admission", "execution"] do
    if class in Enum.map(Prima.Refusal.classes(), &Atom.to_string/1),
      do: {:ok, %{class: class, message: message, stage: stage}},
      else: :error
  end

  defp read_projection(_error), do: :error

  @doc "The content type of an answer streamed as lines."
  @spec stream_type() :: String.t()
  def stream_type, do: @stream_type

  @doc "One line of an answer streamed as lines: `object` as JSON, ended by a newline."
  @spec line(map()) :: String.t()
  def line(object) when is_map(object), do: Jason.encode!(object) <> "\n"

  @doc """
  An answer read back as the stream of lines it is: `{:ok, events,
  answer}`, the objects of every line before the last, none of which
  carries `ok`, and the last read as `decode_answer/2` reads it. A body
  with a line that is not a JSON object, an event that carries `ok`, or
  a last line that is no answer is `{:error, :invalid_answer}`.
  """
  @spec decode_stream(kind(), String.t()) ::
          {:ok, [map()], {:ok, term()} | {:refused, refusal_projection()}}
          | {:error, :invalid_answer}
  def decode_stream(kind, body) when is_map_key(@routes, kind) and is_binary(body) do
    with {:ok, objects} <- objects(String.split(body, "\n"), []),
         {events, [last]} <- Enum.split(objects, -1),
         false <- Enum.any?(events, &is_map_key(&1, "ok")) do
      case decode_answer(kind, last) do
        {:error, :invalid_answer} -> {:error, :invalid_answer}
        answer -> {:ok, events, answer}
      end
    else
      _invalid -> {:error, :invalid_answer}
    end
  end

  # Each line's object, the text after the last newline being a last line
  # only when it is not empty.
  defp objects([""], acc), do: {:ok, Enum.reverse(acc)}
  defp objects([], acc), do: {:ok, Enum.reverse(acc)}

  defp objects([line | rest], acc) do
    case Jason.decode(line) do
      {:ok, %{} = object} -> objects(rest, [object | acc])
      _not_an_object -> :error
    end
  end

  # ---- the stream connection -------------------------------------------------

  @doc "A tincture's stream connection, `/_f/v1/socket`."
  @spec socket_path() :: String.t()
  def socket_path, do: @socket_path

  @doc """
  A canvas open's stream connection: `data_path/1` and `socket`. A frame
  id outside its grammar raises.
  """
  @spec socket_path(String.t()) :: String.t()
  def socket_path(frame_id), do: data_path(frame_id) <> @socket_route

  @doc "The most subscriptions one stream connection carries at once."
  @spec max_subscriptions() :: pos_integer()
  def max_subscriptions, do: @max_subscriptions

  @doc """
  The most payload bytes of one message a frame sends over its stream
  connection, whether it arrives in one WebSocket frame or several.
  """
  @spec max_message_bytes() :: pos_integer()
  def max_message_bytes, do: @max_message_bytes

  @doc "How long a stream connection that holds no subscription stays open, in milliseconds."
  @spec idle_ms() :: pos_integer()
  def idle_ms, do: @idle_ms

  @doc """
  The WebSocket close code a stream connection ends with: `unreadable`
  (a message that does not read as the wire's), `too_big` (a message
  over `max_message_bytes/0`), `replaced` (a newer connection of the same
  frame), `idle` or `closing` (its CYFR's opening is closing).
  """
  @spec close_code(close_reason()) :: pos_integer()
  def close_code(reason) when is_map_key(@close_codes, reason),
    do: Map.fetch!(@close_codes, reason)

  @doc "Every close code a stream connection ends with, by its reason."
  @spec close_codes() :: %{close_reason() => pos_integer()}
  def close_codes, do: @close_codes

  @doc "Whether `sub` is a subscription's number: a whole number from 1 to 2,147,483,647."
  @spec subscription?(term()) :: boolean()
  def subscription?(sub), do: is_integer(sub) and sub >= 1 and sub <= @max_call

  @doc "A `subscribe` message, as the frame sends it."
  @spec subscribe(pos_integer(), String.t(), String.t(), String.t() | nil) :: map()
  def subscribe(sub, credential, stream, subject) do
    %{
      "v" => @version,
      "type" => "subscribe",
      "sub" => sub,
      "credential" => credential,
      "stream" => stream,
      "subject" => subject
    }
  end

  @doc "An `unsubscribe` message, as the frame sends it."
  @spec unsubscribe(pos_integer()) :: map()
  def unsubscribe(sub), do: %{"v" => @version, "type" => "unsubscribe", "sub" => sub}

  @doc """
  A `put` message, as the frame sends it: call `call` sets `key` to `value`
  (null removes it) over `base`, the revision the edit began on (0 for a
  key never there), marked a send when `send`.
  """
  @spec put(pos_integer(), String.t(), term(), non_neg_integer(), boolean()) :: map()
  def put(call, key, value, base, send) do
    %{
      "v" => @version,
      "type" => "put",
      "call" => call,
      "key" => key,
      "value" => value,
      "base" => base,
      "send" => send
    }
  end

  @doc "A `tell` message, as the frame sends it: `value` to its scope's other frames."
  @spec tell(term()) :: map()
  def tell(value), do: %{"v" => @version, "type" => "tell", "value" => value}

  @subscribe_keys ~w(credential stream sub subject type v)
  @put_keys ~w(base call key send type v value)
  @tell_keys ~w(type v value)

  @doc """
  A message the frame sent, decoded from its JSON: `{:ok, {:subscribe,
  fields}}` (atom-keyed `sub`, `credential`, `stream` and `subject`),
  `{:ok, {:unsubscribe, sub}}`, `{:ok, {:put, fields}}` (atom-keyed `call`,
  `key`, `value`, `base` and `send`), `{:ok, {:tell, value}}`,
  `{:refused, sub, sentence}` for a `subscribe` whose number reads and
  whose other fields do not, which refuses that subscription alone, and
  `{:error, sentence}` for anything else, of which no subscription can be
  told: a `put` or a `tell` the frame's SDK would never send among them.
  What a put's key may be is the store's to refuse.
  """
  @spec decode_message(term()) ::
          {:ok,
           {:subscribe, map()}
           | {:unsubscribe, pos_integer()}
           | {:put, map()}
           | {:tell, term()}}
          | {:refused, pos_integer(), String.t()}
          | {:error, String.t()}
  def decode_message(%{"v" => @version, "type" => "subscribe", "sub" => sub} = message) do
    if subscription?(sub) do
      case subscription_fields(message) do
        {:ok, fields} -> {:ok, {:subscribe, Map.put(fields, :sub, sub)}}
        {:error, sentence} -> {:refused, sub, sentence}
      end
    else
      {:error, sub_sentence()}
    end
  end

  def decode_message(%{"v" => @version, "type" => "unsubscribe", "sub" => sub} = message)
      when map_size(message) == 3 do
    if subscription?(sub), do: {:ok, {:unsubscribe, sub}}, else: {:error, sub_sentence()}
  end

  def decode_message(%{"v" => @version, "type" => "put"} = message) do
    if Enum.sort(Map.keys(message)) == @put_keys and call?(message["call"]) and
         is_binary(message["key"]) and String.valid?(message["key"]) and
         revision?(message["base"]) and is_boolean(message["send"]),
       do:
         {:ok,
          {:put,
           %{
             call: message["call"],
             key: message["key"],
             value: message["value"],
             base: message["base"],
             send: message["send"]
           }}},
       else: {:error, Prima.Refusal.message(:invalid_params)}
  end

  def decode_message(%{"v" => @version, "type" => "tell"} = message) do
    if Enum.sort(Map.keys(message)) == @tell_keys,
      do: {:ok, {:tell, message["value"]}},
      else: {:error, Prima.Refusal.message(:invalid_params)}
  end

  def decode_message(%{"v" => @version, "type" => type})
      when type in ["subscribe", "unsubscribe"],
      do: {:error, "#{type} carries exactly v, type, sub and its own fields"}

  def decode_message(%{"v" => @version}),
    do: {:error, "a message is a subscribe, an unsubscribe, a put or a tell"}

  def decode_message(%{}), do: {:error, "the message carries no wire version #{@version}"}
  def decode_message(_message), do: {:error, "a message is a JSON object"}

  defp sub_sentence, do: "sub must be a whole number from 1 to #{@max_call}"

  defp subscription_fields(message) do
    credential = Map.get(message, "credential")
    stream = Map.get(message, "stream")
    subject = Map.get(message, "subject")

    cond do
      Enum.sort(Map.keys(message)) != @subscribe_keys ->
        {:error, "subscribe carries exactly v, type, sub, credential, stream and subject"}

      not (is_binary(credential) and credential != "" and
               not String.match?(credential, ~r/\s/)) ->
        {:error, "credential must be the frame credential"}

      not Prima.Manifest.Tincture.stream_name?(stream) ->
        {:error, "stream must be a stream name"}

      not (is_nil(subject) or Prima.Manifest.Tincture.literal_subject?(subject)) ->
        {:error, "subject must be a literal subject or null"}

      true ->
        {:ok, %{credential: credential, stream: stream, subject: subject}}
    end
  end

  @doc "`subscribed`: subscription `sub` is open."
  @spec subscribed(pos_integer()) :: map()
  def subscribed(sub), do: %{"v" => @version, "type" => "subscribed", "sub" => sub}

  @doc """
  One `event` of subscription `sub` to `stream` with `subject`: `id` the
  payload's sequence number (nil for a topic that carries none) and
  `data` the projected payload.
  """
  @spec event(pos_integer(), String.t(), String.t() | nil, non_neg_integer() | nil, term()) ::
          map()
  def event(sub, stream, subject, id, data)
      when (is_nil(id) or (is_integer(id) and id >= 0)) and is_binary(stream) do
    %{
      "v" => @version,
      "type" => "event",
      "sub" => sub,
      "stream" => stream,
      "subject" => subject,
      "id" => id,
      "data" => data
    }
  end

  @doc """
  `snapshot`: the items subscription `sub` was handed since it opened, or
  since its last `resync`, are its stream's whole picture as of `at`, and,
  for a stream whose refresh answers its picture's revision (`frame.state`),
  as of `revision`, which an empty picture carries too: the frame drops a
  later item at or below it.
  """
  @spec snapshot(pos_integer(), DateTime.t(), non_neg_integer() | nil) :: map()
  def snapshot(sub, %DateTime{} = at, revision \\ nil) do
    snapshot = %{
      "v" => @version,
      "type" => "snapshot",
      "sub" => sub,
      "at" => DateTime.to_iso8601(at)
    }

    cond do
      is_nil(revision) -> snapshot
      revision?(revision) -> Map.put(snapshot, "revision", revision)
      true -> raise ArgumentError, "a picture's revision is a whole number from 0"
    end
  end

  @doc "`resync`: a fresh picture of subscription `sub`'s stream follows and replaces the last."
  @spec resync(pos_integer()) :: map()
  def resync(sub), do: %{"v" => @version, "type" => "resync", "sub" => sub}

  @doc """
  `stale`: subscription `sub`'s picture, taken at `at`, is its stream's
  bound old, and no fresh picture came.
  """
  @spec stale(pos_integer(), DateTime.t()) :: map()
  def stale(sub, %DateTime{} = at),
    do: %{"v" => @version, "type" => "stale", "sub" => sub, "at" => DateTime.to_iso8601(at)}

  @doc """
  `ended`: subscription `sub` ended, with `refusal`'s projection as
  `error` when the endpoint ended it for a reason the frame should know,
  and its reason as `reason` when that is one of `ended_reasons/0`.
  """
  @spec ended(pos_integer(), Prima.Refusal.t() | nil) :: map()
  def ended(sub, nil), do: %{"v" => @version, "type" => "ended", "sub" => sub}

  def ended(sub, %Prima.Refusal{} = refusal) do
    ended = Map.put(ended(sub, nil), "error", projection(refusal))
    reason = if is_atom(refusal.reason), do: Atom.to_string(refusal.reason)

    if reason in @ended_reasons, do: Map.put(ended, "reason", reason), else: ended
  end

  @doc """
  Why a put was refused, as `refused/2` names it: `stale` (another put
  landed on the key first; the key's revision and value come with it),
  `full`, `too_big`, `invalid_argument` (a malformed key, among them),
  `not_found` (the seat, the share or the credential gone), `archived`,
  `rate_limited` and `unavailable`.
  """
  @spec put_refusals() :: [String.t()]
  def put_refusals, do: @put_refusals

  @doc "`saved`: put `call` landed at `revision`, the key's stored one."
  @spec saved(pos_integer(), non_neg_integer()) :: map()
  def saved(call, revision) do
    unless call?(call) and revision?(revision),
      do: raise(ArgumentError, "saved names the put's call and its revision")

    %{"v" => @version, "type" => "saved", "call" => call, "revision" => revision}
  end

  @doc """
  `refused`: put `call` wrote nothing, for `reason`, one of
  `put_refusals/0`. `{:stale, revision, value}` is `stale` with the key's
  revision and value as they stand, `value` nil for a key absent at
  commit (revision 0), which carries no `value`. A value outside the wire
  raises.
  """
  @spec refused(pos_integer(), String.t() | {:stale, non_neg_integer(), term()}) :: map()
  def refused(call, {:stale, revision, value}) do
    unless call?(call) and revision?(revision),
      do: raise(ArgumentError, "a stale put names its call and the key's revision")

    stale = %{
      "v" => @version,
      "type" => "refused",
      "call" => call,
      "reason" => "stale",
      "revision" => revision
    }

    if is_nil(value), do: stale, else: Map.put(stale, "value", value)
  end

  def refused(call, reason) do
    unless call?(call) and reason in @put_refusals and reason != "stale",
      do: raise(ArgumentError, "refused names the put's call and one of put_refusals/0")

    %{"v" => @version, "type" => "refused", "call" => call, "reason" => reason}
  end

  # ---- a canvas --------------------------------------------------------------

  @doc "The modes a canvas frame is opened in: shown live, or trialled in validation."
  @spec canvas_modes() :: [String.t()]
  def canvas_modes, do: @canvas_modes

  @doc "The most streams a canvas's handshake names."
  @spec max_canvas_streams() :: pos_integer()
  def max_canvas_streams, do: @max_canvas_streams

  @doc "The most tinctures the shell's `installed` message to a canvas names."
  @spec max_installed() :: pos_integer()
  def max_installed, do: @max_installed

  @doc "The most code points a tincture's name in `installed` takes."
  @spec max_installed_name() :: pos_integer()
  def max_installed_name, do: @max_installed_name

  @doc "The most code points a tincture's icon in `installed` takes."
  @spec max_installed_icon() :: pos_integer()
  def max_installed_icon, do: @max_installed_icon

  @doc "The keys of one tincture in `installed`, each present, sorted."
  @spec installed_keys() :: [String.t()]
  def installed_keys, do: @installed_keys

  @doc """
  The prefix every canvas page's path begins with, `/_c/v1/`: the segment
  after it is the asset credential, which a log or a telemetry span must
  never carry (`CyfrWeb.Plugs.ScrubTinctureCredentials`).
  """
  @spec page_prefix() :: String.t()
  def page_prefix, do: @page_prefix

  @doc """
  The page of a canvas open: `/_c/v1/<credential>/<frame id>`. A
  credential outside `Prima.TinctureUrl.credential?/1` or a frame id
  outside `frame_id?/1` raises.
  """
  @spec page_path(String.t(), String.t()) :: String.t()
  def page_path(credential, frame_id) do
    unless Prima.TinctureUrl.credential?(credential),
      do: raise(ArgumentError, "an asset credential is opaque, URL-safe and bounded")

    @page_prefix <> credential <> "/" <> frame!(frame_id)
  end

  @doc "The data prefix of a canvas open: `/_f/v1/o/<frame id>/`. A frame id outside its grammar raises."
  @spec data_path(String.t()) :: String.t()
  def data_path(frame_id), do: @data_prefix <> frame!(frame_id) <> "/"

  @doc """
  The shell's answer to canvas frame `frame_id`'s handshake: exactly
  `credential` and `canvas`, which holds exactly `mode`, the frame's own
  `data_path`, `streams`, each stream exactly `name` and `subject`, and
  the desktop's `prefs`, `appearance` and `person` from `desktop`
  (string-keyed, as the module doc spells them), with its `thread` when
  `desktop` carries one.

  Every argument is CYFR's own, so one outside the wire raises an
  `ArgumentError` whose sentence names no value, since the credential is
  one: a credential that is not a non-empty string, a mode that is not
  one of `canvas_modes/0`, a frame id outside `frame_id?/1`, streams
  that are not a list of at most `max_canvas_streams/0` distinct
  `%{"name", "subject"}` objects, each a stream name and a string or nil,
  or a `desktop` whose `prefs`, `appearance`, `person` or `thread` is not
  the wire's.
  """
  @spec canvas_handshake(String.t(), String.t(), String.t(), [map()], map()) :: map()
  def canvas_handshake(frame_id, credential, mode, streams, desktop) do
    unless is_binary(credential) and credential != "",
      do: raise(ArgumentError, "a canvas's handshake carries the frame credential")

    unless mode in @canvas_modes,
      do: raise(ArgumentError, "a canvas's mode is #{Enum.join(@canvas_modes, " or ")}")

    unless canvas_streams?(streams),
      do:
        raise(
          ArgumentError,
          "a canvas's handshake names at most #{@max_canvas_streams} distinct streams, " <>
            "each exactly a stream name and a subject"
        )

    {thread, desktop} = if is_map(desktop), do: Map.pop(desktop, "thread"), else: {nil, desktop}
    shared? = match?(%{"kind" => @shared}, thread)

    case desktop do
      %{"appearance" => appearance, "person" => person}
      when map_size(desktop) == 3 or (shared? and map_size(desktop) == 2) ->
        prefs = Map.get(desktop, "prefs")

        unless if(shared?, do: is_nil(prefs), else: prefs?(prefs)),
          do:
            raise(
              ArgumentError,
              "a canvas's prefs are exactly a document and its revision, and a shared thread's none"
            )

        unless appearance?(appearance),
          do:
            raise(
              ArgumentError,
              "a canvas's appearance is exactly mode, accent, locale, time_zone and safe_areas"
            )

        unless person?(person),
          do: raise(ArgumentError, "a canvas's person is exactly a name, or none")

        unless is_nil(thread) or thread?(thread),
          do: raise(ArgumentError, "a canvas's thread is exactly a kind, an id and a title")

        canvas = %{
          "mode" => mode,
          "data_path" => data_path(frame_id),
          "streams" => streams,
          "appearance" => appearance,
          "person" => person
        }

        canvas = if shared?, do: canvas, else: Map.put(canvas, "prefs", prefs)

        %{
          "credential" => credential,
          "canvas" => if(thread, do: Map.put(canvas, "thread", thread), else: canvas)
        }

      _other ->
        raise ArgumentError,
              "a canvas's handshake carries exactly prefs, appearance and person, and perhaps a " <>
                "thread; a shared thread's carries no prefs"
    end
  end

  @doc """
  The shell's answer to a tincture frame's handshake: its credential, and the
  subject it was opened on when it was opened on one. A credential that
  is not a non-empty string, or a subject outside `subject?/1`, raises.
  """
  @spec frame_handshake(String.t(), map() | nil) :: map()
  def frame_handshake(credential, subject) do
    unless is_binary(credential) and credential != "",
      do: raise(ArgumentError, "a frame's handshake carries the frame credential")

    cond do
      is_nil(subject) -> %{"credential" => credential}
      subject?(subject) -> %{"credential" => credential, "subject" => subject}
      true -> raise ArgumentError, "a frame's subject is exactly a kind and an id"
    end
  end

  @doc """
  The `opened` message's arguments: open `call` came to `outcome`, with the
  refusal's class `reason` exactly when refused. A value outside the wire
  raises.
  """
  @spec opened(pos_integer(), String.t(), String.t() | nil) :: map()
  def opened(call, outcome, reason \\ nil) do
    unless call?(call), do: raise(ArgumentError, "opened names the open's call")
    answered(%{"call" => call, "outcome" => outcome}, outcome, reason, @open_outcomes)
  end

  @doc """
  The `prefs` message's arguments: write `call` came to `outcome`, and
  the shell now holds `document` at `revision`, with the refusal's class
  `reason` exactly when refused. A value outside the wire raises.
  """
  @spec prefs_answer(pos_integer(), String.t(), map(), non_neg_integer(), String.t() | nil) ::
          map()
  def prefs_answer(call, outcome, document, revision, reason \\ nil) do
    unless call?(call), do: raise(ArgumentError, "a prefs answer names the write's call")

    unless prefs?(%{"document" => document, "revision" => revision}),
      do: raise(ArgumentError, "a prefs answer carries a document and its revision")

    %{"call" => call, "outcome" => outcome, "document" => document, "revision" => revision}
    |> answered(outcome, reason, @prefs_outcomes)
  end

  @doc """
  The `card` answer's arguments: send `call` came to `outcome`: every act
  written (`accepted`); refused with nothing written (`refused`), with the
  refusal's class `reason` and the index `at` of the entry refused, and,
  exactly when that class is `stale`, the card's `revision` that stands
  now, which the change named an older one than; or not run, since the
  canvas was not shown live or its socket was down (`cancelled`, naming no
  reason). A value outside the wire raises.
  """
  @spec card_answer(
          pos_integer(),
          String.t(),
          String.t() | nil,
          non_neg_integer() | nil,
          non_neg_integer() | nil
        ) :: map()
  def card_answer(call, outcome, reason \\ nil, at \\ nil, revision \\ nil) do
    unless call?(call), do: raise(ArgumentError, "a card answer names the send's call")
    args = %{"call" => call, "outcome" => outcome}
    classes = Enum.map(Prima.Refusal.classes(), &Atom.to_string/1)
    stale? = reason == "stale"

    cond do
      outcome not in @card_outcomes ->
        raise ArgumentError, "an outcome is one of #{Enum.join(@card_outcomes, ", ")}"

      outcome == "refused" and reason in classes and is_integer(at) and at >= 0 and
          stale? == revision?(revision) ->
        args
        |> Map.merge(%{"reason" => reason, "at" => at})
        |> then(&if(stale?, do: Map.put(&1, "revision", revision), else: &1))

      outcome == "refused" ->
        raise ArgumentError,
              "a refused send names its refusal's class and the entry refused, " <>
                "and a stale one the revision that stands"

      is_nil(reason) and is_nil(at) and is_nil(revision) ->
        args

      true ->
        raise ArgumentError, "only a refused send names a reason and an entry"
    end
  end

  defp revision?(revision), do: is_integer(revision) and revision >= 0

  @doc """
  Whether a canvas's send of acts on cards is told to Aqua: it is when
  any of its acts is, and every act is but a change whose `set` holds
  `params` alone, which starts no turn and reaches Aqua only as it reads
  the card. `acts` are entries as `card` takes them, or the acts card
  rows keep (`Prima.Card`), which read the same.
  """
  @spec told?([map()]) :: boolean()
  def told?(acts) when is_list(acts), do: Enum.any?(acts, &(not params_alone?(&1)))

  defp params_alone?(%{"act" => "change", "set" => set})
       when is_map(set) and map_size(set) == 1 and is_map_key(set, "params"),
       do: true

  defp params_alone?(_act), do: false

  @doc """
  The `requested` message's arguments: request `call` waits for the
  person as the request `request`. A value outside the wire raises.
  """
  @spec requested(pos_integer(), String.t()) :: map()
  def requested(call, request) do
    unless call?(call), do: raise(ArgumentError, "requested names the request's call")
    unless request_id?(request), do: raise(ArgumentError, "requested names a request id")
    %{"call" => call, "request" => request}
  end

  @doc """
  The `decided` message's arguments: request `call` came to `outcome`,
  with `reason`: `declined` or a refusal's class exactly when refused, or
  one of `request_cancel_reasons/0` when cancelled for it. A value outside
  the wire raises.
  """
  @spec decided(pos_integer(), String.t(), String.t() | nil) :: map()
  def decided(call, outcome, reason \\ nil) do
    unless call?(call), do: raise(ArgumentError, "decided names the request's call")
    classes = [@declined | Enum.map(Prima.Refusal.classes(), &Atom.to_string/1)]
    args = %{"call" => call, "outcome" => outcome}

    cond do
      outcome not in @request_outcomes ->
        raise ArgumentError, "an outcome is one of #{Enum.join(@request_outcomes, ", ")}"

      outcome == "refused" and reason in classes ->
        Map.put(args, "reason", reason)

      outcome == "refused" ->
        raise ArgumentError, "a refused request names declined or its refusal's class"

      outcome == "cancelled" and reason in @request_cancel_reasons ->
        Map.put(args, "reason", reason)

      is_nil(reason) ->
        args

      true ->
        raise ArgumentError, "only a refused or a cancelled request names a reason"
    end
  end

  defp answered(args, outcome, reason, outcomes) do
    classes = Enum.map(Prima.Refusal.classes(), &Atom.to_string/1)

    cond do
      outcome not in outcomes ->
        raise ArgumentError, "an outcome is one of #{Enum.join(outcomes, ", ")}"

      outcome == "refused" and reason in classes ->
        Map.put(args, "reason", reason)

      outcome == "refused" ->
        raise ArgumentError, "a refused outcome names its refusal's class"

      is_nil(reason) ->
        args

      true ->
        raise ArgumentError, "only a refused outcome names a reason"
    end
  end

  defp prefs?(%{"document" => document, "revision" => revision} = prefs)
       when map_size(prefs) == 2,
       do: is_map(document) and not is_struct(document) and is_integer(revision) and revision >= 0

  defp prefs?(_prefs), do: false

  defp appearance?(
         %{
           "mode" => mode,
           "accent" => accent,
           "locale" => locale,
           "time_zone" => zone,
           "safe_areas" => areas
         } = appearance
       )
       when map_size(appearance) == 5 do
    mode in @appearance_modes and is_binary(accent) and Regex.match?(@accent, accent) and
      locale?(locale) and time_zone?(zone) and safe_areas?(areas)
  end

  defp appearance?(_appearance), do: false

  defp safe_areas?(%{"top" => _, "right" => _, "bottom" => _, "left" => _} = areas)
       when map_size(areas) == 4,
       do: Enum.all?(Map.values(areas), &(is_integer(&1) and &1 in 0..@max_safe_area))

  defp safe_areas?(_areas), do: false

  defp person?(%{"name" => nil} = person) when map_size(person) == 1, do: true

  defp person?(%{"name" => name} = person) when map_size(person) == 1,
    do: bounded_text?(name, @max_person_name)

  defp person?(_person), do: false

  defp thread?(%{"kind" => kind, "id" => id, "title" => title} = thread)
       when map_size(thread) == 3,
       do: kind in @thread_kinds and subject_id?(id) and bounded_text?(title, @max_title)

  defp thread?(_thread), do: false

  # Text of 1 to `max` code points with no control character.
  defp bounded_text?(text, max) do
    is_binary(text) and String.valid?(text) and String.length(text) > 0 and
      length(String.codepoints(text)) <= max and not Regex.match?(@control_characters, text)
  end

  defp frame!(frame_id) do
    if frame_id?(frame_id),
      do: frame_id,
      else: raise(ArgumentError, "a frame id is 8 to 64 URL-safe characters")
  end

  # A list's length is counted only once it is known to be proper:
  # `length/1` raises on an improper list, and its report prints the list.
  defp canvas_streams?(streams) do
    case proper_length(streams, 0) do
      count when is_integer(count) and count <= @max_canvas_streams ->
        Enum.all?(streams, &canvas_stream?/1) and Enum.uniq(streams) == streams

      _improper_or_long ->
        false
    end
  end

  defp proper_length([], count), do: count
  defp proper_length([_head | tail], count), do: proper_length(tail, count + 1)
  defp proper_length(_improper_tail, _count), do: nil

  # A stream `subscribe` could name: the stream-name grammar and a
  # subject that is a string or null.
  defp canvas_stream?(%{"name" => name, "subject" => subject} = stream)
       when map_size(stream) == 2 do
    Prima.Manifest.Tincture.stream_name?(name) and
      (is_nil(subject) or (is_binary(subject) and String.valid?(subject)))
  end

  defp canvas_stream?(_stream), do: false

  # ---- shell messages --------------------------------------------------------

  @doc "The message the frame `frame_id` posts for `verb`."
  @spec shell_message(verb(), String.t(), map()) :: map()
  def shell_message(verb, frame_id, args \\ %{}) when verb in @verbs and is_map(args),
    do: %{"v" => @version, "verb" => Atom.to_string(verb), "frame" => frame_id, "args" => args}

  @doc """
  A shell message read back, or `{:error, sentence}`: another version, a
  verb that is none of `verbs/0`, a frame id that is not one, or arguments
  the verb does not take.
  """
  @spec decode_shell_message(term()) :: {:ok, shell_message()} | {:error, String.t()}
  def decode_shell_message(%{"v" => @version} = message) do
    with :ok <- only(message, ~w(v verb frame args)),
         {:ok, verb} <- verb(message["verb"]),
         :ok <- frame(message["frame"]),
         {:ok, args} <- shell_args(verb, Map.get(message, "args", %{})) do
      {:ok, %{verb: verb, frame: message["frame"], args: args}}
    end
  end

  def decode_shell_message(%{}), do: {:error, "the message carries no wire version #{@version}"}
  def decode_shell_message(_message), do: {:error, "the message must be an object"}

  defp verb(name) do
    case Enum.find(@verbs, &(Atom.to_string(&1) == name)) do
      nil -> {:error, "verb must be one of #{Enum.join(@verbs, ", ")}"}
      verb -> {:ok, verb}
    end
  end

  defp frame(id), do: if(frame_id?(id), do: :ok, else: {:error, "frame must be a frame id"})

  defp shell_args(:open, %{"ref" => ref, "call" => call} = args)
       when map_size(args) in [2, 3] do
    cond do
      not match?({:ok, %{kind: "t"}}, Prima.EntryRef.parse(ref)) ->
        {:error, "open names a tincture reference"}

      not call?(call) ->
        {:error, "open names its call"}

      map_size(args) == 2 ->
        {:ok, args}

      subject?(Map.get(args, "subject")) ->
        {:ok, args}

      true ->
        {:error, "open's subject is exactly a kind the tinctures accept and an id"}
    end
  end

  # A card's link: the card, the revision whose text the page read it
  # from, and the address. Whether the card's stored text holds it is the
  # shell's to read (`Prima.Links.of/1`).
  defp shell_args(
         :open,
         %{"card" => card, "revision" => revision, "url" => url, "call" => call} = args
       )
       when map_size(args) == 4 do
    if subject_id?(card) and revision?(revision) and is_binary(url) and url != "" and
         String.valid?(url) and call?(call),
       do: {:ok, args},
       else: {:error, Prima.Refusal.message(:invalid_params)}
  end

  defp shell_args(:open, _args),
    do: {:error, "open names a tincture reference, or a card's link, and its call"}

  defp shell_args(:title, %{"title" => title} = args)
       when map_size(args) == 1 and is_binary(title) and title != "" do
    if String.length(title) <= @max_title,
      do: {:ok, args},
      else: {:error, "a title is at most #{@max_title} characters"}
  end

  defp shell_args(:title, _args), do: {:error, "title names a title"}

  defp shell_args(:credential, %{"name" => name} = args)
       when map_size(args) == 1 and is_binary(name) and name != "",
       do: {:ok, args}

  defp shell_args(:credential, _args), do: {:error, "credential names a vault entry"}

  defp shell_args(:prefs, %{"document" => document, "call" => call} = args)
       when map_size(args) == 2 and is_map(document) do
    if call?(call),
      do: {:ok, args},
      else: {:error, "a prefs write's call is a whole number from 1 to #{@max_call}"}
  end

  defp shell_args(:prefs, _args),
    do: {:error, "prefs carries exactly a document, an object, and its call"}

  defp shell_args(:ask, %{"widget" => widget} = args) when map_size(args) == 1 do
    if widget?(widget), do: {:ok, args}, else: {:error, "ask names a widget by its id"}
  end

  defp shell_args(:ask, _args), do: {:error, "ask names a widget by its id"}

  defp shell_args(:settings, %{"page" => page} = args) when map_size(args) in [1, 2] do
    cond do
      not page?(page) -> {:error, "settings names a page by its key"}
      map_size(args) == 1 -> {:ok, args}
      subject_id?(Map.get(args, "ref")) -> {:ok, args}
      true -> {:error, "settings' ref names a record by its id"}
    end
  end

  defp shell_args(:settings, _args), do: {:error, "settings names a page by its key"}

  defp shell_args(
         :request,
         %{"operation" => operation, "args" => request_args, "call" => call} = args
       )
       when map_size(args) == 3 do
    cond do
      not request_operation?(operation) ->
        {:error, "a request names an operation, tool.action"}

      not (is_map(request_args) and not is_struct(request_args)) ->
        {:error, "a request's args are an object"}

      not call?(call) ->
        {:error, "a request's call is a whole number from 1 to #{@max_call}"}

      true ->
        {:ok, args}
    end
  end

  defp shell_args(:request, _args),
    do: {:error, "request carries exactly an operation, its args and its call"}

  defp shell_args(:show, args) do
    if show_args?(args), do: {:ok, args}, else: {:error, Prima.Refusal.message(:invalid_params)}
  end

  defp shell_args(:card, args) do
    if card_args?(args),
      do: {:ok, args},
      else: {:error, Prima.Refusal.message(:invalid_params)}
  end

  defp shell_args(:key, %{"direction" => direction} = args)
       when map_size(args) == 1 and direction in @key_directions,
       do: {:ok, args}

  defp shell_args(:key, _args), do: {:error, Prima.Refusal.message(:invalid_params)}

  defp shell_args(:failed, %{"stage" => stage} = args)
       when map_size(args) == 1 and stage in @stages,
       do: {:ok, args}

  defp shell_args(:failed, _args),
    do: {:error, "failed names a stage: #{Enum.join(@stages, " or ")}"}

  defp shell_args(_verb, args) when args == %{}, do: {:ok, args}
  defp shell_args(verb, _args), do: {:error, "#{verb} takes no arguments"}

  # A file item's id, `<post id>/<stored name>`, is opaque: a stored name
  # keeps every character but C0 controls and DEL, so the wire holds it to a
  # length alone, and the shell's lookup says whether it names a file.
  defp show_args?(%{"file" => file} = args) when map_size(args) == 1,
    do: is_binary(file) and file != "" and length(String.codepoints(file)) <= @max_file_id

  defp show_args?(_args), do: false

  # Exactly `acts` and `call`: one or more acts, each on a card no other
  # entry names.
  defp card_args?(%{"acts" => [_ | _] = acts, "call" => call} = args) when map_size(args) == 2 do
    call?(call) and proper_length(acts, 0) != nil and Enum.all?(acts, &act?/1) and
      acts |> Enum.map(& &1["card"]) |> Enum.uniq() |> length() == length(acts)
  end

  defp card_args?(_args), do: false

  defp act?(%{"card" => card} = entry), do: subject_id?(card) and act_shape?(entry)
  defp act?(_entry), do: false

  defp act_shape?(%{"act" => "answer", "question" => question} = entry)
       when is_binary(question) do
    Map.keys(entry) -- ~w(card act question picked words) == [] and
      (Map.has_key?(entry, "picked") or Map.has_key?(entry, "words")) and
      picked?(Map.get(entry, "picked", [])) and words?(Map.get(entry, "words", ""))
  end

  defp act_shape?(%{"act" => "dismiss"} = entry), do: map_size(entry) == 2

  # A change names `base`, the card's revision the page read when the edit
  # began: one on an older revision is refused `stale` by the store.
  defp act_shape?(%{"act" => "change", "set" => %{} = set, "base" => base} = entry)
       when map_size(entry) == 4,
       do:
         map_size(set) > 0 and not is_struct(set) and revision?(base) and
           Enum.all?(Map.keys(set), &(&1 in @card_set_fields))

  defp act_shape?(_entry), do: false

  # An answer's picks: at most `Prima.Card.choices_max/0`, each the place of
  # one of them, so no number the two ends read apart is admitted.
  defp picked?(picked) when is_list(picked) do
    max = Prima.Card.choices_max()

    proper_length(picked, 0) != nil and length(picked) <= max and
      Enum.all?(picked, &(is_integer(&1) and &1 >= 0 and &1 < max))
  end

  defp picked?(_picked), do: false

  # An answer's words: a string of at most `Prima.Card.words_max/0` code
  # points, as both ends count them.
  defp words?(words) when is_binary(words), do: Prima.Card.words_fit?(words)
  defp words?(_words), do: false

  defp only(map, keys) do
    case map |> Map.keys() |> Enum.reject(&(&1 in keys)) do
      [] ->
        :ok

      extra ->
        {:error,
         "unknown field(s): #{extra |> Enum.map(&to_string/1) |> Enum.sort() |> Enum.join(", ")}"}
    end
  end
end
