# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.CellLease do
  @moduledoc """
  The server's slot on its database: the node holding it, the boot
  holding it now, and the generation everything that server issues is
  stamped with.

  The slot is keyed by the node's distribution name, not by a boot. A
  restarted node takes its own slot over rather than opening a second one,
  and the row survives a release so a returning node's generation carries
  on from its predecessor's instead of starting again at one.

  `generation` rises when THIS slot is taken over and at no other time.
  `fence` is the row's write token, raised by every write, so a renew is
  a compare-and-set. `release` is the release of the boot holding the
  slot, stamped by every take and every renewal, which `cyfr update` reads
  to name a live server it refuses (`Arca.ControlPlane`).

  Read through `Arca.ControlPlane` (cached, no query on the hot path) and
  written by its claimant, `Cyfr.Cell`.
  """

  use Ecto.Schema

  @primary_key {:node, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "cell_leases" do
    field :owner, :string
    field :generation, :integer
    field :fence, :integer
    field :lease_until, :utc_datetime_usec
    field :taken_at, :utc_datetime_usec
    field :release, :string
    timestamps(type: :utc_datetime_usec)
  end
end
