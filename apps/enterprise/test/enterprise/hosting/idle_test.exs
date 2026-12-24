# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.IdleTest do
  @moduledoc """
  The idle closer (`Enterprise.Hosting.Idle`): a hosted CYFR no request or
  socket has reached for 15 minutes is closed, its periodic writers'
  ticks notwithstanding; one with a socket held is not looked at, and one
  holding work answers its close `:busy` and stays open.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Instances.Gate
  alias Enterprise.Hosting.{Idle, Index, Row}
  alias Enterprise.Test.{Hosted, Hosting}

  @moduletag :capture_log

  @idle_ms 15 * 60_000

  setup do
    Hosting.start!()
    :ok
  end

  test "an idle CYFR whose writers tick is closed after its idle time; one with a socket " <>
         "held, or holding work, is not" do
    :ok = Index.subscribe()
    ticking = Hosted.opened!("alpha")
    connected = Hosted.opened!("beta")
    working = Hosted.opened!("gamma")

    # Alpha's periodic writers: ticks, each a work ticket taken and
    # returned, none out when the closer looks.
    ticker = ticker(ticking)
    for _tick <- 1..3, do: tick!(ticker)

    # Beta's socket, admitted at the proxy's upgrade and held.
    socket = socket!("beta")
    assert Gate.idle_since(connected) == nil

    # Gamma's work under way: a ticket of its own, held.
    worker = holding(working)

    # Before the idle time nothing is closed.
    assert Idle.sweep(System.monotonic_time(:millisecond) + @idle_ms - 60_000) == []

    tick!(ticker)
    swept = Idle.sweep(System.monotonic_time(:millisecond) + @idle_ms)

    assert Enum.sort(Enum.map(swept, &elem(&1, 0))) == Enum.sort([ticking.id, working.id])

    assert {:ok, %DateTime{} = wake_at} = List.keyfind(swept, ticking.id, 0) |> elem(1)
    assert List.keyfind(swept, working.id, 0) == {working.id, {:error, :busy}}

    id = ticking.id

    assert_receive {Index, :changed, %Row{id: ^id, state: :closed, wake_at: ^wake_at}}, 10_000
    assert Cyfr.Instances.fetch(ticking.id) == :error
    assert Cyfr.Instances.fetch(connected.id) == {:ok, connected}
    assert Cyfr.Instances.fetch(working.id) == {:ok, working}
    assert {:ok, %Row{state: :open}} = Index.fetch(working.id)
    assert {:ok, %Row{state: :open}} = Index.fetch(connected.id)

    for pid <- [socket, worker], do: Process.exit(pid, :kill)
  end

  # A process taking and returning work tickets of `instance` on demand,
  # as a periodic writer's tick does.
  defp ticker(instance) do
    pid =
      spawn_link(fn ->
        Stream.repeatedly(fn ->
          receive do
            {:tick, from} ->
              {:ok, ticket} = Gate.admit(instance)
              :ok = Gate.release(ticket)
              send(from, :ticked)
          end
        end)
        |> Stream.run()
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp tick!(ticker) do
    send(ticker, {:tick, self()})
    assert_receive :ticked, 5_000
  end

  # A process holding a work ticket of `instance` until it is killed.
  defp holding(instance) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:held, Gate.admit(instance)})
        receive do: (:never -> :ok)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:held, {:ok, _ticket}}, 5_000
    pid
  end

  # A socket's connect at `label`'s address as the proxy listener's upgrade
  # carries it, its process held.
  defp socket!(label) do
    test = self()

    info = %{
      peer_data: %{address: {127, 0, 0, 1}, port: 50_000, ssl_cert: nil},
      x_headers: [{"x-cyfr-ingress", "proxy"}],
      uri: URI.parse("https://#{label}.hosting.test/live/websocket")
    }

    pid =
      spawn(fn ->
        send(test, {:connected, CyfrWeb.Ingress.admit_connect(info)})
        receive do: (:never -> :ok)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:connected, {:ok, %Prima.Instance{}}}, 5_000
    pid
  end

  test "an opening whose owner was killed outright is closed and due within a tick" do
    :ok = Index.subscribe()
    killed = Hosted.opened!("alpha")
    id = killed.id
    {:ok, owner, _footprint} = Cyfr.Instances.Registry.lookup({:owner, id})
    ref = Process.monitor(owner)
    :ok = Hosting.stop_opening!(owner, fn -> Process.exit(owner, :kill) end)
    assert_receive {:DOWN, ^ref, :process, ^owner, :killed}, 5_000

    Prima.Test.Wait.wait_until(
      fn -> Cyfr.Instances.fetch(id) == :error end,
      10_000,
      "the killed owner's opening gone"
    )

    # No `:closed` was published: the row still says open.
    assert {:ok, %Row{state: :open}} = Index.fetch(id)

    before = DateTime.utc_now()
    assert Idle.sweep(System.monotonic_time(:millisecond)) == []

    assert_receive {Index, :changed, %Row{id: ^id, state: :closed, wake_at: %DateTime{} = due}},
                   5_000

    assert DateTime.compare(due, before) != :lt
    assert DateTime.compare(due, DateTime.utc_now()) != :gt
  end
end
