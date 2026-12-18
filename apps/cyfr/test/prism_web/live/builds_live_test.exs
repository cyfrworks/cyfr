# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.BuildsLiveTest do
  @moduledoc """
  The Builds page's compile form: it offers only what a build compiles,
  keeps the entry chosen, and shows a refusal in Output. Over it the page
  names the athanor's builds in flight, read as it opens and as each
  starts and stops.
  """
  use PrismWeb.ConnCase, async: false

  alias Cyfr.Test.ScriptedBuilder

  setup %{conn: conn} do
    # A validation spends the caller's budget of ten a minute, and every
    # test here is the same caller: each starts with the budget whole.
    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
    conn = log_in_user(conn, test_user())
    {view, _html} = mount_athanor(conn, "/builds")
    {:ok, conn: conn, view: view}
  end

  # A tincture from a built template in the person's athanor, and its
  # build held by the scripted builds service until `:continue` is sent to
  # the handler: `{the build's task, the handler}`.
  defp held_build!(ctx, name) do
    {:ok, _} = Compendium.Scaffold.create(ctx, name, "t", "0.1.0", template: "vite")
    reference = "t:local.#{name}:0.1.0"

    ScriptedBuilder.script([
      {:stream,
       [
         {:hold, self()},
         {:result,
          %{
            language: :javascript,
            target_type: :tincture,
            outputs: %{"index.html" => "<html><head></head><body></body></html>"},
            diagnostics: []
          }}
       ]}
    ])

    build = Task.async(fn -> Compendium.Builds.compile(ctx, reference) end)
    assert_receive {:scripted_builder, :holding, handler}, 5_000
    {build, handler}
  end

  defp gone?(view, reference) do
    not has_element?(view, "#builds-in-flight", reference)
  end

  test "a page opened while a build runs names it, one started after beside it, and each goes as it ends",
       %{conn: conn, view: view} do
    Cyfr.Test.Sandbox.stop_work_on_exit()
    ScriptedBuilder.start!()
    ctx = :sys.get_state(view.pid).socket.assigns.context
    refute has_element?(view, "#builds-in-flight")

    {first, first_handler} = held_build!(ctx, "first-app")

    # Opened after the build's start was announced: the page reads what
    # runs, hearing nothing of it.
    {opened, _html} = mount_athanor(conn, "/builds")
    assert words(opened) == "Building now: t:local.first-app:0.1.0"

    {second, second_handler} = held_build!(ctx, "second-app")

    Prima.Test.Wait.wait_until(
      fn -> not gone?(opened, "t:local.second-app:0.1.0") end,
      5_000,
      "the build started under the open page to be named"
    )

    assert words(opened) == "Building now: t:local.first-app:0.1.0, t:local.second-app:0.1.0"

    send(first_handler, :continue)
    Task.await(first, 30_000)

    Prima.Test.Wait.wait_until(
      fn -> gone?(opened, "t:local.first-app:0.1.0") end,
      5_000,
      "the ended build to leave the page"
    )

    assert words(opened) == "Building now: t:local.second-app:0.1.0"

    send(second_handler, :continue)
    Task.await(second, 30_000)

    Prima.Test.Wait.wait_until(
      fn -> not has_element?(opened, "#builds-in-flight") end,
      5_000,
      "the last build's end to leave none named"
    )

    ScriptedBuilder.await_builds()
  end

  defp words(view) do
    view
    |> element("#builds-in-flight")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  @plain "t:local.plain-app:0.1.0"
  @built "t:local.built-app:0.1.0"

  # A vanilla tincture and one from a built template, in the athanor the
  # page mounts, then the page read again.
  defp two_tinctures!(conn) do
    ctx =
      Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(),
        user_id: "_test",
        athanor_id: seated_athanor().id,
        scope: :athanor,
        via: :system
      )

    {:ok, _} = Compendium.Scaffold.create(ctx, "plain-app", "t", "0.1.0")
    {:ok, _} = Compendium.Scaffold.create(ctx, "built-app", "t", "0.1.0", template: "react")
    {view, _html} = mount_athanor(conn, "/builds")
    view
  end

  defp offered(view, ref),
    do: has_element?(view, ~s(select[name="reference"] option[value="#{ref}"]))

  test "a vanilla tincture is not offered to Compile; one from a built template is",
       %{conn: conn} do
    view = two_tinctures!(conn)

    assert {offered(view, @plain), offered(view, @built)} == {false, true}
  end

  test "a tincture compile would refuse for its lockfile is not offered either", %{conn: conn} do
    ctx =
      Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(),
        user_id: "_test",
        athanor_id: seated_athanor().id,
        scope: :athanor,
        via: :system
      )

    {:ok, _} = Compendium.Scaffold.create(ctx, "manifest-only", "t", "0.1.0")
    dir = Compendium.EntryPath.version_dir("t", "local", "manifest-only", "0.1.0")
    :ok = Arca.put(Sanctum.Context.actor(ctx), dir ++ ["package.json"], ~s({"name":"m"}))
    {view, _html} = mount_athanor(conn, "/builds")

    # The facade answers as compile's own check does, and the picker asks it.
    refute Compendium.compiles?(ctx, "t:local.manifest-only:0.1.0")
    refute offered(view, "t:local.manifest-only:0.1.0")
  end

  test "a refused compile says why in Output, and the entry stays chosen", %{conn: conn} do
    view = two_tinctures!(conn)

    # A page read before the tincture lost its package manifest still sends it.
    render_submit(view, "compile", %{"reference" => @plain})

    Prima.Test.Wait.wait_until(fn -> has_element?(view, ~s([data-test="build-refusal"])) end)

    # The refusal as compile gave it: a suite runs no builds service, so it
    # is that one here, and No package.json found on a CYFR that has one.
    assert view |> element(~s([data-test="build-refusal"])) |> render() =~
             ~r/Build failed: \S/

    # The notice is true of a refusal that has no log.
    assert has_element?(view, "#flash-error", "Build failed. The reason is in Output.")

    render_submit(view, "compile", %{"reference" => @built})
    assert has_element?(view, ~s(option[value="#{@built}"][selected]))

    # The build ends, whichever way, before the test does.
    Prima.Test.Wait.wait_until(fn -> not (render(view) =~ "Building...") end)
  end

  # A refusal holds the build's whole log: the notice stands over the page,
  # so it says in a line that the build failed and where the reason is.
  test "a failed build's log is read in Output, line by line, and never in the notice",
       %{view: view} do
    log = "Compilation failed (exit 101): output: error[E0433]\noutput:   at src/lib.rs:3:5"
    send(view.pid, {:build_complete, {:error, log}})

    notice = element(view, "#flash-error")
    assert render(notice) =~ "Build failed. The reason is in Output."
    refute render(notice) =~ "E0433"
    # The element's own markup: a match on its text runs the lines together.
    assert view |> element(~s([data-test="build-refusal"].whitespace-pre-wrap)) |> render() =~ log
  end

  # The placeholder is submitted like any choice, so a compile with
  # nothing chosen is answered rather than dropped. A browser submits no
  # value for a disabled option, which this test's form submission does
  # not model, so the option's markup is asserted too.
  test "Compile with nothing chosen says to choose an entry", %{view: view} do
    assert has_element?(view, ~s(select[name="reference"] option[value=""]))
    refute has_element?(view, ~s(select[name="reference"] option[value=""][disabled]))

    refute render(view) =~ "Please select an entry first."
    html = view |> form(~s(form[phx-submit="compile"])) |> render_submit()
    assert html =~ "Please select an entry first."
  end

  # Validate's answer is drawn in Output, valid or not and why, as the
  # command line prints it: a component by its size and digest, a core
  # module refused in the sentence registration refuses it with.
  test "Validate shows its answer in Output: a component is valid, a core module is not, and why",
       %{view: view} do
    Prima.Test.RateLimiter.reset!()
    component = <<0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00>>

    view
    |> form(~s(form[phx-submit="validate"]), %{"wasm_base64" => Base.encode64(component)})
    |> render_submit()

    valid = view |> element(~s([data-test="validate-answer"])) |> render()
    assert valid =~ "Valid: a WebAssembly component of 8 bytes"
    assert valid =~ Prima.Digest.sha256(component)

    core = <<0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00>>

    view
    |> form(~s(form[phx-submit="validate"]), %{"wasm_base64" => Base.encode64(core)})
    |> render_submit()

    invalid = view |> element(~s([data-test="validate-answer"])) |> render()
    assert invalid =~ "Not valid: The binary is a core WebAssembly module, not a component"
    refute invalid =~ "Valid: a WebAssembly component"
  end

  # A refused validate is drawn in Output as the refusal it was, in place
  # of any earlier answer.
  test "Validate replaces the last success with the owner's refusal", %{view: view} do
    Prima.Test.RateLimiter.reset!()
    render_submit(view, "validate", %{"wasm_base64" => "AGFzbQ0AAQA="})
    assert has_element?(view, "#build-log", "Valid: a WebAssembly component")
    render_submit(view, "validate", %{"wasm_base64" => "!"})
    refute has_element?(view, "#build-log", "Valid: a WebAssembly component")
    assert has_element?(view, "#build-log", "Invalid base64 encoding")
  end

  test "Validate shows the first refusal in Output", %{view: view} do
    Prima.Test.RateLimiter.reset!()
    render_submit(view, "validate", %{"wasm_base64" => "!"})
    refute render(view) =~ "No build output yet"
    assert has_element?(view, "#build-log", "Invalid base64 encoding")
  end
end
