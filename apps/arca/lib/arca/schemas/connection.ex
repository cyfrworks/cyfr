# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.Connection do
  @moduledoc """
  Ecto schema for the `connections` table (backs `Arca.ConnectionStorage`):
  a remote MCP server, reached at its `url`.

  `headers` (a map) and `tool_patterns` (a list) are stored as JSON text
  and read back decoded. Absent `headers` are none, an absent `timeout_ms`
  the default timeout, an absent `tool_patterns` every tool; `console` is
  false unless set.

  `epoch` rises with every change to the row, and so does `revision`, the
  counter a fenced publication compares (`Arca.FencedPublication`).
  `created_by` is the id of the person who created it, set once.
  """

  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "connections" do
    field :name, :string
    field :url, :string
    field :headers, :map
    field :timeout_ms, :integer
    field :tool_patterns, {:array, :string}
    field :console, :boolean, default: false
    field :enabled, :boolean
    field :epoch, :integer
    field :revision, :integer, default: 0
    field :created_by, :string
    field :athanor_id, :string
    timestamps(type: :utc_datetime_usec)
  end
end
