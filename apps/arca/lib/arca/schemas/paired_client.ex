# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.PairedClient do
  @moduledoc """
  Ecto schema for the `paired_clients` table (backs `Arca.PairedClients`):
  one client a person holds in an athanor, the credential it stands on, a
  paired device's public key, and its standing, which alone decides what
  it may do.
  """

  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  @standings ~w(active suspended revoked removed)
  @source_kinds ~w(session api_key device_cert passkey install)

  @doc """
  The standings a paired client may hold: `suspended` while a declared
  restore holds it until its person re-enables it; `revoked` is terminal;
  `removed`, a device its person removed from this CYFR, which stays out
  until they allow it again, and then is `revoked`.
  """
  @spec standings() :: [String.t()]
  def standings, do: @standings

  @doc """
  The credentials a paired client may stand on: a session, an API key, a
  device certificate, whose client carries the device's public key, or a
  passkey of the person's account that signed in here, whose client is
  known by its key and carries none (`Arca.PairedClients.record_passkey/2`),
  or an installation of the CYFR application admitted to the link, whose
  client is its tunnel key and stands on no credential
  (`Arca.PairedClients.record_install/2`).
  """
  @spec source_kinds() :: [String.t()]
  def source_kinds, do: @source_kinds

  @doc """
  What holds a protected device's key, as its hello names it
  (`Prima.Device.holder_kinds/0`): a TPM `chip` or a passphrase-wrapped
  `software` file. Information a person reads, never an input to a
  decision.
  """
  @spec holder_kinds() :: [String.t()]
  def holder_kinds, do: Prima.Device.holder_kinds()

  schema "paired_clients" do
    field :athanor_id, :string
    field :user_id, :string
    field :source_kind, :string
    field :source_id, :string
    field :device_public_key, :binary
    field :tunnel_key, :binary
    field :standing, :string, default: "active"
    field :holder_kind, :string
    field :display_name, :string
    field :kid, :string
    field :head, :string
    timestamps(type: :utc_datetime_usec)
  end
end
