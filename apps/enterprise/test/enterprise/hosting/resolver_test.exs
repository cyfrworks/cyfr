# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.ResolverTest do
  @moduledoc """
  Which hosted CYFR a route reaches (`Enterprise.Hosting.Resolver`): a
  proxy route's host reaches the one CYFR whose address it is and never
  another, two CYFRs holding identical local ids; the loopback and tunnel
  entries reach none; a row an operator or a failure holds, or one not
  yet recovered, is unavailable; and `held/0`, read cold from the index's
  file.
  """

  # The tree, the resolver and the openings are the BEAM's.
  use ExUnit.Case, async: false

  alias Cyfr.Instances.{Gate, Route}
  alias Enterprise.Hosting.{Index, Layout, Resolver}
  alias Enterprise.Test.{Hosted, Hosting}

  @moduletag :capture_log

  defmodule Operations do
    @moduledoc false
    # The operations' recovery, standing in: it holds a start's recovery
    # at its first row until the case lets it go.
    def recover(_row) do
      send(:persistent_term.get({__MODULE__, :case}), {:holding, self()})

      receive do
        :go -> :ok
      end
    end
  end

  setup do
    Hosting.start!()
    :ok
  end

  describe "a proxy route's host" do
    test "reaches its own CYFR and never the other, with identical local ids in both" do
      a = Hosted.opened!("alpha")
      b = Hosted.opened!("beta")

      # The same seeded athanor and the same key in both files, each with
      # a value of its own CYFR.
      athanor = Sanctum.TestContext.athanor_id()
      assert athanors(a, athanor) == 1 and athanors(b, athanor) == 1
      :ok = Hosted.put_meta!(a, "resolver_probe", "of alpha")
      :ok = Hosted.put_meta!(b, "resolver_probe", "of beta")

      for host <- [
            "alpha.hosting.test",
            "ALPHA.Hosting.Test",
            "alpha.hosting.test:8443",
            "alpha.hosting.test."
          ] do
        assert {:ok, ^a} = Resolver.acquire(Route.new(:proxy, host))
      end

      assert {:ok, ^b} = Resolver.acquire(Hosting.route("beta"))
      assert {:ok, reached} = Resolver.acquire(Hosting.route("alpha"))
      assert Hosted.meta(reached, "resolver_probe") == "of alpha"
      assert {:ok, reached} = Resolver.acquire(Hosting.route("beta"))
      assert Hosted.meta(reached, "resolver_probe") == "of beta"

      # A host no row holds, one that holds a CYFR's host inside it, and a
      # malformed one reach nothing.
      for host <- [
            "gamma.hosting.test",
            "alpha.hosting.test.beta.hosting.test",
            "hosting.test",
            "alpha..hosting.test",
            ""
          ] do
        assert Resolver.acquire(Route.new(:proxy, host)) == {:error, :unknown}
      end
    end

    test "of a closed CYFR opens that CYFR alone, under a new activation" do
      a = Hosted.opened!("alpha")
      b = Hosted.opened!("beta")

      assert {:ok, _wake_at} =
               Cyfr.Instances.close(a.id, :operator, Enterprise.Hosting.Idle.persist(a.id))

      assert Cyfr.Instances.fetch(a.id) == :error

      assert {:ok, %Prima.Instance{id: id} = next} = Resolver.acquire(Hosting.route("alpha"))
      assert id == a.id
      refute next.activation == a.activation
      assert Cyfr.Instances.fetch(b.id) == {:ok, b}
      assert Hosted.meta(next, Arca.Instance.instance_key()) == a.id
    end

    test "of a closing CYFR answers :closing" do
      a = Hosted.opened!("alpha")
      assert {:ok, 0} = Gate.begin_close(a)
      assert Resolver.acquire(Hosting.route("alpha")) == {:error, :closing}
      :ok = Gate.reopen(a)
      assert {:ok, ^a} = Resolver.acquire(Hosting.route("alpha"))
    end
  end

  test "the loopback and tunnel entries reach no hosted CYFR, open or closed" do
    a = Hosted.opened!("alpha")
    _closed = Hosted.closed!("beta")

    for label <- ["alpha", "beta"], entry <- [:loopback, :tunnel] do
      assert Resolver.acquire(Route.new(entry, label <> ".hosting.test", "peer")) ==
               {:error, :unknown}
    end

    assert Cyfr.Instances.fetch(a.id) == {:ok, a}
    assert Cyfr.Instances.open_instances() |> Enum.map(& &1.id) |> Enum.member?(a.id)
  end

  describe "is unavailable" do
    test "for a row creating, removing or failed, a live one too, and opens none of them" do
      _creating = Hosted.creating!("alpha")
      # A removal of an open CYFR, before its close: it serves no request.
      removing = Hosted.opened!("beta")

      {:ok, _row} =
        Index.transition(removing.id, :removing, operation: Hosted.removal(removing.id))

      failed = Hosted.closed!("gamma")
      {:ok, _row} = Index.transition(failed.id, :failed)

      for label <- ["alpha", "beta", "gamma"] do
        assert Resolver.acquire(Hosting.route(label)) == {:error, :unavailable}
      end

      assert Cyfr.Instances.fetch(removing.id) == {:ok, removing}
      assert Cyfr.Instances.fetch(failed.id) == :error
    end

    test "for a row not yet recovered at this start, its opening live too, and before the " <>
           "index has loaded" do
      a = Hosted.opened!("alpha")

      # Rows are recovered in their ids' order: one being made, first of
      # all, holds the recovery before it reaches A's.
      manifest = %{"kind" => "create", "places" => %{}, "started_at" => "2026-12-03T00:00:00Z"}

      {:ok, _row} =
        Index.insert_creating(String.duplicate("a", 16), "https://first.hosting.test", manifest)

      Prima.Test.Env.put_app_env(:enterprise, :operations, Operations)
      Prima.Test.Env.put_persistent_term({Operations, :case}, self())

      :ok = Hosting.restart!()
      assert_receive {:holding, recovery}, 5_000
      refute Index.recovered?(a.id)
      assert Cyfr.Instances.fetch(a.id) == {:ok, a}
      assert Resolver.acquire(Hosting.route("alpha")) == {:error, :unavailable}

      send(recovery, :go)
      Prima.Test.Wait.wait_until(fn -> Index.recovered?(a.id) end, 5_000, "A recovered")
      assert {:ok, ^a} = Resolver.acquire(Hosting.route("alpha"))

      :ok = stop_supervised!(Enterprise.Hosting.Supervisor)
      refute Index.ready?()
      assert Resolver.acquire(Hosting.route("alpha")) == {:error, :unavailable}
    end
  end

  describe "held/0" do
    test "names every row's CYFR whose file must exist, read cold from the index's file" do
      a = Hosted.closed!("alpha")
      b = Hosted.opened!("beta")
      _creating = Hosted.creating!("gamma")
      gone = Hosted.closed!("delta")
      {:ok, _row} = Index.transition(gone.id, :removing, operation: Hosted.removal(gone.id))
      File.rm!(Layout.places(gone.id).database)

      held = Resolver.held()
      assert Enum.map(held, & &1.id) == Enum.sort([a.id, b.id])

      for description <- held do
        {:ok, row} = Index.fetch(description.id)
        assert {:ok, description} == Layout.description(row)
      end
    end

    test "raises naming a row whose file is missing, and answers nothing with no index file",
         %{} do
      lost = Hosted.closed!("alpha")
      File.rm!(Layout.places(lost.id).database)

      assert_raise RuntimeError, ~r/#{lost.id}/, fn -> Resolver.held() end

      Prima.Test.Env.put_app_env(:cyfr, :host_state_path, Path.join(Layout.data_root(), "none"))
      assert Resolver.held() == []
    end
  end

  defp athanors(instance, id) do
    Arca.Instance.bind(instance, fn ->
      %{rows: [[count]]} = Arca.Repo.query!("SELECT count(*) FROM athanors WHERE id = ?1", [id])
      count
    end)
  end
end
