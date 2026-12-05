# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Desktop do
  @moduledoc """
  What a canvas (a tincture with the `tincture.canvas` block) asks of
  the Compendium while the shell runs it: the call a declared
  control makes when the person presses it, what a frame's request asks
  the person for, and the person's preferences document for one of their
  canvases.

  ## Controls

  `control/4` reads a press of control `id`, with the value it picked, as
  the operation it runs and the arguments it runs with, run directly or
  once the person approves it, or refuses it. The control must be one
  the served version's declaration carries, held to the rule publish
  holds every control to (`Compendium.Tincture.Rules.check_desktop/2`,
  read again here against today's operation table, so a declaration
  that somehow carries another is refused at the press too), which also
  says how it runs (`Compendium.Tincture.Rules.control_runs/1`), and,
  when it has a pick, pressed with a
  value the picked stream publishes now: the stream's current state is
  read at the press, under the caller's context and only once the gate
  admits the caller to open that stream (`Sanctum.Catalog.authorize_stream/2`),
  as the frame's binding sees it: a stream bound to the frame's thread
  (`bind: :thread`) is read for the context's `frame_thread`, and refused
  for a call whose frame is bound to none. The value must be one of the
  strings at the pick's field in it. A
  value is never substituted, and a control without a pick takes none.
  Which resource the operation reaches, and whether the caller owns it,
  is the gate's to decide when the caller runs the call; nothing is run
  here.

  ## A canvas's acts on cards

  `card/3` reads a canvas's send of acts on cards (`Prima.TinctureWire`'s
  `card`) before the shell runs it as `card.act`, with no input of the
  person's asked. The frame must be bound to a thread (the context's
  `frame_thread`). Then, each check over every entry in the list's order
  before the next check: the act is one the served version's declaration
  lists (`acts`: a `set` of `title` or `text` wants `change.words`, one of
  `params` wants `change.params`); the card is one the stream of its
  thread's cards (`Prima.Manifest.Tincture.cards_stream/0`) publishes
  now, read as a pick is read, as the frame's binding sees it, and an
  answer's `press` one value that stream publishes for that card; and a
  change's `set` is the person's fields within their bounds
  (`Prima.Card.check_set/2`). The first entry refused refuses the whole
  send, naming its index. The same holds for every canvas, whoever
  published it; each card's state and question are the operation's to
  check when it runs.

  ## Requests

  `request/3` reads a frame's request (`Prima.TinctureWire`'s `request`):
  a grant of an entry the athanor has installed, or one of the
  person's own acts the request rule admits
  (`Compendium.Tincture.Rules.request_operation/1`) with arguments its
  declaration takes. An act the person approves, a request's or an
  asking control's, comes with the preview the system layer shows them
  (`Sanctum.Consent.request_preview/4`), built from exactly the call that
  runs. Nothing is run here either: the shell runs the call as the person
  once they approve it, through the gate, which holds it to the
  operation's own rules.

  ## Preferences

  The document is `Prima.CanvasPrefs`', kept by `Arca.CanvasPrefs`: one
  per person and canvas in the athanor, under the canvas's key
  (`Prima.EntryRef.canvas_key/2`), its publisher and name, so one document
  serves every thread that canvas draws and every version of it. A frame
  reads the document of the canvas it runs, the shipped canvas's when it
  stands in as the fallback. `prefs/3` reads the caller's own for a canvas, reduced to what the version's schema declares now;
  `put_prefs/5` writes the caller's own over the revision the caller
  read, validated against the schema, and answers a stale revision with
  the current document. Only the caller's own document is ever read or
  written: the person is the context's, never an argument.
  """

  alias Prima.Manifest.Tincture
  alias Sanctum.Context

  @typedoc "A control's call: the operation as a tool path (`tool/action`) and its arguments."
  @type call :: {String.t(), map()}

  @typedoc """
  A call the person approves first: the operation's name, its tool path,
  its arguments and the preview the person approves it on.
  """
  @type ask :: %{
          operation: String.t(),
          tool: String.t(),
          args: map(),
          preview: Prima.Confirmation.Preview.t()
        }

  @typedoc "A preferences document and the revision it is stored at."
  @type stored_prefs :: %{document: map(), revision: non_neg_integer()}

  # ---- controls --------------------------------------------------------------

  @doc """
  The call control `id` of `desktop` makes when pressed with `value`
  (nil for none): `{:direct, call}`, run on the press, or `{:asks, ask}`,
  run once the person approves it on `ask`'s preview; or the refusal:
  `{:invalid_argument, sentence}` for a control the desktop does not
  declare or that the control rule refuses, a value a control without a
  pick was handed, a picked control pressed with none, a value the
  stream does not publish now, or an asking call its preview cannot
  show in full; a refusal of the stream's open as the gate answers it;
  and `{:unavailable, what}` when its current state cannot be read.
  """
  @spec control(Context.t(), Tincture.Desktop.t() | nil, String.t(), String.t() | nil) ::
          {:ok, {:direct, call()} | {:asks, ask()}} | {:error, term()}
  def control(%Context{} = ctx, %Tincture.Desktop{} = desktop, id, value) do
    with {:ok, control} <- declared(desktop, id),
         :ok <- held(desktop, control),
         {:ok, args} <- arguments(ctx, control, value) do
      case Compendium.tincture_control_runs(control.operation) do
        {:ok, :direct} -> {:ok, {:direct, {tool_path(control.operation), args}}}
        {:ok, :asks} -> asking(ctx, control.operation, args)
        {:error, {:invalid_tincture, sentence}} -> {:error, {:invalid_argument, sentence}}
      end
    end
  end

  def control(%Context{}, _not_a_desktop, _id, _value),
    do: {:error, {:invalid_argument, "This page declares no controls."}}

  defp declared(desktop, id) do
    case Enum.find(desktop.controls, &(&1.id == id)) do
      %Tincture.Control{} = control -> {:ok, control}
      nil -> {:error, {:invalid_argument, "This canvas declares no control #{id}."}}
    end
  end

  # The rule publish holds the control to, read against today's table.
  defp held(desktop, control) do
    declaration = %Tincture{desktop: %{desktop | controls: [control]}}

    case Compendium.tincture_check_desktop(declaration, Sanctum.Catalog.streams()) do
      :ok -> :ok
      {:error, {:invalid_tincture, sentence}} -> {:error, {:invalid_argument, sentence}}
    end
  end

  defp arguments(_ctx, %Tincture.Control{pick: nil, args: args}, nil), do: {:ok, args}

  defp arguments(_ctx, %Tincture.Control{pick: nil, id: id}, _value),
    do: {:error, {:invalid_argument, "Control #{id} takes no value."}}

  defp arguments(_ctx, %Tincture.Control{id: id}, nil),
    do: {:error, {:invalid_argument, "Control #{id} is pressed with a value it picks."}}

  defp arguments(ctx, %Tincture.Control{pick: pick, args: args, id: id}, value) do
    with {:ok, published} <- published(ctx, pick) do
      if value in published,
        do: {:ok, Map.put(args, pick.arg, value)},
        else:
          {:error,
           {:invalid_argument,
            "Control #{id} was pressed with a value #{pick.stream} does not publish now."}}
    end
  end

  # The strings the pick's field holds across the stream's current state.
  defp published(ctx, %Tincture.Pick{stream: name, subject: subject, field: field}) do
    with {:ok, items} <- state(ctx, name, subject) do
      case Tincture.pointer_segments(field) do
        {:ok, segments} ->
          {:ok, items |> Enum.flat_map(&strings_at(&1, segments)) |> Enum.uniq()}

        :error ->
          {:error, {:unavailable, "The stream's current state"}}
      end
    end
  end

  # A stream's current state, read as its refresh reads it for a
  # subscriber, under the caller's context and only once the gate admits
  # the caller to open it, for the subject the frame's binding admits:
  # each item projected to the stream's fields and, for a filtering
  # stream, only those its subject selects.
  defp state(ctx, name, subject) do
    with :ok <- authorized(name, ctx),
         {:ok, stream} <- refreshing(name),
         {:ok, subject} <- Sanctum.Streams.admitted_subject(stream, ctx, subject),
         {:ok, items} <- current(stream, ctx, subject) do
      {:ok,
       items
       |> Enum.map(&project(stream, &1))
       |> Enum.filter(&selected?(stream, subject, &1))}
    else
      :error -> {:error, {:unavailable, "The stream's current state"}}
      {:error, _} = refused -> refused
    end
  end

  defp authorized(name, ctx) do
    case Sanctum.Catalog.authorize_stream(name, ctx) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp refreshing(name) do
    case Sanctum.Catalog.lookup_stream(name) do
      {:ok, {_provider, %Prima.Provider.Stream{refresh: {_m, _f}} = stream}} -> {:ok, stream}
      _none -> :error
    end
  end

  defp current(%Prima.Provider.Stream{refresh: {module, function}}, ctx, subject) do
    case apply(module, function, [ctx, subject]) do
      {:ok, items} when is_list(items) -> {:ok, items}
      _unread -> :error
    end
  end

  defp project(%Prima.Provider.Stream{projection: fields}, item) when is_map(item) do
    for field <- fields, {:ok, value} <- [fetch(item, field)], into: %{}, do: {field, value}
  end

  defp project(_stream, _item), do: %{}

  # A struct payload is keyed by atoms the module already named, a plain
  # one by strings.
  defp fetch(item, field) do
    case Map.fetch(item, field) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(item, String.to_existing_atom(field))
    end
  rescue
    ArgumentError -> :error
  end

  defp selected?(%Prima.Provider.Stream{filter: nil}, _subject, _item), do: true

  defp selected?(%Prima.Provider.Stream{filter: filter}, subject, item),
    do: item[filter] == subject

  defp strings_at(value, []) when is_binary(value), do: [value]
  defp strings_at(values, []) when is_list(values), do: Enum.filter(values, &is_binary/1)
  defp strings_at(%{} = value, [segment | rest]), do: strings_at(Map.get(value, segment), rest)
  defp strings_at(_value, _segments), do: []

  # ---- acts on cards ----------------------------------------------------------

  @doc """
  `acts`, a canvas's send, held to what the frame of `ctx` may send:
  `{:ok, acts}` to run as `card.act` under `ctx`, or the refusal, nothing
  run. `{:invalid_argument, sentence}` for a frame bound to no thread;
  then the refusal of a credential no longer standing on the release
  digest and grant revision of `standing`, which it was minted under
  (`Compendium.tincture_frame_version/4`); a refusal of the cards' stream
  as its open or its read answers it;
  `{:entry, index, {:invalid_argument, sentence}}` for the first entry
  whose act `desktop` does not declare, then whose card or press the
  stream does not publish now, then whose `set` the card grammar refuses.
  """
  @spec card(Context.t(), Tincture.Desktop.t() | nil, [map()], %{
          required(:version_digest) => String.t(),
          required(:grant_revision) => non_neg_integer(),
          optional(atom()) => term()
        }) ::
          {:ok, [map()]} | {:error, term()}
  def card(%Context{frame_thread: thread} = ctx, desktop, acts, standing)
      when is_binary(thread) and is_list(acts) do
    %{version_digest: digest, grant_revision: revision} = standing
    declared = if desktop, do: desktop.acts, else: []

    with {:ok, _manifest} <-
           Compendium.tincture_frame_version(ctx, ctx.frame_ref, digest, revision),
         :ok <- each_entry(acts, &act_declared(declared, &1)),
         {:ok, items} <- state(ctx, Tincture.cards_stream(), nil),
         # Read in process, an item's kind is the atom its provider builds.
         cards = for(%{"kind" => :card, "id" => id} = item <- items, into: %{}, do: {id, item}),
         :ok <- each_entry(acts, &card_published(cards, &1)),
         :ok <- each_entry(acts, &act_fields/1) do
      {:ok, acts}
    end
  end

  def card(%Context{}, _desktop, _acts, _standing),
    do: {:error, {:invalid_argument, "This canvas draws no thread, so it acts on no card."}}

  defp each_entry(acts, check) do
    acts
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {entry, index}, :ok ->
      case check.(entry) do
        :ok -> {:cont, :ok}
        {:error, sentence} -> {:halt, {:error, {:entry, index, {:invalid_argument, sentence}}}}
      end
    end)
  end

  defp act_declared(declared, entry) do
    case Enum.reject(acts_wanted(entry), &(&1 in declared)) do
      [] -> :ok
      [act | _] -> {:error, "This canvas does not declare the act #{act}."}
    end
  end

  defp acts_wanted(%{"act" => "change", "set" => set}) do
    words = if Map.has_key?(set, "title") or Map.has_key?(set, "text"), do: ["change.words"]
    params = if Map.has_key?(set, "params"), do: ["change.params"]
    List.wrap(words) ++ List.wrap(params)
  end

  defp acts_wanted(%{"act" => act}), do: [act]

  defp card_published(cards, %{"card" => id} = entry) do
    case {Map.fetch(cards, id), entry} do
      {:error, _entry} ->
        {:error, "The canvas's thread publishes no card #{id} now."}

      {{:ok, card}, %{"act" => "answer", "press" => press}} ->
        if press in List.wrap(card["press"]),
          do: :ok,
          else: {:error, "Card #{id} publishes no such choice now."}

      {{:ok, _card}, _entry} ->
        :ok
    end
  end

  defp act_fields(%{"act" => "change", "set" => set}) do
    case Prima.Card.check_set(set, :person) do
      {:ok, _set} ->
        :ok

      {:error, {field, reason}} ->
        {:error,
         "The change's #{field || "set"} is refused: " <>
           "#{reason |> Atom.to_string() |> String.replace("_", " ")}."}
    end
  end

  defp act_fields(_entry), do: :ok

  # ---- requests --------------------------------------------------------------

  @doc """
  What a frame's request of `operation` with `args` asks the person for:
  `{:grant, ref}`, a grant of the installed entry `args`' `ref`
  names, versionless as a grant names it; or `{:asks, ask}`, one of the
  person's own acts, run once they approve it on `ask`'s preview. Refused
  `{:invalid_argument, sentence}` for an operation the request rule does
  not admit, arguments its declaration does not take (an `action` among
  them: the operation names its action) or a call the preview cannot
  show in full, and `{:not_found, …}` for a grant of an entry the
  athanor has not installed.
  """
  @spec request(Context.t(), String.t(), map()) ::
          {:ok, {:grant, String.t()} | {:asks, ask()}} | {:error, term()}
  def request(%Context{} = ctx, "grant", %{"ref" => ref}) when is_binary(ref) do
    with {:ok, %{"entry_ref" => canonical}} <- Compendium.inspect_entry(ctx, ref),
         {:ok, parsed} <- Prima.EntryRef.parse(canonical) do
      {:ok, {:grant, Prima.EntryRef.to_string(%{parsed | version: nil})}}
    else
      _not_installed -> {:error, {:not_found, "Entry", ref}}
    end
  end

  def request(%Context{} = ctx, operation, args)
      when is_binary(operation) and is_map(args) and not is_struct(args) do
    case Compendium.tincture_request_operation(operation) do
      :ok -> asking(ctx, operation, args)
      {:error, {:invalid_tincture, sentence}} -> {:error, {:invalid_argument, sentence}}
    end
  end

  # An act the person approves: its arguments held to its declaration
  # before the person is asked, so an approval never meets a refusal
  # the request could have had, and the preview of exactly that call.
  defp asking(ctx, operation, args) do
    with :ok <- takes(operation, args),
         {:ok, preview} <-
           Sanctum.Consent.request_preview(ctx, operation, args, resource(operation, args)) do
      {:ok,
       {:asks, %{operation: operation, tool: tool_path(operation), args: args, preview: preview}}}
    end
  end

  defp takes(_operation, %{"action" => _}),
    do: {:error, {:invalid_argument, "A request's arguments name no action: its operation does."}}

  defp takes(operation, args) do
    [tool, action] = String.split(operation, ".", parts: 2)

    case Sanctum.Catalog.validate_arguments(tool, Map.put(args, "action", action)) do
      {:ok, _cast} ->
        :ok

      {:error, {:invalid_argument, sentence}} ->
        {:error, {:invalid_argument, sentence}}

      {:error, _other} ->
        {:error, {:invalid_argument, "#{operation} does not take these arguments."}}
    end
  end

  # The resource the operation declares it touches, when the arguments
  # name it as text.
  defp resource(operation, args) do
    with {:ok, %{resource: {name, _kind}}} <- Sanctum.Catalog.action_declaration(operation),
         value when is_binary(value) <- Map.get(args, name) do
      value
    else
      _none -> nil
    end
  end

  defp tool_path(operation), do: String.replace(operation, ".", "/", global: false)

  # ---- preferences -----------------------------------------------------------

  @doc """
  The caller's preferences for the canvas whose key is `canvas_key`
  (`Prima.EntryRef.canvas_key/2`), reduced to what
  `desktop`'s schema declares (`Prima.CanvasPrefs.project/2`), with the
  revision they are stored at: the empty document at revision 0 where
  none was written. A store that cannot answer is refused as it answers.
  """
  @spec prefs(Context.t(), String.t(), Tincture.Desktop.t()) ::
          {:ok, stored_prefs()} | {:error, term()}
  def prefs(%Context{user_id: user_id} = ctx, canvas_key, %Tincture.Desktop{prefs: schema}) do
    case Arca.CanvasPrefs.get(Context.actor(ctx), user_id, canvas_key) do
      {:ok, %{document: document, revision: revision}} ->
        {:ok, %{document: Prima.CanvasPrefs.project(document, schema), revision: revision}}

      {:error, :not_found} ->
        {:ok, %{document: Prima.CanvasPrefs.empty(), revision: 0}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Write `incoming` into the caller's preferences for the canvas whose key
  is `canvas_key` over `revision`, the revision the caller holds:
  `{:ok, stored}` once written; `{:error, {:stale, stored}}` with the
  current document when another write came first, nothing merged;
  `{:error, {:invalid_argument, sentence}}` for a document the schema
  refuses or one past the cap, nothing written; or the store's refusal.
  """
  @spec put_prefs(Context.t(), String.t(), Tincture.Desktop.t(), map(), non_neg_integer()) ::
          {:ok, stored_prefs()} | {:error, term()}
  def put_prefs(
        %Context{user_id: user_id} = ctx,
        canvas_key,
        %Tincture.Desktop{prefs: schema},
        incoming,
        revision
      )
      when is_map(incoming) and is_integer(revision) and revision >= 0 do
    actor = Context.actor(ctx)

    case Arca.CanvasPrefs.write(actor, user_id, canvas_key, incoming, schema, revision) do
      {:ok, %{document: document, revision: written}} ->
        {:ok, %{document: document, revision: written}}

      {:error, {:stale, %{document: document, revision: current}}} ->
        {:error, {:stale, %{document: document, revision: current}}}

      {:error, {:invalid, sentence}} ->
        {:error, {:invalid_argument, sentence}}

      {:error, :too_large} ->
        {:error,
         {:invalid_argument,
          "The preferences are over #{Prima.CanvasPrefs.max_bytes()} bytes; nothing was written."}}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
