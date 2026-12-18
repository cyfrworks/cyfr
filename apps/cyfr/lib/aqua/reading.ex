# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Reading do
  @moduledoc """
  How the person reads: their time zone and language, as their own browser
  reports them when the shell connects (`PrismWeb.ShellLive`), stored as
  `time_zone` and `locale` in their preferences. A report is one write:
  each value kept when it reads as CYFR's one definition of a zone or a
  language (`Opus.Browser.zone?/1`, `language?/1`), and when any kept value
  differs from the stored one, every kept value written in one patch
  (`Sanctum.Tenancy.Users.put_prefs/2`), so nothing reads one without the
  other, and two devices that report at once leave one device's pair: a
  write is always a whole report's. The preferences are read fresh and
  only the report's own keys are patched, so the person's other
  preferences stand.

  A write that moves the zone is told to the person's screens
  (`Cyfr.Bus.ReadingChanged`), and as a reset on their athanor's daily
  cards (`Cyfr.Providers.Cards`), whose picture names the day by its
  daily thread, so each of their screens then says the day it reads:
  one person has one day everywhere, the one of the screen they opened
  last.

  The zone reads the person's day (`Aqua.Day`), and both the pages Aqua's
  browser shows (`Aqua.BrowserSetting.start/1`), exactly as reported:
  nothing is added to them. There is no setting on a screen: the person
  changes them by changing their own browser's, which takes effect at
  Aqua's browser's next start. An absent value, a person who has never
  opened a screen, is none, and Aqua's browser keeps the image's; a stored
  value that does not read is none.
  """

  alias Cyfr.Bus.ReadingChanged
  alias Sanctum.Tenancy.Users

  @keys %{"time_zone" => &Opus.Browser.zone?/1, "locale" => &Opus.Browser.language?/1}

  @doc """
  Keep the browser's report, a map that may hold `"time_zone"` and
  `"locale"`, as the person's: the values that read, all of them in one
  write when any differs from the stored one, none when none does. `:ok`
  when the store holds every value that reads, `{:error, :invalid}` when
  the report holds none that does.
  """
  @spec put(Prima.Instance.t(), String.t(), map()) :: :ok | {:error, term()}
  def put(%Prima.Instance{} = instance, user_id, report)
      when is_binary(user_id) and is_map(report) do
    kept = for {key, valid?} <- @keys, valid?.(report[key]), into: %{}, do: {key, report[key]}

    if kept == %{}, do: {:error, :invalid}, else: keep(instance, user_id, kept)
  end

  defp keep(instance, user_id, kept) do
    with {:ok, user} <- Users.get(instance, user_id) do
      stored = Users.prefs(user)

      if Enum.all?(kept, fn {key, value} -> stored[key] == value end),
        do: :ok,
        else:
          with(
            {:ok, _user} <- Users.put_prefs(instance, user, kept),
            do: moved(instance, user_id, stored, kept)
          )
    end
  end

  # A write that moved the zone is told: to the person's screens, and as
  # a reset on their athanor's daily cards, whose picture names the day by
  # its daily thread and is read again in the new zone, by every canvas
  # bound to it and by Aqua's panel. The write stands whether or not the
  # telling reached anyone.
  defp moved(instance, user_id, stored, kept) do
    with %{"time_zone" => zone} <- kept,
         false <- zone == stored["time_zone"] do
      _told =
        Cyfr.Bus.broadcast_global(
          instance,
          Cyfr.Bus.reading(user_id),
          ReadingChanged.new(user_id, zone)
        )

      _reset = daily_reset(instance, user_id)
    end

    :ok
  end

  defp daily_reset(instance, user_id) do
    with {:ok, %{id: athanor_id}} <- Sanctum.Tenancy.Athanors.get_by_owner(instance, user_id) do
      actor = Prima.Actor.in_athanor(instance, athanor_id)

      Cyfr.Bus.broadcast(
        actor,
        Cyfr.Bus.cards(actor, "daily"),
        Cyfr.Bus.Cards.new(actor, :reset, %{id: "daily"})
      )
    end
  end

  @doc "The language stored in `prefs`, a person's preferences, or nil for none."
  @spec locale(map()) :: String.t() | nil
  def locale(prefs) when is_map(prefs) do
    locale = prefs["locale"]
    if Opus.Browser.language?(locale), do: locale
  end
end
