# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.CanvasTest do
  @moduledoc """
  The `canvas` tool: Compendium's, with five operations whose kinds,
  planes and permission are the operation table's — the two reads and the
  write on both planes, activation and restore from outside any chain —
  and no consent or resource annotation. Each action is
  `Compendium.Canvas`'s, and each refusal is one of `Prima.Refusal`'s
  classes: `invalid_argument` for a shape, size or grammar, `not_found`
  for a canvas, `conflict` for a name another tincture holds or a stale
  document, `forbidden` with its code at the end of its sentence, and the
  fixed `not_owner`.
  """

  use ExUnit.Case, async: false

  alias Compendium.Providers.Canvas
  alias Sanctum.Context

  @files %{"index.html" => "<html><head></head><body>markets</body></html>"}

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Arca.Cache.init()

    base = Path.join(System.tmp_dir!(), "canvas_tool_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      File.rm_rf!(base)
    end)

    {:ok, ctx: person_ctx()}
  end

  defp person_ctx do
    Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
      athanor_id: Sanctum.TestContext.athanor_id(),
      permissions: Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
    |> Sanctum.TestContext.via(:prism)
  end

  defp call(ctx, action, args \\ %{}),
    do: Canvas.handle("canvas", ctx, Map.put(args, "action", action))

  defp write_args(overrides \\ %{}) do
    Map.merge(
      %{"name" => "markets", "template" => "vanilla", "files" => @files},
      overrides
    )
  end

  defp operations do
    [tool] = Canvas.tools()
    Map.new(tool.operations, &{&1.action, &1})
  end

  describe "the declaration" do
    test "five operations, with the operation table's kinds, planes and permission" do
      [tool] = Canvas.tools()
      assert tool.name == "canvas"
      assert Canvas.service() == "compendium"

      ops = operations()
      assert Enum.sort(Map.keys(ops)) == ~w(activate catalog restore versions write)

      assert {ops["catalog"].kind, ops["catalog"].planes, ops["catalog"].permission} ==
               {:read, [:external, :in_chain], nil}

      assert {ops["versions"].kind, ops["versions"].planes, ops["versions"].permission} ==
               {:read, [:external, :in_chain], nil}

      assert {ops["write"].kind, ops["write"].planes, ops["write"].permission} ==
               {:write, [:external, :in_chain], :execute}

      assert {ops["activate"].kind, ops["activate"].planes, ops["activate"].permission} ==
               {:write, [:external], nil}

      assert {ops["restore"].kind, ops["restore"].planes, ops["restore"].permission} ==
               {:write, [:external], nil}

      # As the layout's operations, none carries a consent or resource
      # annotation: the agent's consent names the keys it reaches.
      for {action, op} <- ops do
        assert {op.consent, op.resource} == {nil, nil}, action
      end
    end

    # A canvas runs no operation: a write that declares controls is refused
    # by the call's own arguments, naming the key, before it reaches the
    # canvas.
    test "write takes no controls: a call naming them is refused, naming the key" do
      [tool] = Canvas.tools()
      control = %{"id" => "pause", "label" => "Pause", "operation" => "schedule.pause"}
      args = write_args(%{"action" => "write", "controls" => [control]})

      assert Prima.Operation.cast(tool, args) ==
               {:error, {:invalid_argument, "Unknown field: controls"}}

      assert {:ok, _} = Prima.Operation.cast(tool, Map.delete(args, "controls"))
    end

    test "each takes the arguments the table names, the canvas block's parts optional, and JSON as a JSON value" do
      args = fn action -> Map.new(operations()[action].args, &{&1.name, &1}) end

      assert args.("catalog") == %{}
      assert Map.keys(args.("versions")) == ["canvas"]
      desktop = Prima.Manifest.Tincture.desktop_keys()
      assert Enum.sort(Map.keys(args.("write"))) == Enum.sort(~w(files name template) ++ desktop)
      assert Enum.sort(Map.keys(args.("activate"))) == ~w(canvas frame outcome version)
      assert Map.keys(args.("restore")) == ["canvas"]

      for action <- ~w(versions write activate restore), {name, arg} <- args.(action) do
        assert arg.required == name not in desktop, "#{action}.#{arg.name}"
      end

      for key <- ~w(data feeds prefs params acts),
          do: assert(args.("write")[key].type == :json)

      assert args.("write")["chrome"].type == :string
      assert args.("write")["template"].enum == ~w(vanilla react)

      # An object from each file's path to its text, every text bulk
      # content: a log records each file by its size and digest.
      assert {:map, %Prima.Arg{type: :string, bulk: true}} = args.("write")["files"].type

      assert args.("activate")["outcome"].enum == ~w(ready not_ready died)

      # No word of the module a canvas no longer has, in any description.
      for {_action, op} <- operations(), arg <- op.args do
        refute arg.description =~ ~r/module|toolkit|tree/, "#{op.action}.#{arg.name}"
      end
    end

    test "the provider is rostered after the layout's, so the gate serves it, and activation " <>
           "and restore never from a chain" do
      providers = Application.fetch_env!(:sanctum, :tool_providers)
      assert Canvas in providers

      assert Enum.find_index(providers, &(&1 == Canvas)) ==
               Enum.find_index(providers, &(&1 == Compendium.Providers.Layout)) + 1

      assert {:ok, {Canvas, _meta}} = Sanctum.Catalog.lookup("canvas")

      for action <- ~w(catalog versions write),
          do: assert(Sanctum.Catalog.chain_reachable?("canvas", action))

      for action <- ~w(activate restore),
          do: refute(Sanctum.Catalog.chain_reachable?("canvas", action))
    end
  end

  describe "the actions" do
    test "catalog answers the readable streams and nothing else", %{ctx: ctx} do
      assert {:ok, %{streams: streams} = catalog} = call(ctx, "catalog")
      assert Map.keys(catalog) == [:streams]
      assert call(ctx, "catalog") == Compendium.Canvas.catalog(ctx)

      shape = fn name ->
        {:ok, {_provider, stream}} = Sanctum.Catalog.lookup_stream(name)
        stream.shape
      end

      person = ~S"\Ausr_[A-Za-z0-9_-]{1,128}\z"
      feed = ~S"\A[a-z0-9][a-z0-9-]{0,47}\z"
      scope = ~S"\A[A-Za-z0-9_:-]{1,160}\z"

      # Each with its delivery: the field an item is keyed by, the kind it
      # leaves as, the kinds answered with a fresh picture, and the seconds
      # a picture stands.
      assert streams ==
               for(
                 {name, subject, filter, {key, removal, reread, stale_after}} <- [
                   {"activity.changes", nil, nil, {"id", "ended", [], 900}},
                   {"attention.changes", person, nil, {"id", "removed", [], 300}},
                   {"cards.changes", ~S"\A[A-Za-z0-9_-]{1,128}\z", nil,
                    {"id", nil, ["reset"], 900}},
                   {"entries.changes", nil, nil,
                    {"ref", "removed", ~w(installed pushed changed), 900}},
                   {"feed.results", feed, "feed", {"binding", nil, [], 900}},
                   {"files.changes", nil, nil, {"id", "removed", ["removed"], 900}},
                   {"frame.state", scope, nil, {"key", "removed", [], 900}},
                   {"frame.told", scope, nil, {nil, nil, [], 900}},
                   {"runs.changes", nil, nil, {"execution_id", nil, [], 900}},
                   {"schedule_runs.changes", nil, nil, {"occurrence_id", nil, [], 900}},
                   {"schedules.changes", nil, nil, {"schedule_id", "removed", [], 900}},
                   {"system.changes", nil, nil, {nil, nil, [], 300}},
                   {"threads.changes", person, nil, {"id", "removed", [], 900}},
                   {"vault.changes", nil, nil, {"name", "removed", [], 900}}
                 ],
                 do: %{
                   name: name,
                   subject: subject,
                   shape: shape.(name),
                   filter: filter,
                   # A tell is never stored: its stream has no picture to read.
                   refresh: name != "frame.told",
                   key: key,
                   removal: removal,
                   reread: reread,
                   stale_after: stale_after
                 }
               )

      # Every one carries a revision and a time, and no other field more.
      for %{shape: %{"fields" => fields}} <- streams do
        assert fields["revision"] == %{"type" => "integer", "nullable" => false}
        assert fields["at"] == %{"type" => "time", "nullable" => false}
      end
    end

    test "write, versions and restore answer through the tool", %{ctx: ctx} do
      assert {:ok, %{canvas: "markets", version: "0.1.0", reference: "t:local.markets:0.1.0"}} =
               call(ctx, "write", write_args())

      assert {:ok, %{canvas: "t:local.markets", document: %{allocated: "0.1.0"}, revision: 1}} =
               call(ctx, "versions", %{"canvas" => "t:local.markets"})

      assert {:error, {:not_found, "Kept version of canvas", "t:local.markets"}} =
               call(ctx, "restore", %{"canvas" => "t:local.markets"})
    end

    test "an unknown tool is refused" do
      assert Canvas.handle("canvases", person_ctx(), %{"action" => "catalog"}) ==
               {:error, :unknown_tool}
    end
  end

  describe "the refusals" do
    test "each is one of the table's classes", %{ctx: ctx} do
      class = fn {:error, reason} -> Prima.Refusal.classify(reason).class end

      # A shape, a size or a grammar.
      for args <- [
            write_args(%{"name" => "Markets"}),
            write_args(%{"template" => "vite"}),
            write_args(%{"files" => %{"app.js" => "// no page"}}),
            write_args(%{"files" => Map.put(@files, "big.js", String.duplicate("a", 524_288))}),
            write_args(%{"data" => ["x"]}),
            write_args(%{"data" => "runs.changes"})
          ] do
        assert class.(call(ctx, "write", args)) == :invalid_argument
      end

      assert class.(call(ctx, "versions", %{"canvas" => "t:local.absent"})) == :not_found

      assert class.(
               call(ctx, "activate", %{
                 "canvas" => "t:local.markets",
                 "version" => "1.0.0",
                 "frame" => "frm_never_trialled",
                 "outcome" => "ready"
               })
             ) == :not_found

      assert class.(call(ctx, "restore", %{"canvas" => "t:local.absent"})) == :not_found

      assert class.(call(ctx, "activate", %{"canvas" => "t:local.markets", "outcome" => "won"})) ==
               :invalid_argument

      # A stale document is a conflict, as a name another tincture holds is.
      assert class.({:error, {:conflict, "the canvas's versions changed"}}) == :conflict
      assert class.({:error, :not_owner}) == :not_owner

      forbidden = %Prima.Refusal{
        class: :forbidden,
        reason: :not_validated,
        message: "That frame holds no validation credential (not_validated)"
      }

      assert Prima.Refusal.classify(forbidden) == forbidden
    end

    test "the gate answers the tool's refusal, classed with the sentence the tool wrote",
         %{ctx: ctx} do
      assert {:error, {:not_found, "Canvas", "t:local.absent"} = absent} =
               Sanctum.Gate.call_external("canvas", ctx, %{
                 "action" => "versions",
                 "canvas" => "t:local.absent"
               })

      assert %Prima.Refusal{class: :not_found, message: "Canvas not found: t:local.absent"} =
               Prima.Refusal.classify(absent)

      assert {:error, {:invalid_argument, sentence} = unreadable} =
               Sanctum.Gate.call_external(
                 "canvas",
                 ctx,
                 Map.put(
                   write_args(%{"data" => ["connections.changes"]}),
                   "action",
                   "write"
                 )
               )

      assert %Prima.Refusal{class: :invalid_argument, message: ^sentence} =
               Prima.Refusal.classify(unreadable)

      assert sentence =~ "connections.changes, which a canvas cannot read"
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    test "every action of canvas declares what it answers" do
      [tool] = Canvas.tools()
      assert Enum.all?(tool.operations, &match?([_ | _], Prima.Operation.entries(&1)))
    end

    # A caller shown one action of canvas learns of no other from the
    # words of its arguments and answers. Field names are no description,
    # and the tool's own description is not one of them.
    test "a view of one action names no other action in any description" do
      [tool] = Canvas.tools()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        words = described(Prima.Operation.restrict(tool, [action]))
        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end

      # The answers' words are among those read: a word only an answer of
      # versions says.
      assert "frame" in described(Prima.Operation.restrict(tool, ["versions"]))
    end

    test "each success is its declared entry", %{ctx: ctx} do
      held = &Prima.Test.Answers.assert_answer(Canvas, "canvas", &1, &2, &3)

      held.("catalog", "catalog", call(ctx, "catalog"))
      held.("write", "version", call(ctx, "write", write_args()))
      held.("versions", "document", call(ctx, "versions", %{"canvas" => "t:local.markets"}))
    end

    # A trial spends a validation credential minted for a session's
    # caller, so this one is a signed-in person's, as the canvas's own
    # tests are.
    test "a trial and a restore are their declared entries" do
      credential_windows!()
      ctx = session_ctx!()
      held = &Prima.Test.Answers.assert_answer(Canvas, "canvas", &1, &2, &3)
      trial = &call(ctx, "activate", trial_args!(ctx, &1, &2))

      {:ok, %{version: v1}} = call(ctx, "write", write_args())
      assert %{activated: true} = held.("activate", "trial", trial.(v1, "ready"))

      {:ok, %{version: v2}} = call(ctx, "write", write_args())

      assert %{activated: false, document: %{failed: %{}}} =
               held.("activate", "trial", trial.(v2, "not_ready"))

      held.("versions", "document", call(ctx, "versions", %{"canvas" => "t:local.markets"}))
      assert %{activated: true} = held.("activate", "trial", trial.(v2, "ready"))

      assert %{document: %{working: ^v1, kept: ^v2}} =
               held.(
                 "restore",
                 "restored",
                 call(ctx, "restore", %{"canvas" => "t:local.markets"})
               )
    end
  end

  defp described(view) do
    [view.input_schema, Map.get(view, :output_schema)]
    |> descriptions()
    |> Enum.join(" ")
    |> String.downcase()
    |> String.split(~r/[^a-z_]+/)
  end

  defp descriptions(%{} = schema) do
    Enum.flat_map(schema, fn
      {"description", text} when is_binary(text) -> [text]
      {_key, value} -> descriptions(value)
    end)
  end

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []

  # A glass's trial of `version` of the canvas markets: a hidden frame's
  # validation credential, minted for the version's release digest.
  defp trial_args!(ctx, version, outcome) do
    {:ok, %{"release_digest" => digest}} =
      Compendium.inspect_entry(ctx, "t:local.markets:#{version}")

    frame = "frm_#{System.unique_integer([:positive])}_trial"

    {:ok, _credential} =
      Sanctum.TinctureAuth.mint_validation_credential(
        ctx,
        %{publisher: "local", name: "markets", version: version},
        digest,
        frame
      )

    %{"canvas" => "t:local.markets", "version" => version, "frame" => frame, "outcome" => outcome}
  end

  defp session_ctx! do
    {local, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    athanor_id = Sanctum.Test.People.athanor!(user).id
    {:ok, session} = Sanctum.TestContext.create_session(%{local | athanor_id: athanor_id})

    {:ok, established} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: athanor_id,
        entry: :loopback,
        via: :screen
      )

    %{established | client_ip: "127.0.0.1"}
  end

  # The frame credential's windows a mint reads, restored when the case
  # ends.
  defp credential_windows! do
    previous = Arca.PlatformSettings.installed()

    on_exit(fn ->
      if previous,
        do: Arca.PlatformSettings.install_defaults!(previous),
        else: Arca.PlatformSettings.uninstall()
    end)

    Arca.PlatformSettings.install_defaults!(
      Map.merge(previous || %{}, %{
        "asset_credential_window_s" => %{default: 3_600, stale: :serve},
        "frame_credential_deadline_s" => %{default: 900, stale: :serve}
      })
    )
  end
end
