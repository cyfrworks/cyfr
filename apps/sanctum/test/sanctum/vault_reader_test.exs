# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.VaultReaderTest do
  use ExUnit.Case, async: false

  require Ecto.Query

  alias Sanctum.CipherAAD
  alias Sanctum.Vault.Payload
  alias Sanctum.VaultReader

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp actor(ctx), do: Sanctum.Context.actor(ctx)

  # Where the material may go. The cases read what they minted, so an
  # entry here is disclosed unless the case says `attach_only: true`.
  @destination ~s({"hosts":["api.example.com"],"scheme":"https"})

  defp mint_material_entry(ctx, fields, over \\ %{}) do
    id = Prima.UUID7.generate_id("vlt")
    hint = Map.get(over, :provider_hint, "")
    aad = CipherAAD.vault_entry(ctx.athanor_id, id, hint)

    {:ok, json} = Payload.encode_material(fields, Map.get(over, :oauth))
    {:ok, sealed} = Sanctum.Cipher.encrypt(ctx.instance, json, aad)

    attrs = %{
      id: id,
      name: Map.get(over, :name, "entry-#{id}"),
      provider_hint: hint,
      kind: Map.get(over, :kind, "api_key"),
      field_names: Jason.encode!(Map.keys(fields) |> Enum.sort()),
      oauth_endpoints: Map.get(over, :oauth_endpoints),
      oauth_scopes: Map.get(over, :oauth_scopes),
      destination: Map.get(over, :destination, @destination),
      attach_only: Map.get(over, :attach_only, false),
      status: Map.get(over, :status, "active"),
      sealed_payload: sealed
    }

    {:ok, entry} = Arca.VaultStorage.put(actor(ctx), attrs)
    entry
  end

  # A secret line's need of the provider the cases name, reading `fields`.
  defp need(fields), do: %{provider: "example.com", fields: fields, scopes: [], attach: nil}

  # An OAuth need of `provider` for `scopes`.
  defp oauth_need(provider \\ "google", scopes \\ ["gmail.readonly"]),
    do: %{provider: provider, fields: [], scopes: scopes, attach: nil}

  defp last_used_at(ctx, entry) do
    {:ok, row} = Arca.VaultStorage.get(actor(ctx), entry.id)
    row.last_used_at
  end

  describe "secret/3 — material" do
    test "a mapped field the material lacks refuses the whole read", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{"url" => "https://db.example"}, %{
          provider_hint: "example.com"
        })

      :ok = set_entry!(entry, field_names: Jason.encode!(["anon_key", "url"]))

      # Never the partial map with the url alone, and never a silent skip.
      assert {:error, {:missing_field, "anon_key"}} =
               VaultReader.secret(ctx, entry.id, need(["url", "anon_key"]))
    end

    test "a non-active entry is unavailable", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{"k" => "v"}, %{
          provider_hint: "example.com",
          status: "needs_reauth"
        })

      assert {:error, {:entry_unavailable, "needs_reauth"}} =
               VaultReader.secret(ctx, entry.id, need(["k"]))
    end

    test "a reader in another athanor gets nothing, and not a different nothing", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{"k" => "v"}, %{name: "a-only", provider_hint: "example.com"})

      foreign = %{ctx | athanor_id: "ath_other"}

      # The entry's own athanor column says the row belongs to the test
      # tenant; what decides the read is the caller's actor, and the answer
      # is byte-identical to one for an id that exists nowhere — a
      # different refusal would confirm the entry exists somewhere else.
      assert {:error, :not_found} = VaultReader.secret(foreign, entry.id, need(["k"]))

      assert VaultReader.secret(foreign, entry.id, need(["k"])) ==
               VaultReader.secret(foreign, "vlt_nonexistent", need(["k"]))

      assert {:error, :not_found} =
               VaultReader.unseal_for(
                 ctx.instance,
                 "ath_other",
                 "a-only",
                 "https://api.example.com/mcp"
               )

      assert {:error, :not_found} =
               VaultReader.unseal_disclosed(ctx.instance, "ath_other", "a-only")

      # The same reads inside the owning athanor still answer.
      assert {:ok, %{"k" => "v"}} = VaultReader.secret(ctx, entry.id, need(["k"]))

      assert {:ok, %{"k" => "v"}} =
               VaultReader.unseal_for(
                 ctx.instance,
                 ctx.athanor_id,
                 "a-only",
                 "https://api.example.com/mcp"
               )

      assert {:ok, %{"k" => "v"}} =
               VaultReader.unseal_disclosed(ctx.instance, ctx.athanor_id, "a-only")
    end

    test "a payload with unknown keys is refused at decode", %{ctx: ctx} do
      id = Prima.UUID7.generate_id("vlt")
      aad = CipherAAD.vault_entry(ctx.athanor_id, id, "example.com")
      {:ok, sealed} = Sanctum.Cipher.encrypt(ctx.instance, ~s({"v":3,"fields":{},"extra":1}), aad)

      {:ok, entry} =
        Arca.VaultStorage.put(actor(ctx), %{
          id: id,
          name: "tampered",
          provider_hint: "example.com",
          kind: "api_key",
          field_names: Jason.encode!(["k"]),
          destination: @destination,
          attach_only: false,
          sealed_payload: sealed
        })

      assert {:error, {:invalid_payload, {:unknown_keys, ["extra"]}}} =
               VaultReader.secret(ctx, entry.id, need(["k"]))
    end
  end

  describe "an attach-only entry" do
    test "is refused disclosure_refused by secret/3 and token/3 before it is unsealed",
         %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{"k" => "v"}, %{
          attach_only: true,
          kind: "oauth",
          provider_hint: "google",
          oauth: %{"access_token" => "tok-attached"},
          oauth_scopes: Jason.encode!(["gmail.readonly"])
        })

      # Its sealed bytes replaced by ones that would not open: a refusal
      # that came after an unseal would say so.
      :ok = set_entry!(entry, sealed_payload: "not-a-ciphertext")

      before = last_used_at(ctx, entry)

      assert {:error, :disclosure_refused} =
               VaultReader.secret(ctx, entry.id, %{need(["k"]) | provider: "google"})

      assert {:error, :disclosure_refused} = VaultReader.token(ctx, entry.id, oauth_need())

      # Nothing was unsealed, so no use was recorded.
      assert last_used_at(ctx, entry) == before
    end

    test "disclosed later by a rebind, its fields are read", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{"k" => "v"}, %{
          attach_only: true,
          provider_hint: "example.com"
        })

      {:ok, digest} = VaultReader.binding_digest(%{entry | attach_only: false})

      {:ok, _} =
        Arca.VaultStorage.move_binding(
          actor(ctx),
          entry.id,
          entry.binding_digest,
          %{attach_only: false, binding_digest: digest}
        )

      assert {:ok, %{"k" => "v"}} = VaultReader.secret(ctx, entry.id, need(["k"]))
    end
  end

  defp set_entry!(entry, fields) do
    {1, _} =
      Arca.Repo.update_all(
        Ecto.Query.from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
        set: fields
      )

    :ok
  end

  describe "unseal_for/4 — an http server's header entry" do
    # Its sealed bytes replaced by ones that would not open: a refusal that
    # came after an unseal would say so instead.
    defp unopenable!(entry) do
      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
          set: [sealed_payload: "not-a-ciphertext"]
        )
    end

    test "answers the fields for a URL its destination admits, and records the use",
         %{ctx: ctx} do
      entry = mint_material_entry(ctx, %{"k" => "v"}, %{name: "hdr"})

      assert {:ok, %{"k" => "v"}} =
               VaultReader.unseal_for(
                 ctx.instance,
                 ctx.athanor_id,
                 "hdr",
                 "https://api.example.com/mcp"
               )

      assert %DateTime{} = last_used_at(ctx, entry)
    end

    test "refuses destination_mismatch for a URL outside its destination, before it is unsealed",
         %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{"k" => "v"}, %{
          name: "openai-key",
          destination: ~s({"hosts":["api.openai.com"],"paths":["/v1"],"scheme":"https"})
        })

      unopenable!(entry)
      before = last_used_at(ctx, entry)

      for url <- [
            # another host
            "https://evil.example/mcp",
            # the host, outside the entry's paths
            "https://api.openai.com/v2/mcp",
            # the host, another scheme
            "http://api.openai.com/v1/mcp",
            # the host, another port
            "https://api.openai.com:8443/v1/mcp",
            # the host, with user information
            "https://user@api.openai.com/v1/mcp",
            # no URL at all
            "not a url"
          ] do
        assert {:error, :destination_mismatch} =
                 VaultReader.unseal_for(ctx.instance, ctx.athanor_id, "openai-key", url),
               url
      end

      assert last_used_at(ctx, entry) == before

      # Inside the destination, the same row is read, and its bytes do not open.
      assert {:error, :unseal_failed} =
               VaultReader.unseal_for(
                 ctx.instance,
                 ctx.athanor_id,
                 "openai-key",
                 "https://api.openai.com/v1/mcp"
               )
    end

    test "a wildcard host admits a name below it and not the name itself", %{ctx: ctx} do
      mint_material_entry(ctx, %{"k" => "v"}, %{
        name: "wild",
        destination: ~s({"hosts":["*.example.com"],"scheme":"https"})
      })

      assert {:ok, %{"k" => "v"}} =
               VaultReader.unseal_for(
                 ctx.instance,
                 ctx.athanor_id,
                 "wild",
                 "https://mcp.example.com/mcp"
               )

      assert {:error, :destination_mismatch} =
               VaultReader.unseal_for(
                 ctx.instance,
                 ctx.athanor_id,
                 "wild",
                 "https://example.com/mcp"
               )
    end

    test "an attach-only entry is attached to its destination: a header is no disclosure",
         %{ctx: ctx} do
      mint_material_entry(ctx, %{"k" => "v"}, %{name: "attached", attach_only: true})

      assert {:ok, %{"k" => "v"}} =
               VaultReader.unseal_for(
                 ctx.instance,
                 ctx.athanor_id,
                 "attached",
                 "https://api.example.com/mcp"
               )
    end

    test "a missing or inactive entry is refused", %{ctx: ctx} do
      mint_material_entry(ctx, %{"k" => "v"}, %{name: "revoked", status: "revoked"})
      url = "https://api.example.com/mcp"

      assert {:error, :not_found} =
               VaultReader.unseal_for(ctx.instance, ctx.athanor_id, "absent", url)

      assert {:error, {:entry_unavailable, "revoked"}} =
               VaultReader.unseal_for(ctx.instance, ctx.athanor_id, "revoked", url)
    end
  end

  describe "unseal_disclosed/3 — a stdio backend's env entry" do
    test "answers a disclosed entry's fields", %{ctx: ctx} do
      entry = mint_material_entry(ctx, %{"k" => "v"}, %{name: "env"})

      assert {:ok, %{"k" => "v"}} =
               VaultReader.unseal_disclosed(ctx.instance, ctx.athanor_id, "env")

      assert %DateTime{} = last_used_at(ctx, entry)
    end

    test "refuses an attach-only entry disclosure_refused before it is unsealed", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{"k" => "v"}, %{name: "attach-only", attach_only: true})

      unopenable!(entry)
      before = last_used_at(ctx, entry)

      assert {:error, :disclosure_refused} =
               VaultReader.unseal_disclosed(ctx.instance, ctx.athanor_id, "attach-only")

      assert last_used_at(ctx, entry) == before
    end

    test "a missing or inactive entry is refused", %{ctx: ctx} do
      mint_material_entry(ctx, %{"k" => "v"}, %{name: "revoked-env", status: "revoked"})

      assert {:error, :not_found} =
               VaultReader.unseal_disclosed(ctx.instance, ctx.athanor_id, "absent")

      assert {:error, {:entry_unavailable, "revoked"}} =
               VaultReader.unseal_disclosed(ctx.instance, ctx.athanor_id, "revoked-env")
    end
  end

  describe "the binding digest" do
    test "covers the destination and the disclosure, and derives none without them",
         %{ctx: ctx} do
      entry = mint_material_entry(ctx, %{"k" => "v"})
      {:ok, digest} = VaultReader.binding_digest(entry)

      moved = %{entry | destination: ~s({"hosts":["other.example.com"],"scheme":"https"})}
      assert {:ok, other} = VaultReader.binding_digest(moved)
      refute other == digest

      assert {:ok, attached} = VaultReader.binding_digest(%{entry | attach_only: true})
      refute attached == digest

      for broken <- [
            %{entry | destination: nil},
            %{entry | destination: ~s({"hosts":[]})},
            %{entry | destination: "not json"},
            %{entry | attach_only: nil},
            Map.delete(entry, :destination)
          ] do
        assert {:error, :invalid_binding} = VaultReader.binding_digest(broken)
      end
    end
  end

  describe "token/3 — material" do
    @valid_oauth %{"access_token" => "tok-live"}
    @readonly Jason.encode!(["gmail.readonly"])

    test "dispenses a valid token without touching any provider", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{}, %{
          provider_hint: "google",
          oauth: @valid_oauth,
          oauth_scopes: @readonly
        })

      assert {:ok, "tok-live"} = VaultReader.token(ctx, entry.id, oauth_need())
    end

    test "a need of one provider never dispenses another's token", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{}, %{
          provider_hint: "google",
          oauth: @valid_oauth,
          oauth_scopes: @readonly
        })

      assert {:error, {:provider_mismatch, "github"}} =
               VaultReader.token(ctx, entry.id, oauth_need("github"))
    end

    test "an OAuth entry serves only the provider it names, and one naming none serves none",
         %{ctx: ctx} do
      acme = ~s({"authorize_url":"https://acme.example/a","token_url":"https://acme.example/t"})

      # An entry of one provider, created with its own endpoints, never
      # stands in for another's dispense, a preset provider's included.
      of_acme =
        mint_material_entry(ctx, %{}, %{
          provider_hint: "acme",
          oauth: @valid_oauth,
          oauth_endpoints: acme,
          oauth_scopes: @readonly
        })

      assert {:error, {:provider_mismatch, "google"}} =
               VaultReader.token(ctx, of_acme.id, oauth_need("google"))

      assert {:ok, "tok-live"} = VaultReader.token(ctx, of_acme.id, oauth_need("acme"))

      # An entry naming no provider, which a create refuses and the store
      # holds only as damage, serves no provider's dispense at all.
      of_none =
        mint_material_entry(ctx, %{}, %{
          provider_hint: "",
          oauth: @valid_oauth,
          oauth_endpoints: acme,
          oauth_scopes: @readonly
        })

      for provider <- ["google", "acme", ""] do
        assert {:error, {:provider_mismatch, ^provider}} =
                 VaultReader.token(ctx, of_none.id, oauth_need(provider))
      end
    end

    test "a need's scopes outside the entry's authorized scopes do not fit it", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{}, %{
          provider_hint: "google",
          oauth: @valid_oauth,
          oauth_scopes: Jason.encode!(["gmail.readonly"])
        })

      assert {:error, :entry_unfit} =
               VaultReader.token(
                 ctx,
                 entry.id,
                 oauth_need("google", ["gmail.readonly", "gmail.send"])
               )
    end

    test "a narrower need never dispenses the full-scope token", %{ctx: ctx} do
      # An entry holds one token, for its own scopes: the broader token is
      # never served for fewer, whether it is live or expired, and no
      # refresh is attempted for it.
      attempts = attach_refresh_counter()
      live = %{"access_token" => "tok-wide", "refresh_token" => "rt-1"}
      expired = Map.put(live, "expires_at", "2020-01-01T00:00:00Z")

      for oauth <- [live, expired] do
        entry =
          mint_material_entry(ctx, %{}, %{
            provider_hint: "google",
            oauth: oauth,
            oauth_endpoints: ~s({"token_url":"https://127.0.0.1:1/tok"}),
            oauth_scopes: Jason.encode!(["gmail.readonly", "gmail.send"])
          })

        assert {:error, :entry_unfit} =
                 VaultReader.token(ctx, entry.id, oauth_need("google", ["gmail.readonly"]))
      end

      assert :counters.get(attempts, 1) == 0

      # The whole need is still served the entry's own token.
      whole =
        mint_material_entry(ctx, %{}, %{
          provider_hint: "google",
          oauth: live,
          oauth_scopes: Jason.encode!(["gmail.readonly", "gmail.send"])
        })

      assert {:ok, "tok-wide"} =
               VaultReader.token(
                 ctx,
                 whole.id,
                 oauth_need("google", ["gmail.readonly", "gmail.send"])
               )
    end

    test "a need naming the entry's scopes in another order is the whole grant", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{}, %{
          provider_hint: "google",
          oauth: @valid_oauth,
          oauth_scopes: Jason.encode!(["gmail.readonly", "gmail.send"])
        })

      assert {:ok, "tok-live"} =
               VaultReader.token(
                 ctx,
                 entry.id,
                 oauth_need("google", ["gmail.send", "gmail.readonly"])
               )
    end

    test "a material entry without an oauth bundle has no token to dispense", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{"k" => "v"}, %{
          provider_hint: "google",
          oauth_scopes: @readonly
        })

      assert {:error, :no_oauth_material} = VaultReader.token(ctx, entry.id, oauth_need())
    end

    test "a key need carries no OAuth grant, whatever its entry holds", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{"k" => "v"}, %{
          provider_hint: "google",
          oauth: @valid_oauth,
          oauth_scopes: @readonly
        })

      before = last_used_at(ctx, entry)

      assert {:error, :no_oauth_material} =
               VaultReader.token(ctx, entry.id, %{oauth_need() | fields: ["k"], scopes: []})

      assert last_used_at(ctx, entry) == before
    end
  end

  describe "the chosen entry" do
    @need %{provider: "example.com", fields: ["anon_key"], scopes: [], attach: nil}

    test "secret/3 answers the need's fields from the person's chosen own entry", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{"anon_key" => "anon", "service_key" => "SECRET"}, %{
          provider_hint: "example.com"
        })

      assert {:ok, %{"anon_key" => "anon"} = fields} = VaultReader.secret(ctx, entry.id, @need)
      assert map_size(fields) == 1
      assert last_used_at(ctx, entry) != nil
    end

    test "an attach-only entry's secret never crosses, refused before it is unsealed",
         %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{"anon_key" => "anon"}, %{
          provider_hint: "example.com",
          attach_only: true
        })

      assert {:error, :disclosure_refused} = VaultReader.secret(ctx, entry.id, @need)
      assert last_used_at(ctx, entry) == nil
    end

    test "an entry lacking the need's fields does not fit; one of another provider serves no " <>
           "secret line, though its label only ranks an attached need",
         %{ctx: ctx} do
      other =
        mint_material_entry(ctx, %{"anon_key" => "a"}, %{provider_hint: "other.com"})

      fewer =
        mint_material_entry(ctx, %{"url" => "u", "key" => "k"}, %{provider_hint: "example.com"})

      assert VaultReader.fits?(other, @need)
      refute VaultReader.fits?(other, @need, :secret)
      refute VaultReader.fits?(fewer, @need)

      assert {:error, {:provider_mismatch, "example.com"}} =
               VaultReader.secret(ctx, other.id, @need)

      assert {:error, :entry_unfit} = VaultReader.secret(ctx, fewer.id, @need)
      assert last_used_at(ctx, other) == nil
      assert last_used_at(ctx, fewer) == nil
    end

    test "an entry another athanor holds is not found, and nothing of it is read", %{ctx: ctx} do
      {_ctx, other_ctx} = Sanctum.TestContext.two_contexts()

      theirs =
        mint_material_entry(other_ctx, %{"anon_key" => "theirs"}, %{provider_hint: "example.com"})

      assert {:error, :not_found} = VaultReader.chosen(ctx, theirs.id, @need)
      assert {:error, :not_found} = VaultReader.secret(ctx, theirs.id, @need)
      assert last_used_at(other_ctx, theirs) == nil
    end

    test "a revoked entry is unavailable, so its line asks again", %{ctx: ctx} do
      entry =
        mint_material_entry(ctx, %{"anon_key" => "a"}, %{
          provider_hint: "example.com",
          status: "revoked"
        })

      assert {:error, {:entry_unavailable, "revoked"}} = VaultReader.secret(ctx, entry.id, @need)
    end

    test "token/3 dispenses for the need's provider and exactly its scopes, from a disclosed " <>
           "entry",
         %{ctx: ctx} do
      oauth = %{provider: "google", fields: [], scopes: ["gmail.readonly"], attach: nil}

      entry =
        mint_material_entry(ctx, %{}, %{
          provider_hint: "google",
          oauth: %{"access_token" => "tok-chosen"},
          oauth_scopes: Jason.encode!(["gmail.readonly"])
        })

      assert {:ok, "tok-chosen"} = VaultReader.token(ctx, entry.id, oauth)

      assert {:error, :entry_unfit} =
               VaultReader.token(ctx, entry.id, %{oauth | scopes: ["gmail.send"]})

      assert {:error, {:provider_mismatch, "github"}} =
               VaultReader.token(ctx, entry.id, %{oauth | provider: "github"})

      unlabelled =
        mint_material_entry(ctx, %{}, %{
          provider_hint: "",
          oauth: %{"access_token" => "tok-unlabelled"},
          oauth_scopes: Jason.encode!(["gmail.readonly"])
        })

      assert {:error, {:provider_mismatch, "google"}} =
               VaultReader.token(ctx, unlabelled.id, oauth)

      assert {:error, :no_oauth_material} =
               VaultReader.token(ctx, entry.id, %{oauth | scopes: []})

      attached =
        mint_material_entry(ctx, %{}, %{
          provider_hint: "google",
          oauth: %{"access_token" => "tok-attached"},
          oauth_scopes: Jason.encode!(["gmail.readonly"]),
          attach_only: true
        })

      assert {:error, :disclosure_refused} = VaultReader.token(ctx, attached.id, oauth)
    end
  end

  defp attach_refresh_counter do
    counter = :counters.new(1, [:atomics])
    handler_id = "vault-reader-refresh-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:cyfr, :sanctum, :vault, :oauth_refresh],
      fn _event, _measure, %{status: status}, _cfg ->
        if status == :attempt, do: :counters.add(counter, 1, 1)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    counter
  end
end
