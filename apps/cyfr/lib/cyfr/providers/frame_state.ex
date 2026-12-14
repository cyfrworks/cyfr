# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Providers.FrameState do
  @moduledoc """
  A frame's state and its tells: the streams `frame.state` and
  `frame.told`, and the operation `state.put` the frame socket alone
  calls.

  ## The scope

  Both streams are bound to the frame (`bind: :frame`): the gate supplies
  the frame's scope from its credential row (`Sanctum.Streams.scope/1`)
  and refuses any subject the frame names. An own workspace thread's
  scope is its id, the Daily shelf's `daily:<athanor>`, one across every
  day, and a shared or pair thread's its id, whose rows and topics hold no
  athanor (`Sanctum.Streams` picks the instance row from the credential
  row).

  ## frame.state

  The refresh is every key of the scope with its `value`, `revision`,
  `by`, `by_kind` and `at`, and the picture's revision, the scope's head
  (`{:ok, items, %{revision: n}}`), so a picture with no key still says
  where it stands. Each committed put follows as a `set` or a `removed`
  item keyed by `key`, carrying the key's stored revision
  (`Cyfr.TelemetryBridge` is its one publisher). A key rides here whole,
  as the page named it: the log keeps it redacted, and no payload of this
  stream passes the sanitizer on its way to a frame.

  ## frame.told

  A tell is never stored: the stream's picture is empty, and each tell a
  frame of the scope sends (`Emissary.Web.FrameSocket`) follows as one
  item, its `value` and `from`, the person who told, with a revision
  higher than the one before it and its `at`.

  ## state.put

  One key of the frame's scope (`Arca.FrameState.put/4`), at the revision
  its writer read (`base`). The frame socket is its one entry: a context
  it did not admit (`frame_socket`), a session's, a key's and a system
  action's among them, is refused `forbidden` before anything is read or
  written, and Compendium refuses the action in `tincture.actions`.
  `value` is the key's new value as compact JSON text, declared bulk so a
  log records its size and digest alone; `null` removes the key. A
  `stale` refusal carries the key's revision and value as they stand in
  its reason, which the socket answers the frame with, while the log
  keeps its class and words.
  """

  @behaviour Prima.Provider

  alias Prima.{Arg, Operation}
  alias Sanctum.Context

  # A day: the longest a grant on either stream lives.
  @deadline_bound 86_400
  # Fifteen minutes, `cards.changes`' bound: how long a picture stands
  # before it is read again.
  @stale_after 900

  # A scope as the gate supplies it: a thread's id, `daily:<athanor>`, or
  # a shared thread's id.
  @scope ~S"\A[A-Za-z0-9_:-]{1,160}\z"

  @state_kinds ~w(set removed)
  # Who wrote a key: a person's page, or their Aqua.
  @by_kinds ~w(person agent)

  @impl true
  def service, do: "cyfr"

  @impl true
  def tools do
    [
      Operation.tool(
        [
          Operation.new(
            "state",
            "put",
            "Put one key of a frame's state",
            [
              Arg.new("key", :string,
                required: true,
                description: "The key, as the page names it"
              ),
              Arg.new("value", :string,
                required: true,
                bulk: true,
                description: "The key's new value as compact JSON text; null removes the key"
              ),
              Arg.new("base", :integer,
                required: true,
                min: 0,
                description: "The key's revision the edit began on, 0 for a key never there"
              ),
              Arg.new("send", :boolean,
                required: true,
                description: "Whether the put is a send of the page's state"
              )
            ],
            answers: [
              Arg.new("saved", {:record, [Arg.new("revision", :integer, required: true)]},
                description: "The key's stored revision after the write"
              )
            ],
            kind: :write,
            planes: [:external]
          )
        ],
        description:
          "A frame's state: put writes one key of the scope the frame is bound to, at the " <>
            "revision it read. Only a frame's stream connection calls it.",
        title: "Frame State"
      )
    ]
  end

  @impl true
  def handle("state", %Context{frame_socket: true} = ctx, %{"action" => "put"} = args),
    do: put(ctx, args)

  def handle("state", %Context{}, %{"action" => "put"}),
    do:
      {:error,
       put_refusal(
         :forbidden,
         :frame_socket,
         "A frame's state is put through its stream connection alone (frame_socket)"
       )}

  def handle("state", _ctx, %{"action" => action}),
    do: {:error, {:unknown_action, "state.#{action}"}}

  def handle(tool, _ctx, _args), do: {:error, {:not_found, "Tool", tool}}

  @doc "The streams `frame.state` and `frame.told` (the moduledoc's)."
  @impl true
  def streams do
    [
      %Prima.Provider.Stream{
        name: "frame.state",
        topic: :frame_state,
        projection: ~w(kind key value by by_kind) ++ Prima.Provider.Stream.delivery_fields(),
        subject: @scope,
        bind: :frame,
        deadline_bound: @deadline_bound,
        shape: Prima.Provider.Stream.delivered(state_shape()),
        reads: "reads and keeps the state the page saves for what it draws",
        refresh: {__MODULE__, :picture},
        key: "key",
        removal: "removed",
        reread: [],
        stale_after: @stale_after
      },
      %Prima.Provider.Stream{
        name: "frame.told",
        topic: :frame_told,
        projection: ~w(value from) ++ Prima.Provider.Stream.delivery_fields(),
        subject: @scope,
        bind: :frame,
        deadline_bound: @deadline_bound,
        shape: Prima.Provider.Stream.delivered(told_shape()),
        reads: "hears what the other open screens of what it draws tell it",
        stale_after: @stale_after
      }
    ]
  end

  @doc """
  The refresh of `frame.state`: every key of the scope `subject` the gate
  supplied, each with its stored revision, and the scope's head revision.
  A scope the frame's credential row does not name, or no longer
  stands for, reads `{:error, :not_found}`.
  """
  @spec picture(Context.t(), String.t()) ::
          {:ok, [map()], %{revision: non_neg_integer()}} | {:error, term()}
  def picture(%Context{} = ctx, subject) when is_binary(subject) do
    with {:ok, %{scope: ^subject, writer: writer}} <- Sanctum.Streams.scope(ctx),
         {:ok, %{revision: revision, items: items}} <-
           Arca.FrameState.read(Context.actor(ctx), writer, subject, :all) do
      {:ok, Enum.map(items, &item/1), %{revision: revision}}
    else
      {:ok, %{scope: _another}} -> {:error, :not_found}
      {:error, _} = refused -> refused
    end
  end

  # A stored key as the stream's item: `set`, with its stored revision.
  defp item(%{key: _, value: _, revision: _, by: _, by_kind: _, at: _} = item),
    do: Map.put(item, :kind, "set")

  # The put: the scope is the frame's, read from its credential row, and
  # the store decides at commit.
  defp put(ctx, %{"key" => key, "value" => text, "base" => base, "send" => send}) do
    with {:ok, %{scope: scope, writer: writer}} <- Sanctum.Streams.scope(ctx),
         {:ok, value} <- decoded(text) do
      case Arca.FrameState.put(Context.actor(ctx), writer, scope, %{
             key: key,
             value: value,
             base: base,
             send: send
           }) do
        {:ok, %{revision: revision}} -> {:ok, %{revision: revision}}
        {:error, reason} -> {:error, refusal(reason)}
      end
    end
  end

  defp decoded(text) do
    case Jason.decode(text) do
      {:ok, value} -> {:ok, value}
      {:error, _} -> {:error, {:invalid_argument, "value is compact JSON text"}}
    end
  end

  # The store's refusal as the gate records it: its class and words are
  # the log's, and its reason is the put's answer to the frame
  # (`Prima.TinctureWire.put_refusals/0`). A `stale` refusal's reason
  # carries the key's revision and value as they stand, which reach the
  # frame alone.
  defp refusal({:stale, revision, current}),
    do: %{Prima.Refusal.classify({:stale, revision}) | reason: {:stale, revision, current}}

  defp refusal(:full),
    do: put_refusal(:conflict, :full, "This page's state holds as many keys as it may")

  defp refusal(:too_big),
    do: put_refusal(:invalid_argument, :too_big, "The value is larger than a key may hold")

  defp refusal(:not_found),
    do: put_refusal(:not_found, :not_found, "This page may no longer keep state here")

  defp refusal(:archived),
    do: put_refusal(:forbidden, :archived, "This chat is closed, and its state is kept as it was")

  defp refusal(reason), do: reason

  defp put_refusal(class, reason, message),
    do: %Prima.Refusal{class: class, reason: reason, message: message}

  defp state_shape do
    normalized(%{
      "type" => "object",
      "fields" => %{
        "kind" => %{"type" => "enum", "values" => @state_kinds},
        "key" => %{"type" => "string"},
        "value" => %{"type" => "json", "nullable" => true},
        "by" => %{"type" => "string", "nullable" => true},
        "by_kind" => %{"type" => "enum", "values" => @by_kinds}
      },
      "required" => ["kind", "key"]
    })
  end

  defp told_shape do
    normalized(%{
      "type" => "object",
      "fields" => %{
        "value" => %{"type" => "json", "nullable" => true},
        "from" => %{"type" => "string"}
      },
      "required" => ["from"]
    })
  end

  defp normalized(shape) do
    {:ok, normalized} = Prima.Canvas.Shape.validate(shape)
    normalized
  end
end
