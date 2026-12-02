# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Supervisor do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # The control plane's first application start: every log event's
    # stack frames are reduced to their arity from here on, before any
    # process of this node holds a secret (`Prima.LogFilter`).
    :ok = Prima.LogFilter.install()

    # The contract structs a facade may answer are read before anything
    # starts: an unreadable `:prima` module list is a boot refusal.
    :ok = Arca.Data.load_prima!()

    # What serves the whole BEAM alone. A file's migration, pools and
    # writers are its opening's (`Arca.Instance`), started by its owner.
    children = [
      # The shared cache table's one owner. A crash here flushes the
      # table, harmlessly for a read-through cache.
      Arca.Cache.Sweeper,
      # Every opening's pools and processes, by its CYFR's id: Arca's own
      # notion of which openings are open (`Arca.Instance`).
      {Registry, keys: :unique, name: Arca.Instance.Registry}
    ]

    Supervisor.start_link(children,
      strategy: :one_for_one,
      name: __MODULE__,
      max_restarts: 10,
      max_seconds: 60
    )
  end
end
