# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Day do
  @moduledoc """
  The person's day, and the daily thread that holds it.

  The day is the person's own: the date now in their time zone, which the
  browser reports when the shell connects and the shell stores as
  `time_zone` in their preferences, with their language, when either
  differs from what is stored (`Aqua.Reading`, `PrismWeb.ShellLive`). `UTC`
  until one arrives, and for a stored zone the zone database does not
  know; the date is read in `Cyfr.Day`, which alone of the two reads the
  zone database. `today/1` reads that preference for the day, and `stored_zone/1` for
  Aqua's browser, which reads pages in it (`Aqua.BrowserSetting.start/1`).

  The current daily thread is the one whose `day` is that date, made if
  none exists (`Arca.ThreadStorage.daily/2`); nothing else about the day is
  stored. A message joins the current daily thread when it is accepted,
  and a delivery (a schedule's fire) the one current when it is delivered,
  so a changed zone takes effect at the next of either, never before and
  never later: that one joins the daily thread of the date in the new
  zone, made or used again. No daily thread is renamed, moved or merged,
  and a turn that crosses midnight ends on the daily thread it began on.

  Every screen of the person says that one day, and is told when it may
  have moved (`tell/1`): by a move of the zone (`Aqua.Reading`), and at
  midnight, which writes nothing, by the first of their screens to see the
  date move (`PrismWeb.AquaPanelLive`).
  """

  alias Sanctum.Context

  @utc "UTC"

  @doc "The zone a person with no stored one, or an unknown one, has: `UTC`."
  @spec default_zone() :: String.t()
  def default_zone, do: @utc

  @doc """
  Whether `zone` is a zone the day can be read in: CYFR's one definition
  of a zone, which Aqua's browser holds too (`Opus.Browser.zone?/1`).
  """
  @spec zone?(term()) :: boolean()
  defdelegate zone?(zone), to: Opus.Browser

  @doc """
  The zone stored in `prefs`, a person's preferences, when the day can be
  read in it, or nil for none: a person with no zone stored has the
  image's for Aqua's browser.
  """
  @spec stored_zone(map()) :: String.t() | nil
  def stored_zone(prefs) when is_map(prefs) do
    zone = prefs["time_zone"]
    if zone?(zone), do: zone
  end

  @doc "The date now in the context's person's stored zone."
  @spec today(Context.t()) :: Date.t()
  def today(%Context{instance: instance, user_id: user_id}),
    do: Cyfr.Day.today(instance, user_id)

  @doc """
  The current daily thread of the context's athanor: the one of `today/1`'s
  date, made if none exists.
  """
  @spec current(Context.t()) :: {:ok, map()} | {:error, term()}
  def current(%Context{} = ctx),
    do: Arca.ThreadStorage.daily(Context.actor(ctx), today(ctx))

  @doc """
  Tell every screen of the context's person that their day may have
  moved: a reset on the daily cards of their own athanor
  (`Cyfr.Providers.Cards`), whose picture names the day by its daily
  thread and is read again by every canvas bound to it and by Aqua's panel
  on each of their screens. It reads and writes nothing; a person who owns
  no athanor is told nothing.
  """
  @spec tell(Context.t()) :: :ok
  def tell(%Context{instance: instance, user_id: user_id}), do: tell(instance, user_id)

  @doc "`tell/1` for `user_id`, a person of `instance`."
  @spec tell(Prima.Instance.t(), String.t()) :: :ok
  def tell(%Prima.Instance{} = instance, user_id) when is_binary(user_id) do
    with {:ok, %{id: athanor_id}} <- Sanctum.Tenancy.Athanors.get_by_owner(instance, user_id) do
      actor = Prima.Actor.in_athanor(instance, athanor_id)

      Cyfr.Bus.broadcast(
        actor,
        Cyfr.Bus.cards(actor, "daily"),
        Cyfr.Bus.Cards.new(actor, :reset, %{id: "daily"})
      )
    end

    :ok
  end
end
