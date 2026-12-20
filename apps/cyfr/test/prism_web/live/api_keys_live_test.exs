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
      |> element(~s(label[for="api-key-scope-#{scope}"]))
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
             "Write files itself, while a reagent it runs asks you first"
  end

  test "the lite page offers the presets, and a key made from one keeps its tools on its row",
       %{conn: conn} do
    user = test_user()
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

    [_run, _build, {manage, ["admin"]}] = Sanctum.ApiKey.presets()
    view |> element(~s(button[phx-value-preset="#{manage}"])) |> render_click()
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
      fn -> has_element?(view, ~s([data-test="key-row-tools"]), "ship, fetch") end,
      2_000,
      "the key's row"
    )

    # The row says what the key may do by each permission's own line.
    assert view
           |> element(~s([data-test="key-scope"]))
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("li")
           |> Enum.map(&String.trim(LazyHTML.text(&1))) ==
             ["Run tools", "Manage keys, webhooks, programs and MCP servers"]

    refute render(view) =~ "Cannot be used"
    Cyfr.Test.Sandbox.end_views()
  end

  # What the form says a key will be able to do, line by line.
  defp grants(view) do
    view
    |> element(~s(#api-key-form [data-test="key-grants"]))
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("li[data-grant]")
    |> Enum.map(fn li ->
      li |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()
    end)
  end

  defp chosen(view) do
    for {preset, _scopes} <- Sanctum.ApiKey.presets(),
        has_element?(view, ~s(button[phx-value-preset="#{preset}"][aria-pressed="true"])),
        do: preset
  end

  # The preset that grants `admin` hid programs behind its name. Its name
  # and what the form lists under it each name all four things it lets a
  # key manage, read from the one definition: a name or a label that
  # drifts fails here.
  test "the preset that manages names keys, webhooks, programs and MCP servers, in its name " <>
         "and in what the form says it grants before the key is made",
       %{conn: conn} do
    {view, _} = conn |> log_in_user(test_user()) |> mount_athanor("/api-keys")
    render_click(view, "toggle_create")

    assert [{name, ["admin"]}] =
             Enum.filter(Sanctum.ApiKey.presets(), fn {_name, scopes} -> "admin" in scopes end)

    {"admin", lines} = List.keyfind(Sanctum.ApiKey.lets(), "admin", 0)
    view |> element(~s(button[phx-value-preset="#{name}"])) |> render_click()

    drawn_name =
      view
      |> element(~s(button[phx-value-preset="#{name}"]))
      |> render()
      |> LazyHTML.from_fragment()

    assert String.trim(LazyHTML.text(drawn_name)) == name
    # What the form lists is the definition's own lines, each of them.
    assert grants(view) == lines
    granted = Enum.join(lines, "\n")

    for word <- ["keys", "webhooks", "programs", "MCP servers"] do
      assert name =~ word, "the preset's name leaves out #{word}"
      assert granted =~ word, "what the preset grants leaves out #{word}"
    end

    # What the permission's short label does not say is among them, each
    # as the operations have it: a notice goes to a webhook the key names,
    # and the wider read of stored files wants the reading permission too.
    assert granted =~ "Send a notice to a webhook it names"
    assert granted =~ "Run the cleanup of old records"

    assert granted =~
             "With “Read files, runs and logs” too: read every stored file of yours"

    refute granted =~ "Send you a notice"
  end

  test "every permission says what it lets a key do, in the one definition the page draws from" do
    names = Enum.map(Sanctum.ApiKey.permissions(), &elem(&1, 0))
    assert Enum.map(Sanctum.ApiKey.lets(), &elem(&1, 0)) == names

    for {name, lines} <- Sanctum.ApiKey.lets() do
      assert lines != [], "#{name} says nothing of what it lets a key do"
      for line <- lines, do: assert(String.trim(line) != "" and line == String.trim(line), name)
    end

    # The page holds no such words of its own.
    page = File.read!(Path.expand("../../../lib/prism_web/live/api_keys_live.ex", __DIR__))
    assert page =~ "Sanctum.ApiKey.lets()"
    refute page =~ "@also"
  end

  test "an open form has one Cancel, beside Create key, and the header then shows no button",
       %{conn: conn} do
    {view, _} = conn |> log_in_user(test_user()) |> mount_athanor("/api-keys")
    header = ~s(#api-keys-page > header button, #api-keys-page [data-page-actions] button)
    assert has_element?(view, ~s(button[phx-click="toggle_create"]), "Create key")

    render_click(view, "toggle_create")

    cancels =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(#api-keys-page button[phx-click="toggle_create"]))
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert cancels == ["Cancel"]
    assert has_element?(view, ~s(#api-key-form button[phx-click="toggle_create"]), "Cancel")
    refute has_element?(view, header, "Create key")

    view |> element(~s(#api-key-form button[phx-click="toggle_create"])) |> render_click()
    refute has_element?(view, "#api-key-form")
    assert has_element?(view, ~s(button[phx-click="toggle_create"]), "Create key")
  end

  test "the form says what the key will be able to do, following the preset, the ticks and the tools",
       %{conn: conn} do
    {view, _} = conn |> log_in_user(test_user()) |> mount_athanor("/api-keys")
    render_click(view, "toggle_create")
    lets = Map.new(Sanctum.ApiKey.lets())

    lines = fn scopes ->
      for {name, _} <- Sanctum.ApiKey.lets(), name in scopes, line <- lets[name], do: line
    end

    [{run, run_scopes}, {build, build_scopes}, _manage] = Sanctum.ApiKey.presets()

    assert chosen(view) == [run]
    assert grants(view) == lines.(run_scopes)

    assert has_element?(
             view,
             ~s([data-test="key-tools"]),
             "With any tool, unless you limit it above."
           )

    view |> element(~s(button[phx-value-preset="#{build}"])) |> render_click()
    assert chosen(view) == [build]
    assert grants(view) == lines.(build_scopes)

    # A tick of the person's own is no preset's, and the list follows it.
    view |> element(~s(input[phx-value-scope="storage_write"])) |> render_click()
    assert chosen(view) == []
    assert grants(view) == lines.(build_scopes -- ["storage_write"])

    render_change(view, "form_changed", %{"name" => "n", "tools" => "r:local.ship, t:local.fetch"})

    assert has_element?(
             view,
             ~s([data-test="key-tools"]),
             "With these tools only: ship, fetch."
           )

    # With nothing ticked there is nothing to make.
    for scope <- checked(view),
        do: view |> element(~s(input[phx-value-scope="#{scope}"])) |> render_click()

    assert grants(view) == []
    assert has_element?(view, ~s(#api-key-form button[type="submit"][disabled]), "Create key")
  end

  test "a preset's key holds exactly the preset's permissions, as the form sends them",
       %{conn: conn} do
    user = test_user()
    {view, _html} = conn |> log_in_user(user) |> mount_athanor("/api-keys")
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}
    render_click(view, "toggle_create")
    [_run, _build, {manage, scopes}] = Sanctum.ApiKey.presets()
    view |> element(~s(button[phx-value-preset="#{manage}"])) |> render_click()
    view |> form("#api-key-form", %{"name" => "manager", "tools" => ""}) |> render_submit()

    assert {:ok, [%{ref: ref, operation: "key.create"}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

    Sanctum.TestContext.prove!(ctx, ref)

    wait_until(
      fn -> is_map(:sys.get_state(view.pid).socket.assigns.new_key) end,
      2_000,
      "the key"
    )

    assert {:ok, %{scope: ^scopes, tools: []}} = Sanctum.ApiKey.get(ctx, "manager")

    # The key's card is the page's answer: no notice says it over again.
    assert has_element?(view, ~s(#api-key-made.made [data-test="shown-secret"]))
    assert has_element?(view, ~s(#api-key-made button[data-copy][aria-label="Copy the key"]))
    refute has_element?(view, "#flash-info")
    Cyfr.Test.Sandbox.end_views()
  end

  test "a key's row offers Replace key and Revoke, and names no identifier", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}
    {:ok, _} = Sanctum.TestContext.create_key(ctx, %{name: "nightly", scope: ["execute"]})
    {:ok, %{id: id}} = Sanctum.ApiKey.get(ctx, "nightly")
    {view, _html} = mount_athanor(conn, "/api-keys")
    wait_until(fn -> render(view) =~ "nightly" end, 2_000, "the list")

    assert has_element?(
             view,
             ~s(button[phx-click="rotate"][phx-value-id="nightly"]),
             "Replace key"
           )

    assert has_element?(
             view,
             ~s(button[phx-click="ask_revoke"][phx-value-id="nightly"]),
             "Revoke"
           )

    refute render(view) =~ id
    assert has_element?(view, "[data-explain]", "Keys other programs use to reach this CYFR.")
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
    refute render(view) =~ "No API keys yet"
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

  test "a revoke refused for a key still listed is said in the key's row, with no notice",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}
    {:ok, _} = Sanctum.TestContext.create_key(ctx, %{name: "nightly", scope: ["execute"]})
    {view, _html} = mount_athanor(conn, "/api-keys")
    wait_until(fn -> render(view) =~ "nightly" end, 2_000, "the list")

    view
    |> element(~s(button[phx-click="ask_revoke"][phx-value-id="nightly"]))
    |> render_click()

    # The key was replaced meanwhile: the one the card was drawn for is
    # gone, and its name's row still stands.
    {:ok, _} = Sanctum.TestContext.rotate_key(Sanctum.TestContext.issuer!(ctx), "nightly")
    answer_ask(view)

    assert has_element?(view, ~s(#api-key-refusal-nightly[role="alert"]))
    refute has_element?(view, "#flash-error")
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

    # The record's public name is no word of the person's, and the
    # challenge its proof answers is never drawn.
    refute has_element?(view, ~s([data-test="confirmation-ref"]))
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
    assert has_element?(view, ~s(button[phx-click="toggle_create"]), "Create key")
    view |> element(~s(button[phx-click="dismiss_key"])) |> render_click()
    refute has_element?(view, ~s(button[phx-click="dismiss_key"]))

    # A new form starts empty.
    render_click(view, "toggle_create")
    assert has_element?(view, ~s(#api-key-form input[name="name"][value=""]))
    assert has_element?(view, ~s(#api-key-form input[name="tools"][value=""]))
    Cyfr.Test.Sandbox.end_views()
  end

  # A tool reads by its name, and by its version too where one is typed
  # (a stored key names none); the reference stands under the row's Details.
  test "a tool reads by its name in what the key can do and in its row, the reference under Details",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}

    {:ok, _} =
      Sanctum.TestContext.create_key(ctx, %{
        name: "narrow",
        scope: ["execute"],
        tools: ["r:local.ship", "r:acme.fetch"]
      })

    {view, _html} = mount_athanor(conn, "/api-keys")
    wait_until(fn -> render(view) =~ "narrow" end, 2_000, "the list")

    assert view |> element(~s([data-test="key-row-tools"])) |> render() =~
             ~r/>\s*ship, acme\.fetch\s*</

    refs =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(details#api-key-details-narrow [data-test="key-row-reference"]))
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert refs == ["r:local.ship", "r:acme.fetch"]

    render_click(view, "toggle_create")

    render_change(view, "form_changed", %{
      "name" => "n",
      "tools" => "r:local.ship:1.2.0 not-a-ref"
    })

    assert has_element?(
             view,
             ~s([data-test="key-tools"]),
             "With these tools only: ship 1.2.0, not-a-ref."
           )
  end

  describe "the three rules of a page" do
    test "a name the owner refuses is refused under Name, tied to it, and goes when the name changes",
         %{conn: conn} do
      {view, _} = conn |> log_in_user(test_user()) |> mount_athanor("/api-keys")
      render_click(view, "toggle_create")
      refute has_element?(view, "#api-key-form[aria-describedby]")

      render_submit(view, "create", %{"name" => "", "tools" => ""})
      under = ~s(#api-key-name-refusal[role="alert"])
      wait_until(fn -> has_element?(view, under) end, 2_000, "the refusal under Name")

      assert has_element?(view, ~s(#api-key-name[aria-describedby="api-key-name-refusal"]))
      refute has_element?(view, "#api-key-refusal")
      refute has_element?(view, "#api-key-form[aria-describedby]")
      refute has_element?(view, "#flash-error")

      render_change(view, "form_changed", %{"name" => "better", "tools" => ""})
      refute has_element?(view, under)
    end

    test "a refusal about no one field is the form's own, tied to the form" do
      page = File.read!(Path.expand("../../../lib/prism_web/live/api_keys_live.ex", __DIR__))

      assert page =~ ~s(aria-describedby={@refusal && "api-key-refusal"})

      assert page =~
               ~s(<.field_refusal :if={@refusal} id="api-key-refusal">{@refusal}</.field_refusal>)
    end

    test "a refusal about the tools stands under Only these tools, and goes when that field changes",
         %{conn: conn} do
      {view, _} = conn |> log_in_user(test_user()) |> mount_athanor("/api-keys")
      render_click(view, "toggle_create")

      # No tool's name: the owner refuses it by its reason.
      render_change(view, "form_changed", %{"name" => "ci", "tools" => "bad"})
      render_submit(view, "create", %{"name" => "ci", "tools" => "bad"})

      under = ~s(#api-key-tools-refusal[role="alert"])
      wait_until(fn -> has_element?(view, under) end, 2_000, "the refusal under the field")

      assert view |> element(under) |> render() =~ "Name each tool as its type"
      assert has_element?(view, ~s(#api-key-tools[aria-describedby="api-key-tools-refusal"]))
      refute has_element?(view, "#api-key-refusal")
      refute has_element?(view, "#api-key-form[aria-describedby]")
      refute has_element?(view, "#flash-error")

      # Another field changed leaves it; its own field changed takes it.
      render_change(view, "form_changed", %{"name" => "ci-2", "tools" => "bad"})
      assert has_element?(view, under)

      render_change(view, "form_changed", %{"name" => "ci-2", "tools" => "r:local.ship"})
      refute has_element?(view, under)
    end

    test "more tools than a confirmation shows whole are refused under the tools, and none is asked",
         %{conn: conn} do
      {view, _} = conn |> log_in_user(test_user()) |> mount_athanor("/api-keys")
      render_click(view, "toggle_create")
      tools = Enum.map_join(1..65, ", ", &"r:local.tool-#{&1}")
      render_change(view, "form_changed", %{"name" => "wide", "tools" => tools})
      render_submit(view, "create", %{"name" => "wide", "tools" => tools})

      under = ~s(#api-key-tools-refusal[role="alert"])
      wait_until(fn -> has_element?(view, under) end, 2_000, "the refusal under the field")

      said = view |> element(under) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
      assert said =~ "too long to show in full where it is confirmed, so it is not asked"
      assert said =~ "“Reagents it may run”"
      refute has_element?(view, "#api-key-refusal")
    end

    test "every label is tied to its control, and the submit row stays in sight" do
      page = File.read!(Path.expand("../../../lib/prism_web/live/api_keys_live.ex", __DIR__))

      # No label is written by hand: a field's is `form_field`'s, and a
      # tick box's the shared row's, which carries the id the box has.
      refute page =~ "<label"

      assert page =~
               ~r/<\.tick_field\s+:for=\{\{scope, what\} <- @permissions\}\s+label=\{what\}\s+for=\{"api-key-scope-" <> scope\}/

      assert page =~ ~s(id={"api-key-scope-" <> scope})

      # The form's buttons stick to the foot of the page's own scroll,
      # whatever stands above them. That they are in sight is the
      # browser's to show.
      assert [row] = Regex.run(~r/data-test="api-key-submit-row"\s+class="[^"]*"/, page)
      assert row =~ ~r/class="page-bar /

      css = File.read!(Path.expand("../../../assets/css/app.css", __DIR__))
      assert css =~ ~r/\.page-bar \{[^}]*position: sticky;[^}]*bottom: -2rem;/
      # The scroll it sticks in keeps that much under its content.
      layout = "../../../lib/prism_web/components/layouts/app.html.heex"
      assert File.read!(Path.expand(layout, __DIR__)) =~ ~r/<main\s[^>]*class="[^"]*\bpb-8\b/
    end
  end
end
