# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.ShareOrder do
  @moduledoc """
  The words that tell apart an owner's shares that read alike in every
  other way: by the order they were made in, "made first", "made second",
  "made 4th", never "1 of 2", which reads as a page count.

  The one definition the Vault page (`PrismWeb.VaultLive`) and an entry's
  revoke or delete (`Sanctum.Vault`) both read. Each hands it every share
  that reads alike, revoked ones included, so a share's words are its own
  whatever was revoked since: the order is made time, then id, and a
  revoke takes no share out of it.
  """

  @typedoc "A share by its id and when it was made."
  @type share :: %{required(:id) => String.t(), required(:made_at) => DateTime.t()}

  @doc """
  The words for the share `id` among `alike`, every share that reads as it
  does (`id` among them).
  """
  @spec made(String.t(), [share()]) :: String.t()
  def made(id, alike) when is_binary(id) and is_list(alike) do
    nth =
      alike
      |> Enum.sort_by(&{DateTime.to_unix(&1.made_at, :microsecond), &1.id})
      |> Enum.find_index(&(&1.id == id))

    "made " <> ordinal(nth + 1)
  end

  defp ordinal(1), do: "first"
  defp ordinal(2), do: "second"
  defp ordinal(3), do: "third"

  defp ordinal(nth) do
    suffix =
      cond do
        rem(nth, 100) in 11..13 -> "th"
        rem(nth, 10) == 1 -> "st"
        rem(nth, 10) == 2 -> "nd"
        rem(nth, 10) == 3 -> "rd"
        true -> "th"
      end

    "#{nth}#{suffix}"
  end
end
