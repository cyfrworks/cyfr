# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.FrameState do
  @moduledoc """
  One key of a frame's state changed: a committed put (`Arca.FrameState`)
  on its scope's row, `set` with the key's new `value` or `removed`. An
  own thread's or the shelf's scope rides the tenant `Cyfr.Bus.frame_state/2`
  topic; a shared thread's rides its instance row
  (`Cyfr.Bus.shared_thread_state/1`), whose payload names no athanor
  (`global/2`). The stream a page reads (`frame.state`) forwards it as an
  item keyed by `key`.

  `revision` is the key's stored revision, never the time it was built;
  `by` is the person whose page or Aqua wrote it and `by_kind` which of
  the two (`person` or `agent`). A state key is a page's own name for its
  value: it rides here whole, as the page reads it, while the log keeps
  it redacted.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:set, :removed]
  @fields [:scope, :key, :value, :revision, :by, :by_kind, :at]

  @enforce_keys [:athanor_id, :kind, :scope, :key]
  defstruct [:instance, :athanor_id, :kind, :scope, :key, :value, :revision, :by, :by_kind, :at]

  @type kind :: :set | :removed

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t() | nil,
          kind: kind(),
          scope: String.t(),
          key: String.t(),
          value: term(),
          revision: non_neg_integer(),
          by: String.t() | nil,
          by_kind: String.t() | nil,
          at: DateTime.t()
        }

  @doc "What happened to the key: set to a value, or removed."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The payload for `actor`'s athanor, on a tenant row. A kind outside
  `kinds/0` or a field this struct does not declare raises.
  """
  @spec new(Prima.Actor.t(), kind(), map() | keyword()) :: t()
  def new(%Prima.Actor{} = actor, kind, fields) do
    Payload.build(__MODULE__, @fields, Payload.stamped(fields), %{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, kind, @kinds)
    })
  end

  @doc """
  The payload of an instance row (a shared thread's state), which names
  no athanor. A kind outside `kinds/0` or a field this struct does not
  declare raises.
  """
  @spec global(kind(), map() | keyword()) :: t()
  def global(kind, fields) do
    Payload.build(__MODULE__, @fields, Payload.stamped(fields), %{
      athanor_id: nil,
      kind: Payload.kind!(__MODULE__, kind, @kinds)
    })
  end
end
