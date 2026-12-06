# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ProviderTest do
  use ExUnit.Case, async: false

  require Ecto.Query

  alias Sanctum.Context
  alias Sanctum.Provider

  defp instance, do: Arca.Test.SuiteBoot.instance()

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    # Use a test-specific base path to avoid polluting real config
    test_path = Path.join(System.tmp_dir!(), "sanctum_mcp_test_#{:rand.uniform(100_000)}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    on_exit(fn -> File.rm_rf!(test_path) end)

    {:ok, ctx: Sanctum.TestContext.local(), test_path: test_path}
  end

  # ============================================================================
  # Tool Discovery
  # ============================================================================

  describe "tools/0" do
    test "returns 15 action-based tools" do
      tools = Provider.tools()
      assert length(tools) == 15

      tool_names = Enum.map(tools, & &1.name)
      assert "session" in tool_names
      # The vault tool owns credential storage.
      refute "secret" in tool_names
      # No "permission" tool: an athanor is one person's and there are no
      # roles to store.
      refute "permission" in tool_names
      assert "key" in tool_names
      assert "vault" in tool_names
      assert "profile" in tool_names
      # Consents carry effective capabilities.
      refute "policy" in tool_names
      assert "oauth" in tool_names
      assert "tincture_visibility" in tool_names
      assert "webhook" in tool_names
      # A person's own keys, offered to the people they share them with.
      assert "share" in tool_names
      assert "invitation" in tool_names
      # Threads people talk in, which no athanor holds.
      assert "shared_thread" in tool_names
      # What reagents ask their person before an action.
      assert "question" in tool_names
      # A sign-out is a session's (session.end), never a key's.
      refute "passkey" in tool_names
    end

    test "each tool has required schema fields" do
      for tool <- Provider.tools() do
        assert is_binary(tool.name)
        assert is_binary(tool.title)
        assert is_binary(tool.description)
        assert is_map(tool.input_schema)
        assert tool.input_schema["type"] == "object"
        assert "action" in tool.input_schema["required"]
      end
    end
  end

  # ============================================================================
  # Resources
  # ============================================================================

  describe "resources/0" do
    test "returns identity and permissions resources" do
      resources = Provider.resources()
      assert length(resources) == 2

      uris = Enum.map(resources, & &1.uri)
      assert "sanctum://identity" in uris
      assert "sanctum://permissions" in uris
    end
  end

  describe "resource_templates/0" do
    test "returns no templates" do
      assert Provider.resource_templates() == []
    end
  end

  # The key tool as a person reaches it: a key it issues needs a proven
  # confirmation, and the call repeats naming it
  # (`Sanctum.TestContext.confirming/2`).
  defp key_tool(ctx, args),
    do: Sanctum.TestContext.confirming(ctx, &Provider.handle("key", &1, args))

  # A resource read is the declared `session.read_resource`, through the
  # gate like any other call.
  defp read(ctx, uri),
    do:
      Sanctum.Gate.call_external("session", ctx, %{
        "action" => "read_resource",
        "uri" => uri
      })

  describe "session.read_resource" do
    test "reads identity resource", %{ctx: ctx} do
      {:ok, result} = read(ctx, "sanctum://identity")
      assert result.mimeType == "application/json"

      content = Jason.decode!(result.content)
      assert content["user_id"] == "local|local|testns"
      assert content["scope"] == "athanor"
      assert content["athanor_id"] == ctx.athanor_id
    end

    test "reads permissions resource", %{ctx: ctx} do
      {:ok, result} = read(ctx, "sanctum://permissions")
      assert result.mimeType == "application/json"

      content = Jason.decode!(result.content)
      assert is_list(content["permissions"])
    end

    test "returns error for unknown resource", %{ctx: ctx} do
      {:error, {:invalid_argument, msg}} = read(ctx, "sanctum://unknown")
      assert msg =~ "Unknown resource"
    end
  end

  # ============================================================================
  # Session Tool
  # ============================================================================

  describe "session tool" do
    test "whoami returns the local user only (registry identity is registry.whoami's)",
         %{ctx: ctx} do
      {:ok, result} = Provider.handle("session", ctx, %{"action" => "whoami"})
      assert result.user_id == "local|local|testns"
      # session.whoami returns local-user fields plus where the session works
      # (athanor, operator capability), and no permissions; registry identity
      # lives on registry.whoami (Compendium.Providers.Registry).
      assert Map.has_key?(result, :email)
      assert Map.has_key?(result, :provider)
      assert result.athanor_id == ctx.athanor_id
      assert result.platform_admin == false
      assert {result.key_name, result.role} == {nil, "person"}
      refute Map.has_key?(result, :display_name)
      refute Map.has_key?(result, :scope)
      refute Map.has_key?(result, :registry)
    end

    test "whoami by an API key names the key, its person as the screen names them, and their role",
         %{ctx: ctx} do
      issuer = Sanctum.TestContext.issuer!(ctx)

      Arca.Repo.update_all(
        Ecto.Query.from(u in Arca.Schemas.User, where: u.id == ^issuer.user_id),
        set: [display_name: "Mira Okafor"]
      )

      whoami = fn key_name ->
        {:ok, %{api_key: raw}} = Sanctum.TestContext.create_key(issuer, %{name: key_name})

        {:ok, key_ctx} =
          Sanctum.Caller.establish(instance(), {:api_key, raw}, client_ip: "127.0.0.1")

        {:ok, result} = Provider.handle("session", key_ctx, %{"action" => "whoami"})
        Map.take(result, [:user_id, :key_name, :name, :role, :platform_admin])
      end

      assert whoami.("nightly") == %{
               user_id: issuer.user_id,
               key_name: "nightly",
               name: "Mira Okafor",
               role: "person",
               platform_admin: false
             }

      # The role is the person's, by the mark on their row; the key's call
      # itself never carries the operator capability.
      {:ok, _row} = Sanctum.TestContext.ensure_platform(issuer.user_id)

      assert %{key_name: "weekly", role: "administrator", platform_admin: false} =
               whoami.("weekly")
    end

    test "whoami returns error when not authenticated" do
      ctx = %Context{instance: instance(), authenticated: false, permissions: MapSet.new()}
      {:error, msg} = Provider.handle("session", ctx, %{"action" => "whoami"})
      assert err_msg(msg) =~ "Not authenticated"
    end

    test "whoami surfaces :email and :provider from the Context" do
      ctx =
        Context.build(
          instance: instance(),
          user_id: "usr_whoami",
          email: "alice@example.com",
          provider: "github",
          permissions: [:*],
          scope: :athanor,
          auth_method: :session,
          namespace: "testns",
          authenticated: true
        )

      {:ok, result} = Provider.handle("session", ctx, %{"action" => "whoami"})
      assert result.email == "alice@example.com"
      assert result.provider == "github"
    end

    test "whoami returns nil :email when Context has no email (e.g. API-key auth)" do
      ctx =
        Context.build(
          instance: instance(),
          user_id: "github|https://github.com|12345",
          permissions: [:*],
          scope: :athanor,
          auth_method: :api_key,
          namespace: "testns",
          authenticated: true
        )

      {:ok, result} = Provider.handle("session", ctx, %{"action" => "whoami"})
      assert result.email == nil
    end

    test "whoami names when the calling session ends: its row's expiry, as RFC 3339",
         %{ctx: ctx} do
      ctx = Sanctum.TestContext.issuer!(ctx)
      {:ok, session} = Sanctum.Session.create(ctx, address: Sanctum.private_address(instance()))
      hash = Sanctum.Session.token_hash(session.token)
      session_ctx = %{ctx | session_token_hash: hash}

      {:ok, result} = Provider.handle("session", session_ctx, %{"action" => "whoami"})
      {:ok, expires_at} = Sanctum.Session.expires_at_by_hash(instance(), hash)

      assert {:ok, answered, 0} = DateTime.from_iso8601(result.session_expires_at)
      assert DateTime.compare(answered, expires_at) == :eq
      assert DateTime.compare(answered, DateTime.utc_now()) == :gt

      # A session that ended answers none, as a key does.
      {:ok, :removed} = Sanctum.Session.destroy(instance(), session.token, :loopback)
      {:ok, ended} = Provider.handle("session", session_ctx, %{"action" => "whoami"})
      assert ended.session_expires_at == nil
      assert Sanctum.Session.expires_at_by_hash(instance(), hash) == {:error, :invalid_session}
    end

    test "whoami names no session end for a caller an API key authenticated" do
      ctx =
        Context.build(
          instance: instance(),
          user_id: "usr_keyed",
          permissions: [:*],
          scope: :athanor,
          auth_method: :api_key,
          namespace: "testns",
          authenticated: true
        )

      assert ctx.session_token_hash == nil
      {:ok, result} = Provider.handle("session", ctx, %{"action" => "whoami"})
      assert Map.has_key?(result, :session_expires_at)
      assert result.session_expires_at == nil
    end

    test "logout retires the session that called it", %{ctx: ctx} do
      ctx = Sanctum.TestContext.issuer!(ctx)
      {:ok, session} = Sanctum.Session.create(ctx, address: Sanctum.private_address(instance()))
      assert {:ok, _} = Sanctum.Session.load(instance(), session.token)

      session_ctx = %{
        ctx
        | session_token_hash: Sanctum.Session.token_hash(session.token),
          session_address: Sanctum.private_address(instance())
      }

      {:ok, result} = Provider.handle("session", session_ctx, %{"action" => "logout"})
      assert result.message =~ "Logged out"

      # The whole point: the credential must not survive its own logout.
      assert {:error, _} = Sanctum.Session.load(instance(), session.token)
    end

    test "end signs one session of the caller's own out, and refuses an id that is none of theirs",
         %{ctx: ctx} do
      {person, user} = Sanctum.TestContext.person!(ctx)
      own_athanor = Sanctum.Test.People.athanor!(user)
      ctx = Sanctum.TestContext.issuer!(%{person | athanor_id: own_athanor.id})
      {:ok, own} = Sanctum.Session.create(ctx, address: Sanctum.private_address(instance()))
      {:ok, other} = Sanctum.Session.create(ctx, address: Sanctum.private_address(instance()))
      {:ok, rows} = Arca.SessionStorage.list_live(instance(), ctx.user_id)
      hash = Sanctum.Session.token_hash(other.token)
      other_id = Enum.find(rows, &(&1.token_hash == hash)).id

      person = %{
        ctx
        | session_token_hash: Sanctum.Session.token_hash(own.token),
          auth_method: :session
      }

      assert {:ok, %{ended: true}} =
               Provider.handle("session", person, %{"action" => "end", "session_id" => other_id})

      assert {:error, _} = Sanctum.Session.load(instance(), other.token)
      assert {:ok, _} = Sanctum.Session.load(instance(), own.token)

      assert {:error, %Prima.Refusal{class: :not_found}} =
               Provider.handle("session", person, %{"action" => "end", "session_id" => other_id})

      assert {:error, {:invalid_argument, "Missing required argument: session_id"}} =
               Provider.handle("session", person, %{"action" => "end"})
    end

    test "logout refuses when an API key authenticated the call", %{ctx: ctx} do
      {:error, msg} = Provider.handle("session", ctx, %{"action" => "logout"})
      assert err_msg(msg) =~ "No session to log out"
    end

    test "invalid action returns error", %{ctx: ctx} do
      {:error, msg} = Provider.handle("session", ctx, %{"action" => "invalid"})
      assert err_msg(msg) =~ "Unknown action: session.invalid"
    end
  end

  describe "secret tool" do
    test "there is no secret tool to route to: the vault tool owns credentials", %{ctx: ctx} do
      {:error, msg} = Provider.handle("secret", ctx, %{"action" => "list"})
      assert err_msg(msg) =~ "Unknown tool"
    end
  end

  # ============================================================================
  # Key Tool
  # ============================================================================

  describe "key tool" do
    # A key is issued only by a person this server knows, against the
    # standing their rows were read at.
    setup %{ctx: ctx}, do: {:ok, ctx: Sanctum.TestContext.issuer!(ctx)}

    test "list returns empty initially", %{ctx: ctx} do
      {:ok, result} = key_tool(ctx, %{"action" => "list"})
      assert result.keys == []
      assert result.count == 0
    end

    test "create and get a key", %{ctx: ctx} do
      {:ok, result} =
        key_tool(ctx, %{
          "action" => "create",
          "name" => "test-key"
        })

      assert %{
               api_key: "cyfr_sk_" <> _,
               name: "test-key",
               scope: ["execute", "entry_read", "storage_read"],
               tools: []
             } = result

      refute Map.has_key?(result, :type)

      {:ok, result} = key_tool(ctx, %{"action" => "get", "name" => "test-key"})
      assert %{name: "test-key", key_prefix: "cyfr_sk_" <> _, tools: []} = result
      refute Map.has_key?(result, :type)
    end

    test "create duplicate key returns error", %{ctx: ctx} do
      key_tool(ctx, %{"action" => "create", "name" => "dup-key"})

      {:error, reason} = key_tool(ctx, %{"action" => "create", "name" => "dup-key"})

      # A duplicate is a conflict the person can act on, never internal.
      assert %Prima.Refusal{class: :conflict, message: "Key already exists: dup-key"} =
               Sanctum.Refusals.classify(reason)
    end

    test "revoke a key", %{ctx: ctx} do
      key_tool(ctx, %{"action" => "create", "name" => "revoke-key"})

      {:ok, result} = key_tool(ctx, %{"action" => "revoke", "name" => "revoke-key"})
      assert result.revoked == true

      # Key should not appear in list after revocation
      {:ok, result} = key_tool(ctx, %{"action" => "list"})
      names = Enum.map(result.keys, & &1.name)
      refute "revoke-key" in names
    end

    test "rotate a key", %{ctx: ctx} do
      {:ok, original} =
        key_tool(ctx, %{"action" => "create", "name" => "rotate-key"})

      {:ok, rotated} =
        key_tool(ctx, %{"action" => "rotate", "name" => "rotate-key"})

      assert rotated.name == "rotate-key"
      assert String.starts_with?(rotated.api_key, "cyfr_sk_")
      assert rotated.api_key != original.api_key
    end

    test "reenable answers the key a restore suspended, once confirmed, and refuses in sentences",
         %{ctx: ctx} do
      {:ok, _} = key_tool(ctx, %{"action" => "create", "name" => "held"})
      {:ok, %{id: id}} = key_tool(ctx, %{"action" => "get", "name" => "held"})

      Ecto.Query.from(k in Arca.Schemas.ApiKey, where: k.id == ^id)
      |> Arca.Repo.update_all(set: [suspended: true])

      {:ok, %{keys: [listed]}} = key_tool(ctx, %{"action" => "list"})
      assert %{id: ^id, suspended: true} = listed

      assert {:error, %Prima.Refusal{class: :conflict, reason: :suspended}} =
               key_tool(ctx, %{"action" => "rotate", "name" => "held"})

      assert {:ok, %{reenabled: %{id: ^id, name: "held", suspended: false}}} =
               key_tool(ctx, %{"action" => "reenable", "key_id" => id})

      assert {:error, %Prima.Refusal{class: :conflict, reason: :not_suspended, message: message}} =
               key_tool(ctx, %{"action" => "reenable", "key_id" => id})

      assert message =~ "not suspended"

      :ok = Sanctum.ApiKey.revoke(ctx, "held")

      assert {:error, %Prima.Refusal{class: :conflict, reason: :revoked}} =
               key_tool(ctx, %{"action" => "reenable", "key_id" => id})

      assert {:error, %Prima.Refusal{class: :not_found}} =
               key_tool(ctx, %{"action" => "reenable", "key_id" => "key_unknown"})
    end

    test "get missing key returns error", %{ctx: ctx} do
      {:error, msg} = key_tool(ctx, %{"action" => "get", "name" => "missing"})
      assert err_msg(msg) =~ "not found"
    end

    test "invalid action returns error", %{ctx: ctx} do
      {:error, msg} = key_tool(ctx, %{"action" => "invalid"})
      assert err_msg(msg) =~ "Invalid key action"
    end

    test "a key's permissions are among the key's own, the wildcard none of them", %{ctx: ctx} do
      for scope <- [["*"], ["execute", "bogus"]] do
        assert {:error,
                %Prima.Refusal{
                  class: :invalid_argument,
                  reason: :unknown_permission,
                  message: "A key's permissions are among these: execute (Run tools), " <> _
                }} =
                 key_tool(ctx, %{"action" => "create", "name" => "wide", "scope" => scope})
      end

      assert {:error, :not_found} = Sanctum.ApiKey.get(ctx, "wide")
    end

    test "a key's tools are named without a version, and kept as named", %{ctx: ctx} do
      for tool <- ["r:local.ship:1.0.0", "ship", "agent:local.aqua", "srv:to\x7Fol"] do
        assert {:error,
                %Prima.Refusal{
                  class: :invalid_argument,
                  reason: :invalid_tool,
                  message:
                    "Name each tool as its type, namespace and name without a version, " <>
                      "such as r:local.my-tool, or an outside server's tool as server:tool"
                }} =
                 key_tool(ctx, %{"action" => "create", "name" => "narrow", "tools" => [tool]})
      end

      # A no-break space is text the confirmation shows, so a tool may hold one.
      kept = ["r:local.ship", "r:local.flow", "srv:to\u00A0ol"]

      assert {:ok, %{scope: ["admin"], tools: ^kept}} =
               key_tool(ctx, %{
                 "action" => "create",
                 "name" => "narrow",
                 "scope" => ["admin"],
                 "tools" => ["r:local.ship", "r:local.flow", "r:local.ship", "srv:to\u00A0ol"]
               })

      assert {:ok, %{scope: ["admin"], tools: ^kept}} =
               key_tool(ctx, %{"action" => "get", "name" => "narrow"})
    end

    test "a key's name its confirmation cannot show is refused as the person's own, asking nothing",
         %{ctx: ctx} do
      for name <- ["", String.duplicate("k", 1025), "two\nlines"] do
        assert {:error,
                %Prima.Refusal{
                  class: :invalid_argument,
                  reason: :invalid_name,
                  message:
                    "A key's name is text of at most 1024 bytes with no line break, tab or " <>
                      "other control character, so its confirmation shows it"
                }} = Sanctum.Providers.Key.handle(ctx, %{"action" => "create", "name" => name})
      end

      assert {:ok, %{name: name}} =
               key_tool(ctx, %{"action" => "create", "name" => String.duplicate("k", 1024)})

      assert byte_size(name) == 1024
    end

    test "a key naming more tools than its confirmation shows is refused as the person's own, asking nothing",
         %{ctx: ctx} do
      many = for n <- 1..65, do: "r:local.tool-#{n}"
      long = ["mcp:" <> String.duplicate("t", 1021)]

      for tools <- [many, long] do
        assert {:error,
                %Prima.Refusal{
                  class: :invalid_argument,
                  reason: :unshowable_tools,
                  message:
                    "A key names at most 64 tools, each name at most 1024 bytes, so its " <>
                      "confirmation shows them all: name fewer tools on this key"
                }} =
                 Sanctum.Providers.Key.handle(ctx, %{
                   "action" => "create",
                   "name" => "wide",
                   "tools" => tools
                 })
      end

      assert {:error, :not_found} = Sanctum.ApiKey.get(ctx, "wide")

      assert {:ok, %{tools: tools}} =
               key_tool(ctx, %{
                 "action" => "create",
                 "name" => "wide",
                 "tools" => Enum.take(many, 64)
               })

      assert length(tools) == 64
    end

    test "a key create refused for ownership answers the ownership refusal and mints nothing",
         %{ctx: ctx} do
      Cyfr.Test.Lease.keep!()

      assert {:error, :not_owner} =
               key_tool_after_losing_slot(ctx, %{"action" => "create", "name" => "unowned-key"})

      Arca.ControlPlane.record(instance(), :unclaimed)
      assert {:error, :not_found} = Sanctum.ApiKey.get(ctx, "unowned-key")
    end

    test "a key rotation refused for ownership answers the ownership refusal and keeps the key",
         %{ctx: ctx} do
      {:ok, _} = key_tool(ctx, %{"action" => "create", "name" => "kept-key"})
      {:ok, %{key_prefix: prefix}} = Sanctum.ApiKey.get(ctx, "kept-key")
      Cyfr.Test.Lease.keep!()

      assert {:error, :not_owner} =
               key_tool_after_losing_slot(ctx, %{"action" => "rotate", "name" => "kept-key"})

      Arca.ControlPlane.record(instance(), :unclaimed)
      assert {:ok, %{key_prefix: ^prefix}} = Sanctum.ApiKey.get(ctx, "kept-key")
    end

    test "a key re-enable refused for ownership answers the ownership refusal and leaves it suspended",
         %{ctx: ctx} do
      {:ok, _} = key_tool(ctx, %{"action" => "create", "name" => "held-unowned"})
      {:ok, %{id: id}} = key_tool(ctx, %{"action" => "get", "name" => "held-unowned"})

      Ecto.Query.from(k in Arca.Schemas.ApiKey, where: k.id == ^id)
      |> Arca.Repo.update_all(set: [suspended: true])

      Cyfr.Test.Lease.keep!()

      assert {:error, :not_owner} =
               key_tool_after_losing_slot(ctx, %{"action" => "reenable", "key_id" => id})

      Arca.ControlPlane.record(instance(), :unclaimed)
      assert %{suspended: true} = Arca.Repo.get!(Arca.Schemas.ApiKey, id)
    end
  end

  # The key tool as `key_tool/2` reaches it, with this server's slot lost
  # once the person has confirmed: the write the confirmation lets through
  # is the one refused, not the confirmation.
  defp key_tool_after_losing_slot(ctx, args) do
    Sanctum.TestContext.confirming(ctx, fn
      %Context{confirmation_id: nil} = asking ->
        Provider.handle("key", asking, args)

      confirmed ->
        Arca.ControlPlane.record(instance(), :lost)
        Provider.handle("key", confirmed, args)
    end)
  end

  # ============================================================================

  describe "permission gates" do
    setup do
      restricted_ctx = %Context{
        instance: instance(),
        user_id: "restricted_user",
        athanor_id: "ath_test",
        permissions: MapSet.new([:execute]),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      {:ok, restricted_ctx: restricted_ctx}
    end

    test "key:list requires admin permission", %{restricted_ctx: ctx} do
      assert {:error, %Prima.Refusal{stage: :admission, reason: {:missing_permission, :admin}}} =
               Sanctum.Gate.call_external("key", ctx, %{"action" => "list"})
    end

    test "key:get requires admin permission", %{restricted_ctx: ctx} do
      assert {:error, %Prima.Refusal{stage: :admission, reason: {:missing_permission, :admin}}} =
               Sanctum.Gate.call_external("key", ctx, %{
                 "action" => "get",
                 "name" => "test-key"
               })
    end
  end

  # ============================================================================
  # Tincture Visibility Tool
  # ============================================================================

  describe "tincture_visibility set" do
    test "is an unknown action: publishing is profile.publish's", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("tincture_visibility", ctx, %{
          "action" => "set",
          "publisher" => "local",
          "name" => "test-tincture",
          "public" => true
        })

      assert err_msg(msg) =~ "Invalid tincture_visibility action"
    end
  end

  describe "tincture_visibility get" do
    test "reports private when no public profile exists", %{ctx: ctx} do
      {:ok, result} =
        Provider.handle("tincture_visibility", ctx, %{
          "action" => "get",
          "publisher" => "local",
          "name" => "nonexistent"
        })

      assert result.public == false
    end

    # A profile row whose kind is outside the closed vocabulary may be the
    # public one, so the tincture's visibility cannot be read: it is
    # refused in its own sentence, never told to publish over a record
    # that exists.
    test "a tincture whose one profile row is damaged is refused, never told it has no profile",
         %{ctx: ctx} do
      {:ok, _} =
        Arca.Test.Writers.put_profile(%{
          id: "prof_vis_dmg",
          athanor_id: ctx.athanor_id,
          source_ref: "t:local.vis-dmg",
          kind: "owner",
          label: "default",
          status: "active"
        })

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(p in Arca.Schemas.Profile,
            where: p.athanor_id == ^ctx.athanor_id and p.id == "prof_vis_dmg"
          ),
          set: [kind: "sideways"]
        )

      args = %{"action" => "get", "publisher" => "local", "name" => "vis-dmg"}

      assert Provider.handle("tincture_visibility", ctx, args) ==
               {:error, {:corrupt, {:profile, "prof_vis_dmg"}}}

      # As an MCP client receives it: a failed tool result carrying the
      # sentence whole.
      assert Emissary.MCP.Router.dispatch(ctx, %Prima.MCP.Message{
               type: :request,
               id: 1,
               method: "tools/call",
               params: %{"name" => "tincture_visibility", "arguments" => args}
             }) ==
               {:ok,
                %{
                  "content" => [
                    %{
                      "type" => "text",
                      "text" => "The stored profile is damaged and cannot be used."
                    }
                  ],
                  "isError" => true
                }}
    end

    # "No profiles" tells a person to grant it first; a store that could not
    # answer says nothing of the tincture's profiles, so it is refused.
    @tag :capture_log
    test "an outage is refused in its own sentence, never read as a tincture with no profile",
         %{ctx: ctx} do
      get = fn name ->
        Provider.handle("tincture_visibility", ctx, %{
          "action" => "get",
          "publisher" => "local",
          "name" => name
        })
      end

      assert {:ok,
              %{
                public: false,
                note:
                  "No profiles — grant it first; a public profile is published from its owner profile"
              }} =
               get.("vis-none")

      {:ok, _} =
        Arca.Test.Writers.put_profile(%{
          id: "prof_vis_owner_#{System.unique_integer([:positive])}",
          athanor_id: ctx.athanor_id,
          source_ref: "t:local.vis-owner",
          kind: "owner",
          label: "default",
          status: "active"
        })

      # A tincture with a profile but no public one is private, and is not
      # told it has none.
      assert {:ok, %{public: false} = private} = get.("vis-owner")
      refute Map.has_key?(private, :note)

      Arca.Repo.query!("ALTER TABLE profiles RENAME TO profiles_unavailable")

      assert {:error, {:unavailable, "Consent profiles"} = reason} = get.("vis-none")
      assert Sanctum.Refusals.render(reason) == "Consent profiles is unavailable — retry shortly"
    end

    test "reports public when an active public profile exists", %{ctx: ctx} do
      on_exit(fn ->
        nil
      end)

      {:ok, _} =
        Arca.Test.Writers.put_profile(%{
          id: "prof_vis_#{:rand.uniform(1_000_000)}",
          athanor_id: ctx.athanor_id,
          source_ref: "t:local.vis-test",
          kind: "public",
          label: "public",
          status: "active"
        })

      # The URL is derived from the athanor row (its slug/kind), so the row
      # behind the test context must exist.
      athanor = Sanctum.TestContext.athanor!()

      {:ok, result} =
        Provider.handle("tincture_visibility", ctx, %{
          "action" => "get",
          "publisher" => "local",
          "name" => "vis-test"
        })

      assert result.public == true
      assert is_binary(result.public_profile_id)
      # The finished public URL rides along, keyed by the owning athanor, so
      # no client composes the route shape itself.
      assert result.athanor == ctx.athanor_id
      segment = Sanctum.Tenancy.Athanors.route_slug(athanor)
      assert result.url == Prima.TinctureUrl.path(segment, "local", "vis-test")
    end
  end

  describe "profile plan over a lender it cannot read" do
    # The planner refuses a plan over a dependency's lender the store could
    # not answer, or whose profile row or head does not decode
    # (`Sanctum.Consent.Plan.plan/2`). `profile.plan` answers each typed,
    # so an MCP client receives a JSON-RPC error of its class in
    # `Sanctum.Unauthorized`'s sentence, and the call's decision records
    # that class, with nothing logged as a reason no table knows.
    @plan_dep "r:local.mcp-plan-dep"
    @plan_app "r:local.mcp-plan-app"

    setup %{ctx: ctx} do
      Arca.Cache.init()
      Cyfr.Test.SeedBundle.isolate!()

      ship_plan_entry!(ctx, "mcp-plan-dep", %{
        "needs" => %{
          "api_key" => %{
            "type" => "api_key:openai.com",
            "hosts" => ["api.openai.com"],
            "reason" => "to call the model with a key",
            "fields" => ["OPENAI_API_KEY"],
            "attach" => %{
              "in" => "header",
              "name" => "Authorization",
              "template" => "Bearer {value}"
            }
          }
        },
        "caps" => %{"egress" => %{"domains" => ["api.openai.com"]}}
      })

      ship_plan_entry!(ctx, "mcp-plan-app", %{
        "dependencies" => %{"static" => [%{"ref" => @plan_dep}]}
      })

      {:ok, key} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "mcp-plan-key-#{System.unique_integer([:positive])}",
          kind: "api_key",
          provider_hint: "openai.com",
          fields: %{"OPENAI_API_KEY" => "sk-plan"},
          destination: %{"hosts" => ["api.openai.com"]}
        })

      grant_plan_dep!(ctx, [%{need: "api_key", entry_id: key.id}])
      {:ok, [%{id: lender}]} = Sanctum.Consent.profiles(ctx, @plan_dep)

      # The lender lends: the plan offers it.
      assert {:ok, %{dependency_needs: [%{candidates: [%{profile_id: ^lender}]}]}} =
               Provider.handle("profile", ctx, %{"action" => "plan", "ref" => @plan_app})

      {:ok, lender: lender}
    end

    @tag :capture_log
    test "a lender the store cannot answer reaches an MCP client as an unavailable error",
         %{ctx: ctx} do
      # The app has no profile of its own, so the lender's is the one head
      # the plan reads.
      Arca.Repo.query!("ALTER TABLE consents RENAME TO consents_unavailable")

      {answer, decision, log} = plan_over_mcp(ctx)

      assert answer == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{
                 "code" => -33103,
                 "message" =>
                   "A profile that lends a key here cannot be read right now — try again."
               }
             }

      assert %{admission: :admitted, completion: :failed, completion_class: :unavailable} =
               decision

      refute log =~ "unexpected message"
    end

    test "a damaged lender reaches an MCP client as a corrupt error", %{
      ctx: ctx,
      lender: lender
    } do
      :ok = Sanctum.Test.ConsentFixtures.hand_edit_head!(ctx, lender, scope: "sideways")

      {answer, decision, log} = plan_over_mcp(ctx)

      assert answer == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{
                 "code" => -33104,
                 "message" =>
                   "A profile that lends a key here is damaged and cannot lend its key — " <>
                     "revoke profile #{lender} and grant it again."
               }
             }

      assert %{admission: :admitted, completion: :failed, completion_class: :corrupt} = decision
      refute log =~ "unexpected message"
    end
  end

  defp ship_plan_entry!(ctx, name, manifest) do
    {:ok, _entry} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", name, "1.0.0",
        manifest:
          Map.merge(manifest, %{
            "name" => name,
            "version" => "1.0.0",
            "publisher" => "local"
          }),
        wasm: Cyfr.Test.Guests.wasm(:reagent)
      )
  end

  defp grant_plan_dep!(ctx, bindings) do
    {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: @plan_dep})
    decisions = %{ref: @plan_dep, bindings: bindings}
    {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

    {:ok, _committed} =
      Sanctum.Consent.Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })
  end

  # `profile.plan` of the app as an MCP client calls it, under a request of
  # its own: the response the client receives (the router's answer encoded
  # as `Emissary.Web.MCPController` encodes it), the call's one decision,
  # and the log.
  defp plan_over_mcp(ctx) do
    ctx = %{ctx | request_id: Prima.UUID7.request_id()}

    {answer, log} =
      ExUnit.CaptureLog.with_log(fn ->
        Emissary.MCP.Router.dispatch(ctx, %Prima.MCP.Message{
          type: :request,
          id: 1,
          method: "tools/call",
          params: %{
            "name" => "profile",
            "arguments" => %{"action" => "plan", "ref" => @plan_app}
          }
        })
      end)

    response =
      case answer do
        {:ok, result} -> Prima.MCP.Message.encode_result(1, result)
        {:error, code, message} -> Prima.MCP.Message.encode_error(1, code, message)
        {:error, code, message, data} -> Prima.MCP.Message.encode_error(1, code, message, data)
      end

    assert {:ok, [decision]} =
             Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), ctx.request_id)

    {response, decision, log}
  end

  describe "tincture_visibility invalid action" do
    test "returns error for unknown action", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("tincture_visibility", ctx, %{"action" => "delete"})

      assert err_msg(msg) =~ "Invalid tincture_visibility action"
    end
  end

  # ============================================================================
  # Unknown Tool
  # ============================================================================

  describe "unknown tool" do
    test "returns error for unknown tool", %{ctx: ctx} do
      {:error, msg} = Provider.handle("unknown_tool", ctx, %{})
      assert err_msg(msg) =~ "Unknown tool"
    end
  end

  describe "tenant-scoped MCP actions — athanor-scoped vs athanor-less" do
    setup do
      scoped =
        Context.build(
          instance: instance(),
          user_id: "github|https://github.com|ext_user",
          namespace: "ext_ns",
          permissions: [:*],
          scope: :athanor,
          auth_method: :session,
          authenticated: true
        )
        |> Sanctum.TestContext.issuer!()

      unresolved =
        Context.build(
          instance: instance(),
          user_id: "ext_user",
          namespace: "ext_ns",
          athanor_id: nil,
          permissions: [:*],
          scope: :athanor,
          auth_method: :session,
          authenticated: true
        )

      {:ok, scoped: scoped, unresolved: unresolved}
    end

    test "key.create: athanor-scoped succeeds, athanor-less is fail-closed",
         %{scoped: scoped, unresolved: unresolved} do
      assert {:ok, _} =
               key_tool(scoped, %{"action" => "create", "name" => "ext-ok-key"})

      assert_fail_closed(fn ->
        Provider.handle("key", unresolved, %{"action" => "create", "name" => "ext-no-key"})
      end)
    end
  end

  # A tenant-scoped write must NOT succeed for an athanor-less context: it
  # either raises (the require_tenant! chokepoint) or returns
  # {:error, _} (the tenant_ok early-return). Never {:ok, _}.
  defp assert_fail_closed(fun) do
    result =
      try do
        fun.()
      rescue
        Sanctum.UnauthorizedError -> :raised
      end

    case result do
      :raised -> :ok
      {:error, _} -> :ok
      other -> flunk("expected fail-closed (raise or {:error,_}), got: #{inspect(other)}")
    end
  end

  # Providers answer typed reasons where the class is clear; the shared
  # renderer is the one spelling of every sentence, so assert through it.
  # Plain strings pass through unchanged.
  defp err_msg(reason) do
    Sanctum.Refusals.render(reason) ||
      flunk("unrenderable refusal: #{inspect(reason)}")
  end
end
