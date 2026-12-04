# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Supervisor do
  @moduledoc """
  The hosting tree, `rest_for_one` in dependency order: the index's
  repository on `<host state>/index.db`
  (`Enterprise.Hosting.Repo`), the index (`Enterprise.Hosting.Index`),
  then the children that act on the index's rows (`@acting`). A child that
  ends restarts every child after it, so whatever reads the index starts
  again after a new index has loaded its rows.

  Options: `:data_root`, the root of every hosted CYFR's places, and
  `:host_state`, the folder that holds the index.
  """

  use Supervisor

  # The children after the index, in order: each reads the rows it loaded.
  # The operator's commands and the Waker's openings run under the first,
  # so the tree's stop, or a restart of the index, ends every one in flight. Commands and recovery exclude each
  # other by the CYFR's command claim, a row at a time (Recovery).
  @acting [
    Enterprise.Hosting.Commands,
    Enterprise.Hosting.Recovery,
    Enterprise.Hosting.Waker,
    Enterprise.Hosting.Idle
  ]

  @doc false
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    data_root = Keyword.fetch!(opts, :data_root)
    host_state = Keyword.fetch!(opts, :host_state)
    # arca:bypass-ok=D — the host's own folders, outside every CYFR's.
    :ok = File.mkdir_p(data_root)
    :ok = File.mkdir_p(host_state)

    children =
      [
        {Enterprise.Hosting.Repo,
         Enterprise.Hosting.Repo.options(Path.join(host_state, "index.db"))},
        Enterprise.Hosting.Index
      ] ++ @acting

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
