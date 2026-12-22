# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# A store that cannot give the Aqua crew listing; every other read is the
# local adapter's.
defmodule PrismWeb.AquaLiveTest.UnreadableCrew do
  @moduledoc false
  use Arca.Storage.TestDouble

  @crew Aqua.Files.Path.crew_root()

  def list_typed(_actor, @crew), do: {:error, :eacces}
  def list_typed(actor, path), do: Arca.Adapters.Local.list_typed(actor, path)
end

# A model provider on loopback for a key's List its models: it answers the
# shipped OpenAI brain's `models` call as the test's mode says, and tells
# the test each call it took with the key it carried.
defmodule PrismWeb.AquaLiveTest.KeyProvider do
  @moduledoc false
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, {test, mode}) do
    ["Bearer " <> key] = get_req_header(conn, "authorization")
    send(test, {:upstream, conn.request_path, key})

    {status, body} =
      case mode do
        # A provider that names the key's last four characters as it refuses it.
        :hint ->
          {401, %{error: %{message: "Invalid key ending in " <> String.slice(key, -4, 4)}}}

        # A provider that echoes words of its own, and the key's end, as it refuses it.
        :echo ->
          {401, %{error: %{message: "echo-marker " <> String.slice(key, -4, 4)}}}

        # A provider that answers each call when the test says, and how.
        :reply ->
          send(test, {:respond, self()})

          receive do
            {:list, ids} -> {200, %{data: Enum.map(ids, &%{id: &1})}}
            :decline -> {401, %{error: %{message: "model listing declined"}}}
          after
            12_000 -> {503, %{error: %{message: "test timed out"}}}
          end

        # A provider that answers after a while, or when the test says.
        :slow ->
          receive do
            :done -> listed()
          after
            3_000 -> listed()
          end

        _listed ->
          listed()
      end

    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end

  defp listed, do: {200, %{data: [%{id: "m-test"}]}}
end

defmodule PrismWeb.AquaLiveTest do
  # The Aqua page shows the tree of the person's own athanor, and every
  # write lands there through the `aqua` and `notes` tools. These drive the LiveView
  # itself: a test of the tool alone cannot catch a handler that reads
  # the wrong context or a card that offers a verb the tool refuses.
  use PrismWeb.ConnCase, async: false

  @key_state ~s(#aqua-key-openai [data-test="key-state"])
  @models_unread ~s([data-test="models-unread"])

  import ExUnit.CaptureLog, only: [with_log: 2]
  import Cyfr.Test.ChatFixture, only: [held: 1]

  import Cyfr.Test.ScriptedBackends,
    only: [
      drives!: 4,
      hello: 1,
      login_screen: 1,
      replaced!: 2,
      sent!: 1,
      signed_in_as: 1,
      stands!: 3,
      status: 1,
      status: 2
    ]

  import Cyfr.Test.AquaPage

  alias Cyfr.Test.{ChatFixture, ScriptedBackends}

  # The page's pill, Ready or Not set up, and the row of what Aqua runs on.
  @pill "#aqua-pill"
  @runs_on ~s(#aqua-runs-on [data-test="aqua-runs-on"])

  setup do
    tree!()
  end

  # The storage adapter for the rest of the test.
  defp storage!(adapter) do
    original = Application.get_env(:arca, :test_storage_adapter)
    Application.put_env(:arca, :test_storage_adapter, adapter)

    on_exit(fn ->
      if original,
        do: Application.put_env(:arca, :test_storage_adapter, original),
        else: Application.delete_env(:arca, :test_storage_adapter)
    end)
  end

  test "a person's page edits their own tree, and a write lands in it alone",
       %{conn: conn} do
    user = test_user()
    mine = Sanctum.Test.People.athanor!(user.user_id)
    theirs = Sanctum.Test.People.athanor!(test_user().user_id)
    conn = log_in_user(conn, user)

    mine_ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: mine.id}
    their_ctx = %{mine_ctx | athanor_id: theirs.id}

    {:ok, _} =
      Cyfr.Test.AquaTool.call(mine_ctx, %{
        "action" => "create",
        "name" => "tom",
        "title" => "Tom"
      })

    refute Arca.exists?(Sanctum.Context.actor(their_ctx), Aqua.Files.Path.agent_file("tom"))

    {view, html} = mount_athanor(conn, "/aqua", mine)
    assert html =~ "aqua-card-tom"

    view
    |> with_target("#aqua-agents")
    |> render_click("editor_update_field", %{
      "name" => "tom",
      "field" => "title",
      "value" => "My Tom"
    })

    assert {:ok, %{"title" => "My Tom"}} = get_agent(mine_ctx, "tom")
    refute Arca.exists?(Sanctum.Context.actor(their_ctx), Aqua.Files.Path.agent_file("tom"))
  end

  test "Aqua's page draws nothing of Tool Permissions until its button opens it", %{conn: conn} do
    user = test_user()
    mine = Sanctum.Test.People.athanor!(user.user_id)
    {view, _html} = conn |> log_in_user(user) |> mount_athanor("/aqua", mine)

    assert has_element?(view, "#aqua-permissions", "Tool Permissions")
    refute has_element?(view, "#aqua-may-use")
    refute has_element?(view, "#aqua-tools-mode")
    refute has_element?(view, ~s([data-test="aqua-group"]))
    refute has_element?(view, "#aqua-scrolls-section")

    view
    |> element(~s(#aqua-permissions [data-test="permissions-press"]), "Open")
    |> render_click()

    assert has_element?(view, "#aqua-may-use #aqua-tools-mode")
    assert has_element?(view, "#aqua-may-use #aqua-scrolls-section")
  end

  test "/aqua?canvases=1 opens nothing special, and no link in the app points to it",
       %{conn: conn} do
    user = test_user()
    mine = Sanctum.Test.People.athanor!(user.user_id)
    {view, _html} = conn |> log_in_user(user) |> mount_athanor("/aqua?canvases=1", mine)

    refute has_element?(view, "#aqua-canvases")
    refute has_element?(view, ~s([data-test="aqua-canvas-setting"]))

    settings =
      for item <- PrismWeb.Nav.items(true),
          setting <- item[:settings] || [],
          do: item.path <> setting.at

    links =
      settings ++ for {_tip, path} when is_binary(path) <- PrismWeb.TipsLive.show_me(), do: path

    refute Enum.any?(links, &(&1 =~ "canvases=1"))
    assert Enum.count(links, &(&1 == "/settings/preferences#canvases")) == 2
  end

  # Seat the soul on a crew member of its own that names `ref`, and put it
  # back afterwards: Aqua runs on the brain of the member it names, and the
  # agent files live in the suite's shared tree, so a write left behind is
  # the next test's starting state.
  defp soul_names_brain!(ctx, ref) do
    {:ok, soul} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "get", "name" => "aqua"})
    was = soul["member"]

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "create",
        "name" => "brain",
        "title" => "Brain",
        "brain_ref" => ref
      })

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => "brain"})

    on_exit(fn ->
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => was})
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "delete", "name" => "brain"})
    end)

    :ok
  end

  # The chat fixture, which speaks the model reagents' interface,
  # published as `name` at 0.1.0 with `needs`: a brain when `name` is one
  # of Aqua's fixed list (`Aqua.Models.brains/0`), `openai` or
  # `openrouter`, and none under any other.
  defp publish_brain!(ctx, name, needs) do
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:chat_fixture),
        %{
          name: name,
          version: "0.1.0",
          description: "A model reagent",
          manifest:
            Jason.encode!(%{
              "needs" => needs,
              "caps" => %{
                "egress" => %{
                  "domains" => Enum.flat_map(Map.values(needs), &(&1["hosts"] || []))
                }
              }
            })
        },
        unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
      )

    :ok
  end

  # The catalogue this athanor's pages read, as a load left it, forgotten
  # when the test ends.
  # The worker service refuses every request while `fun` runs.
  defp with_refused_worker(fun) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    refused = %{Cyfr.Test.ScriptedWorker.endpoint() | url: "http://127.0.0.1:#{port}"}
    Prima.Test.Env.with_app_env(:cyfr, :locus_runtime_workers, [refused], fun)
  end

  # A worker service of the test's own: it takes each status request and
  # answers it only when the test says, with `refuse_status/1`.
  defp with_held_worker(fun) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, backlog: 32])

    {:ok, port} = :inet.port(listener)
    held = %{Cyfr.Test.ScriptedWorker.endpoint() | url: "http://127.0.0.1:#{port}"}
    Prima.Test.Env.with_app_env(:cyfr, :locus_runtime_workers, [held], fn -> fun.(listener) end)
  end

  defp status_request!(listener, limit \\ 2_000) do
    {:ok, socket} = :gen_tcp.accept(listener, limit)
    {:ok, request} = :gen_tcp.recv(socket, 0, 1_000)
    assert String.starts_with?(request, "POST " <> Prima.WorkerWire.worker_route(:status) <> " ")
    socket
  end

  defp refuse_status(socket) do
    body = Jason.encode!(Prima.WorkerWire.error(:malformed, %{"message" => "refused"}))

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <>
          body
      )

    :ok = :gen_tcp.close(socket)
  end

  # The listing runs a page has out: each is linked to the page that
  # asked (`PrismWeb.ModelCatalog.load/2`).
  defp listing_runs(view) do
    for run <- Task.Supervisor.children(Prism.TaskSupervisor),
        {:dictionary, dict} <- [Process.info(run, :dictionary)],
        [caller | _] <- [dict[:"$callers"]],
        caller == view.pid,
        {:links, links} <- [Process.info(run, :links)],
        view.pid in links,
        do: run
  end

  defp catalogue!(ctx, own, models) do
    :ok =
      PrismWeb.ModelCatalog.remember(ctx.instance, own.id, %{
        "models" => models,
        "refs" => %{"openai" => "r:local.openai"}
      })
  end

  defp remember_catalogue!(models, refs) do
    athanor = seated_athanor()

    :ok =
      PrismWeb.ModelCatalog.remember(Cyfr.Test.Instances.a(), athanor.id, %{
        "models" => models,
        "refs" => refs
      })

    on_exit(fn -> PrismWeb.ModelCatalog.forget(Cyfr.Test.Instances.a(), athanor.id) end)
  end

  # The runs of the brain `ref` in the person's athanor, oldest first.
  defp runs(ctx, ref) do
    Sanctum.Context.actor(ctx)
    |> Arca.Execution.list(status: :all)
    |> Enum.filter(&String.starts_with?(&1.reference, ref))
  end

  # What the page's picker offers, and the reference each provider names.
  defp picker(view) do
    assigns = :sys.get_state(view.pid).socket.assigns
    {assigns.models_by_provider, assigns.brain_refs}
  end

  # What a program with no sign-in answers its listing with.
  @signed_out "Claude Code is not signed in: sign it in on its terminal."

  # The page's panel of programs and keys rendered alone
  # (`PrismWeb.AquaLive.programs_panel/1`), with what the page holds for it.
  defp panel_html(assigns) do
    render_component(
      &PrismWeb.AquaLive.programs_panel/1,
      Map.merge(
        %{
          programs: [],
          providers: {:ok, []},
          known: %{},
          listings: %{},
          said: %{},
          checking: %{},
          athanor: "home",
          model_errors: %{},
          model_refused: %{},
          models_loaded: true,
          models_unread: false,
          models_by_provider: %{}
        },
        assigns
      )
    )
  end

  # The words of each element `selector` finds, its spaces and lines run
  # into one space, as a person reads them.
  defp words(view, selector),
    do: Enum.map(texts(view, selector), &String.replace(&1, ~r/\s+/, " "))

  # The window's sign-in, which a row's Sign in opens, closed by the person
  # and the program asked after it: they turn to the program's own terminal.
  defp sign_in_closed!(view, fake, row) do
    sign_in_terminal!(view)
    view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()

    settled? = fn ->
      has_element?(view, "#set-up-sign-in", "Not signed in yet") and idle?(view)
    end

    lists!(fake, row, settled?, {:signed_out, @signed_out})
    flush_sessions()
  end

  # The driver's hello, once a running session of `row` reads its first
  # line.
  defp hello!(fake, %{id: server} = row) do
    assert_receive {:session, "recv", %{"after" => 0, "session" => session}, %{server: ^server}},
                   5_000

    if match?(%{^session => %{running: true}}, ScriptedBackends.sessions(fake, server)),
      do:
        say(fake, row, %{
          "t" => "hello",
          "v" => Opus.Brain.Wire.version(),
          "driver" => Arca.ProgramStorage.driver(row),
          "boot" => "b#{System.unique_integer([:positive])}"
        }),
      else: hello!(fake, row)
  end

  # The id of each row `selector` finds, in its order.
  defp row_ids(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.flat_map(&LazyHTML.attribute(&1, "id"))
  end

  # The Set up window's own terminal, pressed once the window offers it:
  # the window's sign-in that the row's press started is asked first.
  defp own_terminal!(view) do
    button = ~s{#set-up-window [data-test="set-up-terminal"]:not([disabled])}
    settled(fn -> has_element?(view, button) end, "the window's own terminal")
    view |> element(button) |> render_click()
  end

  # The programs and keys read again, as the page reads them after a
  # write of its own.
  defp reread_setup(view), do: send(view.pid, {:refresh, :setup})

  defp soul_names_missing_brain!(ctx),
    do: soul_names_brain!(ctx, "r:local.openrouter")

  # The page talks to its sections with `send_update`; a test that is about
  # a section's own state says so the same way.
  defp send_update_agents(view, assigns) do
    :sys.replace_state(view.pid, & &1)

    Phoenix.LiveView.send_update(
      view.pid,
      PrismWeb.AquaLive.AgentsComponent,
      Keyword.put(Enum.to_list(assigns), :id, "aqua-agents")
    )

    render(view)
  end

  describe "a model list that cannot be read" do
    # An athanor of the test's own, still filling when the test says so:
    # its fill's end loads the catalogue again, with no press.
    setup %{conn: conn} = tags do
      user = test_user()
      own = Sanctum.Test.People.athanor!(user.user_id)
      conn = log_in_user(conn, user, athanor_id: own.id)
      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: own.id}

      if tags[:filling] do
        {:ok, _} =
          Arca.ProvisioningClaims.claim(
            Sanctum.Context.actor(ctx),
            "boot_elsewhere/own_held",
            "first_need",
            60_000,
            :none
          )
      else
        {:ok, _} = Sanctum.TestContext.mark_provisioned(own)
      end

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:chat_fixture),
          %{
            name: "openai",
            version: "0.1.0",
            description: "A model reagent",
            manifest:
              Jason.encode!(%{"needs" => %{}, "caps" => %{"egress" => %{"domains" => []}}})
          },
          unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
        )

      on_exit(fn -> PrismWeb.ModelCatalog.forget(ctx.instance, own.id) end)
      {:ok, conn: conn, ctx: ctx, own: own}
    end

    # Only the latest ask's answer speaks: the mount's ask, held, fails
    # after the fill's own ask has read the list, and changes nothing.
    @tag filling: true
    test "an earlier ask that fails after a later one read the list changes nothing",
         %{conn: conn, ctx: ctx, own: own} do
      with_held_worker(fn listener ->
        {view, _html} = mount_athanor(conn, "/aqua")
        first = status_request!(listener)
        [run] = listing_runs(view)
        watch = Process.monitor(run)
        catalogue!(ctx, own, %{"openai" => ["recovered"]})
        {:ok, _} = Sanctum.TestContext.mark_provisioned(own)
        settled(fn -> words(view, @key_state) == ["one model listed"] end, "the fill's list")

        refuse_status(first)
        assert_receive {:DOWN, ^watch, :process, ^run, _}, 2_000
        assert words(view, @key_state) == ["one model listed"]
        refute has_element?(view, @models_unread)
      end)
    end

    # A list read at the next load clears the sentence, with no press.
    @tag filling: true
    test "a list read at the next load clears the sentence without a press",
         %{conn: conn, ctx: ctx, own: own} do
      with_held_worker(fn listener ->
        {view, _html} = mount_athanor(conn, "/aqua")
        refuse_status(status_request!(listener))
        settled(fn -> has_element?(view, @models_unread) end, "the unread list")
        catalogue!(ctx, own, %{"openai" => ["recovered"]})
        {:ok, _} = Sanctum.TestContext.mark_provisioned(own)
        settled(fn -> words(view, @key_state) == ["one model listed"] end, "the fill's list")
        refute has_element?(view, @models_unread)
      end)
    end

    # A deadline is its ask's: the first load's, arriving while Try
    # again's ask is out, says nothing, and that ask's own speaks.
    test "the first load's deadline does not speak for Try again's ask", %{conn: conn} do
      with_held_worker(fn listener ->
        {view, _html} = mount_athanor(conn, "/aqua")
        refuse_status(status_request!(listener))
        settled(fn -> has_element?(view, @models_unread) end, "the unread list")

        view |> element(@models_unread <> " button") |> render_click()
        status_request!(listener)
        asks = :sys.get_state(view.pid).socket.assigns.asks

        send(view.pid, {:task_timeout, :models, asks - 1})
        assert words(view, @key_state) == ["Asking…"]

        send(view.pid, {:task_timeout, :models, asks})
        assert words(view, @key_state) == ["Ready"]
      end)
    end
  end

  describe "the athanor's page" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
      {:ok, conn: conn, ctx: ctx, athanor: athanor}
    end

    # A member on a key says what the page read of its key: a brain that
    # declares no need needs none, and nothing is called saved in an empty
    # Vault.
    test "a member on a brain that needs no key says so, never that a key is saved",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)
      assert {:ok, []} = Sanctum.Vault.list(ctx)
      assert {:ok, [%{need: nil}]} = Aqua.providers(ctx)

      {view, _html} = mount_athanor(conn, "/aqua")
      member = ~s(#aqua-card-brain [data-test="member-state"])
      settled(fn -> words(view, member) == ["No key needed"] end, "the member's word")
      # The page's pill says the one thing, Ready; the member's row says how.
      assert words(view, @pill) == ["Ready"]
    end

    # The Vault announces each change of an entry: a page already open reads
    # the key again, and says what a page opened now says.
    test "a key revoked or deleted in another view is read again on the open page",
         %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)
      entry = keyed_brain!(ctx)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "Scout",
          "title" => "Scout",
          "brain_ref" => "r:local.openai",
          "model" => "open-1"
        })

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "member" => "Scout"
        })

      member = ~s(#aqua-card-Scout [data-test="member-state"])
      read = fn view -> {words(view, @key_state), words(view, member), words(view, @pill)} end
      auth = %{ctx | origin: :interactive}

      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> words(view, member) == ["Key saved"] end, "the key saved")
      assert {:ok, _} = Sanctum.Vault.revoke(auth, entry.id)

      {fresh, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> words(fresh, @key_state) == ["No key"] end, "a fresh page")
      gone = read.(fresh)
      assert gone == {["No key"], ["Not ready"], ["Not set up"]}
      settled(fn -> read.(view) == gone end, "the open page read again")

      assert {:ok, _took} = Sanctum.Vault.delete(auth, entry.id)
      assert {:ok, []} = Sanctum.Vault.list(ctx)
      settled(fn -> read.(view) == gone end, "after the delete")
    end

    # Aqua on a member whose program is not installed: Aqua's card says so
    # in the sentence Aqua's turn is refused with, naming the member, and
    # both it and the member's row offer the program's Set up.
    test "Aqua's card says its chosen member's program is missing", %{conn: conn, ctx: ctx} do
      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      :ok = member!(ctx, "claude-code")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "member" => "claude-code"
        })

      {:ok, roster} = Aqua.AgentConfig.roster(ctx)
      assert Aqua.Models.model_status(ctx, roster)["aqua"] == {:program_missing, "claude-code"}
      {view, _html} = mount_athanor(conn, "/aqua")
      sentence = Prima.Refusal.message({:crew_unready, "Claude Code", :program_missing})

      assert has_element?(view, ~s(#aqua-card-aqua [data-test="program-refused"]), sentence)
      assert has_element?(view, ~s(#aqua-card-aqua [data-test="set-up"]), "Set up Claude Code")

      assert texts(view, ~s(#aqua-card-claude-code [data-test="program-refused"])) == [sentence]
      set_up = ~s(#aqua-card-claude-code [data-test="set-up"])
      assert has_element?(view, set_up, "Set up Claude Code")

      view |> element(set_up) |> render_click()
      assert has_element?(view, ~s(#set-up-window [data-test="set-up"]), "Set up Claude Code")
      Cyfr.Test.Sandbox.end_views()
    end

    # A new athanor's Aqua runs on no one; the card names who it runs on and,
    # while that member does not stand, says why in the sentence Aqua's
    # turn is refused with (`Prima.Refusal`).
    test "Aqua's card names the member it runs on and says why it cannot run, as its turn does",
         %{conn: conn, ctx: ctx} do
      said = fn view ->
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#aqua-card-aqua [data-test="aqua-runs-on-refused"]))
        |> LazyHTML.text()
        |> String.trim()
      end

      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")
      runs_on = @runs_on
      runs_here = ~s(#aqua-card-explorer [data-test="aqua-runs-here"])
      refute has_element?(view, runs_on)
      # With no member chosen the row says so and offers the crew's
      # members; the steps say the rest, so no sentence repeats them.
      assert has_element?(view, ~s(#aqua-runs-on [data-test="aqua-runs-on-none"]))

      assert has_element?(
               view,
               ~s|#aqua-runs-on-form:not(.hidden) select[name="member"] option[value="explorer"]|,
               "Explorer"
             )

      # The refusal's sentence, which names the page, is a thread's to say.
      refute has_element?(view, ~s([data-test="aqua-runs-on-refused"]))
      assert words(view, @pill) == ["Not set up"]

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      for {edit, reason, shown} <- [
            {%{"member" => "ghost"}, {:aqua_runs_on, :missing, "ghost"}, []},
            {%{"member" => "explorer"}, nil,
             ["Aqua runs on Explorer · gemini · gemini-pro-latest"]}
          ] do
        {:ok, _} =
          Cyfr.Test.AquaTool.call(ctx, Map.merge(%{"action" => "update", "name" => "aqua"}, edit))

        send_update_agents(view, load: true)

        if reason,
          do: assert(said.(view) == Prima.Refusal.message(reason)),
          else: refute(has_element?(view, ~s(#aqua-card-aqua [data-test="aqua-runs-on-refused"])))

        # Runs on names a member the crew holds, never one it lacks.
        assert words(view, runs_on) == shown
        assert has_element?(view, runs_here) == (reason == nil)
      end

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "explorer",
          "disabled" => true
        })

      send_update_agents(view, load: true)
      assert said.(view) == Prima.Refusal.message({:aqua_runs_on, :disabled, "explorer"})
      Cyfr.Test.Sandbox.end_views()
    end

    test "with its only crew member deleted, Aqua's page says neither that it runs on one " <>
           "nor to choose another",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "explorer")

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      for call <- [
            %{"action" => "update", "name" => "aqua", "member" => "explorer"},
            %{"action" => "delete", "name" => "explorer"}
          ],
          do: assert({:ok, _} = Cyfr.Test.AquaTool.call(ctx, call))

      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, @pill, "Not set up") end, "Aqua")
      refute has_element?(view, ~s([data-test="crew-row"]))
      # With no crew the steps stand again, and the row of what Aqua runs
      # on says why the member it names does not stand.
      assert has_element?(view, "#aqua-steps")
      assert has_element?(view, "#aqua-rest:not([hidden]) #aqua-runs-on")
      row = view |> element("#aqua-runs-on") |> render()
      refute row =~ "Aqua runs on <b"
      refute row =~ "another"
      refute row =~ "Change"
      assert row =~ "say which crew member Aqua runs on, making one if there is none"
      Cyfr.Test.Sandbox.end_views()
    end

    # Sign in is the person's press, offered while the program is known
    # signed out, as its driver's account answer alone says: it opens the
    # program's Set up, whose own terminal starts the program in its row's
    # folder, at a size the frame corrects when it attaches, shown in the
    # window. No ask starts while it runs; when it ends the program is
    # asked again, and an answer that it is signed in readies the member.
    test "Sign in opens Set up, whose own terminal runs here, and asks again when the terminal ends",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "claude-code")
      row = brain_row!(ctx, "claude-code")
      home = row.id
      kept = Prima.Instance.Wire.encode_home(ctx.instance, home)
      fake = backends!()
      card = "#aqua-card-claude-code"
      state = card <> ~s( [data-test="member-state"])
      sign_in = card <> ~s( [data-test="sign-in"])
      failed = card <> ~s( [data-test="listing-failed"])
      window = "#set-up-window"

      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "claude-code")

      lists!(
        fake,
        row,
        fn -> has_element?(view, failed, @signed_out) end,
        {:signed_out, @signed_out}
      )

      assert has_element?(view, state, "Needs sign-in")
      view |> element(card <> "-done") |> render_click()
      refute has_element?(view, card <> "-model")
      refute_received {:session, "open", %{"mode" => "terminal"}, _fields}

      view |> element(sign_in) |> render_click()
      assert has_element?(view, window <> " h3", "Sign in to Claude Code")
      sign_in_closed!(view, fake, row)
      own_terminal!(view)

      assert_receive {:session, "open",
                      %{
                        "mode" => "terminal",
                        "home_id" => ^kept,
                        "argv" => [],
                        "rows" => 24,
                        "cols" => 80
                      }, _fields},
                     5_000

      # The terminal stands in the window, and an editor opened meanwhile
      # waits for it: nothing is asked beside it.
      session = sign_in_terminal!(view)
      edit!(view, "claude-code")
      assert has_element?(view, card, "Asking Claude Code…")
      refute_received {:session, "open", %{"mode" => "run"}, _fields}

      assert view
             |> element("#terminal-#{session}-screen")
             |> render_hook("terminal_ready", %{"session" => session, "rows" => 30, "cols" => 100})

      assert has_element?(view, state, "Needs sign-in")
      ScriptedBackends.end_sessions(fake, home)
      lists!(fake, row, fn -> has_element?(view, state, "Ready") and idle?(view) end)

      assert has_element?(view, window <> ~s( [data-test="terminal-ended"]))
      refute has_element?(view, sign_in)
      assert has_element?(view, card <> ~s(-model option[value="haiku"]))

      view |> element(window <> ~s( [data-test="terminal-dismiss"])) |> render_click()
      refute has_element?(view, window <> ~s( [data-test="terminal"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # A load asks each program whose row stands, and once that ask
    # answered the member's row and the program's row say what it was
    # answered, whatever was known before: No answer, with Refresh,
    # when it was refused; Checking… while a press's ask runs; signed out
    # or signed in as the program said.
    test "a load asks each installed program and says signed in or out as it answered",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      card = "#aqua-card-claude-code"
      state = card <> ~s( [data-test="member-state"])
      brain = "#aqua-program-claude-code"
      kept = Prima.Instance.Wire.encode_home(ctx.instance, row.id)
      stands!(ctx, row, account: :signed_in)

      ScriptedBackends.refuse_once(fake, "open", "capacity")
      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, state, "No answer") end, "not asked")
      assert has_element?(view, brain, "No answer")
      refute has_element?(view, state, "Ready")
      refute has_element?(view, brain, "Ready")

      view |> element(card <> ~s( [data-test="refresh"])) |> render_click()
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}, 5_000
      assert has_element?(view, state, "Checking…")
      assert has_element?(view, brain <> ~s([data-state="checking"]), "Checking…")
      refute has_element?(view, brain <> ~s([data-state="signed_in"]))

      lists!(
        fake,
        row,
        fn -> has_element?(view, state, "Needs sign-in") end,
        {:signed_out, @signed_out}
      )

      assert has_element?(view, brain <> ~s([data-state="signed_out"]), "Needs sign-in")
      Cyfr.Test.Sandbox.end_views()

      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, state, "Ready") and idle?(view) end)
      assert has_element?(view, brain <> ~s([data-state="signed_in"]), "Ready")
      Cyfr.Test.Sandbox.end_views()
    end

    # I6: a visit shows at once what was known of a program, the account
    # its driver last said, or neither where it listed before, and the
    # load's ask checks behind it; its answer then stands.
    test "a load shows what was known of a program at once while its ask checks behind it",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      state = ~s(#aqua-card-claude-code [data-test="member-state"])
      brain = "#aqua-program-claude-code"
      kept = Prima.Instance.Wire.encode_home(ctx.instance, row.id)
      actor = Sanctum.Context.actor(ctx)
      stands!(ctx, row, account: :signed_in)

      {view, _html} = mount_athanor(conn, "/aqua")
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}, 5_000
      settled(fn -> has_element?(view, state, "Ready") end, "what was known")
      assert has_element?(view, brain <> ~s([data-state="signed_in"]))
      refute has_element?(view, state, "Checking…")

      lists!(
        fake,
        row,
        fn -> has_element?(view, state, "Needs sign-in") end,
        {:signed_out, @signed_out}
      )

      Cyfr.Test.Sandbox.end_views()

      # Listed before, and never said how it stands: it is asked, and one that
      # did not answer is not said to stand.
      :ok = Opus.Brain.forget_known(ctx.instance, ctx.athanor_id, row.id)
      listing = Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, :listing)
      :ok = Arca.Cache.put(listing, %{models: [], access: [], default: nil}, 600_000)
      {view, _html} = mount_athanor(conn, "/aqua")
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}, 5_000
      settled(fn -> has_element?(view, brain <> ~s([data-state="checking"])) end, "the ask")
      loaded!(view, fake, [{row, {:refused, "Not now."}}])
      assert has_element?(view, brain <> ~s([data-state="not_checked"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # A program whose driver speaks an older brain wire than this CYFR
    # did not list for that reason alone, and its row says so and what
    # brings it to this CYFR's release.
    test "a load whose program's driver speaks an older brain wire says so on its row",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      said = ~s(#aqua-program-claude-code [data-test="row-said"])

      sentence =
        "The program's driver speaks an older brain wire than this CYFR. Run `cyfr update` " <>
          "on the machine CYFR runs on, which brings the part that runs programs to this " <>
          "CYFR's release."

      {view, _html} = mount_athanor(conn, "/aqua")
      assert_receive {:session, "recv", %{"after" => 0}, _fields}, 5_000

      say(fake, row, %{
        "t" => "hello",
        "v" => Opus.Brain.Wire.version() - 1,
        "driver" => Arca.ProgramStorage.driver(row),
        "boot" => "b-old"
      })

      settled(fn -> texts(view, said) == [sentence] end, "the older wire's sentence")
      Cyfr.Test.Sandbox.end_views()
    end

    # A question to a program takes seconds, and a person's look at the page
    # may take less. The question runs to its end though the page goes, so
    # its answer is there at the next visit, and a visit while it is out
    # joins it and asks no second one.
    test "a program's answer is kept though the person left first, and a return joins the ask " <>
           "still out",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      brain = "#aqua-program-opencode"
      answered = brain <> ~s([data-state="unknown"])
      known = fn -> Opus.Brain.known(ctx, row.id, row.epoch).account != nil end

      view = left_asking!(conn, brain)
      refute Process.alive?(view.pid)

      {back, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(back, brain, "Checking…") end, "asked on the return")
      refute_receive {:session, "open", _another, _fields}, 300

      lists!(fake, row, fn ->
        has_element?(back, answered, "No sign-in needed") and idle?(back)
      end)

      Cyfr.Test.Sandbox.end_views()

      # Answered while nobody looks: the next visit shows it at once.
      :ok = Opus.Brain.forget_known(ctx.instance, ctx.athanor_id, row.id)
      flush_load()
      left_asking!(conn, brain)
      lists!(fake, row, known)
      {back, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(back, answered) end, "what was learnt")
      refute has_element?(back, brain, "Checking…")
      loaded!(back, fake, [{row, listing()}])
      Cyfr.Test.Sandbox.end_views()
    end

    # A check is the program's too: left with the page, it runs on, and the
    # return waits for that same check and says its answer.
    test "a check left with the page is still out on the return, and its answer is said there",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      said = ~s(#aqua-program-opencode [data-test="row-said"])
      refusal = "The driver turned the check down."
      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> idle?(view) end)
      check!(view)
      hello!(fake, row)
      {checks, %{"id" => id}} = sent!("check")
      leave!(view)
      assert %{check: {_pid, _monitor}} = Opus.Brain.watch(ctx, row.id, row.epoch)

      {back, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> checking?(back) end, "the check still out")
      answer = Jason.encode!(%{"t" => "refused", "id" => id, "reason" => refusal})
      ScriptedBackends.write_session(fake, checks, answer)

      ended = fn ->
        match?(%{reason: ^refusal}, Opus.Brain.known(ctx, row.id, row.epoch).checked)
      end

      settled(ended, "the check's end")

      lists!(fake, row, fn ->
        not checking?(back) and idle?(back)
      end)

      assert texts(back, said) == ["Check failed just now (Default model): " <> refusal]
      refute "check" in asked_of(fake, row)
      Cyfr.Test.Sandbox.end_views()
    end

    # A return never sends a check: it waits for the one that is out, or
    # reads how it ended. Here that check ends while the return's own
    # requests wait for the holders' supervisor, so a check the return asked
    # for would start after it.
    test "a check that ends as the person returns is read, and the return sends no second one",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      known = fn -> Opus.Brain.known(ctx, row.id, row.epoch).checked end
      holders = Process.whereis(Opus.Brain.Holders)
      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, @pill, "Ready") and idle?(view) end)
      check!(view)
      hello!(fake, row)
      {_session, %{"id" => id}} = sent!("check")
      leave!(view)

      :ok = :sys.suspend(holders)

      back =
        try do
          {back, _html} = mount_athanor(conn, "/aqua")
          settled(fn -> checking?(back) end, "the check still out")

          settled(
            fn -> Process.info(holders, :message_queue_len) != {:message_queue_len, 0} end,
            "the return's request"
          )

          say(fake, row, %{"t" => "ready", "id" => id})
          settled(fn -> match?(%{ready: true}, known.()) end, "the check's end")
          settled(fn -> has_element?(back, @pill, "Ready") end, "its answer")
          back
        after
          :ok = :sys.resume(holders)
        end

      says = %{"status" => &answered("status", &1["id"], listing(), row)}
      drives!(fake, row, fn -> idle?(back) end, says)
      # Whatever the return asked of the supervisor has started by now.
      key = "check:#{row.id}:#{row.epoch}"
      assert Opus.Brain.whereis(ctx.instance, ctx.athanor_id, key) == nil
      refute_received {:session, "send", %{"lines" => [_second_check]}, _fields}
      Cyfr.Test.Sandbox.end_views()
    end

    # A program that refused to list its models after the person left said
    # why: the return says it, with its time, and asks it again by a press.
    test "a refusal that came after the person left is said on the return, with Refresh",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      refusal = "OpenCode could not start: its settings file does not read."
      why = ~s(#aqua-card-aqua [data-test="program-why"])
      left_asking!(conn, @pill)
      hello!(fake, row)
      {_session, %{"id" => id}} = sent!("status")
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => refusal})

      settled(
        fn -> Opus.Brain.known(ctx, row.id, row.epoch).unanswered != nil end,
        "the refusal known"
      )

      {back, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(back, @pill, "No answer") end, "the failed ask")
      assert texts(back, why) == [refusal]
      loaded!(back, fake, [{row, {:refused, refusal}}])
      assert texts(back, why) == [refusal]

      back
      |> element(~s(#aqua-card-aqua [data-test="refresh"]), "Refresh")
      |> render_click()

      drives!(fake, row, fn -> has_element?(back, @pill, "Ready") and idle?(back) end, %{
        "status" => &answered("status", &1["id"], listing(), row),
        "models" => &listed(&1["id"], listing(), row)
      })

      assert texts(back, why) == []
      Cyfr.Test.Sandbox.end_views()
    end

    # A check that no answer ends, whether its program's process ended or
    # its time was up, is one outcome everywhere the program's state stands.
    for {how, lost} <- [{"whose program ended", :ended}, {"whose time was up", :over}] do
      test "a check #{how} says Check failed everywhere, with its time and Check",
           %{conn: conn, ctx: ctx} do
        fake = backends!()
        row = aqua_on_opencode!(ctx)
        card = "#aqua-card-aqua"
        again = card <> ~s( [data-test="check-failed-again"])
        program = "#aqua-program-opencode"
        {view, _html} = mount_athanor(conn, "/aqua")
        lists!(fake, row, fn -> has_element?(view, @pill, "Ready") and idle?(view) end)
        assert walkthrough_at(view) == {"Aqua is ready", "aqua-runs-on"}
        check!(view)

        # While it is out, every place says so, and the walkthrough no more.
        assert has_element?(view, @pill, "Checking…")
        assert has_element?(view, "#aqua-connections", "OpenCode is being checked.")
        assert has_element?(view, program <> ~s([data-state="checking"]), "Checking…")
        assert has_element?(view, card, "A check of OpenCode takes up to 90 seconds.")
        assert walkthrough_at(view) == {"Aqua is being checked", "aqua-runs-on"}

        hello!(fake, row)
        sent!("check")

        case unquote(lost) do
          :ended ->
            ScriptedBackends.end_sessions(fake, row.id)

          :over ->
            key = "check:#{row.id}:#{row.epoch}"
            send(Opus.Brain.whereis(ctx.instance, ctx.athanor_id, key), :once_over)
        end

        settled(fn -> has_element?(view, @pill, "Check failed") end, "the lost check")
        why = "It gave no answer."
        assert texts(view, card <> ~s( [data-test="program-why"])) == [why]
        # Its time is shown in the person's own zone, as the page's other times.
        assert has_element?(view, ~s(#aqua-agents[phx-hook="LocalTimes"] ) <> card <> " time")
        assert texts(view, program <> ~s( [data-test="program-state"])) == ["No sign-in needed"]

        assert texts(view, program <> ~s( [data-test="row-said"])) == [
                 "Check failed just now (Default model): " <> why
               ]

        # Others of its models may be run on, so it is asked for them.
        assert has_element?(view, "#aqua-connections", "OpenCode connected")

        assert walkthrough_at(view) == {"Aqua's last check failed", "aqua-runs-on"}
        lists!(fake, row, fn -> idle?(view) end)
        Cyfr.Test.Sandbox.end_views()

        # A later visit says the same, until a check is answered.
        flush_load()
        {view, _html} = mount_athanor(conn, "/aqua")
        settled(fn -> has_element?(view, @pill, "Check failed") end, "what is known")
        assert texts(view, card <> ~s( [data-test="program-why"])) == [why]
        loaded!(view, fake, [{row, listing()}])
        assert has_element?(view, @pill, "Check failed")
        view |> element(again) |> render_click()
        checked!(view, fake, row, %{"t" => "ready"})
        settled(fn -> has_element?(view, @pill, "Ready") end, "ready again")
        Cyfr.Test.Sandbox.end_views()
      end
    end

    # A program of the person's own, on a driver CYFR ships, is one program
    # in every place too, and its Check checks it.
    test "a member's own program that failed its check stays connected by the models it lists, " <>
           "and is checked again",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      aqua_shipped!(ctx)
      row = program_row!(ctx, "my-code", Opus.Programs.Definition.brain("opencode").command)
      made = %{"action" => "create", "name" => "coder", "description" => "Codes"}
      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, Map.put(made, "program", "my-code"))
      put = %{"action" => "update", "name" => "aqua", "member" => "coder"}
      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, put)
      words = "OpenCode did not answer CYFR's check: Free usage limit reached"
      key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), row.id, row.epoch, :checked)
      Arca.Cache.put(key, %{at: DateTime.utc_now(), ready: false, reason: words})

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      assert has_element?(view, @pill, "Check failed")
      assert texts(view, ~s(#aqua-card-aqua [data-test="program-why"])) == [words]
      assert has_element?(view, "#aqua-connections", "my-code connected")

      view |> element(~s(#aqua-card-aqua [data-test="check-failed-again"])) |> render_click()
      assert has_element?(view, @pill, "Checking…")
      ready = fn -> has_element?(view, @pill, "Ready") end
      drives!(fake, row, ready, %{"check" => &%{"t" => "ready", "id" => &1["id"]}})
      assert has_element?(view, "#aqua-connections", "my-code connected")
      Cyfr.Test.Sandbox.end_views()
    end

    # Two programs that failed, one checked again: the other stands as it
    # did, its own Check offered, and the first's answer is its alone.
    test "Check of one program says Checking… and how it ended there alone",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      other = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      # On the program's default model, the one a check asks.
      unnamed = %{"action" => "update", "name" => "claude-code", "model" => nil}
      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, unnamed)

      for %{id: id, epoch: epoch} <- [row, other] do
        key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), id, epoch, :checked)
        Arca.Cache.put(key, %{at: DateTime.utc_now(), ready: false, reason: "Not now."})
      end

      state = ~s( [data-test="member-state"])
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}, {other, listing()}])
      view |> element(~s(#aqua-card-aqua [data-test="check-failed-again"])) |> render_click()

      again = ~s(#aqua-card-claude-code [data-test="check-failed-again"])

      alone = fn ->
        assert texts(view, "#aqua-card-claude-code" <> state) == ["Check failed"]

        assert texts(view, ~s(#aqua-program-claude-code [data-test="row-said"])) ==
                 ["Check failed just now (Default model): Not now."]

        assert has_element?(view, again <> ":not([disabled])", "Check")
      end

      assert texts(view, "#aqua-card-opencode" <> state) == ["Checking…"]
      alone.()

      drives!(fake, row, fn -> has_element?(view, @pill, "Check failed") end, %{
        "check" => &%{"t" => "refused", "id" => &1["id"], "reason" => "Still not."}
      })

      assert texts(view, ~s(#aqua-program-opencode [data-test="row-said"])) ==
               ["Check failed just now (Default model): Still not."]

      alone.()
      Cyfr.Test.Sandbox.end_views()
    end

    # An install is the program's, so one whose call the page lost goes on,
    # and every place says so until it is over.
    test "an install whose call is lost goes on, and its end is said, its window closed",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      program = "#aqua-program-claude-code"
      row = brain_row!(ctx, "claude-code")
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, :missing}])
      render_click(view, "set_up", %{"program" => "claude-code"})
      view |> element(~s([data-test="set-up-install"])) |> render_click()
      [task] = linked_tasks(view)
      hello!(fake, row)
      {_session, %{"id" => id}} = sent!("update")

      view
      |> element(~s(#set-up-window button[phx-click="close"][aria-label="Close"]))
      |> render_click()

      settled(fn -> has_element?(view, program, "Installing…") end, "the row installing")

      # The call alone is lost: a kill of a linked one would end the page.
      :sys.replace_state(view.pid, fn state -> Process.unlink(task) && state end)
      Process.exit(task, :kill)

      render_click(view, "set_up", %{"program" => "claude-code"})
      assert has_element?(view, ~s([data-test="set-up-install"][disabled]), "Installing…")
      assert has_element?(view, program, "Installing…")

      say(fake, row, %{
        "t" => "updated",
        "id" => id,
        "change" => "installed",
        "after" => "2.1.339"
      })

      settled(fn -> has_element?(view, "#set-up-install", "2.1.339") end, "the install's end")

      drives!(fake, row, fn -> has_element?(view, program, "Needs sign-in") end, %{
        "status" => &answered("status", &1["id"], {:signed_out, @signed_out}, row),
        "models" => &listed(&1["id"], {:signed_out, @signed_out}, row)
      })

      Cyfr.Test.Sandbox.end_views()
    end

    # Set up's window may be closed while its install runs: the row says so,
    # and the install's end has the program asked, or says why it failed.
    test "Set up closed while it installs leaves Installing… on the row until the install ends",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      program = "#aqua-program-claude-code"
      close = ~s(#set-up-window button[phx-click="close"][aria-label="Close"])
      {view, _html} = mount_athanor(conn, "/aqua")

      settled(
        fn -> has_element?(view, program <> ~s([data-state="program_missing"])) end,
        "a row"
      )

      view |> element(program <> ~s( [data-test="set-up"])) |> render_click()
      view |> element(~s([data-test="set-up-install"])) |> render_click()
      confirmed!(ctx, "programs.create")
      assert [row] = rows(ctx, "claude-code")
      settled(fn -> has_element?(view, "#set-up-install", "Installing…") end, "the install")
      view |> element(close) |> render_click()
      settled(fn -> has_element?(view, program, "Installing…") end, "the row installing")

      # Opened again, the window shows the install still running.
      render_click(view, "set_up", %{"program" => "claude-code"})
      assert has_element?(view, ~s([data-test="set-up-install"][disabled]), "Installing…")
      view |> element(close) |> render_click()

      drives!(
        fake,
        row,
        fn -> has_element?(view, program <> ~s( [data-test="row-said"]), "No room.") end,
        %{
          "update" => &%{"t" => "refused", "id" => &1["id"], "reason" => "No room."},
          "status" => &gone(&1["id"])
        }
      )

      # An install that did not is followed by a status, as one that did.
      loaded!(view, fake, [{row, :missing}])

      refute has_element?(view, program, "Installing…")
      refute has_element?(view, program, "Checking…")

      render_click(view, "set_up", %{"program" => "claude-code"})
      view |> element(~s([data-test="set-up-install"])) |> render_click()
      view |> element(close) |> render_click()

      drives!(fake, row, fn -> has_element?(view, program, "Needs sign-in") end, %{
        "update" =>
          &%{"t" => "updated", "id" => &1["id"], "change" => "installed", "after" => "2.1.339"},
        "status" => &answered("status", &1["id"], {:signed_out, @signed_out}, row),
        "models" => &listed(&1["id"], {:signed_out, @signed_out}, row)
      })

      Cyfr.Test.Sandbox.end_views()
    end

    # The install is the program's, whichever page or screen began it: one
    # open elsewhere and one opened meanwhile say so, ask the half-installed
    # program nothing, and say what it answered once it is there.
    test "an install begun on one page is Installing… on every other, which then says what " <>
           "the program answered",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      program = "#aqua-program-opencode"
      {elsewhere, _html} = mount_athanor(conn, "/aqua")

      settled(
        fn -> has_element?(elsewhere, program <> ~s([data-state="program_missing"])) end,
        "the other screen"
      )

      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, program <> ~s( [data-test="set-up"])) end, "the page")
      view |> element(program <> ~s( [data-test="set-up"])) |> render_click()
      view |> element(~s([data-test="set-up-install"])) |> render_click()
      confirmed!(ctx, "programs.create")
      assert [row] = rows(ctx, "opencode")
      installing = fn page -> has_element?(page, program, "Installing…") end
      settled(fn -> installing.(elsewhere) end, "known on the other screen")

      view
      |> element(~s(#set-up-window button[phx-click="close"][aria-label="Close"]))
      |> render_click()

      # The screen that learnt of the row before its install may have asked
      # it by then; the one opened now asks it nothing.
      {back, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> installing.(back) and idle?(back) end, "known on the return")
      refute has_element?(back, program, "Check failed")
      render_click(back, "set_up", %{"program" => "opencode"})
      assert has_element?(back, ~s([data-test="set-up-install"][disabled]), "Installing…")

      ready = &has_element?(&1, program, "No sign-in needed")

      drives!(
        fake,
        row,
        fn -> Enum.all?([elsewhere, view, back], &(ready.(&1) and idle?(&1))) end,
        %{
          "update" =>
            &%{"t" => "updated", "id" => &1["id"], "change" => "installed", "after" => "1.18.2"},
          "status" => &status(&1["id"], %{"account" => "unknown", "version" => "1.18.2"}),
          "models" => &listed(&1["id"], listing(), row)
        }
      )

      assert has_element?(back, "#set-up-install", "1.18.2")
      Cyfr.Test.Sandbox.end_views()
    end

    # An install that failed is the program's outcome, as a check's is:
    # every page open says it when it ends, with the installer's words and
    # Install again, a page opened later says the same, and nothing asks
    # the program that is not there. An install that ends well ends it on
    # every page.
    test "an install that fails is told on every page open and on a fresh one, its program " <>
           "asked nothing, and an install that ends well ends it everywhere",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      program = "#aqua-program-opencode"
      failed = "Install failed"

      read =
        "OpenCode's installer failed with status 1."

      {elsewhere, _html} = mount_athanor(conn, "/aqua")

      settled(
        fn -> has_element?(elsewhere, program <> ~s([data-state="program_missing"])) end,
        "the other screen"
      )

      {programs, _html} = mount_athanor(conn, "/programs")
      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, program <> ~s( [data-test="set-up"])) end, "the page")
      view |> element(program <> ~s( [data-test="set-up"])) |> render_click()
      view |> element(~s([data-test="set-up-install"])) |> render_click()
      confirmed!(ctx, "programs.create")
      settled(fn -> rows(ctx, "opencode") != [] end, "the row")
      assert [row] = rows(ctx, "opencode")

      view
      |> element(~s(#set-up-window button[phx-click="close"][aria-label="Close"]))
      |> render_click()

      told = fn page ->
        has_element?(page, program, failed) and has_element?(page, program, read)
      end

      on_programs = ~s([data-trouble="opencode"])

      drives!(
        fake,
        row,
        fn ->
          told.(elsewhere) and told.(view) and has_element?(programs, on_programs, read)
        end,
        %{
          "update" =>
            &%{"t" => "refused", "id" => &1["id"], "reason" => read, "program" => "missing"},
          # A page that learnt of the row before its install began may have
          # asked it.
          "status" => &gone(&1["id"])
        }
      )

      for page <- [elsewhere, view] do
        assert has_element?(page, program <> ~s([data-state="install_failed"]))
        assert has_element?(page, program <> ~s( [data-test="install"]), "Install again")
        refute has_element?(page, program, "Not checked")
      end

      assert has_element?(programs, ~s([data-test="install"]), "Install again")

      # Set up's window, opened on a page that did not begin it, says it too.
      render_click(elsewhere, "set_up", %{"program" => "opencode"})
      assert has_element?(elsewhere, "#set-up-install", read)
      assert has_element?(elsewhere, ~s([data-test="set-up-install"]), "Install")

      elsewhere
      |> element(~s(#set-up-window button[phx-click="close"][aria-label="Close"]))
      |> render_click()

      {fresh, _html} = mount_athanor(conn, "/aqua")
      missing = %{"status" => &gone(&1["id"])}
      drives!(fake, row, fn -> told.(fresh) and idle?(fresh) end, missing)
      refute has_element?(fresh, program, "Check failed")
      # Nor is it offered: it is not there.
      refute has_element?(fresh, "#aqua-run-on")
      refute has_element?(fresh, ~s([data-test="connected"]), "OpenCode connected")
      refute "models" in asked_of(fake, row)

      fresh |> element(program <> ~s( [data-test="install"])) |> render_click()
      ready = &has_element?(&1, program, "No sign-in needed")

      there? = &(ready.(&1) and idle?(&1))

      drives!(fake, row, fn -> Enum.all?([elsewhere, view, fresh], there?) end, %{
        "update" =>
          &%{"t" => "updated", "id" => &1["id"], "change" => "installed", "after" => "1.18.2"},
        "status" => &answered("status", &1["id"], listing(), row),
        "models" => &listed(&1["id"], listing(), row)
      })

      for page <- [elsewhere, view, fresh], do: refute(has_element?(page, program, failed))
      settled(fn -> not has_element?(programs, on_programs) end, "the Programs page")
      Cyfr.Test.Sandbox.end_views()
    end

    # Once its install ends a program is asked how it stands, which spends
    # nothing, by the page that watched it, Set up's window open or not. A
    # check is a message of the person's, so none is sent for them.
    test "a program just installed is asked how it stands with Set up's window closed, and sent no check",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      program = "#aqua-program-opencode"
      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, program <> ~s( [data-test="set-up"])) end, "the page")
      view |> element(program <> ~s( [data-test="set-up"])) |> render_click()
      view |> element(~s([data-test="set-up-install"])) |> render_click()
      confirmed!(ctx, "programs.create")
      settled(fn -> rows(ctx, "opencode") != [] end, "the row")
      [row] = rows(ctx, "opencode")

      view
      |> element(~s(#set-up-window button[phx-click="close"][aria-label="Close"]))
      |> render_click()

      drives!(
        fake,
        row,
        fn -> has_element?(view, program, "No sign-in needed") and idle?(view) end,
        %{
          "update" =>
            &%{"t" => "updated", "id" => &1["id"], "change" => "installed", "after" => "1.18.2"},
          "status" => &answered("status", &1["id"], listing(), row),
          "models" => &listed(&1["id"], listing(), row)
        }
      )

      refute "check" in asked_of(fake, row)
      assert Opus.Brain.known(ctx, row.id, row.epoch).checked == nil
      Cyfr.Test.Sandbox.end_views()
    end

    # While a check is out nothing says how an earlier one ended, and the
    # room of what the row showed is kept, unseen and unread; when it ends,
    # the window and the row say the same, read from the owner, and the
    # room of what the row showed before stays while the page stands.
    test "Set up's check says nothing of an earlier check while it runs, keeping its room, " <>
           "and its end is the row's at once",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      actor = Sanctum.Context.actor(ctx)
      program = "#aqua-program-opencode"
      check = "#set-up-window #set-up-check"
      earlier = %{at: DateTime.utc_now(), ready: false, reason: nil}
      key = Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, :checked)
      :ok = Arca.Cache.put(key, earlier, :timer.hours(1))
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      assert has_element?(view, program, "Check failed")

      render_click(view, "set_up", %{"program" => "opencode", "start" => "check"})
      assert has_element?(view, check, "Checking…")
      refute has_element?(view, check <> ~s( [data-test="set-up-said"]))

      assert has_element?(
               view,
               check <> ~s( [data-test="set-up-held"][aria-hidden="true"].invisible),
               "It gave no answer."
             )

      # The owner tells every page of the check as it begins.
      settled(fn -> has_element?(view, program, "Checking…") end, "the row checking")
      refute has_element?(view, program <> ~s( [data-test="row-said"]))

      assert has_element?(
               view,
               program <> ~s( [data-test="row-held"][aria-hidden="true"].invisible),
               "It gave no answer."
             )

      # The row keeps the button it stood with, disabled, and so its height.
      assert has_element?(view, program <> ~s( [data-test="check"][disabled]), "Check")

      words = "OpenCode did not answer CYFR's check: Free usage limit reached"

      drives!(fake, row, fn -> not has_element?(view, check, "Checking…") end, %{
        "check" => &%{"t" => "refused", "id" => &1["id"], "reason" => words}
      })

      assert has_element?(view, check <> ~s( [data-test="set-up-said"]), words)
      assert has_element?(view, check <> ~s( [data-test="set-up-held"]), "It gave no answer.")
      # The owner tells every page of the check's end as it keeps it.
      settled(
        fn -> has_element?(view, program <> ~s( [data-test="row-said"])) end,
        "the row's end"
      )

      # One answer, on the row and in the window.
      failed = ["Check failed just now (Default model): " <> words]
      assert words(view, program <> ~s( [data-test="row-said"])) == failed
      assert words(view, check <> ~s( [data-test="set-up-said"])) == failed
      assert has_element?(view, program <> ~s( [data-test="row-held"]), "It gave no answer.")
      refute has_element?(view, program <> ~s( [data-test="check"][disabled]))
      assert has_element?(view, program <> ~s( [data-test="check"]), "Check")
      Cyfr.Test.Sandbox.end_views()
    end

    # A check whose reason takes two lines: the row says it before, keeps its
    # room unseen and unread while the next check is out, the page
    # remembering what it showed, and says it again when it ends the same way. The
    # same words in the same place take the same lines at every width.
    test "a row keeps the room of a two-line reason while it is checked again", %{
      conn: conn,
      ctx: ctx
    } do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      actor = Sanctum.Context.actor(ctx)
      program = "#aqua-program-opencode"
      check = "#set-up-window #set-up-check"

      words =
        "OpenCode did not answer CYFR's check: > build · big-pickle Error: Free usage limit " <>
          "reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models."

      earlier = %{at: DateTime.utc_now(), ready: false, reason: words}
      key = Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, :checked)
      :ok = Arca.Cache.put(key, earlier, :timer.hours(1))
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])

      line = fn view, test ->
        view |> element(program <> ~s( [data-test="#{test}"])) |> render()
      end

      # The classes that place and size a line, its colour and its being unseen aside.
      layout = fn html ->
        [class] = html |> LazyHTML.from_fragment() |> LazyHTML.attribute("class")

        class
        |> String.split()
        |> Enum.reject(&(&1 == "invisible" or String.starts_with?(&1, "text-status")))
        |> Enum.sort()
      end

      before = line.(view, "row-said")
      assert before =~ "switch models."

      render_click(view, "set_up", %{"program" => "opencode", "start" => "check"})
      settled(fn -> has_element?(view, program <> ~s( [data-test="row-held"])) end, "the room")
      held = line.(view, "row-held")
      refute has_element?(view, program <> ~s( [data-test="row-said"]))
      assert held =~ ~s(aria-hidden="true")

      assert LazyHTML.text(LazyHTML.from_fragment(held)) ==
               LazyHTML.text(LazyHTML.from_fragment(before))

      assert layout.(held) == layout.(before)
      assert held =~ "invisible"
      assert has_element?(view, check <> ~s( [data-test="set-up-held"]), "switch models.")
      refute has_element?(view, check <> ~s( [data-test="set-up-said"]))

      # The room says it too, unseen: the line alone is the check's end.
      drives!(fake, row, fn -> has_element?(view, program <> ~s( [data-test="row-said"])) end, %{
        "check" => &%{"t" => "refused", "id" => &1["id"], "reason" => words},
        "status" => &answered("status", &1["id"], listing(), row),
        "models" => &listed(&1["id"], listing(), row)
      })

      assert line.(view, "row-said") == before
      refute has_element?(view, program <> ~s( [data-test="row-held"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # The earlier failure's words are room alone: a check that is killed
    # reads Check failed, and its row's line never says the earlier outcome.
    test "a check killed after one that failed in words reads Check failed, never those words", %{
      conn: conn,
      ctx: ctx
    } do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      actor = Sanctum.Context.actor(ctx)
      program = "#aqua-program-opencode"
      words = "OpenCode did not answer CYFR's check: Free usage limit reached"
      earlier = %{at: DateTime.utc_now(), ready: false, reason: words}
      key = Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, :checked)
      :ok = Arca.Cache.put(key, earlier, :timer.hours(1))
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      assert has_element?(view, program <> ~s( [data-test="row-said"]), words)

      check!(view)
      hello!(fake, row)
      {_session, %{"id" => _id}} = sent!("check")
      settled(fn -> has_element?(view, program, "Checking…") end, "the check out")
      assert %{check: {holder, monitor}} = Opus.Brain.watch(ctx, row.id, row.epoch)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^holder, :killed}, 5_000

      look!(view)
      said = program <> ~s( [data-test="row-said"])
      settled(fn -> has_element?(view, said, "Check failed") end, "the killed check")
      refute has_element?(view, program <> ~s( [data-test="row-said"]), words)
      refute has_element?(view, program <> ~s( [data-test="program-state"]), words)
      # Its room stays, unseen and unread.
      assert has_element?(view, program <> ~s( [data-test="row-held"][aria-hidden="true"]), words)
      Cyfr.Test.Sandbox.end_views()
    end

    # A failing check retried to success: the row and Set up's sheet keep
    # the room of the reason they showed, unseen and unread, for as long as
    # the page stands, so nothing under them moves up as the answer comes.
    test "a failing check retried to success keeps the room of its reason, on the row and in Set up",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      actor = Sanctum.Context.actor(ctx)
      program = "#aqua-program-opencode"
      check = "#set-up-window #set-up-check"

      words =
        "OpenCode did not answer CYFR's check: > build · big-pickle Error: Free usage limit " <>
          "reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models."

      earlier = %{at: DateTime.utc_now(), ready: false, reason: words}
      key = Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, :checked)
      :ok = Arca.Cache.put(key, earlier, :timer.hours(1))
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      assert has_element?(view, program <> ~s( [data-test="row-said"]), words)

      render_click(view, "set_up", %{"program" => "opencode", "start" => "check"})

      ready = fn -> has_element?(view, check <> ~s( [data-test="set-up-answered"])) end

      drives!(fake, row, ready, %{
        "check" => &%{"t" => "ready", "id" => &1["id"]},
        "status" => &answered("status", &1["id"], listing(), row),
        "models" => &listed(&1["id"], listing(), row)
      })

      held = ~s([data-test="row-held"][aria-hidden="true"].invisible)
      refute has_element?(view, program <> ~s( [data-test="row-said"]))
      assert has_element?(view, program <> " " <> held, words)
      # Its one button is its check again, in the place it had.
      assert has_element?(view, program <> ~s{ [data-test="check"]:not([disabled])}, "Check")
      refute has_element?(view, check <> ~s( [data-test="set-up-said"]))

      assert has_element?(
               view,
               check <> ~s( [data-test="set-up-held"][aria-hidden="true"].invisible),
               words
             )

      Cyfr.Test.Sandbox.end_views()
    end

    # An ask starting or ending changes no height in Set up's window: step
    # 1's Install, offered while nothing says the program is there, stands
    # disabled while it is asked, the window saying Checking… and nothing of
    # the install, and is offered again when no answer comes.
    test "through an ask that is not answered Set up's step 1 keeps its Install, disabled", %{
      conn: conn,
      ctx: ctx
    } do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      step = "#set-up-window #set-up-install"
      install = step <> ~s( button[data-test="set-up-install"])
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, :missing}])

      render_click(view, "set_up", %{"program" => "opencode"})
      assert has_element?(view, install <> ":not([disabled])", "Install")

      render_click(view, "ask_program", %{"program" => "opencode"})
      assert has_element?(view, step <> ~s( [data-test="set-up-state"]), "Checking…")
      assert has_element?(view, install <> "[disabled]", "Install")
      refute has_element?(view, step <> ~s( [data-test="set-up-said"]))
      refute has_element?(view, step, "Installed on your CYFR")

      loaded!(view, fake, [{row, {:refused, "OpenCode did not start."}}])
      assert has_element?(view, install <> ":not([disabled])", "Install")
      refute has_element?(view, step <> ~s( [data-test="set-up-held"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # An answer that says the program is installed leaves step 1 the room of
    # the Install it offered and the sentence it said, unseen, unread and out
    # of reach, while the window stands; opened again, it holds no room it
    # never showed.
    test "an answer keeps the room of what Set up's step 1 showed while the window stands",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      step = "#set-up-window #set-up-install"
      held = step <> ~s( [data-test="set-up-held"][aria-hidden="true"].invisible)
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, :missing}])

      render_click(view, "set_up", %{"program" => "opencode"})
      render_click(view, "ask_program", %{"program" => "opencode"})
      loaded!(view, fake, [{row, listing()}])

      assert has_element?(view, step <> "[data-done=true]")
      assert has_element?(view, step <> " p:not(.invisible)", "Installed on your CYFR")
      assert has_element?(view, held <> " button[disabled]", "Install")
      assert has_element?(view, held, "CYFR installs OpenCode")
      refute has_element?(view, step <> ~s( button[data-test="set-up-install"]))

      # The footer's button says Done once it answered a check, and keeps the
      # room of what it said.
      close = ~s(#set-up-window [data-test="set-up-close"])
      assert has_element?(view, close <> " span:not(.invisible)", "Close, finish later")
      view |> element(~s(#set-up-window [data-test="set-up-check"])) |> render_click()

      drives!(
        fake,
        row,
        fn -> has_element?(view, ~s(#set-up-check[data-done="true"])) and idle?(view) end,
        %{"check" => &%{"t" => "ready", "id" => &1["id"]}}
      )

      assert has_element?(
               view,
               close <> ~s( [aria-hidden="true"].invisible),
               "Close, finish later"
             )

      view
      |> element(~s(#set-up-window button[phx-click="close"][aria-label="Close"]))
      |> render_click()

      render_click(view, "set_up", %{"program" => "opencode"})
      assert has_element?(view, step, "Installed on your CYFR")
      refute has_element?(view, step <> ~s( [data-test="set-up-held"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # How long a check gives Aqua's program is true at rest, so the line
    # stands on Aqua's card with no check out, and a check adds no line.
    test "Aqua's card says how long a check gives its program with no check out", %{
      conn: conn,
      ctx: ctx
    } do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      line = ~s(#aqua-card-aqua [data-test="check-takes"])
      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, @pill, "Ready") and idle?(view) end)
      assert words(view, line) == ["A check of OpenCode takes up to 90 seconds."]

      check!(view)
      assert has_element?(view, @pill, "Checking…")
      assert words(view, line) == ["A check of OpenCode takes up to 90 seconds."]

      drives!(fake, row, fn -> has_element?(view, @pill, "Ready") and idle?(view) end, %{
        "check" => &%{"t" => "ready", "id" => &1["id"]},
        "status" => &answered("status", &1["id"], listing(), row),
        "models" => &listed(&1["id"], listing(), row)
      })

      assert words(view, line) == ["A check of OpenCode takes up to 90 seconds."]
      Cyfr.Test.Sandbox.end_views()
    end

    # A program that could not be asked offers its member Refresh. While
    # a check is out the button that stood stands, disabled, and no other
    # appears; why it was not asked, an earlier failure's words, is seen
    # nowhere, its room kept; and a press that arrives all the same asks
    # nothing.
    test "a check hides why a program was not asked and keeps the Refresh that stood, disabled",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      stands!(ctx, row, account: :signed_in, version: "1.2.3")
      card = "#aqua-card-claude-code"
      program = "#aqua-program-claude-code"
      reason = program <> ~s( [data-test="row-said"])
      ScriptedBackends.refuse_once(fake, "open", "capacity")
      {view, _html} = mount_athanor(conn, "/aqua")

      settled(
        fn -> has_element?(view, card, "Refresh") and has_element?(view, reason) end,
        "the ask not begun"
      )

      [earlier] = texts(view, reason)
      assert shows?(view, card, earlier)

      check!(view)
      hello!(fake, row)
      {_session, %{"id" => id}} = sent!("check")

      try do
        settled(fn -> has_element?(view, program <> ~s([data-state="checking"])) end, "the check")
        refute shows?(view, program, earlier)
        refute shows?(view, card, earlier)
        assert has_element?(view, program <> ~s( [data-test="row-held"]), earlier)
        assert has_element?(view, card <> ~s( [data-test="line-held"]), earlier)

        assert has_element?(
                 view,
                 card <> ~s{ [data-test="refresh-held"][disabled]:not(.invisible)},
                 "Refresh"
               )

        refute has_element?(view, card <> ~s( [data-test="check-failed-again"]))
        assert idle?(view)

        view
        |> with_target("#aqua-agents")
        |> render_click("ask_again", %{"program" => "claude-code"})

        assert idle?(view)
      after
        say(fake, row, %{"t" => "refused", "id" => id, "reason" => "Stopped here."})
      end

      # How it stands is still not said, whatever the check answered.
      settled(fn -> shows?(view, program, earlier) end, "the check's end")
      view |> element(card <> ~s( [data-test="refresh"]), "Refresh") |> render_click()
      lists!(fake, row, fn -> shows?(view, program, "Stopped here.") and idle?(view) end)
      Cyfr.Test.Sandbox.end_views()
    end

    # The card's Check and its event read one word of whether a check
    # is out, the owner's: a press that arrives before the page has seen the
    # owner's check changes nothing and starts no other.
    test "a Check that arrives while only the owner knows of a check changes nothing",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, @pill, "Ready") and idle?(view) end)
      socket = :sys.get_state(view.pid).socket
      assert socket.assigns.checking == %{}

      check!(view)
      hello!(fake, row)
      {_session, %{"id" => id}} = sent!("check")
      assert Opus.Brain.known(ctx, row.id, row.epoch).checking

      assert {:noreply, ^socket} =
               PrismWeb.AquaLive.handle_event("check_program", drawn(view, "opencode"), socket)

      say(fake, row, %{"t" => "ready", "id" => id})
      settled(fn -> has_element?(view, @pill, "Ready") end, "the check's end")
      Cyfr.Test.Sandbox.end_views()
    end

    # Install and Check of Set up's window are disabled while a check is
    # out; an event that arrives all the same changes nothing, asks for no
    # row and calls nothing.
    for {event, facts} <- [
          {"install", %{row: :ready, checking: true}},
          {"install", %{row: :program_missing, checking: true}},
          {"install", %{row: :program_missing, installing: true}},
          {"install", %{row: :ready, installed: true}},
          {"check", %{row: :ready, checking: true}}
        ] do
      test "Set up's #{event} that arrives while it is disabled changes nothing: #{inspect(facts)}" do
        {:ok, socket} =
          PrismWeb.SetUpComponent.mount(%Phoenix.LiveView.Socket{private: %{live_temp: %{}}})

        program = Opus.Programs.Definition.brain("opencode")
        assigns = %{id: "set-up", program: program, facts: unquote(Macro.escape(facts))}
        {:ok, socket} = PrismWeb.SetUpComponent.update(assigns, socket)

        assert {:noreply, ^socket} =
                 PrismWeb.SetUpComponent.handle_event(unquote(event), %{}, socket)

        refute_received _anything
      end
    end

    # The pill's width is its widest word's: every word it can say stands in
    # its one cell, unseen and unread but the one it says, and the header's
    # controls are the same elements, in the same order, before, while and
    # after a check is out.
    test "the pill's cell holds every word it can say, and a check changes none of the header",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, @pill, "Ready") and idle?(view) end)

      all =
        ~w(Ready Checking… Installing…) ++
          ["Install failed", "Not installed", "Not checked", "Check failed", "No answer"] ++
          ["Needs sign-in", "Not ready", "Not set up"] ++
          ["Cannot run", "Needs an update", "Cannot tell its version"]

      cell = fn view ->
        view |> element(~s([data-test="aqua-pill-cell"])) |> render() |> LazyHTML.from_fragment()
      end

      said = fn view ->
        view |> cell.() |> LazyHTML.query("#aqua-pill") |> LazyHTML.text() |> String.trim()
      end

      held = fn view ->
        view
        |> cell.()
        |> LazyHTML.query(~s([data-test="aqua-state-held"][aria-hidden="true"].invisible))
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
      end

      # The header's elements, each by its tag, id, test name and classes,
      # the pill's colour aside.
      header = fn view ->
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#aqua-page > div:first-child, #aqua-page > div:first-child *")
        |> Enum.map(fn node ->
          [tag] = LazyHTML.tag(node)

          classes =
            node
            |> LazyHTML.attribute("class")
            |> List.first("")
            |> String.split()
            |> Enum.reject(&String.contains?(&1, ["status-success", "surface-overlay", "text-"]))

          {tag, LazyHTML.attribute(node, "id"), LazyHTML.attribute(node, "data-test"), classes}
        end)
      end

      assert Enum.sort([said.(view) | held.(view)]) == Enum.sort(all)
      before = header.(view)

      check!(view)
      assert said.(view) == "Checking…"
      assert Enum.sort([said.(view) | held.(view)]) == Enum.sort(all)
      assert header.(view) == before

      drives!(fake, row, fn -> has_element?(view, @pill, "Check failed") and idle?(view) end, %{
        "check" => &%{"t" => "refused", "id" => &1["id"], "reason" => "No room."},
        "models" => &listed(&1["id"], listing(), row)
      })

      assert Enum.sort([said.(view) | held.(view)]) == Enum.sort(all)
      assert header.(view) == before
      # Ask Aqua keeps its place, and a failed check does not turn it off:
      # a turn is asked of the program whatever its check said.
      assert has_element?(view, "#aqua-ask:not([disabled])", "Ask Aqua")
      Cyfr.Test.Sandbox.end_views()
    end

    # What is connected and the opener of the list keep one layout whatever
    # the words are: on a phone the words take the whole line, so the opener
    # stands under them before, while and after its program is asked.
    test "the connected line lays out the same whether nothing is ready, one is checked or one is connected",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      line = ~s(#aqua-connections [data-test="connected"])
      {view, _html} = mount_athanor(conn, "/aqua")
      nothing = "Nothing here is ready to run on right now."

      lists!(
        fake,
        row,
        fn -> has_element?(view, line, nothing) and idle?(view) end,
        {:refused, "Not here."}
      )

      layout = fn ->
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#{line}, #{line} > *")
        |> Enum.map(&{LazyHTML.tag(&1), LazyHTML.attribute(&1, "class")})
      end

      before = layout.()
      assert [_line, {["p"], [words]}, {["button"], _class}] = before
      assert ["basis-full", "sm:basis-auto"] -- String.split(words) == []

      view |> element(~s(#aqua-card-aqua [data-test="refresh"])) |> render_click()
      assert has_element?(view, line, "OpenCode is being checked.")
      assert layout.() == before

      drives!(fake, row, fn -> has_element?(view, @pill, "Ready") and idle?(view) end, %{
        "status" => &answered("status", &1["id"], listing(), row),
        "models" => &listed(&1["id"], listing(), row)
      })

      assert has_element?(view, line, "OpenCode connected")
      assert layout.() == before
      Cyfr.Test.Sandbox.end_views()
    end

    # Aqua's card says why its program last did not answer, when, and Check
    # While the next check is out, Check stands where it stood,
    # disabled, and the reason keeps its room, unseen and unread; when the
    # check passes, the room stays while the page stands.
    test "Aqua's card keeps the room of its reason and its Check through a check", %{
      conn: conn,
      ctx: ctx
    } do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      card = "#aqua-card-aqua"
      words = "OpenCode did not answer CYFR's check: Free usage limit reached"
      held = card <> ~s( [data-test="line-held"][aria-hidden="true"].invisible)
      again = card <> ~s( [data-test="check-failed-again"])
      kept = card <> ~s( [data-test="check-failed-again-held"])
      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, @pill, "Ready") and idle?(view) end)
      check!(view)

      drives!(fake, row, fn -> has_element?(view, @pill, "Check failed") and idle?(view) end, %{
        "check" => &%{"t" => "refused", "id" => &1["id"], "reason" => words},
        "models" => &listed(&1["id"], listing(), row)
      })

      assert words(view, card <> ~s( [data-test="program-why"])) == [words]
      assert has_element?(view, again <> ":not([disabled])", "Check")
      # The time beside it keeps its room as it was, whatever check is known.
      time = fn -> view |> element(card <> " time") |> render() end
      checked = time.()

      view |> element(again) |> render_click()
      assert has_element?(view, @pill, "Checking…")
      refute has_element?(view, card <> ~s( [data-test="program-why"]))
      assert has_element?(view, held, words)
      assert has_element?(view, kept <> "[disabled]:not(.invisible)", "Check")
      hello!(fake, row)
      {_session, %{"id" => id}} = sent!("check")
      settled(fn -> Opus.Brain.known(ctx, row.id, row.epoch).checked.reason == nil end, "begun")
      assert time.() == checked
      say(fake, row, %{"t" => "ready", "id" => id})

      drives!(fake, row, fn -> has_element?(view, @pill, "Ready") and idle?(view) end, %{
        "check" => &%{"t" => "ready", "id" => &1["id"]},
        "status" => &answered("status", &1["id"], listing(), row),
        "models" => &listed(&1["id"], listing(), row)
      })

      refute has_element?(view, card <> ~s( [data-test="program-why"]))
      assert has_element?(view, held, words)
      assert has_element?(view, kept <> ~s([disabled].invisible[aria-hidden="true"]))

      # Nothing stood as the next check began, so nothing appears for it.
      check!(view)
      assert has_element?(view, @pill, "Checking…")
      assert has_element?(view, kept <> ~s([disabled].invisible[aria-hidden="true"]))

      drives!(fake, row, fn -> has_element?(view, @pill, "Ready") and idle?(view) end, %{
        "check" => &%{"t" => "ready", "id" => &1["id"]},
        "status" => &answered("status", &1["id"], listing(), row),
        "models" => &listed(&1["id"], listing(), row)
      })

      Cyfr.Test.Sandbox.end_views()
    end

    # LiveView blurs a focused select whose copy on the page differs from
    # its render, which closes a list the person opened, and the page marks
    # the option it shows: so each of the form's selects marks the one it
    # shows, the placeholder while nothing is chosen.
    test "New crew member's selects each mark the one option they show, chosen or not",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      new = "#aqua-new-member"
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      new_member!(view, new)

      selected = fn name ->
        view
        |> element(new <> ~s( select[name="#{name}"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("option[selected]")
        |> Enum.map(&(LazyHTML.attribute(&1, "value") |> List.first()))
      end

      assert selected.("brain") == [""]
      assert selected.("model") == [""]

      view |> form(new, %{"name" => "Scout", "brain" => "program:opencode"}) |> render_change()
      assert selected.("brain") == ["program:opencode"]
      assert length(selected.("model")) == 1
      lists!(fake, row, fn -> idle?(view) end)
      assert selected.("brain") == ["program:opencode"]
      assert selected.("model") == [""]
      Cyfr.Test.Sandbox.end_views()
    end

    # What a program not there answered goes with a good install, and no page
    # keeps it.
    test "what a program said before it was there goes once its install ended well",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      program = "#aqua-program-opencode"
      {view, _html} = mount_athanor(conn, "/aqua")

      # Its driver finds it missing from its folder, and the row says Not
      # installed, offering Install: no install was tried, so none failed.
      drives!(fake, row, fn -> has_element?(view, program, "Not installed") end, %{
        "status" => &gone(&1["id"])
      })

      assert has_element?(view, program <> ~s( [data-test="install"]), "Install")
      refute has_element?(view, program <> ~s( [data-test="install"]), "Install again")
      refute has_element?(view, program, "Install failed")
      assert texts(view, program <> ~s( [data-test="row-said"])) == []

      render_click(view, "set_up", %{"program" => "opencode"})
      view |> element(~s([data-test="set-up-install"])) |> render_click()

      view
      |> element(~s(#set-up-window button[phx-click="close"][aria-label="Close"]))
      |> render_click()

      settled(fn -> has_element?(view, program, "Installing…") end, "the install")
      assert texts(view, program <> ~s( [data-test="row-said"])) == []

      drives!(
        fake,
        row,
        fn -> has_element?(view, program, "No sign-in needed") and idle?(view) end,
        %{
          "update" =>
            &%{"t" => "updated", "id" => &1["id"], "change" => "installed", "after" => "1.18.2"},
          "status" => &answered("status", &1["id"], listing(), row),
          "models" => &listed(&1["id"], listing(), row)
        }
      )

      refute has_element?(view, program, "Not installed")
      Cyfr.Test.Sandbox.end_views()
    end

    # The free limit is one model's: the check asks the program's default,
    # and the others it lists may answer, so step 2 offers those.
    test "a program whose check alone failed is offered in step 2 with the other models it lists",
         %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      fake = backends!()
      row = brain_row!(ctx, "opencode")
      said = "OpenCode did not answer CYFR's check: Free usage limit reached."
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      check!(view)
      checked!(view, fake, row, %{"t" => "refused", "reason" => said})

      settled(fn -> has_element?(view, ~s([data-test="default-down"]), said) end, "its words")
      assert words(view, "#aqua-run-on-press") == ["Run Aqua on OpenCode"]

      # None is chosen for the person: the one that failed may be among them.
      assert choices(view, "#aqua-run-on-model[required] option") ==
               [{"", "Choose a model"} | Enum.map(listing(), &{&1["id"], &1["name"]})]

      # The first model picked stands as the page draws itself again.
      picked = %{"model" => "opus", "_target" => ["model"]}

      view
      |> element("#aqua-run-on")
      |> render_change(Map.put(picked, "brain", "program:opencode"))

      assert has_element?(view, ~s(#aqua-run-on-model option[value="opus"][selected]))

      run_on!(view, %{"model" => "opus"})
      settled(fn -> has_element?(view, @pill, "Ready") end, "ready on the model chosen")
      Cyfr.Test.Sandbox.end_views()
    end

    # Set up's other way leads to the key rows, whose list the address opens.
    test "Use an API key instead goes to the key rows", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      render_click(view, "set_up", %{"program" => "opencode"})
      view |> element(~s(#set-up-window [data-test="set-up-key"])) |> render_click()
      {to, _flash} = assert_redirect(view)
      assert to =~ ~r{/aqua#aqua-keys$}
    end

    # Nothing is known of a program after CYFR started: a model in use is
    # called by the name its list gives it on that visit as on every other.
    test "a model in use is called by its name from the first visit", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      put = %{"action" => "update", "name" => "opencode", "model" => "opus"}
      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, put)
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      assert words(view, "#aqua-card-opencode [data-test=runs-on]") == ["OpenCode · Opus"]
      Cyfr.Test.Sandbox.end_views()
    end

    # A check speaks of the model it asked and of no other: pressed on the
    # page, that is the one Aqua is on.
    test "a check asks the model Aqua is on, and one of another model leaves Aqua ready",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      put = %{"action" => "update", "name" => "opencode", "model" => "opus"}
      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, put)
      said = "OpenCode did not answer CYFR's check: Free usage limit reached."
      program = "#aqua-program-opencode"
      key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), row.id, row.epoch, :checked)
      failed = %{at: DateTime.utc_now(), ready: false, reason: said, model: nil}
      :ok = Arca.Cache.put(key, failed, 600_000)

      # The program's default failed; Aqua is on another model.
      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, program, "Check failed") and idle?(view) end)

      assert texts(view, program <> ~s( [data-test="row-said"])) == [
               "Check failed just now (Default model): " <> said
             ]

      assert has_element?(view, @pill, "Ready")
      assert has_element?(view, "#aqua-ask")
      assert has_element?(view, "#aqua-connections", "OpenCode connected")
      assert texts(view, ~s([data-test="program-why"])) == []

      # Pressed now, the check asks Aqua's model, and its failure is Aqua's.
      check!(view)
      hello!(fake, row)
      {_session, %{"id" => id, "model" => "opus"}} = sent!("check")
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => said})
      settled(fn -> has_element?(view, @pill, "Check failed") end, "Aqua's own model failed")

      # Its result names that model, and so it does once Aqua is on another.
      result = ["Check failed just now (Opus): " <> said]
      drives!(fake, row, fn -> idle?(view) end, %{})
      assert texts(view, program <> ~s( [data-test="row-said"])) == result
      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{put | "model" => "haiku"})
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      assert has_element?(view, @pill, "Ready")
      assert texts(view, program <> ~s( [data-test="row-said"])) == result
      render_click(view, "set_up", %{"program" => "opencode"})
      assert has_element?(view, ~s(#set-up-check [data-test="set-up-said"]), hd(result))
      Cyfr.Test.Sandbox.end_views()
    end

    # A member that is turned off is checked on its own model as any other.
    test "Check on a member that is turned off asks that member's model",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      member = %{"name" => "letters", "program" => "opencode", "model" => "haiku"}

      for args <- [
            Map.put(member, "action", "create"),
            %{"action" => "update", "name" => "letters", "disabled" => true}
          ],
          do: {:ok, _} = Cyfr.Test.AquaTool.call(ctx, args)

      key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), row.id, row.epoch, :checked)
      failed = %{at: DateTime.utc_now(), ready: false, reason: "No.", model: "haiku"}
      :ok = Arca.Cache.put(key, failed, :timer.minutes(10))
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      view |> element(~s(#aqua-card-letters [data-test="check-failed-again"])) |> render_click()
      hello!(fake, row)
      {_session, %{"id" => id} = asked} = sent!("check")
      assert asked["model"] == "haiku"
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => "No."})
      drives!(fake, row, fn -> idle?(view) and not checking?(view) end, %{})
      Cyfr.Test.Sandbox.end_views()
    end

    # A result it answered names its model too, by its own word where the
    # program's list has no name for it.
    test "a check that was answered says when, and by which model", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), row.id, row.epoch, :checked)
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])

      for {model, name} <- [{"haiku", "Haiku"}, {nil, "Default model"}, {"gone-1", "gone-1"}] do
        ready = %{at: DateTime.utc_now(), ready: true, reason: nil, model: model}
        :ok = Arca.Cache.put(key, ready, 600_000)
        {view, _html} = mount_athanor(conn, "/aqua")
        loaded!(view, fake, [{row, listing()}])
        render_click(view, "set_up", %{"program" => "opencode"})
        assert words(view, "#set-up-check") |> hd() =~ "Answered just now (#{name})"
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # Cursor is met nowhere but in its own terminal, which is said wherever a
    # program is chosen.
    test "Aqua's own choice among programs says where Cursor is available",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      rows = for name <- ["claude-code", "opencode"], do: {brain_row!(ctx, name), listing()}
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, rows)
      assert has_element?(view, "#aqua-run-on-brain")
      says = "Cursor is available only in its own terminal on the Programs page."
      assert has_element?(view, "#aqua-run-on", says)
      Cyfr.Test.Sandbox.end_views()
    end

    test "each place a program is chosen says where Cursor is available", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      says = "Cursor is available only in its own terminal on the Programs page."
      assert has_element?(view, "#aqua-programs", says)
      view |> element("#aqua-new-member-open") |> render_click()
      assert has_element?(view, "#aqua-new-member", says)
      Cyfr.Test.Sandbox.end_views()
    end

    test "a row of a program's name on another driver is not that program", %{
      conn: conn,
      ctx: ctx
    } do
      _fake = backends!()
      _row = program_row!(ctx, "claude-code", Opus.Programs.Definition.brain("opencode").command)
      {view, _html} = mount_athanor(conn, "/aqua")
      program = "#aqua-program-claude-code"

      settled(
        fn ->
          has_element?(view, program, "Its row on the Programs page runs another program")
        end,
        "the row to say it is not Claude Code"
      )

      refute has_element?(view, "#aqua-connections", "Claude Code connected")
      Cyfr.Test.Sandbox.end_views()
    end

    # Without what its driver needs, a program is asked how it stands and
    # nothing else: no list, no check and no session of it.
    test "Aqua's program that needs an update has Update as its one next step and is asked no list",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      program = "#aqua-program-claude-code"
      state = program <> ~s( [data-test="program-state"])
      needs = %{"program" => "outdated", "version" => "2.1.353", "account" => nil}

      own =
        "In Programs, change the command to cyfr-claude-code claude, then choose Update."

      for {offers, buttons, said} <- [{["update"], ["Update"], []}, {[], [], [own]}] do
        {view, _html} = mount_athanor(conn, "/aqua")

        # A list or a check asked would have no answer here, and fail this.
        drives!(
          fake,
          row,
          fn -> has_element?(view, state, "Needs an update") and idle?(view) end,
          %{"status" => &status(&1["id"], Map.put(needs, "offers", offers))}
        )

        assert words(view, program <> " button") == buttons
        assert words(view, program <> ~s( [data-test="row-said"])) == said
        Cyfr.Test.Sandbox.end_views()
        :ok = Opus.Brain.forget_known(ctx.instance, ctx.athanor_id, row.id)
      end
    end

    # A press asks the row it was drawn for: another made under its name
    # since is sent no message, which the person never chose to spend.
    for {from, button} <- [
          {"Aqua's line", ~s(#aqua-card-aqua [data-test="check-failed-again"])},
          {"Set up's window", ~s(#set-up-window [data-test="set-up-check"])},
          {"its row", ~s(#aqua-program-opencode [data-test="check"])}
        ] do
      @tag button: button
      test "Check from #{from}, of a row replaced since the page drew it, is refused and sends nothing",
           %{conn: conn, ctx: ctx, button: button} do
        fake = backends!()
        row = aqua_on_opencode!(ctx)
        actor = Sanctum.Context.actor(ctx)
        key = Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, :checked)
        failed = %{at: DateTime.utc_now(), ready: false, reason: "No.", model: nil}
        :ok = Arca.Cache.put(key, failed, 600_000)
        {view, _html} = mount_athanor(conn, "/aqua")
        lists!(fake, row, fn -> has_element?(view, @pill, "Check failed") and idle?(view) end)
        render_click(view, "set_up", %{"program" => "opencode"})
        drawn = drawn(view, "opencode")
        named = ~s([phx-value-id="#{drawn["id"]}"][phx-value-epoch="#{drawn["epoch"]}"])
        assert has_element?(view, button <> named)

        {:ok, _gone} =
          Arca.ProgramStorage.delete(actor, row.name, %{id: row.id, epoch: row.epoch})

        new = brain_row!(ctx, "opencode")

        # What that button sent, whatever the page has drawn since.
        case button do
          "#set-up-window" <> _in_the_window ->
            view |> with_target("#set-up") |> render_click("check", drawn)

          "#aqua-card" <> _on_the_page ->
            render_click(view, "check_program", drawn)

          "#aqua-program" <> _on_its_row ->
            view |> element(~s(#set-up-window [data-test="set-up-close"])) |> render_click()
            render_click(view, "set_up", Map.put(drawn, "start", "check"))
        end

        refused = "This program changed since this page showed it, so open the page again."
        settled(fn -> render(view) =~ refused end, "the refusal")
        assert Cyfr.Test.ScriptedBackends.sessions(fake, new.id) == %{}
        assert Opus.Brain.known(ctx, new.id, new.epoch).checked == nil
        Cyfr.Test.Sandbox.end_views()
      end
    end

    # The row left the standing list, taken off or turned off, before the
    # press arrived: the button was drawn all the same, so it is answered.
    for left <- ["was taken off", "was turned off"] do
      test "Check of a program that #{left} says so and sends nothing", %{conn: conn, ctx: ctx} do
        fake = backends!()
        row = aqua_on_opencode!(ctx)
        actor = Sanctum.Context.actor(ctx)
        key = Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, :checked)
        failed = %{at: DateTime.utc_now(), ready: false, reason: "No.", model: nil}
        :ok = Arca.Cache.put(key, failed, 600_000)
        {view, _html} = mount_athanor(conn, "/aqua")
        lists!(fake, row, fn -> has_element?(view, @pill, "Check failed") and idle?(view) end)
        button = ~s(#aqua-card-aqua [data-test="check-failed-again"])
        press = drawn_press(view, button)

        {:ok, _} =
          case unquote(left) do
            "was taken off" ->
              Arca.ProgramStorage.delete(actor, row.name, %{id: row.id, epoch: row.epoch})

            "was turned off" ->
              Arca.ProgramStorage.set_enabled(actor, row.name, false)
          end

        notice = Cyfr.Bus.ProgramRows.new(actor, :changed)
        :ok = Cyfr.Bus.broadcast(actor, Cyfr.Bus.program_rows(actor), notice)
        settled(fn -> not has_element?(view, button) end, "the row gone from the list")
        press.()
        refused = "This program changed since this page showed it, so open the page again."
        settled(fn -> render(view) =~ refused end, "the refusal")
        Cyfr.Test.Sandbox.end_views()
      end
    end

    # A page may lose the word that ends its wait, as one whose person could
    # not be confirmed in that second does (`CyfrWeb.ContextGuard`). It looks
    # at what it waits for by itself, and says what is known by then.
    test "a page that lost a program's answer says how it stands at its next look",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      program = "#aqua-program-opencode"
      said = "OpenCode did not answer CYFR's check: quota exhausted"
      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, program, "Checking…") end, "the ask")

      deaf!(view, fn ->
        lists!(fake, row, fn -> Opus.Brain.known(ctx, row.id, row.epoch).account != nil end)
      end)

      refute idle?(view)
      look!(view)

      lists!(fake, row, fn -> has_element?(view, program, "No sign-in needed") and idle?(view) end)

      check!(view)

      deaf!(view, fn ->
        drives!(
          fake,
          row,
          fn -> match?(%{reason: ^said}, Opus.Brain.known(ctx, row.id, row.epoch).checked) end,
          %{"check" => &%{"t" => "refused", "id" => &1["id"], "reason" => said}}
        )
      end)

      assert has_element?(view, program, "Checking…")
      look!(view)

      settled(
        fn ->
          texts(view, program <> ~s( [data-test="row-said"])) == [
            "Check failed just now (Default model): " <> said
          ]
        end,
        "the check"
      )

      assert has_element?(view, program, "Check failed")
      assert idle?(view)
      Cyfr.Test.Sandbox.end_views()
    end

    test "Set up's window says how a check ended though its call's answer was lost",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      render_click(view, "set_up", %{"program" => "opencode"})
      view |> element(~s([data-test="set-up-check"])) |> render_click()
      [task] = linked_tasks(view)
      task_end = Process.monitor(task)
      hello!(fake, row)
      {_session, %{"id" => id}} = sent!("check")
      assert has_element?(view, "#set-up-check", "Checking…")

      :ok = :sys.suspend(view.pid)

      try do
        say(fake, row, %{"t" => "ready", "id" => id})
        assert_receive {:DOWN, ^task_end, :process, ^task, :normal}, 5_000

        reviewer = self()

        :sys.replace_state(view.pid, fn state ->
          receive do
            {:phoenix, :async_result, {:start, {_ref, _cid, :check, _result}}} ->
              send(reviewer, :aqua_review_dropped)
          after
            0 -> :ok
          end

          state
        end)

        assert_receive :aqua_review_dropped
      after
        :ok = :sys.resume(view.pid)
      end

      assert %{ready: true} = Opus.Brain.known(ctx, row.id, row.epoch).checked
      look!(view)
      render(view)
      refute has_element?(view, "#set-up-check", "Checking…")
    end

    test "a check pressed on one screen disables Check on another screen already open",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      {first, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> idle?(first) end, listing())
      {second, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> idle?(second) end, listing())
      render_click(first, "set_up", %{"program" => "opencode"})
      render_click(second, "set_up", %{"program" => "opencode"})
      check = ~s([data-test="set-up-check"])
      assert has_element?(second, check <> ":not([disabled])", "Check")

      first |> element(~s([data-test="set-up-check"])) |> render_click()
      hello!(fake, row)
      {_session, %{"id" => id}} = sent!("check")

      try do
        settled(
          fn -> has_element?(second, check <> "[disabled]", "Check") end,
          "the other screen"
        )
      after
        say(fake, row, %{"t" => "ready", "id" => id})
      end
    end

    test "a check whose holder is killed is told as not answered, never as the check before, and the next check starts",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> idle?(view) end)
      check!(view)
      checked!(view, fake, row, %{"t" => "ready"})
      before = Opus.Brain.known(ctx, row.id, row.epoch).checked
      assert %{ready: true} = before

      check!(view)
      hello!(fake, row)
      {_session, %{"id" => _id}} = sent!("check")
      program = "#aqua-program-opencode"
      # A screen opened while it is out watches it.
      {watcher, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(watcher, program, "Checking…") end, "the check out")
      assert %{check: {holder, monitor}} = Opus.Brain.watch(ctx, row.id, row.epoch)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^holder, :killed}, 5_000

      assert %{ready: false, reason: nil} = Opus.Brain.known(ctx, row.id, row.epoch).checked

      for page <- [view, watcher] do
        look!(page)
        settled(fn -> has_element?(page, program, "Check failed") end, "the killed check")
      end

      check!(view)

      drives!(
        fake,
        row,
        fn ->
          has_element?(view, program, "No sign-in needed") and idle?(view) and idle?(watcher)
        end,
        %{
          "check" => &%{"t" => "ready", "id" => &1["id"]},
          "status" => &answered("status", &1["id"], listing(), row),
          "models" => &listed(&1["id"], listing(), row)
        }
      )

      Cyfr.Test.Sandbox.end_views()
    end

    # A wait's bound runs from when it began, whatever the page did before.
    test "a page looks at a wait 90 seconds after the wait began", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> idle?(view) end)

      session = :trace.session_create(:aqua_look, self(), [])
      on_exit(fn -> :trace.session_destroy(session) end)
      :trace.process(session, view.pid, true, [:call])
      :trace.function(session, {:erlang, :send_after, :_}, true, [])
      check!(view)
      page = view.pid

      assert_receive {:trace, ^page, :call,
                      {:erlang, :send_after, [90_000, ^page, {:look, {run, _monitor}} | _]}},
                     2_000

      assert %{checking: %{"opencode" => {:run, {^run, _}, _since}}} =
               :sys.get_state(page).socket.assigns

      checked!(view, fake, row, %{"t" => "ready"})
      Cyfr.Test.Sandbox.end_views()
    end

    test "an install refused on one screen is no more said once another screen installed it well",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      {first, _html} = mount_athanor(conn, "/aqua")
      loaded!(first, fake, [{row, :missing}])
      render_click(first, "set_up", %{"program" => "claude-code"})
      first |> element(~s([data-test="set-up-install"])) |> render_click()
      hello!(fake, row)
      {_session, %{"id" => id}} = sent!("update")
      close = ~s(#set-up-window button[phx-click="close"][aria-label="Close"])
      first |> element(close) |> render_click()

      error = "review install refused"
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => error})
      program = "#aqua-program-claude-code"
      notice = program <> ~s( [data-test="row-said"])
      # A status follows, and the refusal stands beside what it says.
      lists!(fake, row, fn -> has_element?(first, notice, error) and idle?(first) end, :missing)

      {second, _html} = mount_athanor(conn, "/aqua")
      loaded!(second, fake, [{row, :missing}])
      render_click(second, "set_up", %{"program" => "claude-code"})
      second |> element(~s([data-test="set-up-install"])) |> render_click()

      drives!(fake, row, fn -> has_element?(first, program, "Needs sign-in") end, %{
        "update" =>
          &%{"t" => "updated", "id" => &1["id"], "change" => "installed", "after" => "2.1.339"},
        "status" => &answered("status", &1["id"], {:signed_out, @signed_out}, row),
        "models" => &listed(&1["id"], {:signed_out, @signed_out}, row)
      })

      refute has_element?(first, notice, error)
    end

    test "a listing whose answer the page lost is read from what the program last listed, asking nothing",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      offered = ~s(#aqua-run-on-model option[value="opus"])
      {view, _html} = mount_athanor(conn, "/aqua")

      # It said how it stands, and is asked for the models step 2 offers.
      listing? = fn ->
        match?(%{doing: {:list, "opencode"}}, :sys.get_state(view.pid).socket.assigns.out)
      end

      lists!(fake, row, listing?)

      deaf!(view, fn ->
        lists!(fake, row, fn -> Opus.Brain.known(ctx, row.id, row.epoch).listing != nil end)
      end)

      refute idle?(view)
      flush_sessions()
      look!(view)
      row_id = row.id
      refute_receive {:session, "open", %{"mode" => "run"}, %{server: ^row_id}}, 1_000
      settled(fn -> has_element?(view, offered) and idle?(view) end, "the cached listing")
    end

    # A CYFR that starts answers its pages before the service its programs
    # run on answers it: the question waits for the service, so a page left
    # open through the start says what the program answered by itself.
    test "a page open while the programs' service starts says how the program stands by itself",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      brain = "#aqua-program-opencode"
      ScriptedBackends.down(fake)
      {view, _html} = mount_athanor(conn, "/aqua")

      holder = fn ->
        Opus.Brain.whereis(ctx.instance, ctx.athanor_id, "status:#{row.id}:#{row.epoch}")
      end

      settled(fn -> is_pid(holder.()) end, "the question asked")
      # Refused at its first try, the question stays out for the next.
      asked = Process.monitor(holder.())
      refute_receive {:DOWN, ^asked, :process, _holder, _ended}, 1_500
      assert has_element?(view, brain, "Checking…")
      ScriptedBackends.up(fake)
      lists!(fake, row, fn -> has_element?(view, brain, "No sign-in needed") and idle?(view) end)
      Cyfr.Test.Sandbox.end_views()
    end

    # Whether a program is there is what the answer out will say, so Set up's
    # Install stands disabled before it, keeping its place.
    test "Set up offers Install only once the program asked is said not to be there",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      install = ~s([data-test="set-up-install"])
      offered = install <> ":not([disabled])"
      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, "#aqua-program-opencode", "Checking…") end, "the ask")
      render_click(view, "set_up", %{"program" => "opencode"})
      refresh = ~s([data-test="set-up-refresh"])
      assert has_element?(view, "#set-up-install", "Checking…")
      assert has_element?(view, refresh <> "[disabled]", "Refresh")
      refute has_element?(view, install)

      # One that did not say is not said to be missing: the free ask is all
      # there is to press.
      loaded!(view, fake, [{row, {:refused, "Not here."}}])
      refute has_element?(view, "#set-up-install", "Checking…")
      refute has_element?(view, install)
      view |> element("#set-up-install " <> refresh, "Refresh") |> render_click()

      loaded!(view, fake, [{row, :missing}])
      assert has_element?(view, offered, "Install")
      refute has_element?(view, refresh)
      Cyfr.Test.Sandbox.end_views()
    end

    # What asked while a status was out is served by it, answered or not: a
    # program that did not answer is asked at the next press.
    test "a program asked again while a status is out is served by that one, answered or not",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      state = "#aqua-program-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")
      hello!(fake, row)
      {_session, %{"id" => first}} = sent!("status")
      send(view.pid, {:set_up, :ask, "claude-code"})
      settled(fn -> :sys.get_state(view.pid).socket.assigns.waiting != [] end, "the second ask")
      say(fake, row, %{"t" => "refused", "id" => first, "reason" => "Not now."})
      settled(fn -> has_element?(view, state, "No answer") and idle?(view) end, "no answer")
      assert asks(fake, row) == 1

      view |> element(state <> ~s( [data-test="ask"])) |> render_click()
      hello!(fake, row)
      {_session, %{"id" => second}} = sent!("status")
      send(view.pid, {:set_up, :ask, "claude-code"})
      settled(fn -> :sys.get_state(view.pid).socket.assigns.waiting != [] end, "the third ask")
      say(fake, row, status(second, %{"account" => "signed_out"}))
      settled(fn -> has_element?(view, state, "Needs sign-in") end, "the answer")
      settled(fn -> idle?(view) end, "nothing more asked")
      Cyfr.Test.Sandbox.end_views()
    end

    # An ask that was not answered ends Checking… and says so, and Check
    # again asks it again and sends the program no message.
    test "a program that did not say how it stands says so, and Refresh asks it again",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      brain = "#aqua-program-opencode"
      why = "It gave no answer."
      {view, _html} = mount_athanor(conn, "/aqua")
      # A session stands once its first read arrives.
      assert_receive {:session, "recv", %{"after" => 0}, _fields}, 5_000
      ScriptedBackends.end_sessions(fake, row.id)
      settled(fn -> has_element?(view, brain, "No answer") end, "the ask's end")
      assert texts(view, brain <> ~s( [data-test="row-said"])) == [why]
      flush_load()

      view |> element(brain <> ~s( [data-test="ask"]), "Refresh") |> render_click()

      drives!(
        fake,
        row,
        fn -> has_element?(view, brain, "No sign-in needed") and idle?(view) end,
        %{
          "status" => &answered("status", &1["id"], listing(), row),
          "models" => &listed(&1["id"], listing(), row)
        }
      )

      # Its ask is over, and nothing the page started is left running.
      assert linked_tasks(view) == []
      Cyfr.Test.Sandbox.end_views()
    end

    # One reading of whether Aqua is ready: the pill, the list under it and
    # the member's row say the same while its program is asked and after.
    test "while Aqua's program is asked the whole page says it is being checked, then ready",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)
      connections = "#aqua-connections"
      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, @pill, "Checking…") end, "the pill checking")
      assert has_element?(view, connections, "OpenCode is being checked.")
      assert has_element?(view, ~s(#aqua-card-opencode [data-test="member-state"]), "Checking…")
      refute has_element?(view, connections, "Nothing here")
      refute has_element?(view, "#aqua-steps")

      lists!(fake, row, fn -> has_element?(view, @pill, "Ready") end)
      assert has_element?(view, connections, "OpenCode connected")
      refute has_element?(view, connections, "Nothing here")
      Cyfr.Test.Sandbox.end_views()
    end

    # A program at its limit: the check's refusal is what the program said,
    # here the stand-in's, as OpenCode words it.
    test "Aqua whose program is at its limit stays set up and says what its program said",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = aqua_on_opencode!(ctx)

      said =
        "OpenCode did not answer CYFR's check: OpenCode reported a usage or rate limit; it lifts " <>
          "at 16:25 UTC on 19 December 2026: Free usage limit reached"

      why = ~s(#aqua-card-aqua [data-test="program-why"])
      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, @pill, "Ready") and idle?(view) end)
      check!(view)
      checked!(view, fake, row, %{"t" => "refused", "reason" => said})
      lists!(fake, row, fn -> idle?(view) end)

      at_limit = fn view ->
        settled(fn -> has_element?(view, @pill, "Check failed") end, "the failed check")
        # Said once: the member's own row, right under it, says the state alone.
        assert texts(view, ~s([data-test="program-why"])) == [said]
        assert texts(view, why) == [said]
        assert has_element?(view, @runs_on, "OpenCode")

        # The program listed other models, so another member may run on it.
        assert has_element?(view, "#aqua-connections", "OpenCode connected")

        refute has_element?(view, "#aqua-steps")
        refute has_element?(view, "#aqua-page", "It needs one program or key to run on.")

        # The walkthrough's set-up step points at that reason, and names the
        # button beside it.
        assert walkthrough_at(view) == {"Aqua's last check failed", "aqua-runs-on"}
        assert has_element?(view, "#aqua-runs-on button", "Check")
      end

      at_limit.(view)
      Cyfr.Test.Sandbox.end_views()

      # Every later visit reads the same, until a check is answered, and from
      # the first: what the program listed is known before this visit's ask.
      {view, _html} = mount_athanor(conn, "/aqua")
      at_limit.(view)
      loaded!(view, fake, [{row, listing()}])
      at_limit.(view)
      view |> element(~s(#aqua-card-aqua [data-test="check-failed-again"])) |> render_click()
      checked!(view, fake, row, %{"t" => "ready"})
      settled(fn -> has_element?(view, @pill, "Ready") end, "ready again")
      assert texts(view, why) == []
      Cyfr.Test.Sandbox.end_views()
    end

    # A Check runs off the page: their task lost while a check
    # is out leaves that check running, so the page still says Checking…,
    # waits for it and says its answer. The task is lost while its check
    # waits on the program's driver: a kill inside one of its queries would
    # take the test's shared connection with it (`Cyfr.Test.Sandbox`), and
    # the page's next read would find no owner.
    test "a Check whose task is lost still waits for the check that is out",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      brain = "#aqua-program-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> idle?(view) end)
      check!(view)
      [task] = watched_tasks(view)
      hello!(fake, row)
      {_session, %{"id" => id}} = sent!("check")
      watch = Process.monitor(task)
      Process.exit(task, :kill)
      assert_receive {:DOWN, ^watch, :process, ^task, :killed}, 5_000
      assert checking?(view)

      say(fake, row, %{"t" => "refused", "id" => id, "reason" => "Not now."})

      settled(
        fn -> not checking?(view) end,
        "the check over"
      )

      assert texts(view, brain <> ~s( [data-test="row-said"])) == [
               "Check failed just now (Default model): Not now."
             ]

      Cyfr.Test.Sandbox.end_views()
    end

    # A Check lost while its check's holder is still being started:
    # the holder watches its caller from its first moment, so it ends with
    # the lost task and leaves the row free for the next Check.
    test "a Check lost as its check starts leaves the next Check free to check",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      said = ~s(#aqua-program-claude-code [data-test="row-said"])
      holders = Process.whereis(Opus.Brain.Holders)

      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> idle?(view) end)

      :ok = :sys.suspend(holders)

      try do
        check!(view)
        [task] = watched_tasks(view)

        Prima.Test.Wait.wait_until(
          fn -> starting?(holders, task) end,
          5_000,
          "the check's holder asked for"
        )

        watch = Process.monitor(task)
        Process.exit(task, :kill)
        assert_receive {:DOWN, ^watch, :process, ^task, :killed}, 5_000
      after
        :ok = :sys.resume(holders)
      end

      Prima.Test.Wait.wait_until(fn -> texts(view, said) == ["No answer"] end, 5_000, "No answer")

      Prima.Test.Wait.wait_until(
        fn -> Opus.Brain.watch(ctx, row.id, row.epoch) == %{} end,
        5_000,
        "the lost check's holder ended"
      )

      check!(view)
      checked!(view, fake, row, %{"t" => "ready"})
      assert texts(view, said) == []
      Cyfr.Test.Sandbox.end_views()
    end

    # A second Check while one is out starts no other check, and the
    # program's row says what its check refused with, as the program said
    # it, until a later check answers ready.
    test "a Check while one is out starts nothing, and a ready answer takes back a refusal",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      said = ~s(#aqua-program-claude-code [data-test="row-said"])
      refusal = "The driver turned the check down."

      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> idle?(view) end)

      check!(view)
      [task] = watched_tasks(view)
      render_click(view, "check_program", drawn(view, "claude-code"))
      assert watched_tasks(view) == [task]
      checked!(view, fake, row, %{"t" => "refused", "reason" => refusal})
      assert texts(view, said) == ["Check failed just now (Default model): " <> refusal]

      check!(view)
      checked!(view, fake, row, %{"t" => "ready"})
      assert texts(view, said) == []
      Cyfr.Test.Sandbox.end_views()
    end

    # OpenCode answers on its own free models with nothing signed in, and
    # it has no way to say whether that is so: the member's row and the
    # program's row say it needs no sign-in, never that it is signed in.
    test "OpenCode's member and program rows say it needs no sign-in once it answered, and " <>
           "its row offers its Sign in beside its Check, as the window does",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      :ok = member!(ctx, "opencode")
      state = ~s(#aqua-card-opencode [data-test="member-state"])
      brain = "#aqua-program-opencode"

      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, state, "No sign-in needed") and idle?(view) end)
      assert has_element?(view, brain <> ~s([data-state="unknown"]), "No sign-in needed")
      refute has_element?(view, brain, "Ready")

      # Nothing is left to do with it but to check it, or to sign a provider
      # of the person's own in.
      assert words(view, brain <> " button") == ["Check", "Sign in"]
      render_click(view, "set_up", %{"program" => "opencode"})
      assert has_element?(view, "#set-up-sign-in", "No sign-in needed")

      # Its own terminal asks for no sign-in it does not need, and, once
      # its terminal runs, its Close says what it leaves running.
      own_terminal!(view)
      sign_in_terminal!(view)
      pane = ~s(#set-up-window [data-test="set-up-own-terminal"])
      assert has_element?(view, pane <> " h3", "Its own terminal")
      refute has_element?(view, pane, "Sign in to OpenCode")
      refute has_element?(view, pane, "Not signed in yet")

      assert has_element?(
               view,
               pane <> ~s( [data-test="set-up-terminal-state"]),
               "No sign-in needed"
             )

      assert has_element?(
               view,
               pane <> ~s( [data-test="set-up-terminal-close"]),
               "Close; its terminal keeps running, under Programs"
             )

      Cyfr.Test.Sandbox.end_views()
    end

    # Antigravity before 1.5.28 has no way to say its account, so its row says that and
    # offers its Sign in, whatever its list then answered: that one request
    # needs a sign-in, which is no word of the account. Until it listed a
    # model nothing calls it connected; signed in on this page it is asked
    # for them again, that refusal being of before its sign-in.
    test "a program that cannot tell its account reads so though its list needs a sign-in",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "antigravity")
      program = "#aqua-program-antigravity"
      connected = ~s([data-test="connected"])

      asks = fn list ->
        %{
          "status" => &status(&1["id"], %{"account" => "unknown", "offers" => []}),
          "models" => &listed(&1["id"], list, row)
        }
      end

      {view, _html} = mount_athanor(conn, "/aqua")
      signed_out = asks.({:signed_out, @signed_out})
      said? = fn -> has_element?(view, program, "Cannot tell") and idle?(view) end
      drives!(fake, row, said?, signed_out)
      assert has_element?(view, program <> ~s( [data-test="sign-in"]), "Sign in")
      refute has_element?(view, program, "Needs sign-in")
      refute has_element?(view, connected, "Antigravity connected")
      refute has_element?(view, "#aqua-run-on")

      view |> element(program <> ~s( [data-test="sign-in"]), "Sign in") |> render_click()
      sign_in_terminal!(view)
      ScriptedBackends.end_terminals(fake, row.id)
      listed? = fn -> has_element?(view, connected, "Antigravity connected") and idle?(view) end
      drives!(fake, row, listed?, asks.(listing()))
      assert has_element?(view, program, "Cannot tell")
      Cyfr.Test.Sandbox.end_views()
    end

    test "a check that finds its program gone leaves the row Install, and no Check",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      program = "#aqua-program-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      check!(view)
      words = "Claude Code is not installed in this row's folder yet; install it first."

      drives!(
        fake,
        row,
        fn -> has_element?(view, program, "Not installed") and idle?(view) end,
        %{
          "check" =>
            &%{"t" => "refused", "id" => &1["id"], "reason" => words, "program" => "missing"},
          "status" => &gone(&1["id"])
        }
      )

      assert has_element?(view, program <> " button", "Install")
      refute has_element?(view, program <> " button", "Check")
      Cyfr.Test.Sandbox.end_views()
    end

    # The member's badge and the program's row say one thing of a program
    # whose last check failed, never that all is well with it.
    test "a member whose program failed its last check says so, not that it needs no sign-in",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      :ok = member!(ctx, "opencode")
      state = ~s(#aqua-card-opencode [data-test="member-state"])
      key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), row.id, row.epoch, :checked)
      :ok = Arca.Cache.put(key, %{at: DateTime.utc_now(), ready: false, reason: nil}, 600_000)

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      assert has_element?(view, state, "Check failed")
      assert has_element?(view, "#aqua-program-opencode", "Check failed")
      refute has_element?(view, state, "No sign-in needed")
      Cyfr.Test.Sandbox.end_views()
    end

    # A person's press goes ahead of every load ask not yet started: with
    # a load ask out, the terminal Set up asked for waits for it alone and
    # opens before the asks that remain, which start only once the
    # terminal ends, the program it ran first.
    test "a Sign in's terminal goes ahead of the load's asks, and no ask runs beside it",
         %{conn: conn, ctx: ctx} do
      fake = backends!()

      [claude, codex, agy, opencode] =
        Enum.map(~w(claude-code openai-codex antigravity opencode), &brain_row!(ctx, &1))

      kept = fn row -> Prima.Instance.Wire.encode_home(ctx.instance, row.id) end
      claude_kept = kept.(claude)
      codex_kept = kept.(codex)
      sign_in = ~s(#aqua-program-claude-code [data-test="sign-in"])

      hello = fn row ->
        say(fake, row, %{
          "t" => "hello",
          "v" => Opus.Brain.Wire.version(),
          "driver" => Arca.ProgramStorage.driver(row),
          "boot" => "b#{System.unique_integer([:positive])}"
        })
      end

      {view, _html} = mount_athanor(conn, "/aqua")

      # Claude Code answers signed out, and the load's next ask goes out.
      lists!(fake, claude, fn -> has_element?(view, sign_in) end, {:signed_out, @signed_out})

      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^codex_kept}, _fields},
                     5_000

      view |> element(sign_in) |> render_click()
      view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()
      own_terminal!(view)
      refute_receive {:session, "open", _open, _fields}, 300

      hello.(codex)
      refuse_ask!(fake, codex)

      assert_receive {:session, "open", %{"mode" => "terminal", "home_id" => ^claude_kept},
                      _fields},
                     5_000

      refute_receive {:session, "open", %{"mode" => "run"}, _fields}, 300
      # Nothing is asked while it runs, and no row says it is.
      refute has_element?(view, ~s(#aqua-programs [data-state="checking"]))
      flush_sessions()
      ScriptedBackends.end_sessions(fake, claude.id)

      # One ask runs at a time, so the first open is the one running. The
      # program it ran, asked of its end, goes ahead of the load's asks but
      # the one the end let go.
      for {row, name} <- [{agy, "antigravity"}, {claude, "claude-code"}, {opencode, "opencode"}] do
        assert_receive {:session, "open", %{"mode" => "run", "home_id" => home}, _fields}, 5_000
        assert home == kept.(row)
        refused_ask!(fake, row)
        row = "#aqua-program-#{name}"
        settled(fn -> has_element?(view, row, "No answer") end, name <> " answered")
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # The frame's Close ends the program, and that is the terminal's end
    # too: the program is asked again.
    test "closing the terminal Set up showed asks the program again", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      brain = "#aqua-program-claude-code"
      frame = ~s(#set-up-window [data-test="terminal"])

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
      view |> element(brain <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_closed!(view, fake, row)
      own_terminal!(view)
      settled(fn -> has_element?(view, frame) end, "the window's terminal")

      view |> element(frame <> ~s( [data-test="terminal-close"])) |> render_click()

      lists!(fake, row, fn ->
        has_element?(view, brain <> ~s([data-state="signed_in"])) and idle?(view)
      end)

      assert has_element?(
               view,
               frame <> ~s( [data-test="terminal-ended"]),
               "The program was closed."
             )

      # Nothing runs now, and Close says nothing of it.
      close = ~s(#set-up-window [data-test="set-up-terminal-close"])
      assert words(view, close) == ["Close"]

      Cyfr.Test.Sandbox.end_views()
    end

    # The page's one task out starts a program's holder and can outlive the
    # page, so it holds a ticket of the CYFR's opening, taken while the
    # page waits; a closing CYFR refuses it with nothing run.
    test "while the CYFR closes, Set up's own terminal opens none, records no call and says the CYFR rests",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      brain = "#aqua-program-claude-code"
      instance = ctx.instance

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
      view |> element(brain <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_closed!(view, fake, row)
      flush_load()

      on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
      assert {:ok, out} = Cyfr.Instances.Gate.begin_close(instance)
      own_terminal!(view)

      settled(
        fn ->
          has_element?(
            view,
            ~s(#set-up-window [data-test="set-up-opening"]),
            "This CYFR is resting. Try again in a moment."
          )
        end,
        "the refusal"
      )

      refute_receive {:session, "open", _open, _fields}, 200
      refute_received {:control, "sync", _message, _fields}
      assert Cyfr.Instances.Gate.tickets(instance) == out

      {:ok, decisions} = Arca.DecisionLog.list(Sanctum.Context.actor(ctx), tool: "programs")
      refute Enum.any?(decisions, &(&1.action == "open"))

      # No terminal opened, so Close promises none.
      assert words(view, ~s(#set-up-window [data-test="set-up-terminal-close"])) == ["Close"]

      Cyfr.Test.Sandbox.end_views()
    end

    test "a terminal the service has not opened holds the page task's tickets and its terminal's, " <>
           "which a close counts",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      brain = "#aqua-program-claude-code"
      frame = ~s(#set-up-window [data-test="terminal"])
      instance = ctx.instance

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
      view |> element(brain <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_closed!(view, fake, row)
      base = Cyfr.Instances.Gate.tickets(instance)

      ScriptedBackends.hold(fake, "open")
      own_terminal!(view)
      assert_receive {:held, "open", service}, 5_000
      # The task's ticket (`Cyfr.HeldTask`), its call's (`PrismWeb.Ops.run_to_end/2`)
      # and the terminal's.
      assert Cyfr.Instances.Gate.tickets(instance) == base + 3

      on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
      assert Cyfr.Instances.Gate.begin_close(instance) == {:ok, base + 3}
      :ok = Cyfr.Instances.Gate.reopen(instance)

      send(service, :go)
      settled(fn -> has_element?(view, frame) end, "the window's terminal")
      Cyfr.Test.Sandbox.end_views()
    end

    # Codex is signed in on a terminal its Sign in opens in its folder,
    # which its driver runs its login on: the driver is asked for no sign-in
    # over the wire. While that runs nothing is asked beside it; once it ends and
    # the program's own account answer says it is signed in, the window goes
    # back to its steps by itself, that step done and no check sent.
    test "Codex's Sign in opens its terminal on its login, and its account answer ends the step",
         %{conn: conn, ctx: ctx} do
      {fake, row, view, program} = codex!(conn, ctx)
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()

      assert_receive {:session, "open", %{"mode" => "terminal", "argv" => ["cyfr-sign-in"]},
                      _fields},
                     5_000

      sign_in_terminal!(view)
      pane = ~s(#set-up-window [data-test="set-up-own-terminal"])
      assert has_element?(view, pane, "Sign in here. Close this when you are finished.")
      refute has_element?(view, pane, "The other way")
      assert words(view, pane <> " h3") == ["Sign in to OpenAI Codex"]

      # The window names it and holds its one Close: its screen stands alone.
      for part <- ~w(terminal-name terminal-keep terminal-close),
          do: refute(has_element?(view, pane <> ~s( [data-test="#{part}"])), part)

      assert words(view, pane <> " button") == ["Close"]

      assert words(view, pane <> ~s( [data-test="set-up-terminal-state"])) == [
               "Not signed in yet"
             ]

      refute_received {:session, "open", %{"mode" => "run"}, _fields}

      ScriptedBackends.end_sessions(fake, row.id)

      drives!(
        fake,
        row,
        fn ->
          has_element?(view, ~s(#set-up-sign-in[data-done="true"]), "Signed in") and
            idle?(view)
        end,
        %{
          "status" => &answered("status", &1["id"], listing(), row),
          "models" => &listed(&1["id"], listing(), row)
        }
      )

      # A check is a message of the person's: none is sent for them.
      assert has_element?(view, ~s(#set-up-check [data-test="set-up-check"]), "Check")
      refute "check" in asked_of(fake, row)
      refute has_element?(view, pane)
      Cyfr.Test.Sandbox.end_views()
    end

    # Sign in opens each program's own login, the driver told so by the one
    # word, in that program's folder and in the window alone: no link, no
    # field for a code, nothing read of what it writes. Its Close ends it, and
    # the program then says how it stands, as far as its driver can.
    test "every program's Sign in opens its own login on a terminal, and its Close ends it and asks",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      pane = ~s(#set-up-window [data-test="set-up-own-terminal"])

      rows =
        for brain <- offered(), do: {brain, brain_row!(ctx, brain.name)}

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, for({_brain, row} <- rows, do: {row, {:signed_out, @signed_out}}))

      for {%{name: name, title: title}, row} <- rows do
        program = "#aqua-program-" <> name
        kept = Prima.Instance.Wire.encode_home(ctx.instance, row.id)
        flush_sessions()
        view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()

        assert_receive {:session, "open",
                        %{"mode" => "terminal", "argv" => ["cyfr-sign-in"], "home_id" => ^kept},
                        _fields},
                       5_000

        session = sign_in_terminal!(view)
        assert logins(ctx) == [session]
        assert words(view, pane <> " h3") == ["Sign in to " <> title]
        assert has_element?(view, pane, "Sign in here. Close this when you are finished.")
        refute has_element?(view, pane <> " a"), name
        refute has_element?(view, pane <> " input"), name

        at = %{"session" => session, "rows" => 24, "cols" => 80}
        view |> element("#terminal-#{session}-screen") |> render_hook("terminal_ready", at)
        writes = login_screen(name)
        ScriptedBackends.write(fake, row.id, writes)
        assert_push_event(view, "terminal_output", %{session: ^session, data: data}, 5_000)
        assert Base.decode64!(data) == writes <> "\r\n", name
        assert sign_in_terminal!(view) == session, name

        view |> element(~s([data-test="set-up-sign-in-close"]), "Close") |> render_click()
        {account, says} = signed_in_as(name)

        answers = %{
          "status" => &status(&1["id"], account),
          "models" => &listed(&1["id"], listing(), row)
        }

        said? = fn -> has_element?(view, "#set-up-sign-in", says) and idle?(view) end
        drives!(fake, row, said?, answers)
        assert logins(ctx) == [], name
        view |> element(~s(#set-up-window [data-test="set-up-close"])) |> render_click()
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # A browser whose connection dropped mounts the page again, while the
    # person is away on the vendor's page for a code.
    test "a page whose connection dropped shows its sign-in again",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      pane = ~s(#set-up-window [data-test="set-up-own-terminal"])
      row = brain_row!(ctx, "claude-code")
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])

      view
      |> element(~s(#aqua-program-claude-code [data-test="sign-in"]))
      |> render_click()

      session = sign_in_terminal!(view)
      {view, _html} = conn |> dropped!(view) |> mount_athanor("/aqua")
      assert sign_in_terminal!(view) == session
      assert logins(ctx) == [session]
      assert words(view, pane <> " h3") == ["Sign in to Claude Code"]

      view |> element(~s([data-test="set-up-sign-in-close"]), "Close") |> render_click()
      said? = fn -> has_element?(view, "#set-up-sign-in", "Not signed in yet") and idle?(view) end

      drives!(fake, row, said?, %{
        "status" => &answered("status", &1["id"], {:signed_out, @signed_out}, row)
      })

      assert logins(ctx) == []
      Cyfr.Test.Sandbox.end_views()
    end

    # OpenCode signed in to one provider signs in to another: what it said
    # before the login says nothing of it, so its terminal stays until it ends.
    test "a program that already has a key keeps its sign-in's terminal until the login ends",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      program = "#aqua-program-opencode"
      key = %{"account" => "key", "connections" => ["OpenAI"]}
      models = &listed(&1["id"], listing(), row)
      {view, _html} = mount_athanor(conn, "/aqua")
      ready? = fn -> has_element?(view, program, "Key configured · OpenAI") and idle?(view) end
      drives!(fake, row, ready?, %{"status" => &status(&1["id"], key), "models" => models})

      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      session = sign_in_terminal!(view)
      reread_setup(view)
      _ = render(view)
      assert sign_in_terminal!(view) == session
      assert logins(ctx) == [session]

      ScriptedBackends.end_terminals(fake, row.id)
      both = %{key | "connections" => ["OpenAI", "Anthropic"]}
      back? = fn -> has_element?(view, "#set-up-sign-in", "OpenAI, Anthropic") and idle?(view) end
      drives!(fake, row, back?, %{"status" => &status(&1["id"], both), "models" => models})
      Cyfr.Test.Sandbox.end_views()
    end

    # A login that ended of itself, of a program with no way to say whether
    # it signed in: its last screen stays to be read, said ended and no more,
    # until the person closes it.
    test "a sign-in that ended of a program that cannot tell stays to be read, then closes to its steps",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "antigravity")
      program = "#aqua-program-antigravity"
      stands!(ctx, row, account: :unknown)

      says = %{
        "status" => &status(&1["id"], %{"account" => "unknown"}),
        "models" => &listed(&1["id"], {:signed_out, @signed_out}, row)
      }

      {view, _html} = mount_athanor(conn, "/aqua")
      cannot? = fn -> has_element?(view, program, "Cannot tell") and idle?(view) end
      drives!(fake, row, cannot?, says)
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_terminal!(view)
      ScriptedBackends.end_terminals(fake, row.id)
      ended = ~s(#set-up-window [data-test="terminal-ended"])
      drives!(fake, row, fn -> has_element?(view, ended) and idle?(view) end, says)
      assert words(view, ended) == ["The sign-in ended."]
      assert words(view, ~s([data-test="set-up-terminal-state"])) == ["Cannot tell"]
      view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()
      assert has_element?(view, "#set-up-sign-in", "Cannot tell")
      Cyfr.Test.Sandbox.end_views()
    end

    # A finished login asks nothing more of the person: its screen says that
    # it ended, the step says the account's answer, and Close is all there is.
    test "a finished sign-in no longer says to sign in there", %{conn: conn, ctx: ctx} do
      {fake, row, view, program} = codex!(conn, ctx)
      asks_to = "Sign in here. Close this when you are finished."
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_terminal!(view)
      assert has_element?(view, "#set-up-window", asks_to)
      ScriptedBackends.end_terminals(fake, row.id)
      ended = ~s(#set-up-window [data-test="terminal-ended"])

      lists!(
        fake,
        row,
        fn -> has_element?(view, ended) and idle?(view) end,
        {:signed_out, @signed_out}
      )

      refute has_element?(view, "#set-up-window", asks_to)
      assert words(view, ended) == ["The sign-in ended."]
      assert words(view, ~s([data-test="set-up-terminal-state"])) == ["Not signed in yet"]
      assert words(view, "#set-up-window button:not([disabled])") == ["Close"]
      Cyfr.Test.Sandbox.end_views()
    end

    # A sign-in may change what the program offers, OpenCode's above all: the
    # page asks for the list again, once, after the account, and every place
    # that offers it, a crew member's open editor among them, offers the new.
    test "the models a sign-in connected are offered at its end, in an open editor too",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      :ok = member!(ctx, "opencode")
      program = "#aqua-program-opencode"
      menus = ["#aqua-run-on-model", "#aqua-card-opencode-model"]
      free = [%{"id" => "opencode/free", "name" => "Free", "efforts" => []}]
      both = free ++ [%{"id" => "anthropic/claude", "name" => "Claude", "efforts" => []}]
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "opencode")

      offered = fn id ->
        idle?(view) and
          Enum.all?(menus, &has_element?(view, &1 <> ~s( option[value="#{id}"])))
      end

      lists!(fake, row, fn -> offered.("opencode/free") end, free)
      flush_sessions()

      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_terminal!(view)
      flush_sessions()
      ScriptedBackends.end_terminals(fake, row.id)
      page = self()

      told = fn answer ->
        fn command ->
          send(page, {:asked, command["t"]})
          answer.(command["id"])
        end
      end

      drives!(fake, row, fn -> offered.("anthropic/claude") end, %{
        "status" => told.(&status(&1, %{"account" => "unknown"})),
        "models" => told.(&listed(&1, both, row))
      })

      assert asked_of(fake, row) == []
      assert_received {:asked, "status"}
      assert_received {:asked, "models"}
      refute_received {:asked, _again}
      Cyfr.Test.Sandbox.end_views()
    end

    # A list of the account before is not offered as the present one: where
    # the new one cannot be read step 2 says so, and Refresh asks for it. One
    # sign-in's end asks for it once, also where a list was out as it ended.
    for out <- [false, true] do
      test "the models that cannot be read after a sign-in are said so, never those of before" <>
             if(out, do: ", a list being out as it ended", else: ""),
           %{conn: conn, ctx: ctx} do
        fake = backends!()
        row = brain_row!(ctx, "opencode")
        :ok = member!(ctx, "opencode")
        step = "#aqua-step-runs-on"
        menu = "#aqua-run-on-model option"
        free = [%{"id" => "opencode/free", "name" => "Free", "efforts" => []}]
        both = free ++ [%{"id" => "anthropic/claude", "name" => "Claude", "efforts" => []}]
        key = &status(&1["id"], %{"account" => "key", "connections" => ["Anthropic"]})
        {view, _html} = mount_athanor(conn, "/aqua")
        offered = fn name -> has_element?(view, menu, name) and idle?(view) end
        lists!(fake, row, fn -> offered.("Free") end, free)
        flush_sessions()

        word = [Opus.Programs.Definition.sign_in_word()]
        {:ok, login} = Opus.Programs.start(ctx, row.id, %{rows: 24, cols: 80, args: word})

        # A crew member's editor, opened, asks for the list.
        if unquote(out) do
          edit!(view, "opencode")
          hello!(fake, row)
          {asked, %{"id" => id}} = sent!("models")
          {:ok, :closed} = Opus.Programs.close(ctx, login)
          before = Jason.encode!(listed(id, free, row))
          ScriptedBackends.write_session(fake, asked, before)
        else
          {:ok, :closed} = Opus.Programs.close(ctx, login)
        end

        page = self()

        unread = fn command ->
          send(page, {:asked, :models})
          %{"t" => "refused", "id" => command["id"], "reason" => "It could not say."}
        end

        missed = step <> ~s( [data-test="models-missed"])
        told = fn -> has_element?(view, missed) and idle?(view) end
        drives!(fake, row, told, %{"status" => key, "models" => unread})
        assert asked_of(fake, row) == []
        assert_received {:asked, :models}
        refute_received {:asked, :models}
        assert words(view, missed) == ["Its models could not be read. Refresh"]
        assert choices(view, menu) == [{"", "Its default model"}]

        view |> element(missed <> " button", "Refresh") |> render_click()
        refute has_element?(view, missed)
        listing = &listed(&1["id"], both, row)
        drives!(fake, row, fn -> offered.("Claude") end, %{"models" => listing})
        refute has_element?(view, missed)
        Cyfr.Test.Sandbox.end_views()
      end
    end

    # The row says the account as it is now: a check that failed before the
    # sign-in is what happened then, said with its time, on the row and in
    # the window alike.
    for {name, answer, says} <- [
          {"opencode", %{"account" => "key", "connections" => ["OpenAI"]},
           "Key configured · OpenAI"},
          {"claude-code", %{"account" => "signed_in"}, "Ready"}
        ] do
      test "a check of #{name} that failed before its sign-in stands as history beside its account",
           %{conn: conn, ctx: ctx} do
        fake = backends!()
        name = unquote(name)
        row = brain_row!(ctx, name)
        program = "#aqua-program-" <> name
        # The shipped Claude Code member names a model, which its check asks.
        asks = %{"opencode" => "Default model", "claude-code" => "Opus"}[name]
        failed = "Check failed just now (#{asks}): Please sign in again"
        :ok = member!(ctx, name)
        member = ~s(#aqua-card-#{name} [data-test="member-state"])
        refused = &%{"t" => "refused", "id" => &1["id"], "reason" => "Please sign in again"}
        {view, _html} = mount_athanor(conn, "/aqua")
        loaded!(view, fake, [{row, listing()}])
        view |> element(program <> ~s( [data-test="check"])) |> render_click()

        drives!(
          fake,
          row,
          fn -> has_element?(view, program, "Please sign in again") and not checking?(view) end,
          %{"check" => refused}
        )

        assert has_element?(view, member, "Check failed")
        send(view.pid, {:set_up, :close})
        # Signed out since, as the program says when it is asked.
        Opus.Brain.forget_account(%{
          instance: ctx.instance,
          athanor_id: ctx.athanor_id,
          server_id: row.id,
          epoch: row.epoch
        })

        render_click(view, "set_up", %{"program" => name, "start" => "sign_in"})
        sign_in_terminal!(view)
        ScriptedBackends.end_terminals(fake, row.id)
        state = program <> ~s( [data-test="program-state"])

        drives!(
          fake,
          row,
          fn -> words(view, state) == [unquote(says)] and idle?(view) end,
          %{
            "status" => &status(&1["id"], unquote(Macro.escape(answer))),
            "models" => &listed(&1["id"], listing(), row)
          }
        )

        assert words(view, program <> ~s( [data-test="row-said"])) == [failed]
        # Who runs on it is not held to a check of the account before.
        refute has_element?(view, member, "Check failed")
        send(view.pid, {:set_up, :close})
        render_click(view, "set_up", %{"program" => name})
        assert words(view, ~s(#set-up-check [data-test="set-up-said"])) == [failed]
        Cyfr.Test.Sandbox.end_views()
      end
    end

    # A program that cannot say whether it is signed in, as Claude Code on a
    # cloud of the person's cannot, offers its Sign in,
    # which spends nothing, whatever a check of it said, on this page and on
    # one opened after it.
    test "Claude Code's row offers its Sign in beside its Check after a check failed",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      program = "#aqua-program-claude-code"
      state = program <> ~s( [data-test="program-state"])

      says = %{
        "status" => &status(&1["id"], %{"account" => "unknown"}),
        "models" => &listed(&1["id"], {:signed_out, @signed_out}, row),
        "check" => &%{"t" => "refused", "id" => &1["id"], "reason" => "Please sign in again"}
      }

      {view, _html} = mount_athanor(conn, "/aqua")
      drives!(fake, row, fn -> has_element?(view, state, "Cannot tell") and idle?(view) end, says)
      assert words(view, program <> " button") == ["Sign in"]
      render_click(view, "set_up", %{"program" => "claude-code", "start" => "check"})
      failed? = fn view -> has_element?(view, program, "Please sign in again") end
      drives!(fake, row, fn -> failed?.(view) and not checking?(view) end, says)
      assert words(view, state) == ["Cannot tell"]
      assert words(view, program <> " button:not([disabled])") == ["Check", "Sign in"]
      Cyfr.Test.Sandbox.end_views()

      {view, _html} = mount_athanor(conn, "/aqua")
      drives!(fake, row, fn -> failed?.(view) and idle?(view) end, says)
      assert words(view, state) == ["Cannot tell"]
      assert words(view, program <> " button:not([disabled])") == ["Check", "Sign in"]
      Cyfr.Test.Sandbox.end_views()
    end

    # A read of the account that failed is one answer everywhere, OpenCode's
    # too: the finished login, the row and the step all say No answer, and the
    # window's one way on is Refresh, which spends nothing.
    test "OpenCode's sign-in whose account could not be read says No answer everywhere",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      program = "#aqua-program-opencode"
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_terminal!(view)
      ScriptedBackends.end_terminals(fake, row.id)
      state = program <> ~s( [data-test="program-state"])

      drives!(
        fake,
        row,
        fn -> has_element?(view, state, "No answer") and idle?(view) end,
        %{"status" => &status(&1["id"], %{"account" => nil})}
      )

      assert words(view, ~s([data-test="set-up-terminal-state"])) == ["No answer"]
      view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()
      assert has_element?(view, "#set-up-sign-in", "No answer")

      assert words(view, "#set-up-sign-in button, #set-up-check button:not([disabled])") ==
               ["Refresh"]

      assert words(view, program <> " button") == ["Refresh", "Sign in"]
      Cyfr.Test.Sandbox.end_views()
    end

    # The press opens the row the person saw. One made again under its name
    # before its terminal opens is another program, perhaps: refused in a
    # sentence, and nothing of it runs.
    for what <- [:sign_in, :own] do
      test "a row replaced as its #{what} terminal is pressed is refused, and nothing of it opens",
           %{conn: conn, ctx: ctx} do
        {fake, row, view, _program} = codex!(conn, ctx)
        other = brain_row!(ctx, "claude-code")
        # Another program's ask is out, so the open waits behind it.
        send(view.pid, {:ask_program, other.name})
        assert_receive {:session, "open", %{"mode" => "run"}, _fields}, 5_000

        case unquote(what) do
          :sign_in ->
            render_click(view, "set_up", %{"program" => row.name, "start" => "sign_in"})

          :own ->
            render_click(view, "set_up", %{"program" => row.name})
            own_terminal!(view)
        end

        replaced!(Sanctum.Context.actor(ctx), row)

        refused =
          "This program changed since this page showed it, so open the page again."

        lists!(
          fake,
          other,
          fn -> has_element?(view, ~s([data-test="set-up-own-terminal"]), refused) end,
          {:signed_out, @signed_out}
        )

        # Nothing is known of the new one, and the window says nothing of it.
        assert words(view, ~s([data-test="set-up-terminal-state"])) == [""]
        assert Opus.Programs.running(ctx) == {:ok, []}
        Cyfr.Test.Sandbox.end_views()
      end
    end

    # A press crosses the change: the person pressed what their screen still
    # showed, and by its arrival the page has heard of the new row and drawn
    # it. Each button names the row it was drawn for, so nothing opens.
    for {what, opens?, button} <- [
          {"the row's Sign in", false, ~s(#aqua-program-openai-codex [data-test="sign-in"])},
          {"the window's Sign in", true, ~s(#set-up-window [data-test="set-up-sign-in"])},
          {"the window's own terminal", true, ~s(#set-up-window [data-test="set-up-terminal"])}
        ] do
      test "#{what}, pressed as its row is replaced, is refused", %{conn: conn, ctx: ctx} do
        {_fake, row, view, program} = codex!(conn, ctx)
        if unquote(opens?), do: render_click(view, "set_up", %{"program" => row.name})
        press = drawn_press(view, unquote(button))
        new = replaced!(Sanctum.Context.actor(ctx), row)
        assert new.id != row.id
        # The new one is Cursor's.
        another = "Its row on the Programs page runs another program"
        settled(fn -> has_element?(view, program, another) end, "the new row, drawn")
        press.()
        refused = "This program changed since this page showed it, so open the page again."
        window = ~s([data-test="set-up-own-terminal"])
        settled(fn -> has_element?(view, window, refused) end, "the refusal")
        assert Opus.Programs.running(ctx) == {:ok, []}
        Cyfr.Test.Sandbox.end_views()
      end
    end

    # One login of a program runs at a time, the last pressed: the page whose
    # own was ended as it opened says what happened.
    test "a sign-in pressed on two pages at once is one login, and the other page says why",
         %{conn: conn, ctx: ctx} do
      {fake, row, one, program} = codex!(conn, ctx)
      {two, _html} = mount_athanor(conn, "/aqua")
      loaded!(two, fake, [{row, {:signed_out, @signed_out}}])
      ScriptedBackends.hold(fake, "open")
      one |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      assert_receive {:held, "open", service}, 5_000
      two |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      window = ~s([data-test="set-up-own-terminal"])
      why = "OpenAI Codex's sign-in was opened again on another page."
      settled(fn -> has_element?(one, window, why) end, "the reason, on the first page")
      send(service, :go)
      shown = sign_in_terminal!(two)
      settled(fn -> logins(ctx) == [shown] end, "one login, the one shown")
      # The first page asks the program of the end of its own.
      lists!(fake, row, fn -> idle?(one) end, {:signed_out, @signed_out})
      Cyfr.Test.Sandbox.end_views()
    end

    # A program's own terminal that ended is put away by its Close, and the
    # window stands on its steps, never on one still opening.
    test "the program's own terminal that ended goes back to the steps when it is closed",
         %{conn: conn, ctx: ctx} do
      {fake, row, view, _program} = codex!(conn, ctx)
      own!(view, "openai-codex")
      ScriptedBackends.end_terminals(fake, row.id)
      ended = ~s(#set-up-window [data-test="terminal-dismiss"])

      lists!(
        fake,
        row,
        fn -> has_element?(view, ended) and idle?(view) end,
        {:signed_out, @signed_out}
      )

      view |> element(ended) |> render_click()
      refute has_element?(view, ~s([data-test="set-up-opening"]))
      assert has_element?(view, "#set-up-sign-in", "Not signed in yet")
      Cyfr.Test.Sandbox.end_views()
    end

    # Given up while it opens, a program's own terminal is ended as it comes,
    # an end the program is asked of once as of any, and holds no ask back;
    # one that ran before is left running.
    test "the program's own terminal given up as it opens is ended, and one that ran is left",
         %{conn: conn, ctx: ctx} do
      {fake, row, view, _program} = codex!(conn, ctx)
      steps = ~s(#set-up-window button[phx-click="steps"])
      running = fn -> ctx |> Opus.Programs.running() |> elem(1) |> Enum.map(& &1.session) end

      for give_up <- [
            fn -> view |> element(steps) |> render_click() end,
            fn -> send(view.pid, {:set_up, :close}) end
          ] do
        before = asks(fake, row)
        ScriptedBackends.hold(fake, "open")
        render_click(view, "set_up", %{"program" => "openai-codex"})
        own_terminal!(view)
        assert_receive {:held, "open", service}, 5_000
        give_up.()
        render(view)
        send(service, :go)

        lists!(
          fake,
          row,
          fn -> asks(fake, row) > before and idle?(view) end,
          {:signed_out, @signed_out}
        )

        assert asks(fake, row) == before + 1
        assert running.() == []
        assert :sys.get_state(view.pid).socket.assigns.terminal == nil
        send(view.pid, {:set_up, :close})
        render(view)
      end

      {:ok, own} = Opus.Programs.start(ctx, row.id, %{rows: 24, cols: 80, args: []})
      render_click(view, "set_up", %{"program" => "openai-codex"})
      own_terminal!(view)
      send(view.pid, {:set_up, :close})
      settled(fn -> idle?(view) end, "its open answered")
      assert running.() == [own]
      Cyfr.Test.Sandbox.end_views()
    end

    # Asked for again while the one given up still opens, that one is shown.
    test "the program's own terminal asked for again as it opens is the one shown",
         %{conn: conn, ctx: ctx} do
      {fake, row, view, _program} = codex!(conn, ctx)
      flush_sessions()
      ScriptedBackends.hold(fake, "open")
      render_click(view, "set_up", %{"program" => "openai-codex"})
      own_terminal!(view)
      assert_receive {:held, "open", service}, 5_000
      view |> element(~s(#set-up-window button[phx-click="steps"])) |> render_click()
      own_terminal!(view)
      send(service, :go)
      session = sign_in_terminal!(view)
      assert {:ok, [%{session: ^session}]} = Opus.Programs.running(ctx)
      assert [_one] = opened(row.id)
      Cyfr.Test.Sandbox.end_views()
    end

    # The person may have signed in inside the program itself. Whichever way
    # they leave its terminal, back to the steps, the window's Close or the
    # program's end, the program is asked once, and every page's row says
    # what it answered.
    for {how, leaves} <- [
          {"going back to the steps from", ~s(button[phx-click="steps"])},
          {"closing the window on", ~s([data-test="set-up-terminal-close"])},
          {"the end of", nil}
        ] do
      test "#{how} the program's own terminal asks the program once", %{conn: conn, ctx: ctx} do
        {fake, row, view, program} = codex!(conn, ctx)
        assert has_element?(view, program, "Needs sign-in")
        session = own!(view, "openai-codex")
        before = asks(fake, row)

        case unquote(leaves) do
          nil -> ScriptedBackends.end_terminals(fake, row.id)
          button -> view |> element("#set-up-window " <> button) |> render_click()
        end

        {account, _words} = signed_in_as("openai-codex")
        signed_in = fn -> has_element?(view, program, "Ready · plus") and idle?(view) end

        drives!(fake, row, signed_in, %{
          "status" => &status(&1["id"], account),
          "models" => &listed(&1["id"], listing(), row)
        })

        # The status, and the list the page had only refused for want of it.
        assert asked_of(fake, row) == []
        assert asks(fake, row) == before + 2
        left = if unquote(leaves), do: [session], else: []
        assert ctx |> Opus.Programs.running() |> elem(1) |> Enum.map(& &1.session) == left
        Cyfr.Test.Sandbox.end_views()
      end
    end

    # Close ends that login alone, never the terminal the person left open
    # beside it, and then asks the program: the step says it is not signed
    # in, and Sign in opens a login of its own again.
    test "Codex's sign-in is ended by its Close, the program asked, and another terminal left alone",
         %{conn: conn, ctx: ctx} do
      {fake, row, view, program} = codex!(conn, ctx)
      {:ok, own} = Opus.Programs.start(ctx, row.id, %{rows: 24, cols: 80, args: []})
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      first = sign_in_terminal!(view)
      refute first == own
      view |> element(~s([data-test="set-up-sign-in-close"]), "Close") |> render_click()
      assert has_element?(view, "#set-up-sign-in", "Checking…")

      lists!(
        fake,
        row,
        fn -> has_element?(view, "#set-up-sign-in", "Not signed in yet") and idle?(view) end,
        {:signed_out, @signed_out}
      )

      {:ok, running} = Opus.Programs.running(ctx)
      assert for(%{session: session} <- running, do: session) == [own]
      assert has_element?(view, ~s(#set-up-sign-in[data-done="false"]))

      view
      |> element(~s(#set-up-window [data-test="set-up-sign-in"]), "Sign in")
      |> render_click()

      refute sign_in_terminal!(view) in [first, own]
      Cyfr.Test.Sandbox.end_views()
    end

    # Close ends the login whenever it is pressed: one still opening is
    # ended as it comes, whether the window went back to its steps or was
    # closed, and never becomes the page's terminal, so the page asks on.
    test "Codex's sign-in closed while its terminal opens leaves no login, and the program is asked",
         %{conn: conn, ctx: ctx} do
      {fake, row, view, program} = codex!(conn, ctx)

      for close <- [
            fn -> view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click() end,
            fn -> send(view.pid, {:set_up, :close}) end
          ] do
        ScriptedBackends.hold(fake, "open")
        view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
        assert_receive {:held, "open", service}, 5_000
        assert has_element?(view, "#set-up-window", "Opening its terminal…")
        close.()
        render(view)

        if has_element?(view, "#set-up-window"),
          do: assert(has_element?(view, "#set-up-sign-in", "Checking…"))

        send(service, :go)
        assert_receive {:session, "close", _message, _fields}, 5_000

        lists!(
          fake,
          row,
          fn -> idle?(view) and has_element?(view, program <> ~s([data-state="signed_out"])) end,
          {:signed_out, @signed_out}
        )

        assert logins(ctx) == []
        assert :sys.get_state(view.pid).socket.assigns.terminal == nil
        send(view.pid, {:set_up, :close})
        render(view)
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # Pressed again while the closed one still opens, Sign in shows a login
    # of its own, and it is the only one.
    test "Codex's Sign in pressed again while the closed one opens leaves one login, the one shown",
         %{conn: conn, ctx: ctx} do
      {fake, row, view, program} = codex!(conn, ctx)
      ScriptedBackends.hold(fake, "open")
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      assert_receive {:held, "open", service}, 5_000
      view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()
      view |> element(~s(#set-up-window [data-test="set-up-sign-in"])) |> render_click()
      send(service, :go)

      # The program is asked of the one that ended, before the next or after.
      lists!(
        fake,
        row,
        fn -> has_element?(view, ~s(#set-up-window [id$="-screen"][data-session])) end,
        {:signed_out, @signed_out}
      )

      shown = sign_in_terminal!(view)
      settled(fn -> logins(ctx) == [shown] end, "one login, the one shown")
      Cyfr.Test.Sandbox.end_views()
    end

    # A page that goes leaves the login running, since the person may be on
    # the vendor's page; Sign in on the page opened again ends it.
    test "Codex's Sign in on a page opened again ends the login the last page left",
         %{conn: conn, ctx: ctx} do
      {fake, row, view, program} = codex!(conn, ctx)
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      left = sign_in_terminal!(view)
      Cyfr.Test.Sandbox.end_views()
      assert logins(ctx) == [left]

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      shown = sign_in_terminal!(view)
      refute shown == left
      assert logins(ctx) == [shown]

      # Its own terminal is one of its own, never the login.
      {:ok, %{session: own, attached: false}} =
        PrismWeb.Ops.call_tool(ctx, "programs.open", %{"name" => row.name, "reuse" => true})

      refute own == shown
      Cyfr.Test.Sandbox.end_views()
    end

    # That one fresh ask is the only one: where it gets no account, the row
    # says so and the next is the person's.
    test "a login that ends while the page asks is asked of once, though it gives no answer",
         %{conn: conn, ctx: ctx} do
      {fake, row, view, program} = codex!(conn, ctx)
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_terminal!(view)
      Cyfr.Test.Sandbox.end_views()
      flush_sessions()

      before = asks(fake, row)
      {view, _html} = mount_athanor(conn, "/aqua")
      assert_receive {:session, "recv", %{"after" => 0, "session" => asked}, _fields}, 10_000
      ScriptedBackends.write_session(fake, asked, Jason.encode!(hello(row)))
      {^asked, %{"id" => id}} = sent!("status")
      ScriptedBackends.end_terminals(fake, row.id)

      waits? = fn ->
        {:ask, row.name, :press} in :sys.get_state(view.pid).socket.assigns.waiting
      end

      settled(waits?, "the login's end")
      signed_out = Jason.encode!(status(id, %{"account" => "signed_out"}))
      ScriptedBackends.write_session(fake, asked, signed_out)

      drives!(
        fake,
        row,
        fn -> has_element?(view, program, "No answer") and idle?(view) end,
        %{"status" => &status(&1["id"], %{"account" => nil})}
      )

      # The page's own, and its fresh one: no third.
      assert asked_of(fake, row) == []
      assert asks(fake, row) == before + 2
      assert words(view, program <> " button") == ["Refresh", "Sign in"]
      Cyfr.Test.Sandbox.end_views()
    end

    # A login that ends while the page's own ask is out: that ask may have
    # read the account before it, so what the row says is of after it.
    test "a login that ends while the page asks is said as the program stands after it",
         %{conn: conn, ctx: ctx} do
      {fake, row, view, program} = codex!(conn, ctx)
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      _left = sign_in_terminal!(view)
      Cyfr.Test.Sandbox.end_views()
      flush_sessions()

      # The person comes back, and the page asks as it opens.
      {view, _html} = mount_athanor(conn, "/aqua")
      assert_receive {:session, "recv", %{"after" => 0, "session" => asked}, _fields}, 10_000
      ScriptedBackends.write_session(fake, asked, Jason.encode!(hello(row)))
      {^asked, %{"id" => id}} = sent!("status")
      ScriptedBackends.end_terminals(fake, row.id)
      settled(fn -> logins(ctx) == [] end, "the login ended")
      signed_out = status(id, %{"account" => "signed_out"})
      ScriptedBackends.write_session(fake, asked, Jason.encode!(signed_out))

      lists!(fake, row, fn ->
        has_element?(view, program <> ~s([data-state="signed_in"])) and idle?(view)
      end)

      assert has_element?(view, program, "Ready")
      Cyfr.Test.Sandbox.end_views()
    end

    # OpenCode's free models need no sign-in, as CYFR ships it knowing; one
    # that did not say how it stands says that instead, with its free ask, in
    # the window as on its row.
    test "OpenCode that did not say how it stands offers Refresh in the window too",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      stands!(ctx, row, account: :unknown)
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:refused, "OpenCode did not start."}}])
      assert has_element?(view, "#aqua-program-opencode", "No answer")
      render_click(view, "set_up", %{"program" => "opencode"})
      step = "#set-up-sign-in"
      assert has_element?(view, step, "No answer")
      refute has_element?(view, step, "No sign-in needed")
      assert has_element?(view, step, "OpenCode did not start.")
      view |> element(step <> ~s( [data-test="set-up-refresh"]), "Refresh") |> render_click()
      lists!(fake, row, fn -> has_element?(view, step, "No sign-in needed") and idle?(view) end)
      Cyfr.Test.Sandbox.end_views()
    end

    # Codex that could not be asked after its login is not said signed out:
    # the step and the row say how it did not answer, as after any check,
    # with its Refresh, and its answer after that one ends it.
    test "Codex that gives no answer after its sign-in is said so, on the step as on its row",
         %{conn: conn, ctx: ctx} do
      {fake, row, view, program} = codex!(conn, ctx)
      state = program <> ~s( [data-test="program-state"])
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_terminal!(view)
      view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()

      lists!(
        fake,
        row,
        fn -> idle?(view) and has_element?(view, "#set-up-sign-in", "No answer") end,
        {:refused, "OpenAI Codex could not say how it stands: its account could not be read."}
      )

      assert has_element?(view, state, "No answer")
      refute has_element?(view, "#set-up-window", "Not signed in yet")
      assert has_element?(view, "#set-up-sign-in", "its account could not be read")
      view |> element(~s([data-test="set-up-refresh"]), "Refresh") |> render_click()

      drives!(
        fake,
        row,
        fn -> idle?(view) and has_element?(view, ~s(#set-up-sign-in[data-done="true"])) end,
        %{
          "status" => &answered("status", &1["id"], listing(), row),
          "models" => &listed(&1["id"], listing(), row)
        }
      )

      Cyfr.Test.Sandbox.end_views()
    end

    # The person left CYFR's page for the vendor's and came back: the page
    # opened again hears the login they finished there end, and asks Codex
    # once; the page opened after that asks as it opens.
    test "a login finished after its page went is heard on the page opened again, which asks once",
         %{conn: conn, ctx: ctx} do
      {fake, row, view, program} = codex!(conn, ctx)
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      _left = sign_in_terminal!(view)
      Cyfr.Test.Sandbox.end_views()

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
      assert has_element?(view, program <> ~s([data-state="signed_out"]))
      before = asks(fake, row)
      ScriptedBackends.end_sessions(fake, row.id)
      flush_sessions()
      says = %{"status" => &answered("status", &1["id"], listing(), row)}
      signed_in? = fn -> has_element?(view, program <> ~s([data-state="signed_in"])) end
      drives!(fake, row, signed_in?, says)
      # Asked once how it stands, and then for the models step 2 offers.
      lists!(fake, row, fn -> idle?(view) end)
      assert asks(fake, row) == before + 2
      Cyfr.Test.Sandbox.end_views()
    end

    # With no room to start Codex after its login, it could not be asked:
    # the step and the row say so with Refresh, as for one that started
    # and did not answer.
    test "Codex that could not be started after its sign-in is said so, on the step as on its row",
         %{conn: conn, ctx: ctx} do
      {fake, _row, view, program} = codex!(conn, ctx)
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_terminal!(view)
      ScriptedBackends.refuse_once(fake, "open", "capacity")
      view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()

      settled(
        fn -> idle?(view) and has_element?(view, "#set-up-sign-in", "No answer") end,
        "the step's third answer"
      )

      assert has_element?(view, program <> ~s( [data-test="program-state"]), "No answer")
      assert has_element?(view, ~s([data-test="set-up-refresh"]), "Refresh")
      assert has_element?(view, "#set-up-sign-in", "It gave no answer.")
      refute has_element?(view, "#set-up-window", "Not signed in yet")
      Cyfr.Test.Sandbox.end_views()
    end

    # Close is the owner's to carry out: the page gone straight after it
    # leaves no login, though its terminal had still to open.
    test "Codex's sign-in closed while it opens is ended though the page goes straight after",
         %{conn: conn, ctx: ctx} do
      {fake, _row, view, program} = codex!(conn, ctx)
      ScriptedBackends.hold(fake, "open")
      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      assert_receive {:held, "open", service}, 5_000
      view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()
      GenServer.stop(view.pid)
      settled(fn -> logins(ctx) == [] end, "the login ended, its service not yet answered")
      send(service, :go)
      Cyfr.Test.Sandbox.end_views()
      assert logins(ctx) == []
    end

    # The program's own terminal, opened in its window, shown and attached
    # to, as its frame does once it stands.
    defp own!(view, name) do
      render_click(view, "set_up", %{"program" => name})
      own_terminal!(view)
      session = sign_in_terminal!(view)
      at = %{"session" => session, "rows" => 30, "cols" => 100}
      view |> element("#terminal-#{session}-screen") |> render_hook("terminal_ready", at)
      session
    end

    # How often the program was asked: each ask is a session of its own.
    defp asks(fake, row),
      do: Enum.count(ScriptedBackends.sessions(fake, row.id), fn {_id, s} -> s.mode == :run end)

    defp logins(ctx) do
      {:ok, running} = Opus.Programs.running(ctx)
      for %{session: session, sign_in: true} <- running, do: session
    end

    defp codex!(conn, ctx) do
      fake = backends!()
      row = brain_row!(ctx, "openai-codex")
      stands!(ctx, row, version: "0.179.0")
      program = "#aqua-program-openai-codex"
      {view, _html} = mount_athanor(conn, "/aqua")

      lists!(
        fake,
        row,
        fn -> has_element?(view, program <> ~s([data-state="signed_out"])) end,
        {:signed_out, @signed_out}
      )

      {fake, row, view, program}
    end

    # Set up's own terminal shows the person's running terminal of the row
    # when one runs, whichever open started it, so the kept folder never
    # runs a second of the program from here; once that terminal has
    # ended, it opens one of its own.
    test "Set up's own terminal shows the program's running terminal, and opens one only when none runs",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "claude-code")
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      home = row.id
      sign_in = ~s(#aqua-program-claude-code [data-test="sign-in"])
      window = "#set-up-window"
      signed_out = {:signed_out, @signed_out}
      ended = window <> ~s( [data-test="terminal-ended"])
      ended? = fn view -> has_element?(view, ended) end

      # The row's Sign in opens the window on its sign-in; its own terminal
      # comes, and nothing is asked beside it.
      own = fn view ->
        view |> element(sign_in) |> render_click()
        sign_in_closed!(view, fake, row)
        own_terminal!(view)
        session = sign_in_terminal!(view)
        refute_received {:session, "open", %{"mode" => "run"}, _fields}
        session
      end

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, signed_out}])
      first = own.(view)

      # A terminal opens under its lifetime's key, which its id is a handle of.
      key_of = fn id ->
        [{pid, _person}] = Registry.lookup(Opus.Programs.Registry, {:terminal, id})
        :sys.get_state(pid).lifetime.key
      end

      assert opened(home) == [key_of.(first)]
      Cyfr.Test.Sandbox.end_views()

      # The same on a page opened again shows the same terminal and opens none.
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, signed_out}])
      assert own.(view) == first
      assert opened(home) == []

      ScriptedBackends.end_sessions(fake, home)

      # Both read from one render: the end and the ask it starts land in
      # one, and two reads could pair the Sign in from before the end with
      # the end itself, leaving that ask unanswered.
      lists!(
        fake,
        row,
        fn ->
          page = view |> render() |> LazyHTML.from_fragment()

          Enum.all?([sign_in, ended], &(page |> LazyHTML.query(&1) |> Enum.any?())) and
            idle?(view)
        end,
        signed_out
      )

      Prima.Test.Wait.wait_until(
        fn -> Registry.lookup(Opus.Programs.Registry, {:terminal, first}) == [] end,
        5_000,
        "the first terminal to end"
      )

      # Back to the steps, its own terminal again opens one of its own.
      view |> element(window <> ~s( button[phx-click="steps"])) |> render_click()
      own_terminal!(view)
      settled(fn -> not ended?.(view) end, "a terminal of its own")
      second = sign_in_terminal!(view)
      refute second == first
      assert key_of.(second) in opened(home)
      Cyfr.Test.Sandbox.end_views()
    end

    # A crew member whose brain is a program names the row by its name.
    # While the athanor has no row of that name, its row says so as a turn
    # on it is refused, and offers the program's Set up; once the row
    # stands as a brain's and an editor's ask read it signed out, its
    # sign-in; once its status says it is signed in, it is ready. Either way
    # its models and efforts are the ones its program lists, read from the
    # row's driver when asked; before the row is there the member's own
    # model stands alone.
    test "a crew member on a program brain offers its Set up, then its sign-in, " <>
           "with the models and efforts its program lists",
         %{conn: conn, ctx: ctx} do
      fake = backends!()

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "coder",
          "title" => "Coder",
          "program" => "claude-code",
          "model" => "opus"
        })

      card = "#aqua-card-coder"
      state = card <> ~s( [data-test="member-state"])
      set_up = card <> ~s( [data-test="set-up"])
      {view, _html} = mount_athanor(conn, "/aqua")

      assert texts(view, card <> ~s( [data-test="program-refused"])) == [
               Prima.Refusal.message({:crew_unready, "Coder", :program_missing})
             ]

      assert has_element?(view, set_up, "Set up Claude Code")
      view |> element(set_up) |> render_click()
      assert has_element?(view, ~s(#set-up-window [data-test="set-up"]), "Set up Claude Code")
      view |> element(~s(#set-up-window [data-test="set-up-close"])) |> render_click()

      refute has_element?(view, card <> ~s( [data-test="sign-in"]))
      refute has_element?(view, card <> ~s( [data-test="connect"]))
      assert words(view, card <> ~s( [data-test="runs-on"])) == ["Claude Code · opus"]
      refute has_element?(view, "#aqua-card-coder-options")
      refute_received {:session, "open", _open, _fields}

      row = brain_row!(ctx, "claude-code")
      send_update_agents(view, load: true)
      reread_setup(view)
      settled(fn -> not has_element?(view, set_up) end, "the program's row read standing")

      # The row's driver refuses the listing, reading the account signed
      # out: the row offers its sign-in, the editor says it in the
      # refusal's words, and the member is not ready.
      edit!(view, "coder")

      lists!(
        fake,
        row,
        fn -> has_element?(view, card <> ~s( [data-test="listing-failed"]), @signed_out) end,
        {:signed_out, @signed_out}
      )

      assert has_element?(view, card <> ~s( [data-test="sign-in"]), "Sign in")
      assert has_element?(view, card <> ~s( [data-test="listing-failed"]), @signed_out)
      assert has_element?(view, state, "Needs sign-in")

      # The row's driver lists its program's models, for the person here:
      # each listing the page asks for is answered, until the card shows it.
      listed = [
        {"", "The program's default"},
        {"default", "Default (recommended)"},
        {"opus", "Opus"},
        {"haiku", "Haiku"}
      ]

      view |> element(card <> ~s( [data-test="list-again"])) |> render_click()
      lists!(fake, row, fn -> model_choices(view, "coder") == listed end)
      assert has_element?(view, state, "Ready")
      refute has_element?(view, card <> ~s( [data-test="sign-in"]))

      assert texts(view, "#aqua-card-coder-option-effort option") == [
               "default",
               "low",
               "high",
               "max"
             ]

      # A model it lists is the member's model, and only its model.
      view
      |> element("#aqua-card-coder-model")
      |> render_change(%{"name" => "coder", "brain" => "program", "value" => "haiku"})

      assert {:ok, %{"program" => "claude-code", "brain_ref" => nil, "model" => "haiku"}} =
               Cyfr.Test.AquaTool.call(ctx, %{"action" => "get", "name" => "coder"})
    end

    # The model a program takes when a member names none is marked among
    # the models it lists, and the program's default stays the empty
    # value: a member left on it follows whatever the program takes, so no
    # model is written for it.
    test "a program member's model list marks the program's default, and the empty value " <>
           "writes no model",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "claude-code")

      lists!(
        fake,
        row,
        fn -> has_element?(view, ~s(#aqua-card-claude-code-model option[value="haiku"])) end,
        {:default, "haiku"}
      )

      assert model_choices(view, "claude-code") == [
               {"", "The program's default"},
               {"default", "Default (recommended)"},
               {"opus", "Opus"},
               {"haiku", "Haiku (the program's default)"}
             ]

      model!(view, "claude-code", "")

      assert {:ok, %{"program" => "claude-code", "brain_ref" => nil, "model" => nil}} =
               get_agent(ctx, "claude-code")

      settled(
        fn -> has_element?(view, ~s(#aqua-card-claude-code-model option[value=""][selected])) end,
        "the program's default chosen"
      )
    end

    # A row of the member's program's name that stands but is no brain's,
    # disabled or not one a brain runs in (a bare harness among them), is
    # never read as not installed: no install is offered over it, and the
    # card says what to change on the Programs page.
    test "a program member whose row of that name stands disabled or unfit says so and offers no install",
         %{conn: conn, ctx: ctx} do
      {:ok, _idle} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "idle-claude",
          talk: "brain",
          home: "kept",
          enabled: false,
          command: "cyfr-claude-code claude",
          env: %{}
        })

      _bare = program_row!(ctx, "bare-claude", "npx -y @anthropic-ai/claude-code")

      for {name, program} <- [{"idle", "idle-claude"}, {"bare", "bare-claude"}] do
        {:ok, _} =
          Cyfr.Test.AquaTool.call(ctx, %{
            "action" => "create",
            "name" => name,
            "program" => program
          })
      end

      {view, _html} = mount_athanor(conn, "/aqua")

      for {name, program, state} <- [
            {"idle", "idle-claude", :program_disabled},
            {"bare", "bare-claude", :program_unfit}
          ] do
        card = "#aqua-card-" <> name
        assert has_element?(view, card, Prima.Refusal.message({:crew_unready, name, state}))
        refute has_element?(view, card <> ~s( a[data-test="install-program"]))
        refute has_element?(view, card <> ~s( [data-test="sign-in"]))
        refute has_element?(view, card, "not installed")

        [href] =
          view
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query(card <> ~s( a[data-test="open-program"]))
          |> LazyHTML.attribute("href")

        assert URI.decode_query(URI.parse(href).query) == %{"name" => program}
      end
    end

    test "the shipped soul offers no Delete; a crew member is disabled and enabled from its editor",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")

      refute has_element?(view, "#aqua-page > div:first-child button[phx-click=ask_removal]")
      refute has_element?(view, "#aqua-runs-on button[phx-click=ask_removal]")
      refute has_element?(view, "#aqua-runs-on button[phx-click=editor_set_disabled]")

      # The athanor's own: a Delete and a Disable.
      edit!(view, "explorer")
      assert has_element?(view, "#aqua-card-explorer", "yours")
      assert has_element?(view, "#aqua-card-explorer button[phx-click=ask_removal]", "Delete")

      view
      |> element("#aqua-card-explorer button[phx-click=editor_set_disabled]", "Disable")
      |> render_click()

      assert {:ok, %{"disabled" => true}} = get_agent(ctx, "explorer")

      # Still on the page — `list` drops it, the page does not — as
      # disabled, with the way back. The write answers before the section
      # re-reads, so the card is awaited.
      disabled = ~s(#aqua-card-explorer [data-test="member-state"])
      settled(fn -> has_element?(view, disabled, "Disabled") end, "the disabled row")

      view
      |> element("#aqua-card-explorer button[phx-click=editor_set_disabled]", "Enable")
      |> render_click()

      assert {:ok, %{"disabled" => false}} = get_agent(ctx, "explorer")
    end

    # The page wrote its own question; the owner's sentence is the one a
    # person reads, and what went is what the owner answers it removed.
    test "deleting a crew member asks in the owner's sentence and says what the owner removed",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "explorer")

      view
      |> element("#aqua-card-explorer button[phx-click=ask_removal]", "Delete")
      |> render_click()

      assert ask_card(view) == %{
               title: "Delete the crew member explorer?",
               sentence: "It cannot be brought back.",
               label: "Delete"
             }

      assert {:ok, _} = get_agent(ctx, "explorer")
      answer_ask(view)

      settled(fn -> not has_element?(view, "#aqua-card-explorer") end, "the card to go")
      assert {:error, _} = get_agent(ctx, "explorer")
      assert render(view) =~ "Deleted the crew member &#39;explorer&#39;."
    end

    test "restoring the shipped files reverts an edited soul and keeps what the athanor made",
         %{conn: conn, ctx: ctx} do
      {:ok, %{"content" => shipped_prompt, "content_digest" => digest}} = get_agent(ctx, "aqua")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "content" => "Answer in French.",
          "expected_digest" => digest
        })

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "scout"
        })

      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "Restore shipped files"

      view |> element("#aqua-restore button[phx-click=ask_restore_shipped]") |> render_click()

      assert ask_card(view) ==
               %{
                 title: "Reset Aqua's files?",
                 sentence: "Your changes to 1 file are lost.",
                 label: "Reset"
               }

      answer_ask(view)
      # The restore runs once the section has the answer, which it then shows.
      assert has_element?(view, "#aqua-restore-result")

      assert {:ok, %{"content" => ^shipped_prompt}} = get_agent(ctx, "aqua")
      assert {:ok, %{"name" => "scout"}} = get_agent(ctx, "scout")

      html = render(view)
      assert html =~ "aqua/aqua.md"
      assert html =~ "aqua/crew/scout.md"
      assert has_element?(view, "#aqua-restore-result", "Kept (1)")
    end

    # A restore puts an edited rules file back too, so the page names it
    # before the press, in the blurb and in what the press asks.
    test "restoring the shipped files names the rules file before it puts it back",
         %{conn: conn, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      shipped = File.read!(Path.expand("../../../../../seed/aqua/rules.md", __DIR__))
      {:ok, _} = Arca.Files.write(actor, "aqua/rules.md", "Answer in French.\n")

      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(
               view,
               "#aqua-restore p",
               "Aqua's own file and your rules file, aqua/rules.md, come with CYFR."
             )

      view |> element("#aqua-restore button[phx-click=ask_restore_shipped]") |> render_click()

      assert ask_card(view) ==
               %{
                 title: "Reset Aqua's files?",
                 sentence: "Your changes to 1 file are lost.",
                 label: "Reset"
               }

      assert {:ok, %{content: "Answer in French.\n"}} = Arca.Files.read(actor, "aqua/rules.md")
      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result")

      assert {:ok, %{content: ^shipped}} = Arca.Files.read(actor, "aqua/rules.md")
      assert has_element?(view, "#aqua-restore-result", "aqua/rules.md")
    end

    test "S25 full reset after editing the prompt tells the truth about switched-off tools",
         %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)
      {tools, _} = mount_permissions(conn)

      tools
      |> element(entry_box("#aqua-group-family-execution", "execution.run"))
      |> render_click()

      {view, _} = mount_athanor(conn, "/aqua")

      view
      |> with_target("#aqua-agents")
      |> render_click("editor_edit_prompt", %{"name" => "aqua"})

      view |> form("#prompt-editor form", %{"content" => "# Mine"}) |> render_submit()
      assert {:ok, %{"tools" => before, "content" => "# Mine"}} = get_agent(ctx, "aqua")
      refute "execution.run" in before

      view |> element("#aqua-restore button[phx-click=ask_restore_all]") |> render_click()
      assert ask_card(view).sentence == "Your changes to 1 file are lost."
      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result")
      assert {:ok, %{"tools" => restored}} = get_agent(ctx, "aqua")

      refute "execution.run" in restored
    end

    test "S25 the reset promise when only the crew member and tool choice have changed",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)
      :ok = Cyfr.Test.AquaTool.switch!(ctx, "execution.run")
      assert {:ok, %{"tools" => before}} = get_agent(ctx, "aqua")
      refute "execution.run" in before
      {view, _} = mount_athanor(conn, "/aqua")
      view |> element("#aqua-restore button[phx-click=ask_restore_all]") |> render_click()

      assert ask_card(view).sentence ==
               "1 crew member and your changes to 1 file are lost for good. " <>
                 "Aqua also stops until you choose what it runs on."

      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result")
      assert {:ok, %{"tools" => restored}} = get_agent(ctx, "aqua")

      refute "execution.run" in restored
    end

    test "removing everything the athanor made deletes a crew member it made too",
         %{conn: conn, ctx: ctx} do
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "scout"
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "scout")
      assert has_element?(view, "#aqua-card-scout", "yours")

      view |> element("#aqua-restore button[phx-click=ask_restore_all]") |> render_click()

      # The crew it deletes stands on the card before the press.
      assert ask_card(view) ==
               %{
                 title: "Reset Aqua and delete your crew?",
                 sentence: "1 crew member is lost for good.",
                 label: "Reset and delete"
               }

      assert {:ok, _} = get_agent(ctx, "scout")
      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result")

      assert {:error, _} = get_agent(ctx, "scout")
      settled(fn -> not has_element?(view, "#aqua-card-scout") end, "the scout card to go")
      refute has_element?(view, "#aqua-card-scout")
      assert has_element?(view, "#aqua-restore-result", "aqua/crew/scout.md")
    end

    # The card said nothing goes, and its press restored a rules
    # edit made in another tab after it: a reset takes no more than its
    # card showed, and anything changed since refuses it whole.
    test "a restore whose card said Nothing keeps a rules edit made after the card",
         %{conn: conn, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      view |> element("#aqua-restore button[phx-click=ask_restore_shipped]") |> render_click()
      assert %{title: "Reset Aqua's files?", sentence: nil} = ask_card(view)

      {:ok, _} = Arca.Files.write(actor, "aqua/rules.md", "A change after the card.\n")
      answer_ask(view)

      assert render(view) =~ "changed since you were shown it"

      assert {:ok, %{content: "A change after the card.\n"}} =
               Arca.Files.read(actor, "aqua/rules.md")

      refute has_element?(view, "#aqua-restore-result")
    end

    # Remove everything drew what it reverted and not what it kept, and a
    # named reset said only what it restored.
    test "a full and a named reset each draw what they reverted and what they kept",
         %{conn: conn, ctx: ctx} do
      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "create", "name" => "scout"})
      {view, _html} = mount_athanor(conn, "/aqua")
      view |> element("#aqua-restore button[phx-click=ask_restore_all]") |> render_click()
      assert ask_card(view).sentence == "1 crew member is lost for good."
      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result", "scout.md")
      assert has_element?(view, "#aqua-restore-result", "Kept (0)")

      # A crew member of a seed of the test's own, held and then edited:
      # its card offers Revert to shipped, a reset by its name.
      seed = Cyfr.Test.SeedBundle.isolate_from!(Application.fetch_env!(:arca, :seed_path))
      File.mkdir_p!(Path.join(seed, "aqua/crew"))
      File.write!(Path.join(seed, "aqua/crew/guide.md"), "---\ntitle: Guide\n---\n")

      {:ok, %{takes: %{"shown" => shown}}} =
        Sanctum.Catalog.describe(ctx, "aqua.reset", %{"name" => "guide"})

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "reset", "name" => "guide", "shown" => shown})

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "guide", "title" => "Mine"})

      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "guide")

      view
      |> element("#aqua-card-guide button[phx-click=ask_removal]", "Revert to shipped")
      |> render_click()

      assert ask_card(view) == %{
               title: "Reset guide?",
               sentence: "Your changes to it are lost.",
               label: "Reset"
             }

      answer_ask(view)

      settled(
        fn -> render(view) =~ "Restored to what ships: aqua/crew/guide.md. Kept: nothing." end,
        "the named reset's receipt"
      )
    end

    test "a crew member made here is offered the soul's tools and holds none of its own",
         %{conn: conn, ctx: ctx} do
      {:ok, %{"tools" => soul_tools}} = get_agent(ctx, "aqua")
      assert soul_tools != []
      :ok = open_brain!(ctx)

      {view, _html} = mount_athanor(conn, "/aqua")

      make!(view, "#aqua-new-member", "scout", "reagent:openai", "open-1")
      made!(view, "scout")

      assert {:ok, %{"type" => "crew", "tools" => ^soul_tools}} = get_agent(ctx, "scout")

      assert {:ok, %{"tools" => ^soul_tools}} = get_agent(ctx, "aqua")

      {:ok, bytes} =
        Arca.get(Sanctum.Context.actor(ctx), Aqua.Files.Path.crew_file("scout"))

      refute bytes =~ "tools:"
      # Nor a prompt: its file is its frontmatter alone, its title and what
      # it runs on.
      assert bytes ==
               "---\ntitle: scout\nbrain_ref: r:local.openai\nmodel: open-1\n---\n"

      # Its card says what it is good at and what to avoid, and edits no
      # capabilities, which are the soul's, and no prompt, which only the
      # soul has.
      edit!(view, "scout")
      assert has_element?(view, "#aqua-card-scout-description")
      assert has_element?(view, "#aqua-card-scout-avoid")
      refute has_element?(view, "#aqua-card-scout [phx-click=editor_edit_prompt]")
      assert has_element?(view, "#aqua-advanced [phx-click=editor_edit_prompt]", "Edit prompt")

      assert has_element?(
               view,
               "#aqua-card-scout",
               "Offered Aqua's tools on every job."
             )

      refute has_element?(view, "#aqua-card-scout input[phx-click=editor_toggle_capability]")
      {tools, _html} = mount_permissions(conn)
      assert has_element?(tools, "#aqua-may-use input[phx-click=editor_toggle_capability]")
    end

    test "the pinned page is written from the page and is what the soul reads",
         %{conn: conn, ctx: ctx} do
      # The athanor's one pinned page is `about-you`.
      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "About you"
      assert html =~ "Nothing pinned yet."

      # The page read the page nothing has written yet, and the call log
      # holds that read as answered, never as a failed one.
      {:ok, reads} = Sanctum.CallLog.list(ctx, tool: "notes")
      assert [%{status: "success"} | _] = Enum.filter(reads, &(&1.action == "read"))
      assert Enum.reject(reads, &(&1.status == "success")) == []

      view |> with_target("#aqua-notes-section") |> render_click("about_edit", %{})

      view
      |> form("#aqua-about form", %{"content" => "We ship on Fridays."})
      |> render_submit()

      assert render(view) =~ "We ship on Fridays."
      assert {:ok, %{name: "about-you", content: "We ship on Fridays."}} = Aqua.Notes.pinned(ctx)

      # The pinned page is not a note in the drawer.
      refute has_element?(view, "#aqua-notes button[phx-value-name=about-you]")
    end

    test "a page Aqua wrote says so; learned in a deleted thread it is marked with Remove, " <>
           "which removes it as read and no newer page",
         %{conn: conn, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, learned} = Arca.Test.Days.thread(actor)

      by_aqua = [kept_by: Prima.Author.agent(), thread: learned.id]

      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Flies to Lisbon.", by_aqua)

      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "Flies to Lisbon."
      assert has_element?(view, "#aqua-about-by", "Written by Aqua. Edit it to make it yours.")
      refute has_element?(view, "#aqua-about-deleted")

      {:ok, _} = Arca.Test.Deletion.delete(actor, learned.id)
      {view, html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, "#aqua-about-deleted", "a thread that has since been deleted")
      assert html =~ "Flies to Lisbon."

      # A page written after the section read it is not what Remove removes.
      view |> with_target("#aqua-notes-section") |> render_click("ask_about_remove", %{})

      assert ask_card(view) == %{
               title: "Remove the about-you page?",
               sentence: nil,
               label: "Remove"
             }

      view |> element(~s(#system-layer [data-test="prompt-dismiss"])) |> render_click()
      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Flies to Lisbon on the 3rd.", by_aqua)
      html = view |> with_target("#aqua-notes-section") |> render_click("about_remove", %{})
      assert html =~ "Could not remove it"
      assert {:ok, %{content: "Flies to Lisbon on the 3rd."}} = Aqua.Notes.pinned(ctx)

      # Read again, Remove removes it.
      assert has_element?(view, "#aqua-about-deleted")
      view |> with_target("#aqua-notes-section") |> render_click("about_remove", %{})
      assert :none = Aqua.Notes.pinned(ctx)
      assert render(view) =~ "Nothing pinned yet."
    end

    test "a save over a page Aqua wrote since the editor opened is refused and keeps Aqua's",
         %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Prefers mornings.")
      {view, _html} = mount_athanor(conn, "/aqua")
      view |> with_target("#aqua-notes-section") |> render_click("about_edit", %{})

      {:ok, _} =
        Aqua.Notes.pin(ctx, "about-you", "Prefers mornings and tea.",
          kept_by: Prima.Author.agent()
        )

      html =
        view |> form("#aqua-about form", %{"content" => "Prefers evenings."}) |> render_submit()

      assert html =~ "Could not pin that"
      assert {:ok, %{content: "Prefers mornings and tea."}} = Aqua.Notes.pinned(ctx)
    end

    test "the pinned editor counts bytes, and the tool's refusal over the cap is the flash",
         %{conn: conn, ctx: ctx} do
      cap = Aqua.Notes.pin_max_bytes()
      # Two bytes a character: well under the cap in characters, over it in bytes.
      too_long = String.duplicate("é", div(cap, 2) + 10)
      assert String.length(too_long) < cap
      assert byte_size(too_long) > cap

      {view, _html} = mount_athanor(conn, "/aqua")
      view |> with_target("#aqua-notes-section") |> render_click("about_edit", %{})

      html =
        view
        |> with_target("#aqua-notes-section")
        |> render_click("about_change", %{"content" => too_long})

      assert html =~ "#{byte_size(too_long)} / #{cap} bytes"
      assert has_element?(view, "#aqua-about-bytes.text-status-error")

      html = view |> form("#aqua-about form", %{"content" => too_long}) |> render_submit()
      assert html =~ "Could not pin that"
      assert html =~ "at most #{cap} bytes"
      assert :none = Aqua.Notes.pinned(ctx)
    end

    test "the notes drawer lists what was kept here, opens one, and forgets on request",
         %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.keep(ctx, "plan", "Ship Friday.\nThen rest.")

      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "plan"
      refute html =~ "Ship Friday."

      assert view
             |> with_target("#aqua-notes-section")
             |> render_click("note_open", %{"name" => "plan"}) =~
               "Ship Friday."

      view
      |> with_target("#aqua-notes-section")
      |> render_click("note_forget", %{"name" => "plan"})

      refute render(view) =~ "Ship Friday."
      assert {:ok, %{notes: notes}} = Aqua.Notes.list(ctx)
      refute Enum.any?(notes, &(&1.name == "plan"))
    end

    # A refused list read as "Nothing kept yet", and a refused page as an
    # empty one with an editor to write over it.
    test "notes and a pinned page the store cannot give say so, and offer no editor",
         %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.keep(ctx, "plan", "Ship Friday.")
      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "We plan a trip.", [], revision: 0)
      Arca.Repo.query!("DROP TABLE fenced_documents")

      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(view, "#aqua-notes-unread", "The notes could not be read")
      refute has_element?(view, "#aqua-notes", "Nothing kept yet.")
      assert has_element?(view, "#aqua-about-unread", "The page could not be read")
      refute has_element?(view, "#aqua-about button[phx-click=about_edit]")
      refute has_element?(view, "#aqua-about", "Nothing pinned yet.")
    end

    # The list was its first page alone: note 101 was never reachable.
    test "the notes list reads on past its first page", %{conn: conn, ctx: ctx} do
      for n <- 1..101,
          do: {:ok, _} = Aqua.Notes.keep(ctx, "n" <> String.pad_leading("#{n}", 3, "0"), "x")

      {view, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, "#aqua-notes button[phx-value-name=n100]")
      refute has_element?(view, "#aqua-notes button[phx-value-name=n101]")

      view |> element("#aqua-notes-more") |> render_click()

      assert has_element?(view, "#aqua-notes button[phx-value-name=n101]")
      assert has_element?(view, "#aqua-notes button[phx-value-name=n001]")
      refute has_element?(view, "#aqua-notes-more")
    end

    # A refresh after an unrelated forget moved the open editor's
    # revision, so a blank save erased a page pinned elsewhere since.
    test "an open page editor saves against the page it opened with, whatever refreshes under it",
         %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.keep(ctx, "plan", "Dinner.")
      {view, _html} = mount_athanor(conn, "/aqua")
      view |> with_target("#aqua-notes-section") |> render_click("about_edit", %{})

      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Newer text.", [], revision: 0)
      view |> element("#aqua-notes button[phx-click=ask_note_forget]") |> render_click()
      answer_ask(view)
      assert {:error, _} = Aqua.Notes.read(ctx, "plan")

      assert has_element?(view, "#aqua-about-form")
      view |> form("#aqua-about-form", %{"content" => ""}) |> render_submit()
      assert {:ok, %{content: "Newer text."}} = Aqua.Notes.pinned(ctx)
    end

    # An Edit event queued behind the refused read opened a blank editor
    # over a page that was never read.
    test "an Edit that arrives after a refused read opens no editor", %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Read me.", [], revision: 0)
      Arca.Repo.query!("DROP TABLE fenced_documents")
      {view, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, "#aqua-about-unread")
      view |> with_target("#aqua-notes-section") |> render_click("about_edit", %{})
      refute has_element?(view, "#aqua-about-form")
    end

    # A second Show more read page one again and appended it.
    test "Show more pressed twice appends the next page once", %{conn: conn, ctx: ctx} do
      for n <- 1..101, do: {:ok, _} = Aqua.Notes.keep(ctx, "n#{n}", "x")
      {view, _html} = mount_athanor(conn, "/aqua")

      for _ <- 1..2,
          do: view |> with_target("#aqua-notes-section") |> render_click("notes_more", %{})

      assert view |> element("#aqua-notes summary") |> render() =~ "(101)"
      refute has_element?(view, "#aqua-notes-more")
    end

    test "forgetting a note is asked in its title alone", %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.keep(ctx, "plan", "Dinner.")
      {view, _html} = mount_athanor(conn, "/aqua")
      view |> element("#aqua-notes button[phx-click=ask_note_forget]") |> render_click()

      assert ask_card(view) == %{
               title: "Forget the note plan?",
               sentence: nil,
               label: "Forget"
             }
    end

    test "a note write refreshes the drawer", %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.keep(ctx, "plan", "Ship Friday.")

      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "plan"

      # Kept out of band after the page loaded: the drawer is stale until
      # a write from the page refreshes it.
      {:ok, _} = Aqua.Notes.keep(ctx, "retro", "Rest Monday.")
      refute render(view) =~ "retro"

      # The write answers, then the drawer reloads on its own message.
      assert view
             |> with_target("#aqua-notes-section")
             |> render_click("note_forget", %{"name" => "plan"}) =~
               "Forgot the note: plan"

      assert has_element?(view, "#aqua-notes button[phx-value-name=retro]")
      refute has_element?(view, "#aqua-notes button[phx-value-name=plan]")
    end

    test "the first paint is the frame and its spinner — no empty state the load has not earned",
         %{conn: conn} do
      html = conn |> get(athanor_path("/aqua")) |> html_response(200)
      assert html =~ "Loading Aqua…"

      for line <- [
            "own file is missing",
            "Nothing pinned yet.",
            "Nothing kept yet.",
            "No scrolls here.",
            "Shipped files",
            "New crew member",
            "to make a crew member"
          ] do
        refute html =~ line, "the dead render says #{inspect(line)}"
      end

      # Loaded, the sections are there, and where a member is made with
      # them: with no program or key connected, the programs and keys stand
      # with the way to make one, in place of a form that could make nothing.
      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "Shipped files"
      assert has_element?(view, "#aqua-about")
      assert has_element?(view, "#aqua-notes")
      {tools, _html} = mount_permissions(conn)
      assert has_element?(tools, "#aqua-scrolls")
      assert has_element?(view, "#aqua-programs")
      refute has_element?(view, "#aqua-new-member")
      refute has_element?(view, "#aqua-new-member-open")
      assert has_element?(view, ~s([data-test="new-member-waits"]))
    end

    # A store that cannot give the agents: the page says so in place of the
    # cards, the new-member form and the missing soul's note, and offers no
    # model to install or connect. One that answers with no agents is an
    # athanor with no soul, as before.
    @tag :capture_log
    test "an agents list that cannot be read says so, and offers nothing to create or connect",
         %{conn: conn} do
      storage!(PrismWeb.AquaLiveTest.UnreadableCrew)
      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(
               view,
               ~s([data-test="agents-unavailable"]),
               "Aqua and its crew members cannot be read right now — try again."
             )

      refute render(view) =~ "own file is missing"
      refute has_element?(view, ~s(#aqua-new-member, [data-test="new-member-waits"]))
      refute has_element?(view, "button[phx-click=install_brain]")
    end

    test "a store that answers with no agents still says Aqua's own file is missing", %{
      conn: conn,
      ctx: ctx
    } do
      # Every agent the fill shipped goes, unit by unit, as a reset of the
      # whole root would take them.
      assert :ok =
               Arca.Overlay.with_internal_writes(fn ->
                 Arca.delete_tree(Sanctum.Context.actor(ctx), ["aqua"])
               end)

      # Another attempt holds the athanor's claim, so a read of its agents
      # seeds no Aqua again (`Aqua.Files.Seed`): the store answers as the
      # delete left it.
      {:ok, _held} =
        Arca.ProvisioningClaims.claim(
          Sanctum.Context.actor(ctx),
          "boot_elsewhere/seed_held",
          "first_need",
          60_000,
          :none
        )

      {view, _html} = mount_athanor(conn, "/aqua")

      assert render(view) =~ "own file is missing"
      refute has_element?(view, ~s([data-test="agents-unavailable"]))
    end

    test "a crew member drawn while Aqua's own file is missing offers no Run Aqua on", %{
      conn: conn,
      ctx: ctx
    } do
      assert :ok =
               Arca.Overlay.with_internal_writes(fn ->
                 Arca.delete_tree(Sanctum.Context.actor(ctx), ["aqua"])
               end)

      # Another attempt holds the athanor's claim, so a read of its agents
      # seeds no Aqua again (`Aqua.Files.Seed`): the crew member the person
      # made is no unit that ships.
      {:ok, _held} =
        Arca.ProvisioningClaims.claim(
          Sanctum.Context.actor(ctx),
          "boot_elsewhere/seed_held",
          "first_need",
          60_000,
          :none
        )

      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")

      assert render(view) =~ "own file is missing"
      assert has_element?(view, "#aqua-card-explorer")
      refute has_element?(view, "#aqua-runs-on-form")
    end

    test "a brain the athanor does not hold is offered an Install, which refuses while it cannot be fetched",
         %{conn: conn, ctx: ctx} do
      # The soul names a model reagent nothing here holds, which the seed
      # does not ship either: the page says so and offers to fetch it,
      # rather than leaving a dead end.
      :ok = soul_names_missing_brain!(ctx)

      # The soul's card: a crew member whose brain is not here says so on
      # its own card.
      {view, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, "#aqua-card-aqua", "not installed here yet")
      assert has_element?(view, "#aqua-card-aqua button[phx-click=install_brain]")

      before = Task.Supervisor.children(Prism.TaskSupervisor)

      view
      |> element("#aqua-card-aqua button[phx-click=install_brain]")
      |> render_click()

      fetch = page_tasks(view, before)

      # The click only starts the fetch; its refusal reaches the page when
      # the task answers. The page tells the section which install ended
      # while it serves that answer, so a render asked for once the refusal
      # shows is served after the section has heard.
      Prima.Test.Wait.wait_until(
        fn -> shows?(view, "[data-phx-main]", "Could not install") end,
        5_000,
        "the install's refusal"
      )

      # The button comes back: a refused fetch must not leave the page
      # showing "Installing…" with nothing to click.
      refute shows?(view, "[data-phx-main]", "Installing…")

      assert has_element?(
               view,
               "#aqua-card-aqua button[phx-click=install_brain]:not([disabled])"
             )

      # The fetch has answered; it is gone before the sandbox it queried is
      # released.
      Prima.Test.Wait.wait_until(
        fn -> not Enum.any?(Task.Supervisor.children(Prism.TaskSupervisor), &(&1 in fetch)) end,
        5_000,
        "the install's fetch to end"
      )
    end

    test "an install that lands leaves the model asking for a key, not asking to be installed",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      :ok = soul_names_brain!(ctx, ref)

      {view, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, "#aqua-card-aqua", "not installed here yet")

      # What a pull that succeeds leaves behind: the row, with a required
      # need and no key saved for it yet.
      publish_brain!(ctx, "openai", %{
        "api_key" => %{
          "type" => "api_key:newmodel.test",
          "reason" => "to call the model with your key",
          "fields" => ["NEWMODEL_API_KEY"],
          "required" => true,
          "hosts" => ["api.newmodel.example"]
        }
      })

      # The install task answers under the focus it started with, with the
      # owner's receipt: the version it resolved and a dependency it could
      # not pull, which the page says as a warning.
      tag = CyfrWeb.ContextGuard.capture(:sys.get_state(view.pid).socket)

      send(
        view.pid,
        {:brain_installed, tag, ref,
         {:ok, %{entry_ref: "r:local.openai:1.0.0", failed_pulls: ["r:local.tokenizer:2.0.0"]}}}
      )

      html = settled_render(view)
      assert html =~ "Pulled openai 1.0.0."

      assert has_element?(
               view,
               ~s(#aqua-card-aqua [data-test="pull-receipt-failed"][role="alert"]),
               "Could not pull its dependency tokenizer 2.0.0"
             )

      refute has_element?(view, "#aqua-card-aqua", "not installed here yet")
      assert has_element?(view, "#aqua-card-aqua", "the model has no key yet")
      refute has_element?(view, "#aqua-card-aqua button[phx-click=install_brain]")

      # And the way on is live: Connect leads to the key rows, which list
      # the release that landed with what it needs, and its row's Add key
      # leads to the Vault page, where the key is made.
      assert has_element?(view, ~s(#aqua-card-aqua a[data-test="connect"][href="#aqua-keys"]))
      assert has_element?(view, "#aqua-key-openai", "to call the model with your key")
      route = Sanctum.Tenancy.Athanors.route_slug(seated_athanor())

      assert has_element?(
               view,
               ~s(#aqua-key-openai a[data-test="add-key"][href="/a/#{route}/vault?need=r%3Alocal.openai"]),
               "Add key"
             )
    end

    # The row of a brain whose key is saved, in each state the page can
    # hold for it (`PrismWeb.AquaLive.programs_panel/1`): only a provider
    # that listed models says how many, and only a refused key of the
    # person's own is theirs to replace.
    test "a saved key reads one state at a time: asked, not listed yet, models listed, no models, " <>
           "no answer, or not connected with the way to replace it" do
      brain = %{
        provider: "openai",
        ref: "r:local.openai",
        need: %{qualifier: "keyed.test", reason: nil},
        state: :ready,
        shared: nil
      }

      row = fn assigns ->
        tree =
          %{providers: {:ok, [brain]}}
          |> Map.merge(assigns)
          |> panel_html()
          |> LazyHTML.from_fragment()

        words = fn selector ->
          tree
          |> LazyHTML.query(selector)
          |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
        end

        %{
          state: words.(~s(#aqua-key-openai [data-test="key-state"])),
          replace: words.(~s(#aqua-key-openai [data-test="replace-key"]))
        }
      end

      # The page's first listing is still out.
      assert row.(%{models_loaded: false}) == %{state: ["Asking…"], replace: []}

      # The listing came back with nothing for it: no answer of the
      # person's covers its line yet.
      assert row.(%{}) == %{state: ["Not listed yet"], replace: []}

      assert row.(%{models_by_provider: %{"openai" => ["m-1", "m-2"]}}) ==
               %{state: ["2 models listed"], replace: []}

      # The key was taken and there is nothing to choose.
      assert row.(%{models_by_provider: %{"openai" => []}}) == %{
               state: ["No models"],
               replace: []
             }

      # No answer is not a refused key: nothing to replace.
      assert row.(%{model_errors: %{"openai" => "the listing did not answer"}}) ==
               %{state: ["No answer"], replace: []}

      refused = %{model_refused: %{"openai" => "invalid x-api-key"}}

      assert row.(refused) ==
               %{
                 state: ["Not connected"],
                 replace: ["If the key is wrong, replace it in the Vault with its Rotate button."]
               }

      # The link is the Vault's, on the words that name it.
      assert Map.merge(%{providers: {:ok, [brain]}}, refused)
             |> panel_html()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(~s([data-test="replace-key"] a[href="/a/home/vault"]))
             |> LazyHTML.text() == "replace it in the Vault"

      # A key someone shared is not the person's to replace, and while it
      # is asked the row says only that.
      shared = %{brain | shared: %{owner: "Mira", person_daily: nil}}

      assert row.(Map.put(refused, :providers, {:ok, [shared]})) ==
               %{state: ["Not connected"], replace: []}

      assert %{state: ["Asking…"]} = row.(%{providers: {:ok, [shared]}, models_loaded: false})
      assert %{state: ["Not listed yet"]} = row.(%{providers: {:ok, [shared]}})

      # A brain that takes no key has none saved and none to replace.
      keyless = %{brain | need: nil}
      assert %{state: ["Ready"]} = row.(%{providers: {:ok, [keyless]}})

      assert row.(Map.put(refused, :providers, {:ok, [keyless]})) ==
               %{state: ["Not connected"], replace: []}

      # Beside a refused or unanswered row's words, what its provider said,
      # as text, the Rotate line kept; no other row says one.
      said = fn assigns ->
        %{providers: {:ok, [brain]}}
        |> Map.merge(assigns)
        |> panel_html()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#aqua-key-openai [data-test="key-answer"]))
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
      end

      assert said.(refused) == ["invalid x-api-key"]
      assert said.(Map.put(refused, :providers, {:ok, [shared]})) == ["invalid x-api-key"]

      assert said.(%{model_errors: %{"openai" => "500 <i>Internal</i> Server Error"}}) ==
               ["500 <i>Internal</i> Server Error"]

      assert said.(%{}) == []
      assert said.(%{models_by_provider: %{"openai" => ["m-1"]}}) == []
    end

    # OpenRouter lists its models to any key, a made-up one included, so a
    # listing proves nothing of the key: the row says what was shown and
    # never that the key works. Add key and Change key carry the brain's
    # reference to the Vault's form, which reads its declared need there,
    # and the row's line about the key is shown whole.
    test "a key's row says how many models were listed, never connected, and its way to the " <>
           "Vault carries the brain's need" do
      need = %{
        qualifier: "openrouter.ai",
        reason: "to call the OpenRouter API with your key (openrouter.ai/settings/keys)"
      }

      brain = %{
        provider: "openrouter",
        ref: "r:local.openrouter",
        need: need,
        state: :ready,
        shared: nil
      }

      listed = for n <- 1..466, do: "vendor/model-#{n}"

      html =
        panel_html(%{providers: {:ok, [brain]}, models_by_provider: %{"openrouter" => listed}})

      text = fn tree, selector ->
        tree
        |> LazyHTML.query(selector)
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
      end

      state = ~s(#aqua-key-openrouter [data-test="key-state"])
      listed_tree = LazyHTML.from_fragment(html)

      assert text.(listed_tree, state) == ["466 models listed"]
      refute html =~ "Connected"

      vault = "/a/home/vault?" <> URI.encode_query(%{"need" => "r:local.openrouter"})

      assert listed_tree
             |> LazyHTML.query(~s(#aqua-key-openrouter a[data-test="change-key"]))
             |> LazyHTML.attribute("href") == [vault]

      # A key never listed in this view says so, not that it was never asked.
      unlisted = %{providers: {:ok, [brain]}} |> panel_html() |> LazyHTML.from_fragment()
      assert text.(unlisted, state) == ["Not listed yet"]

      missing =
        %{providers: {:ok, [%{brain | state: :needs_key}]}}
        |> panel_html()
        |> LazyHTML.from_fragment()

      assert missing
             |> LazyHTML.query(~s(#aqua-key-openrouter a[data-test="add-key"]))
             |> LazyHTML.attribute("href") == [vault]

      # The line about the key, whole, cut by nothing and hidden at no width.
      line = ~s(#aqua-key-openrouter [data-test="key-need"])
      assert text.(missing, line) == ["a key: " <> need.reason]
      [class] = missing |> LazyHTML.query(line) |> LazyHTML.attribute("class")
      classes = String.split(class)
      refute "truncate" in classes
      refute Enum.any?(classes, &(&1 == "hidden" or String.ends_with?(&1, ":hidden")))

      # The words a person reads of OpenRouter's listing, as 2.0.4 ships them:
      # it needs no key, and nothing says it lists what a key reaches.
      seed = Path.expand("../../../../../seed/entries/local/r/openrouter/2.0.4", __DIR__)
      manifest = seed |> Path.join("cyfr-manifest.json") |> File.read!() |> Jason.decode!()
      readme = File.read!(Path.join(seed, "README.md"))
      [models] = manifest["examples"]["model:chat/chat@1.0.0#models"]
      [_, described] = manifest["examples"]["model:chat/chat@1.0.0#describe"]

      for said <- [manifest["description"], models["description"], described["description"]] do
        assert said =~ "needs no key"
        refute said =~ ~r/key reaches|takes the key/
      end

      assert readme =~ "`models` lists OpenRouter's models"
      refute readme =~ ~r/key reaches|takes the key/
    end

    # A key's List its models (`PrismWeb.AquaLive.programs_panel/1`): offered
    # where no answer of the person's covers the key yet, gone while it is
    # out and disabled on every other key, and offered again beside the
    # answer's own sentence when its run listed nothing, the person's no
    # among them; the catalogue's refused row is the catalogue's alone, with
    # no press.
    test "a key's List its models: offered never asked, out while asking, and again beside " <>
           "the sentence its run answered" do
      brain = %{
        provider: "openai",
        ref: "r:local.openai",
        need: %{qualifier: "keyed.test", reason: nil},
        state: :ready,
        shared: nil
      }

      row = fn assigns ->
        tree =
          %{providers: {:ok, [brain]}}
          |> Map.merge(assigns)
          |> panel_html()
          |> LazyHTML.from_fragment()

        words = fn selector ->
          tree
          |> LazyHTML.query(selector)
          |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
        end

        %{
          state: words.(~s(#aqua-key-openai [data-test="key-state"])),
          buttons:
            words.(
              ~s(#aqua-key-openai [data-test="list-models"], #aqua-key-openai [data-test="change-key"])
            ),
          replace: words.(~s(#aqua-key-openai [data-test="replace-key"]))
        }
      end

      assert row.(%{}) ==
               %{
                 state: ["Not listed yet"],
                 buttons: ["List its models", "Change key"],
                 replace: []
               }

      assert row.(%{key_asks: %{"openai" => {:asking, make_ref(), 1}}}) ==
               %{state: ["Asking…"], buttons: ["Change key"], replace: []}

      no = "The person answered no to this call"

      assert row.(%{key_asks: %{"openai" => {:failed, no}}}) ==
               %{state: [no], buttons: ["List its models", "Change key"], replace: []}

      assert row.(%{key_asks: %{"openai" => {:failed, "invalid x-api-key"}}}) ==
               %{
                 state: ["invalid x-api-key"],
                 buttons: ["List its models", "Change key"],
                 replace: []
               }

      # A sentence is text, never markup.
      assert row.(%{key_asks: %{"openai" => {:failed, "<b>500</b> Internal Server Error"}}}) ==
               %{
                 state: ["<b>500</b> Internal Server Error"],
                 buttons: ["List its models", "Change key"],
                 replace: []
               }

      # A shared key has no Change key; its press is the same.
      shared = %{brain | shared: %{owner: "Mira", person_daily: nil}}

      assert row.(%{providers: {:ok, [shared]}, key_asks: %{"openai" => {:failed, no}}}) ==
               %{state: [no], buttons: ["List its models"], replace: []}

      # Another key's press out: this one's is shown, disabled.
      other = %{brain | provider: "openrouter", ref: "r:local.openrouter"}

      disabled =
        %{providers: {:ok, [brain, other]}, key_asks: %{"openrouter" => {:asking, make_ref(), 1}}}
        |> panel_html()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#aqua-key-openai [data-test="list-models"][disabled]))

      assert Enum.count(disabled) == 1

      # The catalogue's own refused row offers no press.
      assert %{state: ["Not connected"], buttons: ["Change key"]} =
               row.(%{model_refused: %{"openai" => "invalid x-api-key"}})

      # A brain that takes no key is never asked by a press.
      assert %{state: ["Ready"], buttons: []} = row.(%{providers: {:ok, [%{brain | need: nil}]}})
    end

    # A member's row reads its key as the key's row reads it, and Aqua on
    # it reads the same.
    test "a crew member on a key whose provider is not connected is not ready, and says why in " <>
           "the key row's words",
         %{conn: conn, ctx: ctx} do
      # Aqua as it ships.
      aqua_shipped!(ctx)
      ref = "r:local.openai"
      publish_brain!(ctx, "openai", %{})
      remember_catalogue!(%{"openai" => ["m-1"]}, %{"openai" => ref})

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "scout",
          "title" => "Scout",
          "brain_ref" => ref,
          "model" => "m-1"
        })

      # A second member on the key, which Aqua does not run on.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "lookout",
          "title" => "Lookout",
          "brain_ref" => ref,
          "model" => "m-1"
        })

      # The other member as the row of what Aqua runs on offers it.
      run_on = ~s(#aqua-runs-on-member option[value="lookout"])

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "member" => "scout"
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      row = "#aqua-card-scout"
      aqua = @pill

      settled(
        fn -> has_element?(view, row <> ~s( [data-test="member-state"]), "No key needed") end,
        "ready"
      )

      assert has_element?(view, aqua, "Ready")
      # On a phone it stands on a line of its own, never beside the member's
      # name, which it would cut.
      assert has_element?(
               view,
               row <> ~s( .contents > .order-last.col-span-2[data-test="aqua-runs-here"])
             )

      # Aqua's face stands beside the line that names what it runs on, so a
      # line that wraps never runs under it.
      assert has_element?(view, @runs_on <> " > img + span", "Aqua runs on")
      socket = :sys.get_state(view.pid).socket
      tag = CyfrWeb.ContextGuard.capture(socket.assigns.context)
      refs = %{"refs" => %{"openai" => ref}}

      # Each answer is a catalogue asked after the one before it.
      for {{answer, down}, later} <-
            Enum.with_index(
              [
                {%{"refused" => %{"openai" => "invalid x-api-key"}}, "openai is not connected."},
                {%{"models" => %{"openai" => []}}, "openai answered with no models."},
                {%{"errors" => %{"openai" => "the listing did not answer"}},
                 "openai gave no answer."},
                {%{"models" => %{"openai" => ["m-1"]}}, nil}
              ],
              1
            ) do
        send(
          view.pid,
          {:list_models_result, tag, socket.assigns.asks + later, {:ok, Map.merge(refs, answer)}}
        )

        if down do
          settled(fn -> words(view, row <> ~s( [data-test="member-down"])) == [down] end, down)
          assert has_element?(view, row <> ~s( [data-test="member-state"]), "Not ready")
          assert has_element?(view, aqua, "Not ready")
          refute has_element?(view, run_on)
        else
          settled(fn -> not has_element?(view, row <> ~s( [data-test="member-down"])) end, "up")
          assert has_element?(view, row <> ~s( [data-test="member-state"]), "No key needed")
          assert has_element?(view, aqua, "Ready")
          assert has_element?(view, run_on)
        end
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a provider that lists no models is not connected, and its row says no models",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      publish_brain!(ctx, "openai", %{})
      remember_catalogue!(%{"openai" => []}, %{"openai" => ref})

      {view, _html} = mount_athanor(conn, "/aqua")
      state = ~s(#aqua-key-openai [data-test="key-state"])
      settled(fn -> words(view, state) == ["No models"] end, "the empty list")
      assert has_element?(view, ~s([data-test="new-member-waits"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # A key saved and never asked: the page's listing runs nothing for it
    # (no answer of the person's covers its line), and its row's List its
    # models runs the brain once as Aqua in the person's own watched
    # context, where a line no answer covers asks them on their card. Its
    # models fill the row, and the crew form offers the key.
    test "a key never listed reads not listed yet, and its List its models runs the brain as " <>
           "Aqua on the press, says a failure in its answer's own words with the press again, " <>
           "and offers the key to the crew form once listed",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"

      publish_brain!(ctx, "openai", %{
        "api_key" => %{
          "type" => "api_key:keyed.test",
          "reason" => "to call the model with your key",
          "fields" => ["KEYED_API_KEY"],
          "required" => true,
          "hosts" => ["api.keyed.example"]
        }
      })

      {:ok, _entry} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "keyed key",
          kind: "api_key",
          provider_hint: "keyed.test",
          fields: %{"KEYED_API_KEY" => "sk-made-up"},
          destination: %{"hosts" => ["api.keyed.example"]},
          disclose: true
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      key = "#aqua-key-openai"
      state = key <> ~s( [data-test="key-state"])
      settled(fn -> words(view, state) == ["Not listed yet"] end, "the listing's answer")
      assert has_element?(view, ~s([data-test="new-member-waits"]))
      assert runs(ctx, ref) == []

      # A press whose run lists nothing reads what the host answered, with
      # the press again, and is never the catalogue's refused row.
      failed =
        with_refused_worker(fn ->
          view |> element(key <> ~s( [data-test="list-models"])) |> render_click()

          Prima.Test.Wait.wait_until(
            fn -> words(view, state) not in [["Not listed yet"], ["Asking…"]] end,
            10_000,
            "the press's failure"
          )

          words(view, state)
        end)

      assert failed == ["The execution engine is unavailable — retry shortly"]
      assert has_element?(view, key <> ~s( [data-test="list-models"]))
      refute has_element?(view, key <> ~s( [data-test="replace-key"]))

      view |> element(key <> ~s( [data-test="list-models"])) |> render_click()

      Prima.Test.Wait.wait_until(
        fn -> words(view, state) == ["one model listed"] end,
        10_000,
        "the press's listing"
      )

      assert [_ | _] = listed = runs(ctx, ref)
      assert Enum.all?(listed, &match?(%{caller: "agent:aqua", origin: "interactive"}, &1))
      refute has_element?(view, key <> ~s( [data-test="list-models"]))
      refute has_element?(view, ~s([data-test="new-member-waits"]))
      assert has_element?(view, "#aqua-new-member-open")
      Cyfr.Test.Sandbox.end_views()
    end

    # The worker cannot be reached, so the listing answers its error: the
    # page says the models cannot be read where they would be, and calls
    # no brain ready; Try again asks again, and a list read stands.
    test "a model list that cannot be read is said so, and Try again reads it again",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      publish_brain!(ctx, "openai", %{})
      state = ~s(#aqua-key-openai [data-test="key-state"])

      view =
        with_refused_worker(fn ->
          {view, _html} = mount_athanor(conn, "/aqua")
          settled(fn -> words(view, state) != ["Asking…"] end, "the listing's answer")
          view
        end)

      assert words(view, state) == ["Not read"]

      assert words(view, ~s([data-test="models-unread"])) == [
               "The models these keys list cannot be read right now. Try again"
             ]

      remember_catalogue!(%{"openai" => ["m-1"]}, %{"openai" => ref})
      view |> element(~s([data-test="models-unread"] button)) |> render_click()
      settled(fn -> words(view, state) == ["one model listed"] end, "the list read again")
      refute has_element?(view, ~s([data-test="models-unread"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # Each ask carries its number and its answer comes back with it, so
    # of two answers the one asked last stands, whichever arrives last.
    test "an answer asked before the page's latest ask does not replace what that ask said, " <>
           "whichever arrives last, and one asked after does",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      publish_brain!(ctx, "openai", %{})
      remember_catalogue!(%{"openai" => ["previous-model"]}, %{"openai" => ref})
      {view, _html} = mount_athanor(conn, "/aqua")
      standing = fn -> words(view, ~s(#aqua-key-openai [data-test="key-state"])) end
      settled(fn -> standing.() == ["one model listed"] end, "the first catalogue")
      socket = :sys.get_state(view.pid).socket
      tag = CyfrWeb.ContextGuard.capture(socket.assigns.context)
      latest = socket.assigns.asks

      listed = %{"models" => %{"openai" => ["previous-model"]}, "refs" => %{"openai" => ref}}

      refused = %{
        "refs" => %{"openai" => ref},
        "refused" => %{"openai" => "invalid x-api-key"}
      }

      catalogue = &send(view.pid, {:list_models_result, tag, &1, {:ok, &2}})

      # Two catalogues out at once: A asked under the working key, the key
      # rotated, B asked; B's refusal arrives first and A's list after it.
      catalogue.(latest, refused)
      assert standing.() == ["Not connected"]
      catalogue.(latest - 1, listed)
      assert standing.() == ["Not connected"]
      assert elem(picker(view), 0) == %{}

      # The page's next ask replaces what it holds.
      render_click(view, "read_models")
      assert standing.() == ["one model listed"]
      assert elem(picker(view), 0) == %{"openai" => ["previous-model"]}

      Cyfr.Test.Sandbox.end_views()
    end

    # Only Aqua's own brains are brains: another publisher's reagent of a
    # brain's name is never offered.
    test "another publisher's reagent of a brain's name is not offered",
         %{conn: conn, ctx: ctx} do
      # acme's reagent named openai, as a pull installs it.
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "openai",
            version: "1.0.0",
            publisher: "acme",
            description: "acme's reagent",
            manifest: Jason.encode!(%{})
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      publish_brain!(ctx, "openai", %{})

      {view, _html} = mount_athanor(conn, "/aqua")
      assert row_ids(view, "#aqua-keys > div") == ["aqua-key-openai"]
      Cyfr.Test.Sandbox.end_views()
    end

    # Aqua's brains are its fixed list (`Aqua.Models.brains/0`): a
    # reagent of another name is never offered, whatever it exports.
    test "the key rows list every installed brain with what it needs and the press that " <>
           "connects it, and a brain installed later joins them; a reagent of another name " <>
           "never does",
         %{conn: conn, ctx: ctx} do
      publish_brain!(ctx, "openai", %{
        "api_key" => %{
          "type" => "api_key:keyed.test",
          "reason" => "to call Keyed with your key (keyed.test/keys)",
          "fields" => ["KEYED_API_KEY"],
          "required" => true,
          "hosts" => ["api.keyed.example"]
        }
      })

      # A reagent of another name that speaks the same interface.
      publish_brain!(ctx, "mybrain", %{})

      :ok = soul_names_brain!(ctx, "r:local.openai")

      {view, _html} = mount_athanor(conn, "/aqua")
      assert row_ids(view, "#aqua-keys > div") == ["aqua-key-openai"]

      assert has_element?(
               view,
               "#aqua-key-openai",
               "a key: to call Keyed with your key (keyed.test/keys)"
             )

      # No own or shared entry fits its need: Add key leads to the Vault
      # page, where the key is made.
      route = Sanctum.Tenancy.Athanors.route_slug(seated_athanor())

      assert has_element?(
               view,
               ~s(#aqua-key-openai a[data-test="add-key"][href="/a/#{route}/vault?need=r%3Alocal.openai"]),
               "Add key"
             )

      # A brain installed afterwards is offered with no change to the page.
      publish_brain!(ctx, "openrouter", %{})

      {view, _html} = mount_athanor(conn, "/aqua")
      assert row_ids(view, "#aqua-keys > div") == ["aqua-key-openai", "aqua-key-openrouter"]
      assert has_element?(view, "#aqua-key-openrouter", "needs nothing to connect")
      assert has_element?(view, ~s(#aqua-key-openai [data-test="add-key"]), "Add key")
      refute has_element?(view, ~s(#aqua-key-openrouter [data-test="add-key"]))
    end

    test "the card of a crew member with no harness or key offers the choice in its field",
         %{conn: conn, ctx: ctx} do
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "proofreader",
          "title" => "proofreader"
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      row = "#aqua-card-proofreader"

      settled(fn -> has_element?(view, row) end, "the new card")
      assert words(view, row <> ~s( [data-test="runs-on"])) == ["no program or key yet"]
      assert has_element?(view, row <> ~s( [data-test="member-state"]), "Not ready")
      edit!(view, "proofreader")

      assert choices(view, "#aqua-card-proofreader-harness option[selected]") == [
               {"", "Choose a program or key"}
             ]

      refute has_element?(view, ~s(#aqua-card-proofreader a[data-test="connect"]))
    end

    test "Enter in a crew member's Good at saves it, as leaving the field does",
         %{conn: conn, ctx: ctx} do
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "tidy",
          "title" => "Tidy"
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "tidy")

      view
      |> form("#aqua-card-tidy-description", %{"value" => "proofreading"})
      |> render_submit()

      assert {:ok, %{"description" => "proofreading"}} = get_agent(ctx, "tidy")
    end

    # A brain that needs nothing of the person is ready as it is installed:
    # no press connects it, and the page's listing asks for its models.
    test "a brain that needs nothing is ready with no press, and connected once it answers",
         %{conn: conn, ctx: ctx} do
      # The chat fixture answers its models with one model.
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:chat_fixture),
          %{
            name: "openai",
            version: "0.1.0",
            description: "A model reagent",
            manifest: Jason.encode!(%{})
          },
          unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
        )

      {view, _html} = mount_athanor(conn, "/aqua")
      key = "#aqua-key-openai"
      state = key <> ~s( [data-test="key-state"])

      assert has_element?(view, key <> ~s([data-state="ready"]))
      assert has_element?(view, key, "needs nothing to connect")
      refute has_element?(view, key <> ~s( [data-test="add-key"]))

      Prima.Test.Wait.wait_until(
        fn -> words(view, state) == ["one model listed"] end,
        10_000,
        "the brain connected"
      )

      # A connected brain is a member's: the form to make one is offered,
      # and Aqua waits for a member to run on.
      refute has_element?(view, ~s([data-test="new-member-waits"]))
      assert has_element?(view, "#aqua-new-member-open")

      # Aqua is not set up, and the second step offers the brain.
      assert has_element?(view, @pill, "Not set up")
      assert has_element?(view, ~s(#aqua-step-runs-on[data-step="open"] #aqua-run-on-press))
      refute has_element?(view, ~s([data-test="aqua-runs-on-refused"]))

      # The brain's models call runs beside the page; it ends before the test does.
      Cyfr.Test.Sandbox.end_views()
    end

    # A new athanor: the seed ships no crew and its Aqua runs on no one, so
    # each program row offers its Set up, the crew waits on a program or a
    # key, Aqua says it runs on no one, and the daily thread says what is
    # left to do, with the way here.
    test "a new athanor's page waits on a program or key, then a member, and its daily thread says so",
         %{conn: conn, athanor: athanor} do
      {view, _html} = mount_athanor(conn, "/aqua")

      for %{name: name} <- offered(),
          do:
            assert(
              has_element?(
                view,
                ~s(#aqua-program-#{name}[data-state="program_missing"] [data-test="set-up"])
              )
            )

      assert has_element?(
               view,
               ~s([data-test="new-member-waits"]),
               "Connect a program or add a key to make a crew member."
             )

      refute has_element?(view, "#aqua-new-member")
      refute has_element?(view, "#aqua-new-member-open")

      # On the Aqua page itself the steps say what is left: the first is
      # open, the two after it are named and wait, and no sentence repeats
      # them.
      assert has_element?(view, @pill, "Not set up")
      assert has_element?(view, ~s(#aqua-step-connect[data-step="open"]))
      assert has_element?(view, ~s(#aqua-step-runs-on[data-step="waits"]))
      assert has_element?(view, ~s(#aqua-step-ask[data-step="waits"]))
      refute has_element?(view, ~s([data-test="aqua-runs-on-refused"]))

      refute render(view) =~ "on your Aqua page"

      # The daily thread's pane says it in Aqua's own sentence, with the way
      # to this page.
      {:ok, pane, _html} =
        live_isolated(conn, PrismWeb.ThreadPaneLive,
          session: view_session(%{"athanor_id" => athanor.id})
        )

      sentence = Prima.Refusal.message({:aqua_runs_on, :none, nil})

      settled(
        fn -> has_element?(pane, ~s([data-test="model-unseated"]), sentence) end,
        "the pane's sentence"
      )

      assert has_element?(
               pane,
               ~s(a[data-test="model-connect"][href="#{athanor_path("/aqua", athanor)}"]),
               "Open your Aqua page."
             )

      Cyfr.Test.Sandbox.end_views()
    end

    # A program brain whose row stands: while its program's listing is
    # refused, as a program with no sign-in refuses it, its row and the
    # form say so in the refusal's words, the row offers its Sign in, and
    # no member can be made on it; once the listing answers it is signed
    # in, and the form offers it among the harnesses, with the models its
    # program lists once it is chosen. Make with a name and a model writes
    # that member on the program and asks nothing; with either missing it
    # writes nothing. Chosen for Aqua, the member asks nothing, and Aqua
    # answers on the program.
    test "a program brain signs in from its row, Make writes the member the person names, " <>
           "and Aqua answers on it",
         %{conn: conn, ctx: ctx} do
      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      # The fill over a seed whose hands Aqua's tools need are installed;
      # the seed's own member stands on a brain not installed here.
      Cyfr.Test.SeedBundle.lay!(~w(files http))
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)

      :ok =
        Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())

      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Aqua.Files.Index.sync(ctx)

      fake = backends!()
      %{name: name, title: title} = Opus.Programs.Definition.brain("claude-code")
      row = brain_row!(ctx, name)
      brain = "#aqua-program-" <> name
      new = "#aqua-new-member"
      harness = "program:" <> name
      member = "Opus"

      {view, _html} = mount_athanor(conn, "/aqua")

      # Its load ask not yet answered, it reads Checking… and is offered.
      # No model is offered before it is chosen.
      assert has_element?(view, brain <> ~s([data-state="checking"]), "Checking…")
      offered = ~s( select[name="brain"] optgroup[label="Programs"] option)
      new_member!(view, new)
      assert choices(view, new <> offered) == [{harness, title}]
      assert has_element?(view, new <> ~s( select[name="model"][disabled]))

      # Chosen, it is asked, and its driver reads it signed out.
      view |> form(new, %{"name" => member, "brain" => harness}) |> render_change()

      lists!(
        fake,
        row,
        fn -> has_element?(view, new <> ~s( [data-test="listing-failed"]), @signed_out) end,
        {:signed_out, @signed_out}
      )

      assert has_element?(view, brain <> ~s([data-state="signed_out"]), "Needs sign-in")
      assert has_element?(view, brain <> ~s( [data-test="sign-in"]), "Sign in")
      assert has_element?(view, new <> ~s( [data-test="listing-failed"]), @signed_out)
      refute has_element?(view, new <> offered)
      assert has_element?(view, new <> ~s( select[name="model"][disabled]))

      # The form says what to do next: sign it in, or ask again. Nothing
      # says to connect one first.
      assert has_element?(view, new <> ~s( [data-test="listing-sign-in"]), "Sign in")
      assert has_element?(view, new <> ~s( [data-test="list-again"]), "Try again")
      refute has_element?(view, ~s([data-test="new-member-waits"]))

      # Signed in, as its status says: the form offers it, by its title, and
      # its row asks nothing more.
      view |> element(new <> ~s( [data-test="list-again"])) |> render_click()

      lists!(fake, row, fn ->
        has_element?(view, brain <> ~s([data-state="signed_in"])) and idle?(view)
      end)

      assert choices(view, new <> offered) == [{harness, title}]
      assert has_element?(view, brain <> ~s([data-state="signed_in"]), "Ready")
      refute has_element?(view, brain <> ~s( [data-test="sign-in"]))
      refute has_element?(view, ~s([data-test="new-member-waits"]))

      assert choices(view, new <> ~s( select[name="model"] option)) == [
               {"", "Choose a model"},
               {"default", "Default (recommended)"},
               {"opus", "Opus"},
               {"haiku", "Haiku"}
             ]

      assert has_element?(view, new <> ~s( button[type="submit"]), "Make crew member")

      # No name, no harness or no model, no member.
      for {sent, said} <- [
            {%{"name" => " ", "model" => "opus"}, "Give the crew member a name first."},
            {%{"brain" => "", "model" => "opus"}, "Choose a program or key first."},
            {%{"model" => ""}, "Choose a model first."}
          ] do
        assert view
               |> with_target("#aqua-agents")
               |> render_submit(
                 "make_member",
                 Map.merge(%{"name" => member, "brain" => harness}, sent)
               ) =~ said
      end

      assert {:error, _} = get_agent(ctx, member)

      # A member is its harness, its model, its effort and its access: the
      # form offers the efforts of the model picked, and no Access while
      # the driver lists one choice, so the form sends none; what it is
      # good at and should avoid are the person's to write, or to leave
      # empty.
      view
      |> form(new, %{"name" => member, "brain" => harness, "model" => "opus"})
      |> render_change()

      assert texts(view, new <> ~s( select[name="options[effort]"] option)) ==
               ["default", "low", "high", "max"]

      refute has_element?(view, new <> ~s{ [name="options[access]"]:not([disabled])})

      # An access the driver does not list writes nothing, and the form
      # shows the driver's own choices again.
      assert view
             |> form(new)
             |> render_submit(%{"model" => "opus", "options" => %{"access" => "plan"}}) =~
               "That program or key does not offer what was chosen — choose again."

      assert {:error, _} = get_agent(ctx, member)

      assert has_element?(
               view,
               new <> ~s| input[name="description"][placeholder="Good at (optional)"]|
             )

      assert has_element?(
               view,
               new <> ~s| input[name="avoid"][placeholder="Avoid (optional)"]|
             )

      view
      |> form(new, %{
        "model" => "opus",
        "options" => %{"effort" => "high"},
        "description" => " Builds things "
      })
      |> render_submit()

      # The member is the person's name for it, never the harness's.
      assert {:ok,
              %{
                "title" => ^member,
                "program" => ^name,
                "brain_ref" => nil,
                "model" => "opus",
                "description" => "Builds things",
                "avoid" => "",
                "options" => %{"effort" => "high"}
              }} = get_agent(ctx, member)

      assert {:error, _} = get_agent(ctx, name)
      made!(view, member)
      card = "#aqua-card-" <> member
      state = card <> ~s( [data-test="member-state"])
      settled(fn -> has_element?(view, state, "Ready") end, "ready")

      # Made, the form is closed, and its row names its harness and its
      # model, by the name the listing gives it ("Opus" for the id "opus").
      refute has_element?(view, new)
      assert has_element?(view, new <> "-open", "New crew member")
      assert words(view, card <> ~s( [data-test="runs-on"])) == ["#{title} · Opus"]

      # Chosen for Aqua: nothing is asked.
      actor = Sanctum.Context.actor(ctx)

      run_aqua_on!(view, member)

      runs_on = "Aqua runs on #{member} · #{title} · Opus"

      settled(
        fn -> words(view, @runs_on) == [runs_on] end,
        "Aqua on #{member}"
      )

      settled(
        fn -> has_element?(view, @pill, "Ready") end,
        "Aqua seated"
      )

      assert has_element?(
               view,
               card <> ~s( [data-test="aqua-runs-here"]),
               "Aqua runs on #{member}"
             )

      # Aqua answers, its turn on the program the member names.
      person = %{ctx | origin: :interactive}
      {:ok, thread} = Arca.Test.Days.thread(actor)

      assert {:ok, %{accepted: true, admitted: :turn, turn_id: turn_id}} =
               Aqua.Runner.send_message(person, thread.id, "@aqua hello", :no_chat, [])

      answers!(fake, row, "Hello from Claude Code.", fn ->
        match?({:ok, %{status: "completed"}}, Aqua.Tape.turn(ctx, turn_id))
      end)

      assert ["Hello from Claude Code."] =
               for(
                 %{turn_id: ^turn_id, author: "aqua", kind: "text", content: said} <-
                   Arca.ThreadStorage.messages(actor, thread.id),
                 do: said
               )

      Cyfr.Test.Sandbox.end_views()
    end

    # As many members run on one harness or key as the person makes, each
    # under the name they gave it; CYFR names none after what it runs on.
    test "two members made on one key run on it under the names the person gave them",
         %{conn: conn, ctx: ctx} do
      :ok = open_brain!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")

      for name <- ["Opus", "Sonnet"] do
        make!(view, "#aqua-new-member", name, "reagent:openai", "open-1")
        made!(view, name)

        assert {:ok, %{"title" => ^name, "brain_ref" => "r:local.openai"}} = get_agent(ctx, name)
      end

      assert {:error, _} = get_agent(ctx, "openai")

      # New crew member opens the form again for a third, and a name a
      # member holds is refused as a member that exists.
      assert make!(view, "#aqua-new-member", "Opus", "reagent:openai", "open-1") =~
               "Make failed: Crew member &#39;Opus&#39; already exists"

      {view, _html} = mount_athanor(conn, "/aqua")

      for name <- ["Opus", "Sonnet"],
          do: assert(words(view, "#aqua-card-#{name} [data-test=runs-on]") == ["openai · open-1"])

      Cyfr.Test.Sandbox.end_views()
    end

    # A key's options are what its `describe` declares for the model
    # picked in the form, read as a card reads a brain's options: none
    # before a model is picked, none for a model that declares none, every
    # one it declares for one that does, and Make writes each one chosen,
    # cast to its kind, as it does for a program.
    test "the form offers every option a key declares for the model picked, and Make writes " <>
           "the ones chosen",
         %{conn: conn, ctx: ctx} do
      described_open!(ctx, %{
        "open-1" => [
          %{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]},
          %{"name" => "budget", "kind" => "integer", "default" => 4}
        ],
        "open-2" => []
      })

      new = "#aqua-new-member"
      effort = new <> ~s( select[name="options[effort]"])
      budget = new <> ~s( input[name="options[budget]"][type="number"])
      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, new, "Opus", "reagent:openai")
      refute has_element?(view, effort)
      # A key has no access to choose.
      refute has_element?(view, new <> ~s{ [name="options[access]"]:not([disabled])})

      pick = %{"name" => "Opus", "brain" => "reagent:openai"}
      view |> form(new, Map.put(pick, "model", "open-1")) |> render_change()
      settled(fn -> has_element?(view, effort) end, "the model's options")
      assert texts(view, effort <> " option") == ["default", "low", "high"]
      assert has_element?(view, budget <> ~s|[placeholder="default (4)"]|)
      assert has_element?(view, new <> ~s( option[value="open-1"][selected]))

      view |> form(new, Map.put(pick, "model", "open-2")) |> render_change()
      settled(fn -> not has_element?(view, effort) end, "no options for open-2")
      refute has_element?(view, budget)

      view |> form(new, Map.put(pick, "model", "open-1")) |> render_change()
      settled(fn -> has_element?(view, effort) end, "open-1's options again")

      view
      |> form(new, Map.merge(pick, %{"options" => %{"effort" => "high", "budget" => "9"}}))
      |> render_submit()

      assert {:ok,
              %{
                "brain_ref" => "r:local.openai",
                "model" => "open-1",
                "options" => %{"effort" => "high", "budget" => 9}
              }} = get_agent(ctx, "Opus")

      Cyfr.Test.Sandbox.end_views()
    end

    # Access as a choice shown only for two or more is a harness's: a key
    # that declares an option of that name has it shown in the member's
    # editor as any other option it declares.
    test "a key's own option named access shows in the member's editor", %{conn: conn, ctx: ctx} do
      described_open!(ctx, %{
        "open-1" => [%{"name" => "access", "kind" => "enum", "values" => ["local-only", "wide"]}]
      })

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "brain_ref" => "r:local.openai",
          "model" => "open-1",
          "options" => %{"access" => "local-only"}
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      access = "#aqua-card-mine-option-access"
      edit!(view, "mine")
      settled(fn -> has_element?(view, access) end, "the key's options")
      assert [{"local-only", _shown}] = choices(view, access <> " option[selected]")
      Cyfr.Test.Sandbox.end_views()
    end

    # As a browser drives the form: each field's change is sent with the
    # form as it stands, and Make sends the form with nothing added. What
    # the form holds survives each render (a field the page did not show
    # again would be sent empty), so the member made is what was chosen.
    test "the form driven as a browser does, a change for each field and then Make, makes the " <>
           "member chosen",
         %{conn: conn, ctx: ctx} do
      described_open!(ctx, %{
        "open-1" => [],
        "open-2" => [
          %{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]},
          %{"name" => "budget", "kind" => "integer"}
        ]
      })

      new = "#aqua-new-member"
      {view, _html} = mount_athanor(conn, "/aqua")

      new_member!(view, new)

      settled(
        fn -> has_element?(view, new <> ~s( option[value="reagent:openai"])) end,
        "the key offered"
      )

      change = fn field -> view |> form(new, field) |> render_change() end
      change.(%{"name" => "Sonnet"})
      change.(%{"description" => "Quick edits"})
      change.(%{"brain" => "reagent:openai"})
      change.(%{"model" => "open-2"})
      settled(fn -> has_element?(view, new <> ~s( [name="options[effort]"])) end, "the options")
      change.(%{"options" => %{"effort" => "low"}})
      change.(%{"options" => %{"budget" => "7"}})
      change.(%{"avoid" => "Long jobs"})

      # The form holds what was entered.
      assert has_element?(view, new <> ~s( input[name="name"][value="Sonnet"]))
      assert has_element?(view, new <> ~s( option[value="reagent:openai"][selected]))
      assert has_element?(view, new <> ~s( option[value="open-2"][selected]))

      assert has_element?(
               view,
               new <> ~s( [name="options[effort]"] option[value="low"][selected])
             )

      assert has_element?(view, new <> ~s( input[name="options[budget]"][value="7"]))
      assert has_element?(view, new <> ~s( input[name="description"][value="Quick edits"]))

      view |> form(new) |> render_submit()
      made!(view, "Sonnet")

      assert {:ok,
              %{
                "title" => "Sonnet",
                "brain_ref" => "r:local.openai",
                "model" => "open-2",
                "description" => "Quick edits",
                "avoid" => "Long jobs",
                "options" => %{"effort" => "low", "budget" => 7}
              }} = get_agent(ctx, "Sonnet")

      # Made, the form closes; opened again, another harness or key lists
      # other models and options: choosing one drops the model and the
      # options chosen on the last.
      refute has_element?(view, new)
      new_member!(view, new)
      change.(%{"name" => "Haiku"})
      change.(%{"brain" => "reagent:openai"})
      change.(%{"model" => "open-2"})
      settled(fn -> has_element?(view, new <> ~s( [name="options[effort]"])) end, "the options")
      change.(%{"options" => %{"effort" => "high"}})
      change.(%{"brain" => ""})
      assert has_element?(view, new <> ~s( select[name="model"][disabled]))
      change.(%{"brain" => "reagent:openai"})
      refute has_element?(view, new <> ~s( option[value="open-2"][selected]))
      refute has_element?(view, new <> ~s( [name="options[effort]"]))
      assert has_element?(view, new <> ~s( input[name="name"][value="Haiku"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # Every form that offers a program's models, New crew member, a
    # member's Edit and the page's second step, holds each control in its
    # place through every ask of the program, one still out, one answered
    # and one refused: every control the form can have stands from the
    # first drawing, closed until it can be used, and what the form says of
    # the ask stands in its foot, under the controls, the form's button at
    # the top of the foot's row: Asking… and Checking… one line, cut, a
    # refusal whole, with its Try again. The first step keeps its line.
    test "every form that offers a program's models keeps its controls through an ask still " <>
           "out, answered and refused, what it says of the ask in its foot",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      :ok = member!(ctx, "opencode")
      new = "#aqua-new-member"
      card = "#aqua-card-opencode"
      run_on = "#aqua-run-on"
      connected = ~s(#aqua-step-connect [data-test="connected"])
      reason = "The program could not list its models. Check the connection and try again."

      # Each control a form shows, in the order it stands, by its label;
      # what its foot says of the ask apart.
      controls = fn view, form ->
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(
          Enum.map_join(
            ["select", "input:not([type=hidden])", "button:not([data-test])"],
            ", ",
            &(form <> " " <> &1)
          )
        )
        |> Enum.map(fn control ->
          Enum.find_value(
            ["aria-label", "placeholder", "id"],
            String.trim(LazyHTML.text(control)),
            &List.first(LazyHTML.attribute(control, &1))
          )
        end)
      end

      # The foot's row: the form's button first, at the row's top, then
      # what the form says of the ask.
      foot = fn form ->
        form <> ~s( [data-test="form-foot"]:last-child [data-test="form-foot-row"].items-start)
      end

      {view, _html} = mount_athanor(conn, "/aqua")
      state = card <> ~s( [data-test="member-state"])
      lists!(fake, row, fn -> has_element?(view, state, "No sign-in needed") end)
      settled = %{run_on => controls.(view, run_on), connected => words(view, connected)}
      assert settled[connected] == ["OpenCode connected Connect another"]
      assert "aqua-run-on-press" in settled[run_on]

      # Still out.
      edit!(view, "opencode")
      choose!(view, new, "Opus", "program:opencode")
      asked = %{new => controls.(view, new), card => controls.(view, card)}

      assert asked[new] ==
               ["Name", "Program or key", "Model", "Good at", "Avoid", "effort", "Access"] ++
                 ["Make crew member"]

      assert ["Program or key", "Model", "effort", "Access for OpenCode"] -- asked[card] == []
      assert controls.(view, run_on) == settled[run_on]
      assert words(view, connected) == settled[connected]
      assert has_element?(view, run_on <> " select#aqua-run-on-model[disabled]")
      assert has_element?(view, run_on <> " button#aqua-run-on-press[disabled]")
      assert has_element?(view, foot.(run_on) <> " > button:first-child")
      assert has_element?(view, foot.(run_on) <> " p.truncate", "Checking…")

      for form <- [new, card] do
        assert has_element?(view, form <> ~s( select[aria-label="effort"][disabled]))
        assert has_element?(view, form <> ~s( select[data-test="access"][disabled]))
        assert has_element?(view, foot.(form) <> " > button:first-child")
        assert has_element?(view, foot.(form) <> " p.truncate", "Asking OpenCode")
      end

      # Answered.
      lists!(fake, row, fn ->
        has_element?(view, new <> ~s( option[value="opus"])) and
          has_element?(view, card <> ~s(-model option[value="opus"])) and
          not has_element?(view, run_on <> " select[disabled]")
      end)

      for form <- [new, card] do
        assert controls.(view, form) == asked[form]
        refute has_element?(view, form, "Asking OpenCode")
        # The driver lists one access choice: it stands, closed, showing it.
        assert has_element?(
                 view,
                 form <> ~s( select[data-test="access"][disabled] option),
                 "Full access, no approvals"
               )
      end

      assert controls.(view, run_on) == settled[run_on]
      assert words(view, connected) == settled[connected]
      refute has_element?(view, run_on, "Checking…")
      refute has_element?(view, new <> ~s( select[name="model"][disabled]))

      # Refused: asked again by each crew form, and its refusal said whole
      # in the foot, after the form's button, every control standing.
      view |> element(card <> "-done") |> render_click()
      edit!(view, "opencode")
      change = &(view |> form(new, &1) |> render_change())
      change.(%{"name" => "Opus", "brain" => ""})
      change.(%{"name" => "Opus", "brain" => "program:opencode"})

      lists!(
        fake,
        row,
        fn ->
          has_element?(view, new <> ~s( [data-test="listing-failed"])) and
            has_element?(view, card <> ~s( [data-test="listing-failed"]))
        end,
        {:refused, reason}
      )

      for form <- [new, card] do
        assert controls.(view, form) == asked[form]
        assert has_element?(view, foot.(form) <> " > button:first-child")
        assert has_element?(view, foot.(form) <> ~s( [data-test="listing-failed"]), reason)
        assert has_element?(view, foot.(form) <> ~s( [data-test="list-again"]), "Try again")
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # A refused listing leaves the form with no model it can take: Make
    # stays closed, since a member names a model, and Try again is the way on.
    test "Make stays closed while the program gave no list", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      new = "#aqua-new-member"
      make = new <> ~s( button[type="submit"])
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      choose!(view, new, "Maker", "program:opencode")
      settled(fn -> has_element?(view, make <> "[disabled]") end, "Make waiting")

      reason = "The program could not list its models. Check the connection and try again."

      lists!(
        fake,
        row,
        fn -> has_element?(view, new <> ~s( [data-test="listing-failed"]), reason) end,
        {:refused, reason}
      )

      assert has_element?(view, new <> ~s( select[name="model"][disabled]))
      assert has_element?(view, make <> "[disabled]")
      assert has_element?(view, new <> ~s( [data-test="list-again"]), "Try again")
      Cyfr.Test.Sandbox.end_views()
    end

    # Access stands in both crew forms from the first drawing, closed; the
    # first list that names two choices opens it in place.
    test "Access stands closed in both crew forms before the first list, and opens for two choices",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      :ok = member!(ctx, "opencode")
      new = "#aqua-new-member"
      card = "#aqua-card-opencode"
      access = ~s( select[data-test="access"])
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "opencode")
      choose!(view, new, "Maker", "program:opencode")
      settled(fn -> has_element?(view, new <> ~s( [data-test="asking"])) end, "the first list")

      for form <- [new, card],
          do: assert(has_element?(view, form <> access <> "[disabled]"), form)

      choices = [
        %{"id" => "read", "name" => "Read only"},
        %{"id" => "write", "name" => "Read and write"}
      ]

      lists!(
        fake,
        row,
        fn ->
          has_element?(view, new <> access <> ":not([disabled])") and
            has_element?(view, card <> access <> ":not([disabled])")
        end,
        {:access, choices}
      )

      for form <- [new, card], do: assert(has_element?(view, form <> access, "Read and write"))
      Cyfr.Test.Sandbox.end_views()
    end

    # Step 2 through a check of its program: still out, its default model
    # refused, asked again and answered. Model and Run stand where they
    # stood; Checking… and the refusal stand in the foot, under them.
    test "step 2 keeps Model and Run in place through a check, its default model's refusal said in its foot",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      run_on = "#aqua-run-on"
      foot = run_on <> ~s( [data-test="form-foot"]:last-child [data-test="form-foot-row"])
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      assert has_element?(view, "#aqua-run-on-model:not([disabled])")
      before = texts(view, run_on <> " label")

      check!(view)
      assert has_element?(view, "#aqua-run-on-model[disabled]")
      assert has_element?(view, foot <> ~s( [data-test="run-on-checking"]), "Checking…")

      said = "Free usage limit reached."
      checked!(view, fake, row, %{"t" => "refused", "reason" => said})

      settled(
        fn -> has_element?(view, foot <> ~s( [data-test="default-down"]), said) end,
        "the refusal"
      )

      assert has_element?(view, "#aqua-run-on-model[required]:not([disabled])")
      assert has_element?(view, foot <> " > button#aqua-run-on-press:first-child")
      assert texts(view, run_on <> " label") == before

      check!(view)
      assert has_element?(view, "#aqua-run-on-model[disabled]")
      assert has_element?(view, foot <> ~s( [data-test="run-on-checking"]), "Checking…")

      checked!(view, fake, row, %{"t" => "ready"})
      settled(fn -> not has_element?(view, "#aqua-run-on-model[disabled]") end, "the check ended")
      refute has_element?(view, ~s([data-test="default-down"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # A returning page asks a program it knows: step 2 waits on that ask, and
    # on the list that follows, closed and saying so, since only a list of
    # this view authorizes a model.
    test "step 2 is closed while a returning page asks its program", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      assert has_element?(view, "#aqua-run-on-press:not([disabled])")

      {returning, _html} = mount_athanor(conn, "/aqua")

      for command <- ["status", "models"] do
        hello!(fake, row)
        {session, %{"id" => id}} = sent!(command)
        settled(fn -> has_element?(returning, "#aqua-run-on-press[disabled]") end, "the ask")

        assert has_element?(
                 returning,
                 ~s(#aqua-run-on [data-test="run-on-checking"]),
                 "Checking…"
               )

        answer = Jason.encode!(answered(command, id, listing(), row))
        ScriptedBackends.write_session(fake, session, answer)
      end

      settled(fn -> has_element?(returning, "#aqua-run-on-press:not([disabled])") end, "the list")
      refute has_element?(returning, ~s([data-test="run-on-checking"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # What a step says of a program is its owner's current answer: a status
    # that finds it signed out takes it out of step 2 and out of what step 1
    # names, whatever the page's earlier listing said.
    test "a status that finds the program signed out takes it out of steps 1 and 2",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      connected = ~s(#aqua-step-connect [data-test="connected"])
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      assert has_element?(view, connected, "Claude Code connected")

      render_click(view, "ask_program", %{"program" => "claude-code"})
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])

      settled(
        fn -> not has_element?(view, connected, "Claude Code connected") end,
        "step 1 no more naming it"
      )

      refute has_element?(view, ~s(#aqua-run-on-brain option[value="program:claude-code"]))
      refute has_element?(view, ~s(#aqua-run-on input[value="program:claude-code"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # Make writes an option only if the model it names offers it: one left
    # from the model picked before, sent with another that offers none
    # (or whose options have not answered yet), writes nothing, says to
    # choose again, and the form then shows that model's own choices.
    test "Make refuses an effort the model it names does not offer, and writes the member " <>
           "once chosen again",
         %{conn: conn, ctx: ctx} do
      described_open!(ctx, %{
        "open-1" => [%{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]}],
        "open-2" => []
      })

      new = "#aqua-new-member"
      effort = new <> ~s( select[name="options[effort]"])
      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, new, "Opus", "reagent:openai")
      pick = %{"name" => "Opus", "brain" => "reagent:openai"}

      view |> form(new, Map.put(pick, "model", "open-1")) |> render_change()
      settled(fn -> has_element?(view, effort) end, "open-1's efforts")

      # Switched to open-2 as Make is pressed, open-1's effort still chosen.
      html =
        view
        |> with_target("#aqua-agents")
        |> render_submit(
          "make_member",
          Map.merge(pick, %{"model" => "open-2", "options" => %{"effort" => "high"}})
        )

      assert html =~ "That program or key does not offer what was chosen — choose again."
      refute has_element?(view, "[data-made]")
      assert {:error, _} = get_agent(ctx, "Opus")
      assert has_element?(view, new <> ~s( option[value="open-2"][selected]))
      assert has_element?(view, new <> ~s( input[name="name"][value="Opus"]))
      settled(fn -> not has_element?(view, effort) end, "open-2's own choices")

      view |> form(new, Map.put(pick, "model", "open-2")) |> render_submit()

      assert {:ok,
              %{
                "brain_ref" => "r:local.openai",
                "model" => "open-2",
                "options" => options
              }} =
               get_agent(ctx, "Opus")

      assert options == %{}
      Cyfr.Test.Sandbox.end_views()
    end

    # A member's editor names the program or key it runs on as a field of
    # its own. Another chosen there is asked for its list and writes
    # nothing; the model picked of it moves the member in one write, and
    # an option that model does not list is taken off in the same write.
    test "a card names the member's harness or key and moves it to another, whose models and " <>
           "options it then offers",
         %{conn: conn, ctx: ctx, athanor: athanor} do
      Cyfr.Test.SeedBundle.lay!(~w(files http))
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
      :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Aqua.Files.Index.sync(ctx)

      described_open!(ctx, %{
        "open-1" => [
          %{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]},
          %{"name" => "budget", "kind" => "integer"}
        ],
        "open-2" => []
      })

      fake = backends!()
      %{name: program, title: title} = Opus.Programs.Definition.brain("claude-code")
      row = brain_row!(ctx, program)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "Opus",
          "title" => "Opus",
          "brain_ref" => "r:local.openai",
          "model" => "open-1",
          "options" => %{"effort" => "high", "budget" => 9}
        })

      field = "#aqua-card-Opus-harness"
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "Opus")

      settled(
        fn -> has_element?(view, field <> ~s( option[value="program:#{program}"])) end,
        "the program offered"
      )

      assert has_element?(view, field, "Program or key")

      assert choices(view, field <> " option") == [
               {"program:" <> program, title},
               {"reagent:openai", "openai"}
             ]

      assert choices(view, field <> " option[selected]") == [{"reagent:openai", "openai"}]

      assert model_choices(view, "Opus") == [
               {"openai::open-1", "open-1"},
               {"openai::open-2", "open-2"}
             ]

      # The program chosen is asked, and nothing is written.
      unmoved = get_agent(ctx, "Opus")
      view |> form(field, %{"harness" => "program:" <> program}) |> render_change()
      assert get_agent(ctx, "Opus") == unmoved

      lists!(fake, row, fn ->
        has_element?(view, ~s(#aqua-card-Opus-model option[value="opus"]))
      end)

      assert model_choices(view, "Opus") == [
               {"-", "Choose a model"},
               {"", "The program's default"},
               {"default", "Default (recommended)"},
               {"opus", "Opus"},
               {"haiku", "Haiku"}
             ]

      assert has_element?(view, field <> ~s( option[value="program:#{program}"][selected]))

      # Its model picked: moved, the effort that model takes too is kept,
      # and the option it does not list is taken off.
      model!(view, "Opus", "opus")

      assert {:ok,
              %{
                "program" => ^program,
                "brain_ref" => nil,
                "model" => "opus",
                "options" => %{"effort" => "high"} = options
              }} = get_agent(ctx, "Opus")

      assert options == %{"effort" => "high"}

      settled(
        fn -> has_element?(view, ~s(#aqua-card-Opus-option-effort option[value="low"])) end,
        "the card on the program"
      )

      refute has_element?(view, "#aqua-card-Opus-access select:not([disabled])")

      assert model_choices(view, "Opus") == [
               {"", "The program's default"},
               {"default", "Default (recommended)"},
               {"opus", "Opus"},
               {"haiku", "Haiku"}
             ]

      assert texts(view, "#aqua-card-Opus-option-effort option") ==
               ["default", "low", "high", "max"]

      # Back to the key: nothing is written until its model is picked.
      moved = get_agent(ctx, "Opus")
      view |> form(field, %{"harness" => "reagent:openai"}) |> render_change()
      assert get_agent(ctx, "Opus") == moved
      assert has_element?(view, field <> ~s( option[value="reagent:openai"][selected]))

      assert model_choices(view, "Opus") == [
               {"-", "Choose a model"},
               {"openai::open-1", "open-1"},
               {"openai::open-2", "open-2"}
             ]

      refute has_element?(view, "#aqua-card-Opus-access select:not([disabled])")
      model!(view, "Opus", "openai::open-1")

      assert {:ok,
              %{
                "program" => nil,
                "brain_ref" => "r:local.openai",
                "model" => "open-1",
                "options" => options
              }} = get_agent(ctx, "Opus")

      assert options == %{"effort" => "high"}

      # A member whose file holds no model.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "Opus", "model" => nil})

      send(view.pid, {:refresh, :agents})

      settled(
        fn -> has_element?(view, ~s(#aqua-card-Opus [data-test="needs-model"])) end,
        "no model"
      )

      # A key has no default model: with none chosen the member is not
      # ready, its row says a model is to be chosen and names it so.
      unchosen = Prima.Refusal.message({:crew_unready, "Opus", :no_model})
      assert unchosen == "Opus has no model chosen yet — choose one on its card on the Aqua page"
      state = ~s(#aqua-card-Opus [data-test="member-state"])
      assert has_element?(view, ~s(#aqua-card-Opus [data-test="needs-model"]), unchosen)
      assert has_element?(view, state, "Not ready")

      assert words(view, ~s(#aqua-card-Opus [data-test="runs-on"])) == [
               "openai · no model chosen yet"
             ]

      # Aqua on that member has no model to answer with, and its thread
      # says so, with the way to the Aqua page.
      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => "Opus"})

      {:ok, pane, _html} =
        live_isolated(conn, PrismWeb.ThreadPaneLive,
          session: view_session(%{"athanor_id" => athanor.id})
        )

      settled(
        fn ->
          has_element?(pane, ~s(a[data-test="model-connect"]), "Connect one on your Aqua page.")
        end,
        "the pane's line"
      )

      # A model chosen, it is ready.
      view
      |> element("#aqua-card-Opus-model")
      |> render_change(%{"name" => "Opus", "value" => "openai::open-2"})

      # open-2 takes no effort.
      assert {:ok, %{"model" => "open-2", "options" => left}} = get_agent(ctx, "Opus")
      assert left == %{}

      settled(fn -> has_element?(view, state, "No key needed") end, "ready again")
      refute has_element?(view, ~s(#aqua-card-Opus [data-test="needs-model"]))
      assert words(view, ~s(#aqua-card-Opus [data-test="runs-on"])) == ["openai · open-2"]

      # One not connected here writes nothing.
      before = get_agent(ctx, "Opus")

      assert view
             |> with_target("#aqua-agents")
             |> render_change("editor_set_harness", %{
               "name" => "Opus",
               "harness" => "program:openai-codex"
             }) =~ "That program or key is not connected here."

      assert get_agent(ctx, "Opus") == before
      Cyfr.Test.Sandbox.end_views()
    end

    # The model catalogue is kept a minute, so a key it still lists may
    # no longer be connected: the form offers only a key the setup reads
    # as connected, and Make reads that again, so a page that still shows
    # the key makes nothing and says why.
    test "Make on a key no longer connected makes nothing", %{conn: conn, ctx: ctx} do
      entry = keyed_brain!(ctx)
      form = "#aqua-new-member"
      on_exit(fn -> Cyfr.Test.AquaTool.call(ctx, %{"action" => "delete", "name" => "Late"}) end)

      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, form, "Late", "reagent:openai")
      {:ok, _} = Arca.VaultStorage.set_status(Sanctum.Context.actor(ctx), entry.id, "revoked")

      assert view
             |> form(form, %{"name" => "Late", "brain" => "reagent:openai", "model" => "open-1"})
             |> render_submit() =~ "That program or key is not connected here."

      assert {:error, _} = get_agent(ctx, "Late")

      # The refusal reads the setup again, and the key is offered no more.
      settled(
        fn -> not has_element?(view, ~s(option[value="reagent:openai"])) end,
        "the key withdrawn"
      )

      # A page opened now, the catalogue still listing the key's models,
      # does not offer it.
      {fresh, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(fresh, "#aqua-key-openai") end, "the keys read")
      assert {%{"openai" => ["open-1"]}, _refs} = picker(fresh)
      refute has_element?(fresh, ~s(option[value="reagent:openai"]))
      refute has_element?(fresh, form)
      refute has_element?(fresh, form <> "-open")
      Cyfr.Test.Sandbox.end_views()
    end

    test "a card moves no member to a key no longer connected", %{conn: conn, ctx: ctx} do
      entry = keyed_brain!(ctx)
      field = "#aqua-card-Mover-harness"

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "Mover",
          "title" => "Mover",
          "brain_ref" => "r:local.openrouter"
        })

      on_exit(fn -> Cyfr.Test.AquaTool.call(ctx, %{"action" => "delete", "name" => "Mover"}) end)
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "Mover")

      settled(
        fn -> has_element?(view, field <> ~s( option[value="reagent:openai"])) end,
        "the card offers the key"
      )

      {:ok, _} = Arca.VaultStorage.set_status(Sanctum.Context.actor(ctx), entry.id, "revoked")
      before = get_agent(ctx, "Mover")

      assert view |> form(field, %{"harness" => "reagent:openai"}) |> render_change() =~
               "That program or key is not connected here."

      assert get_agent(ctx, "Mover") == before

      settled(
        fn -> not has_element?(view, field <> ~s( option[value="reagent:openai"])) end,
        "the key withdrawn"
      )

      {fresh, _html} = mount_athanor(conn, "/aqua")
      edit!(fresh, "Mover")
      settled(fn -> has_element?(fresh, field) end, "the card read")
      assert {%{"openai" => ["open-1"]}, _refs} = picker(fresh)
      refute has_element?(fresh, ~s(option[value="reagent:openai"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # A person reads Aqua, crew member, harness, key and scroll: nothing
    # the Aqua page shows them, in its text or in a hint, a placeholder or
    # what one of its asks says, says "soul".
    test "nothing a person reads on the Aqua page says soul", %{conn: conn, ctx: ctx} do
      :ok = open_brain!(ctx)
      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")

      settled(
        fn ->
          has_element?(view, "#aqua-card-explorer") and has_element?(view, "#aqua-restore")
        end,
        "the page read"
      )

      page = view |> render() |> LazyHTML.from_fragment()

      hints =
        for attribute <- ~w(title placeholder aria-label alt),
            said <- LazyHTML.attribute(LazyHTML.query(page, "[#{attribute}]"), attribute),
            do: said

      # Each control that asks first, pressed: its card's words, the card
      # then closed with nothing done.
      asks =
        for button <- LazyHTML.query(page, ~s([phx-click^="ask_"])) do
          [attributes] = LazyHTML.attributes(button)

          pressed =
            for {name, value} <- attributes,
                name == "phx-click" or String.starts_with?(name, "phx-value-"),
                into: "",
                do: ~s([#{name}="#{value}"])

          view |> element(pressed) |> render_click()
          %{title: title, sentence: sentence, label: label} = ask_card(view)
          view |> element(~s(#system-layer [data-test="prompt-dismiss"])) |> render_click()
          Enum.join([title, sentence || "", label], "\n")
        end

      assert asks != []
      read = [LazyHTML.text(page) | hints ++ asks]

      assert read |> Enum.join("\n") |> String.contains?("Aqua")
      assert Enum.filter(read, &(&1 =~ ~r/soul/i)) == []
      Cyfr.Test.Sandbox.end_views()
    end

    # What the form makes, the person made: the member is the athanor's
    # own, and a restore of the shipped files keeps it as it is.
    test "a member made from the form is the athanor's own, and a restore keeps its file",
         %{conn: conn, ctx: ctx} do
      :ok = open_brain!(ctx)
      actor = Sanctum.Context.actor(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      make!(view, "#aqua-new-member", "Opus", "reagent:openai", "open-1")
      edit!(view, "Opus")
      settled(fn -> has_element?(view, "#aqua-card-Opus", "yours") end, "the made member's card")
      refute has_element?(view, "#aqua-card-Opus", "shipped")
      {:ok, bytes} = Arca.get(actor, Aqua.Files.Path.crew_file("Opus"))

      view |> element("#aqua-restore button[phx-click=ask_restore_shipped]") |> render_click()

      assert ask_card(view) ==
               %{title: "Reset Aqua's files?", sentence: nil, label: "Reset"}

      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result", "Kept (1)")
      assert render(view) =~ "aqua/crew/Opus.md"
      assert {:ok, ^bytes} = Arca.get(actor, Aqua.Files.Path.crew_file("Opus"))
      Cyfr.Test.Sandbox.end_views()
    end

    # The shipped API brains are the model reagents of Aqua's fixed list,
    # each a key row, and each program brain CYFR ships is one program row,
    # in the order CYFR ships them, which no key row reads the same name of.
    test "with the shipped brains installed, the page offers each API brain as a key row and " <>
           "each program brain CYFR ships as a program row, once each",
         %{conn: conn, ctx: ctx} do
      shipped = ~w(openai openrouter)
      Cyfr.Test.SeedBundle.lay!(shipped)
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Aqua.Files.Index.sync(ctx)

      {view, _html} = mount_athanor(conn, "/aqua")
      keys = for "aqua-key-" <> name <- row_ids(view, "#aqua-keys > div"), do: name

      programs =
        for "aqua-program-" <> name <- row_ids(view, ~s(#aqua-programs [id^="aqua-program-"])),
            do: name

      assert Enum.sort(keys) == Enum.sort(shipped)
      # A program Aqua and crew cannot run on is on the Programs page alone.
      assert programs == Enum.map(offered(), & &1.name)
      refute "cursor" in programs
      assert keys -- programs == keys, "a program brain's name is no model reagent's beside it"
      Cyfr.Test.Sandbox.end_views()
    end

    # Each program brain CYFR ships is a program row, named by its title.
    # Not installed, its Set up opens the window for it; once its row
    # stands and its program's listing is refused, as a program with no
    # sign-in refuses it, its row offers its Sign in; once the listing
    # answers it is signed in, and a crew member's editor offers it as a
    # harness and then the models its program lists. Choosing it makes
    # that crew member name the program and no model reagent, and asks
    # nothing. Its access
    # saved, a move to a key takes the program away again, and the access
    # with it in the same write, so the member answers on the key's brain
    # once a model of the key's is chosen.
    for %{name: name, title: title, command: command, works?: true} <- Prima.Drivers.all() do
      @tag brain: {name, title, command}
      test "the page offers #{name} as a program brain, sets it up, signs it in and makes it " <>
             "a crew member's harness; a move to a key takes it back",
           %{conn: conn, ctx: ctx, brain: {name, title, command}} do
        fake = backends!()
        publish_brain!(ctx, "openai", %{})
        remember_catalogue!(%{"openai" => ["open-1"]}, %{"openai" => "r:local.openai:0.1.0"})
        {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "create", "name" => "mine"})
        {:ok, before} = get_agent(ctx, "mine")
        assert before["program"] == nil

        {view, _html} = mount_athanor(conn, "/aqua")
        brain = "#aqua-program-" <> name
        offered = ~s(#aqua-card-mine-harness optgroup option[value="program:#{name}"])
        need = if name == "opencode", do: "free models, no sign-in needed", else: "your own plan"
        assert has_element?(view, brain <> ~s([data-state="program_missing"]), "Not installed")
        assert has_element?(view, brain, title)
        assert has_element?(view, brain, need)

        view |> element(brain <> ~s( [data-test="set-up"]), "Set up") |> render_click()
        assert has_element?(view, ~s(#set-up-window [data-test="set-up"]), "Set up #{title}")
        view |> element(~s(#set-up-window [data-test="set-up-close"])) |> render_click()

        # Its row stands: asked, Checking… until it answers, and offered.
        # Chosen on an editor it is asked again, and has no sign-in yet.
        row = program_row!(ctx, name, command)
        reread_setup(view)

        settled(
          fn -> has_element?(view, brain <> ~s([data-state="checking"]), "Checking…") end,
          "checking"
        )

        refute has_element?(view, brain <> ~s( [data-test="set-up"]))
        harness!(view, "mine", "program:#{name}")

        lists!(
          fake,
          row,
          fn -> has_element?(view, ~s(#aqua-card-mine [data-test="list-again"])) end,
          {:signed_out, @signed_out}
        )

        assert has_element?(view, brain <> ~s([data-state="signed_out"]), "Needs sign-in")
        assert has_element?(view, brain <> ~s( [data-test="sign-in"]), "Sign in")
        refute has_element?(view, offered)
        assert get_agent(ctx, "mine") == {:ok, before}

        # Signed in, as its status says; OpenCode has no way to say, and its
        # free models need none.
        {answered, state} =
          if name == "opencode",
            do: {"unknown", "No sign-in needed"},
            else: {"signed_in", "Ready"}

        listing = [
          %{"id" => "the-model", "name" => "The model", "efforts" => []},
          %{"id" => "other", "name" => "Other", "efforts" => []}
        ]

        view |> element(~s(#aqua-card-mine [data-test="list-again"])) |> render_click()

        lists!(
          fake,
          row,
          fn -> has_element?(view, brain <> ~s([data-state="#{answered}"])) and idle?(view) end,
          listing
        )

        assert has_element?(view, brain <> ~s([data-state="#{answered}"]), state)

        # Nothing is left to do with one that needs no sign-in, or has it,
        # but to check it, or to sign a provider of the person's own in.
        left = if name == "opencode", do: ["Check", "Sign in"], else: ["Check"]
        assert words(view, brain <> " button") == left
        assert choices(view, offered) == [{"program:#{name}", title}]
        assert get_agent(ctx, "mine") == {:ok, before}

        settled(
          fn ->
            model_choices(view, "mine") == [
              {"-", "Choose a model"},
              {"", "The program's default"},
              {"the-model", "The model"},
              {"other", "Other"}
            ]
          end,
          "the program's models on the card"
        )

        model!(view, "mine", "the-model")

        assert get_agent(ctx, "mine") ==
                 {:ok,
                  %{
                    before
                    | "program" => name,
                      "model" => "the-model",
                      "brain_ref" => nil
                  }}

        # Its driver lists one access choice, which tells a person nothing:
        # the card shows none.
        refute has_element?(view, "#aqua-card-mine-access select:not([disabled])")

        # Saved elsewhere, the access is the member's own.
        [choice] = driver_access(command)

        {:ok, _} =
          Cyfr.Test.AquaTool.call(ctx, %{
            "action" => "update",
            "name" => "mine",
            "options_patch" => %{"access" => choice["id"]}
          })

        saved = %{"access" => choice["id"]}

        assert get_agent(ctx, "mine") ==
                 {:ok,
                  %{
                    before
                    | "program" => name,
                      "model" => "the-model",
                      "brain_ref" => nil,
                      "options" => saved
                  }}

        # A key is a model reagent: once its model is picked the program goes,
        # and so does the access, in the same write: an API brain has none
        # to choose.
        described!(ctx, "r:local.openai:0.1.0", %{"open-1" => []})
        on_program = get_agent(ctx, "mine")
        harness!(view, "mine", "reagent:openai")
        assert get_agent(ctx, "mine") == on_program
        model!(view, "mine", "openai::open-1")

        assert get_agent(ctx, "mine") ==
                 {:ok, %{before | "brain_ref" => "r:local.openai", "model" => "open-1"}}

        settled(fn -> not has_element?(view, "#aqua-card-mine-access") end, "no access")

        # And the member answers a post on its new brain.
        Cyfr.Test.Sandbox.end_views()
        answered_on_open!(ctx, "mine")
      end
    end

    # A move takes off only what the new harness does not list, applied to
    # the member's options as they stand when it lands: an option set
    # elsewhere since the page read them is kept.
    test "a move keeps an option set elsewhere since the page read it", %{conn: conn, ctx: ctx} do
      fake = backends!()
      claude = brain_row!(ctx, "claude-code")
      codex = brain_row!(ctx, "openai-codex")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "title" => "Mine",
          "program" => "claude-code",
          "model" => "opus",
          "options" => %{"effort" => "high", "access" => "default"}
        })

      {view, _html} = mount_athanor(conn, "/aqua")

      edit!(view, "mine")

      lists_each!(fake, [claude, codex], fn ->
        has_element?(view, ~s(#aqua-card-mine-harness option[value="program:openai-codex"])) and
          has_element?(view, ~s(#aqua-card-mine-option-effort option[value="low"]))
      end)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "mine",
          "options_patch" => %{"effort" => "low"}
        })

      harness!(view, "mine", "program:openai-codex")

      lists_each!(fake, [claude, codex], fn ->
        has_element?(view, ~s(#aqua-card-mine-model option[value="opus"]))
      end)

      model!(view, "mine", "opus")

      assert {:ok, %{"program" => "openai-codex", "model" => "opus", "options" => options}} =
               get_agent(ctx, "mine")

      assert options == %{"effort" => "low"}
      Cyfr.Test.Sandbox.end_views()
    end

    # What a model chosen takes off is held to the member's options as they stand
    # when it lands: a value saved elsewhere since the page read them, one
    # the new model does not list, goes, and the member answers on it.
    test "a model chosen takes off a value saved elsewhere since the page read it that the new " <>
           "model does not list",
         %{conn: conn, ctx: ctx} do
      publish_brain!(ctx, "openai", %{})

      remember_catalogue!(%{"openai" => ["open-1", "open-2"]}, %{
        "openai" => "r:local.openai:0.1.0"
      })

      described!(ctx, "r:local.openai:0.1.0", %{
        "open-1" => [%{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]}],
        "open-2" => [%{"name" => "effort", "kind" => "enum", "values" => ["low"]}]
      })

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "title" => "Mine",
          "brain_ref" => "r:local.openai",
          "model" => "open-1",
          "options" => %{"effort" => "low"}
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      pick = ~s(#aqua-card-mine-model option[value="openai::open-2"])
      edit!(view, "mine")
      settled(fn -> has_element?(view, pick) end, "the card's models")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "mine",
          "options_patch" => %{"effort" => "high"}
        })

      view |> form("#aqua-card-mine-model", %{"value" => "openai::open-2"}) |> render_change()

      assert {:ok,
              %{
                "brain_ref" => "r:local.openai",
                "model" => "open-2",
                "options" => options
              }} =
               get_agent(ctx, "mine")

      assert options == %{}
      Cyfr.Test.Sandbox.end_views()
      answered_on_open!(ctx, "mine")
    end

    # A model picked on a card names the card's whole brain: a card left
    # open on Claude Code while the member was moved to Codex elsewhere
    # puts the member back on Claude Code with the model picked, holding
    # only what Claude Code lists, and its next turn runs there.
    test "a model picked on a card left open on another program puts the member on the card's " <>
           "program",
         %{conn: conn, ctx: ctx} do
      Cyfr.Test.SeedBundle.lay!(~w(files http))
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
      :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Aqua.Files.Index.sync(ctx)

      fake = backends!()
      claude = brain_row!(ctx, "claude-code")
      codex = brain_row!(ctx, "openai-codex")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "title" => "Mine",
          "program" => "claude-code",
          "model" => "opus",
          "options" => %{"effort" => "high"}
        })

      {view, _html} = mount_athanor(conn, "/aqua")

      edit!(view, "mine")

      lists_each!(fake, [claude, codex], fn ->
        has_element?(view, ~s(#aqua-card-mine-model option[value="haiku"]))
      end)

      # The load's ask of Codex, one program to an ask, runs after the
      # editor's.
      loaded!(view, fake, [{claude, {:refused, "Not now."}}, {codex, {:refused, "Not now."}}])

      # Elsewhere: moved to Codex, with an effort and Codex's access saved.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "mine",
          "program" => "openai-codex",
          "model" => "gpt-6.1-sol",
          "options_patch" => %{"effort" => "low", "access" => "full-access"}
        })

      settled(
        fn ->
          has_element?(
            view,
            ~s(#aqua-card-mine-model input[name="program"][value="openai-codex"])
          )
        end,
        "the card on Codex"
      )

      # The pick the card left open sends, as it showed the member.
      view
      |> with_target("#aqua-agents")
      |> render_change("editor_set_model", %{
        "name" => "mine",
        "brain" => "program",
        "program" => "claude-code",
        "value" => "haiku"
      })

      assert {:ok,
              %{
                "program" => "claude-code",
                "brain_ref" => nil,
                "model" => "haiku",
                "options" => options
              }} = get_agent(ctx, "mine")

      assert options == %{"effort" => "low"}
      Cyfr.Test.Sandbox.end_views()

      actor = Sanctum.Context.actor(ctx)
      {:ok, room} = Arca.Test.Days.thread(actor)
      {:ok, thread} = Aqua.Tape.crew_thread(ctx, room.id, "mine")

      turn_id = handed!(ctx, room, thread, "hello")

      answers!(fake, claude, "Hello from Claude Code.", fn ->
        match?({:ok, %{status: "completed"}}, Aqua.Tape.turn(ctx, turn_id))
      end)

      assert_received {:driver_start, %{"config" => config}}
      assert config == %{"model" => "haiku", "effort" => "low"}
    end

    # The program a card's pick names is the one its form showed, not the
    # page's copy of the member: a pick that lands after the card has
    # moved to an API brain still puts the member on that program, and
    # never leaves it with no brain.
    test "a model picked on a program's card lands after the card moved to an API brain " <>
           "and names the program its form showed",
         %{conn: conn, ctx: ctx} do
      Cyfr.Test.SeedBundle.lay!(~w(files http))
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
      :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Aqua.Files.Index.sync(ctx)
      open_brain!(ctx)

      fake = backends!()
      claude = brain_row!(ctx, "claude-code")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "title" => "Mine",
          "program" => "claude-code",
          "model" => "opus"
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      shown = ~s(#aqua-card-mine-model input[name="program"][value="claude-code"])

      edit!(view, "mine")

      lists_each!(fake, [claude], fn ->
        has_element?(view, ~s(#aqua-card-mine-model option[value="haiku"]))
      end)

      assert has_element?(view, shown)

      # The card moves to an API brain before the pick lands.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "mine",
          "program" => nil,
          "brain_ref" => "r:local.openai",
          "model" => "open-1"
        })

      send(view.pid, {:refresh, :agents})
      settled(fn -> not has_element?(view, shown) end, "the card on the API brain")

      # The pick the program's form sent, as it showed the card.
      view
      |> with_target("#aqua-agents")
      |> render_change("editor_set_model", %{
        "name" => "mine",
        "brain" => "program",
        "program" => "claude-code",
        "value" => "haiku"
      })

      assert {:ok, %{"program" => "claude-code", "brain_ref" => nil, "model" => "haiku"}} =
               get_agent(ctx, "mine")
    end

    # A program's pick that names no program, or names one that is no
    # text, changes nothing and leaves the page open.
    test "a program's model pick that names no program changes nothing", %{conn: conn, ctx: ctx} do
      open_brain!(ctx)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "title" => "Mine",
          "brain_ref" => "r:local.openai",
          "model" => "open-1"
        })

      {:ok, before} = get_agent(ctx, "mine")
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "mine")
      settled(fn -> has_element?(view, "#aqua-card-mine-model") end, "the card")

      for {program, value} <- [{"", ""}, {%{"a" => "b"}, "haiku"}] do
        view
        |> with_target("#aqua-agents")
        |> render_change("editor_set_model", %{
          "name" => "mine",
          "brain" => "program",
          "program" => program,
          "value" => value
        })

        assert has_element?(view, "#aqua-card-mine-model")
        assert get_agent(ctx, "mine") == {:ok, before}
      end
    end

    # Access is a choice only where a program's driver lists two or more:
    # with fewer, one tells a person nothing, so the form and the editor
    # show it closed, as they show it before the list came, the closed card
    # shows none, a closed control sends none and the member stores none,
    # and the driver runs its first. A member's stored
    # access is kept through a write of another option.
    for {count, access} <- [
          {0, []},
          {1, [%{"id" => "default", "name" => "Default mode"}]},
          {2,
           [
             %{"id" => "default", "name" => "Default mode"},
             %{"id" => "plan", "name" => "Plan mode"}
           ]}
        ] do
      @tag access: access
      test "with #{count} access choices, Access opens only for two or more, and a stored " <>
             "access is kept",
           %{conn: conn, ctx: ctx, access: access} do
        fake = backends!()
        row = brain_row!(ctx, "claude-code")
        %{title: title} = Opus.Programs.Definition.brain("claude-code")
        listing = {:access, access}
        shown? = match?([_, _ | _], access)

        {:ok, _} =
          Cyfr.Test.AquaTool.call(ctx, %{
            "action" => "create",
            "name" => "Kept",
            "program" => "claude-code",
            "model" => "opus",
            "options" => %{"access" => "default"}
          })

        {view, _html} = mount_athanor(conn, "/aqua")
        new = "#aqua-new-member"
        choose!(view, new, "Made", "program:claude-code")

        lists!(
          fake,
          row,
          fn -> has_element?(view, new <> ~s( select[name="model"] option[value="opus"])) end,
          listing
        )

        view |> form(new, %{"model" => "opus"}) |> render_change()
        picker = new <> ~s( select[name="options[access]"])
        assert has_element?(view, new <> ~s( select[name="options[access]"]))
        assert has_element?(view, new <> ~s{ [name="options[access]"]:not([disabled])}) == shown?

        if shown? do
          refute has_element?(view, picker <> "[disabled]")

          assert choices(view, picker <> " option") == [
                   {"default", "Default mode"},
                   {"plan", "Plan mode"}
                 ]

          view |> form(new, %{"options" => %{"access" => "plan"}}) |> render_submit()
        else
          view |> form(new) |> render_submit()
        end

        assert {:ok, %{"program" => "claude-code", "model" => "opus", "options" => made}} =
                 get_agent(ctx, "Made")

        assert made == if(shown?, do: %{"access" => "plan"}, else: %{})

        # The rows name each one's program and model.
        settled(fn -> has_element?(view, "#aqua-card-Made") end, "Made's row")

        for member <- ["Made", "Kept"],
            do:
              assert(
                words(view, "#aqua-card-#{member} [data-test=runs-on]") == ["#{title} · Opus"]
              )

        # The editor offers it alike, the one stored chosen, and saves the
        # one picked, and a write of another option keeps the access stored.
        edit!(view, "Kept")

        lists!(
          fake,
          row,
          fn -> has_element?(view, ~s(#aqua-card-Kept-option-effort option[value="low"])) end,
          listing
        )

        assert has_element?(view, "#aqua-card-Kept-access select")
        assert has_element?(view, "#aqua-card-Kept-access select:not([disabled])") == shown?

        # Where it is a choice, the one picked in the editor is saved.
        if shown? do
          assert choices(view, "#aqua-card-Kept-access select:not([disabled]) option") == [
                   {"default", "Default mode"},
                   {"plan", "Plan mode"}
                 ]

          assert choices(view, "#aqua-card-Kept-access option[selected]") == [
                   {"default", "Default mode"}
                 ]

          view |> form("#aqua-card-Kept-access", %{"value" => "plan"}) |> render_change()
          assert {:ok, %{"options" => picked}} = get_agent(ctx, "Kept")
          assert picked == %{"access" => "plan"}
        end

        view |> form("#aqua-card-Kept-option-effort", %{"value" => "low"}) |> render_change()

        assert {:ok, %{"options" => kept}} = get_agent(ctx, "Kept")
        assert kept == %{"access" => if(shown?, do: "plan", else: "default"), "effort" => "low"}
        Cyfr.Test.Sandbox.end_views()
      end
    end

    # A member moved from one program brain to the other keeps each option
    # whose value the new program lists, and drops any other: the access
    # the first driver listed is none of the second's, so it goes, and the
    # member's turn on the second program starts with no access named,
    # taking that driver's first choice, and answers.
    for {from, to} <- [{"claude-code", "openai-codex"}, {"openai-codex", "claude-code"}] do
      @tag move: {from, to}
      test "a member moved from #{from} to #{to} drops the access #{to} does not list, and " <>
             "answers on #{to}",
           %{conn: conn, ctx: ctx, move: {from, to}} do
        # The fill over a seed whose hands Aqua's tools need are installed.
        Cyfr.Test.SeedBundle.lay!(~w(files http))
        :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)

        :ok =
          Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())

        {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
        {:ok, _} = Aqua.Files.Index.sync(ctx)

        fake = backends!()
        from_row = brain_row!(ctx, from)
        to_row = brain_row!(ctx, to)
        [from_access] = driver_access(Arca.ProgramStorage.driver(from_row))

        {:ok, _} =
          Cyfr.Test.AquaTool.call(ctx, %{
            "action" => "create",
            "name" => "mine",
            "title" => "Mine",
            "program" => from,
            "model" => "opus",
            "options" => %{"effort" => "high", "access" => from_access["id"]}
          })

        {view, _html} = mount_athanor(conn, "/aqua")
        edit!(view, "mine")

        lists_each!(fake, [from_row, to_row], fn ->
          has_element?(view, ~s(#aqua-card-mine-harness option[value="program:#{to}"])) and
            has_element?(view, ~s(#aqua-card-mine-option-effort option[value="low"]))
        end)

        # Each driver lists one access choice, so neither card shows one.
        refute has_element?(view, "#aqua-card-mine-access select:not([disabled])")

        unmoved = get_agent(ctx, "mine")
        harness!(view, "mine", "program:#{to}")
        assert get_agent(ctx, "mine") == unmoved

        lists_each!(fake, [from_row, to_row], fn ->
          has_element?(view, ~s(#aqua-card-mine-model option[value="opus"])) and idle?(view)
        end)

        # Its model chosen from the new program's listing, the effort stays.
        model!(view, "mine", "opus")

        assert {:ok,
                %{
                  "program" => ^to,
                  "model" => "opus",
                  "brain_ref" => nil,
                  "options" => options
                }} = get_agent(ctx, "mine")

        assert options == %{"effort" => "high"}

        refute has_element?(view, "#aqua-card-mine-access select:not([disabled])")

        Cyfr.Test.Sandbox.end_views()

        # A post to the member runs on the new program, which starts with
        # the effort kept and no access named.
        actor = Sanctum.Context.actor(ctx)
        {:ok, room} = Arca.Test.Days.thread(actor)
        {:ok, thread} = Aqua.Tape.crew_thread(ctx, room.id, "mine")

        turn_id = handed!(ctx, room, thread, "hello")

        answers!(fake, to_row, "Hello from #{to}.", fn ->
          match?({:ok, %{status: "completed"}}, Aqua.Tape.turn(ctx, turn_id))
        end)

        assert_received {:driver_start, %{"config" => config}}
        assert config == %{"model" => "opus", "effort" => "high"}

        assert ["Hello from #{to}."] ==
                 for(
                   %{turn_id: ^turn_id, sent_by: "mine", kind: "text", content: said} <-
                     Arca.ThreadStorage.messages(actor, thread.id),
                   do: said
                 )
      end
    end

    test "a key keeps its model containing the picker separator", %{conn: conn, ctx: ctx} do
      publish_brain!(ctx, "openai", %{})

      remember_catalogue!(
        %{"openai" => ["vendor::model"]},
        %{"openai" => "r:local.openai:0.1.0"}
      )

      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "create", "name" => "mine"})
      {:ok, before} = get_agent(ctx, "mine")

      {view, _html} = mount_athanor(conn, "/aqua")

      harness!(view, "mine", "reagent:openai")
      model!(view, "mine", "openai::vendor::model")

      assert get_agent(ctx, "mine") ==
               {:ok, %{before | "brain_ref" => "r:local.openai", "model" => "vendor::model"}}

      Cyfr.Test.Sandbox.end_views()
    end

    # Aqua answers with the brain, model and options of the crew member it
    # runs on: choosing one asks nothing.
    test "choosing the crew member Aqua runs on asks nothing",
         %{conn: conn, ctx: ctx} do
      publish_brain!(ctx, "openai", %{})

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "title" => "Mine",
          "brain_ref" => "r:local.openai",
          "model" => "open-1"
        })

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      {view, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, ~s(#aqua-key-openai[data-state="ready"]))
      # Each member's row names the key and the model Aqua would run on.
      assert words(view, ~s(#aqua-card-mine [data-test="runs-on"])) == ["openai · open-1"]

      run_aqua_on!(view, "mine")

      assert {:ok, %{"member" => "mine", "brain_ref" => "r:local.openai", "model" => "open-1"}} =
               get_agent(ctx, "aqua")

      # The page names who Aqua runs on, and Aqua has no model of its own.
      settled(
        fn -> has_element?(view, ~s(#aqua-card-mine [data-test="aqua-runs-here"]), "Mine") end,
        "Aqua on Mine"
      )

      assert words(view, @runs_on) == [
               "Aqua runs on Mine · openai · open-1"
             ]

      refute has_element?(view, "#aqua-card-aqua-model")

      Cyfr.Test.Sandbox.end_views()
    end

    test "an unrelated reload does not re-enable Install while its fetch is running",
         %{conn: conn, ctx: ctx} do
      :ok = soul_names_missing_brain!(ctx)

      {view, _html} = mount_athanor(conn, "/aqua")

      # The section is told an install started, then reloaded for an
      # unrelated reason. A button re-enabled here invites a second
      # download of the same reagent.
      send_update_agents(view, installing: "r:local.openrouter")
      send_update_agents(view, load: true)

      assert has_element?(view, "button[phx-click=install_brain][disabled]")

      # The install that ends is the one named, and only then.
      send_update_agents(view, installed: "r:someone.else", said: {:info, "Installed."})
      assert has_element?(view, "button[phx-click=install_brain][disabled]")

      send_update_agents(view, installed: "r:local.openrouter", said: {:info, "Installed."})
      assert has_element?(view, "button[phx-click=install_brain]:not([disabled])")
    end

    test "the prompt editor is a dialog with a sibling backdrop and an Escape of its own",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/aqua")
      refute has_element?(view, "#prompt-editor")

      view
      |> with_target("#aqua-agents")
      |> render_click("editor_edit_prompt", %{"name" => "aqua"})

      assert has_element?(view, "#prompt-editor textarea[name=content]")

      # A click into the textarea must not cancel: no cancel binding sits on
      # an ancestor of the content — the backdrop is a sibling. Escape is
      # the dialog's own cancel, which its hook answers with the editor's
      # cancel (`data-cancel`), so the editor closes as its Cancel closes it.
      refute has_element?(view, "#prompt-editor[phx-click]")
      refute has_element?(view, "#prompt-editor [phx-click-away]")
      assert has_element?(view, ~s(#prompt-editor[phx-hook="Sheet"]))

      [cancel] =
        view
        |> element("#prompt-editor")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-cancel")

      assert [["push", %{"event" => "editor_cancel_prompt"}]] = Jason.decode!(cancel)

      view |> with_target("#aqua-agents") |> render_click("editor_cancel_prompt", %{})
      refute has_element?(view, "#prompt-editor")
    end

    # N19: "Prompt saved." speaks of its own save: opened again, the
    # editor says nothing of the last one, and a save lost to a change
    # made elsewhere leaves no success behind.
    test "no stale success after an edit loses a conflict", %{conn: conn, ctx: ctx} do
      {view, _} = mount_athanor(conn, "/aqua")
      agents = with_target(view, "#aqua-agents")
      render_click(agents, "editor_edit_prompt", %{"name" => "aqua"})
      view |> form("#prompt-editor form", %{"content" => "# Mine"}) |> render_submit()
      assert has_element?(view, "#aqua-prompt-said", "Prompt saved.")
      render_click(agents, "editor_edit_prompt", %{"name" => "aqua"})
      {:ok, %{"content_digest" => read}} = get_agent(ctx, "aqua")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "content" => "# Theirs",
          "expected_digest" => read
        })

      html = view |> form("#prompt-editor form", %{"content" => "# Again"}) |> render_submit()
      assert html =~ "The prompt changed since you opened it"
      render_click(agents, "editor_cancel_prompt", %{})
      refute has_element?(view, "#aqua-prompt-said", "Prompt saved.")
    end

    test "the prompt editor saves the soul's prompt it opened, and refuses to save over another " <>
           "member's edit made since",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/aqua")
      agents = with_target(view, "#aqua-agents")

      render_click(agents, "editor_edit_prompt", %{"name" => "aqua"})
      html = view |> form("#prompt-editor form", %{"content" => "# Mine"}) |> render_submit()

      refute html =~ "Save failed"
      assert {:ok, %{"content" => "# Mine"}} = get_agent(ctx, "aqua")
      refute has_element?(view, "#prompt-editor")

      render_click(agents, "editor_edit_prompt", %{"name" => "aqua"})
      assert has_element?(view, "#prompt-editor textarea[name=content]", "# Mine")

      {:ok, %{"content_digest" => read}} = get_agent(ctx, "aqua")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "content" => "# Theirs",
          "expected_digest" => read
        })

      html = view |> form("#prompt-editor form", %{"content" => "# Again"}) |> render_submit()

      assert html =~ "The prompt changed since you opened it"
      assert {:ok, %{"content" => "# Theirs"}} = get_agent(ctx, "aqua")
      assert has_element?(view, "#prompt-editor textarea[name=content]")
    end

    # Nothing runs a prompt CYFR no longer shows: a crew file that still
    # holds one stands on the page as the sentence that says what to do.
    test "a crew member whose file still holds a prompt is shown as what to change, in place of its card",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "claude-code")

      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          Aqua.Files.Path.agent_file("explorer"),
          "---\ntitle: Explorer\n---\n\nYou are the explorer.\n"
        )

      {view, _html} = mount_athanor(conn, "/aqua")

      settled(fn -> has_element?(view, "#aqua-refused-explorer") end, "the explorer's sentence")

      assert has_element?(
               view,
               "#aqua-refused-explorer[data-test=crew-refused]",
               Aqua.Files.Agent.prompt_refused("explorer")
             )

      refute has_element?(view, "#aqua-card-explorer")
      assert has_element?(view, "#aqua-card-claude-code")
      Cyfr.Test.Sandbox.end_views()
    end

    # A soul whose file lists its tools under the retired `tool_policy`:
    # the section says what to change in place of every card, and the
    # rest of the page renders.
    test "a soul that still holds tool_policy says what to change in place of every card",
         %{conn: conn, ctx: ctx} do
      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          Aqua.Files.Path.soul_file(),
          "---\ntitle: Aqua\ntool_policy:\n  files.read: auto\n---\n\nsoul\n"
        )

      {view, _html} = mount_athanor(conn, "/aqua")

      assert texts(view, ~s([data-test="agents-unavailable"])) == [
               Prima.AgentRef.tool_policy_retired()
             ]

      refute has_element?(view, "[id^=aqua-card-]")
      refute has_element?(view, ~s(#aqua-new-member, [data-test="new-member-waits"]))
      refute render(view) =~ "own file is missing"
      assert has_element?(view, "#aqua-notes")
    end

    # The soul's list names one action an entry, so what the page shows is
    # what a turn is offered: a file that names a tool's actions as `tool.*`
    # is refused, and the section names the entry and says what to write.
    test "a soul whose tools list holds a wildcard names the entry in place of every card",
         %{conn: conn, ctx: ctx} do
      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          Aqua.Files.Path.soul_file(),
          "---\ntitle: Aqua\ntools:\n  - storage.*\n  - files.read\n---\n\nsoul\n"
        )

      {view, _html} = mount_athanor(conn, "/aqua")

      assert texts(view, ~s([data-test="agents-unavailable"])) == [
               Prima.AgentRef.tools_entry_invalid("storage.*")
             ]

      assert Prima.AgentRef.tools_entry_invalid("storage.*") =~ "`storage.*`"
      assert Prima.AgentRef.tools_entry_invalid("storage.*") =~ "list each action by name"
      refute has_element?(view, "[id^=aqua-card-]")
    end

    # Opening the page asks each program whose row stands once, and a
    # reload of its sections asks nothing more. Until it answers, the
    # member's row shows the stored model by its id while no name is known,
    # and Checking…, as the program's row does. A press opens the editor,
    # which asks again.
    test "opening the page asks each program once, and opening an editor asks again",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      home = Prima.Instance.Wire.encode_home(ctx.instance, row.id)
      :ok = member!(ctx, "claude-code")
      card = "#aqua-card-claude-code"

      {view, _html} = mount_athanor(conn, "/aqua")
      runs_on = card <> ~s( [data-test="runs-on"])
      settled(fn -> has_element?(view, runs_on) end, "the row")
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^home}, _fields}, 5_000
      reread_setup(view)
      send_update_agents(view, load: true)
      _ = render(view)
      refute_receive {:session, "open", _open, _fields}, 500

      assert words(view, runs_on) == ["Claude Code · opus"]
      refute has_element?(view, card <> "-model")
      assert has_element?(view, card <> ~s( [data-test="member-state"]), "Checking…")
      refute has_element?(view, card <> ~s( [data-test="program-signed-out"]))
      # Not known signed out, it is one Aqua can be put on.
      assert has_element?(view, ~s(#aqua-runs-on-member option[value="claude-code"]))

      assert has_element?(
               view,
               ~s(#aqua-program-claude-code[data-state="checking"]),
               "Checking…"
             )

      loaded!(view, fake, [{row, {:refused, "Not now."}}])

      edit!(view, "claude-code")
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^home}, _fields}, 5_000
      lists!(fake, row, fn -> has_element?(view, card <> ~s(-model option[value="haiku"])) end)

      # What was listed is known: a page opened later names the model by it
      # before its own ask answers.
      flush_sessions()
      {later, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> words(later, runs_on) == ["Claude Code · Opus"] end, "the name")
      loaded!(later, fake, [{row, {:refused, "Not now."}}])
      Cyfr.Test.Sandbox.end_views()
    end

    # A CYFR with no room is not a program signed out: the member stays as
    # it was, the form to make one stays, and the editor says there is no
    # room, with Try again, which asks again.
    test "a full CYFR keeps the member and the form, and reads nothing signed out",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      {:ok, before} = get_agent(ctx, "claude-code")
      card = "#aqua-card-claude-code"

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:refused, "Not now."}}])
      ScriptedBackends.refuse_once(fake, "open", "capacity")
      edit!(view, "claude-code")

      settled(
        fn ->
          has_element?(
            view,
            card <> ~s( [data-test="listing-failed"]),
            "could not start: no more programs, or no more of this program's sessions, may " <>
              "run on this CYFR at once. Stop one on the Programs page, or wait."
          )
        end,
        "no room said"
      )

      refute has_element?(view, card <> ~s( [data-test="sign-in"]))
      refute render(view) =~ "signed out"
      refute render(view) =~ "cannot be read right now"
      assert has_element?(view, ~s(#aqua-program-claude-code[data-state="not_checked"]))
      assert has_element?(view, "#aqua-new-member-open", "New crew member")
      assert get_agent(ctx, "claude-code") == {:ok, before}

      view |> element(card <> ~s( [data-test="list-again"])) |> render_click()
      lists!(fake, row, fn -> has_element?(view, card <> ~s(-model option[value="haiku"])) end)
      refute has_element?(view, card <> ~s( [data-test="listing-failed"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # Effort follows the model: each model takes efforts of its own, a
    # change of model clears one the new model does not list, and a model
    # with none disables Effort.
    test "a model change clears an effort the new model does not list", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      effort = "#aqua-card-claude-code-option-effort"

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "claude-code",
          "options_patch" => %{"effort" => "max", "access" => "default"}
        })

      listing = [
        %{"id" => "opus", "name" => "Opus", "efforts" => ["low", "high", "max"]},
        %{"id" => "sonnet", "name" => "Sonnet", "efforts" => ["low", "max"]},
        %{"id" => "haiku", "name" => "Haiku", "efforts" => []}
      ]

      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "claude-code")

      lists!(
        fake,
        row,
        fn -> has_element?(view, effort <> ~s( option[value="high"])) end,
        listing
      )

      assert texts(view, effort <> " option") == ["default", "low", "high", "max"]

      model!(view, "claude-code", "sonnet")

      assert {:ok,
              %{"model" => "sonnet", "options" => %{"effort" => "max", "access" => "default"}}} =
               get_agent(ctx, "claude-code")

      settled(fn -> texts(view, effort <> " option") == ["default", "low", "max"] end, "Sonnet's")

      model!(view, "claude-code", "haiku")
      assert {:ok, %{"model" => "haiku", "options" => options}} = get_agent(ctx, "claude-code")
      assert options == %{"access" => "default"}
      settled(fn -> has_element?(view, effort <> " select[disabled]") end, "Effort disabled")
      Cyfr.Test.Sandbox.end_views()
    end

    # A failed ask wipes nothing: the stored values stand, and an edit that
    # needs the list is refused with Try again.
    test "a failed ask keeps every stored value, and an edit that needs the list is refused",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      card = "#aqua-card-claude-code"

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "claude-code",
          "options_patch" => %{"effort" => "max", "access" => "default"}
        })

      {:ok, before} = get_agent(ctx, "claude-code")
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "claude-code")
      why = "Claude Code did not list its models: it did not answer in time."

      lists!(
        fake,
        row,
        fn -> has_element?(view, card <> ~s( [data-test="listing-failed"]), why) end,
        {:refused, why}
      )

      refute has_element?(view, card <> ~s( [data-test="program-signed-out"]))

      for {event, sent} <- [
            {"editor_set_model",
             %{"brain" => "program", "program" => "claude-code", "value" => "haiku"}},
            {"editor_set_option", %{"option" => "effort", "value" => "low"}}
          ] do
        assert view
               |> with_target("#aqua-agents")
               |> render_change(event, Map.put(sent, "name", "claude-code")) =~ "Try again"

        assert get_agent(ctx, "claude-code") == {:ok, before}
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # A program the form finds signed out is a step the form offers, not a
    # dead end: its Sign in opens the program's Set up, whose own terminal
    # stands in its window, and the form keeps what was entered.
    test "the form offers Sign in for a program it finds signed out, and opens its terminal",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      new = "#aqua-new-member"
      sign_in = ~s( [data-test="listing-sign-in"])

      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, new, "Maker", "program:claude-code")

      lists!(
        fake,
        row,
        fn -> has_element?(view, new <> sign_in) end,
        {:signed_out, @signed_out}
      )

      view |> element(new <> sign_in) |> render_click()
      assert has_element?(view, "#set-up-window h3", "Sign in to Claude Code")
      sign_in_closed!(view, fake, row)
      own_terminal!(view)
      assert sign_in_terminal!(view)
      assert has_element?(view, new <> ~s( input[name="name"][value="Maker"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # Chosen again, a program shows the models it listed last while it is
    # asked: what the form shows is not yet what Make takes, so Make waits
    # for this ask's list, closed, and the foot's one line says it is asked.
    test "while a program is asked again the form says so and Make waits for its list",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      brain = "program:claude-code"
      new = "#aqua-new-member"
      listed = new <> ~s( option[value="opus"])
      waits = new <> ~s( [data-test="form-foot-row"] [data-test="asking"])
      make = new <> ~s( button[type="submit"])

      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, new, "Maker", brain)
      lists!(fake, row, fn -> has_element?(view, make <> ":not([disabled])") end)
      refute has_element?(view, waits)

      view |> form(new, %{"name" => "Maker", "brain" => ""}) |> render_change()
      view |> form(new, %{"name" => "Maker", "brain" => brain}) |> render_change()
      settled(fn -> has_element?(view, waits) end, "the program asked again")
      assert has_element?(view, listed)
      assert has_element?(view, waits, "Asking Claude Code…")
      assert has_element?(view, make <> "[disabled]")

      # A press already on its way writes nothing and says nothing failed.
      pick = %{"name" => "Maker", "brain" => brain, "model" => "opus"}
      html = view |> with_target("#aqua-agents") |> render_submit("make_member", pick)
      refute html =~ "nothing was changed"
      assert {:error, _} = get_agent(ctx, "Maker")

      lists!(fake, row, fn -> has_element?(view, make <> ":not([disabled])") end)
      refute has_element?(view, waits)
      view |> form(new, pick) |> render_submit()
      made!(view, "Maker")
      assert {:ok, %{"model" => "opus"}} = get_agent(ctx, "Maker")
      Cyfr.Test.Sandbox.end_views()
    end

    # Make takes a model its program lists and that model's effort alone.
    test "Make refuses a model the program does not list and an effort its model does not take",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      new = "#aqua-new-member"

      listing = [
        %{"id" => "opus", "name" => "Opus", "efforts" => ["high"]},
        %{"id" => "haiku", "name" => "Haiku", "efforts" => []}
      ]

      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, new, "Maker", "program:claude-code")
      lists!(fake, row, fn -> has_element?(view, new <> ~s( option[value="haiku"])) end, listing)

      pick = %{"name" => "Maker", "brain" => "program:claude-code"}

      for sent <- [
            %{"model" => "invented"},
            %{"model" => "haiku", "options" => %{"effort" => "high"}}
          ] do
        assert view
               |> with_target("#aqua-agents")
               |> render_submit("make_member", Map.merge(pick, sent)) =~
                 "does not offer what was chosen"

        assert {:error, _} = get_agent(ctx, "Maker")
      end

      view |> form(new, Map.put(pick, "model", "opus")) |> render_change()
      view |> form(new, %{"options" => %{"effort" => "high"}}) |> render_change()
      view |> form(new, %{"model" => "haiku"}) |> render_change()
      assert has_element?(view, new <> ~s( select[name="options[effort]"][disabled]))
      refute has_element?(view, new <> ~s( option[value="high"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # A write is decided on the member as it is stored when it lands: the
    # model and the effort are checked together and written together, so an
    # editor left open puts no effort of the last model on the next.
    test "an edit left open cannot put the previous model's effort on its successor",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      effort = "#aqua-card-claude-code-option-effort"
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "claude-code")

      listing = [
        %{"id" => "opus", "name" => "Opus", "efforts" => ["low", "max"]},
        %{"id" => "haiku", "name" => "Haiku", "efforts" => []}
      ]

      lists!(fake, row, fn -> has_element?(view, effort <> " option[value=max]") end, listing)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "claude-code",
          "model" => "haiku"
        })

      view |> form(effort, %{"value" => "max"}) |> render_change()
      {:ok, saved} = get_agent(ctx, "claude-code")
      assert {saved["model"], saved["options"]["effort"]} == {"haiku", nil}
      Cyfr.Test.Sandbox.end_views()
    end

    # A write needs the list this opening of the editor asked for and got.
    # An earlier opening's, a pending ask and a failed one authorize
    # nothing, however the pick reaches the page.
    test "only the list this opening asked for authorizes a write", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      card = "#aqua-card-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "claude-code")
      lists!(fake, row, fn -> has_element?(view, card <> "-model option[value=haiku]") end)
      view |> element(card <> "-done") |> render_click()
      {:ok, before} = get_agent(ctx, "claude-code")

      edit!(view, "claude-code")

      picks = [
        {"editor_set_model",
         %{"brain" => "program", "program" => "claude-code", "value" => "haiku"}},
        {"editor_set_option", %{"option" => "effort", "value" => "low"}}
      ]

      pick = fn {event, sent} ->
        html =
          view
          |> with_target("#aqua-agents")
          |> render_change(event, Map.put(sent, "name", "claude-code"))

        assert get_agent(ctx, "claude-code") == {:ok, before}
        assert html =~ "Try again"
      end

      # Pending, then refused.
      Enum.each(picks, pick)

      lists!(
        fake,
        row,
        fn -> has_element?(view, card <> " [data-test=listing-failed]") end,
        {:refused, "Could not list models"}
      )

      Enum.each(picks, pick)
      Cyfr.Test.Sandbox.end_views()
    end

    # Set up's terminal is one thing at a time: an ask already out is let
    # end, then the terminal opens before any other, and nothing is asked
    # until it ends, whatever is pressed meanwhile.
    test "Set up's terminal asks nothing beside it", %{conn: conn, ctx: ctx} do
      fake = backends!()
      claude = brain_row!(ctx, "claude-code")
      codex = brain_row!(ctx, "openai-codex")
      :ok = member!(ctx, "claude-code")
      :ok = member!(ctx, "openai-codex")
      card = "#aqua-card-claude-code"
      home = claude.id
      stands!(ctx, claude, account: :signed_out)

      codex_card = "#aqua-card-openai-codex"
      codex_kept = Prima.Instance.Wire.encode_home(ctx.instance, codex.id)

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{claude, {:signed_out, @signed_out}}, {codex, {:refused, "Not now."}}])
      settled(fn -> has_element?(view, card <> " [data-test=sign-in]") end, "signed out")
      edit!(view, "openai-codex")

      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^codex_kept}, _fields},
                     5_000

      view |> element(card <> " [data-test=sign-in]") |> render_click()
      view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()
      own_terminal!(view)
      refute_receive {:session, "open", %{"mode" => "terminal"}, _fields}, 500

      screen = ~s(#set-up-window [id$="-screen"][data-session])
      lists!(fake, codex, fn -> has_element?(view, screen) end, {:refused, "Not now."})

      view |> element(codex_card <> ~s( [data-test="list-again"])) |> render_click()
      refute_receive {:session, "open", %{"mode" => "run"}, _fields}, 500
      assert has_element?(view, codex_card, "Asking OpenAI Codex…")

      ScriptedBackends.end_sessions(fake, home)

      lists_each!(fake, [claude, codex], fn ->
        has_element?(view, ~s(#aqua-program-claude-code[data-state="signed_in"])) and
          has_element?(view, ~s(#aqua-card-openai-codex-model option[value="haiku"])) and
          idle?(view)
      end)

      Cyfr.Test.Sandbox.end_views()
    end

    # A listing whose task is lost ends as failed, with Try again, and the
    # next press is answered.
    test "a lost listing task fails its listing and leaves Try again", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      card = "#aqua-card-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:refused, "Not now."}}])
      settled(fn -> has_element?(view, card <> "-edit") end, "the card")
      before = Process.list()
      edit!(view, "claude-code")
      kept = Prima.Instance.Wire.encode_home(ctx.instance, row.id)
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}, 5_000

      assert [task] =
               for(
                 pid <- Process.list() -- before,
                 {:dictionary, held} <- [Process.info(pid, :dictionary)],
                 match?([page | _] when page == view.pid, held[:"$callers"]),
                 do: pid
               )

      # Lost alone, as a task lost after it let the page go is.
      :sys.replace_state(view.pid, fn state ->
        Process.unlink(task)
        state
      end)

      Cyfr.Test.Sandbox.kill_between_queries(task)

      settled(
        fn -> has_element?(view, card <> ~s( [data-test="listing-failed"]), "did not answer") end,
        "the lost listing said"
      )

      # The question is the program's and goes on without the lost task: the
      # retry joins it, over its one session.
      view |> element(card <> ~s( [data-test="list-again"])) |> render_click()
      refute_receive {:session, "open", %{"home_id" => ^kept}, _fields}, 300
      lists!(fake, row, fn -> has_element?(view, card <> ~s(-model option[value="haiku"])) end)
      Cyfr.Test.Sandbox.end_views()
    end

    # A real sign-out reads on the member's row, and on Aqua when it runs
    # on that member, each with Sign in; a member signed out is not one
    # Aqua is put on. A page that only reads says it, and asks nothing.
    test "a known sign-out reads on the member and on Aqua on it, offers Sign in, and keeps " <>
           "Aqua off it",
         %{conn: conn, ctx: ctx} do
      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "member" => "claude-code"
        })

      stands!(ctx, row, account: :signed_out)

      state = ~s(#aqua-card-claude-code [data-test="member-state"])
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
      settled(fn -> has_element?(view, state, "Needs sign-in") end, "signed out")
      # Signed out, Aqua is set up and not ready: the pill says what it
      # needs, and its row and its member's say why.
      assert has_element?(view, @pill, "Needs sign-in")
      refute has_element?(view, "#aqua-steps")
      assert walkthrough_at(view) == {"Aqua can't answer right now", "aqua-runs-on"}
      assert has_element?(view, "#aqua-runs-on button", "Sign in")

      for card <- ["#aqua-card-claude-code", "#aqua-card-aqua"] do
        assert has_element?(
                 view,
                 card <> ~s( [data-test="program-signed-out"]),
                 "Claude Code's program is signed out. Sign it in, or choose another."
               )

        assert has_element?(view, card <> ~s( [data-test="sign-in"]), "Sign in")
      end

      refute_receive {:session, "open", _open, _fields}, 500
      Cyfr.Test.Sandbox.end_views()

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
      settled(fn -> has_element?(view, state, "Needs sign-in") end, "signed out")

      # Known signed out, it is not one Aqua can be put on: nothing offers it.
      refute has_element?(view, ~s(#aqua-runs-on-member option[value="claude-code"]))
      refute has_element?(view, "#aqua-run-on")

      Cyfr.Test.Sandbox.end_views()
    end

    # A brain's options are what its `describe` declares: the card offers
    # each by its kind and writes the value cast to that kind, and an empty
    # one takes the option off.
    test "a brain's declared options are edited on the card, each as its kind",
         %{conn: conn, ctx: ctx} do
      # No brain here is ready, so the page reads no options of its own;
      # the explorer's are given as a ready brain's `describe` declares
      # them, again after each write's re-read of the section.
      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "explorer")
      assert has_element?(view, "#aqua-card-explorer")
      refute has_element?(view, "[id$=-options]")

      declared = [
        %{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]},
        %{"name" => "budget", "kind" => "integer", "default" => 4}
      ]

      change = fn option, value ->
        send_update_agents(view, brain_options: %{"explorer" => declared})

        view
        |> element("#aqua-card-explorer-option-#{option}")
        |> render_change(%{"name" => "explorer", "option" => option, "value" => value})
      end

      send_update_agents(view, brain_options: %{"explorer" => declared})
      assert has_element?(view, "#aqua-card-explorer-options select[aria-label=effort]")

      assert has_element?(
               view,
               ~s{#aqua-card-explorer-options input[aria-label=budget][placeholder="default (4)"]}
             )

      for {option, value, want} <- [{"effort", "high", "high"}, {"budget", "8", 8}] do
        change.(option, value)
        assert {:ok, %{"options" => %{^option => ^want}}} = get_agent(ctx, "explorer")
      end

      change.("effort", "")
      assert {:ok, %{"options" => %{"budget" => 8} = options}} = get_agent(ctx, "explorer")
      refute Map.has_key?(options, "effort")

      # A value outside what the brain declares is refused on the page.
      assert change.("budget", "many") =~ "That option takes a whole number"
      assert {:ok, %{"options" => %{"budget" => 8}}} = get_agent(ctx, "explorer")
    end

    # Each page sends the one option it changed; neither writes back the
    # options it read, so two people editing different options of one
    # brain at once keep both.
    test "two pages editing different brain options at once keep both",
         %{conn: conn, ctx: ctx} do
      declared = [
        %{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]},
        %{"name" => "budget", "kind" => "integer"}
      ]

      edits = [{"effort", "high"}, {"budget", "8"}]
      :ok = member!(ctx, "explorer")

      views =
        for _edit <- edits do
          {view, _html} = mount_athanor(conn, "/aqua")
          edit!(view, "explorer")
          assert has_element?(view, "#aqua-card-explorer")
          send_update_agents(view, brain_options: %{"explorer" => declared})
          view
        end

      views
      |> Enum.zip(edits)
      |> Enum.map(fn {view, {option, value}} ->
        Task.async(fn ->
          view
          |> element("#aqua-card-explorer-option-#{option}")
          |> render_change(%{"name" => "explorer", "option" => option, "value" => value})
        end)
      end)
      |> Task.await_many(30_000)

      assert {:ok, %{"options" => %{"effort" => "high", "budget" => 8}}} =
               get_agent(ctx, "explorer")
    end

    test "the capability matrix is the soul's alone, its destructive rows among it",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "explorer")
      {tools, _html} = mount_permissions(conn)
      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(tools, ~s(#aqua-may-use input[phx-value-key="files.delete"]))
      edit!(view, "explorer")
      refute has_element?(view, ~s(#aqua-card-explorer input[phx-value-key="files.delete"]))
    end

    # The page's outcome: a program with no row is added once, installed,
    # signed in on its own login's terminal, and checked, all in the Set up
    # window; its row then says Ready, Claude Code naming no plan.
    test "Set up on a program with no row adds it once, installs it, opens its sign-in on a " <>
           "terminal, checks it, and the row says Ready",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      program = "#aqua-program-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")

      settled(
        fn -> has_element?(view, program <> ~s([data-state="program_missing"])) end,
        "a row"
      )

      view |> element(program <> ~s( [data-test="set-up"])) |> render_click()
      assert has_element?(view, "#set-up-window", "Set up Claude Code")

      view |> element(~s([data-test="set-up-install"])) |> render_click()
      confirmed!(ctx, "programs.create")
      assert [row] = rows(ctx, "claude-code")

      installed = fn ->
        has_element?(view, ~s(#set-up-install[data-done="true"])) and
          has_element?(view, program <> ~s{ [data-test="sign-in"]:not([disabled])})
      end

      drives!(fake, row, installed, %{
        "update" =>
          &%{"t" => "updated", "id" => &1["id"], "change" => "installed", "after" => "2.1.339"},
        "status" => &answered("status", &1["id"], {:signed_out, @signed_out}, row),
        "models" => &listed(&1["id"], {:signed_out, @signed_out}, row)
      })

      assert has_element?(view, "#set-up-install", "2.1.339")

      view |> element(~s(#set-up-window [data-test="set-up-sign-in"])) |> render_click()
      sign_in_terminal!(view)
      ScriptedBackends.end_sessions(fake, row.id)

      signed_in = &status(&1["id"], %{"account" => "signed_in"})

      drives!(
        fake,
        row,
        fn -> has_element?(view, program, "Ready") and idle?(view) end,
        %{
          "status" => signed_in,
          "models" => &listed(&1["id"], listing(), row)
        }
      )

      assert words(view, program <> ~s( [data-test="program-state"])) == ["Ready"]
      assert has_element?(view, "#set-up-sign-in", "Signed in")

      # A check is a message of the person's: sent at their press alone.
      refute "check" in asked_of(fake, row)
      view |> element(~s([data-test="set-up-check"]), "Check") |> render_click()

      drives!(fake, row, fn -> has_element?(view, ~s(#set-up-check[data-done="true"])) end, %{
        "check" => &%{"t" => "ready", "id" => &1["id"]}
      })

      assert has_element?(view, "#set-up-check", "Answered")
      assert has_element?(view, program <> ~s([data-state="signed_in"]))
      assert words(view, program <> " button") == ["Check"]
      assert [_one] = rows(ctx, "claude-code")
      Cyfr.Test.Sandbox.end_views()
    end

    # Closed half way, a program keeps its next step as its row's button:
    # installed and not signed in, Sign in, which opens the window at its
    # sign-in, started.
    test "Set up closed after the install leaves Sign in as the row's button, which opens the " <>
           "window at its sign-in",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      program = "#aqua-program-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")

      lists!(
        fake,
        row,
        fn -> has_element?(view, program <> ~s([data-state="signed_out"])) end,
        {:signed_out, @signed_out}
      )

      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_closed!(view, fake, row)
      assert has_element?(view, ~s(#set-up-install[data-done="true"]))
      view |> element(~s(#set-up-window [data-test="set-up-close"]), "Close") |> render_click()
      refute has_element?(view, "#set-up-window")
      assert has_element?(view, program <> ~s( [data-test="sign-in"]), "Sign in")
      Cyfr.Test.Sandbox.end_views()
    end

    # A program that signed in or answered here is installed, whatever ask
    # the page runs of it next: with that ask held, the window keeps its
    # install done, and its own terminal and Check stay offered.
    test "after a sign-in, the window keeps its install done while the page asks the program " <>
           "again",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      program = "#aqua-program-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")

      lists!(
        fake,
        row,
        fn -> has_element?(view, program <> ~s([data-state="signed_out"])) end,
        {:signed_out, @signed_out}
      )

      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()

      sign_in_terminal!(view)
      view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()
      assert has_element?(view, "#set-up-sign-in", "Checking…")
      assert has_element?(view, ~s(#set-up-install[data-done="true"]))

      # The ask of how it stands answers, and the page's list is held.
      drives!(
        fake,
        row,
        fn -> has_element?(view, "#set-up-sign-in", "Signed in") and not idle?(view) end,
        %{"status" => &answered("status", &1["id"], listing(), row)}
      )

      assert has_element?(view, ~s(#set-up-install[data-done="true"]))
      refute has_element?(view, ~s([data-test="set-up-install"]))
      assert has_element?(view, ~s{[data-test="set-up-terminal"]:not([disabled])})
      assert has_element?(view, ~s(#set-up-check button[phx-click="check"]), "Check")
      refute idle?(view)

      drives!(fake, row, fn -> idle?(view) end, %{
        "models" => &listed(&1["id"], listing(), row)
      })

      Cyfr.Test.Sandbox.end_views()
    end

    # The row's state is the account's, and a check that was not answered is
    # what it is: said under it with its time, and its Check offered.
    test "a program signed in whose last check was not answered stays Ready, says so under " <>
           "it with its time, and offers Check",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      program = "#aqua-program-claude-code"
      key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), row.id, row.epoch, :checked)
      :ok = Arca.Cache.put(key, %{at: DateTime.utc_now(), ready: false, reason: nil}, 600_000)
      {view, _html} = mount_athanor(conn, "/aqua")

      lists!(fake, row, fn ->
        has_element?(view, program <> ~s([data-state="signed_in"])) and idle?(view)
      end)

      assert texts(view, program <> ~s( [data-test="program-state"])) == ["Ready"]

      assert texts(view, program <> ~s( [data-test="row-said"])) ==
               ["Check failed just now (Default model): It gave no answer."]

      assert has_element?(
               view,
               program <> ~s( button[data-test="check"][phx-value-start="check"]),
               "Check"
             )

      Cyfr.Test.Sandbox.end_views()
    end

    # With no key rows, the key rows' place says so and links where a
    # model for a key is added, which "Use an API key instead" lands on.
    test "with no key rows, the key rows' place links the Compendium" do
      none = panel_html(%{providers: {:ok, []}}) |> LazyHTML.from_fragment()

      assert none
             |> LazyHTML.query(~s(#aqua-keys [data-test="no-keys"] a[href="/a/home/compendium"]))
             |> LazyHTML.text()
             |> String.trim() == "Add a model from the Compendium"

      unread = panel_html(%{providers: nil}) |> LazyHTML.from_fragment()
      assert unread |> LazyHTML.query(~s([data-test="no-keys"])) |> Enum.count() == 0
    end

    # What a login prints and what the person types to it pass between the
    # person and the program, and nothing else holds either: not the page or
    # its assigns, a log, a request record, a decision or the cache.
    test "a sign-in's words and what the person types to it are kept in no page, assigns, log, " <>
           "record or table",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      program = "#aqua-program-claude-code"
      page = "https://claude.ai/oauth/authorize?state=page-canary-c7a1"
      pasted = "code-canary-5f3d#state-canary-08e2"
      Prima.Test.Env.configure_logger(level: :debug)

      {{shown, typed, drawn, assigns}, log} =
        with_log([level: :debug], fn ->
          {view, _html} = mount_athanor(conn, "/aqua")
          loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
          view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
          session = sign_in_terminal!(view)
          screen = element(view, "#terminal-#{session}-screen")

          render_hook(screen, "terminal_ready", %{
            "session" => session,
            "rows" => 30,
            "cols" => 90
          })

          ScriptedBackends.write(fake, row.id, "If the browser didn't open, visit: " <> page)
          assert_push_event(view, "terminal_output", %{session: ^session, data: data}, 5_000)

          render_hook(screen, "terminal_input", %{
            "session" => session,
            "terminal_input" => pasted <> "\r"
          })

          assert_receive {:session, "input", %{"bytes" => typed}, _fields}, 5_000
          drawn = render(view)
          during = held({:sys.get_state(view.pid).socket.assigns, set_up_assigns(view)})
          view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()

          lists!(
            fake,
            row,
            fn -> has_element?(view, "#set-up-sign-in", "Not signed in yet") and idle?(view) end,
            {:signed_out, @signed_out}
          )

          after_it = held({:sys.get_state(view.pid).socket.assigns, set_up_assigns(view)})
          drawn = drawn <> render(view)
          Cyfr.Test.Sandbox.end_views()
          {Base.decode64!(data), Base.decode64!(typed), drawn, during <> after_it}
        end)

      {:ok, records} = Sanctum.CallLog.list(ctx, tool: "programs")
      assert Enum.any?(records, &(&1.action == "sign_in" and &1.status == "success"))
      {:ok, decisions} = Sanctum.Decisions.list(ctx, [])

      for canary <- [page, pasted] do
        assert ChatFixture.leaks(canary,
                 page: drawn,
                 assigns: assigns,
                 log: log,
                 records: records,
                 decisions: decisions,
                 cache: Arca.Cache.match(:_)
               ) == [],
               canary
      end

      # The scan finds what is there: each reached the one it was for.
      assert ChatFixture.leaks(page, shown: shown) == [{:term, :shown}]
      assert ChatFixture.leaks(pasted, typed: typed) == [{:term, :typed}]
    end

    # A program chosen in the member form while the page's load asks how it
    # stands is listed once, after that answer, and the models it listed last
    # show meanwhile.
    test "a program chosen while the load asks it is listed once, and its last list shows " <>
           "meanwhile",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      kept = Prima.Instance.Wire.encode_home(ctx.instance, row.id)

      listing = %{
        models: [%{id: "opus", name: "Opus (kept)", efforts: ["high"]}],
        access: [],
        default: nil
      }

      key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), row.id, row.epoch, :listing)
      :ok = Arca.Cache.put(key, listing, 600_000)

      {view, _html} = mount_athanor(conn, "/aqua")
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}, 5_000
      assert_receive {:session, "recv", %{"after" => 0}, _fields}, 5_000
      say(fake, row, hello(row))
      assert_receive {:session, "send", %{"lines" => [first]}, _fields}, 5_000
      assert %{"t" => "status", "id" => id} = Jason.decode!(first)

      view |> element("#aqua-new-member-open") |> render_click()

      view
      |> form("#aqua-new-member", %{"name" => "Opus", "brain" => "program:claude-code"})
      |> render_change()

      assert has_element?(
               view,
               ~s(#aqua-new-member select[name="model"] option[value="opus"]),
               "Opus (kept)"
             )

      flush_sessions()
      say(fake, row, status(id))

      # The list waited for that answer, and is asked once.
      hello!(fake, row)
      {_session, %{"id" => id}} = sent!("models")
      flush_sessions()
      say(fake, row, listed(id, listing(), row))

      settled(
        fn -> has_element?(view, ~s(#aqua-new-member option[value="haiku"])) end,
        "the list"
      )

      assert %{out: nil, waiting: []} = :sys.get_state(view.pid).socket.assigns
      refute_received {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}
      refute_received {:session, "send", _send, _fields}
      Cyfr.Test.Sandbox.end_views()
    end

    # The set-up, shown until Aqua is ready. A person with nothing
    # connected meets the first step open and no solid button: a list of
    # ways has no one next press, so each row's button is quiet.
    test "with nothing connected the first step is open, the others wait, and no button is solid",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, @pill, "Not set up") end, "the pill")

      assert words(view, "#aqua-page > div:first-child [data-explain]") == [
               "Aqua is this CYFR's assistant. It needs one program or key to run on."
             ]

      assert words(view, "#aqua-step-connect [data-explain]") == ["One is enough."]

      assert has_element?(view, ~s(#aqua-step-connect[data-step="open"] #aqua-programs))
      refute has_element?(view, ~s(#aqua-step-connect [data-test="connect-list"][hidden]))
      refute has_element?(view, ~s([data-test="connected"]))

      assert has_element?(
               view,
               ~s(#aqua-step-runs-on[data-step="waits"]),
               "Choose what Aqua runs on"
             )

      assert has_element?(view, ~s(#aqua-step-ask[data-step="waits"]), "Ask Aqua")
      refute has_element?(view, "#aqua-run-on")
      assert solid(view) == []

      # Each program says what it costs and whether it signs in, at every
      # width: the words are drawn once, never hidden for a narrow screen.
      for %{name: name} = program <- offered() do
        assert words(view, ~s|#aqua-program-#{name} [data-test="program-need"]:not(.hidden)|) ==
                 [PrismWeb.SetUpComponent.need(program)]
      end

      # What a person could reach before any set-up they still can: every
      # part stands, About you and Notes among them, none put away. Each
      # anchor the walkthrough reads is there, the three steps' too.
      assert anchors(view) == ~w(aqua-step-connect aqua-step-runs-on aqua-step-ask
               aqua-runs-on aqua-crew aqua-remembers aqua-permissions aqua-advanced)

      refute has_element?(view, "#aqua-page [hidden] #aqua-remembers")
      refute has_element?(view, "#aqua-rest[hidden]")
      assert has_element?(view, "#aqua-remembers #aqua-notes-section", "About you")
      assert has_element?(view, "#aqua-remembers #aqua-notes")

      assert words(view, ~s(#aqua-runs-on [data-test="aqua-runs-on-none"])) ==
               ["Aqua runs on no crew member yet."]

      refute has_element?(view, "#aqua-ask")

      assert walkthrough_at(view) ==
               {"Let's set up Aqua", "aqua-step-connect"}

      Cyfr.Test.Sandbox.end_views()
    end

    # Something connected and nothing chosen: the first step folds to what
    # is connected, the second is open, and its button is the one solid
    # button. One press makes the crew member, named for the key's
    # provider, and puts Aqua on it; then the steps are gone.
    test "one press runs Aqua on what is connected, and the steps give way to the ready page",
         %{conn: conn, ctx: ctx} do
      :ok = open_brain!(ctx)

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      {view, _html} = mount_athanor(conn, "/aqua")
      press = "#aqua-step-runs-on[data-step=open] #aqua-run-on-press"
      Prima.Test.Wait.wait_until(fn -> has_element?(view, press) end, 10_000, "the second step")
      assert walkthrough_at(view) == {"Choose what Aqua runs on", "aqua-step-runs-on"}

      assert has_element?(view, @pill, "Not set up")

      assert words(view, ~s(#aqua-step-connect[data-step="done"] [data-test="connected"] p)) ==
               ["openai key connected"]

      # The list is put away behind Connect another, which opens it and
      # closes it again.
      list = ~s(#aqua-step-connect [data-test="connect-list"])
      assert has_element?(view, list <> "[hidden]")
      view |> element(~s([data-test="connect-more"]), "Connect another") |> render_click()
      refute has_element?(view, list <> "[hidden]")
      view |> element(~s([data-test="connect-more"]), "Close") |> render_click()
      assert has_element?(view, list <> "[hidden]")

      assert words(view, press) == ["Run Aqua on openai"]
      assert solid(view) == ["aqua-run-on-press"]

      # With the form that makes a crew member open, the step's press is
      # still the page's one solid button: the form's Make is quiet.
      new_member!(view, "#aqua-new-member")
      assert has_element?(view, ~s(#aqua-new-member button[type="submit"]), "Make crew member")
      assert solid(view) == ["aqua-run-on-press"]
      assert choices(view, "#aqua-run-on-model option") == [{"open-1", "open-1"}]

      assert has_element?(
               view,
               ~s(#aqua-run-on input[type="hidden"][name="brain"][value="reagent:openai"])
             )

      assert {:error, _none} = get_agent(ctx, "openai")

      run_on!(view)

      assert {:ok, %{"title" => "openai", "brain_ref" => "r:local.openai", "model" => "open-1"}} =
               get_agent(ctx, "openai")

      assert {:ok, %{"member" => "openai"}} = get_agent(ctx, "aqua")

      settled(fn -> has_element?(view, @pill, "Ready") end, "ready")
      refute has_element?(view, "#aqua-steps")
      # Ready, the sentence says what Aqua is and no longer what it needs;
      # the row says the key once, the member bearing its name; and with
      # no other member there is nothing to change to.
      assert words(view, "#aqua-page > div:first-child [data-explain]") == [
               "Aqua is this CYFR's assistant."
             ]

      assert words(view, @runs_on) == ["Aqua runs on openai · open-1"]
      refute has_element?(view, "#aqua-runs-on-change")
      assert walkthrough_at(view) == {"Aqua is ready", "aqua-runs-on"}

      # The steps' anchors go with the steps; the others stand as before.
      assert anchors(view) ==
               ~w(aqua-runs-on aqua-crew aqua-remembers aqua-permissions aqua-advanced)

      # Ready, the one solid button is Ask Aqua: the panel's own open and
      # Settings' own close, pressed for the person. The form that makes a
      # crew member, open still, adds none.
      assert has_element?(view, ~s(#aqua-new-member button[type="submit"]), "Make crew member")
      assert solid(view) == ["aqua-ask"]

      [ask] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#aqua-ask")
        |> LazyHTML.attribute("phx-click")

      assert [
               ["push", %{"event" => "open", "target" => "#aqua-panel-root"}],
               ["push", %{"event" => "show_canvas", "target" => "#shell-page"}]
             ] = Jason.decode!(ask)

      # The programs and keys stand folded under the crew.
      assert has_element?(view, "#aqua-agents > #aqua-runs-on ~ #aqua-crew")

      assert has_element?(
               view,
               ~s(#aqua-agents ~ #aqua-connections [data-test="connect-list"][hidden])
             )

      assert has_element?(view, "#aqua-connections ~ #aqua-remembers ~ #aqua-permissions")
      assert has_element?(view, "#aqua-rest ~ #aqua-advanced")
      Cyfr.Test.Sandbox.end_views()
    end

    # The member made is named for what it runs on, numbered while that
    # name is held; one that already runs on the same key and model is
    # taken as it is, and none is made beside it.
    test "the member made is numbered while its name is held, and one already on that model is taken",
         %{conn: conn, ctx: ctx} do
      publish_brain!(ctx, "openai", %{})

      remember_catalogue!(%{"openai" => ["open-1", "open-2"]}, %{
        "openai" => "r:local.openai:0.1.0"
      })

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "openai",
          "title" => "Mine",
          "brain_ref" => "r:local.openai",
          "model" => "open-2"
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      second = fn -> has_element?(view, "#aqua-run-on-press") end
      Prima.Test.Wait.wait_until(second, 10_000, "the second step")

      # A model the key does not list is refused under the field, and the
      # refusal goes as the field changes.
      refusal = "#aqua-run-on-model-refusal"

      view
      |> render_submit("run_aqua_on", %{"brain" => "reagent:openai", "model" => "open-9"})

      settled(
        fn ->
          words(view, refusal) == [
            "That program or key does not offer what was chosen — choose again."
          ]
        end,
        "the refusal"
      )

      assert has_element?(
               view,
               ~s(#aqua-run-on-model[aria-describedby="aqua-run-on-model-refusal"])
             )

      assert {:ok, %{"member" => nil}} = get_agent(ctx, "aqua")
      view |> form("#aqua-run-on", %{"model" => "open-1"}) |> render_change()
      refute has_element?(view, refusal)

      # On open-1 no member stands: one is made, numbered.
      run_on!(view, %{"model" => "open-1"})

      assert {:ok, %{"title" => "openai 2", "model" => "open-1"}} = get_agent(ctx, "openai-2")
      assert {:ok, %{"member" => "openai-2"}} = get_agent(ctx, "aqua")

      # On open-2 the person's own member stands: Aqua is put on it.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})

      {view, _html} = mount_athanor(conn, "/aqua")
      again = fn -> has_element?(view, "#aqua-run-on-press") end
      Prima.Test.Wait.wait_until(again, 10_000, "the second step again")
      run_on!(view, %{"model" => "open-2"})
      assert {:ok, %{"member" => "openai"}} = get_agent(ctx, "aqua")
      assert {:error, _none} = get_agent(ctx, "openai-3")
      Cyfr.Test.Sandbox.end_views()
    end

    # A program connected: the second step's press names it, and the
    # member made takes the program's title, its name the title in a
    # name's letters, on the program's own default model.
    test "a signed-in program is run on in one press, the member named for the program",
         %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      settled(fn -> has_element?(view, "#aqua-run-on-press") end, "the second step")

      assert words(view, "#aqua-run-on-press") == ["Run Aqua on Claude Code"]
      assert solid(view) == ["aqua-run-on-press"]

      assert choices(view, "#aqua-run-on-model option") ==
               [{"", "Its default model"} | Enum.map(listing(), &{&1["id"], &1["name"]})]

      run_on!(view)
      assert words(view, "#aqua-run-on-model-refusal") == []

      assert {:ok,
              %{"title" => "Claude Code", "program" => "claude-code", "brain_ref" => nil} = made} =
               get_agent(ctx, "Claude-Code")

      assert made["model"] in [nil, ""]
      assert {:ok, %{"member" => "Claude-Code"}} = get_agent(ctx, "aqua")
      settled(fn -> has_element?(view, @pill, "Ready") end, "ready")
      Cyfr.Test.Sandbox.end_views()
    end

    # A program installed and signed out keeps the first step open: its
    # row's Sign in is the one solid button, and the second step waits.
    test "signed-out programs keep the first step open, each Sign in quiet as its step's buttons are",
         %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)
      fake = backends!()

      [one, two] =
        offered()
        |> Enum.reject(&(&1.sign_in == :optional))
        |> Enum.map(& &1.name)
        |> Enum.take(2)

      rows =
        for name <- [one, two] do
          row = brain_row!(ctx, name)

          stands!(ctx, row, account: :signed_out)
          row
        end

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, Enum.map(rows, &{&1, {:signed_out, @signed_out}}))

      for name <- [one, two] do
        sign_in =
          ~s(#aqua-step-connect[data-step="open"] #aqua-program-#{name} [data-test="sign-in"])

        settled(fn -> has_element?(view, sign_in, "Sign in") end, "Sign in on " <> name)
      end

      assert has_element?(view, ~s(#aqua-step-runs-on[data-step="waits"]))
      refute has_element?(view, "#aqua-run-on")

      # Two Sign in buttons stand, and neither is solid: the first step's
      # buttons are quiet, each with an edge.
      assert solid(view) == []
      Cyfr.Test.Sandbox.end_views()
    end

    # Ready on a saved key whose models are not listed yet, that key reads
    # connected, and the list of programs and keys still has its opener.
    test "the list of programs and keys always has its opener, and a named address opens it",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, @pill, "Ready") end, "ready")

      # The catalogue lists nothing for the key from here on.
      socket = :sys.get_state(view.pid).socket
      tag = CyfrWeb.ContextGuard.capture(socket.assigns.context)
      nothing = {:ok, %{"refs" => %{"openai" => "r:local.openai:0.1.0"}, "models" => %{}}}
      send(view.pid, {:list_models_result, tag, socket.assigns.asks + 1, nothing})

      list = ~s(#aqua-connections [data-test="connect-list"])
      opener = ~s(#aqua-connections [data-test="connect-more"])

      settled(
        fn ->
          words(view, ~s(#aqua-connections [data-test="connected"] p)) ==
            ["openai key connected"]
        end,
        "the key Aqua runs on"
      )

      assert has_element?(view, @pill, "Ready")
      assert has_element?(view, list <> "[hidden]")
      assert words(view, opener) == ["Connect another"]
      view |> element(opener) |> render_click()
      refute has_element?(view, list <> "[hidden]")
      assert has_element?(view, list <> " #aqua-keys #aqua-key-openai")
      view |> element(opener, "Close") |> render_click()
      assert has_element?(view, list <> "[hidden]")

      # An address that names the list, which only the browser reads, opens
      # it: the page's hook says so, and saying so again keeps it open.
      assert has_element?(view, ~s(#aqua-page[phx-hook="AquaPage"]))
      render_hook(view, "connect_open", %{})
      refute has_element?(view, list <> "[hidden]")
      render_hook(view, "connect_open", %{})
      refute has_element?(view, list <> "[hidden]")
      Cyfr.Test.Sandbox.end_views()
    end

    # Two pages open on one Aqua. The member Aqua runs on is deleted
    # through the second; the first, where nothing is pressed, hears the
    # crew's change and stands at Not set up with its steps again.
    test "a page left open reads Not set up once another page deletes the member Aqua runs on",
         %{conn: conn, ctx: ctx} do
      :ok = open_brain!(ctx)

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      {first, _html} = mount_athanor(conn, "/aqua")
      {second, _html} = mount_athanor(conn, "/aqua")

      for view <- [first, second] do
        second_step = fn -> has_element?(view, "#aqua-run-on-press") end
        Prima.Test.Wait.wait_until(second_step, 10_000, "the second step")
      end

      # Run on the key through the second page: the first follows.
      run_on!(second)
      settled(fn -> has_element?(second, @pill, "Ready") end, "the second ready")
      settled(fn -> has_element?(first, @pill, "Ready") end, "the first ready, unpressed")
      assert has_element?(first, "#aqua-ask")
      assert words(first, @runs_on) == ["Aqua runs on openai · open-1"]

      # Deleted through the second page, as a person deletes it.
      edit!(second, "openai")

      second
      |> element("#aqua-card-openai button[phx-click=ask_removal]", "Delete")
      |> render_click()

      answer_ask(second)
      settled(fn -> match?({:error, _gone}, get_agent(ctx, "openai")) end, "the member gone")

      settled(fn -> has_element?(first, @pill, "Not set up") end, "the first back at Not set up")
      refute has_element?(first, "#aqua-ask")
      assert has_element?(first, "#aqua-steps #aqua-step-runs-on")
      refute has_element?(first, @runs_on)
      refute has_element?(first, "#aqua-card-openai")
      Cyfr.Test.Sandbox.end_views()
    end

    # The page stays open while its only program is removed, on this page
    # or another: it hears the row change and reads how Aqua stands again.
    test "a page left open reads Not set up once its only program is removed",
         %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, listing()}])
      settled(fn -> has_element?(view, "#aqua-run-on-press") end, "the second step")
      run_on!(view)
      settled(fn -> has_element?(view, @pill, "Ready") end, "ready")
      assert has_element?(view, "#aqua-ask")

      # Removed as the Programs page removes it: the row gone, and the
      # owner's notice of it published.
      actor = Sanctum.Context.actor(ctx)
      assert {:ok, _removed} = Arca.ProgramStorage.delete(actor, "claude-code")

      Cyfr.Bus.broadcast(
        actor,
        Cyfr.Bus.program_rows(actor),
        Cyfr.Bus.ProgramRows.new(actor, :changed)
      )

      settled(fn -> has_element?(view, @pill, "Not set up") end, "the open page read again")
      refute has_element?(view, "#aqua-ask")
      assert has_element?(view, ~s(#aqua-step-connect[data-step="open"]))

      assert has_element?(
               view,
               ~s(#aqua-program-claude-code[data-state="program_missing"] [data-test="set-up"])
             )

      Cyfr.Test.Sandbox.end_views()
    end

    # Advanced stands folded at the foot of the page and holds what a
    # person seldom needs: the soul's Edit prompt, which opens the editor
    # the roster holds, and the shipped files with both restores.
    test "Advanced is folded at the foot of the page and holds Edit prompt and the shipped files",
         %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(view, "details#aqua-advanced:not([open]) > summary", "Advanced")
      assert has_element?(view, "#aqua-rest ~ details#aqua-advanced")
      refute has_element?(view, "details#aqua-advanced ~ #aqua-rest")

      settled(
        fn ->
          has_element?(view, "#aqua-advanced [phx-click=editor_edit_prompt]", "Edit prompt")
        end,
        "Edit prompt under Advanced"
      )

      refute has_element?(view, "#aqua-rest [phx-click=editor_edit_prompt]")
      assert has_element?(view, "#aqua-advanced #aqua-restore", "Shipped files")

      assert has_element?(
               view,
               "#aqua-advanced #aqua-restore button[phx-click=ask_restore_shipped]",
               "Restore shipped files"
             )

      assert has_element?(view, "#aqua-advanced #aqua-restore button[phx-click=ask_restore_all]")
      assert has_element?(view, "#aqua-advanced", "Remove everything this athanor made too")

      refute has_element?(view, ~s(form[phx-submit="editor_save_prompt"]))
      view |> element("#aqua-advanced [phx-click=editor_edit_prompt]") |> render_click()
      assert has_element?(view, ~s(#aqua-agents form[phx-submit="editor_save_prompt"]))
    end

    # N19: Edit prompt's Save closes the editor and says the prompt was
    # saved, in the page's header.
    test "Edit prompt's Save says the prompt was saved", %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      view |> element("#aqua-advanced [phx-click=editor_edit_prompt]") |> render_click()

      view
      |> form(~s(form[phx-submit="editor_save_prompt"]))
      |> render_submit(%{"content" => "Keep it warm."})

      refute has_element?(view, ~s(form[phx-submit="editor_save_prompt"]))

      # Said where it was pressed: right after Edit prompt, inside Advanced,
      # and nowhere above the fold the person is no longer at.
      assert has_element?(
               view,
               ~s(#aqua-advanced [phx-click=editor_edit_prompt] + #aqua-prompt-said ) <>
                 ~s([data-test="notice"][role="status"]),
               "Prompt saved."
             )

      refute has_element?(view, "#aqua-rest", "Prompt saved.")
    end

    # Aqua stands on no grant of its own. On a ready brain, what Aqua may
    # use draws no grant line and no Grant for Aqua, and a switch moved off
    # and on again says on, nothing of a grant; a model key's Add key
    # leads to the Vault page.
    test "the page draws no grant for Aqua, and a model key's Add key leads to the Vault page",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)

      publish_brain!(ctx, "openrouter", %{
        "api_key" => %{
          "type" => "api_key:keyed.test",
          "reason" => "to call the model with your key",
          "fields" => ["KEYED_API_KEY"],
          "required" => true,
          "hosts" => ["api.keyed.example"]
        }
      })

      {view, _html} = mount_athanor(conn, "/aqua")
      {tools, _html} = mount_permissions(conn)
      group = "#aqua-group-family-schedule"

      settled(
        fn -> has_element?(view, @pill, "Ready") end,
        "Aqua ready with no grant of its own"
      )

      switch_to!(tools, group, "Off")
      switch_to!(tools, group, "On")
      render_async(tools, 5_000)
      settled(fn -> texts(tools, group <> "-switch") == ["On"] end, "the switch on")

      for page <- [view, tools] do
        refute has_element?(page, ~s(#aqua-may-use [data-test="aqua-grant-held"]))
        refute has_element?(page, ~s([data-test="aqua-grant"]))
        refute render(page) =~ "not in your grant"
        refute render(page) =~ "not granted"
      end

      route = Sanctum.Tenancy.Athanors.route_slug(seated_athanor())

      assert has_element?(
               view,
               ~s(#aqua-key-openrouter a[data-test="add-key"][href="/a/#{route}/vault?need=r%3Alocal.openrouter"]),
               "Add key"
             )

      assert has_element?(view, "#aqua-key-openrouter", "to call the model with your key")
      Cyfr.Test.Sandbox.end_views()
    end
  end

  # Aqua as it ships, seated on a crew member of its own on the brain
  # `openai`, with its one model, which needs nothing of the person.
  defp soul_on_open!(ctx) do
    aqua_shipped!(ctx)
    open_brain!(ctx)

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "create",
        "name" => "brain",
        "title" => "Brain",
        "brain_ref" => "r:local.openai",
        "model" => "open-1"
      })

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => "brain"})
  end

  # The terminal sessions opened in `home`'s folder so far, by their key,
  # each once.
  defp opened(home, keys \\ []) do
    kept = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), home)

    receive do
      {:session, "open", %{"home_id" => ^kept, "mode" => "terminal", "key" => key}, _fields} ->
        opened(home, keys ++ [key])
    after
      500 -> Enum.uniq(keys)
    end
  end

  # The terminal Set up's own terminal showed in its window, on this page.
  defp sign_in_terminal!(view) do
    screen = ~s(#set-up-window [id$="-screen"][data-session])
    settled(fn -> has_element?(view, screen) end, "the terminal in Set up's window")

    [session] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(screen)
      |> LazyHTML.attribute("data-session")

    assert "trm_" <> _ = session
    session
  end

  # The program or key `value` chosen in the editor of `member`, once
  # its field offers that one.
  defp harness!(view, member, value) do
    field = "#aqua-card-#{member}-harness"
    unless has_element?(view, field), do: edit!(view, member)

    settled(
      fn -> has_element?(view, field <> ~s( option[value="#{value}"])) end,
      "#{value} offered on the card"
    )

    view |> form(field, %{"harness" => value}) |> render_change()
  end

  # The model `value` chosen on the card of `member`, once its card lists it.
  defp model!(view, member, value) do
    field = "#aqua-card-#{member}-model"

    settled(
      fn -> has_element?(view, field <> ~s( option[value="#{value}"])) end,
      "#{value} listed on the card"
    )

    view |> form(field, %{"value" => value}) |> render_change()
  end

  # The editor of `member`, opened by its press.
  defp edit!(view, member) do
    edit = ~s(#aqua-card-#{member}-edit)
    settled(fn -> has_element?(view, edit) end, "#{member}'s Edit")
    view |> element(edit) |> render_click()
  end

  # The form that makes a crew member, opened by its press.
  defp new_member!(view, form) do
    settled(
      fn -> has_element?(view, form) or has_element?(view, form <> "-open") end,
      "New crew member"
    )

    unless has_element?(view, form), do: view |> element(form <> "-open") |> render_click()
  end

  # What the service was asked for the load's asks, dropped: their
  # sessions and the controller's syncs that started them.
  # Plays the driver of `row` alone for one ask, refused: its hello, then
  # the refusal. Another row's messages stay.
  defp refused_ask!(fake, row) do
    server = row.id
    assert_receive {:session, "recv", %{"after" => 0}, %{server: ^server}}, 5_000

    say(fake, row, %{
      "t" => "hello",
      "v" => Opus.Brain.Wire.version(),
      "driver" => Arca.ProgramStorage.driver(row),
      "boot" => "b#{System.unique_integer([:positive])}"
    })

    refuse_ask!(fake, row)
  end

  defp refuse_ask!(fake, %{id: server} = row) do
    assert_receive {:session, "send", %{"lines" => [line]}, %{server: ^server}}, 5_000

    case Jason.decode!(line) do
      %{"t" => t, "id" => id} when t in ["models", "status"] ->
        say(fake, row, answered(t, id, {:refused, "Not now."}, row))

      _another ->
        refuse_ask!(fake, row)
    end
  end

  defp flush_load do
    receive do
      {:session, _op, _message, _fields} -> flush_load()
      {:control, "sync", _message, _fields} -> flush_load()
    after
      0 -> :ok
    end
  end

  # What the service was asked so far, dropped.
  defp flush_sessions do
    receive do
      {:session, _op, _message, _fields} -> flush_sessions()
    after
      0 -> :ok
    end
  end

  # Each option `selector` finds, as its value and the words it shows.
  defp choices(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(fn option ->
      {option |> LazyHTML.attribute("value") |> List.first(),
       option |> LazyHTML.text() |> String.trim()}
    end)
  end

  # The form `form` with a name and a harness or key chosen, once the form
  # offers that one.
  defp choose!(view, form, name, brain) do
    new_member!(view, form)

    settled(
      fn -> has_element?(view, form <> ~s( select[name="brain"] option[value="#{brain}"])) end,
      "#{brain} offered"
    )

    view |> form(form, %{"name" => name, "brain" => brain}) |> render_change()
  end

  # A crew member made in `form`: its name, its harness or key and a model
  # that one lists; what the page then says.
  # The page's solid buttons, whatever draws them: each button or link the
  # page shows filled with the accent or with one of the old ramps' blues,
  # by its id, else its words. The prompt's editor is a window of its own,
  # closed here, and its Save is not the page's.
  defp solid(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#aqua-page button, #aqua-page a")
    |> Enum.filter(fn node ->
      class = node |> LazyHTML.attribute("class") |> List.first("")
      class =~ ~r/(^|\s)bg-(accent-primary|blue-[5-7]00|indigo-[5-7]00)(\s|$)/
    end)
    |> Enum.reject(&(LazyHTML.attribute(&1, "type") == ["submit"] and in_editor?(view, &1)))
    |> Enum.map(fn node ->
      case LazyHTML.attribute(node, "id") do
        [id] -> id
        [] -> node |> LazyHTML.text() |> String.trim()
      end
    end)
  end

  # Whether `node` is the prompt editor's own Save, by its form's event.
  defp in_editor?(view, node) do
    saves =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(
        ~s(#prompt-editor form[phx-submit="editor_save_prompt"] button[type="submit"])
      )
      |> Enum.map(&LazyHTML.to_html/1)

    LazyHTML.to_html(node) in saves
  end

  # The turn the walkthrough's set-up step is at on this page, as its hook
  # takes it (`PrismWeb.SystemLayer.Walkthrough`): the title, and the id of
  # the one thing its whole selector points at. Whatever the pill then reads,
  # the walkthrough's other cards read the same (`PrismWeb.AquaLive.stands/1`).
  defp walkthrough_at(view) do
    drawn = view |> render() |> LazyHTML.from_fragment()
    [pill] = drawn |> LazyHTML.query("#aqua-pill") |> LazyHTML.attribute("data-state")

    stands =
      Map.fetch!(
        %{
          "ready" => :answers,
          "waits" => :waits,
          "check-failed" => :check_failed,
          "checking" => :waits,
          "not-set-up" => :unset
        },
        pill
      )

    assert PrismWeb.AquaLive.stands(:sys.get_state(view.pid).socket.assigns.context) == stands

    [step] =
      for %{turns: _} = step <- PrismWeb.SystemLayer.Walkthrough.steps("first"), do: step

    first = if stands == :unset, do: Map.merge(step, step.unset), else: step

    turn =
      step.turns
      |> Enum.reverse()
      |> Enum.find(first, &Enum.any?(LazyHTML.query(drawn, &1.when)))

    assert [id] = drawn |> LazyHTML.query(turn.target) |> LazyHTML.attribute("id")
    {turn.title, id}
  end

  # The walkthrough's anchors the page draws, in the page's order.
  defp anchors(view) do
    wanted = ~w(aqua-step-connect aqua-step-runs-on aqua-step-ask aqua-runs-on aqua-crew
                aqua-remembers aqua-permissions aqua-advanced)

    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(Enum.map_join(wanted, ", ", &("#" <> &1)))
    |> Enum.flat_map(&LazyHTML.attribute(&1, "id"))
  end

  # The row of the member the last Make wrote is marked where it stands,
  # once the roster is read again.
  defp made!(view, name),
    do: settled(fn -> has_element?(view, "#aqua-card-#{name}[data-made]") end, "#{name} made")

  # The second step's press; the roster's write is its own message, taken
  # before the page is drawn again.
  defp run_on!(view, picked \\ %{}) do
    view |> form("#aqua-run-on", picked) |> render_submit()
    render(view)
  end

  # Aqua put on another crew member, by the select of what it runs on.
  defp run_aqua_on!(view, member),
    do: view |> form("#aqua-runs-on-form", %{"member" => member}) |> render_change()

  defp make!(view, form, name, brain, model) do
    choose!(view, form, name, brain)

    view
    |> form(form, %{"name" => name, "brain" => brain, "model" => model})
    |> render_submit()
  end

  # The brain `openai` installed, as the card's read of a
  # brain's options lists it, with two models and the options its
  # `describe` declares for each.
  defp described_open!(ctx, options_by_model) do
    publish_brain!(ctx, "openai", %{})

    remember_catalogue!(%{"openai" => ["open-1", "open-2"]}, %{
      "openai" => "r:local.openai:0.1.0"
    })

    described!(ctx, "r:local.openai:0.1.0", options_by_model)
  end

  # The brain `openai`, which needs nothing of the person, with the one
  # model the kept catalogue lists for it.
  defp open_brain!(ctx) do
    publish_brain!(ctx, "openai", %{})
    remember_catalogue!(%{"openai" => ["open-1"]}, %{"openai" => "r:local.openai:0.1.0"})
  end

  # The brain `openai`, which needs a key, with the person's own entry
  # fitting it and the one model the kept catalogue lists for it: the
  # entry.
  defp keyed_brain!(ctx) do
    publish_brain!(ctx, "openai", %{
      "api_key" => %{
        "type" => "api_key:keyed.test",
        "reason" => "to call the model with your key",
        "fields" => ["KEYED_API_KEY"],
        "required" => true,
        "hosts" => ["api.keyed.example"]
      }
    })

    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "keyed key",
        kind: "api_key",
        provider_hint: "keyed.test",
        fields: %{"KEYED_API_KEY" => "sk-keyed"},
        destination: %{"hosts" => ["api.keyed.example"]},
        disclose: true
      })

    remember_catalogue!(%{"openai" => ["open-1"]}, %{"openai" => "r:local.openai:0.1.0"})
    entry
  end

  # The person's post to `member`, in its own thread off a room, answered
  # on the brain `openai`, a worker playing the brain's answer.
  # Aqua's request of the member of `thread` in `room`, as `crew.ask`
  # writes it, delivered into that thread: the member's turn there.
  defp handed!(ctx, room, thread, task) do
    {:ok, %{message: request}} =
      Aqua.Tape.accept(ctx, room.id, %{
        message: %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          addressee: thread.agent,
          status: "pending",
          content: task,
          payload: %{"from_turn" => Cyfr.Test.Asking.turn!(ctx)}
        },
        request: %{
          member: thread.agent,
          task: task,
          options: %{},
          person_id: ctx.user_id,
          origin: :interactive
        }
      })

    assert {:ok, %{"applied" => 1}} =
             Aqua.Crew.drain(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)

    [%{turn_id: turn_id}] =
      Enum.filter(
        Arca.ThreadStorage.messages(Sanctum.Context.actor(ctx), thread.id),
        &(Aqua.Tape.payload(&1)["request_id"] == request.id)
      )

    turn_id
  end

  defp answered_on_open!(ctx, member) do
    ref = "r:local.openai"
    Cyfr.Test.SeedBundle.lay!(~w(files http))
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)
    Cyfr.Test.ScriptedWorker.fresh_limits!(ctx, [ref])

    start_supervised!(
      {Cyfr.Test.ScriptedWorker,
       ref: [ref],
       script: [
         %{
           "content" => [%{"type" => "text", "text" => "Hello from open."}],
           "stop_reason" => "end_turn",
           "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
         }
       ]}
    )

    actor = Sanctum.Context.actor(ctx)
    {:ok, room} = Arca.Test.Days.thread(actor)
    {:ok, thread} = Aqua.Tape.crew_thread(ctx, room.id, member)

    turn_id = handed!(ctx, room, thread, "hello")

    Prima.Test.Wait.wait_until(
      fn ->
        {:ok, %{status: status}} = Aqua.Tape.turn(ctx, turn_id)
        status in Prima.TurnState.terminal_statuses()
      end,
      30_000,
      "the member's turn to end"
    )

    assert {:ok, %{status: "completed", error: nil}} = Aqua.Tape.turn(ctx, turn_id)

    assert ["Hello from open."] =
             for(
               %{turn_id: ^turn_id, sent_by: ^member, kind: "text", content: said} <-
                 Arca.ThreadStorage.messages(actor, thread.id),
               do: said
             )
  end

  # Each choice of a member's Model, as its value and the words it shows.
  defp model_choices(view, name) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(#aqua-card-#{name}-model select option))
    |> Enum.map(fn option ->
      {option |> LazyHTML.attribute("value") |> List.first(),
       option |> LazyHTML.text() |> String.trim()}
    end)
  end

  defp say(fake, row, event),
    do: ScriptedBackends.write(fake, row.id, Jason.encode!(event))

  # The models a program lists unless a test names its own.
  @listing [
    %{"id" => "default", "name" => "Default (recommended)", "efforts" => ["low", "high", "max"]},
    %{"id" => "opus", "name" => "Opus", "efforts" => ["low", "high", "max"]},
    %{"id" => "haiku", "name" => "Haiku", "efforts" => ["low", "high", "max"]}
  ]

  # Plays the driver of `row` for every listing a page asks of it, a new
  # driver process each, until `shown` holds: its hello, as the row's
  # driver, once the session stands, then the models `listing` names and
  # each one's efforts, signed in by the account member where the row's
  # driver names one (`listed/3`); or, for
  # `{:signed_out, sentence}`, the refusal a program with no sign-in
  # answers, that member signed out; or, for `{:refused, sentence}`, a
  # refusal that says nothing of the account.
  defp lists!(fake, row, shown, listing \\ @listing),
    do: lists!(fake, row, shown, listing, System.monotonic_time(:millisecond) + 10_000)

  defp lists!(fake, row, shown, listing, deadline) do
    home = row.id
    kept = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), home)

    cond do
      shown.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the page did not show what its program's listing said")

      true ->
        receive do
          {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields} ->
            :ok

          {:session, "recv", %{"after" => 0, "session" => session}, _fields} ->
            # A hello lands in every running session of the row's, so a read
            # of one that has ended since gets none.
            if match?(
                 %{^session => %{running: true}},
                 ScriptedBackends.sessions(fake, home)
               ) do
              say(fake, row, %{
                "t" => "hello",
                "v" => Opus.Brain.Wire.version(),
                "driver" => Arca.ProgramStorage.driver(row),
                "boot" => "b#{System.unique_integer([:positive])}"
              })
            end

          {:session, "send", %{"lines" => [line]}, _fields} ->
            case Jason.decode!(line) do
              %{"t" => t, "id" => id} when t in ["models", "status"] ->
                say(fake, row, answered(t, id, listing, row))

              _another ->
                :ok
            end
        after
          100 -> :ok
        end

        lists!(fake, row, shown, listing, deadline)
    end
  end

  # Plays the driver of each of `rows` for every listing a page asks of
  # it, each answering for its own row, until `shown` holds.
  defp lists_each!(fake, rows, shown),
    do: lists_each!(fake, rows, shown, System.monotonic_time(:millisecond) + 10_000)

  defp lists_each!(fake, rows, shown, deadline) do
    by_id = Map.new(rows, &{&1.id, &1})

    cond do
      shown.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the page did not show what its programs' listings said")

      true ->
        receive do
          {:session, "recv", %{"after" => 0}, %{server: server}} when is_map_key(by_id, server) ->
            row = by_id[server]

            say(fake, row, %{
              "t" => "hello",
              "v" => Opus.Brain.Wire.version(),
              "driver" => Arca.ProgramStorage.driver(row),
              "boot" => "b#{System.unique_integer([:positive])}"
            })

          {:session, "send", %{"lines" => [line]}, %{server: server}}
          when is_map_key(by_id, server) ->
            case Jason.decode!(line) do
              %{"t" => t, "id" => id} when t in ["models", "status"] ->
                say(fake, by_id[server], answered(t, id, @listing, by_id[server]))

              _another ->
                :ok
            end
        after
          100 -> :ok
        end

        lists_each!(fake, rows, shown, deadline)
    end
  end

  # Plays the driver of each `{row, listing}`, as `lists!/4` takes its
  # listing, for what the page's load asks of it, until the page has
  # nothing out or waiting. A listing of `{:refused, sentence}` says
  # nothing of the account, so what is known stays as the test set it.
  defp loaded!(view, fake, answers),
    do: loaded!(view, fake, answers, System.monotonic_time(:millisecond) + 10_000)

  defp loaded!(view, fake, answers, deadline) do
    by_id = Map.new(answers, fn {row, listing} -> {row.id, {row, listing}} end)
    %{out: out, waiting: waiting} = :sys.get_state(view.pid).socket.assigns

    cond do
      out == nil and waiting == [] ->
        flush_load()

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the page's load did not end its asks")

      true ->
        receive do
          {:session, "recv", %{"after" => 0}, %{server: server}} when is_map_key(by_id, server) ->
            {row, _listing} = by_id[server]

            say(fake, row, %{
              "t" => "hello",
              "v" => Opus.Brain.Wire.version(),
              "driver" => Arca.ProgramStorage.driver(row),
              "boot" => "b#{System.unique_integer([:positive])}"
            })

          {:session, "send", %{"lines" => [line]}, %{server: server}}
          when is_map_key(by_id, server) ->
            {row, listing} = by_id[server]

            case Jason.decode!(line) do
              %{"t" => t, "id" => id} when t in ["models", "status"] ->
                say(fake, row, answered(t, id, listing, row))

              _another ->
                :ok
            end
        after
          100 -> :ok
        end

        loaded!(view, fake, answers, deadline)
    end
  end

  # Plays the driver of `row` for Aqua's turn on it until `done` holds: its
  # hello, the harness started, the turn's work and its post taken, `said`
  # said and the post answered; a listing asked meanwhile is answered.
  defp answers!(fake, row, said, done),
    do: answers!(fake, row, said, done, System.monotonic_time(:millisecond) + 30_000)

  defp answers!(fake, row, said, done, deadline) do
    cond do
      done.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("Aqua's turn on the program did not complete")

      true ->
        receive do
          {:session, "recv", %{"after" => 0}, _fields} ->
            say(fake, row, %{
              "t" => "hello",
              "v" => Opus.Brain.Wire.version(),
              "driver" => Arca.ProgramStorage.driver(row),
              "boot" => "b#{System.unique_integer([:positive])}"
            })

          {:session, "send", %{"lines" => [line]}, _fields} ->
            answer!(fake, row, said, Jason.decode!(line))
        after
          100 -> :ok
        end

        answers!(fake, row, said, done, deadline)
    end
  end

  # The driver's answer to one line the holder wrote it.
  defp answer!(fake, row, said, %{"t" => t} = line) do
    cond do
      t in ["models", "status"] ->
        say(fake, row, answered(t, line["id"], @listing, row))

      t == "start" ->
        send(self(), {:driver_start, line})

        say(fake, row, %{
          "t" => "started",
          "session" => "4b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30",
          "fresh" => true,
          "held" => []
        })

      t == "work" ->
        say(fake, row, %{"t" => "accepted", "id" => line["id"]})

      t == "post" ->
        %{"id" => id, "work" => work} = line
        say(fake, row, %{"t" => "accepted", "id" => id})

        say(fake, row, %{
          "t" => "said",
          "gen" => 0,
          "work" => work,
          "message" => "msg_1",
          "text" => said
        })

        say(fake, row, %{
          "t" => "idle",
          "gen" => 0,
          "work" => work,
          "answered" => [id],
          "stop" => "end_turn"
        })

      true ->
        :ok
    end
  end

  # What the brain `resolved` declares in its `describe` of each model,
  # by the options of each, as the capabilities it was read for keep it
  # (`Aqua.Models.capabilities/5`), a whole description as the scripted
  # brain's describe answers it (its window, streaming), since a turn on
  # that model reads the same entry, forgotten when the test ends.
  defp described!(ctx, resolved, options_by_model) do
    on_exit(fn ->
      Arca.Cache.delete_match({ctx.instance.id, {:model_caps, ctx.athanor_id, :_, :_, :_}})
    end)

    for {model, options} <- options_by_model,
        do:
          Arca.Cache.put(
            {ctx.instance.id, {:model_caps, ctx.athanor_id, resolved, model, nil}},
            %{Aqua.Models.none() | context_window: 200_000, streaming: true, options: options},
            600_000
          )

    :ok
  end

  # A group's switch pressed until it reads `words` ("Off" or "On"), as a
  # person presses it, at most twice: "Some" goes on first.
  defp switch_to!(view, group, words, presses \\ 2) do
    switch = group <> "-switch"

    cond do
      texts(view, switch) |> List.first("") |> String.starts_with?(words) ->
        :ok

      presses > 0 ->
        view |> element(switch) |> render_click()
        switch_to!(view, group, words, presses - 1)

      true ->
        flunk("#{switch} never read #{words}: #{inspect(texts(view, switch))}")
    end
  end

  # The answer of the driver of `row`, a program that lists `listing`, to a
  # page's ask: its list, or how it stands, signed in, or as `listing` says.
  defp answered("models", id, listing, row), do: listed(id, listing, row)

  defp answered("status", id, {:refused, sentence}, _row),
    do: %{"t" => "refused", "id" => id, "reason" => sentence}

  defp answered("status", id, :missing, _row), do: gone(id)

  defp answered("status", id, {:signed_out, _sentence}, _row),
    do: status(id, %{"account" => "signed_out"})

  # OpenCode has no way to say whether its models need a sign-in, and what
  # each driver runs is its own (apps/locus/keeper/cmd).
  defp answered("status", id, _listing, row) do
    case Arca.ProgramStorage.driver(row) do
      "cyfr-opencode" -> status(id, %{"account" => "unknown"})
      _another -> status(id)
    end
  end

  # A driver whose program is not in its folder says that alone.
  defp gone(id),
    do: %{"t" => "status", "id" => id, "program" => "missing", "offers" => ["install"]}

  defp listed(id, {:refused, sentence}, _row),
    do: %{"t" => "refused", "id" => id, "reason" => sentence}

  defp listed(id, {:signed_out, sentence}, _row),
    do: %{"t" => "refused", "id" => id, "reason" => sentence, "account" => "signed_out"}

  # The models `@listing` names, `default` the one the program takes when
  # a start names none.
  defp listed(id, {:default, default}, row),
    do: Map.put(listed(id, @listing, row), "default", default)

  # The models `@listing` names, with the access choices `access` in place
  # of the ones the row's driver lists.
  defp listed(id, {:access, access}, _row),
    do: %{"t" => "models", "id" => id, "models" => @listing, "access" => access}

  defp listed(id, models, row) do
    access = driver_access(Arca.ProgramStorage.driver(row))
    %{"t" => "models", "id" => id, "models" => models, "access" => access}
  end

  # The one access choice each shipped driver lists, in its own words, as
  # the driver answers a listing (apps/locus/keeper/cmd).
  defp driver_access("cyfr-claude-code" <> _rest),
    do: [%{"id" => "default", "name" => "Default mode"}]

  defp driver_access("cyfr-codex" <> _rest),
    do: [%{"id" => "full-access", "name" => "Full access, no approvals"}]

  defp driver_access("cyfr-antigravity" <> _rest),
    do: [%{"id" => "full-access", "name" => "Full access, no approvals"}]

  defp driver_access("cyfr-opencode" <> _rest),
    do: [%{"id" => "full-access", "name" => "Full access, no approvals"}]

  defp driver_access("cyfr-cursor" <> _rest),
    do: [%{"id" => "full-access", "name" => "Full access, no approvals"}]

  @backends_root :crypto.strong_rand_bytes(32)

  # The programs controller on a scripted backends service, put back
  # however the test ends; what the service is asked arrives here.
  defp backends! do
    Cyfr.Test.Lease.keep!()

    fake = ScriptedBackends.start(self(), @backends_root)

    ScriptedBackends.supervise_controller(
      url: fake.url,
      root: @backends_root,
      tick_ms: 3_600_000
    )

    assert_receive {:control, "reconcile", _reconcile, _fields}, 2_000
    fake
  end

  # The kept brain row of the program brain `name`, its command as the
  # brain's definition holds it (`Opus.Programs.Definition.brains/0`).
  defp brain_row!(ctx, name),
    do: program_row!(ctx, name, Opus.Programs.Definition.brain(name).command)

  # The athanor's kept brain program row `name`, as an install confirmed
  # on the Programs page leaves it.
  defp program_row!(ctx, name, command) do
    {:ok, row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        talk: "brain",
        home: "kept",
        command: command,
        env: %{}
      })

    row
  end

  # Aqua put on a crew member of the program OpenCode, whose row stands.
  defp aqua_on_opencode!(ctx) do
    aqua_shipped!(ctx)
    row = brain_row!(ctx, "opencode")
    :ok = member!(ctx, "opencode")
    put = %{"action" => "update", "name" => "aqua", "member" => "opencode"}
    {:ok, _} = Cyfr.Test.AquaTool.call(ctx, put)
    row
  end

  # What the page waits for, each looked at as at its bound
  # (`{:look, watch}`): the looks are not waited out.
  defp look!(view) do
    %{out: out, checking: checking, installs: installs, key_asks: keys} =
      :sys.get_state(view.pid).socket.assigns

    checks = for {_name, check} <- checking, do: elem(check, 1)
    presses = for {_provider, {:asking, run, _ask}} <- keys, do: run
    waits = if(out, do: [out.task], else: []) ++ checks ++ presses ++ Map.values(installs)
    for watch <- Enum.uniq(waits), do: send(view.pid, {:look, watch})
    render(view)
  end

  # What the page waits for ends while `fun` runs, and it is never heard
  # by the page: each message it gets meanwhile is dropped, as the guard
  # drops it while its person cannot be confirmed.
  defp deaf!(view, fun) do
    %{out: out, checking: checking, key_asks: keys} = :sys.get_state(view.pid).socket.assigns
    runs = for {_name, {:run, {run, _monitor}, _since}} <- checking, do: run
    presses = for {_provider, {:asking, {run, _monitor}, _ask}} <- keys, do: run
    tasks = if(out, do: [elem(out.task, 0)], else: []) ++ runs ++ presses
    watches = for task <- tasks, do: Process.monitor(task)
    :ok = :sys.suspend(view.pid)
    fun.()
    for watch <- watches, do: assert_receive({:DOWN, ^watch, :process, _task, _ended}, 5_000)

    :sys.replace_state(view.pid, fn state ->
      drop = fn drop ->
        receive do
          {:DOWN, _monitor, :process, _pid, _reason} -> drop.(drop)
          {:program_listing, _tag, _name, _result} -> drop.(drop)
          {:program_status, _tag, _name} -> drop.(drop)
          {:checked, _tag, _name, _answer} -> drop.(drop)
          {:list_models, _tag, _provider, _ref, _ask, _answer} -> drop.(drop)
        after
          0 -> state
        end
      end

      drop.(drop)
    end)

    :ok = :sys.resume(view.pid)
  end

  # A visit that leaves while the program `brain` shows is asked, its
  # driver not yet heard, as a person going to another page does.
  defp left_asking!(conn, brain) do
    {view, _html} = mount_athanor(conn, "/aqua")
    assert_receive {:session, "open", %{"mode" => "run"}, _fields}, 5_000
    assert has_element?(view, brain, "Checking…")
    leave!(view)
  end

  # The page `view` left, its process ended as a person's going ends it.
  defp leave!(view) do
    # What the page was told before it goes is read first: a kill inside one
    # of its queries would cut the test's shared connection.
    for page <- [view | live_children(view)], do: settled_render(page)
    trapped = Process.flag(:trap_exit, true)
    watch = Process.monitor(view.pid)
    Process.exit(view.pid, {:shutdown, :closed})
    assert_receive {:DOWN, ^watch, :process, _pid, _reason}, 5_000
    assert_receive {:EXIT, _client, {:shutdown, :closed}}, 5_000
    Process.flag(:trap_exit, trapped)
    view
  end

  # The tasks the page itself started on the console's supervisor since `before`
  # was read: a task names the process that started it first in its
  # `$callers`, which leaves out the tasks those tasks start in turn.
  defp page_tasks(%{pid: page}, before) do
    for pid <- Task.Supervisor.children(Prism.TaskSupervisor) -- before,
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        match?([^page | _], dictionary[:"$callers"]),
        do: pid
  end

  # The models a program lists unless a test names its own, for a test
  # above `@listing`.
  defp listing, do: @listing

  # The athanor's program rows of `name`.
  defp rows(ctx, name) do
    {:ok, rows} = Arca.ProgramStorage.list(Sanctum.Context.actor(ctx))
    Enum.filter(rows, &(&1.name == name))
  end

  # The one confirmation the page opened for `operation`, proven as the
  # person proves it, and used by the page's repeat of what waited on it.
  defp confirmed!(ctx, operation) do
    actor = Sanctum.Context.actor(ctx)
    open = fn -> Arca.PendingConfirmations.list_open(actor, ctx.user_id) end
    Prima.Test.Wait.wait_until(fn -> match?({:ok, [_ | _]}, open.()) end, 5_000, "the ask")
    assert {:ok, [%{ref: ref, operation: ^operation}]} = open.()

    Sanctum.TestContext.prove!(ctx, ref)

    Prima.Test.Wait.wait_until(
      fn -> match?({:ok, %{state: "consumed"}}, Arca.PendingConfirmations.get(actor, ref)) end,
      5_000,
      "the confirmation used"
    )
  end

  # Whether `task`'s request to start a holder waits in the suspended
  # holders' supervisor's mailbox.
  defp starting?(holders, task) do
    {:messages, messages} = Process.info(holders, :messages)
    Enum.any?(messages, &match?({:"$gen_call", {^task, _}, {:start_child, _}}, &1))
  end

  # Whether the page holds no ask of a program, out or waiting.
  defp idle?(view), do: match?(%{out: nil, waiting: []}, :sys.get_state(view.pid).socket.assigns)

  # The commands sent to `row`'s sessions since, the mailbox's, by type.
  defp asked_of(fake, row) do
    receive do
      {:session, "send", %{"lines" => [line], "session" => session}, _fields} ->
        if Map.has_key?(ScriptedBackends.sessions(fake, row.id), session),
          do: [Jason.decode!(line)["t"] | asked_of(fake, row)],
          else: asked_of(fake, row)
    after
      300 -> []
    end
  end

  # Whether the page waits on a check of a program.
  defp checking?(view), do: :sys.get_state(view.pid).socket.assigns.checking != %{}

  # What the Check of the program `name` carries: its row's id and epoch.
  defp drawn(view, name) do
    actor = Sanctum.Context.actor(:sys.get_state(view.pid).socket.assigns.context)
    {:ok, row} = Arca.ProgramStorage.get(actor, name)
    %{"program" => name, "id" => row.id, "epoch" => to_string(row.epoch)}
  end

  # Check of the program `name`, the one whose row stands unless named, as
  # the button beside a member's state sends it: the page then waits on it.
  defp check!(view, name \\ nil) do
    programs = :sys.get_state(view.pid).socket.assigns.programs
    name = name || hd(for %{state: :ready, name: name} <- programs, do: name)
    render_click(view, "check_program", drawn(view, name))
    assert checking?(view)
  end

  # The program brains Aqua's page offers: those Aqua and crew may run on.
  defp offered, do: Enum.filter(Opus.Programs.Definition.brains(), & &1.works?)

  # That check answered as the program's driver answers it, with `said`,
  # until the page waits on it no more.
  defp checked!(view, fake, row, said) do
    drives!(
      fake,
      row,
      fn -> not checking?(view) end,
      %{"check" => &Map.put(said, "id", &1["id"])}
    )
  end

  @loopback_key "sk-loopback-key-7n4GjQn4WbA9"
  @list_models ~s(#aqua-key-openai [data-test="list-models"])
  @other_list_models ~s(#aqua-key-openrouter [data-test="list-models"])
  @one_model "one model listed"
  @answered_no "The person answered no to this call"

  describe "a key's List its models, against its provider" do
    # The shipped OpenAI brain, its calls sent to a provider of the test's
    # own on loopback (`KeyProvider`), and a key the person's own or shared
    # with them by the administrator, one the person has never been asked
    # about. A second brain on the same key with `two`; the catalogue read
    # before any brain is installed with `before_install`.
    setup tags do
      Cyfr.Test.Sandbox.stop_work_on_exit()

      server =
        start_supervised!(
          {Bandit,
           plug: {PrismWeb.AquaLiveTest.KeyProvider, {self(), tags[:mode]}},
           scheme: :http,
           ip: {127, 0, 0, 1},
           port: 0,
           startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      admin = ChatFixture.administrator!()
      user = test_user()
      conn = log_in_user(tags.conn, user)
      own = seated_athanor()
      ctx = %{Sanctum.TestContext.local(:prism) | user_id: user.user_id, athanor_id: own.id}
      on_exit(fn -> PrismWeb.ModelCatalog.forget(ctx.instance, own.id) end)

      if tags[:before_install] do
        :ok = PrismWeb.ModelCatalog.load(ctx, 1)
        assert_receive {:list_models_result, _tag, 1, {:ok, %{"refs" => refs}}}, 5_000
        refute Map.has_key?(refs, "openai")
      end

      loopback_brain!(ctx, port, "openai", tags[:deadline] || "3m")
      if tags[:two], do: loopback_brain!(ctx, port, "openrouter", "3m")
      owner = if tags[:shared], do: admin, else: ctx

      {:ok, entry} =
        Sanctum.TestContext.create_vault(owner, %{
          name: "test key",
          kind: "api_key",
          provider_hint: "openai.com",
          fields: %{"OPENAI_API_KEY" => @loopback_key},
          destination: %{
            "hosts" => ["127.0.0.1"],
            "scheme" => "http",
            "port" => port,
            "methods" => ["GET"],
            "paths" => ["/v1/"]
          }
        })

      if tags[:shared] do
        {:ok, _share} =
          Sanctum.TestContext.confirming(
            admin,
            &Sanctum.Shares.create(&1, %{entry_id: entry.id, audience: "everyone"})
          )
      end

      %{conn: conn, ctx: ctx}
    end

    # A shared key's provider that refuses it in words of its own, which
    # name the key's last four characters: the row says the provider's
    # sentence as it gave it, with the press again.
    @tag mode: :hint, shared: true
    test "a press its provider refused reads the provider's own sentence, a shared key's too",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_once")
      assert_receive {:upstream, "/v1/models", @loopback_key}, 10_000
      assert key_answered(view) == "Invalid key ending in " <> String.slice(@loopback_key, -4, 4)
      assert has_element?(view, @list_models)
      Cyfr.Test.Sandbox.end_views()
    end

    # The person's own no reads as the host answered it, with the press
    # again.
    test "the person's no reads the host's own words for it, with the press again",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      view |> element(~s([data-test="prompt-dismiss"])) |> render_click()
      assert key_answered(view) == @answered_no
      refute_received {:upstream, _path, _key}
      assert has_element?(view, @list_models)
      Cyfr.Test.Sandbox.end_views()
    end

    # Only the page's latest ask speaks: a press answered after a later
    # listing was asked changes nothing the listing set, and its row reads
    # what that listing says.
    @tag mode: :reply
    test "a press answered after a later listing keeps the listing's newer models",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_always_this_caller")
      assert_receive {:respond, press}, 8_000
      Sanctum.Notify.broadcast(ctx.instance, ctx.athanor_id, :athanor_changed, %{})
      assert_receive {:respond, listing}, 8_000
      send(listing, {:list, ["new-one", "new-two"]})

      Prima.Test.Wait.wait_until(
        fn -> elem(picker(view), 0)["openai"] == ["new-one", "new-two"] end,
        5_000,
        "the later listing"
      )

      newer = picker(view)
      assert key_words_of(view) == "2 models listed"
      send(press, {:list, ["old"]})

      Prima.Test.Wait.wait_until(
        fn -> :sys.get_state(view.pid).socket.assigns.key_asks == %{} end,
        5_000,
        "the press's answer"
      )

      assert {picker(view), key_words_of(view)} == {newer, "2 models listed"}
      Cyfr.Test.Sandbox.end_views()
    end

    @tag mode: :reply
    test "a press answered after a later listing refused the key leaves the refusal",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_always_this_caller")
      assert_receive {:respond, press}, 8_000
      Sanctum.Notify.broadcast(ctx.instance, ctx.athanor_id, :athanor_changed, %{})
      assert_receive {:respond, listing}, 8_000
      send(listing, :decline)

      Prima.Test.Wait.wait_until(
        fn -> key_words_of(view) == "Not connected" end,
        5_000,
        "the later refusal"
      )

      send(press, {:list, ["old"]})

      Prima.Test.Wait.wait_until(
        fn -> :sys.get_state(view.pid).socket.assigns.key_asks == %{} end,
        5_000,
        "the press's answer"
      )

      assert {key_words_of(view), elem(picker(view), 0)} == {"Not connected", %{}}
      Cyfr.Test.Sandbox.end_views()
    end

    # Any other press that lists nothing reads what its run answered: here
    # the brain's own deadline, its card left open, so the sentence a run
    # left at its question closes with, as the run's own record holds it.
    @tag deadline: "3s"
    test "a press that runs out its deadline reads the host's words for it, with the press again",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      words = key_answered(view)
      [run] = runs(ctx, "r:local.openai")

      assert words == Opus.Close.unanswered_sentence(false)
      assert run.error_message == words
      refute_received {:upstream, _path, _key}
      assert has_element?(view, @list_models)
      Cyfr.Test.Sandbox.end_views()
    end

    # The catalogue was kept before the brain was installed, so it names no
    # reference for it: the press's models reach the crew form with their
    # brain, as the catalogue's would.
    @tag before_install: true
    test "a key listed by its press is offered to the crew form", %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_once")
      assert key_answered(view) == @one_model
      assert picker(view) == {%{"openai" => ["m-test"]}, %{"openai" => "r:local.openai"}}
      assert has_element?(view, "#aqua-new-member-open")
      Cyfr.Test.Sandbox.end_views()
    end

    # An Always given on the press's card, the page closed while the
    # provider answers: no catalogue kept from before the press outlives it.
    @tag mode: :slow
    test "a page closed after Always, while its provider answers, reloads listed",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_always_this_caller")
      assert_receive {:upstream, "/v1/models", @loopback_key}, 10_000
      close_page(view)

      Prima.Test.Wait.wait_until(
        fn -> Enum.all?(runs(ctx, "r:local.openai"), &terminal?/1) end,
        10_000,
        "closed"
      )

      key_page(conn, @one_model)
      Cyfr.Test.Sandbox.end_views()
    end

    # Another page read the catalogue while the press's card was open, and
    # kept it: the press's answer drops it, so the Always given there lists.
    test "a catalogue read while the press's card is open does not outlive its Always",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      _other = key_page(conn)
      key_choose(view, "allow_always_this_caller")
      assert key_answered(view) == @one_model
      key_page(conn, @one_model)
      Cyfr.Test.Sandbox.end_views()
    end

    # One press out at a time: every other key's press is shown disabled
    # while it is, and a second press of the same key runs nothing.
    @tag two: true, mode: :slow
    test "while one key's press is out, no other press is live", %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_once")
      assert_receive {:upstream, "/v1/models", @loopback_key}, 10_000
      assert has_element?(view, @other_list_models <> "[disabled]")
      render_click(view, "list_models", %{"provider" => "openrouter"})
      assert key_answered(view) == @one_model
      assert length(runs(ctx, "r:local.open")) == 1

      assert has_element?(
               view,
               ~s(#aqua-key-openrouter [data-test="key-state"]),
               "Not listed yet"
             )

      assert has_element?(view, @other_list_models <> ":not([disabled])")
      Cyfr.Test.Sandbox.end_views()
    end

    # The press's run lost before it answered: its row reads as a listing
    # that gave no answer, and every key's press is offered again.
    @tag two: true, mode: :slow
    test "a press whose run is lost ends Asking, and every key may be pressed again",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_once")
      assert_receive {:upstream, "/v1/models", @loopback_key}, 10_000
      [press] = watched_tasks(view)
      Process.exit(press, :kill)

      Prima.Test.Wait.wait_until(
        fn -> key_words_of(view) == "No answer" end,
        5_000,
        "the lost press"
      )

      assert has_element?(view, @list_models)
      view |> element(@other_list_models) |> render_click()
      other = ~s(#aqua-key-openrouter [data-test="key-state"])
      assert has_element?(view, other, "Asking…")

      # Its card answered, so no run is left waiting on it.
      Prima.Test.Wait.wait_until(
        fn -> has_element?(view, ~s([data-test="prompt-dismiss"])) end,
        10_000,
        "the second key's card"
      )

      view |> element(~s([data-test="prompt-dismiss"])) |> render_click()

      Prima.Test.Wait.wait_until(
        fn -> not has_element?(view, other, "Asking…") end,
        10_000,
        "the second key's answer"
      )

      assert texts(view, other) == [@answered_no]
      Cyfr.Test.Sandbox.end_views()
    end

    # A press whose word the page never heard ends at the page's next look,
    # its run over: what it listed is kept nowhere, so the press is offered
    # again. One whose run still waits on the person's card stands.
    @tag mode: :reply
    test "a press whose answer the page lost is offered again at its next look, and one still " <>
           "out is not",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      look!(view)
      # Both messages a look may send are behind two renders.
      settled_render(view)
      assert key_words_of(view) == "Asking…"
      key_choose(view, "allow_once")
      assert_receive {:respond, provider}, 8_000

      deaf!(view, fn -> send(provider, {:list, ["late"]}) end)

      assert key_words_of(view) == "Asking…"
      look!(view)
      settled(fn -> key_words_of(view) == "No answer" end, "the press's end")
      assert has_element?(view, @list_models <> ":not([disabled])")
      Cyfr.Test.Sandbox.end_views()
    end

    # Only the page's latest ask speaks, its loss too: a press lost after a
    # later catalogue that named the key but listed nothing for it leaves
    # the row as that catalogue left it.
    @tag mode: :reply
    test "a press lost after a later catalogue passed over its key leaves the catalogue's word",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_once")
      assert_receive {:respond, provider}, 8_000
      [press] = watched_tasks(view)

      later =
        catalogue_after!(view, fn ->
          Sanctum.Notify.broadcast(ctx.instance, ctx.athanor_id, :athanor_changed, %{})
        end)

      assert later["refs"]["openai"]
      refute later["models"]["openai"] || later["errors"]["openai"] || later["refused"]["openai"]
      assert key_words_of(view) == "Asking…"

      Process.exit(press, :kill)
      Prima.Test.Wait.wait_until(fn -> has_element?(view, @list_models) end, 5_000, "the press")
      send(provider, {:list, ["old"]})
      assert key_words_of(view) == "Not listed yet"
      Cyfr.Test.Sandbox.end_views()
    end

    # The page closed while the press's card waits on the person: the
    # press ends with the page, and its provider is never called.
    @tag mode: :reply
    test "a page closed while its press's card is open ends the press, which calls nothing",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      close_with_press!(view)

      Prima.Test.Wait.wait_until(
        fn -> Enum.all?(runs(ctx, "r:local.openai"), &terminal?/1) end,
        10_000,
        "the press's run"
      )

      refute_received {:upstream, _path, _key}
      Cyfr.Test.Sandbox.end_views()
    end

    # The page closed while its provider holds the press's answer: the
    # press ends with the page, not with the provider's answer.
    @tag mode: :reply
    test "a page closed while its provider answers the press ends the press with it",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_once")
      assert_receive {:respond, provider}, 8_000
      close_with_press!(view)
      send(provider, {:list, ["late"]})

      Prima.Test.Wait.wait_until(
        fn -> Enum.all?(runs(ctx, "r:local.openai"), &terminal?/1) end,
        10_000,
        "the press's run"
      )

      Cyfr.Test.Sandbox.end_views()
    end
  end

  # The shipped OpenAI brain published as `name`, its calls sent to the
  # test's provider on loopback: the base address is swapped in place, so
  # the release is the shipped one but for where it calls.
  defp loopback_brain!(ctx, port, name, deadline) do
    seed = Path.expand("../../../../../seed/entries/local/r/openai/2.0.3", __DIR__)
    base = "http://127.0.0.1:#{port}"
    assert byte_size(base) == byte_size("https://api.openai.com")

    wasm =
      :binary.replace(File.read!(Path.join(seed, "reagent.wasm")), "https://api.openai.com", base)

    files =
      for path <- Path.wildcard(Path.join(seed, "wit/**/*.wit")),
          do: {Path.split(Path.relative_to(path, seed)), File.read!(path)}

    manifest =
      Path.join(seed, "cyfr-manifest.json")
      |> File.read!()
      |> Jason.decode!()
      |> Map.merge(%{"name" => name, "version" => "0.1.7"})
      |> put_in(["needs", "api_key", "hosts"], ["127.0.0.1"])
      |> put_in(["defaults", "base_url"], base)
      |> put_in(["caps", "limits", "timeout"], deadline)
      |> put_in(["caps", "egress"], %{
        "domains" => ["127.0.0.1"],
        "private_ips" => ["127.0.0.1"],
        "methods" => ["GET"],
        "schemes" => ["http"]
      })

    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        wasm,
        %{
          name: name,
          version: "0.1.7",
          description: "A loopback model",
          manifest: Jason.encode!(manifest)
        },
        unit_files: files
      )

    :ok
  end

  # The Aqua page once its first listing has answered, its openai key's row
  # reading `expected`.
  defp key_page(conn, expected \\ "Not listed yet") do
    {view, _html} = mount_athanor(conn, "/aqua")

    Prima.Test.Wait.wait_until(
      fn -> key_words_of(view) != "Asking…" end,
      8_000,
      "the first listing"
    )

    assert key_words_of(view) == expected
    view
  end

  defp key_words_of(view) do
    view
    |> element(@key_state)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.trim()
  end

  # The openai key's List its models pressed: its run asks the person, as
  # Aqua, on their ordinary credential card.
  defp key_press!(view, ctx) do
    view |> element(@list_models) |> render_click()
    card = ~s([data-test="question"][data-line="credential"])
    Prima.Test.Wait.wait_until(fn -> has_element?(view, card) end, 10_000, "the credential card")
    assert key_words_of(view) == "Asking…"
    assert {:ok, [%{preview: %{caller: "agent:aqua"}}]} = Sanctum.Questions.pending(ctx)
  end

  defp key_choose(view, choice),
    do:
      view
      |> element(~s([data-test="question-choice"][data-choice="#{choice}"]))
      |> render_click()

  defp key_answered(view) do
    Prima.Test.Wait.wait_until(
      fn -> key_words_of(view) != "Asking…" end,
      12_000,
      "the press's answer"
    )

    key_words_of(view)
  end

  # The page gone as a closed tab goes, its tasks not awaited.
  defp close_page(view) do
    {_ref, _topic, proxy} = view.proxy
    Process.unlink(proxy)
    :sys.replace_state(view.pid, &%{&1 | await_asyncs_on_graceful_shutdown: false})
    GenServer.stop(view.pid, {:shutdown, :closed}, 9_000)
  end

  # The tasks the page started and watches.
  defp watched_tasks(view) do
    {:monitors, monitors} = Process.info(view.pid, :monitors)

    for {:process, task} <- monitors,
        {:dictionary, dict} <- [Process.info(task, :dictionary)],
        [caller | _] <- [dict[:"$callers"]],
        caller == view.pid,
        do: task
  end

  # The calls a window of the page has out, each linked to the page.
  defp linked_tasks(view) do
    {:links, links} = Process.info(view.pid, :links)

    for task <- links,
        is_pid(task),
        {:dictionary, dict} <- [Process.info(task, :dictionary)],
        match?([caller | _] when caller == view.pid, dict[:"$callers"]),
        do: task
  end

  # The page closed with its one press out: the press's task ends with it,
  # its provider's answer not awaited.
  defp close_with_press!(view) do
    [press] = watched_tasks(view)
    watch = Process.monitor(press)
    close_page(view)
    assert_receive {:DOWN, ^watch, :process, ^press, _reason}, 5_000
  end

  # The catalogue the page's next load answered once `ask` asked it, taken
  # as the page received it: a read of the page after reads what it left.
  defp catalogue_after!(view, ask) do
    1 = :erlang.trace(view.pid, true, [:receive])
    ask.()

    assert_receive {:trace, _page, :receive, {:list_models_result, _tag, _ask, {:ok, catalogue}}},
                   8_000

    1 = :erlang.trace(view.pid, false, [:receive])
    catalogue
  end

  defp terminal?(run), do: Prima.ExecutionState.terminal?(run.status)
end
