# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.CompendiumLive.Editor do
  @moduledoc """
  Pure data-transformation helpers extracted from `PrismWeb.CompendiumLive`.

  These functions perform validation, parsing, serialization and formatting on
  plain data only — they never touch the socket, assigns, or rendered markup.
  """

  def format_push_error(reason) when is_binary(reason), do: "Push failed: #{reason}"

  def format_push_error({:error, msg}) when is_binary(msg),
    do: "Push failed: #{msg}"

  def format_push_error(reason), do: "Push failed: " <> PrismWeb.Ops.error_message(reason)

  # Reagents are listed before tinctures.
  def kind_sort_order("r"), do: 0
  def kind_sort_order("t"), do: 1
end
