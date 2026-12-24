# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Desktop do
  @moduledoc """
  What a frame asks of the Compendium while the shell runs it: a
  canvas's (a tincture with the `tincture.canvas` block) acts on cards,
  what an app's request asks the person for, and the person's
  preferences document for one of their canvases.

  ## A canvas's acts on cards

  `card/4` reads a canvas's send of acts on cards (`Prima.TinctureWire`'s
  `card`) before the shell runs it as `card.act`, with no input of the
  person's asked. The frame must be bound to a thread (the context's
  `frame_thread`). Then, each check over every entry in the list's order
  before the next check: the act is one the served version's declaration
  lists (`acts`: an answer wants `answer.words`, a `set` of `title` or
  `text` wants `change.words`, one of `params` wants `change.params`);
  the card is one the stream of its thread's cards
  (`Prima.Manifest.Tincture.cards_stream/0`) publishes now, its current
  state read under the caller's context only once the gate admits the
  caller to open that stream (`Sanctum.Catalog.authorize_stream/2`), as
  the frame's binding sees it: for the context's `frame_thread`; and a
  change's `set` is the person's fields within their bounds
  (`Prima.Card.check_set/2`). The first entry refused refuses the whole
  send, naming its index. The same holds for every canvas, whoever
  published it; each card's state and question are the operation's to
  check when it runs.

  `link/3` answers the card a canvas names for an `open` of a link it
  draws from that card's text, read as `card/4` reads the cards: only one
  the frame's thread publishes now, at the revision the canvas names.

  ## Requests

  `request/4` reads an app's request about a schedule (`Prima.TinctureWire`'s
  `request`): one the request rule admits
  (`Compendium.Tincture.Rules.request_operation/1`) with arguments its
  declaration takes, and described by the operation's owner
  (`Sanctum.Catalog.describe/3`) under the frame's context: the owner's
  refusal, of a schedule the app did not set among them, refuses the request
  before the person is asked, and the values it takes replace the app's. What
  a schedule made, changed or resumed would run is a reagent the version's
  manifest names, as it names it (`Compendium.Tincture.Rules.named/2`),
  whether the request or the schedule carries it; a pause and an end run
  nothing, so they are open for every schedule the app set. An act the person
  approves comes with the preview the system layer shows them
  (`Sanctum.Consent.request_preview/4`), built from exactly the call that
  runs, and with the owner's details of it beside the preview, as the owner
  answers them (`Sanctum.Catalog.describe/3`). Nothing is run here either: the
  shell runs the call as the person once they approve it, through the gate,
  which holds it to the operation's own rules.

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

  alias Compendium.Tincture.Rules
  alias Prima.Manifest.Tincture
  alias Sanctum.Context

  @typedoc """
  A call the person approves first: the operation's name, its arguments, the preview the person approves it on, the names of
  the arguments its owner bound, and the details and the one sentence its
  owner describes of it (`Sanctum.Catalog.describe/3`), which the person
  is shown beside the preview.
  """
  @type ask :: %{
          operation: String.t(),
          args: map(),
          preview: Prima.Confirmation.Preview.t(),
          bound: [String.t()],
          described: %{optional(String.t()) => Sanctum.Catalog.detail()},
          sentence: String.t() | nil
        }

  @typedoc "A frame's binding, as `Sanctum.TinctureAuth.frame_binding/2` answers it."
  @type binding :: %{
          required(:thread) => String.t() | nil,
          required(:reference) => map(),
          required(:version_digest) => String.t(),
          optional(atom()) => term()
        }

  @typedoc "A preferences document and the revision it is stored at."
  @type stored_prefs :: %{document: map(), revision: non_neg_integer()}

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

  # A refresh answers its items alone, or with the picture's revision
  # (`Prima.Provider.Stream`); only the items are read here.
  defp current(%Prima.Provider.Stream{refresh: {module, function}}, ctx, subject) do
    case apply(module, function, [ctx, subject]) do
      {:ok, items} when is_list(items) -> {:ok, items}
      {:ok, items, %{revision: _picture}} when is_list(items) -> {:ok, items}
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

  # ---- acts on cards ----------------------------------------------------------

  @doc """
  `acts`, a canvas's send, held to what the frame of `ctx` may send:
  `{:ok, acts}` to run as `card.act` under `ctx`, or the refusal, nothing
  run. `{:invalid_argument, sentence}` for a frame bound to no thread;
  then the refusal of a credential no longer standing on the release
  its `binding` (`Sanctum.TinctureAuth.frame_binding/2`) was minted for,
  the thread's page for a shared thread (`Compendium.frame_version/2`);
  a refusal of the cards' stream as its open or its read answers it;
  `{:entry, index, {:invalid_argument, sentence}}` for the first entry
  whose act `desktop` does not declare, then whose card the stream does
  not publish now, then whose `set` the card grammar refuses.
  """
  @spec card(Context.t(), Tincture.Desktop.t() | nil, [map()], binding()) ::
          {:ok, [map()]} | {:error, term()}
  def card(%Context{frame_thread: thread} = ctx, desktop, acts, binding)
      when is_binary(thread) and is_list(acts) do
    declared = if desktop, do: desktop.acts, else: []

    with {:ok, _manifest} <- Compendium.frame_version(ctx, binding),
         :ok <- each_entry(acts, &act_declared(declared, &1)),
         {:ok, cards} <- published(ctx),
         :ok <- each_entry(acts, &card_published(cards, &1)),
         :ok <- each_entry(acts, &act_fields/1) do
      {:ok, acts}
    end
  end

  def card(%Context{}, _desktop, _acts, _binding),
    do: {:error, {:invalid_argument, "This canvas draws no thread, so it acts on no card."}}

  # The cards the stream of the frame's thread publishes now, by id, read
  # as its refresh reads them for the frame: by the athanor for an own
  # thread, by the seat for a shared one.
  defp published(ctx) do
    with {:ok, items} <- state(ctx, Tincture.cards_stream(), nil) do
      {:ok, for(%{"kind" => "card", "id" => id} = item <- items, into: %{}, do: {id, item})}
    end
  end

  @doc """
  The card `card` names at `revision`, for a canvas's `open` of a link it
  draws from that card's text: `{:ok, item}`, the card as the stream of
  the frame's thread publishes it now (`card/4`'s read), so a hidden or
  dismissed card, one past the stream's windows and one of another day
  than the daily binding's are not among them. A card not published now
  and a revision changed since are each `{:error, :not_found}`, as is a
  frame bound to no thread; a refusal of the stream's open or read
  answers as it came. Whether the link stands in the card's text is the
  caller's (`Prima.Links.of/1`).
  """
  @spec link(Context.t(), String.t(), non_neg_integer()) :: {:ok, map()} | {:error, term()}
  def link(%Context{frame_thread: thread} = ctx, card, revision)
      when is_binary(thread) and is_binary(card) and is_integer(revision) do
    with {:ok, cards} <- published(ctx) do
      case Map.fetch(cards, card) do
        {:ok, %{"revision" => ^revision} = item} -> {:ok, item}
        _changed_or_none -> {:error, :not_found}
      end
    end
  end

  def link(%Context{}, _card, _revision), do: {:error, :not_found}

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

  # The wire's `answer` is declared `answer.words`: a canvas that answers
  # may send its own words as the person's answer, and its declaration says so.
  defp acts_wanted(%{"act" => "answer"}), do: ["answer.words"]
  defp acts_wanted(%{"act" => act}), do: [act]

  defp card_published(cards, %{"card" => id}) do
    if Map.has_key?(cards, id),
      do: :ok,
      else: {:error, "The canvas's thread publishes no card #{id} now."}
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
  What an app's request of `operation` with `args` asks the person for:
  `{:asks, ask}`, an act run once they approve it on `ask`'s preview.
  Refused `{:invalid_argument, sentence}` first for
  what `Prima.OperationName.call/2` refuses (an `action` among the
  arguments: the operation names its action), then for an operation the
  request rule does not admit; refused as `Compendium.frame_version/2`
  refuses the frame's `binding`, then as undeclared
  (`Prima.Refusal.undeclared/1`) for a reagent the version's
  manifest does not name; then for arguments the declaration does not take
  or a call the preview cannot show in full; refused as its owner
  refuses a call it describes; then as undeclared for a change or a resume
  of a schedule whose own reagent the manifest does not name.
  """
  @spec request(Context.t(), String.t(), map(), binding()) ::
          {:ok, {:asks, ask()}} | {:error, term()}
  def request(%Context{} = ctx, operation, args, binding)
      when is_binary(operation) and is_map(args) and not is_struct(args) do
    with {:ok, {tool, args}} <- Prima.OperationName.call(operation, args),
         :ok <- askable(operation),
         {:ok, manifest} <- Compendium.frame_version(ctx, binding),
         {:ok, args} <- as_named(manifest, args),
         {:ok, {:asks, ask}} = asks <- asking(ctx, operation, tool, args),
         :ok <- runs_named(ctx, manifest, operation, ask.args) do
      asks
    end
  end

  defp askable(operation) do
    with {:error, {:invalid_tincture, sentence}} <-
           Compendium.tincture_request_operation(operation),
         do: {:error, {:invalid_argument, sentence}}
  end

  # The reagent a request names, as the version's manifest names it.
  defp as_named(manifest, %{"reference" => reference} = args) do
    case Rules.named(manifest, reference) do
      {:ok, named} -> {:ok, %{args | "reference" => named}}
      :error -> {:error, Prima.Refusal.undeclared(:reagent)}
    end
  end

  defp as_named(_manifest, args), do: {:ok, args}

  # A change or a resume that names no reagent sets going the one the
  # schedule carries, at the version it runs.
  defp runs_named(ctx, manifest, operation, %{"schedule_id" => id} = args)
       when operation in ["schedule.update", "schedule.resume"] and
              not is_map_key(args, "reference") do
    with {:ok, %{resolved_reference: runs}} <- Arca.CronSchedule.get(Context.actor(ctx), id),
         {:ok, _args} <- as_named(manifest, %{"reference" => runs}),
         do: :ok
  end

  defp runs_named(_ctx, _manifest, _operation, _args), do: :ok

  # The act the person approves: its arguments held to its declaration
  # and described by its owner before the person is asked, so an
  # approval never meets a refusal the request could have had; the
  # owner's values bound into the call, so the change takes what the
  # person is shown; the preview of exactly that call; and the owner's
  # details beside it.
  # The arguments are the declaration's cast of them, as the gate makes
  # it at the act: the owner describes, and the person is shown, the call
  # that runs, so a request means what the act means. A cast holds the
  # action, as the gate's form does; the owner's values are the
  # declaration's own arguments, never an action.
  defp asking(ctx, operation, tool, call) do
    with {:ok, cast} <- takes(operation, tool, call),
         {:ok, %{details: details, takes: owned, sentence: sentence}} <-
           Sanctum.Catalog.describe(ctx, operation, Map.delete(cast, "action")),
         {:ok, cast} <- takes(operation, tool, Map.merge(cast, owned)),
         args = Map.delete(cast, "action"),
         {:ok, preview} <-
           Sanctum.Consent.request_preview(ctx, operation, args, resource(operation, args)) do
      {:ok,
       {:asks,
        %{
          operation: operation,
          args: args,
          preview: preview,
          bound: owned |> Map.keys() |> Enum.sort(),
          described: details,
          sentence: sentence
        }}}
    end
  end

  defp takes(operation, tool, call) do
    case Sanctum.Catalog.validate_arguments(tool, call) do
      {:ok, cast} ->
        {:ok, cast}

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
