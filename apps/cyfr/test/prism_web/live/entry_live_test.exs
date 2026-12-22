# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.EntryLiveTest do
  @moduledoc """
  The entry page renders what `entry.inspect` answers: the reagent's
  functions, a run of one, its dependencies as the tree the resolver
  reads, and the person's answers for the lines it asks about.
  """
  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait, only: [wait_until: 3]

  # How long a test waits for the registry's answer to reach the page.
  @answered_ms 5_000

  # How long a test waits for a run started from the page to end.
  @run_ms 30_000

  # The browser gives up on a pushed event it waits on for 30 seconds and
  # reloads (the shipped script's push timeout); a test stands that wait
  # in with this one.
  @push_timeout_ms 1_000

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local(:prism) | athanor_id: seated_athanor().id}
    %{conn: conn, ctx: ctx, user: user}
  end

  # The test guest (`api#run(trap: option<bool>) -> {ran: bool}`)
  # published as the reagent `r:local.<name>:1.0.0` with `manifest`,
  # beside its WIT folder.
  defp publish!(ctx, name, manifest \\ %{}) do
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: name,
          version: "1.0.0",
          publisher: "local",
          description: "",
          tags: [],
          manifest: Jason.encode!(manifest)
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )
  end

  defp publish_reportable!(ctx), do: publish!(ctx, "reportable")

  test "an entry with dependencies renders each one", %{conn: conn, ctx: ctx} do
    publish!(ctx, "with-deps", %{
      "dependencies" => %{
        "static" => [
          %{"ref" => "r:local.missing-dep:1.0.0"},
          %{"ref" => "r:local.optional-dep:1.0.0", "optional" => true}
        ]
      }
    })

    {_view, html} = mount_athanor(conn, "/compendium/r:local.with-deps:1.0.0")
    assert html =~ "Dependencies"
    assert html =~ "r:local.missing-dep:1.0.0"
    assert html =~ ~r{optional-dep:1\.0\.0</span>\s*<span[^>]*>optional</span>}
    refute html =~ ~r{missing-dep:1\.0\.0</span>\s*<span[^>]*>optional</span>}
  end

  # A tincture's page offers Share, which opens the sharing sheet on the
  # page's layer with that tincture, every version of it; a reagent's page
  # offers none.
  test "a tincture's page's Share control opens the sheet with that tincture", %{
    conn: conn,
    ctx: ctx,
    user: user
  } do
    tincture!(ctx, "atlas")
    publish!(ctx, "plain")

    {reagent, _html} = mount_athanor(conn, "/compendium/r:local.plain:1.0.0")
    refute has_element?(reagent, ~s([data-test="entry-share"]))

    {view, _html} = mount_athanor(conn, "/compendium/t:local.atlas:1.0.0")
    wait_until(fn -> has_element?(view, ~s([data-test="entry-share"])) end, @answered_ms, "Share")
    view |> element(~s([data-test="entry-share"])) |> render_click()
    render(view)

    sheet = ~s(#system-layer-dialog [data-kind="share"] form#system-layer-share)

    prompt_id =
      PrismWeb.SystemLayer.Share.prompt(%{tincture: "t:local.atlas", name: "atlas"}, []).id

    assert has_element?(view, sheet <> ~s( input[name="prompt_id"][value="#{prompt_id}"]))
    assert has_element?(view, "#system-layer-title", "Share atlas")

    assert has_element?(
             view,
             sheet <> ~s( [data-test="share-warning"]),
             "Whoever visits it runs it as you"
           )

    # Made once confirmed, and said on this page.
    view |> form(sheet, %{"audience" => "everyone"}) |> render_submit()
    refute render(view) =~ "Shared."

    {:ok, [%{ref: ref, operation: "share.create"}]} =
      Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), user.user_id)

    Sanctum.TestContext.prove!(%{ctx | user_id: user.user_id}, ref)
    wait_until(fn -> render(view) =~ "Shared." end, @answered_ms, "the share made is said")
  end

  # A tincture of the athanor, `t:local.<name>`, as the registry holds one
  # installed.
  defp tincture!(ctx, name) do
    actor = Sanctum.Context.actor(ctx)
    now = DateTime.utc_now()

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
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
        publisher: "local",
        publisher_id: "local|local|entry",
        source: "filesystem",
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    :ok
  end

  # `config/test.exs` configures a registry that is not cyfr.run: the
  # report goes to its moderators, named as the registry's.
  test "a report goes to the registry's moderators, never cyfr.run's", %{conn: conn, ctx: ctx} do
    publish_reportable!(ctx)

    {view, html} = mount_athanor(conn, "/compendium/r:local.reportable:1.0.0")
    assert html =~ "Report this entry to the registry&#39;s moderators"

    render_click(view, "open_report", %{})
    html = render(view)
    assert html =~ "Your report goes to the registry&#39;s moderators."
    refute html =~ "cyfr.run"
  end

  describe "a report sent to the registry" do
    # The registry the report goes to, holding the request at `held` until
    # the test releases it (the test is told `{:held, stub}`), and the
    # person's push token for it.
    defp registry!(ctx, user, held) do
      test = self()

      hold = fn path ->
        if path == held do
          send(test, {:held, self()})

          receive do
            :release -> :ok
          end
        end
      end

      Sanctum.Test.RegistryStub.start!(fn
        %{method: "GET", path: "/v1/entries/" <> _ = path} ->
          hold.(path)
          {200, Jason.encode!(%{"id" => "cmp_reportable"})}

        %{method: "POST", path: "/v1/abuse-reports" = path} ->
          hold.(path)
          {201, Jason.encode!(%{"id" => "rep_1"})}
      end)

      :ok =
        Compendium.Registry.CredentialStore.put_push_token(
          %{ctx | user_id: user.user_id},
          Compendium.RegistryHost.canonical_host(),
          user.namespace,
          "cyfr_pt_reporter",
          "personal"
        )
    end

    defp reporting!(conn) do
      {view, _html} = mount_athanor(conn, "/compendium/r:local.reportable:1.0.0")
      render_click(view, "open_report", %{})
      view
    end

    # The dialog's submit, as the browser pushes it: waited on no longer
    # than the browser waits (`@push_timeout_ms`).
    defp submitted(view) do
      form = element(view, ~s(form[phx-submit="submit_report"]))
      params = %{"category" => "malware", "details" => "It reads keys it was never given."}
      task = Task.async(fn -> render_submit(form, params) end)

      case Task.yield(task, @push_timeout_ms) do
        {:ok, html} -> html
        nil -> :unanswered
      end
    end

    @acknowledgements %{
      "good_faith" =>
        "I believe in good faith that the use I report is not authorised by the copyright owner, its agent or the law.",
      "accuracy" =>
        "The information in this report is accurate, and under penalty of perjury I am the copyright owner or authorised to act for the owner of an exclusive right that is allegedly infringed.",
      "identified" => "I have identified the copyrighted work and the material that infringes it."
    }

    defp copyright_claim(ticked) do
      %{
        "category" => "dmca",
        "details" => "It copies my published work.",
        "acknowledgements" => Map.new(ticked, &{&1, "true"})
      }
    end

    defp report_bodies do
      receive do
        {:registry_request, %{method: "POST", path: "/v1/abuse-reports", body: body}} ->
          [Jason.decode!(body) | report_bodies()]

        {:registry_request, _other} ->
          report_bodies()
      after
        0 -> []
      end
    end

    test "the sheet shows the three acknowledgements for a copyright claim alone",
         %{conn: conn, ctx: ctx} do
      publish_reportable!(ctx)
      view = reporting!(conn)
      form = element(view, ~s(form[phx-submit="submit_report"]))

      html = render_change(form, %{"category" => "dmca", "details" => "Mine."})
      for {_key, sentence} <- @acknowledgements, do: assert(html =~ html_escape(sentence))

      html = render_change(form, %{"category" => "ip_infringement", "details" => "Mine."})
      for {_key, sentence} <- @acknowledgements, do: refute(html =~ html_escape(sentence))
      # What was written stays through the change of category.
      assert html =~ "Mine."
    end

    test "a copyright claim ticked in full is sent with the statement",
         %{conn: conn, ctx: ctx, user: user} do
      publish_reportable!(ctx)
      registry!(ctx, user, :nothing_held)
      view = reporting!(conn)

      render_submit(
        element(view, ~s(form[phx-submit="submit_report"])),
        copyright_claim(Map.keys(@acknowledgements))
      )

      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "Report submitted. Thanks." end,
        @answered_ms,
        "the registry's answer to reach the page"
      )

      assert report_bodies() == [
               %{
                 "category" => "dmca",
                 "target_namespace" => nil,
                 "target_entry_id" => "cmp_reportable",
                 "details" => "It copies my published work.",
                 "attestations_signed" => true
               }
             ]
    end

    test "a copyright claim not ticked in full is refused and nothing is sent",
         %{conn: conn, ctx: ctx, user: user} do
      publish_reportable!(ctx)
      registry!(ctx, user, :nothing_held)
      view = reporting!(conn)

      render_submit(
        element(view, ~s(form[phx-submit="submit_report"])),
        copyright_claim(["good_faith", "identified"])
      )

      Prima.Test.Wait.wait_until(
        fn ->
          render(view) =~
            html_escape(
              "A copyright claim needs the report sheet's three acknowledgements ticked before it is sent."
            )
        end,
        @answered_ms,
        "the refusal to reach the page"
      )

      assert has_element?(view, "#report-modal")
      assert report_bodies() == []
    end

    # Review 1143 round two: a sheet closed or submitted forgets the
    # complaint, its target and the acknowledgements: the page holds none of
    # them after either.
    test "the report sheet forgets the complaint, its target and the acknowledgements, closed or submitted",
         %{conn: conn, ctx: ctx, user: user} do
      publish_reportable!(ctx)
      registry!(ctx, user, :nothing_held)
      view = reporting!(conn)
      claim = copyright_claim(Map.keys(@acknowledgements))
      forgotten = %{target: nil, category: "", details: "", acknowledged: MapSet.new()}

      render_change(element(view, ~s(form[phx-submit="submit_report"])), claim)
      assert %{details: "It copies my published work.", target: {:entry, _}} = held_report(view)

      view |> element(~s(#report-modal button[phx-click="close_report"])) |> render_click()
      refute has_element?(view, "#report-modal")
      assert held_report(view) == forgotten

      render_click(view, "open_report", %{})
      render_submit(element(view, ~s(form[phx-submit="submit_report"])), claim)

      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "Report submitted. Thanks." end,
        @answered_ms,
        "the registry's answer to reach the page"
      )

      assert held_report(view) == forgotten
    end

    # What the report sheet holds in the page's process: its component's
    # assigns, found in the process's state.
    defp held_report(view) do
      [assigns] = view.pid |> :sys.get_state() |> report_assigns()
      Map.take(assigns, [:target, :category, :details, :acknowledged])
    end

    defp report_assigns(%{myself: %Phoenix.LiveComponent.CID{}, acknowledged: _, target: _} = a),
      do: [a]

    defp report_assigns(%_{} = struct), do: struct |> Map.from_struct() |> report_assigns()
    defp report_assigns(map) when is_map(map), do: Enum.flat_map(map, &report_assigns/1)
    defp report_assigns(list) when is_list(list), do: Enum.flat_map(list, &report_assigns/1)
    defp report_assigns(tuple) when is_tuple(tuple), do: report_assigns(Tuple.to_list(tuple))
    defp report_assigns(_other), do: []

    defp html_escape(text),
      do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

    defp reports_sent do
      receive do
        {:registry_request, %{method: "POST", path: "/v1/abuse-reports"}} -> 1 + reports_sent()
        {:registry_request, _other} -> reports_sent()
      after
        0 -> 0
      end
    end

    test "the dialog answers at once, says it is sending, takes no second submit or close, and the answer closes it",
         %{conn: conn, ctx: ctx, user: user} do
      publish_reportable!(ctx)
      registry!(ctx, user, "/v1/abuse-reports")
      view = reporting!(conn)

      html = submitted(view)
      assert_receive {:held, stub}, @answered_ms

      try do
        assert is_binary(html), "the dialog did not answer while the registry held the report"
        assert html =~ "Sending…"

        # A second submit and a close while it is sent change nothing.
        assert submitted(view) =~ "Sending…"
        view |> with_target("#report-modal") |> render_click("close_report", %{})
        assert has_element?(view, "#report-modal")

        # Held past the browser's wait, and past it twice, the dialog still
        # waits for the registry.
        # sleep-ok: twice the browser's 1 s push wait, in which the dialog must not leave
        # "Sending…"
        Process.sleep(2 * @push_timeout_ms)
        assert render(view) =~ "Sending…"
      after
        send(stub, :release)
      end

      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "Report submitted. Thanks." end,
        @answered_ms,
        "the registry's answer to reach the page"
      )

      refute has_element?(view, "#report-modal")
      assert reports_sent() == 1
      # A second submit would reach the registry once the first is answered.
      refute_receive {:registry_request, _second}, 500
    end

    test "an answer that comes when the person's session cannot be checked changes nothing",
         %{conn: conn, ctx: ctx, user: user} do
      publish_reportable!(ctx)
      registry!(ctx, user, "/v1/abuse-reports")
      view = reporting!(conn)
      assert is_binary(submitted(view))
      assert_receive {:held, stub}, @answered_ms
      Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")

      try do
        send(stub, :release)
        render_async(view, @answered_ms)

        assert has_element?(view, "#report-modal"),
               "the async answer changed the dialog without revalidating its session context"

        html = render(view)
        refute html =~ "Report submitted. Thanks."
        assert html =~ "Your session could not be checked just now."
      after
        Arca.Repo.query!("ALTER TABLE sessions_unavailable RENAME TO sessions")
      end
    end

    # A component's own flash shows only when it also redirects; the
    # guard's sentence is shown by the page the dialog is on.
    test "a submit when the person's session cannot be checked says so and sends nothing",
         %{conn: conn, ctx: ctx, user: user} do
      publish_reportable!(ctx)
      registry!(ctx, user, "/v1/abuse-reports")
      view = reporting!(conn)
      Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")

      try do
        html = submitted(view)
        assert is_binary(html)
        assert has_element?(view, "#report-modal")
        assert render(view) =~ "Your session could not be checked just now."
        assert has_element?(view, "#report-modal button[type=submit]", "Submit report")
      after
        Arca.Repo.query!("ALTER TABLE sessions_unavailable RENAME TO sessions")
      end

      refute_receive {:registry_request, _}, 200
    end

    # A stated limit: the registry keeps every report it is sent as its own
    # (it merges none), and nothing here remembers a report in flight past
    # the page that sent it. A person who leaves while one is sent, comes
    # back and sends it again before the first is answered files two.
    test "a report sent again from a reopened page while the first is in flight is filed as a second",
         %{conn: conn, ctx: ctx, user: user} do
      publish_reportable!(ctx)
      registry!(ctx, user, "/v1/entries/local/r/reportable/1.0.0")
      view = reporting!(conn)
      assert is_binary(submitted(view))
      assert_receive {:held, first}, @answered_ms
      {_ref, _topic, proxy} = view.proxy
      Process.unlink(proxy)
      GenServer.stop(view.pid, {:shutdown, :closed})
      again = reporting!(conn)
      assert is_binary(submitted(again))
      # This stub serves connections in order: release the first read
      # before it can accept the second read already in flight.
      send(first, :release)
      assert_receive {:held, second}, @answered_ms
      send(second, :release)

      Prima.Test.Wait.wait_until(
        fn -> render(again) =~ "Report submitted. Thanks." end,
        @answered_ms
      )

      assert_receive {:registry_request, %{method: "POST", path: "/v1/abuse-reports"}},
                     @answered_ms

      assert_receive {:registry_request, %{method: "POST", path: "/v1/abuse-reports"}},
                     @answered_ms
    end

    test "a report the person left while it was sent is filed once",
         %{conn: conn, ctx: ctx, user: user} do
      publish_reportable!(ctx)
      registry!(ctx, user, "/v1/entries/local/r/reportable/1.0.0")
      view = reporting!(conn)

      assert is_binary(submitted(view))
      assert_receive {:held, stub}, @answered_ms

      # The browser's connection gone before the report itself is sent:
      # the page stops as a closed socket stops it.
      {_ref, _topic, proxy} = view.proxy
      Process.unlink(proxy)
      page = Process.monitor(view.pid)
      GenServer.stop(view.pid, {:shutdown, :closed})
      assert_receive {:DOWN, ^page, :process, _pid, {:shutdown, :closed}}, @answered_ms

      send(stub, :release)

      assert_receive {:registry_request, %{method: "POST", path: "/v1/abuse-reports"}},
                     @answered_ms

      assert reports_sent() == 0
    end
  end

  describe "the run form" do
    setup %{ctx: ctx} do
      Cyfr.Test.SeedBundle.isolate!()

      {:ok, _} =
        Arca.Test.UnitFixtures.ship_bytes!(ctx, Cyfr.Test.Guests.wasm(:reagent), %{
          name: "run-probe",
          version: "0.1.0",
          description: "answers every call but a trap",
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        })

      :ok
    end

    @page "/compendium/r:local.run-probe:0.1.0"

    defp runs(ctx) do
      {:ok, %{count: count}} =
        Sanctum.Gate.call_external("execution", ctx, %{"action" => "list"})

      count
    end

    defp run!(view, args),
      do:
        view
        |> form("#run-form", %{"function" => "api#run", "args" => args})
        |> render_submit()

    test "lists the reagent's functions, each with its signature", %{conn: conn} do
      {view, html} = mount_athanor(conn, @page)

      assert has_element?(view, ~s([data-test="function"][data-name="api#run"]))
      assert html =~ "api#run(trap: option&lt;bool&gt;) -&gt;"
      # A signature wraps between its words before it breaks inside one.
      assert has_element?(view, ~s([data-test="function"] p.wrap-anywhere), "api#run(")
      assert has_element?(view, ~s(#run-form select[name="function"] option[value="api#run"]))
      assert has_element?(view, ~s([data-glossary="reagent"]))
      assert has_element?(view, ~s([data-glossary="reference"]))
    end

    # What the arguments' box says is the chosen function's own: a parameter
    # a call must give is never called optional.
    test "the empty arguments' box names what the chosen function requires", %{
      conn: conn,
      ctx: ctx
    } do
      import Ecto.Query

      function = fn name, params ->
        params = for {name, type} <- params, do: %{"name" => name, "type" => type}
        %{"name" => name, "docs" => "", "params" => params, "result" => nil, "json" => true}
      end

      functions = [
        function.("api#all", []),
        function.("api#order", [
          {"what", "string"},
          {"count", "u32"},
          {"note", %{"option" => "string"}}
        ]),
        function.("api#say", [{"note", %{"option" => "string"}}])
      ]

      {1, _} =
        Arca.Repo.update_all(
          from(e in Arca.Schemas.Entry,
            where: e.athanor_id == ^ctx.athanor_id and e.name == "run-probe"
          ),
          set: [functions: Jason.encode!(functions)]
        )

      {view, _html} = mount_athanor(conn, @page)
      keyed = "Arguments as a JSON object keyed by name."

      says = fn ->
        view
        |> element("#run-form textarea")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("placeholder")
      end

      assert says.() == ["This function takes no arguments."]

      for {name, hint} <- [
            {"api#order", keyed <> " Required: what, count. Optional: note."},
            {"api#say", keyed <> " Optional: note."}
          ] do
        view
        |> form("#run-form", %{"function" => name, "args" => "{"})
        |> render_change()

        assert says.() == [hint]
        # What was typed stays.
        assert view |> element("#run-form textarea") |> render() =~ ">{</textarea>"
      end
    end

    test "a refresh whose read fails keeps the entry, its functions and Run", %{
      conn: conn,
      ctx: ctx
    } do
      {view, _html} = mount_athanor(conn, @page)
      assert has_element?(view, ~s([data-test="function"][data-name="api#run"]))

      # A change of the entry's unit still moving: the registry's read
      # answers unavailable, which says nothing of whether the entry is there.
      actor = Sanctum.Context.actor(ctx)

      {:ok, _pending} =
        Arca.StorageProjectionChanges.begin_edit(actor, "entries", "local/r/run-probe/0.1.0")

      assert {:error, {:unavailable, "Entry index"}} =
               PrismWeb.Ops.call_tool(ctx, "entry.inspect", %{
                 "reference" => "r:local.run-probe:0.1.0"
               })

      Cyfr.Bus.broadcast(
        actor,
        Cyfr.Bus.entries(actor),
        Cyfr.Bus.Entries.new(actor, :changed)
      )

      html = render(view)

      refute html =~ "Entry not found"
      assert has_element?(view, ~s([data-test="function"][data-name="api#run"]))
      assert has_element?(view, "#run-form")
    end

    # WIT writes a result four ways, by which of its sides has a type; the
    # page shows each signature as WIT does, from the functions document
    # the entry stores (`Prima.JsonForm`).
    test "shows each of WIT's results as WIT writes it", %{conn: conn, ctx: ctx} do
      import Ecto.Query

      result = fn ok, err -> %{"result" => %{"ok" => ok, "err" => err}} end

      shapes = [
        {"api#bare", result.(nil, nil), "api#bare() -> result"},
        {"api#ok-only", result.("u32", nil), "api#ok-only() -> result<u32>"},
        {"api#err-only", result.(nil, "string"), "api#err-only() -> result<_, string>"},
        {"api#both", result.("u32", "string"), "api#both() -> result<u32, string>"}
      ]

      functions =
        for {name, type, _signature} <- shapes,
            do: %{"name" => name, "docs" => nil, "params" => [], "result" => type}

      {1, _} =
        Arca.Repo.update_all(
          from(c in Arca.Schemas.Entry,
            where: c.athanor_id == ^ctx.athanor_id and c.name == "run-probe"
          ),
          set: [functions: Jason.encode!(functions)]
        )

      {view, _html} = mount_athanor(conn, @page)

      for {name, _type, signature} <- shapes do
        shown =
          view
          |> element(~s([data-test="function"][data-name="#{name}"] p.font-mono))
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.text()

        assert shown == signature
      end
    end

    test "runs the function it names with the arguments typed and shows the run's result", %{
      conn: conn
    } do
      {view, _html} = mount_athanor(conn, @page)

      run!(view, ~s({"trap": false}))

      wait_until(fn -> has_element?(view, "#run-result") end, @run_ms, "the run's result")
      assert has_element?(view, "#run-result", "Completed")
      assert has_element?(view, "#run-result pre", ~s("ran": true))
      refute has_element?(view, "#run-error")

      # Its link names the run.
      run = :sys.get_state(view.pid).socket.assigns.run.execution_id

      assert [href] =
               view
               |> element("#run-result a")
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.attribute("href")

      assert String.ends_with?(href, "/executions?id=" <> run)
    end

    test "a run that fails says so, and the form takes the next run", %{conn: conn} do
      {view, _html} = mount_athanor(conn, @page)

      run!(view, ~s({"trap": true}))
      wait_until(fn -> not has_element?(view, "#run-going") end, @run_ms, "the run's end")
      assert has_element?(view, "#run-result", "Failed") or has_element?(view, "#run-error")
      refute has_element?(view, "#run-result pre", ~s("ran": true))

      run!(view, "")

      wait_until(
        fn -> has_element?(view, "#run-result", "Completed") end,
        @run_ms,
        "the next run"
      )

      refute has_element?(view, "#run-error")
    end

    # The form's text is read where it first enters CYFR, as raw text: a
    # member written twice is refused with its path, never resolved to
    # one of its values.
    test "arguments that are not one JSON object, or repeat a member, run nothing and say why",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, @page)
      before = runs(ctx)

      run!(view, "[1, 2]")
      assert has_element?(view, "#run-error", "The arguments must be a JSON object")

      run!(view, "{oops")
      assert has_element?(view, "#run-error", "The arguments are not valid JSON.")

      run!(view, ~s({"trap": false, "trap": true}))
      assert has_element?(view, "#run-error", "repeated member at /trap")

      run!(view, ~s({"trap": false, "deep": {"a": 1, "a": 2}}))
      assert has_element?(view, "#run-error", "repeated member at /deep/a")

      # A name the form never offers, as a forged event would send it.
      render_submit(view, "execute", %{"function" => "not a function", "args" => "{}"})

      assert has_element?(view, "#run-error", "Choose one of the reagent's functions")

      refute has_element?(view, "#run-result")
      assert runs(ctx) == before
    end
  end

  describe "a run that asks its person" do
    alias Cyfr.Test.QuestionFixtures, as: Q

    @probe Path.expand(
             "../../../../../tests/wasm/question_probe/question_probe.wasm",
             __DIR__
           )

    @page "/compendium/r:local.question-probe:1.0.0"

    # The question probe's WIT folder, shipped beside it as a unit's files
    # are: each file's segments under the unit, and its bytes.
    defp probe_wit do
      dir = Path.dirname(@probe)

      for file <- Path.wildcard(Path.join(dir, "wit/**/*.wit")),
          do: {Path.split(Path.relative_to(file, dir)), File.read!(file)}
    end

    # The question probe (`tests/wasm/question_probe`), which asks before
    # each statement it is handed and reports what it was told, run by
    # the runtime from the page as a person starts it.
    setup %{ctx: ctx} do
      Q.isolate!()
      Sanctum.Test.Newcomers.directory!()

      {:ok, _} =
        Arca.Test.UnitFixtures.ship_bytes!(ctx, File.read!(@probe), %{
          name: "question-probe",
          version: "1.0.0",
          manifest: %{"asks" => Q.asks()},
          unit_files: probe_wit()
        })

      # A second reagent of the same athanor, to move the page to.
      {:ok, _} =
        Arca.Test.UnitFixtures.ship_bytes!(ctx, Cyfr.Test.Guests.wasm(:reagent), %{
          name: "run-probe",
          version: "0.1.0",
          description: "answers every call but a trap",
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        })

      :ok
    end

    @other "/compendium/r:local.run-probe:0.1.0"

    defp patch!(view, path), do: render_patch(view, PrismWeb.ConnCase.athanor_path(path, nil))

    # The form free: no run going, the button pressable, the box empty.
    defp free?(view) do
      not has_element?(view, "#run-going") and
        not has_element?(view, ~s(#run-form button[disabled])) and
        not has_element?(view, "#run-result") and
        view
        |> element("#run-form textarea")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.trim() == ""
    end

    # The page has taken its run task's answer: LiveView forgets the task
    # once its answer is handled, whatever the page does with it.
    defp taken!(view) do
      wait_until(
        fn -> is_nil(:sys.get_state(view.pid).socket.private[:live_async][:run]) end,
        @answered_ms,
        "the run's answer taken by the page"
      )
    end

    defp completed!(ctx) do
      wait_until(
        fn -> match?([%{status: "completed"}], probe_runs(ctx)) end,
        @run_ms,
        "the run's end"
      )
    end

    defp statements(list), do: Jason.encode!(%{"statements" => list})

    # The run form's submit, as the browser pushes it: waited on no
    # longer than the browser waits (`@push_timeout_ms`).
    defp start(view, list) do
      form = form(view, "#run-form", %{"function" => "api#run", "args" => statements(list)})
      task = Task.async(fn -> render_submit(form) end)

      case Task.yield(task, @push_timeout_ms) do
        {:ok, html} -> html
        nil -> :unanswered
      end
    end

    defp card!(view),
      do:
        wait_until(
          fn -> has_element?(view, ~s([data-test="question"])) end,
          @answered_ms,
          "the card on the page that started the run"
        )

    defp answers_shown(view) do
      wait_until(fn -> has_element?(view, "#run-result") end, @run_ms, "the run's result")

      view
      |> element("#run-result pre")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> Jason.decode!()
      |> Enum.map(& &1["answer"])
    end

    # A choice the card offers, or its Don't allow, which is no, once.
    defp choose(view, "dismiss"),
      do: view |> element(~s(#system-layer [data-test="prompt-dismiss"])) |> render_click()

    defp choose(view, choice),
      do:
        view
        |> element(~s([data-test="question-choice"][data-choice="#{choice}"]))
        |> render_click()

    defp questions_of(id) do
      import Ecto.Query
      from(q in Arca.Schemas.Question, where: q.execution_id == ^id)
    end

    # The probe's runs, read from the store: every one the test started.
    defp probe_runs(ctx) do
      import Ecto.Query

      Arca.Repo.all(
        from(e in Arca.Schemas.Execution,
          where: e.athanor_id == ^ctx.athanor_id and like(e.reference, "%question-probe%")
        )
      )
    end

    for {choice, answer} <- [allow_once: "allowed", dismiss: "denied"] do
      test "the page stays live while its run waits on the card, draws the card itself, and " <>
             "shows the run's result once it is #{answer}",
           %{conn: conn} do
        {view, _html} = mount_athanor(conn, @page)

        assert is_binary(start(view, ["DROP TABLE users"])), "the page answered the press"
        assert has_element?(view, "#run-going")
        assert has_element?(view, ~s(#run-form button[disabled]), "Running")

        card!(view)
        refute has_element?(view, "#run-result")

        choose(view, unquote(to_string(choice)))
        assert answers_shown(view) == [unquote(answer)]
        refute has_element?(view, "#run-going")
        refute has_element?(view, ~s([data-test="question"]))

        # What the person typed is still in the form.
        assert view |> element("#run-form textarea") |> render() =~ "DROP TABLE users"
      end
    end

    test "a run that asks nothing shows its result with no card", %{conn: conn} do
      {view, _html} = mount_athanor(conn, @page)

      assert is_binary(start(view, ["TRUNCATE users"]))
      assert answers_shown(view) == ["declined"]
      refute has_element?(view, ~s([data-test="question"]))
    end

    test "a second press while a run is going starts nothing", %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, @page)

      assert is_binary(start(view, ["DROP TABLE users"]))
      card!(view)
      assert is_binary(start(view, ["DROP TABLE logs"]))

      assert [_one] = probe_runs(ctx)

      assert [_one_card] =
               view
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query(~s([data-test="question"]))
               |> Enum.to_list()

      choose(view, "allow_once")
      assert answers_shown(view) == ["allowed"]
      assert [_one] = probe_runs(ctx)
    end

    test "a run whose page moved to another entry shows its result on neither page, " <>
           "and the other's form runs on its own",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, @page)
      assert is_binary(start(view, ["DROP TABLE users"]))
      card!(view)

      patch!(view, @other)
      assert has_element?(view, "h2", "r:local.run-probe:0.1.0")
      assert free?(view)

      # The first run, answered on its card, ends on Executions alone.
      choose(view, "allow_once")
      completed!(ctx)
      taken!(view)
      [%{id: id}] = probe_runs(ctx)
      assert [%{state: "allowed"}] = Arca.Repo.all(questions_of(id))
      assert free?(view)

      # The other reagent's own run shows on its page.
      view |> form("#run-form", %{"function" => "api#run", "args" => "{}"}) |> render_submit()
      wait_until(fn -> has_element?(view, "#run-result", "Completed") end, @run_ms, "its run")
      assert has_element?(view, "#run-result pre", ~s("ran": true))
    end

    test "a page that comes back to an entry while its run still goes shows its result " <>
           "on Executions alone",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, @page)
      assert is_binary(start(view, ["DROP TABLE users"]))
      card!(view)

      patch!(view, @other)
      patch!(view, @page)
      assert free?(view)

      choose(view, "allow_once")
      completed!(ctx)
      taken!(view)
      refute has_element?(view, "#run-result")
      assert free?(view)
    end

    test "a page closed while its run waits leaves the run to its end, answered on another screen",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, @page)
      assert is_binary(start(view, ["DROP TABLE users"]))
      card!(view)

      # The browser's connection gone: the page stops as a closed socket
      # stops it.
      {_ref, _topic, proxy} = view.proxy
      Process.unlink(proxy)
      page = Process.monitor(view.pid)
      GenServer.stop(view.pid, {:shutdown, :closed})
      assert_receive {:DOWN, ^page, :process, _pid, {:shutdown, :closed}}, @answered_ms

      {other, _html} = mount_athanor(conn, @page)
      card!(other)
      choose(other, "allow_once")

      completed!(ctx)
      [%{id: id}] = probe_runs(ctx)
      assert [%{state: "allowed"}] = Arca.Repo.all(questions_of(id))

      # Its result is on Executions, not on a page that did not start it.
      refute has_element?(other, "#run-result")
    end
  end

  describe "a reagent's permissions" do
    alias Cyfr.Test.QuestionFixtures, as: Q
    alias Sanctum.TestContext.Authenticator

    setup %{user: user} do
      Q.isolate!()
      Sanctum.Test.Newcomers.directory!()

      person =
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: user.user_id,
          athanor_id: seated_athanor().id,
          permissions: Sanctum.Context.person_permissions(),
          scope: :athanor,
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      %{person: person, reagent: Q.reagent!(person)}
    end

    @page "/compendium/r:local.tables:1.0.0"

    defp permission(view, action),
      do: element(view, ~s([data-test="permission"][data-action="#{action}"]))

    defp set!(view, action, values) do
      view
      |> form(~s([data-test="permission"][data-action="#{action}"] form), values)
      |> render_submit()
    end

    defp answers(view, action) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-action="#{action}"] [data-test="permission-answer"]))
      |> Enum.map(
        &{hd(LazyHTML.attribute(&1, "data-effect")), hd(LazyHTML.attribute(&1, "data-caller"))}
      )
    end

    test "lists each action the developer says it asks about, each with no answer kept", %{
      conn: conn
    } do
      {view, html} = mount_athanor(conn, @page)
      assert html =~ "The developer says tables asks you before each of these."

      assert has_element?(
               view,
               ~s([data-test="permission"][data-action="delete_table"] p),
               "tables wants to delete a table"
             )

      assert view
             |> element(~s([data-action="delete_rows"] [data-test="permission-none"]))
             |> has_element?()
    end

    test "answers that cannot be read are said as that, never as nothing declared", %{
      conn: conn
    } do
      {_html, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          Arca.Repo.query!("ALTER TABLE question_answers RENAME TO question_answers_unread")

          try do
            {view, html} = mount_athanor(conn, @page)
            send(self(), {:view, view, html})
          after
            Arca.Repo.query!("ALTER TABLE question_answers_unread RENAME TO question_answers")
          end
        end)

      assert_received {:view, view, html}
      assert has_element?(view, ~s([data-test="permissions-refusal"][role="alert"]))
      assert html =~ "Your answers for it could not be read"
      refute has_element?(view, ~s([data-test="permission"]))
    end

    test "sets an answer for anyone before any question, changes it, and removes it", %{
      conn: conn,
      person: person
    } do
      {view, _html} = mount_athanor(conn, @page)

      set!(view, "delete_rows", %{"effect" => "deny", "caller" => "any", "lasts" => "always"})
      assert answers(view, "delete_rows") == [{"deny", "any"}]
      assert render(view) =~ "Never allowed when anyone starts it"

      assert [%{line: "ask delete_rows", caller: "any", effect: "deny", until: nil}] =
               Q.standing(person)

      set!(view, "delete_rows", %{"effect" => "allow", "caller" => "any", "lasts" => "hour"})
      assert [%{effect: "allow", until: %DateTime{} = until}] = Q.standing(person)
      assert DateTime.diff(until, DateTime.utc_now(), :second) in 3500..3600
      assert answers(view, "delete_rows") == [{"allow", "any"}]

      # Its until is the person's own time, which reads in UTC until the
      # section's script shows it in their zone.
      assert view
             |> element(
               ~s(time[data-test="permission-until"][data-local][datetime="#{DateTime.to_iso8601(until)}"])
             )
             |> render() =~ Calendar.strftime(until, ">%Y-%m-%d %H:%M UTC<")

      view |> element(~s([data-test="permission-forget"])) |> render_click()
      assert Q.standing(person) == []
      assert answers(view, "delete_rows") == []
    end

    test "offers the callers its questions have had, and sets an answer for one of them", %{
      conn: conn,
      person: person,
      reagent: reagent
    } do
      {run, _ref} = Q.open!(person, reagent, caller: "agent:aqua")
      Q.end!(person, run, :withdrawn)
      {run, _ref} = Q.open!(person, reagent, caller: "unknown")
      Q.end!(person, run, :withdrawn)

      {view, html} = mount_athanor(conn, @page)
      assert html =~ "when the assistant aqua starts it"
      refute html =~ ~s(value="unknown")

      set!(view, "delete_table", %{
        "effect" => "allow",
        "caller" => "agent:aqua",
        "lasts" => "always"
      })

      # An allow for one caller needs the session alone.
      assert [%{caller: "agent:aqua", effect: "allow", until: nil}] = Q.standing(person)
      assert answers(view, "delete_table") == [{"allow", "agent:aqua"}]
      assert render(view) =~ "Allowed when the assistant aqua starts it, always"
    end

    # An answer for a run an API key started names the key as a question
    # card does (`Question.caller_words/2`): by the name the person gave
    # it, never by the end of its id.
    test "an answer for a key's runs names the key by its name", %{
      conn: conn,
      person: person,
      reagent: reagent
    } do
      name = "ci-#{System.unique_integer([:positive])}"

      :ok =
        Arca.ApiKeyStorage.create_key(
          person.instance,
          %{
            name: name,
            key_hash: :crypto.hash(:sha256, name),
            key_prefix: "cyfr_sk_",
            scope: "[]",
            ip_allowlist: nil,
            created_by: person.user_id,
            athanor_id: person.athanor_id
          },
          Arca.Test.Actor.issuance(person.user_id)
        )

      {:ok, %{id: id}} = Arca.ApiKeyStorage.get_key(Sanctum.Context.actor(person), name)
      caller = "key:" <> id
      {run, _ref} = Q.open!(person, reagent, caller: caller)
      Q.end!(person, run, :withdrawn)

      {view, html} = mount_athanor(conn, @page)
      assert html =~ "when the API key #{name} starts it"

      set!(view, "delete_table", %{"effect" => "allow", "caller" => caller, "lasts" => "always"})

      assert render(view) =~ "Allowed when the API key #{name} starts it, always"
      refute render(view) =~ "an API key (…"
    end

    test "allowing an action always for anyone asks for its confirmation, and is set once it is given",
         %{conn: conn, person: person, user: user} do
      authenticator = Sanctum.TestContext.passkey!(user.user_id)
      {view, _html} = mount_athanor(conn, @page)

      set!(view, "delete_table", %{"effect" => "allow", "caller" => "any", "lasts" => "always"})
      assert Q.standing(person) == []

      html = render(view)
      assert html =~ ~s(data-kind="confirmation")
      assert html =~ ~s(data-own="true")
      [_, ref] = Regex.run(~r/data-prompt-id="confirmation-([^"]+)"/, html)

      # Titled by what it allows, as the card's own confirmation is.
      assert has_element?(
               view,
               "#system-layer-title",
               "Always allow tables to delete a table, for everyone"
             )

      view |> element(~s([data-test="confirm-passkey"][phx-value-ref="#{ref}"])) |> render_click()
      assert_push_event(view, "system_layer:hop", %{layer: "system-layer", url: url})
      [_page, fragment] = String.split(url, "#", parts: 2)

      {:ok, request} =
        fragment |> Prima.SignIn.parse_fragment() |> elem(1) |> Prima.SignIn.decode()

      ctx = :sys.get_state(view.pid).socket.assigns.context
      account = Sanctum.TestContext.account!(ctx.user_id)

      assert {:ok, %{purpose: :confirm}} =
               Sanctum.SignIn.answer(
                 Arca.Test.SuiteBoot.instance(),
                 Authenticator.answer(authenticator, request, account.identifier),
                 {:session, ctx.session_token_hash},
                 entry: :loopback
               )

      Prima.Test.Wait.wait_until(
        fn -> answers(view, "delete_table") == [{"allow", "any"}] end,
        2_000,
        "the answer set after its confirmation"
      )

      assert [%{caller: "any", effect: "allow", until: nil}] = Q.standing(person)
    end

    test "marks an allow whose title was reworded, and lists apart an answer for an action no longer declared",
         %{conn: conn, person: person} do
      put = fn attrs ->
        {:ok, _row} =
          Arca.Questions.put_standing(
            Sanctum.Context.actor(person),
            Map.merge(
              %{
                publisher: "local",
                kind: "r",
                name: "tables",
                caller: "any",
                effect: "allow",
                until: nil
              },
              attrs
            ),
            verify: fn -> :ok end
          )
      end

      put.(%{
        line: "ask delete_table",
        declaration_digest:
          Prima.Manifest.Asks.digest(%{name: "delete_table", title: "drop a table"})
      })

      put.(%{
        line: "ask drop_database",
        declaration_digest:
          Prima.Manifest.Asks.digest(%{name: "drop_database", title: "drop a database"})
      })

      {view, _html} = mount_athanor(conn, @page)

      assert permission(view, "delete_table")
             |> has_element?()

      assert has_element?(
               view,
               ~s([data-action="delete_table"] [data-test="permission-reworded"])
             )

      assert has_element?(
               view,
               ~s([data-test="permissions-retired"] [data-test="permission-answer"])
             )

      refute has_element?(view, ~s([data-test="permission"][data-action="drop_database"]))
    end

    test "an answer set on an older version's page binds the words that page showed", %{
      conn: conn,
      person: person
    } do
      Q.reagent!(person, "tables", "2.0.0", [
        %{"name" => "delete_table", "title" => "delete every table"}
      ])

      {view, _html} = mount_athanor(conn, @page)

      assert has_element?(
               view,
               ~s([data-test="permission"][data-action="delete_table"] p),
               "tables wants to delete a table"
             )

      set!(view, "delete_table", %{"effect" => "allow", "caller" => "any", "lasts" => "hour"})

      assert [%{declaration_digest: digest}] = Q.standing(person)

      assert digest ==
               Prima.Manifest.Asks.digest(%{name: "delete_table", title: "delete a table"})
    end

    test "an answer whose words were reworded since the page showed them is refused", %{
      conn: conn,
      person: person
    } do
      {view, _html} = mount_athanor(conn, @page)

      # The version the page showed is replaced by one that rewords it. The
      # page reads the registry's change (`render/1` waits for it) before
      # the old version goes, and the answer is sent from the form it still
      # shows: the moment between a removal and the page reading it again.
      Q.reagent!(person, "tables", "2.0.0", [
        %{"name" => "delete_table", "title" => "delete every table"}
      ])

      render(view)

      {:ok, _} =
        Arca.EntryStorage.delete_entry(
          Sanctum.Context.actor(person),
          "tables",
          "1.0.0",
          "local",
          "r"
        )

      set!(view, "delete_table", %{"effect" => "allow", "caller" => "any", "lasts" => "hour"})
      assert Q.standing(person) == []

      assert has_element?(
               view,
               ~s([data-test="permission-error"]),
               "in the words you were shown"
             )
    end

    test "a permission given on the page's own card is listed at once", %{
      conn: conn,
      person: person,
      reagent: reagent
    } do
      {view, _html} = mount_athanor(conn, @page)
      {_run, ref} = Q.open!(person, reagent)

      Prima.Test.Wait.wait_until(
        fn -> has_element?(view, ~s([data-test="question"][data-ref="#{ref}"])) end,
        2_000,
        "the card"
      )

      view |> element(~s([data-choice="allow_always_this_caller"])) |> render_click()
      assert [_answer] = Q.standing(person)

      Prima.Test.Wait.wait_until(
        fn -> answers(view, "delete_table") == [{"allow", "person"}] end,
        2_000,
        "the list read again"
      )
    end

    # A second screen of the same person: another session of theirs, on a
    # page whose layer draws the card too.
    defp other_screen!(user) do
      other = log_in_user(Phoenix.ConnTest.build_conn(), user, claim: false)
      {view, _html} = mount_athanor(other, "/executions")
      view
    end

    defp card!(view, ref),
      do:
        Prima.Test.Wait.wait_until(
          fn -> has_element?(view, ~s([data-test="question"][data-ref="#{ref}"])) end,
          2_000,
          "the card"
        )

    defp card_gone!(view, ref),
      do:
        Prima.Test.Wait.wait_until(
          fn -> not has_element?(view, ~s([data-test="question"][data-ref="#{ref}"])) end,
          2_000,
          "the card gone"
        )

    test "a permission given on another screen is listed without a reload", %{
      conn: conn,
      user: user,
      person: person,
      reagent: reagent
    } do
      {view, _html} = mount_athanor(conn, @page)
      other = other_screen!(user)
      {_run, ref} = Q.open!(person, reagent)
      card!(view, ref)
      card!(other, ref)

      other |> element(~s([data-choice="allow_always_this_caller"])) |> render_click()
      assert [_answer] = Q.standing(person)

      Prima.Test.Wait.wait_until(
        fn -> answers(view, "delete_table") == [{"allow", "person"}] end,
        2_000,
        "the list read again"
      )
    end

    # The first screen busy while the question opens and is answered on
    # the second: it never draws the card, and still reads its list again.
    test "a permission given on another screen while this one was busy is listed without a reload",
         %{conn: conn, user: user, person: person, reagent: reagent} do
      {view, _html} = mount_athanor(conn, @page)
      other = other_screen!(user)

      :ok = :sys.suspend(view.pid)
      {_run, ref} = Q.open!(person, reagent)
      card!(other, ref)
      other |> element(~s([data-choice="allow_always_this_caller"])) |> render_click()
      assert [_answer] = Q.standing(person)
      :ok = :sys.resume(view.pid)

      Prima.Test.Wait.wait_until(
        fn -> answers(view, "delete_table") == [{"allow", "person"}] end,
        2_000,
        "the list read again"
      )

      refute has_element?(view, ~s([data-test="question"]))
    end

    test "an answer given once on another screen leaves the list as it was", %{
      conn: conn,
      user: user,
      person: person,
      reagent: reagent
    } do
      {view, _html} = mount_athanor(conn, @page)
      set!(view, "delete_rows", %{"effect" => "deny", "caller" => "any", "lasts" => "always"})
      other = other_screen!(user)
      {_run, ref} = Q.open!(person, reagent)
      card!(view, ref)

      other |> element(~s([data-choice="allow_once"])) |> render_click()
      card_gone!(view, ref)

      assert answers(view, "delete_table") == []
      assert answers(view, "delete_rows") == [{"deny", "any"}]
      assert [%{line: "ask delete_rows"}] = Q.standing(person)
    end

    test "an answer for another reagent's question leaves this page's list as it was", %{
      conn: conn,
      user: user,
      person: person
    } do
      other_reagent = Q.reagent!(person, "rows")
      {view, _html} = mount_athanor(conn, @page)
      other = other_screen!(user)
      {_run, ref} = Q.open!(person, other_reagent)
      card!(view, ref)

      other |> element(~s([data-choice="allow_always_this_caller"])) |> render_click()
      card_gone!(view, ref)

      assert [_answer] = Q.standing(person, "rows")
      assert answers(view, "delete_table") == []
      assert Q.standing(person) == []
    end

    test "a removal on another screen takes its answers off the list", %{
      conn: conn,
      ctx: ctx,
      person: person
    } do
      # Published, not shipped with the server, so it can be deleted.
      publish!(ctx, "removable", %{
        "name" => "removable",
        "version" => "1.0.0",
        "publisher" => "local",
        "asks" => Q.asks()
      })

      {view, _html} = mount_athanor(conn, "/compendium/r:local.removable:1.0.0")
      set!(view, "delete_table", %{"effect" => "allow", "caller" => "any", "lasts" => "hour"})
      assert answers(view, "delete_table") == [{"allow", "any"}]

      assert {:ok, _deleted} =
               PrismWeb.Ops.call_tool(person, "entry.delete", %{
                 "reference" => "r:local.removable:1.0.0",
                 "shown" => %{"registrations" => [], "answers" => true}
               })

      assert Q.standing(person, "removable") == []

      Prima.Test.Wait.wait_until(
        fn -> answers(view, "delete_table") == [] end,
        2_000,
        "the list read again"
      )
    end

    test "a version deleted while its page is open in two sessions shows as not found in both",
         %{conn: conn, ctx: ctx, user: user, person: person} do
      publish!(ctx, "deletable", %{"name" => "deletable", "version" => "1.0.0"})
      page = "/compendium/r:local.deletable:1.0.0"
      {view, _html} = mount_athanor(conn, page)
      other_conn = log_in_user(Phoenix.ConnTest.build_conn(), user, claim: false)
      {other, _html} = mount_athanor(other_conn, page)

      for v <- [view, other] do
        assert has_element?(v, ~s([data-test="function"][data-name="api#run"]))
        assert has_element?(v, "#run-form")
      end

      assert {:ok, _deleted} =
               PrismWeb.Ops.call_tool(person, "entry.delete", %{
                 "reference" => "r:local.deletable:1.0.0",
                 "shown" => %{"registrations" => [], "answers" => true}
               })

      # What a reload shows: the entry not found, no function and no Run.
      for v <- [view, other] do
        Prima.Test.Wait.wait_until(
          fn -> render(v) =~ "Entry not found" end,
          2_000,
          "the page read again"
        )

        refute has_element?(v, ~s([data-test="function"]))
        refute has_element?(v, "#run-form")
      end
    end

    test "a denial for an hour reads as one, and Never allowed is a denial that lasts", %{
      conn: conn
    } do
      {view, html} = mount_athanor(conn, @page)
      assert html =~ ~s(<option value="deny">Deny</option>)
      refute html =~ "Never allow</option>"

      set!(view, "delete_table", %{"effect" => "deny", "caller" => "any", "lasts" => "hour"})
      assert render(view) =~ "Denied when anyone starts it, until"
      refute render(view) =~ "Never allowed"

      set!(view, "delete_rows", %{"effect" => "deny", "caller" => "any", "lasts" => "always"})
      assert render(view) =~ "Never allowed when anyone starts it"
    end

    test "a time an answer lasts until is marked to show in the person's own time zone", %{
      conn: conn,
      person: person
    } do
      {view, _html} = mount_athanor(conn, @page)
      assert has_element?(view, ~s(#permissions[phx-hook="LocalTimes"]))

      set!(view, "delete_table", %{"effect" => "allow", "caller" => "any", "lasts" => "hour"})
      [%{until: until}] = Q.standing(person)

      assert [time] =
               view
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query(~s([data-action="delete_table"] time[data-local]))
               |> Enum.to_list()

      assert LazyHTML.attribute(time, "datetime") == [DateTime.to_iso8601(until)]
      assert render(view) =~ "Allowed when anyone starts it,"
    end

    test "each answer for an action no longer declared names its action", %{
      conn: conn,
      person: person
    } do
      for action <- ["drop_database", "drop_schema"] do
        {:ok, _row} =
          Arca.Questions.put_standing(
            Sanctum.Context.actor(person),
            %{
              publisher: "local",
              kind: "r",
              name: "tables",
              line: "ask " <> action,
              declaration_digest:
                Prima.Manifest.Asks.digest(%{name: action, title: "drop something"}),
              caller: "any",
              effect: "deny",
              until: nil
            },
            verify: fn -> :ok end
          )
      end

      {view, _html} = mount_athanor(conn, @page)

      rows =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-test="permissions-retired"] [data-test="permission-answer"]))
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))

      assert length(rows) == 2
      assert Enum.any?(rows, &(&1 =~ "drop_database:"))
      assert Enum.any?(rows, &(&1 =~ "drop_schema:"))
      assert Enum.uniq(rows) == rows
    end

    # A standing answer for a host line of `reacher!/1`'s reagent, written as a question's answer
    # leaves it: for the person, under the line's own digest.
    defp put_line!(person, line, attrs \\ %{}) do
      {:ok, row} =
        Arca.Questions.put_standing(
          Sanctum.Context.actor(person),
          Map.merge(
            %{
              publisher: "local",
              kind: "r",
              name: "reacher",
              line: line,
              declaration_digest: Sanctum.Questions.line_digest(line),
              caller: "person",
              effect: "allow",
              until: nil
            },
            attrs
          ),
          verify: fn -> :ok end
        )

      row
    end

    defp key!(person, name) do
      {:ok, entry} =
        Sanctum.TestContext.create_vault(person, %{
          name: name,
          kind: "api_key",
          provider_hint: "example.com",
          fields: %{"KEY" => "k"},
          destination: %{"hosts" => ["api.example.com"]}
        })

      entry
    end

    # A reagent that declares hosts, a pattern among them, a credential CYFR
    # attaches, a secret it reads itself and a storage path.
    defp reacher!(ctx) do
      publish!(ctx, "reacher", %{
        "name" => "reacher",
        "version" => "1.0.0",
        "publisher" => "local",
        "caps" => %{
          "egress" => %{"domains" => ["example.net", "api.example.com", "*.example.org"]},
          "storage" => %{"paths" => ["data/"], "actions" => ["read"]}
        },
        "needs" => %{
          "api_key" => %{
            "type" => "api_key:example.com",
            "reason" => "to ask",
            "fields" => ["KEY"],
            "hosts" => ["api.example.com"],
            "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}
          },
          "own" => %{
            "type" => "api_key:example.net",
            "reason" => "to sign",
            "fields" => ["OWN"],
            "hosts" => ["example.net"]
          }
        }
      })
    end

    test "a host line's answers are listed by what it reaches, a credential's by the entry " <>
           "it allows, each apart, and one is removed alone",
         %{conn: conn, person: person, ctx: ctx} do
      reacher!(ctx)
      work = key!(person, "work key")
      home = key!(person, "home key")
      credential = "credential api_key api.example.com"

      put_line!(person, "http api.example.com")
      put_line!(person, "storage read data/", %{effect: "deny"})
      put_line!(person, credential, %{vault_entry_id: work.id})
      put_line!(person, credential, %{vault_entry_id: home.id})

      {view, _html} = mount_athanor(conn, "/compendium/r:local.reacher:1.0.0")
      line = &~s([data-test="permission-line"][data-line="#{&1}"])

      assert has_element?(
               view,
               line.("http api.example.com") <> " p",
               "reacher wants to reach api.example.com"
             )

      assert has_element?(
               view,
               line.("storage read data/") <> " p",
               "reacher wants to read something under data/"
             )

      assert has_element?(view, line.("storage read data/"), "Never allowed when you start it")

      assert has_element?(
               view,
               line.(credential) <> " p",
               "reacher wants to use its api_key at api.example.com"
             )

      for entry <- [work, home] do
        assert has_element?(
                 view,
                 line.(credential) <>
                   ~s( [data-entry="#{entry.id}"] [data-test="permission-entry"]),
                 "with #{entry.name}"
               )
      end

      # No line is listed as an action, nor apart.
      refute has_element?(view, ~s([data-test="permissions-retired"]))

      view
      |> element(
        line.(credential) <> ~s( [data-entry="#{work.id}"] [data-test="permission-forget"])
      )
      |> render_click()

      refute has_element?(view, ~s([data-entry="#{work.id}"]))
      assert has_element?(view, ~s([data-entry="#{home.id}"]))

      assert [%{vault_entry_id: home_id}] =
               for(%{line: ^credential} = row <- Q.standing(person, "reacher"), do: row)

      assert home_id == home.id
    end

    test "every host line the manifest admits is listed, with no answer kept and beside one that is",
         %{conn: conn, person: person, ctx: ctx} do
      reacher!(ctx)
      put_line!(person, "http api.example.com")
      {view, _html} = mount_athanor(conn, "/compendium/r:local.reacher:1.0.0")

      lines =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-test="permission-line"]))
        |> LazyHTML.attribute("data-line")

      assert Enum.sort(lines) == [
               "credential api_key api.example.com",
               "http *.example.org",
               "http api.example.com",
               "http example.net",
               "secret own",
               "storage read data/"
             ]

      row = &~s([data-test="permission-line"][data-line="#{&1}"])

      assert has_element?(
               view,
               row.("http example.net") <> " p",
               "reacher wants to reach example.net"
             )

      assert has_element?(
               view,
               row.("http example.net") <> ~s( [data-test="permission-none"]),
               "No answer is kept. It asks you each time."
             )

      assert has_element?(view, row.("http api.example.com"), "Allowed when you start it")

      refute has_element?(
               view,
               row.("http api.example.com") <> ~s( [data-test="permission-none"])
             )

      # CYFR asks before these; no developer's claim stands over them.
      assert has_element?(
               view,
               ~s([data-test="permissions-reaches"]),
               "CYFR asks you before reacher does any of these."
             )

      refute has_element?(view, ~s([data-test="permissions-asks"]))
      refute has_element?(view, ~s([data-test="permissions-retired"]))
    end

    # CYFR refuses a host the manifest no longer names without asking, so an
    # answer kept for one, from an earlier version, is said as covering
    # nothing; one for a host a declared pattern names is asked about still.
    test "an answer kept for a host no longer declared stands apart, one under a pattern among the rest",
         %{conn: conn, person: person, ctx: ctx} do
      reacher!(ctx)

      for line <- ["http gone.example.com", "http a.example.org"],
          do: put_line!(person, line)

      put_line!(person, "credential api_key gone.example.com", %{effect: "deny"})

      {view, _html} = mount_athanor(conn, "/compendium/r:local.reacher:1.0.0")
      asked = &~s([data-test="permission-line"][data-line="#{&1}"])

      apart =
        &~s([data-test="permissions-retired"] [data-test="permission-answer"][data-line="#{&1}"])

      assert has_element?(
               view,
               asked.("http a.example.org"),
               "reacher wants to reach a.example.org"
             )

      refute has_element?(view, apart.("http a.example.org"))

      for {line, words} <- [
            {"http gone.example.com", "reach gone.example.com:"},
            {"credential api_key gone.example.com", "use its api_key at gone.example.com:"}
          ] do
        assert has_element?(view, apart.(line), words)
        refute has_element?(view, asked.(line))
      end

      assert has_element?(
               view,
               ~s([data-test="permissions-retired"] p),
               "reacher no longer asks about these, so these answers cover nothing."
             )
    end

    test "a reagent that declares no action and keeps no answer lists no permissions", %{
      conn: conn,
      ctx: ctx
    } do
      publish_reportable!(ctx)
      {view, _html} = mount_athanor(conn, "/compendium/r:local.reportable:1.0.0")
      refute has_element?(view, ~s([data-test="permissions"]))
    end
  end
end
