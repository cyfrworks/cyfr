# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.StreamsTest do
  @moduledoc """
  The gate's stream entry: a declared stream is admitted once, recorded
  once, and answered with a grant bounded by the stream's declaration and
  the caller's credential; an undeclared stream, a subject its grammar
  does not admit, a credential that has ended and every caller the gate
  refuses an operation are refused, each as one decision. A filtering
  stream opens for a frame alone, and a stream that is not a tincture's own
  opens for a frame only when the release it runs reads as a canvas: one read
  of the frame's release through the entry-facts port, made after every
  check of the caller, the thread's copy for a frame of a shared thread
  whatever its person installed, and any other answer refuses. The table the providers
  declare is the only source, and the gate names no bus.
  """

  # Plants providers into the operation table, flips the member's slot
  # and installs entry facts of its own.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Sanctum.Catalog
  alias Sanctum.Consent.Entries
  alias Sanctum.Context

  # The Compendium domain's facts, each read of a frame's release reported
  # to the process that made it.
  defmodule CountedFacts do
    @moduledoc false
    @behaviour Sanctum.Consent.Entries

    # Filling is not what this stand-in is for: the Compendium domain fills.
    @impl true
    defdelegate fill(instance, athanor, ctx, entry_kind), to: Compendium.ConsentFacts

    @impl true
    defdelegate get_entry(ctx, name, version, publisher, kind), to: Compendium.ConsentFacts

    @impl true
    defdelegate default_canvas(ctx), to: Compendium.ConsentFacts

    @impl true
    def frame_kind(%Context{frame: %{reference: reference}} = ctx) do
      send(self(), {:release_read, reference.name})
      Compendium.ConsentFacts.frame_kind(ctx)
    end
  end

  # The Compendium domain's facts, but for a placement it cannot read.
  defmodule PlacementUnavailable do
    @moduledoc false
    @behaviour Sanctum.Consent.Entries

    # Filling is not what this stand-in is for: the Compendium domain fills.
    @impl true
    defdelegate fill(instance, athanor, ctx, entry_kind), to: Compendium.ConsentFacts

    @impl true
    defdelegate get_entry(ctx, name, version, publisher, type), to: Compendium.ConsentFacts

    @impl true
    defdelegate default_canvas(ctx), to: Compendium.ConsentFacts

    @impl true
    def frame_kind(_ctx), do: {:error, :entry_facts_unavailable}
  end

  defmodule Probe do
    @moduledoc false
    @behaviour Prima.Provider

    @impl true
    def service, do: "probe"

    @impl true
    def tools, do: []

    @impl true
    def handle(_tool, _ctx, _args), do: {:error, :unreachable}

    @impl true
    def streams do
      [
        %Prima.Provider.Stream{
          name: "probe.deltas",
          topic: :execution_events,
          projection: ["seq", "delta"],
          subject: ~S"\Aexec_[a-z0-9]{1,16}\z",
          deadline_bound: 60
        }
      ]
    end
  end

  defmodule Held do
    @moduledoc false
    @behaviour Prima.Provider

    @impl true
    def service, do: "held"

    @impl true
    def tools, do: []

    @impl true
    def handle(_tool, _ctx, _args), do: {:error, :unreachable}

    @impl true
    def streams do
      [
        %Prima.Provider.Stream{
          name: "held.prompts",
          topic: :prompts,
          projection: ["ref"],
          subject: ~S"\A[A-Za-z0-9|_-]{1,64}\z",
          bind: :holder,
          deadline_bound: 60
        }
      ]
    end
  end

  defmodule Threaded do
    @moduledoc false
    @behaviour Prima.Provider

    @impl true
    def service, do: "threaded"

    @impl true
    def tools, do: []

    @impl true
    def handle(_tool, _ctx, _args), do: {:error, :unreachable}

    @impl true
    def streams do
      [
        %Prima.Provider.Stream{
          name: "threaded.rows",
          topic: :thread,
          projection: ["id"],
          subject: ~S"\A[A-Za-z0-9_-]{1,64}\z",
          bind: :thread,
          deadline_bound: 60
        }
      ]
    end
  end

  defmodule Twin do
    @moduledoc false
    @behaviour Prima.Provider

    @impl true
    def service, do: "twin"

    @impl true
    def tools, do: []

    @impl true
    def handle(_tool, _ctx, _args), do: {:error, :unreachable}

    @impl true
    def streams, do: Sanctum.Gate.StreamsTest.Probe.streams()
  end

  defmodule Malformed do
    @moduledoc false
    @behaviour Prima.Provider

    @impl true
    def service, do: "malformed"

    @impl true
    def tools, do: []

    @impl true
    def handle(_tool, _ctx, _args), do: {:error, :unreachable}

    @impl true
    def streams,
      do: [
        %Prima.Provider.Stream{
          name: "undotted",
          topic: :connections,
          projection: ["kind"],
          deadline_bound: 1
        }
      ]
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Cyfr.Test.Lease.keep!()
    {:ok, ctx: %{Sanctum.TestContext.local() | request_id: Prima.UUID7.request_id()}}
  end

  defp decisions(%Context{request_id: request_id}),
    do: Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.request_id == ^request_id))

  defp rows(%Context{request_id: request_id}),
    do: Arca.Repo.all(from(l in Arca.Schemas.CallLog, where: l.request_id == ^request_id))

  defp assert_one_refusal(ctx, class) do
    assert [decision] = decisions(ctx)
    assert decision.admission == "refused"
    assert decision.refusal_class == Atom.to_string(class)
    assert decision.plane == "external"
    decision
  end

  # A frame's context, as the frame-credential path establishes one, for
  # the version `name` 1.0.0 of the local publisher, at the release the
  # athanor holds of it (any release where it holds none).
  defp framed(ctx, name) do
    digest =
      case Entries.get_entry(ctx, name, "1.0.0", "local", "t") do
        {:ok, %{release_digest: release}} -> release
        _none -> "sha256:" <> String.duplicate("a", 64)
      end

    %{
      ctx
      | auth_method: :tincture,
        origin: :interactive,
        frame: %{
          id: "frc_streams",
          frame_id: "frm_streams",
          reference: %{publisher: "local", name: name, version: "1.0.0"},
          version_digest: digest,
          mode: :live
        }
    }
  end

  # A tincture version written as the registry holds one, past the publish
  # check, as a version installed before a rules change stands.
  defp tincture_row!(ctx, name, tincture) do
    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => tincture
    }

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Context.actor(ctx), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: "1.0.0",
        kind: "t",
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|testns",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    name
  end

  # A canvas reading both canvas-readable streams, one feed by its name.
  defp canvas_row!(ctx, name) do
    tincture_row!(ctx, name, %{
      "entry" => "index.html",
      "canvas" => %{"data" => ["runs.changes"], "feeds" => ["btc"]}
    })
  end

  # Runs `fun` with `facts` as the entry-facts port, restoring the
  # installed one however `fun` ends.
  defp with_facts(facts, fun) do
    real = Entries.impl!()
    Entries.install!(facts)

    try do
      fun.()
    after
      Entries.install!(real)
    end
  end

  describe "the table" do
    test "holds every provider's declared streams, the connections stream among them" do
      assert %Prima.Provider.Stream{topic: :connections, projection: ["kind"], subject: nil} =
               Enum.find(Catalog.streams(), &(&1.name == "connections.changes"))

      assert {:ok, {Opus.ToolServers.Provider, %Prima.Provider.Stream{}}} =
               Catalog.lookup_stream("connections.changes")

      assert Catalog.streams() == Enum.sort_by(Catalog.streams(), & &1.name)
      assert Catalog.lookup_stream("nobody.declares") == :miss
    end

    test "a planted provider's streams join it, and leave with it" do
      Catalog.with_providers([Probe], fn ->
        assert {:ok, {Probe, %{topic: :execution_events}}} = Catalog.lookup_stream("probe.deltas")
      end)

      assert Catalog.lookup_stream("probe.deltas") == :miss
    end

    test "one name declared by two providers refuses the table, naming the stream" do
      assert_raise RuntimeError, ~r/stream declarations failed.*probe\.deltas/s, fn ->
        Catalog.with_providers([Probe, Twin], fn -> :ok end)
      end

      assert Catalog.lookup_stream("probe.deltas") == :miss
      assert {:ok, _entry} = Catalog.lookup_stream("connections.changes")
    end

    test "a malformed declaration refuses the table" do
      assert_raise RuntimeError, ~r/stream declarations failed.*Malformed/s, fn ->
        Catalog.with_providers([Malformed], fn -> :ok end)
      end
    end

    test "the gate's stream entry names no bus" do
      code =
        "../../../../sanctum/lib/sanctum/streams.ex"
        |> Path.expand(__DIR__)
        |> Prima.Test.SourceTree.code_lines()
        |> Enum.map_join("\n", &elem(&1, 0))

      assert code =~ "defmodule Sanctum.Streams"
      refute String.contains?(code, "Cyfr.Bus")
      refute String.contains?(code, "PubSub")
    end
  end

  describe "an admitted open" do
    test "answers a grant on the declared key and records one decision, closed as succeeded",
         %{ctx: ctx} do
      before = DateTime.utc_now()

      assert {:ok, %Prima.StreamGrant{} = grant} =
               Sanctum.Gate.open_stream(ctx, "connections.changes")

      assert grant.topic == :connections
      assert grant.projection == ["kind"]
      assert grant.subject == nil
      assert "sgr_" <> _ = grant.grant_id

      # The declared bound, from the open: a day.
      assert DateTime.diff(grant.deadline, before, :second) in 86_399..86_401

      assert [decision] = decisions(ctx)
      assert decision.tool == "stream:connections.changes"
      assert decision.admission == "admitted"
      assert decision.completion == "succeeded"
      assert decision.athanor_id == ctx.athanor_id

      assert [row] = rows(ctx)
      assert row.id == decision.call_id
      assert row.via == Prima.Via.to_wire(ctx.via)
      assert row.status == "success"
    end

    test "every open is a decision of its own", %{ctx: ctx} do
      assert {:ok, first} = Sanctum.Gate.open_stream(ctx, "connections.changes", nil)
      assert {:ok, second} = Sanctum.Gate.open_stream(ctx, "connections.changes", nil)
      refute first.grant_id == second.grant_id

      assert [a, b] = decisions(ctx)
      refute a.call_id == b.call_id
    end

    test "a subject the grammar admits is carried on the grant", %{ctx: ctx} do
      Catalog.with_providers([Probe], fn ->
        assert {:ok, grant} = Sanctum.Gate.open_stream(ctx, "probe.deltas", "exec_abc1")
        assert grant.subject == "exec_abc1"
        assert grant.topic == :execution_events
        assert grant.projection == ["seq", "delta"]
      end)
    end
  end

  describe "a stream bound to its holder" do
    test "takes the holder's own user id when the open names no subject", %{ctx: ctx} do
      Catalog.with_providers([Held], fn ->
        assert {:ok, grant} = Sanctum.Gate.open_stream(ctx, "held.prompts")
        assert grant.subject == ctx.user_id
        assert grant.topic == :prompts

        # Naming one's own id is the same grant's subject.
        assert {:ok, %{subject: subject}} =
                 Sanctum.Gate.open_stream(ctx, "held.prompts", ctx.user_id)

        assert subject == ctx.user_id
      end)
    end

    test "refuses another person's id as the subject, as a subject it does not take",
         %{ctx: ctx} do
      Catalog.with_providers([Held], fn ->
        assert {:error, %Prima.Refusal{class: :invalid_argument, message: message}} =
                 Sanctum.Gate.open_stream(ctx, "held.prompts", "usr_someone_else")

        assert message == "The stream held.prompts does not take that subject"
      end)

      assert_one_refusal(ctx, :invalid_argument)
    end

    test "refuses a holder that names no person", %{ctx: ctx} do
      nobody = %{ctx | user_id: nil}

      Catalog.with_providers([Held], fn ->
        assert {:error, %Prima.Refusal{class: :invalid_argument, message: message}} =
                 Sanctum.Gate.open_stream(nobody, "held.prompts")

        assert message =~ "names no person"
      end)
    end

    test "the prompt stream is declared bound to its holder" do
      assert {:ok, {Cyfr.Providers.Prompts, stream}} = Catalog.lookup_stream("prompt.changes")
      assert stream.bind == :holder
      assert stream.topic == :prompts
      assert stream.projection == ["kind", "ref", "fact", "expires_at"]
      assert stream.deadline_bound == 86_400
    end
  end

  describe "a stream bound to the frame's thread" do
    test "takes the thread of the caller's frame opening, and refuses another", %{ctx: ctx} do
      bound = %{framed(ctx, canvas_row!(ctx, "threaded")) | frame_thread: "thread_x"}

      Catalog.with_providers([Threaded], fn ->
        assert {:ok, %{subject: "thread_x", topic: :thread}} =
                 Sanctum.Gate.open_stream(bound, "threaded.rows")

        assert {:ok, %{subject: "thread_x"}} =
                 Sanctum.Gate.open_stream(bound, "threaded.rows", "thread_x")

        assert {:error, %Prima.Refusal{class: :invalid_argument, message: message}} =
                 Sanctum.Gate.open_stream(bound, "threaded.rows", "thread_y")

        assert message == "The stream threaded.rows does not take that subject"
      end)
    end

    test "refuses a frame bound to no thread, and a caller from no frame, whatever it names",
         %{ctx: ctx} do
      unbound = %{framed(ctx, canvas_row!(ctx, "threaded")) | frame_thread: :unbound}

      Catalog.with_providers([Threaded], fn ->
        for caller <- [unbound, ctx], subject <- [nil, "thread_x"] do
          assert {:error, %Prima.Refusal{class: :invalid_argument, message: message}} =
                   Sanctum.Gate.open_stream(caller, "threaded.rows", subject)

          assert message =~ "bound to none"
        end
      end)
    end
  end

  describe "a frame's state and tells" do
    @shared_canvas "shared-canvas"

    # A canvas reading a thread's cards, its state and its tells.
    defp state_canvas!(ctx, name) do
      tincture_row!(ctx, name, %{
        "entry" => "index.html",
        "canvas" => %{"data" => ["cards.changes", "frame.state", "frame.told"]}
      })
    end

    @visited "visited-app"

    # An app reading its state and tells.
    defp app_row!(ctx, name) do
      tincture_row!(ctx, name, %{
        "entry" => "index.html",
        "streams" => [%{"name" => "frame.state"}, %{"name" => "frame.told"}]
      })
    end

    # Ada's app `@visited`, shared with everyone, and Bob, who visits it:
    # nothing of it is installed in Bob's athanor.
    defp visit_page! do
      owner = Cyfr.Test.ShareFixtures.person!("Ada")
      visitor = Cyfr.Test.ShareFixtures.person!("Bob")
      app_row!(owner.ctx, @visited)

      {:ok, share} =
        Sanctum.TestContext.confirming(
          owner.ctx,
          &Sanctum.Shares.create(&1, %{audience: "everyone", tincture: "t:local.#{@visited}"})
        )

      %{owner: owner, visitor: visitor, share: share}
    end

    # The visitor's frame of the share, bound to no thread, at the owner's
    # release of it (`visit_page!/0`'s).
    defp visiting(%{owner: owner, visitor: visitor, share: share}) do
      {:ok, %{release_digest: release}} =
        Entries.get_entry(owner.ctx, @visited, "1.0.0", "local", "t")

      caller = bound(visitor.ctx, @visited, :unbound)
      %{caller | frame: Map.merge(caller.frame, %{version_digest: release, share_id: share.id})}
    end

    # A canvas's frame bound to `thread`, its credential row `frc_streams`.
    defp bound(ctx, name, thread),
      do: %{framed(ctx, name) | frame_thread: thread, frame_credential: "frc_streams"}

    # A person seated in a shared thread whose page is the shared canvas,
    # as a placement leaves it: the row naming the release, and the
    # thread's copy of its declaration where the thread keeps it. Nothing
    # of it is installed in the person's athanor.
    defp shared_page! do
      base = Path.join(System.tmp_dir!(), "streams_page_#{System.unique_integer([:positive])}")
      # The restore is registered before the change.
      Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})
      ExUnit.Callbacks.on_exit(fn -> File.rm_rf(base) end)

      person = Cyfr.Test.ShareFixtures.person!("Viewer")
      thread = Cyfr.Test.ShareFixtures.thread!([person.user.id], "Planners")

      manifest = %{
        "name" => @shared_canvas,
        "version" => "1.0.0",
        "publisher" => "local",
        "tincture" => %{
          "entry" => "index.html",
          "canvas" => %{"data" => ["cards.changes", "frame.state", "frame.told"]}
        }
      }

      digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, "page"), case: :lower)
      {:ok, release} = Compendium.ReleaseDigest.compute(digest, manifest)
      {:ok, dir} = Arca.SharedThreads.page_dir(thread.id, release)

      :ok =
        Arca.put(
          Prima.Actor.system(Arca.Test.SuiteBoot.instance()),
          dir ++ ["manifest.json"],
          Jason.encode!(manifest)
        )

      {1, _} =
        Arca.Repo.update_all(
          from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
          set: [
            page_ref: "t:local.#{@shared_canvas}:1.0.0",
            page_digest: release,
            page_by: person.user.id
          ]
        )

      %{person: person, thread: thread, release: release}
    end

    # The person's frame of the shared canvas bound to `thread`, at `release`.
    defp shared(person, thread, release) do
      framed = bound(person.ctx, @shared_canvas, thread.id)
      %{framed | frame: %{framed.frame | version_digest: release}}
    end

    test "take the frame's scope, admitted with no subject and refused with its own or another",
         %{ctx: ctx} do
      canvas = state_canvas!(ctx, "state-canvas")
      athanor = ctx.athanor_id

      for {thread, scope} <- [
            {"thread_0190f3a2-7b1c-7d2e-8f3a-1b2c3d4e5f70",
             "thread_0190f3a2-7b1c-7d2e-8f3a-1b2c3d4e5f70"},
            {"daily", "daily:" <> athanor}
          ],
          {stream, topic} <- [{"frame.state", :frame_state}, {"frame.told", :frame_told}] do
        caller = bound(ctx, canvas, thread)

        assert {:ok, %{topic: ^topic, subject: ^scope}} =
                 Sanctum.Gate.open_stream(caller, stream)

        for named <- [scope, "thread_another"] do
          assert {:error, %Prima.Refusal{class: :invalid_argument, message: message}} =
                   Sanctum.Gate.open_stream(caller, stream, named)

          assert message == "The stream #{stream} does not take that subject"
        end
      end
    end

    test "the scope is read from the credential row: a workspace thread, the shelf, a shared thread",
         %{ctx: ctx} do
      athanor = ctx.athanor_id
      thread = "thread_0190f3a2-7b1c-7d2e-8f3a-1b2c3d4e5f70"
      shared = Prima.UUID7.generate_id("sth")
      writer = {:frame, "frc_streams"}

      assert {:ok, %{scope: ^thread, athanor_id: ^athanor, writer: ^writer}} =
               Sanctum.Streams.scope(bound(ctx, "any", thread))

      assert {:ok, %{scope: "daily:" <> ^athanor, athanor_id: ^athanor, writer: ^writer}} =
               Sanctum.Streams.scope(bound(ctx, "any", "daily"))

      assert {:ok, %{scope: ^shared, athanor_id: nil, writer: ^writer}} =
               Sanctum.Streams.scope(bound(ctx, "any", shared))

      tincture = Arca.FrameState.tincture_scope(Context.actor(ctx), "local", "any")

      assert {:ok, %{scope: ^tincture, athanor_id: ^athanor, writer: ^writer}} =
               Sanctum.Streams.scope(bound(ctx, "any", :unbound))

      validation = bound(ctx, "any", thread)
      validation = %{validation | frame: %{validation.frame | mode: :validation}}

      for caller <- [ctx, validation],
          do: assert({:error, :not_found} = Sanctum.Streams.scope(caller))
    end

    test "an app's frame of no thread is granted its tincture's scope on the tincture's rows, " <>
           "with no subject, and refused with one, its own or another",
         %{ctx: ctx} do
      app = app_row!(ctx, "state-app")
      caller = bound(ctx, app, :unbound)
      scope = Arca.FrameState.tincture_scope(Context.actor(ctx), "local", app)

      for {stream, row, base} <- [
            {"frame.state", :tincture_state, "tincture_state:"},
            {"frame.told", :tincture_told, "tincture_told:"}
          ] do
        assert {:ok, %Prima.StreamGrant{topic: ^row, subject: ^scope} = grant} =
                 Sanctum.Gate.open_stream(caller, stream)

        topic = Cyfr.Bus.granted_topic(Context.actor(caller), grant)
        assert String.ends_with?(topic, ":" <> base <> scope)
        refute topic =~ "tenant:"

        for named <- [scope, Arca.FrameState.tincture_scope(Context.actor(ctx), "local", "other")] do
          assert {:error, %Prima.Refusal{class: :invalid_argument, message: message}} =
                   Sanctum.Gate.open_stream(caller, stream, named)

          assert message == "The stream #{stream} does not take that subject"
        end
      end

      # An app still opens no other stream that declares a shape.
      assert {:error, %Prima.Refusal{class: :forbidden, reason: :canvas_stream}} =
               Sanctum.Gate.open_stream(caller, "runs.changes")
    end

    test "a visit's frame is granted its share's tincture's scope in the owner's athanor, the " <>
           "owner's window's, with no subject, and refused with one" do
      %{owner: owner} = page = visit_page!()
      caller = visiting(page)
      scope = Arca.FrameState.tincture_scope(Context.actor(owner.ctx), "local", @visited)

      assert {:ok, %{scope: ^scope, athanor_id: athanor}} = Sanctum.Streams.scope(caller)
      assert athanor == owner.ctx.athanor_id

      # The visitor's own window of the same tincture is another scope.
      assert {:ok, %{scope: own}} =
               Sanctum.Streams.scope(%{caller | frame: Map.delete(caller.frame, :share_id)})

      refute own == scope

      for {stream, row} <- [{"frame.state", :tincture_state}, {"frame.told", :tincture_told}] do
        assert {:ok, %Prima.StreamGrant{topic: ^row, subject: ^scope}} =
                 Sanctum.Gate.open_stream(caller, stream)

        for named <- [scope, own] do
          assert {:error, %Prima.Refusal{class: :invalid_argument}} =
                   Sanctum.Gate.open_stream(caller, stream, named)
        end
      end
    end

    test "a visit's frame is refused every other stream, the visitor's own athanor's among them" do
      page = visit_page!()
      caller = visiting(page)

      for stream <- ["files.changes", "vault.changes", "cards.changes", "runs.changes"] do
        assert {:error,
                %Prima.Refusal{class: :forbidden, reason: :canvas_stream, message: message}} =
                 Sanctum.Gate.open_stream(caller, stream)

        assert message =~ "alone", stream
      end
    end

    test "a visit's grant ends at the revalidation after a revoke: the scope and both streams " <>
           "are refused" do
      %{owner: owner, share: share} = page = visit_page!()
      caller = visiting(page)
      assert {:ok, _grant} = Sanctum.Gate.open_stream(caller, "frame.state")

      {:ok, _revoked} =
        Sanctum.TestContext.confirming(
          owner.ctx,
          &Sanctum.Shares.revoke(&1, share.id, Map.take(share, [:audience, :thread_id]))
        )

      assert {:error, :not_found} = Sanctum.Streams.scope(caller)

      for stream <- ["frame.state", "frame.told"] do
        assert {:error, %Prima.Refusal{}} = Sanctum.Gate.open_stream(caller, stream)
      end
    end

    test "a shared thread's frame rides its thread's instance rows, never a tenant's" do
      %{person: person, thread: thread, release: release} = shared_page!()
      caller = shared(person, thread, release)
      shared = thread.id

      for {stream, row, base} <- [
            {"cards.changes", :shared_thread_cards, "shared_thread:"},
            {"frame.state", :shared_thread_state, "shared_thread_state:"},
            {"frame.told", :shared_thread_told, "shared_thread_told:"}
          ] do
        assert {:ok, %Prima.StreamGrant{topic: ^row, subject: ^shared} = grant} =
                 Sanctum.Gate.open_stream(caller, stream)

        topic = Cyfr.Bus.granted_topic(Context.actor(caller), grant)
        assert String.ends_with?(topic, ":" <> base <> shared)
        refute topic =~ "tenant:"
      end
    end

    test "an own thread's frame keeps the row each stream declares", %{ctx: ctx} do
      canvas = state_canvas!(ctx, "own-canvas")
      own = bound(ctx, canvas, "thread_0190f3a2-7b1c-7d2e-8f3a-1b2c3d4e5f70")

      for {stream, row} <- [
            {"cards.changes", :cards},
            {"frame.state", :frame_state},
            {"frame.told", :frame_told}
          ],
          do:
            assert({:ok, %Prima.StreamGrant{topic: ^row}} = Sanctum.Gate.open_stream(own, stream))
    end

    test "a shared thread's frame reads nothing of the viewer's athanor" do
      %{person: person, thread: thread, release: release} = shared_page!()
      caller = shared(person, thread, release)

      for stream <- ["files.changes", "vault.changes"] do
        assert {:error,
                %Prima.Refusal{class: :forbidden, reason: :canvas_stream, message: message}} =
                 Sanctum.Gate.open_stream(caller, stream)

        assert message =~ "alone"
      end

      assert {:ok, %{topic: :shared_thread_cards}} =
               Sanctum.Gate.open_stream(caller, "cards.changes")
    end

    test "a shared thread's frame is admitted from the thread's copy, with nothing installed" do
      %{person: person, thread: thread, release: release} = shared_page!()
      caller = shared(person, thread, release)

      assert {:error, :not_found} =
               Entries.get_entry(person.ctx, @shared_canvas, "1.0.0", "local", "t")

      for stream <- ["cards.changes", "frame.state", "frame.told"] do
        assert {:ok, %Prima.StreamGrant{}} = Sanctum.Gate.open_stream(caller, stream)
      end
    end

    test "a shared thread's frame is admitted from the thread's copy, not the viewer's own install of another release" do
      %{person: person, thread: thread, release: release} = shared_page!()

      # The viewer installed the same tincture and version, an app at
      # another release: their registry is never read for the frame.
      mine =
        tincture_row!(person.ctx, @shared_canvas, %{
          "entry" => "index.html",
          "streams" => [%{"name" => "runs.changes"}]
        })

      {:ok, %{release_digest: installed}} =
        Entries.get_entry(person.ctx, mine, "1.0.0", "local", "t")

      refute installed == release

      for stream <- ["cards.changes", "frame.state", "frame.told"] do
        assert {:ok, %Prima.StreamGrant{}} =
                 Sanctum.Gate.open_stream(shared(person, thread, release), stream)
      end

      # A frame on the viewer's own release is not the thread's page.
      assert {:error, %Prima.Refusal{class: :forbidden, reason: :canvas_stream}} =
               Sanctum.Gate.open_stream(shared(person, thread, installed), "frame.state")
    end

    test "a shared thread's frame is refused once its page is no longer the thread's" do
      %{person: person, thread: thread, release: release} = shared_page!()
      caller = shared(person, thread, release)
      assert {:ok, _grant} = Sanctum.Gate.open_stream(caller, "frame.state")

      {1, _} =
        Arca.Repo.update_all(
          from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
          set: [page_digest: "sha256:" <> String.duplicate("b", 64)]
        )

      for stream <- ["cards.changes", "frame.state", "frame.told"] do
        assert {:error, %Prima.Refusal{class: :forbidden, reason: :canvas_stream}} =
                 Sanctum.Gate.open_stream(caller, stream)
      end
    end
  end

  describe "a filtering stream" do
    test "opens for a canvas's frame, its subject on the grant and the feeds topic its key", %{
      ctx: ctx
    } do
      canvas = canvas_row!(ctx, "home-canvas")

      assert {:ok, %Prima.StreamGrant{} = grant} =
               Sanctum.Gate.open_stream(framed(ctx, canvas), "feed.results", "btc")

      assert grant.topic == :feeds
      assert grant.subject == "btc"

      assert grant.projection ==
               ~w(binding feed revision at result label actions)

      assert [%{admission: "admitted"}] = decisions(ctx)
    end

    test "is refused for an MCP key and a paired device, before anything else", %{
      ctx: ctx
    } do
      callers = [
        mcp_key: %{
          ctx
          | auth_method: :api_key,
            api_key_id: "key_streams",
            origin: :programmatic
        },
        device: %{ctx | auth_method: :device, client_id: "cli_streams", origin: :interactive}
      ]

      for {who, caller} <- callers do
        assert {:error,
                %Prima.Refusal{
                  class: :forbidden,
                  reason: :canvas_stream,
                  stage: :admission,
                  message: message
                }} = Sanctum.Gate.open_stream(caller, "feed.results", "btc"),
               "#{who} opened feed.results"

        assert message =~ "feed.results"
        assert message =~ "(canvas_stream)"
      end

      # Each refusal is one decision, and a stream that declares a shape
      # but does not filter still opens for each of them, with no registry
      # read: a context without a frame is no frame's to judge.
      assert length(decisions(ctx)) == 2
      assert Enum.all?(decisions(ctx), &(&1.refusal_class == "forbidden"))

      with_facts(CountedFacts, fn ->
        for {who, caller} <- callers do
          assert {:ok, %{topic: :executions}} = Sanctum.Gate.open_stream(caller, "runs.changes"),
                 "#{who} was refused runs.changes"
        end
      end)

      refute_received {:release_read, _}
    end
  end

  describe "a stream that is not the tincture's own" do
    test "opens for a canvas's frame, both streams, with one read of its release each", %{
      ctx: ctx
    } do
      canvas = canvas_row!(ctx, "home-canvas")

      with_facts(CountedFacts, fn ->
        assert {:ok, %{topic: :feeds, subject: "btc"}} =
                 Sanctum.Gate.open_stream(framed(ctx, canvas), "feed.results", "btc")

        assert_received {:release_read, "home-canvas"}
        refute_received {:release_read, _}

        assert {:ok, %{topic: :executions}} =
                 Sanctum.Gate.open_stream(framed(ctx, canvas), "runs.changes")

        assert_received {:release_read, "home-canvas"}
        refute_received {:release_read, _}
      end)

      assert [%{admission: "admitted"}, %{admission: "admitted"}] = decisions(ctx)
    end

    test "is refused for a frame whose version is an app, one decision each", %{
      ctx: ctx
    } do
      # Installed straight in the registry, so the rules never ran on it.
      app =
        tincture_row!(ctx, "app-feeds", %{
          "frame" => %{"capabilities" => ["pointer_lock"]},
          "entry" => "index.html",
          "streams" => [
            %{"name" => "runs.changes"},
            %{"name" => "connections.changes"}
          ]
        })

      # Its release reads, and is not a canvas.
      assert Entries.frame_kind(framed(ctx, app)) == {:ok, :app}

      for name <- ["runs.changes", "connections.changes"] do
        assert {:error,
                %Prima.Refusal{
                  class: :forbidden,
                  reason: :canvas_stream,
                  stage: :admission,
                  message: message
                }} = Sanctum.Gate.open_stream(framed(ctx, app), name),
               "an app's frame opened #{name}"

        assert message ==
                 "The stream #{name} is not the tincture's own, and a frame opens it only " <>
                   "when the frame's version reads as a canvas (canvas_stream)"
      end

      assert [refused, refused_too] = decisions(ctx)

      for decision <- [refused, refused_too] do
        assert decision.admission == "refused"
        assert decision.refusal_class == "forbidden"
        assert decision.reason =~ "(canvas_stream)"
      end

      assert Enum.sort([refused.tool, refused_too.tool]) ==
               ["stream:connections.changes", "stream:runs.changes"]
    end

    test "is refused for a frame whose reference names no row, or a declaration the rules refuse",
         %{ctx: ctx} do
      # Written past the publish check: a placement the rules no longer
      # name is no canvas, whatever it once was.
      refused =
        tincture_row!(ctx, "desk-dash", %{
          "frame" => %{"placement" => "desktop"},
          "entry" => "index.html",
          "streams" => [%{"name" => "runs.changes"}]
        })

      assert Entries.frame_kind(framed(ctx, refused)) == {:error, :refused}

      assert {:error, :not_found} =
               Entries.get_entry(ctx, "nobody-installed", "1.0.0", "local", "t")

      for name <- ["nobody-installed", refused],
          {stream, subject} <- [{"feed.results", "btc"}, {"runs.changes", nil}] do
        assert {:error, %Prima.Refusal{class: :forbidden, reason: :canvas_stream}} =
                 Sanctum.Gate.open_stream(framed(ctx, name), stream, subject),
               "#{name}'s frame opened #{stream}"
      end

      assert length(decisions(ctx)) == 4
      assert Enum.all?(decisions(ctx), &(&1.admission == "refused"))
    end

    test "is refused while the frame's placement cannot be read", %{ctx: ctx} do
      canvas = canvas_row!(ctx, "home-canvas")

      with_facts(PlacementUnavailable, fn ->
        assert {:error, %Prima.Refusal{class: :forbidden, reason: :canvas_stream}} =
                 Sanctum.Gate.open_stream(framed(ctx, canvas), "runs.changes")
      end)

      # With the placement answered again, the same frame opens it.
      assert {:ok, %{topic: :executions}} =
               Sanctum.Gate.open_stream(framed(ctx, canvas), "runs.changes")
    end

    test "reads no row for a caller refused by an earlier check", %{ctx: ctx} do
      canvas = canvas_row!(ctx, "home-canvas")
      frame = framed(ctx, canvas)

      refused = [
        guest: {Context.enter_guest(frame), :forbidden},
        signed_out: {%{frame | authenticated: false}, :unauthenticated},
        no_athanor: {%{frame | athanor_id: nil}, :unauthenticated},
        ended:
          {%{frame | credential_deadline: DateTime.add(DateTime.utc_now(), -1)}, :unauthenticated}
      ]

      with_facts(CountedFacts, fn ->
        for {who, {caller, class}} <- refused do
          assert {:error, %Prima.Refusal{class: ^class}} =
                   Sanctum.Gate.open_stream(caller, "runs.changes"),
                 "#{who} was not refused"
        end

        # A subject the stream does not take is refused before the read too.
        assert {:error, %Prima.Refusal{class: :invalid_argument}} =
                 Sanctum.Gate.open_stream(frame, "feed.results", "BTC:usd")

        Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)

        assert {:error, %Prima.Refusal{class: :not_owner}} =
                 Sanctum.Gate.open_stream(frame, "runs.changes")

        Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
      end)

      refute_received {:release_read, _}
    end
  end

  describe "the grant's deadline" do
    test "is the credential's when the credential ends first", %{ctx: ctx} do
      credential = DateTime.add(DateTime.utc_now(), 30, :second)
      ctx = %{ctx | credential_deadline: credential}

      assert {:ok, grant} = Sanctum.Gate.open_stream(ctx, "connections.changes")
      assert grant.deadline == credential
    end

    test "is the stream's bound when the credential outlives it", %{ctx: ctx} do
      ctx = %{ctx | credential_deadline: DateTime.add(DateTime.utc_now(), 3_600, :second)}

      Catalog.with_providers([Probe], fn ->
        before = DateTime.utc_now()
        assert {:ok, grant} = Sanctum.Gate.open_stream(ctx, "probe.deltas", "exec_1")
        assert DateTime.diff(grant.deadline, before, :second) in 59..61
      end)
    end

    test "a credential already past its deadline opens nothing", %{ctx: ctx} do
      ctx = %{ctx | credential_deadline: DateTime.add(DateTime.utc_now(), -1, :second)}

      assert {:error, %Prima.Refusal{stage: :admission, class: :unauthenticated}} =
               Sanctum.Gate.open_stream(ctx, "connections.changes")

      assert_one_refusal(ctx, :unauthenticated)
    end

    test "a grant ends at its deadline" do
      now = DateTime.utc_now()

      grant = %Prima.StreamGrant{
        topic: :connections,
        projection: ["kind"],
        subject: nil,
        deadline: DateTime.add(now, 1, :second),
        grant_id: "sgr_x"
      }

      refute Prima.StreamGrant.expired?(grant, now)
      assert Prima.StreamGrant.expired?(grant, DateTime.add(now, 1, :second))
    end
  end

  describe "a refused open is one decision" do
    test "an undeclared stream, as an undeclared operation is refused", %{ctx: ctx} do
      assert {:error, %Prima.Refusal{stage: :admission, class: :not_found} = refusal} =
               Sanctum.Gate.open_stream(ctx, "nobody.declares")

      assert refusal.message =~ "nobody.declares"
      decision = assert_one_refusal(ctx, :not_found)
      assert decision.tool == "stream:nobody.declares"
      assert [%{via: via, status: "error"}] = rows(ctx)
      assert via == Prima.Via.to_wire(ctx.via)
    end

    test "a subject no declaration takes is in no row, and one its stream takes is as sent",
         %{ctx: ctx} do
      Catalog.with_providers([Probe], fn ->
        for name <- ["nobody.declares", "connections.changes", "probe.deltas"],
            do: {:error, _refused} = Sanctum.Gate.open_stream(ctx, name, "sk-subject-canary")

        {:ok, _grant} = Sanctum.Gate.open_stream(ctx, "probe.deltas", "exec_1")
      end)

      rows = rows(ctx)
      refute inspect(rows, limit: :infinity, printable_limit: :infinity) =~ "sk-subject-canary"
      refute inspect(decisions(ctx), limit: :infinity) =~ "sk-subject-canary"

      subjects = for %{input: input} <- rows, do: Jason.decode!(input)["subject"]

      assert Enum.sort(subjects) ==
               Enum.sort(["exec_1" | List.duplicate(%{"not_kept_bytes" => 17}, 3)])
    end

    test "a subject the grammar does not admit, or none where one is required", %{ctx: ctx} do
      Catalog.with_providers([Probe], fn ->
        for subject <- ["exec_ABC", "exec_1\nx", "other", nil] do
          assert {:error, %Prima.Refusal{class: :invalid_argument}} =
                   Sanctum.Gate.open_stream(ctx, "probe.deltas", subject)
        end
      end)

      assert {:error, %Prima.Refusal{class: :invalid_argument}} =
               Sanctum.Gate.open_stream(ctx, "connections.changes", "a subject")

      assert length(decisions(ctx)) == 5
      assert Enum.all?(decisions(ctx), &(&1.refusal_class == "invalid_argument"))
    end

    test "a guest-planed context", %{ctx: ctx} do
      guest = Context.enter_guest(ctx)

      assert {:error, %Prima.Refusal{stage: :admission, class: :forbidden}} =
               Sanctum.Gate.open_stream(guest, "connections.changes")

      assert_one_refusal(ctx, :forbidden)
    end

    test "a member that lost its slot writes no decision to the file it does not hold, and counts it lost",
         %{ctx: ctx} do
      handler = {__MODULE__, make_ref()}
      test = self()

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :sanctum, :decision, :lost],
          fn _event, measurements, metadata, _config ->
            send(test, {:lost, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)

      assert {:error, %Prima.Refusal{class: :not_owner, reason: :control_plane_lost}} =
               Sanctum.Gate.open_stream(ctx, "connections.changes")

      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
      assert_receive {:lost, %{count: 1}, %{stage: :append}}, 1_000
      refute_received {:lost, _measurements, _metadata}
      assert decisions(ctx) == []
    end

    test "a caller that is not signed in", %{ctx: ctx} do
      ctx = %{ctx | authenticated: false}

      assert {:error, %Prima.Refusal{class: :unauthenticated}} =
               Sanctum.Gate.open_stream(ctx, "connections.changes")

      assert_one_refusal(ctx, :unauthenticated)
    end

    test "a caller in no athanor, which has no topic to be granted", %{ctx: ctx} do
      ctx = %{ctx | athanor_id: nil}

      assert {:error, %Prima.Refusal{class: :unauthenticated, reason: :no_athanor}} =
               Sanctum.Gate.open_stream(ctx, "connections.changes")

      # No tenant to file a row under: the decision alone.
      assert_one_refusal(ctx, :unauthenticated)
      assert rows(ctx) == []
    end
  end
end
