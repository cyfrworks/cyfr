# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.VaultLiveTest do
  @moduledoc """
  Tests sign-in gating, vault-entry server references, the create form
  and the entry it makes, the grants each row names, and management of
  operator OAuth client credentials on the Vault page.

  The create form makes an entry of whatever the person names, with no
  entry installed: a kind it makes, an optional label the installed
  entries' providers suggest, fields under any name, and a destination.
  A needs list that cannot be read suggests less and blocks nothing. Each
  row names the grants that bind its entry, or says nothing uses it, and
  says once when those grants cannot be read.

  Storing client credentials is a sensitive change: the page asks
  through its system layer, and nothing is stored until the person
  confirms the record; the browser then submits the same form again,
  which still holds what was typed, and the page stores it. The page
  holds no typed secret while it waits. Listing and removing them need
  the session alone.
  """
  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  # A reagent of the seated athanor naming `needs` (need name => type),
  # registered as an installed one is.
  defp install_needs!(name, needs), do: register!(name, "1.0.0", needs(needs))

  # A reagent release registered in the seated athanor as an installed
  # one is, its manifest naming itself.
  defp register!(name, version, manifest) do
    Cyfr.Test.SeedBundle.isolate!()

    manifest =
      Map.merge(manifest, %{
        "name" => name,
        "version" => version,
        "publisher" => "local"
      })

    {:ok, _} =
      Arca.Test.UnitFixtures.ship_and_register!(seed_ctx(), "r", "local", name, version,
        manifest: manifest,
        wasm: Cyfr.Test.Guests.wasm(:reagent),
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    :ok
  end

  # A manifest's needs block, each need's type as given and calling the
  # host `api.<provider>`, which the manifest's egress names; an OAuth need
  # names the scopes it reads, as a grant plan requires of one.
  defp needs(needs) do
    declared =
      Map.new(needs, fn {need, type} ->
        [_kind, provider] = String.split(type, ":", parts: 2)

        declared = %{
          "type" => type,
          "reason" => "to test the create form",
          "fields" => ["KEY"],
          "hosts" => ["api.#{provider}"]
        }

        if String.starts_with?(type, "oauth:"),
          do: {need, Map.put(declared, "scopes", ["read"])},
          else: {need, declared}
      end)

    hosts = declared |> Map.values() |> Enum.flat_map(& &1["hosts"]) |> Enum.uniq()
    caps = if hosts == [], do: %{}, else: %{"caps" => %{"egress" => %{"domains" => hosts}}}
    Map.put(caps, "needs", declared)
  end

  # The text of each element `selector` finds, as a person reads it: its
  # words, one space apart.
  defp texts(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
  end

  defp seed_ctx,
    do:
      Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(),
        user_id: "_test",
        athanor_id: seated_athanor().id,
        scope: :athanor
      )

  # The labels the create form suggests, as its list offers them.
  defp label_options(view) do
    view
    |> element("datalist#vault-create-labels")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("option")
    |> Enum.map(&(&1 |> LazyHTML.attribute("value") |> hd()))
  end

  # The create form's kinds, as `{value, words}` per option.
  defp kind_options(view) do
    view
    |> element(~s(#vault-create-form select[name="kind"]))
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("option")
    |> Enum.map(fn option ->
      [value] = LazyHTML.attribute(option, "value")
      {value, option |> LazyHTML.text() |> String.trim()}
    end)
  end

  # The material an entry holds, unsealed as the vault reads it.
  defp material!(ctx, id) do
    {:ok, row} = Arca.VaultStorage.get(Sanctum.Context.actor(ctx), id)
    aad = Sanctum.CipherAAD.vault_entry(ctx.athanor_id, id, row.provider_hint)

    {:ok, plaintext} =
      Sanctum.Cipher.decrypt(Arca.Test.SuiteBoot.instance(), row.sealed_payload, aad)

    {:ok, %{"fields" => fields}} = Sanctum.Vault.Payload.decode(plaintext)
    fields
  end

  @not_a_kind "Choose whether the entry is an API key or a bundle of fields"
  @uses_unread "Which grants use these entries could not be read right now."

  describe "GET /vault (unauthenticated)" do
    test "redirects to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/login"}}} =
               live(conn, athanor_path("/vault", "@nobody"))
    end
  end

  test "a vault entry shows the tool servers that read it through vault: headers", %{conn: conn} do
    user = test_user()
    own = Sanctum.Test.People.athanor!(user.user_id)

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: own.id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true
      )

    # Entering the credential is a sensitive change, made under the
    # confirmation its person proves (`Sanctum.TestContext.confirming/2`).
    {:ok, _} =
      Sanctum.TestContext.confirming(
        ctx,
        &Sanctum.Gate.call_external("vault", &1, %{
          "action" => "create",
          "name" => "bridge-token",
          "kind" => "api_key",
          "fields" => %{"TOKEN" => "t"},
          "destination" => %{"hosts" => ["example.com"]}
        })
      )

    {:ok, _} =
      Sanctum.Gate.call_external("mcp_servers", ctx, %{
        "action" => "create",
        "name" => "bridge",
        "config" => %{
          "url" => "https://example.com/mcp",
          "headers" => %{"Authorization" => "vault:bridge-token"}
        }
      })

    conn = log_in_user(conn, user, athanor_id: own.id)
    {_view, html} = mount_athanor(conn, "/vault", own)
    assert html =~ "bridge-token"
    assert html =~ "used by the tool server bridge"

    # the list verb carries the names — never the header values
    assert {:ok, %{servers: [server]}} =
             Sanctum.Gate.call_external("mcp_servers", ctx, %{"action" => "list"})

    assert server.vault_refs == ["bridge-token"]
    refute inspect(server) =~ "Authorization"
  end

  # A secret no rendered page holds by accident: a LiveView's element id and
  # session token are random base64url text, where three letters turn up.
  @client_secret "client secret: never rendered"

  # Submits the create form as typed, proves the record it waits on, and
  # submits it again when the page asks: the browser's resubmission.
  defp create_confirmed!(view, ctx, typed) do
    # A created entry closes the form; the next one opens it again.
    unless has_element?(view, "#vault-create-form"),
      do: render_click(view, "show_add", %{"mode" => "fields"})

    view |> form("#vault-create-form", typed) |> render_submit()

    assert {:ok, [%{ref: ref, operation: "vault.create"}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

    Sanctum.TestContext.prove!(ctx, ref)
    assert_push_event(view, "system_layer:resubmit", %{form: "vault-create-form"}, 2_000)
    view |> form("#vault-create-form", typed) |> render_submit()

    {:ok, entries} = Sanctum.Vault.list(ctx)
    Enum.find(entries, &(&1.name == typed["name"]))
  end

  test "a new entry names where it may go, nothing prefilled, attached unless disclosed",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {view, _html} = mount_athanor(conn, "/vault")
    render_click(view, "show_add", %{"mode" => "fields"})

    # The person types the destination: no host is offered, and a
    # reagent reading the value is off until they turn it on.
    hosts = ~s(#vault-create-form input[name="destination_hosts"])
    assert has_element?(view, hosts <> "[required]")
    refute view |> element(hosts) |> render() =~ ~r/value="[^"]+"/
    assert has_element?(view, ~s(#vault-create-form input[type="checkbox"][name="disclose"]))
    refute has_element?(view, ~s(#vault-create-form input[name="disclose"][checked]))

    ctx = seated_ctx(user)

    attached =
      create_confirmed!(view, ctx, %{
        "name" => "routed-#{System.unique_integer([:positive])}",
        "kind" => "api_key",
        "fields" => "TOKEN=t0k3n",
        "destination_hosts" => "API.example.com",
        "destination_paths" => "/v1/"
      })

    assert attached.destination == %{
             "hosts" => ["api.example.com"],
             "paths" => ["/v1/"],
             "scheme" => "https"
           }

    assert attached.attach_only == true

    disclosed =
      create_confirmed!(view, ctx, %{
        "name" => "read-#{System.unique_integer([:positive])}",
        "kind" => "api_key",
        "fields" => "TOKEN=t0k3n",
        "destination_hosts" => "db.example.com",
        "destination_port" => "8443",
        "disclose" => "true"
      })

    assert disclosed.destination == %{
             "hosts" => ["db.example.com"],
             "port" => 8443,
             "scheme" => "https"
           }

    assert disclosed.attach_only == false

    # Each row says where its entry goes, and whether reagents may read it.
    html = render(view)
    assert html =~ "https://api.example.com · /v1/"
    assert html =~ "https://db.example.com:8443"
    assert has_element?(view, ~s([data-test="entry-disclosure"]), "never handed to a reagent")

    # An attach-only entry's row, and the form's disclosure choice, say what
    # happens to the value instead: CYFR attaches it.
    assert has_element?(
             view,
             ~s([data-test="entry-disclosure"]),
             "CYFR attaches it to requests bound for its destination"
           )

    render_click(view, "show_add", %{"mode" => "fields"})

    assert view |> element("#vault-create-form") |> render() =~
             "CYFR attaches it to requests bound for the entry&#39;s destination"

    assert has_element?(view, ~s([data-test="entry-disclosure"]), "disclosed: reagents read it")
    Cyfr.Test.Sandbox.end_views()
  end

  describe "the create form" do
    test "the form creates an entry with no reagent installed", %{conn: conn} do
      Cyfr.Test.SeedBundle.isolate!()
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      assert {:ok, %{entries: []}} = PrismWeb.Ops.call_tool(ctx, "entry/list", %{})

      {view, _html} = mount_athanor(conn, "/vault")
      render_click(view, "show_add", %{"mode" => "fields"})

      # Every input the form asks for, and nothing a need decides.
      assert has_element?(view, ~s(#vault-create-form input[name="name"][required]))
      assert has_element?(view, ~s(#vault-create-form select[name="kind"][required]))
      assert kind_options(view) == [{"api_key", "API key"}, {"bundle", "Bundle of fields"}]
      assert has_element?(view, ~s(#vault-create-form textarea[name="fields"][required]))
      refute has_element?(view, ~s(#vault-create-form [name="need"]))
      assert label_options(view) == []

      key =
        create_confirmed!(view, ctx, %{
          "name" => "free-#{System.unique_integer([:positive])}",
          "kind" => "api_key",
          "fields" => "KEY=k1",
          "destination_hosts" => "api.example.com"
        })

      bundle =
        create_confirmed!(view, ctx, %{
          "name" => "bundle-#{System.unique_integer([:positive])}",
          "kind" => "bundle",
          "fields" => "URL=https://x.example.com\nKEY=k2",
          "destination_hosts" => "x.example.com"
        })

      assert Map.take(key, [:kind, :provider_hint, :field_names, :status]) ==
               %{kind: "api_key", provider_hint: "", field_names: ["KEY"], status: "active"}

      assert Map.take(bundle, [:kind, :provider_hint, :field_names, :status]) ==
               %{kind: "bundle", provider_hint: "", field_names: ["KEY", "URL"], status: "active"}

      assert render(view) =~ "Entry created."
    end

    test "the label is optional and suggests the installed entries' providers",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)

      install_needs!("vault-form-mixed", %{
        "model" => "api_key:openai.com",
        "store" => "bundle:supabase.com",
        "drive" => "oauth:google.com"
      })

      install_needs!("vault-form-again", %{"model" => "api_key:openai.com"})
      ctx = seated_ctx(user)
      {view, _html} = mount_athanor(conn, "/vault")
      render_click(view, "show_add", %{"mode" => "fields"})

      # Each provider of a kind the form makes once, sorted; an OAuth need's
      # is made through the OAuth form. The input takes them as suggestions
      # and requires none.
      assert label_options(view) == ["openai.com", "supabase.com"]

      assert has_element?(
               view,
               ~s(#vault-create-form input[name="provider_hint"][list="vault-create-labels"])
             )

      refute has_element?(view, ~s(#vault-create-form input[name="provider_hint"][required]))

      labelled =
        create_confirmed!(view, ctx, %{
          "name" => "labelled-#{System.unique_integer([:positive])}",
          "kind" => "api_key",
          "provider_hint" => " openai.com ",
          "fields" => "OPENAI_API_KEY=sk-1",
          "destination_hosts" => "api.openai.com"
        })

      unlabelled =
        create_confirmed!(view, ctx, %{
          "name" => "unlabelled-#{System.unique_integer([:positive])}",
          "kind" => "api_key",
          "provider_hint" => "",
          "fields" => "OPENAI_API_KEY=sk-2",
          "destination_hosts" => "api.openai.com"
        })

      assert {labelled.provider_hint, unlabelled.provider_hint} == {"openai.com", ""}

      # The labelled entry is its label's default, as the first of a label
      # is; the one with none is no provider's default.
      assert Sanctum.Vault.defaults(ctx) ==
               {:ok, %{"openai.com" => %{vault_entry_id: labelled.id}}}
    end

    test "a field named `API key` is stored as written", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      {view, _html} = mount_athanor(conn, "/vault")
      key = "xai-#{System.unique_integer([:positive])}"

      entry =
        create_confirmed!(view, ctx, %{
          "name" => "My xAI key",
          "kind" => "api_key",
          "fields" => "API key=#{key}",
          "destination_hosts" => "api.x.ai"
        })

      assert entry.field_names == ["API key"]
      assert material!(ctx, entry.id) == %{"API key" => key}
      assert has_element?(view, "td", "API key")
    end

    test "an unread needs list blocks nothing", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      install_needs!("vault-form-store", %{"store" => "bundle:supabase.com"})
      ctx = seated_ctx(user)
      {view, _html} = mount_athanor(conn, "/vault")

      # The entry list cannot be read, then the plans meet a store that
      # cannot answer: the form is drawn whole each time, suggesting nothing.
      for table <- ~w(entries vault_entries) do
        {_html, _log} =
          ExUnit.CaptureLog.with_log(fn ->
            hide_table!(table)
            html = render_click(view, "show_add", %{"mode" => "fields"})
            restore_table!(table)
            html
          end)

        assert has_element?(view, "#vault-create-form button[type=submit]", "Create entry"),
               table

        assert label_options(view) == [], table
        render_click(view, "show_add", %{"mode" => "fields"})
      end

      # An entry is made from the form drawn while nothing could be read.
      hide_table!("entries")

      {_html, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          render_click(view, "show_add", %{"mode" => "fields"})
        end)

      restore_table!("entries")

      made =
        create_confirmed!(view, ctx, %{
          "name" => "unread-#{System.unique_integer([:positive])}",
          "kind" => "bundle",
          "provider_hint" => "supabase.com",
          "fields" => "SUPABASE_URL=https://x.supabase.co\nSUPABASE_KEY=k",
          "destination_hosts" => "x.supabase.co"
        })

      assert {made.kind, made.provider_hint} == {"bundle", "supabase.com"}

      # Read again once the store answers, the label is suggested.
      render_click(view, "show_add", %{"mode" => "fields"})
      assert label_options(view) == ["supabase.com"]
    end

    test "a kind the form does not make is refused, and nothing is asked", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      {view, _html} = mount_athanor(conn, "/vault")
      render_click(view, "show_add", %{"mode" => "fields"})

      typed = %{
        "name" => "forged-#{System.unique_integer([:positive])}",
        "fields" => "KEY=k",
        "destination_hosts" => "api.example.com"
      }

      for forged <- [
            %{"kind" => "oauth"},
            %{"kind" => "login"},
            %{"kind" => "API key"},
            %{"kind" => ""},
            %{}
          ] do
        render_click(view, "lv:clear-flash", %{})
        html = render_submit(view, "create", Map.merge(typed, forged))
        assert html =~ @not_a_kind, "#{inspect(forged)} was not refused"
        assert open_records(ctx) == [], "#{inspect(forged)} was asked for"
      end

      assert {:ok, []} = Sanctum.Vault.list(ctx)
    end

    test "a create still asks a fresh confirmation, and nothing is stored until it is given",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      {view, _html} = mount_athanor(conn, "/vault")
      render_click(view, "show_add", %{"mode" => "fields"})
      key = "sk-waiting-#{System.unique_integer([:positive])}"

      typed = %{
        "name" => "confirmed-#{System.unique_integer([:positive])}",
        "kind" => "api_key",
        "fields" => "OPENAI_API_KEY=#{key}",
        "destination_hosts" => "api.openai.com"
      }

      view |> form("#vault-create-form", typed) |> render_submit()

      assert [%{ref: ref, operation: "vault.create"}] = open_records(ctx)
      prompt_id = "confirmation-" <> ref

      assert_push_event(
        view,
        "system_layer:mark",
        %{form: "vault-create-form", prompt: ^prompt_id},
        2_000
      )

      assert {:ok, []} = Sanctum.Vault.list(ctx)
      refute page_state(view) =~ key

      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-create-form"}, 2_000)
      view |> form("#vault-create-form", typed) |> render_submit()

      assert {:ok, [entry]} = Sanctum.Vault.list(ctx)
      assert {entry.name, entry.kind, entry.provider_hint} == {typed["name"], "api_key", ""}
      assert open_records(ctx) == []
      assert render(view) =~ "Entry created."
    end
  end

  describe "the grants that use an entry" do
    # A grant of `source` under `label` whose head binds `entry`, in
    # `status`.
    defp grant!(ctx, entry, source, label, status \\ "active") do
      {:ok, profile} =
        Arca.Test.Writers.put_profile(%{
          athanor_id: ctx.athanor_id,
          source_ref: source,
          kind: "owner",
          label: label,
          status: "active"
        })

      {:ok, _consent} =
        Arca.ConsentStorage.insert_revision(
          Arca.Test.SuiteBoot.instance(),
          %{
            athanor_id: ctx.athanor_id,
            profile_id: profile.id,
            revision: 1,
            scope: "versionless",
            pinned_version: "",
            invoke_mode: "open_inert",
            shape_digest: "sha256:shape",
            commit_digest: "sha256:commit",
            blob_digest: Prima.Digest.sha256("{}"),
            resolved_policy: "{}",
            activation: "{}",
            granted_by: "test",
            granted_via: "interactive"
          },
          [
            %{
              binding_key: source <> "|@ingress|default",
              vault_entry_id: entry.id,
              binding_digest: "sha256:bound"
            }
          ],
          nil
        )

      case status do
        "active" ->
          :ok

        "revoked" ->
          :ok = Arca.ProfileStorage.revoke_by_person(Sanctum.Context.actor(ctx), profile.id)

        status ->
          :ok =
            Arca.ProfileStorage.transition(Sanctum.Context.actor(ctx), profile.id, :any, status)
      end

      profile
    end

    # An entry of the athanor, made before the page opens.
    defp entry!(ctx, name) do
      {:ok, _} =
        Sanctum.TestContext.confirming(
          ctx,
          &Sanctum.Gate.call_external("vault", &1, %{
            "action" => "create",
            "name" => name,
            "kind" => "api_key",
            "fields" => %{"API key" => "k"},
            "destination" => %{"hosts" => ["api.x.ai"]}
          })
        )

      {:ok, entries} = Sanctum.Vault.list(ctx)
      Enum.find(entries, &(&1.name == name))
    end

    # The entry's name cell: its name, its id and the grants that use it.
    defp row(entry), do: ~s([data-test="entry-name"][data-id="#{entry.id}"])

    test "a row names each grant that binds it", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      grok = entry!(ctx, "My xAI key")
      other = entry!(ctx, "Spare xAI key")
      grant!(ctx, grok, "r:local.grok", "default")
      grant!(ctx, grok, "r:local.grok", "work")
      grant!(ctx, grok, "r:local.chat", "default")
      grant!(ctx, grok, "r:local.gone", "default", "revoked")
      grant!(ctx, other, "r:local.waiting", "default", "needs_consent")

      {view, _html} = mount_athanor(conn, "/vault")

      # By source, then label.
      assert texts(view, row(grok) <> ~s( [data-test="entry-use"])) == [
               "Used by chat",
               "Used by grok",
               "Used by grok (work)"
             ]

      refute has_element?(view, row(grok) <> ~s( [data-test="entry-unused"]))

      # A grant waiting on consent again, or revoked, is no use.
      assert texts(view, row(other) <> ~s( [data-test="entry-use"])) == []

      assert texts(view, row(other) <> ~s( [data-test="entry-unused"])) == [
               "Nothing uses it yet."
             ]

      refute has_element?(view, ~s([data-test="entry-uses-unread"]))
    end

    test "a row nothing binds says so", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      unused = entry!(ctx, "Unused key")

      {view, _html} = mount_athanor(conn, "/vault")

      assert texts(view, row(unused) <> ~s( [data-test="entry-unused"])) == [
               "Nothing uses it yet."
             ]

      assert texts(view, row(unused) <> ~s( [data-test="entry-use"])) == []
    end

    test "grants that cannot be read are said once above the rows, never as nothing using one",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      bound = entry!(ctx, "Bound key")
      unused = entry!(ctx, "Unused key")
      grant!(ctx, bound, "r:local.grok", "default")
      {view, _html} = mount_athanor(conn, "/vault")
      assert texts(view, row(bound) <> ~s( [data-test="entry-use"])) == ["Used by grok"]

      {_result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          hide_table!("consent_vault_refs")
          send(view.pid, :load)
          html = render(view)
          restore_table!("consent_vault_refs")
          html
        end)

      assert texts(view, ~s([data-test="entry-uses-unread"])) == [@uses_unread]
      refute has_element?(view, ~s([data-test="entry-use"]))
      refute has_element?(view, ~s([data-test="entry-unused"]))
      assert has_element?(view, row(bound), "Bound key")
      assert has_element?(view, row(unused), "Unused key")
    end
  end

  # A store that cannot answer for `table`, in the test's sandbox alone.
  defp hide_table!(table),
    do: Arca.Repo.query!("ALTER TABLE #{table} RENAME TO #{table}_unavailable")

  defp restore_table!(table),
    do: Arca.Repo.query!("ALTER TABLE #{table}_unavailable RENAME TO #{table}")

  test "a new entry with no host to go to is refused, and nothing waits on a record",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {view, _html} = mount_athanor(conn, "/vault")
    render_click(view, "show_add", %{"mode" => "fields"})

    view
    |> form("#vault-create-form", %{
      "name" => "nowhere-#{System.unique_integer([:positive])}",
      "kind" => "api_key",
      "fields" => "TOKEN=t0k3n",
      "destination_hosts" => " "
    })
    |> render_submit()

    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}

    assert {:ok, []} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

    assert {:ok, []} = Sanctum.Vault.list(ctx)
    Cyfr.Test.Sandbox.end_views()
  end

  test "OAuth client credentials are stored, listed by provider only, and removed", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {view, html} = mount_athanor(conn, "/vault")
    assert html =~ "OAuth client credentials"
    assert html =~ "No client credentials stored"

    render_click(view, "show_add", %{"mode" => "client"})

    typed = %{
      "provider" => "google",
      "client_id" => "abc.apps.googleusercontent.com",
      "client_secret" => @client_secret
    }

    view |> form("form[phx-submit=set_client]", typed) |> render_submit()

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: seated_athanor().id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true
      )

    # The change waits on its record, shown as this page's own; nothing is
    # stored, and neither the request's secret nor the client secret
    # appears in the page, its flash or its state.
    assert {:ok, [%{ref: ref, operation: "oauth.set_client"}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

    wait_until(fn -> render(view) =~ ~s(data-ref="#{ref}") end, 2_000, "the page's prompt")

    # The form that typed it is marked, in the browser, with the prompt it
    # asks under.
    prompt_id = "confirmation-" <> ref

    assert_push_event(
      view,
      "system_layer:mark",
      %{form: "vault-client-form", prompt: ^prompt_id},
      2_000
    )

    state = inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)
    refute state =~ @client_secret
    flash = inspect(:sys.get_state(view.pid).socket.assigns.flash)
    refute flash =~ "cnf_"
    refute flash =~ @client_secret
    rendered = render(view)
    assert rendered =~ "No client credentials stored"
    refute rendered =~ "cnf_"
    refute rendered =~ @client_secret

    assert {:error, _} =
             Sanctum.ProviderCredentials.fetch_for_oauth(
               Arca.Test.SuiteBoot.instance(),
               ctx.athanor_id,
               "google"
             )

    # Confirmed, the browser is asked to submit the form again, as typed;
    # the page lists the provider alone.
    Sanctum.TestContext.prove!(ctx, ref)
    assert_push_event(view, "system_layer:resubmit", %{form: "vault-client-form"}, 2_000)
    view |> form("form[phx-submit=set_client]", typed) |> render_submit()

    # Completed: every form marked with its prompt is emptied.
    assert_push_event(
      view,
      "system_layer:clear",
      %{prompt: ^prompt_id, form: "vault-client-form"},
      2_000
    )

    rendered = render(view)
    assert rendered =~ "google"
    refute rendered =~ "No client credentials stored"
    refute rendered =~ @client_secret
    refute rendered =~ "abc.apps.googleusercontent.com"

    assert {:ok,
            %{"client_id" => "abc.apps.googleusercontent.com", "client_secret" => @client_secret}} =
             Sanctum.ProviderCredentials.fetch_for_oauth(
               Arca.Test.SuiteBoot.instance(),
               ctx.athanor_id,
               "google"
             )

    assert {:ok, %{providers: [%{provider: "google"}]}} =
             Sanctum.Gate.call_external("oauth", ctx, %{"action" => "list"})

    view
    |> element("button[phx-click=ask_delete_client][phx-value-provider=google]")
    |> render_click()

    assert ask_card(view) == %{
             title: "Remove the client credentials for google?",
             sentence: "OAuth entries for google cannot refresh until new ones are stored.",
             label: "Remove credentials"
           }

    answer_ask(view)
    assert render(view) =~ "No client credentials stored"

    assert {:error, _} =
             Sanctum.ProviderCredentials.fetch_for_oauth(
               Arca.Test.SuiteBoot.instance(),
               ctx.athanor_id,
               "google"
             )

    # removing what is not there says so
    assert {:error, msg} =
             Sanctum.Gate.call_external("oauth", ctx, %{
               "action" => "delete_client",
               "provider" => "google"
             })

    assert msg =~ "No client credentials"
  end

  # With no browser address the return address is on the machine that
  # runs CYFR, and the page says where connecting can finish.
  @local_return "CYFR has no browser address, so the provider returns to this address on " <>
                  "the machine that runs CYFR, and connecting finishes only in a browser on " <>
                  "that machine."

  test "the return address says where connecting finishes, with no browser address alone",
       %{conn: conn} do
    conn = log_in_user(conn, test_user())
    {view, _html} = mount_athanor(conn, "/vault")
    local = Sanctum.Vault.OAuthGrant.redirect_uri(Arca.Test.SuiteBoot.instance())
    assert local =~ ~r{\Ahttp://localhost:\d+/}

    assert texts(view, ~s([data-test="client-redirect-uri"])) ==
             [
               "Register this return address with the provider's OAuth app: #{local} " <>
                 @local_return
             ]

    Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example.com"})
    {view, _html} = mount_athanor(conn, "/vault")
    browser = Sanctum.Vault.OAuthGrant.redirect_uri(Arca.Test.SuiteBoot.instance())
    assert browser =~ ~r{\Ahttps://cyfr\.example\.com/}

    assert texts(view, ~s([data-test="client-redirect-uri"])) ==
             ["Register this return address with the provider's OAuth app: #{browser}"]
  end

  describe "an OAuth grant for a provider with no client" do
    @client_needed "No OAuth client is set for google. Create one in google's developer " <>
                     "console, register this return address with it, then set its client id " <>
                     "and secret here."

    test "Start authorization says a client is needed, offers Set client for that provider " <>
           "with the return address to register, and asks nothing",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      {view, _html} = mount_athanor(conn, "/vault")
      ctx = seated_ctx(user)
      return_address = Sanctum.Vault.OAuthGrant.redirect_uri(Arca.Test.SuiteBoot.instance())

      render_click(view, "show_add", %{"mode" => "oauth"})

      # The presets are named where the endpoints are asked.
      assert texts(view, ~s([data-test="oauth-endpoints"])) ==
               ["Endpoints — preset for google; any other provider names its own"]

      view
      |> form("form[phx-submit=authorize_new]", %{
        "name" => "My Google",
        "provider" => "google",
        "scopes" => "openid",
        "destination_hosts" => "www.googleapis.com"
      })
      |> render_submit()

      assert texts(view, ~s([data-test="oauth-client-needed"] p)) ==
               [@client_needed, return_address]

      refute render(view) =~ "unavailable"
      assert open_records(ctx) == []

      view |> element(~s([data-test="oauth-set-client"])) |> render_click()

      assert has_element?(view, ~s(#vault-client-form input[name="provider"][value="google"]))

      assert texts(view, ~s([data-test="client-redirect-uri"])) ==
               [
                 "Register this return address with the provider's OAuth app: #{return_address} " <>
                   @local_return
               ]

      # Stored under its confirmation, the grant that waited on it is
      # offered again.
      typed = %{"provider" => "google", "client_id" => "cid", "client_secret" => @client_secret}
      view |> form("form[phx-submit=set_client]", typed) |> render_submit()
      [%{ref: ref, operation: "oauth.set_client"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-client-form"}, 2_000)
      view |> form("form[phx-submit=set_client]", typed) |> render_submit()

      assert has_element?(view, "form[phx-submit=authorize_new]")
      refute has_element?(view, ~s([data-test="oauth-client-needed"]))

      assert render(view) =~ "Client credentials stored for google. Start authorization again."
      Cyfr.Test.Sandbox.end_views()
    end

    test "Re-authorize on an entry whose provider's client was removed says a client is " <>
           "needed and offers Set client with the return address, and asks nothing",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      return_address = Sanctum.Vault.OAuthGrant.redirect_uri(Arca.Test.SuiteBoot.instance())

      {:ok, entry} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "My Google",
          kind: "oauth",
          provider_hint: "google",
          oauth_scopes: ["openid"],
          destination: %{"hosts" => ["www.googleapis.com"]}
        })

      {view, _html} = mount_athanor(conn, "/vault")

      view
      |> element(~s(button[phx-click="reauthorize"][phx-value-id="#{entry.id}"]))
      |> render_click()

      assert texts(view, ~s([data-test="oauth-client-needed"] p)) ==
               [@client_needed, return_address]

      refute render(view) =~ "unavailable"
      assert open_records(ctx) == []

      view |> element(~s([data-test="oauth-set-client"])) |> render_click()
      assert has_element?(view, ~s(#vault-client-form input[name="provider"][value="google"]))

      # Stored under its confirmation, the person is told to re-authorize.
      typed = %{"provider" => "google", "client_id" => "cid", "client_secret" => @client_secret}
      view |> form("form[phx-submit=set_client]", typed) |> render_submit()
      [%{ref: ref, operation: "oauth.set_client"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-client-form"}, 2_000)
      view |> form("form[phx-submit=set_client]", typed) |> render_submit()

      refute has_element?(view, ~s([data-test="oauth-client-needed"]))
      refute has_element?(view, "form[phx-submit=authorize_new]")
      assert render(view) =~ "Client credentials stored for google. Re-authorize the entry again."
      Cyfr.Test.Sandbox.end_views()
    end
  end

  test "a request dismissed before its proof is cancelled, and its typed form emptied",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {view, _html} = mount_athanor(conn, "/vault")
    render_click(view, "show_add", %{"mode" => "client"})

    view
    |> form("form[phx-submit=set_client]", %{
      "provider" => "github",
      "client_id" => "an-id",
      "client_secret" => @client_secret
    })
    |> render_submit()

    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}

    assert {:ok, [%{ref: ref}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

    prompt_id = "confirmation-" <> ref

    assert_push_event(
      view,
      "system_layer:mark",
      %{form: "vault-client-form", prompt: ^prompt_id},
      2_000
    )

    # The person cancels their own waiting request from its prompt.
    view |> element(~s(#system-layer-dialog [data-test="prompt-dismiss"])) |> render_click()

    assert_push_event(
      view,
      "system_layer:clear",
      %{prompt: ^prompt_id, form: "vault-client-form"},
      2_000
    )

    assert {:ok, %{state: "cancelled"}} =
             Arca.PendingConfirmations.get(Sanctum.Context.actor(ctx), ref)

    assert {:error, _} =
             Sanctum.ProviderCredentials.fetch_for_oauth(
               Arca.Test.SuiteBoot.instance(),
               ctx.athanor_id,
               "github"
             )

    Cyfr.Test.Sandbox.end_views()
  end

  test "a request nobody confirms ends on the page at its expiry, and its typed form is emptied",
       %{conn: conn} do
    Cyfr.Test.Settings.put("confirmation_seconds", 2)
    user = test_user()
    conn = log_in_user(conn, user)
    {view, _html} = mount_athanor(conn, "/vault")
    render_click(view, "show_add", %{"mode" => "client"})

    view
    |> form("form[phx-submit=set_client]", %{
      "provider" => "github",
      "client_id" => "an-id",
      "client_secret" => @client_secret
    })
    |> render_submit()

    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}

    assert {:ok, [%{ref: ref}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

    prompt_id = "confirmation-" <> ref

    assert_push_event(
      view,
      "system_layer:mark",
      %{form: "vault-client-form", prompt: ^prompt_id},
      2_000
    )

    # Nothing repeats, so the home never announces the expiry: the page
    # ends the wait itself at the record's expiry and lets the form go.
    assert_push_event(
      view,
      "system_layer:clear",
      %{prompt: ^prompt_id, form: "vault-client-form"},
      5_000
    )

    assert render(view) =~ "This request expired"

    assert {:error, _} =
             Sanctum.ProviderCredentials.fetch_for_oauth(
               Arca.Test.SuiteBoot.instance(),
               ctx.athanor_id,
               "github"
             )

    Cyfr.Test.Sandbox.end_views()
  end

  # ---------------------------------------------------------------------------
  # Sharing a key
  # ---------------------------------------------------------------------------

  describe "sharing a key" do
    @share_warning [
      "You are responsible for following the provider's terms when sharing this entry.",
      "What recipients send reaches the provider as you.",
      "Recipients use your provider limits up to the caps you set and never see the credential. You can revoke the share at any time."
    ]
    @market %{
      "hosts" => ["api.market.example"],
      "methods" => ["GET"],
      "paths" => ["/v1/quotes"]
    }

    # A person signed in to their own athanor, named as others read them.
    defp named!(name) do
      user = test_user()

      {:ok, _} =
        Arca.Users.update(Prima.Actor.system(Arca.Test.SuiteBoot.instance()), user.user_id, %{
          display_name: name
        })

      conn = log_in_user(build_conn(), user)

      {:ok, own} =
        Sanctum.Tenancy.Athanors.get_by_owner(Arca.Test.SuiteBoot.instance(), user.user_id)

      ctx =
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: user.user_id,
          athanor_id: own.id,
          permissions: [:*],
          scope: :athanor,
          auth_method: :session,
          authenticated: true
        )

      %{user: user, conn: conn, own: own, ctx: Sanctum.TestContext.via(ctx, :prism)}
    end

    # Terry and Alice, each in their own athanor, seated together in the
    # shared thread Traders.
    defp traders! do
      terry = named!("Terry")
      alice = named!("Alice")

      {:ok, traders} =
        Sanctum.SharedThreads.create(
          Arca.Test.SuiteBoot.instance(),
          terry.user.user_id,
          "Traders"
        )

      {:ok, :added} =
        Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), terry.user.user_id, traders.id,
          user_id: alice.user.user_id
        )

      %{terry: terry, alice: alice, traders: traders}
    end

    # An entry of the person's own athanor, made under its confirmation.
    defp key!(%{ctx: ctx}, name, destination, disclose \\ false) do
      {:ok, %{entry: entry}} =
        Sanctum.TestContext.confirming(
          ctx,
          &Sanctum.Gate.call_external("vault", &1, %{
            "action" => "create",
            "name" => name,
            "kind" => "api_key",
            "fields" => %{"MARKET_KEY" => "mk-sentinel-#{name}"},
            "destination" => destination,
            "disclose" => disclose
          })
        )

      entry
    end

    defp share!(%{ctx: ctx}, entry, audience) do
      {:ok, %{share: share}} =
        Sanctum.TestContext.confirming(
          ctx,
          &Sanctum.Gate.call_external(
            "share",
            &1,
            Map.merge(%{"action" => "create", "entry_id" => entry.id}, audience)
          )
        )

      share
    end

    defp vault!(%{conn: conn, own: own}), do: mount_athanor(conn, "/vault", own)

    defp share_button(entry), do: ~s([data-test="entry-share"][phx-value-id="#{entry.id}"])
    defp by_you(share), do: ~s([data-test="shared-by-you-row"][data-id="#{share.id}"])
    defp with_you(share), do: ~s([data-test="shared-with-you-row"][data-id="#{share.id}"])

    defp shares_of(%{ctx: ctx}) do
      {:ok, %{shares: shares}} = Sanctum.Gate.call_external("share", ctx, %{"action" => "list"})
      shares
    end

    test "Share opens the system layer's sheet for a shareable key alone, the sheet's own " <>
           "confirmation makes the share, and Shared by you reads it" do
      %{terry: terry, traders: traders} = traders!()
      market = key!(terry, "market key", @market)
      disclosed = key!(terry, "read key", @market, true)
      open_ended = key!(terry, "open key", %{"hosts" => ["api.market.example"]})

      {view, _html} = vault!(terry)

      assert has_element?(view, share_button(market), "Share")
      refute has_element?(view, share_button(disclosed))
      refute has_element?(view, share_button(open_ended))
      assert has_element?(view, ~s([data-test="shared-by-you-none"]), "You share no key.")

      # True whatever a recipient grants the key to: no kind is named.
      assert has_element?(
               view,
               ~s([data-test="shared-by-you"] p),
               "Keys of yours that others on this CYFR may grant to what they run."
             )

      view |> element(share_button(market)) |> render_click()
      render(view)

      sheet = ~s(#system-layer-dialog [data-kind="share"] form#system-layer-share)
      assert has_element?(view, sheet)
      assert texts(view, sheet <> ~s( [data-test="share-warning"] p)) == @share_warning
      refute has_element?(view, sheet <> ~s( input[name="audience"][checked]))
      assert has_element?(view, "#system-layer-title", "Share market key")
      assert has_element?(view, sheet <> ~s( input[name="audience"][value="everyone"]))

      assert has_element?(
               view,
               sheet <> ~s( input[name="audience"][value="shared_thread:#{traders.id}"])
             )

      assert texts(view, sheet <> " fieldset[data-test=share-audience] label") ==
               ["Everyone on this CYFR", "Traders"]

      # The caps start empty, and the sheet says what empty, 0 and a number
      # mean; what a share to everyone means it says once everyone is chosen,
      # and that it has no limit only while both caps stay empty.
      refute view |> element(sheet <> ~s( input[name="person_daily"])) |> render() =~ "value="
      refute view |> element(sheet <> ~s( input[name="total_daily"])) |> render() =~ "value="

      assert has_element?(
               view,
               ~s([data-test="share-caps-meaning"]),
               "An empty cap is no limit. 0 admits no use. A number is the most requests that day"
             )

      everyone = ~s([data-test="share-everyone"])
      refute has_element?(view, everyone)

      typed = %{"audience" => "everyone", "person_daily" => "", "total_daily" => ""}
      view |> form(sheet, typed) |> render_change()

      assert texts(view, everyone) == [
               "Shared with everyone and no cap, anyone on this CYFR may use it without limit."
             ]

      view |> form(sheet, %{typed | "total_daily" => "10"}) |> render_change()
      refute has_element?(view, everyone)

      view
      |> form(sheet, %{typed | "audience" => "shared_thread:#{traders.id}"})
      |> render_change()

      refute has_element?(view, everyone)

      # No value of the key is asked for, and no reagent policy offered.
      refute has_element?(view, sheet <> ~s( input[type="password"]))
      refute render(view) =~ "component policy"

      view
      |> form(sheet, %{
        "audience" => "shared_thread:#{traders.id}",
        "person_daily" => "",
        "total_daily" => ""
      })
      |> render_submit()

      # The layer asked the share's own confirmation; nothing is shared yet.
      assert {:ok, [%{ref: ref, operation: "share.create"}]} =
               Arca.PendingConfirmations.list_open(
                 Sanctum.Context.actor(terry.ctx),
                 terry.user.user_id
               )

      assert shares_of(terry) == []

      preview =
        ~s([data-test="confirmation"][data-ref="#{ref}"] [data-test="confirmation-preview"])

      wait_until(fn -> has_element?(view, preview) end, 2_000, "the share confirmation preview")

      for line <- @share_warning, do: assert(has_element?(view, preview, line))

      Sanctum.TestContext.prove!(terry.ctx, ref)

      wait_until(fn -> shares_of(terry) != [] end, 2_000, "the share made once confirmed")
      [share] = shares_of(terry)

      assert %{audience: "thread", thread_id: thread_id, person_daily: nil, total_daily: nil} =
               share

      assert thread_id == traders.id

      wait_until(fn -> has_element?(view, by_you(share)) end, 2_000, "the row")

      assert texts(view, by_you(share) <> ~s( [data-test="share-line"])) ==
               ["market key, shared with Traders, 0 today, no cap"]

      refute has_element?(view, "#system-layer-dialog [data-kind=share]")
      refute render(view) =~ "mk-sentinel"
      Cyfr.Test.Sandbox.end_views()
    end

    test "a share put away while its confirmation waits is made by a proof given elsewhere, " <>
           "its card drawn again to finish" do
      %{terry: terry, traders: traders} = traders!()
      market = key!(terry, "market key", @market)
      {view, _html} = vault!(terry)

      view |> element(share_button(market)) |> render_click()

      view
      |> form("#system-layer-share", %{
        "audience" => "shared_thread:#{traders.id}",
        "person_daily" => "",
        "total_daily" => ""
      })
      |> render_submit()

      assert {:ok, [%{ref: ref}]} =
               Arca.PendingConfirmations.list_open(
                 Sanctum.Context.actor(terry.ctx),
                 terry.user.user_id
               )

      wait_until(
        fn -> has_element?(view, ~s([data-test="confirmation"][data-ref="#{ref}"])) end,
        2_000,
        "the share's record waiting"
      )

      view |> element(~s(#system-layer-dialog [data-test="prompt-close"])) |> render_click()
      refute has_element?(view, "#system-layer-dialog [data-kind=share]")
      assert shares_of(terry) == []

      Sanctum.TestContext.prove!(terry.ctx, ref)

      wait_until(fn -> shares_of(terry) != [] end, 2_000, "the share made once confirmed")
      [share] = shares_of(terry)
      assert share.thread_id == traders.id
      Cyfr.Test.Sandbox.end_views()
    end

    test "a sheet's audience other than everyone or the person's own threads, or a cap that " <>
           "is no count, dispatches nothing" do
      %{terry: terry} = traders!()
      market = key!(terry, "market key", @market)
      {view, _html} = vault!(terry)

      view |> element(share_button(market)) |> render_click()
      sheet = "#system-layer-share"

      for {params, sentence} <- [
            {%{"audience" => "shared_thread:sth_elsewhere"}, "Choose who it is shared with"},
            {%{"audience" => "everyone", "person_daily" => "-1"}, "A cap is a whole number"},
            {%{"audience" => "everyone", "total_daily" => "1.5"}, "A cap is a whole number"}
          ] do
        view |> element(sheet) |> render_submit(params)
        assert has_element?(view, "#system-layer-dialog [role=alert]", sentence)
      end

      assert {:ok, []} =
               Arca.PendingConfirmations.list_open(
                 Sanctum.Context.actor(terry.ctx),
                 terry.user.user_id
               )

      assert shares_of(terry) == []
      Cyfr.Test.Sandbox.end_views()
    end

    test "the sheet's choice ends with its prompt: dismissed or confirmed, the same entry's " <>
           "sheet opens again with nothing chosen" do
      %{terry: terry} = traders!()
      market = key!(terry, "market key", @market)
      {view, _html} = vault!(terry)
      sheet = "#system-layer-dialog form#system-layer-share"
      chosen = %{"audience" => "everyone", "person_daily" => "7", "total_daily" => ""}

      fresh? = fn ->
        has_element?(view, sheet) and
          not has_element?(view, sheet <> " input[checked]") and
          not (view |> element(sheet <> ~s( input[name="person_daily"])) |> render() =~ "value=")
      end

      view |> element(share_button(market)) |> render_click()
      assert fresh?.()
      view |> form(sheet, chosen) |> render_change()
      assert has_element?(view, sheet <> ~s( input[name="audience"][value="everyone"][checked]))
      assert has_element?(view, sheet <> ~s( input[name="person_daily"][value="7"]))

      # Dismissed, then opened again: nothing of the dismissed choice.
      view |> element(~s(#system-layer-dialog [data-test="prompt-dismiss"])) |> render_click()
      refute has_element?(view, sheet)
      view |> element(share_button(market)) |> render_click()
      assert fresh?.()

      # Confirmed, then opened again: nothing of the confirmed choice.
      view |> form(sheet, chosen) |> render_change()
      view |> form(sheet, chosen) |> render_submit()

      assert {:ok, [%{ref: ref, operation: "share.create"}]} =
               Arca.PendingConfirmations.list_open(
                 Sanctum.Context.actor(terry.ctx),
                 terry.user.user_id
               )

      Sanctum.TestContext.prove!(terry.ctx, ref)
      wait_until(fn -> shares_of(terry) != [] end, 2_000, "the share made once confirmed")
      wait_until(fn -> not has_element?(view, sheet) end, 2_000, "the sheet closed")

      view |> element(share_button(market)) |> render_click()
      assert fresh?.()
      Cyfr.Test.Sandbox.end_views()
    end

    test "a change the sheet's form could not have sent is not kept, and the page stays up " <>
           "drawing what it drew" do
      %{terry: terry} = traders!()
      market = key!(terry, "market key", @market)
      {view, _html} = vault!(terry)
      sheet = "#system-layer-dialog form#system-layer-share"
      everyone = ~s([data-test="share-everyone"])

      view |> element(share_button(market)) |> render_click()

      view
      |> form(sheet, %{"audience" => "everyone", "person_daily" => "", "total_daily" => ""})
      |> render_change()

      drawn = view |> element(sheet) |> render()

      assert texts(view, everyone) == [
               "Shared with everyone and no cap, anyone on this CYFR may use it without limit."
             ]

      prompt_id = "share-" <> market.id

      for change <- [
            %{"audience" => "everyone", "person_daily" => %{"x" => "bad"}},
            %{"audience" => "everyone", "total_daily" => ["1", "2"]},
            %{"audience" => "everyone", "person_daily" => String.duplicate("9", 10_000)},
            %{"audience" => "shared_thread:sth_elsewhere", "person_daily" => "3"},
            %{"audience" => %{"x" => "bad"}}
          ] do
        view |> element(sheet) |> render_change(Map.put(change, "prompt_id", prompt_id))
        assert Process.alive?(view.pid), inspect(change)
        assert view |> element(sheet) |> render() == drawn, inspect(change)
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "the audience picker offers the person's active shared threads, a pair under the " <>
           "other person's name, and reads them again when the person joins a thread or one " <>
           "is archived" do
      %{terry: terry, alice: alice, traders: traders} = traders!()

      {:ok, pair} =
        Sanctum.SharedThreads.pair(
          Arca.Test.SuiteBoot.instance(),
          terry.user.user_id,
          alice.user.user_id
        )

      market = key!(terry, "market key", @market)
      share = share!(terry, market, %{"audience" => "everyone"})
      {view, _html} = vault!(terry)

      offered = [
        {"everyone", "Everyone on this CYFR"},
        {"shared_thread:#{pair.id}", "Alice"},
        {"shared_thread:#{traders.id}", "Traders"}
      ]

      view |> element(share_button(market)) |> render_click()
      sheet = ~s(#system-layer-share input[name="audience"])
      assert audiences(view, sheet, &(&1 |> LazyHTML.parent_node() |> LazyHTML.text())) == offered

      picker = by_you(share) <> ~s( form[data-test="share-audience-form"] option)
      assert audiences(view, picker, &LazyHTML.text/1) == offered

      # Bob seats Terry in a thread of his: the page reads the threads again
      # without a reload.
      bob = named!("Bob")
      bob_id = bob.user.user_id
      {:ok, desk} = Sanctum.SharedThreads.create(Arca.Test.SuiteBoot.instance(), bob_id, "Desk")

      {:ok, :added} =
        Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), bob_id, desk.id,
          user_id: terry.user.user_id
        )

      joined = [hd(offered), {"shared_thread:#{desk.id}", "Desk"} | tl(offered)]

      wait_until(
        fn -> audiences(view, picker, &LazyHTML.text/1) == joined end,
        2_000,
        "the joined thread offered"
      )

      # An archived thread is no audience.
      {:ok, _archived} =
        Sanctum.SharedThreads.archive(Arca.Test.SuiteBoot.instance(), bob_id, desk.id)

      wait_until(
        fn -> audiences(view, picker, &LazyHTML.text/1) == offered end,
        2_000,
        "the archived thread no longer offered"
      )

      Cyfr.Test.Sandbox.end_views()
    end

    # Each element `selector` names, as its value and the words `label`
    # reads for it.
    defp audiences(view, selector, label) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> Enum.map(fn node ->
        words = node |> label.() |> String.replace(~r/\s+/, " ") |> String.trim()
        {node |> LazyHTML.attribute("value") |> List.first(), words}
      end)
    end

    test "Shared with you shows what is offered, by its owner's name and never its value, " <>
           "and loses it when the person leaves the thread" do
      %{terry: terry, alice: alice, traders: traders} = traders!()
      market = key!(terry, "market key", @market)
      share = share!(terry, market, %{"audience" => "thread", "thread_id" => traders.id})

      {view, html} = vault!(alice)

      assert texts(view, with_you(share) <> ~s( [data-test="shared-by"])) == ["Shared by Terry"]

      assert texts(view, with_you(share) <> ~s( [data-test="shared-destination"])) ==
               ["https://api.market.example · GET · /v1/quotes"]

      assert texts(view, with_you(share) <> ~s( [data-test="shared-use"])) ==
               ["Your use: none today"]

      refute html =~ "mk-sentinel"
      refute html =~ "market key"

      # Leaving writes nothing to the share; the seat's change alone is read.
      {:ok, %{ended: false}} =
        Sanctum.SharedThreads.leave(
          Arca.Test.SuiteBoot.instance(),
          alice.user.user_id,
          traders.id
        )

      wait_until(fn -> not has_element?(view, with_you(share)) end, 2_000, "the row gone")
      assert has_element?(view, ~s([data-test="shared-with-you-none"]), "No one shares a key")

      assert has_element?(
               view,
               ~s([data-test="shared-with-you"] p),
               "Keys others on this CYFR share with you, which you may grant to what you run."
             )

      Cyfr.Test.Sandbox.end_views()
    end

    test "a read of what is shared with the person that fails says so, never that no one " <>
           "shares a key" do
      %{terry: terry, alice: alice, traders: traders} = traders!()
      market = key!(terry, "market key", @market)
      share = share!(terry, market, %{"audience" => "thread", "thread_id" => traders.id})
      {view, _html} = vault!(alice)
      assert has_element?(view, with_you(share))

      {_result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          hide_table!("shares")
          send(view.pid, :load)
          html = render(view)
          restore_table!("shares")
          html
        end)

      assert has_element?(view, ~s([data-test="shared-with-you-unread"]), "could not be read")
      refute has_element?(view, ~s([data-test="shared-with-you-none"]))
      refute has_element?(view, with_you(share))
      Cyfr.Test.Sandbox.end_views()
    end

    test "a share made, changed or revoked elsewhere is read again on both pages without a " <>
           "reload, and Revoke reads revoked" do
      %{terry: terry, alice: alice, traders: traders} = traders!()
      market = key!(terry, "market key", @market)

      {terry_view, _} = vault!(terry)
      {alice_view, _} = vault!(alice)

      share = share!(terry, market, %{"audience" => "thread", "thread_id" => traders.id})

      wait_until(fn -> has_element?(terry_view, by_you(share)) end, 2_000, "the owner's row")
      wait_until(fn -> has_element?(alice_view, with_you(share)) end, 2_000, "the offered row")

      {:ok, _} =
        Sanctum.Gate.call_external("share", terry.ctx, %{
          "action" => "set_caps",
          "share_id" => share.id,
          "person_daily" => 3
        })

      wait_until(
        fn ->
          texts(terry_view, by_you(share) <> ~s( [data-test="share-line"])) ==
            ["market key, shared with Traders, 0 today, at most 3 a person a day"]
        end,
        2_000,
        "the caps read again"
      )

      # Revoke is asked on the page's card and needs the session alone.
      revoke = by_you(share) <> ~s( [data-test="share-revoke"])
      terry_view |> element(revoke) |> render_click()

      assert ask_card(terry_view) == %{
               title: "Revoke this share?",
               sentence:
                 "The next request through it is refused, and everyone who granted it must " <>
                   "grant it again.",
               label: "Revoke share"
             }

      answer_ask(terry_view)

      assert has_element?(terry_view, by_you(share) <> ~s([data-status="revoked"]))

      assert texts(terry_view, by_you(share) <> ~s( [data-test="share-line"])) ==
               ["market key, shared with Traders, revoked"]

      refute has_element?(terry_view, revoke)
      wait_until(fn -> not has_element?(alice_view, with_you(share)) end, 2_000, "gone")
      Cyfr.Test.Sandbox.end_views()
    end

    test "the caps are set on the row, and an audience widened asks a fresh confirmation " <>
           "naming the audience the row showed" do
      %{terry: terry, traders: traders} = traders!()
      market = key!(terry, "market key", @market)
      share = share!(terry, market, %{"audience" => "thread", "thread_id" => traders.id})
      {view, _} = vault!(terry)

      view
      |> element(by_you(share) <> ~s( form[data-test="share-caps-form"]))
      |> render_submit(%{"person_daily" => "0", "total_daily" => "10"})

      assert texts(view, by_you(share) <> ~s( [data-test="share-line"])) ==
               [
                 "market key, shared with Traders, 0 today, no use a person, at most 10 in all a day"
               ]

      view
      |> element(by_you(share) <> ~s( form[data-test="share-audience-form"]))
      |> render_submit(%{"audience" => "everyone"})

      assert {:ok, [%{ref: ref, operation: "share.set_audience"}]} =
               Arca.PendingConfirmations.list_open(
                 Sanctum.Context.actor(terry.ctx),
                 terry.user.user_id
               )

      Sanctum.TestContext.prove!(terry.ctx, ref)

      wait_until(
        fn ->
          texts(view, by_you(share) <> ~s( [data-test="share-line"])) ==
            [
              "market key, shared with everyone, 0 today, no use a person, at most 10 in all a day"
            ]
        end,
        2_000,
        "the widened audience"
      )

      Cyfr.Test.Sandbox.end_views()
    end

    test "the create form asks methods and paths as what sharing needs, and Change " <>
           "destination moves a key there, after which Share is offered" do
      %{terry: terry} = traders!()
      open_ended = key!(terry, "open key", %{"hosts" => ["api.market.example"]})
      {view, _} = vault!(terry)

      render_click(view, "show_add", %{"mode" => "fields"})

      assert texts(view, ~s([data-test="create-destination"] label)) |> Enum.take(5) == [
               "Hosts — for example api.example.com, or *.example.com",
               "Scheme",
               "Port (optional)",
               "Methods — needed to share it",
               "Path prefixes — needed to share it"
             ]

      # An OAuth entry is never shared: its form keeps them optional.
      render_click(view, "show_add", %{"mode" => "oauth"})

      assert texts(view, ~s([data-test="oauth-destination"] label)) |> Enum.slice(3, 2) ==
               ["Methods (optional)", "Path prefixes (optional)"]

      refute has_element?(view, share_button(open_ended))

      view
      |> element(~s([data-test="entry-rebind"][phx-value-id="#{open_ended.id}"]))
      |> render_click()

      # The form holds what the entry holds.
      form = ~s(form[data-test="rebind-form"])

      assert has_element?(
               view,
               form <> ~s( input[name="destination_hosts"][value="api.market.example"])
             )

      refute has_element?(view, form <> ~s( input[name="disclose"][checked]))

      # Narrowing the entry to methods and paths needs the session alone.
      view
      |> element(form)
      |> render_submit(%{
        "entry_id" => open_ended.id,
        "destination_hosts" => "api.market.example",
        "destination_scheme" => "https",
        "destination_methods" => "get",
        "destination_paths" => "/v1/quotes"
      })

      assert {:ok, %{entries: entries}} =
               Sanctum.Gate.call_external("vault", terry.ctx, %{"action" => "list"})

      assert %{
               destination: %{
                 "hosts" => ["api.market.example"],
                 "methods" => ["GET"],
                 "paths" => ["/v1/quotes"],
                 "scheme" => "https"
               },
               attach_only: true
             } = Enum.find(entries, &(&1.id == open_ended.id))

      assert render(view) =~ "Destination changed."
      refute has_element?(view, form)
      assert has_element?(view, share_button(open_ended), "Share")
      Cyfr.Test.Sandbox.end_views()
    end

    test "a change of destination that widens what a key admits asks a fresh confirmation, " <>
           "and the page makes it once given" do
      %{terry: terry} = traders!()
      market = key!(terry, "market key", @market)
      {view, _} = vault!(terry)

      view
      |> element(~s([data-test="entry-rebind"][phx-value-id="#{market.id}"]))
      |> render_click()

      view
      |> element(~s(form[data-test="rebind-form"]))
      |> render_submit(%{
        "entry_id" => market.id,
        "destination_hosts" => "api.market.example",
        "destination_scheme" => "https",
        "destination_methods" => "GET",
        "destination_paths" => "/v1/quotes",
        "disclose" => "true"
      })

      assert {:ok, [%{ref: ref, operation: "vault.rebind"}]} =
               Arca.PendingConfirmations.list_open(
                 Sanctum.Context.actor(terry.ctx),
                 terry.user.user_id
               )

      Sanctum.TestContext.prove!(terry.ctx, ref)

      wait_until(
        fn -> render(view) =~ "Destination changed." end,
        2_000,
        "the confirmed change of destination"
      )

      assert {:ok, %{entries: entries}} =
               Sanctum.Gate.call_external("vault", terry.ctx, %{"action" => "list"})

      assert %{attach_only: false} = Enum.find(entries, &(&1.id == market.id))
      Cyfr.Test.Sandbox.end_views()
    end

    test "the entries' Name column stays in view while the table scrolls sideways" do
      %{terry: terry} = traders!()
      _market = key!(terry, "market key", @market)
      {view, _} = vault!(terry)

      assert texts(view, "table th.sticky") == ["Name"]

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("table td.sticky [data-test=entry-name] span.font-medium")
             |> Enum.map(&LazyHTML.text/1) == ["market key"]

      Cyfr.Test.Sandbox.end_views()
    end

    # An entry labelled for `provider`, made under its confirmation.
    defp labelled!(%{ctx: ctx}, name, provider) do
      {:ok, %{entry: entry}} =
        Sanctum.TestContext.confirming(
          ctx,
          &Sanctum.Gate.call_external("vault", &1, %{
            "action" => "create",
            "name" => name,
            "kind" => "api_key",
            "provider_hint" => provider,
            "fields" => %{"KEY" => "k-#{name}"},
            "destination" => @market
          })
        )

      entry
    end

    defp names_of(%{ctx: ctx}) do
      {:ok, %{entries: entries}} = Sanctum.Gate.call_external("vault", ctx, %{"action" => "list"})
      entries |> Enum.map(& &1.name) |> Enum.sort()
    end

    test "Rename changes an entry's name alone, and a name another entry holds is refused " <>
           "with nothing changed" do
      %{terry: terry} = traders!()
      market = key!(terry, "market key", @market)
      _other = key!(terry, "other key", @market)
      {view, _} = vault!(terry)

      rename = ~s([data-test="entry-rename"][phx-value-id="#{market.id}"])
      form = ~s(form[data-test="rename-form"])

      view |> element(rename) |> render_click()
      assert has_element?(view, form <> ~s( input[name="name"][value="market key"]))

      view
      |> element(form)
      |> render_submit(%{"entry_id" => market.id, "name" => "other key"})

      assert render(view) =~ "Not renamed: name_taken: a living entry already holds that name"
      assert names_of(terry) == ["market key", "other key"]
      assert has_element?(view, form)

      view
      |> element(form)
      |> render_submit(%{"entry_id" => market.id, "name" => "quotes key"})

      assert names_of(terry) == ["other key", "quotes key"]
      refute has_element?(view, form)

      assert texts(view, ~s([data-test="entry-name"][data-id="#{market.id}"] span.font-medium)) ==
               ["quotes key"]

      assert render(view) =~ "Renamed."
      Cyfr.Test.Sandbox.end_views()
    end

    defp tool_server!(%{ctx: ctx}, name, entry_name) do
      {:ok, _} =
        Sanctum.Gate.call_external("mcp_servers", ctx, %{
          "action" => "create",
          "name" => name,
          "config" => %{
            "url" => "https://example.com/mcp",
            "headers" => %{"Authorization" => "vault:" <> entry_name}
          }
        })
    end

    # A driven program reading the entry from its environment, stored as a
    # row is (no backends service runs in the suite), and disabled, so the
    # listing starts nothing.
    defp driven_program!(%{ctx: ctx}, name, entry_name) do
      {:ok, _} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: name,
          transport: "program",
          mark: "driven",
          url: nil,
          enabled: false,
          config_json:
            Jason.encode!(%{
              "home" => "scratch",
              "command" => "npx -y some-harness",
              "env" => %{"TOKEN" => "vault:" <> entry_name}
            })
        })
    end

    defp readers_line(view), do: texts(view, ~s([data-test="rename-readers"]))

    test "the rename form names, as it opens, each program and tool server that reads the " <>
           "entry by its name, one made after the page loaded included, each by its kind" do
      %{terry: terry} = traders!()
      token = key!(terry, "bridge-token", %{"hosts" => ["example.com"]})
      {view, _} = vault!(terry)
      rename = ~s([data-test="entry-rename"][phx-value-id="#{token.id}"])

      # Made after the page loaded, as in another tab.
      tool_server!(terry, "bridge", "bridge-token")

      view |> element(rename) |> render_click()

      assert readers_line(view) ==
               [
                 "The tool server bridge reads this entry by its name; renamed, it no longer finds it."
               ]

      view |> element(rename) |> render_click()
      driven_program!(terry, "harness", "bridge-token")
      view |> element(rename) |> render_click()

      assert readers_line(view) ==
               [
                 "The tool server bridge and the program harness read this entry by its name; " <>
                   "renamed, they no longer find it."
               ]

      Cyfr.Test.Sandbox.end_views()
    end

    test "a program reading the entry from its environment is named as a program" do
      %{terry: terry} = traders!()
      token = key!(terry, "bridge-token", %{"hosts" => ["example.com"]})
      driven_program!(terry, "harness", "bridge-token")
      {view, _} = vault!(terry)

      assert render(view) =~ "used by the program harness"

      view
      |> element(~s([data-test="entry-rename"][phx-value-id="#{token.id}"]))
      |> render_click()

      assert readers_line(view) ==
               [
                 "The program harness reads this entry by its name; renamed, it no longer finds it."
               ]

      Cyfr.Test.Sandbox.end_views()
    end

    test "a save whose readers changed since the form opened shows the new list and renames " <>
           "nothing; saved over the list shown, it renames" do
      %{terry: terry} = traders!()
      token = key!(terry, "bridge-token", %{"hosts" => ["example.com"]})
      {view, _} = vault!(terry)
      form = ~s(form[data-test="rename-form"])

      view
      |> element(~s([data-test="entry-rename"][phx-value-id="#{token.id}"]))
      |> render_click()

      assert readers_line(view) == []
      tool_server!(terry, "bridge", "bridge-token")

      view |> element(form) |> render_submit(%{"entry_id" => token.id, "name" => "renamed"})

      assert render(view) =~
               "Not renamed: who reads this entry changed. Check the list and save again."

      assert names_of(terry) == ["bridge-token"]
      assert has_element?(view, form)

      assert readers_line(view) ==
               [
                 "The tool server bridge reads this entry by its name; renamed, it no longer finds it."
               ]

      view |> element(form) |> render_submit(%{"entry_id" => token.id, "name" => "renamed"})
      assert names_of(terry) == ["renamed"]
      Cyfr.Test.Sandbox.end_views()
    end

    test "a rename to a name with a control character is refused in the vault's words, and " <>
           "the entry still rotates" do
      %{terry: terry} = traders!()
      market = key!(terry, "market key", @market)
      {view, _} = vault!(terry)
      form = ~s(form[data-test="rename-form"])

      view
      |> element(~s([data-test="entry-rename"][phx-value-id="#{market.id}"]))
      |> render_click()

      view |> element(form) |> render_submit(%{"entry_id" => market.id, "name" => "Work\nkey"})

      assert render(view) =~
               "Not renamed: A name is text of at most 1024 bytes with no line break, tab or " <>
                 "other control character."

      assert names_of(terry) == ["market key"]

      # The rotation the stored name would have blocked asks its confirmation
      # and rotates.
      assert {:ok, %{status: "rotated"}} =
               Sanctum.TestContext.confirming(
                 terry.ctx,
                 &Sanctum.Gate.call_external("vault", &1, %{
                   "action" => "rotate",
                   "id" => market.id,
                   "fields" => %{"MARKET_KEY" => "mk-rotated"},
                   "expected_payload_rev" => market.payload_rev
                 })
               )

      Cyfr.Test.Sandbox.end_views()
    end

    test "while who reads an entry cannot be read, the rename form says so and saves nothing; " <>
           "once it can, the form names the reader" do
      %{terry: terry} = traders!()
      token = key!(terry, "bridge-token", %{"hosts" => ["example.com"]})
      tool_server!(terry, "bridge", "bridge-token")
      {view, _} = vault!(terry)
      form = ~s(form[data-test="rename-form"])

      unread =
        "Who reads this entry by its name could not be read, so nothing is renamed until it " <>
          "can be. Try again shortly."

      {_html, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          hide_table!("mcp_servers")

          view
          |> element(~s([data-test="entry-rename"][phx-value-id="#{token.id}"]))
          |> render_click()

          assert texts(view, ~s([data-test="rename-readers-unread"])) == [unread]
          assert readers_line(view) == []

          view |> element(form) |> render_submit(%{"entry_id" => token.id, "name" => "renamed"})
          restore_table!("mcp_servers")
        end)

      assert render(view) =~
               "Not renamed: who reads this entry by its name could not be read. Try again shortly."

      assert names_of(terry) == ["bridge-token"]

      # The listing answers again: the save shows the reader it now names,
      # and renames nothing until saved over it.
      view |> element(form) |> render_submit(%{"entry_id" => token.id, "name" => "renamed"})

      assert readers_line(view) ==
               [
                 "The tool server bridge reads this entry by its name; renamed, it no longer finds it."
               ]

      refute has_element?(view, ~s([data-test="rename-readers-unread"]))
      assert names_of(terry) == ["bridge-token"]
      Cyfr.Test.Sandbox.end_views()
    end

    test "while who reads an entry cannot be read, Revoke's warning and the row say so, " <>
           "and Revoke stays offered" do
      %{terry: terry} = traders!()
      token = key!(terry, "bridge-token", %{"hosts" => ["example.com"]})
      tool_server!(terry, "bridge", "bridge-token")
      unknown = "Which programs and tool servers read this entry by its name could not be read."
      revoke = ~s(button[phx-click="ask_revoke"][phx-value-id="#{token.id}"])

      {view, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          hide_table!("mcp_servers")
          {view, _html} = vault!(terry)
          render(view)
          restore_table!("mcp_servers")
          view
        end)

      view |> element(revoke) |> render_click()

      assert ask_card(view) == %{
               title: "Revoke bridge-token?",
               sentence:
                 "Profiles bound to this entry stop receiving it at their next run. " <> unknown,
               label: "Revoke entry"
             }

      assert texts(view, ~s([data-test="entry-readers-unread"])) == [unknown]
      refute render(view) =~ "used by the tool server bridge"
      Cyfr.Test.Sandbox.end_views()
    end

    test "Rename is not offered on a revoked entry" do
      %{terry: terry} = traders!()
      market = key!(terry, "market key", @market)

      {:ok, _} =
        Sanctum.Gate.call_external("vault", terry.ctx, %{"action" => "revoke", "id" => market.id})

      {view, _} = vault!(terry)
      refute has_element?(view, ~s([data-test="entry-rename"][phx-value-id="#{market.id}"]))
      Cyfr.Test.Sandbox.end_views()
    end

    test "by hand-made events, Rename of another person's entry or of one shared with the " <>
           "person, and Make default of a revoked entry, one naming no provider or another " <>
           "person's, are refused, and nothing changes" do
      %{terry: terry, alice: alice} = traders!()
      alices = labelled!(alice, "alice key", "market.example")
      _share = share!(alice, alices, %{"audience" => "everyone"})
      revoked = labelled!(terry, "old key", "market.example")
      plain = key!(terry, "plain", @market)

      {:ok, _} =
        Sanctum.Gate.call_external("vault", terry.ctx, %{"action" => "revoke", "id" => revoked.id})

      defaults = fn who ->
        {:ok, %{defaults: defaults}} =
          Sanctum.Gate.call_external("vault", who.ctx, %{"action" => "list"})

        defaults
      end

      terry_defaults = defaults.(terry)
      alice_defaults = defaults.(alice)
      {view, _} = vault!(terry)

      flash = fn ->
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#flash-error span:first-child")
        |> Enum.map(&LazyHTML.text/1)
      end

      # Another person's entry, shared with everyone or not, is no entry of
      # this person's athanor.
      render_click(view, "show_rename", %{"id" => alices.id})
      render_click(view, "rename", %{"entry_id" => alices.id, "name" => "mine now"})
      assert flash.() == ["Not renamed: not_found"]
      assert names_of(alice) == ["alice key"]

      # A save the form was never opened for renames nothing.
      render_click(view, "rename", %{"entry_id" => plain.id, "name" => "unasked"})

      assert flash.() == [
               "Not renamed: who reads this entry changed. Check the list and save again."
             ]

      assert names_of(terry) == ["old key", "plain"]

      refusals =
        for entry <- [revoked, plain, alices] do
          render_click(view, "set_default", %{"id" => entry.id, "provider" => "market.example"})
          flash.()
        end

      assert refusals == [
               ["Not made the default: entry_unavailable: the entry is revoked"],
               [
                 "Not made the default: provider_mismatch: the entry is not of the provider market.example"
               ],
               ["Not made the default: not_found"]
             ]

      assert defaults.(terry) == terry_defaults
      assert defaults.(alice) == alice_defaults
      Cyfr.Test.Sandbox.end_views()
    end

    test "Make default moves a provider's default to another active entry, offered on every " <>
           "entry of a provider but its default, and never on an entry naming none" do
      %{terry: terry} = traders!()
      first = labelled!(terry, "first", "market.example")
      second = labelled!(terry, "second", "market.example")
      unlabelled = key!(terry, "plain", @market)

      defaults = fn ->
        {:ok, %{defaults: defaults}} =
          Sanctum.Gate.call_external("vault", terry.ctx, %{"action" => "list"})

        defaults
      end

      # The provider's first entry is its default when it is made.
      assert defaults.() == %{"market.example" => %{vault_entry_id: first.id}}
      {view, _} = vault!(terry)

      make = &~s([data-test="entry-make-default"][phx-value-id="#{&1.id}"])
      refute has_element?(view, make.(first))
      assert has_element?(view, make.(second), "Make default")
      refute has_element?(view, make.(unlabelled))

      view |> element(make.(second)) |> render_click()

      assert defaults.() == %{"market.example" => %{vault_entry_id: second.id}}
      assert render(view) =~ "Now the default for market.example."
      refute has_element?(view, make.(second))
      assert has_element?(view, make.(first), "Make default")

      assert texts(view, ~s([data-test="entry-default"])) == ["default for market.example"]

      assert has_element?(
               view,
               ~s([data-test="entry-default"]),
               "default for market.example"
             )

      # A revoked entry is offered none.
      {:ok, _} =
        Sanctum.Gate.call_external("vault", terry.ctx, %{"action" => "revoke", "id" => first.id})

      {view, _} = vault!(terry)
      refute has_element?(view, make.(first))
      Cyfr.Test.Sandbox.end_views()
    end

    # What a brain listed under the old value says nothing of the new
    # one, so the pages that show the listing ask again.
    test "a key rotated on the page forgets the athanor's kept model listing" do
      %{terry: terry} = traders!()
      market = key!(terry, "market key", @market)
      athanor_id = terry.ctx.athanor_id
      kept = {terry.ctx.instance.id, {:model_catalog, athanor_id}}

      :ok =
        PrismWeb.ModelCatalog.remember(terry.ctx.instance, athanor_id, %{
          "models" => %{"m" => ["old"]}
        })

      on_exit(fn -> PrismWeb.ModelCatalog.forget(terry.ctx.instance, athanor_id) end)

      {view, _} = vault!(terry)
      render_click(view, "show_rotate", %{"id" => market.id})
      rotate = "vault-rotate-form-" <> market.id
      typed = %{"fields" => "MARKET_KEY=mk-sentinel-rotated"}
      view |> form("#" <> rotate, typed) |> render_submit()

      assert {:ok, [%{ref: ref, operation: "vault.rotate"}]} =
               Arca.PendingConfirmations.list_open(
                 Sanctum.Context.actor(terry.ctx),
                 terry.ctx.user_id
               )

      # Asked is not rotated: the listing is kept until the value changes.
      assert {:ok, _listing} = Arca.Cache.get(kept)
      Sanctum.TestContext.prove!(terry.ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: ^rotate}, 2_000)
      view |> form("#" <> rotate, typed) |> render_submit()

      assert render(view) =~ "Material rotated"
      assert Arca.Cache.get(kept) == :miss
      Cyfr.Test.Sandbox.end_views()
    end

    test "after a declared restore the share reads revoked, and Share is offered again once " <>
           "the entry is rotated" do
      %{terry: terry, traders: traders} = traders!()
      market = key!(terry, "market key", @market)
      share = share!(terry, market, %{"audience" => "thread", "thread_id" => traders.id})

      {:ok, _marked} =
        Arca.SecurityTransitions.mark_restore(
          Prima.Actor.system(Arca.Test.SuiteBoot.instance()),
          :none
        )

      {:ok, %{restore_id: _}} =
        Arca.SecurityTransitions.restore(Arca.Test.SuiteBoot.instance(), slot: :none)

      terry = %{terry | conn: log_in_user(build_conn(), terry.user)}
      {view, _} = vault!(terry)

      assert texts(view, by_you(share) <> ~s( [data-test="share-line"])) ==
               ["market key, shared with Traders, revoked"]

      refute has_element?(view, share_button(market))

      # The person rotates the key under a confirmation of their account.
      {:ok, %{entries: [%{payload_rev: rev}]}} =
        Sanctum.Gate.call_external("vault", terry.ctx, %{"action" => "list"})

      {:ok, _} =
        Sanctum.TestContext.confirming(
          terry.ctx,
          &Sanctum.Gate.call_external("vault", &1, %{
            "action" => "rotate",
            "id" => market.id,
            "fields" => %{"MARKET_KEY" => "mk-sentinel-rotated"},
            "expected_payload_rev" => rev
          })
        )

      wait_until(fn -> has_element?(view, share_button(market)) end, 2_000, "Share again")
      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "a confirmed form sent again that no longer reads" do
    defp seated_ctx(user) do
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: seated_athanor().id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true
      )
    end

    defp open_records(ctx) do
      {:ok, open} = Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)
      open
    end

    defp record_state(ctx, ref) do
      {:ok, row} = Arca.PendingConfirmations.get(Sanctum.Context.actor(ctx), ref)
      row.state
    end

    defp page_state(view),
      do: inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)

    test "create: the proof is let go, its record cancelled, and a later valid submit is " <>
           "asked afresh",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      {view, _html} = mount_athanor(conn, "/vault")
      ctx = seated_ctx(user)
      render_click(view, "show_add", %{"mode" => "fields"})

      typed = %{
        "name" => "resent-#{System.unique_integer([:positive])}",
        "kind" => "api_key",
        "fields" => "TOKEN=t0k3n",
        "destination_hosts" => "api.example.com"
      }

      view |> form("#vault-create-form", typed) |> render_submit()
      assert [%{ref: ref, operation: "vault.create"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-create-form"}, 2_000)

      # The browser sends the form again, its values no longer reading.
      unreadable = %{typed | "fields" => "no equals sign"}
      html = view |> form("#vault-create-form", unreadable) |> render_submit()

      assert html =~ "Each line must be FIELD=value"
      assert record_state(ctx, ref) == "cancelled"

      refute page_state(view) =~ "cnf_",
             "the page still holds the secret of a change it will not make"

      # The prompt ends on the release's outcome, whichever of it and the
      # record's cancelled fact reached the layer first.
      render(view)
      prompt = render(view)

      assert prompt =~
               "The form sent again no longer reads, so the approval was withdrawn. " <>
                 "Nothing was changed."

      refute prompt =~ "Cancelled. Nothing was changed."

      {:ok, entries} = Sanctum.Vault.list(ctx)
      refute Enum.any?(entries, &(&1.name == typed["name"]))

      # The same change submitted again is asked for afresh.
      view |> form("#vault-create-form", typed) |> render_submit()
      assert [%{ref: again, operation: "vault.create"}] = open_records(ctx)
      refute again == ref
    end

    test "create: a kind the form does not make, sent again, lets the proof go and makes " <>
           "nothing",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      {view, _html} = mount_athanor(conn, "/vault")
      ctx = seated_ctx(user)
      render_click(view, "show_add", %{"mode" => "fields"})

      typed = %{
        "name" => "resent-#{System.unique_integer([:positive])}",
        "kind" => "api_key",
        "fields" => "OPENAI_API_KEY=sk-resent",
        "destination_hosts" => "api.openai.com"
      }

      view |> form("#vault-create-form", typed) |> render_submit()
      assert [%{ref: ref, operation: "vault.create"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-create-form"}, 2_000)

      html = render_submit(view, "create", %{typed | "kind" => "oauth"})

      assert html =~ @not_a_kind
      assert record_state(ctx, ref) == "cancelled"

      refute page_state(view) =~ "cnf_",
             "the page still holds the secret of a change it will not make"

      assert {:ok, []} = Sanctum.Vault.list(ctx)
    end

    defp hide_confirmations!,
      do:
        Arca.Repo.query!("ALTER TABLE pending_confirmations RENAME TO pending_confirmations_gone")

    defp restore_confirmations!,
      do:
        Arca.Repo.query!("ALTER TABLE pending_confirmations_gone RENAME TO pending_confirmations")

    @page_not_withdrawn "The approval could not be withdrawn; it ends when it expires."
    @prompt_not_withdrawn "The approval could not be withdrawn; it ends at its expiry."

    test "create: a cancel that fails is said with the form's error, on the page and in the prompt",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      {view, _html} = mount_athanor(conn, "/vault")
      ctx = seated_ctx(user)
      render_click(view, "show_add", %{"mode" => "fields"})

      typed = %{
        "name" => "resent-#{System.unique_integer([:positive])}",
        "kind" => "api_key",
        "fields" => "TOKEN=t0k3n",
        "destination_hosts" => "api.example.com"
      }

      view |> form("#vault-create-form", typed) |> render_submit()
      assert [%{ref: ref, operation: "vault.create"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-create-form"}, 2_000)

      hide_confirmations!()

      view
      |> form("#vault-create-form", %{typed | "fields" => "no equals sign"})
      |> render_submit()

      html = render(view)
      holds = page_state(view) =~ "cnf_"
      restore_confirmations!()

      refute holds
      assert html =~ "Each line must be FIELD=value (line 1 is not). " <> @page_not_withdrawn
      assert html =~ @prompt_not_withdrawn
      refute html =~ "so the approval was withdrawn"
      assert record_state(ctx, ref) == "confirmed"
    end

    test "rotate: a cancel that fails is said with the form's error, on the page and in the prompt",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      name = "rotated-#{System.unique_integer([:positive])}"

      # The entry is made before the page opens, so the rotate's prompt is
      # the only one the page's layer shows.
      {:ok, _} =
        Sanctum.TestContext.confirming(
          ctx,
          &Sanctum.Gate.call_external("vault", &1, %{
            "action" => "create",
            "name" => name,
            "kind" => "api_key",
            "fields" => %{"TOKEN" => "first"},
            "destination" => %{"hosts" => ["api.example.com"]}
          })
        )

      {:ok, entries} = Sanctum.Vault.list(ctx)
      entry = Enum.find(entries, &(&1.name == name))
      {view, _html} = mount_athanor(conn, "/vault")
      render_click(view, "show_rotate", %{"id" => entry.id})
      rotate = "#vault-rotate-form-" <> entry.id

      view |> form(rotate, %{"fields" => "TOKEN=second"}) |> render_submit()
      assert [%{ref: ref, operation: "vault.rotate"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-rotate-form-" <> _}, 2_000)

      hide_confirmations!()
      view |> form(rotate, %{"fields" => "no equals sign"}) |> render_submit()
      html = render(view)
      holds = page_state(view) =~ "cnf_"
      restore_confirmations!()

      refute holds
      assert html =~ "Each line must be FIELD=value (line 1 is not). " <> @page_not_withdrawn
      assert html =~ @prompt_not_withdrawn
      assert record_state(ctx, ref) == "confirmed"
    end

    test "a line that does not read is named by its number, never its content",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      {view, _html} = mount_athanor(conn, "/vault")
      render_click(view, "show_add", %{"mode" => "fields"})
      pasted = "sk-pasted-#{System.unique_integer([:positive])}"

      html =
        view
        |> form("#vault-create-form", %{
          "name" => "pasted-#{System.unique_integer([:positive])}",
          "kind" => "api_key",
          "fields" => "TOKEN=ok\n#{pasted}",
          "destination_hosts" => "api.example.com"
        })
        |> render_submit()

      assert html =~ "Each line must be FIELD=value (line 2 is not)"
      refute html =~ pasted
      refute inspect(:sys.get_state(view.pid).socket.assigns.flash) =~ pasted
    end

    test "rotate: the proof is let go, its record cancelled, and a later valid submit is " <>
           "asked afresh",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      {view, _html} = mount_athanor(conn, "/vault")
      ctx = seated_ctx(user)

      entry =
        create_confirmed!(view, ctx, %{
          "name" => "rotated-#{System.unique_integer([:positive])}",
          "kind" => "api_key",
          "fields" => "TOKEN=first",
          "destination_hosts" => "api.example.com"
        })

      render_click(view, "show_rotate", %{"id" => entry.id})
      rotate = "#vault-rotate-form-" <> entry.id

      view |> form(rotate, %{"fields" => "TOKEN=second"}) |> render_submit()
      assert [%{ref: ref, operation: "vault.rotate"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-rotate-form-" <> _}, 2_000)

      html = view |> form(rotate, %{"fields" => "no equals sign"}) |> render_submit()
      assert html =~ "Each line must be FIELD=value"
      assert record_state(ctx, ref) == "cancelled"

      refute page_state(view) =~ "cnf_",
             "the page still holds the secret of a change it will not make"

      view |> form(rotate, %{"fields" => "TOKEN=second"}) |> render_submit()
      assert [%{ref: again, operation: "vault.rotate"}] = open_records(ctx)
      refute again == ref
    end
  end
end
