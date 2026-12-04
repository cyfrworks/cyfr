# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.OpenerTest do
  @moduledoc """
  How a hosted CYFR opens (`Enterprise.Hosting.Opener`): concurrent
  requests to a closed CYFR join one opening; a refused opening answers
  unavailable and is logged once a minute with nothing of its keys; the
  core never opens a hosted CYFR again by itself (the Waker's tests).
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Cyfr.Bus.InstanceEvent
  alias Cyfr.Instances.Gate
  alias Enterprise.Hosting.{Index, Layout, Opener, Resolver, Row}
  alias Enterprise.Test.{Hosted, Hosting}

  @moduletag :capture_log

  setup do
    Hosting.start!()
    :ok
  end

  test "twenty concurrent requests to a closed CYFR's address open it once, and all twenty " <>
         "are served by that opening" do
    row = Hosted.closed!("alpha")
    :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
    id = row.id

    served =
      1..20
      |> Enum.map(fn _request ->
        Task.async(fn ->
          {:ok, instance} = Resolver.acquire(Hosting.route("alpha"))
          {:ok, ticket} = Gate.admit(instance, :request)

          try do
            {instance, Hosted.meta(instance, Arca.Instance.instance_key())}
          after
            Gate.release(ticket)
          end
        end)
      end)
      |> Task.await_many(60_000)

    assert [{%Prima.Instance{id: ^id} = opening, ^id}] = Enum.uniq(served)
    assert length(served) == 20

    assert_receive %InstanceEvent{kind: :opened, instance: ^opening}
    refute_received %InstanceEvent{kind: :opened, instance: %Prima.Instance{id: ^id}}
    assert {:ok, %Row{state: :open}} = Index.fetch(id)
  end

  test "a refused opening answers :unavailable, logged once a minute and naming no key" do
    row = Hosted.closed!("alpha")
    # A ring whose primary names none of its keys: the description is
    # refused, and the key it holds is never printed.
    key = :crypto.strong_rand_bytes(32)
    ring = Jason.encode!(%{"primary" => "missing", "keys" => %{"k" => Base.encode64(key)}})
    File.write!(Path.join(Layout.places(row.id).secrets, "keyring.json"), ring)

    log =
      capture_log(fn ->
        assert Opener.open(row.id) == {:error, :unavailable}
        assert Resolver.acquire(Hosting.route("alpha")) == {:error, :unavailable}
      end)

    assert [_one] = Regex.scan(~r/the hosted CYFR #{row.id} could not be opened/, log)
    refute log =~ Base.encode64(key)
    refute log =~ Base.encode16(key, case: :lower)
    assert Cyfr.Instances.fetch(row.id) == :error
    assert {:ok, %Row{state: :closed}} = Index.fetch(row.id)
  end

  test "an id the index has not is :unknown" do
    assert Opener.open(Prima.Instance.new_id()) == {:error, :unknown}
  end
end
