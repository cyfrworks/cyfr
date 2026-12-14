# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.Layout do
  @moduledoc """
  The `layout` tool: the caller's own layout document (`Prima.Layout`),
  the canvas of their daily thread, the default canvas of their workspace
  threads and, per posture, the daily thread's apps and where each
  stands; and each workspace thread's own arrangement
  (`Arca.ThreadArrangements`), the tinctures per posture and the browser
  view's and playground window's placements on that thread.

    * `get` answers the caller's document, its revision and digest, or the
      shipped default when they have never arranged one (at revision 0) or
      their stored document names a version this code does not read (at
      its revision, so the next edit replaces it); with a `posture`, also
      that posture's arrangement: the daily thread's apps in that posture.
      With a `thread`, it answers that workspace thread's arrangement and
      its revision in the document's place (at revision 0, placing
      nothing, for one never arranged), and with a `posture` too, the
      apps that posture places on the thread.
    * `edit` takes a whole document and the revision `get` answered, holds
      it to the layout's shape and publishes it fenced (`Arca.Layouts`): a
      document published since the revision was read refuses the edit, and
      nothing is merged. Once the publish commits it is announced on the
      person's own topic (`Cyfr.Bus.layouts/2`, `Cyfr.Bus.LayoutPublished`),
      so every shell the person has open reads the layout again. An
      announcement that does not go out leaves the edit made, and each
      shell reads the layout again on its next posture change or reconnect.
    * `arrange` takes a workspace thread's whole arrangement and the
      revision `get` answered for that thread, and writes it in the
      thread's row: an arrangement written since the revision was read
      refuses it, and nothing is merged. A write that lands is announced
      as an edit is, naming the thread, so each shell reads that thread's
      arrangement again.

  A layout can only arrange: the shape names tinctures, placements and
  geometry and nothing else, so an edit never references an operation or a stream
  and never widens a grant. A tincture nobody installed is kept. Which
  tinctures are installed is the entry listing's to answer, not this
  tool's.

  Every action runs under the caller's context, for the person the
  context names, in the athanor in focus. The console reads through
  `Compendium.layout/2`; every edit is this tool's `edit` and every
  thread's arrangement its `arrange`, through the gate, called for the
  person by the CLI, the API or a glass paired with them, or from a run
  by an agent whose policy and grant name it exactly. No tincture
  declares either, and no other entry's grant holds them.
  """

  @behaviour Prima.Provider

  require Logger

  alias Sanctum.Context

  @impl true
  def service, do: "compendium"

  @impl true
  def tools, do: [definition()]

  @doc false
  def definition do
    alias Prima.{Arg, Operation}

    Operation.tool(
      [
        Operation.new(
          "layout",
          "get",
          "Get your layout",
          [
            Arg.new("posture", :string,
              description: "get: also answer this posture's arrangement",
              enum: Prima.Layout.postures()
            ),
            Arg.new("thread", :string,
              description:
                "get: answer this workspace thread's arrangement and its revision in the " <>
                  "layout's place"
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [
            layout_answer(),
            layout_posture_answer(),
            thread_answer(),
            thread_posture_answer()
          ]
        ),
        Operation.new(
          "layout",
          "edit",
          "Arrange your layout",
          [
            Arg.new("document", :json,
              required: true,
              description:
                "edit: the whole layout document — {version: 4, daily: the daily thread's " <>
                  "canvas, workspace: the canvas of a workspace thread that names none, " <>
                  "postures: {hand|desk: {tinctures: [{tincture, placement: window|tile|full, " <>
                  "order, minimised, and for a window geometry: {x, y, w, h}, for a tile " <>
                  "side: left|right and share}]}}, playground: the daily thread's playground, " <>
                  "as a window without its tincture, optional}, each canvas a " <>
                  "versionless tincture reference, positions and sizes in hundredths of a " <>
                  "percent of the viewport"
            ),
            Arg.new("revision", :integer,
              required: true,
              min: 0,
              description:
                "edit: the revision get answered; a layout published since refuses the edit"
            )
          ],
          kind: :write,
          planes: [:external, :in_chain],
          answers: [published_answer()]
        ),
        Operation.new(
          "layout",
          "arrange",
          "Arrange a workspace thread",
          [
            Arg.new("thread", :string,
              required: true,
              description: "arrange: the workspace thread whose arrangement this is"
            ),
            Arg.new("arrangement", :json,
              required: true,
              description:
                "arrange: the thread's whole arrangement — {postures: {hand|desk: {tinctures: " <>
                  "[{tincture, placement: window|tile|full, order, minimised, and for a window " <>
                  "geometry: {x, y, w, h}, for a tile side: left|right and share}]}}, browser " <>
                  "and playground: the thread's browser view and playground window, each " <>
                  "as a window without its tincture, optional}"
            ),
            Arg.new("revision", :integer,
              required: true,
              min: 0,
              description:
                "arrange: the revision get answered for the thread; an arrangement written " <>
                  "since refuses this one"
            )
          ],
          kind: :write,
          planes: [:external, :in_chain],
          answers: [arranged_answer()]
        )
      ],
      description:
        "Your layout: the canvases of your threads, the daily thread's and the default for " <>
          "a workspace thread that names none, and per posture the tinctures open over the " <>
          "daily thread and where each stands; and each workspace thread's own tinctures. An " <>
          "edit can only arrange; it names no operation, stream or grant.",
      title: "Layout"
    )
  end

  # What layout's actions answer, as each handler below builds it. A
  # document is the layout's or a thread's JSON form, two shapes under one
  # name, so it is a JSON object here; a posture's arrangement is typed. No word of
  # an entry names an action: a view of the tool shows these to a caller
  # shown only some of its actions.
  # With a posture named, the answer always carries it and its
  # arrangement, and without one never does: each is its own entry.
  defp layout_answer do
    Prima.Arg.new("layout", {:record, layout_fields()},
      description: "The caller's layout, with no thread and no posture named"
    )
  end

  defp layout_posture_answer do
    Prima.Arg.new("layout_posture", {:record, layout_fields() ++ posture_fields()},
      description: "The caller's layout and a posture's arrangement, with a posture named"
    )
  end

  defp thread_answer do
    Prima.Arg.new("thread", {:record, thread_fields()},
      description: "A workspace thread's arrangement, with a thread named and no posture"
    )
  end

  defp thread_posture_answer do
    Prima.Arg.new("thread_posture", {:record, thread_fields() ++ posture_fields()},
      description:
        "A workspace thread's arrangement and the tinctures a posture places on it, with " <>
          "a thread and a posture named"
    )
  end

  defp layout_fields do
    [
      Prima.Arg.new("document", {:map, Prima.Arg.new(nil, :json)},
        required: true,
        description: "The layout document, as its argument is written"
      ),
      Prima.Arg.new("revision", :integer, required: true, min: 0),
      Prima.Arg.new("digest", :string, required: true),
      Prima.Arg.new("shipped_default", :boolean,
        required: true,
        description: "True when the document is the shipped default, none being stored"
      )
    ]
  end

  defp thread_fields do
    [
      Prima.Arg.new("thread", :string, required: true),
      Prima.Arg.new("document", {:map, Prima.Arg.new(nil, :json)},
        required: true,
        description: "The thread's arrangement, as its argument is written"
      ),
      Prima.Arg.new("revision", :integer,
        required: true,
        min: 0,
        description: "0 for a thread never arranged"
      )
    ]
  end

  defp posture_fields do
    [
      Prima.Arg.new("posture", :string, required: true, enum: Prima.Layout.postures()),
      Prima.Arg.new("arrangement", {:array, Prima.Arg.new(nil, {:record, placed_fields()})},
        required: true,
        description:
          "The tinctures the posture places, none for a posture the document leaves out"
      )
    ]
  end

  # One tincture as a document places it (`Prima.Layout`'s JSON form):
  # geometry for a window, side and share for a tile.
  defp placed_fields do
    whole = fn name -> Prima.Arg.new(name, :integer, required: true) end

    [
      Prima.Arg.new("tincture", :string, required: true),
      Prima.Arg.new("placement", :string,
        required: true,
        enum: Enum.map(Prima.Layout.placements(), &Atom.to_string/1)
      ),
      Prima.Arg.new("order", :integer, required: true, min: 0),
      Prima.Arg.new("minimised", :boolean, required: true),
      Prima.Arg.new(
        "geometry",
        {:record, [whole.("x"), whole.("y"), whole.("w"), whole.("h")]},
        description: "A window's, in hundredths of a percent of the viewport"
      ),
      Prima.Arg.new("side", :string, enum: Enum.map(Prima.Layout.sides(), &Atom.to_string/1)),
      Prima.Arg.new("share", :integer)
    ]
  end

  defp published_answer do
    Prima.Arg.new(
      "published",
      {:record,
       [
         Prima.Arg.new("revision", :integer, required: true, min: 1),
         Prima.Arg.new("digest", :string, required: true)
       ]},
      description: "The revision the layout was published at, and its digest"
    )
  end

  defp arranged_answer do
    Prima.Arg.new(
      "arranged",
      {:record,
       [
         Prima.Arg.new("thread", :string, required: true),
         Prima.Arg.new("revision", :integer, required: true, min: 1)
       ]},
      description: "The revision the thread's arrangement was written at"
    )
  end

  @impl true
  def handle("layout", %Context{} = ctx, %{"action" => "get", "thread" => thread} = args)
      when is_binary(thread) do
    with {:ok, _person} <- person(ctx) do
      case Arca.ThreadArrangements.get(Context.actor(ctx), thread) do
        {:ok, %{arrangement: arrangement, revision: revision}} ->
          document = Prima.Layout.thread_arrangement_to_json(arrangement)
          answer = %{thread: thread, document: document, revision: revision}

          with_posture(answer, document, Map.get(args, "posture"))

        {:error, reason} ->
          {:error, thread_refusal(reason, thread, nil)}
      end
    end
  end

  def handle("layout", %Context{} = ctx, %{"action" => "get"} = args) do
    with {:ok, layout} <- read(ctx) do
      document = Prima.Layout.to_json(layout.document)

      answer = %{
        document: document,
        revision: layout.revision,
        digest: layout.digest,
        shipped_default: layout.shipped_default
      }

      with_posture(answer, document, Map.get(args, "posture"))
    end
  end

  def handle("layout", %Context{} = ctx, %{"action" => "edit"} = args) do
    with {:ok, person} <- person(ctx),
         {:ok, revision} <- revision(Map.get(args, "revision")),
         {:ok, layout} <- document(Map.get(args, "document")) do
      case Arca.Layouts.publish(Context.actor(ctx), person, layout, revision) do
        {:ok, published} ->
          announce(ctx, person, published)
          {:ok, %{revision: published, digest: Prima.Layout.digest(layout)}}

        {:error, reason} ->
          {:error, refusal(reason, revision)}
      end
    end
  end

  def handle("layout", %Context{} = ctx, %{"action" => "arrange"} = args) do
    with {:ok, person} <- person(ctx),
         {:ok, thread} <- thread(Map.get(args, "thread")),
         {:ok, revision} <- revision(Map.get(args, "revision")),
         {:ok, arrangement} <- thread_arrangement(Map.get(args, "arrangement")) do
      case Arca.ThreadArrangements.put(Context.actor(ctx), thread, arrangement, revision) do
        {:ok, written} ->
          announce(ctx, person, written, thread)
          {:ok, %{thread: thread, revision: written}}

        {:error, reason} ->
          {:error, thread_refusal(reason, thread, revision)}
      end
    end
  end

  def handle(_name, _ctx, _args), do: {:error, :unknown_tool}

  @typedoc "The caller's layout as the console renders it."
  @type read :: %{
          document: Prima.Layout.t(),
          revision: non_neg_integer(),
          digest: String.t(),
          shipped_default: boolean()
        }

  @doc """
  The caller's layout document, its revision and digest, or the shipped
  default (`shipped_default: true`): at revision 0 when none was
  published, and at the stored revision when the stored document names a
  version this code does not read, so an edit at that revision publishes
  the first document of this version in its place. Refused for a caller
  that is not a person, as `{:corrupt, {:digest, "The layout"}}` when the
  stored bytes no longer hold their digest or do not read, and
  `{:unavailable, "Layout"}` when the store cannot answer.
  """
  @spec read(Context.t()) :: {:ok, read()} | {:error, term()}
  def read(%Context{} = ctx) do
    with {:ok, person} <- person(ctx) do
      case Arca.Layouts.get(Context.actor(ctx), person) do
        {:ok, %{document: document, revision: revision, digest: digest}} ->
          {:ok, %{document: document, revision: revision, digest: digest, shipped_default: false}}

        {:error, :not_found} ->
          {:ok, shipped_default(0)}

        {:error, {:unsupported_version, revision}} ->
          {:ok, shipped_default(revision)}

        {:error, reason} ->
          {:error, refusal(reason, nil)}
      end
    end
  end

  defp shipped_default(revision) do
    default = Prima.Layout.default()

    %{
      document: default,
      revision: revision,
      digest: Prima.Layout.digest(default),
      shipped_default: true
    }
  end

  @doc """
  The arrangement of `posture` in `layout`: the daily thread's apps (by
  order, then reference) in that posture, none for a posture the document
  does not name (`Prima.Layout.arrangement/2`).
  """
  @spec arrangement(Prima.Layout.t(), term()) ::
          {:ok, [Prima.Layout.app()]} | {:error, {:invalid_argument, String.t()}}
  def arrangement(%Prima.Layout{} = layout, posture) do
    case Prima.Layout.arrangement(layout, posture) do
      {:ok, arrangement} ->
        {:ok, arrangement}

      :error ->
        {:error,
         {:invalid_argument, "a posture is one of #{Enum.join(Prima.Layout.postures(), ", ")}"}}
    end
  end

  # ---------------------------------------------------------------------------
  # Internals
  # ---------------------------------------------------------------------------

  # The publish committed: the person's open shells read their layout
  # again. A broadcast that does not go out leaves the edit made; a shell
  # reads the layout again on its next posture or reconnect.
  defp announce(ctx, person, revision, thread \\ nil) do
    actor = Context.actor(ctx)
    payload = Cyfr.Bus.LayoutPublished.new(actor, person, revision, thread)

    case Cyfr.Bus.broadcast(actor, Cyfr.Bus.layouts(actor, person), payload) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Compendium.Providers.Layout] a published layout was not announced: #{inspect(reason)}"
        )
    end
  end

  # A layout is a person's: a context that names no person (the server's
  # own principals) has none to read or arrange.
  defp person(%Context{user_id: user_id}) do
    if Prima.PersonId.person?(user_id),
      do: {:ok, user_id},
      else:
        {:error, {:invalid_argument, "a layout belongs to a person, and this caller is not one"}}
  end

  defp revision(revision) when is_integer(revision) and revision >= 0, do: {:ok, revision}

  defp revision(_revision),
    do: {:error, {:invalid_argument, "the revision get answered is a whole number from 0"}}

  defp thread(thread) when is_binary(thread) and thread != "", do: {:ok, thread}
  defp thread(_thread), do: {:error, {:invalid_argument, "arrange needs a workspace thread's id"}}

  defp thread_arrangement(arrangement) do
    case Prima.Layout.validate_thread_arrangement(arrangement) do
      {:ok, arrangement} -> {:ok, arrangement}
      {:error, {:invalid_layout, sentence}} -> {:error, {:invalid_argument, sentence}}
    end
  end

  # `get`'s answer, and with a `posture` the apps that posture places in
  # the document answered, the layout's or a thread's, in its JSON form;
  # none for a posture the document does not name.
  defp with_posture(answer, _json, nil), do: {:ok, answer}

  defp with_posture(answer, json, posture) do
    if posture in Prima.Layout.postures(),
      do:
        {:ok,
         Map.merge(answer, %{
           posture: posture,
           arrangement: get_in(json, ["postures", posture, "tinctures"]) || []
         })},
      else:
        {:error,
         {:invalid_argument, "a posture is one of #{Enum.join(Prima.Layout.postures(), ", ")}"}}
  end

  # A thread's arrangement written since the revision was read is the
  # refusal the caller acts on, by reading it again; a thread that is no
  # workspace thread of this athanor is not found; one that no longer
  # reads holds no digest, so it is no digest refusal and is answered as
  # the layout's other failures are; the rest are the layout's own
  # refusals.
  defp thread_refusal(:stale, thread, revision) do
    {:conflict,
     "the arrangement of thread #{thread} changed since revision #{revision} was read — " <>
       "get it again and arrange from there"}
  end

  defp thread_refusal(:not_found, thread, _revision),
    do: {:not_found, "Workspace thread", thread}

  defp thread_refusal(:corrupt, _thread, _revision), do: unavailable(:corrupt)
  defp thread_refusal(reason, _thread, revision), do: refusal(reason, revision)

  defp document(document) do
    case Prima.Layout.validate(document) do
      {:ok, layout} -> {:ok, layout}
      {:error, {:invalid_layout, sentence}} -> {:error, {:invalid_argument, sentence}}
    end
  end

  # A layout published since the revision was read is the one refusal the
  # caller can act on; the storage cap keeps a sentence of its own; every
  # other failure wrote nothing and is answered as a retry.
  defp refusal(:stale, revision) do
    {:conflict,
     "the layout changed since revision #{revision} was read — get it again and arrange from there"}
  end

  defp refusal(:corrupt, _revision), do: {:corrupt, {:digest, "The layout"}}
  defp refusal(:not_owner, _revision), do: :not_owner

  defp refusal({:storage, {:limit_reached, :athanor_storage_bytes, cap}}, _revision) do
    {:invalid_argument, "the athanor's storage cap of #{cap} bytes is reached"}
  end

  defp refusal(reason, _revision), do: unavailable(reason)

  defp unavailable(reason) do
    Logger.warning(
      "[Compendium.Providers.Layout] no layout was read or published: #{inspect(reason)}"
    )

    {:unavailable, "Layout"}
  end
end
