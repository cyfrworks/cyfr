# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.LinkTest do
  @moduledoc """
  The link's device list (`Sanctum.Link`): who a tunnel peer reaches as,
  the requests it keeps, the control channel's messages as
  `tests/fixtures/link.json` pins them, and an installation's removal.
  """

  use ExUnit.Case, async: false

  alias Sanctum.Link

  @vectors Path.expand("../../../../tests/fixtures/link.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Link.changed_all()
    on_exit(fn -> Link.changed_all() end)
    :ok
  end

  defp key, do: :crypto.strong_rand_bytes(32)
  defp hex(key), do: Base.encode16(key, case: :lower)

  defp person do
    {:ok, %{id: user_id}} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|link-#{System.unique_integer([:positive])}",
        provider: "github"
      })

    {user_id, Sanctum.Test.People.athanor!(user_id).id}
  end

  defp actor(athanor_id), do: Prima.Actor.in_athanor(athanor_id)

  describe "the request and its code" do
    test "each request names its key, and its code and check are the vectors'" do
      assert @vectors["requests"] != [] and @vectors["names"] != []

      for %{"key" => key, "request" => request, "code" => code, "check" => check} <-
            @vectors["requests"] do
        assert Link.request(key) == request
        assert Link.request_key(request) == {:ok, key}
        assert Link.code(key) == %{code: code, check: check}
      end

      for %{"text" => text, "why" => why} <- @vectors["request_refusals"],
          do: assert(Link.request_key(text) == :error, why)
    end
  end

  describe "reach" do
    test "a key is provisional while no person is set up, and refused once one is" do
      peer = hex(key())
      assert Link.reach(peer) == :provisional
      assert Link.admit(peer)

      _person = person()
      Link.changed_all()

      assert Link.reach(peer) == :refused
      refute Link.admit(peer)
      assert Link.reach(nil) == :refused
      assert Link.reach("not a key") == :refused
    end

    test "an install row's key stands, through that row, and no other key does" do
      {user_id, athanor_id} = person()
      key = key()

      assert {:ok, row} =
               Arca.PairedClients.record_install(actor(athanor_id), %{
                 user_id: user_id,
                 tunnel_key: key
               })

      assert row.source_kind == "install" and row.source_id == hex(key) and
               row.standing == "active"

      assert Link.reach(hex(key)) == {:standing, row.id}
      assert Link.via(:tunnel, hex(key)) == row.id
      assert Link.via(:tunnel, hex(key())) == :none
      assert Link.via(:loopback, hex(key)) == nil

      # One active row holds a key on this server, whoever's.
      {other, other_athanor} = person()

      assert Arca.PairedClients.record_install(actor(other_athanor), %{
               user_id: other,
               tunnel_key: key
             }) == {:error, :conflict}
    end
  end

  describe "pending requests" do
    test "a refused key is kept, and its code resolves to it once" do
      _person = person()
      peer = hex(key())
      refute Link.admit(peer)
      :sys.get_state(Link)

      assert Link.resolve(Link.code(peer).code) == {:ok, peer}
      assert Link.resolve(String.upcase(Link.code(peer).code)) == {:ok, peer}
      assert Link.resolve("0000000000000000") == {:error, :no_match}
      assert Link.resolve("not a code") == {:error, :no_match}
    end

    test "a code two pending keys share resolves to neither, and drops both" do
      _person = person()
      [a, b] = [hex(key()), hex(key())]
      refute Link.admit(a)
      refute Link.admit(b)
      :sys.get_state(Link)

      # No two keys' digests share a code in practice: the two kept
      # requests are given one, as the server keeps a request's code.
      :sys.replace_state(Link, fn state ->
        update_in(state.pending, fn pending ->
          Map.new(pending, fn
            {peer, {at, order, _code}} when peer in [a, b] ->
              {peer, {at, order, "00000000000000aa"}}

            other ->
              other
          end)
        end)
      end)

      assert Link.resolve("00000000000000aa") == {:error, :ambiguous}
      assert Link.resolve(Link.code(a).code) == {:error, :no_match}
      assert Link.resolve(Link.code(b).code) == {:error, :no_match}
    end

    test "at most 32 are kept, the least recently asked replaced first" do
      _person = person()
      [first | rest] = for _ <- 1..33, do: hex(key())
      refute Link.admit(first)
      for peer <- rest, do: refute(Link.admit(peer))
      :sys.get_state(Link)

      assert Link.resolve(Link.code(first).code) == {:error, :no_match}
      assert Link.resolve(Link.code(List.last(rest)).code) == {:ok, List.last(rest)}
    end
  end

  describe "the control channel's messages" do
    test "every service message decodes, and every refusal is no message" do
      for %{"from" => "service", "message" => message, "why" => why} <- @vectors["messages"],
          do:
            assert(
              CyfrWeb.Ingress.LinkControl.decode(Jason.encode!(message)) == {:ok, message},
              why
            )

      # No service message but these three, each with exactly its fields.
      key = hd(@vectors["names"])["public"]

      for text <- [
            ~s({"type": "answer", "key": "#{key}", "admit": true}),
            ~s({"type": "drop", "key": "#{key}"}),
            ~s({"type": "admit", "key": "#{String.upcase(key)}"}),
            ~s({"type": "admit", "key": "#{key}", "why": "x"}),
            ~s({"type": "peers", "keys": ["#{key}"], "paths": []}),
            ~s({"type": "peers", "keys": ["#{key}"], "paths": ["lan"]}),
            ~s({"type": "link"}),
            ~s([{"type": "admit", "key": "#{key}"}]),
            ""
          ],
          do: assert(CyfrWeb.Ingress.LinkControl.decode(text) == :error, text)

      assert @vectors["control"] == %{
               "path" => "/link/control",
               "protocol" => "cyfr-link-control/v1",
               "secret_header" => "x-cyfr-link-secret",
               "peer_header" => "x-cyfr-link-peer"
             }
    end

    test "the endpoint's answers and drops are the vectors' messages" do
      for %{"from" => "endpoint", "message" => message} <- @vectors["messages"] do
        encoded =
          case message do
            %{"type" => "answer", "key" => key, "admit" => admit} ->
              %{"type" => "answer", "key" => key, "admit" => admit}

            %{"type" => "drop", "key" => key} ->
              %{"type" => "drop", "key" => key}
          end

        assert Jason.decode!(Jason.encode!(encoded)) == message
      end
    end
  end

  describe "the memo" do
    test "keeps no refused key: keys asked and refused leave its size as it was" do
      Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 60_000)
      _person = person()
      size = :ets.info(Sanctum.Link.Memo, :size)

      for _ <- 1..50, do: refute(Link.admit(hex(key())))

      assert :ets.info(Sanctum.Link.Memo, :size) == size
    end
  end

  describe "a tracked socket" do
    test "tracked after its peer stopped standing, is ended at once, and the link service " <>
           "told to drop the peer" do
      _person = person()
      peer = hex(key())
      {:ok, _owner} = Registry.register(Sanctum.Link.Channels, :control, nil)
      test = self()

      socket =
        spawn(fn ->
          :ok = Link.track(peer, self())
          send(test, :still_open)
          receive do: (:never -> :ok)
        end)

      ref = Process.monitor(socket)

      assert_receive {:DOWN, ^ref, :process, ^socket, :killed}
      refute_received :still_open
      assert_received {:link_drop, ^peer}
    end
  end

  describe "the link" do
    test "is the newest open channel's, kept through an older one's close, and none once " <>
           "every channel has ended, a killed one included" do
      assert Link.link() == nil

      first = channel!("cyfr://link/1/4000/first")
      assert Link.link() == "cyfr://link/1/4000/first"
      second = channel!("cyfr://link/1/4000/second")
      assert Link.link() == "cyfr://link/1/4000/second"

      ended!(first, fn -> send(first, :close) end)
      assert Link.link() == "cyfr://link/1/4000/second"

      ended!(second, fn -> Process.exit(second, :kill) end)
      assert Link.link() == nil
    end
  end

  # A control channel that received `text`, open until it is told to close
  # and ended with the test at the latest.
  defp channel!(text) do
    test = self()

    pid =
      spawn(fn ->
        :ok = Link.channel_open(text)
        send(test, {:opened, self()})
        receive do: (:close -> :ok)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:opened, ^pid}
    pid
  end

  defp ended!(pid, ending) do
    ref = Process.monitor(pid)
    ending.()
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
  end

  describe "the control channel's peers" do
    test "a change of every standing drops a peer the link service reported, though it " <>
           "holds no socket here" do
      {user_id, athanor_id} = person()
      key = key()

      {:ok, row} =
        Arca.PairedClients.record_install(actor(athanor_id), %{user_id: user_id, tunnel_key: key})

      {:ok, _owner} = Registry.register(Sanctum.Link.Channels, :control, nil)
      :ok = Link.reconcile([hex(key)])
      refute_received {:link_drop, _peer}

      {:ok, _removed} = Arca.PairedClients.remove(actor(athanor_id), row.id)
      :ok = Link.changed_all()

      peer = hex(key)
      assert_received {:link_drop, ^peer}
    end

    test "a provisional peer is kept while no person is set up, and dropped once one is" do
      peer = hex(key())
      {:ok, _owner} = Registry.register(Sanctum.Link.Channels, :control, nil)

      :ok = Link.reconcile([peer])
      refute_received {:link_drop, ^peer}

      _person = person()
      Link.changed_all()
      :ok = Link.reconcile([peer])
      assert_received {:link_drop, ^peer}
    end
  end

  describe "removing an installation" do
    test "ends its sessions and its sockets, and its key no longer stands" do
      {user_id, athanor_id} = person()
      key = key()
      peer = hex(key)

      {:ok, row} =
        Arca.PairedClients.record_install(actor(athanor_id), %{user_id: user_id, tunnel_key: key})

      socket =
        spawn(fn ->
          Link.track(peer, self())
          receive do: (:never -> :ok)
        end)

      ref = Process.monitor(socket)
      {:ok, _owner} = Registry.register(Sanctum.Link.Channels, :control, nil)

      assert {:ok, removed} = Arca.PairedClients.remove(actor(athanor_id), row.id)
      assert removed.standing == "removed"
      :ok = Link.changed([peer])

      assert_receive {:DOWN, ^ref, :process, ^socket, :killed}
      assert_receive {:link_drop, ^peer}
      assert Link.reach(peer) == :refused

      # A removed key stays off until it is allowed again.
      assert Arca.PairedClients.record_install(actor(athanor_id), %{
               user_id: user_id,
               tunnel_key: key
             }) == {:error, :removed}
    end
  end
end
