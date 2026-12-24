# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Browser do
  @moduledoc """
  Aqua's browser, held for one person: the session the browser driver
  runs in (the program row of the browser's own definition,
  `Opus.Programs.Definition.browser?/1`), which starts Chrome over its
  debugging pipe inside the box, with its profile in the row's kept
  folder, which keeps every site the person signs in to there for each
  later turn: a person who signs it in to CYFR gives Aqua that session.
  The browser is the person's: its session's owner is the
  person's browser (`Opus.Programs.browser/3`, named here and nowhere
  else), not a turn, so it outlasts the turn that started it and serves
  every later turn of that person.

  ## Two Chromes

  The person has two: their own, the row named `aqua-browser`, and a
  second, `aqua-browser-apart`, for work a workspace thread keeps apart
  (`Opus.Programs.Definition.browser_name/1`). Each is its own row, so its
  own kept folder, profile and hosts, and its own session of the same
  owner; they share no cookie and no storage. A thread's window is in
  the second when the thread is a workspace thread whose first opening
  was made apart, or a crew member's thread under one, and in the
  person's only when it is shown to be theirs: a daily thread, a
  workspace thread opened not apart, or a crew member's thread under
  either (`chrome/2`). It is read from the store for every action, put
  and watch, and what cannot be shown, a thread or parent that is gone or
  a workspace thread with no opening, is refused with nothing started, so
  work kept apart never has a window in the person's Chrome. Ending work
  (an unwatch, a held request's end, an answer, `stop/3`, a window put
  away) goes by its holder, watch, request or session. Everything below holds of each
  alike: its holder, its setting, its windows, its puts and their calls.

  ## Who acts on it

  `act/3` runs one action of the browser tool for a caller the session
  owner proves (`Opus.Programs.caller/1`): a running turn of the person
  that made the call itself, by S36's proof from the store. Any other
  caller, a key, a frame, a reagent a turn started, or a turn that is
  paused or was superseded, reaches no window (`:not_owned`). The window
  is the one of the thread the proved turn runs in, named from the
  lineage the gate stamped and from no argument. Whether a request
  reaches the driver is decided once, as its writer is about to write its
  first byte: it must still be wanted, that is still waiting here
  unanswered, its caller still waiting for it and its turn still running.
  A request whose time ran out, whose turn was cancelled or superseded,
  or whose caller died while it waited sends nothing. Whether Aqua may
  use the browser at all is the person's browser setting, which the
  tool's provider reads before it calls here (`Aqua.BrowserSetting`) and
  hands to `act/4` as a check, which the holder reads again before it
  starts the browser (below). The check's yes carries what the browser is
  started with of its person, their language and time zone as they are
  stored (`Aqua.BrowserSetting.start/1`): Opus reads no preference, and
  a change the person makes reaches the browser at its next start.

  ## Its life

  One holder process per person and Chrome, found by name, starts the session when
  a turn first needs it, or when the person watches a window, and is its
  one attached process. It holds a ticket of its CYFR's opening
  (`Cyfr.Instances.Gate`) for its whole life, taken as it starts, before
  the call that started it is answered, so its start, which runs after a
  watch was answered, is work a close counts; a closing opening refuses
  it, and the action, put or watch that would start it is refused
  `:closing` with nothing started. The holder is registered under its name before
  it reads the setting, and it reads the setting, through the check
  `act/4` or `watch/4` was handed, before it starts anything; turning the
  setting off writes it before it stops the holder it finds by that name
  (`stop/3`). So a holder the stop did not find registered after the
  write, reads the setting off, starts nothing and ends, answering what
  it holds `:turned_off`. It ends the session once no window stands and
  nothing waits for one, on
  `stop/3` (the browser setting went off), at an operator's close of its
  opening (`quiesce/1`), and the
  session ends as any does: its program exits, the person closes it from
  what is running, its row changes, its person no longer stands. Every
  request waiting then is answered, and the profile stays in its folder.
  A holder that finds a session of its row it does not hold closes it
  before it starts its own.

  ## The windows

  The driver tells this holder which threads' windows stand (`windows`)
  and each one's tabs (`tabs`: their addresses in order, whose each is and
  which is in front), each time that changes. The holder alone counts
  them, says which goes, and has it put away (`putaway`), and at most
  `max_windows/0` threads have one at a time in each Chrome:

    * One nobody used for a quarter of an hour. An action of Aqua's in it
      and the person's watch of it are its use; what a page there does by
      itself is not. The time is the wall clock's, so a computer's sleep
      counts, and is looked at every minute.
    * The one unused longest, when another thread needs a window and as
      many stand as may. The one that needs it waits meanwhile, and is
      refused `:too_many_windows` when every one is in use.
    * One whose thread was archived or deleted (below).

  The person's watched window and one with an action running or waiting are
  in use, and are never taken by the first two. That is asked again as the
  request is about to be written, so one that somebody came for meanwhile
  stands.

  ## A window put away

  A window that goes leaves its thread the tabs it was last told with
  (`Arca.BrowserTabs`), whatever ended it: put away, its page crashed, its
  Chrome stopped, died or closed from what is running, the setting turned
  off, its opening closed. One this holder puts away leaves them before it
  goes, and stands when they could not be kept, until the next look. One
  closed on purpose, by Aqua's `close` or the person in the browser, is told
  as holding no tab before it goes, so it leaves nothing. Nothing is written
  as a page is visited, and what a killed CYFR last heard is lost with it.

  The next action in the thread, a read among them, or the person's watch
  of it finds no window and has it made again of those tabs first
  (`restore`), in the Chrome the thread works in, starting it if need be;
  `window?/4` answers yes for such a thread. A page an installed tincture
  put is kept by its reference, read again as whoever came for the window
  (`t:page/0`) and put again as the turn that put it, whose calls its
  documents' are. A page Aqua handed over itself is kept nowhere: its
  address shows that it is not loaded. One that does not open again with
  every tab is closed, what came for it hears so in a sentence, and its
  thread keeps what it had. A window made again holds nothing of what Aqua
  knew of the page, so the driver refuses its presses until Aqua has seen it,
  and each answer until then says so (`note`).

  An address can carry a secret. The tabs are in this process, whose
  status and debug log show none of their bytes (`Opus.Programs.Output`),
  and in the thread's row, and are handed to nobody but the driver.
  Aqua hears that another tab than its own is in front, and that one's
  address only as it opens it (`front`).

  ## A window whose thread is archived or deleted

  The holder hears its person's
  list of threads (`Cyfr.Bus.threads/2`, `Cyfr.Bus.ThreadListed`), and
  each announcement that a thread was
  archived or left the list (deleted) makes it read, then, every window
  it holds: one whose thread is gone or archived, or a crew member's
  thread's window whose room is gone or archived, is put away, in use or
  not, which also ends the
  page calls the driver holds for that window (`callend`). An archived
  thread keeps its tabs, and a deleted one has no row left to keep them. A
  window that comes to stand is read so too, since its thread may have gone
  while it opened. Nothing is
  decided from the announcement or from a row read before it, so a
  late announcement of an archive that new work has since undone closes
  nothing, and a read that fails keeps the window. The person's watch
  that was opened for such a thread ends then too, whatever else stands in
  that Chrome (`:put_away`).

  ## The driver's protocol

  Every message is one frame (`Opus.Browser.Frame`). A request names its
  id, its window, its operation and its arguments; the driver answers it
  in numbered chunks, the next only after this holder acknowledged the
  last on the session's input, and keeps it until the last is
  acknowledged or it has kept it too long. An acknowledgement names the
  last chunk of the unbroken run this holder holds, never one past a
  gap; the acknowledgement of a response's last chunk lets it go, held
  whole or wanted no more. A response's text is at most
  `Opus.Browser.Frame.max_response/0` bytes, the bound the vector file
  states for both sides: this holder keeps no more of one than that
  while it assembles it, since the browser's uid can speak this
  protocol, and refuses one past it (`:response_too_large`). A delivery of the session's
  output is taken only once every whole frame in it is read, so what the
  driver prints faster waits in the service's bounded buffer. After a
  replacement tail, the bytes before the first whole frame are dropped
  and each response still incomplete is asked for again from its first
  missing chunk (`again`), never sent again as a request, so no action
  runs twice; one the driver no longer holds is refused `:unavailable`,
  as is one not answered in time. The driver is asked again which windows
  stand, and their tabs (`which`). As the session closes the driver is told
  to `end` (its farewell, `Opus.Programs.Terminal`): it tells the tabs a
  last time and gives Chrome its time to write what it holds, a sign-in
  just made among it.

  ## A put

  `put/3` shows a page in the window: one request of op `page` whose
  arguments are the page's manifest (its `root`, the address's path, its
  `entry` and each file's `path`, `type` and `size`) and whose `of`
  says how many `part` messages follow it, each the next at most
  `Opus.Browser.Frame.put_part_bytes/0` bytes of the files' bytes laid
  end to end in the manifest's order, in base64. The request and its
  parts are one write, decided once before its first byte as every
  request is, so a turn that lost the work hands over none of it and
  nothing of another write lands between them. A put is bounded in files
  and bytes (`put_bound/0`, the vector file's `put`): one past the bound
  is refused before anything starts or is written.

  ## A page's call

  The driver passes up a page's call to CYFR (`call`, a `POST` of the
  tincture wire from a page it put, its body's bytes in base64), naming
  the put the calling document belongs to by the id of its `page`
  request, and the holder answers it (`answer`) with an HTTP status and
  a body. The holder keeps each window's puts by that id, each with the
  turn that put it and the tincture reference it put (nil for a page of
  html or files), from the moment it sends the put, since the driver
  passes up a document's calls from its commit, before the put is
  answered. A put waiting for its answer is kept as its waiting request
  and forgotten with it if it fails; one that succeeded is kept until
  another put of its window succeeds, the window closes or the session
  ends. A call naming a put of its window the holder keeps is held under
  a request the holder names and is announced on `Cyfr.Bus.page_calls/0`
  (`Cyfr.Bus.PageCall`, kind `call`) with its window, its op, its body's
  bytes and that put; the holder decides nothing of it. A call naming no
  such put is answered at once with the wire's refusal for `unavailable`
  (`Prima.TinctureWire.refusal/1` at the status its class answers with,
  `Prima.Refusal.http_status/1`), and one that does not read, or whose
  body is past `Opus.Browser.Frame.call_max_body/0`, with the wire's
  refusal of its arguments; neither is announced.

  `answer/6` answers a held call once and forgets it; an answer that one
  frame to the driver does not hold is answered with a refusal in its
  place. Before it, `event/6` hands the driver each event of the run an
  invoke started, under the event token its page minted (the invoke's
  `ev`), as `event`: the driver hands it to the document that made the
  call, in the order written and before the call's answer, while its
  window still shows that page, and the SDK to the invoke the token
  names. An event of a call no longer held writes nothing. `held/5`
  names the process that holds a call, which the holder
  monitors: its death answers the call `unavailable`. It answers that
  process the holder's own pid, which it monitors in turn: the holder's
  end, however it comes, ends every call it holds, and a holder killed
  outright announces nothing. A held call that ends unanswered while the
  holder lives is announced once, kind `ended`: when the driver gives it
  up (`callend`) or the process that held it dies.

  ## The person's watch

  `watch/4` is the person at the screen of one of their Chromes, on a page
  of their own (C12), opened for a thread: a browser's session on the
  console's admission path, proved by the session owner as a person, and
  no other caller, a paired device's channel and the command line among
  them. It starts the browser when none runs, as an action does, and asks
  the driver for the screen with that thread's window in front, a request
  of op `screen` whose id names the connection from then on, and which
  says how large the page shows it, so the driver gives the screen that
  size (`screenFor`, screen.go) before it connects. A page that shows it
  at another size says so (`say/2`) and the connection goes on: the driver
  is told the last size alone of those that wait for the writer
  (`screensize`). A connection
  is one stream of bytes each way between the page's VNC client and the
  screen's VNC server, which this holder carries and never reads.

  Its messages go to the process that asked, the viewer, as
  `{Opus.Browser, watch, message}`, `watch` the handle `say/4` and
  `unwatch/1` take: `:watching` once it is admitted; `{:screen, id}` for
  each connection asked for, whose stream starts afresh; `:showing`, once
  it opened; `{:bytes, id, n, output}`, the connection's `n`th
  bytes from 1 up, an `Opus.Programs.Output`; `{:taken, id, n}`, that the
  screen took the first `n` of what the viewer said; and `{:ended,
  reason}` once, and nothing after.

  The bytes to the viewer are held to a window: the driver is told what
  arrived only as far as leaves it at most `to_page_bytes/0` ahead of
  what the viewer says it took (`say/4`), so a page that stops taking has
  no more than that on its way to it, this holder keeps none of it, and
  every action's response still arrives whole beside it. What the viewer says goes to the screen in messages of at
  most `Opus.Browser.Frame.screen_part_bytes/0`, at most
  `Opus.Browser.Frame.screen_in_flight/0` of them not yet taken; each
  write is decided by the writer as a request is, just before its first
  byte, so nothing said on a connection that ended is written. A message
  out of turn, too large or past those, either way, ends the watch
  (`:screen_ended`), since a stream with a piece missing is none, and so
  does one the driver could not be handed.

  It shows its own thread's window and no other: it ends as that has none
  left (`:no_window`), whatever else stands in that Chrome, and so does one
  asked for a thread that has none and kept none, for which no browser starts.

  A Chrome has one watch: a newer one ends the older (`:replaced`). A
  watch is asked with the moment its caller stops waiting, and the holder
  admits nothing past it; a caller whose wait ran out withdraws it. It
  ends too on `unwatch/1`, the viewer's exit, `stop/3` or the session's
  end. After a replacement tail the connection is ended and another asked
  for. A watched window is in use.
  """

  use Prima.InstanceParticipant
  use GenServer, restart: :temporary

  import Opus.Attempt, only: [registry_key: 2]

  alias Cyfr.Bus.{PageCall, ThreadListed}
  alias Opus.Browser.Frame
  alias Opus.Programs

  @registry Opus.Browser.Registry
  @holders Opus.Browser.Holders
  # The person's Chrome, and the second, for workspace threads kept apart.
  @chromes [:person, :apart]
  # What `act/4` runs; a page is put (`put/3`).
  @ops ~w(open front read click type key screenshot close)
  @call_ops ~w(invoke action)
  @request_ms 90_000
  # How long a start and the driver's hello may take, together.
  @start_ms 120_000
  @answer_margin_ms 5_000
  @rows 50
  @cols 200
  # How long a watch's caller waits for its holder, which answers at once
  # but while its browser ends: past it the holder admits nothing for that
  # caller.
  @watch_ms 15_000
  # How many threads' windows stand in one Chrome at most, and how long one
  # stands that nobody uses, by the wall clock: a computer's sleep counts.
  @max_windows 4
  @unused_ms 900_000
  # How often the windows that stand are looked at for one nobody uses.
  @look_ms 60_000
  # How long putting a window away, or making one again, may take.
  @moving_ms 30_000
  # The most messages of a screen's bytes on their way to its page.
  @to_page 64

  @doc "The most bytes of a screen on their way to its page (moduledoc)."
  @spec to_page_bytes() :: pos_integer()
  def to_page_bytes, do: @to_page * Frame.screen_part_bytes()

  @doc "The most bytes a response's text may hold (`Opus.Browser.Frame.max_response/0`)."
  @spec max_response() :: pos_integer()
  def max_response, do: Frame.max_response()

  @doc "How many threads' windows stand in one Chrome at most."
  @spec max_windows() :: pos_integer()
  def max_windows, do: @max_windows

  @doc "The operations `act/4` runs; a page is shown by `put/3`."
  @spec ops() :: [String.t()]
  def ops, do: @ops

  @doc """
  The most files and bytes one put hands over (`Opus.Browser.Frame.put_max_files/0`,
  `put_max_bytes/0`).
  """
  @spec put_bound() :: %{files: pos_integer(), bytes: pos_integer()}
  def put_bound, do: %{files: Frame.put_max_files(), bytes: Frame.put_max_bytes()}

  @doc """
  `instance`'s athanor's row of Aqua's browser `chrome`, the person's
  unless named: `{:ok, row}`, `{:error, :not_added}` when it holds none,
  `{:error, :not_browser}` for a row of the browser's name with another
  definition, `{:error, :disabled}` for one that is disabled. A turn's
  action in a thread kept apart is refused these as `{:apart, reason}`.
  """
  @spec row(Prima.Instance.t(), String.t(), Programs.Definition.chrome()) ::
          {:ok, map()} | {:error, term()}
  def row(%Prima.Instance{} = instance, athanor_id, chrome \\ :person)
      when is_binary(athanor_id) do
    name = Programs.Definition.browser_name(chrome)

    case Arca.ProgramStorage.list(Prima.Actor.in_athanor(instance, athanor_id)) do
      {:ok, rows} ->
        case Enum.find(rows, &(&1.name == name)) do
          nil -> {:error, :not_added}
          row -> browser_row(row)
        end

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  # A refusal of the second browser's row names it: the person adds,
  # enables or renames that row, not their own browser's.
  defp of_chrome({:error, reason}, :apart) when reason in [:not_added, :not_browser, :disabled],
    do: {:error, {:apart, reason}}

  defp of_chrome(answer, _chrome), do: answer

  defp browser_row(row) do
    cond do
      not Programs.Definition.browser?(row) -> {:error, :not_browser}
      row.enabled != true -> {:error, :disabled}
      true -> {:ok, row}
    end
  end

  @typedoc """
  The check a caller hands with a request that may start the browser: the
  person's browser setting read now, `{:ok, person}` for yes with what the
  browser is started with of its person, anything else for no.
  """
  @type start :: (-> {:ok, Frame.person()} | term())

  @typedoc """
  What a caller hands with a request that may make a window again: the put
  of the installed tincture a reference names, read as its person now. An
  answer that is no put leaves its page not loaded.
  """
  @type page :: (String.t() -> {:ok, put()} | term())

  @doc "Whether `tag` is a language the browser may read pages in (`Opus.Browser.Frame.language?/1`)."
  @spec language?(term()) :: boolean()
  defdelegate language?(tag), to: Frame

  @doc "Whether `zone` is a time zone the browser may read pages in (`Opus.Browser.Frame.zone?/1`)."
  @spec zone?(term()) :: boolean()
  defdelegate zone?(zone), to: Frame

  @doc """
  Run `op` (`ops/0`) with `args` in the window of the caller's thread:
  the caller is a turn as `Opus.Programs.turn/2` names one, proved here.
  Answers the driver's answer, `{:error, {:driver, code, sentence}}`
  for one the driver refused, `{:error, {:page_box, sentence, %{kind: kind,
  words: words}}}` for one a box of the page's refused, `words` what the
  page says in it, or `{:error, reason}`: `:not_owned` for a
  caller that is no running turn of a standing person,
  `:not_added`, `:not_browser`, `:disabled`, `:unavailable` (the
  response is gone or did not come in time), `{:ended, reason}` (the
  session ended under the request), `:turned_off` (`stop/3` meanwhile),
  `:too_large`, or a start's refusal.

  `start` answers, when it is called, whether the person's browser
  setting lets Aqua use the browser now, `{:ok, person}` with what the
  browser is started with of its person (`t:Opus.Browser.Frame.person/0`)
  or anything else for no. The holder calls it before it starts the
  browser for this request, after it is registered; with a no the
  request is answered `:turned_off` and nothing starts. `page` is read
  when the window is made again (the moduledoc's "A window put away").

  Until Aqua has seen a window made again, each answer says so in its
  `"note"` or its sentence, and a press is refused. A window there is no room
  for is refused `:too_many_windows`.
  """
  @spec act(Programs.caller(), String.t(), map(), start(), page()) ::
          {:ok, map()} | {:error, term()}
  def act(caller, op, args, start, page \\ &no_page/1)

  def act({:turn, ctx, lineage} = caller, op, args, start, page)
      when op in @ops and is_map(args) and is_function(start, 0) and is_function(page, 1) do
    with {:ok, {athanor_id, user_id, turn_id}} <- turn(caller),
         window when is_binary(window) <- Map.get(lineage, "thread_id"),
         {:ok, chrome} <- chrome(ctx.instance, athanor_id, window) do
      # What a turn types, an address it opens and a page it writes travel
      # as their JSON in an `Opus.Programs.Output`, which shows its size
      # alone, so no debug log, status or crash report prints them.
      asked_of_holder(ctx.instance, athanor_id, user_id, chrome, %{
        kind: :act,
        caller: caller,
        turn_id: turn_id,
        window: window,
        op: op,
        args: Programs.Output.new(Jason.encode!(args)),
        start: start,
        page: page,
        upload: nil,
        tincture: nil
      })
    else
      {:error, reason} -> {:error, reason}
      _no_thread -> {:error, :not_owned}
    end
  end

  def act(_caller, _op, _args, _start, _page), do: {:error, :not_owned}

  defp no_page(_reference), do: :none

  # The holder's answer to `request`. One that stopped before it took it,
  # its browser having no window left, leaves it to the next.
  defp asked_of_holder(instance, athanor_id, user_id, chrome, request) do
    with {:ok, pid} <- holder(instance, athanor_id, user_id, chrome) do
      try do
        GenServer.call(
          pid,
          {:act, request},
          @start_ms + 2 * @moving_ms + @request_ms + @answer_margin_ms
        )
      catch
        :exit, {stopped, _call} when stopped in [:normal, :noproc] ->
          asked_of_holder(instance, athanor_id, user_id, chrome, request)

        :exit, _ ->
          {:error, :unavailable}
      end
    end
  end

  @typedoc """
  A page to put into a window: `root`, the path of its address
  (`/t/<athanor>/local/<name>`); `entry`, the path among `files` of the
  page it opens at; and `files` in the order they are handed, each its
  `path` below the root, with no leading slash, its `type` and its
  `bytes`; and, for a tincture, `tincture`, the reference it was put by,
  which the calls of its documents are announced with (moduledoc).
  """
  @type put :: %{
          required(:root) => String.t(),
          required(:entry) => String.t(),
          required(:files) => [%{path: String.t(), type: String.t(), bytes: binary()}],
          optional(:tincture) => String.t() | nil
        }

  @doc """
  Put `put` into the window of the caller's thread and show its entry
  (moduledoc), for a caller proved as `act/4` proves one. Refused
  `:put_too_large` when it holds more files or bytes than `put_bound/0`,
  before anything starts or is written; otherwise answered as `act/4`
  answers.
  """
  @spec put(Programs.caller(), put(), start(), page()) :: {:ok, map()} | {:error, term()}
  def put(caller, put, start, page \\ &no_page/1)

  def put(
        {:turn, ctx, lineage} = caller,
        %{root: root, entry: entry, files: [_ | _] = files} = put,
        start,
        page
      )
      when is_binary(root) and is_binary(entry) and is_function(start, 0) and
             is_function(page, 1) do
    with :ok <- within_bound(files),
         {:ok, {athanor_id, user_id, turn_id}} <- turn(caller),
         window when is_binary(window) <- Map.get(lineage, "thread_id"),
         {:ok, chrome} <- chrome(ctx.instance, athanor_id, window) do
      {manifest, parts} = laid_out(put)

      asked_of_holder(ctx.instance, athanor_id, user_id, chrome, %{
        kind: :act,
        caller: caller,
        turn_id: turn_id,
        window: window,
        op: "page",
        args: Programs.Output.new(Jason.encode!(manifest)),
        start: start,
        page: page,
        upload: parts,
        tincture: Map.get(put, :tincture)
      })
    else
      {:error, reason} -> {:error, reason}
      _no_thread -> {:error, :not_owned}
    end
  end

  def put(_caller, _put, _start, _page), do: {:error, :not_owned}

  # A put's manifest and its parts. The files' bytes, like a page's html,
  # travel in `Opus.Programs.Output`s, which show their size alone.
  defp laid_out(%{root: root, entry: entry, files: files}) do
    manifest = %{
      "root" => root,
      "entry" => entry,
      "files" =>
        Enum.map(files, &%{"path" => &1.path, "type" => &1.type, "size" => byte_size(&1.bytes)})
    }

    {manifest, files |> Enum.map(& &1.bytes) |> IO.iodata_to_binary() |> parts()}
  end

  defp within_bound(files) do
    bytes = Enum.reduce(files, 0, &(&2 + byte_size(&1.bytes)))

    if length(files) <= Frame.put_max_files() and bytes <= Frame.put_max_bytes(),
      do: :ok,
      else: {:error, :put_too_large}
  end

  # The bytes of a put's `part` messages, in order, each in base64.
  defp parts(<<>>), do: []

  defp parts(bytes) do
    size = min(byte_size(bytes), Frame.put_part_bytes())
    <<part::binary-size(^size), rest::binary>> = bytes
    [Programs.Output.new(Base.encode64(part)) | parts(rest)]
  end

  @typedoc """
  A watch of a Chrome's screen: its holder, which the viewer may monitor,
  and the reference its messages carry.
  """
  @type watch :: {pid(), reference()}

  @doc """
  Show the screen of the Chrome that thread `window` works in, its window
  in front, to the calling process, which is a page's view and the viewer,
  as `ctx`: the context a browser's session has on the console's admission
  path (`auth_method: :session`, origin `interactive`, no frame; it is
  `CyfrWeb.ContextGuard`'s), whose person the session owner proves. The
  browser starts when none runs, after `start` (as `act/4`'s) says it
  may. `view` is how large the page shows it, in the page's pixels.
  Answers the watch, whose messages carry its reference (moduledoc),
  or `:not_owned` for any other caller, which starts nothing: a key (the
  command line's among them), a frame, a paired device's channel, a person
  who no longer stands; `:turned_off`, `:unavailable`, and `:closing`
  while its CYFR closes and no holder runs. `page` is `act/5`'s.
  """
  @spec watch(
          Sanctum.Context.t(),
          String.t(),
          %{width: pos_integer(), height: pos_integer()},
          start(),
          page()
        ) :: {:ok, watch()} | {:error, term()}
  def watch(ctx, window, view, start, page \\ &no_page/1)

  def watch(
        %Sanctum.Context{auth_method: :session, origin: :interactive, frame: nil} = ctx,
        window,
        %{width: width, height: height} = view,
        start,
        page
      )
      when is_binary(window) and window != "" and is_integer(width) and is_integer(height) and
             is_function(start, 0) and is_function(page, 1) do
    with {:ok, {athanor_id, user_id}} <- person_of(ctx),
         {:ok, chrome} <- chrome(ctx.instance, athanor_id, window) do
      ask({ctx.instance, athanor_id, user_id, chrome}, %{
        window: window,
        view: Map.take(view, [:width, :height]),
        start: start,
        page: page
      })
    end
  end

  def watch(_ctx, _window, _view, _start, _page), do: {:error, :not_owned}

  # The watch is asked with the moment its caller stops waiting: the holder
  # admits nothing past it. A caller whose wait ran out withdraws the ask,
  # which reaches the holder after it, so a watch it was not told of is
  # ended as soon as it was admitted. A holder that stopped before it took
  # the ask leaves it to the next.
  defp ask({instance, athanor_id, user_id, chrome} = of, watch) do
    with {:ok, pid} <- holder(instance, athanor_id, user_id, chrome) do
      ask = make_ref()

      try do
        GenServer.call(
          pid,
          {:watch, self(), ask, now() + @watch_ms, watch},
          @watch_ms + @answer_margin_ms
        )
      catch
        :exit, {stopped, _call} when stopped in [:normal, :noproc] ->
          ask(of, watch)

        :exit, _ ->
          GenServer.cast(pid, {:withdraw, ask, self()})
          {:error, :unavailable}
      end
    end
  end

  @doc """
  What the viewer says on connection `screen` of its watch: that it took
  the first `taken` of the messages of bytes it was handed, and `bytes`,
  the next of its own for the screen, or nil for none. What names a
  connection that ended is passed over.
  """
  @spec say(watch(), pos_integer(), non_neg_integer(), binary() | nil) :: :ok
  def say({pid, ref}, screen, taken, bytes)
      when is_pid(pid) and is_reference(ref) and is_integer(screen) and is_integer(taken) and
             (is_nil(bytes) or is_binary(bytes)) do
    said = if bytes, do: Programs.Output.new(bytes)
    GenServer.cast(pid, {:say, ref, self(), screen, taken, said})
  end

  @doc "What the viewer says of its watch: how large it shows the screen now."
  @spec say(watch(), %{width: pos_integer(), height: pos_integer()}) :: :ok
  def say({pid, ref}, %{width: width, height: height} = view)
      when is_pid(pid) and is_reference(ref) and is_integer(width) and is_integer(height),
      do: GenServer.cast(pid, {:view, ref, self(), Map.take(view, [:width, :height])})

  @doc "End the watch; the browser goes on."
  @spec unwatch(watch()) :: :ok
  def unwatch({pid, ref}) when is_pid(pid) and is_reference(ref),
    do: GenServer.cast(pid, {:unwatch, ref, self()})

  @doc """
  The caller a call of the browser tool in a turn's chain is: its context
  and the lineage the gate stamped on its arguments
  (`Opus.Programs.turn/2`), which `act/3` and `turn/1` prove.
  """
  @spec caller(Sanctum.Context.t(), map()) :: Programs.caller()
  def caller(%Sanctum.Context{} = ctx, args) when is_map(args), do: Programs.turn(ctx, args)

  @doc """
  Whether the context is a person at a screen, standing, as the session
  owner proves one (`Opus.Programs.caller/1`): `:ok`, `:not_owned` for any
  other caller.
  """
  @spec person(Sanctum.Context.t()) :: :ok | {:error, :not_owned | :unavailable}
  def person(%Sanctum.Context{} = ctx) do
    with {:ok, _person} <- person_of(ctx), do: :ok
  end

  defp person_of(ctx) do
    case Programs.caller(ctx) do
      {:ok, {_athanor_id, _user_id} = person} -> {:ok, person}
      {:error, :unavailable} -> {:error, :unavailable}
      _not_a_person -> {:error, :not_owned}
    end
  end

  @doc """
  Whether `caller` is a running turn of a standing person, as `act/3`
  proves it: the turn's `{athanor, user, turn}`, or `:not_owned`.
  """
  @spec turn(Programs.caller()) ::
          {:ok, {String.t(), String.t(), String.t()}} | {:error, :not_owned | :unavailable}
  def turn(caller) do
    case Programs.caller(caller) do
      {:ok, {_athanor_id, _user_id, turn_id} = turn} when is_binary(turn_id) -> {:ok, turn}
      {:error, :unavailable} -> {:error, :unavailable}
      _not_a_running_turn -> {:error, :not_owned}
    end
  end

  @doc """
  End the person's browsers in `instance`, both, as the browser setting
  going off does: every request waiting is answered `:turned_off`, and
  each session is closed, its profile kept. A session of either row that
  no holder holds is closed too. Answers once the close was asked, without waiting
  for a start under way: the session that start brings up is sent
  nothing and is closed as soon as the start answers, and its Chrome,
  started so that it reaches nothing by itself, has reached nothing.
  """
  @spec stop(Prima.Instance.t(), String.t(), String.t()) :: :ok
  def stop(%Prima.Instance{} = instance, athanor_id, user_id)
      when is_binary(athanor_id) and is_binary(user_id) do
    browser = Programs.browser(instance, athanor_id, user_id)

    for chrome <- @chromes do
      case lookup(instance, athanor_id, user_id, chrome) do
        nil -> close_running(browser, row_id(instance, athanor_id, chrome))
        pid -> stop_holder(pid, browser, instance, athanor_id, chrome)
      end
    end

    :ok
  end

  defp stop_holder(pid, browser, instance, athanor_id, chrome) do
    GenServer.call(pid, :stop, @start_ms)
  catch
    :exit, _ -> close_running(browser, row_id(instance, athanor_id, chrome))
  end

  @doc """
  At an operator's close of the opening `instance`
  (`Prima.InstanceParticipant`), stop every browser holder of that
  opening, every person's, side by side (`Opus.Programs.stop_holders/2`):
  each closes the session it holds, its profile kept, a start under way
  ends with it, and its ticket goes back by its exit. Another opening's of
  the CYFR, and another CYFR's, run on; the next action after the opening
  starts the browser again.
  """
  @impl Prima.InstanceParticipant
  def quiesce(%Prima.Instance{id: id} = instance) do
    @registry
    |> Registry.select([{{{id, :_}, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.flat_map(fn {pid, held} ->
      if Prima.Instance.same?(held, instance), do: [pid], else: []
    end)
    |> Programs.stop_holders(Programs.Terminal.stop_ms())
  end

  @doc """
  The threads' windows that stand now in the person's browsers in
  `instance`, in either Chrome, each named by its thread, as each driver
  last told; none when no browser of theirs runs.
  """
  @spec windows(Prima.Instance.t(), String.t(), String.t()) :: [String.t()]
  def windows(%Prima.Instance{} = instance, athanor_id, user_id)
      when is_binary(athanor_id) and is_binary(user_id),
      do: Enum.flat_map(holders(instance, athanor_id, user_id), &holder_call(&1, :windows, []))

  @doc """
  Whether thread `thread_id` has a window of the person's browsers in
  `instance` to show: one that stands, or one made again of the tabs the
  thread kept.
  """
  @spec window?(Prima.Instance.t(), String.t(), String.t(), String.t()) :: boolean()
  def window?(%Prima.Instance{} = instance, athanor_id, user_id, thread_id)
      when is_binary(thread_id),
      do:
        match?({:ok, %{}}, kept(instance, athanor_id, thread_id)) or
          thread_id in windows(instance, athanor_id, user_id)

  # What the thread keeps of its window, nil for nothing.
  defp kept(instance, athanor_id, thread_id),
    do: Arca.BrowserTabs.get(Prima.Actor.in_athanor(instance, athanor_id), thread_id)

  @doc "Whether either of the person's browsers in `instance` holds a session now."
  @spec running?(Prima.Instance.t(), String.t(), String.t()) :: boolean()
  def running?(%Prima.Instance{} = instance, athanor_id, user_id) do
    match?({:ok, [_ | _]}, Programs.running(Programs.browser(instance, athanor_id, user_id)))
  end

  @doc """
  Answer the page's call `request` (`Cyfr.Bus.PageCall`) with an HTTP
  `status` and `body`, the wire's answer, once; the call is then
  forgotten. An answer that one frame to the driver does not hold is
  answered with the wire's refusal in its place. A request the person's
  browser in `instance` does not hold, unknown, answered or ended, writes
  nothing.
  """
  @spec answer(Prima.Instance.t(), String.t(), String.t(), String.t(), 100..599, binary()) :: :ok
  def answer(%Prima.Instance{} = instance, athanor_id, user_id, request, status, body)
      when is_binary(athanor_id) and is_binary(user_id) and is_binary(request) and
             status in 100..599 and is_binary(body) do
    # What a reagent answers a page travels as an `Opus.Programs.Output`,
    # which shows its size alone. The holder that holds the request
    # answers it; another writes nothing.
    answer = {:answer, request, status, Programs.Output.new(body)}
    Enum.each(holders(instance, athanor_id, user_id), &holder_call(&1, answer, :ok))
  end

  @doc """
  Hand the page that made the held call `request` (`Cyfr.Bus.PageCall`)
  one event of the run its invoke started: `event` as
  `Cyfr.Bus.ExecutionEvent.event/1` projects it, under `ev`, the event
  token the invoke carried (`Prima.TinctureWire.event_token?/1`). It
  goes to the driver in the order written, so the events written before
  the call's answer reach the page before it. A request the person's
  browser in `instance` does not hold, unknown, answered or ended, and
  an event one frame to the driver does not hold, write nothing.
  """
  @spec event(Prima.Instance.t(), String.t(), String.t(), String.t(), String.t(), map()) :: :ok
  def event(%Prima.Instance{} = instance, athanor_id, user_id, request, ev, %{} = event)
      when is_binary(athanor_id) and is_binary(user_id) and is_binary(request) and is_binary(ev) do
    # An event carries what a reagent emitted, so it travels as an
    # `Opus.Programs.Output`, which shows its size alone.
    message = {:event, request, ev, Programs.Output.new(Jason.encode!(event))}
    Enum.each(holders(instance, athanor_id, user_id), &holder_call(&1, message, :ok))
  end

  @doc """
  The process `pid` now holds the page's call `request` of the person's
  browser in `instance`, as a thread's runner does. The browser monitors
  it: should it die before the call is answered, the call is answered the
  wire's `unavailable` refusal and its end is announced. Answers the
  browser's holder, which `pid` monitors: the call ends with it. A request
  the browser does not hold is passed over, answered `:gone`.
  """
  @spec held(Prima.Instance.t(), String.t(), String.t(), String.t(), pid()) ::
          {:ok, pid()} | :gone
  def held(%Prima.Instance{} = instance, athanor_id, user_id, request, pid)
      when is_binary(athanor_id) and is_binary(user_id) and is_binary(request) and is_pid(pid) do
    holders(instance, athanor_id, user_id)
    |> Enum.map(&holder_call(&1, {:held, request, pid}, :gone))
    |> Enum.find(:gone, &match?({:ok, _holder}, &1))
  end

  defp holder_call(pid, message, gone) do
    GenServer.call(pid, message, @watch_ms)
  catch
    :exit, _ -> gone
  end

  # The Chrome the window of thread `thread_id` is in, read from the store
  # each time and decided by the thread's kind. The person's (`:person`)
  # only for what is shown to be the person's: a daily thread, a workspace
  # thread whose first opening is not apart, and a crew member's thread
  # under either. The second (`:apart`) for a workspace thread whose first
  # opening is apart (its envelope's `apart`) and a crew member's thread
  # under one, whose work it is. Anything else is refused `:unavailable`,
  # and nothing opens or starts: a thread or a crew thread's parent whose
  # row is gone, a workspace thread whose first row is not its opening, a
  # read that fails. An empty read never means the person's.
  defp chrome(instance, athanor_id, thread_id)
       when is_binary(athanor_id) and is_binary(thread_id) do
    actor = Prima.Actor.in_athanor(instance, athanor_id)

    case Arca.ThreadStorage.get(actor, thread_id) do
      {:ok, %{kind: "crew", parent_id: parent}} when is_binary(parent) ->
        case Arca.ThreadStorage.get(actor, parent) do
          {:ok, %{kind: kind}} when kind in ["daily", "workspace"] -> of_kind(actor, kind, parent)
          _gone_or_unread -> {:error, :unavailable}
        end

      {:ok, %{kind: kind}} when kind in ["daily", "workspace"] ->
        of_kind(actor, kind, thread_id)

      _gone_unread_or_unknown ->
        {:error, :unavailable}
    end
  end

  defp of_kind(_actor, "daily", _thread_id), do: {:ok, :person}
  defp of_kind(actor, "workspace", thread_id), do: opened_apart(actor, thread_id)

  # A workspace thread's Chrome, by its first row, which is its opening.
  defp opened_apart(actor, thread_id) do
    case Arca.ThreadStorage.messages(actor, thread_id, limit: 1) do
      [%{kind: "opening"} = opening] ->
        if Arca.ThreadStorage.payload(opening)["apart"] == true,
          do: {:ok, :apart},
          else: {:ok, :person}

      _none_other_or_unread ->
        {:error, :unavailable}
    end
  end

  # The person's holder of `chrome` in `instance`: one of another opening
  # of the same CYFR is none, and another CYFR's is under another key. A
  # stopped holder is none too: the registry lists it until its partition
  # handles the exit, after the holder's last callers were answered, and a
  # start registers over the dead entry.
  defp lookup(instance, athanor_id, user_id, chrome) do
    if Process.whereis(@registry) do
      case Registry.lookup(@registry, registry_key(instance, {athanor_id, user_id, chrome})) do
        [{pid, %Prima.Instance{} = registered}] ->
          if Prima.Instance.same?(registered, instance) and Process.alive?(pid), do: pid

        _none_or_another ->
          nil
      end
    end
  end

  # The person's holders now, one for each of their browsers that runs.
  defp holders(instance, athanor_id, user_id) do
    for chrome <- @chromes,
        pid <- List.wrap(lookup(instance, athanor_id, user_id, chrome)),
        do: pid
  end

  defp holder(instance, athanor_id, user_id, chrome) do
    case lookup(instance, athanor_id, user_id, chrome) do
      nil ->
        case DynamicSupervisor.start_child(
               @holders,
               {__MODULE__, {instance, athanor_id, user_id, chrome}}
             ) do
          {:ok, pid} ->
            {:ok, pid}

          # One started meanwhile is this opening's only when its entry says so.
          {:error, {:already_started, pid}} ->
            if lookup(instance, athanor_id, user_id, chrome) == pid,
              do: {:ok, pid},
              else: {:error, :unavailable}

          {:error, {:shutdown, :closing}} ->
            {:error, :closing}

          {:error, _reason} ->
            {:error, :unavailable}
        end

      pid ->
        {:ok, pid}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp row_id(instance, athanor_id, chrome) do
    case row(instance, athanor_id, chrome) do
      {:ok, row} -> row.id
      {:error, _none} -> nil
    end
  end

  # The person's browser's sessions of row `row_id`, closed; none for no row.
  defp close_running(_browser, nil), do: :ok

  defp close_running(browser, row_id) do
    case Programs.running(browser) do
      {:ok, sessions} ->
        for %{row_id: ^row_id, session: session} <- sessions,
            do: Programs.close(browser, session)

      {:error, _not_standing_or_unanswered} ->
        :ok
    end

    :ok
  end

  # ===========================================================================
  # The holder
  # ===========================================================================

  # A holder is registered under its CYFR, athanor, person and Chrome,
  # beside the opening whose it is (`lookup/4`), and acts in it alone.
  @doc false
  def start_link({%Prima.Instance{} = instance, athanor_id, user_id, chrome}),
    do:
      GenServer.start_link(__MODULE__, {instance, athanor_id, user_id, chrome},
        name:
          {:via, Registry,
           {@registry, registry_key(instance, {athanor_id, user_id, chrome}), instance}}
      )

  # Its ticket is taken first, in `start_child/2` while its caller waits,
  # whose own ticket is still out; one refused starts nothing.
  @impl true
  def init({instance, athanor_id, user_id, chrome}) do
    case Cyfr.Instances.Gate.admit(instance) do
      {:ok, _ticket} -> {:ok, holding(instance, athanor_id, user_id, chrome)}
      {:error, refused} -> {:stop, {:shutdown, refused}}
    end
  end

  defp holding(instance, athanor_id, user_id, chrome) do
    Process.flag(:trap_exit, true)
    owner = self()
    browser = Programs.browser(instance, athanor_id, user_id)
    actor = Prima.Actor.in_athanor(instance, athanor_id)
    # Its person's list of threads: what puts a thread
    # away is announced there (the moduledoc's "A window whose thread is
    # put away").
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.threads(actor, user_id))

    %{
      instance: instance,
      athanor_id: athanor_id,
      user_id: user_id,
      chrome: chrome,
      browser: browser,
      session: nil,
      phase: :idle,
      starting: nil,
      buffer: Programs.Output.new(""),
      next_id: 1,
      pending: %{},
      queued: [],
      windows: [],
      tabs: %{},
      used: %{},
      reading: %{},
      puts: %{},
      calls: %{},
      call_ids: %{},
      watch: nil,
      look: nil,
      stopping: false,
      writer: spawn_link(fn -> write_loop(Process.monitor(owner), owner, browser) end)
    }
  end

  @impl true
  def handle_call({:act, _request}, _from, %{stopping: true} = state),
    do: {:reply, {:error, :turned_off}, state}

  def handle_call({:act, request}, from, state) do
    state =
      used(%{state | queued: state.queued ++ [Map.put(request, :from, from)]}, request.window)

    case state.phase do
      :ready -> {:noreply, pump(state)}
      :starting -> {:noreply, state}
      :idle -> {:noreply, begin(state, request)}
    end
  end

  # Whether a request the writer is about to write is still wanted, the one
  # decision whether it reaches the driver: it still waits here, so nothing
  # answered it already (its time ran out, the session ended, the browser
  # was stopped); its caller still waits for it; and its turn still runs.
  # A request that is not wanted is settled here, at the moment it is
  # decided: its caller, if still waiting, is told its turn no longer owns
  # the work.
  def handle_call({:wanted, id}, _from, state) do
    case Map.fetch(state.pending, id) do
      :error ->
        {:reply, false, state}

      # A window is put away unless someone came for it meanwhile, while its
      # thread stands, and once its tabs are kept.
      {:ok, %{kind: :putaway} = request} ->
        with false <- request.why != :archived and wanted_by?(state, request.window),
             :ok <- keep(state, request.window) do
          {:reply, true, state}
        else
          true ->
            {:reply, false, state |> unwanted(id, request, nil) |> pump()}

          {:error, _not_kept} ->
            {:reply, false, refuse(state, id, request, {:error, :unavailable})}
        end

      {:ok, %{kind: :restore}} ->
        {:reply, true, state}

      # A screen is wanted while the watch stands on it.
      {:ok, %{kind: :screen} = request} ->
        if watching?(state, id),
          do: {:reply, true, state},
          else: {:reply, false, unwanted(state, id, request, nil)}

      {:ok, %{from: {caller_pid, _tag}} = request} ->
        cond do
          not Process.alive?(caller_pid) ->
            {:reply, false, unwanted(state, id, request, nil)}

          not owned?(request) ->
            {:reply, false, unwanted(state, id, request, {:error, :not_owned})}

          true ->
            {:reply, true, state}
        end
    end
  end

  def handle_call(:windows, _from, state), do: {:reply, state.windows, state}

  def handle_call({:answer, request, status, %Programs.Output{bytes: body}}, _from, state) do
    case take_call(state, request) do
      {nil, state} -> {:reply, :ok, state}
      {call, state} -> {:reply, :ok, answer_call(state, call.id, status, body)}
    end
  end

  def handle_call({:event, request, ev, %Programs.Output{bytes: event}}, _from, state) do
    case state.calls do
      %{^request => call} -> {:reply, :ok, event_call(state, call.id, ev, event)}
      _not_held -> {:reply, :ok, state}
    end
  end

  def handle_call({:held, request, pid}, _from, state) do
    case state.calls do
      %{^request => call} ->
        if call.monitor, do: Process.demonitor(call.monitor, [:flush])
        call = %{call | monitor: Process.monitor(pid)}
        {:reply, {:ok, self()}, %{state | calls: Map.put(state.calls, request, call)}}

      _not_held ->
        {:reply, :gone, state}
    end
  end

  # What a viewer said is wanted while its connection stands.
  def handle_call({:wanted_said, screen}, _from, state),
    do: {:reply, watching?(state, screen), state}

  # So is its view's size, which is the one it has as the writer asks.
  def handle_call({:wanted_size, id}, _from, state) do
    if watching?(state, id) do
      %{watch: %{screen: screen, view: view} = watch} = state
      {:reply, view, put_screen(state, watch, %{screen | sizing: false})}
    else
      {:reply, false, state}
    end
  end

  def handle_call({:watch, viewer, ask, deadline, asked}, _from, state) do
    cond do
      # Its caller has stopped waiting: nothing is admitted for it.
      now() > deadline ->
        {:reply, {:error, :unavailable}, state}

      state.stopping ->
        {:reply, {:error, :turned_off}, state}

      true ->
        state = end_watch(state, :replaced)

        watch =
          Map.merge(asked, %{
            ref: make_ref(),
            ask: ask,
            viewer: viewer,
            monitor: Process.monitor(viewer),
            screen: nil
          })

        tell(watch, :watching)
        state = used(%{state | watch: watch}, watch.window)

        state =
          case state.phase do
            :ready -> pump(state)
            # Its screen is asked for once the browser says hello.
            :starting -> state
            :idle -> begin(state, watch)
          end

        {:reply, {:ok, {self(), watch.ref}}, state}
    end
  end

  # A stop during a start closes what the start opens once it answers.
  def handle_call(:stop, _from, %{starting: %Task{}} = state),
    do: {:reply, :ok, %{answer_all(state, {:error, :turned_off}) | stopping: true}}

  def handle_call(:stop, _from, state) do
    state = answer_all(state, {:error, :turned_off})
    {:stop, :normal, :ok, close_session(state)}
  end

  # What the viewer took lets the driver send on; what it said is written,
  # numbered, unless the screen holds as many of its messages as it may.
  @impl true
  def handle_cast(
        {:say, ref, viewer, id, taken, bytes},
        %{watch: %{ref: ref, viewer: viewer, screen: %{id: id} = screen} = watch} = state
      ) do
    cond do
      taken < screen.seen or taken > screen.next or not sayable?(screen, bytes) ->
        {:noreply, end_watch(state, :screen_ended)}

      is_nil(bytes) ->
        {:noreply, state |> put_screen(watch, %{screen | seen: taken}) |> screen_ack()}

      true ->
        write(state, screen_frame(id, screen.said, bytes), {:said, id})

        {:noreply,
         state
         |> put_screen(watch, %{screen | seen: taken, said: screen.said + 1})
         |> screen_ack()}
    end
  end

  def handle_cast({:say, _ref, _viewer, _ended_screen, _taken, _bytes}, state),
    do: {:noreply, state}

  # The view's size, which a screen asked for later is asked for at.
  def handle_cast({:view, ref, viewer, view}, %{watch: %{ref: ref, viewer: viewer}} = state),
    do: {:noreply, sized(put_in(state.watch.view, view))}

  def handle_cast({:view, _ref, _viewer, _view}, state), do: {:noreply, state}

  # A caller that stopped waiting for its watch withdraws it.
  def handle_cast({:withdraw, ask, viewer}, %{watch: %{ask: ask, viewer: viewer}} = state),
    do: {:noreply, end_watch(state, nil)}

  def handle_cast({:unwatch, ref, viewer}, %{watch: %{ref: ref, viewer: viewer}} = state),
    do: {:noreply, end_watch(state, nil)}

  def handle_cast({ending, _which, _viewer}, state) when ending in [:withdraw, :unwatch],
    do: {:noreply, state}

  # The session's start, made off the holder so a slow service never
  # delays a delivery.
  @impl true
  def handle_info({ref, started}, %{starting: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    started(started, %{state | starting: nil})
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{starting: %Task{ref: ref}} = state),
    do: {:stop, :normal, answer_all(%{state | starting: nil}, {:error, :unavailable})}

  # The page of a window to be made again was read, or could not be.
  def handle_info({ref, restore}, state) when is_map_key(state.reading, ref) do
    Process.demonitor(ref, [:flush])
    {_not_loaded, state} = pop_in(state.reading[ref])
    {:noreply, send_request(state, restore)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.reading, ref) do
    {not_loaded, state} = pop_in(state.reading[ref])
    {:noreply, send_request(state, not_loaded)}
  end

  # The watch's viewer is gone.
  def handle_info(
        {:DOWN, monitor, :process, _pid, _reason},
        %{watch: %{monitor: monitor}} = state
      ),
      do: {:noreply, end_watch(state, nil)}

  # A call's holding process is gone.
  def handle_info({:DOWN, monitor, :process, _pid, _reason} = message, state) do
    case Enum.find(state.calls, fn {_request, call} -> call.monitor == monitor end) do
      nil ->
        Prima.LoggerContext.unexpected(__MODULE__, message)
        {:noreply, state}

      {request, _call} ->
        {call, state} = take_call(state, request)
        state = refuse_call(state, call.id, :unavailable)
        {:noreply, announce(state, :ended, call.window, request)}
    end
  end

  def handle_info({:EXIT, writer, reason}, %{writer: writer} = state),
    do: {:stop, reason, answer_all(state, {:error, :unavailable})}

  def handle_info({:EXIT, _task, _reason}, state), do: {:noreply, state}

  def handle_info({Programs, session, {kind, delivery, %Programs.Output{bytes: bytes}}}, state)
      when kind in [:bytes, :tail] and session == state.session do
    buffer = if kind == :tail, do: bytes, else: state.buffer.bytes <> bytes
    {bodies, rest} = Frame.decode(buffer)
    # A connection's bytes cut by a tail are no stream: it ends before what
    # the tail holds of it is read.
    state = if kind == :tail, do: end_screen(state), else: state
    state = Enum.reduce(bodies, %{state | buffer: Programs.Output.new(rest)}, &frame/2)
    state = if kind == :tail, do: recover(state), else: state |> screen_ack() |> screen_taken()
    _ = Programs.taken(state.browser, session, delivery)
    {:noreply, idle(state)}
  end

  def handle_info({Programs, session, {:ended, reason}}, %{session: session} = state) do
    state = answer_all(%{state | session: nil}, {:error, {:ended, reason}})
    {:stop, :normal, state}
  end

  def handle_info({Programs, _another_session, _delivery}, state), do: {:noreply, state}

  def handle_info({:expired, id}, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {:noreply, state}

      {request, pending} ->
        {:noreply,
         %{state | pending: pending} |> settle(request, {:error, :unavailable}) |> idle()}
    end
  end

  def handle_info(:hello_expired, %{phase: :starting} = state) do
    state = answer_all(state, {:error, :unavailable})
    {:stop, :normal, close_session(state)}
  end

  def handle_info(:hello_expired, state), do: {:noreply, state}

  def handle_info({:write_failed, {:request, id}, _reason}, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {:noreply, state}

      {request, pending} ->
        Process.cancel_timer(request.timer)
        {:noreply, settle(%{state | pending: pending}, request, {:error, :unavailable})}
    end
  end

  # What a screen's connection was not handed is a piece it misses.
  def handle_info(
        {:write_failed, {kind, id}, _reason},
        %{watch: %{screen: %{id: id}}} = state
      )
      when kind in [:said, :size, :screenack],
      do: {:noreply, end_watch(state, :screen_ended)}

  def handle_info({:write_failed, _control, _reason}, state), do: {:noreply, state}

  # Nothing had been left to hold the browser for, and nothing came since.
  def handle_info(:rest, state) do
    if at_rest?(state), do: {:stop, :normal, close_session(state)}, else: {:noreply, state}
  end

  # The windows nobody used for long enough are put away, and those of a
  # thread archived or gone that still stand. The wall clock may have been set
  # back meanwhile: nothing was used later than now.
  def handle_info(:look, state) do
    now = wall()
    used = Map.new(state.windows, &{&1, min(Map.get(state.used, &1, now), now)})

    state = close_put_away(%{state | used: used, look: nil}, state.windows)

    unused =
      Enum.reject(state.windows, &(now - used[&1] < @unused_ms or in_use?(state, &1)))

    {:noreply, unused |> Enum.reduce(state, &put_away(&2, &1, :unused)) |> idle()}
  end

  # A thread of the person's was archived or deleted: every window held is
  # read again, then, and those whose thread is put away are closed.
  def handle_info(%ThreadListed{} = listed, state) do
    if listed.kind == :removed or listed.archived == true,
      do: {:noreply, state |> end_put_away() |> close_put_away(state.windows)},
      else: {:noreply, state}
  end

  def handle_info(message, state) do
    Prima.LoggerContext.unexpected(__MODULE__, message)
    {:noreply, state}
  end

  # A holder that stops for any reason leaves no session it held running.
  # Every call it held ends with it, which their holders hear by their
  # monitors of it (`held/5`), a holder killed outright as well.
  @impl true
  def terminate(_reason, state) do
    _ = close_session(state)
    if state.watch, do: tell(state.watch, {:ended, :unavailable})
    :ok
  end

  # What a page shows and what the person's turns type pass through here,
  # in its state, its messages and its replies: no status, debug log or
  # crash report prints a byte of either. Every binary its state, last
  # message, exit reason and debug log hold, at any depth, shows as its
  # size alone.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {key, value} when key in [:state, :message, :reason, :log] -> {key, scrub(value)}
      other -> other
    end)
  end

  defp scrub(binary) when is_binary(binary), do: "#{byte_size(binary)} bytes"

  defp scrub(%module{} = struct),
    do: {module, struct |> Map.from_struct() |> scrub()}

  defp scrub(map) when is_map(map), do: Map.new(map, fn {key, value} -> {key, scrub(value)} end)
  defp scrub([head | tail]), do: [scrub(head) | scrub(tail)]

  defp scrub(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> scrub() |> List.to_tuple()

  defp scrub(other), do: other

  # ---------------------------------------------------------------------------

  defp start_session(state, start) do
    %{instance: instance, athanor_id: athanor_id, browser: browser, chrome: chrome} = state
    Process.send_after(self(), :hello_expired, @start_ms)
    holder = self()

    # The session is held by this process from the moment it is asked for,
    # not by the task that asks: it ends with this holder, however either
    # ends. The setting is read here, by a holder already registered, before
    # anything starts: one `stop/3` did not find reads it off.
    task =
      Task.async(fn ->
        with {:ok, person} <- started_as(start.()),
             {:ok, args} <- Frame.start_args(person),
             {:ok, row} <- instance |> row(athanor_id, chrome) |> of_chrome(chrome),
             :ok <- close_running(browser, row.id) do
          Programs.start(browser, row.id, %{
            rows: @rows,
            cols: @cols,
            args: args,
            held_by: holder,
            farewell: Frame.message(%{"t" => "end"})
          })
        end
      end)

    %{state | phase: :starting, starting: task}
  end

  # The check's answer: a yes with the person the browser starts with, or
  # any other answer for no.
  defp started_as({:ok, %{} = person}), do: {:ok, person}
  defp started_as(_no), do: {:error, :turned_off}

  defp started({:ok, session}, %{stopping: true} = state),
    do: {:stop, :normal, close_session(%{state | session: session})}

  defp started({:ok, session}, state) do
    case Programs.attach(state.browser, session) do
      {:ok, %{tail: %Programs.Output{bytes: tail}}} ->
        {bodies, rest} = Frame.decode(tail)
        state = %{state | session: session, buffer: Programs.Output.new(rest)}
        {:noreply, Enum.reduce(bodies, state, &frame/2)}

      {:error, _gone} ->
        {:stop, :normal, answer_all(state, {:error, :unavailable})}
    end
  end

  defp started({:error, reason}, state),
    do: {:stop, :normal, answer_all(state, {:error, reason})}

  # One frame the driver sent.
  defp frame(body, state) do
    case Jason.decode(body) do
      {:ok, %{"t" => "hello"} = hello} -> hello(hello, state)
      {:ok, %{"t" => "res"} = res} -> response(res, state)
      {:ok, %{"t" => "gone", "id" => id}} -> gone(id, state)
      {:ok, %{"t" => "screen"} = bytes} -> drawn(bytes, state)
      {:ok, %{"t" => "screenack", "id" => id, "seq" => seq}} -> took(id, seq, state)
      {:ok, %{"t" => "screenend", "id" => id}} -> screen_ended(id, state)
      {:ok, %{"t" => "windows"} = windows} -> windows(windows, state)
      {:ok, %{"t" => "tabs"} = tabs} -> tabs(tabs, state)
      {:ok, %{"t" => "call", "id" => id} = call} when is_integer(id) -> call(call, state)
      {:ok, %{"t" => "callend", "id" => id}} when is_integer(id) -> callend(id, state)
      _unknown -> state
    end
  end

  # ---------------------------------------------------------------------------
  # A page's calls

  # A call naming a put of its window that is kept is held and announced
  # with that put; any other is answered at once and announced to nobody.
  defp call(%{"id" => id} = call, state) do
    case read_call(call) do
      {:ok, window, put_id, op, body} ->
        case put_of(state, window, put_id) do
          nil -> refuse_call(state, id, :unavailable)
          put -> hold(state, id, window, op, body, put)
        end

      {:error, reason} ->
        refuse_call(state, id, reason)
    end
  end

  # The put `id` of `window`: one that succeeded and is kept, or one sent
  # and not yet answered, whose entry the driver may already show.
  defp put_of(state, window, id) do
    case {state.puts, state.pending} do
      {%{{^window, ^id} => put}, _pending} -> put
      {_puts, %{^id => %{upload?: true, window: ^window} = request}} -> put_fields(request)
      _neither -> nil
    end
  end

  defp put_fields(request), do: %{turn_id: request.turn_id, tincture: request.tincture}

  defp read_call(%{"win" => window, "put" => put_id, "op" => op, "body" => body})
       when is_binary(window) and is_integer(put_id) and op in @call_ops and is_binary(body) do
    case Base.decode64(body) do
      {:ok, bytes} ->
        if byte_size(bytes) <= Frame.call_max_body(),
          do: {:ok, window, put_id, op, bytes},
          else:
            {:error,
             {:invalid_argument,
              "A call's body is past the #{Frame.call_max_body()} bytes the browser takes."}}

      :error ->
        {:error, malformed_call()}
    end
  end

  defp read_call(_malformed), do: {:error, malformed_call()}

  defp malformed_call,
    do:
      {:invalid_argument,
       "A call names its window, its put, invoke or action, and its body in base64."}

  defp hold(state, id, window, op, body, put) do
    request = Prima.UUID7.generate_id("pgc")
    call = %{id: id, window: window, monitor: nil}

    state = %{
      state
      | calls: Map.put(state.calls, request, call),
        call_ids: Map.put(state.call_ids, id, request)
    }

    announce(state, :call, window, request, op: op, body: body, put: put)
  end

  # The driver gave a call up: it ended unanswered.
  defp callend(id, state) do
    case state.call_ids do
      %{^id => request} ->
        {call, state} = take_call(state, request)
        announce(state, :ended, call.window, request)

      _not_held ->
        state
    end
  end

  # The held call `request` and the state that holds it no more.
  defp take_call(state, request) do
    case Map.pop(state.calls, request) do
      {nil, _calls} ->
        {nil, state}

      {call, calls} ->
        if call.monitor, do: Process.demonitor(call.monitor, [:flush])
        {call, %{state | calls: calls, call_ids: Map.delete(state.call_ids, call.id)}}
    end
  end

  defp answer_call(state, id, status, body) do
    with {:ok, json} <-
           Jason.encode(%{"t" => "answer", "id" => id, "status" => status, "body" => body}),
         true <- byte_size(json) <= Frame.max_to_driver() do
      write(state, Frame.encode(json), :answer)
      state
    else
      _past_one_frame ->
        refuse_call(
          state,
          id,
          {:invalid_argument, "The answer to this call is larger than the browser takes."}
        )
    end
  end

  # One event of the call's run, its JSON as the caller encoded it, beside
  # the call's answer; one past one frame is passed over.
  defp event_call(state, id, ev, event) do
    json =
      IO.iodata_to_binary([
        ~s({"t":"event","id":),
        Integer.to_string(id),
        ~s(,"ev":),
        Jason.encode!(ev),
        ~s(,"event":),
        event,
        "}"
      ])

    if byte_size(json) <= Frame.max_to_driver(), do: write(state, Frame.encode(json), :event)
    state
  end

  # The call answered with the wire's refusal, at the status its class
  # answers with.
  defp refuse_call(state, id, reason) do
    refusal = Sanctum.Refusals.classify(reason)

    answer = %{
      "t" => "answer",
      "id" => id,
      "status" => Prima.Refusal.http_status(refusal.class),
      "body" => Jason.encode!(Prima.TinctureWire.refusal(refusal))
    }

    write(state, Frame.message(answer), :answer)
    state
  end

  defp announce(state, kind, window, request, fields \\ []) do
    page_call =
      PageCall.new(
        Prima.Actor.in_athanor(state.instance, state.athanor_id),
        kind,
        [user_id: state.user_id, thread_id: window, request: request] ++ fields
      )

    _ = Cyfr.Bus.broadcast_global(state.instance, Cyfr.Bus.page_calls(), page_call)
    state
  end

  # A driver that could not start Chrome is closed; its end, which names
  # the session still held here, stops this holder.
  defp hello(%{"error" => sentence}, %{phase: :starting} = state) when is_binary(sentence) do
    state = answer_all(state, {:error, {:driver, "start", sentence}})
    _ = Programs.close(state.browser, state.session)
    state
  end

  defp hello(_hello, %{phase: :starting} = state) do
    pump(%{state | phase: :ready})
  end

  defp hello(_hello, state), do: state

  defp send_request(state, request) do
    id = state.next_id
    {upload, request} = Map.pop(request, :upload)
    request = Map.put(request, :upload?, upload != nil)

    # The arguments' JSON, as the caller encoded it, is the frame's `args`;
    # a put says how many parts follow it.
    frame =
      Frame.encode(
        IO.iodata_to_binary([
          ~s({"t":"req","id":),
          Integer.to_string(id),
          ~s(,"win":),
          Jason.encode!(request.window),
          ~s(,"op":),
          Jason.encode!(request.op),
          ~s(,"args":),
          request.args.bytes,
          if(upload, do: [~s(,"of":), Integer.to_string(length(upload))], else: []),
          "}"
        ])
      )

    if byte_size(frame) > Frame.max_to_driver() do
      settle(state, Map.merge(request, %{id: id, timer: nil}), {:error, :too_large})
    else
      wait = if request.kind in [:putaway, :restore], do: @moving_ms, else: @request_ms
      timer = Process.send_after(self(), {:expired, id}, wait)
      request = Map.merge(request, %{id: id, timer: timer, parts: %{}, of: nil, size: 0})
      # A put's parts follow its request in the same write, under its one
      # decision. A part's base64 needs no escaping in JSON.
      parts =
        for {part, seq} <- Enum.with_index(upload || []) do
          Frame.encode(
            IO.iodata_to_binary([
              ~s({"t":"part","id":),
              Integer.to_string(id),
              ~s(,"seq":),
              Integer.to_string(seq),
              ~s(,"part":"),
              part.bytes,
              ~s("})
            ])
          )
        end

      write(state, IO.iodata_to_binary([frame | parts]), {:request, id})
      state = %{state | next_id: id + 1, pending: Map.put(state.pending, id, request)}
      if request.kind == :screen, do: asked(state, id), else: state
    end
  end

  defp response(%{"id" => id, "seq" => seq, "of" => of, "part" => part}, state)
       when is_integer(id) and is_integer(seq) and is_integer(of) and seq >= 0 and seq < of and
              is_binary(part) do
    case {Map.get(state.pending, id), Base.decode64(part)} do
      {nil, _part} ->
        # A response no request waits for any more ends at once.
        acknowledge(state, id, of - 1)

      {request, {:ok, bytes}} when request.of in [nil, of] ->
        held_part = Map.get(request.parts, seq, Programs.Output.new(""))
        size = request.size - byte_size(held_part.bytes) + byte_size(bytes)

        if size > Frame.max_response() do
          # A response past the bound is taken no further and nothing more
          # of it is kept: the acknowledgement of its last chunk tells the
          # driver this holder wants no more of it.
          acknowledge(state, id, of - 1)
          refuse(state, id, request, {:error, :response_too_large})
        else
          parts = Map.put(request.parts, seq, Programs.Output.new(bytes))
          # A chunk past a gap is held and not acknowledged; one within the
          # unbroken run, a repeat among them, acknowledges the whole run.
          held = unbroken(parts)
          if seq <= held, do: acknowledge(state, id, held)

          if map_size(parts) == of,
            do: answer(state, id, request, Enum.map_join(0..(of - 1), &parts[&1].bytes)),
            else: %{
              state
              | pending: Map.put(state.pending, id, %{request | parts: parts, of: of, size: size})
            }
        end

      {request, _unreadable} ->
        acknowledge(state, id, of - 1)
        answer(state, id, request, nil)
    end
  end

  defp response(_malformed, state), do: state

  # The last chunk of the unbroken run held from the first, -1 for none.
  defp unbroken(parts) do
    Enum.reduce_while(0..map_size(parts)//1, -1, fn seq, last ->
      if Map.has_key?(parts, seq), do: {:cont, seq}, else: {:halt, last}
    end)
  end

  defp owned?(%{caller: caller, turn_id: turn_id}),
    do: match?({:ok, {_athanor_id, _user_id, ^turn_id}}, turn(caller))

  defp unwanted(state, id, request, reply) do
    Process.cancel_timer(request.timer)
    if reply, do: GenServer.reply(request.from, reply)
    idle(%{state | pending: Map.delete(state.pending, id)})
  end

  defp refuse(state, id, request, reply) do
    Process.cancel_timer(request.timer)
    settle(%{state | pending: Map.delete(state.pending, id)}, request, reply)
  end

  # A request's answer: an action's caller is replied to; the watch takes
  # its screen's, if it still stands on it; what waited for a window to be
  # put away or made again goes on, or hears that it was not.
  defp settle(state, %{kind: :screen, id: id}, reply), do: screen_answered(state, id, reply)
  # What waits in a thread that is archived still goes with its window.
  defp settle(state, %{kind: :putaway, why: :archived, window: window}, _reply) do
    if put_away?(state.instance, state.athanor_id, window),
      do: state |> not_made(window, {:error, :not_owned}) |> pump(),
      else: pump(state)
  end

  defp settle(state, %{kind: :putaway, why: {:room, window}}, {:error, _} = refused),
    do: state |> not_made(window, refused) |> pump()

  defp settle(state, %{kind: :putaway}, _reply), do: pump(state)

  defp settle(state, %{kind: :restore, window: window}, reply) do
    if match?({:ok, _}, reply) and window in state.windows do
      state |> used(window) |> pump()
    else
      refused = with {:ok, _none_stands} <- reply, do: {:error, :unavailable}
      state |> not_made(window, refused) |> pump()
    end
  end

  defp settle(state, request, reply) do
    GenServer.reply(request.from, reply)
    used(state, request.window)
  end

  defp gone(id, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      {request, pending} ->
        Process.cancel_timer(request.timer)
        settle(%{state | pending: pending}, request, {:error, :unavailable})
    end
  end

  defp answer(state, id, request, text) do
    Process.cancel_timer(request.timer)
    state = %{state | pending: Map.delete(state.pending, id)}

    case text && Jason.decode(text) do
      {:ok, %{"ok" => %{} = answer}} ->
        state |> put_shown(request) |> settle(request, {:ok, answer})

      {:ok,
       %{
         "error" => %{
           "code" => "dialog",
           "message" => sentence,
           "box" => %{"kind" => kind, "words" => words}
         }
       }}
      when is_binary(sentence) and is_binary(kind) and is_binary(words) ->
        settle(state, request, {:error, {:page_box, sentence, %{kind: kind, words: words}}})

      {:ok, %{"error" => %{"code" => code, "message" => sentence}}}
      when is_binary(code) and is_binary(sentence) ->
        settle(state, request, {:error, {:driver, code, sentence}})

      _unreadable ->
        settle(state, request, {:error, :unavailable})
    end
  end

  # A put that succeeded is kept, and the window's other puts are
  # forgotten: the driver shows one put of a window at a time, the one it
  # answered last.
  defp put_shown(state, %{upload?: true, window: window, id: id} = request) do
    puts = Map.reject(state.puts, &match?({{^window, _id}, _put}, &1))
    %{state | puts: Map.put(puts, {window, id}, put_fields(request))}
  end

  defp put_shown(state, _request), do: state

  # The windows that stand, as the driver tells them. One that went leaves
  # its thread the tabs it was last told with, and its puts and the person's
  # watch of it end with it; one that came goes again when its thread is put
  # away; and what waits goes on.
  defp windows(%{"names" => names}, state) when is_list(names) do
    {gone, came} = {state.windows -- names, names -- state.windows}
    for window <- gone, do: keep(state, window)
    watched_gone? = state.watch != nil and state.watch.window in gone
    state = if watched_gone?, do: end_watch(state, :no_window), else: state
    state = Enum.reduce(came, state, &used(&2, &1))

    %{
      state
      | windows: names,
        tabs: Map.drop(state.tabs, gone),
        used: Map.drop(state.used, gone),
        puts: Map.filter(state.puts, fn {{window, _id}, _put} -> window in names end)
    }
    |> close_put_away(came)
    |> pump()
  end

  defp windows(_malformed, state), do: state

  # A window's tabs as they stand: what its thread keeps of it should it go.
  defp tabs(%{"win" => window, "tabs" => tabs, "front" => front}, state)
       when is_binary(window) and is_list(tabs) and is_integer(front) do
    if Enum.all?(
         tabs,
         &match?(%{"url" => url, "by" => by} when is_binary(url) and is_binary(by), &1)
       ),
       do: put_in(state.tabs[window], json(%{"tabs" => tabs, "front" => front})),
       else: state
  end

  defp tabs(_malformed, state), do: state

  # After a tail: each response still incomplete is asked for again from
  # its first missing chunk.
  # Which windows stand is asked again, and so is the watch's screen, whose
  # connection ended with what the tail lost.
  defp recover(state) do
    for {id, request} <- state.pending do
      first = Enum.find(0..map_size(request.parts), &(not Map.has_key?(request.parts, &1)))
      write(state, Frame.message(%{"t" => "again", "id" => id, "seq" => first}), :again)
    end

    write(state, Frame.message(%{"t" => "which"}), :which)
    pump(state)
  end

  defp acknowledge(state, id, seq) do
    write(state, Frame.message(%{"t" => "ack", "id" => id, "seq" => seq}), :ack)
    state
  end

  # Every action waiting is answered `reply` and the watch ends with its
  # reason, once what stood is kept, which who hears of the end may ask for.
  # The holder stops after it, and its end announces every call it still
  # holds (`terminate/2`).
  defp answer_all(state, {:error, reason} = reply) do
    for window <- state.windows, do: keep(state, window)

    for request <- Map.values(state.pending) do
      Process.cancel_timer(request.timer)
      if request.kind == :act, do: GenServer.reply(request.from, reply)
    end

    for request <- state.queued, do: GenServer.reply(request.from, reply)

    if state.watch do
      Process.demonitor(state.watch.monitor, [:flush])
      tell(state.watch, {:ended, reason})
    end

    %{state | pending: %{}, queued: [], watch: nil}
  end

  # ---------------------------------------------------------------------------
  # Which windows stand

  # Everything that waits for a window is taken up, in the order it came:
  # an action, then the watch.
  defp pump(%{phase: :ready} = state) do
    {waiting, state} =
      Enum.reduce(state.queued, {[], %{state | queued: []}}, fn request, {waiting, state} ->
        case take_up(state, request) do
          {:waits, state} -> {[request | waiting], state}
          {:taken, state} -> {waiting, state}
        end
      end)

    %{state | queued: Enum.reverse(waiting)} |> take_up_watch() |> idle()
  end

  defp pump(state), do: state

  # What a request or a watch finds with no browser running: a close needs
  # none, and neither does a watch of a thread that kept no window.
  defp begin(state, %{op: "close"}) do
    [request] = state.queued
    kept = kept(state.instance, state.athanor_id, request.window)
    {:taken, state} = make(%{state | queued: []}, request, kept)
    idle(state)
  end

  defp begin(state, %{viewer: _, window: window, start: start}) do
    if kept(state.instance, state.athanor_id, window) == {:ok, nil},
      do: end_watch(state, :no_window),
      else: start_session(state, start)
  end

  defp begin(state, request), do: start_session(state, request.start)

  defp take_up(state, %{window: window} = request) do
    cond do
      moving?(state, window) ->
        {:waits, state}

      window in taken(state) ->
        {:taken, send_request(state, request)}

      true ->
        make(state, request, kept(state.instance, state.athanor_id, window))
    end
  end

  # An action in a thread with no window. One that kept its tabs has them
  # made again first, but for a close, which leaves it nothing to bring back.
  defp make(state, %{op: "close"} = request, {:ok, kept}) do
    forgotten =
      if kept, do: Arca.BrowserTabs.put(actor(state), request.window, nil), else: :ok

    answer =
      with :ok <- forgotten,
           do: {:ok, %{"closed" => kept != nil}},
           else: (_ -> {:error, :unavailable})

    {:taken, settle(state, request, answer)}
  end

  defp make(state, %{op: op} = request, {:ok, nil}) when op not in ["open", "page"],
    do: {:taken, send_request(state, request)}

  defp make(state, request, {:ok, kept}) do
    case room(state, request.window) do
      {:made, state} when kept == nil -> {:taken, send_request(state, request)}
      {:made, state} -> {:waits, make_again(state, request, kept)}
      {:waits, state} -> {:waits, state}
      :none -> {:taken, settle(state, request, {:error, :too_many_windows})}
    end
  end

  defp make(state, request, {:error, _unread}),
    do: {:taken, settle(state, request, {:error, :unavailable})}

  # The watch's screen, its window in front, made again first when its thread
  # kept one. The watch of a thread that has none ends.
  defp take_up_watch(%{watch: %{screen: nil, window: window}} = state) do
    cond do
      moving?(state, window) -> state
      window in taken(state) -> screen(state)
      true -> make_watched(state, kept(state.instance, state.athanor_id, window))
    end
  end

  defp take_up_watch(state), do: state

  defp make_watched(state, {:ok, nil}), do: end_watch(state, :no_window)

  defp make_watched(%{watch: watch} = state, {:ok, kept}) do
    case room(state, watch.window) do
      {:made, state} -> make_again(state, watch, kept)
      {:waits, state} -> state
      :none -> end_watch(state, :too_many_windows)
    end
  end

  defp make_watched(state, {:error, _unread}), do: end_watch(state, :unavailable)

  # Room for `window` beside those that stand or are being made: with none,
  # the one unused longest is put away for it, unless one is leaving already.
  defp room(state, window) do
    cond do
      length(taken(state)) < @max_windows ->
        {:made, state}

      Enum.any?(state.pending, &match?({_id, %{kind: :putaway}}, &1)) ->
        {:waits, state}

      unused =
          state.windows
          |> Enum.reject(&in_use?(state, &1))
          |> Enum.min_by(&state.used[&1], fn -> nil end) ->
        {:waits, put_away(state, unused, {:room, window})}

      true ->
        :none
    end
  end

  # The threads whose window stands, or that have one asked for.
  defp taken(state) do
    asked =
      for {_id, %{op: op, window: window}} <- state.pending,
          op in ["open", "page", "restore"],
          do: window

    Enum.uniq(state.windows ++ asked ++ for({_ref, restore} <- state.reading, do: restore.window))
  end

  # A window is in use while the person watches it or something of Aqua's
  # runs in it or waits for it.
  defp in_use?(state, window),
    do:
      wanted_by?(state, window) or moving?(state, window) or
        Enum.any?(state.pending, fn {_id, request} -> request.window == window end)

  defp wanted_by?(state, window),
    do: match?(%{window: ^window}, state.watch) or Enum.any?(state.queued, &(&1.window == window))

  # Whether the window is being put away or made again, which what comes for
  # it waits for.
  defp moving?(state, window),
    do:
      Enum.any?(state.pending, fn {_id, request} ->
        request.kind in [:putaway, :restore] and request.window == window
      end) or Enum.any?(state.reading, &match?({_ref, %{window: ^window}}, &1))

  defp put_away(state, window, why),
    do:
      send_request(state, %{
        kind: :putaway,
        why: why,
        window: window,
        op: "putaway",
        args: Programs.Output.new("{}"),
        upload: nil
      })

  # The window is made again of what its thread kept. An installed tincture
  # it showed is read again first, off the holder, as whoever came for it.
  defp make_again(
         state,
         %{window: window, page: page},
         %{"put" => %{"tincture" => reference}} = kept
       ) do
    %Task{ref: ref} = Task.async(fn -> restore(window, kept, page.(reference)) end)
    %{state | reading: Map.put(state.reading, ref, restore(window, kept, :none))}
  end

  defp make_again(state, %{window: window}, kept),
    do: send_request(state, restore(window, kept, :none))

  # The request that makes `window` again, with `page` or its own not
  # loaded. The page's calls are the turn's that put it.
  defp restore(window, kept, page) do
    {manifest, put} =
      case page do
        {:ok, %{files: _} = put} ->
          {manifest, parts} = laid_out(put)

          {manifest,
           %{upload: parts, tincture: kept["put"]["tincture"], turn_id: kept["put"]["turn"]}}

        _not_loaded ->
          {%{}, %{upload: nil}}
      end

    Map.merge(put, %{
      kind: :restore,
      window: window,
      op: "restore",
      args: kept |> Map.take(["tabs", "front"]) |> Map.merge(manifest) |> json()
    })
  end

  defp json(map), do: Programs.Output.new(Jason.encode!(map))

  # What waited for `window` hears why it was not made.
  defp not_made(state, window, {:error, reason} = refused) do
    {waited, queued} = Enum.split_with(state.queued, &(&1.window == window))
    for request <- waited, do: GenServer.reply(request.from, refused)
    state = %{state | queued: queued}

    if match?(%{window: ^window, screen: nil}, state.watch),
      do: end_watch(state, reason),
      else: state
  end

  # A window that goes leaves its thread the tabs it was last told with, and
  # nothing when it was closed on purpose, which the driver tells as none:
  # `:ok` once it has them. A page an installed tincture showed is kept by its
  # reference.
  defp keep(state, window) do
    with %Programs.Output{bytes: bytes} <- Map.get(state.tabs, window, :ok),
         {:ok, before} <- kept(state.instance, state.athanor_id, window) do
      %{"tabs" => tabs} = told = Jason.decode!(bytes)
      made = if Enum.any?(tabs, &made?/1), do: installed(state, window), else: %{}
      kept = if tabs != [], do: Map.merge(told, made)
      if kept == before, do: :ok, else: Arca.BrowserTabs.put(actor(state), window, kept)
    end
  end

  defp made?(%{"by" => "aqua", "url" => url}), do: URI.parse(url).host == Frame.page_host()
  defp made?(_tab), do: false

  defp installed(state, window) do
    Enum.find_value(state.puts, %{}, fn {{of, _id}, put} ->
      if of == window and put.tincture != nil,
        do: %{"put" => %{"tincture" => put.tincture, "turn" => put.turn_id}}
    end)
  end

  defp actor(state), do: Prima.Actor.in_athanor(state.instance, state.athanor_id)

  defp used(state, window), do: put_in(state.used[window], wall())

  # ---------------------------------------------------------------------------
  # Windows whose thread is archived or deleted

  # Each of `windows`, which stand, whose thread, read now, is archived or
  # gone, put away by the holder's own request; one being put away already is
  # asked once. A holder whose session is not ready puts none away.
  defp close_put_away(%{phase: :ready} = state, windows) do
    going = for {_id, %{kind: :putaway, window: window}} <- state.pending, do: window

    (windows -- going)
    |> Enum.filter(&put_away?(state.instance, state.athanor_id, &1))
    |> Enum.reduce(state, &put_away(&2, &1, :archived))
  end

  defp close_put_away(state, _windows), do: state

  # The watch opened for such a thread, whether or not a window of it stands.
  defp end_put_away(%{watch: %{window: window}} = state) do
    if put_away?(state.instance, state.athanor_id, window),
      do: end_watch(state, :put_away),
      else: state
  end

  defp end_put_away(state), do: state

  # Whether the thread a window is named by is put away, read now: gone or
  # archived, or, for a crew member's thread, its room gone or archived.
  # A read that fails keeps the window.
  defp put_away?(instance, athanor_id, thread_id) do
    actor = Prima.Actor.in_athanor(instance, athanor_id)

    case Arca.ThreadStorage.get(actor, thread_id) do
      {:ok, %{kind: "crew", parent_id: room}} when is_binary(room) -> room_put_away?(actor, room)
      {:ok, thread} -> Arca.ThreadStorage.archived?(thread)
      {:error, :not_found} -> true
      {:error, _unread} -> false
    end
  end

  defp room_put_away?(actor, room) do
    case Arca.ThreadStorage.get(actor, room) do
      {:ok, thread} -> Arca.ThreadStorage.archived?(thread)
      {:error, :not_found} -> true
      {:error, _unread} -> false
    end
  end

  defp close_session(%{session: nil} = state), do: state

  # The browser is told to end first (`Opus.Programs.Terminal`), and says a
  # last time what stands in it.
  defp close_session(%{session: session} = state) do
    _ = Programs.close(state.browser, session)
    state = last_told(%{state | session: nil, phase: :idle}, session)
    for window <- state.windows, do: keep(state, window)
    %{state | windows: [], tabs: %{}, puts: %{}}
  end

  defp last_told(state, session) do
    receive do
      {Programs, ^session, {kind, _delivery, %Programs.Output{bytes: bytes}}}
      when kind in [:bytes, :tail] ->
        buffer = if kind == :tail, do: bytes, else: state.buffer.bytes <> bytes
        {bodies, rest} = Frame.decode(buffer)
        state = %{state | buffer: Programs.Output.new(rest)}
        bodies |> Enum.reduce(state, &last_frame/2) |> last_told(session)
    after
      0 -> state
    end
  end

  defp last_frame(body, state) do
    case Jason.decode(body) do
      {:ok, %{"t" => "windows"} = windows} -> windows(windows, state)
      {:ok, %{"t" => "tabs"} = tabs} -> tabs(tabs, state)
      _of_no_more_use -> state
    end
  end

  # ---------------------------------------------------------------------------
  # The person's watch

  defp watching?(state, screen),
    do: match?(%{watch: %{screen: %{id: ^screen}}}, state) and Process.alive?(state.watch.viewer)

  defp put_screen(state, watch, screen), do: %{state | watch: %{watch | screen: screen}}

  defp tell(watch, message), do: send(watch.viewer, {__MODULE__, {self(), watch.ref}, message})

  # Ask the running driver for the screen, the watch's window in front.
  defp screen(state) do
    send_request(state, %{
      kind: :screen,
      window: state.watch.window,
      op: "screen",
      args: state.watch.view |> Jason.encode!() |> Programs.Output.new(),
      from: nil
    })
  end

  # The driver is told the view's size, once however often it changes before
  # the writer comes to it (`{:wanted_size, id}`).
  defp sized(%{watch: %{screen: %{sizing: false} = screen} = watch} = state) do
    write(state, "", {:size, screen.id})
    put_screen(state, watch, %{screen | sizing: true})
  end

  defp sized(state), do: state

  # The watch stands on connection `id` from the moment it is asked for,
  # since its bytes may come before the request's answer. `next` is how many
  # messages of bytes came, `acked` how many the driver knows of, `seen` how
  # many the viewer took; `said` how many of the viewer's went to the
  # screen, `took` how many of those it took and `taken` how many of them
  # the viewer knows of; `sizing` whether its view's size waits for the
  # writer.
  defp asked(state, id) do
    tell(state.watch, {:screen, id})

    put_screen(state, state.watch, %{
      id: id,
      next: 0,
      acked: 0,
      seen: 0,
      said: 0,
      took: 0,
      taken: 0,
      sizing: false
    })
  end

  # The driver's answer to the screen the watch stands on: a refusal ends the
  # watch.
  defp screen_answered(%{watch: %{screen: %{id: id}} = watch} = state, id, reply) do
    case reply do
      {:ok, _open} ->
        tell(watch, :showing)
        state

      {:error, {:driver, "no_window", _sentence}} ->
        end_watch(state, :no_window)

      {:error, reason} ->
        end_watch(state, reason)
    end
  end

  defp screen_answered(state, _ended, _reply), do: state

  # The connection's next bytes go to the viewer, and none is kept.
  defp drawn(
         %{"id" => id, "seq" => seq, "bytes" => bytes},
         %{watch: %{screen: %{id: id} = screen} = watch} = state
       ) do
    with true <- seq == screen.next and seq < screen.acked + Frame.screen_in_flight(),
         true <- is_binary(bytes),
         {:ok, bytes} <- Base.decode64(bytes),
         true <- byte_size(bytes) <= Frame.screen_part_bytes() do
      tell(watch, {:bytes, id, seq + 1, Programs.Output.new(bytes)})
      put_screen(state, watch, %{screen | next: seq + 1})
    else
      _out_of_turn_or_unreadable -> end_watch(state, :screen_ended)
    end
  end

  defp drawn(_of_an_ended_screen, state), do: state

  # The driver is told of every message that came, once for all of them,
  # but of none that would let it be more than `@to_page` ahead of what the
  # viewer took.
  defp screen_ack(%{watch: %{screen: %{} = screen} = watch} = state) do
    upto = min(screen.next, screen.seen + @to_page - Frame.screen_in_flight())

    if upto > screen.acked do
      write(
        state,
        Frame.message(%{"t" => "screenack", "id" => screen.id, "seq" => upto - 1}),
        {:screenack, screen.id}
      )

      put_screen(state, watch, %{screen | acked: upto})
    else
      state
    end
  end

  defp screen_ack(state), do: state

  # The screen took the viewer's messages up to `seq`.
  defp took(id, seq, %{watch: %{screen: %{id: id} = screen} = watch} = state)
       when is_integer(seq) and seq < screen.said,
       do: put_screen(state, watch, %{screen | took: max(screen.took, seq + 1)})

  defp took(_ended_or_malformed, _seq, state), do: state

  # The viewer hears once of all of its messages the screen took.
  defp screen_taken(%{watch: %{screen: %{took: took, taken: taken} = screen} = watch} = state)
       when took > taken do
    tell(watch, {:taken, screen.id, took})
    put_screen(state, watch, %{screen | taken: took})
  end

  defp screen_taken(state), do: state

  defp sayable?(_screen, nil), do: true

  defp sayable?(screen, %Programs.Output{bytes: bytes}) do
    byte_size(bytes) in 1..Frame.screen_part_bytes() and
      screen.said - screen.took < Frame.screen_in_flight()
  end

  # Base64 needs no escaping in JSON.
  defp screen_frame(id, seq, %Programs.Output{bytes: bytes}) do
    Frame.encode(
      IO.iodata_to_binary([
        ~s({"t":"screen","id":),
        Integer.to_string(id),
        ~s(,"seq":),
        Integer.to_string(seq),
        ~s(,"bytes":"),
        Base.encode64(bytes),
        ~s("})
      ])
    )
  end

  # The driver ended the connection.
  defp screen_ended(id, %{watch: %{screen: %{id: id}}} = state),
    do: end_watch(put_screen(state, state.watch, nil), :screen_ended)

  defp screen_ended(_ended, state), do: state

  # The watch's connection ends, asked for or open: the driver is told, and
  # a request of it still waiting is forgotten.
  defp end_screen(%{watch: %{screen: %{id: id}} = watch} = state) do
    write(state, Frame.message(%{"t" => "screenend", "id" => id}), :screenend)
    {request, pending} = Map.pop(state.pending, id)
    if request, do: Process.cancel_timer(request.timer)
    put_screen(%{state | pending: pending}, watch, nil)
  end

  defp end_screen(state), do: state

  # The watch, if there is one, ends: its viewer is told `reason` (nothing
  # when it asked or is gone), and its window is used until now.
  defp end_watch(%{watch: nil} = state, _reason), do: state

  defp end_watch(%{watch: watch} = state, reason) do
    Process.demonitor(watch.monitor, [:flush])
    if reason, do: tell(watch, {:ended, reason})
    %{end_screen(state) | watch: nil} |> used(watch.window) |> idle()
  end

  # While windows stand they are looked at for one nobody uses. With none
  # left and nothing to hold the browser for, it ends, once what is already
  # on its way here was read.
  defp idle(state) do
    cond do
      at_rest?(state) ->
        send(self(), :rest)
        state

      state.look == nil and state.windows != [] ->
        %{state | look: Process.send_after(self(), :look, @look_ms)}

      true ->
        state
    end
  end

  defp at_rest?(state),
    do:
      state.phase != :starting and state.windows == [] and state.pending == %{} and
        state.queued == [] and state.reading == %{}

  # ---------------------------------------------------------------------------
  # The session's input, one write after another in the order asked, each
  # at most the wire's one input.

  defp write(%{session: nil}, _frame, _tag), do: :ok
  # A frame goes to the writer as an `Opus.Programs.Output`, which shows
  # its size alone, since it may carry what a turn types.
  defp write(state, frame, tag),
    do: send(state.writer, {:write, state.session, Programs.Output.new(frame), tag})

  # Just before a request's first byte is written, after every queue it
  # waited in (the holder's mailbox, the browser's start, this writer's
  # mailbox behind earlier writes), the writer asks the holder whether it
  # still wants the request (`{:wanted, id}`), the one decision whether it
  # reaches the driver; what is not wanted is not written, so nothing of it
  # runs. Acknowledgements and requests to send again are written as they
  # come.
  defp write_loop(watch, owner, browser) do
    receive do
      {:write, session, %Programs.Output{bytes: frame}, tag} ->
        if frame = wanted(owner, tag, frame) do
          case write_all(browser, session, frame) do
            :ok -> :ok
            {:error, reason} -> send(owner, {:write_failed, tag, reason})
          end
        end

        write_loop(watch, owner, browser)

      {:DOWN, ^watch, :process, _owner, _reason} ->
        :ok
    end
  end

  defp wanted(owner, {:request, id}, frame), do: asked_of(owner, {:wanted, id}) && frame
  defp wanted(owner, {:said, screen}, frame), do: asked_of(owner, {:wanted_said, screen}) && frame

  # A size is the view's as it is written.
  defp wanted(owner, {:size, screen}, _none) do
    with %{} = view <- asked_of(owner, {:wanted_size, screen}),
         do: Frame.message(Map.merge(view, %{"t" => "screensize", "id" => screen}))
  end

  defp wanted(_owner, _control, frame), do: frame

  defp asked_of(owner, question) do
    GenServer.call(owner, question, @request_ms)
  catch
    :exit, _holder_gone -> false
  end

  defp write_all(_browser, _session, ""), do: :ok

  defp write_all(browser, session, bytes) do
    size = min(byte_size(bytes), Prima.LocusBackends.max_chunk_bytes())
    <<piece::binary-size(^size), rest::binary>> = bytes

    case Programs.input(browser, session, piece) do
      :ok -> write_all(browser, session, rest)
      {:error, reason} -> {:error, reason}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # The clock a computer's sleep does not stop.
  defp wall, do: System.os_time(:millisecond)
end
