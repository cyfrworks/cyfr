# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.Webhook do
  @moduledoc """
  Ecto schema for the `webhooks` table (backs `Arca.WebhookStorage`).

  A delivery calls `function`, the target reagent's function by its
  canonical name, of the reagent `target_ref` names, with the arguments
  `args_template` holds as a JSON object.
  """

  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "webhooks" do
    field :name, :string
    field :slug, :string
    field :target_ref, :string
    field :function, :string
    field :secret_encrypted, :binary
    field :previous_secret_encrypted, :binary
    field :previous_secret_expires_at, :utc_datetime_usec
    field :signature_header, :string
    field :timestamp_header, :string
    field :idempotency_key_header, :string
    field :args_template, :string
    field :description, :string
    field :enabled, :boolean
    field :suspended, :boolean, default: false
    field :rate_limit, :string
    field :created_by, :string
    field :profile_id, :string
    field :rotated_at, :utc_datetime_usec
    field :athanor_id, :string
    timestamps(type: :utc_datetime_usec)
  end
end
