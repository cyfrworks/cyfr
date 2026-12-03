# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Repo.Migrations.Index do
  use Ecto.Migration

  def change do
    create table(:cyfrs, primary_key: false) do
      add :id, :text, primary_key: true
      add :state, :text, null: false
      add :address, :text, null: false
      add :wake_at, :utc_datetime_usec
      add :operation, :map
      add :updated_at, :utc_datetime_usec, null: false
    end

    # The routing key of each row's address: two addresses whose hosts
    # reduce to one key, ports apart or not, cannot both be held.
    create table(:addresses, primary_key: false) do
      add :host, :text, primary_key: true
      add :cyfr_id, references(:cyfrs, type: :text, on_delete: :delete_all), null: false
    end

    create index(:addresses, [:cyfr_id])
  end
end
