# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.Program do
  @moduledoc """
  Ecto schema for the `programs` table (backs `Arca.ProgramStorage`): a
  program CYFR runs on the backends service, its `command` and `env`.

  `talk` is how CYFR talks to it, recorded at create and written by no
  update: `"terminal"`, the terminal every program has and nothing more;
  `"mcp"`, CYFR speaking MCP over its session and offering its tools;
  `"brain"`, driven by `Opus.Brain`; or `"browser"`, Aqua's browser
  (`Opus.Browser`). A program's `home` is `"scratch"`, scrubbed at
  retirement, or `"kept"`, the row's own folder, named by the row's id and
  retired with the row; `home_max_bytes` is a kept folder's disk bound
  (nil: the homes volume). No row bounds its program's memory: Locus sets
  every session's. `hosts` is a program's network list as JSON text, the
  only hosts it reaches (`Opus.Programs.Definition`), nil for every public
  host.

  `env` (a map) and `tool_patterns` (a list) are stored as JSON text and
  read back decoded. An absent `env` is none, an absent `timeout_ms` the
  default timeout, an absent `tool_patterns` every tool; `console` is
  false unless set.

  `epoch` rises with every change to the row, and so does `revision`, the
  counter a fenced publication compares (`Arca.FencedPublication`).
  `created_by` is the id of the person who created it, set once.
  """

  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  @talks ~w(terminal mcp brain browser)
  @homes ~w(scratch kept)

  @doc "The `talk` vocabulary, the `programs_talk_known` check's."
  @spec talks() :: [String.t()]
  def talks, do: @talks

  @doc "The `home` vocabulary, the `programs_home_known` check's."
  @spec homes() :: [String.t()]
  def homes, do: @homes

  schema "programs" do
    field :name, :string
    field :command, :string
    field :env, :map
    field :talk, :string
    field :home, :string, default: "scratch"
    field :home_max_bytes, :integer
    field :hosts, :string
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
