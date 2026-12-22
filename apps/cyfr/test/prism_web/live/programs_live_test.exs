# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ProgramsLiveTest do
  @moduledoc """
  The Programs page adds a program through its one form, its talk chosen,
  sends its env lines as the program's env, asks the person to confirm a
  program's definition and makes it once confirmed, says why a row was not
  added, shows the warnings a program it added carries in the flash and on
  its row, tags a program by its talk and lists no connection, offers
  Restart for an mcp program only, replaces a program's whole definition
  keeping its folder, removes a program once its removal is confirmed,
  and shows a disabled program as stopped. It prefills the program form
  for a program brain from its definition and opens the program's
  terminal in the row's folder once the install is confirmed. A brain's
  row shows what is known of its program without asking it, and its
  crew; its Update says what the program's own updater did. A program opens on a
  terminal the server owns for the person: the page attaches once the
  frame's hook stands, hands each write to the hook and keeps none of it,
  types and resizes, lists and closes the person's running sessions, and
  leaving or reloading ends nothing.
  """
  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.AquaPage, only: [shows?: 3]
  import Cyfr.Test.ChatFixture, only: [held: 1]

  import Cyfr.Test.ScriptedBackends,
    only: [drives!: 4, sent!: 1, stands!: 3, status: 2]

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {:ok, conn: conn, athanor: seated_athanor(), user: user}
  end

  defp ctx(athanor),
    do:
      Sanctum.Context.actor(
        Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(),
          athanor_id: athanor.id,
          scope: :athanor,
          via: :system
        )
      )

  # An entry the person enters in the athanor, as the vault creates one.
  defp entry!(user, athanor, name, destination, disclose) do
    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: athanor.id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, _} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: name,
        kind: "api_key",
        fields: %{"token" => "t-" <> name},
        destination: destination,
        disclose: disclose
      })
  end

  # What the last press answered, as the page holds it: in a row, a
  # refusal ("error") or what was done ("info"); else the notice of that
  # kind, which the page raises only where no row is left to say it in.
  defp said(view, kind) do
    assigns = :sys.get_state(view.pid).socket.assigns

    case assigns.answer do
      %{kind: :refused, lines: lines} when kind == "error" -> Enum.join(lines, " ")
      %{kind: :said, lines: lines} when kind == "info" -> Enum.join(lines, " ")
      _elsewhere -> assigns.flash[kind]
    end
  end

  # The notices the page raised.
  defp notices(view), do: :sys.get_state(view.pid).socket.assigns.flash

  # The row an answer is drawn in, by its name; nil when none is drawn.
  defp answered_in(view) do
    case :sys.get_state(view.pid).socket.assigns.answer do
      %{at: name} ->
        if has_element?(view, ~s(tr[data-answer="#{name}"] [data-test="row-answer"])), do: name

      nil ->
        nil
    end
  end

  # A row's Settings, pressed: its panel opens, or closes.
  defp settings!(view, name),
    do: view |> element(~s(tr[data-name="#{name}"] [data-test="settings"])) |> render_click()

  # Add a program, then the form it offers for a command of the person's
  # own (`own-program`). With no program yet what can be added already
  # stands in the list's place, and no button opens it.
  defp add_form!(view, form) do
    if has_element?(view, ~s(button[data-test="add-a-program"])),
      do: view |> element(~s(button[data-test="add-a-program"])) |> render_click()

    view |> element(~s(button[data-test="#{form}"])) |> render_click()
  end

  # When a terminal opened, as its frame's heading and its line on the
  # page write it for the page's script: the instant, which the person's
  # browser shows in their own zone to the second
  # (`PrismWeb.TerminalComponent.opened/1`), in UTC until it does.
  defp opened(at), do: "opened at " <> Calendar.strftime(at, "%Y-%m-%d %H:%M:%S UTC")

  # The memory panel's sentence of what has not answered, its time an
  # element the person's browser shows in their own zone, by the clock on
  # their today (`PrismWeb.CoreComponents.timed/1`), which is `at` to the
  # second; the sentence with "<time>" in its place.
  defp unanswered(view, at) do
    said =
      view
      |> element(~s([data-test="memory-unanswered"]))
      |> render()
      |> LazyHTML.from_fragment()

    assert [iso] =
             said
             |> LazyHTML.query(~s(time[data-local="clock"]))
             |> LazyHTML.attribute("datetime")

    {:ok, written, 0} = DateTime.from_iso8601(iso)
    assert abs(DateTime.diff(written, at)) <= 1

    said
    |> LazyHTML.text()
    |> String.trim()
    |> String.replace(Calendar.strftime(written, "%Y-%m-%d %H:%M UTC"), "<time>")
  end

  # How long a test waits for a call's answer to reach the page.
  @answered_ms 5_000

  # The page's answer to a call it makes off the event.
  defp answered(view), do: render_async(view, @answered_ms)

  # The calls the page has running off its events.
  defp running_calls(view) do
    {:ok, pids} = Phoenix.LiveView.Channel.async_pids(view.pid)
    pids
  end

  @root :crypto.strong_rand_bytes(32)

  test "an mcp program whose command expands a vault-bound name is added with its warning",
       %{conn: conn, athanor: athanor, user: user} do
    # The control plane the controller takes is put back however the test
    # ends, registered before it is taken.
    Cyfr.Test.Lease.keep!()

    fake = Cyfr.Test.ScriptedBackends.start(self(), @root)

    Cyfr.Test.ScriptedBackends.supervise_controller(
      url: fake.url,
      root: @root,
      tick_ms: 3_600_000
    )

    assert_receive {:control, "reconcile", _reconcile, _fields}, 2_000
    entry!(user, athanor, "gh", %{"hosts" => ["api.github.com"]}, true)

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    add_form!(view, "own-program")

    view
    |> typed_form("form#add-program", %{
      "name" => "github",
      "talk" => "mcp",
      "command" => "npx -y @modelcontextprotocol/server-github --token $GITHUB_TOKEN",
      "env" => "GITHUB_TOKEN=vault:gh"
    })
    |> render_submit()

    answered(view)
    confirm!(view, user, athanor, "programs.create")

    warning =
      "The command expands GITHUB_TOKEN, a vault-bound env name: the value is placed on " <>
        "the command line, where every process of the program's own session can read it; " <>
        "the safe route is to let the program read it from its environment."

    # Said in the new row, its warning a line of its own, and the row is
    # marked where it stands; no notice.
    assert said(view, "info") == "'github' added (ready). " <> warning
    assert answered_in(view) == "github"

    assert view
           |> element(~s(tr[data-answer="github"] [data-test="row-answer"]))
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("p[role=status]")
           |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim())) ==
             ["'github' added (ready).", warning]

    assert has_element?(view, ~s(tr[data-name="github"].made))
    assert notices(view) == %{}
    assert_received {:control, "sync", _sync, _fields}

    html = settings!(view, "github")
    assert html =~ "The command expands GITHUB_TOKEN, a vault-bound env name"
  end

  test "the program form refuses a malformed env line, and a program the catalog refuses",
       %{conn: conn, athanor: athanor, user: user} do
    # The entry the env names, disclosed: an environment hands it on.
    entry!(user, athanor, "gh", %{"hosts" => ["api.github.com"]}, true)

    {view, html} = mount_athanor(conn, "/programs", athanor)
    assert html =~ "Add a program"
    refute html =~ "stdio"

    add_form!(view, "own-program")

    view
    |> typed_form("form#add-program", %{
      "name" => "github",
      "command" => "npx -y @modelcontextprotocol/server-github",
      "env" => "NODE_ENV=production\n\nGITHUB_TOKEN vault:gh"
    })
    |> render_submit()

    # Named by its number in the box, never quoted.
    html = answered(view)
    assert html =~ "Each env line is NAME=value, and line 3 is not."

    view
    |> typed_form("form#add-program", %{
      "name" => "github",
      "command" => "npx -y @modelcontextprotocol/server-github",
      "env" => "GITHUB_TOKEN=vault:gh\n\nNODE_ENV=production"
    })
    |> render_submit()

    html = answered(view)

    assert html =~ "No backends service is configured"
    assert {:error, :not_found} = Arca.ProgramStorage.get(ctx(athanor), "github")
  end

  # A terminal open adds TERM to a row's environment, which the keeper
  # bounds: the form says how many a program may name.
  test "a program naming more variables than a terminal leaves room for is refused in the form",
       %{conn: conn, athanor: athanor} do
    controller!()
    max = Prima.LocusBackends.max_env_names()
    env = Enum.map_join(1..(max + 1), "\n", &"V#{&1}=vault:x")

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    add_form!(view, "own-program")

    view
    |> typed_form("form#add-program", %{"name" => "many", "command" => "cat", "env" => env})
    |> render_submit()

    assert answered(view) =~ "config.env names at most #{max} variables besides TERM"
    assert {:error, :not_found} = Arca.ProgramStorage.get(ctx(athanor), "many")
  end

  test "an expanded mcp program, tagged MCP server, offers Restart and a terminal program does not",
       %{conn: conn, athanor: athanor} do
    {:ok, _} =
      Arca.ProgramStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "piped",
        talk: "mcp",
        enabled: false,
        command: "npx -y fs",
        env: %{}
      })

    {:ok, _} =
      Arca.ProgramStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "notes",
        talk: "terminal",
        enabled: false,
        command: "npx -y notes-cli",
        env: %{}
      })

    {:ok, piped} = Arca.ProgramStorage.get(ctx(athanor), "piped")
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    assert has_element?(view, ~s(tr[data-name="piped"] [data-test="talk"]), "MCP server")
    assert has_element?(view, ~s(tr[data-name="notes"] [data-test="talk"]), "terminal")

    html = settings!(view, "piped")
    assert html =~ ~s(phx-click="restart")
    # Its Test is of the row drawn, by its id and epoch.
    test = ~s([phx-click="test"][phx-value-id="#{piped.id}"][phx-value-epoch="#{piped.epoch}"])
    assert has_element?(view, test, "Test")

    settings!(view, "piped")
    html = settings!(view, "notes")
    refute html =~ ~s(phx-click="restart")
  end

  # A program whose talk is not mcp has no MCP client: the table shows no
  # connection and no tools for it, a dash in each, while an MCP program
  # keeps its status and its count.
  test "a terminal row's status is empty, and an MCP row keeps its own",
       %{conn: conn, athanor: athanor} do
    _driven = driven_row!(athanor)

    {:ok, _} =
      Arca.ProgramStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "piped",
        talk: "mcp",
        enabled: false,
        command: "npx -y fs",
        env: %{}
      })

    {view, _html} = mount_athanor(conn, "/programs", athanor)

    cells = fn name ->
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(tr[data-name="#{name}"] td[data-test]))
      |> Enum.map(
        &{List.first(LazyHTML.attribute(&1, "data-test")), String.trim(LazyHTML.text(&1))}
      )
    end

    assert cells.("claude") == [{"used-by", "—"}, {"status", "—"}, {"memory-used", "—"}]
    assert [{"used-by", "—"}, {"status", status}, {"memory-used", "—"}] = cells.("piped")

    refute status in ["", "—"]
  end

  alias Cyfr.Test.ScriptedBackends, as: Scripted

  # The programs controller on a scripted backends service, put back
  # however the test ends.
  defp controller!, do: elem(box!(), 0)

  # A Disable pressed: it asks nothing, whatever runs, and acts at once;
  # the owner answers the sessions it ended, which the page says.
  defp disabled!(view, selector) do
    view |> element(selector) |> render_click()
    assert ask_card(view) == nil
    answered(view)
    said(view, "info")
  end

  # The scripted service and the controller, which checks its rows again
  # when a test sends it `:tick`.
  defp box! do
    Cyfr.Test.Lease.keep!()

    fake = Scripted.start(self(), @root)
    controller = Scripted.supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000)
    assert_receive {:control, "reconcile", _reconcile, _fields}, 2_000
    {fake, controller}
  end

  defp person(user, athanor),
    do:
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: athanor.id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

  # A program a person runs on its terminal, in a kept folder.
  defp driven_row!(athanor, name \\ "claude") do
    {:ok, row} =
      Arca.ProgramStorage.insert(ctx(athanor), %{
        cap: 0,
        name: name,
        talk: "terminal",
        home: "kept",
        command: "npx -y @anthropic-ai/#{name}",
        env: %{}
      })

    row
  end

  # The person confirms the one confirmation of `operation` the page asked
  # for, as on another of their devices, and the change is made again naming
  # it, by the page (`system_layer_repeat/4`) or, for the program form's, by
  # the browser that holds what was typed; and the page answers.
  defp confirm!(view, user, athanor, operation) do
    person = person(user, athanor)

    assert {:ok, [%{ref: ref, operation: ^operation}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(person), user.user_id)

    Sanctum.TestContext.prove!(person, ref)

    assert eventually(fn ->
             resubmitted?(view)

             match?(
               {:ok, %{state: "consumed"}},
               Arca.PendingConfirmations.get(Sanctum.Context.actor(person), ref)
             )
           end)

    answered(view)
  end

  # What the page's confirmation shows, as the store holds it.
  defp asked(user, athanor, operation) do
    person = person(user, athanor)

    assert {:ok, [%{ref: ref, operation: ^operation}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(person), user.user_id)

    {:ok, %{preview: preview}} =
      Arca.PendingConfirmations.get(Sanctum.Context.actor(person), ref)

    Jason.decode!(preview)
  end

  defp open_confirmations(user, athanor) do
    person = person(user, athanor)

    {:ok, open} =
      Arca.PendingConfirmations.list_open(Sanctum.Context.actor(person), user.user_id)

    open
  end

  # Until `fun` holds, or a bound passes.
  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      # sleep-ok: poll interval of eventually's bounded wait (50 tries)
      true -> Process.sleep(50) && eventually(fun, tries - 1)
    end
  end

  # The session the page's last call opened, read from the address it
  # patched to.
  defp opened_session(view) do
    path = assert_patch(view, @answered_ms)
    assert %{"terminal" => session} = URI.decode_query(URI.parse(path).query || "")
    session
  end

  defp open!(view, name, args \\ "") do
    settings!(view, "#{name}")
    view |> typed_form("form#open-#{name}", %{"terminal_args" => args}) |> render_submit()
    answered(view)
    opened_session(view)
  end

  # The frame's hook stands, at its fitted size: the page attaches and
  # answers what was printed before, decoded.
  defp ready!(view, session, rows \\ 30, cols \\ 100) do
    render_hook(view, "terminal_ready", %{"session" => session, "rows" => rows, "cols" => cols})
    assert_reply(view, %{data: data})
    Base.decode64!(data)
  end

  # What the page hands the frame next, which the frame then says it drew,
  # as its hook does once xterm has written it.
  defp output!(view, session) do
    assert_push_event(
      view,
      "terminal_output",
      %{session: ^session, delivery: delivery, data: data},
      2_000
    )

    render_hook(view, "terminal_written", %{"session" => session, "delivery" => delivery})
    Base.decode64!(data)
  end

  test "Open runs a program on a terminal in its own folder with the words typed after its " <>
         "command, and the page carries both ways what the program and the person write",
       %{conn: conn, athanor: athanor, user: user} do
    fake = controller!()
    row = driven_row!(athanor)
    home = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), row.id)

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    session = open!(view, "claude", "login --device-auth")
    [{terminal, _person}] = Registry.lookup(Opus.Programs.Registry, {:terminal, session})
    key = :sys.get_state(terminal).lifetime.key

    assert_receive {:session, "open",
                    %{
                      "mode" => "terminal",
                      "key" => ^key,
                      "home_id" => ^home,
                      "argv" => ["login", "--device-auth"]
                    }, _fields},
                   2_000

    # The chrome is CYFR's own: the program's name and Close, and nothing
    # the program writes.
    assert has_element?(view, ~s([data-test="terminal-name"]), "claude")
    assert has_element?(view, ~s([data-test="terminal-close"]))

    Scripted.write(fake, row.id, "Paste code here if prompted")

    assert eventually(fn -> :sys.get_state(terminal_pid(session)).tail.bytes != "" end)

    # Attached once the frame stands: what was printed before, and the
    # frame's size given to the program.
    assert ready!(view, session) == "Paste code here if prompted\r\n"
    assert_receive {:session, "resize", %{"rows" => 30, "cols" => 100}, _fields}, 2_000

    Scripted.write(fake, row.id, "second")
    assert output!(view, session) == "second\r\n"

    render_hook(view, "terminal_input", %{"session" => session, "terminal_input" => "code-1234\r"})

    typed = Base.encode64("code-1234\r")
    assert_receive {:session, "input", %{"bytes" => ^typed}, _fields}, 2_000

    render_hook(view, "terminal_resize", %{"session" => session, "rows" => 40, "cols" => 120})
    assert_receive {:session, "resize", %{"rows" => 40, "cols" => 120}, _fields}, 2_000

    # Kept, a day unwatched does not end it.
    view |> element(~s([data-test="terminal-keep"])) |> render_click()
    assert {:ok, [%{kept: true}]} = Opus.Programs.running(person(user, athanor))

    # The row lists it while it runs; Close ends it and the frame says so.
    settings!(view, "claude")
    settings!(view, "claude")
    assert has_element?(view, ~s([data-test="running-session"]))

    view |> element(~s([data-test="terminal-close"])) |> render_click()
    assert_receive {:session, "close", _message, _fields}, 2_000

    # The page waits off its process, and says it once the close answered.
    assert eventually(fn ->
             has_element?(view, ~s([data-test="terminal-ended"]), "The program was closed.")
           end)

    assert {:ok, []} = Opus.Programs.running(person(user, athanor))
  end

  test "a program Aqua started is listed as Aqua's, closed here, and never shown here",
       %{conn: conn, athanor: athanor, user: user} do
    _fake = controller!()
    row = driven_row!(athanor)
    me = person(user, athanor)
    actor = Sanctum.Context.actor(me)
    {:ok, thread} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: user.user_id, sent_by: "person", content: "run claude"},
        turn: %{agent: "aqua", requested_by: user.user_id, origin: :interactive}
      })

    require Ecto.Query

    {1, _} =
      Arca.Repo.update_all(
        Ecto.Query.from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [status: "running"]
      )

    caller =
      Opus.Programs.turn(Sanctum.Context.enter_guest(me), %{
        "thread_id" => thread.id,
        "turn_id" => turn.id,
        "fence" => turn.fence
      })

    assert {:ok, session} =
             Opus.Programs.start(caller, row.id, %{
               rows: 50,
               cols: 200,
               args: [],
               epoch: row.epoch
             })

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "claude")

    assert has_element?(view, ~s([data-test="running-session"]), "started by Aqua")
    refute has_element?(view, ~s([data-test="running-session"] button[phx-click="show_terminal"]))

    view
    |> element(~s([data-test="running-session"] button[phx-value-session="#{session}"]))
    |> render_click()

    assert_receive {:session, "close", _message, _fields}, 2_000
    assert eventually(fn -> Opus.Programs.running(me) == {:ok, []} end)
  end

  test "the page answers while a Close waits for the place, and says closed only after",
       %{conn: conn, athanor: athanor, user: user} do
    fake = controller!()
    row = driven_row!(athanor)

    {:ok, session} =
      Opus.Programs.start(person(user, athanor), row.id, %{rows: 24, cols: 80, args: []})

    {view, _html} = mount_athanor(conn, "/programs?terminal=#{session}", athanor)
    ready!(view, session)
    Scripted.hold(fake, "close")

    view |> element(~s([data-test="terminal-close"])) |> render_click()
    assert_receive {:held, "close", service}, 2_000

    # Events the closing session would hold the page on return at once.
    started = System.monotonic_time(:millisecond)
    render_hook(view, "terminal_input", %{"session" => session, "terminal_input" => "x"})
    render_hook(view, "terminal_resize", %{"session" => session, "rows" => 30, "cols" => 90})
    assert System.monotonic_time(:millisecond) - started < 1_000
    refute has_element?(view, ~s([data-test="terminal-ended"]))

    send(service, :go)

    assert eventually(fn ->
             has_element?(view, ~s([data-test="terminal-ended"]), "The program was closed.")
           end)
  end

  test "an unanswered Close says so, whatever ending the session announced before its answer",
       %{conn: conn, athanor: athanor, user: user} do
    fake = controller!()
    row = driven_row!(athanor)

    {:ok, session} =
      Opus.Programs.start(person(user, athanor), row.id, %{rows: 24, cols: 80, args: []})

    {view, _html} = mount_athanor(conn, "/programs?terminal=#{session}", athanor)
    ready!(view, session)
    Scripted.refuse_once(fake, "close", "internal")

    view |> element(~s([data-test="terminal-close"])) |> render_click()

    assert eventually(fn -> has_element?(view, ~s([data-test="terminal-ended"])) end)

    assert has_element?(
             view,
             ~s([data-test="terminal-ended"]),
             "The close was not confirmed yet; CYFR ends the program."
           )
  end

  test "a second tab hears an unanswered Close as the first does, never as closed",
       %{conn: conn, athanor: athanor, user: user} do
    fake = controller!()
    row = driven_row!(athanor)

    {:ok, session} =
      Opus.Programs.start(person(user, athanor), row.id, %{rows: 24, cols: 80, args: []})

    {first, _html} = mount_athanor(conn, "/programs?terminal=#{session}", athanor)
    ready!(first, session)
    {second, _html} = mount_athanor(conn, "/programs?terminal=#{session}", athanor)
    ready!(second, session)
    Scripted.refuse_once(fake, "close", "internal")

    first |> element(~s([data-test="terminal-close"])) |> render_click()

    assert eventually(fn -> has_element?(second, ~s([data-test="terminal-ended"])) end)

    assert has_element?(
             second,
             ~s([data-test="terminal-ended"]),
             "The close was not confirmed yet; CYFR ends the program."
           )
  end

  test "a lost close task leaves the terminal's ending to be shown",
       %{conn: conn, athanor: athanor, user: user} do
    fake = controller!()
    row = driven_row!(athanor)

    {:ok, session} =
      Opus.Programs.start(person(user, athanor), row.id, %{rows: 24, cols: 80, args: []})

    {view, _html} = mount_athanor(conn, "/programs?terminal=#{session}", athanor)
    ready!(view, session)
    Scripted.hold(fake, "close")

    task = close_task!(view)
    assert_receive {:held, "close", service}, 2_000
    Process.exit(task, :kill)
    send(service, :go)

    assert eventually(fn ->
             has_element?(view, ~s([data-test="terminal-ended"]), "The program was closed.")
           end)
  end

  test "a close task lost before it was answered gives the terminal back",
       %{conn: conn, athanor: athanor, user: user} do
    _fake = controller!()
    row = driven_row!(athanor)

    {:ok, session} =
      Opus.Programs.start(person(user, athanor), row.id, %{rows: 24, cols: 80, args: []})

    {view, _html} = mount_athanor(conn, "/programs?terminal=#{session}", athanor)
    ready!(view, session)
    pid = terminal_pid(session)
    :ok = :sys.suspend(pid)

    try do
      task = close_task!(view)
      # Its read of the person may hold the shared connection: killed
      # mid-read, it would take the test's owner with it.
      Cyfr.Test.Sandbox.kill_between_queries(task)

      assert eventually(fn -> render(view) =~ "Failed:" end),
             "the page never heard that its Close was lost"

      # Close is taken again.
      assert is_pid(close_task!(view))
    after
      :sys.resume(pid)
    end
  end

  # The task a click of Close started.
  defp close_task!(view) do
    before = Task.Supervisor.children(Prism.TaskSupervisor)
    view |> element(~s([data-test="terminal-close"])) |> render_click()
    assert [task] = Task.Supervisor.children(Prism.TaskSupervisor) -- before
    task
  end

  defp terminal_pid(session) do
    [{pid, _person}] = Registry.lookup(Opus.Programs.Registry, {:terminal, session})
    pid
  end

  # A row's call can start a program's holder and outlive the page, so it
  # holds a ticket of the CYFR's opening throughout (`PrismWeb.Ops.run_to_end/2`).
  test "while the CYFR closes a row's call runs nothing: Open opens no terminal and Disable " <>
         "leaves the row enabled, each said as resting",
       %{conn: conn, athanor: athanor} do
    controller!()
    row = driven_row!(athanor)
    instance = Arca.Test.SuiteBoot.instance()
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "claude")

    on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
    assert {:ok, out} = Cyfr.Instances.Gate.begin_close(instance)

    view |> typed_form("form#open-claude", %{"terminal_args" => ""}) |> render_submit()
    answered(view)

    assert said(view, "error") ==
             "Failed to open claude: This CYFR is resting. Try again in a moment."

    # Each refusal is said in the row pressed, as a refusal, with no notice.
    assert answered_in(view) == "claude"

    assert has_element?(
             view,
             ~s(tr[data-answer="claude"] [role="alert"]),
             "Failed to open claude"
           )

    assert notices(view) == %{}

    render_click(view, "toggle_enabled", %{"name" => "claude", "enabled" => "true"})
    answered(view)
    assert said(view, "error") == "Failed: This CYFR is resting. Try again in a moment."
    assert has_element?(view, ~s(tr[data-answer="claude"] [role="alert"]), "Failed: This CYFR")
    refute render(view) =~ "Failed to open claude"
    assert notices(view) == %{}

    # The next press takes the answer away.
    settings!(view, "claude")
    assert answered_in(view) == nil

    refute_receive {:control, "sync", _message, _fields}, 200
    refute_received {:session, "open", _message, _fields}
    assert Cyfr.Instances.Gate.tickets(instance) == out
    assert {:ok, %{enabled: true}} = Arca.ProgramStorage.get_by_id(ctx(athanor), row.id)
  end

  test "an Open the service has not answered holds the page call's ticket and its terminal's, " <>
         "which a close counts",
       %{conn: conn, athanor: athanor} do
    fake = controller!()
    driven_row!(athanor)
    instance = Arca.Test.SuiteBoot.instance()
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "claude")
    base = Cyfr.Instances.Gate.tickets(instance)

    Scripted.hold(fake, "sync")
    view |> typed_form("form#open-claude", %{"terminal_args" => ""}) |> render_submit()
    assert_receive {:held, "sync", service}, 5_000
    # The call's ticket (`PrismWeb.Ops.run_to_end/2`) and the terminal's.
    assert Cyfr.Instances.Gate.tickets(instance) == base + 2

    on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
    assert Cyfr.Instances.Gate.begin_close(instance) == {:ok, base + 2}
    :ok = Cyfr.Instances.Gate.reopen(instance)

    send(service, :go)
    answered(view)
    assert is_binary(opened_session(view))
  end

  # The browser behind the page names the delivery it drew by the token it
  # was handed with it: only the token of the delivery pushed last hands
  # the page what came since.
  test "an acknowledgment with a wrong token releases no output to the page",
       %{conn: conn, athanor: athanor, user: user} do
    fake = controller!()
    row = driven_row!(athanor)
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    session = open!(view, "claude")
    ready!(view, session)

    Scripted.write(fake, row.id, "one")

    assert_push_event(
      view,
      "terminal_output",
      %{session: ^session, delivery: delivery, data: data},
      2_000
    )

    assert Base.decode64!(data) == "one\r\n"
    Scripted.write(fake, row.id, "two")

    # The guesses are made only once the session has read "two", which it
    # then keeps for the page and a wrong token would release.
    Prima.Test.Wait.wait_until(
      fn ->
        match?(
          {:ok, %{output: %{bytes: "two\r\n"}}},
          Opus.Programs.read(person(user, athanor), session, byte_size("one\r\n"))
        )
      end,
      5_000,
      "the session to have read the second output"
    )

    for guess <- ["1", "2", delivery <> "x"],
        do: render_hook(view, "terminal_written", %{"session" => session, "delivery" => guess})

    refute_push_event(view, "terminal_output", %{session: ^session}, 300)

    render_hook(view, "terminal_written", %{"session" => session, "delivery" => delivery})
    assert output!(view, session) == "two\r\n"
  end

  # The frame stands above the list, out of sight of a row further down: the
  # address the browser is sent to ends at it. A test's own page drops an
  # address's end, so it is read from what the page sends.
  test "Open terminal brings the browser to the frame it opened",
       %{conn: conn, athanor: athanor} do
    controller!()
    driven_row!(athanor)
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    page = view.pid
    1 = :erlang.trace(page, true, [:send])
    session = open!(view, "claude")
    assert_received {:trace, ^page, :send, %{event: "live_patch", payload: %{to: to}}, _browser}
    assert %{fragment: "terminal", query: "terminal=" <> ^session} = URI.parse(to)
    assert has_element?(view, "#terminal")
  end

  test "a reload or a second tab attaches to the running screen, and leaving ends nothing",
       %{conn: conn, athanor: athanor, user: user} do
    fake = controller!()
    row = driven_row!(athanor)

    {first, _html} = mount_athanor(conn, "/programs", athanor)
    session = open!(first, "claude")
    ready!(first, session)
    Scripted.write(fake, row.id, "the running screen")
    assert output!(first, session) == "the running screen\r\n"

    {second, _html} = mount_athanor(conn, "/programs?terminal=#{session}", athanor)
    assert ready!(second, session) == "the running screen\r\n"

    # Both draw what comes next.
    Scripted.write(fake, row.id, "both")
    assert output!(first, session) == "both\r\n"
    assert output!(second, session) == "both\r\n"

    # The first tab goes: the program runs on, and the second still draws it.
    ref = Process.monitor(first.pid)
    GenServer.stop(first.pid, :normal)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 2_000
    refute_received {:session, "close", _message, _fields}

    assert {:ok, [%{session: ^session, attached: true}]} =
             Opus.Programs.running(person(user, athanor))

    Scripted.write(fake, row.id, "still")
    assert output!(second, session) == "still\r\n"
  end

  test "the frame says when the part that runs programs restarted, and how to go on",
       %{conn: conn, athanor: athanor} do
    fake = controller!()
    _row = driven_row!(athanor)
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    session = open!(view, "claude")
    ready!(view, session)

    Scripted.restart(fake, "bb_again")

    assert eventually(fn ->
             has_element?(
               view,
               ~s([data-test="terminal-ended"]),
               "The program stopped because CYFR restarted the part that runs programs. " <>
                 "Open it again to go on."
             )
           end)
  end

  test "the frame says when its program ended, and that a session no longer running is gone",
       %{conn: conn, athanor: athanor} do
    fake = controller!()
    row = driven_row!(athanor)
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    session = open!(view, "claude")
    ready!(view, session)

    Scripted.end_sessions(fake, row.id, 0)

    assert eventually(fn ->
             has_element?(
               view,
               ~s([data-test="terminal-ended"]),
               "The program ended. Open it again to go on."
             )
           end)

    # A session whose owner died outright is said to have ended too.
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    killed = open!(view, "claude")
    ready!(view, killed)
    Process.exit(terminal_pid(killed), :kill)

    assert eventually(fn ->
             has_element?(view, ~s([data-test="terminal-ended"]), "The program ended.")
           end)

    {gone, _html} = mount_athanor(conn, "/programs?terminal=trm_nobody", athanor)
    render_hook(gone, "terminal_ready", %{"session" => "trm_nobody", "rows" => 24, "cols" => 80})

    assert has_element?(
             gone,
             ~s([data-test="terminal-ended"]),
             "This program is not running any more."
           )

    refute has_element?(gone, "#terminal-trm_nobody-screen")
  end

  # The frame was dropped with its screen at the end, so a program that
  # printed why it failed and exited left only "The program ended.".
  test "at the end the screen stays as it was, read-only, beside the ending, until the " <>
         "person closes the frame; a reload after has no screen",
       %{conn: conn, athanor: athanor} do
    fake = controller!()
    row = driven_row!(athanor)
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    session = open!(view, "claude")
    ready!(view, session)
    Scripted.write(fake, row.id, "why it failed")
    assert output!(view, session) == "why it failed\r\n"

    Scripted.end_sessions(fake, row.id, 3)
    assert_push_event(view, "terminal_ended", %{session: ^session}, 3_000)
    assert has_element?(view, ~s([data-test="terminal-ended"]), "The program ended.")
    assert has_element?(view, "#terminal-#{session}-screen[phx-hook=Terminal]")
    refute has_element?(view, ~s([data-test="terminal-close"]))
    refute has_element?(view, ~s([data-test="terminal-keep"]))

    # An acknowledgement the browser sends after the end says nothing new.
    render_hook(view, "terminal_written", %{"session" => session, "delivery" => "stale"})
    assert has_element?(view, ~s([data-test="terminal-ended"]), "The program ended.")

    {reloaded, _html} = mount_athanor(conn, "/programs?terminal=#{session}", athanor)
    render_hook(reloaded, "terminal_ready", %{"session" => session, "rows" => 24, "cols" => 80})

    assert has_element?(
             reloaded,
             ~s([data-test="terminal-ended"]),
             "This program is not running any more."
           )

    refute has_element?(reloaded, "#terminal-#{session}-screen")

    view |> element(~s([data-test="terminal-dismiss"])) |> render_click()
    assert_patch(view)
    refute has_element?(view, ~s([data-test="terminal"]))
  end

  # A page elsewhere can send a signed-in browser to any address, so no
  # address starts anything: a start is the person's press.
  test "an address naming a program to open starts nothing",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    driven_row!(athanor)

    {view, _html} = mount_athanor(conn, "/programs?open=claude&from=aqua", athanor)
    render(view)
    assert running_calls(view) == []
    refute_receive {:session, "open", _message, _fields}, 500
    refute has_element?(view, ~s([data-test="terminal"]))
    assert {:ok, []} = Opus.Programs.running(person(user, athanor))
  end

  test "shown from Aqua's card, the terminal offers the way back to Aqua",
       %{conn: conn, athanor: athanor} do
    controller!()
    driven_row!(athanor)

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    session = open!(view, "claude")

    {view, _html} =
      mount_athanor(conn, "/programs?terminal=#{session}&from=aqua", athanor)

    [back] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="back-to-aqua"]))
      |> LazyHTML.attribute("href")

    assert back =~ ~r{/aqua#aqua-permissions$}
  end

  # What a program writes may be a credential: the page hands it to the
  # frame's hook and keeps none, so its state, printed by a crash report
  # or LiveView's termination log, carries none of it.
  test "no byte a program wrote is in the page's state or a crash report of it",
       %{conn: conn, athanor: athanor} do
    fake = controller!()
    row = driven_row!(athanor)
    canary = "sk-canary-" <> Base.encode16(:crypto.strong_rand_bytes(8))

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    session = open!(view, "claude")
    ready!(view, session)
    Scripted.write(fake, row.id, canary)
    assert output!(view, session) =~ canary

    # What LiveView's termination formatter hands a crash report: the
    # page's whole state, components included, before a logger cuts it.
    terminated =
      Phoenix.LiveView.Channel.format_status(:terminate, [%{}, :sys.get_state(view.pid)])

    refute inspect(terminated, limit: :infinity, printable_limit: :infinity) =~ canary

    # The chunk as the page receives it prints as its size.
    message = {Opus.Programs, session, {:bytes, "token", Opus.Programs.Output.new(canary)}}
    refute inspect(message, limit: :infinity, printable_limit: :infinity) =~ canary

    # A call the page does not take (it defines no handle_call) crashes it;
    # its termination report prints its state.
    Process.flag(:trap_exit, true)
    ref = Process.monitor(view.pid)

    log =
      ExUnit.CaptureLog.capture_log([level: :error], fn ->
        catch_exit(GenServer.call(view.pid, :crash_the_page, 5_000))
        assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000
      end)

    assert log =~ "terminating"
    refute log =~ canary
  end

  # The ask and the answer are the owner's: the reset's declared words,
  # filled with the program's name, and what it says it emptied.
  test "S26 resetting the browser profile does not mention uninstalling OpenCode",
       %{conn: conn, athanor: athanor} do
    controller!()

    {:ok, _} =
      Arca.ProgramStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "aqua-browser",
        talk: "browser",
        home: "kept",
        command: "cyfr-browser",
        env: %{}
      })

    {view, _} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "aqua-browser")
    view |> element(~s([data-test="reset-folder"])) |> render_click()
    card = ask_card(view)
    assert card.title == "Reset aqua-browser's folder?"

    assert card.sentence ==
             "The program installed there, its sign-in and everything it kept are removed."
  end

  test "S26 resetting the shipped OpenCode warns that the program goes too",
       %{conn: conn, athanor: athanor} do
    controller!()

    {:ok, _} =
      Arca.ProgramStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "opencode",
        talk: "brain",
        home: "kept",
        command: Opus.Programs.Definition.brain("opencode").command,
        env: %{}
      })

    {view, _} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "opencode")
    view |> element(~s([data-test="reset-folder"])) |> render_click()

    assert ask_card(view) == %{
             title: "Reset opencode's folder?",
             sentence:
               "The program installed there, its sign-in and everything it kept are removed.",
             label: "Reset"
           }
  end

  test "S56 the folder limit in the definition keeps the size the person chose" do
    change = fn mib ->
      {:ok, columns} =
        Opus.Programs.Definition.validate_row(%{
          "talk" => "terminal",
          "home" => "kept",
          "home_max_bytes" => mib * 1_048_576
        })

      row = Map.merge(columns, %{id: "new", enabled: true, command: "echo hello", env: %{}})
      {:ok, change} = Opus.Programs.Operations.definition_change("programs.create", "hello", row)
      change
    end

    small = change.(2048)
    large = change.(2080)
    refute small.arguments == large.arguments
    refute small.details == large.details
  end

  # The answer is held at the service until another row's Settings stands
  # open, so it can only come after: it is said in the row that was pressed,
  # by the program's name.
  test "Reset folder answers in the row that was pressed, another row's Settings opened " <>
         "before the answer comes",
       %{conn: conn, athanor: athanor} do
    {fake, _controller} = box!()
    %{id: id} = driven_row!(athanor)
    driven_row!(athanor, "codex")
    home = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), id)

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "claude")
    view |> element(~s([data-test="reset-folder"])) |> render_click()
    Scripted.hold(fake, "home", 30_000)
    answer_ask(view)
    assert_receive {:held, "home", service}, 2_000

    try do
      settings!(view, "codex")
      assert :sys.get_state(view.pid).socket.assigns.expanded_name == "codex"
      assert has_element?(view, ~s([data-test="program-settings"]))
      assert [_call] = running_calls(view)
      assert :sys.get_state(view.pid).socket.assigns.answer == nil
    after
      send(service, :go)
    end

    answered(view)
    assert_receive {:control, "home", %{"op" => "reset", "home_id" => ^home}, _fields}, 2_000

    assert said(view, "info") == "Reset claude's folder."
    assert answered_in(view) == "claude"
    assert notices(view) == %{}
    assert :sys.get_state(view.pid).socket.assigns.expanded_name == "codex"
  end

  test "Reset folder empties the program's own folder, in the owner's words",
       %{conn: conn, athanor: athanor} do
    controller!()
    %{id: id} = driven_row!(athanor)
    home = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), id)

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "claude")
    view |> element(~s([data-test="reset-folder"])) |> render_click()

    assert ask_card(view) == %{
             title: "Reset claude's folder?",
             sentence:
               "The program installed there, its sign-in and everything it kept are removed.",
             label: "Reset"
           }

    refute_received {:control, "home", %{"op" => "reset", "home_id" => ^home}, _fields}
    answer_ask(view)
    answered(view)

    assert_receive {:control, "home", %{"op" => "reset", "home_id" => ^home}, _fields}, 2_000
    assert said(view, "info") == "Reset claude's folder."
    assert render(view) =~ "Reset folder"
    refute render(view) =~ "Reset home"
  end

  describe "a brain's row" do
    # The kept brain row of the program brain `name`, its command as the
    # brain's definition holds it, under that name or the person's own.
    defp brain_row!(athanor, name \\ "claude-code", called \\ nil) do
      {:ok, row} =
        Arca.ProgramStorage.insert(ctx(athanor), %{
          cap: 0,
          name: called || name,
          talk: "brain",
          home: "kept",
          command: Opus.Programs.Definition.brain(name).command,
          env: %{}
        })

      row
    end

    # One thing known of the row's program, where `Opus.Brain` keeps it.
    defp known!(athanor, row, what, value) do
      key = Arca.Cache.Keys.brain_known(ctx(athanor), row.id, row.epoch, what)
      Arca.Cache.put(key, value, 60_000)
    end

    defp cell(view, name, test) do
      view
      |> element(
        ~s(tr[data-name="#{name}"] [data-test="#{test}"], ) <>
          ~s(tr[data-settings="#{name}"] [data-test="#{test}"])
      )
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.split()
      |> Enum.join(" ")
    end

    defp say(fake, row, event), do: Scripted.write(fake, row.id, Jason.encode!(event))

    # Plays the row's driver for the one command a page's press or ask
    # writes: the session the holder opens in the row's folder, its hello
    # once the session stands, and the command it then reads.
    defp commanded!(fake, row) do
      kept = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), row.id)
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}, 5_000
      assert_receive {:session, "recv", %{"after" => 0}, _fields}, 5_000

      say(fake, row, %{
        "t" => "hello",
        "v" => Opus.Brain.Wire.version(),
        "driver" => Arca.ProgramStorage.driver(row),
        "boot" => "b#{System.unique_integer([:positive])}"
      })

      assert_receive {:session, "send", %{"lines" => [line]}, _fields}, 5_000
      Jason.decode!(line)
    end

    # The id of the command an Update writes.
    defp updating!(fake, row) do
      case commanded!(fake, row) do
        %{"t" => "update", "id" => id} ->
          id

        # An update leaves how the program stands to a status, which the page
        # asks once it ended.
        %{"t" => "status", "id" => id} ->
          say(fake, row, status(id, %{"version" => "2.1.340"}))
          updating!(fake, row)
      end
    end

    defp updated(id, change, before, later) do
      %{"t" => "updated", "id" => id, "change" => change, "before" => before, "after" => later}
      |> Map.reject(fn {_member, value} -> value == nil end)
    end

    defp update!(view, name),
      do:
        view
        |> element(~s(tr[data-settings="#{name}"] [data-test="update-program"]))
        |> render_click()

    # Its state is the words the Aqua page gives it (`SetUpComponent.state_words/2`),
    # and its one button its next step.
    test "opening Programs shows what is known of a brain's program and asks it nothing",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor)
      stands!(ctx(athanor), row, version: "2.1.337", account: :signed_out)
      # Every start would find the service busy.
      Scripted.refuse_always(fake, "open", "unavailable")

      {view, _html} = mount_athanor(conn, "/programs", athanor)

      assert cell(view, "claude-code", "state") == "Needs sign-in"
      assert cell(view, "claude-code", "program-row-version") == "Version 2.1.337"
      assert has_element?(view, ~s(tr[data-name="claude-code"] [data-test="sign-in"]))
      # No start, from the page's process or one it started.
      refute_receive {:session, "open", _open, _fields}, 1_000

      settings!(view, "claude-code")
      assert cell(view, "claude-code", "version") == "2.1.337"
    end

    # Nothing known of the program at all, as after its hosts changed or a
    # restore: the page asks it once how it stands, sending it no message,
    # and says each answer in the words Aqua's page gives it, its next step
    # the one button, but for the Sign in beside it of one whose free models
    # need none.
    test "a brain's row with nothing known is asked once how it stands, and says so with its " <>
           "one next step",
         %{conn: conn, athanor: athanor} do
      fake = controller!()

      for {name, says, state, step, version} <- [
            {"claude-code", %{"program" => "missing", "version" => nil, "account" => nil},
             "Not installed", {"install", "Install"}, "—"},
            {"openai-codex", %{"program" => "blocked", "version" => nil, "account" => nil},
             "Cannot run", nil, "—"},
            {"antigravity", %{"program" => "outdated", "account" => nil}, "Needs an update",
             {"update", "Update"}, "1.0.0"},
            {"cursor", %{"account" => "unknown"}, "Cannot tell", {"sign-in", "Sign in"}, "1.0.0"},
            {"opencode", %{"account" => "key", "connections" => ["OpenAI"]},
             "Key configured · OpenAI", {"check", "Check", "sign-in"}, "1.0.0"}
          ] do
        row = brain_row!(athanor, name)
        {view, _html} = mount_athanor(conn, "/programs", athanor)
        at = ~s(tr[data-name="#{name}"])
        assert cell(view, name, "state") == "Checking…"

        drives!(fake, row, fn -> cell(view, name, "state") == state end, %{
          "status" => &status(&1["id"], says)
        })

        for kind <- ~w(set-up install update sign-in check ask) do
          offered? = step != nil and kind in Tuple.to_list(step)
          assert has_element?(view, at <> ~s( [data-test="#{kind}"])) == offered?, name <> kind
        end

        if step, do: assert(has_element?(view, at <> " button", elem(step, 1)))
        settings!(view, name)
        assert cell(view, name, "version") == version
        assert asks(fake, row) == 1
        Cyfr.Test.Sandbox.end_views()
      end

      refute_received {:session, "open", %{"mode" => "terminal"}, _fields}
    end

    test "a program whose driver runs no updater says Update not offered",
         %{conn: conn, athanor: athanor} do
      row = brain_row!(athanor, "cursor")
      stands!(ctx(athanor), row, account: :unknown, offers: [])
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      settings!(view, "cursor")
      assert cell(view, "cursor", "update-not-offered") == "Update not offered"
      refute has_element?(view, ~s(tr[data-settings="cursor"] [data-test="update-program"]))
    end

    # Update on a too-old program's row runs in that one press, in the
    # window it opens, whose step says what it did and is done only as the
    # status that follows says; the row keeps the same words.
    test "Update on a row runs in one press, and the window and the row say what it did",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor, "antigravity")
      stands!(ctx(athanor), row, program: :outdated, version: "1.5.3")
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      step = "#set-up-install"

      view
      |> element(~s(tr[data-name="antigravity"] [data-test="update"]), "Update")
      |> render_click()

      id = updating!(fake, row)
      assert has_element?(view, step, "Updating…")
      say(fake, row, updated(id, "unchanged", "1.5.3", "1.5.3"))
      old = %{"program" => "outdated", "version" => "1.5.3", "account" => nil}

      drives!(
        fake,
        row,
        fn ->
          shows?(view, ~s([data-test="set-up-did"]), "Update complete. Version 1.5.3.") and
            cell(view, "antigravity", "state") == "Needs an update"
        end,
        %{"status" => &status(&1["id"], old)}
      )

      # The same old version came back, so the step is not done.
      assert has_element?(view, step <> ~s([data-done="false"]))
      view |> element(~s(#{step} [data-test="set-up-install"]), "Update") |> render_click()
      id = updating!(fake, row)
      say(fake, row, updated(id, "changed", "1.5.3", "1.6.1"))

      drives!(
        fake,
        row,
        fn ->
          shows?(view, ~s([data-test="set-up-did"]), "Updated from 1.5.3 to 1.6.1") and
            has_element?(view, step <> ~s([data-done="true"])) and
            :sys.get_state(view.pid).socket.assigns.asks == []
        end,
        %{"status" => &status(&1["id"], %{"version" => "1.6.1", "account" => "signed_out"})}
      )

      view |> element(~s(#set-up-window [data-test="set-up-close"])) |> render_click()
      answer = ~s(tr[data-answer="antigravity"] [data-test="row-answer"])
      assert has_element?(view, answer, "Updated from 1.5.3 to 1.6.1")
      assert cell(view, "antigravity", "state") == "Needs sign-in"
    end

    # A row acts by its id, whatever it is named: beside the row CYFR makes
    # under its own name, each press reaches the one it stands on, in a window
    # that says which that is.
    test "every action a renamed row draws reaches that row, in that row's window",
         %{conn: conn, athanor: athanor, user: user} do
      fake = controller!()
      mine = brain_row!(athanor, "claude-code", "my-claude")
      shipped = brain_row!(athanor)
      at = ~s(tr[data-name="my-claude"])
      close = ~s(#set-up-window [data-test="set-up-close"])

      titled = fn view ->
        has_element?(view, "#set-up-window", "Set up Claude Code (my-claude)")
      end

      stands!(ctx(athanor), shipped, account: :signed_out)

      # Update, with the row's own answer to it.
      stands!(ctx(athanor), mine, program: :outdated, version: "2.1.337")
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      view |> element(at <> ~s( [data-test="update"]), "Update") |> render_click()
      assert titled.(view)
      id = updating!(fake, mine)
      say(fake, mine, updated(id, "changed", "2.1.337", "2.1.353"))

      drives!(fake, mine, fn -> cell(view, "my-claude", "state") == "Ready" end, %{
        "status" => &status(&1["id"], %{"version" => "2.1.353"})
      })

      assert has_element?(view, ~s([data-test="set-up-did"]), "Updated from 2.1.337 to 2.1.353")
      view |> element(close) |> render_click()

      # The two rows are told apart by the words the window has.
      assert view |> element(at) |> render() =~ "Claude Code (my-claude)"
      refute view |> element(~s(tr[data-name="claude-code"])) |> render() =~ "Claude Code ("

      # Check asks that row's program alone.
      view |> element(at <> ~s( [data-test="check"]), "Check") |> render_click()
      assert titled.(view)

      drives!(
        fake,
        mine,
        fn -> has_element?(view, ~s(tr[data-trouble="my-claude"]), "Not now.") end,
        %{"check" => &%{"t" => "refused", "id" => &1["id"], "reason" => "Not now."}}
      )

      refute has_element?(view, ~s(tr[data-trouble="claude-code"]))
      view |> element(close) |> render_click()

      # Sign in opens its login in that row's folder.
      stands!(ctx(athanor), mine, account: :signed_out)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      view |> element(at <> ~s( [data-test="sign-in"]), "Sign in") |> render_click()
      assert has_element?(view, "#set-up-window", "Sign in to Claude Code (my-claude)")

      signing = fn ->
        {:ok, running} = Opus.Programs.running(person(user, athanor))
        for %{row_id: id} <- running, do: id
      end

      assert eventually(fn -> signing.() == [mine.id] end)
      assert Scripted.sessions(fake, shipped.id) == %{}
      Cyfr.Test.Sandbox.end_views()
    end

    # What a check said was of the program before its update: once one ran it
    # says nothing of the program there now, the same version or not.
    test "an update that brought the same version clears an earlier check",
         %{conn: conn, athanor: athanor, user: user} do
      fake = controller!()
      row = brain_row!(athanor)
      stands!(ctx(athanor), row, program: :outdated, version: "2.1.353")
      known!(athanor, row, :checked, %{at: DateTime.utc_now(), ready: false, reason: "Not now."})
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      view |> element(~s(tr[data-name="claude-code"] [data-test="update"])) |> render_click()
      id = updating!(fake, row)
      say(fake, row, updated(id, "unchanged", "2.1.353", "2.1.353"))
      assert %{"t" => "status", "id" => id} = commanded!(fake, row)
      did = ~s([data-test="set-up-did"])
      assert eventually(fn -> has_element?(view, did, "Update complete.") end)
      # Whether it has a check is not said before the program says it.
      refute has_element?(view, "#set-up-check", "Check is unavailable")
      say(fake, row, status(id, %{"version" => "2.1.353"}))

      drives!(fake, row, fn -> cell(view, "claude-code", "state") == "Ready" end, %{
        "status" => &status(&1["id"], %{"version" => "2.1.353"})
      })

      assert has_element?(view, "#set-up-check", "one short message")

      assert has_element?(
               view,
               ~s([data-test="set-up-did"]),
               "Update complete. Version 2.1.353, with its Agent SDK."
             )

      assert Opus.Brain.known(person(user, athanor), row.id, row.epoch).checked == nil
      refute has_element?(view, ~s(tr[data-trouble="claude-code"]))
      refute has_element?(view, "#set-up-check", "Not now.")
      Cyfr.Test.Sandbox.end_views()
    end

    # What cannot be run is not described as if it could be.
    test "the window of a program with no Check says so in place of what Check does",
         %{conn: conn, athanor: athanor} do
      controller!()
      row = brain_row!(athanor, "antigravity")

      stands!(ctx(athanor), row,
        account: :signed_in,
        version: "1.6.1",
        offers: [:update, :terminal]
      )

      other = brain_row!(athanor, "opencode")
      stands!(ctx(athanor), other, account: :unknown)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      sends = "one short message"

      for {name, words} <- [
            {"antigravity", "Check is unavailable for Antigravity."},
            {"opencode", "CYFR sends OpenCode one short message and waits for the reply."}
          ] do
        render_click(view, "set_up", %{"program" => name})
        assert has_element?(view, ~s([data-test="set-up-check-words"]), words), name
        assert has_element?(view, "#set-up-check", sends) == (name == "opencode"), name
        assert has_element?(view, ~s([data-test="set-up-check"])) == (name == "opencode"), name
      end
    end

    test "Cursor's row and the list to add from say where it is available",
         %{conn: conn, athanor: athanor} do
      says = "Cursor is available only in its own terminal on the Programs page."
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert render(view) =~ says
      row = brain_row!(athanor, "cursor")
      stands!(ctx(athanor), row, account: :unknown)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert cell(view, "cursor", "used-by") == says
    end

    # Only what its status offers stands: one that is missing is installed
    # and never updated, and one that cannot be run is neither, on its row, in
    # its Settings and in the window.
    test "a missing program offers no Update, and one that cannot be run says what to do",
         %{conn: conn, athanor: athanor} do
      missing = brain_row!(athanor, "openai-codex")
      blocked = brain_row!(athanor, "claude-code")
      stands!(ctx(athanor), missing, program: :missing, version: nil)
      stands!(ctx(athanor), blocked, program: :blocked, version: nil)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      reset = "Reset its folder on the Programs page, then install it again."
      assert has_element?(view, ~s(tr[data-trouble="claude-code"]), reset)

      for {name, install?} <- [{"openai-codex", true}, {"claude-code", false}] do
        at = ~s(tr[data-name="#{name}"])
        assert has_element?(view, at <> ~s( [data-test="install"])) == install?, name
        settings!(view, name)
        settings = ~s(tr[data-settings="#{name}"])
        refute has_element?(view, settings <> ~s( [data-test="update-program"])), name
        refute has_element?(view, settings <> ~s( [data-test="update-not-offered"])), name
        render_click(view, "set_up", %{"program" => name})
        assert has_element?(view, ~s([data-test="set-up-install"]), "Install") == install?, name
        assert has_element?(view, ~s([data-test="set-up-blocked"]), reset) != install?, name
        refute has_element?(view, ~s([data-test="set-up-check"])), name
        view |> element(~s(#set-up-window [data-test="set-up-close"])) |> render_click()
      end
    end

    # A program that needs an update, its own version old or what its driver
    # needs of its vendor not there, has Update alone and names no version as
    # the fault, which may be current, and one that runs by a
    # command of the person's own says what to change, in the row and window.
    test "a program that needs an update offers it alone, and one CYFR cannot update says what to change",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor, "claude-code")

      own =
        "In Programs, change the command to cyfr-claude-code claude, then choose Update."

      for {offers, buttons, says} <- [
            {[:update], ["Update"],
             "CYFR needs Claude Code's Agent SDK too. Update fetches both."},
            {[], [], own}
          ] do
        stands!(ctx(athanor), row, program: :outdated, version: "2.1.353", offers: offers)
        {view, _html} = mount_athanor(conn, "/programs", athanor)
        assert cell(view, "claude-code", "state") == "Needs an update"

        for kind <- ~w(set-up install update sign-in check ask) do
          offered? = kind == "update" and buttons != []
          at = ~s(tr[data-name="claude-code"] [data-test="#{kind}"])
          assert has_element?(view, at) == offered?, kind
        end

        assert has_element?(view, ~s(tr[data-trouble="claude-code"]), own) == (offers == [])
        render_click(view, "set_up", %{"program" => "claude-code"})
        assert has_element?(view, ~s([data-test="set-up-outdated"]), says)
        assert has_element?(view, ~s([data-test="set-up-install"]), "Update") == (buttons != [])
        refute has_element?(view, ~s([data-test="set-up-check"]))
      end

      assert Scripted.sessions(fake, row.id) == %{}
      Cyfr.Test.Sandbox.end_views()
    end

    # A login that ends while the page's own ask is out: that ask may have
    # read the account before it, so what the row says is of after it.
    test "a login that ends while the page asks is said as the program stands after it",
         %{conn: conn, athanor: athanor, user: user} do
      fake = controller!()
      row = brain_row!(athanor, "openai-codex")
      size = %{rows: 24, cols: 80, args: [Opus.Programs.Definition.sign_in_word()]}
      {:ok, _login} = Opus.Programs.start(person(user, athanor), row.id, size)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert_receive {:session, "recv", %{"after" => 0, "session" => asked}, _fields}, 10_000
      Scripted.write_session(fake, asked, Jason.encode!(Scripted.hello(row)))
      {^asked, %{"id" => id}} = sent!("status")

      Scripted.end_terminals(fake, row.id)
      assert eventually(fn -> logins(user, athanor) == [] end)
      Scripted.write_session(fake, asked, Jason.encode!(signed_out(id)))

      drives!(
        fake,
        row,
        fn -> :sys.get_state(view.pid).socket.assigns.asks == [] end,
        %{"status" => &signed_in(&1["id"])}
      )

      assert cell(view, "openai-codex", "state") == "Ready · Max"
      Cyfr.Test.Sandbox.end_views()
    end

    # The third answer spends nothing: Refresh asks how it stands, and
    # what was known goes on standing under it.
    test "a program that could not be asked reads No answer, and Refresh asks it, sending " <>
           "no message",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor)
      Scripted.refuse_once(fake, "open", "capacity")
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert eventually(fn -> cell(view, "claude-code", "state") == "No answer" end)
      assert has_element?(view, ~s(tr[data-trouble="claude-code"]), "It gave no answer.")
      again = ~s(tr[data-name="claude-code"] [data-test="ask"])
      view |> element(again, "Refresh") |> render_click()
      assert cell(view, "claude-code", "state") == "Checking…"

      drives!(fake, row, fn -> cell(view, "claude-code", "state") == "Ready" end, %{
        "status" => &status(&1["id"], %{"account" => "signed_in"})
      })

      refute has_element?(view, again)
      refute has_element?(view, ~s(tr[data-trouble="claude-code"]))
    end

    # What asked while a status was out is served by it, answered or not: a
    # program that did not answer is asked at the next press.
    test "a program asked again while a status is out is served by that one, answered or not",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert %{"t" => "status", "id" => first} = commanded!(fake, row)
      send(view.pid, {:set_up, :ask, "claude-code"})
      assert eventually(fn -> cell(view, "claude-code", "state") == "Checking…" end)
      say(fake, row, %{"t" => "refused", "id" => first, "reason" => "Not now."})
      assert eventually(fn -> cell(view, "claude-code", "state") == "No answer" end)
      assert :sys.get_state(view.pid).socket.assigns.asks == []

      view |> element(~s(tr[data-name="claude-code"] [data-test="ask"])) |> render_click()
      assert %{"t" => "status", "id" => second} = commanded!(fake, row)
      send(view.pid, {:set_up, :ask, "claude-code"})
      assert cell(view, "claude-code", "state") == "Checking…"
      say(fake, row, status(second, %{}))
      assert eventually(fn -> cell(view, "claude-code", "state") == "Ready" end)
      assert :sys.get_state(view.pid).socket.assigns.asks == []
      assert asks(fake, row) == 2
    end

    # A login that ends while the page's ask is out, and whose program then
    # does not say its account: that is the one ask of after it, and the next
    # is the person's.
    test "a login that ends while the page asks is asked of once, though it gives no answer",
         %{conn: conn, athanor: athanor, user: user} do
      fake = controller!()
      row = brain_row!(athanor, "openai-codex")
      size = %{rows: 24, cols: 80, args: [Opus.Programs.Definition.sign_in_word()]}
      {:ok, _login} = Opus.Programs.start(person(user, athanor), row.id, size)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert_receive {:session, "recv", %{"after" => 0, "session" => asked}, _fields}, 10_000
      Scripted.write_session(fake, asked, Jason.encode!(Scripted.hello(row)))
      {^asked, %{"id" => id}} = sent!("status")
      Scripted.end_terminals(fake, row.id)
      waiting = fn -> :sys.get_state(view.pid).socket.assigns.asks end
      assert eventually(fn -> waiting.() == [{"openai-codex", :again}] end)
      Scripted.write_session(fake, asked, Jason.encode!(signed_out(id)))
      says = %{"status" => &status(&1["id"], %{"account" => nil})}
      drives!(fake, row, fn -> waiting.() == [] end, says)
      assert cell(view, "openai-codex", "state") == "No answer"
      assert has_element?(view, ~s(tr[data-name="openai-codex"] [data-test="ask"]), "Refresh")
      # The page's own, and its fresh one: no third.
      assert asks(fake, row) == 2
      Cyfr.Test.Sandbox.end_views()
    end

    # A program whose install failed is not there: its row offers Install
    # again and nothing that needs the program.
    test "a row whose install failed offers Install again and no terminal",
         %{conn: conn, athanor: athanor} do
      row = brain_row!(athanor, "opencode")
      reason = "OpenCode's installer failed with status 6."
      known!(athanor, row, :install, %{at: DateTime.utc_now(), reason: reason})
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      name = ~s(tr[data-name="opencode"])
      assert has_element?(view, name <> ~s( [data-test="install"]), "Install again")
      refute has_element?(view, name <> ~s( [data-test="row-terminal"]))
      assert has_element?(view, ~s(tr[data-trouble="opencode"]), reason)
    end

    # A program found missing with no install tried (after a restart, a
    # folder reset) is Not installed, offering Install; Install failed is
    # said only of an install that failed, with the driver's sentence.
    test "a row found missing with no install tried reads Not installed and offers Install",
         %{conn: conn, athanor: athanor} do
      row = brain_row!(athanor, "opencode")
      stands!(ctx(athanor), row, program: :missing, version: nil)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      name = ~s(tr[data-name="opencode"])
      assert cell(view, "opencode", "state") == "Not installed"
      assert has_element?(view, name <> ~s( [data-test="install"]), "Install")
      refute has_element?(view, name <> ~s( [data-test="install"]), "Install again")
      refute has_element?(view, name <> ~s( [data-test="row-terminal"]))
      refute has_element?(view, ~s(tr[data-trouble="opencode"]))
    end

    # The window says the newest outcome: its own Install's refusal over
    # the owner's word of an earlier install that failed, and the owner's
    # word of a later one, another screen's, over its own refusal.
    test "Set up says its own Install's refusal over an earlier failed install",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor, "opencode")
      earlier = "OpenCode's installer failed with status 6."
      known!(athanor, row, :install, %{at: DateTime.utc_now(), reason: earlier})
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      # The row's Install again opens the window installing.
      view |> element(~s(tr[data-name="opencode"] [data-test="install"])) |> render_click()
      refused = "OpenCode's updater failed with status 1."

      drives!(fake, row, fn -> shows?(view, "#set-up-install", refused) end, %{
        "update" => &%{"t" => "refused", "id" => &1["id"], "reason" => refused}
      })

      refute shows?(view, "#set-up-install", earlier)

      # Another screen's install failed later: that is now the newest word.
      later = "OpenCode's installer failed with status 7."
      at = DateTime.add(DateTime.utc_now(), 1, :second)
      known!(athanor, row, :install, %{at: at, reason: later})
      actor = ctx(athanor)

      Cyfr.Bus.broadcast(
        actor,
        Cyfr.Bus.program_rows(actor),
        Cyfr.Bus.ProgramRows.new(actor, :changed)
      )

      Prima.Test.Wait.wait_until(
        fn -> shows?(view, "#set-up-install", later) end,
        5_000,
        "the later failure"
      )

      refute shows?(view, "#set-up-install", refused)
    end

    # An install begun here and left running with the window closed is asked
    # how it stands once it ended, and sent no message: only a press of Check
    # does that.
    test "an install begun here with the window closed is asked how it stands, once, and never " <>
           "checked",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor, "opencode")
      stands!(ctx(athanor), row, program: :missing, version: nil)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      view |> element(~s(tr[data-name="opencode"] [data-test="install"])) |> render_click()

      view
      |> element(~s(#set-up-window button[phx-click="close"][aria-label="Close"]))
      |> render_click()

      done? = fn -> cell(view, "opencode", "state") == "No sign-in needed" end

      drives!(fake, row, done?, %{
        "update" =>
          &%{"t" => "updated", "id" => &1["id"], "change" => "installed", "after" => "1.18.2"},
        "status" => &status(&1["id"], %{"version" => "1.18.2", "account" => "unknown"})
      })

      assert cell(view, "opencode", "program-row-version") == "Version 1.18.2"
      refute_receive {:session, "send", %{"lines" => _message}, _fields}, 500
      assert asks(fake, row) == 2
    end

    # A change of a program's hosts forgets what was known of it
    # (`Opus.Brain.known/3`, by the row's epoch).
    test "a program whose hosts changed is asked again how it stands",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor, "opencode")
      stands!(ctx(athanor), row, account: :unknown)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert cell(view, "opencode", "state") == "No sign-in needed"

      {:ok, row} =
        Arca.ProgramStorage.update(ctx(athanor), "opencode", %{hosts: ~s(["opencode.ai"])})

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert cell(view, "opencode", "state") == "Checking…"

      drives!(fake, row, fn -> cell(view, "opencode", "state") == "Not installed" end, %{
        "status" =>
          &status(&1["id"], %{"program" => "missing", "version" => nil, "account" => nil})
      })
    end

    test "a check refused again shows the program's own reason", %{
      conn: conn,
      athanor: a
    } do
      fake = controller!()
      row = brain_row!(a)
      stands!(ctx(a), row, account: :signed_in)
      known!(a, row, :checked, %{at: DateTime.utc_now(), ready: false, reason: nil})
      {view, _} = mount_athanor(conn, "/programs", a)
      view |> element(~s(tr[data-name="claude-code"] button[data-test="check"])) |> render_click()
      caller = self()

      drives!(
        fake,
        row,
        fn ->
          has_element?(view, ~s(tr[data-trouble="claude-code"]), "Check failed") and
            not has_element?(view, "#set-up-check", "Checking…")
        end,
        %{
          "check" => fn req ->
            send(caller, :answered_check)
            %{"t" => "refused", "reason" => "Please sign in again", "id" => req["id"]}
          end
        }
      )

      assert_received :answered_check
      render_async(view, 5_000)
      assert has_element?(view, "#set-up-check", "Please sign in again")
    end

    # Aqua is on another program here, so the check is of the model the crew
    # member that works on this one is on, never the program's own default. It
    # is called by the name its list gives it from the page's first visit.
    test "Check asks the model of the crew member on the program, by its name",
         %{conn: conn, athanor: athanor, user: user} do
      fake = controller!()
      row = brain_row!(athanor, "opencode")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(person(user, athanor), %{
          "action" => "create",
          "name" => "letters",
          "program" => "opencode",
          "model" => "opencode/iceman-free"
        })

      caller = self()

      says = %{
        "status" => &status(&1["id"], %{"account" => "not_needed"}),
        "models" =>
          &%{
            "t" => "models",
            "id" => &1["id"],
            "models" => [
              %{"id" => "opencode/iceman-free", "name" => "Iceman Free", "efforts" => []}
            ],
            "access" => []
          },
        "check" => fn asked ->
          send(caller, {:checked_on, asked["model"]})
          %{"t" => "refused", "reason" => "Free usage limit reached.", "id" => asked["id"]}
        end
      }

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      check = ~s(tr[data-name="opencode"] button[data-test="check"])
      drives!(fake, row, fn -> has_element?(view, check <> ":not([disabled])") end, says)
      view |> element(check) |> render_click()
      line = "Check failed just now (Iceman Free): Free usage limit reached."
      drives!(fake, row, fn -> has_element?(view, "#set-up-check", line) end, says)
      assert_received {:checked_on, "opencode/iceman-free"}
      assert has_element?(view, ~s(tr[data-trouble="opencode"]), line)
      Cyfr.Test.Sandbox.end_views()
    end

    # An install runs on when its window closes: the row says it runs, and
    # why it was refused.
    test "Set up closed while it installs leaves Installing… on the row, then its refusal",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor)
      answer = ~s(tr[data-answer="claude-code"] [data-test="row-answer"])
      stands!(ctx(athanor), row, program: :missing, version: nil)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      view |> element(~s(tr[data-name="claude-code"] [data-test="install"])) |> render_click()

      view
      |> element(~s(#set-up-window button[phx-click="close"][aria-label="Close"]))
      |> render_click()

      Prima.Test.Wait.wait_until(
        fn -> cell(view, "claude-code", "state") == "Installing…" end,
        5_000,
        "the row"
      )

      # Another screen says so too.
      {elsewhere, _html} = mount_athanor(conn, "/programs", athanor)
      assert cell(elsewhere, "claude-code", "state") == "Installing…"

      drives!(fake, row, fn -> has_element?(view, answer, "No room.") end, %{
        "update" =>
          &%{
            "t" => "refused",
            "id" => &1["id"],
            "reason" => "No room.",
            "program" => "missing"
          }
      })

      assert cell(view, "claude-code", "state") == "Install failed"

      Prima.Test.Wait.wait_until(
        fn -> cell(elsewhere, "claude-code", "state") == "Install failed" end,
        5_000,
        "its end"
      )
    end

    # OpenCode answers on its own free models with nothing signed in, and has
    # no way to say whether another needs a sign-in: its row says it needs
    # none, and signed out only when a turn's answer says so.
    test "OpenCode's row says it needs no sign-in until its program says it is signed out",
         %{conn: conn, athanor: athanor} do
      row = brain_row!(athanor, "opencode")
      stands!(ctx(athanor), row, account: :unknown)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert cell(view, "opencode", "state") == "No sign-in needed"
      # Nothing is left to do with it but to check it.
      step = ~s(tr[data-name="opencode"] [phx-click="set_up"])
      assert has_element?(view, step <> ~s([data-test="check"]), "Check")

      stands!(ctx(athanor), row, account: :signed_out)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert cell(view, "opencode", "state") == "Needs sign-in"
    end

    test "Used by names the members that run on the row's program, and no other row's, and " <>
           "the one Aqua runs on",
         %{conn: conn, athanor: athanor, user: user} do
      brain_row!(athanor)
      brain_row!(athanor, "openai-codex")
      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

      for {name, program} <- [{"coder", "claude-code"}, {"reviewer", "claude-code"}] do
        {:ok, _} =
          Cyfr.Test.AquaTool.call(ctx, %{
            "action" => "create",
            "name" => name,
            "title" => String.capitalize(name),
            "program" => program
          })
      end

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => Prima.AgentRef.soul_name(),
          "member" => "coder"
        })

      {view, _html} = mount_athanor(conn, "/programs", athanor)

      assert cell(view, "claude-code", "used-by") == "coder, reviewer · Aqua runs on coder"
      assert cell(view, "openai-codex", "used-by") == "no crew member yet"
    end

    test "Update sends the row's id and epoch, offers nothing else while it runs, and says " <>
           "what the updater did on that row",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor)
      stands!(ctx(athanor), row, account: :signed_in)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      settings!(view, "claude-code")
      button = ~s(tr[data-settings="claude-code"] [data-test="update-program"])
      assert has_element?(view, button <> ~s([phx-value-id="#{row.id}"]))
      assert has_element?(view, button <> ~s([phx-value-epoch="#{row.epoch}"]))

      # While it runs, the row says so and offers nothing else.
      assert has_element?(view, ~s([data-test="reset-folder"]))
      update!(view, "claude-code")
      assert cell(view, "claude-code", "updating") == "Updating…"
      refute has_element?(view, button)
      refute has_element?(view, ~s([data-test="reset-folder"]))
      refute has_element?(view, "form#open-claude-code")
      refute has_element?(view, ~s([data-test="edit"]))
      refute has_element?(view, ~s([data-test="remove-program"]))

      id = updating!(fake, row)
      say(fake, row, updated(id, "unchanged", "2.1.337", "2.1.337"))
      upgraded(view)

      assert cell(view, "claude-code", "update-line") ==
               "Update complete. Version 2.1.337, with its Agent SDK."

      assert cell(view, "claude-code", "version") == "2.1.337"
      assert has_element?(view, button)
      assert has_element?(view, ~s([data-test="reset-folder"]))

      followed!(view, fake, row, "2.1.337")
      update!(view, "claude-code")
      id = updating!(fake, row)
      say(fake, row, updated(id, "changed", "2.1.337", "2.1.340"))
      upgraded(view)
      assert cell(view, "claude-code", "update-line") == "Updated from 2.1.337 to 2.1.340"
      assert cell(view, "claude-code", "version") == "2.1.340"

      followed!(view, fake, row, "2.1.340")
      # A program missing from the folder is installed, with no version before.
      update!(view, "claude-code")
      id = updating!(fake, row)
      say(fake, row, updated(id, "installed", nil, "2.1.340"))
      upgraded(view)
      assert cell(view, "claude-code", "update-line") == "Installed 2.1.340"

      followed!(view, fake, row, "2.1.340")
      # An updater that ended well and left no version to read.
      update!(view, "claude-code")
      id = updating!(fake, row)
      say(fake, row, updated(id, "unknown", "2.1.340", nil))
      upgraded(view)

      assert cell(view, "claude-code", "update-line") ==
               "It ended well, and names no version CYFR reads."

      # A status follows it too, and says what is there.
      followed!(view, fake, row, "2.1.340")
      assert cell(view, "claude-code", "version") == "2.1.340"
      update!(view, "claude-code")
      id = updating!(fake, row)
      say(fake, row, updated(id, "unchanged", "2.1.340", "2.1.340"))
      upgraded(view)
      followed!(view, fake, row, "2.1.340")

      # The driver's sentence, and the version there now, which it read.
      update!(view, "claude-code")
      id = updating!(fake, row)

      words =
        "Claude Code's updater did not finish. Try Update again. If it fails again, reset its folder, then install it again."

      say(fake, row, %{
        "t" => "refused",
        "id" => id,
        "reason" => words,
        "program" => "available",
        "version" => "2.1.341"
      })

      upgraded(view)
      assert cell(view, "claude-code", "update-line") == words
      assert cell(view, "claude-code", "version") == "2.1.341"
      followed!(view, fake, row, "2.1.341")

      # An answer that did not come claims nothing.
      update!(view, "claude-code")
      _id = updating!(fake, row)
      Scripted.end_sessions(fake, row.id)
      upgraded(view)

      assert cell(view, "claude-code", "update-line") ==
               "The update's answer did not come; the version shown is what is there now."

      followed!(view, fake, row, "2.1.342")
      assert cell(view, "claude-code", "version") == "2.1.342"
      assert cell(view, "claude-code", "state") == "Ready"
    end

    test "while one row's Update runs, another row's Update is drawn disabled and a press of " <>
           "it changes nothing; when the first answers, it is offered again",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor)
      other = brain_row!(athanor, "openai-codex")
      for brain <- [row, other], do: stands!(ctx(athanor), brain, account: :signed_in)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      settings!(view, "openai-codex")
      button = ~s(tr[data-settings="openai-codex"] [data-test="update-program"])
      refute has_element?(view, button <> "[disabled]")

      # claude-code's Update, as its button sends it from its own Settings.
      render_click(view, "upgrade", %{
        "name" => row.name,
        "id" => to_string(row.id),
        "epoch" => to_string(row.epoch)
      })

      assert has_element?(view, button <> "[disabled]")

      render_click(view, "upgrade", %{
        "name" => other.name,
        "id" => to_string(other.id),
        "epoch" => to_string(other.epoch)
      })

      refute has_element?(view, ~s(tr[data-settings="openai-codex"] [data-test="updating"]))
      assert has_element?(view, ~s([data-test="programs-working"]), "Updating claude-code…")

      id = updating!(fake, row)
      say(fake, row, updated(id, "unchanged", "2.1.337", "2.1.337"))
      upgraded(view)
      assert has_element?(view, button)
      refute has_element?(view, button <> "[disabled]")
      refute has_element?(view, ~s(tr[data-settings="openai-codex"] [data-test="update-line"]))
      followed!(view, fake, row, "2.1.337")
    end

    # While the page works, a row's next step and Add a program's Set up
    # are drawn disabled, as every other row button is, and stand again
    # once the call answered.
    test "a row's next step and Add a program's Set up are disabled while the page works",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor)
      # Its version known, the row reads installed while it is updated; with
      # none known it says Installing… once the owner begins, and offers no
      # next step at all.
      stands!(ctx(athanor), row, version: "2.1.337", account: :signed_out)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      view |> element(~s(button[data-test="add-a-program"])) |> render_click()
      step = ~s(tr[data-name="claude-code"] button[phx-click="set_up"])
      add = ~s(#add-a-program [data-name="openai-codex"] button[data-test="set-up"])
      assert has_element?(view, step <> ":not([disabled])")
      assert has_element?(view, add <> ":not([disabled])")

      render_click(view, "upgrade", %{
        "name" => row.name,
        "id" => to_string(row.id),
        "epoch" => to_string(row.epoch)
      })

      assert has_element?(view, ~s([data-test="programs-working"]), "Updating claude-code…")
      # Asserted once the owner has begun, and so told the page.
      id = updating!(fake, row)
      assert has_element?(view, step <> "[disabled]")
      assert has_element?(view, add <> "[disabled]")

      say(fake, row, updated(id, "unchanged", "2.1.337", "2.1.337"))
      upgraded(view)

      # A status follows every update, and the row stands so until it answers.
      says = %{"status" => &signed_out(&1["id"])}
      drives!(fake, row, fn -> has_element?(view, step <> ":not([disabled])") end, says)
      assert has_element?(view, add <> ":not([disabled])")
    end

    # A program signed in whose last check was not answered offers Check,
    # its way out on this page as on Aqua's.
    test "a program signed in whose last check was not answered offers Check",
         %{conn: conn, athanor: athanor} do
      controller!()
      row = brain_row!(athanor)
      stands!(ctx(athanor), row, account: :signed_in)
      known!(athanor, row, :checked, %{at: DateTime.utc_now(), ready: false, reason: nil})
      {view, _html} = mount_athanor(conn, "/programs", athanor)

      # The account as it is, and the check as what it is, with its time.
      assert cell(view, "claude-code", "state") == "Ready"
      assert has_element?(view, ~s(tr[data-trouble="claude-code"]), "Check failed just now")

      assert has_element?(
               view,
               ~s(tr[data-name="claude-code"] button[data-test="check"][phx-value-start="check"]),
               "Check"
             )
    end

    test "an Update of a row changed since the page read it runs nothing and says so",
         %{conn: conn, athanor: athanor} do
      controller!()
      row = brain_row!(athanor)
      stands!(ctx(athanor), row, account: :signed_in)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      settings!(view, "claude-code")

      {:ok, changed} = Arca.ProgramStorage.update(ctx(athanor), row.name, %{enabled: true})
      assert changed.epoch != row.epoch

      update!(view, "claude-code")
      answered(view)

      assert cell(view, "claude-code", "update-line") ==
               "This program changed since this page showed it, so open the page again."

      refute_received {:session, "open", %{"mode" => "run"}, _fields}
    end

    test "after Reset folder nothing is known of the program, and while it runs the row " <>
           "offers nothing else",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor)
      stands!(ctx(athanor), row, version: "2.1.337", account: :signed_in)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      settings!(view, "claude-code")
      assert cell(view, "claude-code", "version") == "2.1.337"
      assert cell(view, "claude-code", "state") == "Ready"

      Scripted.hold(fake, "home")
      view |> element(~s([data-test="reset-folder"])) |> render_click()

      assert ask_card(view) == %{
               title: "Reset claude-code's folder?",
               sentence:
                 "The program installed there, its sign-in and everything it kept are removed.",
               label: "Reset"
             }

      answer_ask(view)
      assert_receive {:held, "home", held}, 5_000
      refute has_element?(view, ~s([data-test="reset-folder"]))
      refute has_element?(view, ~s(tr[data-settings="claude-code"] [data-test="update-program"]))
      send(held, :go)
      answered(view)

      assert said(view, "info") == "Reset claude-code's folder."
      assert cell(view, "claude-code", "version") == "—"
      assert cell(view, "claude-code", "state") == "Not checked"
    end

    # Add a program offers each program brain no row has yet: its Set up
    # opens the one window the Aqua page opens (`PrismWeb.SetUpComponent`)
    # on its steps. Something else opens the form for a program of the
    # person's own, with no choice of program in it, and the server form.
    test "Add a program offers each program brain no row has, its Set up opens the steps, " <>
           "and Something else opens the program form and the server form",
         %{conn: conn, athanor: athanor} do
      brain_row!(athanor)
      codex = Opus.Programs.Definition.brain("openai-codex")
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      refute has_element?(view, "#add-a-program")

      view |> element(~s(button[data-test="add-a-program"])) |> render_click()

      # Opened, its first control takes focus, which brings it into view
      # below a long list.
      assert has_element?(view, ~s(#add-a-program[phx-mounted*="focus_first"]))

      offered =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#add-a-program [data-test="known-program"]))
        |> LazyHTML.attribute("data-name")

      assert offered ==
               for(
                 %{name: name} <- Opus.Programs.Definition.brains(),
                 name != "claude-code",
                 do: name
               )

      view
      |> element(~s([data-test="known-program"][data-name="openai-codex"] [data-test="set-up"]))
      |> render_click()

      assert has_element?(view, ~s(#set-up-window [data-test="set-up"]), "Set up " <> codex.title)
      assert has_element?(view, ~s(#set-up-install [data-test="set-up-install"]), "Install")

      assert [%{program: %{name: "openai-codex"}, facts: %{row: :program_missing}}] =
               set_up_assigns(view)

      view |> element(~s([data-test="set-up-close"])) |> render_click()
      refute has_element?(view, ~s(#set-up-window [data-test="set-up"]))

      view |> element(~s(button[data-test="own-program"])) |> render_click()
      assert has_element?(view, "#add-a-program form#add-program")
      refute has_element?(view, ~s(select[name="program"]))

      # An MCP server elsewhere is the MCP servers page's: none is added here.
      refute has_element?(view, ~s(button[data-test="mcp-server"]))
      refute has_element?(view, "form#add-config")
    end

    # A row's Sign in opens the window on its program's own login, on a
    # terminal in that program's folder: no link, no field for a code. Its
    # Close ends it and the program says how it stands. What it printed and
    # what the person typed are in no assigns, log, record or cache.
    test "every program's Sign in opens its own login on a terminal, whose words and typing " <>
           "nothing keeps, and its Close ends it and asks the program",
         %{conn: conn, athanor: athanor, user: user} do
      fake = controller!()
      page = "https://vendor.example/authorize?state=page-canary-91c4"
      pasted = "code-canary-2b7e#state-canary-6d10"
      Prima.Test.Env.configure_logger(level: :debug)
      window = ~s(#set-up-window [data-test="set-up-own-terminal"])
      brains = Opus.Programs.Definition.brains()

      for %{name: name} <- brains,
          do: stands!(ctx(athanor), brain_row!(athanor, name), account: :signed_out)

      {{shown, typed, drawn, assigns}, log} =
        ExUnit.CaptureLog.with_log([level: :debug], fn ->
          {view, _html} = mount_athanor(conn, "/programs", athanor)
          all = fn -> held({:sys.get_state(view.pid).socket.assigns, set_up_assigns(view)}) end

          kept =
            for %{name: name, title: title} <- brains do
              {:ok, row} = Arca.ProgramStorage.get(ctx(athanor), name)
              home = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), row.id)
              view |> element(~s(tr[data-name="#{name}"] [data-test="sign-in"])) |> render_click()

              assert_receive {:session, "open",
                              %{
                                "mode" => "terminal",
                                "argv" => ["cyfr-sign-in"],
                                "home_id" => ^home
                              }, _fields},
                             5_000

              assert eventually(fn -> logins(user, athanor) != [] end)
              [session] = logins(user, athanor)
              assert eventually(fn -> has_element?(view, "#terminal-#{session}-screen") end)
              assert has_element?(view, window <> " h3", "Sign in to " <> title)
              refute has_element?(view, window <> " a"), name
              refute has_element?(view, window <> " input"), name

              screen = element(view, "#terminal-#{session}-screen")
              at = %{"session" => session, "rows" => 30, "cols" => 40}
              render_hook(screen, "terminal_ready", at)
              Scripted.write(fake, row.id, Scripted.login_screen(name) <> page)
              assert_push_event(view, "terminal_output", %{session: ^session, data: data}, 5_000)
              sends = %{"session" => session, "terminal_input" => pasted <> "\r"}
              render_hook(screen, "terminal_input", sends)
              assert_receive {:session, "input", %{"bytes" => typed}, _fields}, 5_000
              during = {render(view), all.()}

              view |> element(~s([data-test="set-up-sign-in-close"]), "Close") |> render_click()
              assert has_element?(view, "#set-up-sign-in", "Checking…")
              {account, words} = Scripted.signed_in_as(name)
              done? = fn -> has_element?(view, "#set-up-sign-in", words) end
              drives!(fake, row, done?, %{"status" => &status(&1["id"], account)})
              assert logins(user, athanor) == [], name
              view |> element(~s(#set-up-window [data-test="set-up-close"])) |> render_click()
              {Base.decode64!(data), Base.decode64!(typed), during, {render(view), all.()}}
            end

          Cyfr.Test.Sandbox.end_views()
          {shown, typed, during, after_it} = Enum.reduce(kept, {[], [], [], []}, &joined/2)
          {drawn, assigns} = Enum.unzip(during ++ after_it)
          {shown, typed, drawn, assigns}
        end)

      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
      {:ok, records} = Sanctum.CallLog.list(ctx, tool: "programs", limit: 200)
      assert Enum.count(records, &(&1.action == "sign_in")) == length(brains)

      for canary <- [page, pasted] do
        assert Cyfr.Test.ChatFixture.leaks(canary,
                 page: drawn,
                 assigns: assigns,
                 log: log,
                 records: records,
                 cache: Arca.Cache.match(:_)
               ) == [],
               canary
      end

      # The scan finds what is there: each reached the one it was for.
      assert Cyfr.Test.ChatFixture.leaks(page, shown: shown) == [{:term, :shown}]
      assert Cyfr.Test.ChatFixture.leaks(pasted, typed: typed) == [{:term, :typed}]
    end

    defp joined({shown, typed, during, after_it}, {shows, types, durings, afters}),
      do: {[shown | shows], [typed | types], [during | durings], [after_it | afters]}

    # Set up's own terminal, pressed in the window, opens the program in its kept folder and stands in the
    # window, never in the page's own frame.
    test "Set up's own terminal opens the program in its folder and stands in the window",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor)
      stands!(ctx(athanor), row, account: :signed_out)
      home = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), row.id)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      render_click(view, "set_up", %{"program" => "claude-code"})
      view |> element(~s(#set-up-window [data-test="set-up-terminal"])) |> render_click()

      assert_receive {:session, "open", %{"mode" => "terminal", "home_id" => ^home, "argv" => []},
                      _fields},
                     5_000

      assert eventually(fn ->
               has_element?(view, ~s(#set-up-window [id$="-screen"][data-session]))
             end)

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(~s([id$="-screen"][data-session]))
             |> Enum.count() == 1

      # Ended, its Close puts it away: the steps stand, never a terminal
      # still opening.
      ended = ~s(#set-up-window [data-test="terminal-dismiss"])
      Scripted.end_terminals(fake, row.id)

      told? = fn ->
        has_element?(view, ended) and cell(view, "claude-code", "state") == "Ready"
      end

      drives!(fake, row, told?, %{"status" => &status(&1["id"], %{"account" => "signed_in"})})
      view |> element(ended) |> render_click()
      refute has_element?(view, ~s([data-test="set-up-opening"]))
      assert has_element?(view, "#set-up-sign-in", "Signed in")
      Cyfr.Test.Sandbox.end_views()
    end

    # The person may have signed in inside the program itself: whichever way
    # they leave its terminal, the program is asked once, and its row says
    # what it answered.
    for {how, leaves} <- [
          {"going back to the steps from", ~s(button[phx-click="steps"])},
          {"closing the window on", ~s([data-test="set-up-terminal-close"])},
          {"the end of", nil}
        ] do
      test "#{how} the program's own terminal asks the program once",
           %{conn: conn, athanor: athanor, user: user} do
        fake = controller!()
        row = brain_row!(athanor, "openai-codex")
        stands!(ctx(athanor), row, account: :signed_out)
        {view, _html} = mount_athanor(conn, "/programs", athanor)
        assert cell(view, "openai-codex", "state") == "Needs sign-in"
        render_click(view, "set_up", %{"program" => "openai-codex"})
        view |> element(~s(#set-up-window [data-test="set-up-terminal"])) |> render_click()
        screen = ~s(#set-up-window [id$="-screen"][data-session])
        assert eventually(fn -> has_element?(view, screen) end)
        %{session: session} = :sys.get_state(view.pid).socket.assigns.terminal
        at = %{"session" => session, "rows" => 24, "cols" => 80}
        view |> element("#terminal-#{session}-screen") |> render_hook("terminal_ready", at)
        assert asks(fake, row) == 0

        case unquote(leaves) do
          nil -> Scripted.end_terminals(fake, row.id)
          button -> view |> element("#set-up-window " <> button) |> render_click()
        end

        {account, _words} = Scripted.signed_in_as("openai-codex")
        ready? = fn -> cell(view, "openai-codex", "state") == "Ready · plus" end
        drives!(fake, row, ready?, %{"status" => &status(&1["id"], account)})
        refute_receive {:session, "send", %{"lines" => _another}, _fields}, 300
        assert asks(fake, row) == 1
        {:ok, running} = Opus.Programs.running(person(user, athanor))
        left = if unquote(leaves), do: [session], else: []
        assert for(%{session: runs} <- running, do: runs) == left
        Cyfr.Test.Sandbox.end_views()
      end
    end

    # A program that cannot say whether it is signed in keeps its Sign in,
    # which spends nothing, beside its Check, whatever a check of it said.
    test "Cursor's row offers its Sign in beside its Check after a check failed",
         %{conn: conn, athanor: athanor} do
      controller!()
      row = brain_row!(athanor, "cursor")
      stands!(ctx(athanor), row, account: :unknown)
      reason = "Please sign in again"
      known!(athanor, row, :checked, %{at: DateTime.utc_now(), ready: false, reason: reason})
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert cell(view, "cursor", "state") == "Cannot tell"

      assert has_element?(
               view,
               ~s(tr[data-trouble="cursor"]),
               "Check failed just now (Default model): " <> reason
             )

      offered = ~s{tr[data-name="cursor"] [phx-click="set_up"]:not([disabled])}
      assert has_element?(view, offered <> ~s([data-test="check"]), "Check")
      assert has_element?(view, offered <> ~s([data-test="sign-in"]), "Sign in")
    end

    # Cursor has no way to say whether it is signed in, so its row says what
    # CYFR saw: its own login ended well, and when. What it says is known in
    # memory alone, and only of the last login there was.
    test "Cursor's sign-in that ended well is said with its time, and its next step is its terminal",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      {row, view, said_from} = cursor_signed_in!(conn, fake, athanor)
      at = ~s(tr[data-name="cursor"] )
      assert ["Sign-in finished at " <> _time] = [cell(view, "cursor", "state")]
      clock = at <> ~s([data-test="state"] time[data-local="clock"])
      [finished] = view |> element(clock) |> render() |> instants()
      assert DateTime.compare(finished, said_from) != :lt
      assert DateTime.diff(DateTime.utc_now(), finished) < 60

      # Its terminal first, and Sign in, the way back to Set up, beside it.
      assert row_buttons(view, "cursor") == ["Open terminal", "Sign in", "Settings"]
      refute has_element?(view, ~s(#set-up-window [data-test="terminal-ended"]))
      assert has_element?(view, "#set-up-sign-in", "Sign-in finished at")
      close = view |> element(~s(#set-up-window [data-test="set-up-close"])) |> render()
      assert close |> LazyHTML.from_fragment() |> LazyHTML.text() =~ ~r/\A\s*Done/

      # Another sign-in began: the last one's end says nothing any more.
      view |> element(~s(#set-up-window button[data-test="set-up-sign-in"])) |> render_click()
      assert eventually(fn -> cell(view, "cursor", "state") == "Cannot tell" end)
      assert eventually(fn -> has_element?(view, sign_in_screen()) end)
      Scripted.end_terminals(fake, row.id, 1)
      ended = ~s(#set-up-window [data-test="terminal-ended"])

      drives!(
        fake,
        row,
        fn -> has_element?(view, ended) and settled?(view) end,
        cannot_tell()
      )

      # One that ended badly stays to be read, and claims nothing.
      assert cell(view, "cursor", "state") == "Cannot tell"

      assert view |> element(~s([data-test="set-up-terminal-state"])) |> render() =~
               "Cannot tell"

      Cyfr.Test.Sandbox.end_views()
    end

    test "Cursor's finished sign-in is forgotten with its folder, and with CYFR's restart",
         %{conn: conn, athanor: athanor} do
      reset = fn _row, view ->
        send(view.pid, {:set_up, :close})
        settings!(view, "cursor")
        view |> element(~s([data-test="reset-folder"])) |> render_click()
        answer_ask(view)
        answered(view)
        assert said(view, "info") == "Reset cursor's folder."
      end

      # What a restart leaves: the memory of what is known, empty.
      restart = fn row, _view ->
        key = Arca.Cache.Keys.brain_known(ctx(athanor), row.id, row.epoch, :standing)
        Arca.Cache.invalidate(key)
      end

      fake = controller!()

      for forgotten <- [reset, restart] do
        {row, view, _from} = cursor_signed_in!(conn, fake, athanor)
        forgotten.(row, view)
        Cyfr.Test.Sandbox.end_views()
        {view, _html} = mount_athanor(conn, "/programs", athanor)

        drives!(
          fake,
          row,
          fn -> cell(view, "cursor", "state") == "Cannot tell" and settled?(view) end,
          cannot_tell()
        )

        assert has_element?(view, ~s(tr[data-name="cursor"] [data-test="sign-in"]), "Sign in")
        Cyfr.Test.Sandbox.end_views()
        {:ok, _gone} = Arca.ProgramStorage.delete(ctx(athanor), row.name, row)
      end
    end

    # OpenCode signs in to many providers: one login of its own that ended
    # well leaves Sign in where it was, for another.
    test "OpenCode's row keeps its Sign in after one that ended well",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor, "opencode")
      stands!(ctx(athanor), row, account: :unknown)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      before = row_buttons(view, "opencode")
      assert before == ["Check", "Sign in", "Open terminal", "Settings"]
      view |> element(~s(tr[data-name="opencode"] [data-test="sign-in"])) |> render_click()
      assert eventually(fn -> has_element?(view, sign_in_screen()) end)
      Scripted.end_terminals(fake, row.id, 0)
      assert %{"t" => "status", "id" => id} = commanded!(fake, row)
      say(fake, row, status(id, %{"account" => "unknown"}))
      stands = "No sign-in needed"
      assert eventually(fn -> settled?(view) and cell(view, "opencode", "state") == stands end)
      assert row_buttons(view, "opencode") == before
      Cyfr.Test.Sandbox.end_views()
    end

    # What a row can be pressed for, in the order it is drawn.
    defp row_buttons(view, name) do
      for button <-
            view
            |> render()
            |> LazyHTML.from_fragment()
            |> LazyHTML.query(~s{tr[data-name="#{name}"] button:not([disabled])}),
          do: button |> LazyHTML.text() |> String.trim()
    end

    # A page on which Cursor's own login was opened and ended well.
    defp cursor_signed_in!(conn, fake, athanor) do
      row = brain_row!(athanor, "cursor")
      stands!(ctx(athanor), row, account: :unknown)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert cell(view, "cursor", "state") == "Cannot tell"
      view |> element(~s(tr[data-name="cursor"] [data-test="sign-in"])) |> render_click()
      assert eventually(fn -> has_element?(view, sign_in_screen()) end)
      from = DateTime.utc_now()
      Scripted.end_terminals(fake, row.id, 0)

      drives!(
        fake,
        row,
        fn -> has_element?(view, "#set-up-sign-in", "Sign-in finished") and settled?(view) end,
        cannot_tell()
      )

      {row, view, from}
    end

    defp sign_in_screen, do: ~s(#set-up-window [id$="-screen"][data-session])
    defp settled?(view), do: :sys.get_state(view.pid).socket.assigns.asks == []

    # As Cursor's driver answers: it reads no account, and checks nothing.
    defp cannot_tell do
      says = %{"account" => "unknown", "offers" => ["update"]}
      %{"status" => &status(&1["id"], says)}
    end

    defp instants(html) do
      for at <- html |> LazyHTML.from_fragment() |> LazyHTML.attribute("datetime") do
        {:ok, at, 0} = DateTime.from_iso8601(at)
        at
      end
    end

    # OpenCode with a key signs in to another provider: the key the page read
    # before the login says nothing of it, so its ended screen stays while the
    # program is asked, and the steps come with what it then answers.
    test "a program that already has a key keeps its ended sign-in until it is asked",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor, "opencode")
      stands!(ctx(athanor), row, account: :key, connections: ["OpenAI"])
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert cell(view, "opencode", "state") == "Key configured · OpenAI"
      view |> element(~s(tr[data-name="opencode"] [data-test="sign-in"])) |> render_click()
      screen = ~s(#set-up-window [id$="-screen"][data-session])
      assert eventually(fn -> has_element?(view, screen) end)
      Scripted.end_terminals(fake, row.id)
      assert %{"t" => "status", "id" => id} = commanded!(fake, row)
      ended = ~s(#set-up-window [data-test="terminal-ended"])
      assert has_element?(view, ended, "The sign-in ended.")
      both = %{"account" => "key", "connections" => ["OpenAI", "Anthropic"]}
      say(fake, row, status(id, both))
      done = "Key configured · OpenAI, Anthropic"
      assert eventually(fn -> has_element?(view, "#set-up-sign-in", done) end)
      refute has_element?(view, ended)
      Cyfr.Test.Sandbox.end_views()
    end

    # A press crosses the change: the person pressed what their screen still
    # showed, and by its arrival the page has heard of the new row and drawn
    # it. Each button and form names the row it was drawn for, so another made
    # under its name is refused in a sentence, and nothing of it runs.
    test "every way to a terminal, pressed as its row is replaced, is refused",
         %{conn: conn, athanor: athanor, user: user} do
      controller!()
      row = brain_row!(athanor, "openai-codex")
      stands!(ctx(athanor), row, account: :signed_out)
      in_row = ~s(tr[data-name="openai-codex"] )
      in_window = "#set-up-window "
      window = fn view -> render_click(view, "set_up", %{"program" => "openai-codex"}) end
      answered = ~s(tr[data-answer="openai-codex"])

      presses =
        for {button, opens?, said_at} <- [
              {in_row <> ~s([data-test="sign-in"]), false, in_window},
              {in_window <> ~s([data-test="set-up-sign-in"]), true, in_window},
              {in_window <> ~s([data-test="set-up-terminal"]), true, in_window},
              {in_row <> ~s([data-test="row-terminal"]), false, answered}
            ] do
          {view, _html} = mount_athanor(conn, "/programs", athanor)
          if opens?, do: window.(view)
          {view, drawn_press(view, button), said_at}
        end

      # The form sends the row it was drawn for beside the words typed.
      {form, _html} = mount_athanor(conn, "/programs", athanor)
      settings!(form, "openai-codex")
      open = "form#open-openai-codex"

      for {field, value} <- [id: row.id, epoch: row.epoch],
          do: assert(has_element?(form, ~s(#{open} [name="drawn[#{field}]"][value="#{value}"])))

      drawn = %{"id" => row.id, "epoch" => to_string(row.epoch)}
      typed = typed_form(form, open, %{"terminal_args" => ""})
      submit = fn -> render_submit(typed, %{"drawn" => drawn}) end
      presses = [{form, submit, answered} | presses]

      new = Scripted.replaced!(ctx(athanor), row)
      assert new.id != row.id
      refused = "This program changed since this page showed it, so open the page again."

      for {view, press, said_at} <- presses do
        assert eventually(fn -> cell(view, "openai-codex", "state") == "Not checked" end)
        press.()
        assert eventually(fn -> has_element?(view, said_at, refused) end), said_at
      end

      assert Opus.Programs.running(person(user, athanor)) == {:ok, []}
      Cyfr.Test.Sandbox.end_views()
    end

    test "the window's Install, pressed as its row is replaced, installs nothing",
         %{conn: conn, athanor: athanor} do
      controller!()
      row = brain_row!(athanor, "openai-codex")
      stands!(ctx(athanor), row, program: :missing, version: nil)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      render_click(view, "set_up", %{"program" => "openai-codex"})
      press = drawn_press(view, ~s(#set-up-window [data-test="set-up-install"]))
      new = Scripted.replaced!(ctx(athanor), row)
      # The new one too is known not to be there, so its Install stands.
      stands!(ctx(athanor), new, program: :missing, version: nil)
      send(view.pid, {:set_up, :learnt, row.name})
      _ = :sys.get_state(view.pid)
      press.()
      refused = "This program changed since this page showed it, so open the page again."
      assert eventually(fn -> has_element?(view, "#set-up-install", refused) end)
      refute_received {:session, "open", _open, _fields}
      Cyfr.Test.Sandbox.end_views()
    end

    # A press that crosses the row's removal, its list read again without it,
    # says what to do, and never that nobody knows how it ended.
    test "its own terminal pressed as its row is taken off says to install it first",
         %{conn: conn, athanor: athanor, user: user} do
      controller!()
      row = brain_row!(athanor, "openai-codex")
      stands!(ctx(athanor), row, account: :signed_out)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      render_click(view, "set_up", %{"program" => "openai-codex"})
      drawn = %{id: row.id, epoch: row.epoch}
      {:ok, _gone} = Arca.ProgramStorage.delete(ctx(athanor), row.name, drawn)
      send(view.pid, {:set_up, :learnt, row.name})
      assert eventually(fn -> :sys.get_state(view.pid).socket.assigns.servers == [] end)
      view |> with_target("#set-up") |> render_click("own_terminal", %{})
      says = "OpenAI Codex is not installed yet. Install it first."
      assert eventually(fn -> has_element?(view, "#set-up-window", says) end)
      assert Opus.Programs.running(person(user, athanor)) == {:ok, []}
    end

    # Given up while it opens, a program's own terminal is ended as it
    # comes, and the program asked of that end; asked for again meanwhile, it
    # is the one shown; and one that ran before is left running.
    test "the program's own terminal given up as it opens is ended, shown if asked for again, " <>
           "and one that ran is left",
         %{conn: conn, athanor: athanor, user: user} do
      fake = controller!()
      row = brain_row!(athanor)
      stands!(ctx(athanor), row, account: :signed_out)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      own = ~s(#set-up-window [data-test="set-up-terminal"])
      steps = ~s(#set-up-window button[phx-click="steps"])

      running = fn ->
        {:ok, running} = Opus.Programs.running(person(user, athanor))
        for %{session: session} <- running, do: session
      end

      idle? = fn -> :sys.get_state(view.pid).socket.assigns.opening == nil end

      for give_up <- [
            fn -> view |> element(steps) |> render_click() end,
            fn -> send(view.pid, {:set_up, :close}) end
          ] do
        Scripted.hold(fake, "open")
        render_click(view, "set_up", %{"program" => "claude-code"})
        view |> element(own) |> render_click()
        assert_receive {:held, "open", service}, 5_000
        give_up.()
        render(view)
        send(service, :go)
        assert %{"t" => "status", "id" => id} = commanded!(fake, row)
        say(fake, row, signed_out(id))
        looked? = fn -> :sys.get_state(view.pid).socket.assigns.asks == [] end
        assert eventually(fn -> looked?.() and idle?.() and running.() == [] end)
        assert :sys.get_state(view.pid).socket.assigns.terminal == nil
      end

      Scripted.hold(fake, "open")
      render_click(view, "set_up", %{"program" => "claude-code"})
      view |> element(own) |> render_click()
      assert_receive {:held, "open", service}, 5_000
      view |> element(steps) |> render_click()
      view |> element(own) |> render_click()
      send(service, :go)
      assert eventually(fn -> has_element?(view, ~s(#set-up-window [id$="-screen"])) end)
      assert %{session: shown} = :sys.get_state(view.pid).socket.assigns.terminal
      assert running.() == [shown]

      send(view.pid, {:set_up, :close})
      render_click(view, "set_up", %{"program" => "claude-code"})
      view |> element(own) |> render_click()
      send(view.pid, {:set_up, :close})
      assert eventually(idle?)
      assert running.() == [shown]
      Cyfr.Test.Sandbox.end_views()
    end

    # Codex's Sign in opens a terminal on its login here too; closing it
    # ends that login and asks the program, whose own account answer the
    # step then shows.
    test "Codex's Sign in opens a terminal on its login, and its Close ends it and asks the program",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor, "openai-codex")
      stands!(ctx(athanor), row, account: :signed_out)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      view |> element(~s(tr[data-name="openai-codex"] [data-test="sign-in"])) |> render_click()

      assert_receive {:session, "open", %{"mode" => "terminal", "argv" => ["cyfr-sign-in"]},
                      _fields},
                     5_000

      assert eventually(fn ->
               has_element?(view, ~s(#set-up-window [id$="-screen"][data-session]))
             end)

      for part <- ~w(terminal-name terminal-keep terminal-close),
          do: refute(has_element?(view, ~s(#set-up-window [data-test="#{part}"])), part)

      view |> element(~s([data-test="set-up-sign-in-close"]), "Close") |> render_click()
      assert has_element?(view, "#set-up-sign-in", "Checking…")
      assert has_element?(view, ~s(#set-up-install[data-done="true"]))

      drives!(
        fake,
        row,
        fn -> has_element?(view, ~s(#set-up-sign-in[data-done="true"]), "Signed in") end,
        %{"status" => &signed_in(&1["id"])}
      )

      # Signed in is said, and no message is sent to say it.
      refute_receive {:session, "send", %{"lines" => _message}, _fields}, 500
      assert has_element?(view, ~s(#set-up-check[data-done="false"]))

      Cyfr.Test.Sandbox.end_views()
    end

    # A browser whose connection dropped mounts the page again and names the
    # login its window was showing: that one alone is shown again, whatever
    # else its person has running, and in a row they named as in CYFR's own.
    test "a page whose connection dropped shows the sign-in it was showing, and no other",
         %{conn: conn, athanor: athanor} do
      _fake = controller!()

      for {name, called} <- [{"claude-code", "my-claude"}, {"openai-codex", nil}],
          do: stands!(ctx(athanor), brain_row!(athanor, name, called), account: :signed_out)

      {bystander, _html} = mount_athanor(conn, "/programs", athanor)

      signing_in =
        for {name, title} <- [
              {"my-claude", "Claude Code (my-claude)"},
              {"openai-codex", "OpenAI Codex"}
            ] do
          {view, _html} = mount_athanor(conn, "/programs", athanor)
          view |> element(~s(tr[data-name="#{name}"] [data-test="sign-in"])) |> render_click()
          assert eventually(fn -> has_element?(view, sign_in_screen()) end)
          {title, view, :sys.get_state(view.pid).socket.assigns.terminal.session}
        end

      for {title, view, session} <- signing_in do
        {view, _html} = conn |> dropped!(view) |> mount_athanor("/programs", athanor)
        again = sign_in_screen() <> ~s([data-session="#{session}"])
        assert eventually(fn -> has_element?(view, again) end), title
        assert view |> element("#set-up-window h3") |> render() =~ "Sign in to #{title}"
      end

      {bystander, _html} = conn |> dropped!(bystander) |> mount_athanor("/programs", athanor)
      _ = :sys.get_state(bystander.pid)
      refute has_element?(bystander, "#set-up-window")
      Cyfr.Test.Sandbox.end_views()
    end

    # What a page names is the browser's word: it shows no terminal that is
    # another person's, is no sign-in, or is gone.
    test "a page that names a session that is no running sign-in of its person's shows none",
         %{conn: conn, athanor: athanor, user: user} do
      _fake = controller!()
      [mine, theirs] = for name <- ~w(claude-code openai-codex), do: brain_row!(athanor, name)
      for row <- [mine, theirs], do: stands!(ctx(athanor), row, account: :signed_out)
      size = %{rows: 24, cols: 80}
      sign_in = Map.put(size, :args, [Opus.Programs.Definition.sign_in_word()])
      %{user: %{id: id}} = Cyfr.Test.ShareFixtures.person!("another at a sign-in")
      other = person(%{user_id: id}, athanor)
      {:ok, another_persons} = Opus.Programs.start(other, theirs.id, sign_in)

      {:ok, its_own} =
        Opus.Programs.start(person(user, athanor), mine.id, Map.put(size, :args, []))

      for session <- [another_persons, its_own, "trm_gone"] do
        named = put_connect_params(conn, %{"_signing_in" => session})
        {view, _html} = mount_athanor(named, "/programs", athanor)
        assert %{set_up: nil, terminal: nil} = :sys.get_state(view.pid).socket.assigns
        refute has_element?(view, "#set-up-window")
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # Close ends the login whenever it is pressed: one still opening is
    # ended as it comes, and Sign in pressed again meanwhile shows the only
    # one.
    test "Codex's sign-in closed while its terminal opens leaves no login, or the one asked after it",
         %{conn: conn, athanor: athanor, user: user} do
      fake = controller!()
      row = brain_row!(athanor, "openai-codex")
      stands!(ctx(athanor), row, account: :signed_out)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      sign_in = ~s(tr[data-name="openai-codex"] [data-test="sign-in"])
      close = ~s([data-test="set-up-sign-in-close"])

      Scripted.hold(fake, "open")
      view |> element(sign_in) |> render_click()
      assert_receive {:held, "open", service}, 5_000
      view |> element(close) |> render_click()
      assert has_element?(view, "#set-up-sign-in", "Checking…")
      send(view.pid, {:set_up, :close})
      send(service, :go)
      assert_receive {:session, "close", _message, _fields}, 5_000

      looking? = fn -> :sys.get_state(view.pid).socket.assigns.asks != [] end
      says = %{"status" => &signed_out(&1["id"])}
      drives!(fake, row, fn -> asks(fake, row) == 1 and not looking?.() end, says)
      assert cell(view, "openai-codex", "state") == "Needs sign-in"

      assert logins(user, athanor) == []
      assert :sys.get_state(view.pid).socket.assigns.terminal == nil

      Scripted.hold(fake, "open")
      view |> element(sign_in) |> render_click()
      assert_receive {:held, "open", service}, 5_000
      view |> element(close) |> render_click()
      view |> element(~s(#set-up-window [data-test="set-up-sign-in"])) |> render_click()
      send(service, :go)

      one? = fn ->
        case :sys.get_state(view.pid).socket.assigns.terminal do
          %{session: shown} -> logins(user, athanor) == [shown]
          nil -> false
        end
      end

      drives!(fake, row, fn -> one?.() and asks(fake, row) == 2 and not looking?.() end, says)

      Cyfr.Test.Sandbox.end_views()
    end

    # Codex that did not say its account is said so here as on Aqua's page, and
    # asked again by Refresh, which sends it no message.
    test "Codex that gives no answer after its sign-in is said so, on the step as on its row",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor, "openai-codex")
      stands!(ctx(athanor), row, account: :signed_out)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      view |> element(~s(tr[data-name="openai-codex"] [data-test="sign-in"])) |> render_click()

      assert eventually(fn ->
               has_element?(view, ~s(#set-up-window [id$="-screen"][data-session]))
             end)

      view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()

      # It is there and did not say its account: No answer, never signed out.
      drives!(fake, row, fn -> has_element?(view, "#set-up-sign-in", "No answer") end, %{
        "status" => &status(&1["id"], %{"account" => nil})
      })

      assert cell(view, "openai-codex", "state") == "No answer"
      refute has_element?(view, "#set-up-window", "Not signed in yet")
      view |> element(~s([data-test="set-up-refresh"]), "Refresh") |> render_click()

      drives!(fake, row, fn -> has_element?(view, ~s(#set-up-sign-in[data-done="true"])) end, %{
        "status" => &signed_in(&1["id"])
      })

      Cyfr.Test.Sandbox.end_views()
    end

    # The page opened again hears a login finished on the vendor's page end,
    # and asks Codex once; a page opened after a login nobody saw end asks
    # as it opens.
    test "a login finished after its page went is asked of, on the page opened again and on one opened after",
         %{conn: conn, athanor: athanor, user: user} do
      fake = controller!()
      row = brain_row!(athanor, "openai-codex")
      stands!(ctx(athanor), row, account: :signed_out)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      view |> element(~s(tr[data-name="openai-codex"] [data-test="sign-in"])) |> render_click()
      state = fn view -> cell(view, "openai-codex", "state") end

      assert eventually(fn ->
               has_element?(view, ~s(#set-up-window [id$="-screen"][data-session]))
             end)

      Cyfr.Test.Sandbox.end_views()
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      assert state.(view) == "Needs sign-in"
      Scripted.end_sessions(fake, row.id)
      assert eventually(fn -> state.(view) == "Checking…" end)
      says = %{"status" => &signed_in(&1["id"])}
      drives!(fake, row, fn -> state.(view) == "Ready · Max" end, says)
      Cyfr.Test.Sandbox.end_views()
      assert asks(fake, row) == 1

      word = Opus.Programs.Definition.sign_in_word()
      size = %{rows: 24, cols: 80}

      {:ok, _login} =
        Opus.Programs.start(person(user, athanor), row.id, Map.put(size, :args, [word]))

      Scripted.end_sessions(fake, row.id)
      assert eventually(fn -> logins(user, athanor) == [] end)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      drives!(fake, row, fn -> state.(view) == "Ready · Max" end, says)
      Cyfr.Test.Sandbox.end_views()
    end

    test "Codex that could not be started after its sign-in is said so, on the step as on its row",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = brain_row!(athanor, "openai-codex")
      stands!(ctx(athanor), row, account: :signed_out)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      view |> element(~s(tr[data-name="openai-codex"] [data-test="sign-in"])) |> render_click()

      assert eventually(fn ->
               has_element?(view, ~s(#set-up-window [id$="-screen"][data-session]))
             end)

      Scripted.refuse_once(fake, "open", "capacity")
      view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()
      assert eventually(fn -> has_element?(view, "#set-up-sign-in", "No answer") end)
      assert cell(view, "openai-codex", "state") == "No answer"
      assert has_element?(view, ~s([data-test="set-up-refresh"]), "Refresh")
      assert has_element?(view, ~s(tr[data-trouble="openai-codex"]), "It gave no answer.")
      refute has_element?(view, "#set-up-window", "Not signed in yet")
      Cyfr.Test.Sandbox.end_views()
    end

    # Close is the owner's to carry out, whether the page stays or goes.
    test "Codex's sign-in closed while it opens is ended though the page goes straight after",
         %{conn: conn, athanor: athanor, user: user} do
      fake = controller!()
      row = brain_row!(athanor, "openai-codex")
      stands!(ctx(athanor), row, account: :signed_out)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      Scripted.hold(fake, "open")
      view |> element(~s(tr[data-name="openai-codex"] [data-test="sign-in"])) |> render_click()
      assert_receive {:held, "open", service}, 5_000
      view |> element(~s([data-test="set-up-sign-in-close"])) |> render_click()
      GenServer.stop(view.pid)
      assert eventually(fn -> logins(user, athanor) == [] end)
      send(service, :go)
      Cyfr.Test.Sandbox.end_views()
      assert logins(user, athanor) == []
    end

    # How often the program was asked: each ask is a session of its own.
    defp asks(fake, row),
      do: Enum.count(Scripted.sessions(fake, row.id), fn {_id, s} -> s.mode == :run end)

    defp logins(user, athanor) do
      {:ok, running} = Opus.Programs.running(person(user, athanor))
      for %{session: session, sign_in: true} <- running, do: session
    end

    defp signed_out(id), do: status(id, %{"account" => "signed_out"})

    # The update's own answer is in: the status that follows it may be out.
    defp upgraded(view),
      do: assert(eventually(fn -> :sys.get_state(view.pid).socket.assigns.acting == nil end))

    # The status that follows every update, answered at `version`.
    defp followed!(view, fake, row, version) do
      asks = fn -> :sys.get_state(view.pid).socket.assigns.asks end
      assert eventually(fn -> asks.() != [] end)
      says = %{"status" => &status(&1["id"], %{"version" => version})}
      drives!(fake, row, fn -> asks.() == [] end, says)
    end

    # Signed in on the plan Max.
    defp signed_in(id), do: status(id, %{"plan" => "Max"})
  end

  test "the program form keeps what the person chose when the page reads its memory again",
       %{conn: conn, athanor: athanor} do
    controller!()
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    add_form!(view, "own-program")

    view
    |> typed_form("form#add-program", %{"name" => "relay", "talk" => "brain", "home" => "kept"})
    |> render_change()

    send(view.pid, :memory)
    render(view)

    assert has_element?(view, ~s(form#add-program [name="talk"] option[value="brain"][selected]))
    assert has_element?(view, ~s(form#add-program [name="home"] option[value="kept"][selected]))
    assert has_element?(view, ~s(form#add-program input[name="name"][value="relay"]))
  end

  test "the program form sets how a program whose talk is mcp is reached, and offers it for " <>
         "no other talk",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    add_form!(view, "own-program")
    assert has_element?(view, ~s(form#add-program [name="tool_patterns"]))

    # The rule a pattern keeps stands beside the field, not only in a refusal.
    assert has_element?(
             view,
             ~s(form#add-program [data-test="tool-patterns-rule"]),
             "A * anywhere else is refused."
           )

    view |> typed_form("form#add-program", %{"talk" => "terminal"}) |> render_change()
    refute has_element?(view, ~s(form#add-program [name="tool_patterns"]))

    view |> typed_form("form#add-program", %{"talk" => "mcp"}) |> render_change()

    view
    |> typed_form("form#add-program", %{
      "name" => "fetch",
      "talk" => "mcp",
      "command" => "npx -y @modelcontextprotocol/server-fetch",
      "console" => "true",
      "tool_patterns" => "fetch",
      "timeout_ms" => "60000"
    })
    |> render_submit()

    answered(view)
    confirm!(view, user, athanor, "programs.create")

    assert {:ok, row} = Arca.ProgramStorage.get(ctx(athanor), "fetch")

    assert {row.talk, row.console, row.tool_patterns, row.timeout_ms} ==
             {"mcp", true, ["fetch"], 60_000}
  end

  test "the program form adds a kept brain program with its bounds once its definition is " <>
         "confirmed",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    add_form!(view, "own-program")

    # The programs Aqua runs on are the Program field's: the blank form
    # sends no one to Aqua's setup.
    refute has_element?(view, ~s|form#add-program a[href*="/aqua"]|)
    refute render(view) =~ "install from Aqua's setup"

    # A program's folder is its own: no other program's is offered.
    refute has_element?(view, ~s(form#add-program [name="login_entry"]))
    refute has_element?(view, ~s(form#add-program [name="backend"]))
    # No program is given a memory number: CYFR bounds every one alike.
    refute has_element?(view, ~s(form#add-program [name="memory_mib"]))

    # A limit is a kept folder's alone: it is asked once the folder is kept.
    refute has_element?(view, ~s(form#add-program input[name="disk_mib"]))
    view |> typed_form("form#add-program", %{"home" => "kept"}) |> render_change()

    assert has_element?(
             view,
             ~s(form#add-program label[for="program-disk"]),
             "Storage limit (MiB)"
           )

    view
    |> typed_form("form#add-program", %{
      "name" => "claude",
      "command" => "npx -y @anthropic-ai/claude-code",
      "talk" => "brain",
      "home" => "kept",
      "disk_mib" => "2048"
    })
    |> render_submit()

    answered(view)

    # Nothing is made before the person confirms the whole definition.
    assert {:error, :not_found} = Arca.ProgramStorage.get(ctx(athanor), "claude")

    assert %{
             "operation" => "programs.create",
             "resource" => "claude",
             "details" =>
               %{
                 "command" => "npx -y @anthropic-ai/claude-code",
                 "folder" => "a folder of its own on this CYFR, made now",
                 "hosts" => "every public host",
                 "home_max_bytes" => "2.0 GB (2048 MiB)"
               } = details
           } = asked(user, athanor, "programs.create")

    refute Map.has_key?(details, "memory_bytes")
    refute Map.has_key?(details, "talk")
    refute Map.has_key?(details, "environment")

    assert has_element?(view, ~s([data-test="confirmation"]))
    confirm!(view, user, athanor, "programs.create")

    assert {:ok, row} = Arca.ProgramStorage.get(ctx(athanor), "claude")
    assert row.talk == "brain"
    assert row.home == "kept"
    refute Map.has_key?(row, :memory_bytes)
    assert row.home_max_bytes == 2048 * 1_048_576
    assert {:ok, []} = Arca.VaultStorage.list(ctx(athanor))

    # It was asked once; added from the form, it opens nothing by itself.
    assert open_confirmations(user, athanor) == []
    refute_received {:session, "open", _message, _fields}
    refute has_element?(view, ~s([data-test="terminal"]))

    # Its details show the bounds a row sets, and no memory one.
    settings!(view, "claude")
    assert has_element?(view, ~s([data-test="program-settings"]), "Storage limit")
    refute render(view) =~ "Disk bound"
    refute has_element?(view, ~s([data-test="program-settings"]), "Memory")
  end

  describe "what a person meets" do
    test "one sentence under the title says what the page is for", %{conn: conn, athanor: athanor} do
      {view, _html} = mount_athanor(conn, "/programs", athanor)

      assert has_element?(
               view,
               "#programs-page [data-explain]",
               "What your crew members run and the terminals you open"
             )
    end

    test "with no program, what can be added stands in the list's place: no empty box, no button to open it, no focus taken",
         %{conn: conn, athanor: athanor} do
      {view, html} = mount_athanor(conn, "/programs", athanor)
      render(view)

      assert has_element?(view, "#add-a-program section[aria-label=\"Add a program\"]")
      assert has_element?(view, ~s(#add-a-program [data-test="known-program"]))
      assert has_element?(view, ~s(#add-a-program button[data-test="own-program"]), "Set up")
      refute render(view) =~ "No programs yet"
      refute html =~ "No programs yet"
      refute has_element?(view, "table#programs")
      refute has_element?(view, ~s(button[data-test="add-a-program"]))
      refute has_element?(view, "#add-a-program[phx-mounted]")

      # The form for a command of one's own opens in it, and closes back to it.
      view |> element(~s(button[data-test="own-program"])) |> render_click()
      assert has_element?(view, "#add-a-program form#add-program")
      # Open, the form has the one Cancel, beside Add program.
      refute has_element?(view, ~s(button[data-test="own-program"]))
      view |> element(~s(form#add-program [data-test="form-cancel"])) |> render_click()
      refute has_element?(view, "form#add-program")
      assert has_element?(view, ~s(#add-a-program [data-test="known-program"]))
    end

    test "with a program, Add a program opens what can be added above the list",
         %{conn: conn, athanor: athanor} do
      driven_row!(athanor, "fetch")
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      render(view)

      refute has_element?(view, "#add-a-program")
      assert has_element?(view, ~s(button[data-test="add-a-program"]), "Add a program")
      view |> element(~s(button[data-test="add-a-program"])) |> render_click()

      html = render(view)
      {added, _} = :binary.match(html, ~s(id="add-a-program"))
      {listed, _} = :binary.match(html, ~s(id="programs"))
      assert added < listed
      assert has_element?(view, ~s(#add-a-program[phx-mounted*="focus_first"]))
      # Open, the header shows no button: the list has its own Close.
      refute has_element?(view, ~s(button[data-test="add-a-program"]))
      assert has_element?(view, ~s(#add-a-program button[data-test="add-close"]), "Close")
      view |> element(~s(#add-a-program button[data-test="add-close"])) |> render_click()
      refute has_element?(view, "#add-a-program")
      assert has_element?(view, ~s(button[data-test="add-a-program"]), "Add a program")
    end

    test "an open form has one Cancel beside its solid button: the form for a command of one's own, and a row's Edit",
         %{conn: conn, athanor: athanor} do
      driven_row!(athanor, "fetch")
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      render(view)

      buttons = fn selector ->
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(selector)
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
      end

      add_form!(view, "own-program")
      assert buttons.("form#add-program button") == ["Add program", "Cancel"]
      # The list's Close is the list's own; the header shows no button.
      assert buttons.(~s(#add-a-program button[phx-click="toggle_add"])) == ["Close"]
      refute has_element?(view, ~s(button[data-test="add-a-program"]))

      view |> element(~s(form#add-program [data-test="form-cancel"])) |> render_click()
      refute has_element?(view, "form#add-program")
      assert has_element?(view, ~s(#add-a-program button[data-test="own-program"]), "Set up")

      # A row's Edit: Save program and one Cancel, which closes it and sends nothing.
      view |> element(~s(#add-a-program button[data-test="add-close"])) |> render_click()
      settings!(view, "fetch")
      view |> element(~s(button[data-test="edit"])) |> render_click()
      assert buttons.("form[id^=edit-program-] button") == ["Save program", "Cancel"]
      refute has_element?(view, "#add-a-program")

      view |> element(~s(form[id^=edit-program-] [data-test="form-cancel"])) |> render_click()
      refute has_element?(view, "form[id^=edit-program-]")
      refute has_element?(view, "#add-a-program")
      refute_receive {:control, _op, _message, _fields}, 100
    end

    test "every button is in sentence case" do
      page = File.read!(Path.expand("../../../lib/prism_web/live/programs_live.ex", __DIR__))

      labels =
        for [_, label] <- Regex.scan(~r{<\.button[^>]*>\s*([A-Z][^<{]*?)\s*</\.button>}s, page),
            do: label

      assert "Add a program" in labels
      for label <- labels, do: refute(label =~ ~r/\s[A-Z][a-z]/, label)
    end

    test "the form for a command of one's own speaks a person's words",
         %{conn: conn, athanor: athanor} do
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      add_form!(view, "own-program")
      form = view |> element("form#add-program") |> render()

      refute form =~ "backends service"
      refute form =~ "brain:"
      refute form =~ "Disk bound"
      refute form =~ "How CYFR talks to it"

      assert has_element?(
               view,
               ~s(form#add-program [data-test="own-intro"]),
               "A command CYFR runs for you"
             )

      assert has_element?(view, ~s(form#add-program label[for="program-talk"]), "How it is used")

      options =
        form
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(select[name="talk"] option))
        |> Enum.map(&{hd(LazyHTML.attribute(&1, "value")), String.trim(LazyHTML.text(&1))})

      assert options == [
               {"mcp", "Tools for Aqua (an MCP server), named <name>:<tool>"},
               {"terminal", "A terminal you open"},
               {"brain", "An assistant a crew member runs, such as a coding harness"},
               {"browser", "Aqua's browser"}
             ]

      assert has_element?(
               view,
               ~s(form#add-program label[for="program-env"]),
               "Settings it is given"
             )

      # Hosts says, once, where a program is kept from a host.
      assert has_element?(
               view,
               ~s(form#add-program [data-test="hosts-help"]),
               "List public hosts by name, separated by commas, or leave this blank to allow all public hosts."
             )

      # What few change is folded, and is still the form's.
      assert has_element?(
               view,
               ~s|form#add-program details#program-advanced:not([open]) summary|,
               "Advanced"
             )

      assert has_element?(
               view,
               ~s(form#add-program details#program-advanced [name="tool_patterns"])
             )

      view |> typed_form("form#add-program", %{"talk" => "terminal"}) |> render_change()
      refute has_element?(view, "form#add-program details#program-advanced")
    end

    test "the form sends what it sent: the same fields by the same names make the same program",
         %{conn: conn, athanor: athanor, user: user} do
      controller!()
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      add_form!(view, "own-program")

      sent = %{
        "command" => "npx -y @modelcontextprotocol/server-fetch",
        "talk" => "mcp",
        "home" => "kept",
        "disk_mib" => "64",
        "hosts" => "api.example.com, files.example.com",
        "env" => "LOG_LEVEL=debug",
        "console" => "true",
        "tool_patterns" => "fetch\nissues.*",
        "timeout_ms" => "45000"
      }

      # As the form stood before: every field in one submission.
      {env, beside} = Map.split(sent, ["env"])
      typed_submit(view, "add_program", Map.put(beside, "name", "before"), env)
      answered(view)
      confirm!(view, user, athanor, "programs.create")

      # As it stands now: the storage limit asked once the folder is kept,
      # the reach under Advanced.
      add_form!(view, "own-program")
      view |> typed_form("form#add-program", %{"home" => "kept"}) |> render_change()
      view |> typed_form("form#add-program", Map.put(sent, "name", "now")) |> render_submit()
      answered(view)
      confirm!(view, user, athanor, "programs.create")

      {:ok, before} = Arca.ProgramStorage.get(ctx(athanor), "before")
      {:ok, now} = Arca.ProgramStorage.get(ctx(athanor), "now")
      same = ~w(talk command home home_max_bytes hosts env console tool_patterns timeout_ms)a

      assert Map.take(now, same) == Map.take(before, same)

      assert {now.talk, now.home, now.home_max_bytes, Jason.decode!(now.hosts), now.console,
              now.tool_patterns, now.timeout_ms} ==
               {"mcp", "kept", 64 * 1_048_576, ["api.example.com", "files.example.com"], true,
                ["fetch", "issues.*"], 45_000}
    end

    test "a row's memory figure leads to Settings › Memory for an administrator alone",
         %{conn: conn, athanor: athanor, user: user} do
      driven_row!(athanor, "fetch")
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      render(view)
      assert has_element?(view, ~s(tr[data-name="fetch"] [data-test="memory-used"]))
      refute has_element?(view, ~s([data-test="memory-link"]))

      {:ok, _} = Sanctum.TestContext.ensure_platform(user.user_id)
      {admin, _html} = mount_athanor(conn, "/programs", athanor)
      render(admin)

      assert has_element?(
               admin,
               ~s(tr[data-name="fetch"] [data-test="memory-used"] a[data-test="memory-link"][href$="/settings/memory"])
             )
    end
  end

  test "Aqua's browser is added from its own definition, prefilled, and confirmed as any program is",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    {view, _html} = mount_athanor(conn, "/programs?add=browser&from=aqua", athanor)
    render(view)

    assert has_element?(view, ~s([data-test="add-browser"]), "asks you to confirm the program")
    assert has_element?(view, ~s(form#add-program input[name="name"][value="aqua-browser"]))
    assert has_element?(view, ~s(form#add-program input[name="command"][value="cyfr-browser"]))
    refute has_element?(view, ~s(form#add-program [name="memory_mib"]))
    assert has_element?(view, ~s(form#add-program input[name="disk_mib"][value="2048"]))

    view |> typed_form("form#add-program", %{}) |> render_submit()
    answered(view)

    assert %{
             "details" =>
               %{
                 "command" => "cyfr-browser",
                 "folder" => "a folder of its own on this CYFR, made now",
                 "hosts" => "every public host",
                 "home_max_bytes" => "2.0 GB (2048 MiB)"
               } = details
           } = asked(user, athanor, "programs.create")

    refute Map.has_key?(details, "memory_bytes")

    confirm!(view, user, athanor, "programs.create")

    assert {:ok, row} = Arca.ProgramStorage.get(ctx(athanor), "aqua-browser")
    assert Opus.Programs.Definition.browser?(row)
    # Its folder holds the profile; the Chromium it runs is the image's.
    assert row.home_max_bytes == 2 * 1024 * 1_048_576
    assert open_confirmations(user, athanor) == []
    refute_received {:session, "open", _message, _fields}
  end

  # The Aqua page's Add it lands on the browser's prepared form, with focus
  # in it rather than on the first program's Set up, and the form says what
  # it adds in a person's words, its definition carried, not typed.
  test "Add it for Aqua's browser lands focused on its form, which asks for no developer field",
       %{conn: conn, athanor: athanor} do
    controller!()
    {view, _html} = mount_athanor(conn, "/programs?add=browser&from=aqua", athanor)
    render(view)

    [mounted] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#add-a-program")
      |> LazyHTML.attribute("phx-mounted")

    # Focus goes to the first control of the browser's form, which is there
    # and whose first control is its one button.
    assert [["focus_first", %{"to" => "#add-program"}]] = Jason.decode!(mounted)
    assert has_element?(view, "#add-a-program form#add-program")

    assert view
           |> element("form#add-program")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(~s{button, input:not([type="hidden"]), select, textarea, a[href]})
           |> Enum.flat_map(&LazyHTML.tag/1)
           |> Enum.take(1) == ["button"]

    form = view |> element("form#add-program") |> render()
    refute form =~ "github"
    refute form =~ "npx"

    assert form
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(~s{input:not([type="hidden"]), select, textarea})
           |> Enum.count() == 0

    assert has_element?(view, ~s(form#add-program button[type="submit"]), "Add Aqua's browser")
  end

  test "Aqua's second browser is added as the first is, under its own name and in a folder of its own",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    {view, _html} = mount_athanor(conn, "/programs?add=browser-apart&from=aqua", athanor)
    render(view)

    assert has_element?(view, ~s([data-test="add-browser-apart"]), "none of your sign-ins")
    refute has_element?(view, ~s([data-test="add-browser"]))
    assert has_element?(view, ~s(form#add-program input[name="name"][value="aqua-browser-apart"]))
    assert has_element?(view, ~s(form#add-program input[name="command"][value="cyfr-browser"]))

    view |> typed_form("form#add-program", %{}) |> render_submit()
    answered(view)

    assert %{
             "details" => %{
               "command" => "cyfr-browser",
               "folder" => "a folder of its own on this CYFR, made now"
             }
           } =
             asked(user, athanor, "programs.create")

    confirm!(view, user, athanor, "programs.create")

    assert {:ok, row} = Arca.ProgramStorage.get(ctx(athanor), "aqua-browser-apart")
    assert Opus.Programs.Definition.browser?(row)
    assert {:ok, %{id: id}} = Opus.Browser.row(Arca.Test.SuiteBoot.instance(), athanor.id, :apart)
    assert id == row.id
    assert {:error, :not_added} = Opus.Browser.row(Arca.Test.SuiteBoot.instance(), athanor.id)
  end

  # Removing a program CYFR speaks MCP to says what becomes of its tools
  # Aqua may use: they stay listed there until switched off.
  test "Remove of an MCP program says its tools switched on in Aqua stay listed until switched off",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()

    {:ok, _row} =
      Arca.ProgramStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "gh",
        talk: "mcp",
        enabled: false,
        home: "scratch",
        command: "gh mcp",
        env: %{}
      })

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "gh")
    view |> element(~s([data-test="remove-program"])) |> render_click()
    answered(view)

    assert %{"details" => %{"consequences" => consequences}} =
             asked(user, athanor, "programs.delete")

    assert consequences ==
             "its sessions; its tools: those switched on in Aqua stay listed there as no " <>
               "longer here until you switch them off"
  end

  # A removal is asked through the confirmation, which says what goes with
  # the program before it is given: the owner's preview lists it, from the
  # row it removes, and the card draws it as it draws every detail.
  test "Remove asks before a program goes, saying its folder goes with it",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    _row = driven_row!(athanor)
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "claude")
    view |> element(~s([data-test="remove-program"])) |> render_click()
    assert ask_card(view) == nil
    answered(view)

    assert {:ok, _} = Arca.ProgramStorage.get(ctx(athanor), "claude")

    assert %{"details" => details} = asked(user, athanor, "programs.delete")

    assert details == %{
             "consequences" => "its sessions, and its folder with everything kept there"
           }

    facts =
      view
      |> element(~s(#system-layer [data-test="confirmation-facts"]))
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.split()
      |> Enum.join(" ")

    assert facts =~ "What goes"
    assert facts =~ "its sessions, and its folder with everything kept there"
    refute has_element?(view, ~s([data-test="confirmation-consequence"]))

    confirm!(view, user, athanor, "programs.delete")

    assert {:error, :not_found} = Arca.ProgramStorage.get(ctx(athanor), "claude")
    assert said(view, "info") == "'claude' removed."
  end

  test "a program whose stored hosts do not read is saved again from Edit, then removed",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    row = driven_row!(athanor)
    {:ok, _} = Arca.ProgramStorage.update(ctx(athanor), "claude", %{hosts: "not a list"})
    {:ok, broken} = Arca.ProgramStorage.get(ctx(athanor), "claude")
    assert {:error, _unread} = Sanctum.ToolServerDigest.recorded(broken)

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "claude")
    view |> element(~s(button[data-test="edit"])) |> render_click()

    # The edit opens in the row's Settings, and the header offers no Add a
    # program beside it.
    assert has_element?(view, ~s(tr form[id^=edit-program-]))
    refute has_element?(view, ~s(button[data-test="add-a-program"]))

    # The person types the hosts again and saves; it reaches more than a
    # list that does not read, so it is asked.
    view
    |> typed_form("form[id^=edit-program-]", %{
      "command" => "npx -y @anthropic-ai/claude",
      "home" => "kept",
      "hosts" => "api.anthropic.com"
    })
    |> render_submit()

    answered(view)

    assert %{"details" => %{"hosts" => ["api.anthropic.com"]}} =
             asked(user, athanor, "programs.update")

    confirm!(view, user, athanor, "programs.update")
    assert said(view, "info") =~ "'claude' saved"

    assert {:ok, saved} = Arca.ProgramStorage.get(ctx(athanor), "claude")
    assert {saved.id, saved.hosts} == {row.id, ~s(["api.anthropic.com"])}
    assert {:ok, _record} = Sanctum.ToolServerDigest.recorded(saved)

    # Whole again, it is removed once its removal is confirmed.
    view |> element(~s([data-test="remove-program"])) |> render_click()
    answered(view)
    confirm!(view, user, athanor, "programs.delete")
    assert {:error, :not_found} = Arca.ProgramStorage.get(ctx(athanor), "claude")
  end

  test "a program's hosts are set in its form, shown on its row and changed there",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    add_form!(view, "own-program")

    # The form says what the list admits, a shared address among it.
    assert has_element?(view, ~s([data-test="hosts-help"]), "leave this blank to allow all")

    view
    |> typed_form("form#add-program", %{
      "name" => "fetch",
      "command" => "npx -y @modelcontextprotocol/server-fetch",
      "home" => "scratch",
      "hosts" => "api.example.com, registry.npmjs.org"
    })
    |> render_submit()

    answered(view)
    confirm!(view, user, athanor, "programs.create")

    assert {:ok, row} = Arca.ProgramStorage.get(ctx(athanor), "fetch")
    assert Jason.decode!(row.hosts) == ["api.example.com", "registry.npmjs.org"]

    settings!(view, "fetch")

    assert has_element?(
             view,
             ~s([data-test="program-hosts"]),
             "api.example.com, registry.npmjs.org"
           )

    # Fewer hosts are a change to the definition, confirmed as any is.
    view |> form("form#hosts-fetch", %{"hosts" => "api.example.com"}) |> render_submit()
    answered(view)

    assert %{"details" => %{"hosts" => ["api.example.com"]}} =
             asked(user, athanor, "programs.update")

    confirm!(view, user, athanor, "programs.update")
    assert open_confirmations(user, athanor) == []
    assert {:ok, row} = Arca.ProgramStorage.get(ctx(athanor), "fetch")
    assert Jason.decode!(row.hosts) == ["api.example.com"]

    view |> form("form#hosts-fetch", %{"hosts" => "*.example.com"}) |> render_submit()
    answered(view)
    assert said(view, "error") =~ ~s(failed: "*.example.com" is not an exact, lowercase hostname)

    assert {:ok, %{hosts: ~s(["api.example.com"])}} =
             Arca.ProgramStorage.get(ctx(athanor), "fetch")

    # Every public host reaches more: it is asked, and saved once confirmed.
    view |> form("form#hosts-fetch", %{"hosts" => ""}) |> render_submit()
    answered(view)

    assert {:ok, %{hosts: ~s(["api.example.com"])}} =
             Arca.ProgramStorage.get(ctx(athanor), "fetch")

    confirm!(view, user, athanor, "programs.update")
    assert {:ok, %{hosts: nil}} = Arca.ProgramStorage.get(ctx(athanor), "fetch")
    assert has_element?(view, ~s([data-test="program-hosts"]), "every public host")
  end

  test "the list says each program's talk and lists no connection, and its Settings its folder",
       %{conn: conn, athanor: athanor} do
    driven_row!(athanor)

    {:ok, _} =
      Arca.ConnectionStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "webby",
        url: "https://127.0.0.1:9/mcp",
        enabled: false
      })

    {view, _html} = mount_athanor(conn, "/programs", athanor)

    assert has_element?(view, ~s(tr[data-name="claude"] [data-test="talk"]), "terminal")
    refute has_element?(view, ~s(tr[data-name="webby"]))

    # Its Settings say its folder, and what a person reads names a folder,
    # never a home.
    settings!(view, "claude")

    assert has_element?(
             view,
             ~s(tr[data-settings="claude"] [data-test="program-folder"]),
             "kept between runs"
           )

    assert has_element?(view, ~s(tr[data-settings="claude"] dt), "Folder")
    refute has_element?(view, ~s(tr[data-settings="claude"] dt), "Home")
  end

  test "Edit replaces a program's whole definition at the epoch it was read at and keeps its folder",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    row = driven_row!(athanor)
    {view, _html} = mount_athanor(conn, "/programs", athanor)

    settings!(view, "claude")
    view |> element(~s(button[data-test="edit"])) |> render_click()

    # The form holds the definition as stored, the name fixed.
    assert has_element?(view, ~s([data-test="editing"]), "Its folder is kept")
    assert has_element?(view, ~s(form[id^=edit-program-] input[name="name"][disabled]))

    assert has_element?(
             view,
             ~s(form[id^=edit-program-] input[name="command"][value="npx -y @anthropic-ai/claude"])
           )

    # Its talk is shown as it was added, and no edit sends it.
    assert has_element?(
             view,
             ~s(form[id^=edit-program-] select[name="talk"][disabled] option[value="terminal"][selected])
           )

    assert has_element?(
             view,
             ~s(form[id^=edit-program-] select[name="home"] option[value="kept"][selected])
           )

    view
    |> typed_form("form[id^=edit-program-]", %{
      "command" => "npx -y @anthropic-ai/claude-code@2.1.400",
      "home" => "kept"
    })
    |> render_submit()

    answered(view)

    # Another command reaches more: it is saved once confirmed.
    assert %{"details" => %{"command" => "npx -y @anthropic-ai/claude-code@2.1.400"}} =
             asked(user, athanor, "programs.update")

    confirm!(view, user, athanor, "programs.update")

    assert said(view, "info") =~ "'claude' saved"
    refute has_element?(view, "form[id^=edit-program-]")

    assert {:ok, saved} = Arca.ProgramStorage.get(ctx(athanor), "claude")
    assert saved.id == row.id
    assert saved.epoch == row.epoch + 1
    assert {saved.talk, saved.home} == {"terminal", "kept"}

    # An edit keeps the timeout get answered, the default.
    assert {saved.command, saved.env, saved.timeout_ms} ==
             {"npx -y @anthropic-ai/claude-code@2.1.400", %{}, 30_000}

    # The folder is the row's, untouched: no reset or retire sent.
    refute_received {:control, "home", _home, _fields}
  end

  # Every change to a program's definition is confirmed, a narrower one
  # too; no grant asks again, so its confirmation says nothing beyond it.
  test "an Edit that only narrows is confirmed, with no consequence said, and a stale " <>
         "epoch is refused in the form",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()

    {:ok, row} =
      Arca.ProgramStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "gh",
        talk: "mcp",
        enabled: false,
        home: "kept",
        home_max_bytes: 2_147_483_648,
        command: "gh mcp",
        env: %{}
      })

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "gh")
    view |> element(~s(button[data-test="edit"])) |> render_click()

    view |> typed_form("form[id^=edit-program-]", %{"disk_mib" => "1024"}) |> render_submit()
    answered(view)

    assert %{"details" => %{"home_max_bytes" => "1.0 GB (1024 MiB)"} = details} =
             asked(user, athanor, "programs.update")

    refute Map.has_key?(details, "grants_asking_again")
    refute has_element?(view, ~s(#system-layer [data-test="confirmation-facts"]), "What goes")

    assert has_element?(
             view,
             ~s(#system-layer [data-test="confirmation-facts"] bdi),
             "Folder size limit"
           )

    # Its details read in the order its operation declares, as they do on
    # the device's window and the account pages.
    labels =
      view
      |> element(~s(#system-layer [data-test="prompt-details"]))
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("dt")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert labels == [
             "Command",
             "Hosts it may reach",
             "Tools it may offer",
             "Keeps its files in",
             "Folder size limit"
           ]

    assert {:ok, ^row} = Arca.ProgramStorage.get(ctx(athanor), "gh")

    confirm!(view, user, athanor, "programs.update")
    assert open_confirmations(user, athanor) == []
    assert {:ok, saved} = Arca.ProgramStorage.get(ctx(athanor), "gh")
    assert {saved.id, saved.home, saved.home_max_bytes} == {row.id, "kept", 1_073_741_824}

    # An edit opened before another change is refused, and changes nothing.
    view |> element(~s(button[data-test="edit"])) |> render_click()
    {:ok, _} = Arca.ProgramStorage.update(ctx(athanor), "gh", %{enabled: false})

    view |> typed_form("form[id^=edit-program-]", %{"disk_mib" => "512"}) |> render_submit()

    html = answered(view)
    assert html =~ "Failed to save:"
    assert html =~ "changed since epoch"
    assert {:ok, %{home_max_bytes: 1_073_741_824}} = Arca.ProgramStorage.get(ctx(athanor), "gh")
  end

  test "a disabled program's details read as stopped: no program running, no tools",
       %{conn: conn, athanor: athanor} do
    controller!()

    {:ok, row} =
      Arca.ProgramStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "github",
        talk: "mcp",
        command: "npx -y github",
        env: %{}
      })

    on_exit(fn ->
      Opus.Programs.Mcp.stop(
        Arca.Test.SuiteBoot.instance(),
        "github",
        athanor.id
      )
    end)

    # Connected first, so the row opens on a program the service runs.
    internal =
      Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(),
        athanor_id: athanor.id,
        scope: :athanor,
        via: :system
      )

    assert {:ok, [_tool]} = Opus.Programs.Mcp.ensure_started(row, internal)

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "github")

    assert has_element?(view, ~s([data-test="program-status"]))
    assert render(view) =~ "Discovered Tools (1)"

    view |> element("button", "Disable") |> render_click()
    answered(view)

    refute has_element?(view, ~s([data-test="program-status"]))
    refute render(view) =~ "Discovered Tools"
    assert has_element?(view, ~s(tr[data-name="github"] [data-test="status"]), "disabled")
    refute has_element?(view, ~s(tr[data-name="github"] [data-test="status"]), "stopped")
    assert has_element?(view, "button", "Enable")
  end

  test "the list says a connected program starts when used while nothing of it holds memory",
       %{conn: conn, athanor: athanor} do
    controller!()

    {:ok, row} =
      Arca.ProgramStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "github",
        talk: "mcp",
        command: "npx -y github",
        env: %{}
      })

    on_exit(fn ->
      Opus.Programs.Mcp.stop(
        Arca.Test.SuiteBoot.instance(),
        "github",
        athanor.id
      )
    end)

    internal =
      Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(),
        athanor_id: athanor.id,
        scope: :athanor,
        via: :system
      )

    assert {:ok, [_tool]} = Opus.Programs.Mcp.ensure_started(row, internal)

    assert %{status: :ready} =
             Opus.Programs.Mcp.status(Arca.Test.SuiteBoot.instance(), "github", athanor.id)

    {view, _html} = mount_athanor(conn, "/programs", athanor)
    status = view |> element(~s(tr[data-name="github"] [data-test="status"])) |> render()

    assert status =~ "starts when used"
    refute status =~ "ready"
  end

  test "a disabled program a person runs reads as disabled and offers no Open; its terminal says why it ended",
       %{conn: conn, athanor: athanor, user: user} do
    {_fake, controller} = box!()
    row = driven_row!(athanor)

    {:ok, session} =
      Opus.Programs.start(person(user, athanor), row.id, %{rows: 24, cols: 80, args: []})

    {view, _html} = mount_athanor(conn, "/programs?terminal=#{session}", athanor)
    ready!(view, session)
    settings!(view, "claude")

    assert has_element?(view, ~s([data-test="open-terminal"]))
    refute has_element?(view, ~s(tr[data-name="claude"] [data-test="status"]), "disabled")

    # A terminal of it runs: the row's Disable asks nothing more, ends it
    # and says so, as the owner answered.
    assert disabled!(view, ~s([data-test="toggle-enabled"])) ==
             "Disabled claude: it ended one session."

    assert has_element?(view, ~s(tr[data-name="claude"] [data-test="status"]), "disabled")
    refute has_element?(view, ~s([data-test="open-terminal"]))

    assert view |> element(~s([data-test="open-disabled"])) |> render() =~
             "This program is disabled. Enable it to open a terminal."

    # The controller's next check of its rows ends what the row ran.
    assert eventually(fn ->
             send(controller, :tick)

             has_element?(
               view,
               ~s([data-test="terminal-ended"]),
               "CYFR ended the program. The Programs page shows whether it can be opened again."
             )
           end)
  end

  # The id of the program form's Advanced fold as it is drawn now.
  defp advanced_fold(view) do
    [id] =
      view
      |> element("form#add-program")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(details[id^="program-advanced"]))
      |> LazyHTML.attribute("id")

    id
  end

  # A kept mcp program carrying every field a definition holds, among them
  # what the program form does not show and a bound of no whole MiB.
  defp full_program!(user, athanor) do
    entry!(user, athanor, "gh", %{"hosts" => ["api.github.com"]}, true)

    {:ok, row} =
      Arca.ProgramStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "gh",
        talk: "mcp",
        enabled: false,
        home: "kept",
        home_max_bytes: 16_777_217,
        hosts: Jason.encode!(["api.github.com", "github.com"]),
        command: "gh mcp",
        env: %{"GH_TOKEN" => "vault:gh", "NODE_ENV" => "production"},
        timeout_ms: 60_000,
        tool_patterns: ["search"],
        console: true
      })

    row
  end

  test "an Edit saved with nothing changed writes nothing, for a definition carrying every field",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    before = full_program!(user, athanor)
    {:ok, before} = Arca.ProgramStorage.get(ctx(athanor), before.name)
    {view, _html} = mount_athanor(conn, "/programs", athanor)

    settings!(view, "gh")
    view |> element(~s(button[data-test="edit"])) |> render_click()

    # The bound of no whole MiB is shown exactly.
    assert has_element?(
             view,
             ~s(form[id^=edit-program-] input[name="disk_mib"][value="16777217 bytes"])
           )

    view |> typed_form("form[id^=edit-program-]", %{}) |> render_submit()
    answered(view)

    assert said(view, "info") == "Nothing changed in 'gh'."
    refute has_element?(view, "form[id^=edit-program-]")
    assert {:ok, ^before} = Arca.ProgramStorage.get(ctx(athanor), "gh")
  end

  test "an Edit keeps every field the form does not show, exactly",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    before = full_program!(user, athanor)
    {view, _html} = mount_athanor(conn, "/programs", athanor)

    settings!(view, "gh")
    view |> element(~s(button[data-test="edit"])) |> render_click()

    view
    |> typed_form("form[id^=edit-program-]", %{"command" => "gh mcp --read-only"})
    |> render_submit()

    answered(view)
    confirm!(view, user, athanor, "programs.update")

    assert {:ok, saved} = Arca.ProgramStorage.get(ctx(athanor), "gh")
    assert saved.epoch == before.epoch + 1

    assert Map.take(saved, [
             :talk,
             :home,
             :home_max_bytes,
             :hosts
           ]) ==
             Map.take(before, [
               :talk,
               :home,
               :home_max_bytes,
               :hosts
             ])

    assert Map.take(saved, [:command, :env, :timeout_ms, :tool_patterns, :console]) == %{
             command: "gh mcp --read-only",
             env: %{"GH_TOKEN" => "vault:gh", "NODE_ENV" => "production"},
             timeout_ms: 60_000,
             tool_patterns: ["search"],
             console: true
           }
  end

  test "an Edit sends back an empty tool filter left as shown as empty",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    row = full_program!(user, athanor)
    {:ok, _} = Arca.ProgramStorage.update(ctx(athanor), row.name, %{tool_patterns: []})
    {view, _html} = mount_athanor(conn, "/programs", athanor)

    settings!(view, "gh")
    view |> element(~s(button[data-test="edit"])) |> render_click()
    # A shorter timeout reaches no further: it is saved unasked.
    view |> typed_form("form[id^=edit-program-]", %{"timeout_ms" => "1234"}) |> render_submit()
    answered(view)

    assert {:ok, %{timeout_ms: 1234, tool_patterns: []}} =
             Arca.ProgramStorage.get(ctx(athanor), "gh")
  end

  test "an Edit draws and sends the reach fields by the stored talk, whatever the form changes",
       %{conn: conn, athanor: athanor} do
    controller!()
    row = driven_row!(athanor)
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, row.name)
    view |> element(~s(button[data-test="edit"])) |> render_click()
    refute has_element?(view, "form[id^=edit-program-] [data-test=reach]")

    # A change event naming another talk, as a stale form sends one.
    render_change(view, "fill_program", %{"talk" => "mcp"})
    refute has_element?(view, "form[id^=edit-program-] [data-test=reach]")

    # The form as it stands, with a filter the stale form would send: none
    # reaches the definition, so nothing changed.
    view
    |> element("form[id^=edit-program-]")
    |> render_submit(%{"tool_patterns" => "only.this", "timeout_ms" => "1234"})

    answered(view)
    assert said(view, "info") == "Nothing changed in 'claude'."

    assert {:ok, %{talk: "terminal", tool_patterns: nil, timeout_ms: nil}} =
             Arca.ProgramStorage.get(ctx(athanor), row.name)
  end

  describe "memory in use now" do
    @mib 1_048_576
    @boot String.duplicate("e", 32)

    # A page of the record as the poller stores it, under the CYFR's
    # claim, for one endpoint.
    defp recorded!(counters, names \\ %{}, endpoint \\ "wrk_page") do
      {:ok, claim} =
        Arca.JobClaims.claim(
          Arca.Test.SuiteBoot.instance(),
          "memory",
          Arca.JobClaims.instance_key(),
          "boot_page",
          60_000
        )

      report = %{
        boot: @boot,
        budget: 8_000 * @mib,
        work: 4_800 * @mib,
        floor: Prima.LocusPool.floor_bytes(),
        used: 1_000 * @mib,
        wall: :given,
        counters: counters,
        next: nil
      }

      {:ok, rows} =
        Arca.MemoryRecord.endpoints(
          Prima.Actor.system(Arca.Test.SuiteBoot.instance()),
          Prima.LocusPool.fresh_ms()
        )

      after_rev =
        case Enum.find(rows, &(&1.endpoint == endpoint)) do
          %{after: after_rev} -> after_rev
          nil -> 0
        end

      {:ok, _stored} =
        Arca.MemoryRecord.store(
          Arca.Test.SuiteBoot.instance(),
          claim,
          :none,
          endpoint,
          after_rev,
          report,
          names,
          90
        )

      :ok
    end

    # The memory panel's rows as a person reads them, each its label and its
    # size: how full the machine is, each holder, then everyone else's.
    defp memory_rows(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(
        ~s([data-test="memory-in-use"], [data-test="memory-holder"], [data-test="memory-others"])
      )
      |> Enum.map(fn row ->
        row |> LazyHTML.query("span") |> Enum.take(2) |> Enum.map_join(" ", &LazyHTML.text/1)
      end)
    end

    defp held(rev, athanor, kind, subject, mib) do
      %{
        rev: rev,
        day: Date.utc_today(),
        athanor: athanor.id,
        kind: kind,
        subject: subject,
        bytes: mib * @mib,
        mib_ms: 0,
        measured_ms: 0,
        cpu_ms: 0,
        peak_bytes: mib * @mib,
        cap: 0,
        machine: 0,
        either: 0
      }
    end

    # Another person with a program of their own, signed in apart.
    defp other_person! do
      other = test_user()
      _conn = log_in_user(build_conn(), other)
      athanor = seated_athanor()
      {athanor, driven_row!(athanor, "their-secret-tool")}
    end

    test "names the person's own holders with the controls they have, and everyone else's as one sum",
         %{conn: conn, athanor: athanor, user: user} do
      _fake = controller!()
      row = driven_row!(athanor)

      {:ok, session} =
        Opus.Programs.start(person(user, athanor), row.id, %{rows: 24, cols: 80, args: []})

      {theirs, their_row} = other_person!()

      recorded!(
        [
          held(1, athanor, "program", row.id, 300),
          held(2, athanor, "run", nil, 40),
          held(3, theirs, "program", their_row.id, 500)
        ],
        %{
          {athanor.id, row.id} => %{name: "claude", shown: "program"},
          {theirs.id, their_row.id} => %{name: "their-secret-tool", shown: "program"}
        }
      )

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      panel = view |> element(~s([data-test="memory"])) |> render()

      assert panel =~ "Memory in use now"

      assert memory_rows(view) == [
               "In use: 1000.0 MB / 4.7 GB",
               "claude 300.0 MB",
               "A run 40.0 MB",
               "Others 500.0 MB"
             ]

      refute panel =~ "their-secret-tool"
      refute panel =~ "Machine "
      PrismWeb.Vocabulary.refute_vocabulary(panel)

      # The run has no control; the program has its row's Disable and its
      # session's Close.
      assert has_element?(view, ~s([data-test="memory-disable"][phx-value-name="claude"]))
      assert panel |> String.split(~s(data-test="memory-disable")) |> length() == 2
      assert panel |> String.split(~s(data-test="memory-close")) |> length() == 2

      view
      |> element(~s([data-test="memory-close"][phx-value-session="#{session}"]))
      |> render_click()

      assert_receive {:session, "close", _message, _fields}, 2_000
    end

    test "three terminals of one program are a line each, told apart by their start, with no size of their own",
         %{conn: conn, athanor: athanor, user: user} do
      _fake = controller!()
      row = driven_row!(athanor)
      me = person(user, athanor)

      for _n <- 1..3,
          do: {:ok, _session} = Opus.Programs.start(me, row.id, %{rows: 24, cols: 80, args: []})

      {:ok, [first, second, third] = running} = Opus.Programs.running(me)

      recorded!([held(1, athanor, "terminal", row.id, 213)], %{
        {athanor.id, row.id} => %{name: "claude", shown: "program"}
      })

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      panel = view |> element(~s([data-test="memory"])) |> render()

      assert "claude 213.0 MB" in memory_rows(view)
      assert panel =~ "Memory in use now"

      assert view |> element(~s([data-test="memory-terminals"])) |> render() =~
               "All of that is its terminals. CYFR does not measure each one."

      refute panel =~ "terminals use"
      refute panel =~ "The rest is"
      refute panel =~ "Running since"

      # A line each, oldest first, none with a size of its own.
      lines =
        panel
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-test="memory-session"]))
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))

      assert lines ==
               for(s <- running, do: "Terminal #{opened(s.started_at)} Show Close")

      # Each start is the person's own time to the second, which tells the
      # three apart.
      assert panel
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(~s([data-test="memory-session"] time[data-local][data-seconds]))
             |> LazyHTML.attribute("datetime") ==
               Enum.map(running, &DateTime.to_iso8601(&1.started_at))

      for s <- running do
        assert has_element?(
                 view,
                 ~s([data-test="memory-close"][phx-value-session="#{s.session}"])
               )
      end

      # Show brings one into the frame, and its line then says which it is.
      view
      |> element(~s([data-test="memory-show"][phx-value-session="#{second.session}"]))
      |> render_click()

      assert has_element?(view, ~s([data-test="terminal"]))

      shown =
        view
        |> element(~s([data-test="memory-session"]), "shown above")
        |> render()

      assert shown =~ ~s(phx-value-session="#{second.session}")

      refute has_element?(
               view,
               ~s([data-test="memory-show"][phx-value-session="#{second.session}"])
             )

      assert has_element?(
               view,
               ~s([data-test="memory-show"][phx-value-session="#{first.session}"])
             )

      assert has_element?(
               view,
               ~s([data-test="memory-show"][phx-value-session="#{third.session}"])
             )

      # Disable asks nothing and names the sessions it ended.
      assert disabled!(view, ~s([data-test="memory-disable"])) ==
               "Disabled claude: it ended 3 sessions."
    end

    test "a tool with a terminal says which part its terminals are, and no session carries a size",
         %{conn: conn, athanor: athanor, user: user} do
      _fake = controller!()

      {:ok, row} =
        Arca.ProgramStorage.insert(ctx(athanor), %{
          cap: 0,
          name: "everything",
          talk: "mcp",
          command: "npx -y everything",
          env: %{}
        })

      {:ok, session} =
        Opus.Programs.start(person(user, athanor), row.id, %{rows: 24, cols: 80, args: []})

      {:ok, [%{started_at: started_at}]} = Opus.Programs.running(person(user, athanor))

      recorded!(
        [
          held(1, athanor, "program", row.id, 247),
          held(2, athanor, "terminal", row.id, 233)
        ],
        %{{athanor.id, row.id} => %{name: "everything", shown: "tool"}}
      )

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      panel = view |> element(~s([data-test="memory"])) |> render()

      assert "everything 480.0 MB" in memory_rows(view)
      assert panel =~ "Memory in use now"

      assert view |> element(~s([data-test="memory-terminals"])) |> render() =~
               "Its terminals use 233.0 MB of that. CYFR does not measure each one. " <>
                 "The rest is the mcp program itself, which Close does not end."

      # The terminals' size is the program's in the athanor, never this
      # session's: its line is its start and its controls.
      line =
        view
        |> element(~s([data-test="memory-session"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.split()
        |> Enum.join(" ")

      assert line == "Terminal #{opened(started_at)} Show Close"

      assert has_element?(view, ~s([data-test="memory-close"][phx-value-session="#{session}"]))
      refute panel =~ "only Disable"

      assert disabled!(view, ~s([data-test="memory-disable"])) ==
               "Disabled everything: it ended one session."
    end

    test "Disable asks nothing on either button, whether or not the read names the program",
         %{conn: conn, athanor: athanor} do
      _fake = controller!()
      row = driven_row!(athanor)

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      settings!(view, "claude")

      # Nothing of it runs: no line in the panel, and the row's Disable asks
      # nothing: it disables at once. Enabled again, the row stands as it was.
      refute has_element?(view, ~s([data-test="memory-disable"]))
      status = ~s(tr[data-name="claude"] [data-test="status"])
      view |> element(~s([data-test="toggle-enabled"])) |> render_click()
      assert ask_card(view) == nil
      answered(view)
      assert has_element?(view, status, "disabled")
      view |> element(~s([data-test="toggle-enabled"]), "Enable") |> render_click()
      answered(view)
      refute has_element?(view, status, "disabled")

      # The read names it, with a terminal of someone else's in the athanor
      # and none of this person's listed: the panel's Disable asks nothing
      # either, and the terminals' size stays at the program's level.
      recorded!(
        [
          held(1, athanor, "program", row.id, 300),
          held(2, athanor, "terminal", row.id, 50)
        ],
        %{{athanor.id, row.id} => %{name: "claude", shown: "program"}}
      )

      send(view.pid, :memory)

      assert "claude 350.0 MB" in memory_rows(view)

      assert view |> element(~s([data-test="memory-terminals"])) |> render() =~
               "Its terminals use 50.0 MB of that. CYFR does not measure each one. " <>
                 "The rest is the program itself, which Close does not end."

      refute has_element?(view, ~s([data-test="memory-session"]))

      disabled!(view, ~s([data-test="memory-disable"]))
      assert has_element?(view, status, "disabled")
    end

    # A connected mcp program named github: CYFR is ready to call it.
    defp ready_tool!(athanor) do
      {:ok, row} =
        Arca.ProgramStorage.insert(ctx(athanor), %{
          cap: 0,
          name: "github",
          talk: "mcp",
          command: "npx -y github",
          env: %{}
        })

      on_exit(fn ->
        Opus.Programs.Mcp.stop(
          Arca.Test.SuiteBoot.instance(),
          "github",
          athanor.id
        )
      end)

      internal =
        Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(),
          athanor_id: athanor.id,
          scope: :athanor,
          via: :system
        )

      assert {:ok, [_tool]} = Opus.Programs.Mcp.ensure_started(row, internal)
      row
    end

    defp list_status(view),
      do:
        view
        |> element(~s(tr[data-name="github"] [data-test="status"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.trim()

    test "the list says a program runs while the panel names it, and starts when used once it does not",
         %{conn: conn, athanor: athanor} do
      controller!()
      row = ready_tool!(athanor)
      names = %{{athanor.id, row.id} => %{name: "github", shown: "tool"}}

      recorded!([held(1, athanor, "program", row.id, 247)], names)

      {view, _html} = mount_athanor(conn, "/programs", athanor)

      assert "github 247.0 MB" in memory_rows(view)
      assert list_status(view) == "running"

      # The program holds nothing any more: the next read names it no longer.
      recorded!([held(2, athanor, "program", row.id, 0)], names)
      send(view.pid, :memory)

      refute view |> element(~s([data-test="memory"])) |> render() =~ "github uses"
      assert list_status(view) == "starts when used"
    end

    test "a program a person drives says it runs while the panel names it, and nothing otherwise",
         %{conn: conn, athanor: athanor, user: user} do
      _fake = controller!()
      row = driven_row!(athanor)
      names = %{{athanor.id, row.id} => %{name: "claude", shown: "program"}}

      status = fn view ->
        view
        |> element(~s(tr[data-name="claude"] [data-test="status"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.trim()
      end

      {:ok, _session} =
        Opus.Programs.start(person(user, athanor), row.id, %{rows: 24, cols: 80, args: []})

      recorded!([held(1, athanor, "terminal", row.id, 211)], names)

      {view, _html} = mount_athanor(conn, "/programs", athanor)

      assert "claude 211.0 MB" in memory_rows(view)
      assert status.(view) == "running"

      # Its row's own line, opened, says the same word.
      settings!(view, "claude")
      assert has_element?(view, ~s([data-test="program-status"]), "running")

      recorded!([held(2, athanor, "terminal", row.id, 0)], names)
      send(view.pid, :memory)

      refute view |> element(~s([data-test="memory"])) |> render() =~ "claude uses"
      assert status.(view) == "—"
      refute has_element?(view, ~s([data-test="program-status"]), "running")
    end

    test "an open row's line follows the list: its word is the list's, and it counts no sessions",
         %{conn: conn, athanor: athanor} do
      fake = controller!()
      row = ready_tool!(athanor)
      names = %{{athanor.id, row.id} => %{name: "github", shown: "tool"}}

      line = fn view ->
        view
        |> element(~s([data-test="program-status"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.split()
        |> Enum.join(" ")
      end

      recorded!([held(1, athanor, "program", row.id, 247)], names)

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      settings!(view, "github")

      assert list_status(view) == "running"
      assert line.(view) == "program running 0 crashes"

      # The program holds nothing any more, as after the service that ran
      # it stopped and started: the row stays open and is not read again,
      # and its line says what the list says.
      recorded!([held(2, athanor, "program", row.id, 0)], names)
      send(view.pid, :memory)

      assert list_status(view) == "starts when used"
      assert line.(view) == "program starts when used 0 crashes"

      # One crash is a crash.
      Scripted.set(fake, :restarts, 1)
      settings!(view, "github")
      settings!(view, "github")
      assert line.(view) == "program starts when used 1 crash"
    end

    test "Show moves to the terminal, whose heading carries the second its line does",
         %{conn: conn, athanor: athanor, user: user} do
      _fake = controller!()
      row = driven_row!(athanor)
      me = person(user, athanor)

      for _n <- 1..2,
          do: {:ok, _session} = Opus.Programs.start(me, row.id, %{rows: 24, cols: 80, args: []})

      {:ok, [_first, second]} = Opus.Programs.running(me)

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      settings!(view, "claude")

      view
      |> element(~s([data-test="running-show"][phx-value-session="#{second.session}"]))
      |> render_click()

      # The frame stands in the element Show's address ends in, which the
      # browser moves to (the test client drops an address's fragment).
      assert has_element?(view, ~s(#terminal [data-test="terminal"]))

      opened = opened(second.started_at)

      assert has_element?(
               view,
               ~s([data-test="terminal-name"] time[data-local][data-seconds][datetime="#{DateTime.to_iso8601(second.started_at)}"])
             )

      assert view
             |> element(~s([data-test="terminal-name"]))
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.text()
             |> String.split()
             |> Enum.join(" ") ==
               "claude — a terminal CYFR runs in the program's own folder, " <> opened

      assert view
             |> element(~s([data-test="running-session"]), "shown above")
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.text()
             |> String.split()
             |> Enum.join(" ") =~ "Terminal " <> opened
    end

    test "below the table's width a row is its name and kind, its state, its buttons, and who " <>
           "uses it and its memory, each named",
         %{conn: conn, athanor: athanor} do
      _row = driven_row!(athanor)
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      list = view |> element("#programs") |> render() |> LazyHTML.from_fragment()

      shown = fn selector ->
        for cell <- LazyHTML.query(list, selector) do
          {cell |> LazyHTML.text() |> String.split() |> Enum.join(" "),
           cell |> LazyHTML.attribute("class") |> hd() |> String.split() |> Enum.member?("hidden")}
        end
      end

      assert shown.("thead th") == [
               {"Program", false},
               {"Used by", true},
               {"State", false},
               {"Memory", true},
               {"Actions", false}
             ]

      assert shown.(~s(tr[data-name="claude"] td)) == [
               {"claude terminal", false},
               {"—", false},
               {"—", false},
               {"—", false},
               {"Open terminal Settings", false}
             ]

      # With no header above them, who uses it and its memory are named,
      # by the page's style alone, while the page is narrower than the table.
      for {test, name} <- [{"used-by", "Used_by"}, {"memory-used", "Memory"}] do
        class =
          list
          |> LazyHTML.query(~s(tr[data-name="claude"] td[data-test="#{test}"]))
          |> LazyHTML.attribute("class")
          |> hd()
          |> String.split()

        assert "before:content-['#{name}']" in class
        assert "@4xl:before:content-none" in class
      end

      # What is hidden shows again once the page holds the table.
      for selector <- ["thead th", ~s(tr[data-name="claude"] td)],
          cell <- LazyHTML.query(list, selector),
          class = hd(LazyHTML.attribute(cell, "class")),
          class =~ "hidden" do
        assert class =~ "@4xl:table-cell"
      end

      # The kind stands under the name there.
      assert list
             |> LazyHTML.query(~s(tr[data-name="claude"] [data-test="talk"]))
             |> LazyHTML.attribute("class")
             |> hd() =~ "block"
    end

    test "the list says a program starts when used while the service that runs it has not answered",
         %{conn: conn, athanor: athanor} do
      controller!()
      row = ready_tool!(athanor)

      recorded!([held(1, athanor, "program", row.id, 247)], %{
        {athanor.id, row.id} => %{name: "github", shown: "tool"}
      })

      an_hour_ago = DateTime.add(DateTime.utc_now(), -3_600, :second)
      Arca.Repo.update_all(Arca.Schemas.MemoryEndpoint, set: [heard_at: an_hour_ago])

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      panel = view |> element(~s([data-test="memory"])) |> render()

      assert panel =~ "What uses memory cannot be counted right now."
      refute panel =~ "github uses"
      assert list_status(view) == "starts when used"
    end

    test "a person with nothing of theirs held reads only that, and the others' sum",
         %{conn: conn, athanor: athanor} do
      {theirs, their_row} = other_person!()

      recorded!([held(1, theirs, "program", their_row.id, 500)], %{
        {theirs.id, their_row.id} => %{name: "their-secret-tool", shown: "program"}
      })

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      panel = view |> element(~s([data-test="memory"])) |> render()

      assert panel =~ "Nothing of yours uses memory now."
      assert memory_rows(view) == ["In use: 1000.0 MB / 4.7 GB", "Others 500.0 MB"]
      refute panel =~ "their-secret-tool"
    end

    test "the card says whose use it shows while work of theirs is active, and an administrator's way to everyone's",
         %{conn: conn, athanor: athanor, user: user} do
      recorded!([held(1, athanor, "build", nil, 600)])
      whose = "Your own use, on each machine. “Others” is everyone else's, as one sum."

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      refute view |> element(~s([data-test="memory"])) |> render() =~ "Nothing of yours"
      assert has_element?(view, ~s([data-test="memory"] [data-explain]), whose)
      refute has_element?(view, ~s([data-test="memory-everyone"]))

      {:ok, _} = Sanctum.TestContext.ensure_platform(user.user_id)
      {admin, _html} = mount_athanor(conn, "/programs", athanor)
      render(admin)
      assert has_element?(admin, ~s([data-test="memory"] [data-explain]), whose)

      assert has_element?(
               admin,
               ~s([data-test="memory-everyone"] a[href$="/settings/memory"]),
               "Settings › Memory"
             )
    end

    test "a machine that has not answered within three polls says when it was counted, and holds nothing of theirs now",
         %{conn: conn, athanor: athanor} do
      recorded!([held(1, athanor, "build", nil, 600)])
      an_hour_ago = DateTime.add(DateTime.utc_now(), -3_600, :second)
      Arca.Repo.update_all(Arca.Schemas.MemoryEndpoint, set: [heard_at: an_hour_ago])

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      panel = view |> element(~s([data-test="memory"])) |> render()

      refute panel =~ "A build uses"
      refute panel =~ "Nothing of yours uses memory now."

      assert unanswered(view, an_hour_ago) ==
               "What uses memory cannot be counted right now. It was last counted at <time>."

      refute panel =~ "a few seconds ago"
    end

    test "a service that has not answered beside one that has, on one boot, is no machine of its own",
         %{conn: conn, athanor: athanor} do
      recorded!([held(1, athanor, "build", nil, 600)])
      recorded!([], %{}, "local")
      an_hour_ago = DateTime.add(DateTime.utc_now(), -3_600, :second)

      require Ecto.Query

      Arca.Repo.update_all(Ecto.Query.where(Arca.Schemas.MemoryEndpoint, endpoint: "local"),
        set: [heard_at: an_hour_ago]
      )

      {view, _html} = mount_athanor(conn, "/programs", athanor)
      panel = view |> element(~s([data-test="memory"])) |> render()

      refute panel =~ "Machine"
      assert "A build 600.0 MB" in memory_rows(view)

      assert unanswered(view, an_hour_ago) ==
               "Some of it cannot be counted right now; that part was last counted at <time>."
    end

    test "a line keeps its place when its size passes another's",
         %{conn: conn, athanor: athanor} do
      zed = driven_row!(athanor, "zed")
      abe = driven_row!(athanor, "abe")

      names = %{
        {athanor.id, zed.id} => %{name: "zed", shown: "program"},
        {athanor.id, abe.id} => %{name: "abe", shown: "program"}
      }

      recorded!(
        [
          held(1, athanor, "build", nil, 900),
          held(2, athanor, "program", zed.id, 600),
          held(3, athanor, "run", nil, 300),
          held(4, athanor, "program", abe.id, 100)
        ],
        names
      )

      {view, _html} = mount_athanor(conn, "/programs", athanor)

      lines = fn -> memory_rows(view) |> Enum.drop(1) end

      assert lines.() == [
               "abe 100.0 MB",
               "zed 600.0 MB",
               "A run 300.0 MB",
               "A build 900.0 MB"
             ]

      recorded!(
        [
          held(5, athanor, "build", nil, 100),
          held(6, athanor, "program", zed.id, 50),
          held(7, athanor, "run", nil, 1_000),
          held(8, athanor, "program", abe.id, 800)
        ],
        names
      )

      send(view.pid, :memory)

      assert lines.() == [
               "abe 800.0 MB",
               "zed 50.0 MB",
               "A run 1000.0 MB",
               "A build 100.0 MB"
             ]
    end

    test "the person's computer is a row of its own, which takes no terminal or session line, beside an unnamed terminal",
         %{conn: conn, athanor: athanor} do
      recorded!([
        held(1, athanor, "terminal", nil, 20),
        held(2, athanor, "computer", nil, 368)
      ])

      {view, _html} = mount_athanor(conn, "/programs", athanor)

      assert memory_rows(view) == [
               "In use: 1000.0 MB / 4.7 GB",
               "A terminal 20.0 MB",
               "The computer your programs run in 368.0 MB"
             ]

      under =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-test="memory-terminals"]))
        |> Enum.map(&LazyHTML.text/1)
        |> Enum.map(&String.trim/1)

      assert under == ["All of that is its terminals. CYFR does not measure each one."]
    end

    test "before the first read it says nothing of theirs, and a read that fails says it cannot be read",
         %{conn: conn, athanor: athanor} do
      # The mount's own render is served before the first read's message.
      {:ok, view, html} = live(conn, PrismWeb.ConnCase.athanor_path("/programs", athanor))

      assert html =~ "Memory in use now"
      refute html =~ "Nothing of yours uses memory now."
      refute html =~ "cannot be read"

      assert view |> element(~s([data-test="memory"])) |> render() =~
               "Nothing of yours uses memory now."

      Arca.Repo.query!("ALTER TABLE memory_endpoints RENAME TO memory_endpoints_unavailable")

      try do
        ExUnit.CaptureLog.capture_log(fn ->
          send(view.pid, :memory)
          panel = view |> element(~s([data-test="memory"])) |> render()

          assert panel =~ "Memory in use cannot be read right now."
          refute panel =~ "Nothing of yours uses memory now."
        end)
      after
        Arca.Repo.query!("ALTER TABLE memory_endpoints_unavailable RENAME TO memory_endpoints")
      end
    end
  end

  describe "an update keeps what it was not told, and a list that cannot be read says so" do
    test "A Save hosts whose submit carries no hosts control writes nothing", %{
      conn: conn,
      user: u,
      athanor: a
    } do
      controller!()
      full_program!(u, a)
      {view, _} = mount_athanor(conn, "/programs", a)
      settings!(view, "gh")
      render_submit(view, "set_hosts", %{"name" => "gh"})
      answered(view)
      assert open_confirmations(u, a) == []
    end

    test "an Edit whose submit carries no hosts, disk or filter control keeps all three", %{
      conn: conn,
      user: u,
      athanor: a
    } do
      controller!()
      before = full_program!(u, a)
      {view, _} = mount_athanor(conn, "/programs", a)
      settings!(view, "gh")
      view |> element(~s(button[data-test="edit"])) |> render_click()

      typed_submit(
        view,
        "add_program",
        %{
          "command" => "gh mcp --read-only",
          "home" => "kept",
          "timeout_ms" => "60000",
          "console" => "true"
        },
        %{"env" => "GH_TOKEN=vault:gh\nNODE_ENV=production"}
      )

      answered(view)
      confirm!(view, u, a, "programs.update")
      {:ok, saved} = Arca.ProgramStorage.get(ctx(a), "gh")

      assert {saved.hosts, saved.home_max_bytes, saved.tool_patterns} ==
               {before.hosts, before.home_max_bytes, before.tool_patterns}
    end

    test "a filter cleared beside a command change: the card says every tool", %{
      conn: conn,
      user: u,
      athanor: a
    } do
      controller!()
      full_program!(u, a)
      {view, _} = mount_athanor(conn, "/programs", a)
      settings!(view, "gh")
      view |> element(~s(button[data-test="edit"])) |> render_click()

      view
      |> typed_form("form[id^=edit-program-]", %{
        "tool_patterns" => "",
        "command" => "gh mcp --read-only"
      })
      |> render_submit()

      answered(view)
      details = asked(u, a, "programs.update")["details"]
      confirm!(view, u, a, "programs.update")
      assert {:ok, %{tool_patterns: nil}} = Arca.ProgramStorage.get(ctx(a), "gh")
      assert inspect(details) =~ "every tool"
    end

    test "a Save hosts of the box as it was drawn writes nothing", %{
      conn: conn,
      user: u,
      athanor: a
    } do
      controller!()
      before = full_program!(u, a)
      {view, _} = mount_athanor(conn, "/programs", a)
      settings!(view, "gh")
      view |> form("#hosts-gh") |> render_submit()
      answered(view)
      {:ok, saved} = Arca.ProgramStorage.get(ctx(a), "gh")
      assert saved.epoch == before.epoch
    end

    test "a program list that cannot be read says so, never that there are none", %{
      conn: conn,
      athanor: a
    } do
      driven_row!(a)
      {view, _} = mount_athanor(conn, "/programs", a)
      assert has_element?(view, ~s(tr[data-name="claude"]))

      ExUnit.CaptureLog.with_log(fn ->
        Arca.Repo.query!("ALTER TABLE programs RENAME TO programs_unavailable")

        try do
          send(view.pid, :load)
          render(view)
        after
          Arca.Repo.query!("ALTER TABLE programs_unavailable RENAME TO programs")
        end
      end)

      assert has_element?(view, ~s([data-test="programs-unread"]), "could not be read")
      refute render(view) =~ "No programs yet"
    end

    test "Set up's refused second check is said under the row, whose account stays Ready", %{
      conn: conn,
      athanor: a
    } do
      fake = controller!()
      row = brain_row!(a)
      stands!(ctx(a), row, account: :signed_in)
      known!(a, row, :checked, %{at: DateTime.utc_now(), ready: false, reason: nil})
      {view, _} = mount_athanor(conn, "/programs", a)
      view |> element(~s(tr[data-name="claude-code"] button[data-test="check"])) |> render_click()

      drives!(
        fake,
        row,
        fn ->
          has_element?(view, "#set-up-check", "Answered") and
            cell(view, "claude-code", "state") == "Ready"
        end,
        %{
          "check" => &%{"t" => "ready", "id" => &1["id"]}
        }
      )

      view |> element(~s(#set-up-check button[phx-click="check"])) |> render_click()

      drives!(fake, row, fn -> has_element?(view, "#set-up-check", "Check turned down") end, %{
        "check" => &%{"t" => "refused", "reason" => "Check turned down", "id" => &1["id"]}
      })

      view |> element(~s(#set-up-window button[phx-click="close"]), "Close") |> render_click()

      assert %{checked: %{ready: false}} =
               Opus.Brain.known(
                 :sys.get_state(view.pid).socket.assigns.context,
                 row.id,
                 row.epoch
               )

      failed = ~s(tr[data-trouble="claude-code"])
      assert eventually(fn -> has_element?(view, failed, "Check turned down") end)
      assert has_element?(view, failed, "Check failed")
      assert cell(view, "claude-code", "state") == "Ready"
    end

    test "a running list that cannot be read whole says so", %{conn: conn, athanor: a} do
      controller!()
      row = driven_row!(a)
      {view, _} = mount_athanor(conn, "/programs", a)
      current = :sys.get_state(view.pid).socket.assigns.context
      {:ok, id} = Opus.Programs.start(current, row.id, %{args: [], rows: 24, cols: 80})
      [{pid, _}] = Registry.lookup(Opus.Programs.Registry, {:terminal, id})
      settings!(view, "claude")
      assert eventually(fn -> has_element?(view, ~s([data-test="running-session"])) end)
      :ok = :sys.suspend(pid, 2000)

      try do
        send(view.pid, struct(Cyfr.Bus.Program))
        :sys.get_state(view.pid, 10000)
        assert has_element?(view, ~s([data-test="running-unread"]), "could not be read")
      after
        :sys.resume(pid, 2000)
      end
    end

    test "a filter cleared alone saves at once, and the receipt says every tool", %{
      conn: conn,
      user: u,
      athanor: a
    } do
      controller!()
      full_program!(u, a)
      {view, _} = mount_athanor(conn, "/programs", a)
      settings!(view, "gh")
      view |> element(~s(button[data-test="edit"])) |> render_click()
      view |> typed_form("form[id^=edit-program-]", %{"tool_patterns" => ""}) |> render_submit()
      answered(view)
      assert {:ok, %{tool_patterns: nil}} = Arca.ProgramStorage.get(ctx(a), "gh")
      assert open_confirmations(u, a) == []
      assert said(view, "info") =~ "every tool"
    end

    test "a restart whose program is not ready says so, with the program's words", %{
      conn: conn,
      athanor: a
    } do
      fake = controller!()

      {:ok, row} =
        Arca.ProgramStorage.insert(ctx(a), %{
          cap: 0,
          name: "listfail",
          talk: "mcp",
          command: "mcp",
          env: %{}
        })

      Scripted.set(fake, :refuse_initialize, %{row.id => "Peer declined"})
      {view, _} = mount_athanor(conn, "/programs", a)
      render_click(view, "restart", %{"name" => row.name})
      answered(view)
      assert {sentence, said} = Prima.Refusal.words(said(view, "error"))
      assert sentence =~ "but it is not ready"
      assert said =~ "Peer declined"
      assert_receive {:session, "open", _, _}, 2000
      refute_received {:session, "open", _, _}
    end

    test "an Edit opened on a removed program never saves onto its replacement", %{
      conn: conn,
      athanor: a
    } do
      controller!()

      row = %{
        cap: 0,
        name: "filtered",
        talk: "mcp",
        command: "mcp",
        home: "kept",
        env: %{},
        enabled: false,
        tool_patterns: ["search"]
      }

      {:ok, old} = Arca.ProgramStorage.insert(ctx(a), row)
      {view, _} = mount_athanor(conn, "/programs", a)
      settings!(view, row.name)
      view |> element(~s(button[data-test="edit"])) |> render_click()
      {:ok, _} = Arca.ProgramStorage.delete(ctx(a), row.name)
      {:ok, new} = Arca.ProgramStorage.insert(ctx(a), %{row | tool_patterns: ["fetch"]})
      assert old.id != new.id and old.epoch == new.epoch
      send(view.pid, Cyfr.Bus.ProgramRows.new(ctx(a), :changed))
      render(view)

      if has_element?(view, "#add-program") do
        view |> typed_form("#add-program", %{"tool_patterns" => ""}) |> render_submit()
        answered(view)
      end

      {:ok, saved} = Arca.ProgramStorage.get(ctx(a), row.name)
      assert {saved.id == new.id, saved.tool_patterns} == {true, ["fetch"]}
    end
  end

  test "a storage limit is one word in one unit, and a corrected one loses its refusal",
       %{conn: conn, athanor: athanor} do
    controller!()
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    add_form!(view, "own-program")
    typed = %{"name" => "gh", "command" => "gh mcp", "talk" => "mcp", "home" => "kept"}
    view |> typed_form("form#add-program", typed) |> render_change()

    view |> typed_form("form#add-program", Map.put(typed, "disk_mib", "2 GB")) |> render_submit()

    # Refused under its own field, tied to it, with nothing under the form.
    assert has_element?(
             view,
             "form#add-program input#program-disk ~ #program-disk-refusal[role=alert]",
             ~s(Storage limit is a whole number of MiB, or of bytes followed by "bytes".)
           )

    assert has_element?(view, ~s(input#program-disk[aria-describedby="program-disk-refusal"]))
    refute has_element?(view, "#program-refusal")
    refute has_element?(view, "form#add-program[aria-describedby]")
    assert has_element?(view, ~s(label[for="program-disk"]), "Storage limit (MiB)")
    refute render(view) =~ "Disk"
    refute render(view) =~ "(MB)"

    view |> typed_form("form#add-program", %{"disk_mib" => "2048"}) |> render_change()
    refute has_element?(view, "form#add-program [role=alert]")
    assert has_element?(view, ~s(form#add-program input[name="disk_mib"][value="2048"]))
    assert {:error, :not_found} = Arca.ProgramStorage.get(ctx(athanor), "gh")
  end

  # A fold keeps the state the person left it in, so a refusal under one of
  # its fields is drawn in a fold of its own, open.
  test "a refusal for a field inside Advanced opens the fold and stands under its field",
       %{conn: conn, athanor: athanor} do
    controller!()
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    add_form!(view, "own-program")
    typed = %{"name" => "gh", "command" => "gh mcp", "talk" => "mcp"}
    view |> typed_form("form#add-program", typed) |> render_change()
    assert has_element?(view, "form#add-program details#program-advanced:not([open])")

    view
    |> typed_form("form#add-program", Map.put(typed, "timeout_ms", "soon"))
    |> render_submit()

    assert has_element?(
             view,
             "form#add-program details[open] input#reach-timeout ~ #reach-timeout-refusal",
             "Timeout is a whole number of milliseconds, or empty for the default."
           )

    refute has_element?(view, "#program-refusal")
    refute has_element?(view, "form#add-program[aria-describedby]")
    assert has_element?(view, ~s(input#reach-timeout[aria-describedby="reach-timeout-refusal"]))

    view |> typed_form("form#add-program", %{"timeout_ms" => "2000"}) |> render_change()
    refute has_element?(view, "form#add-program [role=alert]")
    assert has_element?(view, ~s(form#add-program input[name="timeout_ms"][value="2000"]))
    assert {:error, :not_found} = Arca.ProgramStorage.get(ctx(athanor), "gh")

    # Each refusal draws a fold of its own, open: one the person closed
    # since the last, which the browser would keep closed under the same
    # id, opens again for the next.
    first = advanced_fold(view)

    view
    |> typed_form("form#add-program", Map.put(typed, "timeout_ms", "soon"))
    |> render_submit()

    second = advanced_fold(view)

    view
    |> typed_form("form#add-program", Map.put(typed, "timeout_ms", "later"))
    |> render_submit()

    third = advanced_fold(view)

    assert [first, second, third] |> Enum.uniq() |> length() == 3
    assert has_element?(view, "form#add-program details##{third}[open] #reach-timeout-refusal")
  end

  test "a line of the settings that is no setting is refused under them",
       %{conn: conn, athanor: athanor} do
    controller!()
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    add_form!(view, "own-program")
    typed = %{"name" => "gh", "command" => "gh mcp", "talk" => "mcp"}

    view |> typed_form("form#add-program", Map.put(typed, "env", "no equals")) |> render_submit()
    answered(view)

    assert has_element?(
             view,
             ~s(form#add-program #program-env-refusal[role=alert]),
             "Each env line is NAME=value"
           )

    assert has_element?(view, ~s(textarea#program-env[aria-describedby="program-env-refusal"]))
    refute has_element?(view, "#program-refusal")

    view |> typed_form("form#add-program", %{"env" => "NODE_ENV=production"}) |> render_change()
    refute has_element?(view, "form#add-program [role=alert]")
  end

  test "a storage limit of no whole MiB is shown in its bytes, in the row's settings",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    full_program!(user, athanor)
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "gh")

    settings =
      view |> element(~s([data-test="program-settings"])) |> render() |> LazyHTML.from_fragment()

    assert settings |> LazyHTML.query("dd") |> Enum.at(0) |> LazyHTML.text() |> String.trim() ==
             "16777217 bytes"
  end

  test "while a row's Edit is open the header offers no Add a program",
       %{conn: conn, athanor: athanor} do
    controller!()
    driven_row!(athanor)
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    assert has_element?(view, ~s(button[data-test="add-a-program"]))

    settings!(view, "claude")
    view |> element(~s(button[data-test="edit"])) |> render_click()
    assert has_element?(view, "form[id^=edit-program-]")
    refute has_element?(view, ~s(button[data-test="add-a-program"]))

    render_click(view, "cancel_form", %{})
    refute has_element?(view, "form[id^=edit-program-]")
    assert has_element?(view, ~s(button[data-test="add-a-program"]))
  end

  # What a person's machine lets a program reach (`apps/locus/keeper/cmd/
  # cyfr-guest/person_linux.go`, `guardEnv`): public hosts alone, all of them
  # or those listed. Its guard names no private host, so the words promise
  # none.
  test "the hosts' words say what the list limits, and promise no private host",
       %{conn: conn, athanor: athanor} do
    controller!()
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    add_form!(view, "own-program")

    help =
      view
      |> element(~s([data-test="hosts-help"]))
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.split()
      |> Enum.join(" ")

    assert help ==
             "List public hosts by name, separated by commas, or leave this blank to allow all " <>
               "public hosts."

    refute help =~ "only hosts"
  end

  # Every label names its control (`for=`): the form's, and a row's own.
  test "every label is tied to its control", %{conn: conn, athanor: athanor} do
    source =
      Prima.Test.SourceTree.read(
        Path.join(__DIR__, "../../../lib/prism_web/live/programs_live.ex")
      )

    labels = Regex.scan(~r/<label\b[^>]*>/s, source)
    assert Enum.reject(labels, fn [label] -> label =~ "for=" end) == []

    controller!()
    driven_row!(athanor)
    {view, _html} = mount_athanor(conn, "/programs", athanor)
    settings!(view, "claude")

    for id <- ["hosts-input-claude", "terminal-args-claude"] do
      assert has_element?(view, ~s(label[for="#{id}"]))
      assert has_element?(view, ~s(input##{id}))
    end
  end
end
