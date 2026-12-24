# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.FrameSocketTest do
  @moduledoc """
  A frame's stream connection (`Emissary.Web.FrameSocket`): one
  connection carries every stream a frame subscribes to, each answered
  `subscribed` and its events tagged with its stream and subject, never
  naming the bus topic its grant admits; an unsubscribed stream frees its
  place at once, so a frame at the cap opens the next immediately; the
  connection carries at most the wire's subscriptions and is one frame's,
  a canvas's on its own path alone, where another frame's bearer is
  refused before its version is read or any charge is made; a stream
  bound to its holder is each person's own; a message that does not read
  closes it, one whose number reads refuses that subscription alone; a
  frame suspended or revoked ends each subscription at its announcement,
  a standing announcement about its person when revalidation refuses, and
  the next revalidation once its credential stops standing unannounced;
  a connection that falls too far behind ends every subscription with the
  overflow refusal, and hands a canvas-readable stream a fresh picture
  instead; such a stream keeps the delivery contract: its picture ends
  with a snapshot no item of it outranks, a change of a reread kind is
  answered with one fresh picture, at its bound the picture is read again
  and a read that fails is told stale once, and a resync is read only
  under the frame's context established again; a newer connection of the frame replaces the older,
  an idle one closes; each subscribe's bearer is read as a request's,
  while an admitted subscription is held to the row up to its own bound;
  a stream's refresh comes first, marked, and one that cannot be read
  ends it; a filtering stream delivers only its subject's payloads; an
  app's stream is kept when its frame is established again; an app reads
  what the schedules it asked for answered, and nobody else does; a validation
  trial is answered from fixtures, a feed's from the
  binding the athanor holds, and holds nothing; and over a real listener
  eight streams share one connection, and a message over the wire's bound
  closes it.
  """

  # Mints and suspends frame credentials, writes platform settings and
  # meters rates, all of them process-wide.
  use CyfrWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Cyfr.Bus.FrameTold
  alias Cyfr.Test.FrameSocket, as: Socket
  alias Emissary.Web.FrameSocket
  alias Prima.Canvas.Shape
  alias Prima.TinctureWire
  alias Sanctum.TinctureAuth

  # A provider of two streams on the feeds topic, filtered by the feed's
  # name as their subject: one whose refresh publishes a live event of the
  # same revision before it answers, the event a refresh races, and one
  # whose refresh cannot be read.
  defmodule Racing do
    @moduledoc false
    @behaviour Prima.Provider

    @impl true
    def service, do: "racing"

    @impl true
    def tools, do: []

    @impl true
    def handle(_tool, _ctx, _args), do: {:error, :unreachable}

    @impl true
    def streams do
      for {name, refresh} <- [{"racing.results", :refresh}, {"racing.broken", :broken}] do
        %Prima.Provider.Stream{
          name: name,
          topic: :feeds,
          projection: ~w(binding feed revision at result label actions),
          subject: ~S"\A[a-z0-9][a-z0-9-]{0,47}\z",
          deadline_bound: 60,
          refresh: {__MODULE__, refresh},
          filter: "feed"
        }
      end
    end

    def refresh(ctx, subject) do
      actor = Sanctum.Context.actor(ctx)
      current = Emissary.Web.FrameSocketTest.envelope(subject, 1, 10)

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.feeds(actor),
          Cyfr.Bus.FeedPublished.new(actor, current)
        )

      {:ok, [current]}
    end

    def broken(_ctx, _subject), do: {:error, :database_error}
  end

  # A provider of three canvas-readable streams on the schedules topic,
  # each item a schedule by its id, whose picture the case sets
  # (`picture/1`, a list of items or an error the read answers, kept in
  # the application's environment through `Prima.Test.Env`):
  # `pictured.changes` delivers each change, `pictured.rereads` answers a
  # `changed` with a fresh picture, and `pictured.brief`'s picture stands a
  # second.
  defmodule Pictured do
    @moduledoc false
    @behaviour Prima.Provider

    @impl true
    def service, do: "pictured"

    @impl true
    def tools, do: []

    @impl true
    def handle(_tool, _ctx, _args), do: {:error, :unreachable}

    @impl true
    def streams do
      {:ok, shape} =
        Prima.Canvas.Shape.validate(%{
          "type" => "object",
          "fields" => %{
            "kind" => %{"type" => "enum", "values" => ["changed", "removed"]},
            "schedule_id" => %{"type" => "string"},
            "status" => %{"type" => "string", "nullable" => true}
          },
          "required" => ["kind", "schedule_id"]
        })

      for {name, reread, stale_after} <- [
            {"pictured.changes", [], 60},
            {"pictured.rereads", ["changed"], 60},
            {"pictured.brief", [], 1}
          ] do
        %Prima.Provider.Stream{
          name: name,
          topic: :schedules,
          projection: ["kind", "schedule_id", "status", "revision", "at"],
          deadline_bound: 600,
          shape: Prima.Provider.Stream.delivered(shape),
          reads: "reads the schedules a test pictures",
          refresh: {__MODULE__, :refresh},
          key: "schedule_id",
          removal: "removed",
          reread: reread,
          stale_after: stale_after
        }
      end
    end

    def picture(picture), do: Prima.Test.Env.put_app_env(:cyfr, __MODULE__, picture)

    # `{:stall, owner}` tells `owner` the read began, by the process that
    # reads, and answers nothing until that process hears `:release`.
    def refresh(_ctx, nil) do
      case Application.get_env(:cyfr, __MODULE__, []) do
        items when is_list(items) ->
          {:ok, items}

        {:error, _} = unread ->
          unread

        {:stall, owner} ->
          send(owner, {:read_began, self()})

          receive do
            :release -> {:ok, []}
          end
      end
    end
  end

  # `feed.results` as a canvas reads it, under a name of its own, whose
  # refresh tells the case it began, by the process that reads, and reads
  # the feed `paused.feed` names only once that process hears `:continue`.
  defmodule PausedFeed do
    @moduledoc false
    @behaviour Prima.Provider

    @impl true
    def service, do: "paused"

    @impl true
    def tools, do: []

    @impl true
    def handle(_tool, _ctx, _args), do: {:error, :unreachable}

    @impl true
    def streams do
      [results | _] = Opus.Providers.Feed.streams()

      [
        %{
          results
          | name: "paused.results",
            subject: nil,
            filter: nil,
            refresh: {__MODULE__, :refresh}
        }
      ]
    end

    def pause(owner, feed), do: Prima.Test.Env.put_app_env(:cyfr, __MODULE__, {owner, feed})

    def refresh(ctx, nil) do
      {owner, feed} = Application.fetch_env!(:cyfr, __MODULE__)
      send(owner, {:read_began, self()})

      receive do
        :continue -> Opus.Feeds.latest(ctx, feed)
      end
    end
  end

  # A canvas-readable stream bound to the frame's thread, on the thread
  # topic, whose picture names the thread it was read for: what a frame is
  # handed is the thread the gate supplied.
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
      {:ok, shape} =
        Prima.Canvas.Shape.validate(%{
          "type" => "object",
          "fields" => %{"thread" => %{"type" => "string"}},
          "required" => ["thread"]
        })

      [
        %Prima.Provider.Stream{
          name: "threaded.changes",
          topic: :thread,
          projection: ["thread", "revision", "at"],
          subject: ~S"\A[A-Za-z0-9_-]{1,64}\z",
          bind: :thread,
          deadline_bound: 600,
          shape: Prima.Provider.Stream.delivered(shape),
          reads: "reads the thread its frame draws",
          refresh: {__MODULE__, :refresh},
          key: "thread",
          stale_after: 60
        }
      ]
    end

    def refresh(_ctx, thread) do
      at = DateTime.utc_now()
      {:ok, [%{thread: thread, revision: DateTime.to_unix(at, :microsecond), at: at}]}
    end
  end

  @version "1.0.0"
  @wire Path.expand("../../../../../tests/fixtures/tincture_wire.json", __DIR__)

  # How long an admission or a delivery may take on a loaded host. Each
  # wait ends on the answer itself; this bounds one that never comes.
  @answer_ms 10_000

  setup do
    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)

    {person, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    own = Sanctum.Test.People.athanor!(user)
    issuer = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})
    {:ok, session} = Sanctum.TestContext.create_session(issuer)

    {:ok, source} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        entry: :loopback,
        via: :screen
      )

    {:ok, source: source}
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp canvas!(ctx, name, desktop) do
    put_version!(ctx, name, %{
      "name" => name,
      "version" => @version,
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html", "canvas" => desktop}
    })
  end

  # An app declaring `streams`.
  defp app!(ctx, name, streams) do
    put_version!(ctx, name, %{
      "name" => name,
      "version" => @version,
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html", "streams" => streams}
    })
  end

  defp put_version!(ctx, name, manifest) do
    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: @version,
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

    release_digest
  end

  # The frame the shell would open for `name` at the release `digest`.
  defp frame!(source, name, digest, opts \\ []) do
    reference = %{publisher: "local", name: name, version: @version}
    frame_id = "frm_sock_#{System.unique_integer([:positive])}"
    thread = Keyword.get(opts, :thread)

    mint =
      if Keyword.get(opts, :validation, false),
        do: &TinctureAuth.mint_validation_credential/4,
        else: &TinctureAuth.mint_frame_credential(&1, &2, &3, &4, thread)

    {:ok, %{credential: bearer, id: id}} = mint.(source, reference, digest, frame_id)
    %{bearer: bearer, id: id, frame_id: frame_id}
  end

  defp canvas_frame!(source, desktop \\ %{"data" => ["connections.changes"]}) do
    name = "sock-canvas-#{System.unique_integer([:positive])}"
    frame!(source, name, canvas!(source, name, desktop))
  end

  defp topic(source), do: Cyfr.Bus.connections(Sanctum.Context.actor(source))

  defp listeners(source), do: length(Registry.lookup(Cyfr.PubSub, topic(source)))

  defp changed(source) do
    actor = Sanctum.Context.actor(source)
    :ok = Cyfr.Bus.broadcast(actor, topic(source), Cyfr.Bus.Connections.new(actor, :changed))
  end

  # The wire's vector of the rejection `why` names (`stream_rejections`):
  # the refusal the SDK reads, which the socket answers word for word.
  defp vector_error(why) do
    @wire
    |> File.read!()
    |> Jason.decode!()
    |> Map.fetch!("stream_rejections")
    |> Map.fetch!("cases")
    |> Enum.find(&(&1["why"] == why))
    |> get_in(["answer", "error"])
  end

  defp answer(socket, sub) do
    assert_receive {:socket, ^socket, %{"sub" => ^sub} = message}, @answer_ms
    message
  end

  # The gate's stream decisions: an open admitted or refused.
  defp stream_decisions,
    do: Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: like(d.tool, "stream:%")))

  # The connection's own refusals: what a frame asked and was refused
  # before the gate.
  defp refused_rows,
    do:
      Arca.Repo.all(
        from(d in Arca.Schemas.DecisionLog,
          where: d.tool == "tincture" and d.action == "stream" and d.admission == "refused"
        )
      )

  defp session_id(source),
    do:
      Arca.Repo.one!(
        from(s in Arca.Schemas.Session,
          where: s.token_hash == ^source.session_token_hash,
          select: s.id
        )
      )

  # A freshness bound no case outlasts: only an announcement or a deadline
  # ends a subscription within the case.
  defp fresh_for_the_case!,
    do: Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 600_000)

  # ---------------------------------------------------------------------------
  # One connection, many streams
  # ---------------------------------------------------------------------------

  test "a subscription is answered subscribed, and its events arrive tagged with its stream and subject",
       %{source: source} do
    frame = canvas_frame!(source)
    socket = Socket.connect({:canvas, frame.frame_id})

    Socket.subscribe(socket, 1, frame.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = subscribed = answer(socket, 1)
    wait_until(fn -> listeners(source) == 1 end, @answer_ms)

    changed(source)

    assert %{
             "type" => "event",
             "stream" => "connections.changes",
             "subject" => nil,
             "id" => nil,
             "data" => %{"kind" => "changed"} = data
           } = event = answer(socket, 1)

    refute Map.has_key?(data, "athanor_id")

    # The topic the grant admits is the endpoint's, never the frame's.
    for message <- [subscribed, event], do: refute(Jason.encode!(message) =~ "tenant:")

    assert Arca.Repo.exists?(
             from(d in Arca.Schemas.DecisionLog,
               where: d.tool == "stream:connections.changes" and d.admission == "admitted"
             )
           )
  end

  test "at the cap the next subscription is refused, and an unsubscribed one frees its place at once",
       %{source: source} do
    frame = canvas_frame!(source)
    socket = Socket.connect({:canvas, frame.frame_id})
    max = TinctureWire.max_subscriptions()

    for sub <- 1..max do
      Socket.subscribe(socket, sub, frame.bearer, "connections.changes")
      assert %{"type" => "subscribed"} = answer(socket, sub)
    end

    wait_until(fn -> listeners(source) == max end, @answer_ms)

    Socket.subscribe(socket, max + 1, frame.bearer, "connections.changes")

    assert %{"type" => "ended", "error" => over} = answer(socket, max + 1)
    assert over == vector_error("the connection carries max_subscriptions subscriptions already")

    # A closed stream's place is free for the very next subscribe: no
    # timeout, and its forwarder gone with it.
    Socket.unsubscribe(socket, 1)
    Socket.subscribe(socket, max + 2, frame.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = answer(socket, max + 2)
    assert map_size(Socket.state(socket).subs) == max
    wait_until(fn -> listeners(source) == max end, @answer_ms)

    # Nothing more of the unsubscribed stream reaches the frame.
    changed(source)
    assert %{"type" => "event"} = answer(socket, 2)
    refute_received {:socket, ^socket, %{"sub" => 1}}
  end

  # A suspended frame is the shell's to show again, and its end says so
  # beside the refusal, so the SDK opens its streams again once shown; a
  # revoked bearer opens nothing, and its end names no reason.
  # A frame of the person's own and a shared thread's answer so alike: a
  # visit's end is the visit's alone.
  for {act, class, reason} <- [
        {:suspend_frame, "forbidden", "frame_suspended"},
        {:revoke_frame, "unauthenticated", nil}
      ],
      thread <- [nil, "thread_x"] do
    @tag act: act, class: class, reason: reason, thread: thread
    test "a frame's #{act} ends every subscription at its announcement (thread #{inspect(thread)})",
         %{source: source, act: act, class: class, reason: reason, thread: thread} do
      fresh_for_the_case!()
      name = "sock-canvas-#{System.unique_integer([:positive])}"

      frame =
        frame!(source, name, canvas!(source, name, %{"data" => ["connections.changes"]}),
          thread: thread
        )

      socket = Socket.connect({:canvas, frame.frame_id})

      for sub <- [1, 2] do
        Socket.subscribe(socket, sub, frame.bearer, "connections.changes")
        assert %{"type" => "subscribed"} = answer(socket, sub)
      end

      {:ok, _} = apply(TinctureAuth, act, [source, frame.id])

      for sub <- [1, 2] do
        assert %{"type" => "ended", "error" => %{"class" => ^class}} = ended = answer(socket, sub)
        assert ended["reason"] == reason
      end

      wait_until(fn -> listeners(source) == 0 end, @answer_ms)
      assert Socket.state(socket).subs == %{}
    end
  end

  # The person's standing moved with no announcement, and the
  # announcements about another and about them: `{topic, payload}` each.
  defp standing_moved!(:session, source) do
    {1, _} =
      Arca.Repo.delete_all(
        from(s in Arca.Schemas.Session, where: s.token_hash == ^source.session_token_hash)
      )

    {{Cyfr.Bus.sessions(),
      Cyfr.Bus.Session.new(:revoked, "local|local|sock-someone-else", :signed_out, [])},
     {Cyfr.Bus.sessions(), Cyfr.Bus.Session.new(:revoked, source.user_id, :signed_out, [])}}
  end

  defp standing_moved!(:athanor_archived, source) do
    Arca.Test.Actor.archive!(source.athanor_id)

    {{Cyfr.Bus.athanor_archived_global(), Cyfr.Bus.AthanorArchived.new("ath_sock_elsewhere")},
     {Cyfr.Bus.athanor_archived_global(), Cyfr.Bus.AthanorArchived.new(source.athanor_id)}}
  end

  for announcement <- [:session, :athanor_archived] do
    @tag announcement: announcement
    test "a standing announcement about the frame's person (#{announcement}) ends every subscription its revalidation refuses, one about another ends none",
         %{source: source, announcement: announcement} do
      fresh_for_the_case!()
      frame = canvas_frame!(source)
      socket = Socket.connect({:canvas, frame.frame_id})

      for sub <- [1, 2] do
        Socket.subscribe(socket, sub, frame.bearer, "connections.changes")
        assert %{"type" => "subscribed"} = answer(socket, sub)
      end

      {{topic, about_another}, {topic, about_them}} = standing_moved!(announcement, source)

      :ok = Cyfr.Bus.broadcast_global(Arca.Test.SuiteBoot.instance(), topic, about_another)
      refute_receive {:socket, ^socket, %{"type" => "ended"}}, 300
      assert map_size(Socket.state(socket).subs) == 2

      :ok = Cyfr.Bus.broadcast_global(Arca.Test.SuiteBoot.instance(), topic, about_them)

      for sub <- [1, 2] do
        assert %{"type" => "ended", "error" => %{"class" => "unauthenticated"}} =
                 answer(socket, sub)
      end

      wait_until(fn -> listeners(source) == 0 end, @answer_ms)
    end
  end

  test "a frame whose credential stops standing with no announcement ends at its next revalidation",
       %{source: source} do
    frame = canvas_frame!(source)
    socket = Socket.connect({:canvas, frame.frame_id})
    Socket.subscribe(socket, 1, frame.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = answer(socket, 1)

    # The row revoked behind the shell's back: no announcement is made, and
    # the connection's own revalidation finds it.
    {1, _} =
      Arca.Repo.update_all(
        from(f in Arca.Schemas.FrameCredential, where: f.id == ^frame.id),
        set: [state: "revoked"]
      )

    assert %{"type" => "ended", "error" => %{"class" => "unauthenticated"}} = answer(socket, 1)
    wait_until(fn -> listeners(source) == 0 end, @answer_ms)

    # A stream's end is no refusal of something asked: nothing is recorded.
    assert [] == refused_rows()
  end

  for {ended_by, reason} <- [frame: "revoked", session: "authentication required"] do
    @tag ended_by: ended_by, reason: reason
    test "a held stream its #{ended_by}'s end closes leaves no refused row and hears nothing more, and the frame's next subscribe is refused and recorded once",
         %{source: source, ended_by: ended_by, reason: reason} do
      fresh_for_the_case!()
      frame = canvas_frame!(source)
      socket = Socket.connect({:canvas, frame.frame_id})

      for sub <- [1, 2] do
        Socket.subscribe(socket, sub, frame.bearer, "connections.changes")
        assert %{"type" => "subscribed"} = answer(socket, sub)
      end

      case ended_by do
        :frame -> {:ok, _} = TinctureAuth.revoke_frame(source, frame.id)
        :session -> :ok = Sanctum.Session.end_own(source, session_id(source))
      end

      for sub <- [1, 2] do
        assert %{"type" => "ended", "error" => %{"class" => "unauthenticated"}} =
                 answer(socket, sub)
      end

      changed(source)
      refute_receive {:socket, ^socket, _}, 300
      assert [] == refused_rows()

      Socket.subscribe(socket, 3, frame.bearer, "connections.changes")

      assert %{"type" => "ended", "error" => %{"class" => "unauthenticated"}} = answer(socket, 3)
      assert [%{user_id: user_id, reason: recorded}] = refused_rows()
      assert user_id == source.user_id
      assert recorded =~ reason
    end
  end

  test "a connection that falls too far behind ends every subscription with the overflow refusal, never by dropping",
       %{source: source} do
    frame = canvas_frame!(source)
    socket = Socket.connect({:canvas, frame.frame_id})

    for sub <- [1, 2] do
      Socket.subscribe(socket, sub, frame.bearer, "connections.changes")
      assert %{"type" => "subscribed"} = answer(socket, sub)
    end

    wait_until(fn -> listeners(source) == 2 end, @answer_ms)

    # The connection holds still until every change is in its mailbox, 600
    # from each subscription's forwarder: resumed at 1,001 with the rest
    # still on their way, it has 1,000 behind its first fact, which is not
    # too far, and delivers it.
    :erlang.suspend_process(socket)

    try do
      for _ <- 1..600, do: changed(source)

      wait_until(
        fn -> elem(Process.info(socket, :message_queue_len), 1) >= 1_200 end,
        @answer_ms
      )
    after
      :erlang.resume_process(socket)
    end

    for sub <- [1, 2] do
      ended = Jason.decode!(Jason.encode!(TinctureWire.ended(sub, FrameSocket.overflow())))
      assert answer(socket, sub) == ended
    end

    assert Socket.state(socket).subs == %{}
  end

  # ---------------------------------------------------------------------------
  # The delivery contract
  # ---------------------------------------------------------------------------

  describe "a canvas-readable stream keeps the delivery contract" do
    setup %{source: source} do
      Pictured.picture([item("sch_one", "active")])
      %{actor: Sanctum.Context.actor(source)}
    end

    defp item(id, status, at \\ DateTime.utc_now()),
      do: %{kind: :changed, schedule_id: id, status: status, revision: micro(at), at: at}

    defp micro(at), do: DateTime.to_unix(at, :microsecond)

    defp told!(actor, kind, id, status) do
      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.schedules(actor),
          Cyfr.Bus.Schedules.new(actor, kind, schedule_id: id, status: status)
        )
    end

    defp pictured(source, stream, fun) do
      Sanctum.Catalog.with_providers([Pictured], fn ->
        frame = canvas_frame!(source, %{"data" => [stream, "connections.changes"]})
        socket = Socket.connect({:canvas, frame.frame_id})
        fun.(socket, frame)
      end)
    end

    # The picture a subscription is handed: its items, then the snapshot
    # and the time it names.
    defp picture!(socket, sub, count) do
      items = for _ <- 1..count//1, do: answer(socket, sub)
      assert %{"type" => "snapshot", "at" => at} = answer(socket, sub)
      {:ok, at, 0} = DateTime.from_iso8601(at)
      {Enum.map(items, & &1["data"]), at}
    end

    test "its picture ends with a snapshot, no item stamped later than the read began, and each change follows with a higher revision",
         %{source: source, actor: actor} do
      # An owner that stamped its item after the read began.
      Pictured.picture([item("sch_one", "active", DateTime.add(DateTime.utc_now(), 3600))])

      pictured(source, "pictured.changes", fn socket, frame ->
        Socket.subscribe(socket, 1, frame.bearer, "pictured.changes")
        assert %{"type" => "subscribed"} = answer(socket, 1)
        {[read], at} = picture!(socket, 1, 1)

        assert %{"refresh" => true, "schedule_id" => "sch_one", "revision" => revision} = read
        assert revision == micro(at)
        assert read["at"] == DateTime.to_iso8601(at)

        told!(actor, :changed, "sch_one", "paused")

        assert %{"type" => "event", "data" => %{"status" => "paused", "revision" => later}} =
                 changed = answer(socket, 1)

        refute Map.has_key?(changed["data"], "refresh")
        assert later > revision

        told!(actor, :removed, "sch_one", nil)
        assert %{"data" => %{"kind" => "removed", "schedule_id" => "sch_one"}} = answer(socket, 1)
      end)
    end

    test "a feed accepted during a snapshot read is not stamped after the snapshot",
         %{source: source} do
      PausedFeed.pause(self(), "price")

      Sanctum.Catalog.with_providers([PausedFeed], fn ->
        frame = canvas_frame!(source, %{"data" => ["paused.results"]})
        socket = Socket.connect({:canvas, frame.frame_id})
        Socket.subscribe(socket, 1, frame.bearer, "paused.results")
        assert_receive {:read_began, reader}, @answer_ms

        # Accepted after the read began and before it reads the feed: its
        # envelope carries its time as text.
        assert %{"at" => at} = accepted!(source, "price", 42)
        assert is_binary(at)
        send(reader, :continue)

        assert %{"type" => "subscribed"} = answer(socket, 1)
        {[data], began} = picture!(socket, 1, 1)
        assert data["result"] == %{"price" => 42}
        {:ok, at, 0} = DateTime.from_iso8601(data["at"])
        assert DateTime.compare(at, began) != :gt
      end)
    end

    test "a later change still outranks the prior change when the next member clock is behind",
         %{source: source, actor: actor} do
      pictured(source, "pictured.changes", fn socket, frame ->
        Socket.subscribe(socket, 1, frame.bearer, "pictured.changes")
        assert %{"type" => "subscribed"} = answer(socket, 1)
        {[_], _at} = picture!(socket, 1, 1)

        # Told first by a member ten seconds ahead, then by one on time.
        ahead = DateTime.add(DateTime.utc_now(), 10)

        for {status, at} <- [{"paused", ahead}, {"active", DateTime.utc_now()}] do
          payload =
            Cyfr.Bus.Schedules.new(actor, :changed,
              schedule_id: "sch_one",
              status: status,
              at: at
            )

          :ok = Cyfr.Bus.broadcast(actor, Cyfr.Bus.schedules(actor), payload)
        end

        assert %{"data" => %{"status" => "paused", "revision" => first}} = answer(socket, 1)
        assert %{"data" => %{"status" => "active", "revision" => second}} = answer(socket, 1)
        assert second > first

        # The same change heard twice keeps its revision.
        duplicate =
          Cyfr.Bus.Schedules.new(actor, :changed, schedule_id: "sch_two", status: "paused")

        for _ <- 1..2, do: :ok = Cyfr.Bus.broadcast(actor, Cyfr.Bus.schedules(actor), duplicate)
        assert %{"data" => %{"schedule_id" => "sch_two", "revision" => once}} = answer(socket, 1)
        assert %{"data" => %{"schedule_id" => "sch_two", "revision" => ^once}} = answer(socket, 1)
      end)
    end

    test "a stalled reread still reports stale at the freshness bound, and the connection keeps answering",
         %{source: source} do
      fresh_for_the_case!()

      pictured(source, "pictured.brief", fn socket, frame ->
        Socket.subscribe(socket, 1, frame.bearer, "pictured.brief")
        assert %{"type" => "subscribed"} = answer(socket, 1)
        {[_], first} = picture!(socket, 1, 1)

        Pictured.picture({:stall, self()})
        assert_receive {:read_began, reader}, @answer_ms

        try do
          # Told stale at the bound from the last picture, whatever the read does.
          assert %{"type" => "stale", "at" => at} = answer(socket, 1)
          assert at == DateTime.to_iso8601(first)

          # Meanwhile the connection takes another subscription and its end.
          Socket.subscribe(socket, 2, frame.bearer, "connections.changes")
          assert %{"type" => "subscribed"} = answer(socket, 2)
          Socket.unsubscribe(socket, 2)
          wait_until(fn -> Map.keys(Socket.state(socket).subs) == [1] end, @answer_ms)

          # Past its deadline the read is stopped, and an answer it would
          # have given is never applied.
          wait_until(fn -> not Process.alive?(reader) end, @answer_ms)
          refute_received {:socket, ^socket, %{"sub" => 1, "type" => "resync"}}
        after
          send(reader, :release)
        end
      end)
    end

    test "a read running when its subscription or its connection ends is stopped",
         %{source: source} do
      pictured(source, "pictured.changes", fn socket, frame ->
        Pictured.picture({:stall, self()})
        Socket.subscribe(socket, 1, frame.bearer, "pictured.changes")
        assert %{"type" => "subscribed"} = answer(socket, 1)
        assert_receive {:read_began, first}, @answer_ms
        Socket.unsubscribe(socket, 1)
        wait_until(fn -> not Process.alive?(first) end, @answer_ms)

        Socket.subscribe(socket, 2, frame.bearer, "pictured.changes")
        assert %{"type" => "subscribed"} = answer(socket, 2)
        assert_receive {:read_began, second}, @answer_ms
        Socket.stop(socket)
        wait_until(fn -> not Process.alive?(second) end, @answer_ms)
      end)
    end

    test "a change of a reread kind is answered with one fresh picture in its place, a burst of them with one",
         %{source: source, actor: actor} do
      pictured(source, "pictured.rereads", fn socket, frame ->
        Socket.subscribe(socket, 1, frame.bearer, "pictured.rereads")
        assert %{"type" => "subscribed"} = answer(socket, 1)
        {[_first], _at} = picture!(socket, 1, 1)

        Pictured.picture([item("sch_one", "paused"), item("sch_two", "active")])
        for status <- ~w(paused active paused), do: told!(actor, :changed, "sch_one", status)

        assert %{"type" => "resync"} = answer(socket, 1)
        {items, _at} = picture!(socket, 1, 2)

        assert Enum.map(items, &{&1["schedule_id"], &1["status"]}) == [
                 {"sch_one", "paused"},
                 {"sch_two", "active"}
               ]

        refute_receive {:socket, ^socket, %{"sub" => 1}}, 600

        # A removal is not a reread kind: it is delivered.
        told!(actor, :removed, "sch_two", nil)
        assert %{"type" => "event", "data" => %{"kind" => "removed"}} = answer(socket, 1)
      end)
    end

    test "before its bound a picture is read again as a resync; past it with no fresh picture it is told stale once and keeps the stream",
         %{source: source} do
      fresh_for_the_case!()

      pictured(source, "pictured.brief", fn socket, frame ->
        Socket.subscribe(socket, 1, frame.bearer, "pictured.brief")
        assert %{"type" => "subscribed"} = answer(socket, 1)
        {[_], first} = picture!(socket, 1, 1)

        # Read again at half the bound, so the resync, not stale, comes next.
        assert %{"type" => "resync"} = answer(socket, 1)
        {[_], second} = picture!(socket, 1, 1)
        assert DateTime.diff(second, first, :millisecond) >= 500

        Pictured.picture({:error, :database_error})
        assert %{"type" => "stale", "at" => at} = answer(socket, 1)
        assert at == DateTime.to_iso8601(second)
        refute_receive {:socket, ^socket, %{"sub" => 1}}, 1_500
        assert Map.keys(Socket.state(socket).subs) == [1]

        Pictured.picture([item("sch_one", "active")])
        assert %{"type" => "resync"} = answer(socket, 1)
        {[_], _third} = picture!(socket, 1, 1)
      end)
    end

    test "a connection that falls too far behind hands a canvas-readable stream a fresh picture and ends the other",
         %{source: source} do
      pictured(source, "pictured.changes", fn socket, frame ->
        Socket.subscribe(socket, 1, frame.bearer, "pictured.changes")
        assert %{"type" => "subscribed"} = answer(socket, 1)
        {[_], _at} = picture!(socket, 1, 1)
        Socket.subscribe(socket, 2, frame.bearer, "connections.changes")
        assert %{"type" => "subscribed"} = answer(socket, 2)

        :erlang.suspend_process(socket)

        # Every change is in the connection's mailbox before it runs again.
        # Subscription 2's forwarder hands them on one by one, and the
        # connection counts what is behind the fact it is handling: resumed
        # at 1,001 with the rest still on their way, it has 1,000 behind
        # its first fact, which is not too far, and delivers it.
        try do
          for _ <- 1..1_100, do: changed(source)

          wait_until(
            fn -> elem(Process.info(socket, :message_queue_len), 1) >= 1_100 end,
            @answer_ms
          )
        after
          :erlang.resume_process(socket)
        end

        ended = Jason.decode!(Jason.encode!(TinctureWire.ended(2, FrameSocket.overflow())))
        assert answer(socket, 2) == ended
        assert %{"type" => "resync"} = answer(socket, 1)
        {[_], _at} = picture!(socket, 1, 1)
        assert Map.keys(Socket.state(socket).subs) == [1]
      end)
    end

    test "a resync is read only under the frame's context established again: a credential that no longer stands ends the stream, handing nothing",
         %{source: source, actor: actor} do
      fresh_for_the_case!()

      pictured(source, "pictured.rereads", fn socket, frame ->
        Socket.subscribe(socket, 1, frame.bearer, "pictured.rereads")
        assert %{"type" => "subscribed"} = answer(socket, 1)
        {[_], _at} = picture!(socket, 1, 1)

        # Revoked behind the shell's back, within the context's freshness.
        {1, _} =
          Arca.Repo.update_all(
            from(f in Arca.Schemas.FrameCredential, where: f.id == ^frame.id),
            set: [state: "revoked"]
          )

        told!(actor, :changed, "sch_one", "paused")

        assert %{"type" => "ended", "error" => %{"class" => "unauthenticated"}} =
                 answer(socket, 1)

        refute_receive {:socket, ^socket, %{"sub" => 1}}, 300
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # One frame's
  # ---------------------------------------------------------------------------

  test "a connection carries one frame's streams: another frame's or another person's credential is refused",
       %{source: source} do
    mine = canvas_frame!(source)
    other = canvas_frame!(source)
    socket = Socket.connect(:shared)
    app = "sock-app-#{System.unique_integer([:positive])}"
    first = frame!(source, app, app!(source, app, [%{"name" => "connections.changes"}]))

    Socket.subscribe(socket, 1, first.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = answer(socket, 1)

    second = frame!(source, app, app!(source, app, [%{"name" => "connections.changes"}]))
    Socket.subscribe(socket, 2, second.bearer, "connections.changes")

    assert %{"type" => "ended", "error" => mismatch} = answer(socket, 2)

    assert mismatch ==
             vector_error("another frame's credential on a connection bound to one frame")

    # A canvas's credential on the shared connection, and another person's
    # frame, open nothing either.
    Socket.subscribe(socket, 3, mine.bearer, "connections.changes")
    assert %{"type" => "ended", "error" => %{"message" => shared}} = answer(socket, 3)
    assert shared =~ "canvas_path_required"

    person = person!("sock-bystander")
    theirs = canvas_frame!(person)
    Socket.subscribe(socket, 4, theirs.bearer, "connections.changes")
    assert %{"type" => "ended", "error" => %{"class" => "forbidden"}} = answer(socket, 4)

    assert Map.keys(Socket.state(socket).subs) == [1]
    refute other.frame_id == mine.frame_id
  end

  test "a frame credential minted under a session at the private address subscribes nothing " <>
         "on a stream that came in at the browser address",
       %{source: source} do
    Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example"})
    frame = canvas_frame!(source)
    socket = Socket.connect({:canvas, frame.frame_id})
    Socket.update(socket, &%{&1 | entry: :proxy})

    Socket.subscribe(socket, 1, frame.bearer, "connections.changes")
    assert %{"type" => "ended"} = answer(socket, 1)
    assert Socket.state(socket).subs == %{}

    other = Socket.connect({:canvas, frame.frame_id})
    Socket.subscribe(other, 1, frame.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = answer(other, 1)
  end

  test "a canvas path takes only its own frame's credential, and only a canvas's",
       %{source: source} do
    mine = canvas_frame!(source)
    other = canvas_frame!(source)
    app = "sock-app-#{System.unique_integer([:positive])}"
    an_app = frame!(source, app, app!(source, app, [%{"name" => "connections.changes"}]))

    socket = Socket.connect({:canvas, mine.frame_id})
    Socket.subscribe(socket, 1, other.bearer, "connections.changes")
    assert %{"type" => "ended", "error" => mismatch} = answer(socket, 1)

    assert mismatch ==
             vector_error("a canvas's connection presented another frame's credential")

    socket = Socket.connect({:canvas, an_app.frame_id})
    Socket.subscribe(socket, 1, an_app.bearer, "connections.changes")
    assert %{"type" => "ended", "error" => %{"message" => message}} = answer(socket, 1)
    assert message =~ "not_a_canvas"

    socket = Socket.connect({:canvas, mine.frame_id})
    Socket.subscribe(socket, 1, mine.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = answer(socket, 1)
  end

  test "a canvas path refuses another frame's bearer before its version is read or any charge is made",
       %{source: source} do
    Cyfr.Test.Settings.put("frame_invocation_max", 1)
    Cyfr.Test.Settings.put("frame_invocation_window_ms", 60_000)
    name = "sock-path-#{System.unique_integer([:positive])}"
    digest = canvas!(source, name, %{"data" => ["connections.changes"]})
    mine = frame!(source, name, digest)
    other = frame!(source, name, digest)
    socket = Socket.connect({:canvas, mine.frame_id})

    for sub <- [1, 2] do
      Socket.subscribe(socket, sub, other.bearer, "connections.changes")

      assert %{"type" => "ended", "error" => %{"class" => "forbidden", "message" => message}} =
               answer(socket, sub)

      assert message =~ "(frame_path_mismatch)"
      refute message =~ mine.frame_id
      refute message =~ other.frame_id
    end

    # No authority was derived: each refusal is recorded under no person,
    # and nothing reached the gate.
    assert [_, _] =
             refusals =
             Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.tool == "tincture"))

    assert Enum.all?(refusals, &(&1.admission == "refused" and is_nil(&1.user_id)))
    assert stream_decisions() == []

    # Nothing was charged: the other open's one request in the window binds
    # its own connection, and the charge then holds.
    theirs = Socket.connect({:canvas, other.frame_id})
    Socket.subscribe(theirs, 1, other.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = answer(theirs, 1)

    over = Socket.connect({:canvas, other.frame_id})
    Socket.subscribe(over, 1, other.bearer, "connections.changes")
    assert %{"type" => "ended", "error" => rated} = answer(over, 1)

    # The vector's sentence, its retry seconds this window's.
    vector = vector_error("the frame's request rate, charged once as the connection binds")
    assert Map.delete(rated, "message") == Map.delete(vector, "message")
    assert rated["message"] =~ ~r/\AToo many requests; retry in \d+ s\.\z/

    # With the canvas's version moved, this open's bearer is refused on
    # another open's path for the path, its version unread, and on its own
    # path for the version.
    {1, _} =
      Arca.Repo.update_all(
        from(c in Arca.Schemas.Entry, where: c.name == ^name),
        set: [release_digest: "sha256:" <> String.duplicate("f", 64)]
      )

    elsewhere = Socket.connect({:canvas, other.frame_id})
    Socket.subscribe(elsewhere, 1, mine.bearer, "connections.changes")
    assert %{"type" => "ended", "error" => %{"message" => message}} = answer(elsewhere, 1)
    assert message =~ "(frame_path_mismatch)"

    Socket.subscribe(socket, 3, mine.bearer, "connections.changes")
    assert %{"type" => "ended", "error" => %{"message" => message}} = answer(socket, 3)
    assert message =~ "changed since its frame opened"
  end

  test "a stream the frame does not declare, or with a subject it does not take, is refused, recorded, and holds nothing",
       %{source: source} do
    frame = canvas_frame!(source)
    socket = Socket.connect({:canvas, frame.frame_id})

    for {sub, stream, subject} <- [
          {1, "prompt.changes", nil},
          {2, "connections.changes", "x"}
        ] do
      Socket.subscribe(socket, sub, frame.bearer, stream, subject)

      assert %{"type" => "ended", "error" => undeclared} = answer(socket, sub)
      assert undeclared == vector_error("a stream the tincture does not declare")
    end

    assert Socket.state(socket).subs == %{}
    assert stream_decisions() == []

    assert Arca.Repo.exists?(
             from(d in Arca.Schemas.DecisionLog,
               where:
                 d.tool == "tincture" and d.admission == "refused" and
                   d.user_id == ^source.user_id
             )
           )
  end

  # ---------------------------------------------------------------------------
  # The wire's bounds
  # ---------------------------------------------------------------------------

  test "a message that does not read closes the connection; one whose number reads refuses that subscription",
       %{source: source} do
    frame = canvas_frame!(source)
    socket = Socket.connect({:canvas, frame.frame_id})

    Socket.send_text(socket, TinctureWire.subscribe(1, frame.bearer, "x", nil))
    assert %{"type" => "ended", "error" => %{"class" => "invalid_argument"}} = answer(socket, 1)
    assert Process.alive?(socket)

    Socket.send_text(socket, "not json")
    unreadable = TinctureWire.close_code(:unreadable)
    assert_receive {:socket_closed, ^socket, ^unreadable, _reason}, @answer_ms

    socket = Socket.connect({:canvas, frame.frame_id})
    Socket.send_binary(socket, <<0, 1, 2>>)
    assert_receive {:socket_closed, ^socket, ^unreadable, _reason}, @answer_ms
  end

  test "a newer connection of the frame closes the older", %{source: source} do
    frame = canvas_frame!(source)
    older = Socket.connect({:canvas, frame.frame_id})
    Socket.subscribe(older, 1, frame.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = answer(older, 1)

    newer = Socket.connect({:canvas, frame.frame_id})
    Socket.subscribe(newer, 1, frame.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = answer(newer, 1)

    replaced = TinctureWire.close_code(:replaced)
    assert_receive {:socket_closed, ^older, ^replaced, _reason}, @answer_ms
    wait_until(fn -> listeners(source) == 1 end, @answer_ms)
  end

  test "a connection that holds no subscription closes as idle", %{source: source} do
    frame = canvas_frame!(source)
    socket = Socket.connect({:canvas, frame.frame_id})
    Socket.subscribe(socket, 1, frame.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = answer(socket, 1)
    assert Socket.state(socket).idle == nil

    Socket.unsubscribe(socket, 1)
    assert {token, _timer} = Socket.state(socket).idle
    send(socket, {FrameSocket, :idle, token})

    idle = TinctureWire.close_code(:idle)
    assert_receive {:socket_closed, ^socket, ^idle, _reason}, @answer_ms
  end

  # ---------------------------------------------------------------------------
  # The bearer, read as a request's; the grant, held to the row
  # ---------------------------------------------------------------------------

  test "a subscribe's bearer is read as a request's: one past its own deadline subscribes nothing after a renewal",
       %{source: source} do
    Cyfr.Test.Settings.put("frame_credential_deadline_s", 2)
    frame = canvas_frame!(source)
    Cyfr.Test.Settings.put("frame_credential_deadline_s", 3_600)
    assert {:ok, %{credential: renewed}} = TinctureAuth.renew_frame(source, frame.id)

    wait_until(
      fn ->
        TinctureAuth.verify_frame_credential(Arca.Test.SuiteBoot.instance(), frame.bearer,
          entry: :loopback
        ) ==
          {:error, :expired_credential}
      end,
      5_000
    )

    socket = Socket.connect({:canvas, frame.frame_id})
    Socket.subscribe(socket, 1, frame.bearer, "connections.changes")
    assert %{"type" => "ended", "error" => %{"class" => "unauthenticated"}} = answer(socket, 1)

    Socket.subscribe(socket, 2, renewed, "connections.changes")
    assert %{"type" => "subscribed"} = answer(socket, 2)
  end

  test "at its grant's deadline a subscription reads the row again, so a renewal keeps it",
       %{source: source} do
    Cyfr.Test.Settings.put("frame_credential_deadline_s", 2)
    frame = canvas_frame!(source)
    socket = Socket.connect({:canvas, frame.frame_id})
    Socket.subscribe(socket, 1, frame.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = answer(socket, 1)
    %{grant: %{deadline: first}} = Socket.state(socket).subs[1]

    Cyfr.Test.Settings.put("frame_credential_deadline_s", 3_600)
    assert {:ok, _renewed} = TinctureAuth.renew_frame(source, frame.id)
    wait_until(fn -> DateTime.compare(DateTime.utc_now(), first) == :gt end, 5_000)

    wait_until(
      fn ->
        case Socket.state(socket).subs[1] do
          %{grant: %{deadline: deadline}} -> DateTime.compare(deadline, first) == :gt
          nil -> flunk("the subscription ended at the bearer's deadline after a renewal")
        end
      end,
      @answer_ms
    )

    refute_received {:socket, ^socket, %{"type" => "ended"}}
  end

  test "no renewal keeps a subscription past its own bound from the open", %{source: source} do
    frame = canvas_frame!(source)
    socket = Socket.connect({:canvas, frame.frame_id})
    Socket.subscribe(socket, 1, frame.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = answer(socket, 1)

    # The subscription's bound is near, and its deadline nearer: the row
    # stands for an hour, so only the bound can end it.
    now = DateTime.utc_now()

    Socket.update(socket, fn state ->
      entry = state.subs[1]
      grant = %{entry.grant | deadline: DateTime.add(now, 100, :millisecond)}
      grant = %{grant | bound: DateTime.add(now, 600, :millisecond)}
      token = make_ref()
      Process.cancel_timer(elem(entry.timer, 1))
      timer = Process.send_after(self(), {FrameSocket, :deadline, 1, token}, 100)
      put_in(state.subs[1], %{entry | grant: grant, timer: {token, timer}})
    end)

    assert %{"type" => "ended"} = ended = answer(socket, 1)
    refute Map.has_key?(ended, "error")
    assert DateTime.compare(DateTime.utc_now(), DateTime.add(now, 600, :millisecond)) != :lt
  end

  # ---------------------------------------------------------------------------
  # What a stream delivers
  # ---------------------------------------------------------------------------

  test "a stream bound to its holder is each person's own, and a named subject is refused",
       %{source: source} do
    streams = [%{"name" => "prompt.changes"}]
    name = "sock-confirm-#{System.unique_integer([:positive])}"

    # Mine also names any subject for it, which publish refuses and a
    # stored row can still say: the frame's subject is refused all the same.
    any = %{"name" => "prompt.changes", "subject" => "*"}
    mine = frame!(source, name, app!(source, name, [any | streams]))

    # The bystander holds the same declaration in their own athanor, under
    # a name of its own.
    other = person!("sock-holder")
    their_name = "sock-their-confirm-#{System.unique_integer([:positive])}"
    theirs = frame!(other, their_name, app!(other, their_name, streams))

    my_socket = Socket.connect(:shared)
    their_socket = Socket.connect(:shared)

    # A subject from the frame is never taken, the holder's own included.
    for {sub, subject} <- [{1, other.user_id}, {2, source.user_id}] do
      Socket.subscribe(my_socket, sub, mine.bearer, "prompt.changes", subject)
      assert %{"type" => "ended", "error" => %{"message" => message}} = answer(my_socket, sub)
      assert message =~ "does not declare that stream"
    end

    Socket.subscribe(my_socket, 3, mine.bearer, "prompt.changes")
    assert %{"type" => "subscribed"} = answer(my_socket, 3)
    Socket.subscribe(their_socket, 1, theirs.bearer, "prompt.changes")
    assert %{"type" => "subscribed"} = answer(their_socket, 1)

    # Each person's confirmation on their own topic, mine first: had mine
    # reached the bystander, it would come before theirs.
    my_ref = confirmed(source, "A")
    their_ref = confirmed(other, "B")

    assert %{
             "type" => "event",
             "stream" => "prompt.changes",
             "subject" => nil,
             "data" =>
               %{
                 "kind" => "confirmation",
                 "ref" => ^my_ref,
                 "fact" => "opened",
                 "expires_at" => "2026-10-09T12:05:00Z"
               } = data
           } = answer(my_socket, 3)

    # The projection is the kind, ref, fact and expiry alone: no operation,
    # no person and no athanor.
    assert data |> Map.keys() |> Enum.sort() == ["expires_at", "fact", "kind", "ref"]

    assert %{"type" => "event", "data" => %{"ref" => ^their_ref}} = answer(their_socket, 1)
  end

  test "a stream bound to the frame's thread opens for the thread its credential was minted for and no other; a frame of none is refused it",
       %{source: source} do
    Sanctum.Catalog.with_providers([Threaded], fn ->
      name = "sock-threaded-#{System.unique_integer([:positive])}"
      digest = canvas!(source, name, %{"data" => ["threaded.changes"]})
      bound = frame!(source, name, digest, thread: "thread_x")
      unbound = frame!(source, name, digest)

      socket = Socket.connect({:canvas, bound.frame_id})
      Socket.subscribe(socket, 1, bound.bearer, "threaded.changes")
      assert %{"type" => "subscribed"} = answer(socket, 1)

      assert %{"type" => "event", "data" => %{"thread" => "thread_x", "refresh" => true}} =
               answer(socket, 1)

      assert %{"type" => "snapshot"} = answer(socket, 1)

      # A subscribe naming another thread is refused, and so is one naming
      # its own: the thread is the gate's to supply, from the row.
      for {sub, thread} <- [{2, "thread_y"}, {3, "thread_x"}] do
        Socket.subscribe(socket, sub, bound.bearer, "threaded.changes", thread)
        assert %{"type" => "ended", "error" => %{"message" => message}} = answer(socket, sub)
        assert message =~ "does not declare that stream"
      end

      other = Socket.connect({:canvas, unbound.frame_id})
      Socket.subscribe(other, 1, unbound.bearer, "threaded.changes")
      assert %{"type" => "ended", "error" => %{"message" => message}} = answer(other, 1)
      assert message =~ "bound to none"
    end)
  end

  # A confirmation opened on `ctx`'s person's own topic, its id `letter`
  # repeated: its ref.
  defp confirmed(ctx, letter) do
    actor = Sanctum.Context.actor(ctx)
    ref = Prima.Confirmation.ref("cnf_" <> String.duplicate(letter, 43))

    opened =
      Cyfr.Bus.Prompt.new(actor, :confirmation, :opened,
        ref: ref,
        expires_at: ~U[2026-10-09 12:05:00Z]
      )

    :ok = Cyfr.Bus.broadcast(actor, Cyfr.Bus.prompts(actor, ctx.user_id), opened)
    ref
  end

  test "a refresh's items arrive first, marked, before an event that raced the read; a refresh that cannot be read ends the subscription",
       %{source: source} do
    Sanctum.Catalog.with_providers([Racing], fn ->
      name = "sock-racing-#{System.unique_integer([:positive])}"

      streams = [
        %{"name" => "racing.results", "subject" => "btc"},
        %{"name" => "racing.broken", "subject" => "btc"}
      ]

      frame = frame!(source, name, app!(source, name, streams))
      socket = Socket.connect(:shared)

      Socket.subscribe(socket, 1, frame.bearer, "racing.results", "btc")
      assert %{"type" => "subscribed"} = answer(socket, 1)

      # The current state first, marked; then the event published while it
      # was read, the same revision and the same fields, unmarked.
      assert %{
               "type" => "event",
               "stream" => "racing.results",
               "subject" => "btc",
               "data" => %{"refresh" => true, "revision" => 1} = refreshed
             } = answer(socket, 1)

      assert %{"type" => "event", "data" => %{"revision" => 1, "feed" => "btc"} = raced} =
               answer(socket, 1)

      refute Map.has_key?(raced, "refresh")
      assert Map.delete(refreshed, "refresh") == raced

      Socket.subscribe(socket, 2, frame.bearer, "racing.broken", "btc")
      assert %{"type" => "subscribed"} = answer(socket, 2)
      assert %{"type" => "ended", "error" => %{"class" => "unavailable"}} = answer(socket, 2)
      assert Map.keys(Socket.state(socket).subs) == [1]
    end)
  end

  test "a filtering stream delivers only its subject's payloads, refresh and live",
       %{source: source} do
    btc = accepted!(source, "btc", 11)
    _eth = accepted!(source, "eth", 22)
    actor = Sanctum.Context.actor(source)
    frame = canvas_frame!(source, %{"feeds" => ["btc"]})
    socket = Socket.connect({:canvas, frame.frame_id})

    Socket.subscribe(socket, 1, frame.bearer, "feed.results", "btc")
    assert %{"type" => "subscribed"} = answer(socket, 1)

    assert %{"type" => "event", "subject" => "btc", "data" => refreshed} = answer(socket, 1)
    assert refreshed == btc |> Jason.encode!() |> Jason.decode!() |> Map.put("refresh", true)
    assert %{"type" => "snapshot"} = answer(socket, 1)

    # The subscription hears the athanor's one feeds topic and no topic
    # built from its subject.
    held = Registry.keys(Cyfr.PubSub, Socket.state(socket).subs[1].forwarder)
    assert Cyfr.Bus.feeds(actor) in held
    refute Enum.any?(held, &String.contains?(&1, "btc"))

    # The other feed's result goes first: had it passed, it would arrive
    # first.
    published(actor, "eth", 5, 33)
    published(actor, "btc", 6, 44)

    assert %{"type" => "event", "data" => %{"feed" => "btc", "revision" => 6} = live} =
             answer(socket, 1)

    assert live["result"] == %{"price" => 44}
    refute Map.has_key?(live, "refresh")
  end

  defp published(actor, feed, revision, price) do
    :ok =
      Cyfr.Bus.broadcast(
        actor,
        Cyfr.Bus.feeds(actor),
        Cyfr.Bus.FeedPublished.new(actor, envelope(feed, revision, price))
      )
  end

  @doc false
  # An accepted result's envelope, as `Prima.Feed.envelope/5` builds it.
  def envelope(feed, revision, price) do
    %{
      "binding" => "feed_01926f4e-8c1a-7b3d-9e2f-1a2b3c4d5e6f",
      "feed" => feed,
      "revision" => revision,
      "at" => "2026-10-09T00:00:00Z",
      "result" => %{"price" => price},
      "label" => "Feed #{feed}",
      "actions" => []
    }
  end

  # A live feed of the context's athanor with one accepted result: its
  # envelope as the stream's refresh answers it.
  defp accepted!(ctx, name, price) do
    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => name,
        "label" => "Feed #{name}",
        "reference" => "r:local.markets",
        "function" => "api#quote",
        "args" => %{},
        "interval_minutes" => 5,
        "result_shape" => %{"type" => "json"},
        "actions" => []
      })

    actor = Sanctum.Context.actor(ctx)

    {:ok, row} =
      Arca.CronSchedule.create_feed(actor, %{
        binding: binding,
        resolved_reference: "r:local.markets:1.0.0",
        cap: 1_000
      })

    {:ok, slot} = Arca.ControlPlane.member_slot(Arca.Test.SuiteBoot.instance())
    {:ok, seq} = Arca.CronSchedule.claim_feed_seq(actor, row.id)

    {:ok, envelope} =
      Opus.Feeds.accept(ctx, row.id, seq, %{"price" => price}, slot)

    envelope
  end

  # ---------------------------------------------------------------------------
  # An app's stream, established again
  # ---------------------------------------------------------------------------

  test "an app's stream it declares is kept when its frame is established again",
       %{source: source} do
    name = "sock-again-#{System.unique_integer([:positive])}"
    digest = app!(source, name, [%{"name" => "connections.changes"}])
    frame = frame!(source, name, digest)
    socket = Socket.connect(:shared)
    Socket.subscribe(socket, 1, frame.bearer, "connections.changes")

    assert answer(socket, 1) == TinctureWire.subscribed(1)
    assert [%{tool: "stream:connections.changes", admission: "admitted"}] = stream_decisions()
    wait_until(fn -> listeners(source) == 1 end, @answer_ms)

    # Every connection holding a subscription reads its frame again on
    # this announcement. The state is read after the connection handled
    # it, so anything the revalidation ended has reached the case by then.
    :ok =
      Cyfr.Bus.broadcast_global(
        Arca.Test.SuiteBoot.instance(),
        Cyfr.Bus.caller_invalidated_global(),
        Cyfr.Bus.CallerInvalidated.new(source.session_token_hash)
      )

    assert Map.keys(Socket.state(socket).subs) == [1]
    refute_received {:socket, ^socket, %{"type" => "ended"}}
    assert listeners(source) == 1

    changed(source)

    assert %{
             "type" => "event",
             "sub" => 1,
             "stream" => "connections.changes",
             "data" => %{"kind" => "changed"}
           } = answer(socket, 1)
  end

  # ---------------------------------------------------------------------------
  # A validation trial
  # ---------------------------------------------------------------------------

  test "a validation trial is answered from fixtures, through no gate, and holds no place",
       %{source: source} do
    [%Prima.Provider.Stream{name: shaped, shape: shape} | _] = shaped_streams()
    name = "sock-trial-#{System.unique_integer([:positive])}"
    digest = canvas!(source, name, %{"data" => [shaped, "connections.changes"]})
    frame = frame!(source, name, digest, validation: true)
    socket = Socket.connect({:canvas, frame.frame_id})

    # A shaped stream answers its shape's fixture; a shapeless one nothing.
    Socket.subscribe(socket, 1, frame.bearer, shaped)
    assert %{"type" => "subscribed"} = answer(socket, 1)
    fixture = Shape.fixture(shape)
    assert %{"type" => "event", "stream" => ^shaped, "data" => ^fixture} = answer(socket, 1)
    assert %{"revision" => 0, "at" => "1970-01-01T00:00:00Z"} = fixture
    assert answer(socket, 1) == TinctureWire.snapshot(1, ~U[1970-01-01 00:00:00Z])
    assert %{"type" => "ended"} = answer(socket, 1)

    Socket.subscribe(socket, 2, frame.bearer, "connections.changes")
    assert %{"type" => "subscribed"} = answer(socket, 2)
    assert %{"type" => "ended"} = answer(socket, 2)

    assert Socket.state(socket).subs == %{}
    assert listeners(source) == 0

    refute Arca.Repo.exists?(
             from(d in Arca.Schemas.DecisionLog,
               where: d.tool == ^"stream:#{shaped}" and d.user_id == ^source.user_id
             )
           )
  end

  test "a validation trial's feed results are the bound feed's envelope, its result the fixture of the binding's result shape",
       %{source: source} do
    name = "sock-feed-trial-#{System.unique_integer([:positive])}"
    digest = canvas!(source, name, %{"feeds" => ["btc", "eth"]})
    frame = frame!(source, name, digest, validation: true)
    binding = feed_binding("btc")

    {:ok, feed} =
      Arca.CronSchedule.create_feed(Sanctum.Context.actor(source), %{
        binding: binding,
        resolved_reference: "r:local.markets:1.0.0",
        cap: 1_000
      })

    socket = Socket.connect({:canvas, frame.frame_id})
    Socket.subscribe(socket, 1, frame.bearer, "feed.results", "btc")
    assert %{"type" => "subscribed"} = answer(socket, 1)

    assert %{"type" => "event", "stream" => "feed.results", "subject" => "btc", "id" => nil} =
             event = answer(socket, 1)

    # The binding's envelope at its first revision and the epoch, its
    # result the fixture of the binding's result shape.
    result = Shape.fixture(binding.result_shape)
    envelope = Prima.Feed.envelope(feed.id, binding, 0, ~U[1970-01-01 00:00:00Z], result)
    assert event["data"] == envelope |> Jason.encode!() |> Jason.decode!()
    assert Shape.check(binding.result_shape, event["data"]["result"]) == :ok
    refute Enum.any?(~w(operation args reference), &Map.has_key?(event["data"], &1))
    assert TinctureWire.snapshot(1, ~U[1970-01-01 00:00:00Z]) == answer(socket, 1)
    assert TinctureWire.ended(1, nil) == answer(socket, 1)

    # A name the canvas declares and the athanor does not bind: no event.
    Socket.subscribe(socket, 2, frame.bearer, "feed.results", "eth")
    assert %{"type" => "subscribed"} = answer(socket, 2)
    assert TinctureWire.snapshot(2, ~U[1970-01-01 00:00:00Z]) == answer(socket, 2)
    assert TinctureWire.ended(2, nil) == answer(socket, 2)

    # A name the canvas does not declare is refused by its declaration.
    Socket.subscribe(socket, 3, frame.bearer, "feed.results", "doge")
    assert %{"type" => "ended", "error" => %{"class" => "forbidden"}} = answer(socket, 3)

    assert Socket.state(socket).subs == %{}
    assert stream_decisions() == []
  end

  test "a validation trial's feed results are refused unavailable when the feeds cannot be read",
       %{source: source} do
    name = "sock-feed-outage-#{System.unique_integer([:positive])}"
    frame = frame!(source, name, canvas!(source, name, %{"feeds" => ["btc"]}), validation: true)

    # The feeds' table fails, and the test's transaction gives it back.
    Arca.Repo.query!("ALTER TABLE cron_schedules RENAME TO cron_schedules_unavailable")
    socket = Socket.connect({:canvas, frame.frame_id})
    Socket.subscribe(socket, 1, frame.bearer, "feed.results", "btc")

    # Refused before anything opened, not answered with nothing.
    assert %{"type" => "ended", "error" => %{"class" => "unavailable"}} = answer(socket, 1)
  end

  defp feed_binding(name) do
    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => name,
        "label" => "Feed #{name}",
        "reference" => "r:local.markets",
        "function" => "api#quote",
        "args" => %{"symbol" => String.upcase(name)},
        "interval_minutes" => 5,
        "result_shape" => %{
          "type" => "object",
          "fields" => %{
            "price" => %{"type" => "number"},
            "at" => %{"type" => "time"},
            "tags" => %{"type" => "list", "of" => %{"type" => "string", "max" => 16}}
          },
          "required" => ["price"]
        },
        "actions" => [%{"name" => "refresh", "label" => "Refresh", "kind" => "refresh"}]
      })

    binding
  end

  # The catalog's canvas-readable streams that every frame opens with no
  # subject of its own: a thread-bound one is refused to a frame bound to
  # no thread, as these are.
  defp shaped_streams do
    for %Prima.Provider.Stream{shape: %{}, filter: nil, bind: bind} = stream <-
          Sanctum.Catalog.streams(),
        bind not in [:thread, :frame],
        do: stream
  end

  # ---------------------------------------------------------------------------
  # Over a real listener
  # ---------------------------------------------------------------------------

  describe "over a real listener" do
    setup do
      {:ok, server} =
        start_supervised(
          {Bandit,
           plug: CyfrWeb.Endpoint, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      {:ok, port: port}
    end

    test "eight streams share one connection, each opened", %{source: source, port: port} do
      # The athanor holds the shipped Aqua and is filled, as a signed-in
      # person's is: `system.changes` reads the roster as it opens, which on
      # a bare athanor seeds Aqua under the athanor's claim in the
      # connection's own task, still running as the test ends; the listener
      # going kills it there, and the claim's keeper writes with no owner.
      :ok = Sanctum.TestContext.shipped!(source.athanor_id)
      Sanctum.TestContext.ready!(source.athanor_id)
      names = shaped_streams() |> Enum.map(& &1.name) |> Enum.sort() |> Enum.take(8)
      assert length(names) == 8
      frame = canvas_frame!(source, %{"data" => names})

      socket = Socket.ws_open(port, TinctureWire.socket_path(frame.frame_id))
      on_exit(fn -> :gen_tcp.close(socket) end)

      for {name, sub} <- Enum.with_index(names, 1) do
        :ok =
          Socket.ws_send(
            socket,
            Jason.encode!(TinctureWire.subscribe(sub, frame.bearer, name, nil))
          )
      end

      opened =
        Stream.repeatedly(fn -> Socket.ws_recv(socket) end)
        |> Stream.map(fn {1, json} -> Jason.decode!(json) end)
        |> Stream.filter(&(&1["type"] in ["subscribed", "ended"]))
        |> Enum.take(8)

      assert Enum.all?(opened, &(&1["type"] == "subscribed")), inspect(opened)
      assert opened |> Enum.map(& &1["sub"]) |> Enum.sort() == Enum.to_list(1..8)
    end

    # A valid subscription of exactly `bytes` bytes: its JSON, padded with
    # the whitespace JSON allows after a value.
    defp padded_subscribe(frame, bytes) do
      body = Jason.encode!(TinctureWire.subscribe(1, frame.bearer, "connections.changes", nil))
      body <> String.duplicate(" ", bytes - byte_size(body))
    end

    @tag :capture_log
    test "the message-byte bound holds across WebSocket fragments", %{source: source, port: port} do
      frame = canvas_frame!(source)
      socket = Socket.ws_open(port, TinctureWire.socket_path(frame.frame_id))
      on_exit(fn -> :gen_tcp.close(socket) end)

      over = padded_subscribe(frame, TinctureWire.max_message_bytes() + 1)
      :ok = Socket.ws_send_fragments(socket, over, 2_048)
      assert {8, <<1009::16, _reason::binary>>} = Socket.ws_recv(socket)
    end

    test "a message exactly at the byte bound is accepted, whole or in fragments",
         %{source: source, port: port} do
      frame = canvas_frame!(source)
      bytes = TinctureWire.max_message_bytes()

      for send <- [&Socket.ws_send/2, &Socket.ws_send_fragments(&1, &2, 1_000)] do
        socket = Socket.ws_open(port, TinctureWire.socket_path(frame.frame_id))
        :ok = send.(socket, padded_subscribe(frame, bytes))
        assert {1, json} = Socket.ws_recv(socket)
        assert %{"type" => "subscribed", "sub" => 1} = Jason.decode!(json)
        :gen_tcp.close(socket)
      end
    end

    @tag :capture_log
    test "a single frame one byte over the bound closes the connection",
         %{source: source, port: port} do
      frame = canvas_frame!(source)
      socket = Socket.ws_open(port, TinctureWire.socket_path(frame.frame_id))
      on_exit(fn -> :gen_tcp.close(socket) end)

      :ok = Socket.ws_send(socket, padded_subscribe(frame, TinctureWire.max_message_bytes() + 1))
      assert {8, <<1009::16, _reason::binary>>} = Socket.ws_recv(socket)
    end

    # The listener logs the frame it refused.
    @tag :capture_log
    test "a message over the wire's bound closes the connection", %{source: source, port: port} do
      frame = canvas_frame!(source)
      socket = Socket.ws_open(port, TinctureWire.socket_path(frame.frame_id))
      on_exit(fn -> :gen_tcp.close(socket) end)

      :ok = Socket.ws_send(socket, String.duplicate("x", TinctureWire.max_message_bytes() + 1))
      assert {8, <<1009::16, _reason::binary>>} = Socket.ws_recv(socket)
    end
  end

  # ---------------------------------------------------------------------------
  # A frame's state and its tells
  # ---------------------------------------------------------------------------

  describe "a frame's state and its tells" do
    @state_canvas %{"data" => ["cards.changes", "frame.state", "frame.told"]}
    @state_name "state-canvas"

    # The state canvas installed in `source`'s athanor, once each athanor.
    defp state_canvas!(source), do: canvas!(source, @state_name, @state_canvas)

    # A frame of the state canvas bound to `thread`, at the release `digest`.
    defp state_frame!(source, digest, thread),
      do: frame!(source, @state_name, digest, thread: thread)

    # A screen of `frame` subscribed to `streams`, numbered from 1, each
    # past its picture.
    defp screen!(frame, streams) do
      socket = Socket.connect({:canvas, frame.frame_id})

      for {stream, sub} <- Enum.with_index(streams, 1) do
        Socket.subscribe(socket, sub, frame.bearer, stream)
        assert %{"type" => "subscribed"} = answer(socket, sub)
        picture_of(socket, sub)
      end

      socket
    end

    # A picture's items, up to its snapshot: `{items, snapshot}`.
    defp picture_of(socket, sub, items \\ []) do
      case answer(socket, sub) do
        %{"type" => "snapshot"} = snapshot -> {Enum.reverse(items), snapshot}
        %{"type" => "event", "data" => data} -> picture_of(socket, sub, [data | items])
      end
    end

    defp put!(socket, call, key, value, base, send \\ false) do
      Socket.send_text(socket, TinctureWire.put(call, key, value, base, send))
      assert_receive {:socket, ^socket, %{"call" => ^call} = answered}, @answer_ms
      answered
    end

    defp tell(socket, value), do: Socket.send_text(socket, TinctureWire.tell(value))

    # A shared thread seating `people`, whose page the first of them
    # placed: the state canvas at `digest`, read from their registry as a
    # resolver reads it and copied into the thread.
    defp group!([placer | _] = people, digest) do
      thread = Cyfr.Test.ShareFixtures.thread!(Enum.map(people, & &1.user_id), "Planners")
      ref = Prima.EntryRef.build("t", "local", @state_name, @version)

      {:ok, %{"release_digest" => ^digest, "manifest" => stored}} =
        Compendium.inspect_entry(placer, ref)

      manifest = if is_binary(stored), do: Jason.decode!(stored), else: stored
      {:ok, declaration} = Compendium.tincture_declaration(manifest)
      actor = Sanctum.Context.actor(placer)

      # Its entry file, which a page's copy needs, laid under the row the
      # registry already holds.
      Arca.Test.UnitFixtures.tenant_entry!(placer, "t", "local", @state_name, @version,
        files: [{"index.html", "<p>state</p>"}]
      )

      {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

      {:ok, :acknowledged} =
        Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

      # A started turn of the placer's: a page is placed in an Aqua's turn.
      {:ok, day} = Arca.Test.Days.thread(actor)

      {:ok, %{turn: accepted}} =
        Arca.TurnStorage.accept_message(actor, day.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "place the board"},
          turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
        })

      {:ok, turn} =
        Arca.TurnStorage.start(actor, accepted.id, %{
          grant: Arca.Test.Actor.grant(actor.athanor_id),
          verify: &Arca.Test.Actor.admits/1,
          recovery_limit: 3,
          fence: accepted.fence
        })

      {:ok, _} =
        Sanctum.SharedThreads.set_page(
          thread.id,
          placer,
          %{
            reference: %{publisher: "local", name: @state_name, version: @version},
            version_digest: digest,
            manifest: manifest,
            declaration: declaration
          },
          %{turn_id: turn.id, fence: turn.fence}
        )

      thread
    end

    defp log_rows(user_id),
      do:
        Arca.Repo.all(
          from(l in Arca.Schemas.CallLog, where: l.user_id == ^user_id and l.tool == "state")
        )

    test "a put saves at its revision, every screen of the scope hears it with its key whole, and the log keeps neither key nor value",
         %{source: source} do
      fresh_for_the_case!()
      digest = state_canvas!(source)
      mine = screen!(state_frame!(source, digest, "daily"), ["frame.state"])
      other = screen!(state_frame!(source, digest, "daily"), ["frame.state"])

      assert %{"type" => "saved", "revision" => revision} =
               put!(mine, 1, "pinboard-7f3a", %{"trip" => "porto-lisbon-91c2"}, 0)

      for socket <- [mine, other] do
        assert %{
                 "type" => "event",
                 "stream" => "frame.state",
                 "subject" => nil,
                 "data" => %{
                   "kind" => "set",
                   "key" => "pinboard-7f3a",
                   "value" => %{"trip" => "porto-lisbon-91c2"},
                   "revision" => ^revision,
                   "by" => by,
                   "by_kind" => "person"
                 }
               } = answer(socket, 1)

        assert by == source.user_id
      end

      # One decision, whose request row holds the value's length
      # and the key redacted, never either.
      assert [row] = log_rows(source.user_id)
      assert row.action == "put" and row.status != "error"
      refute row.input =~ "pinboard-7f3a"
      refute row.input =~ "porto-lisbon-91c2"
      assert %{"value" => %{"not_kept_bytes" => _}} = Jason.decode!(row.input)
    end

    # The save reads only what state.put's declaration requires: handed
    # its least answer (`Cyfr.Test.LeastAnswers`), the frame is told saved
    # at the revision it answered.
    test "a put answered its least answer is told saved at that revision", %{source: source} do
      fresh_for_the_case!()
      mine = screen!(state_frame!(source, state_canvas!(source), "daily"), ["frame.state"])

      [tool] = Cyfr.Providers.FrameState.tools()
      [put] = tool.operations
      %{revision: revision} = Prima.Operation.example_answer(put, "saved", :least)

      answered =
        Cyfr.Test.LeastAnswers.serve(Cyfr.Providers.FrameState, fn ->
          put!(mine, 1, "draft", %{"days" => 5}, 0)
        end)

      assert %{"type" => "saved", "revision" => ^revision} = answered
    end

    test "a put on an old base, or on a key another screen removed, answers stale; an empty key is refused",
         %{source: source} do
      fresh_for_the_case!()
      digest = state_canvas!(source)
      mine = screen!(state_frame!(source, digest, "daily"), ["frame.state"])
      other = screen!(state_frame!(source, digest, "daily"), ["frame.state"])

      assert %{"type" => "saved", "revision" => first} = put!(mine, 1, "draft", "a", 0)

      assert %{"type" => "saved", "revision" => second} =
               put!(other, 1, "draft", "plan-b-5e1d", first)

      assert put!(mine, 2, "draft", "c", first) == %{
               "v" => 1,
               "type" => "refused",
               "call" => 2,
               "reason" => "stale",
               "revision" => second,
               "value" => "plan-b-5e1d"
             }

      # A put refused at commit publishes nothing.
      refute_receive {:socket, _socket, %{"type" => "event", "data" => %{"value" => "c"}}}, 300

      assert %{"type" => "saved"} = put!(other, 2, "draft", nil, second)

      assert put!(mine, 3, "draft", "d", second) == %{
               "v" => 1,
               "type" => "refused",
               "call" => 3,
               "reason" => "stale",
               "revision" => 0
             }

      assert %{"reason" => "invalid_argument"} = put!(mine, 4, "", "e", 0)

      # A stale refusal's row keeps its words, each naming the revision that
      # stood, never the key's value.
      stale = [Prima.Refusal.message({:stale, second}), Prima.Refusal.message({:stale, 0})]
      assert [_, _] = refusals = Enum.filter(log_rows(source.user_id), &(&1.error in stale))
      for row <- refusals, do: refute(inspect(row) =~ "plan-b-5e1d")
    end

    test "a put or a tell before its stream's subscription, or of a validation trial, is refused",
         %{source: source} do
      fresh_for_the_case!()
      digest = state_canvas!(source)
      cards_only = screen!(state_frame!(source, digest, "daily"), ["cards.changes"])
      hearing = screen!(state_frame!(source, digest, "daily"), ["frame.told", "frame.state"])

      assert %{"reason" => "not_found"} = put!(cards_only, 1, "draft", "a", 0)
      tell(cards_only, "unheard")
      refute_receive {:socket, ^hearing, %{"stream" => "frame.told"}}, 300

      # A connection no subscribe bound: no frame to put or tell for.
      bare = Socket.connect({:canvas, "frm_unbound"})
      assert %{"reason" => "not_found"} = put!(bare, 1, "draft", "a", 0)

      trial = frame!(source, @state_name, digest, validation: true)
      validation = Socket.connect({:canvas, trial.frame_id})
      Socket.subscribe(validation, 1, trial.bearer, "frame.state")
      assert %{"type" => "subscribed"} = answer(validation, 1)
      assert %{"type" => "ended"} = Enum.at(pushed_until_ended(validation, 1), -1)
      assert %{"reason" => "not_found"} = put!(validation, 2, "draft", "a", 0)
      tell(validation, "unheard")
      refute_receive {:socket, ^hearing, %{"stream" => "frame.told"}}, 300

      assert [] == Arca.Repo.all(from(f in Arca.Schemas.FrameState, where: f.key == "draft"))
    end

    test "a frame's puts take its invocation rate, each admitted put one decision",
         %{source: source} do
      fresh_for_the_case!()
      Cyfr.Test.Settings.put("frame_invocation_max", 3)
      Cyfr.Test.Settings.put("frame_invocation_window_ms", 60_000)
      digest = state_canvas!(source)
      # The binding subscribe takes the first request of the window.
      mine = screen!(state_frame!(source, digest, "daily"), ["frame.state"])

      assert %{"type" => "saved"} = put!(mine, 1, "a", 1, 0)
      assert %{"type" => "saved"} = put!(mine, 2, "b", 1, 0)
      assert %{"reason" => "rate_limited"} = put!(mine, 3, "c", 1, 0)

      assert [_, _] =
               Arca.Repo.all(
                 from(d in Arca.Schemas.DecisionLog,
                   where: d.tool == "state" and d.user_id == ^source.user_id
                 )
               )
    end

    test "puts of a frame whose credential is gone are recorded up to its invocation rate, and the rest answered rate_limited with no row",
         %{source: source} do
      fresh_for_the_case!()
      Cyfr.Test.Settings.put("frame_invocation_max", 4)
      Cyfr.Test.Settings.put("frame_invocation_window_ms", 60_000)
      frame = state_frame!(source, state_canvas!(source), "daily")
      # The binding subscribe takes the first request of the window.
      socket = screen!(frame, ["frame.state"])
      {:ok, _} = TinctureAuth.revoke_frame(source, frame.id)
      assert %{"type" => "ended"} = answer(socket, 1)

      reasons = for call <- 1..10, do: put!(socket, call, "plan", "late", 0)["reason"]

      assert reasons ==
               List.duplicate("not_found", 3) ++ List.duplicate("rate_limited", 7)

      assert [_, _, _] = refused_rows()
    end

    test "a tell reaches the scope's other screens that hear frame.told, never its sender nor a screen of cards alone",
         %{source: source} do
      fresh_for_the_case!()
      digest = state_canvas!(source)
      sender = screen!(state_frame!(source, digest, "daily"), ["frame.told", "frame.state"])
      # Another day's screen on the shelf: the scope is one across every day.
      earlier = screen!(state_frame!(source, digest, "daily"), ["frame.told"])
      cards_only = screen!(state_frame!(source, digest, "daily"), ["cards.changes"])
      thread = "thread_0190f3a2-7b1c-7d2e-8f3a-1b2c3d4e5f70"
      workspace = screen!(state_frame!(source, digest, thread), ["frame.told"])

      tell(sender, %{"cursor" => %{"x" => 120, "y" => 48}})

      assert %{
               "type" => "event",
               "stream" => "frame.told",
               "subject" => nil,
               "data" => %{"value" => %{"cursor" => %{"x" => 120}}, "from" => from, "at" => _}
             } = answer(earlier, 1)

      assert from == source.user_id
      refute_receive {:socket, ^sender, %{"stream" => "frame.told"}}, 300
      refute_receive {:socket, ^cards_only, %{"type" => "event"}}, 100
      refute_receive {:socket, ^workspace, %{"type" => "event"}}, 100

      # A card's reset on the shelf reaches no screen of tells alone.
      actor = Sanctum.Context.actor(source)

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.cards(actor, "daily"),
          Cyfr.Bus.Cards.new(actor, :reset, %{id: "daily"})
        )

      assert %{"type" => "resync"} = answer(cards_only, 1)
      refute_receive {:socket, ^earlier, _}, 300
    end

    test "a tell over 3,072 bytes is refused, and past 20 a second the rest are dropped",
         %{source: source} do
      fresh_for_the_case!()
      digest = state_canvas!(source)
      sender = screen!(state_frame!(source, digest, "daily"), ["frame.told"])
      hearing = screen!(state_frame!(source, digest, "daily"), ["frame.told"])

      # A JSON string's two quotes count toward its bytes. Every tell
      # takes one of the frame's 20 a second, a refused one too.
      tell(sender, String.duplicate("x", 3_071))
      tell(sender, String.duplicate("y", 3_070))
      for n <- 3..21, do: tell(sender, n)

      assert %{"data" => %{"value" => "y" <> _}} = answer(hearing, 1)
      for n <- 3..20, do: assert(%{"data" => %{"value" => ^n}} = answer(hearing, 1))
      refute_receive {:socket, ^hearing, %{"stream" => "frame.told"}}, 300
    end

    test "tells from one frame reach each receiver once and in order, a receiver paused and resumed among them",
         %{source: source} do
      fresh_for_the_case!()
      digest = state_canvas!(source)
      sender = screen!(state_frame!(source, digest, "daily"), ["frame.told"])
      steady = screen!(state_frame!(source, digest, "daily"), ["frame.told"])
      paused = screen!(state_frame!(source, digest, "daily"), ["frame.told"])

      test = self()

      Socket.update(paused, fn state ->
        send(test, :paused)

        receive do
          :resume -> state
        end
      end)

      assert_receive :paused, @answer_ms
      for n <- 1..10, do: tell(sender, n)
      send(paused, :resume)

      for socket <- [steady, paused] do
        revisions =
          for n <- 1..10 do
            assert %{"data" => %{"value" => ^n, "revision" => revision, "at" => at}} =
                     answer(socket, 1)

            assert {:ok, _at, 0} = DateTime.from_iso8601(at)
            revision
          end

        assert revisions == Enum.sort(revisions) and revisions == Enum.uniq(revisions)
        refute_receive {:socket, ^socket, %{"stream" => "frame.told"}}, 200
      end
    end

    test "a tell never returns to the frame that told it, however late, and another frame of the same person hears it at any revision",
         %{source: source} do
      fresh_for_the_case!()
      Prima.Test.RateLimiter.reset!()
      on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
      digest = state_canvas!(source)
      sender = screen!(state_frame!(source, digest, "daily"), ["frame.told"])
      sibling = screen!(state_frame!(source, digest, "daily"), ["frame.told"])
      actor = Sanctum.Context.actor(source)
      # The shelf's scope, one across every day.
      topic = Cyfr.Bus.frame_told(actor, "daily:" <> actor.athanor_id)
      :ok = Cyfr.Bus.subscribe(actor, topic)

      tell(sender, "first")
      assert_receive %FrameTold{value: "first"} = first, @answer_ms
      assert %{"data" => %{"value" => "first"}} = answer(sibling, 1)

      # Past any count of tells a connection could remember, each its own
      # second's worth under the frame's 20 a second.
      for n <- 1..70 do
        if rem(n, 20) == 0, do: Prima.Test.RateLimiter.reset!()
        tell(sender, n)
        assert %{"data" => %{"value" => ^n}} = answer(sibling, 1)
      end

      assert_receive %FrameTold{value: 70} = last, @answer_ms

      # The first tell delivered again, late: its sender hears nothing.
      :ok = Cyfr.Bus.broadcast(actor, topic, first)
      assert %{"data" => %{"value" => "first"}} = answer(sibling, 1)
      refute_receive {:socket, ^sender, %{"stream" => "frame.told"}}, 300

      # The sibling's tell, at the very revision the sender last chose:
      # the sender hears it.
      tell(sibling, "same instant")
      assert_receive %FrameTold{value: "same instant"} = theirs, @answer_ms
      assert %{"data" => %{"value" => "same instant"}} = answer(sender, 1)
      :ok = Cyfr.Bus.broadcast(actor, topic, %{theirs | revision: last.revision})
      assert %{"data" => %{"value" => "same instant"}} = answer(sender, 1)
      refute_receive {:socket, ^sibling, %{"stream" => "frame.told"}}, 300
    end

    test "in a shared thread, a tell reaches every other member's screen and a put rides the thread's row of no athanor",
         %{source: source} do
      fresh_for_the_case!()
      alice = person!("state-alice-#{System.unique_integer([:positive])}")
      digest = state_canvas!(source)
      ^digest = state_canvas!(alice)
      group = group!([source, alice], digest)

      mine = screen!(state_frame!(source, digest, group.id), ["frame.told", "frame.state"])
      theirs = screen!(state_frame!(alice, digest, group.id), ["frame.told", "frame.state"])
      own_shelf = screen!(state_frame!(alice, digest, "daily"), ["frame.told", "frame.state"])

      tell(mine, "hello")
      assert %{"data" => %{"value" => "hello", "from" => from}} = answer(theirs, 1)
      assert from == source.user_id
      refute_receive {:socket, ^mine, %{"stream" => "frame.told"}}, 300

      assert %{"type" => "saved", "revision" => revision} = put!(theirs, 1, "plan", "porto", 0)

      for socket <- [mine, theirs] do
        assert %{"data" => %{"key" => "plan", "revision" => ^revision, "by" => by}} =
                 answer(socket, 2)

        assert by == alice.user_id
      end

      # The rows are the thread's, of no athanor; the shelf of a member
      # heard none of it.
      assert [%{athanor_id: nil}] =
               Arca.Repo.all(
                 from(f in Arca.Schemas.FrameState,
                   where: f.scope == ^group.id and f.key == "plan"
                 )
               )

      refute_receive {:socket, ^own_shelf, %{"type" => "event"}}, 200
    end

    test "a frame whose right ends stops putting, telling and hearing at its notice, and its old credential opens nothing",
         %{source: source} do
      fresh_for_the_case!()
      alice = person!("state-leaver-#{System.unique_integer([:positive])}")
      digest = state_canvas!(source)
      ^digest = state_canvas!(alice)
      group = group!([source, alice], digest)

      mine = screen!(state_frame!(source, digest, group.id), ["frame.told", "frame.state"])
      leaving = state_frame!(alice, digest, group.id)
      theirs = screen!(leaving, ["frame.told", "frame.state"])

      # Another member removes Alice from the group: the removal revokes
      # her frame and announces it.
      :ok =
        Sanctum.SharedThreads.remove(
          Arca.Test.SuiteBoot.instance(),
          source.user_id,
          group.id,
          user_id: alice.user_id
        )

      for sub <- [1, 2], do: assert(%{"type" => "ended"} = answer(theirs, sub))

      tell(theirs, "after")
      assert %{"reason" => "not_found"} = put!(theirs, 9, "plan", "late", 0)
      refute_receive {:socket, ^mine, %{"stream" => "frame.told"}}, 300

      tell(mine, "to the gone")
      assert %{"type" => "saved"} = put!(mine, 1, "plan", "porto", 0)
      refute_receive {:socket, ^theirs, %{"type" => "event"}}, 300

      # The old credential opens nothing again.
      again = Socket.connect({:canvas, leaving.frame_id})
      Socket.subscribe(again, 1, leaving.bearer, "frame.told")
      assert %{"type" => "ended", "error" => %{"class" => "unauthenticated"}} = answer(again, 1)
    end

    for {ask, told} <- [put: true, put: false, tell: true, tell: false] do
      @tag ask: ask, told: told
      test "a #{ask} of a frame whose credential is gone is refused and recorded once (its streams ended first: #{told})",
           %{source: source, ask: ask, told: told} do
        fresh_for_the_case!()
        frame = state_frame!(source, state_canvas!(source), "daily")
        socket = screen!(frame, ["frame.told", "frame.state"])

        if told do
          {:ok, _} = TinctureAuth.revoke_frame(source, frame.id)
          for sub <- [1, 2], do: assert(%{"type" => "ended"} = answer(socket, sub))
          assert [] == refused_rows()
        else
          # Unannounced, its context past the freshness bound: the ask finds
          # the revocation itself.
          {1, _} =
            Arca.Repo.update_all(
              from(f in Arca.Schemas.FrameCredential, where: f.id == ^frame.id),
              set: [state: "revoked"]
            )

          Socket.update(socket, &put_in(&1.caller.ctx.validated_at, nil))
        end

        case ask do
          :put -> assert %{"reason" => "not_found"} = put!(socket, 1, "plan", "late", 0)
          :tell -> tell(socket, "late")
        end

        assert Socket.state(socket).subs == %{}
        assert [%{user_id: user_id, reason: reason}] = refused_rows()
        assert user_id == source.user_id
        assert reason =~ "revoked"
      end
    end

    test "a group's close ends its frame's subscription at its notice, and a put after it is refused",
         %{source: source} do
      fresh_for_the_case!()
      digest = state_canvas!(source)
      group = group!([source], digest)
      mine = screen!(state_frame!(source, digest, group.id), ["frame.state"])

      Cyfr.Test.ShareFixtures.close!(group.id)

      assert %{"type" => "ended"} = answer(mine, 1)
      assert %{"reason" => "not_found"} = put!(mine, 1, "plan", "porto", 0)
    end

    test "in a shared thread, a member's act on a card reaches another member's screen as a fresh picture, and never the acting member's daily screen",
         %{source: source} do
      fresh_for_the_case!()
      alice = person!("cards-alice-#{System.unique_integer([:positive])}")
      digest = state_canvas!(source)
      ^digest = state_canvas!(alice)
      group = group!([source, alice], digest)

      # Alice's Aqua writes the card, under a turn in a daily thread of hers.
      actor = Sanctum.Context.actor(alice)
      {:ok, day} = Arca.Test.Days.thread(actor)

      {:ok, %{turn: accepted}} =
        Arca.TurnStorage.accept_message(actor, day.id, %{
          message: %{author: alice.user_id, sent_by: "person", content: "go"},
          turn: %{agent: "aqua", requested_by: alice.user_id, origin: :interactive}
        })

      # Started, as the loop starts one: Aqua writes there under its stamp.
      {:ok, turn} =
        Arca.TurnStorage.start(actor, accepted.id, %{
          grant: Arca.Test.Actor.grant(actor.athanor_id),
          verify: &Arca.Test.Actor.admits/1,
          recovery_limit: 3,
          fence: accepted.fence
        })

      {:ok, [%{id: card, revision: base}]} =
        Aqua.Tape.put_cards(alice, turn, %{
          fence: turn.fence,
          cards: [%{"title" => "Trip"}],
          thread: group.id
        })

      {:ok, _} =
        Arca.TurnStorage.finish(actor, turn.id, "cancelled", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence
        })

      acting = state_frame!(source, digest, group.id)
      _mine = screen!(acting, ["cards.changes"])
      theirs = screen!(state_frame!(alice, digest, group.id), ["cards.changes"])
      own_daily = screen!(state_frame!(source, digest, "daily"), ["cards.changes"])

      # The act lands through the store's shared send, naming the frame's
      # credential, as the frame's own act does.
      {:ok, %{rows: [_]}} =
        Arca.Cards.send(Prima.Actor.system(Arca.Test.SuiteBoot.instance()), group.id, %{
          frame: group.id,
          canvas: Prima.EntryRef.build("t", "local", @state_name, @version),
          acts: [
            %{"card" => card, "act" => "change", "set" => %{"text" => "Saturday"}, "base" => base}
          ],
          person_id: source.user_id,
          origin: :interactive,
          frame_credential: acting.id
        })

      # The thread's reset reaches Alice's screen on the thread's row: its
      # fresh picture holds the card as the act left it.
      assert %{"type" => "resync"} = answer(theirs, 1)
      {items, _snapshot} = picture_of(theirs, 1)
      assert %{"text" => "Saturday"} = Enum.find(items, &(&1["id"] == card))
      refute_receive {:socket, ^own_daily, _}, 300
    end

    test "a picture names the head's revision, and a change at or below it that arrives after is dropped",
         %{source: source} do
      fresh_for_the_case!()
      digest = state_canvas!(source)
      writer = screen!(state_frame!(source, digest, "daily"), ["frame.state"])

      assert %{"type" => "saved", "revision" => set} = put!(writer, 1, "draft", "old", 0)
      assert %{"type" => "saved", "revision" => removed} = put!(writer, 2, "draft", nil, set)

      fresh = state_frame!(source, digest, "daily")
      socket = Socket.connect({:canvas, fresh.frame_id})
      Socket.subscribe(socket, 1, fresh.bearer, "frame.state")
      assert %{"type" => "subscribed"} = answer(socket, 1)
      assert {[], %{"revision" => ^removed}} = picture_of(socket, 1)

      # The committed set, held back and delivered only now: in the
      # picture already, so dropped; a newer change lands.
      actor = Sanctum.Context.actor(source)
      scope = "daily:" <> source.athanor_id
      topic = Cyfr.Bus.frame_state(actor, scope)

      held = %{
        scope: scope,
        key: "draft",
        value: "old",
        revision: set,
        by: source.user_id,
        by_kind: "person"
      }

      :ok = Cyfr.Bus.broadcast(actor, topic, Cyfr.Bus.FrameState.new(actor, :set, held))
      refute_receive {:socket, ^socket, %{"type" => "event"}}, 300

      newer = %{held | value: "new", revision: removed + 1}
      :ok = Cyfr.Bus.broadcast(actor, topic, Cyfr.Bus.FrameState.new(actor, :set, newer))
      next = removed + 1
      assert %{"data" => %{"value" => "new", "revision" => ^next}} = answer(socket, 1)
    end
  end

  # ---------------------------------------------------------------------------
  # A tincture's state, and a visit's
  # ---------------------------------------------------------------------------

  describe "what the schedules an app asked for answered" do
    @answers "schedule_answers.changes"

    # The app's page as its person opens it, and what it is handed first.
    defp reading!(ctx, name, digest) do
      frame = frame!(ctx, name, digest)
      socket = Socket.connect(:shared)
      Socket.subscribe(socket, 1, frame.bearer, @answers)
      assert answer(socket, 1) == TinctureWire.subscribed(1)
      # The picture was handed once its read is over.
      wait_until(fn -> Socket.state(socket).subs[1].read == nil end, @answer_ms)
      {socket, handed(socket)}
    end

    defp handed(socket) do
      receive do
        {:socket, ^socket, %{"type" => "event", "stream" => @answers, "data" => data}} ->
          assert {true, data} = Map.pop(data, "refresh")
          [data | handed(socket)]
      after
        0 -> []
      end
    end

    # The next answer the page hears, as its run ended.
    defp told(socket) do
      assert %{"type" => "event", "stream" => @answers, "data" => data} = answer(socket, 1)
      refute Map.has_key?(data, "refresh")
      data
    end

    defp asked!(ctx, set_by, attrs \\ %{}) do
      {:ok, row} =
        Arca.CronSchedule.create(
          Sanctum.Context.actor(ctx),
          Map.merge(
            %{
              user_id: ctx.user_id,
              set_by: set_by,
              name: "asked-#{System.unique_integer([:positive])}",
              cron_expression: Cyfr.Test.Cron.hourly_away(),
              reference: "r:local.test:1.0.0",
              resolved_reference: "r:local.test:1.0.0",
              input: ~s({"function":"api#run","args":{}}),
              next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
              cap: 1_000
            },
            attrs
          )
        )

      row
    end

    # A run of `row` that answered `answer`, ended as the scheduler ends one.
    defp answered!(ctx, row, answer) do
      actor = Sanctum.Context.actor(ctx)
      {:ok, activation} = Arca.ControlPlane.owner(ctx.instance)
      run = Prima.UUID7.generate_id("exec")
      now = DateTime.utc_now()

      Arca.Repo.insert!(%Arca.Schemas.Execution{
        id: run,
        root_execution_id: run,
        reference: row.resolved_reference,
        function: "api#run",
        input_hash: row.input |> Jason.decode!() |> Arca.Execution.hash_input(),
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        started_at: now,
        completed_at: now,
        status: "completed"
      })

      occurrence =
        Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
          id: Prima.UUID7.generate_id("occ"),
          athanor_id: ctx.athanor_id,
          schedule_id: row.id,
          scheduled_for: now,
          once: row.once,
          state: "started",
          claimed_by: activation,
          claimed_at: now,
          execution_id: run
        })

      {:ok, _} =
        Arca.ExecutionPayloads.put(actor, run, "result", Jason.encode!(answer), "schedule")

      answer? = not Opus.Schedules.Answer.none?(answer)

      assert {:ok, 1} =
               Opus.Schedules.Scheduler.complete(ctx.instance, occurrence, run, answer?)
    end

    test "reach its page as each run ends, and the last of each as it opens", %{source: source} do
      name = "sock-asks-#{System.unique_integer([:positive])}"
      digest = app!(source, name, [%{"name" => @answers}])
      {page, []} = reading!(source, name, digest)

      row = asked!(source, "tincture:local." <> name)
      answered!(source, row, %{"ok" => %{"rain" => true}})

      data = told(page)
      {:ok, _, _} = DateTime.from_iso8601(data["ran_at"])

      assert Map.delete(data, "ran_at") == %{
               "kind" => "answered",
               "schedule_id" => row.id,
               "name" => row.name,
               "ended" => "answer",
               "value" => %{"rain" => true},
               "text" => ~s({\n  "rain": true\n})
             }

      # Nothing to say, the same again and a quiet schedule's say nothing:
      # what the page hears next is what comes after them.
      answered!(source, row, nil)
      answered!(source, row, %{"ok" => %{"rain" => true}})
      quiet = asked!(source, "tincture:local." <> name, %{quiet: true})
      answered!(source, quiet, "red")
      answered!(source, row, %{"err" => "No such place"})
      assert %{"ended" => "error", "text" => "No such place"} = last = told(page)

      # A schedule of one time is gone once it ran, and its answer is not.
      once = asked!(source, "tincture:local." <> name, %{once: true, next_run_at: nil})
      answered!(source, once, "done")
      assert %{"value" => "done"} = done = told(page)
      actor = Sanctum.Context.actor(source)
      assert {:ok, %{status: "deleted"}} = Arca.CronSchedule.get(actor, once.id)

      assert {_page, [^last, ^done]} = reading!(source, name, digest)

      # One no longer kept says so, and gives way to a run that says the same.
      {:ok, [%{execution_id: run} | _]} = Arca.ScheduleOccurrences.list(actor, row.id)
      {:ok, []} = Arca.ExecutionPayloads.release(actor, [run])
      assert {_page, [%{"ended" => "gone"}, ^done]} = reading!(source, name, digest)
      answered!(source, row, %{"err" => "No such place"})
      assert %{"ended" => "error", "text" => "No such place"} = told(page)

      # What a person deletes takes its answer with it.
      {:ok, _} = Arca.CronSchedule.soft_delete(actor, row.id)
      assert {_page, [%{"value" => "done"}]} = reading!(source, name, digest)
    end

    # The acts of a person after which nothing of the schedule stands.
    defp let_go!(ctx, row, :deleted),
      do: schedule!(ctx, %{"action" => "delete", "schedule_id" => row.id})

    defp let_go!(ctx, row, :quieted), do: edit!(ctx, row, %{"quiet" => true})

    defp let_go!(ctx, row, :changed),
      do: edit!(ctx, row, %{"input" => %{"function" => "api#run", "args" => %{"n" => 1}}})

    defp let_go!(ctx, row, :uninstalled) do
      {:ok, entry} = Prima.EntryRef.parse(row.reference)
      entry = %{name: entry.name, kind: "r", publisher: "local", version: "1.0.0"}

      assert {:ok, %{taken: [_]}} =
               Compendium.Cascade.take(ctx, entry, %{registrations: [row.id]})
    end

    defp edit!(ctx, row, change) do
      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), row.id)

      schedule!(
        ctx,
        Map.merge(change, %{
          "action" => "update",
          "schedule_id" => row.id,
          "definition" => Arca.CronSchedule.definition(now)
        })
      )
    end

    defp schedule!(ctx, args),
      do: assert({:ok, _} = Opus.Schedules.Provider.handle("schedule", ctx, args))

    # A schedule of a reagent that is there, so its call can be changed.
    defp of_reagent!(ctx, app) do
      name = "watch-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: name, version: "1.0.0"},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      reference = "r:local.#{name}:1.0.0"
      asked!(ctx, app, %{reference: reference, resolved_reference: reference})
    end

    @let_go [:deleted, :quieted, :changed, :uninstalled]

    test "leave its open page once the person lets go of them", %{source: source} do
      name = "sock-asks-#{System.unique_integer([:positive])}"
      app = "tincture:local." <> name
      digest = app!(source, name, [%{"name" => @answers}])
      {page, []} = reading!(source, name, digest)

      for act <- @let_go do
        row = of_reagent!(source, app)
        answered!(source, row, "red")
        assert %{"kind" => "answered", "value" => "red"} = told(page)
        let_go!(source, row, act)

        assert told(page) == %{
                 "kind" => "removed",
                 "schedule_id" => row.id,
                 "name" => nil,
                 "ran_at" => nil,
                 "ended" => nil,
                 "value" => nil,
                 "text" => nil
               }
      end

      # An edit that lets go of nothing, and a schedule of one time going by
      # itself, remove no answer.
      row = asked!(source, app)
      answered!(source, row, "red")
      assert %{"value" => "red"} = told(page)
      edit!(source, row, %{"name" => "renamed"})
      once = asked!(source, app, %{once: true, next_run_at: nil})
      answered!(source, once, "done")
      assert %{"value" => "done"} = told(page)
      answered!(source, row, "green")
      assert %{"value" => "green"} = told(page)
    end

    # The bytes of `red` read only once the test says so.
    defmodule HeldAnswers do
      @behaviour Arca.ExecutionPayloads.Store
      alias Arca.ExecutionPayloads.Store.Overlay

      @impl true
      defdelegate put(actor, segments, bytes), to: Overlay
      @impl true
      defdelegate delete(actor, segments), to: Overlay

      @impl true
      def get(actor, segments) do
        if test = Process.get(:holds_answer) do
          send(test, {:reading_answer, self()})
          receive do: (:read_on -> :ok)
        end

        Overlay.get(actor, segments)
      end
    end

    # A run of `row` that ended, its answer still being read to be told.
    defp held_answer!(ctx, row, answer) do
      Prima.Test.Env.put_app_env(:arca, :execution_payload_store, __MODULE__.HeldAnswers)
      test = self()

      ending =
        Task.async(fn ->
          Process.put(:holds_answer, test)
          Arca.Instance.bind(ctx.instance, fn -> answered!(ctx, row, answer) end)
        end)

      assert_receive {:reading_answer, reader}, @answer_ms

      fn ->
        send(reader, :read_on)
        Task.await(ending, @answer_ms)
      end
    end

    test "are told by what stands then, never after a newer one or their removal",
         %{source: source} do
      name = "sock-asks-#{System.unique_integer([:positive])}"
      app = "tincture:local." <> name
      digest = app!(source, name, [%{"name" => @answers}])
      {page, []} = reading!(source, name, digest)

      row = asked!(source, app, %{concurrency: "allow"})
      read_on = held_answer!(source, row, "red")
      answered!(source, row, "green")
      assert %{"value" => "green"} = told(page)
      read_on.()

      for act <- @let_go do
        row = of_reagent!(source, app)
        read_on = held_answer!(source, row, "red")
        let_go!(source, row, act)
        id = row.id
        assert {^act, %{"kind" => "removed", "schedule_id" => ^id}} = {act, told(page)}
        read_on.()
      end

      # What the page hears next is what comes after them.
      answered!(source, row, "last")
      assert %{"value" => "last"} = told(page)
    end

    test "reach no other app, no other person's of the same name and no visit", %{source: source} do
      name = "sock-asks-#{System.unique_integer([:positive])}"
      streams = [%{"name" => @answers}]
      digest = app!(source, name, streams)
      visitor = person!("visitor-#{System.unique_integer([:positive])}")

      {:ok, share} =
        Sanctum.TestContext.confirming(
          source,
          &Sanctum.Shares.create(&1, %{audience: "everyone", tincture: "t:local.#{name}"})
        )

      others = [
        {source, name <> "-b", app!(source, name <> "-b", streams)},
        {visitor, name, app!(visitor, name, streams)}
      ]

      row = asked!(source, "tincture:local." <> name)
      # The same name from another publisher is another app.
      acme = asked!(source, "tincture:acme." <> name)
      answered!(source, row, "before")
      answered!(source, acme, "acme's")

      pages =
        for {ctx, name, digest} <- others do
          assert {page, []} = reading!(ctx, name, digest)
          page
        end

      {own, [%{"value" => "before"}]} = reading!(source, name, digest)
      answered!(source, acme, "acme's again")
      answered!(source, row, "after")
      assert %{"value" => "after"} = told(own)

      # What each other page hears first is its own.
      for {page, {ctx, name, _digest}} <- Enum.zip(pages, others) do
        answered!(ctx, asked!(ctx, "tincture:local." <> name), "mine")
        assert %{"value" => "mine"} = told(page)
      end

      # A visit of a share, and a canvas, which can declare no such stream.
      visit = visit_frame!(visitor, share)
      canvas = canvas_frame!(source, %{"data" => ["runs.changes"]})

      for {frame, path} <- [{visit, :shared}, {canvas, {:canvas, canvas.frame_id}}] do
        socket = Socket.connect(path)
        Socket.subscribe(socket, 1, frame.bearer, @answers)
        assert %{"type" => "ended", "error" => %{"class" => "forbidden"}} = answer(socket, 1)
      end
    end
  end

  describe "a tincture's state and its visits" do
    # An app keeping its state, owned by the case's person (`source`), and
    # its share to everyone: a visitor in an athanor of their own opens it
    # from a frame whose credential row names the share.
    defp visited_app!(source) do
      name = "sock-visit-#{System.unique_integer([:positive])}"

      digest =
        app!(source, name, [
          %{"name" => "frame.state"},
          %{"name" => "frame.told"},
          %{"name" => "connections.changes"}
        ])

      {:ok, share} =
        Sanctum.TestContext.confirming(
          source,
          &Sanctum.Shares.create(&1, %{audience: "everyone", tincture: "t:local.#{name}"})
        )

      %{name: name, digest: digest, share: share}
    end

    defp visit_frame!(visitor, share) do
      {:ok, %{tincture: tincture}} = Sanctum.TinctureAccess.get_shared(visitor, share.id, :active)
      reference = %{publisher: tincture.publisher, name: tincture.name, version: tincture.version}
      frame_id = "frm_sock_#{System.unique_integer([:positive])}"

      {:ok, %{credential: bearer, id: id}} =
        TinctureAuth.mint_frame_credential(
          visitor,
          reference,
          tincture.release_digest,
          frame_id,
          share.id
        )

      %{bearer: bearer, id: id, frame_id: frame_id}
    end

    # A window of an app (the shared path) subscribed to `streams`,
    # numbered from 1, each past its picture.
    defp window!(frame, streams) do
      socket = Socket.connect(:shared)

      for {stream, sub} <- Enum.with_index(streams, 1) do
        Socket.subscribe(socket, sub, frame.bearer, stream)
        assert %{"type" => "subscribed"} = answer(socket, sub)
        picture_of(socket, sub)
      end

      socket
    end

    # Revalidation reads the frame's credential row, then its share, and a
    # revoke commits both at once: it lands after both reads or between
    # them, each order taken here on purpose. Either way the visit ends by
    # the one refusal.
    for order <- [:after_both, :between] do
      @tag order: order
      test "a revoke ends a visit's subscriptions by one refusal, #{order} of the reads",
           %{source: source, order: order} do
        fresh_for_the_case!()
        visitor = person!("visitor-#{System.unique_integer([:positive])}")
        %{share: share} = visited_app!(source)
        frame = visit_frame!(visitor, share)
        socket = window!(frame, ["frame.state"])

        case order do
          :after_both ->
            {:ok, _took} =
              Sanctum.Shares.revoke(source, share.id, Map.take(share, [:audience, :thread_id]))

          :between ->
            {1, _} =
              Arca.Repo.update_all(from(s in Arca.Schemas.Share, where: s.id == ^share.id),
                set: [status: "revoked"]
              )

            :ok =
              Cyfr.Bus.broadcast_global(
                Arca.Test.SuiteBoot.instance(),
                Cyfr.Bus.caller_invalidated_global(),
                Cyfr.Bus.CallerInvalidated.new("any")
              )
        end

        moved = Compendium.frame_moved()

        assert %{"type" => "ended", "error" => %{"class" => "forbidden", "message" => message}} =
                 answer(socket, 1)

        assert message == moved.message
      end
    end

    test "the owner's window and a visit put, tell and hear one state, `by` and `from` naming " <>
           "each; a visit's put with send is refused and one without saves",
         %{source: source} do
      fresh_for_the_case!()
      visitor = person!("visitor-#{System.unique_integer([:positive])}")
      %{name: name, digest: digest, share: share} = visited_app!(source)

      owner = window!(frame!(source, name, digest), ["frame.state", "frame.told"])
      visit = window!(visit_frame!(visitor, share), ["frame.state", "frame.told"])

      assert %{"type" => "saved", "revision" => mine} = put!(owner, 1, "plan", "porto", 0)

      for socket <- [owner, visit] do
        assert %{"data" => %{"key" => "plan", "revision" => ^mine, "by" => by}} =
                 answer(socket, 1)

        assert by == source.user_id
      end

      assert %{"type" => "refused", "reason" => "invalid_argument"} =
               put!(visit, 2, "plan", "lisbon", mine, true)

      assert %{"type" => "saved", "revision" => theirs} = put!(visit, 3, "plan", "lisbon", mine)

      for socket <- [owner, visit] do
        assert %{"data" => %{"value" => "lisbon", "revision" => ^theirs, "by" => by}} =
                 answer(socket, 1)

        assert by == visitor.user_id
      end

      tell(visit, "hello")
      assert %{"data" => %{"value" => "hello", "from" => from}} = answer(owner, 2)
      assert from == visitor.user_id

      # The state is the owner's athanor's, under the tincture's scope.
      scope = Arca.FrameState.tincture_scope(Sanctum.Context.actor(source), "local", name)

      assert [%{athanor_id: athanor}] =
               Arca.Repo.all(
                 from(f in Arca.Schemas.FrameState, where: f.scope == ^scope and f.key == "plan")
               )

      assert athanor == source.athanor_id
    end

    test "a visit's frame is refused every subscription but its share's state and tells, with " <>
           "the tincture installed in the visitor's athanor too, and hears nothing of either athanor",
         %{source: source} do
      fresh_for_the_case!()
      visitor = person!("visitor-#{System.unique_integer([:positive])}")
      %{name: name, share: share} = visited_app!(source)

      # The visitor installed the same app: their own window keeps its own
      # scope and opens their own athanor's stream.
      mine =
        app!(visitor, name, [
          %{"name" => "frame.state"},
          %{"name" => "frame.told"},
          %{"name" => "connections.changes"}
        ])

      own_frame = frame!(visitor, name, mine)
      own = window!(own_frame, ["frame.state"])
      Socket.subscribe(own, 2, own_frame.bearer, "connections.changes")
      assert answer(own, 2) == TinctureWire.subscribed(2)
      wait_until(fn -> listeners(visitor) == 1 end, @answer_ms)

      frame = visit_frame!(visitor, share)
      visit = window!(frame, ["frame.state", "frame.told"])
      Socket.subscribe(visit, 3, frame.bearer, "connections.changes")

      assert %{"type" => "ended", "error" => %{"class" => "forbidden"}} = answer(visit, 3)

      changed(source)
      changed(visitor)
      assert %{"stream" => "connections.changes"} = answer(own, 2)

      assert %{"type" => "saved"} = put!(own, 1, "plan", "mine", 0)
      assert %{"data" => %{"value" => "mine"}} = answer(own, 1)
      refute_receive {:socket, ^visit, %{"type" => "event"}}, 300
    end

    test "a visiting window disconnected while the owner removes a key gets, on reconnecting, a " <>
           "picture without it",
         %{source: source} do
      fresh_for_the_case!()
      visitor = person!("visitor-#{System.unique_integer([:positive])}")
      %{name: name, digest: digest, share: share} = visited_app!(source)

      owner = window!(frame!(source, name, digest), ["frame.state"])
      frame = visit_frame!(visitor, share)
      visit = window!(frame, ["frame.state"])

      assert %{"type" => "saved", "revision" => set} = put!(owner, 1, "plan", "porto", 0)
      assert %{"data" => %{"key" => "plan"}} = answer(visit, 1)
      Socket.stop(visit)

      assert %{"type" => "saved"} = put!(owner, 2, "plan", nil, set)

      again = Socket.connect(:shared)
      Socket.subscribe(again, 1, frame.bearer, "frame.state")
      assert %{"type" => "subscribed"} = answer(again, 1)
      assert {[], %{"type" => "snapshot"}} = picture_of(again, 1)
    end
  end

  defp pushed_until_ended(socket, sub, seen \\ []) do
    case answer(socket, sub) do
      %{"type" => "ended"} = ended -> Enum.reverse([ended | seen])
      other -> pushed_until_ended(socket, sub, [other | seen])
    end
  end

  defp person!(namespace) do
    {person, user} =
      Sanctum.TestContext.person!(%{
        Sanctum.TestContext.local()
        | user_id: "local|local|#{namespace}",
          namespace: namespace
      })

    own = Sanctum.Test.People.athanor!(user)
    issuer = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})
    {:ok, session} = Sanctum.TestContext.create_session(issuer)

    {:ok, ctx} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        entry: :loopback,
        via: :screen
      )

    ctx
  end
end
