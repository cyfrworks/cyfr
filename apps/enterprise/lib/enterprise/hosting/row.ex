# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Row do
  @moduledoc """
  One CYFR the machine hosts, as the index holds it (table `cyfrs`):

    * `id` — its `Prima.Instance` id.
    * `state` — `:creating`, `:open`, `:closing`, `:closed`, `:failed` or
      `:removing` (`Enterprise.Hosting.Index` holds the transitions).
    * `address` — its browser origin, `https://<host>[:port]`; its host's
      routing key is the key of table `addresses`.
    * `wake_at` — when a closed CYFR must open by itself, or `nil`.
    * `operation` — the operation in progress and its manifest, `nil`
      outside one: `%{"kind" => "create" | "remove", "places" =>
      %{"folder", "database", "storage", "secrets"}, "started_at" =>
      iso8601}`, string keys, as recovery reads it back.
    * `updated_at` — its last write.

  It names no secret: a CYFR's keyring and setup token lie in its secrets
  folder (`Enterprise.Hosting.Layout`).
  """

  use Ecto.Schema

  @states [:creating, :open, :closing, :closed, :failed, :removing]

  @type state :: :creating | :open | :closing | :closed | :failed | :removing

  @type t :: %__MODULE__{
          id: Prima.Instance.id(),
          state: state(),
          address: String.t(),
          wake_at: DateTime.t() | nil,
          operation: map() | nil,
          updated_at: DateTime.t()
        }

  @primary_key {:id, :string, autogenerate: false}
  schema "cyfrs" do
    field(:state, Ecto.Enum, values: @states)
    field(:address, :string)
    field(:wake_at, :utc_datetime_usec)
    field(:operation, :map)
    field(:updated_at, :utc_datetime_usec)
  end

  @doc "The states a row can be in."
  @spec states() :: [state()]
  def states, do: @states
end
