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
      test = self()

      # Recovery held at its first row until the test has asked.
      :ok =
        Hosting.step!(:recover_row, fn _step ->
          send(test, {:recovering, self()})
          receive do: (:go -> :ok)
        end)

      :ok = Hosting.restart!()
      assert_receive {:recovering, recovery}, 5_000
      refute Index.recovered?(a.id)
      assert Cyfr.Instances.fetch(a.id) == {:ok, a}
      assert Resolver.acquire(Hosting.route("alpha")) == {:error, :unavailable}

      send(recovery, :go)
      Prima.Test.Wait.wait_until(fn -> Index.recovered?(a.id) end, 5_000, "A recovered")
      assert {:ok, ^a} = Resolver.acquire(Hosting.route("alpha"))
      assert Resolver.ready?()

      :ok = stop_supervised!(Enterprise.Hosting.Supervisor)
      refute Index.ready?()
      refute Resolver.ready?()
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

    # The machine's backup, update and restore read `held/0` and show its
    # raise as their refusal: the sentence names the CYFR, its secrets
    # folder and what to do, says nothing was changed, and holds no value.
    test "raises for a failed row whose keyring does not read, naming the CYFR and what to do" do
      held = Hosted.closed!("alpha")
      broken = Hosted.closed!("beta")
      {:ok, _row} = Index.transition(broken.id, :failed)
      secrets = Layout.places(broken.id).secrets
      File.write!(Path.join(secrets, "keyring.json"), "{\"primary\": \"k\"}")

      message = assert_raise(RuntimeError, fn -> Resolver.held() end).message

      assert message ==
               "The hosted CYFR #{broken.id}'s secrets at #{secrets} do not read " <>
                 "(keyring: The CYFR's secrets/keyring.json holds no keyring: " <>
                 keyring_sentence("{\"primary\": \"k\"}") <>
                 "), so this machine's CYFRs cannot be listed for a backup, an update or a " <>
                 "restore; nothing was changed. Put that folder back from a backup, or remove " <>
                 "the CYFR with Enterprise.Hosting.Operator.remove(\"#{broken.id}\") while the " <>
                 "stack runs, then run this again."

      # No key of the CYFR it reads beside is in it.
      {:ok, %{keyring: %{keys: keys}}} = Layout.read_secrets(held.id)
      for {_label, key} <- keys, do: refute(message =~ Base.encode64(key))
    end
  end

  defp keyring_sentence(json) do
    {:error, sentence} = Cyfr.RuntimeConfig.crypto_keyring_json(json)
    sentence
  end

  defp athanors(instance, id) do
    case Arca.Athanors.get(Prima.Actor.system(instance), id) do
      {:ok, _row} -> 1
      {:error, :not_found} -> 0
    end
  end
end
