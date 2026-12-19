# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.VaultTest do
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Sanctum.Vault
  alias Sanctum.VaultReader

  # Where the fixtures' entries may go. The cases here read what they
  # entered, so their entries are disclosed.
  @destination %{"hosts" => ["db.example"], "scheme" => "https"}
  @destination_text ~s({"hosts":["db.example"],"scheme":"https"})

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    {:ok, ctx: Sanctum.TestContext.local(:prism)}
  end

  # A rebind's parameters as a test names them, its destination naming
  # any method and any path as null where it names none: a rebind names
  # both (`Sanctum.Vault.rebind/2` refuses one left out).
  defp bounded(%{destination: %{} = destination} = params),
    do: %{params | destination: Map.merge(%{"methods" => nil, "paths" => nil}, destination)}

  defp bounded(params), do: params

  defp create!(ctx, over \\ %{}) do
    params =
      Map.merge(
        %{
          name: "supabase-#{System.unique_integer([:positive])}",
          kind: "api_key",
          fields: %{"url" => "https://db.example", "anon_key" => "anon"},
          destination: @destination,
          disclose: true
        },
        over
      )

    {:ok, view} = create(ctx, params)
    view
  end

  defp actor(ctx), do: Sanctum.Context.actor(ctx)

  # An OAuth entry of a provider with a preset, holding no fields.
  defp oauth_params(over) do
    Map.merge(
      %{
        name: "oauth-#{System.unique_integer([:positive])}",
        kind: "oauth",
        provider_hint: "google",
        fields: %{},
        oauth_scopes: ["gmail.readonly"],
        destination: %{"hosts" => ["gmail.googleapis.com"]},
        disclose: true
      },
      over
    )
  end

  defp row!(ctx, id) do
    {:ok, row} = Arca.VaultStorage.get(actor(ctx), id)
    row
  end

  defp payload!(ctx, id) do
    row = row!(ctx, id)
    aad = Sanctum.CipherAAD.vault_entry(ctx.athanor_id, id, row.provider_hint)
    {:ok, plaintext} = Sanctum.Cipher.decrypt(ctx.instance, row.sealed_payload, aad)
    {:ok, payload} = Sanctum.Vault.Payload.decode(plaintext)
    payload
  end

  # A credential entered, or rotated, as a person enters it: under the
  # confirmation they proved (`Sanctum.TestContext.confirmed/3`), for
  # exactly the change the vault decides, the entry named as it names it.
  defp create(ctx, params),
    do: Vault.create(entering(ctx, "vault.create", params, params[:name]), params)

  defp rotate(ctx, %{id: id} = params) do
    case Arca.VaultStorage.get(actor(ctx), id) do
      {:ok, %{name: name}} -> Vault.rotate(entering(ctx, "vault.rotate", params, name), params)
      _missing -> Vault.rotate(ctx, params)
    end
  end

  defp entering(ctx, operation, params, name),
    do: Sanctum.TestContext.confirmed_change(ctx, operation, params, name)

  # A rebind its person confirmed: asked, proven and repeated as Prism
  # repeats a change once its person confirmed it
  # (`Sanctum.TestContext.confirming/2`).
  defp rebind_confirmed(ctx, params),
    do: Sanctum.TestContext.confirming(ctx, &Vault.rebind(&1, bounded(params)))

  # The pending confirmation whose secret `id` a signal answered.
  defp confirmation!(ctx, id) do
    {:ok, row} = Arca.PendingConfirmations.get(actor(ctx), Prima.Confirmation.ref(id))
    row
  end

  # The binding digest the entry `id` derives now.
  defp digest!(ctx, id) do
    {:ok, digest} = VaultReader.binding_digest(row!(ctx, id))
    digest
  end

  # The entry's fields as a run's credential line that chose it reads
  # them: the entry chosen for a need of every field it holds, its
  # material opened.
  defp read(ctx, id) do
    {:ok, entry} = Arca.VaultStorage.get(actor(ctx), id)
    fields = Jason.decode!(entry.field_names)
    need = %{provider: entry.provider_hint, fields: fields, scopes: [], attach: nil}

    with {:ok, chosen} <- VaultReader.chosen(ctx, id, need),
         {:ok, %{"fields" => material}} <- VaultReader.open(ctx, chosen),
         do: {:ok, material}
  end

  # A standing allow of the context's person for the reagent
  # `r:local.<name>`'s credential line, naming the entry `entry_id`, for
  # `caller`, until `until` (`nil`: always).
  defp allow!(ctx, entry_id, name, caller \\ "any", until \\ nil) do
    line = "credential key db.example"

    {:ok, _} =
      Arca.Questions.put_standing(
        actor(ctx),
        %{
          publisher: "local",
          kind: "r",
          name: name,
          line: line,
          declaration_digest: Sanctum.Questions.line_digest(line),
          caller: caller,
          effect: "allow",
          vault_entry_id: entry_id,
          until: until
        },
        verify: fn -> :ok end
      )

    "r:local." <> name
  end

  # A telemetry handler on every repo statement: the test process runs the
  # race's `act` once, at the first statement its `point` names, after that
  # statement ran.
  @doc false
  def race(_event, _measurements, metadata, %{test: test, point: point, act: act}) do
    if self() == test and Process.get(:rebind_race) == :armed and point.(metadata) do
      Process.put(:rebind_race, :fired)
      act.()
    end

    :ok
  end

  defp race!(point, act) do
    handler = "vault-rebind-race-#{System.unique_integer([:positive])}"
    config = %{test: self(), point: point, act: act}
    :ok = :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.race/4, config)
    on_exit(fn -> :telemetry.detach(handler) end)
    Process.put(:rebind_race, :armed)
  end

  describe "authorization class" do
    test "no vault mutation is reachable from an api_key surface", %{ctx: ctx} do
      key_ctx = %{ctx | auth_method: :api_key}

      assert {:error, {:surface_not_permitted, :api_key}} =
               Vault.create(key_ctx, %{name: "x", kind: "api_key"})

      assert {:error, {:surface_not_permitted, :api_key}} = Vault.rename(key_ctx, "vlt_x", "y")

      assert {:error, {:surface_not_permitted, :api_key}} =
               Vault.rotate(key_ctx, %{id: "vlt_x", fields: %{}, expected_payload_rev: 0})

      assert {:error, {:surface_not_permitted, :api_key}} = Vault.rebind(key_ctx, %{id: "vlt_x"})
      assert {:error, {:surface_not_permitted, :api_key}} = Vault.revoke(key_ctx, "vlt_x")
      assert {:error, {:surface_not_permitted, :api_key}} = Vault.delete(key_ctx, "vlt_x")
    end

    test "an API key's rotate through the vault tool is refused with where the change is made",
         %{ctx: ctx} do
      key_ctx = %{ctx | auth_method: :api_key}

      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                reason: {:consent_class_required, {:surface_not_permitted, :api_key}},
                message: message
              }} =
               Sanctum.Gate.call_external("vault", key_ctx, %{
                 "action" => "rotate",
                 "id" => "vlt_x",
                 "fields" => %{"OPENAI_API_KEY" => "sk-made-up"},
                 "expected_payload_rev" => 0
               })

      assert message == "Only a person signed in to CYFR can do this; an API key cannot."
      refute message =~ "this surface"
      refute message =~ "paired device"
    end

    test "a guest-planed context is refused before anything else", %{ctx: ctx} do
      guest = Sanctum.Context.enter_guest(ctx)

      assert {:error, :guest_plane} = Vault.create(guest, %{name: "x", kind: "api_key"})
      assert {:error, :guest_plane} = Vault.revoke(guest, "vlt_x")
    end
  end

  describe "a credential entry is a sensitive change" do
    setup %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)
      %{person: person}
    end

    test "entered from a session with no proof, it answers the signal and seals nothing",
         %{person: person} do
      params = %{
        name: "unproven",
        kind: "api_key",
        fields: %{"KEY" => "sk-unproven"},
        destination: @destination
      }

      assert {:error, {:confirmation_required, %{id: id, operation: "vault.create"}}} =
               Vault.create(person, params)

      assert is_binary(id)
      {:ok, listed} = Vault.list(person)
      refute Enum.any?(listed, &(&1.name == "unproven"))
    end

    # What a person confirming a key reads is in the stored preview the
    # proof's digest binds: where it may be sent, what it is stored as and
    # whether a reagent may read it, and never a value.
    defp asked_details(person, params) do
      assert {:error, {:confirmation_required, %{id: id, operation: "vault.create"}}} =
               Vault.create(person, params)

      record = confirmation!(person, id)
      assert {record.operation, record.action} == {"vault.create", "credential_entry"}
      preview = Jason.decode!(record.preview)
      assert preview["resource"] == params.name
      refute record.preview =~ "sk-shown"
      {id, preview["details"]}
    end

    test "a plain key's confirmation shows its host, its field and that no reagent reads it",
         %{person: person} do
      {id, details} =
        asked_details(person, %{
          name: "plain",
          kind: "api_key",
          fields: %{"API_KEY" => "sk-shown"},
          destination: %{"hosts" => ["api.plain.example"]}
        })

      assert details == %{
               "hosts" => ["api.plain.example"],
               "field_names" => ["API_KEY"],
               "disclosed" => "no"
             }

      # The proof confirms what was shown: the entry made is that binding.
      Sanctum.TestContext.prove!(person, id)

      assert {:ok, view} =
               Vault.create(%{person | confirmation_id: id}, %{
                 name: "plain",
                 kind: "api_key",
                 fields: %{"API_KEY" => "sk-shown"},
                 destination: %{"hosts" => ["api.plain.example"]}
               })

      made = row!(person, view.id)
      assert Vault.create_details(made.destination, %{"API_KEY" => ""}, false) == details
      assert made.attach_only == true
    end

    test "the provider a key names is in what is confirmed, and none where it names none",
         %{person: person} do
      key = %{
        name: "named",
        kind: "api_key",
        fields: %{"API_KEY" => "sk-shown"},
        destination: %{"hosts" => ["api.openai.com"]}
      }

      {id, details} = asked_details(person, Map.put(key, :provider_hint, "openai"))
      assert details["provider"] == "openai"
      Sanctum.TestContext.prove!(person, id)

      assert {:ok, %{provider_hint: "openai"}} =
               Vault.create(
                 %{person | confirmation_id: id},
                 Map.put(key, :provider_hint, "openai")
               )

      for none <- [%{}, %{provider_hint: ""}] do
        {_id, details} = asked_details(person, Map.merge(%{key | name: "unnamed"}, none))
        refute Map.has_key?(details, "provider")
      end
    end

    test "a field of another name, as a need gives it, is in what is confirmed",
         %{person: person} do
      {_id, details} =
        asked_details(person, %{
          name: "needed",
          kind: "api_key",
          fields: %{"OPENROUTER_API_KEY" => "sk-shown"},
          destination: %{"hosts" => ["openrouter.ai"]}
        })

      assert details["field_names"] == ["OPENROUTER_API_KEY"]
    end

    test "http, a port, methods and paths are each in what is confirmed", %{person: person} do
      {_id, details} =
        asked_details(person, %{
          name: "narrow",
          kind: "api_key",
          fields: %{"API_KEY" => "sk-shown"},
          destination: %{
            "hosts" => ["one.example", "two.example"],
            "scheme" => "http",
            "port" => 8080,
            "methods" => ["POST"],
            "paths" => ["/v1/"]
          }
        })

      assert details == %{
               "hosts" => ["one.example", "two.example"],
               "scheme" => "http",
               "port" => "8080",
               "methods" => ["POST"],
               "paths" => ["/v1/"],
               "field_names" => ["API_KEY"],
               "disclosed" => "no"
             }
    end

    test "that reagents may read it is in what is confirmed, and a bundle's field names",
         %{person: person} do
      {_id, details} =
        asked_details(person, %{
          name: "read",
          kind: "bundle",
          fields: %{"url" => "https://db.example", "anon_key" => "sk-shown"},
          destination: %{"hosts" => ["db.example"]},
          disclose: true
        })

      assert details == %{
               "hosts" => ["db.example"],
               "field_names" => ["anon_key", "url"],
               "disclosed" => "yes"
             }
    end

    test "every part a create's confirmation can show has its words on the card, in this order" do
      parts = ~w(hosts scheme port methods paths field_names disclosed)
      labels = Prima.Operation.labelled(Sanctum.Catalog.words("vault.create"), Enum.sort(parts))
      assert Enum.map(labels, &elem(&1, 0)) == parts
      for {part, label} <- labels, do: refute(label == part, part)
    end

    test "rotated from a session with no proof, the material stays", %{person: person} do
      view = create!(person, %{fields: %{"key" => "before"}})
      params = %{id: view.id, fields: %{"key" => "after"}, expected_payload_rev: 0}

      assert {:error, {:confirmation_required, %{operation: "vault.rotate"}}} =
               Vault.rotate(person, params)

      assert {:ok, %{"key" => "before"}} = read(person, view.id)
    end

    test "a rebind that lands after a rotation read the entry refuses the rotation in its write",
         %{person: person} do
      entry = create!(person)

      params = %{
        id: entry.id,
        fields: %{"anon_key" => "after", "url" => "https://db.example"},
        expected_payload_rev: entry.payload_rev
      }

      assert {:error, {:confirmation_required, %{id: id}}} = Vault.rotate(person, params)
      Sanctum.TestContext.prove!(person, id)

      # The rebind lands once the rotation has read the row: the field list
      # it checked is gone by its write.
      race!(
        fn %{source: source, query: query} ->
          source == "vault_entries" and String.starts_with?(query, "SELECT")
        end,
        fn -> {:ok, _} = Vault.rebind(person, %{id: entry.id, field_names: ["url"]}) end
      )

      assert {:error, :field_names_changed} =
               Vault.rotate(%{person | confirmation_id: id}, params)

      assert Process.get(:rebind_race) == :fired
      assert row!(person, entry.id).payload_rev == entry.payload_rev
      assert Jason.decode!(row!(person, entry.id).field_names) == ["url"]
    end

    # Field names are a set: a rebind that only reorders them, landing
    # after the rotation read the row, changes no field.
    test "a rebind that only reorders the field names leaves the rotation to land",
         %{person: person} do
      entry = create!(person)

      params = %{
        id: entry.id,
        fields: %{"url" => "after", "anon_key" => "other"},
        expected_payload_rev: entry.payload_rev
      }

      assert {:error, {:confirmation_required, %{id: id}}} = Vault.rotate(person, params)
      Sanctum.TestContext.prove!(person, id)

      race!(
        fn %{source: source, query: query} ->
          source == "vault_entries" and String.starts_with?(query, "SELECT")
        end,
        fn ->
          {:ok, _} = Vault.rebind(person, %{id: entry.id, field_names: ["url", "anon_key"]})
        end
      )

      assert {:ok, 1} = Vault.rotate(%{person | confirmation_id: id}, params)
      assert Process.get(:rebind_race) == :fired
    end

    test "a repeat refused for its field names ends the request it carried, pending or confirmed",
         %{person: person} do
      own = Sanctum.Test.People.athanor!(person.user_id)
      person = %{person | athanor_id: own.id}
      device = Sanctum.Test.Devices.paired!(person.user_id)
      {:ok, verified} = Sanctum.DeviceCerts.verify_request(device.certificate, device.ctx)
      ctx = Sanctum.TestContext.via(verified, :device)

      for proof <- [:pending, :confirmed] do
        entry = create!(person)

        args = %{
          "action" => "rotate",
          "id" => entry.id,
          "fields" => %{"url" => "https://db.example", "anon_key" => "new"},
          "expected_payload_rev" => entry.payload_rev
        }

        assert {:error, {:confirmation_required, %{id: id}}} =
                 Sanctum.Gate.call_external("vault", ctx, args)

        if proof == :confirmed, do: Sanctum.TestContext.prove!(person, id)
        {:ok, _} = Vault.rebind(person, %{id: entry.id, field_names: ["url"]})

        assert {:error, refusal} =
                 Sanctum.Gate.call_external("vault", %{ctx | confirmation_id: id}, args)

        assert inspect(refusal) =~ "field_names_changed"
        assert confirmation!(person, id).state == "cancelled"
        assert row!(person, entry.id).payload_rev == entry.payload_rev
      end

      assert {:ok, []} = Arca.PendingConfirmations.list_open(actor(person), person.user_id)
    end

    test "a rotation that renames a field is refused before anything is asked",
         %{person: person} do
      view = create!(person, %{fields: %{"key" => "before"}})
      params = %{id: view.id, fields: %{"other" => "after"}, expected_payload_rev: 0}

      # A change the write would refuse is not worth a passkey: nothing
      # waits on a confirmation, and the refusal names no rebind.
      assert {:error, :field_names_changed} = Vault.rotate(person, params)
      assert {:ok, []} = Arca.PendingConfirmations.list_open(actor(person), person.user_id)
      assert {:ok, %{"key" => "before"}} = read(person, view.id)
    end

    test "a grant started, or client credentials stored, from a session with no proof ask first; " <>
           "a grant for a provider with no client is refused for it before anything is asked",
         %{person: person} do
      grant = %{
        name: "Mail",
        provider: "google",
        scopes: ["mail"],
        destination: %{"hosts" => ["gmail.googleapis.com"]}
      }

      open = fn ->
        {:ok, rows} = Arca.PendingConfirmations.list_open(actor(person), person.user_id)
        Enum.map(rows, & &1.operation)
      end

      # No client is stored: the grant cannot go on, so nothing is asked and
      # nothing is written.
      assert Sanctum.Vault.OAuthGrant.authorize_url(person, grant) ==
               {:error, {:oauth_client_required, "google"}}

      assert open.() == []
      assert {:ok, []} = Vault.list(person)

      # Storing the client from a session with no proof asks first.
      assert {:error, {:confirmation_required, %{operation: "oauth.set_client"} = asked}} =
               Sanctum.ProviderCredentials.put(person, "google", "cid", "csec")

      assert asked |> Map.keys() |> Enum.sort() == [:expires_at, :id, :operation]
      assert {:ok, []} = Sanctum.ProviderCredentials.list(person)
      assert open.() == ["oauth.set_client"]

      # With a client stored, a grant from a session with no proof asks first.
      :ok = Sanctum.TestContext.put_provider_credentials(person, "google", "cid", "csec")

      assert {:error, {:confirmation_required, %{operation: "vault.authorize"} = asked}} =
               Sanctum.Vault.OAuthGrant.authorize_url(person, grant)

      assert asked |> Map.keys() |> Enum.sort() == [:expires_at, :id, :operation]
      assert "vault.authorize" in open.()
      assert {:ok, []} = Vault.list(person)
    end

    test "a confirmation enters its one credential: another name or other material asks again",
         %{person: person} do
      params = %{
        name: "one",
        kind: "api_key",
        fields: %{"KEY" => "sk-one"},
        destination: @destination
      }

      confirmed = entering(person, "vault.create", params, "one")

      other = %{params | fields: %{"KEY" => "sk-two"}}
      assert {:error, {:confirmation_required, _}} = Vault.create(confirmed, other)
      assert {:ok, %{name: "one"}} = Vault.create(confirmed, params)
    end

    test "renaming, revoking and deleting need the session alone", %{person: person} do
      view = create!(person)

      assert :ok = Vault.rename(person, view.id, "renamed-by-session")
      assert {:ok, _} = Vault.revoke(person, view.id)
      assert {:ok, _took} = Vault.delete(person, view.id)
    end
  end

  describe "an entry's name" do
    @name_rule "A name is text of at most 1024 bytes with no line break, tab or other control character."

    test "a rename to a name a confirmation preview cannot hold is refused as create's would be, " <>
           "and nothing changes",
         %{ctx: ctx} do
      view = create!(ctx, %{name: "work key"})

      for name <- ["Work\nkey", "tab\tkey", String.duplicate("k", 1025), ""] do
        assert Vault.rename(ctx, view.id, name) == {:error, {:invalid_argument, @name_rule}},
               inspect(name)
      end

      assert Vault.rename(ctx, view.id, nil) == {:error, {:invalid_argument, @name_rule}}
      assert {:ok, [%{id: id, name: "work key"}]} = Vault.list(ctx)
      assert id == view.id

      # Through the vault tool, the same refusal in the same words.
      assert Sanctum.Gate.call_external("vault", ctx, %{
               "action" => "rename",
               "id" => view.id,
               "name" => "Work\nkey"
             }) == {:error, {:invalid_argument, @name_rule}}

      # A name the preview holds is taken.
      assert :ok = Vault.rename(ctx, view.id, "Work key")
      assert {:ok, [%{name: "Work key"}]} = Vault.list(ctx)
    end

    test "create refuses the same names, before anything is stored", %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)

      for name <- ["Work\nkey", String.duplicate("k", 1025)] do
        params = %{
          name: name,
          kind: "api_key",
          fields: %{"KEY" => "k"},
          destination: @destination
        }

        assert Vault.create(person, params) == {:error, {:invalid_argument, @name_rule}}

        # Through the vault tool, as a page or a client reads it; and an
        # account's, before anything about its provider is.
        assert Sanctum.Gate.call_external("vault", person, %{
                 "action" => "create",
                 "name" => name,
                 "kind" => "api_key",
                 "fields" => %{"KEY" => "k"},
                 "destination" => @destination
               }) == {:error, {:invalid_argument, @name_rule}}

        assert Sanctum.Vault.OAuthGrant.authorize_url(person, %{
                 name: name,
                 provider: "google",
                 scopes: ["s"],
                 destination: @destination
               }) == {:error, {:invalid_argument, @name_rule}}
      end

      assert {:ok, []} = Vault.list(person)
    end
  end

  describe "a create refused for ownership" do
    test "answers the ownership refusal through the vault tool and seals nothing", %{ctx: ctx} do
      :ok = Cyfr.Test.Lease.keep!(ctx.instance)

      args = %{
        "action" => "create",
        "name" => "unowned-key",
        "kind" => "api_key",
        "fields" => %{"api_key" => "unowned-secret"},
        "destination" => %{"hosts" => ["api.example"]}
      }

      # The slot is lost after the confirmation is proven, before the write.
      result =
        Sanctum.TestContext.confirming(ctx, fn
          %Sanctum.Context{confirmation_id: nil} = asking ->
            Sanctum.Provider.handle("vault", asking, args)

          confirmed ->
            Arca.ControlPlane.record(confirmed.instance, :lost)
            Sanctum.Provider.handle("vault", confirmed, args)
        end)

      Arca.ControlPlane.record(ctx.instance, :unclaimed)
      assert {:error, :not_owner} = result

      assert {:ok, %{entries: entries}} =
               Sanctum.Provider.handle("vault", ctx, %{"action" => "list"})

      refute Enum.any?(entries, &(&1.name == args["name"]))
    end
  end

  describe "create + list" do
    test "creates sealed material and lists metadata only", %{ctx: ctx} do
      view = create!(ctx, %{name: "my-supabase"})

      assert view.name == "my-supabase"
      assert view.status == "active"
      assert view.field_names == ["anon_key", "url"]
      assert view.payload_rev == 0
      refute Map.has_key?(view, :sealed_payload)

      {:ok, listed} = Vault.list(ctx)
      assert Enum.any?(listed, &(&1.id == view.id))

      # The material actually resolves through the reader.
      assert {:ok, %{"url" => "https://db.example", "anon_key" => "anon"}} = read(ctx, view.id)
    end

    test "`list/1` and `status/1` name the standing allows that name each entry",
         %{ctx: ctx} do
      bound = create!(ctx)
      unbound = create!(ctx)
      first = allow!(ctx, bound.id, "first")
      second = allow!(ctx, bound.id, "second", "person")
      # An allow whose time has passed draws on nothing.
      allow!(ctx, unbound.id, "lapsed", "any", DateTime.add(DateTime.utc_now(), -60, :second))

      used_by = fn ->
        {:ok, listed} = Vault.list(ctx)
        Map.new(listed, &{&1.id, &1.used_by})
      end

      bound_ids = fn ->
        {:ok, entries} = Vault.status(ctx)
        Map.new(entries, &{&1.id, &1.bound})
      end

      assert used_by.() == %{
               bound.id => [%{asker: first, caller: "any"}, %{asker: second, caller: "person"}],
               unbound.id => []
             }

      assert bound_ids.() == %{bound.id => true, unbound.id => false}

      # Answers that cannot be read leave every entry's uses unknown, never
      # none, and the entries are still listed.
      Arca.Repo.query!("ALTER TABLE question_answers RENAME TO question_answers_unavailable")

      {unread, _log} = ExUnit.CaptureLog.with_log(used_by)
      Arca.Repo.query!("ALTER TABLE question_answers_unavailable RENAME TO question_answers")

      assert unread == %{bound.id => nil, unbound.id => nil}
    end

    test "a living name cannot be reused", %{ctx: ctx} do
      create!(ctx, %{name: "taken"})

      assert {:error, :name_taken} =
               create(ctx, %{name: "taken", kind: "api_key", destination: @destination})
    end

    test "an entry names its destination: none, or one off the grammar, is refused before anything is asked",
         %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)

      # Refused for its shape before any confirmation: nothing to confirm.
      assert {:error, :destination_required} =
               Vault.create(person, %{name: "nowhere", kind: "api_key", fields: %{"K" => "v"}})

      for destination <- [
            %{"hosts" => []},
            %{"hosts" => ["*"]},
            %{"hosts" => ["https://api.example.com"]},
            %{"hosts" => ["api.example.com"], "scheme" => "ftp"},
            %{"hosts" => ["api.example.com"], "paths" => ["v1"]},
            %{"hosts" => ["api.example.com"], "port" => 70_000},
            "api.example.com"
          ] do
        assert {:error, {:invalid_destination, _}} =
                 Vault.create(person, %{
                   name: "nowhere",
                   kind: "api_key",
                   fields: %{"K" => "v"},
                   destination: destination
                 })
      end

      assert {:error, :invalid_disclose} =
               Vault.create(person, %{
                 name: "nowhere",
                 kind: "api_key",
                 destination: @destination,
                 disclose: "yes"
               })

      assert {:ok, listed} = Vault.list(person)
      refute Enum.any?(listed, &(&1.name == "nowhere"))
    end

    test "an entry is attach-only unless created with disclose: true, and says where it goes",
         %{ctx: ctx} do
      {:ok, attached} =
        create(ctx, %{
          name: "attached",
          kind: "api_key",
          fields: %{"K" => "v"},
          destination: @destination
        })

      assert attached.attach_only == true
      assert attached.destination == @destination

      disclosed = create!(ctx, %{name: "disclosed"})
      assert disclosed.attach_only == false

      assert row!(ctx, attached.id).destination == @destination_text
      assert row!(ctx, attached.id).attach_only == true

      # The binding digest covers both: the same entry otherwise differs.
      {:ok, a} = VaultReader.binding_digest(row!(ctx, attached.id))
      {:ok, d} = VaultReader.binding_digest(%{row!(ctx, attached.id) | attach_only: false})
      refute a == d
    end

    test "unknown kinds are refused", %{ctx: ctx} do
      assert {:error, {:invalid_kind, _}} = Vault.create(ctx, %{name: "x", kind: "wand"})
    end

    test "has no login kind, and no entry names a program's destination", %{ctx: ctx} do
      assert {:error, {:invalid_kind, kinds}} =
               create(ctx, %{name: "claude", kind: "login", program: "claude"})

      refute "login" in kinds

      assert {:error, {:invalid_destination, {:unknown_key, "program"}}} =
               Vault.create(ctx, %{
                 name: "claude",
                 kind: "api_key",
                 fields: %{"K" => "v"},
                 destination: %{program: "claude"}
               })

      view = create!(ctx)

      assert {:error, {:invalid_destination, {:unknown_key, "program"}}} =
               Vault.rebind(ctx, %{id: view.id, destination: %{"program" => "claude"}})

      assert row!(ctx, view.id).destination == @destination_text
      assert {:ok, [_only]} = Vault.list(ctx)
    end
  end

  describe "what an external server definition may name, read from metadata alone" do
    test "a header's entry is one whose destination admits a POST to the server's URL",
         %{ctx: ctx} do
      exact = create!(ctx, %{destination: %{"hosts" => ["api.openai.com"], "paths" => ["/v1"]}})
      wild = create!(ctx, %{destination: %{"hosts" => ["*.example.com"]}})
      get_only = create!(ctx, %{destination: %{"hosts" => ["db.example"], "methods" => ["GET"]}})

      assert Vault.destination_matches?(ctx, exact.name, "https://api.openai.com/v1/mcp")
      # Another host, the host outside the entry's paths, and another scheme.
      refute Vault.destination_matches?(ctx, exact.name, "https://evil.example/mcp")
      refute Vault.destination_matches?(ctx, exact.name, "https://api.openai.com/v2/mcp")
      refute Vault.destination_matches?(ctx, exact.name, "http://api.openai.com/v1/mcp")

      # A wildcard host admits a name below it, never the name itself.
      assert Vault.destination_matches?(ctx, wild.name, "https://mcp.example.com/mcp")
      refute Vault.destination_matches?(ctx, wild.name, "https://example.com/mcp")

      # Streamable HTTP posts every request: an entry bound to GET is not sent.
      refute Vault.destination_matches?(ctx, get_only.name, "https://db.example/mcp")

      # Nothing was unsealed, so no use was recorded.
      for entry <- [exact, wild, get_only], do: assert(row!(ctx, entry.id).last_used_at == nil)
    end

    test "a missing, inactive or foreign entry covers no URL", %{ctx: ctx} do
      url = "https://db.example/mcp"
      revoked = create!(ctx)
      {:ok, _} = Vault.revoke(ctx, revoked.id)
      living = create!(ctx)

      refute Vault.destination_matches?(ctx, "absent", url)
      refute Vault.destination_matches?(ctx, revoked.name, url)
      refute Vault.destination_matches?(%{ctx | athanor_id: "ath_other"}, living.name, url)
      assert Vault.destination_matches?(ctx, living.name, url)
    end

    test "a rebind moves where the entry may be sent", %{ctx: ctx} do
      entry = create!(ctx)
      url = "https://db.example/mcp"
      assert Vault.destination_matches?(ctx, entry.name, url)

      {:ok, _} =
        rebind_confirmed(ctx, %{id: entry.id, destination: %{"hosts" => ["elsewhere.example"]}})

      refute Vault.destination_matches?(ctx, entry.name, url)
    end

    test "a backend's env entry is an active, disclosed one", %{ctx: ctx} do
      disclosed = create!(ctx)

      {:ok, attached} =
        create(ctx, %{
          name: "attached-#{System.unique_integer([:positive])}",
          kind: "api_key",
          fields: %{"K" => "v"},
          destination: @destination
        })

      revoked = create!(ctx)
      {:ok, _} = Vault.revoke(ctx, revoked.id)

      assert Vault.disclosed?(ctx, disclosed.name)
      refute Vault.disclosed?(ctx, attached.name)
      refute Vault.disclosed?(ctx, revoked.name)
      refute Vault.disclosed?(ctx, "absent")
      refute Vault.disclosed?(%{ctx | athanor_id: "ath_other"}, disclosed.name)

      # Disclosed by a rebind, the attach-only entry may be named.
      {:ok, _} = rebind_confirmed(ctx, %{id: attached.id, disclose: true})
      assert Vault.disclosed?(ctx, attached.name)

      for entry <- [disclosed, attached], do: assert(row!(ctx, entry.id).last_used_at == nil)
    end
  end

  describe "defaults" do
    test "the first entry of a provider is its default, and a second is not", %{ctx: ctx} do
      first = create!(ctx, %{provider_hint: "openai.com"})
      _second = create!(ctx, %{provider_hint: "openai.com"})
      other = create!(ctx, %{provider_hint: "anthropic.com"})

      # An entry naming no provider is no provider's default.
      _unnamed = create!(ctx)

      assert {:ok, defaults} = Vault.defaults(ctx)

      assert defaults == %{
               "anthropic.com" => %{vault_entry_id: other.id},
               "openai.com" => %{vault_entry_id: first.id}
             }
    end

    test "a tombstoned default is gone, and no other entry takes its place", %{ctx: ctx} do
      first = create!(ctx, %{provider_hint: "openai.com"})
      _second = create!(ctx, %{provider_hint: "openai.com"})
      kept = create!(ctx, %{provider_hint: "anthropic.com"})

      assert {:ok, _took} = Vault.delete(ctx, first.id)

      assert {:ok, %{"anthropic.com" => %{vault_entry_id: kept.id}}} == Vault.defaults(ctx)
    end

    test "another athanor's default is not answered", %{ctx: ctx} do
      theirs = Arca.Test.Actor.in_athanor("ath_other")

      for hint <- ["openai.com", "anthropic.com"] do
        {:ok, _entry} =
          Arca.VaultStorage.put(theirs, %{
            name: "theirs-#{hint}",
            kind: "api_key",
            provider_hint: hint,
            sealed_payload: "sealed",
            destination: @destination_text
          })
      end

      assert {:ok, %{}} == Vault.defaults(ctx)

      mine = create!(ctx, %{provider_hint: "openai.com"})

      assert {:ok, %{"openai.com" => %{vault_entry_id: mine.id}}} == Vault.defaults(ctx)
      assert {:ok, [_, _]} = Arca.VaultDefaults.list(theirs)
    end

    test "set_default moves a provider's default to an entry of the athanor, and moves no " <>
           "answer",
         %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)
      first = create!(person, %{provider_hint: "openai.com"})
      second = create!(person, %{provider_hint: "openai.com"})

      assert {:ok, %{provider_hint: "openai.com", vault_entry_id: id}} =
               Vault.set_default(person, %{provider_hint: "openai.com", entry_id: second.id})

      assert id == second.id
      assert {:ok, %{"openai.com" => %{vault_entry_id: ^id}}} = Vault.defaults(person)

      # An answer naming the second entry keeps naming it.
      asker = allow!(person, second.id, "openai-caller")

      assert {:ok, _} =
               Vault.set_default(person, %{provider_hint: "openai.com", entry_id: first.id})

      {:ok, listed} = Vault.list(person)
      uses = Map.new(listed, &{&1.id, &1.used_by})
      assert uses == %{first.id => [], second.id => [%{asker: asker, caller: "any"}]}
    end

    test "set_default refuses an entry of another provider or not active, a share and the " <>
           "entry it names, and a request naming no provider or no entry",
         %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)
      anthropic = create!(person, %{provider_hint: "anthropic.com"})
      openai = create!(person, %{provider_hint: "openai.com"})

      assert {:error, {:provider_mismatch, "openai.com"}} =
               Vault.set_default(person, %{provider_hint: "openai.com", entry_id: anthropic.id})

      for params <- [
            %{provider_hint: "openai.com"},
            %{provider_hint: "", entry_id: openai.id},
            %{entry_id: openai.id}
          ] do
        assert {:error, {:invalid_argument, _why}} = Vault.set_default(person, params),
               "#{inspect(params)} was accepted"
      end

      # A share is never a provider default: neither the share offered to
      # Alice nor the entry it names is an entry of her athanor.
      %{alice: alice, entry: shared, share: share} = Cyfr.Test.ShareFixtures.traders!()

      for entry_id <- [share.id, shared.id] do
        assert {:error, :not_found} =
                 Vault.set_default(alice.ctx, %{provider_hint: "openai.com", entry_id: entry_id})
      end

      assert {:ok, alice_defaults} = Vault.defaults(alice.ctx)
      refute Map.has_key?(alice_defaults, "openai.com")

      {:ok, _} = Vault.revoke(person, openai.id)

      assert {:error, {:entry_unavailable, "revoked"}} =
               Vault.set_default(person, %{provider_hint: "openai.com", entry_id: openai.id})

      # The session alone: a scoped key cannot reach it.
      assert {:error, _not_interactive} =
               Vault.set_default(%{person | auth_method: :api_key}, %{
                 provider_hint: "anthropic.com",
                 entry_id: anthropic.id
               })

      assert {:ok, %{"anthropic.com" => %{vault_entry_id: kept}}} = Vault.defaults(person)
      assert kept == anthropic.id
    end
  end

  describe "rotate changes material and not the binding" do
    test "replaces material under CAS; the binding digest does not move", %{ctx: ctx} do
      view = create!(ctx, %{fields: %{"key" => "old-material"}})
      digest = digest!(ctx, view.id)

      assert {:ok, 1} =
               rotate(ctx, %{
                 id: view.id,
                 fields: %{"key" => "new-material"},
                 expected_payload_rev: 0
               })

      # The binding digest stays: a rotation is no rebind.
      assert {:ok, %{"key" => "new-material"}} = read(ctx, view.id)
      assert digest!(ctx, view.id) == digest
    end

    test "a stale expected_payload_rev loses the race", %{ctx: ctx} do
      view = create!(ctx, %{fields: %{"key" => "v"}})

      assert {:error, :payload_conflict} =
               rotate(ctx, %{id: view.id, fields: %{"key" => "x"}, expected_payload_rev: 7})
    end

    test "a schema change is not a rotation", %{ctx: ctx} do
      view = create!(ctx, %{fields: %{"key" => "v"}})

      assert {:error, :field_names_changed} =
               rotate(ctx, %{
                 id: view.id,
                 fields: %{"other" => "v"},
                 expected_payload_rev: 0
               })
    end

    test "rotating a needs_reauth entry reactivates it", %{ctx: ctx} do
      view = create!(ctx, %{fields: %{"key" => "v"}})
      {:ok, _} = Arca.VaultStorage.set_status(actor(ctx), view.id, "needs_reauth")

      assert {:ok, 1} =
               rotate(ctx, %{
                 id: view.id,
                 fields: %{"key" => "v2"},
                 expected_payload_rev: 0
               })

      {:ok, entry} = Arca.VaultStorage.get(actor(ctx), view.id)
      assert entry.status == "active"
    end

    test "a rotate that loses its compare-and-set leaves the entry whole", %{ctx: ctx} do
      view = create!(ctx, %{fields: %{"key" => "before"}})
      {:ok, _} = Arca.VaultStorage.set_status(actor(ctx), view.id, "needs_reauth")

      # The material write and the reactivation that goes with it are one
      # transaction: a lost race leaves neither, so the entry is still
      # readable at exactly the version it was readable at before.
      assert {:error, :payload_conflict} =
               rotate(ctx, %{
                 id: view.id,
                 fields: %{"key" => "after"},
                 expected_payload_rev: 7
               })

      {:ok, entry} = Arca.VaultStorage.get(actor(ctx), view.id)
      assert entry.status == "needs_reauth"
      assert entry.payload_rev == 0

      {:ok, _} = Arca.VaultStorage.set_status(actor(ctx), view.id, "active")
      assert {:ok, %{"key" => "before"}} = read(ctx, view.id)
    end
  end

  describe "rebind" do
    test "moves the derived digest, and the answers naming the entry stay", %{ctx: ctx} do
      view = create!(ctx)
      old_digest = digest!(ctx, view.id)
      asker = allow!(ctx, view.id, "consumer")

      assert {:ok, %{binding_digest: new_digest} = rebound} =
               rebind_confirmed(ctx, %{
                 id: view.id,
                 field_names: ["anon_key", "service_key", "url"]
               })

      assert new_digest != old_digest
      assert Map.keys(rebound) == [:binding_digest]

      {:ok, [listed]} = Vault.list(ctx)
      assert listed.used_by == [%{asker: asker, caller: "any"}]
    end

    test "a binding moves only from the digest it was read at, and a rebind derives its digest " <>
           "from what landed",
         %{ctx: ctx} do
      view = create!(ctx)
      {:ok, entry} = Arca.VaultStorage.get(actor(ctx), view.id)
      assert is_binary(entry.binding_digest)

      assert {:error, :binding_moved} =
               Arca.VaultStorage.move_binding(
                 actor(ctx),
                 view.id,
                 "sha256:stale",
                 %{field_names: ~s(["x"])}
               )

      assert {:ok, %{binding_digest: first}} =
               rebind_confirmed(ctx, %{id: view.id, field_names: ["anon_key", "region", "url"]})

      assert {:ok, %{binding_digest: digest}} =
               rebind_confirmed(ctx, %{
                 id: view.id,
                 field_names: ["anon_key", "service_key", "url"]
               })

      {:ok, row} = Arca.VaultStorage.get(actor(ctx), view.id)
      assert digest != first
      assert row.field_names == ~s(["anon_key","service_key","url"])
      assert row.binding_digest == digest
      assert {:ok, ^digest} = VaultReader.binding_digest(row)
    end

    test "moving the destination or the disclosure is a rebind: the digest moves",
         %{ctx: ctx} do
      view = create!(ctx)
      old_digest = digest!(ctx, view.id)

      assert {:ok, %{binding_digest: moved}} =
               Vault.rebind(ctx, %{
                 id: view.id,
                 destination: %{
                   "hosts" => ["db.example"],
                   "methods" => nil,
                   "paths" => ["/rest/v1/"]
                 }
               })

      refute moved == old_digest

      assert row!(ctx, view.id).destination ==
               ~s({"hosts":["db.example"],"paths":["/rest/v1/"],"scheme":"https"})

      assert {:ok, %{binding_digest: attached}} =
               Vault.rebind(ctx, %{id: view.id, disclose: false})

      refute attached == moved
      assert row!(ctx, view.id).attach_only == true

      assert {:error, {:invalid_destination, _}} =
               Vault.rebind(ctx, %{id: view.id, destination: %{"hosts" => []}})

      assert {:error, :invalid_disclose} = Vault.rebind(ctx, %{id: view.id, disclose: "no"})
    end

    test "a rebind's destination names its methods and its paths: one left out is refused, " <>
           "null admits any",
         %{ctx: ctx} do
      view = create!(ctx)
      before = row!(ctx, view.id).destination

      for omitted <- ["methods", "paths"] do
        destination =
          Map.delete(
            %{"hosts" => ["db.example"], "methods" => ["GET"], "paths" => ["/v1/"]},
            omitted
          )

        assert {:error, {:invalid_destination, {:omitted, ^omitted}}} =
                 Vault.rebind(ctx, %{id: view.id, destination: destination})

        assert row!(ctx, view.id).destination == before
      end

      assert {:ok, %{binding_digest: _}} =
               Vault.rebind(ctx, %{
                 id: view.id,
                 destination: %{"hosts" => ["db.example"], "methods" => nil, "paths" => nil}
               })

      assert row!(ctx, view.id).destination == ~s({"hosts":["db.example"],"scheme":"https"})
    end

    test "a rebind with no binding fields is refused", %{ctx: ctx} do
      view = create!(ctx)

      assert {:error, :no_binding_changes} = Vault.rebind(ctx, %{id: view.id})
    end

    test "a rebind that names one field twice is refused at the rebind, nothing written",
         %{ctx: ctx} do
      view = create!(ctx)
      before = row!(ctx, view.id)

      assert {:error, :field_named_twice} =
               Vault.rebind(ctx, %{id: view.id, field_names: ["url", "url"]})

      assert {:error, {:invalid_argument, "field_named_twice: " <> words}} =
               Sanctum.Gate.call_external("vault", ctx, %{
                 "action" => "rebind",
                 "id" => view.id,
                 "field_names" => ["url", "anon_key", "url"]
               })

      assert words =~ "names a field twice"
      assert row!(ctx, view.id) == before
    end

    test "rebind refuses changed OAuth endpoints before unsealing", %{ctx: ctx} do
      view = create!(ctx, oauth_params(%{oauth: %{"access_token" => "tok-live"}}))
      before = row!(ctx, view.id)

      elsewhere = %{
        "authorize_url" => "https://accounts.google.com/o/oauth2/v2/auth",
        "token_url" => "https://elsewhere.example/token"
      }

      # Whatever else it names, a rebind naming endpoints changes nothing:
      # the endpoints a refresh token is sent to are fixed with the entry.
      for params <- [
            %{id: view.id, oauth_endpoints: elsewhere},
            %{id: view.id, oauth_endpoints: elsewhere, oauth_scopes: ["gmail.send"]},
            %{id: view.id, oauth_endpoints: nil}
          ] do
        assert {:error, :endpoints_immutable} = Vault.rebind(ctx, params)
      end

      after_row = row!(ctx, view.id)
      assert after_row.binding_digest == before.binding_digest
      assert {:ok, before.binding_digest} == VaultReader.binding_digest(after_row)
      assert after_row.oauth_endpoints == before.oauth_endpoints
      assert after_row.oauth_scopes == before.oauth_scopes
      assert after_row.payload_rev == before.payload_rev
      assert after_row.last_used_at == before.last_used_at

      # Refused before the entry is read: an id that names nothing answers
      # the same refusal, not that nothing is there.
      assert {:error, :endpoints_immutable} =
               Vault.rebind(ctx, %{id: "vlt_nonexistent", oauth_endpoints: elsewhere})
    end

    test "an OAuth entry's scopes change only by re-authorization", %{ctx: ctx} do
      # The entry's token was granted for both scopes. Narrowing the column
      # alone would make one scope the whole grant, and the projection of
      # that one scope would then be served the token granted for both.
      view =
        create!(
          ctx,
          oauth_params(%{
            oauth: %{"access_token" => "tok-wide", "refresh_token" => "rt"},
            oauth_scopes: ["gmail.readonly", "gmail.send"]
          })
        )

      before = row!(ctx, view.id)

      assert {:error, :scopes_need_reauthorization} =
               Vault.rebind(ctx, %{id: view.id, oauth_scopes: ["gmail.readonly"]})

      after_row = row!(ctx, view.id)
      assert after_row.oauth_scopes == before.oauth_scopes
      assert after_row.binding_digest == before.binding_digest

      # So a need naming the one scope does not fit the entry, and is never
      # served the broad token.
      narrower = %{provider: "google", fields: [], scopes: ["gmail.readonly"], attach: nil}
      assert {:error, :entry_unfit} = VaultReader.token(ctx, view.id, narrower)

      # Refused before the entry is read, and whatever else the rebind names.
      assert {:error, :scopes_need_reauthorization} =
               Vault.rebind(ctx, %{id: "vlt_nonexistent", oauth_scopes: ["gmail.readonly"]})

      assert {:error, :scopes_need_reauthorization} =
               Vault.rebind(ctx, %{id: view.id, oauth_scopes: nil, field_names: ["note"]})

      assert row!(ctx, view.id).field_names == before.field_names

      # The field schema still rebinds; a disclosed field it adds is the
      # person's to confirm.
      assert {:ok, %{binding_digest: moved}} =
               rebind_confirmed(ctx, %{id: view.id, field_names: ["note"]})

      assert moved != before.binding_digest
    end
  end

  describe "a widening rebind is its person's to confirm" do
    setup %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)
      %{person: person}
    end

    test "a rebind that widens where the material may go or what a reagent reads asks " <>
           "first, and moves nothing until confirmed",
         %{person: person} do
      narrow = %{"hosts" => ["api.db.example"], "methods" => ["GET"], "paths" => ["/v1"]}

      for {stored, params} <- [
            # Another host, and a host pattern over the stored host.
            {%{destination: narrow},
             %{destination: Map.put(narrow, "hosts", ["api.db.example", "other.example"])}},
            {%{destination: narrow}, %{destination: Map.put(narrow, "hosts", ["*.db.example"])}},
            # Another method, and every method.
            {%{destination: narrow}, %{destination: Map.put(narrow, "methods", ["GET", "POST"])}},
            {%{destination: narrow}, %{destination: Map.delete(narrow, "methods")}},
            # Another path prefix, a wider one, every path, and a sibling.
            {%{destination: narrow}, %{destination: Map.put(narrow, "paths", ["/v1", "/v2"])}},
            {%{destination: Map.put(narrow, "paths", ["/v1/models"])}, %{destination: narrow}},
            {%{destination: narrow}, %{destination: Map.delete(narrow, "paths")}},
            {%{destination: narrow}, %{destination: Map.put(narrow, "paths", ["/v1x"])}},
            # Another port, another scheme.
            {%{destination: narrow}, %{destination: Map.put(narrow, "port", 8443)}},
            {%{destination: narrow}, %{destination: Map.put(narrow, "scheme", "http")}},
            # Disclosure turned on, and a disclosed field added.
            {%{disclose: false}, %{disclose: true}},
            {%{}, %{field_names: ["anon_key", "service_key", "url"]}},
            {%{}, %{field_names: ["anon_key", "region"]}}
          ] do
        view = create!(person, stored)
        before = row!(person, view.id)

        assert {:error, {:confirmation_required, %{id: id, operation: "vault.rebind"}}} =
                 Vault.rebind(person, params |> bounded() |> Map.put(:id, view.id)),
               inspect(params)

        assert confirmation!(person, id).state == "pending"
        assert row!(person, view.id) == before, inspect(params)
      end
    end

    test "a rebind that narrows the binding, or keeps what it admits, needs the session alone",
         %{person: person} do
      wide = %{"hosts" => ["db.example", "*.api.example"]}

      for {stored, params} <- [
            {%{destination: wide}, %{destination: %{"hosts" => ["db.example"]}}},
            {%{destination: wide}, %{destination: %{"hosts" => ["v1.api.example"]}}},
            {%{destination: wide}, %{destination: %{"hosts" => ["*.eu.api.example"]}}},
            {%{destination: wide}, %{destination: Map.put(wide, "methods", ["GET"])}},
            {%{destination: wide}, %{destination: Map.put(wide, "paths", ["/v1"])}},
            {%{destination: Map.put(wide, "paths", ["/v1"])},
             %{destination: Map.put(wide, "paths", ["/v1/models"])}},
            # The same admitted sets spelled out: the default port, every
            # method, the root path.
            {%{destination: wide},
             %{
               destination:
                 Map.merge(wide, %{
                   "port" => 443,
                   "methods" => Prima.Destination.methods(),
                   "paths" => ["/"]
                 })
             }},
            {%{}, %{disclose: false}},
            {%{}, %{field_names: ["url"]}},
            # An attach-only entry's field schema is read by no reagent.
            {%{disclose: false}, %{field_names: ["anon_key", "service_key", "url"]}}
          ] do
        view = create!(person, stored)
        before = row!(person, view.id)

        assert {:ok, %{binding_digest: digest}} =
                 Vault.rebind(person, params |> bounded() |> Map.put(:id, view.id)),
               inspect(params)

        refute digest == before.binding_digest
        assert row!(person, view.id).binding_digest == digest
      end

      {:ok, open} = Arca.PendingConfirmations.list_open(actor(person), person.user_id)
      refute Enum.any?(open, &(&1.operation == "vault.rebind"))
    end

    test "disclosed fields are compared as sets: fewer is the session's, a new name is growth",
         %{person: person} do
      view = create!(person, %{fields: %{"key" => "material", "url" => "https://db.example"}})
      assert view.field_names == ["key", "url"]

      # `url` dropped: fewer fields, the session alone.
      assert {:ok, _} = Vault.rebind(person, %{id: view.id, field_names: ["key"]})
      narrowed = row!(person, view.id)
      assert Jason.decode!(narrowed.field_names) == ["key"]

      # A name the entry does not disclose is growth, whatever order the
      # names it does disclose stand in beside it.
      assert {:error, {:confirmation_required, %{operation: "vault.rebind"}}} =
               Vault.rebind(person, %{id: view.id, field_names: ["region", "key"]})

      assert row!(person, view.id) == narrowed
    end

    test "a confirmed widening rebind moves the binding its person was shown, and nothing else",
         %{person: person} do
      view =
        create!(person, %{
          disclose: false,
          destination: %{"hosts" => ["db.example"], "paths" => ["/v1"]}
        })

      before = row!(person, view.id)

      params = %{
        id: view.id,
        destination: %{"hosts" => ["db.example", "files.example"], "methods" => ["GET"]},
        disclose: true,
        field_names: ["anon_key", "region", "url"]
      }

      assert {:error, {:confirmation_required, %{id: id}}} = Vault.rebind(person, bounded(params))

      record = confirmation!(person, id)
      assert {record.operation, record.action} == {"vault.rebind", "credential_entry"}
      preview = Jason.decode!(record.preview)
      assert preview["resource"] == view.name

      # The binding it moves to, every part a rebind moves, and what each
      # moved part was: the destination's admitted sets, the disclosure and
      # the field schema: no secret, and no material.
      assert preview["details"] == %{
               "scheme" => "https",
               "port" => "443",
               "hosts" => ["db.example", "files.example"],
               "hosts_before" => ["db.example"],
               "methods" => ["GET"],
               "methods_before" => Prima.Destination.methods(),
               "paths" => ["/"],
               "paths_before" => ["/v1"],
               "disclosed" => "yes",
               "disclosed_before" => "no",
               "field_names" => ["anon_key", "region", "url"],
               "field_names_before" => ["anon_key", "url"]
             }

      Sanctum.TestContext.prove!(person, id)

      assert {:ok, %{binding_digest: digest}} =
               Vault.rebind(%{person | confirmation_id: id}, bounded(params))

      assert confirmation!(person, id).state == "consumed"

      # What moved is what the preview showed, and what it did not show did
      # not move: the provider, the OAuth endpoints and scopes, the
      # material.
      moved = row!(person, view.id)

      assert moved.destination ==
               ~s({"hosts":["db.example","files.example"],"methods":["GET"],"scheme":"https"})

      assert {moved.attach_only, moved.field_names, moved.binding_digest} ==
               {false, ~s(["anon_key","region","url"]), digest}

      for column <- [
            :provider_hint,
            :oauth_endpoints,
            :oauth_scopes,
            :name,
            :kind,
            :status,
            :sealed_payload,
            :payload_rev
          ] do
        assert Map.fetch!(moved, column) == Map.fetch!(before, column), inspect(column)
      end

      assert Vault.rebind_details(before, moved) == preview["details"]
      assert {:ok, ^digest} = VaultReader.binding_digest(moved)
    end

    test "a proof moves its one binding: another entry, another destination, or a binding " <>
           "that moved under it asks again",
         %{person: person} do
      view = create!(person)
      other = create!(person)
      wider = %{id: view.id, destination: %{"hosts" => ["db.example", "files.example"]}}

      assert {:error, {:confirmation_required, %{id: id}}} = Vault.rebind(person, bounded(wider))
      Sanctum.TestContext.prove!(person, id)
      proven = %{person | confirmation_id: id}

      for params <- [
            %{wider | id: other.id},
            %{wider | destination: %{"hosts" => ["db.example", "logs.example"]}},
            Map.put(wider, :disclose, false)
          ] do
        before = row!(person, params.id)

        assert {:error, {:confirmation_required, %{id: asked}}} =
                 Vault.rebind(proven, bounded(params)),
               inspect(params)

        refute asked == id
        assert row!(person, params.id) == before
      end

      # The binding moves before the proof is spent (a narrowing, the
      # session alone): the proof was given over the binding that was, and
      # is not spent on the one that is.
      assert {:ok, _} = Vault.rebind(person, %{id: view.id, field_names: ["url"]})
      moved = row!(person, view.id)

      assert {:error, {:confirmation_required, %{id: asked}}} =
               Vault.rebind(proven, bounded(wider))

      refute asked == id
      assert row!(person, view.id) == moved
      assert confirmation!(person, id).state == "confirmed"
    end

    test "a write that lost its compare-and-set and rolled back is retried, and spends the one " <>
           "proof the lost write did not",
         %{person: person} do
      view = create!(person)
      params = %{id: view.id, destination: %{"hosts" => ["db.example", "files.example"]}}

      assert {:error, {:confirmation_required, %{id: id}}} = Vault.rebind(person, bounded(params))
      Sanctum.TestContext.prove!(person, id)

      # In the binding move's transaction, once the proof is consumed and
      # before the compare-and-set, the row's digest is moved in that same
      # transaction: the compare-and-set loses, and its rollback takes the
      # consumption and the move back together, so the retry reads the
      # binding the proof was given over and finds the proof unspent.
      race!(
        fn %{source: source, query: query} ->
          source == "pending_confirmations" and String.starts_with?(query, "UPDATE")
        end,
        fn ->
          {1, _} =
            Arca.Repo.update_all(from(v in Arca.Schemas.VaultEntry, where: v.id == ^view.id),
              set: [binding_digest: "sha256:moved-in-the-lost-write"]
            )
        end
      )

      assert {:ok, %{binding_digest: digest}} =
               Vault.rebind(%{person | confirmation_id: id}, bounded(params))

      assert Process.get(:rebind_race) == :fired
      assert row!(person, view.id).binding_digest == digest
      assert confirmation!(person, id).state == "consumed"
    end

    test "a binding another rebind moved before the compare-and-set refuses the proof and " <>
           "asks again, spending nothing",
         %{person: person} do
      view = create!(person)
      params = %{id: view.id, destination: %{"hosts" => ["db.example", "files.example"]}}

      assert {:error, {:confirmation_required, %{id: id}}} = Vault.rebind(person, bounded(params))
      Sanctum.TestContext.prove!(person, id)

      # Just after the rebind read the entry, another rebind of it commits.
      race!(
        fn %{source: source, query: query} ->
          source == "vault_entries" and String.starts_with?(query, "SELECT")
        end,
        fn -> {:ok, _} = Vault.rebind(person, %{id: view.id, field_names: ["url"]}) end
      )

      assert {:error, {:confirmation_required, %{id: asked}}} =
               Vault.rebind(%{person | confirmation_id: id}, bounded(params))

      assert Process.get(:rebind_race) == :fired
      refute asked == id

      moved = row!(person, view.id)
      assert moved.field_names == ~s(["url"])
      assert moved.destination == @destination_text
      assert confirmation!(person, id).state == "confirmed"
    end
  end

  describe "an account whose value cannot be shown as it is" do
    test "is refused by that value's name, through the vault tool, and nothing is asked",
         %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)

      for p <- ["google", "acme"],
          do: :ok = Sanctum.TestContext.put_provider_credentials(person, p, "c", "s")

      account = %{
        "name" => "odd",
        "provider_hint" => "google",
        "oauth_scopes" => ["read"],
        "destination" => @destination
      }

      for {action, more} <- [
            {"authorize", %{}},
            {"create", %{"kind" => "oauth", "fields" => %{}}}
          ] do
        args =
          account
          |> Map.merge(more)
          |> Map.merge(%{"action" => action, "oauth_scopes" => ["re\tad"]})

        assert {:error, %Prima.Refusal{reason: {:not_shown, "scopes"}, message: sentence}} =
                 Sanctum.Gate.call_external("vault", person, args)

        assert sentence =~ "“Scopes” cannot be shown as it is"
        assert sentence =~ "a line break, a tab or another control character"
      end

      assert {:ok, []} = Arca.PendingConfirmations.list_open(actor(person), person.user_id)
    end
  end

  # What a widening shows of the binding as it stands is not the person's to
  # shorten in that ask, so its refusal says how to make room, and each way
  # out, taken, asks the change.
  describe "a widening too long to show whole" do
    setup do
      {person, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
      {:ok, person: person}
    end

    defp wide(hosts, paths), do: bounded_to(%{"hosts" => hosts, "paths" => paths})
    defp bounded_to(destination), do: Map.put(destination, "methods", nil)
    defp long_paths(numbers), do: for(n <- numbers, do: "/#{n}" <> String.duplicate("p", 1_000))

    test "for what it allows today is asked once it is narrowed, which asks nothing",
         %{person: person} do
      entry = create!(person, %{destination: wide(["api.example"], long_paths(10..25))})
      hosts = ["api.example", "more.example"]
      widen = &Vault.rebind(person, %{id: entry.id, destination: wide(hosts, &1)})

      assert {:error, %Prima.Refusal{reason: {:too_long, "paths_before"}} = refused} =
               widen.(long_paths(10..15))

      assert refused.message ==
               "This is too long to show in full where it is confirmed, so it is not asked. It " <>
                 "holds what this credential allows today beside what you ask. First narrow it " <>
                 "to less, which needs no confirmation, then make this change."

      assert {:ok, _narrowed} =
               Vault.rebind(person, %{
                 id: entry.id,
                 destination: wide(["api.example"], long_paths(10..10))
               })

      assert {:error, {:confirmation_required, _asked}} = widen.(long_paths(10..15))

      # What the person typed is theirs to shorten, by its own name.
      assert {:error, %Prima.Refusal{reason: {:too_long, "paths"}, message: sentence}} =
               widen.(long_paths(10..40))

      assert sentence =~ "Name fewer or shorter items under “Paths”."
    end

    # The way out is said the first time, for a part the ask did not name.
    test "for where it may go already, when only disclosure is asked, says to narrow it at once",
         %{person: person} do
      entry = create!(person, %{disclose: false})
      {:ok, long} = Vault.destination_text(wide(["db.example"], long_paths(10..39)))
      row = %{row!(person, entry.id) | destination: long}
      {:ok, digest} = VaultReader.binding_digest(row)

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(e in Arca.Schemas.VaultEntry, where: e.id == ^entry.id),
          set: [destination: long, binding_digest: digest]
        )

      disclose = fn -> Vault.rebind(person, %{id: entry.id, disclose: true}) end

      assert {:error, %Prima.Refusal{reason: {:too_long, "paths"}, message: sentence}} =
               disclose.()

      assert sentence =~ "First narrow it to less, which needs no confirmation"
      refute sentence =~ "Name fewer"

      assert {:ok, _narrowed} =
               Vault.rebind(person, %{
                 id: entry.id,
                 destination: wide(["db.example"], long_paths(10..10))
               })

      assert {:error, {:confirmation_required, _asked}} = disclose.()
    end

    # A credential an earlier CYFR let be bound past what is shown today.
    test "for an account connected before is asked once its binding is narrowed",
         %{person: person} do
      :ok = Sanctum.TestContext.put_provider_credentials(person, "google", "cid", "csec")
      entry = create!(person, oauth_params(%{oauth: %{"access_token" => "tok-live"}}))
      {:ok, long} = Vault.destination_text(wide(["gmail.googleapis.com"], long_paths(10..34)))
      row = %{row!(person, entry.id) | destination: long}
      {:ok, digest} = VaultReader.binding_digest(row)

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(e in Arca.Schemas.VaultEntry, where: e.id == ^entry.id),
          set: [destination: long, binding_digest: digest]
        )

      again = fn -> Sanctum.Vault.OAuthGrant.authorize_url(person, %{entry_id: entry.id}) end

      assert {:error, %Prima.Refusal{reason: {:too_long, "paths"}, message: sentence}} = again.()

      assert sentence =~
               "First narrow it to less, which needs no confirmation, then connect it again."

      assert {:ok, _narrowed} =
               Vault.rebind(person, %{
                 id: entry.id,
                 destination: wide(["gmail.googleapis.com"], long_paths(10..10))
               })

      assert {:error, {:confirmation_required, %{id: id}}} = again.()
      details = Jason.decode!(confirmation!(person, id).preview)["details"]
      assert {details["hosts"], details["disclosed"]} == {["gmail.googleapis.com"], "yes"}
    end

    test "for the scopes it holds is asked of a new credential that asks for fewer",
         %{person: person} do
      :ok = Sanctum.TestContext.put_provider_credentials(person, "google", "cid", "csec")
      entry = create!(person, oauth_params(%{oauth: %{"access_token" => "tok-live"}}))
      many = for n <- 10..74, do: "scope.#{n}"
      scopes = Jason.encode!(many)
      {:ok, digest} = VaultReader.binding_digest(%{row!(person, entry.id) | oauth_scopes: scopes})

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(e in Arca.Schemas.VaultEntry, where: e.id == ^entry.id),
          set: [oauth_scopes: scopes, binding_digest: digest]
        )

      ask = &Sanctum.Vault.OAuthGrant.authorize_url(person, &1)

      assert {:error, %Prima.Refusal{reason: {:too_long, "scopes"}, message: sentence}} =
               ask.(%{entry_id: entry.id})

      assert sentence =~
               "Connect the account as a new credential that asks for fewer, then delete this one."

      anew = %{
        name: "fewer",
        provider: "google",
        destination: %{"hosts" => ["gmail.googleapis.com"]}
      }

      assert {:error, {:confirmation_required, _asked}} =
               ask.(Map.put(anew, :scopes, Enum.take(many, 64)))

      # Scopes the request names are the person's to shorten.
      for asked <- [Map.put(anew, :scopes, many), %{entry_id: entry.id, scopes: many}] do
        assert {:error, %Prima.Refusal{reason: {:too_long, "scopes"}, message: sentence}} =
                 ask.(asked)

        assert sentence =~ "Name fewer or shorter items under “Scopes”."
      end

      assert {:error, {:confirmation_required, _asked}} =
               ask.(%{entry_id: entry.id, scopes: Enum.take(many, 2)})

      assert {:ok, _deleted} = Vault.delete(person, entry.id)
    end

    test "for the names of its fields is asked of two credentials in its place",
         %{person: person} do
      fields = fn numbers ->
        Map.new(numbers, &{"f#{&1}" <> String.duplicate("n", 1_000), "v"})
      end

      hosts =
        for n <- 1..8,
            do: "h#{n}.#{Enum.map_join(1..3, ".", fn _ -> String.duplicate("a", 60) end)}.example"

      entry =
        create!(person, %{
          kind: "bundle",
          fields: fields.(10..29),
          destination: wide(["api.example"], nil)
        })

      assert {:error, %Prima.Refusal{reason: {:too_long, "field_names"}, message: sentence}} =
               Vault.rebind(person, %{id: entry.id, destination: wide(hosts, nil)})

      assert sentence =~ "Add its fields again as two credentials or more, then delete this one."

      for {name, part} <- [{"one", 10..19}, {"two", 20..29}] do
        assert {:error, {:confirmation_required, _asked}} =
                 Vault.create(person, %{
                   name: name,
                   kind: "bundle",
                   fields: fields.(part),
                   destination: wide(hosts, nil)
                 })
      end

      assert {:ok, _deleted} = Vault.delete(person, entry.id)
    end
  end

  describe "an OAuth entry's endpoints are fixed when it is created" do
    test "a provider with a preset takes the preset's endpoints, and its token dispenses",
         %{ctx: ctx} do
      view = create!(ctx, oauth_params(%{oauth: %{"access_token" => "tok-live"}}))
      %{endpoints: preset} = Sanctum.Vault.OAuth.preset("google")

      assert Jason.decode!(row!(ctx, view.id).oauth_endpoints) == preset

      need = %{provider: "google", fields: [], scopes: ["gmail.readonly"], attach: nil}
      assert {:ok, "tok-live"} = VaultReader.token(ctx, view.id, need)
    end

    test "a provider with a preset and endpoints of its own, or one with neither, is refused",
         %{ctx: ctx} do
      given = %{
        "authorize_url" => "https://accounts.google.com/o/oauth2/v2/auth",
        "token_url" => "https://attacker.example/token"
      }

      assert {:error, :endpoints_preset_conflict} =
               create(ctx, oauth_params(%{name: "conflict", oauth_endpoints: given}))

      assert {:error, :endpoints_required} =
               create(ctx, oauth_params(%{name: "neither", provider_hint: "acme"}))

      {:ok, listed} = Vault.list(ctx)
      refute Enum.any?(listed, &(&1.name in ["conflict", "neither"]))
    end

    test "an OAuth entry names its provider, whatever endpoints it names", %{ctx: ctx} do
      acme = %{
        "authorize_url" => "https://acme.example/authorize",
        "token_url" => "https://acme.example/token"
      }

      for params <- [
            oauth_params(%{name: "no-hint", provider_hint: "", oauth_endpoints: acme}),
            oauth_params(%{name: "no-hint", oauth_endpoints: acme}) |> Map.delete(:provider_hint),
            oauth_params(%{name: "no-hint", provider_hint: ""})
          ] do
        assert {:error, :provider_required} = create(ctx, params)
      end

      {:ok, listed} = Vault.list(ctx)
      refute Enum.any?(listed, &(&1.name == "no-hint"))
    end

    test "a provider without a preset names endpoints held to the endpoint rule", %{ctx: ctx} do
      acme = %{
        "authorize_url" => "https://acme.example/authorize",
        "token_url" => "https://acme.example/token",
        "auth_style" => "header",
        "extra_params" => %{"audience" => "acme-api"},
        "provider" => "acme"
      }

      view = create!(ctx, oauth_params(%{provider_hint: "acme", oauth_endpoints: acme}))

      # Stored as the endpoint keys alone.
      assert Jason.decode!(row!(ctx, view.id).oauth_endpoints) == Map.delete(acme, "provider")

      plaintext = %{acme | "token_url" => "http://acme.example/token"}
      steering = put_in(acme, ["extra_params", "state"], "attacker-chosen")
      partial = Map.delete(acme, "authorize_url")

      for {endpoints, refusal} <- [
            {plaintext, :endpoints_must_use_https},
            {steering, {:reserved_extra_param, "state"}},
            {partial, :endpoints_required}
          ] do
        assert {:error, ^refusal} =
                 create(
                   ctx,
                   oauth_params(%{
                     name: "acme-bad",
                     provider_hint: "acme",
                     oauth_endpoints: endpoints
                   })
                 )
      end
    end

    # Endpoints are stored in clear and shown where an account is confirmed,
    # so an address that carries a secret is refused where it is read, here
    # and where an account is connected, and nothing is asked.
    test "an address that carries a secret, or does not read, is refused by its name",
         %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)
      :ok = Sanctum.TestContext.put_provider_credentials(person, "acme", "cid", "csec")

      account = %{
        "name" => "acme",
        "provider_hint" => "acme",
        "oauth_scopes" => ["read"],
        "destination" => %{"hosts" => ["api.acme.example"]}
      }

      fine = %{
        "authorize_url" => "https://acme.example/authorize?tenant=one",
        "token_url" => "https://acme.example/token"
      }

      for {key, address, reason} <- [
            {"token_url", "https://u:pw@acme.example/token?client_secret=planted",
             :secret_in_endpoint},
            {"token_url", "https://u@acme.example/token", :secret_in_endpoint},
            {"token_url", "https://acme.example/token?a=1&client%5Fsecret=planted",
             :secret_in_endpoint},
            {"authorize_url", "https://u:planted@acme.example/authorize", :secret_in_endpoint},
            {"authorize_url", "https://acme.example/a?key=planted", :secret_in_endpoint},
            {"authorize_url", "https://acme.example/a#access_token=planted", :secret_in_endpoint},
            {"token_url", "https://acme.example/to\nken", :unread_endpoint},
            {"authorize_url", "https://", :unread_endpoint}
          ],
          {action, more} <- [
            {"authorize", %{}},
            {"create", %{"kind" => "oauth", "fields" => %{}}}
          ] do
        args =
          account
          |> Map.merge(more)
          |> Map.merge(%{"action" => action, "oauth_endpoints" => Map.put(fine, key, address)})

        assert {:error, %Prima.Refusal{class: :invalid_argument} = refused} =
                 Sanctum.Gate.call_external("vault", person, args),
               address

        assert refused.reason == {reason, key}, address

        assert refused.message =~
                 if(key == "token_url", do: "The Token URL", else: "The Authorize URL")

        refute refused.message =~ "planted"
      end

      assert {:ok, []} = Arca.PendingConfirmations.list_open(actor(person), person.user_id)

      assert {:error, {:confirmation_required, _asked}} =
               Sanctum.Gate.call_external(
                 "vault",
                 person,
                 Map.merge(account, %{"action" => "authorize", "oauth_endpoints" => fine})
               )
    end

    # An account an earlier CYFR connected with such an address is never
    # shown with it: connecting it again says to make another, which asks.
    test "an account stored with a secret in an address is connected again as a new one",
         %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)
      :ok = Sanctum.TestContext.put_provider_credentials(person, "acme", "cid", "csec")

      fine = %{
        "authorize_url" => "https://acme.example/authorize",
        "token_url" => "https://acme.example/token"
      }

      entry = create!(person, oauth_params(%{provider_hint: "acme", oauth_endpoints: fine}))
      held = Jason.encode!(%{fine | "token_url" => "https://u:planted@acme.example/token"})

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(e in Arca.Schemas.VaultEntry, where: e.id == ^entry.id),
          set: [oauth_endpoints: held]
        )

      assert {:error, {:invalid_argument, sentence}} =
               Sanctum.Vault.OAuthGrant.authorize_url(person, %{entry_id: entry.id})

      assert sentence =~
               "Connect the account as a new credential without it, then delete this one."

      refute sentence =~ "planted"

      assert {:error, {:confirmation_required, _asked}} =
               Sanctum.Vault.OAuthGrant.authorize_url(person, %{
                 name: "anew",
                 provider: "acme",
                 scopes: ["read"],
                 endpoints: fine,
                 destination: @destination
               })

      assert {:ok, _deleted} = Vault.delete(person, entry.id)
    end

    test "another kind stores no endpoints, whatever it is given", %{ctx: ctx} do
      view = create!(ctx, %{oauth_endpoints: %{"token_url" => "https://other.example/token"}})

      assert row!(ctx, view.id).oauth_endpoints == nil
    end

    test "the refusals are said in their own words, never as an unavailable vault",
         %{ctx: ctx} do
      for {args, code} <- [
            {%{"provider_hint" => "google", "oauth_endpoints" => %{"token_url" => "https://x"}},
             "endpoints_preset_conflict"},
            {%{"provider_hint" => "acme"}, "endpoints_required"},
            {%{
               "provider_hint" => "acme",
               "oauth_endpoints" => %{
                 "authorize_url" => "http://acme.example/a",
                 "token_url" => "http://acme.example/t"
               }
             }, "endpoints_must_use_https"},
            {%{
               "provider_hint" => "acme",
               "oauth_endpoints" => %{
                 "authorize_url" => "https://acme.example/a",
                 "token_url" => "https://acme.example/t",
                 "extra_params" => %{"scope" => "everything"}
               }
             }, "reserved_extra_param"},
            {%{
               "oauth_endpoints" => %{
                 "authorize_url" => "https://acme.example/a",
                 "token_url" => "https://acme.example/t"
               }
             }, "provider_required"}
          ] do
        # Refused for its own shape before any confirmation is asked.
        call =
          Map.merge(%{"action" => "create", "name" => "wire-#{code}", "kind" => "oauth"}, args)

        answer = Sanctum.Providers.Vault.handle(ctx, call)

        assert {:error, message} = answer
        assert is_binary(message) and String.starts_with?(message, code <> ": "), inspect(answer)
      end

      view = create!(ctx, oauth_params(%{oauth: %{"access_token" => "t"}}))

      assert {:error, "endpoints_immutable: " <> _} =
               Sanctum.Providers.Vault.handle(ctx, %{
                 "action" => "rebind",
                 "id" => view.id,
                 "oauth_endpoints" => %{"token_url" => "https://elsewhere.example/token"}
               })

      assert {:error, "scopes_need_reauthorization: " <> _} =
               Sanctum.Providers.Vault.handle(ctx, %{
                 "action" => "rebind",
                 "id" => view.id,
                 "oauth_scopes" => ["gmail.send"]
               })
    end
  end

  describe "an OAuth entry's bundle across a rotate" do
    test "a rotate without a bundle keeps the entry's; one with a bundle replaces it",
         %{ctx: ctx} do
      held = %{"access_token" => "tok-live", "refresh_token" => "rt"}

      view = create!(ctx, oauth_params(%{fields: %{"note" => "n"}, oauth: held}))

      assert {:ok, 1} =
               rotate(ctx, %{id: view.id, fields: %{"note" => "n2"}, expected_payload_rev: 0})

      assert %{"fields" => %{"note" => "n2"}, "oauth" => ^held} = payload!(ctx, view.id)

      regranted = %{"access_token" => "tok-regranted", "refresh_token" => "rt-2"}

      assert {:ok, 2} =
               rotate(ctx, %{
                 id: view.id,
                 fields: %{"note" => "n2"},
                 oauth: regranted,
                 expected_payload_rev: 1
               })

      assert %{"oauth" => ^regranted} = payload!(ctx, view.id)
    end
  end

  describe "revoke + delete" do
    test "revoke names the reagents whose standing allow names the entry; the reader " <>
           "refuses next retrieval",
         %{ctx: ctx} do
      view = create!(ctx)
      other = create!(ctx)
      second = allow!(ctx, view.id, "second")
      first = allow!(ctx, view.id, "first")
      allow!(ctx, view.id, "first", "person")
      allow!(ctx, other.id, "elsewhere")

      assert {:ok, %{affected: [^first, ^second]}} = Vault.revoke(ctx, view.id)

      assert {:error, {:entry_unavailable, "revoked"}} = read(ctx, view.id)
    end

    test "delete tombstones, erases material, and frees the name", %{ctx: ctx} do
      view = create!(ctx, %{name: "reusable"})

      assert {:ok, _took} = Vault.delete(ctx, view.id)

      {:ok, row} = Arca.VaultStorage.get(actor(ctx), view.id)
      assert row.status == "tombstoned"
      assert row.sealed_payload == nil

      # The living-name unique index ignores tombstones.
      assert {:ok, _} =
               create(ctx, %{name: "reusable", kind: "api_key", destination: @destination})
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all, as the tool
  # answers a person who confirms.
  describe "what vault answers" do
    test "each success is its declared entry", %{ctx: ctx} do
      held = &Prima.Test.Answers.assert_answer(Sanctum.Provider, "vault", &1, &2, &3)

      vault = fn args ->
        Sanctum.TestContext.confirming(ctx, &Sanctum.Providers.Vault.handle(&1, args))
      end

      %{entry: %{id: id}} =
        held.(
          "create",
          "created",
          vault.(%{
            "action" => "create",
            "name" => "held",
            "kind" => "api_key",
            "provider_hint" => "openai.com",
            "fields" => %{"api_key" => "sk-held"},
            "destination" => %{"hosts" => ["api.openai.com"], "methods" => ["POST"]}
          })
        )

      allow!(ctx, id, "held")

      %{entries: [_ | _]} = held.("list", "listing", vault.(%{"action" => "list"}))
      held.("status", "statuses", vault.(%{"action" => "status"}))

      held.(
        "set_default",
        "default",
        vault.(%{"action" => "set_default", "provider_hint" => "openai.com", "entry_id" => id})
      )

      held.("rename", "renamed", vault.(%{"action" => "rename", "id" => id, "name" => "kept"}))

      held.(
        "rotate",
        "rotated",
        vault.(%{
          "action" => "rotate",
          "id" => id,
          "fields" => %{"api_key" => "sk-next"},
          "expected_payload_rev" => 0
        })
      )

      held.(
        "rebind",
        "rebound",
        vault.(%{
          "action" => "rebind",
          "id" => id,
          "destination" => %{"hosts" => ["api.openai.com"], "methods" => nil, "paths" => nil}
        })
      )

      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "client", "secret")

      held.(
        "authorize",
        "grant",
        vault.(%{
          "action" => "authorize",
          "name" => "mail",
          "provider_hint" => "google",
          "oauth_scopes" => ["gmail.readonly"],
          "destination" => %{"hosts" => ["gmail.googleapis.com"]}
        })
      )

      assert %{affected: ["r:local.held"]} =
               held.("revoke", "receipt", vault.(%{"action" => "revoke", "id" => id}))

      %{id: other} = create!(ctx)
      held.("delete", "receipt", vault.(%{"action" => "delete", "id" => other}))
    end

    # A receipt reads only what its entry requires: handed the least
    # answer, the card says what went.
    test "the receipts of a revoke and a delete read their least answers", %{ctx: ctx} do
      [tool] = Enum.filter(Sanctum.Provider.tools(), &(&1.name == "vault"))

      for {action, receipt} <- [
            {"revoke", &Sanctum.Providers.Vault.described_revoke/3},
            {"delete", &Sanctum.Providers.Vault.described_delete/3}
          ] do
        op = Enum.find(tool.operations, &(&1.action == action))
        %{entry: name} = least = Prima.Operation.example_answer(op, "receipt", :least)

        assert {:ok, %{details: %{"entry" => ^name, "shares" => "none"}}} =
                 receipt.(ctx, %{}, least)
      end
    end
  end

  # An entry offered through shares tells the shares' recipients, in other
  # athanors, what happened to it, once the change committed: by share id
  # and kind, under the owner as the acting person.
  describe "an entry's shares" do
    @shared %{
      "hosts" => ["api.example.com"],
      "methods" => ["GET"],
      "paths" => ["/v1/"],
      "scheme" => "https"
    }

    # The owner is a person their admission made, with their own athanor,
    # so their confirmations are proven as anyone's are.
    setup %{ctx: ctx} do
      n = System.unique_integer([:positive])

      {:ok, user} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|vault-share-#{n}",
          provider: "github",
          email: "terry#{n}@example.com",
          verified: true
        })

      own = Sanctum.Test.People.athanor!(user)

      terry = %{
        user: user,
        actor: %Prima.Actor{
          instance: ctx.instance,
          athanor_id: own.id,
          user_id: user.id,
          scope: :athanor
        }
      }

      ctx = %{ctx | user_id: user.id, athanor_id: own.id}

      view =
        create!(ctx, %{fields: %{"key" => "v1"}, destination: @shared, disclose: false})

      share = Arca.Test.Shares.share!(terry.actor, view.id)
      # The handler runs in the announcing process: a change has made its
      # announcements by the time it returns.
      Sanctum.Test.ShareAnnouncements.listen()
      {:ok, ctx: ctx, terry: terry, view: view, share: share}
    end

    # The event names the CYFR it happened in, for the bridge to deliver
    # it to that CYFR's people alone.
    defp announced(kind, share_id, user_id) do
      {:share_announced, kind,
       %{
         instance: Arca.Test.SuiteBoot.instance(),
         share_id: share_id,
         kind: kind,
         user_id: user_id
       }}
    end

    test "revoking or deleting a shared entry says first what it takes and answers what it " <>
           "took: each share by its id and audience, and the reagents no longer served",
         %{ctx: ctx, terry: terry, view: view, share: share} do
      asker = allow!(ctx, view.id, "consumer")
      share_id = share.id
      ended = [%{id: share_id, audience: "everyone on this CYFR"}]

      for act <- [:revoke, :delete] do
        assert {:ok, %{shares: ^ended, affected: [^asker]}} = Vault.impact(ctx, view.id, act)
      end

      assert {:ok, %{shares: ^ended, affected: [^asker]}} = Vault.revoke(ctx, view.id)
      assert Arca.Test.Shares.share_status(terry.actor, share_id) == "revoked"

      other = create!(ctx, %{fields: %{"key" => "v1"}, destination: @shared, disclose: false})
      again = Arca.Test.Shares.share!(terry.actor, other.id)
      again_id = again.id

      assert {:ok, %{shares: [%{id: ^again_id}], affected: []}} = Vault.delete(ctx, other.id)
    end

    for act <- [:revoke, :delete] do
      test "a #{act} names each share it ended by the audience of the row it revoked, read in " <>
             "its own transaction: a share moved after an earlier read is named where it went",
           %{ctx: ctx, terry: terry, view: view, share: share} do
        traders = Cyfr.Test.ShareFixtures.thread!([terry.user.id])
        moved = %{audience: "thread", thread_id: traders.id}
        named = Sanctum.Shares.audience_named(ctx, moved)

        race!(
          fn meta -> meta.source == "shares" and String.starts_with?(meta.query, "SELECT") end,
          fn ->
            {:ok, _} =
              Arca.Shares.set_audience(
                terry.actor,
                share.id,
                %{audience: "everyone", thread_id: nil},
                moved
              )
          end
        )

        assert {:ok, %{shares: [%{audience: ^named}]}} =
                 apply(Vault, unquote(act), [ctx, view.id])

        assert Process.get(:rebind_race) == :fired

        assert {:ok, %{status: "revoked", audience: "thread", thread_id: thread_id}} =
                 Arca.Shares.get(terry.actor, share.id)

        assert thread_id == traders.id
      end
    end

    test "a revoke whose read of the answers fails after its commit answers the revocation, " <>
           "its uses unread, never an error",
         %{ctx: ctx, terry: terry, view: view, share: share} do
      allow!(ctx, view.id, "consumer")
      share_id = share.id

      Arca.Repo.query!("ALTER TABLE question_answers RENAME TO question_answers_unavailable")

      {took, _log} = ExUnit.CaptureLog.with_log(fn -> Vault.revoke(ctx, view.id) end)
      Arca.Repo.query!("ALTER TABLE question_answers_unavailable RENAME TO question_answers")

      assert {:ok, %{shares: [%{id: ^share_id}], affected: :unread}} = took
      assert row!(ctx, view.id).status == "revoked"
      assert Arca.Test.Shares.share_status(terry.actor, share_id) == "revoked"
    end

    for action <- [:delete, :revoke] do
      test "a #{action} answers the entry's name as its transaction found it, renamed after " <>
             "the read before it",
           %{ctx: ctx, view: entry} do
        race!(
          fn meta ->
            meta.source == "vault_entries" and String.starts_with?(meta.query, "SELECT")
          end,
          fn -> :ok = Vault.rename(ctx, entry.id, "Travel vouchers") end
        )

        {:ok, receipt} = apply(Vault, unquote(action), [ctx, entry.id])
        assert Process.get(:rebind_race) == :fired
        assert row!(ctx, entry.id).name == "Travel vouchers"
        assert receipt.name == "Travel vouchers"
      end
    end

    test "a rotation announces rotated for each active share of the entry, and no other",
         %{ctx: ctx, terry: terry, view: view, share: share} do
      traders = Cyfr.Test.ShareFixtures.thread!([terry.user.id])

      revoked =
        Arca.Test.Shares.share!(terry.actor, view.id, %{audience: "thread", thread_id: traders.id})

      {:ok, _} =
        Arca.Shares.revoke(terry.actor, revoked.id, Map.take(revoked, [:audience, :thread_id]))

      other = create!(ctx, %{fields: %{"key" => "v1"}, destination: @shared, disclose: false})
      elsewhere = Arca.Test.Shares.share!(terry.actor, other.id)

      assert {:ok, 1} =
               rotate(ctx, %{id: view.id, fields: %{"key" => "v2"}, expected_payload_rev: 0})

      expected = announced(:rotated, share.id, terry.user.id)
      assert_receive ^expected

      for id <- [share.id, revoked.id, elsewhere.id] do
        refute_received {:share_announced, _kind, %{share_id: ^id}}
      end
    end

    test "a rebind announces rebound for each share it carried",
         %{ctx: ctx, terry: terry, view: view, share: share} do
      narrowed = %{@shared | "paths" => ["/v1/quotes/"]}

      assert {:ok, %{binding_digest: _}} =
               rebind_confirmed(ctx, %{id: view.id, destination: narrowed})

      expected = announced(:rebound, share.id, terry.user.id)
      assert_receive ^expected

      share_id = share.id

      refute_received {:share_announced, _kind, %{share_id: ^share_id}}
    end

    test "a revoke announces revoked for each share it revoked",
         %{ctx: ctx, terry: terry, view: view, share: share} do
      assert {:ok, _} = Vault.revoke(ctx, view.id)

      expected = announced(:revoked, share.id, terry.user.id)
      assert_receive ^expected
      assert Arca.Test.Shares.share_status(terry.actor, share.id) == "revoked"
    end

    test "a delete announces revoked for each share it revoked",
         %{ctx: ctx, terry: terry, view: view, share: share} do
      assert {:ok, _took} = Vault.delete(ctx, view.id)

      expected = announced(:revoked, share.id, terry.user.id)
      assert_receive ^expected
      assert Arca.Test.Shares.share_status(terry.actor, share.id) == "revoked"
    end

    test "the vault tool says why it refuses a rebind of a shared key, and moves nothing",
         %{ctx: ctx, terry: terry, view: view, share: share} do
      {:ok, before} = Arca.VaultStorage.get(terry.actor, view.id)

      for {args, sentence} <- [
            {%{"disclose" => true}, "shared: this key is shared, so it stays attach-only"},
            {%{"destination" => Map.put(@shared, "methods", nil)},
             "shared_destination_incomplete: this key is shared, so its destination must " <>
               "name methods and paths"}
          ] do
        call = Map.merge(%{"action" => "rebind", "id" => view.id}, args)

        assert {:error, ^sentence} =
                 Sanctum.TestContext.confirming(ctx, &Sanctum.Providers.Vault.handle(&1, call))

        assert {:ok, ^before} = Arca.VaultStorage.get(terry.actor, view.id)
        assert Arca.Test.Shares.share_status(terry.actor, share.id) == "active"
      end

      share_id = share.id
      refute_received {:share_announced, _kind, %{share_id: ^share_id}}
    end

    test "a refused change announces nothing", %{ctx: ctx, view: view, share: share} do
      assert {:error, :payload_conflict} =
               rotate(ctx, %{id: view.id, fields: %{"key" => "v2"}, expected_payload_rev: 7})

      share_id = share.id
      refute_received {:share_announced, _kind, %{share_id: ^share_id}}
    end
  end

  describe "broadcasts" do
    test "every mutation announces itself on the tenant vault topic", %{ctx: ctx} do
      Cyfr.Bus.subscribe(
        Sanctum.Context.actor(ctx),
        Cyfr.Bus.vault_changed(Sanctum.Context.actor(ctx))
      )

      view = create!(ctx)
      assert_receive %Cyfr.Bus.VaultEntryChanged{kind: :create}

      {:ok, _} =
        rotate(ctx, %{id: view.id, fields: view_fields(ctx, view), expected_payload_rev: 0})

      assert_receive %Cyfr.Bus.VaultEntryChanged{kind: :rotate}

      :ok = Vault.rename(ctx, view.id, "renamed")
      assert_receive %Cyfr.Bus.VaultEntryChanged{kind: :rename}

      {:ok, _} = Vault.revoke(ctx, view.id)
      assert_receive %Cyfr.Bus.VaultEntryChanged{kind: :revoke}
    end

    test "every global signal names its entry, and a rename names the name it vacated too", %{
      ctx: ctx
    } do
      # External MCP servers hold header templates that resolve an entry by
      # NAME at request time, so the reconciler matches servers by the names
      # a signal carries — a deleted row can no longer be read for its name,
      # and a template may still spell the name a rename vacated.
      Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.vault_changed_global())

      view = create!(ctx)
      original_name = view.name
      assert_receive %Cyfr.Bus.VaultEntryChanged{kind: :create, name: ^original_name}

      :ok = Vault.rename(ctx, view.id, "moved")

      assert_receive %Cyfr.Bus.VaultEntryChanged{
        kind: :rename,
        name: "moved",
        old_name: ^original_name
      }

      {:ok, _took} = Vault.delete(ctx, view.id)
      assert_receive %Cyfr.Bus.VaultEntryChanged{kind: :delete, name: "moved"}
    end

    defp view_fields(_ctx, view) do
      Map.new(view.field_names, fn name -> {name, "rotated"} end)
    end
  end
end
