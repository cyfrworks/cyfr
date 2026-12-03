# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Application do
  @moduledoc """
  Starts the index's registries (`Enterprise.Hosting.Index.registries/0`),
  which outlive every restart of the hosting tree, then the tree (`Enterprise.Hosting.Supervisor`)
  when `:enterprise, :data_root` is set, which the hosting release's
  config provider always sets (`Enterprise.Hosting.ConfigProvider`).
  Where it is not set, the suite among them, the tree is not started: a
  test starts it itself (`Enterprise.Test.Hosting.start!/1`).
  """

  use Application

  @impl true
  def start(_type, _args) do
    tree =
      case Application.get_env(:enterprise, :data_root) do
        nil ->
          []

        data_root ->
          [{Enterprise.Hosting.Supervisor, data_root: data_root, host_state: host_state!()}]
      end

    children = Enterprise.Hosting.Index.registries() ++ tree

    Supervisor.start_link(children, strategy: :one_for_one, name: Enterprise.Supervisor)
  end

  # The index lies in the host's state, which the release's configuration
  # names beside the data root.
  defp host_state! do
    case Cyfr.HostState.root() do
      nil -> raise "[Enterprise] :cyfr, :host_state_path is not set; the index lies there"
      root -> root
    end
  end
end
