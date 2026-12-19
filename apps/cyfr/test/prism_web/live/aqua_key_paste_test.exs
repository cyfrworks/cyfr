# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaKeyPasteTest do
  @moduledoc """
  A key pasted in one field on Aqua's page. Only for a key CYFR ships the
  definition of: the entry's name, the field its value is stored under and
  the hosts it may be sent to are that definition's, read from the seed
  while the athanor's copy is byte for byte what ships, and asked again at
  the press. A definition that differs by one byte, or one a person
  published, leaves the destination to the person in the Vault's form.
  The entry is stored through the arguments the Vault's form builds
  (`PrismWeb.VaultKey.create_args/1`) and confirmed as it is there; the
  value is never logged, held by the page after the press, or drawn; and
  storing it grants Aqua nothing.
  """
  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.AquaPage
  import ExUnit.CaptureLog

  # A value no rendered page, log line or assign holds by accident.
  @value "sk-paste-never-drawn-0123456789abcdef"

  setup %{conn: conn} do
    tree!()
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    # The athanor as CYFR ships it, both keys' brains among it.
    Cyfr.Test.SeedBundle.lay!(~w(files http openai openrouter))
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)

    {:ok, conn: conn, ctx: ctx}
  end

  # What CYFR's own seed declares for a key, read from the repository.
  defp shipped(name) do
    %{manifest: manifest, version: version} = Cyfr.Test.SeedBundle.local_unit!("r", name)
    [need] = Map.values(manifest["needs"])
    [_kind, hint] = String.split(need["type"], ":", parts: 2)
    %{version: version, field: hd(need["fields"]), hosts: need["hosts"], hint: hint}
  end

  # One byte added to the athanor's copy of a shipped brain's manifest.
  defp change_a_byte!(ctx, name) do
    actor = Sanctum.Context.actor(ctx)
    path = Compendium.EntryPath.manifest_path("r", "local", name, shipped(name).version)
    {:ok, bytes} = Arca.get(actor, path)
    :ok = Arca.put(actor, path, bytes <> " ")
  end

  defp material!(ctx, id) do
    {:ok, row} = Arca.VaultStorage.get(Sanctum.Context.actor(ctx), id)
    aad = Sanctum.CipherAAD.vault_entry(ctx.athanor_id, id, row.provider_hint)

    {:ok, plaintext} =
      Sanctum.Cipher.decrypt(Arca.Test.SuiteBoot.instance(), row.sealed_payload, aad)

    {:ok, %{"fields" => fields}} = Sanctum.Vault.Payload.decode(plaintext)
    fields
  end

  # Everything the page's process holds, as text.
  defp held(view),
    do: inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)

  defp open_field!(view, provider) do
    view
    |> element(~s(#aqua-key-#{provider} [data-test="paste-key"]), "Add key")
    |> render_click()

    assert has_element?(view, "#aqua-key-form-" <> provider)
  end

  test "CYFR's shipped definition names a shipped key, and nothing else does", %{ctx: ctx} do
    for name <- ~w(openai openrouter) do
      %{field: field, hosts: hosts, hint: hint} = shipped(name)

      assert Aqua.shipped_key(ctx, name) ==
               {:ok, %{name: name, field: field, hosts: Enum.sort(hosts), provider_hint: hint}}
    end

    assert shipped("openai").hosts == ["api.openai.com"]
    assert Aqua.shipped_key(ctx, "files") == :not_shipped
    assert Aqua.shipped_key(ctx, "nothing-of-this-name") == :not_shipped

    # One byte more in the athanor's copy, and its word is no longer CYFR's.
    change_a_byte!(ctx, "openai")
    assert Aqua.shipped_key(ctx, "openai") == :not_shipped
    assert {:ok, _still} = Aqua.shipped_key(ctx, "openrouter")
  end

  test "a shipped key's paste stores exactly the shipped field and hosts, shows no value, " <>
         "logs none, holds none, and grants Aqua nothing",
       %{conn: conn, ctx: ctx} do
    %{field: field, hosts: hosts, hint: hint} = shipped("openai")
    {view, _html} = mount_athanor(conn, "/aqua")
    row = "#aqua-key-openai"
    settled(fn -> has_element?(view, row <> ~s( [data-test="paste-key"])) end, "Add key")

    # The row's Add key opens the one field, here, and no way to the
    # Vault's form stands in its place.
    refute has_element?(view, row <> ~s( [data-test="add-key"]))
    open_field!(view, "openai")
    assert words(view, row <> ~s( [data-test="key-goes"])) == ["Goes only to api.openai.com."]

    # The field's label and its refusal are tied to it, and the browser
    # keeps what is typed in it.
    input = "#aqua-key-input-openai"
    assert has_element?(view, ~s(#aqua-key-form-openai label[for="aqua-key-input-openai"]))

    assert has_element?(
             view,
             ~s([phx-update="ignore"] > #{input}[type="password"][name="typed_secret[key]"])
           )

    assert has_element?(view, input <> ~s([autocomplete="off"]))
    assert has_element?(view, input <> ~s([aria-describedby~="aqua-key-input-openai-refusal"]))
    assert has_element?(view, input <> ~s([aria-describedby~="aqua-key-input-openai-goes"]))
    refute view |> element(input) |> render() =~ "value="

    # An empty press is refused under the field, and the refusal stands
    # until the field changes: the page is told of a change by its hook,
    # which names the key and sends nothing typed, and nothing else of the
    # field (a focus the browser gives back after Enter among it) speaks.
    view |> typed_form("#aqua-key-form-openai", %{"key" => "  "}) |> render_submit()
    assert words(view, input <> "-refusal") == ["Paste the key first."]

    assert {:ok, []} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

    assert has_element?(
             view,
             ~s(#aqua-page[phx-hook="AquaPage"] #{input}[data-key-provider="openai"])
           )

    for binding <- ~w(phx-focus phx-blur phx-keydown phx-keyup phx-change phx-click) do
      refute has_element?(view, "#aqua-key-form-openai[#{binding}]")
      refute has_element?(view, "#aqua-key-form-openai [#{binding}]")
    end

    assert words(view, input <> "-refusal") == ["Paste the key first."]
    render_hook(view, "key_touched", %{"provider" => "openai"})
    refute has_element?(view, input <> "-refusal")

    # The press, as pasted with the spaces a paste brings: the entry waits
    # on the person's confirmation, and the page holds no value meanwhile.
    typed = %{"key" => "  " <> @value <> "\n"}

    log =
      Prima.Test.Env.with_logger([level: :debug], fn ->
        capture_log([level: :debug], fn ->
          html = view |> typed_form("#aqua-key-form-openai", typed) |> render_submit()
          refute html =~ @value

          assert {:ok, [%{ref: ref, operation: "vault.create", preview: preview}]} =
                   Arca.PendingConfirmations.list_open(
                     Sanctum.Context.actor(ctx),
                     ctx.user_id
                   )

          # What the person signs is the whole binding: the shipped
          # provider, hosts and field, read by no reagent.
          %{"details" => details, "labels" => labels} = Jason.decode!(preview)

          assert details == %{
                   "provider" => hint,
                   "hosts" => hosts,
                   "field_names" => [field],
                   "disclosed" => "no"
                 }

          assert Enum.map(labels, &List.last/1) == [
                   "Provider",
                   "May be sent to",
                   "Stored as",
                   "Reagents may read it"
                 ]

          refute held(view) =~ @value
          assert {:ok, []} = Sanctum.Vault.list(ctx)

          Sanctum.TestContext.prove!(ctx, ref)
          assert_push_event(view, "system_layer:resubmit", %{form: "aqua-key-form-openai"}, 2_000)
          html = view |> typed_form("#aqua-key-form-openai", typed) |> render_submit()
          refute html =~ @value
        end)
      end)

    # The handler's own line was written, so the log was read at a level
    # that would show a value, and it shows none.
    assert log =~ "paste_key"
    refute log =~ @value
    refute log =~ "paste-never-drawn"

    # Stored: the shipped name, the shipped field, the shipped hosts, sent
    # by CYFR itself over https and read by no reagent.
    assert {:ok, [entry]} = Sanctum.Vault.list(ctx)
    assert entry.name == "openai"
    assert entry.kind == "api_key"
    assert entry.provider_hint == hint
    assert entry.field_names == [field]
    assert entry.attach_only == true
    assert %{"hosts" => ^hosts, "scheme" => "https"} = entry.destination
    assert material!(ctx, entry.id) == %{field => @value}

    # The field is gone, the row says the key is saved and not yet listed,
    # and neither the page nor its process holds the value.
    settled(fn -> not has_element?(view, "#aqua-key-form-openai") end, "the field closed")
    assert has_element?(view, row <> ~s([data-state="ready"]))
    assert has_element?(view, row <> ~s( [data-test="list-models"]))
    refute render(view) =~ @value
    refute held(view) =~ @value

    # Nothing was granted to Aqua: no answer of the person's stands, so the
    # key's first use asks on the ordinary card.
    assert {:ok, %{answers: []}} = PrismWeb.Ops.call_tool(ctx, "question.answers", %{})
    Cyfr.Test.Sandbox.end_views()
  end

  test "a definition that differs by one byte gets the Vault's form, on the page and at the press",
       %{conn: conn, ctx: ctx} do
    change_a_byte!(ctx, "openrouter")
    {view, _html} = mount_athanor(conn, "/aqua")
    settled(fn -> has_element?(view, ~s(#aqua-key-openai [data-test="paste-key"])) end, "Add key")

    # Changed before the page read it: its row leads to the Vault's form,
    # where the person names where the key goes, and offers no field here.
    changed = "#aqua-key-openrouter"
    refute has_element?(view, changed <> ~s( [data-test="paste-key"]))

    assert has_element?(
             view,
             changed <> ~s| a[data-test="add-key"][href*="/vault?need="]|,
             "Add key"
           )

    # A press for it, which the page does not draw, opens no field.
    render_click(view, "open_key", %{"provider" => "openrouter"})
    refute has_element?(view, "#aqua-key-form-openrouter")

    # Changed after the page drew the field: the press is asked of CYFR's
    # definition again, stores nothing, asks no confirmation, and leads to
    # the Vault's form.
    open_field!(view, "openai")
    change_a_byte!(ctx, "openai")

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> typed_form("#aqua-key-form-openai", %{"key" => @value}) |> render_submit()

    assert to =~ "/vault?need="
    assert {:ok, []} = Sanctum.Vault.list(ctx)

    assert {:ok, []} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)
  end

  defp words(view, selector),
    do: Enum.map(texts(view, selector), &String.replace(&1, ~r/\s+/, " "))
end
