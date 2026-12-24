# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Providers.Browser do
  @moduledoc """
  The `browser` tool: Aqua's browser, a real Chrome that is the person's
  alone (`Opus.Browser`), and the person's browser setting
  (`Aqua.BrowserSetting`).

  ## Aqua's actions

  `open` (an http or https address, or with `front` that of the tab in
  front, in Aqua's own), `read` (the page as text, each
  element Aqua can act on marked with its ref), `click` and `type` (an
  element by its ref), `key` (one named key), `page` (below),
  `screenshot` and `close`. They run in a
  turn's chain and nowhere else (`planes: [:in_chain]`), only for a
  person's own sign-in (`consent: :interactive`), and each follows the
  person's browser setting (`follows_setting`): with it on, every one
  is decided as any offered call; with it off, every one is
  refused here before any Chrome starts, and Aqua says the browser is
  turned off. `read` and `screenshot` are reads, `close` a write, and the
  rest reach the outside.

  Each acts on the window of the thread its turn runs in, which
  `Opus.Browser` names from the lineage the gate stamped and from no
  argument, for a caller the session owner proves to be that running
  turn.

  `page` shows a page in the window, from exactly one of: `html`, a page
  of one file Aqua wrote; `files`, a page of several files Aqua hands,
  each a `path` held to `Prima.PathSafety`, of a type the served types
  name by its extension (`Compendium.tincture_served_types/0`), and its
  `content`, text or base64 by its `encoding`, with the page's `name`
  and its `entry` (`index.html` unless named), an html file among them;
  or `tincture`, a tincture version of the person's, read as the endpoint
  reads it and admitted as `source` admits its path
  (`Compendium.tincture_files/3`), held to the put's bound before its
  files are read. Its files are laid out under the
  address a tincture of that name has (`Prima.TinctureUrl.path/3`
  with the `local` publisher), the page of one file as `index.html` of
  the name `page`, and are put into the window (`Opus.Browser.put/3`).
  The entry is handed with the `<base>` and the SDK a tincture's entry is
  served with (`Compendium.tincture_head_tags/3`); a plain page's entry
  is first given a doctype (`Compendium.plain_entry/1`). A tincture's put
  carries the reference it was given, which the window's calls are
  announced with.

  `screenshot` keeps the image as a draft of the turn's attempt, under a
  message id of its own that has not been sent, in the turn's thread,
  with the turn's read threads beside it (`Aqua.Attachments.draft/4`),
  and answers that id: that attempt's `thread.post` publishes it (its
  `screenshot`); one never posted stays unsent, its bytes kept until its
  thread is deleted.
  The turn is proved again before the image is stored, so a turn
  superseded meanwhile writes nothing.

  ## The person's watch

  `watch` shows the person the screen of the Chrome a workspace thread
  works in, that thread's window in front, live, on the page that asked
  (C12), and takes what they do there: the person on a page of their own and no one else (`planes: [:external]`,
  `consent: :interactive`, proved again by the session owner,
  `Opus.Browser.person/1`, and admitted on the console's path alone,
  `Opus.Browser.watch/4`, so a paired device's channel and the command
  line are refused and start nothing), for a workspace thread of their
  own (`Aqua.workspace/2`). It is refused with the turned-off sentence
  while the setting is off, and starts no browser then: off, no browser
  of the person's runs. The watch belongs to the calling process, the
  page's view, which the gate runs the handler on
  (`Opus.Browser.watch/4`): what it shows and its end come to it, what
  the person does goes to that screen under that watch alone, and it ends
  with that process. One open when the setting goes off ends with the
  turned-off sentence.

  ## The setting

  `turn_on` and `turn_off` set the person's browser setting, which holds
  for both of Aqua's browsers; `status` reads it, with whether each is
  added (`browser`, the person's; `apart`, the second, which a workspace
  thread opened apart uses), in words: "added", "not added", "turned off
  in Programs" or "named for another program", and whether either runs. The
  person calls them from Tool Permissions. `turn_on` is theirs alone
  (`planes: [:external]`): no turn calls it, so text Aqua read never
  widens its own reach. A turn calls `status` and `turn_off`, proved as
  the running turn itself; `turn_off` only takes reach away and holds at
  once.
  """

  @behaviour Prima.Provider

  alias Prima.{Arg, Operation}
  alias Sanctum.Context

  @read_chars 65_536
  @max_url 4_096
  @max_text 65_536
  @max_html 4_194_304
  # The name a page of one file is laid out under, and the entry a page of
  # several files opens at unless it names one.
  @page_name "page"
  @default_entry "index.html"
  @keys ~w(Enter Tab Escape Backspace Delete ArrowUp ArrowDown ArrowLeft ArrowRight Home End PageUp PageDown Space)
  # What each action hands the driver of its arguments. `open` with `front` is
  # the driver's own `front`, which opens nothing where Aqua has no window.
  @driver_args %{
    "open" => ["url"],
    "front" => [],
    "read" => [],
    "click" => ["ref"],
    "type" => ["ref", "text"],
    "key" => ["key"],
    "screenshot" => [],
    "close" => []
  }

  # Whether each of Aqua's browsers is added, in the words `status`
  # answers (`added/2`).
  @added %{
    added: "added",
    not_added: "not added",
    disabled: "turned off in Programs",
    not_browser: "named for another program"
  }

  @impl true
  def service, do: "aqua"

  @impl true
  def tools, do: [definition()]

  @doc false
  def definition do
    ref =
      Arg.new("ref", :string,
        required: true,
        max: 32,
        description: "click, type: the element's ref, as read marks it"
      )

    # What an answer says of a window made again, until Aqua has seen it, and
    # a read of another tab in front.
    note =
      Arg.new("note", :string,
        description:
          "That the window had closed and has opened again, until it has been read; from read, that another tab is in front"
      )

    # What open, click and a shown page answer: where the window stands.
    where =
      answer(
        "where",
        [field("url", :string), field("title", :string), note],
        "Where the window stands"
      )

    done = answer("done", [field("done", :boolean), note], "The driver did it")
    setting_answer = answer("setting", [field("on", :boolean)], "The person's browser setting")

    family = [
      kind: :external,
      planes: [:in_chain],
      consent: :interactive,
      follows_setting: true
    ]

    setting = [planes: [:external, :in_chain], consent: :interactive]

    Operation.tool(
      [
        Operation.new(
          "browser",
          "open",
          "Open an address",
          [
            Arg.new("url", :string,
              max: @max_url,
              description: "open: the http or https address to open in this thread's window"
            ),
            Arg.new("front", :boolean,
              description:
                "open: true in place of url, to go on from the tab a read said is in front: its address opens in your own tab, without what was typed there"
            )
          ],
          [answers: [where]] ++ family
        ),
        Operation.new(
          "browser",
          "read",
          "Read the page",
          [
            Arg.new("from", :integer,
              min: 0,
              description:
                "read: the character to read on from, the `next` an earlier answer gave (0 from the start)"
            )
          ],
          Keyword.merge(family,
            kind: :read,
            recovery: :replay_safe,
            answers: [
              answer(
                "text",
                [
                  field("url", :string),
                  field("title", :string),
                  field("text", :string,
                    description:
                      "The window's text from `from`, each element Aqua can act on marked with its ref"
                  ),
                  field("from", :integer, min: 0),
                  field("next", :integer, min: 0, description: "Where the next part starts"),
                  field("total", :integer,
                    min: 0,
                    description: "The text's length in characters"
                  ),
                  note
                ],
                "A part of the window's text"
              )
            ]
          )
        ),
        Operation.new(
          "browser",
          "click",
          "Click an element",
          [ref],
          [answers: [where]] ++ family
        ),
        Operation.new(
          "browser",
          "type",
          "Type into an element",
          [
            ref,
            Arg.new("text", :string,
              required: true,
              max: @max_text,
              description: "type: the text to type into the element"
            )
          ],
          [answers: [done]] ++ family
        ),
        Operation.new(
          "browser",
          "key",
          "Press a key",
          [
            Arg.new("key", :string,
              required: true,
              enum: @keys,
              description: "key: the key to press"
            )
          ],
          [answers: [done]] ++ family
        ),
        Operation.new(
          "browser",
          "page",
          "Show a page",
          [
            Arg.new("html", :string,
              max: @max_html,
              description:
                "for page, a page of one file to show in this thread's window, as html; give exactly one of html, files and tincture"
            ),
            Arg.new(
              "files",
              {:array,
               Arg.new(
                 nil,
                 {:record,
                  [
                    Arg.new("path", :string,
                      required: true,
                      description: "the file's path in the page, as css/site.css"
                    ),
                    Arg.new("content", :string,
                      required: true,
                      bulk: true,
                      description: "the file's content: its text, or its bytes in base64"
                    ),
                    Arg.new("encoding", :string,
                      enum: ["text", "base64"],
                      description:
                        "base64 when content is the file's bytes in base64; text otherwise"
                    )
                  ]}
               )},
              min: 1,
              max: Opus.Browser.put_bound().files,
              description:
                "for page, a page of several files to show in this thread's window, each {path, content, encoding}, with name and entry"
            ),
            Arg.new("name", :string,
              description: "page with files: the page's name, the last segment of its address"
            ),
            Arg.new("entry", :string,
              description:
                "page with files: the path of the html file it opens at, index.html unless named"
            ),
            Arg.new("tincture", :string,
              description:
                "for page, a tincture version of yours to show as it is served, as t:local.<name>:<version>"
            )
          ],
          [answers: [where]] ++ family
        ),
        Operation.new(
          "browser",
          "screenshot",
          "Take a screenshot",
          [],
          Keyword.merge(family,
            kind: :read,
            answers: [
              answer(
                "screenshot",
                [
                  field("message_id", :string,
                    description:
                      "The unsent message the image is kept under, which a post shows it by"
                  ),
                  field(
                    "attachment",
                    {:record,
                     [
                       field("filename", :string),
                       field("stored_name", :string),
                       field("media_type", :string),
                       field("size", :integer, min: 0, description: "Its bytes")
                     ]},
                    description: "The kept image's reference"
                  ),
                  field("width", :integer),
                  field("height", :integer),
                  note
                ],
                "The image, kept as a draft of the turn's attempt"
              )
            ]
          )
        ),
        Operation.new(
          "browser",
          "close",
          "Close the window",
          [],
          Keyword.merge(family,
            kind: :write,
            answers: [
              answer(
                "closed",
                [field("closed", :boolean, description: "Whether a window stood to close")],
                "The window closed"
              )
            ]
          )
        ),
        Operation.new(
          "browser",
          "watch",
          "Show the person the browser",
          [
            Arg.new("thread", :string,
              required: true,
              max: 64,
              description: "watch: the workspace thread whose window comes to the front"
            ),
            Arg.new("width", :integer,
              required: true,
              min: 16,
              max: 4096,
              description: "watch: the width, in pixels, the browser's screen is shown at"
            ),
            Arg.new("height", :integer,
              required: true,
              min: 16,
              max: 4096,
              description: "watch: the height, in pixels, the browser's screen is shown at"
            )
          ],
          kind: :read,
          planes: [:external],
          consent: :interactive,
          answers: [
            answer(
              "watching",
              [
                field("watching", :string,
                  description: "The workspace thread whose window came to the front"
                )
              ],
              "The watch begun"
            )
          ]
        ),
        Operation.new(
          "browser",
          "status",
          "Browser setting",
          [],
          [
            kind: :read,
            recovery: :replay_safe,
            answers: [
              answer(
                "status",
                [
                  field("on", :boolean, description: "The person's browser setting"),
                  field("browser", :string,
                    enum: Enum.sort(Map.values(@added)),
                    description: "The person's browser"
                  ),
                  field("apart", :string,
                    enum: Enum.sort(Map.values(@added)),
                    description: "The second browser, which a workspace thread opened apart uses"
                  ),
                  field("running", :boolean, description: "Whether either runs")
                ],
                "The setting and both browsers"
              )
            ]
          ] ++ setting
        ),
        Operation.new(
          "browser",
          "turn_on",
          "Let Aqua use the browser",
          [],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [setting_answer]
        ),
        Operation.new(
          "browser",
          "turn_off",
          "Turn the browser setting off",
          [],
          [kind: :write, reduces_authority: true, answers: [setting_answer]] ++ setting
        )
      ],
      description:
        "Aqua's browser, a real Chrome that is the person's alone, with a window for each thread. open, read, click, type, key, page, screenshot and close act in this thread's window while the person's browser setting is on; page shows a page there, of one html file, of several files, or a tincture version of yours as it is served; thread.post shows a screenshot by the message_id it answered; watch shows the person the whole browser, a workspace thread's window in front, on their own page, where they use it as they would any browser; when a page needs its person (a sign-in, a code, a payment), or they want to watch, do it in a workspace thread, opened first from the daily thread, since the browser shows there alone: say so there, ask them to press Show Aqua's browser on its canvas, or to open it from the dock, and go on once they have; a box a page shows refuses every action until key answers it, Enter to accept and Escape to dismiss; status reads the setting, turn_on is the person's own switch under Tool Permissions on Aqua's page, in Settings, turn_off stops Aqua using it.",
      title: "Browser"
    )
  end

  # What each action answers (`Prima.Operation`'s `answers`), as the
  # handlers below build it.
  defp answer(name, fields, description),
    do: Arg.new(name, {:record, fields}, description: description)

  defp field(name, type, opts \\ []), do: Arg.new(name, type, [required: true] ++ opts)

  @doc """
  What Aqua and the person read for an action of the browser while the
  person's browser setting is off, whoever refuses it: this provider, or
  the turn's policy, which the setting decides for an action the agent's
  author named (`Aqua.Loop.Policy`).
  """
  @spec turned_off() :: String.t()
  def turned_off, do: "The browser is turned off."

  @doc "What Aqua and the person read when every window of the browser is in use."
  @spec too_many_windows() :: String.t()
  def too_many_windows,
    do:
      "Aqua's browser has its #{Opus.Browser.max_windows()} windows open, one for each thread that used it. " <>
        "Close this thread's window when done with it; the person can close Aqua's browser from what is running."

  @impl true
  def handle("browser", %Context{} = ctx, %{"action" => action} = args),
    do: action(action, ctx, args)

  # ---------------------------------------------------------------------------

  defp action("status", ctx, args) do
    with {:ok, _who} <- person_or_turn(ctx, args),
         {:ok, on} <- Aqua.BrowserSetting.allowed?(ctx) |> unavailable(),
         {:ok, browser} <- added(ctx, :person),
         {:ok, apart} <- added(ctx, :apart) do
      {:ok,
       %{
         on: on,
         browser: browser,
         apart: apart,
         running: Opus.Browser.running?(ctx.instance, ctx.athanor_id, ctx.user_id)
       }}
    end
  end

  defp action(action, ctx, args) when action in ["turn_on", "turn_off"] do
    on = action == "turn_on"

    with {:ok, _who} <- person_or_turn(ctx, args),
         {:ok, on} <- Aqua.BrowserSetting.put(ctx, on) |> unavailable() do
      {:ok, %{on: on}}
    end
  end

  defp action("watch", ctx, %{"thread" => thread, "width" => width, "height" => height})
       when is_binary(thread) and is_integer(width) and is_integer(height) do
    with :ok <- Opus.Browser.person(ctx) |> watcher(),
         {:ok, true} <- Aqua.BrowserSetting.allowed?(ctx) |> unavailable() |> on(),
         {:ok, _work} <- workspace(ctx, thread),
         {:ok, _watch} <-
           Opus.Browser.watch(
             ctx,
             thread,
             %{width: width, height: height},
             fn -> Aqua.BrowserSetting.start(ctx) end,
             &tincture(ctx, &1)
           )
           |> watcher() do
      {:ok, %{watching: thread}}
    end
  end

  defp action("page", ctx, args) do
    caller = Opus.Browser.caller(ctx, args)

    with {:ok, true} <- Aqua.BrowserSetting.allowed?(ctx) |> unavailable() |> on(),
         {:ok, _turn} <- Opus.Browser.turn(caller) |> refused(),
         {:ok, put} <- put(ctx, args),
         {:ok, answer} <-
           Opus.Browser.put(
             caller,
             put,
             fn -> Aqua.BrowserSetting.start(ctx) end,
             &tincture(ctx, &1)
           )
           |> refused() do
      {:ok, noted(%{url: answer["url"], title: answer["title"]}, answer)}
    end
  end

  defp action("open", ctx, args) do
    case {args["url"], args["front"] == true} do
      {nil, true} ->
        act("open", "front", ctx, args)

      {url, false} when url != nil ->
        act("open", "open", ctx, args)

      _none_or_both ->
        {:error, {:invalid_argument, "browser.open takes exactly one of url and front: true"}}
    end
  end

  defp action(action, ctx, args) when is_map_key(@driver_args, action),
    do: act(action, action, ctx, args)

  defp action(action, _ctx, _args),
    do: {:error, {:invalid_argument, "browser.#{action}: the arguments are incomplete"}}

  # Run `op` of the driver's for Aqua's `action`.
  defp act(action, op, ctx, args) do
    caller = Opus.Browser.caller(ctx, args)

    with {:ok, true} <- Aqua.BrowserSetting.allowed?(ctx) |> unavailable() |> on(),
         {:ok, _turn} <- Opus.Browser.turn(caller) |> refused(),
         {:ok, answer} <-
           Opus.Browser.act(
             caller,
             op,
             Map.take(args, @driver_args[op]),
             fn -> Aqua.BrowserSetting.start(ctx) end,
             &tincture(ctx, &1)
           )
           |> refused() do
      answered(action, ctx, caller, args, answer)
    end
  end

  # Whether the row of Aqua's browser `chrome` is added, in the words
  # `status` answers: a turn reads them as words, and the Aqua page by
  # these values. A program list that could not be read is said as that,
  # never as one of these.
  defp added(ctx, chrome) do
    case Opus.Browser.row(ctx.instance, ctx.athanor_id, chrome) do
      {:ok, _row} ->
        {:ok, @added.added}

      {:error, reason} when is_map_key(@added, reason) and reason != :added ->
        {:ok, Map.fetch!(@added, reason)}

      {:error, _unread} ->
        {:error, {:unavailable, "The program list"}}
    end
  end

  defp answered("read", _ctx, _caller, args, answer) do
    text = Map.get(answer, "text", "")
    total = String.length(text)
    from = min(Map.get(args, "from") || 0, total)
    shown = String.slice(text, from, @read_chars)

    {:ok,
     noted(
       %{
         url: answer["url"],
         title: answer["title"],
         text: shown,
         from: from,
         next: from + String.length(shown),
         total: total
       },
       answer
     )}
  end

  # The image is kept only while the turn still runs, as a draft of that
  # attempt (`Aqua.Attachments.draft/4`): one superseded since the driver
  # answered writes nothing. The draft keeps the turn's read threads so
  # far, which the post that publishes it carries.
  defp answered(
         "screenshot",
         ctx,
         {:turn, _ctx, _lineage} = caller,
         args,
         %{"png" => png} = answer
       )
       when is_binary(png) do
    with {:bytes, {:ok, bytes}} <- {:bytes, Base.decode64(png)},
         {:ok, _turn} <- Opus.Browser.turn(caller) |> refused(),
         {:ok, turn} <- held(ctx, args) do
      file = %{"filename" => "screenshot.png", "media_type" => "image/png", "bytes" => bytes}
      threads = Arca.ThreadStorage.threads_of(turn.read_threads)

      case Aqua.Attachments.draft(ctx, turn, file, threads) do
        {:ok, message_id, ref} ->
          {:ok,
           noted(
             %{
               message_id: message_id,
               attachment: ref,
               width: answer["width"],
               height: answer["height"]
             },
             answer
           )}

        {:error, reason} ->
          {:error,
           conflict("The screenshot could not be kept: #{Sanctum.Refusals.render(reason)}")}
      end
    else
      {:bytes, :error} -> {:error, refusal(:unavailable)}
      {:error, _refused} = refused -> refused
    end
  end

  defp answered(action, _ctx, _caller, _args, answer) when action in ["open", "click"],
    do: {:ok, noted(%{url: answer["url"], title: answer["title"]}, answer)}

  defp answered("close", _ctx, _caller, _args, answer),
    do: {:ok, %{closed: answer["closed"] == true}}

  defp answered(_action, _ctx, _caller, _args, answer), do: {:ok, noted(%{done: true}, answer)}

  # What the driver says of its window (`note`).
  defp noted(answered, %{"note" => note}), do: Map.put(answered, :note, note)
  defp noted(answered, _answer), do: answered

  # ---------------------------------------------------------------------------
  # A page's put

  # The put of exactly one of html, files and tincture; a page's name and
  # entry go with its files alone.
  defp put(ctx, args) do
    case {Enum.filter(~w(html files tincture), &(args[&1] != nil)), args["name"], args["entry"]} do
      {["files"], name, entry} ->
        plain(ctx, name, entry || @default_entry, args["files"])

      {["html"], nil, nil} ->
        plain(ctx, @page_name, @default_entry, [
          %{"path" => @default_entry, "content" => args["html"]}
        ])

      {["tincture"], nil, nil} ->
        tincture(ctx, args["tincture"])

      {[_given], _name, _entry} ->
        {:error, {:invalid_argument, "browser.page takes a name and an entry with files alone"}}

      _none_or_more ->
        {:error,
         {:invalid_argument, "browser.page takes exactly one of html, files and tincture"}}
    end
  end

  # A page Aqua wrote: its files held to the path rules and the served
  # types, its entry an html file among them, first given a doctype.
  defp plain(ctx, name, entry, files) do
    with :ok <- page_name(name),
         {:ok, files} <- plain_files(files),
         {:ok, %{type: "text/html"}} <- entry_file(files, entry),
         {:ok, root} <- root(ctx, name) do
      {:ok, handed(root, entry, files, &Compendium.plain_entry/1)}
    else
      {:ok, %{path: path}} ->
        {:error, {:invalid_argument, "The entry #{path} is not an html file."}}

      {:error, _refused} = refused ->
        refused
    end
  end

  # A tincture version as the endpoint reads it; its entry is handed as
  # it was written, and its put carries the reference it was put by.
  defp tincture(ctx, reference) when is_binary(reference) do
    with {:ok, %{name: name, entry: entry, files: files}} <-
           Compendium.tincture_files(ctx, reference, Opus.Browser.put_bound()) |> over_bound(),
         {:ok, root} <- root(ctx, name) do
      {:ok, Map.put(handed(root, entry, files, & &1), :tincture, reference)}
    end
  end

  defp tincture(_ctx, _reference),
    do: {:error, {:invalid_argument, "tincture names a tincture version"}}

  defp over_bound({:error, :over_bound}), do: {:error, refusal(:put_too_large)}
  defp over_bound(read), do: read

  # The entry given the `<base>` of its own directory and the SDK, as the
  # endpoint serves a tincture's entry.
  defp handed(root, entry, files, prepare) do
    base = root <> "/" <> entry_dir(entry)
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    files =
      Enum.map(files, fn
        %{path: ^entry, bytes: bytes} = file ->
          %{file | bytes: Compendium.tincture_head_tags(prepare.(bytes), base, nonce)}

        file ->
          file
      end)

    %{root: root, entry: entry, files: files}
  end

  defp entry_dir(entry) do
    case Path.dirname(entry) do
      "." -> ""
      dir -> dir <> "/"
    end
  end

  # The page's address, the one a tincture of the name has: the same names the
  # SDK reads from it there.
  defp root(ctx, name) do
    case Sanctum.Tenancy.Athanors.get(ctx.instance, ctx.athanor_id) do
      {:ok, athanor} ->
        {:ok, Prima.TinctureUrl.path(Sanctum.Tenancy.Athanors.route_slug(athanor), "local", name)}

      {:error, _unanswered} ->
        {:error, {:unavailable, "The page's address"}}
    end
  end

  defp page_name(name) when is_binary(name) do
    case Prima.EntryRef.validate_ref_parts("local", name) do
      :ok -> :ok
      {:error, sentence} -> {:error, {:invalid_argument, "name: #{sentence}"}}
    end
  end

  defp page_name(_name),
    do: {:error, {:invalid_argument, "browser.page with files takes the page's name"}}

  defp plain_files(files) when is_list(files) and files != [] do
    types = Compendium.tincture_served_types()

    files
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn file, {:ok, taken, paths} ->
      case plain_file(file, types) do
        {:ok, %{path: path} = file} ->
          if MapSet.member?(paths, path),
            do: {:halt, {:error, {:invalid_argument, "#{path} is given twice."}}},
            else: {:cont, {:ok, [file | taken], MapSet.put(paths, path)}}

        {:error, _refused} = refused ->
          {:halt, refused}
      end
    end)
    |> case do
      {:ok, taken, _paths} -> {:ok, Enum.reverse(taken)}
      {:error, _refused} = refused -> refused
    end
  end

  defp plain_files(_files),
    do: {:error, {:invalid_argument, "files is a list of {path, content, encoding}"}}

  defp plain_file(%{"path" => path, "content" => content} = file, types)
       when is_binary(path) and is_binary(content) do
    with :ok <- safe_path(path),
         {:ok, type} <- served(types, path),
         {:ok, bytes} <- content(path, content, Map.get(file, "encoding")) do
      {:ok, %{path: path, type: type, bytes: bytes}}
    end
  end

  defp plain_file(_file, _types),
    do: {:error, {:invalid_argument, "Each of files is {path, content, encoding}."}}

  defp safe_path(path) do
    case Prima.PathSafety.validate_relative_path(path) do
      :ok -> :ok
      {:error, {_refusal, sentence}} -> {:error, {:invalid_argument, "#{path}: #{sentence}"}}
    end
  end

  defp served(types, path) do
    case Map.fetch(types, path |> Path.extname() |> String.downcase()) do
      {:ok, type} ->
        {:ok, type}

      :error ->
        {:error,
         {:invalid_argument,
          "#{path} is not a type a page serves; a served file is one of " <>
            (types |> Map.keys() |> Enum.sort() |> Enum.join(" "))}}
    end
  end

  defp content(_path, content, encoding) when encoding in [nil, "text"], do: {:ok, content}

  defp content(path, content, "base64") do
    case Base.decode64(content) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, {:invalid_argument, "The content of #{path} is not base64."}}
    end
  end

  defp content(path, _content, _encoding),
    do: {:error, {:invalid_argument, "The encoding of #{path} is text or base64."}}

  defp entry_file(files, entry) do
    case Enum.find(files, &(&1.path == entry)) do
      nil -> {:error, {:invalid_argument, "The entry is not among the files."}}
      file -> {:ok, file}
    end
  end

  # A person at a screen, or a running turn of theirs that made the call
  # itself: a reagent a turn started, a key and a frame reach nothing.
  defp person_or_turn(%Context{plane: :guest} = ctx, args),
    do: Opus.Browser.turn(Opus.Browser.caller(ctx, args)) |> refused()

  defp person_or_turn(ctx, _args) do
    case Opus.Browser.person(ctx) do
      :ok -> {:ok, :person}
      {:error, reason} -> refused({:error, reason})
    end
  end

  defp workspace(ctx, thread) do
    case Aqua.workspace(ctx, thread) do
      {:ok, work} -> {:ok, work}
      {:error, :not_found} -> {:error, {:not_found, "thread", thread}}
      {:error, reason} -> refused({:error, reason})
    end
  end

  # A watch's refusals, in words the person reads at their screen.
  defp watcher(:ok), do: :ok
  defp watcher({:ok, _} = ok), do: ok

  defp watcher({:error, :not_owned}),
    do: {:error, conflict("Aqua's browser shows only on a page of yours in CYFR.")}

  defp watcher({:error, reason}), do: refused({:error, reason})

  # The turn as its fence holds it now, with the attempt the call came from.
  defp held(ctx, args) do
    case Aqua.Tape.held_turn(ctx, args) do
      {:ok, turn} -> {:ok, turn}
      {:error, :database_error} -> {:error, refusal(:unavailable)}
      {:error, _lost} -> {:error, refusal(:not_owned)}
    end
  end

  defp on({:ok, true}), do: {:ok, true}
  defp on({:ok, false}), do: {:error, conflict(turned_off())}
  defp on(other), do: other

  defp unavailable({:error, :unavailable}), do: {:error, {:unavailable, "The browser setting"}}
  defp unavailable(answer), do: answer

  # The browser's refusals, in words Aqua and the person read.
  defp refused({:ok, _} = ok), do: ok
  defp refused({:error, reason}), do: {:error, refusal(reason)}

  defp refusal(:not_owned), do: conflict("This turn no longer owns the work.")
  defp refusal(:turned_off), do: conflict(turned_off())

  defp refusal(:not_added),
    do:
      conflict(
        "The browser was not found. The person adds Aqua's browser from Browser, under Tool Permissions on Aqua's page, in Settings, once."
      )

  defp refusal(:not_browser), do: conflict("This program is not Aqua's browser.")

  defp refusal({:apart, :not_added}),
    do:
      conflict(
        "This thread's work is kept apart, in Aqua's second browser, which was not found. " <>
          "The person adds it from Browser, under Tool Permissions on Aqua's page, in Settings, once."
      )

  defp refusal({:apart, :not_browser}),
    do: conflict("The program named aqua-browser-apart is not Aqua's second browser.")

  defp refusal({:apart, :disabled}),
    do:
      conflict(
        "Aqua's second browser is disabled on the Programs page; the person enables it there."
      )

  defp refusal(:disabled),
    do: conflict("Aqua's browser is disabled on the Programs page; the person enables it there.")

  defp refusal(:unavailable), do: conflict("The browser's response is unavailable.")

  defp refusal(:too_many_windows), do: conflict(too_many_windows())

  # Memory ended the browser: said by its cause, and not asked again into
  # the same end.
  defp refusal({:ended, {:ended_by, cause}}),
    do: conflict(Prima.Refusal.message({:memory, "Aqua's browser", cause}))

  defp refusal({:ended, _reason}),
    do: conflict("The browser stopped before it answered. Ask again to start it.")

  defp refusal(:too_large), do: {:invalid_argument, "That page is too large to show."}

  defp refusal(:put_too_large) do
    %{files: files, bytes: bytes} = Opus.Browser.put_bound()

    {:invalid_argument,
     "That page is too large to show: the browser takes at most #{files} files and " <>
       "#{div(bytes, 1_048_576)} MiB in one page."}
  end

  defp refusal(:response_too_large),
    do:
      {:invalid_argument,
       "The browser's answer is larger than the #{div(Opus.Browser.max_response(), 1_048_576)} MiB CYFR takes; read a smaller page."}

  defp refusal({:driver, code, sentence})
       when code in ~w(bad_url bad_ref bad_key no_window too_large bad_request),
       do: {:invalid_argument, sentence}

  defp refusal({:driver, _code, sentence}), do: conflict(sentence)

  # A box the page shows: the refusal's words are CYFR's alone, and what
  # the box says is the page's, which its reason carries to Aqua
  # (`Prima.Refusal`).
  defp refusal({:page_box, sentence, box}),
    do: %{Prima.Refusal.classify({:conflict, sentence}) | reason: {:page_box, box}}

  defp refusal(reason) do
    if Sanctum.Refusals.known?(reason),
      do: reason,
      else: conflict("The browser could not start: #{Sanctum.Refusals.render(reason)}")
  end

  defp conflict(sentence), do: {:conflict, sentence}
end
