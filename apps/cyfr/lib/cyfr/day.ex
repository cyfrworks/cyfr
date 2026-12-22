# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Day do
  @moduledoc """
  A person's date: the date of an instant in their time zone, the
  `time_zone` of their preferences (`Aqua.Reading` stores it). `UTC` for
  a person with none stored, for a stored zone the zone database does not
  know, and for no person. Aqua's day (`Aqua.Day.today/1`), the clock
  Aqua's prompt names (`Aqua.Prompt`) and the stream of a thread's cards
  (`Cyfr.Providers.Cards`) read it here.

  ## The zone database

  Elixir knows UTC alone, and a zone's date cannot be read without its
  rules, which change with the clocks; a schedule fires while no browser is
  open. So the date is read with the `tz` package's database (Apache-2.0),
  handed to the calendar call as its argument. This module and the one
  definition of a zone (`Opus.Browser.zone?/1`) are its users: the node's
  own `:time_zone_database` is not set, so nothing else in CYFR reads
  zones by accident. Its data is what the package compiled in; none of its
  updaters is started, so nothing fetches zone data at run time. A zone it
  does not know is refused where the shell writes it (`Aqua.Reading`), and
  one stored that it cannot resolve reads as UTC.
  """

  alias Sanctum.Tenancy.Users

  @doc "The date now for `user_id`, a person of `instance`."
  @spec today(Prima.Instance.t(), String.t() | nil) :: Date.t()
  def today(instance, user_id), do: date(instance, user_id, DateTime.utc_now())

  @doc "The date `at` falls on for `user_id`, a person of `instance`."
  @spec date(Prima.Instance.t(), String.t() | nil, DateTime.t()) :: Date.t()
  def date(instance, user_id, %DateTime{} = at),
    do: (local(instance, user_id, at) || at) |> DateTime.to_date()

  @doc """
  `at` on the clock of `user_id`, a person of `instance`, in their zone,
  which the result names (`time_zone`); nil when their zone is not known,
  where `date/3` reads UTC.
  """
  @spec local(Prima.Instance.t(), String.t() | nil, DateTime.t()) :: DateTime.t() | nil
  def local(instance, user_id, %DateTime{} = at) do
    with zone when is_binary(zone) <- zone_of(instance, user_id),
         %DateTime{} = local <- in_zone(zone, at) do
      local
    else
      _unknown -> nil
    end
  end

  @doc """
  `at` on the clock of `zone`, as a browser reports its own; nil for one
  that is no zone (`Opus.Browser.zone?/1`). A time of day a page words is
  read here in the zone of the screen that shows it, which is not always
  the person's stored one: that is the last screen's they opened.
  """
  @spec in_zone(term(), DateTime.t()) :: DateTime.t() | nil
  def in_zone(zone, %DateTime{} = at) when is_binary(zone) do
    case DateTime.shift_zone(at, zone, Tz.TimeZoneDatabase) do
      {:ok, local} -> local
      {:error, _unknown} -> nil
    end
  end

  def in_zone(_zone, _at), do: nil

  @doc """
  A date and time as a person enters it (`2026-12-25T10:00`, with or
  without seconds, a space for the `T`, an offset or `Z` or none) as RFC
  3339 with its seconds and offset: one with no offset is read on the
  clock of `zone`, as a browser reports its own, or of UTC when that is
  not known; a time a clock change skips is read as the first after it,
  and one it repeats as the first. Text that reads as no date and time is
  answered as it was, for whoever checks it to refuse.
  """
  @spec stamp(String.t(), String.t() | nil) :: String.t()
  def stamp(text, zone) when is_binary(text) do
    entered = text |> String.trim() |> String.replace(~r/^(\d{4}-\d\d-\d\d) /, "\\1T")

    seconds =
      String.replace(entered, ~r/^(\d{4}-\d\d-\d\dT\d\d:\d\d)(?=Z|[+-]\d\d:\d\d|$)/, "\\1:00")

    with {:error, _no_offset} <- DateTime.from_iso8601(seconds),
         {:ok, naive} <- NaiveDateTime.from_iso8601(seconds),
         %DateTime{} = at <- zoned(naive, zone) do
      DateTime.to_iso8601(at)
    else
      {:ok, at, _offset} -> DateTime.to_iso8601(at)
      _unread -> text
    end
  end

  defp zoned(naive, zone) when is_binary(zone) do
    case DateTime.from_naive(naive, zone, Tz.TimeZoneDatabase) do
      {:ok, at} -> at
      {:ambiguous, first, _second} -> first
      {:gap, _before, after_gap} -> after_gap
      {:error, _no_zone} -> DateTime.from_naive!(naive, "Etc/UTC")
    end
  end

  defp zoned(naive, _unknown), do: DateTime.from_naive!(naive, "Etc/UTC")

  defp zone_of(instance, user_id) when is_binary(user_id) do
    with {:ok, user} <- Users.get(instance, user_id),
         zone when is_binary(zone) <- Users.prefs(user)["time_zone"] do
      zone
    else
      _none -> nil
    end
  end

  defp zone_of(_instance, _no_person), do: nil
end
