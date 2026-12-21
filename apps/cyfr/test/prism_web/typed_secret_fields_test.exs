# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.TypedSecretFieldsTest do
  @moduledoc """
  Every control of the console that takes a secret is
  `PrismWeb.CoreComponents.secret_field/1`, whose marked name the socket
  takes out of the event (`CyfrWeb.TypedSecrets`); and each page that has
  one says so under it when what was typed did not arrive.

  The walk reads every template for a control that hides what is typed, or
  is named as the redaction vocabulary names a secret
  (`Prima.Sanitizer.sensitive_key?/1`), or has a name the template
  computes. Each such control is the component or stands in `@others` with
  why it takes no secret. A secret asked for in a box named as nothing the
  vocabulary knows is not found by it, so the boxes known to take one under
  such a name are named in `@plainly_named`, and are the component too.
  """

  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.AquaPage, only: [tree!: 0]
  import Prima.Test.Wait

  alias CyfrWeb.TypedSecrets
  alias PrismWeb.{SetUpComponent, SystemLayer}

  # Each control by its file and its name as the template writes it.
  @others %{
    {"live/webhooks_live.ex", "signature_header"} => "the name of a header, never its value",
    {"live/vault_live.ex", "token_url"} => "a provider's address",
    {"live/vault_live.ex", "{name}"} => "a share's caps, which are numbers",
    {"live/programs_live.ex", "{field}"} => "a browser's definition, sent back as it was drawn",
    {"live/settings_live/platform_live.ex", ~S|{"value[#{@setting.key}]"}|} =>
      "a setting whose value the page shows as it stands",
    {"live/settings_live/canvases_component.ex", "key"} => "the name of a thread",
    {"live/components/report_component.ex", ~S|{"acknowledgements[#{key}]"}|} =>
      "a tick beside a finding",
    {"live/aqua_live/agents_component.ex", "{@name}"} =>
      "an option its program declares, one of a list, a number or plain text",
    {"live/aqua_live/agents_component.ex", ~S|{"options[" <> option["name"] <> "]"}|} =>
      "the same option, passed to the control that draws it",
    {"controllers/device_unlock_controller.ex", "_csrf_token"} =>
      "a request's own form, posted to a controller and no page's event",
    {"controllers/device_unlock_controller.ex", "ticket"} =>
      "a request's own form, posted to a controller and no page's event"
  }

  # A connection's headers and a program's environment.
  @plainly_named ~w(headers env)

  @prism Path.expand("../../lib/prism_web", __DIR__)

  defp templates do
    for path <- Prima.Test.SourceTree.files!(Path.join(@prism, "**/*.{ex,heex}")),
        template <- sigils(path, File.read!(path)),
        do: {Path.relative_to(path, @prism), template}
  end

  defp sigils(path, source) do
    if Path.extname(path) == ".heex",
      do: [source],
      else:
        Regex.scan(~r/~H"""\n(.*?)\n\s*"""|~H"([^"\n]*)"|<!doctype html>.*?"""/s, source)
        |> Enum.map(&List.last/1)
  end

  # The controls of a template, each with its name and type as written. An
  # opening tag ends at the first `>` outside a quoted or braced value.
  defp controls(template) do
    ~r/<(input|textarea|select|\.[a-z_]*(?:input|textarea|select|field)[a-z_]*)(?=[\s>\/])/
    |> Regex.scan(template, return: :index)
    |> Enum.map(fn [{start, length} | _] ->
      tag = binary_part(template, start, length) |> String.trim_leading("<")
      attributes = template |> from(start + length) |> opening("", 0, false)
      {tag, written(attributes, "name"), written(attributes, "type")}
    end)
  end

  defp from(text, at), do: binary_part(text, at, byte_size(text) - at)

  defp opening("", read, _depth, _quoted), do: read
  defp opening(">" <> _rest, read, 0, false), do: read

  defp opening("\"" <> rest, read, depth, quoted),
    do: opening(rest, read <> "\"", depth, not quoted)

  defp opening("{" <> rest, read, depth, false), do: opening(rest, read <> "{", depth + 1, false)
  defp opening("}" <> rest, read, depth, false), do: opening(rest, read <> "}", depth - 1, false)

  defp opening(<<char::utf8, rest::binary>>, read, depth, quoted),
    do: opening(rest, <<read::binary, char::utf8>>, depth, quoted)

  defp written(attributes, name) do
    case Regex.run(~r/(?:^|\s)#{name}=(?:"([^"]*)"|(\{(?:[^{}]|\{[^{}]*\})*\}))/, attributes) do
      nil -> nil
      found -> List.last(found)
    end
  end

  # The controls that may take a secret without the component.
  defp unmarked(templates) do
    for {file, template} <- templates,
        {tag, name, type} <- controls(template),
        tag != ".secret_field",
        type == "password" or suspect?(name),
        uniq: true,
        do: {file, name}
  end

  defp suspect?(nil), do: false
  defp suspect?("{" <> _computed), do: true

  defp suspect?(name) do
    name in @plainly_named or Prima.Sanitizer.sensitive_key?(name) or TypedSecrets.marked?(name)
  end

  describe "the walk" do
    test "finds a control that hides its value, is named as a secret or has a computed name" do
      for template <- [
            ~s(<input type="password" name="plain" />),
            ~s(<.input id="a" name="word"\n  class={if @a > 1, do: "x"} type="password" />),
            ~s(<textarea name="client_secret"></textarea>),
            ~s(<.textarea name="fields" />),
            ~s(<textarea name="env"></textarea>),
            ~s(<input name={@name} />),
            ~s(<input name="typed_secret[value]" />)
          ] do
        assert [_found] = unmarked([{"a.ex", template}]), template
      end

      for template <- [
            ~s(<.secret_field id="a" field="value" />),
            ~s(<input name="name" /><p class="secret">password</p>),
            ~s(<.form_field label="Key" for="a"><input name="name" /></.form_field>)
          ] do
        assert unmarked([{"a.ex", template}]) == [], template
      end
    end

    test "reads every template" do
      source =
        for path <- Prima.Test.SourceTree.files!(Path.join(@prism, "**/*.{ex,heex}")),
            into: "",
            do: File.read!(path)

      # The controls of the source whole, its one component's own among them.
      whole =
        Regex.scan(~r/<(?:input|textarea|select|\.input|\.textarea|\.secret_field)[\s>]/, source)

      read = Enum.flat_map(templates(), fn {_file, template} -> controls(template) end)
      assert length(read) >= length(whole)
      assert length(whole) > 200
    end

    test "every control that may take a secret is the component, or is listed with why not" do
      # The component names its own control, from its field.
      component = {"components/core_components.ex", "{@name}"}
      found = unmarked(templates()) |> Enum.uniq() |> List.delete(component)
      listed = Map.keys(@others)

      assert found -- listed == [],
             "draw each of these with <.secret_field>, or list it in @others with why it takes " <>
               "no secret: " <> inspect(found -- listed)

      assert listed -- found == [],
             "no such control stands any more, so drop it from @others: " <>
               inspect(listed -- found)
    end
  end

  # ————— what did not arrive —————

  # A reference, and a literal the page shows as [set].
  @stored_headers %{"Authorization" => "vault:hub-key", "X-Hub" => "stored-literal-0123"}

  @said "What you typed did not arrive. Send it again."

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)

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

    %{conn: conn, ctx: ctx}
  end

  # The parameters of a submit whose value is not held: a token of no one's.
  defp lost(field), do: %{"typed_secret" => %{field => "never-held"}}

  defp under(view, id), do: view |> element("#" <> id) |> render() |> then(&(&1 =~ @said))

  defp open_asks(ctx) do
    {:ok, open} = Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)
    open
  end

  # The record the last submit asked for, confirmed by the person.
  defp proven!(view, ctx, form) do
    assert [%{ref: ref}] = open_asks(ctx)
    Sanctum.TestContext.prove!(ctx, ref)
    assert_push_event(view, "system_layer:resubmit", %{form: ^form}, 2_000)
    ref
  end

  defp state(ctx, ref) do
    {:ok, row} = Arca.PendingConfirmations.get(Sanctum.Context.actor(ctx), ref)
    row.state
  end

  defp page_state(view),
    do: inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)

  defp entry!(ctx, fields) do
    {:ok, %{id: id}} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "held-#{System.unique_integer([:positive])}",
        kind: if(map_size(fields) == 1, do: "api_key", else: "bundle"),
        fields: fields,
        destination: %{"hosts" => ["api.example.com"], "scheme" => "https"},
        disclose: false
      })

    id
  end

  describe "a box a page draws with stored text" do
    test "keeps what is typed in the browser: no change brings it to the page, and the save " <>
           "stores it beside the reference and the [set] left there",
         %{conn: conn, ctx: ctx} do
      connection!(ctx, "hub")
      {view, _html} = mount_athanor(conn, "/mcp-servers")
      edit_connection!(view, "hub")
      box = "#edit-connection-headers"

      assert view |> element(box) |> render() =~ "Authorization: vault:hub-key\nX-Hub: [set]"

      assert has_element?(
               view,
               ~s(form[id^=edit-connection-] [phx-update="ignore"] > #{box})
             )

      typed = "Authorization: vault:hub-key\nX-Hub: [set]\nX-New: sk-header-canary"
      beside = %{"url" => "https://127.0.0.1:9/mcp/v2"}

      form = fn ->
        typed_form(view, "form[id^=edit-connection-]", Map.put(beside, "headers", typed))
      end

      # What stands beside the box is kept by the page as it is typed.
      render_change(form.())
      refute page_state(view) =~ "sk-header-canary"
      assert page_state(view) =~ "/mcp/v2"

      render_submit(form.())
      refute render_async(view, 5_000) =~ "sk-header-canary"
      assert open_asks(ctx) == []
      {:ok, saved} = Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "hub")

      assert saved.headers == Map.put(@stored_headers, "X-New", "sk-header-canary")
      assert saved.url == "https://127.0.0.1:9/mcp/v2"
      refute page_state(view) =~ "sk-header-canary"
      refute page_state(view) =~ @stored_headers["X-Hub"]
    end

    test "a line that does not read is named by its number, and what it holds is nowhere",
         %{conn: conn, ctx: ctx} do
      connection!(ctx, "hub")
      {view, _html} = mount_athanor(conn, "/mcp-servers")
      edit_connection!(view, "hub")
      typed = %{"headers" => "X-Hub: [set]\n\nsk-no-name-canary"}
      view |> typed_form("form[id^=edit-connection-]", typed) |> render_submit()
      html = render_async(view, 5_000)

      assert view |> element("#edit-connection-headers-refusal") |> render() =~
               "Each header line is Name: value, and line 3 is not."

      refute html =~ "sk-no-name-canary"
      refute page_state(view) =~ "sk-no-name-canary"
    end

    test "a secret typed as a program's setting is refused by its owner, and is nowhere on the page",
         %{conn: conn} do
      backends!()
      {view, _html} = mount_athanor(conn, "/programs")
      render_click(view, "toggle_add", %{"form" => "program"})

      typed = %{
        "name" => "gh",
        "command" => "npx -y @example/gh",
        "env" => "GITHUB_TOKEN=sk-env-canary"
      }

      view |> typed_form("form[phx-submit=add_program]", typed) |> render_submit()
      html = render_async(view, 5_000)
      assert html =~ "may hold a literal"
      refute html =~ "sk-env-canary"
      refute page_state(view) =~ "sk-env-canary"
    end

    test "keeps its text when the confirmation is cancelled or a line then does not read, and " <>
           "the page holds no change to repeat",
         %{conn: conn, ctx: ctx} do
      backends!()
      {view, _html} = mount_athanor(conn, "/programs")
      render_click(view, "toggle_add", %{"form" => "program"})

      typed = %{
        "name" => "gh",
        "command" => "npx -y @example/gh",
        "env" => "LOG_LEVEL=env-canary"
      }

      submit = fn typed ->
        view |> typed_form("form#add-program", typed) |> render_submit()
        render_async(view, 5_000)
      end

      submit.(typed)
      assert [%{ref: ref}] = open_asks(ctx)
      refute page_state(view) =~ "env-canary"

      {:ok, _} = PrismWeb.Ops.call_tool(ctx, "confirmation.cancel", %{"ref" => ref})
      render(view)
      assert [] = open_asks(ctx)

      # Asked again, and sent with a line that does not read: the request
      # goes, and the box holds the line to mend.
      submit.(typed)
      assert [%{ref: again}] = open_asks(ctx)
      submit.(%{typed | "env" => "LOG_LEVEL=env-canary\nno name"})
      assert view |> element("#program-env-refusal") |> render() =~ "line 2 is not"
      assert state(ctx, again) == "cancelled"
      refute page_state(view) =~ "env-canary"

      # The browser is told to empty no form, at either end.
      refute_push_event(view, "system_layer:clear", _any_form, 200)
      refute_push_event(view, "system_layer:mark", _any_form, 0)
      assert {:ok, []} = Arca.ProgramStorage.list(Sanctum.Context.actor(ctx))
    end

    test "names a key pasted alone by its line, though one that ends in = reads as a name, and " <>
           "holds it nowhere",
         %{conn: conn, ctx: ctx} do
      backends!()
      {view, _html} = mount_athanor(conn, "/programs")
      render_click(view, "toggle_add", %{"form" => "program"})

      # One with the characters a name cannot have, and one that could be
      # a name.
      for key <- ["c2VjcmV0/K2V5+Y2FuYXJ5MTI", "c2VjcmV0a2V5Y2FuYXJ5MTIz"] do
        typed = %{
          "name" => "gh",
          "command" => "npx -y @example/gh",
          "env" => "NODE_ENV=production\n" <> key <> "="
        }

        view |> typed_form("form#add-program", typed) |> render_submit()
        html = render_async(view, 5_000)
        assert view |> element("#program-env-refusal") |> render() =~ "Line 2 "
        refute html =~ key
        refute page_state(view) =~ key
        {:ok, %{rows: rows}} = Arca.Repo.query("SELECT * FROM call_logs")
        assert rows != []
        refute inspect(rows, limit: :infinity, printable_limit: :infinity) =~ key
      end

      assert open_asks(ctx) == []
    end
  end

  describe "a form closed while what it asked for waits" do
    # A program at rest, its Edit open, its command changed and saved, and
    # the confirmation that asks for, by its ref; and the service.
    defp waiting_edit!(conn, ctx) do
      fake = backends!()
      for name <- ~w(first second), do: program!(ctx, name, "mcp")
      {view, _html} = mount_athanor(conn, "/programs")
      edit_program!(view, "first")
      typed = %{"command" => "npx -y @example/changed", "env" => "LOG_LEVEL=debug"}
      view |> typed_form("form[id^=edit-program-]", typed) |> render_submit()
      render_async(view, 5_000)
      assert [%{ref: ref, operation: "programs.update"}] = open_asks(ctx)
      {view, ref, fake}
    end

    defp edit_program!(view, name) do
      view |> element(~s(tr[data-name="#{name}"] [data-test="settings"])) |> render_click()
      render_async(view, 5_000)
      view |> element(~s(button[data-test="edit"])) |> render_click()
    end

    # The request is gone, and an approval that raced its end sends nothing.
    defp withdrawn!(view, ctx, ref) do
      assert state(ctx, ref) == "cancelled"
      assert open_asks(ctx) == []
      render(view)
      refute resubmitted?(view)

      assert render(view) =~
               "The form that asked for this was closed, so the request was withdrawn."

      refute page_state(view) =~ "cnf_"
    end

    defp command(ctx, name) do
      {:ok, row} = Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), name)
      row.command
    end

    # The second row's folder emptied, its answer held by the service: the
    # process that holds it, which a `:go` lets answer.
    defp held_call!(view, ctx, fake) do
      {:ok, row} = Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), "second")
      Cyfr.Test.ScriptedBackends.hold(fake, "home", 30_000)
      render_click(view, "reset_home", %{"name" => "second", "id" => row.id})
      assert_receive {:held, "home", service}, 5_000
      assert has_element?(view, ~s([data-test="programs-working"]), "Emptying the folder…")
      service
    end

    # The approval lands, and the browser sends the form it names, once.
    defp approved!(view, ctx, ref) do
      Sanctum.TestContext.prove!(ctx, ref)
      wait_until(fn -> resubmitted?(view) end)
    end

    # Two programs, the second's hosts saved and waiting to be confirmed, by
    # the ref of what that asks for; and the service.
    defp waiting_hosts!(conn, ctx) do
      fake = backends!()
      for name <- ~w(first second), do: program!(ctx, name, "mcp")
      {view, _html} = mount_athanor(conn, "/programs")
      view |> element(~s(tr[data-name="second"] [data-test="settings"])) |> render_click()
      render_async(view, 5_000)
      render_submit(view, "set_hosts", %{"name" => "second", "hosts" => "api.example.com"})
      render_async(view, 5_000)
      assert [%{ref: hosts}] = open_asks(ctx)
      {view, hosts, fake}
    end

    # The first program's Edit saved beside it, by its own ref.
    defp save_first!(view, ctx, hosts) do
      edit_program!(view, "first")
      typed = %{"command" => "npx -y @example/changed", "env" => "LOG_LEVEL=debug"}
      view |> typed_form("form[id^=edit-program-]", typed) |> render_submit()
      render_async(view, 5_000)
      assert [%{ref: ref}] = Enum.reject(open_asks(ctx), &(&1.ref == hosts))
      ref
    end

    test "an approval while another row's call runs makes the change, and the call is answered too",
         %{conn: conn, ctx: ctx} do
      {view, ref, fake} = waiting_edit!(conn, ctx)
      service = held_call!(view, ctx, fake)
      approved!(view, ctx, ref)

      wait_until(fn -> command(ctx, "first") == "npx -y @example/changed" end)
      assert state(ctx, ref) == "consumed"
      wait_until(fn -> not has_element?(view, "form[id^=edit-program-]") end)

      # What still runs is still said, and answers in its own row.
      assert has_element?(view, ~s([data-test="programs-working"]), "Emptying the folder…")
      send(service, :go)
      assert render_async(view, 5_000) =~ "Emptied second&#39;s folder."
      refute has_element?(view, ~s([data-test="programs-working"]))
      refute resubmitted?(view)
    end

    test "two changes approved together are both made, and neither's card waits on",
         %{conn: conn, ctx: ctx} do
      {view, hosts, fake} = waiting_hosts!(conn, ctx)
      ref = save_first!(view, ctx, hosts)

      # The Edit is stored, and its answer waits for the service.
      Cyfr.Test.ScriptedBackends.hold(fake, "open", 30_000)
      approved!(view, ctx, ref)
      assert_receive {:held, "open", service}, 5_000
      Sanctum.TestContext.prove!(ctx, hosts)
      # The page reads its list meanwhile, which asks the held service too.
      wait_until(fn -> state(ctx, hosts) == "consumed" end, 15_000)
      send(service, :go)
      render_async(view, 10_000)
      assert command(ctx, "first") == "npx -y @example/changed"
      refute render(view) =~ "Completing the change."
      refute page_state(view) =~ "cnf_"
    end

    test "a press of Save while a call runs is dropped, when nothing of its form was asked",
         %{conn: conn, ctx: ctx} do
      {view, ref, fake} = waiting_edit!(conn, ctx)
      view |> element(~s(form[id^=edit-program-] [data-test="form-cancel"])) |> render_click()
      withdrawn!(view, ctx, ref)
      service = held_call!(view, ctx, fake)
      view |> element(~s(button[data-test="edit"])) |> render_click()

      view
      |> typed_form("form[id^=edit-program-]", %{"command" => "npx -y @example/other"})
      |> render_submit()

      assert open_asks(ctx) == []
      send(service, :go)
      render_async(view, 5_000)
      assert open_asks(ctx) == []
      assert has_element?(view, "form[id^=edit-program-]")
    end

    for {how, close} <- [
          {"its Cancel", ~s(form[id^=edit-program-] [data-test="form-cancel"])},
          {"its row's Settings", ~s(tr[data-name="first"] [data-test="settings"])}
        ] do
      test "a program's Edit, by #{how}: the request is withdrawn and says so", %{
        conn: conn,
        ctx: ctx
      } do
        {view, ref, _fake} = waiting_edit!(conn, ctx)
        view |> element(unquote(close)) |> render_click()
        refute has_element?(view, "form[id^=edit-program-]")
        withdrawn!(view, ctx, ref)
        assert command(ctx, "first") == "npx -y @example/first"
      end
    end

    test "a program's Edit, another row's opened: the other, half typed, is never sent in its place",
         %{conn: conn, ctx: ctx} do
      {view, ref, _fake} = waiting_edit!(conn, ctx)
      [first] = form_ids(view)
      edit_program!(view, "second")
      view |> typed_form("form[id^=edit-program-]", %{"command" => "half ty"}) |> render_change()

      # Each row's form is its own.
      assert [second] = form_ids(view)
      assert second != first
      withdrawn!(view, ctx, ref)
      assert command(ctx, "first") == "npx -y @example/first"
      assert command(ctx, "second") == "npx -y @example/second"
      assert has_element?(view, ~s(form[id^=edit-program-] input[value="half ty"]))
    end

    test "a program's Edit, its row removed here: the request is withdrawn and says so",
         %{conn: conn, ctx: ctx} do
      {view, ref, _fake} = waiting_edit!(conn, ctx)
      view |> element(~s([data-settings="first"] [data-test="remove-program"])) |> render_click()
      render_async(view, 5_000)
      assert [%{ref: removal}] = Enum.reject(open_asks(ctx), &(&1.ref == ref))
      Sanctum.TestContext.prove!(ctx, removal)
      wait_until(fn -> not has_element?(view, ~s(tr[data-name="first"])) end)
      render_async(view, 5_000)
      withdrawn!(view, ctx, ref)
      assert has_element?(view, ~s([data-test="add-a-program"]))
    end

    test "a program's Edit, its row gone from a list read again: the request is withdrawn and " <>
           "says so",
         %{conn: conn, ctx: ctx} do
      {view, ref, _fake} = waiting_edit!(conn, ctx)
      actor = Sanctum.Context.actor(ctx)
      {:ok, _gone} = Arca.ProgramStorage.delete(actor, "first")
      send(view.pid, :load)
      refute has_element?(view, "form[id^=edit-program-]")
      withdrawn!(view, ctx, ref)
    end

    test "a program's Edit stays as another row's approved hosts are saved", %{
      conn: conn,
      ctx: ctx
    } do
      {view, hosts, _fake} = waiting_hosts!(conn, ctx)
      ref = save_first!(view, ctx, hosts)
      Sanctum.TestContext.prove!(ctx, hosts)
      wait_until(fn -> state(ctx, hosts) == "consumed" end)
      render_async(view, 5_000)
      assert has_element?(view, ~s([data-settings="first"] form[id^=edit-program-]))

      approved!(view, ctx, ref)
      wait_until(fn -> command(ctx, "first") == "npx -y @example/changed" end)
    end

    test "a program's Edit closed while its approved change is made: the card never says nothing " <>
           "was changed, and another row's Edit stands",
         %{conn: conn, ctx: ctx} do
      {view, ref, fake} = waiting_edit!(conn, ctx)
      # The change is stored, and its row's answer waits for the service.
      Cyfr.Test.ScriptedBackends.hold(fake, "open", 30_000)
      approved!(view, ctx, ref)
      assert_receive {:held, "open", service}, 5_000
      assert state(ctx, ref) == "consumed"
      view |> element(~s(form[id^=edit-program-] [data-test="form-cancel"])) |> render_click()
      refute render(view) =~ "Nothing was changed."
      # Another row's Edit, opened meanwhile, is the person's.
      view |> element(~s(tr[data-name="second"] [data-test="settings"])) |> render_click()
      view |> element(~s(button[data-test="edit"])) |> render_click()
      send(service, :go)
      render_async(view, 10_000)
      refute render(view) =~ "Nothing was changed."
      assert has_element?(view, ~s([data-settings="second"] form[id^=edit-program-]))
      refute page_state(view) =~ "cnf_"
      assert command(ctx, "first") == "npx -y @example/changed"
    end

    defp form_ids(view) do
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("form[phx-submit=add_program]")
      |> LazyHTML.attribute("id")
    end

    test "a new program's, closed before the save came back asking", %{conn: conn, ctx: ctx} do
      backends!()
      {view, _html} = mount_athanor(conn, "/programs")
      render_click(view, "toggle_add", %{"form" => "program"})
      typed = %{"name" => "gh", "command" => "npx -y @example/gh", "env" => ""}
      view |> typed_form("form#add-program", typed) |> render_submit()
      render_click(view, "cancel_form", %{})
      render_async(view, 5_000)
      assert open_asks(ctx) == []
      refute page_state(view) =~ "cnf_"
    end

    test "a Vault form: a new key's, a key's new value's and a sign-in app's", %{
      conn: conn,
      ctx: ctx
    } do
      id = entry!(ctx, %{"KEY" => "old"})
      {view, _html} = mount_athanor(conn, "/vault")

      for {open, close, form, typed} <- [
            {{"show_add", %{"mode" => "fields"}}, {"show_add", %{"mode" => "fields"}},
             "vault-create-form",
             %{"name" => "new", "value" => "sk-1", "destination_hosts" => "api.example.com"}},
            {{"show_add", %{"mode" => "client"}}, {"show_add", %{"mode" => "oauth"}},
             "vault-client-form",
             %{"provider" => "google", "client_id" => "an-id", "client_secret" => "sk-2"}},
            {{"show_rotate", %{"id" => id}}, {"show_rotate", %{"id" => id}},
             "vault-rotate-form-" <> id, %{"value" => "sk-3"}}
          ] do
        {event, params} = open
        render_click(view, event, params)
        view |> typed_form("#" <> form, typed) |> render_submit()
        assert [%{ref: ref}] = open_asks(ctx)
        {event, params} = close
        render_click(view, event, params)
        refute has_element?(view, "#" <> form)
        withdrawn!(view, ctx, ref)
      end

      assert {:ok, [%{id: ^id}]} = Sanctum.Vault.list(ctx)
    end

    test "a key's new value, its entry revoked or removed: the request is withdrawn and says so",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/vault")

      for act <- [&Sanctum.Vault.revoke/2, &Sanctum.Vault.delete/2] do
        id = entry!(ctx, %{"KEY" => "old"})
        send(view.pid, :load)
        render_click(view, "show_rotate", %{"id" => id})
        rotate = "#vault-rotate-form-" <> id
        view |> typed_form(rotate, %{"value" => "sk-new"}) |> render_submit()
        assert [%{ref: ref}] = open_asks(ctx)
        assert {:ok, _done} = act.(ctx, id)
        send(view.pid, :load)
        refute has_element?(view, rotate)
        withdrawn!(view, ctx, ref)
      end
    end

    test "a new key's form stays, and its approval stores the key, as another entry is signed in again",
         %{conn: conn, ctx: ctx} do
      Sanctum.TestContext.put_provider_credentials(ctx, "google", "an-id", "a-secret")

      {:ok, entry} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "My Google",
          kind: "oauth",
          provider_hint: "google",
          oauth_scopes: ["openid"],
          destination: %{"hosts" => ["www.googleapis.com"]}
        })

      {view, _html} = mount_athanor(conn, "/vault")
      render_click(view, "show_add", %{"mode" => "fields"})
      typed = %{"name" => "new", "value" => "sk-1", "destination_hosts" => "api.example.com"}
      view |> typed_form("#vault-create-form", typed) |> render_submit()
      assert [%{ref: ref}] = open_asks(ctx)

      render_click(view, "reauthorize", %{"id" => entry.id})
      assert [%{ref: grant}] = Enum.reject(open_asks(ctx), &(&1.ref == ref))
      Sanctum.TestContext.prove!(ctx, grant)
      wait_until(fn -> state(ctx, grant) == "consumed" end)

      wait_until(fn ->
        has_element?(view, ~s([data-test="oauth-pending"][data-at="#{entry.id}"]))
      end)

      assert has_element?(view, "#vault-create-form")

      approved!(view, ctx, ref)
      wait_until(fn -> state(ctx, ref) == "consumed" end)
      assert {:ok, entries} = Sanctum.Vault.list(ctx)
      assert "new" in Enum.map(entries, & &1.name)
    end
  end

  describe "a secret that did not arrive is said under its field, its confirmation let go:" do
    for {field, typed} <- [{"value", "sk-new"}, {"fields", "KEY=sk-new"}] do
      test "a new key's #{field}", %{conn: conn, ctx: ctx} do
        {view, _html} = mount_athanor(conn, "/vault")
        render_click(view, "show_add", %{"mode" => "fields"})

        beside = %{
          "kind" => "api_key",
          "name" => "lost",
          "destination_hosts" => "api.example.com"
        }

        view
        |> typed_form("#vault-create-form", Map.put(beside, unquote(field), unquote(typed)))
        |> render_submit()

        ref = proven!(view, ctx, "vault-create-form")

        view
        |> form("#vault-create-form", Map.merge(beside, lost(unquote(field))))
        |> render_submit()

        assert under(view, "vault-create-#{unquote(field)}-refusal")
        assert state(ctx, ref) == "cancelled"
        refute page_state(view) =~ "cnf_"
        assert {:ok, []} = Sanctum.Vault.list(ctx)

        # The refusal goes as the field changes, which names it as marked.
        render_change(view, "edited", %{
          "form" => "create",
          "_target" => ["typed_secret", unquote(field)]
        })

        refute has_element?(view, "#vault-create-#{unquote(field)}-refusal")
      end
    end

    for {field, held, typed} <- [
          {"value", %{"KEY" => "old"}, "sk-new"},
          {"fields", %{"ONE" => "1", "TWO" => "2"}, "ONE=1\nTWO=sk-new"}
        ] do
      test "a key's new #{field}", %{conn: conn, ctx: ctx} do
        id = entry!(ctx, unquote(Macro.escape(held)))
        {view, _html} = mount_athanor(conn, "/vault")
        render_click(view, "manage", %{"id" => id})
        render_click(view, "show_rotate", %{"id" => id})
        rotate = "vault-rotate-form-" <> id

        view
        |> typed_form("#" <> rotate, %{unquote(field) => unquote(typed)})
        |> render_submit()

        ref = proven!(view, ctx, rotate)
        view |> form("#" <> rotate, lost(unquote(field))) |> render_submit()

        assert under(view, "#{rotate}-#{unquote(field)}-refusal")
        assert state(ctx, ref) == "cancelled"
        refute page_state(view) =~ "cnf_"
      end
    end

    test "a sign-in app's secret", %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/vault")
      render_click(view, "show_add", %{"mode" => "client"})
      beside = %{"provider" => "google", "client_id" => "an-id"}

      view
      |> typed_form("#vault-client-form", Map.put(beside, "client_secret", "sk-app"))
      |> render_submit()

      ref = proven!(view, ctx, "vault-client-form")

      view
      |> form("#vault-client-form", Map.merge(beside, lost("client_secret")))
      |> render_submit()

      assert under(view, "vault-client-secret-refusal")
      assert state(ctx, ref) == "cancelled"
      refute page_state(view) =~ "cnf_"
    end

    test "a credential an app asks for, which the person then enters", %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/vault")
      name = "asked-#{System.unique_integer([:positive])}"

      Phoenix.LiveView.send_update(view.pid, SystemLayer,
        id: SystemLayer.layer_id(),
        prompt: %{
          id: "c1",
          kind: :credential_entry,
          action: :credential_entry,
          subject: %{name: name}
        }
      )

      render(view)
      form = "system-layer-credential"
      beside = %{"destination_hosts" => "api.example.com"}

      submit =
        &(view |> typed_form("#" <> form, Map.put(beside, "secret", &1)) |> render_submit())

      submit.("sk-asked")
      ref = proven!(view, ctx, form)
      view |> form("#" <> form, Map.merge(beside, lost("secret"))) |> render_submit()

      assert under(view, "system-layer-secret-refusal")
      assert state(ctx, ref) == "cancelled"
      refute page_state(view) =~ "cnf_"

      # The card stays, and what is typed next is asked for afresh.
      submit.("sk-asked")
      refute has_element?(view, "#system-layer-secret-refusal")
      assert proven!(view, ctx, form) != ref
      submit.("sk-asked")
      {:ok, entries} = Sanctum.Vault.list(ctx)
      assert Enum.any?(entries, &(&1.name == name))
    end

    test "a key pasted on Aqua's page", %{conn: conn, ctx: ctx} do
      tree!()
      Cyfr.Test.SeedBundle.lay!(["openai"])
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      opener = ~s(#aqua-key-openai [data-test="paste-key"])
      wait_until(fn -> has_element?(view, opener) end, 5_000, "the key's row")
      view |> element(opener) |> render_click()
      form = "aqua-key-form-openai"

      view |> typed_form("#" <> form, %{"key" => "sk-pasted"}) |> render_submit()
      ref = proven!(view, ctx, form)
      view |> form("#" <> form, lost("key")) |> render_submit()

      assert under(view, "aqua-key-input-openai-refusal")
      assert state(ctx, ref) == "cancelled"
      refute page_state(view) =~ "cnf_"

      # Asked again, and its field closed while that waits.
      view |> typed_form("#" <> form, %{"key" => "sk-pasted"}) |> render_submit()
      assert [%{ref: again}] = open_asks(ctx)
      render_click(view, "open_key", %{"provider" => "openai"})
      refute has_element?(view, "#" <> form)
      assert state(ctx, again) == "cancelled"
      Cyfr.Test.Sandbox.end_views()
    end

    for {kind, name} <- [{"a new", "new"}, {"an edited", "kept"}] do
      test "#{kind} program's environment", %{conn: conn, ctx: ctx} do
        backends!()
        name = unquote(name)
        if name == "kept", do: program!(ctx, name, "mcp", %{"NODE_ENV" => "production"})
        {view, _html} = mount_athanor(conn, "/programs")

        if name == "kept" do
          view |> element(~s(tr[data-name="kept"] [data-test="settings"])) |> render_click()
          render_async(view, 5_000)
          view |> element(~s(button[data-test="edit"])) |> render_click()
        else
          render_click(view, "toggle_add", %{"form" => "program"})
        end

        # What was typed beside the box is kept, and is what is sent again.
        beside = %{"command" => "npx -y @example/changed"}
        beside = if name == "kept", do: beside, else: Map.put(beside, "name", name)
        typed = Map.put(beside, "env", "NODE_ENV=production")
        view |> typed_form("form[phx-submit=add_program]", typed) |> render_submit()
        render_async(view, 5_000)

        assert [%{ref: ref}] = open_asks(ctx)
        Sanctum.TestContext.prove!(ctx, ref)
        assert_push_event(view, "system_layer:resubmit", %{form: form}, 2_000)
        assert has_element?(view, "form#" <> form)

        view
        |> form("form[phx-submit=add_program]", Map.merge(beside, lost("env")))
        |> render_submit()

        render_async(view, 5_000)

        assert under(view, "program-env-refusal")
        refute has_element?(view, "#program-refusal")
        assert state(ctx, ref) == "cancelled"
        refute page_state(view) =~ "cnf_"

        # The refusal goes as the form changes.
        view |> typed_form("form[phx-submit=add_program]", %{}) |> render_change()
        refute has_element?(view, "#program-env-refusal")
      end
    end

    test "a connection's headers, every stored one kept", %{conn: conn, ctx: ctx} do
      connection!(ctx, "hub")
      {view, _html} = mount_athanor(conn, "/mcp-servers")
      edit_connection!(view, "hub")
      view |> form("form[id^=edit-connection-]", lost("headers")) |> render_submit()
      render_async(view, 5_000)

      assert under(view, "edit-connection-headers-refusal")
      refute has_element?(view, "#mcp-edit-refusal")
      {:ok, kept} = Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "hub")
      assert kept.headers == @stored_headers

      view |> typed_form("form[id^=edit-connection-]", %{}) |> render_change()
      refute has_element?(view, "#edit-connection-headers-refusal")
    end

    test "the words after a program's command", %{conn: conn, ctx: ctx} do
      program!(ctx, "claude", "terminal")
      {view, _html} = mount_athanor(conn, "/programs")
      view |> element(~s(tr[data-name="claude"] [data-test="settings"])) |> render_click()
      render_async(view, 5_000)

      view |> form("form#open-claude", lost("terminal_args")) |> render_submit()
      render_async(view, 5_000)

      assert under(view, "terminal-args-claude-refusal")
      # Said there alone, and gone with the next press.
      assert view |> render() |> String.split(@said) |> length() == 2
      view |> form("form#open-claude", %{}) |> render_submit()
      refute has_element?(view, "#terminal-args-claude-refusal")
      render_async(view, 5_000)
    end

    test "words after a command that do not parse are refused in the program's row, and not " <>
           "said to have been lost",
         %{conn: conn, ctx: ctx} do
      program!(ctx, "claude", "terminal")
      {view, _html} = mount_athanor(conn, "/programs")
      view |> element(~s(tr[data-name="claude"] [data-test="settings"])) |> render_click()
      render_async(view, 5_000)

      unclosed = %{"terminal_args" => ~s(login --note "unclosed)}
      view |> typed_form("form#open-claude", unclosed) |> render_submit()
      html = render_async(view, 5_000)

      assert html =~ "The words after the command do not read."
      refute html =~ "unclosed"
      refute html =~ @said
    end

    test "a sign-in's code, whose page stays to take it again", %{conn: conn, ctx: ctx} do
      {:ok, row} = program!(ctx, "claude-code", "brain")
      Cyfr.Test.ScriptedBackends.stands!(ctx, row, account: :signed_out, version: "1.0.0")
      {view, _html} = mount_athanor(conn, "/programs")
      render_click(view, "set_up", %{"program" => "claude-code"})
      page = %{way: "link_code", link: "https://example.com/a", host: "example.com"}

      Phoenix.LiveView.send_update(view.pid, SetUpComponent,
        id: "set-up",
        sign_in: {:waiting, page}
      )

      view |> form("#set-up-code", lost("code")) |> render_submit()

      wait_until(
        fn -> has_element?(view, "#set-up-code-field-refusal", @said) end,
        5_000,
        "the refusal under the code"
      )

      assert has_element?(view, ~s|#set-up-code [data-test="set-up-finish"]:not([disabled])|)

      # Nothing pasted sends nothing.
      view |> form("#set-up-code", %{}) |> render_submit()
      assert has_element?(view, "#set-up-code-field-refusal", @said)
    end
  end

  # The service that runs programs, scripted: a definition is saved and
  # asked about only where one answers.
  defp backends! do
    Cyfr.Test.Lease.keep!()
    root = :crypto.strong_rand_bytes(32)
    fake = Cyfr.Test.ScriptedBackends.start(self(), root)

    Cyfr.Test.ScriptedBackends.supervise_controller(
      url: fake.url,
      root: root,
      tick_ms: 3_600_000
    )

    assert_receive {:control, "reconcile", _reconcile, _fields}, 2_000
    fake
  end

  # A connection at rest, and the key its reference names.
  defp connection!(ctx, name) do
    {:ok, _entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "hub-key",
        kind: "api_key",
        fields: %{"KEY" => "k"},
        destination: %{"hosts" => ["127.0.0.1"], "port" => 9, "scheme" => "https"},
        disclose: false
      })

    {:ok, _row} =
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        url: "https://127.0.0.1:9/mcp",
        headers: @stored_headers,
        enabled: false
      })
  end

  defp edit_connection!(view, name) do
    view |> element(~s(tr[data-name="#{name}"] [data-test="settings"])) |> render_click()
    view |> element(~s(button[data-test="edit"])) |> render_click()
  end

  defp program!(ctx, name, talk, env \\ %{}) do
    brain = talk == "brain" && Opus.Programs.Definition.brain(name)

    {:ok, _row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        talk: talk,
        home: "kept",
        command: if(brain, do: brain.command, else: "npx -y @example/#{name}"),
        env: env
      })
  end
end
