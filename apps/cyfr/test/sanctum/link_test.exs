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
    Link.changed_all(instance())
    on_exit(fn -> Link.changed_all(instance()) end)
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

    # Admitted by the door, as every person an admission makes is: an
    # installation stands only while the door admits its person.
    Sanctum.Test.People.admit!(user_id)
    {user_id, Sanctum.Test.People.athanor!(user_id).id}
  end

  defp actor(athanor_id), do: Arca.Test.Actor.in_athanor(athanor_id)
  defp instance, do: Arca.Test.SuiteBoot.instance()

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
      assert Link.reach(instance(), peer) == :provisional
      assert Link.admit(instance(), peer)

      _person = person()
      Link.changed_all(instance())

      assert Link.reach(instance(), peer) == :refused
      refute Link.admit(instance(), peer)
      assert Link.reach(instance(), nil) == :refused
      assert Link.reach(instance(), "not a key") == :refused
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

      assert Link.reach(instance(), hex(key)) == {:standing, row.id}
      assert Link.via(instance(), :tunnel, hex(key)) == row.id
      assert Link.via(instance(), :tunnel, hex(key())) == :none
      assert Link.via(instance(), :loopback, hex(key)) == nil

      # One active row holds a key on this server, whoever's.
      {other, other_athanor} = person()

      assert Arca.PairedClients.record_install(actor(other_athanor), %{
               user_id: other,
               tunnel_key: key
             }) == {:error, :conflict}
    end
  end

  describe "joining's bounds" do
    # The test is the link service's open channel, and no key is joining
    # from another test, nor, once it ends, from this one: the places it
    # fills stay two minutes, which a test after it would find taken.
    setup do
      {user_id, _athanor_id} = person()
      {:ok, _allow} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", user_id)
      :ok = Link.channel_open(instance(), "cyfr://link/1/4000/link-test")
      id = instance().id
      none = fn -> :sys.replace_state(Link, &%{&1 | joining: Map.delete(&1.joining, id)}) end
      on_exit(none)
      none.()
      unseated!(id)
      %{user_id: user_id}
    end

    # No socket of another test holds a joining seat.
    defp unseated!(id) do
      seats = [{{{id, :_}, :"$1", {:_, :joining}}, [], [:"$1"]}]
      for pid <- Registry.select(Sanctum.Link.Peers, seats), do: Process.exit(pid, :kill)
      Prima.Test.Wait.wait_until(fn -> Registry.select(Sanctum.Link.Peers, seats) == [] end)
    end

    # Every key joining, as the server holds it, `ms` earlier.
    defp aged!(ms) do
      id = instance().id

      :sys.replace_state(Link, fn state ->
        update_in(state.joining[id], fn {activation, joining} ->
          {activation, Map.new(joining, fn {peer, since} -> {peer, since - ms} end)}
        end)
      end)
    end

    defp joining_entry(peer) do
      {_activation, joining} = :sys.get_state(Link).joining[instance().id]
      joining[peer]
    end

    test "sixteen keys are admitted as joining at once, and a seventeenth is not while each " <>
           "is new, while a key that stands is admitted whatever the count",
         %{user_id: user_id} do
      joining = for _n <- 1..16, do: hex(key())
      for peer <- joining, do: assert(Link.admit(instance(), peer))

      late = hex(key())
      assert Link.reach(instance(), late) == :joining
      refute Link.admit(instance(), late)

      # One already joining is asked again and stays admitted.
      assert Link.admit(instance(), hd(joining))

      {:ok, %{id: athanor_id}} =
        Arca.Athanors.get_by_owner(Prima.Actor.system(instance()), user_id)

      standing = key()

      {:ok, _row} =
        Arca.PairedClients.record_install(actor(athanor_id), %{
          user_id: user_id,
          tunnel_key: standing
        })

      assert Link.admit(instance(), hex(standing))
    end

    # Someone who is in is never counted as joining, nor dropped.
    test "a key admitted as joining that stands since is not put out for a newcomer",
         %{user_id: user_id} do
      [first | rest] = for _n <- 1..16, do: key()
      for k <- [first | rest], do: assert(Link.admit(instance(), hex(k)))

      {:ok, %{id: athanor_id}} =
        Arca.Athanors.get_by_owner(Prima.Actor.system(instance()), user_id)

      {:ok, _row} =
        Arca.PairedClients.record_install(actor(athanor_id), %{
          user_id: user_id,
          tunnel_key: first
        })

      :ok = Link.changed(instance(), [hex(first)])
      assert {:standing, _install} = Link.reach(instance(), hex(first))

      # Its place is given back: a newcomer takes it, and nobody is put out.
      assert Link.admit(instance(), hex(key()))
      stood = hex(first)
      refute_receive {:link_drop, ^stood}, 200
    end

    test "a device admitted gives back its socket's seat and its key's place at once" do
      test = self()
      [first | rest] = for _n <- 1..16, do: hex(key())
      for peer <- [first | rest], do: assert(Link.admit(instance(), peer))
      refute Link.admit(instance(), hex(key()))

      socket =
        spawn(fn ->
          :ok = Link.joining_socket(instance(), first, 1, 1)
          send(test, :seated)
          receive do: (:admitted -> :ok = Link.admitted(instance(), first))
          send(test, :admitted)
          receive do: (:never -> :ok)
        end)

      assert_receive :seated
      assert Link.joining_socket(instance(), hex(key()), 1, 1) == {:error, :joining_full}

      send(socket, :admitted)
      assert_receive :admitted
      assert Link.admit(instance(), hex(key()))
      assert Link.joining_socket(instance(), hex(key()), 1, 1) == :ok
    end

    test "a key stays joining two minutes from its admission, and the next report then " <>
           "ends it; one the report does not name yet keeps joining; an ended one may ask " <>
           "again as any other key" do
      peer = hex(key())
      assert Link.admit(instance(), peer)
      test = self()

      socket =
        spawn(fn ->
          :ok = Link.track(instance(), peer, self())
          send(test, :tracked)
          receive do: (:never -> :ok)
        end)

      assert_receive :tracked
      ref = Process.monitor(socket)

      # A report that does not name it yet leaves it joining.
      :ok = Link.reconcile(instance(), %{})
      assert joining_entry(peer)

      :ok = Link.reconcile(instance(), %{peer => "relay"})
      refute_received {:link_drop, ^peer}

      # Its admission two minutes ago, as the server holds it.
      aged!(2 * 60 * 1000)

      :ok = Link.reconcile(instance(), %{peer => "relay"})
      assert_receive {:link_drop, ^peer}
      assert_receive {:DOWN, ^ref, :process, ^socket, :killed}
      refute joining_entry(peer)

      assert Link.admit(instance(), peer)
      :ok = Link.reconcile(instance(), %{peer => "relay"})
      refute_received {:link_drop, ^peer}
    end

    test "a joining peer's sockets are seated while fewer than the bound are, all of them " <>
           "and its own; a seat ends with its process or is given back" do
      test = self()

      seat = fn peer, then ->
        pid =
          spawn(fn ->
            send(test, {:seated, self(), Link.joining_socket(instance(), peer, 3, 2)})
            then.()
            receive do: (:never -> :ok)
          end)

        assert_receive {:seated, ^pid, answer}
        {pid, answer}
      end

      idle = fn -> :ok end
      [a, b, c] = [hex(key()), hex(key()), hex(key())]
      assert {_a1, :ok} = seat.(a, idle)
      assert {_a2, :ok} = seat.(a, idle)
      assert {_a3, {:error, :asking_too_often}} = seat.(a, idle)
      assert {b1, :ok} = seat.(b, idle)
      assert {_b2, {:error, :joining_full}} = seat.(b, idle)

      Process.exit(b1, :kill)
      held_by = fn peer -> Registry.lookup(Sanctum.Link.Peers, {instance().id, peer}) end
      Prima.Test.Wait.wait_until(fn -> held_by.(b) == [] end)

      # Given back by its own process.
      assert {_b3, :ok} = seat.(b, fn -> Link.unseat(instance(), b) end)
      Prima.Test.Wait.wait_until(fn -> held_by.(b) == [] end)

      assert {_c1, :ok} = seat.(c, idle)
      assert {_d1, {:error, :joining_full}} = seat.(hex(key()), idle)
    end
  end

  describe "pending requests" do
    test "a refused key is kept, and its code resolves to it once" do
      _person = person()
      peer = hex(key())
      refute Link.admit(instance(), peer)
      :sys.get_state(Link)

      assert Link.resolve(instance(), Link.code(peer).code) == {:ok, peer}
      assert Link.resolve(instance(), String.upcase(Link.code(peer).code)) == {:ok, peer}
      assert Link.resolve(instance(), "0000000000000000") == {:error, :no_match}
      assert Link.resolve(instance(), "not a code") == {:error, :no_match}
    end

    test "a code two pending keys share resolves to neither, and drops both" do
      _person = person()
      [a, b] = [hex(key()), hex(key())]
      refute Link.admit(instance(), a)
      refute Link.admit(instance(), b)
      :sys.get_state(Link)

      # No two keys' digests share a code in practice: the two kept
      # requests are given one, as the server keeps a request's code.
      # The suite's CYFR's requests, kept under its id with the activation
      # that kept them.
      id = instance().id

      :sys.replace_state(Link, fn state ->
        update_in(state.pending[id], fn {activation, pending} ->
          {activation,
           Map.new(pending, fn
             {peer, {at, order, _code}} when peer in [a, b] ->
               {peer, {at, order, "00000000000000aa"}}

             other ->
               other
           end)}
        end)
      end)

      assert Link.resolve(instance(), "00000000000000aa") == {:error, :ambiguous}
      assert Link.resolve(instance(), Link.code(a).code) == {:error, :no_match}
      assert Link.resolve(instance(), Link.code(b).code) == {:error, :no_match}
    end

    test "at most 32 are kept, the least recently asked replaced first" do
      _person = person()
      [first | rest] = for _ <- 1..33, do: hex(key())
      refute Link.admit(instance(), first)
      for peer <- rest, do: refute(Link.admit(instance(), peer))
      :sys.get_state(Link)

      assert Link.resolve(instance(), Link.code(first).code) == {:error, :no_match}
      assert Link.resolve(instance(), Link.code(List.last(rest)).code) == {:ok, List.last(rest)}
    end
  end

  describe "a key the store does not speak for" do
    # An opening that has ended reads nothing, as a store that does not
    # answer: the channel says neither yes nor no, so the link service
    # remembers no refusal, and the key is asked about again.
    test "is answered nothing at the control channel, and is refused everywhere else" do
      ended = %{instance() | activation: Prima.Instance.new_activation()}
      peer = hex(key())
      ask = {Jason.encode!(%{"type" => "admit", "key" => peer}), opcode: :text}
      state = %{instance: ended, open: true}

      assert CyfrWeb.Ingress.LinkControl.handle_in(ask, state) == {:ok, state}
      assert Link.admit(ended, peer) == :unread
      assert Link.reach(ended, peer) == :refused
      assert Link.refusal(ended, peer) == :unavailable

      :sys.get_state(Link)
      assert Link.resolve(ended, Link.code(peer).code) == {:error, :no_match}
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
      # The answer whether this CYFR is open to joining is one entry for
      # every key, kept from the first.
      refute Link.admit(instance(), hex(key()))
      size = :ets.info(Sanctum.Link.Memo, :size)

      for _ <- 1..50, do: refute(Link.admit(instance(), hex(key())))

      assert :ets.info(Sanctum.Link.Memo, :size) == size
    end
  end

  describe "a tracked socket" do
    test "tracked after its peer stopped standing, is ended at once, and the link service " <>
           "told to drop the peer" do
      _person = person()
      peer = hex(key())
      {:ok, _owner} = Registry.register(Sanctum.Link.Channels, {:control, instance().id}, nil)
      test = self()

      socket =
        spawn(fn ->
          :ok = Link.track(instance(), peer, self())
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
      assert Link.link(instance()) == nil

      first = channel!("cyfr://link/1/4000/first")
      assert Link.link(instance()) == "cyfr://link/1/4000/first"
      second = channel!("cyfr://link/1/4000/second")
      assert Link.link(instance()) == "cyfr://link/1/4000/second"

      ended!(first, fn -> send(first, :close) end)
      assert Link.link(instance()) == "cyfr://link/1/4000/second"

      ended!(second, fn -> Process.exit(second, :kill) end)
      assert Link.link(instance()) == nil
    end
  end

  # A control channel that received `text`, open until it is told to close
  # and ended with the test at the latest.
  defp channel!(text) do
    test = self()

    pid =
      spawn(fn ->
        :ok = Link.channel_open(instance(), text)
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

      :ok = Link.channel_open(instance(), "cyfr://link/1/4000/test")
      :ok = Link.reconcile(instance(), %{hex(key) => "away"})
      refute_received {:link_drop, _peer}

      {:ok, _removed} = Arca.PairedClients.remove(actor(athanor_id), row.id)
      :ok = Link.changed_all(instance())

      peer = hex(key)
      assert_received {:link_drop, ^peer}
    end

    test "a provisional peer is kept while no person is set up, and dropped once one is" do
      peer = hex(key())
      {:ok, _owner} = Registry.register(Sanctum.Link.Channels, {:control, instance().id}, nil)

      :ok = Link.reconcile(instance(), %{peer => "relay"})
      refute_received {:link_drop, ^peer}

      _person = person()
      Link.changed_all(instance())
      :ok = Link.reconcile(instance(), %{peer => "relay"})
      assert_received {:link_drop, ^peer}
    end
  end

  describe "the path each installation's connection takes" do
    # A person's context in their own athanor, as a session gives it.
    defp ctx(user_id, athanor_id, admin? \\ false) do
      built =
        Sanctum.Context.build(
          instance: instance(),
          user_id: user_id,
          athanor_id: athanor_id,
          permissions: [:*],
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      %{built | platform_admin: admin?}
    end

    defp install!(user_id, athanor_id) do
      key = key()

      {:ok, row} =
        Arca.PairedClients.record_install(actor(athanor_id), %{user_id: user_id, tunnel_key: key})

      {row.id, hex(key)}
    end

    defp name_of(user_id) do
      {:ok, user} = Sanctum.Tenancy.Users.get(instance(), user_id)
      user.namespace
    end

    # A control channel that received `text` and reconciles each report it
    # is handed, from its own process, as the tunnel listener's does.
    defp reporting!(text) do
      test = self()

      pid =
        spawn(fn ->
          :ok = Link.channel_open(instance(), text)
          send(test, {:opened, self()})
          reporting()
        end)

      on_exit(fn -> Process.exit(pid, :kill) end)
      assert_receive {:opened, ^pid}
      pid
    end

    defp reporting do
      receive do
        {:report, paths, from} ->
          :ok = Link.reconcile(instance(), paths)
          send(from, {:reported, self()})
          reporting()
      end
    end

    defp report!(channel, paths) do
      send(channel, {:report, paths, self()})
      assert_receive {:reported, ^channel}
    end

    test "a report is its channel's own: a channel that opens reads every installation not " <>
           "connected until its first report, and none is connected once every channel ended" do
      {ada, ada_athanor} = person()
      {_id, peer} = install!(ada, ada_athanor)

      first = reporting!("cyfr://link/1/4000/first")
      assert Link.path(instance(), peer) == nil
      report!(first, %{peer => "direct"})
      assert Link.path(instance(), peer) == "direct"

      second = reporting!("cyfr://link/1/4000/second")
      assert Link.path(instance(), peer) == nil
      report!(second, %{peer => "relay"})
      assert Link.path(instance(), peer) == "relay"

      ended!(first, fn -> Process.exit(first, :kill) end)
      assert Link.path(instance(), peer) == "relay"
      ended!(second, fn -> Process.exit(second, :kill) end)
      assert Link.path(instance(), peer) == nil

      third = reporting!("cyfr://link/1/4000/third")
      assert Link.path(instance(), peer) == nil
      report!(third, %{})
      assert Link.path(instance(), peer) == nil

      # One whose app closed is admitted still, and is not connected.
      report!(third, %{peer => "away"})
      assert Link.path(instance(), peer) == nil
    end

    test "a person's list gives each of their installations the path the link service last " <>
           "reported, the administrator's every one's, and anyone else is refused theirs" do
      {ada, ada_athanor} = person()
      {bo, bo_athanor} = person()
      {direct, direct_peer} = install!(ada, ada_athanor)
      {relayed, relayed_peer} = install!(ada, ada_athanor)
      {unreported, unreported_peer} = install!(bo, bo_athanor)
      {:ok, _removed} = Arca.PairedClients.remove(actor(ada_athanor), relayed)
      {again, again_peer} = install!(ada, ada_athanor)

      # The link service's channel, as the tunnel listener serves it: its
      # link, then a report of its peers, each with its path.
      control = fn message, state ->
        {:ok, state} =
          CyfrWeb.Ingress.LinkControl.handle_in({Jason.encode!(message), opcode: :text}, state)

        state
      end

      reported = [
        {direct_peer, "direct"},
        {relayed_peer, "relay"},
        {again_peer, "relay"},
        {hex(key()), "relay"}
      ]

      {keys, paths} = Enum.unzip(reported)
      opened = %{instance: instance(), open: false}
      state = control.(%{"type" => "link", "text" => "cyfr://link/1/4000/test"}, opened)
      _state = control.(%{"type" => "peers", "keys" => keys, "paths" => paths}, state)

      paths = fn ctx ->
        {:ok, listed} = Sanctum.Pairing.list(ctx)
        for %{source: "install"} = c <- listed, do: {c.client_id, c.standing, c.path}
      end

      # A removed installation is connected nowhere, whatever was reported.
      assert paths.(ctx(ada, ada_athanor)) == [
               {direct, "active", "direct"},
               {relayed, "removed", nil},
               {again, "active", "relay"}
             ]

      assert paths.(ctx(bo, bo_athanor)) == [{unreported, "active", nil}]

      assert Sanctum.Pairing.installs(ctx(bo, bo_athanor)) == {:error, :platform_admin_required}
      assert Sanctum.Pairing.installs(ctx(ada, ada_athanor)) == {:error, :platform_admin_required}

      assert {:ok, installs} = Sanctum.Pairing.installs(ctx(bo, bo_athanor, true))

      listed = fn {id, user_id, peer, path} ->
        %{
          client_id: id,
          user_id: user_id,
          name: name_of(user_id),
          code: Link.code(peer).code,
          path: path
        }
      end

      # Every standing installation, whoever's; the removed one is not.
      assert installs |> Enum.map(&Map.delete(&1, :paired_at)) |> Enum.sort_by(& &1.client_id) ==
               Enum.sort_by(
                 Enum.map(
                   [
                     {direct, ada, direct_peer, "direct"},
                     {unreported, bo, unreported_peer, nil},
                     {again, ada, again_peer, "relay"}
                   ],
                   listed
                 ),
                 & &1.client_id
               )

      assert Enum.all?(installs, &match?(%DateTime{}, &1.paired_at))

      # A report outlives the channel that sent it: with none open, nothing
      # is connected.
      :ok = Registry.unregister(Sanctum.Link.Channels, {:control, instance().id})
      assert Link.link(instance()) == nil

      assert paths.(ctx(ada, ada_athanor)) == [
               {direct, "active", nil},
               {relayed, "removed", nil},
               {again, "active", nil}
             ]
    end
  end

  describe "removing an installation" do
    test "ends its sessions and its sockets, and its key no longer stands" do
      {user_id, athanor_id} = person()
      key = key()
      peer = hex(key)

      {:ok, row} =
        Arca.PairedClients.record_install(actor(athanor_id), %{user_id: user_id, tunnel_key: key})

      test = self()

      socket =
        spawn(fn ->
          Link.track(instance(), peer, self())
          send(test, {:tracked, self()})
          receive do: (:never -> :ok)
        end)

      ref = Process.monitor(socket)
      # The socket's track has read its standing before the removal ends
      # it: a socket killed inside that read would end the test's one
      # shared connection with it.
      assert_receive {:tracked, ^socket}
      {:ok, _owner} = Registry.register(Sanctum.Link.Channels, {:control, instance().id}, nil)

      assert {:ok, removed} = Arca.PairedClients.remove(actor(athanor_id), row.id)
      assert removed.standing == "removed"
      :ok = Link.changed(instance(), [peer])

      assert_receive {:DOWN, ^ref, :process, ^socket, :killed}
      assert_receive {:link_drop, ^peer}
      assert Link.reach(instance(), peer) == :refused

      # A removed key stays off until it is allowed again.
      assert Arca.PairedClients.record_install(actor(athanor_id), %{
               user_id: user_id,
               tunnel_key: key
             }) == {:error, :removed}
    end
  end
end
