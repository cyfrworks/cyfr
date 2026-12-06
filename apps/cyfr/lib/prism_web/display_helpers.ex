# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.DisplayHelpers do
  @moduledoc """
  Shared display formatting helpers for Prism LiveViews.
  """

  @doc """
  Read `key` from an atom-keyed map: a built-in tool's result, or a row
  of one. A field decoded from stored JSON keeps its string keys and is
  read with them where it is used.
  Imported into LiveViews through `PrismWeb.__using__/1`.

  A page that renders before its data has loaded reads `nil` rather than
  raising.
  """
  @spec f(map() | nil, atom()) :: term()
  def f(nil, _key), do: nil
  def f(map, key) when is_map(map) and is_atom(key), do: Map.get(map, key)

  @doc """
  A short human label for a principal id as it appears on executions, logs
  and messages: a person of `instance` (`PrismWeb.People.label/2`, with
  nobody in particular looking) or one of the server's synthetic principals —
  `system`, `_seed`, `_health_probe`, `_system_scan`, `webhook:<slug>`,
  `_tincture` — and the assistant's own reserved author, which are never
  people and read as what they are.
  """
  @spec principal_label(Prima.Instance.t(), String.t() | nil) :: String.t()
  def principal_label(_instance, nil), do: "-"
  def principal_label(_instance, "_seed"), do: "System (seed)"
  def principal_label(_instance, "_health_probe"), do: "System (health probe)"
  def principal_label(_instance, "_system_scan"), do: "System (scan)"
  def principal_label(_instance, "_tincture"), do: "Public tincture"
  def principal_label(_instance, "webhook:" <> slug), do: "Webhook " <> slug

  def principal_label(%Prima.Instance{} = instance, author) when is_binary(author) do
    cond do
      author == Prima.Author.system() -> "System"
      author == Prima.Author.agent() -> "Aqua"
      true -> PrismWeb.People.label(author, instance)
    end
  end

  # Not a principal this console names: a label, never a term's spelling.
  def principal_label(_instance, _other), do: "Unknown"

  @doc """
  Truncate a value for a table cell: at most `max` characters plus an
  ellipsis. `nil` renders as "-".
  """
  @spec truncate(term(), non_neg_integer()) :: String.t()
  def truncate(value, max)
  def truncate(nil, _max), do: "-"

  # Guard and slice in the same unit: byte_size guarding a grapheme slice
  # let multibyte text through longer than `max`. byte_slice respects
  # codepoint boundaries, so nothing is torn mid-character.
  def truncate(s, max) when is_binary(s) and byte_size(s) > max,
    do: String.byte_slice(s, 0, max) <> "…"

  def truncate(s, _max), do: to_string(s)

  @doc """
  A day as a person reads it: its date in words, `"Sun 15 Nov 2026"`. The
  one wording of a daily thread's day in the console: Aqua's panel and its
  pane name a day by it, and the store answers the date alone.
  """
  @spec day_name(Date.t()) :: String.t()
  def day_name(%Date{} = day), do: Calendar.strftime(day, "%a %-d %b %Y")

  @doc """
  A workspace thread's state as a person reads it, from the state the
  store keeps (`Aqua.workspace/2`'s `state`): the one wording of it in the
  console, which a workspace thread's cards on the daily thread and the
  panel's list share. A state it does not know reads as none.
  """
  @spec work_state(String.t() | nil) :: String.t() | nil
  def work_state("open"), do: "Working"
  def work_state("needs_you"), do: "Needs you"
  def work_state("done"), do: "Finished"
  def work_state("stopped"), do: "Stopped"
  def work_state("error"), do: "Error"
  def work_state(_state), do: nil

  @doc """
  Format a timestamp for display. `:time` gives "14:03" for inline,
  same-day surfaces; `:datetime` gives "2026-08-27 14:03 UTC". Accepts a
  `DateTime` or an ISO8601 string; nil and unparseable values pass
  through as "" and the original string respectively.
  """
  def format_time(value, style)
  def format_time(nil, _style), do: ""
  def format_time(%DateTime{} = dt, :time), do: Calendar.strftime(dt, "%H:%M")
  def format_time(%DateTime{} = dt, :datetime), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")

  def format_time(iso, style) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> format_time(dt, style)
      _ -> iso
    end
  end

  def format_time(_, _style), do: ""

  @doc """
  Format an execution reference for display. Non-binary values render via
  `inspect/1` as a defensive fallback.
  """
  def format_ref(nil), do: "-"
  def format_ref(ref) when is_binary(ref), do: ref
  def format_ref(ref), do: inspect(ref)

  @doc """
  Format a byte count for display as `Prima.Bytes.format/1` writes it
  ("1.5 GB", "2.0 MB", "512 B").

  Non-integer values render as their string form; nil renders as "-".
  """
  def format_bytes(nil), do: "-"
  def format_bytes(bytes) when is_integer(bytes), do: Prima.Bytes.format(bytes)

  def format_bytes(val), do: to_string(val)

  @doc """
  Formats integer ms to a display string like "123ms".
  """
  def format_duration("-"), do: "-"
  def format_duration(nil), do: "-"
  def format_duration(ms) when is_integer(ms), do: "#{ms}ms"
  def format_duration(ms), do: "#{ms}ms"

  @doc """
  Pretty-prints JSON strings or maps for display.
  """
  def format_json(data) when is_binary(data) do
    case Jason.decode(data) do
      {:ok, decoded} ->
        case Jason.encode(decoded, pretty: true) do
          {:ok, json} -> json
          {:error, _} -> data
        end

      _ ->
        data
    end
  end

  def format_json(data) when is_map(data) or is_list(data) do
    case Jason.encode(data, pretty: true) do
      {:ok, json} -> json
      {:error, _} -> inspect(data, pretty: true)
    end
  end

  def format_json(data), do: inspect(data, pretty: true)

  @doc """
  Returns a human-readable relative time string from an ISO8601 timestamp.

  - < 60s past: "just now"; < 60s ahead: "in a moment", so a time ahead
    never reads as past
  - < 60m: "2m ago", or "in 2m" for a time ahead
  - < 24h: "1h ago", or "in 1h"
  - < 7d: "3d ago", or "in 3d"
  - >= 7d either way: the date string directly
  """
  def relative_time(nil), do: "-"
  def relative_time("-"), do: "-"

  def relative_time(timestamp) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, dt, _} -> relative_time_from_dt(dt)
      _ -> timestamp
    end
  end

  def relative_time(%DateTime{} = dt), do: relative_time_from_dt(dt)
  def relative_time(other), do: to_string(other)

  defp relative_time_from_dt(dt) do
    now = DateTime.utc_now()
    diff = DateTime.diff(now, dt, :second)

    cond do
      diff in -59..0 and DateTime.after?(dt, now) -> "in a moment"
      abs(diff) < 60 -> "just now"
      abs(diff) >= 604_800 -> Calendar.strftime(dt, "%Y-%m-%d %H:%M")
      diff > 0 -> span(diff) <> " ago"
      true -> "in " <> span(-diff)
    end
  end

  defp span(seconds) when seconds < 3600, do: "#{div(seconds, 60)}m"
  defp span(seconds) when seconds < 86_400, do: "#{div(seconds, 3600)}h"
  defp span(seconds), do: "#{div(seconds, 86_400)}d"
end
