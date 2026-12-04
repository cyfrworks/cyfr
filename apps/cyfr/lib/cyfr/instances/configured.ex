# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.Configured do
  @moduledoc """
  The ordinary release's resolver (`Cyfr.Instances.Resolver`): one CYFR,
  the one its environment describes (`Cyfr.RuntimeConfig.instance_description/0`).

    * `boot/0` and `held/0` answer that description.
    * `ready?/0` is true while that CYFR has a live opening.
    * `acquire/1` answers its live opening on the loopback listener
      whatever the host, since that listener is the machine's own and its
      host decides nothing; on the tunnel while its link is on; and on the
      proxy listener when the request's host is its browser address's
      host. Any other route is `:unknown`. A route it serves answers
      `:closing` while the opening closes and `:unavailable` while no
      opening is live, between a lost lease and the next opening.

  Choosing the CYFR discharges no other check: the tunnel's own checks and
  every plug after the choice run as before.
  """

  @behaviour Cyfr.Instances.Resolver

  alias Cyfr.Instances.{Description, Route}

  @impl true
  def boot, do: [Cyfr.RuntimeConfig.instance_description()]

  @impl true
  def held, do: [Cyfr.RuntimeConfig.instance_description()]

  @impl true
  def ready?, do: Cyfr.Instances.open_instances() != []

  @impl true
  def acquire(%Route{} = route) do
    description = Cyfr.RuntimeConfig.instance_description()
    if serves?(route, description), do: live(description.id), else: {:error, :unknown}
  end

  defp serves?(%Route{entry: :loopback}, _description), do: true
  defp serves?(%Route{entry: :tunnel}, %Description{link: link}), do: link != :off

  defp serves?(%Route{entry: :proxy, host: host}, description),
    do: host != "" and host == Description.browser_host(description)

  defp live(id) do
    case Cyfr.Instances.fetch(id) do
      {:ok, instance} ->
        case Cyfr.Instances.Gate.state(instance) do
          :open -> {:ok, instance}
          :closing -> {:error, :closing}
          _ended -> {:error, :unavailable}
        end

      :error ->
        {:error, :unavailable}
    end
  end
end
