# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.LinkSessionsTest do
  @moduledoc """
  The callers of the tunnel entry (`Sanctum.Caller`): a session made
  through an installation (`sessions.via`) is good only through that
  installation, on the tunnel entry, cold, warm in the establish memo and
  at revalidation alike; a session made on loopback is good nowhere
  through the tunnel; and an API key with an address allowlist matches no
  installation.
  """

  # The establish memo's bound and the shared state of `Sanctum.Link` are
  # global.
  use ExUnit.Case, async: false

  alias Sanctum.Caller
  alias Sanctum.Context
  alias Sanctum.Link
  alias Sanctum.Session

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Link.changed_all(instance())
    on_exit(fn -> Link.changed_all(instance()) end)

    {:ok, %{id: user_id}} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|via-#{System.unique_integer([:positive])}",
        provider: "github"
      })

    # Admitted by the door, as every person an admission makes is: an
    # installation stands only while the door admits its person.
    Sanctum.Test.People.admit!(user_id)
    actor = Arca.Test.Actor.in_athanor(Sanctum.Test.People.athanor!(user_id).id)

    # Two installations of the one person, both on the device list.
    [a, b] =
      for _ <- 1..2 do
        key = :crypto.strong_rand_bytes(32)

        {:ok, row} =
          Arca.PairedClients.record_install(actor, %{user_id: user_id, tunnel_key: key})

        %{id: row.id, peer: Base.encode16(key, case: :lower)}
      end

    Link.changed_all(instance())
    {:ok, user_id: user_id, actor: actor, a: a, b: b}
  end

  # Memoize every establish for a minute: a second call within it is the
  # memo's.
  defp warm! do
    on_exit(fn -> Arca.Cache.delete_match({:established, instance().id, :_, :_}) end)
    Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 60_000)
  end

  defp memoized?(token) do
    pattern = Arca.Cache.Keys.match_established(instance(), Session.token_hash(token))
    Arca.Cache.match(pattern) != []
  end

  # A session of the person made at the private address, through the
  # install row `via` (nil for loopback's).
  defp session(user_id, via) do
    ctx =
      Context.build(
        instance: instance(),
        user_id: user_id,
        provider: "github",
        permissions: Context.person_permissions(),
        auth_method: :session,
        via: :screen
      )

    Session.create(ctx,
      generation_snapshot: Sanctum.TestContext.snapshot!(ctx),
      address: Sanctum.private_address(instance()),
      via: via
    )
  end

  defp through(token, peer),
    do: Caller.establish(instance(), token, entry: :tunnel, peer: peer, via: :screen)

  describe "a session made through an installation" do
    test "authenticates through it, and is refused on loopback and through another, cold",
         %{user_id: user_id, a: a, b: b} do
      {:ok, %{token: token}} = session(user_id, a.id)

      assert {:ok, %Context{entry: :tunnel, peer: peer, user_id: ^user_id}} =
               through(token, a.peer)

      assert peer == a.peer
      assert through(token, b.peer) == {:error, :unauthenticated}

      assert through(token, Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)) ==
               {:error, :unauthenticated}

      assert through(token, nil) == {:error, :unauthenticated}

      assert Caller.establish(instance(), token, entry: :loopback, via: :screen) ==
               {:error, :unauthenticated}

      refute memoized?(token)
    end

    test "is refused on loopback and through another while warm in the memo",
         %{user_id: user_id, a: a, b: b} do
      warm!()
      {:ok, %{token: token}} = session(user_id, a.id)

      assert {:ok, %Context{entry: :tunnel}} = through(token, a.peer)
      assert memoized?(token)

      assert Caller.establish(instance(), token, entry: :loopback, via: :screen) ==
               {:error, :unauthenticated}

      assert through(token, b.peer) == {:error, :unauthenticated}

      # The memo answered and still holds the context: each refusal is the
      # installation's, not a miss.
      assert memoized?(token)
      assert {:ok, %Context{entry: :tunnel}} = through(token, a.peer)
    end

    test "is refused at revalidation on loopback and through another",
         %{user_id: user_id, a: a, b: b} do
      {:ok, %{token: token}} = session(user_id, a.id)
      {:ok, ctx} = through(token, a.peer)

      assert {:ok, %Context{entry: :tunnel, peer: peer}} = Caller.revalidate_session(ctx)
      assert peer == a.peer

      assert Caller.revalidate_session(%{ctx | entry: :loopback, peer: nil}) ==
               {:error, :unauthenticated}

      assert Caller.revalidate_session(%{ctx | peer: b.peer}) == {:error, :unauthenticated}
    end

    test "no longer authenticates once its installation is removed, warm or cold",
         %{user_id: user_id, actor: actor, a: a, b: b} do
      warm!()
      {:ok, %{token: through_a}} = session(user_id, a.id)
      {:ok, %{token: through_b}} = session(user_id, b.id)
      assert {:ok, _ctx} = through(through_a, a.peer)
      assert {:ok, _ctx} = through(through_b, b.peer)

      assert {:ok, %{standing: "removed"}} = Arca.PairedClients.remove(actor, a.id)
      :ok = Link.changed(instance(), [a.peer])

      # Its context is still memoized: the installation refuses it.
      assert memoized?(through_a)
      assert through(through_a, a.peer) == {:error, :unauthenticated}

      Arca.Cache.delete_match({:established, instance().id, :_, :_})
      assert through(through_a, a.peer) == {:error, :unauthenticated}

      # The other installation's session stands.
      assert {:ok, %Context{entry: :tunnel}} = through(through_b, b.peer)
    end
  end

  describe "a session made on loopback" do
    test "is refused through every installation, cold and warm", %{user_id: user_id, a: a} do
      {:ok, %{token: token}} = session(user_id, nil)

      assert through(token, a.peer) == {:error, :unauthenticated}

      assert {:ok, %Context{entry: :loopback}} =
               Caller.establish(instance(), token, entry: :loopback, via: :screen)

      warm!()

      assert {:ok, %Context{entry: :loopback}} =
               Caller.establish(instance(), token, entry: :loopback, via: :screen)

      assert memoized?(token)
      assert through(token, a.peer) == {:error, :unauthenticated}
    end
  end

  describe "a session through a peer on no install row" do
    test "is not made", %{user_id: user_id} do
      assert session(user_id, :none) == {:error, :not_standing}
    end
  end

  describe "an API key with an address allowlist" do
    test "is refused on the tunnel entry, whatever range it allows, and admitted at an " <>
           "allowed address on loopback",
         %{a: a} do
      ctx = Sanctum.TestContext.issuer!(Sanctum.TestContext.local())

      {:ok, %{api_key: raw}} =
        Sanctum.TestContext.create_key(ctx, %{
          name: "link-allowlist-#{System.unique_integer([:positive])}",
          ip_allowlist: ["127.0.0.1", "0.0.0.0/0", "::/0"]
        })

      assert {:ok, %Context{entry: :loopback}} =
               Caller.establish(instance(), {:api_key, raw},
                 client_ip: "127.0.0.1",
                 entry: :loopback,
                 via: :mcp
               )

      assert Caller.establish(instance(), {:api_key, raw},
               client_ip: "link:" <> a.peer,
               entry: :tunnel,
               peer: a.peer,
               via: :mcp
             ) == {:error, :ip_not_allowed}
    end

    test "is refused by the endpoint's authentication on the tunnel entry, where the caller " <>
           "is its installation and never the socket's address",
         %{a: a} do
      ctx = Sanctum.TestContext.issuer!(Sanctum.TestContext.local())

      {:ok, %{api_key: raw}} =
        Sanctum.TestContext.create_key(ctx, %{
          name: "link-allowlist-plug-#{System.unique_integer([:positive])}",
          ip_allowlist: ["0.0.0.0/0", "::/0"]
        })

      # A request on the tunnel's socket arrives from no network address,
      # which reads 0.0.0.0, inside the range the key allows.
      {:ok, tunnel} =
        Plug.Test.conn(:get, "/api/v1/health")
        |> Map.put(:remote_ip, {0, 0, 0, 0})
        |> Plug.Conn.put_req_header("x-cyfr-link-peer", a.peer)
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> raw)
        |> Sanctum.ClientIp.put_ingress(:tunnel)
        |> CyfrWeb.ConnCase.admitted()
        |> Sanctum.ClientIp.put_peer()

      refused =
        CyfrWeb.Plugs.Authenticate.call(tunnel, CyfrWeb.Plugs.Authenticate.init(via: :api))

      assert refused.halted and refused.status == 403
      assert Jason.decode!(refused.resp_body)["message"] == "Request IP not in API key allowlist"

      admitted =
        Plug.Test.conn(:get, "/api/v1/health")
        |> Map.put(:remote_ip, {127, 0, 0, 1})
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> raw)
        |> Sanctum.ClientIp.put_ingress(:loopback)
        |> CyfrWeb.ConnCase.admitted()
        |> CyfrWeb.Plugs.Authenticate.call(CyfrWeb.Plugs.Authenticate.init(via: :api))

      refute admitted.halted
      assert admitted.assigns[:context].auth_method == :api_key
    end
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()
end
