# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism.Mode do
  @moduledoc """
  A person's UI mode.

  A person chooses `"lite"` or `"dev"` in Settings (`users.prefs["mode"]`).
  Lite shows the pages for everyday work and dev adds the pages for
  building and looking closer. The two speak the same words: what differs
  is which pages are offered (`PrismWeb.Nav`).
  """

  @modes ~w(lite dev)

  @doc """
  The mode a person without a saved preference sees: everyone but the
  platform administrator lands in `lite`, the chat; the administrator
  gets `dev`.
  """
  @spec default(map() | nil) :: String.t()
  def default(%{platform_admin: true}), do: "dev"
  def default(_ctx), do: "lite"

  @doc "Normalise a stored preference to a mode, falling back to `default/1`."
  @spec mode(term(), map() | nil) :: String.t()
  def mode(mode, _ctx) when mode in @modes, do: mode
  def mode(_, ctx), do: default(ctx)

  @doc "Normalise a mode already resolved for a person (a layout assign)."
  @spec mode(term()) :: String.t()
  def mode(mode) when mode in @modes, do: mode
  # The same rule as `mode/2` with no user: a mode not yet resolved reads
  # as the default, never as `dev`.
  def mode(_), do: default(nil)

  @doc "Whether a mode shows the developer views (executions, builds, registry, …)."
  @spec dev?(String.t()) :: boolean()
  def dev?(mode), do: mode(mode) == "dev"
end
