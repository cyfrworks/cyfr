# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.Lease do
  @moduledoc """
  The one lease of a CYFR's file: which opening of it holds the file, and
  the generation everything that opening issues is stamped with. One row,
  `id = 1`, whoever holds it.

  `owner` is the holding opening's activation (`Prima.Instance`), minted
  at each opening and never reused, so an opening that lost the lease
  never holds it again: the next opening is another activation, which
  takes the row over once its lease has run out. `node` names the BEAM the
  holder runs in, for the operator reading who holds a file; it decides
  nothing.

  `generation` rises on every take-over of the row and at no other time.
  `fence` is the row's write token, raised by every write, so a renewal
  is a compare-and-set. `release` is the release of the holder, stamped by
  every take and every renewal, which `cyfr update` reads to name a live
  server it refuses (`Arca.ControlPlane`).

  Read through `Arca.ControlPlane` (cached, no query on the hot path) and
  written by the lease's claimant, `Cyfr.Instances.Lease`.
  """

  use Ecto.Schema

  @primary_key {:id, :integer, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "leases" do
    field :node, :string
    field :owner, :string
    field :generation, :integer
    field :fence, :integer
    field :lease_until, :utc_datetime_usec
    field :taken_at, :utc_datetime_usec
    field :release, :string
    timestamps(type: :utc_datetime_usec)
  end
end
