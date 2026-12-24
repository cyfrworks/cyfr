# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.VaultLiveTest do
  @moduledoc """
  Tests sign-in gating, vault-entry server references, the create form
  and the entry it makes, the grants each row names, and management of
  operator OAuth client credentials on the Vault page.

  The create form makes an entry of whatever the person names, with no
  entry installed: a kind it makes, an optional label, fields under any
  name, and a destination. Each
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

  # What the line `number` of a form's fields is answered when it is not a
  # name and its value, `example` the field the form asks for.
  defp no_name(number, example) do
    "Line #{number} needs a name and a value: type the name, an equals sign, " <>
      "then the value (#{example})"
  end

  # The text of each element `selector` finds, as a person reads it: its
  # words, one space apart.
  # What the page answered the last press with: a refusal's words or what
  # the act took, said where it was pressed, or by a notice once the row
  # it was pressed in is gone.
  defp answered(view) do
    assigns = :sys.get_state(view.pid).socket.assigns

    case assigns.answer do
      %{refusal: words} -> words
      %{said: words} -> words
      nil -> assigns.flash["info"]
    end
  end

  defp texts(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
  end

  # The create form's name, fields and hosts placeholders, by field name.
  defp placeholders(view) do
    view
    |> element("#vault-create-form")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(
      ~s([name="name"], [name="typed_secret[fields]"], [name="destination_hosts"])
    )
    |> Map.new(fn field ->
      [name] = LazyHTML.attribute(field, "name")
      [placeholder] = LazyHTML.attribute(field, "placeholder")
      {String.replace(name, "typed_secret[fields]", "fields"), placeholder}
    end)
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

  @not_a_kind "Choose whether it holds an API key or a bundle of fields"
  @uses_unread "What uses these keys could not be read right now."

  # The page's source, each opening tag of `tag` whole: one that fits a line,
  # or one the formatter broke, which ends at a line holding `>` alone.
  defp opening_tags(tag) do
    source = File.read!(Path.expand("../../../lib/prism_web/live/vault_live.ex", __DIR__))
    Regex.scan(~r/<#{tag}\b(?:[^\n]*>\n|.*?\n\s*>\n)/s, source) |> List.flatten()
  end

  test "every form ends a refusal as its field changes and names its own refusal, and every " <>
         "label names its control" do
    forms = opening_tags("form")
    assert length(forms) == 8

    for form <- forms do
      assert form =~ ~s(phx-change="edited"), form
      assert form =~ "aria-describedby=", form
      # What is typed is kept control by control, so the form can draw a
      # refusal under a field.
      refute form =~ "phx-update", form
    end

    # No label is written by hand: a field's is `form_field/1`'s, a tick
    # box's `tick_field/1`'s, each naming its control.
    assert opening_tags("label") == []
    ticks = opening_tags(".tick_field")
    assert length(ticks) == 2
    for tick <- ticks, do: assert(tick =~ ~r/\bfor=/, tick)
  end

  describe "GET /vault (unauthenticated)" do
    test "redirects to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/login"}}} =
               live(conn, athanor_path("/vault", "@nobody"))
    end
  end

  test "a vault entry shows the connections that read it through vault: headers", %{conn: conn} do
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
        authenticated: true,
        via: :screen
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
      Sanctum.Gate.call_external("connections", ctx, %{
        "action" => "create",
        "name" => "bridge",
        "config" => %{
          "url" => "https://example.com/mcp",
          "headers" => %{"Authorization" => "vault:bridge-token"}
        }
      })

    conn = log_in_user(conn, user, athanor_id: own.id)
    {view, html} = mount_athanor(conn, "/vault", own)
    assert html =~ "bridge-token"
    assert texts(view, ~s([data-test="entry-use"])) == ["The connection bridge"]
    refute has_element?(view, ~s([data-test="entry-unused"]))

    # the list verb carries the names — never the header values
    assert {:ok, %{connections: [server]}} =
             Sanctum.Gate.call_external("connections", ctx, %{"action" => "list"})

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

    view |> typed_form("#vault-create-form", typed) |> render_submit()

    assert {:ok, [%{ref: ref, operation: "vault.create"}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

    Sanctum.TestContext.prove!(ctx, ref)
    assert_push_event(view, "system_layer:resubmit", %{form: "vault-create-form"}, 2_000)
    view |> typed_form("#vault-create-form", typed) |> render_submit()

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
    assert has_element?(view, ~s([data-test="entry-disclosure"]), "no reagent reads it")

    # An attach-only entry's row, and the form's disclosure choice, say what
    # happens to the value instead: CYFR attaches it.
    assert has_element?(
             view,
             ~s([data-test="entry-disclosure"]),
             "CYFR sends it there itself"
           )

    render_click(view, "show_add", %{"mode" => "fields"})

    assert hd(texts(view, "#vault-create-form")) =~
             "CYFR sends it with requests bound for where the key goes"

    assert has_element?(view, ~s([data-test="entry-disclosure"]), "Reagents can read it.")
    Cyfr.Test.Sandbox.end_views()
  end

  test "a need's reference opens the create form with its field, host and reason as hints, " <>
         "nothing filled in",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)

    {:ok, _} =
      Compendium.Registry.publish_bytes(
        seated_ctx(user),
        Cyfr.Test.Guests.wasm(:chat_fixture),
        %{
          name: "hinted",
          version: "2.0.4",
          description: "A model reagent",
          manifest:
            Jason.encode!(%{
              "needs" => %{
                "api_key" => %{
                  "type" => "api_key:openrouter.ai",
                  "reason" => "to call the OpenRouter API with your key",
                  "fields" => ["OPENROUTER_API_KEY"],
                  "hosts" => ["openrouter.ai"],
                  "attach" => %{
                    "in" => "header",
                    "name" => "Authorization",
                    "template" => "Bearer {value}"
                  }
                }
              },
              "caps" => %{"egress" => %{"domains" => ["openrouter.ai"]}}
            })
        },
        unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
      )

    {view, _html} = mount_athanor(conn, "/vault?need=r:local.hinted:2.0.4")

    assert texts(view, ~s(#vault-create-form [data-test="need-hint"])) == [
             "hinted 2.0.4 asks for a key: to call the OpenRouter API with your key",
             "The reagent sends the key to openrouter.ai: type that here.",
             "It reads the field OPENROUTER_API_KEY."
           ]

    # The reagent is named as a person names it; its reference is under
    # Details, closed.
    assert texts(view, ~s|#vault-create-need:not([open]) [data-test="need-reference"]|) ==
             ["r:local.hinted:2.0.4"]

    # A hint is no value: every field is empty, and disclosure is off.
    for field <- ~w(name provider_hint destination_hosts destination_port destination_methods
                    destination_paths) do
      refute view |> element(~s(#vault-create-form input[name="#{field}"])) |> render() =~
               ~r/value="[^"]+"/
    end

    # The placeholders are the need's, never the generic examples.
    assert placeholders(view) == %{
             "destination_hosts" => "Type openrouter.ai",
             "fields" => "OPENROUTER_API_KEY=…",
             "name" => "My hinted key"
           }

    assert texts(view, ~s(#vault-create-form textarea[name="typed_secret[fields]"])) == [""]
    refute has_element?(view, ~s(#vault-create-form input[name="disclose"][checked]))

    # The Fields box is drawn as the form's other boxes are, with a border.
    assert has_element?(view, ~s(#vault-create-form textarea[name="typed_secret[fields]"].border))

    # Aqua's Add key opens the form with a need: it offers the way to
    # Aqua's page, said as where it goes, since no history is kept.
    assert view |> element(~s([data-test="go-to-aqua"])) |> render() =~ "Go to Aqua"
    assert has_element?(view, ~s(a[data-test="go-to-aqua"][href$="/aqua"]))

    # A reference that does not resolve opens the plain form.
    {plain, _html} = mount_athanor(conn, "/vault?need=r:local.nothing-here:1.0.0")
    assert has_element?(plain, "#vault-create-form")
    refute has_element?(plain, ~s([data-test="need-hint"]))
    assert has_element?(plain, ~s([data-test="go-to-aqua"]))

    {opened, _html} = mount_athanor(conn, "/vault")
    refute has_element?(opened, ~s([data-test="go-to-aqua"]))
    Cyfr.Test.Sandbox.end_views()
  end

  # A reagent of `version` whose one need asks for `field` at `host`.
  defp hinted!(ctx, version, field, host) do
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:chat_fixture),
        %{
          name: "hinted",
          version: version,
          description: "A model reagent",
          manifest:
            Jason.encode!(%{
              "needs" => %{
                "api_key" => %{
                  "type" => "api_key:#{host}",
                  "reason" => "to call it with your key",
                  "fields" => [field],
                  "hosts" => [host],
                  "attach" => %{
                    "in" => "header",
                    "name" => "Authorization",
                    "template" => "Bearer {value}"
                  }
                }
              },
              "caps" => %{"egress" => %{"domains" => [host]}}
            })
        },
        unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
      )

    :ok
  end

  test "a reference with no version hints the need of the newest version installed, the one " <>
         "a run by that name uses",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    :ok = hinted!(seated_ctx(user), "2.0.4", "OLD_API_KEY", "old.example")
    :ok = hinted!(seated_ctx(user), "2.0.5", "NEW_API_KEY", "new.example")

    {view, _html} = mount_athanor(conn, "/vault?need=r:local.hinted")

    assert texts(view, ~s(#vault-create-form [data-test="need-hint"])) == [
             "hinted 2.0.5 asks for a key: to call it with your key",
             "The reagent sends the key to new.example: type that here.",
             "It reads the field NEW_API_KEY."
           ]

    Cyfr.Test.Sandbox.end_views()
  end

  test "a tincture's reference hints nothing: the form opens plain", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)

    manifest =
      Jason.encode!(%{
        "name" => "poster",
        "version" => "1.0.0",
        "publisher" => "acme",
        "tincture" => %{"entry" => "index.html"},
        "needs" => %{
          "api_key" => %{
            "type" => "api_key:poster.example",
            "reason" => "to post",
            "fields" => ["POSTER_KEY"],
            "hosts" => ["poster.example"]
          }
        },
        "caps" => %{"egress" => %{"domains" => ["poster.example"]}}
      })

    tar = Path.join(System.tmp_dir!(), "vault-poster-#{System.unique_integer([:positive])}.tar")
    on_exit(fn -> File.rm(tar) end)

    :ok =
      :erl_tar.create(String.to_charlist(tar), [
        {~c"cyfr-manifest.json", manifest},
        {~c"index.html", "<html></html>"}
      ])

    {:ok, _} =
      Compendium.Registry.publish_tincture_archive(
        seated_ctx(user),
        :zlib.gzip(File.read!(tar)),
        %{
          name: "poster",
          version: "1.0.0",
          publisher: "acme",
          manifest: manifest
        }
      )

    {view, _html} = mount_athanor(conn, "/vault?need=t:acme.poster:1.0.0")
    assert has_element?(view, "#vault-create-form")
    assert texts(view, ~s([data-test="need-hint"])) == []
    refute render(view) =~ "POSTER_KEY"
    Cyfr.Test.Sandbox.end_views()
  end

  describe "the create form" do
    test "the form creates an entry with no reagent installed", %{conn: conn} do
      Cyfr.Test.SeedBundle.isolate!()
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      assert {:ok, %{entries: []}} = PrismWeb.Ops.call_tool(ctx, "entry.list", %{})

      {view, _html} = mount_athanor(conn, "/vault")
      render_click(view, "show_add", %{"mode" => "fields"})

      # Every input the form asks for, and nothing a need decides.
      assert has_element?(view, ~s(#vault-create-form input[name="name"][required]))
      assert has_element?(view, ~s(#vault-create-form select[name="kind"]))
      assert kind_options(view) == [{"api_key", "API key"}, {"bundle", "Bundle of fields"}]
      assert has_element?(view, ~s(#vault-create-form textarea[name="typed_secret[fields]"]))
      refute has_element?(view, ~s(#vault-create-form [name="need"]))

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

      # The key just added is marked where it stands; no notice says it too.
      assert has_element?(view, ~s(#vault-entries li.made[data-id="#{bundle.id}"]))
      refute has_element?(view, ~s(#vault-entries li.made[data-id="#{key.id}"]))
      refute render(view) =~ "Key added."
    end

    test "the label is optional, and an entry made with one is its label's default",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      {view, _html} = mount_athanor(conn, "/vault")
      render_click(view, "show_add", %{"mode" => "fields"})

      assert has_element?(view, ~s(#vault-create-form input[name="provider_hint"]))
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
      assert has_element?(view, ~s([data-test="entry-details"] dd), "API key")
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

      view |> typed_form("#vault-create-form", typed) |> render_submit()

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
      view |> typed_form("#vault-create-form", typed) |> render_submit()

      assert {:ok, [entry]} = Sanctum.Vault.list(ctx)
      assert {entry.name, entry.kind, entry.provider_hint} == {typed["name"], "api_key", ""}
      assert open_records(ctx) == []
      assert has_element?(view, ~s(#vault-entries li.made[data-id="#{entry.id}"]))
    end
  end

  describe "a key in three fields" do
    # What the vault holds of an entry that its name does not decide.
    defp stored(ctx, entry) do
      entry
      |> Map.take([:kind, :provider_hint, :field_names, :destination, :attach_only, :status])
      |> Map.put(:material, material!(ctx, entry.id))
    end

    defp named(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      {view, _html} = mount_athanor(conn, "/vault")
      {:ok, view: view, ctx: seated_ctx(user), conn: conn}
    end

    test "its name, the key and where it may be sent store an API key of one field, sealed, " <>
           "sent over https to its host and read by no reagent",
         %{view: view, ctx: ctx} do
      render_click(view, "show_add", %{"mode" => "fields"})

      # Three fields stand in plain sight; the rest is under Advanced.
      plain = ~s(#vault-create-form > div > label, #vault-create-form > div > div > label)
      assert texts(view, plain) |> Enum.take(3) == ["Name", "Key", "Where it may be sent"]

      assert has_element?(
               view,
               ~s(#vault-create-form input[name="typed_secret[value]"][type="password"])
             )

      assert has_element?(view, ~s|#vault-create-advanced:not([open]) select[name="kind"]|)

      for field <- ~w(provider_hint field typed_secret[fields] destination_scheme destination_port
                      destination_methods destination_paths disclose) do
        assert has_element?(view, ~s(#vault-create-advanced [name="#{field}"])), field
      end

      entry =
        create_confirmed!(view, ctx, %{
          "name" => named("three"),
          "value" => " sk-three ",
          "destination_hosts" => "API.x.ai"
        })

      assert stored(ctx, entry) == %{
               kind: "api_key",
               provider_hint: "",
               field_names: ["API_KEY"],
               destination: %{"hosts" => ["api.x.ai"], "scheme" => "https"},
               attach_only: true,
               status: "active",
               material: %{"API_KEY" => "sk-three"}
             }
    end

    # What each form sent, before and now: the old form's nine fields and
    # the new form's, as the vault holds what came of each.
    test "what the three fields and Advanced send is what the nine fields sent",
         %{view: view, ctx: ctx} do
      pairs = [
        {"a plain key", %{"kind" => "api_key", "fields" => "API_KEY=sk-1"}, %{"value" => "sk-1"}},
        {"a key with a label",
         %{"kind" => "api_key", "fields" => "API_KEY=sk-2", "provider_hint" => "x.example"},
         %{"value" => "sk-2", "provider_hint" => "x.example"}},
        {"a field of another name", %{"kind" => "api_key", "fields" => "TOKEN=sk-3"},
         %{"value" => "sk-3", "field" => "TOKEN"}},
        {"http, a port, methods and paths",
         %{
           "kind" => "api_key",
           "fields" => "API_KEY=sk-4",
           "destination_scheme" => "http",
           "destination_port" => "8080",
           "destination_methods" => "get post",
           "destination_paths" => "/v1/"
         },
         %{
           "value" => "sk-4",
           "destination_scheme" => "http",
           "destination_port" => "8080",
           "destination_methods" => "get post",
           "destination_paths" => "/v1/"
         }},
        {"a key reagents may read",
         %{"kind" => "api_key", "fields" => "API_KEY=sk-5", "disclose" => "true"},
         %{"value" => "sk-5", "disclose" => "true"}}
      ]

      for {what, before, now} <- pairs do
        typed = fn fields ->
          Map.merge(%{"name" => named("pair"), "destination_hosts" => "api.pair.example"}, fields)
        end

        old = create_confirmed!(view, ctx, typed.(before))
        new = create_confirmed!(view, ctx, typed.(now))
        assert stored(ctx, new) == stored(ctx, old), what
      end

      # Several fields, typed under Advanced, are a bundle's as before.
      bundle =
        create_confirmed!(view, ctx, %{
          "name" => named("bundle"),
          "kind" => "bundle",
          "fields" => "URL=https://b.example\nKEY=k",
          "destination_hosts" => "b.example"
        })

      assert %{kind: "bundle", field_names: ["KEY", "URL"]} = stored(ctx, bundle)
      assert stored(ctx, bundle).material == %{"URL" => "https://b.example", "KEY" => "k"}
    end

    test "opened for a reagent's need, the key is stored under the field that reagent reads",
         %{conn: conn, ctx: ctx} do
      :ok = hinted!(ctx, "2.0.6", "NEEDED_API_KEY", "needed.example")
      {view, _html} = mount_athanor(conn, "/vault?need=r:local.hinted:2.0.6")

      assert has_element?(
               view,
               ~s(#vault-create-form input[name="field"][placeholder="NEEDED_API_KEY"])
             )

      entry =
        create_confirmed!(view, ctx, %{
          "name" => named("needed"),
          "value" => "sk-need",
          "destination_hosts" => "needed.example"
        })

      assert stored(ctx, entry).material == %{"NEEDED_API_KEY" => "sk-need"}
    end

    test "the field a need names is said in plain sight before anything is confirmed, and a " <>
           "field typed under Advanced is the one stored",
         %{conn: conn, view: plain, ctx: ctx} do
      :ok = hinted!(ctx, "2.0.6", "NEEDED_API_KEY", "needed.example")
      {view, _html} = mount_athanor(conn, "/vault?need=r:local.hinted:2.0.6")
      line = ~s(#vault-create-form > [data-test="need-field"])

      # Outside the fold, which is closed.
      assert texts(view, line) == [
               "Stored as NEEDED_API_KEY, the field hinted reads, unless you name another under Advanced."
             ]

      refute has_element?(view, "#vault-create-advanced " <> line)
      refute has_element?(view, "#vault-create-advanced[open]")

      entry =
        create_confirmed!(view, ctx, %{
          "name" => named("typed"),
          "value" => "sk-typed",
          "field" => "MY_OWN_FIELD",
          "destination_hosts" => "needed.example"
        })

      assert stored(ctx, entry).material == %{"MY_OWN_FIELD" => "sk-typed"}

      # With no need, nothing is said of a field.
      render_click(plain, "show_add", %{"mode" => "fields"})
      refute has_element?(plain, ~s([data-test="need-field"]))
    end

    test "the pasted key is stored without the spaces around it, and a key of spaces alone is no key",
         %{view: view, ctx: ctx} do
      entry =
        create_confirmed!(view, ctx, %{
          "name" => named("pasted"),
          "value" => "  sk-pasted\n",
          "destination_hosts" => "api.example.com"
        })

      assert stored(ctx, entry).material == %{"API_KEY" => "sk-pasted"}

      render_click(view, "show_add", %{"mode" => "fields"})

      view
      |> typed_form("#vault-create-form", %{
        "name" => named("blank"),
        "value" => "   ",
        "destination_hosts" => "api.example.com"
      })
      |> render_submit()

      # Said under the field it is about, and nowhere else.
      assert texts(view, "#vault-create-value-refusal[role=alert]") == ["Paste the key"]
      assert texts(view, "#vault-create-form [data-refusal]") == ["Paste the key"]
    end

    test "a bundle's name is stored without the spaces around it, as a key's is, and its " <>
           "values as its lines hold them",
         %{view: view, ctx: ctx} do
      for {kind, more} <- [
            {"key", %{"value" => "sk-work"}},
            {"bundle", %{"kind" => "bundle", "fields" => "KEY= k  v\nNOTE=a = b"}}
          ] do
        name = named("work " <> kind)
        typed = Map.merge(%{"name" => " #{name} \n", "destination_hosts" => "a.example"}, more)
        # The entry is found by the name the vault holds, not the one typed.
        create_confirmed!(view, ctx, typed)
        {:ok, entries} = Sanctum.Vault.list(ctx)

        assert [entry] = Enum.filter(entries, &(String.trim(&1.name) == name)), kind
        assert entry.name == name, kind

        if kind == "bundle",
          do: assert(material!(ctx, entry.id) == %{"KEY" => " k  v", "NOTE" => "a = b"})
      end
    end

    # A token pasted alone often ends in "=": split there, the token would be
    # the field's name, which is stored in clear, shown and confirmed.
    test "a bare token that ends in an equals sign never becomes a field's name",
         %{view: view, ctx: ctx} do
      render_click(view, "show_add", %{"mode" => "fields"})

      for token <- ["c2stcGxhbnRlZC1iYXJl=", "c2stcGxhbnRlZC1iYXJl==", "c2stcGxhbnRlZC1iYXJl= "] do
        view
        |> typed_form("#vault-create-form", %{
          "name" => named("bare"),
          "destination_hosts" => "api.example.com",
          "fields" => "URL=https://a.example\n" <> token
        })
        |> render_submit()

        assert [said] = texts(view, "#vault-create-fields-refusal")
        assert said == no_name(2, "API key=…")
        refute said =~ "c2stcGxhbnRlZC1iYXJl"
      end

      assert {:ok, []} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)
    end

    test "a fold a refusal opened is opened again by the next refusal, the same one sent again " <>
           "among them",
         %{view: view} do
      render_click(view, "show_add", %{"mode" => "fields"})

      sent = %{
        "name" => named("again"),
        "destination_hosts" => "api.example.com",
        "fields" => "sk-no-name"
      }

      # The fold keeps the state a person leaves it in under one id, so
      # each refusal draws it under another, open: one closed since the
      # last refusal is not left closed over the next.
      for refusals <- 1..3 do
        view |> typed_form("#vault-create-form", sent) |> render_submit()
        fold = "#vault-create-advanced-open-#{refusals}"

        assert texts(view, fold <> "[open] #vault-create-fields-refusal") == [
                 no_name(1, "API key=…")
               ]

        refute has_element?(view, "#vault-create-advanced-open-#{refusals - 1}")
        refute has_element?(view, "#vault-create-advanced")
      end
    end

    test "a refusal about a field under Advanced opens Advanced and stands under that field, " <>
           "until the field changes",
         %{view: view, ctx: ctx} do
      render_click(view, "show_add", %{"mode" => "fields"})
      assert has_element?(view, "#vault-create-advanced:not([open])")
      refusals = fn -> texts(view, "#vault-create-form [data-refusal]") end
      typed = %{"name" => named("under"), "destination_hosts" => "api.example.com"}

      # A line of "Several fields" with no name in front.
      view
      |> typed_form("#vault-create-form", Map.put(typed, "fields", "sk-no-name"))
      |> render_submit()

      assert texts(view, "#vault-create-advanced-open-1[open] #vault-create-fields-refusal") ==
               [no_name(1, "API key=…")]

      # It is the one refusal: nothing stands under the whole form, and the
      # closed fold is gone.
      assert refusals.() == [no_name(1, "API key=…")]
      refute has_element?(view, "#vault-create-refusal")
      refute has_element?(view, "#vault-create-advanced")
      # The box it is about names it as what describes it.
      assert has_element?(
               view,
               ~s(#vault-create-fields[aria-describedby="vault-create-fields-refusal"])
             )

      # Another field changed leaves it; its own field changed ends it, and
      # the fold stays open on the person mending it.
      change = fn field ->
        view
        |> typed_form("#vault-create-form", typed)
        |> render_change(%{"_target" => [field]})
      end

      change.("name")
      assert refusals.() == [no_name(1, "API key=…")]
      change.("fields")
      assert refusals.() == []
      assert has_element?(view, "#vault-create-advanced-open-1[open]")

      # A port the vault refuses, said under Port, in the fold drawn anew
      # for it: open again, had the person closed it meanwhile.
      view
      |> typed_form(
        "#vault-create-form",
        Map.merge(typed, %{"value" => "v", "destination_port" => "eighty"})
      )
      |> render_submit()

      assert [port] =
               texts(view, "#vault-create-advanced-open-2[open] #vault-create-port-refusal")

      refute has_element?(view, "#vault-create-advanced-open-1")
      assert port =~ "Not added: "
      assert refusals.() == [port]
      refute has_element?(view, "#vault-create-refusal")
      change.("destination_port")
      assert refusals.() == []

      # An address for a host: what to leave out, in no word of the vault's own.
      view
      |> typed_form(
        "#vault-create-form",
        Map.merge(typed, %{"value" => "v", "destination_hosts" => "https://api.example.com/v1"})
      )
      |> render_submit()

      assert [address] = texts(view, "#vault-create-hosts-refusal")
      assert address =~ ~r/^Not added: a host .*Leave out https:\/\/ and the path\.$/
      change.("destination_hosts")
      assert refusals.() == []

      # Paths too long for the confirmation to show whole: nothing is asked,
      # and the owner's sentence stands under Paths.
      paths = Enum.map_join(10..41, " ", &"/#{&1}#{String.duplicate("p", 1_000)}")

      view
      |> typed_form(
        "#vault-create-form",
        Map.merge(typed, %{"value" => "v", "destination_paths" => paths})
      )
      |> render_submit()

      assert [long] = texts(view, "#vault-create-paths-refusal")
      assert long =~ "too long to show in full where it is confirmed, so it is not asked"
      assert long =~ "“Paths”"
      assert refusals.() == [long]
      change.("destination_paths")
      assert refusals.() == []

      # More paths than an entry holds: the admission's refusal names the
      # argument, which the field it stands under says already.
      view
      |> typed_form(
        "#vault-create-form",
        Map.merge(typed, %{
          "value" => "v",
          "destination_paths" => Enum.map_join(1..33, " ", &"/#{&1}")
        })
      )
      |> render_submit()

      assert [many] = texts(view, "#vault-create-paths-refusal")
      assert many =~ ~r/^Not added: this .*at most 32$/
      assert refusals.() == [many]
      change.("destination_paths")
      assert refusals.() == []

      # A refusal about no one field is the form's own, which the form
      # names as what describes it.
      assert has_element?(view, ~s(#vault-create-form[aria-describedby="vault-create-refusal"]))

      # Sent again, a refused form's refusal is gone before the answer.
      view
      |> typed_form("#vault-create-form", Map.put(typed, "fields", "sk-no-name"))
      |> render_submit()

      assert refusals.() != []
      view |> typed_form("#vault-create-form", Map.put(typed, "value", "v")) |> render_submit()
      assert refusals.() == []
      assert [_asked] = open_records(ctx)
    end

    test "an open form has one Cancel, beside its solid button, and the header offers nothing " <>
           "while one is open",
         %{view: view} do
      # The header is the page's first block.
      top = fn -> texts(view, "[data-vault] > div:first-child button") end
      assert top.() == ["Sign in with OAuth", "Add a key"]

      for {mode, form, solid} <- [
            {"fields", "#vault-create-form", "Add key"},
            {"oauth", ~s(form[phx-submit="authorize_new"]), "Start sign-in"},
            {"client", "#vault-client-form", "Store the app"}
          ] do
        render_click(view, "show_add", %{"mode" => mode})
        assert has_element?(view, form), mode
        # Every Cancel on the page is the form's one.
        assert texts(view, "button") |> Enum.count(&(&1 == "Cancel")) == 1, mode

        assert texts(view, form <> " button") |> Enum.filter(&(&1 in ["Cancel", solid])) == [
                 solid,
                 "Cancel"
               ]

        assert top.() == [], mode

        refute Enum.any?(
                 texts(view, "button"),
                 &(&1 in ["Add a key", "Sign in with OAuth", "Set an app"])
               ),
               mode

        view |> element(form <> " button", "Cancel") |> render_click()
        refute has_element?(view, form), mode
      end

      assert top.() == ["Sign in with OAuth", "Add a key"]
    end

    test "a form with no key, or with a key and fields both, is refused under the field it is " <>
           "about and nothing is asked",
         %{view: view, ctx: ctx} do
      render_click(view, "show_add", %{"mode" => "fields"})
      typed = %{"name" => named("none"), "destination_hosts" => "api.example.com"}

      view |> typed_form("#vault-create-form", typed) |> render_submit()
      assert texts(view, "#vault-create-value-refusal[role=alert]") == ["Paste the key"]

      view
      |> typed_form("#vault-create-form", Map.merge(typed, %{"value" => "v", "fields" => "A=b"}))
      |> render_submit()

      # The fields are under Advanced, which the refusal opens.
      assert texts(view, "#vault-create-advanced-open-1[open] #vault-create-fields-refusal") ==
               ["Paste the key above, or type its fields here, not both"]

      assert texts(view, "#vault-create-form [data-refusal]") ==
               ["Paste the key above, or type its fields here, not both"]

      assert open_records(ctx) == []
      assert {:ok, []} = Sanctum.Vault.list(ctx)
      assert :sys.get_state(view.pid).socket.assigns.flash == %{}

      # Cancel closes the form, and the refusal goes with it.
      view
      |> element(~s(#vault-create-form button[phx-click="show_add"]), "Cancel")
      |> render_click()

      refute has_element?(view, "#vault-create-form")
      render_click(view, "show_add", %{"mode" => "fields"})
      refute has_element?(view, "#vault-create-form [data-refusal]")
      # A form opened afresh has its Advanced closed again.
      assert has_element?(view, "#vault-create-advanced:not([open])")
    end

    test "the page says which way its keys go, and its one solid button adds one",
         %{view: view} do
      assert texts(view, "[data-explain]") == ["Keys CYFR uses to reach other services."]
      solid = "button.bg-accent-primary"
      assert texts(view, solid) == ["Add a key"]

      render_click(view, "show_add", %{"mode" => "fields"})
      assert texts(view, solid) == ["Add key"]

      # The page's words, with each form open, are a person's.
      PrismWeb.Vocabulary.refute_vocabulary(render(view))
      render_click(view, "show_add", %{"mode" => "oauth"})
      PrismWeb.Vocabulary.refute_vocabulary(render(view))
    end
  end

  describe "a key's row" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      {view, _html} = mount_athanor(conn, "/vault")

      entry =
        create_confirmed!(view, ctx, %{
          "name" => "row key",
          "value" => "sk-row",
          "provider_hint" => "row.example",
          "destination_hosts" => "api.row.example"
        })

      {:ok, view: view, ctx: ctx, entry: entry}
    end

    test "shows its name, where it goes and what uses it; its identifier, kind and field " <>
           "are under Details",
         %{view: view, entry: entry} do
      row = ~s(#vault-entries li[data-id="#{entry.id}"])
      [shown] = texts(view, row <> " > div:first-child")
      assert shown =~ "row key"
      assert shown =~ "https://api.row.example"
      assert shown =~ "no reagent reads it"
      assert shown =~ "Nothing uses it yet."
      refute shown =~ "vlt_"
      refute shown =~ "api_key"
      refute shown =~ "API_KEY"
      # An active key says nothing of its status.
      refute has_element?(view, row <> ~s( [data-test="entry-status"]))

      details = row <> ~s( details [data-test="entry-details"] dd)
      assert texts(view, details) == [entry.id, "api_key · row.example", "API_KEY"]
      assert has_element?(view, row <> " details:not([open])", "Details")
    end

    test "has one Manage, which opens its acts and closes them again", %{view: view, entry: entry} do
      row = ~s(#vault-entries li[data-id="#{entry.id}"])
      panel = "#vault-manage-" <> entry.id
      manage = row <> ~s( [data-test="entry-manage"])

      # Closed, the row's one button in sight is Manage.
      assert has_element?(view, panel <> "[hidden]")
      assert texts(view, row <> " > div:first-child button") == ["Manage"]
      assert has_element?(view, manage <> ~s([aria-expanded="false"]))

      view |> element(manage) |> render_click()
      refute has_element?(view, panel <> "[hidden]")

      assert has_element?(
               view,
               manage <> ~s([aria-expanded="true"][aria-controls="vault-manage-#{entry.id}"])
             )

      assert texts(view, panel <> " > div:first-child button") ==
               ["Replace key", "Rename", "Change destination", "Revoke", "Delete"]

      view |> element(manage) |> render_click()
      assert has_element?(view, panel <> "[hidden]")
    end

    test "each act of Manage still does what it did", %{view: view, ctx: ctx, entry: entry} do
      panel = "#vault-manage-" <> entry.id

      view
      |> element(~s([data-test="entry-manage"][phx-value-id="#{entry.id}"]))
      |> render_click()

      # Rename, in the row.
      view |> element(panel <> ~s( [data-test="entry-rename"])) |> render_click()
      view |> form("#vault-rename-form-" <> entry.id, %{"name" => "row key 2"}) |> render_submit()
      assert {:ok, [%{name: "row key 2"}]} = Sanctum.Vault.list(ctx)

      # Replace key: its form opens in the row, and an act under way keeps
      # the row open.
      view
      |> element(~s([data-test="entry-manage"][phx-value-id="#{entry.id}"]))
      |> render_click()

      assert has_element?(view, panel <> "[hidden]")
      view |> element(panel <> ~s( [data-test="entry-rotate"])) |> render_click()
      refute has_element?(view, panel <> "[hidden]")
      assert has_element?(view, panel <> " #vault-rotate-form-" <> entry.id)

      # Change destination: its form is the row's too, holding what the key holds.
      view |> element(panel <> ~s( [data-test="entry-rebind"])) |> render_click()

      assert has_element?(
               view,
               panel <>
                 ~s( form[data-test="rebind-form"] input[name="destination_hosts"][value="api.row.example"])
             )

      # Revoke and Delete ask first.
      view |> element(panel <> ~s( button[phx-click="ask_revoke"])) |> render_click()
      assert ask_card(view).label == "Revoke"
      answer_ask(view)
      assert {:ok, [%{status: "revoked"}]} = Sanctum.Vault.list(ctx)
      assert texts(view, ~s(li[data-id="#{entry.id}"] [data-test="entry-status"])) == ["revoked"]

      view |> element(panel <> ~s( button[phx-click="ask_delete"])) |> render_click()
      answer_ask(view)
      assert {:ok, []} = Sanctum.Vault.list(ctx)
      assert has_element?(view, "p", "No keys yet")
    end

    test "a key renamed, replaced or sent elsewhere is marked in its row, with no notice",
         %{view: view, ctx: ctx, entry: entry} do
      made = ~s(#vault-entries li.made[data-id="#{entry.id}"])
      quiet = fn -> :sys.get_state(view.pid).socket.assigns.flash == %{} end

      # The mark of the key just added stands until the next press.
      assert has_element?(view, made)
      render_click(view, "show_rename", %{"id" => entry.id})
      refute has_element?(view, made)
      view |> form("#vault-rename-form-" <> entry.id, %{"name" => "row key 2"}) |> render_submit()
      assert has_element?(view, made)
      assert quiet.()

      # The mark stands until the next press.
      render_click(view, "show_rotate", %{"id" => entry.id})
      refute has_element?(view, made)

      # A key of one field is replaced by its new value alone: the vault is
      # sent that field, as the lines sent it.
      rotate = "#vault-rotate-form-" <> entry.id
      assert has_element?(view, rotate <> " input[name='typed_secret[value]'][type=password]")
      refute has_element?(view, rotate <> " textarea")
      view |> typed_form(rotate, %{"value" => " sk-new "}) |> render_submit()
      [%{ref: ref, operation: "vault.rotate"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-rotate-form-" <> _}, 2_000)
      view |> typed_form(rotate, %{"value" => " sk-new "}) |> render_submit()
      assert has_element?(view, made)
      assert material!(ctx, entry.id) == %{"API_KEY" => "sk-new"}
      refute has_element?(view, rotate)
      assert quiet.()

      render_click(view, "show_rebind", %{"id" => entry.id})

      view
      |> form(~s(#vault-rebind-form-#{entry.id}), %{"destination_hosts" => "api.moved.example"})
      |> render_submit()

      for %{ref: ref} <- open_records(ctx), do: Sanctum.TestContext.prove!(ctx, ref)
      wait_until(fn -> has_element?(view, made) end, 2_000, "the moved key's mark")

      assert {:ok, [%{destination: %{"hosts" => ["api.moved.example"]}}]} =
               Sanctum.Vault.list(ctx)

      assert quiet.()
    end

    test "while a row's form is open the header offers nothing, and Rename's box has its label",
         %{view: view, entry: entry} do
      top = fn -> texts(view, "[data-vault] > div:first-child button") end
      assert top.() == ["Sign in with OAuth", "Add a key"]

      for show <- ["show_rename", "show_rotate", "show_rebind"] do
        render_click(view, show, %{"id" => entry.id})
        assert top.() == [], show
        render_click(view, show, %{"id" => entry.id})
        assert top.() == ["Sign in with OAuth", "Add a key"], show
      end

      render_click(view, "show_rename", %{"id" => entry.id})
      box = "vault-rename-name-" <> entry.id

      assert texts(view, ~s(#vault-rename-form-#{entry.id} label[for="#{box}"])) == ["Name"]
      assert has_element?(view, ~s(input##{box}[name="name"][value="row key"]))
    end

    test "a row form's refusal goes when its field changes, and stands while another form's does",
         %{view: view, ctx: ctx, entry: entry} do
      create_confirmed!(view, ctx, %{
        "name" => "held",
        "value" => "sk-held",
        "destination_hosts" => "api.held.example"
      })

      refusal = "#vault-rename-name-#{entry.id}-refusal"
      render_click(view, "show_rename", %{"id" => entry.id})
      view |> form("#vault-rename-form-" <> entry.id, %{"name" => "held"}) |> render_submit()
      assert has_element?(view, refusal)

      # A field of another form is no change to this one.
      render_change(view, "edited", %{"form" => "create", "_target" => ["name"]})
      assert has_element?(view, refusal)

      view
      |> form("#vault-rename-form-" <> entry.id, %{"name" => "held 2"})
      |> render_change(%{"_target" => ["name"]})

      refute has_element?(view, refusal)
    end

    test "a rename, a replacement and a change of destination refused are said in the row, " <>
           "with no notice",
         %{view: view, ctx: ctx, entry: entry} do
      answer = "#vault-manage-#{entry.id} #vault-answer-#{entry.id}[role=alert]"
      # Each is about one field of its form, and stands under it.
      under = fn field -> "#vault-manage-#{entry.id} ##{field}-refusal[role=alert]" end
      quiet = fn -> :sys.get_state(view.pid).socket.assigns.flash == %{} end

      other =
        create_confirmed!(view, ctx, %{
          "name" => "taken",
          "value" => "sk-other",
          "destination_hosts" => "api.other.example"
        })

      refute other.id == entry.id

      # A name another key holds.
      render_click(view, "show_rename", %{"id" => entry.id})
      view |> form("#vault-rename-form-" <> entry.id, %{"name" => "taken"}) |> render_submit()
      assert [refusal] = texts(view, under.("vault-rename-name-" <> entry.id))
      assert refusal =~ "Not renamed: "
      refute has_element?(view, answer)
      # The row is open on it though Manage was never pressed.
      refute has_element?(view, "#vault-manage-#{entry.id}[hidden]")
      assert quiet.()

      # A new key of spaces alone.
      render_click(view, "show_rotate", %{"id" => entry.id})
      refute has_element?(view, answer)

      render_submit(
        view,
        "rotate",
        Map.merge(
          %{
            "entry_id" => entry.id,
            "payload_rev" => "1"
          },
          sent_secrets(view, %{"value" => "  "})
        )
      )

      assert texts(view, under.("vault-rotate-form-#{entry.id}-value")) == ["Paste the new key"]
      refute has_element?(view, answer)
      assert quiet.()

      # A destination with no host.
      render_click(view, "show_rebind", %{"id" => entry.id})

      render_submit(view, "rebind", %{
        "entry_id" => entry.id,
        "destination_hosts" => "",
        "destination_methods" => "",
        "destination_paths" => ""
      })

      assert [refusal] = texts(view, under.("vault-rebind-hosts-" <> entry.id))
      assert refusal =~ "Not changed: "
      refute has_element?(view, answer)
      assert quiet.()
      assert open_records(ctx) == []
    end
  end

  describe "what uses an entry" do
    # A standing allow of `ctx`'s person for `source`'s credential line,
    # naming `entry`, for `caller`, until `until` (`nil`: always).
    defp allow!(ctx, entry, source, caller \\ "any", until \\ nil) do
      {:ok, %{kind: kind, namespace: publisher, name: name}} = Prima.EntryRef.parse(source)
      line = "credential key api.x.ai"

      {:ok, _} =
        Arca.Questions.put_standing(
          Sanctum.Context.actor(ctx),
          %{
            publisher: publisher,
            kind: kind,
            name: name,
            line: line,
            declaration_digest: Prima.Question.Line.digest(line),
            caller: caller,
            effect: "allow",
            vault_entry_id: entry.id,
            until: until
          },
          verify: fn -> :ok end
        )

      :ok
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

    # The entry's name cell: its name, its id and what uses it.
    defp row(entry), do: ~s([data-test="entry-name"][data-id="#{entry.id}"])

    # A key is named as the question's card and the Permissions list name
    # it; another person's is said by the end of its id, its name unread.
    test "a use a key was given is named by the key's name, and another person's key by its id alone",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      entry = entry!(ctx, "Keyed")

      [mine, theirs] =
        for owner <- [user, test_user()] do
          name = "ci-#{System.unique_integer([:positive])}"

          :ok =
            Arca.ApiKeyStorage.create_key(
              ctx.instance,
              %{
                name: name,
                key_hash: :crypto.hash(:sha256, name),
                key_prefix: "cyfr_sk_",
                scope: "[]",
                ip_allowlist: nil,
                created_by: owner.user_id,
                athanor_id: ctx.athanor_id
              },
              Arca.Test.Actor.issuance(owner.user_id)
            )

          {:ok, %{id: id}} = Arca.ApiKeyStorage.get_key(Sanctum.Context.actor(ctx), name)
          %{id: id, name: name}
        end

      allow!(ctx, entry, "r:local.mine", "key:" <> mine.id)
      allow!(ctx, entry, "r:local.theirs", "key:" <> theirs.id)

      {view, html} = mount_athanor(conn, "/vault")

      assert texts(view, row(entry) <> ~s( [data-test="entry-use"])) == [
               "mine (the API key #{mine.name})",
               "theirs (an API key (…#{String.slice(theirs.id, -6, 6)}))"
             ]

      refute html =~ theirs.name
    end

    test "a row names each standing allow that names it", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      grok = entry!(ctx, "My xAI key")
      other = entry!(ctx, "Spare xAI key")
      allow!(ctx, grok, "r:local.grok")
      allow!(ctx, grok, "r:local.grok", "person")
      allow!(ctx, grok, "r:local.grok", "agent:aqua")
      allow!(ctx, grok, "r:local.chat")
      allow!(ctx, other, "r:local.gone", "any", DateTime.add(DateTime.utc_now(), -60, :second))

      {view, _html} = mount_athanor(conn, "/vault")

      # By asker, then caller; a caller named as a question's card names it.
      assert texts(view, row(grok) <> ~s( [data-test="entry-use"])) == [
               "chat",
               "grok (the assistant aqua)",
               "grok",
               "grok (you)"
             ]

      refute has_element?(view, row(grok) <> ~s( [data-test="entry-unused"]))

      # An allow whose time has passed is no use.
      assert texts(view, row(other) <> ~s( [data-test="entry-use"])) == []

      assert texts(view, row(other) <> ~s( [data-test="entry-unused"])) == [
               "Nothing uses it yet."
             ]

      refute has_element?(view, ~s([data-test="entry-uses-unread"]))
    end

    test "an answer given while the page is open names the entry's new use at once",
         %{conn: conn} do
      Cyfr.Test.QuestionFixtures.isolate!()
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      key = entry!(ctx, "My xAI key")

      {:ok, asker} =
        Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "asker", "1.0.0",
          manifest: %{
            "name" => "asker",
            "version" => "1.0.0",
            "publisher" => "local",
            "caps" => %{"egress" => %{"domains" => ["api.x.ai"]}},
            "needs" => %{
              "key" => %{
                "type" => "api_key:x.ai",
                "reason" => "to think",
                "hosts" => ["api.x.ai"],
                "fields" => ["API key"],
                "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}
              }
            }
          }
        )

      {view, _html} = mount_athanor(conn, "/vault")

      assert texts(view, row(key) <> ~s( [data-test="entry-unused"])) == [
               "Nothing uses it yet."
             ]

      line = "credential key api.x.ai"

      {_run, _ref} =
        Cyfr.Test.QuestionFixtures.open!(ctx, asker,
          request: %{line: {:credential, {"key", "api.x.ai"}}, summary: line, operation: line}
        )

      wait_until(fn -> has_element?(view, ~s([data-test="question"])) end, 2_000, "the card")

      view
      |> element(~s([data-test="question-entry"][data-entry="vault_entry_id:#{key.id}"]))
      |> render_click()

      view
      |> element(~s([data-test="question-choice"][data-choice="allow_always_this_caller"]))
      |> render_click()

      used = row(key) <> ~s( [data-test="entry-use"])
      wait_until(fn -> match?(["asker" <> _], texts(view, used)) end, 2_000, "the use")
      refute has_element?(view, row(key) <> ~s( [data-test="entry-unused"]))
      Cyfr.Test.Sandbox.end_views()
    end

    test "a status that asks something of the person says what, in plain words", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      actor = Sanctum.Context.actor(ctx)
      key = entry!(ctx, "Waiting key")

      {:ok, sign_in} =
        Arca.VaultStorage.put(actor, %{
          name: "Waiting sign-in",
          kind: "oauth",
          provider_hint: "example",
          sealed_payload: "sealed-bytes",
          binding_digest: "sha256:d0",
          field_names: ~s(["access_token"]),
          destination: Arca.Test.Shares.destination()
        })

      for id <- [key.id, sign_in.id],
          do: {:ok, _} = Arca.VaultStorage.set_status(actor, id, "needs_reauth")

      {view, html} = mount_athanor(conn, "/vault")

      assert view |> texts(~s([data-test="entry-status"])) |> Enum.sort() == [
               "enter it again",
               "sign in again"
             ]

      refute html =~ "needs_reauth"
    end

    test "a revoked entry offers Delete alone, and a form open on it closes", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      %{id: id} = entry!(ctx, "Old key")
      {view, _html} = mount_athanor(conn, "/vault")

      for show <- ["show_rotate", "show_rebind", "show_rename"],
          do: render_click(view, show, %{"id" => id})

      forms = ["#vault-rotate-form-#{id}", "#vault-rebind-form-#{id}", "#vault-rename-form-#{id}"]
      # Each keeps what is typed in it when the list is read again.
      for form <- forms,
          do: assert(has_element?(view, form <> ~s( [phx-update="ignore"] [name])), form)

      render_click(view, "ask_revoke", %{"id" => id})
      answer_ask(view)

      assert texts(view, ~s([data-test="entry-status"])) == ["revoked"]
      for form <- forms, do: refute(has_element?(view, form), form)
      assert texts(view, ~s(button[phx-value-id="#{id}"])) == ["Manage", "Delete"]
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

    test "entries or sign-in apps that cannot be read say so, never that there are none",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      {view, _html} = mount_athanor(conn, "/vault")

      {html, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          hide_table!("vault_entries")
          hide_table!("oauth_provider_credentials")
          send(view.pid, :load)
          html = render(view)
          restore_table!("oauth_provider_credentials")
          restore_table!("vault_entries")
          html
        end)

      assert has_element?(view, ~s([data-test="entries-unread"]), "could not be read")
      assert has_element?(view, ~s([data-test="clients-unread"]), "could not be read")
      refute html =~ "No keys yet"
    end

    test "revoking an entry is asked with what the vault reads it takes, and says what it took",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      bound = entry!(ctx, "Bound key")
      allow!(ctx, bound, "r:local.grok")
      {view, _html} = mount_athanor(conn, "/vault")

      view
      |> element(~s(button[phx-click="ask_revoke"][phx-value-id="#{bound.id}"]))
      |> render_click()

      assert ask_card(view) == %{
               title: "Revoke Bound key?",
               sentence: "1 reagent still uses it.",
               label: "Revoke"
             }

      html = answer_ask(view)

      assert html =~
               "Done. Credential: Bound key. Its shares: none. Will ask again: " <>
                 "r:local.grok."

      refute html =~ "failed"
    end

    test "answers that cannot be read are said once above the rows, never as nothing using one",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = seated_ctx(user)
      bound = entry!(ctx, "Bound key")
      unused = entry!(ctx, "Unused key")
      allow!(ctx, bound, "r:local.grok")
      {view, _html} = mount_athanor(conn, "/vault")
      assert texts(view, row(bound) <> ~s( [data-test="entry-use"])) == ["grok"]

      {_result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          hide_table!("question_answers")
          send(view.pid, :load)
          html = render(view)
          restore_table!("question_answers")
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
    |> typed_form("#vault-create-form", %{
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
    # A part that holds nothing is not drawn: the way in is the sign-in's form.
    refute html =~ ~s(id="vault-clients")
    render_click(view, "show_add", %{"mode" => "oauth"})
    assert has_element?(view, ~s([data-test="oauth-clients-open"][phx-value-mode="client"]))

    render_click(view, "show_add", %{"mode" => "client"})

    typed = %{
      "provider" => "google",
      "client_id" => "abc.apps.googleusercontent.com",
      "client_secret" => @client_secret
    }

    view |> typed_form("form[phx-submit=set_client]", typed) |> render_submit()

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: seated_athanor().id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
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
    refute has_element?(view, "#vault-clients li")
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
    view |> typed_form("form[phx-submit=set_client]", typed) |> render_submit()

    # Completed: every form marked with its prompt is emptied.
    assert_push_event(
      view,
      "system_layer:clear",
      %{prompt: ^prompt_id, form: "vault-client-form"},
      2_000
    )

    rendered = render(view)
    assert rendered =~ "google"
    assert has_element?(view, "#vault-clients li", "google")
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

    # The owner's sentence, never the page's own.
    assert ask_card(view) == %{
             title: "Remove the google sign-in app?",
             sentence: "Accounts connected through it soon stop working, until you set another.",
             label: "Remove"
           }

    assert ask_card(view).sentence == Sanctum.Catalog.words("oauth.delete_client").sentence

    answer_ask(view)
    html = render(view)
    refute has_element?(view, "#vault-clients")
    assert html =~ "Done. Provider: google."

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
               "provider" => "google",
               "id" => "opc_gone"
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
    render_click(view, "show_add", %{"mode" => "client"})
    local = Sanctum.Vault.OAuthGrant.redirect_uri(Arca.Test.SuiteBoot.instance())
    assert local =~ ~r{\Ahttp://localhost:\d+/}

    assert texts(view, ~s([data-test="client-redirect-uri"])) ==
             [
               "Register this return address with the provider's OAuth app: #{local} " <>
                 @local_return
             ]

    Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example.com"})
    {view, _html} = mount_athanor(conn, "/vault")
    render_click(view, "show_add", %{"mode" => "client"})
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
      assert texts(view, "#vault-oauth-endpoints:not([open]) > summary") ==
               ["Endpoints — preset for google; any other provider names its own"]

      # A provider CYFR does not know is told where its addresses go, in
      # words, never the request's field names.
      view
      |> form("form[phx-submit=authorize_new]", %{
        "name" => "Acme",
        "provider" => "acme",
        "scopes" => "read",
        "destination_hosts" => "api.acme.example"
      })
      |> render_submit()

      # Said under the first of the two, in the fold it opens.
      assert texts(view, "#vault-oauth-endpoints-open-1[open] #vault-oauth-authorize-refusal") ==
               [
                 "Authorization failed: CYFR does not know this provider's addresses. Fill in " <>
                   "its Authorize URL and Token URL."
               ]

      refute has_element?(view, "#vault-answer-oauth")
      refute has_element?(view, "#vault-oauth [data-refusal]", "endpoints_required")
      refute has_element?(view, "#flash-error")

      # More scopes than a confirmation shows whole: said under Scopes, and
      # nothing is asked. Fewer are asked on a card that says, with Details
      # closed, who the account is with and where its tokens go.
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "acme", "cid", "csec")

      ask = fn scopes ->
        view
        |> form("form[phx-submit=authorize_new]", %{
          "name" => "Acme",
          "provider" => "acme",
          "scopes" => Enum.join(scopes, "\n"),
          "destination_hosts" => "api.acme.example",
          "authorize_url" => "https://acme.example/authorize",
          "token_url" => "https://tokens.acme.example/token"
        })
        |> render_submit()
      end

      ask.(for n <- 1..65, do: "scope.#{n}")
      assert [long] = texts(view, "#vault-oauth-scopes-refusal")
      assert long =~ "too long to show in full" and long =~ "“Scopes”"
      assert open_asks(ctx) == []

      # An address that carries a secret is refused under its own field.
      view
      |> form("form[phx-submit=authorize_new]", %{
        "name" => "Acme",
        "provider" => "acme",
        "scopes" => "read",
        "destination_hosts" => "api.acme.example",
        "authorize_url" => "https://acme.example/authorize",
        "token_url" => "https://u:pw@tokens.acme.example/token?client_secret=planted"
      })
      |> render_submit()

      assert [secret] = texts(view, "#vault-oauth-token-refusal")
      assert secret =~ "The Token URL holds a user name, a password or a secret"
      refute has_element?(view, "#vault-oauth-authorize-refusal")
      assert open_asks(ctx) == []

      ask.(["read", "write"])
      assert [%{ref: ref, operation: "vault.authorize"}] = open_asks(ctx)
      waiting_card(view, ref)
      open = "[data-test=confirmation-facts]"

      assert Enum.take(texts(view, open <> " dt"), -6) == [
               "Provider",
               "May be sent to",
               "Its refresh token is sent to",
               "Signs you in at",
               "Scopes",
               "Reagents may read it"
             ]

      assert texts(view, open <> " dd bdi.block") ==
               ["acme", "api.acme.example", "https://tokens.acme.example/token"] ++
                 ["https://acme.example/authorize", "read", "write", "no"]

      {:ok, _ended} =
        Sanctum.Gate.call_external("confirmation", ctx, %{"action" => "cancel", "ref" => ref})

      render(view)

      view
      |> form("form[phx-submit=authorize_new]", %{
        "name" => "My Google",
        "provider" => "google",
        "scopes" => "openid",
        "destination_hosts" => "www.googleapis.com"
      })
      |> render_submit()

      # I4: the answer stands under Start authorization, where the press was.
      assert texts(view, ~s(form[phx-submit=authorize_new] [data-test="oauth-client-needed"] p)) ==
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
      view |> typed_form("form[phx-submit=set_client]", typed) |> render_submit()
      [%{ref: ref, operation: "oauth.set_client"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-client-form"}, 2_000)
      view |> typed_form("form[phx-submit=set_client]", typed) |> render_submit()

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

      # I4: the answer stands in the entry's row, where the press was.
      assert texts(view, ~s([data-test="oauth-client-needed"][data-at="#{entry.id}"] p)) ==
               [@client_needed, return_address]

      refute render(view) =~ "unavailable"
      assert open_records(ctx) == []

      view |> element(~s([data-test="oauth-set-client"])) |> render_click()
      assert has_element?(view, ~s(#vault-client-form input[name="provider"][value="google"]))

      # Stored under its confirmation, the person is told to re-authorize.
      typed = %{"provider" => "google", "client_id" => "cid", "client_secret" => @client_secret}
      view |> typed_form("form[phx-submit=set_client]", typed) |> render_submit()
      [%{ref: ref, operation: "oauth.set_client"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-client-form"}, 2_000)
      view |> typed_form("form[phx-submit=set_client]", typed) |> render_submit()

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
    |> typed_form("form[phx-submit=set_client]", %{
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
    |> typed_form("form[phx-submit=set_client]", %{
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

  describe "a sign-in app's secret" do
    defp client_secret(ctx) do
      {:ok, stored} =
        Sanctum.ProviderCredentials.fetch_for_oauth(ctx.instance, ctx.athanor_id, "google")

      stored["client_secret"]
    end

    defp open_asks(ctx) do
      {:ok, open} = Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)
      open
    end

    # The words of the confirmation waiting on the page, each element's
    # text apart, so a label reads beside its value.
    defp waiting_card(view, ref) do
      wait_until(fn -> render(view) =~ ~s(data-ref="#{ref}") end, 2_000, "the page's prompt")

      view
      |> element("#system-layer-dialog")
      |> render()
      |> String.replace("<", " <")
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.split()
      |> Enum.join(" ")
    end

    test "a blank secret without the public choice is refused in the owner's words, nothing " <>
           "is asked, and the stored secret stays" do
      %{ctx: ctx} = terry = named!("Terry")
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "kept-id", "kept-secret")
      {view, _} = vault!(terry)
      render_click(view, "show_add", %{"mode" => "client"})

      html =
        view
        |> typed_form("form[phx-submit=set_client]", %{
          "provider" => "google",
          "client_id" => "kept-id",
          "client_secret" => ""
        })
        |> render_submit()

      assert html =~ "Could not store"
      assert html =~ "client_secret"
      assert open_asks(ctx) == []
      assert client_secret(ctx) == "kept-secret"
      Cyfr.Test.Sandbox.end_views()
    end

    test "a public client is the form's own choice, and the card says the stored secret is " <>
           "removed; a secret typed over a stored one is said to replace it" do
      %{ctx: ctx} = terry = named!("Terry")
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "kept-id", "kept-secret")
      {view, _} = vault!(terry)

      for {typed, said, stored} <- [
            {%{"client_secret" => "new-secret"}, "replaces the stored one", "new-secret"},
            {%{"client_secret" => "", "public_client" => "true"},
             "the stored one is removed: a public client has none", nil}
          ] do
        render_click(view, "show_add", %{"mode" => "client"})
        typed = Map.merge(%{"provider" => "google", "client_id" => "kept-id"}, typed)
        view |> typed_form("form[phx-submit=set_client]", typed) |> render_submit()

        [%{ref: ref, operation: "oauth.set_client"}] = open_asks(ctx)
        assert waiting_card(view, ref) =~ "Its secret " <> said

        Sanctum.TestContext.prove!(ctx, ref)
        assert_push_event(view, "system_layer:resubmit", %{form: "vault-client-form"}, 2_000)
        view |> typed_form("form[phx-submit=set_client]", typed) |> render_submit()
        wait_until(fn -> client_secret(ctx) == stored end, 2_000, "the client stored")
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a public sign-in app's first secret is said as a secret added, never one replaced" do
      %{ctx: ctx} = terry = named!("Terry")
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "public-id", nil)
      assert nil == client_secret(ctx)
      {view, _} = vault!(terry)
      render_click(view, "show_add", %{"mode" => "client"})

      render_submit(
        view,
        "set_client",
        Map.merge(
          %{
            "provider" => "google",
            "client_id" => "public-id"
          },
          sent_secrets(view, %{"client_secret" => "demo-private-marker"})
        )
      )

      [%{ref: ref}] = open_asks(ctx)
      card = waiting_card(view, ref)
      Cyfr.Test.Sandbox.end_views()
      refute card =~ "demo-private-marker"
      refute card =~ "replaces the stored one"
    end

    test "an empty secret sent through the gate is refused at the owner, the stored one kept" do
      %{ctx: ctx} = named!("Terry")

      :ok =
        Sanctum.TestContext.put_provider_credentials(
          ctx,
          "google",
          "private-id",
          "demo-stored-marker"
        )

      args = %{
        "action" => "set_client",
        "provider" => "google",
        "client_id" => "private-id",
        "client_secret" => ""
      }

      assert {:error, _} =
               Sanctum.TestContext.confirming(ctx, &Sanctum.Gate.call_external("oauth", &1, args))

      assert client_secret(ctx) == "demo-stored-marker"
    end

    test "a stored secret made public says its removal on the card as drawn, Details closed" do
      %{ctx: ctx} = owner = named!("Terry")
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "client", "demo-marker")
      {view, _} = vault!(owner)
      render_click(view, "show_add", %{"mode" => "client"})

      render_submit(
        view,
        "set_client",
        Map.merge(
          %{
            "provider" => "google",
            "client_id" => "client",
            "public_client" => "true"
          },
          sent_secrets(view, %{"client_secret" => ""})
        )
      )

      [%{ref: ref}] = open_asks(ctx)
      assert waiting_card(view, ref) =~ "the stored one is removed"
      visible = view |> texts("[data-test=confirmation-facts]") |> Enum.join(" ")
      Cyfr.Test.Sandbox.end_views()
      assert visible =~ "removed"
    end

    test "the secret box is required until the public choice, and a secret left out is " <>
           "refused in a person's words" do
      %{ctx: ctx} = owner = named!("Terry")
      {view, _} = vault!(owner)
      render_click(view, "show_add", %{"mode" => "client"})

      assert has_element?(
               view,
               "#vault-client-form input[name='typed_secret[client_secret]'][required]"
             )

      assert has_element?(view, "#vault-client-form [data-test=client-public][phx-click]")

      html =
        render_submit(
          view,
          "set_client",
          Map.merge(
            %{
              "provider" => "google",
              "client_id" => "demo-id"
            },
            sent_secrets(view, %{"client_secret" => ""})
          )
        )

      Cyfr.Test.Sandbox.end_views()
      assert open_asks(ctx) == []
      assert html =~ "A sign-in app needs its secret"
      refute html =~ "Missing required field"
    end

    test "a public client's card never says a secret is kept sealed" do
      %{ctx: ctx} = owner = named!("Terry")
      {view, _} = vault!(owner)
      render_click(view, "show_add", %{"mode" => "client"})

      render_submit(view, "set_client", %{
        "provider" => "google",
        "client_id" => "public-id",
        "public_client" => "true"
      })

      [%{ref: ref}] = open_asks(ctx)
      card = waiting_card(view, ref)
      Cyfr.Test.Sandbox.end_views()
      refute card =~ "kept sealed"
      assert card =~ "a public client"
    end

    test "a sign-in app's row names who set it by the name people are shown each other by" do
      %{ctx: ctx} = owner = named!("Terry")
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "demo-id", "demo")
      {view, _} = vault!(owner)
      set_by = texts(view, "[data-test=client-set-by]")
      Cyfr.Test.Sandbox.end_views()
      assert set_by == ["set by Terry"]
    end

    test "a secret of white space alone is refused as an empty one, the stored one kept" do
      %{ctx: ctx} = named!("Terry")
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "private-id", "kept")

      args = %{
        "action" => "set_client",
        "provider" => "google",
        "client_id" => "private-id",
        "client_secret" => "   "
      }

      assert {:error, _} =
               Sanctum.TestContext.confirming(ctx, &Sanctum.Gate.call_external("oauth", &1, args))

      assert client_secret(ctx) == "kept"
    end

    test "a sign-in app set again since it was shown is described as no removal" do
      %{ctx: ctx} = named!("Terry")
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "first-id", "first")
      {:ok, [shown]} = Sanctum.ProviderCredentials.list(ctx)
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "second-id", "second")
      args = %{"provider" => "google", "id" => shown.id}

      assert {:error, {:conflict, _}} = Sanctum.Catalog.describe(ctx, "oauth.delete_client", args)
    end

    test "removing a sign-in app answers what went" do
      %{ctx: ctx} = named!("Terry")
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "demo-id", "demo")
      {:ok, [app]} = Sanctum.ProviderCredentials.list(ctx)
      args = %{"provider" => "google", "id" => app.id}

      {:ok, ran} =
        Sanctum.Gate.call_external("oauth", ctx, Map.put(args, "action", "delete_client"))

      assert {:ok, %{details: %{"provider" => "google"}}} =
               Sanctum.Catalog.receipt(ctx, "oauth.delete_client", args, ran)
    end

    test "a sign-in app whose stored copy cannot be read is set again and removed from the " <>
           "page, each card saying it cannot be read" do
      %{ctx: ctx} = terry = named!("Terry")
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "old-id", "old-secret")
      :ok = Sanctum.TestContext.unreadable_provider_credentials!(ctx, "google")
      {view, _} = vault!(terry)
      render_click(view, "show_add", %{"mode" => "client"})
      typed = %{"provider" => "google", "client_id" => "new-id", "client_secret" => "new-secret"}
      view |> typed_form("form[phx-submit=set_client]", typed) |> render_submit()

      [%{ref: ref, operation: "oauth.set_client"}] = open_asks(ctx)

      assert waiting_card(view, ref) =~
               "Its secret the stored one cannot be read, and is replaced"

      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-client-form"}, 2_000)
      view |> typed_form("form[phx-submit=set_client]", typed) |> render_submit()
      wait_until(fn -> client_secret(ctx) == "new-secret" end, 2_000, "the client stored")

      :ok = Sanctum.TestContext.unreadable_provider_credentials!(ctx, "google")
      {view, _} = vault!(terry)

      view
      |> element("button[phx-click=ask_delete_client][phx-value-provider=google]")
      |> render_click()

      assert ask_card(view).title == "Remove the google sign-in app?"
      answer_ask(view)
      html = render(view)
      Cyfr.Test.Sandbox.end_views()
      refute html =~ ~s(id="vault-clients")
    end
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
          authenticated: true,
          via: :screen
        )

      %{user: user, conn: conn, own: own, ctx: Sanctum.TestContext.via(ctx, :prism)}
    end

    # Traders as Terry's sharing sheet and Shared by you name it.
    defp traders_name(traders), do: "Traders, with Alice, made #{day(traders)}"

    # The day a chat was made, as its name says it.
    defp day(thread), do: Calendar.strftime(thread.created_at, "%-d %B")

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

      # A person who shares nothing is shown no part about sharing.
      refute has_element?(view, "#vault-shared-by-you")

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
               ["Everyone on this CYFR", traders_name(traders)]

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
               ["market key, shared with #{traders_name(traders)}, 0 today, no cap"]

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

      prompt_id = PrismWeb.SystemLayer.Share.prompt(%{id: market.id, name: "market key"}, []).id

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

      for person <- [terry.user.user_id, alice.user.user_id],
          do: Sanctum.Test.People.admit!(person, Arca.Test.SuiteBoot.instance())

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
        {"shared_thread:#{traders.id}", traders_name(traders)}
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

      joined = [
        hd(offered),
        {"shared_thread:#{desk.id}", "Desk, with Bob, made #{day(desk)}"} | tl(offered)
      ]

      wait_until(
        fn -> audiences(view, picker, &LazyHTML.text/1) == joined end,
        2_000,
        "the joined thread offered"
      )

      # A closed thread is no audience: closed, and told to its people as
      # a close tells them.
      Cyfr.Test.ShareFixtures.close!(desk.id)

      wait_until(
        fn -> audiences(view, picker, &LazyHTML.text/1) == offered end,
        2_000,
        "the closed thread no longer offered"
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
      assert texts(view, with_you(share) <> ~s( [data-test="shared-kind"])) == ["· API key"]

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
          traders.id,
          false
        )

      wait_until(fn -> not has_element?(view, with_you(share)) end, 2_000, "the row gone")
      # With nothing shared with the person the part is not drawn.
      refute has_element?(view, "#vault-shared-with-you")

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
      assert has_element?(view, "#vault-shared-with-you")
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
          "person_daily" => 3,
          "total_daily" => nil
        })

      wait_until(
        fn ->
          texts(terry_view, by_you(share) <> ~s( [data-test="share-line"])) ==
            [
              "market key, shared with #{traders_name(traders)}, 0 today, at most 3 a person a day"
            ]
        end,
        2_000,
        "the caps read again"
      )

      # Revoke is asked on the page's card and needs the session alone.
      revoke = by_you(share) <> ~s( [data-test="share-revoke"])
      terry_view |> element(revoke) |> render_click()

      assert ask_card(terry_view) == %{
               title: "Stop sharing market key with #{traders_name(traders)}?",
               sentence: nil,
               label: "Stop sharing"
             }

      answer_ask(terry_view)

      assert has_element?(terry_view, by_you(share) <> ~s([data-status="revoked"]))

      assert texts(terry_view, by_you(share) <> ~s( [data-test="share-line"])) ==
               ["market key, shared with #{traders_name(traders)}, revoked"]

      refute has_element?(terry_view, revoke)
      wait_until(fn -> not has_element?(alice_view, with_you(share)) end, 2_000, "gone")
      Cyfr.Test.Sandbox.end_views()
    end

    # The page names both caps as the form shows them: an event that carries
    # one is refused by the page as the owner refuses it, and the share's
    # limits stand.
    test "a caps submission that carries one cap is refused and changes neither limit" do
      %{terry: terry} = traders!()
      market = key!(terry, "market key", @market)

      share =
        share!(terry, market, %{"audience" => "everyone", "person_daily" => 1, "total_daily" => 0})

      {view, _} = vault!(terry)

      for one <- [%{"person_daily" => "3"}, %{"total_daily" => "7"}] do
        render_submit(view, "share_caps", Map.put(one, "share_id", share.id))
      end

      limits = Enum.map(shares_of(terry), &Map.take(&1, [:person_daily, :total_daily]))
      Cyfr.Test.Sandbox.end_views()
      assert limits == [%{person_daily: 1, total_daily: 0}]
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
                 "market key, shared with #{traders_name(traders)}, 0 today, no use a person, at most 10 in all a day"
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

    test "the audience chosen is the owner's to judge: the one it holds is answered " <>
           "unchanged, a narrowing narrower, each as the owner answers it" do
      %{terry: terry, traders: traders} = traders!()
      market = key!(terry, "market key", @market)
      share = share!(terry, market, %{"audience" => "everyone"})
      {view, _} = vault!(terry)
      form = by_you(share) <> ~s( form[data-test="share-audience-form"])

      view |> element(form) |> render_submit(%{"audience" => "everyone"})
      assert render(view) =~ "The change: none: it is offered to them already."

      view |> element(form) |> render_submit(%{"audience" => "shared_thread:#{traders.id}"})
      html = render(view)
      assert html =~ "The change: narrower: fewer people may use it."
      assert html =~ "Offered to: everyone on this CYFR."
      Cyfr.Test.Sandbox.end_views()
    end

    # The words come from the owner's one reading of the move
    # (`Sanctum.Shares.audience_change/4`): a widening and a move are asked
    # on the confirmation's card as who may use it now, who will, and the
    # change; a narrowing and an unchanged audience, which ask nothing,
    # answer the same.
    test "a change of audience says who may use the share now, who will, and how it changes, " <>
           "on the card that confirms a widening or a move and in the answer of the others" do
      %{terry: terry, traders: traders, alice: alice} = traders!()
      instance = Arca.Test.SuiteBoot.instance()
      owner = terry.user.user_id
      {:ok, buyers} = Sanctum.SharedThreads.create(instance, owner, "Buyers")

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance, owner, buyers.id, user_id: alice.user.user_id)

      market = key!(terry, "market key", @market)
      share = share!(terry, market, %{"audience" => "thread", "thread_id" => traders.id})
      {view, _} = vault!(terry)
      form = by_you(share) <> ~s( form[data-test="share-audience-form"])
      in_traders = "the chat #{traders_name(traders)}"
      in_buyers = "the chat Buyers, with Alice, made #{day(buyers)}"

      for {chosen, asked?, change, from, to} <- [
            {"everyone", true, "wider: more people may use it", in_traders,
             "everyone on this CYFR"},
            {"shared_thread:#{traders.id}", false, "narrower: fewer people may use it",
             "everyone on this CYFR", in_traders},
            {"shared_thread:#{buyers.id}", true, "moved to another chat", in_traders, in_buyers},
            {"shared_thread:#{buyers.id}", false, "none: it is offered to them already",
             in_buyers, in_buyers}
          ] do
        view |> element(form) |> render_submit(%{"audience" => chosen})

        case open_asks(terry.ctx) do
          [%{ref: ref, operation: "share.set_audience"}] ->
            assert asked?
            card = waiting_card(view, ref)
            assert card =~ "The change #{change}"
            assert card =~ "Offered to #{from}"
            assert card =~ "From now on offered to #{to}"
            Sanctum.TestContext.prove!(terry.ctx, ref)
            wait_until(fn -> render(view) =~ "The change: #{change}." end, 2_000, "its answer")

          [] ->
            refute asked?
            html = render(view)
            assert html =~ "The change: #{change}."
            assert html =~ "Offered to: #{from}."
            assert html =~ "From now on offered to: #{to}."
        end
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # A revoke takes the share its dialog named: one moved in another tab
    # while the dialog stood open, with a new share taking the audience it
    # left, is refused as changed, nothing is revoked, and the dialog asks
    # again naming the share as it now is.
    test "a revoke takes the share its dialog named, and one moved since is refused and " <>
           "asked again as it is" do
      %{terry: terry, traders: traders} = traders!()
      market = key!(terry, "market key", @market)
      moving = share!(terry, market, %{"audience" => "everyone"})
      {view, _} = vault!(terry)

      view |> element(by_you(moving) <> ~s( [data-test="share-revoke"])) |> render_click()
      assert ask_card(view).title == "Stop sharing market key with everyone?"

      assert {:ok, _} =
               Sanctum.Gate.call_external("share", terry.ctx, %{
                 "action" => "set_audience",
                 "share_id" => moving.id,
                 "expected" => %{"audience" => "everyone"},
                 "audience" => "thread",
                 "thread_id" => traders.id
               })

      replacement = share!(terry, market, %{"audience" => "everyone"})

      wait_until(
        fn ->
          has_element?(view, by_you(replacement)) and
            has_element?(view, by_you(moving), traders_name(traders))
        end,
        2_000,
        "both shares"
      )

      assert ask_card(view).title == "Stop sharing market key with everyone?"
      answer_ask(view)

      assert render(view) =~ "The share changed since it was shown, so nothing was revoked."
      refute has_element?(view, by_you(moving) <> ~s([data-status="revoked"]))
      refute has_element?(view, by_you(replacement) <> ~s([data-status="revoked"]))

      assert ask_card(view).title ==
               "Stop sharing market key with #{traders_name(traders)}?"

      answer_ask(view)
      assert has_element?(view, by_you(moving) <> ~s([data-status="revoked"]))
      refute has_element?(view, by_you(replacement) <> ~s([data-status="revoked"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # A tincture of the owner's own athanor, `t:<publisher>.<name>`, as the
    # registry holds one installed.
    defp vault_tincture!(%{ctx: ctx}, name, publisher \\ "local") do
      actor = Sanctum.Context.actor(ctx)
      now = DateTime.utc_now()

      manifest = %{
        "name" => name,
        "version" => "1.0.0",
        "publisher" => publisher,
        "tincture" => %{"entry" => "index.html"}
      }

      {:ok, _row} =
        Arca.EntryStorage.put_entry(actor, %{
          id: "cmp_#{name}_#{System.unique_integer([:positive])}",
          name: name,
          version: "1.0.0",
          kind: "t",
          description: name,
          tags: "[]",
          digest: "sha256:" <> String.duplicate("d", 64),
          release_digest: "sha256:" <> String.duplicate("e", 64),
          size: 100,
          exports: "[]",
          manifest: Jason.encode!(manifest),
          publisher: publisher,
          publisher_id: "#{publisher}|#{publisher}|vault",
          source: "filesystem",
          signature_verified: false,
          inserted_at: now,
          updated_at: now
        })

      "t:#{publisher}." <> name
    end

    # The revoke dialog's name for a share: the card Revoke asks on, on a
    # page of its own.
    defp revoke_title(person, share) do
      {view, _} = vault!(person)
      view |> element(by_you(share) <> ~s( [data-test="share-revoke"])) |> render_click()
      ask_card(view).title
    end

    # Two tinctures of one name from two publishers: each share's line and
    # dialog name its publisher, so neither reads as the other.
    test "two shared tinctures of one name are told apart by their publishers, the row and " <>
           "the dialog alike" do
      %{terry: terry} = traders!()

      [local, acme] =
        for reference <- [
              vault_tincture!(terry, "atlas"),
              vault_tincture!(terry, "atlas", "acme")
            ] do
          {:ok, %{share: share}} =
            Sanctum.TestContext.confirming(
              terry.ctx,
              &Sanctum.Gate.call_external("share", &1, %{
                "action" => "create",
                "tincture" => reference,
                "audience" => "everyone"
              })
            )

          share
        end

      {view, _} = vault!(terry)

      for {share, named} <- [{local, "local.atlas"}, {acme, "acme.atlas"}] do
        assert texts(view, by_you(share) <> ~s( [data-test="share-line"])) ==
                 ["the tincture #{named}, shared with everyone, 0 today, no cap"]

        assert revoke_title(terry, share) ==
                 "Stop sharing the tincture #{named} with everyone?"
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # A share's label is its own whatever was revoked since: the page and
    # the delete's receipt name the same two active shares alike.
    test "the delete's receipt names the same two active shares as Shared by you after a revoke" do
      %{terry: terry, traders: traders, alice: alice} = traders!()
      instance = Arca.Test.SuiteBoot.instance()
      owner = terry.user.user_id
      market = key!(terry, "market key", @market)
      first = share!(terry, market, %{"audience" => "thread", "thread_id" => traders.id})
      {:ok, %{ended: false}} = Sanctum.SharedThreads.leave(instance, owner, traders.id, false)
      {view, _} = vault!(terry)
      view |> element(by_you(first) <> ~s( [data-test="share-revoke"])) |> render_click()
      answer_ask(view)
      assert has_element?(view, by_you(first) <> ~s([data-status="revoked"]))

      [second, third] =
        for name <- ["Buyers", "Sellers"] do
          {:ok, chat} = Sanctum.SharedThreads.create(instance, owner, name)

          {:ok, :added} =
            Sanctum.SharedThreads.add(instance, owner, chat.id, user_id: alice.user.user_id)

          share = share!(terry, market, %{"audience" => "thread", "thread_id" => chat.id})
          {:ok, %{ended: false}} = Sanctum.SharedThreads.leave(instance, owner, chat.id, false)
          share
        end

      {view, _} = vault!(terry)

      for {share, nth} <- [{second, "second"}, {third, "third"}] do
        assert has_element?(view, by_you(share), "made #{nth}")
      end

      render_click(view, "ask_delete", %{"id" => market.id})
      assert ask_card(view).sentence == "2 shares still use it."
      answer_ask(view)
      receipt = answered(view)
      refute receipt =~ "made first"
      assert receipt =~ "made second"
      assert receipt =~ "made third"
      Cyfr.Test.Sandbox.end_views()
    end

    # A key shared with two threads its owner has since left, others still
    # in them: the owner reads neither thread, so each share is named by
    # what it recorded when made, and the two never read alike.
    test "two shares with threads their owner has left are told apart without reading either " <>
           "thread" do
      %{terry: terry, traders: traders, alice: alice} = traders!()
      instance = Arca.Test.SuiteBoot.instance()
      owner = terry.user.user_id
      {:ok, buyers} = Sanctum.SharedThreads.create(instance, owner, "Buyers")

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance, owner, buyers.id, user_id: alice.user.user_id)

      market = key!(terry, "market key", @market)

      [first, second] =
        for chat <- [traders, buyers] do
          share = share!(terry, market, %{"audience" => "thread", "thread_id" => chat.id})
          {:ok, %{ended: false}} = Sanctum.SharedThreads.leave(instance, owner, chat.id, false)
          share
        end

      {view, _} = vault!(terry)
      made = Calendar.strftime(first.created_at, "%-d %B")

      for {share, nth} <- [{first, "first"}, {second, "second"}] do
        named = "market key, shared on #{made} with a thread you are no longer in (made #{nth})"

        assert texts(view, by_you(share) <> ~s( [data-test="share-line"])) ==
                 [named <> ", 0 today, no cap"]

        assert revoke_title(terry, share) == "Stop sharing #{named}?"
        refute render(view) =~ "Traders"
        refute render(view) =~ "Buyers"
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # The entry's delete names the shares it ends as their owner names
    # them (`Sanctum.Vault`), on its card and in its answer, as answered.
    test "deleting an entry shared with two threads its owner has left tells the two apart on " <>
           "the card and in the answer, without reading either thread" do
      %{terry: terry, traders: traders, alice: alice} = traders!()
      instance = Arca.Test.SuiteBoot.instance()
      owner = terry.user.user_id
      {:ok, buyers} = Sanctum.SharedThreads.create(instance, owner, "Buyers")

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance, owner, buyers.id, user_id: alice.user.user_id)

      market = key!(terry, "market key", @market)

      [first, _second] =
        for chat <- [traders, buyers] do
          share = share!(terry, market, %{"audience" => "thread", "thread_id" => chat.id})
          {:ok, %{ended: false}} = Sanctum.SharedThreads.leave(instance, owner, chat.id, false)
          share
        end

      {view, _} = vault!(terry)
      made = Calendar.strftime(first.created_at, "%-d %B")

      named =
        for nth <- ["first", "second"],
            do: "a chat you are no longer in, shared on #{made} (made #{nth})"

      render_click(view, "ask_delete", %{"id" => market.id})
      assert ask_card(view).sentence == "2 shares still use it."

      answer_ask(view)
      receipt = :sys.get_state(view.pid).socket.assigns.flash["info"]
      assert receipt =~ "Its shares: #{Enum.join(named, "; ")}."

      refute receipt =~ "Traders"
      refute receipt =~ "Buyers"

      Cyfr.Test.Sandbox.end_views()
    end

    test "a rebind's blank methods and paths clear them, asked as a widening, and a rebind " <>
           "that leaves its methods out is refused before anything is asked" do
      %{terry: terry} = traders!()
      entry = key!(terry, "camera", @market)
      {view, _} = vault!(terry)
      render_click(view, "show_rebind", %{"id" => entry.id})
      assert has_element?(view, ~s([name=destination_methods][value=GET]))

      sent = %{
        "entry_id" => entry.id,
        "destination_hosts" => "api.market.example",
        "destination_paths" => "",
        "destination_scheme" => "https"
      }

      assert render_submit(view, "rebind", sent) =~ "a rebind names methods"
      assert open_asks(terry.ctx) == []

      render_submit(view, "rebind", Map.put(sent, "destination_methods", ""))
      [%{ref: ref}] = open_asks(terry.ctx)
      Sanctum.TestContext.prove!(terry.ctx, ref)
      wait_until(fn -> has_element?(view, "#vault-entries li.made") end, 2_000, "the rebind")
      {:ok, [cleared]} = Sanctum.Vault.list(terry.ctx)
      assert cleared.destination["methods"] == nil
      assert cleared.destination["paths"] == nil
      Cyfr.Test.Sandbox.end_views()
    end

    test "revoking a share and moving it are described by their owner before they are asked" do
      %{terry: terry, traders: traders} = traders!()
      entry = key!(terry, "camera", @market)
      share = share!(terry, entry, %{"audience" => "everyone"})
      shown = %{"share_id" => share.id, "expected" => %{"audience" => "everyone"}}

      assert {:ok, %{details: %{"shared" => "camera"}}} =
               Sanctum.Catalog.describe(terry.ctx, "share.revoke", shown)

      moved = Map.merge(shown, %{"audience" => "thread", "thread_id" => traders.id})

      assert {:ok, %{details: %{"direction" => "narrower" <> _}}} =
               Sanctum.Catalog.describe(terry.ctx, "share.set_audience", moved)
    end

    test "deleting a shared entry counts its share on the card and says its value is erased once it is" do
      %{terry: terry} = traders!()
      entry = key!(terry, "camera", @market)
      share!(terry, entry, %{"audience" => "everyone"})
      {view, _} = vault!(terry)
      render_click(view, "ask_delete", %{"id" => entry.id})

      assert ask_card(view) == %{
               title: "Delete camera?",
               sentence: "1 share still uses it.",
               label: "Delete"
             }

      assert answer_ask(view) =~ "Its value: erased."
      Cyfr.Test.Sandbox.end_views()
    end

    test "a tincture's share names its tincture on its row; widened there it is asked with " <>
           "its card and made once confirmed, and revoked there it ends" do
      %{terry: terry, traders: traders} = traders!()
      reference = vault_tincture!(terry, "atlas")

      {:ok, %{share: share}} =
        Sanctum.TestContext.confirming(
          terry.ctx,
          &Sanctum.Gate.call_external("share", &1, %{
            "action" => "create",
            "tincture" => reference,
            "audience" => "thread",
            "thread_id" => traders.id
          })
        )

      {view, _} = vault!(terry)
      line = by_you(share) <> ~s( [data-test="share-line"])

      assert texts(view, line) == [
               "the tincture atlas, shared with #{traders_name(traders)}, 0 today, no cap"
             ]

      view
      |> element(by_you(share) <> ~s( form[data-test="share-audience-form"]))
      |> render_submit(%{"audience" => "everyone"})

      assert {:ok, [%{ref: ref, operation: "share.set_audience"}]} =
               Arca.PendingConfirmations.list_open(
                 Sanctum.Context.actor(terry.ctx),
                 terry.user.user_id
               )

      preview =
        ~s([data-test="confirmation"][data-ref="#{ref}"] [data-test="confirmation-preview"])

      wait_until(fn -> has_element?(view, preview) end, 2_000, "the widening's card")
      assert has_element?(view, preview, "atlas")
      assert has_element?(view, preview, "Whoever visits it runs it as you")

      assert texts(view, line) == [
               "the tincture atlas, shared with #{traders_name(traders)}, 0 today, no cap"
             ]

      Sanctum.TestContext.prove!(terry.ctx, ref)

      wait_until(
        fn ->
          texts(view, line) == ["the tincture atlas, shared with everyone, 0 today, no cap"]
        end,
        2_000,
        "the widened audience"
      )

      view |> element(by_you(share) <> ~s( [data-test="share-revoke"])) |> render_click()
      answer_ask(view)

      assert has_element?(view, by_you(share) <> ~s([data-status="revoked"]))
      assert texts(view, line) == ["the tincture atlas, shared with everyone, revoked"]
      Cyfr.Test.Sandbox.end_views()
    end

    test "the create form asks methods and paths as what sharing needs, and Change " <>
           "destination moves a key there, after which Share is offered" do
      %{terry: terry} = traders!()
      open_ended = key!(terry, "open key", %{"hosts" => ["api.market.example"]})
      {view, _} = vault!(terry)

      render_click(view, "show_add", %{"mode" => "fields"})

      # Where it may be sent is asked in plain sight; the rest of a
      # destination is under Advanced.
      assert texts(view, ~s(#vault-create-form label[for="vault-create-hosts"])) ==
               ["Where it may be sent"]

      assert texts(
               view,
               ~s(#vault-create-advanced [data-test="create-destination"] label)
             )
             |> Enum.take(4) == [
               "Scheme",
               "Port (optional)",
               "Methods — needed to share it",
               "Path prefixes — needed to share it"
             ]

      # An OAuth entry is never shared: its form keeps them optional.
      render_click(view, "show_add", %{"mode" => "oauth"})

      assert texts(view, ~s([data-test="oauth-destination"] label)) |> Enum.slice(2, 2) ==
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

      assert has_element?(view, ~s(#vault-entries li.made[data-id="#{open_ended.id}"]))
      refute render(view) =~ "Destination changed."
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
        fn -> has_element?(view, "#vault-entries li.made") end,
        2_000,
        "the confirmed change of destination"
      )

      assert {:ok, %{entries: entries}} =
               Sanctum.Gate.call_external("vault", terry.ctx, %{"action" => "list"})

      assert %{attach_only: false} = Enum.find(entries, &(&1.id == market.id))
      Cyfr.Test.Sandbox.end_views()
    end

    test "the parts about sharing are drawn only when they hold something" do
      %{terry: terry, alice: alice, traders: traders} = traders!()
      market = key!(terry, "market key", @market)
      {view, _} = vault!(terry)
      {theirs, _} = vault!(alice)

      for page <- [view, theirs],
          part <- ~w(#vault-shared-by-you #vault-shared-with-you #vault-clients) do
        refute has_element?(page, part), part
      end

      share = share!(terry, market, %{"audience" => "thread", "thread_id" => traders.id})
      wait_until(fn -> has_element?(view, by_you(share)) end, 2_000, "the share listed")
      wait_until(fn -> has_element?(theirs, with_you(share)) end, 2_000, "the offer listed")

      # Keys and tinctures are both shared here, and the machine's
      # operator is the one who can read a key (`legal_live.ex`).
      assert texts(view, "#vault-shared-by-you [data-explain]") == [
               "Keys and tinctures of yours that others on this CYFR may use. No one sees a " <>
                 "key but whoever runs the machine this CYFR runs on."
             ]

      assert texts(theirs, "#vault-shared-with-you [data-explain]") == [
               "Keys others on this CYFR share with you, which you may use in what you run. " <>
                 "You never see a key."
             ]

      refute has_element?(view, "#vault-shared-with-you")
      refute has_element?(theirs, "#vault-shared-by-you")
      Cyfr.Test.Sandbox.end_views()
    end

    test "a key is a row of a list, not of a table: nothing scrolls sideways and nothing sticks" do
      %{terry: terry} = traders!()
      market = key!(terry, "market key", @market)
      {view, _} = vault!(terry)

      assert texts(view, "table th") == []
      assert has_element?(view, ~s(ul#vault-entries > li[data-id="#{market.id}"]))
      assert texts(view, "#vault-entries .sticky") == []
      Cyfr.Test.Sandbox.end_views()
    end

    test "Rotate opens its form in the entry's row, focused, and a renamed field is refused " <>
           "before anything is asked" do
      %{terry: terry} = traders!()
      market = key!(terry, "market key", @market)
      {view, _} = vault!(terry)

      render_click(view, "show_rotate", %{"id" => market.id})
      row = ~s(#vault-entries [data-test="entry-name"][data-id="#{market.id}"])
      rotate = "#vault-rotate-form-" <> market.id
      assert has_element?(view, row <> " " <> rotate)
      # Focus lands on the form's own field: a focus with no target is the
      # element it is mounted on.
      [mounted] =
        view
        |> element(rotate <> " input[name='typed_secret[value]'][type=password]")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("phx-mounted")

      assert Jason.decode!(mounted) == [["focus", %{}]]
      # A key of one field asks for its new value alone, and names no field.
      refute has_element?(view, rotate <> " textarea")
      refute texts(view, rotate <> " label") |> hd() =~ "MARKET_KEY"

      # A field renamed by a hand-made submit is the vault's to refuse.
      html =
        render_submit(
          view,
          "rotate",
          Map.merge(
            %{
              "entry_id" => market.id,
              "payload_rev" =>
                view
                |> element(rotate <> " input[name=payload_rev]")
                |> render()
                |> LazyHTML.from_fragment()
                |> LazyHTML.attribute("value")
                |> hd()
            },
            sent_secrets(view, %{"fields" => "API key=mk-renamed"})
          )
        )

      assert html =~
               "Rotate failed: field_names_changed: a rotation replaces values only; each " <>
                 "field keeps its name"

      refute html =~ "use rebind"
      assert open_records(terry.ctx) == []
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

      # The name it already holds is no other entry's: saved, unchanged.
      view
      |> element(form)
      |> render_submit(%{"entry_id" => market.id, "name" => "market key"})

      assert has_element?(view, ~s(#vault-entries li.made[data-id="#{market.id}"]))
      refute render(view) =~ "Renamed."
      assert names_of(terry) == ["market key", "other key"]
      refute has_element?(view, form)
      view |> element(rename) |> render_click()

      view
      |> element(form)
      |> render_submit(%{"entry_id" => market.id, "name" => "quotes key"})

      assert names_of(terry) == ["other key", "quotes key"]
      refute has_element?(view, form)

      assert texts(
               view,
               ~s([data-test="entry-name"][data-id="#{market.id}"] [data-test="entry-title"])
             ) ==
               ["quotes key"]

      assert has_element?(view, ~s(#vault-entries li.made[data-id="#{market.id}"]))
      Cyfr.Test.Sandbox.end_views()
    end

    defp connection!(%{ctx: ctx}, name, entry_name) do
      {:ok, _} =
        Sanctum.Gate.call_external("connections", ctx, %{
          "action" => "create",
          "name" => name,
          "config" => %{
            "url" => "https://example.com/mcp",
            "headers" => %{"Authorization" => "vault:" <> entry_name}
          }
        })
    end

    # A program reading the entry from its environment, stored as a row is
    # (no backends service runs in the suite), and disabled, so the listing
    # starts nothing.
    defp driven_program!(%{ctx: ctx}, name, entry_name) do
      {:ok, _} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: name,
          talk: "terminal",
          enabled: false,
          home: "scratch",
          command: "npx -y some-harness",
          env: %{"TOKEN" => "vault:" <> entry_name}
        })
    end

    defp readers_line(view), do: texts(view, ~s([data-test="rename-readers"]))

    test "the rename form names, as it opens, each program and connection that reads the " <>
           "entry by its name, one made after the page loaded included, each by its kind" do
      %{terry: terry} = traders!()
      token = key!(terry, "bridge-token", %{"hosts" => ["example.com"]})
      {view, _} = vault!(terry)
      rename = ~s([data-test="entry-rename"][phx-value-id="#{token.id}"])

      # Made after the page loaded, as in another tab.
      connection!(terry, "bridge", "bridge-token")

      view |> element(rename) |> render_click()

      assert readers_line(view) ==
               [
                 "The connection bridge reads this entry by its name; renamed, it no longer finds it."
               ]

      view |> element(rename) |> render_click()
      driven_program!(terry, "harness", "bridge-token")
      view |> element(rename) |> render_click()

      assert readers_line(view) ==
               [
                 "The connection bridge and the program harness read this entry by its name; " <>
                   "renamed, they no longer find it."
               ]

      Cyfr.Test.Sandbox.end_views()
    end

    test "a program reading the entry from its environment is named as a program" do
      %{terry: terry} = traders!()
      token = key!(terry, "bridge-token", %{"hosts" => ["example.com"]})
      driven_program!(terry, "harness", "bridge-token")
      {view, _} = vault!(terry)

      assert texts(view, ~s([data-test="entry-use"])) == ["The program harness"]
      refute has_element?(view, ~s([data-test="entry-unused"]))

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
      connection!(terry, "bridge", "bridge-token")

      view |> element(form) |> render_submit(%{"entry_id" => token.id, "name" => "renamed"})

      assert render(view) =~
               "Not renamed: who reads this entry changed. Check the list and save again."

      assert names_of(terry) == ["bridge-token"]
      assert has_element?(view, form)

      assert readers_line(view) ==
               [
                 "The connection bridge reads this entry by its name; renamed, it no longer finds it."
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
      connection!(terry, "bridge", "bridge-token")
      {view, _} = vault!(terry)
      form = ~s(form[data-test="rename-form"])

      unread =
        "Who reads this entry by its name could not be read, so nothing is renamed until it " <>
          "can be. Try again shortly."

      {_html, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          hide_table!("connections")

          view
          |> element(~s([data-test="entry-rename"][phx-value-id="#{token.id}"]))
          |> render_click()

          assert texts(view, ~s([data-test="rename-readers-unread"])) == [unread]
          assert readers_line(view) == []

          view |> element(form) |> render_submit(%{"entry_id" => token.id, "name" => "renamed"})
          restore_table!("connections")
        end)

      assert render(view) =~
               "Not renamed: who reads this entry by its name could not be read. Try again shortly."

      assert names_of(terry) == ["bridge-token"]

      # The listing answers again: the save shows the reader it now names,
      # and renames nothing until saved over it.
      view |> element(form) |> render_submit(%{"entry_id" => token.id, "name" => "renamed"})

      assert readers_line(view) ==
               [
                 "The connection bridge reads this entry by its name; renamed, it no longer finds it."
               ]

      refute has_element?(view, ~s([data-test="rename-readers-unread"]))
      assert names_of(terry) == ["bridge-token"]
      Cyfr.Test.Sandbox.end_views()
    end

    test "while who reads an entry cannot be read, Revoke's warning and the row say so, " <>
           "and Revoke stays offered" do
      %{terry: terry} = traders!()
      token = key!(terry, "bridge-token", %{"hosts" => ["example.com"]})
      connection!(terry, "bridge", "bridge-token")
      unknown = "Which programs and connections read this entry by its name could not be read."
      revoke = ~s(button[phx-click="ask_revoke"][phx-value-id="#{token.id}"])

      # The listing fails as the page mounts and as Revoke is asked, which
      # reads the readers again.
      {view, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          hide_table!("connections")

          try do
            {view, _html} = vault!(terry)
            render(view)
            view |> element(revoke) |> render_click()
            view
          after
            restore_table!("connections")
          end
        end)

      assert ask_card(view) == %{
               title: "Revoke bridge-token?",
               sentence: "What uses it could not be read.",
               label: "Revoke"
             }

      assert texts(view, ~s([data-test="entry-readers-unread"])) == [unknown]
      refute has_element?(view, ~s([data-test="entry-unused"]))
      refute render(view) =~ "used by the connection bridge"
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
        |> LazyHTML.query("#flash-error span:first-child, #vault-entries [data-refusal]")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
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
      assert has_element?(view, ~s(#vault-entries li.made[data-id="#{second.id}"]))
      refute render(view) =~ "Now the default for"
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
      typed = %{"value" => "mk-sentinel-rotated"}
      view |> typed_form("#" <> rotate, typed) |> render_submit()

      assert {:ok, [%{ref: ref, operation: "vault.rotate"}]} =
               Arca.PendingConfirmations.list_open(
                 Sanctum.Context.actor(terry.ctx),
                 terry.ctx.user_id
               )

      # Asked is not rotated: the listing is kept until the value changes.
      assert {:ok, _listing} = Arca.Cache.get(kept)
      Sanctum.TestContext.prove!(terry.ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: ^rotate}, 2_000)
      view |> typed_form("#" <> rotate, typed) |> render_submit()

      assert has_element?(view, ~s(#vault-entries li.made[data-id="#{market.id}"]))
      refute render(view) =~ "Material rotated"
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
               ["market key, shared with #{traders_name(traders)}, revoked"]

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

    for action <- [:delete, :revoke], timing <- [:before_ask, :before_press] do
      test "a #{action}'s receipt names the audience its transaction took, the share moved " <>
             "#{timing}, never the page's rows" do
        %{terry: owner, traders: chat} = traders!()
        key = key!(owner, "Camera", @market)
        share = share!(owner, key, %{"audience" => "everyone"})
        {view, _} = vault!(owner)
        actor = Sanctum.Context.actor(owner.ctx)

        move = fn ->
          {:ok, _} =
            Arca.Shares.set_audience(
              actor,
              share.id,
              %{audience: "everyone", thread_id: nil},
              %{audience: "thread", thread_id: chat.id}
            )
        end

        if unquote(timing) == :before_ask, do: move.()
        render_click(view, "ask_#{unquote(action)}", %{"id" => key.id})
        assert ask_card(view).sentence == "1 share still uses it."
        if unquote(timing) == :before_press, do: move.()
        answer_ask(view)

        assert {:ok, %{status: "revoked", audience: "thread", thread_id: thread_id}} =
                 Arca.Shares.get(actor, share.id)

        assert thread_id == chat.id
        flash = answered(view)
        Cyfr.Test.Sandbox.end_views()
        assert flash =~ "Traders"
        refute flash =~ "everyone"
      end
    end

    for action <- [:delete, :revoke] do
      test "a #{action} answers the audience its transaction revoked, a move landing inside " <>
             "the act's own read" do
        %{terry: owner, traders: chat} = traders!()
        key = key!(owner, "Camera", @market)
        share = share!(owner, key, %{"audience" => "everyone"})
        {view, _} = vault!(owner)
        render_click(view, "ask_#{unquote(action)}", %{"id" => key.id})
        assert ask_card(view).sentence == "1 share still uses it."
        handler = "vault-move-#{System.unique_integer([:positive])}"
        on_exit(fn -> :telemetry.detach(handler) end)
        me = self()
        pid = view.pid

        :ok =
          :telemetry.attach(
            handler,
            [:arca, :repo, :query],
            fn _, _, meta, _ ->
              if self() == pid and meta.source == "vault_entries" and
                   String.starts_with?(meta.query, "SELECT") and Process.get(:moving) == nil do
                Process.put(:moving, true)

                send(
                  me,
                  {:moved,
                   Sanctum.Shares.set_audience(owner.ctx, %{
                     share_id: share.id,
                     expected: %{audience: "everyone", thread_id: nil},
                     audience: "thread",
                     thread_id: chat.id
                   })}
                )
              end
            end,
            nil
          )

        answer_ask(view)
        assert_received {:moved, {:ok, %{direction: :narrower}}}

        assert {:ok, %{status: "revoked", audience: "thread"}} =
                 Arca.Shares.get(Sanctum.Context.actor(owner.ctx), share.id)

        flash = answered(view)
        Cyfr.Test.Sandbox.end_views()
        assert flash =~ "Traders"
        refute flash =~ "everyone"
      end
    end

    test "while the chats cannot be read, a share to a chat is never said to be left, nor " <>
           "offered everyone" do
      %{terry: owner, traders: chat} = traders!()
      key = key!(owner, "Camera", @market)
      share!(owner, key, %{"audience" => "thread", "thread_id" => chat.id})
      hide_table!("thread_members")

      {view, _} =
        try do
          vault!(owner)
        after
          restore_table!("thread_members")
        end

      render_click(view, "ask_revoke", %{"id" => key.id})
      assert ask_card(view).sentence == "1 share still uses it."
      answer_ask(view)
      receipt = answered(view)
      Cyfr.Test.Sandbox.end_views()
      refute receipt =~ "no longer in"
      assert receipt =~ "Traders"
    end

    test "while the chats cannot be read, two shares of one key to two chats are told apart " <>
           "and neither is said to be left" do
      %{terry: owner, traders: traders, alice: alice} = traders!()
      instance = Arca.Test.SuiteBoot.instance()
      {:ok, buyers} = Sanctum.SharedThreads.create(instance, owner.user.user_id, "Buyers")

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance, owner.user.user_id, buyers.id,
          user_id: alice.user.user_id
        )

      key = key!(owner, "Camera", @market)

      for chat <- [traders, buyers],
          do: share!(owner, key, %{"audience" => "thread", "thread_id" => chat.id})

      hide_table!("thread_members")

      {view, _} =
        try do
          vault!(owner)
        after
          restore_table!("thread_members")
        end

      lines = texts(view, ~s([data-test="share-line"]))
      Cyfr.Test.Sandbox.end_views()
      assert length(lines) == 2
      assert Enum.uniq(lines) == lines
      refute Enum.any?(lines, &(&1 =~ "no longer in"))
    end

    test "two publishers' tinctures of one name are told apart on the revoke's card, its " <>
           "facts and its receipt" do
      %{terry: terry} = traders!()

      shares =
        for ref <- [vault_tincture!(terry, "atlas"), vault_tincture!(terry, "atlas", "acme")] do
          {:ok, %{share: share}} =
            Sanctum.TestContext.confirming(
              terry.ctx,
              &Sanctum.Gate.call_external("share", &1, %{
                "action" => "create",
                "tincture" => ref,
                "audience" => "everyone"
              })
            )

          share
        end

      shown =
        for share <- shares do
          args = %{"share_id" => share.id, "expected" => %{"audience" => "everyone"}}
          {:ok, %{details: details}} = Sanctum.Catalog.describe(terry.ctx, "share.revoke", args)
          {view, _} = vault!(terry)
          view |> element(by_you(share) <> ~s( [data-test="share-revoke"])) |> render_click()
          title = ask_card(view).title
          answer_ask(view)
          flash = answered(view)
          {title, details, flash}
        end

      Cyfr.Test.Sandbox.end_views()
      [{title1, details1, flash1}, {title2, details2, flash2}] = shown
      assert title1 != title2
      assert details1 != details2
      assert flash1 != flash2
    end

    test "a revoked share is described as no move, as the move refuses it" do
      %{terry: owner, traders: chat} = traders!()
      key = key!(owner, "Camera", @market)
      share = share!(owner, key, %{"audience" => "everyone"})

      {:ok, _} =
        Sanctum.Shares.revoke(owner.ctx, share.id, %{audience: "everyone", thread_id: nil})

      args = %{
        "share_id" => share.id,
        "expected" => %{"audience" => "everyone"},
        "audience" => "thread",
        "thread_id" => chat.id
      }

      assert {:error, _} =
               Sanctum.Gate.call_external(
                 "share",
                 owner.ctx,
                 Map.put(args, "action", "set_audience")
               )

      assert {:error, _} = Sanctum.Catalog.describe(owner.ctx, "share.set_audience", args)
    end

    test "a move to a chat its owner has left is described as no move, as the move refuses it" do
      %{terry: owner, traders: chat} = traders!()
      key = key!(owner, "Camera", @market)
      share = share!(owner, key, %{"audience" => "everyone"})

      {:ok, %{ended: false}} =
        Sanctum.SharedThreads.leave(
          Arca.Test.SuiteBoot.instance(),
          owner.user.user_id,
          chat.id,
          false
        )

      args = %{
        "share_id" => share.id,
        "expected" => %{"audience" => "everyone"},
        "audience" => "thread",
        "thread_id" => chat.id
      }

      assert {:error, _} =
               Sanctum.Gate.call_external(
                 "share",
                 owner.ctx,
                 Map.put(args, "action", "set_audience")
               )

      assert {:error, _} = Sanctum.Catalog.describe(owner.ctx, "share.set_audience", args)

      assert {:ok, %{status: "active", audience: "everyone"}} =
               Arca.Shares.get(Sanctum.Context.actor(owner.ctx), share.id)
    end

    test "a share moved since its revoke was asked is described as no revoke, as the revoke " <>
           "refuses it" do
      %{terry: owner, traders: chat} = traders!()
      key = key!(owner, "Camera", @market)
      share = share!(owner, key, %{"audience" => "everyone"})
      args = %{"share_id" => share.id, "expected" => %{"audience" => "everyone"}}

      {:ok, _} =
        Sanctum.Shares.set_audience(owner.ctx, %{
          share_id: share.id,
          expected: %{audience: "everyone"},
          audience: "thread",
          thread_id: chat.id
        })

      assert {:error, _} =
               Sanctum.Gate.call_external("share", owner.ctx, Map.put(args, "action", "revoke"))

      assert {:ok, %{status: "active"}} =
               Arca.Shares.get(Sanctum.Context.actor(owner.ctx), share.id)

      assert {:error, _} = Sanctum.Catalog.describe(owner.ctx, "share.revoke", args)
    end

    test "a connection made after the page opened is named on the delete's card and receipt" do
      %{terry: owner} = traders!()
      entry = key!(owner, "bridge-token", %{"hosts" => ["example.com"]})
      {view, _} = vault!(owner)
      connection!(owner, "bridge", "bridge-token")
      render_click(view, "ask_delete", %{"id" => entry.id})
      card = ask_card(view)
      answer_ask(view)
      flash = :sys.get_state(view.pid).socket.assigns.flash["info"]
      Cyfr.Test.Sandbox.end_views()
      assert card.sentence == "The connection bridge still uses it."
      assert flash =~ "bridge"
    end

    # A name is the person's own text: the question puts the audience
    # after it and changes nothing within it.
    test "two keys whose names differ only by a word the question uses read differently" do
      %{terry: owner} = traders!()

      shares =
        for name <- ["travel, shared with family", "travel with family"],
            do: {name, share!(owner, key!(owner, name, @market), %{"audience" => "everyone"})}

      for {name, share} <- shares do
        assert revoke_title(owner, share) == "Stop sharing #{name} with everyone?"
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # What still uses a key: one of a kind by its name, several by their
    # count, and nothing said when nothing does or once it is revoked.
    test "a delete says what still uses the entry, by name or count, and nothing when nothing does" do
      %{terry: owner} = traders!()

      entry =
        key!(owner, "bridge-token", %{
          "hosts" => ["example.com"],
          "methods" => ["GET", "POST"],
          "paths" => ["/"]
        })

      {view, _} = vault!(owner)

      asked = fn act ->
        render_click(view, "ask_#{act}", %{"id" => entry.id})
        card = ask_card(view)
        view |> element(~s(#system-layer [data-test="prompt-dismiss"])) |> render_click()
        card
      end

      assert asked.("delete") == %{title: "Delete bridge-token?", sentence: nil, label: "Delete"}
      assert asked.("revoke") == %{title: "Revoke bridge-token?", sentence: nil, label: "Revoke"}

      connection!(owner, "bridge", "bridge-token")
      allow!(owner.ctx, entry, "r:local.grok")
      allow!(owner.ctx, entry, "r:local.other")
      share!(owner, entry, %{"audience" => "everyone"})

      assert asked.("delete").sentence ==
               "The connection bridge, 2 reagents and 1 share still use it."

      connection!(owner, "second", "bridge-token")

      assert asked.("revoke").sentence ==
               "2 connections, 2 reagents and 1 share still use it."

      render_click(view, "ask_revoke", %{"id" => entry.id})
      answer_ask(view)
      assert asked.("delete").sentence == nil
      Cyfr.Test.Sandbox.end_views()
    end

    test "a key's audience card says what is true of the people it reaches" do
      %{terry: owner, traders: chat} = traders!()
      key = key!(owner, "Camera", @market)
      share = share!(owner, key, %{"audience" => "thread", "thread_id" => chat.id})
      {view, _} = vault!(owner)

      view
      |> element(by_you(share) <> " form[data-test=share-audience-form]")
      |> render_submit(%{"audience" => "everyone"})

      [%{ref: ref}] = open_asks(owner.ctx)
      card = waiting_card(view, ref)
      Cyfr.Test.Sandbox.end_views()
      refute card =~ "each of them acts as you"
    end

    test "a share to a chat its owner has left opens its audience menu at that chat, never " <>
           "at everyone" do
      %{terry: terry, traders: traders} = traders!()
      instance = Arca.Test.SuiteBoot.instance()
      market = key!(terry, "market key", @market)
      share = share!(terry, market, %{"audience" => "thread", "thread_id" => traders.id})

      {:ok, %{ended: false}} =
        Sanctum.SharedThreads.leave(instance, terry.user.user_id, traders.id, false)

      {view, _} = vault!(terry)
      selected = texts(view, by_you(share) <> " select[name=audience] option[selected]")
      Cyfr.Test.Sandbox.end_views()
      assert [own] = selected
      refute own =~ "Everyone"
      assert own =~ "no longer in"
    end

    test "while the chats cannot be read, the page says so and offers no change of audience" do
      %{terry: owner, traders: chat} = traders!()
      key = key!(owner, "Camera", @market)
      share = share!(owner, key, %{"audience" => "thread", "thread_id" => chat.id})
      hide_table!("thread_members")

      {view, _} =
        try do
          vault!(owner)
        after
          restore_table!("thread_members")
        end

      unread = texts(view, "[data-test=chats-unread]")
      form? = has_element?(view, by_you(share) <> " [data-test=share-audience-form]")
      line = texts(view, by_you(share) <> ~s( [data-test="share-line"]))
      Cyfr.Test.Sandbox.end_views()
      assert [_said] = unread
      refute form?
      refute Enum.join(line) =~ "no longer in"
    end

    test "a key's audience card has no line of a tincture's link" do
      %{terry: owner, traders: chat} = traders!()
      key = key!(owner, "Camera", @market)
      share = share!(owner, key, %{"audience" => "thread", "thread_id" => chat.id})
      {view, _} = vault!(owner)

      view
      |> element(by_you(share) <> " form[data-test=share-audience-form]")
      |> render_submit(%{"audience" => "everyone"})

      [%{ref: ref}] = open_asks(owner.ctx)
      card = waiting_card(view, ref)
      Cyfr.Test.Sandbox.end_views()
      refute card =~ "Its link is posted in"
    end

    test "a card's title wraps a long name within the card" do
      %{terry: owner} = traders!()
      key = key!(owner, String.duplicate("a", 120), @market)
      {view, _} = vault!(owner)
      render_click(view, "ask_delete", %{"id" => key.id})

      [class] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#system-layer-title")
        |> LazyHTML.attribute("class")

      Cyfr.Test.Sandbox.end_views()
      assert class =~ "[overflow-wrap:anywhere]"
    end

    test "a key's widening is read on the card as drawn, Details closed" do
      %{terry: owner, traders: chat} = traders!()
      key = key!(owner, "Camera", @market)
      share = share!(owner, key, %{"audience" => "thread", "thread_id" => chat.id})
      {view, _} = vault!(owner)

      view
      |> element(by_you(share) <> " form[data-test=share-audience-form]")
      |> render_submit(%{"audience" => "everyone"})

      [%{ref: ref}] = open_asks(owner.ctx)
      assert waiting_card(view, ref) =~ "wider: more people"
      visible = view |> texts("[data-test=confirmation-facts]") |> Enum.join(" ")
      Cyfr.Test.Sandbox.end_views()
      assert visible =~ "Traders"
      assert visible =~ "everyone on this CYFR"
      assert visible =~ "more people"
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
        authenticated: true,
        via: :screen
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

      view |> typed_form("#vault-create-form", typed) |> render_submit()
      assert [%{ref: ref, operation: "vault.create"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-create-form"}, 2_000)

      # The browser sends the form again, its values no longer reading.
      unreadable = %{typed | "fields" => "no equals sign"}
      html = view |> typed_form("#vault-create-form", unreadable) |> render_submit()

      assert html =~ no_name(1, "API key=…")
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
      view |> typed_form("#vault-create-form", typed) |> render_submit()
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

      view |> typed_form("#vault-create-form", typed) |> render_submit()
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

      view |> typed_form("#vault-create-form", typed) |> render_submit()
      assert [%{ref: ref, operation: "vault.create"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-create-form"}, 2_000)

      hide_confirmations!()

      view
      |> typed_form("#vault-create-form", %{typed | "fields" => "no equals sign"})
      |> render_submit()

      html = render(view)
      holds = page_state(view) =~ "cnf_"
      restore_confirmations!()

      refute holds
      assert html =~ no_name(1, "API key=…") <> ". " <> @page_not_withdrawn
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

      view |> typed_form(rotate, %{"value" => "second"}) |> render_submit()
      assert [%{ref: ref, operation: "vault.rotate"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-rotate-form-" <> _}, 2_000)

      hide_confirmations!()
      view |> typed_form(rotate, %{"value" => "  "}) |> render_submit()
      html = render(view)
      holds = page_state(view) =~ "cnf_"
      restore_confirmations!()

      refute holds
      assert html =~ "Paste the new key. " <> @page_not_withdrawn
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
        |> typed_form("#vault-create-form", %{
          "name" => "pasted-#{System.unique_integer([:positive])}",
          "kind" => "api_key",
          "fields" => "TOKEN=ok\n#{pasted}",
          "destination_hosts" => "api.example.com"
        })
        |> render_submit()

      assert html =~ no_name(2, "API key=…")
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

      view |> typed_form(rotate, %{"value" => "second"}) |> render_submit()
      assert [%{ref: ref, operation: "vault.rotate"}] = open_records(ctx)
      Sanctum.TestContext.prove!(ctx, ref)
      assert_push_event(view, "system_layer:resubmit", %{form: "vault-rotate-form-" <> _}, 2_000)

      html = view |> typed_form(rotate, %{"value" => "  "}) |> render_submit()
      assert html =~ "Paste the new key"
      assert record_state(ctx, ref) == "cancelled"

      refute page_state(view) =~ "cnf_",
             "the page still holds the secret of a change it will not make"

      view |> typed_form(rotate, %{"value" => "second"}) |> render_submit()
      assert [%{ref: again, operation: "vault.rotate"}] = open_records(ctx)
      refute again == ref
    end
  end
end
