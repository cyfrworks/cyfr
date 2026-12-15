# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ApiKeysLiveTest do
  @moduledoc """
  The API Keys page in lite mode: one kind of key, its permissions ticked
  from a preset and named by what each lets a key do, optionally narrowed
  to named tools, each shown on its row.
  """
  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  defp checked(view) do
    for {scope, _what} <- Sanctum.ApiKey.permissions(),
        has_element?(view, ~s(input[type="checkbox"][phx-value-scope="#{scope}"][checked])),
        do: scope
  end

  # N11: entry_read's checkbox says all it lets a key do, and nothing
  # else: read the metadata and files of reagents and tinctures, local
  # ones included, discover published ones, and list Aqua's models.
  #
  # And no box says more than a key may do: publishing is a signed-in
  # person's alone, and "Write files" never bounded what a reagent the key
  # runs may write.
  test "each permission's box says what it lets a key do, and no more", %{conn: conn} do
    {view, _} = conn |> log_in_user(test_user()) |> mount_athanor("/api-keys")
    render_click(view, "toggle_create")

    label = fn scope ->
      view
      |> element(~s(input[phx-value-scope="#{scope}"] + span))
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.trim()
    end

    assert label.("entry_read") ==
             "Read the metadata and files of reagents and tinctures, discover published ones " <>
               "and list the models Aqua can use"

    assert label.("entry_manage") == "Add, reset and delete reagents and tinctures"

    assert label.("storage_write") ==
             "Write files itself, besides what you let a reagent it runs write"
  end

  test "the lite page offers the presets, and a key made from one keeps its tools on its row",
       %{conn: conn} do
    user = test_user()
    {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

    {:ok, _} =
      Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{"mode" => "lite"})

    {view, _html} = conn |> log_in_user(user) |> mount_athanor("/api-keys")
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}
    html = render_click(view, "toggle_create")

    for {preset, _scopes} <- Sanctum.ApiKey.presets() do
      assert has_element?(
               view,
               ~s(button[phx-click="preset"][phx-value-preset="#{preset}"]),
               preset
             )
    end

    for {_scope, what} <- Sanctum.ApiKey.permissions(), do: assert(html =~ what)
    refute html =~ "Grant all"
    refute has_element?(view, ~s(select[name="type"]))

    assert checked(view) == ["execute", "entry_read", "storage_read"]

    # The preset that builds: Sanctum's own name for it.
    [_run, {build, _scopes} | _rest] = Sanctum.ApiKey.presets()
    view |> element(~s(button[phx-value-preset="#{build}"])) |> render_click()

    assert checked(view) ==
             ["execute", "entry_read", "storage_read", "entry_manage", "storage_write"]

    view |> element(~s(button[phx-value-preset="Manage keys and webhooks"])) |> render_click()
    assert checked(view) == ["admin"]

    view |> element(~s(input[phx-value-scope="execute"])) |> render_click()
    assert checked(view) == ["execute", "admin"]

    render_submit(view, "create", %{"name" => "narrow", "tools" => "r:local.ship, t:local.fetch"})

    assert [%{ref: ref, operation: "key.create"}] =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)
             |> elem(1)

    Sanctum.TestContext.prove!(ctx, ref)

    wait_until(
      fn -> is_map(:sys.get_state(view.pid).socket.assigns.new_key) end,
      2_000,
      "the key"
    )

    assert {:ok, %{scope: ["execute", "admin"], tools: ["r:local.ship", "t:local.fetch"]}} =
             Sanctum.ApiKey.get(ctx, "narrow")

    wait_until(
      fn -> render(view) =~ "r:local.ship, t:local.fetch" end,
      2_000,
      "the key's row"
    )

    assert render(view) =~ "Run tools, Manage keys, webhooks and programs"
    refute render(view) =~ "Cannot be used"
    Cyfr.Test.Sandbox.end_views()
  end

  test "a key whose stored permissions no rule admits stays listed, saying it cannot be used",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}

    {:ok, _} =
      Sanctum.TestContext.create_key(Sanctum.TestContext.issuer!(ctx), %{name: "damaged"})

    {:ok, %{id: id}} = Sanctum.ApiKey.get(ctx, "damaged")

    Arca.Repo.update_all(
      from(k in Arca.Schemas.ApiKey, where: k.id == ^id),
      set: [scope: ~s(["execute", "*"])]
    )

    {view, _html} = mount_athanor(conn, "/api-keys")

    wait_until(fn -> render(view) =~ "damaged" end, 2_000, "the key's row")

    assert render(view) =~
             "Cannot be used: what this key may do could not be read. Revoke it and make a new key."

    assert has_element?(view, ~s(button[phx-click="ask_revoke"][phx-value-id="damaged"]))
    Cyfr.Test.Sandbox.end_views()
  end

  # A key's Created is the person's own time, as Settings and Chat show
  # one: an element the page's `LocalTimes` hook shows in the browser's
  # zone, never the stored instant printed raw.
  test "Revoke asks in the owner's words and says what the owner answers; a list that could " <>
         "not be read says so, never that there are none",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}
    {:ok, _key} = Sanctum.TestContext.create_key(ctx, %{name: "to-revoke", scope: ["execute"]})
    {view, _html} = mount_athanor(conn, "/api-keys")
    wait_until(fn -> render(view) =~ "to-revoke" end, 2_000, "the list")

    view
    |> element(~s(button[phx-click="ask_revoke"][phx-value-id="to-revoke"]))
    |> render_click()

    %{title: title, sentence: sentence} = Sanctum.Catalog.words("key.revoke")

    assert ask_card(view) == %{
             title: "#{title} to-revoke?",
             sentence: sentence,
             label: "Revoke key"
           }

    html = answer_ask(view)
    assert html =~ "The API key to-revoke is revoked."
    refute html =~ "API key revoked."
    assert {:error, :not_found} = Sanctum.ApiKey.get(ctx, "to-revoke")

    Arca.Repo.query!("ALTER TABLE api_keys RENAME TO api_keys_unavailable")

    # The page reads its list again; its process answers the render only
    # after that read.
    ExUnit.CaptureLog.capture_log(fn ->
      send(view.pid, :load)
      render(view)
    end)

    assert has_element?(view, ~s([data-test="keys-unread"]), "Your API keys could not be read: ")
    refute render(view) =~ "No API keys created"
  end

  test "a card drawn for a key revokes that key alone: a key made since under its name is left, " <>
         "and the page says the one it asked about is gone",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}
    {:ok, _old} = Sanctum.TestContext.create_key(ctx, %{name: "nightly", scope: ["execute"]})
    {view, _html} = mount_athanor(conn, "/api-keys")
    wait_until(fn -> render(view) =~ "nightly" end, 2_000, "the list")

    view
    |> element(~s(button[phx-click="ask_revoke"][phx-value-id="nightly"]))
    |> render_click()

    assert ask_card(view).title =~ "nightly"

    # Meanwhile, elsewhere: that key revoked and another made under its name.
    {:ok, first} = Sanctum.ApiKey.get(ctx, "nightly")
    :ok = Sanctum.TestContext.revoke_key(ctx, "nightly")
    {:ok, _} = Sanctum.TestContext.create_key(ctx, %{name: "nightly", scope: ["execute"]})
    {:ok, replacement} = Sanctum.ApiKey.get(ctx, "nightly")
    refute replacement.id == first.id

    html = answer_ask(view)
    assert {:ok, %{id: still}} = Sanctum.ApiKey.get(ctx, "nightly")
    assert still == replacement.id
    refute html =~ "The API key nightly is revoked."
    assert html =~ "no longer"
    # The owner's sentence is the whole notice: nothing over it says it failed.
    refute html =~ "Failed to revoke"
  end

  test "a card drawn for a key revoked meanwhile says it is no longer there", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}
    {:ok, _} = Sanctum.TestContext.create_key(ctx, %{name: "nightly", scope: ["execute"]})
    {view, _html} = mount_athanor(conn, "/api-keys")
    wait_until(fn -> render(view) =~ "nightly" end, 2_000, "the list")

    view
    |> element(~s(button[phx-click="ask_revoke"][phx-value-id="nightly"]))
    |> render_click()

    :ok = Sanctum.TestContext.revoke_key(ctx, "nightly")
    html = answer_ask(view)
    assert html =~ "The API key nightly you were shown is no longer there: nothing was revoked"
    refute html =~ "Failed to revoke"
  end

  test "a revoke names its key: one that names only the name revokes nothing, and one naming " <>
         "the key a rotation replaced leaves the replacement",
       %{conn: conn} do
    user = test_user()
    _conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}
    {:ok, _} = Sanctum.TestContext.create_key(ctx, %{name: "nightly", scope: ["execute"]})
    {:ok, old} = Sanctum.ApiKey.get(ctx, "nightly")
    {:ok, _} = Sanctum.TestContext.rotate_key(Sanctum.TestContext.issuer!(ctx), "nightly")
    {:ok, new} = Sanctum.ApiKey.get(ctx, "nightly")
    refute old.id == new.id

    revoke = %{"action" => "revoke", "name" => "nightly"}

    assert {:error, _replaced} =
             Sanctum.Gate.call_external("key", ctx, Map.put(revoke, "key_id", old.id))

    assert {:error, _unnamed} = Sanctum.Gate.call_external("key", ctx, revoke)
    assert {:ok, %{id: still}} = Sanctum.ApiKey.get(ctx, "nightly")
    assert still == new.id
  end

  test "a key's Created is shown in the person's own zone", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}

    {:ok, _} =
      Sanctum.TestContext.create_key(Sanctum.TestContext.issuer!(ctx), %{name: "dated"})

    {:ok, %{created_at: created_at}} = Sanctum.ApiKey.get(ctx, "dated")

    {view, _html} = mount_athanor(conn, "/api-keys")
    wait_until(fn -> render(view) =~ "dated" end, 2_000, "the key's row")

    assert has_element?(
             view,
             ~s(#api-keys-page[phx-hook="LocalTimes"] table time[data-local][datetime="#{created_at}"])
           )

    Cyfr.Test.Sandbox.end_views()
  end

  test "the confirmation's card is drawn for its record, names its reference and never its " <>
         "challenge",
       %{conn: conn} do
    user = test_user()
    {view, _html} = conn |> log_in_user(user) |> mount_athanor("/api-keys")
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}

    render_click(view, "toggle_create")
    render_submit(view, "create", %{"name" => "matched"})

    assert {:ok, [%{ref: ref, operation: "key.create"}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

    assert has_element?(view, ~s([data-test="confirmation"][data-ref="#{ref}"]))

    # The reference is the record's public name, which the command line
    # names too; the challenge its proof answers is never drawn.
    assert has_element?(view, ~s([data-test="confirmation-ref"]), ref)
    # arca:unscoped-ok the test reads the one record it made, by its key
    %{challenge: challenge} = Arca.Repo.get!(Arca.Schemas.PendingConfirmation, ref)
    assert byte_size(challenge) > 0
    html = render(view)
    refute html =~ Base.url_encode64(challenge, padding: false)
    refute html =~ Base.encode64(challenge)
    refute html =~ Base.encode16(challenge, case: :lower)

    Cyfr.Test.Sandbox.end_views()
  end

  test "a key made closes its form, and its card closes on Done", %{conn: conn} do
    user = test_user()
    {view, _html} = conn |> log_in_user(user) |> mount_athanor("/api-keys")
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}

    render_click(view, "toggle_create")
    render_change(view, "form_changed", %{"name" => "once", "tools" => "r:local.ship"})
    render_submit(view, "create", %{"name" => "once", "tools" => "r:local.ship"})

    assert {:ok, [%{ref: ref}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

    Sanctum.TestContext.prove!(ctx, ref)

    wait_until(
      fn -> is_map(:sys.get_state(view.pid).socket.assigns.new_key) end,
      2_000,
      "the key"
    )

    # The form is gone, so nothing in it makes a second key; the key's
    # card stays until Done.
    refute has_element?(view, "#api-key-form")
    assert has_element?(view, ~s(button[phx-click="toggle_create"]), "Create Key")
    view |> element(~s(button[phx-click="dismiss_key"])) |> render_click()
    refute has_element?(view, ~s(button[phx-click="dismiss_key"]))

    # A new form starts empty.
    render_click(view, "toggle_create")
    assert has_element?(view, ~s(#api-key-form input[name="name"][value=""]))
    assert has_element?(view, ~s(#api-key-form input[name="tools"][value=""]))
    Cyfr.Test.Sandbox.end_views()
  end
end
