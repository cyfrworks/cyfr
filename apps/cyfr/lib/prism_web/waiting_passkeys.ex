# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.WaitingPasskeys do
  @moduledoc """
  The passkeys browsers offered for the person's account and that wait for
  a device of theirs to add them (`pairing.waiting`), for a view that shows
  them: the dock's notice (`PrismWeb.ShellLive.Waiting`) and Settings'
  Devices page. A view subscribes
  as it connects and reads again at each `%Cyfr.Bus.Notify{kind:
  :passkey_waiting}`, at `:waiting_passkeys`, sent to it as the oldest one
  read expires, and as a session of the person's begins.
  """

  alias Sanctum.Context

  @spec subscribe(Context.t()) :: :ok | {:error, term()}
  def subscribe(%Context{athanor_id: athanor_id} = ctx) when is_binary(athanor_id) do
    actor = Context.actor(ctx)
    Cyfr.Bus.subscribe(actor, Cyfr.Bus.notify(actor))
  end

  def subscribe(_ctx), do: :ok

  @doc "The passkeys waiting now, oldest first, or the refusal's sentence."
  @spec read(Context.t()) :: {:ok, [map()]} | {:error, String.t()}
  def read(%Context{} = ctx) do
    case PrismWeb.Ops.call_tool(ctx, "pairing.waiting", %{}) do
      {:ok, %{waiting: waiting}} ->
        expire(waiting)
        {:ok, waiting}

      {:error, reason} ->
        {:error, PrismWeb.Ops.error_message(reason)}
    end
  end

  defp expire([%{asked_at: asked_at} | _]) do
    {:ok, asked_at, _offset} = DateTime.from_iso8601(asked_at)
    ends = DateTime.add(asked_at, Prima.SignIn.lifetime_ms(), :millisecond)
    left = max(DateTime.diff(ends, DateTime.utc_now(), :millisecond), 0)
    Process.send_after(self(), :waiting_passkeys, left + 1_000)
  end

  defp expire([]), do: :ok
end
