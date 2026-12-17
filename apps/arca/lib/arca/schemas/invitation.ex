# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.Invitation do
  @moduledoc """
  Ecto schema for the `invitations` table (backs `Arca.Invitations`): one
  invitation to become a person here, stored by the hash of its code,
  with its issuer's `security_generation` when they issued it
  (`issuer_generation`), the shared thread it seats its newcomer in, if
  any, and the @name of the one person it is for, if any. `tunnel_key`,
  once the one installation of the CYFR app a private invitation was
  bound to, is out of use: nothing writes it, an open row that still
  holds one is revoked at an opening (`Arca.Invitations.revoke_bound/1`),
  and it goes with the next change of the schema.
  """

  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "invitations" do
    field :code_hash, :string
    field :issued_by, :string
    field :issuer_generation, :integer
    field :thread_id, :string
    field :name, :string
    field :expires_at, :utc_datetime_usec
    field :redeemed_by, :string
    field :redeemed_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    field :tunnel_key, :binary
    timestamps(type: :utc_datetime_usec)
  end
end
