# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Providers.FrameStateTest do
  @moduledoc """
  A frame's state and its tells (`Cyfr.Providers.FrameState`): the
  configured providers declare `state.put`, `frame.state` and
  `frame.told`, and a canvas reading both publishes; `frame.state`'s
  refresh answers every key with its writer and kind and the head's
  revision, an emptied scope's too; `state.put` is the frame socket's
  alone, refused `forbidden` with nothing written to a session, a key and
  a frame's system action, and refused at publication in
  `tincture.actions`; and the log's public read of a put shows its
  value's size and digest and its key redacted, never either, a `stale`
  refusal's too.
  """

  # Mints frame credentials and writes a frame's state, process-wide.
  use CyfrWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Compendium.Tincture.Rules
  alias Prima.TinctureWire
  alias Sanctum.TinctureAuth

  @version "1.0.0"
  @canvas "state-provider-canvas"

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

  # A tincture version written as the registry holds one, past the
  # publication check.
  defp version!(ctx, name, tincture) do
    manifest = %{
      "name" => name,
      "version" => @version,
      "publisher" => "local",
      "tincture" => tincture
    }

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

  # A frame of `name` bound to `thread`, and its context as the frame
  # credential establishes it.
  defp framed!(source, name, digest, thread) do
    reference = %{publisher: "local", name: name, version: @version}
    frame_id = "frm_state_#{System.unique_integer([:positive])}"

    {:ok, %{credential: bearer, id: id}} =
      TinctureAuth.mint_frame_credential(source, reference, digest, frame_id, thread)

    {:ok, ctx} =
      Sanctum.Caller.establish(
        Arca.Test.SuiteBoot.instance(),
        {:frame_credential, bearer},
        entry: :loopback,
        via: :frame
      )

    %{bearer: bearer, id: id, ctx: ctx}
  end

  defp canvas!(source),
    do:
      version!(source, @canvas, %{
        "entry" => "index.html",
        "canvas" => %{"data" => ["frame.state", "frame.told"]}
      })

  defp put(ctx, key, value, base) do
    Sanctum.Gate.call_external("state", %{ctx | frame_socket: true}, %{
      "action" => "put",
      "key" => key,
      "value" => Jason.encode!(value),
      "base" => base,
      "send" => false
    })
  end

  defp stored, do: Arca.Repo.all(from(f in Arca.Schemas.FrameState, where: f.key != ""))

  describe "the declarations" do
    test "the configured providers declare state.put, frame.state and frame.told" do
      assert {:ok, {Cyfr.Providers.FrameState, _meta}} = Sanctum.Catalog.lookup("state")
      assert {:ok, _declared} = Sanctum.Catalog.action_declaration("state.put")

      for {name, topic} <- [{"frame.state", :frame_state}, {"frame.told", :frame_told}] do
        assert {:ok, {Cyfr.Providers.FrameState, stream}} = Sanctum.Catalog.lookup_stream(name)
        assert %{topic: ^topic, bind: :frame} = stream
        assert Prima.Provider.Stream.valid?(stream)
      end
    end

    test "a canvas reading both publishes, and a tincture naming state.put in its actions does not" do
      canvas = %{
        "tincture" => %{
          "entry" => "index.html",
          "canvas" => %{"data" => ["frame.state", "frame.told", "cards.changes"]}
        }
      }

      assert {:ok, declaration} = Rules.validate_declaration(canvas)
      assert Rules.check_streams(declaration, Sanctum.Catalog.streams()) == :ok

      for tincture <- [
            %{"entry" => "index.html", "actions" => ["state.put"]},
            %{"entry" => "index.html", "actions" => ["state.put"], "canvas" => %{}}
          ] do
        assert Rules.validate_declaration(%{"tincture" => tincture}) ==
                 {:error,
                  {:invalid_tincture,
                   "tincture.actions names state.put: a frame puts its state through its " <>
                     "stream connection alone"}}
      end
    end
  end

  # The put's success is held to the entry it declares; a frame's save
  # reads its revision (`Emissary.Web.FrameSocket`).
  describe "what state.put answers" do
    test "state.put declares what it answers, and its success is that entry", %{source: source} do
      [tool] = Cyfr.Providers.FrameState.tools()
      assert Enum.all?(tool.operations, &match?([_ | _], Prima.Operation.entries(&1)))

      frame = framed!(source, @canvas, canvas!(source), "daily")
      held = &Prima.Test.Answers.assert_answer(Cyfr.Providers.FrameState, "state", &1, &2, &3)

      %{revision: first} = held.("put", "saved", put(frame.ctx, "draft", %{"days" => 5}, 0))
      held.("put", "saved", put(frame.ctx, "draft", nil, first))
    end
  end

  describe "frame.state's picture" do
    test "is every key with its writer and kind and the head's revision; an emptied scope answers none at its revision",
         %{source: source} do
      frame = framed!(source, @canvas, canvas!(source), "daily")
      scope = "daily:" <> source.athanor_id

      assert {:ok, [], %{revision: 0}} = Cyfr.Providers.FrameState.picture(frame.ctx, scope)

      assert {:ok, %{revision: first}} = put(frame.ctx, "draft", %{"days" => 5}, 0)
      assert {:ok, %{revision: second}} = put(frame.ctx, "budget", 900, 0)

      assert {:ok, items, %{revision: ^second}} =
               Cyfr.Providers.FrameState.picture(frame.ctx, scope)

      by = source.user_id

      assert [
               %{key: "budget", value: 900, revision: ^second, by: ^by, by_kind: "person"},
               %{key: "draft", value: %{"days" => 5}, revision: ^first, kind: "set"}
             ] = items

      refute Enum.any?(items, &(&1.key == ""))

      assert {:ok, %{revision: _}} = put(frame.ctx, "draft", nil, first)
      assert {:ok, %{revision: last}} = put(frame.ctx, "budget", nil, second)
      assert {:ok, [], %{revision: ^last}} = Cyfr.Providers.FrameState.picture(frame.ctx, scope)
    end

    test "of a scope the frame is not bound to is not found", %{source: source} do
      frame = framed!(source, @canvas, canvas!(source), "daily")

      assert {:error, :not_found} =
               Cyfr.Providers.FrameState.picture(frame.ctx, "daily:ath_another")
    end
  end

  describe "state.put" do
    test "is refused forbidden, with nothing written, to a session and a key", %{source: source} do
      frame = framed!(source, @canvas, canvas!(source), "daily")

      for caller <- [source, Sanctum.TestContext.via(source, :mcp), frame.ctx] do
        assert {:error, %Prima.Refusal{class: :forbidden, message: message}} =
                 Sanctum.Gate.call_external("state", caller, %{
                   "action" => "put",
                   "key" => "draft",
                   "value" => ~s("x"),
                   "base" => 0,
                   "send" => false
                 })

        assert message =~ "(frame_socket)"
      end

      assert stored() == []
    end

    test "is refused forbidden through a frame's system action, even one its version declares",
         %{source: source} do
      # Written past publication, which refuses it.
      digest =
        version!(source, "state-app", %{"entry" => "index.html", "actions" => ["state.put"]})

      frame = framed!(source, "state-app", digest, nil)

      body =
        TinctureWire.request(:action, %{
          operation: "state.put",
          args: %{"key" => "draft", "value" => ~s("x"), "base" => 0, "send" => false}
        })

      conn =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("origin", "null")
        |> put_req_header("authorization", TinctureWire.bearer(frame.bearer))
        |> post(TinctureWire.route(:action), Jason.encode!(body))

      assert {:refused, %{class: "forbidden"}} =
               TinctureWire.decode_answer(:action, Jason.decode!(conn.resp_body))

      assert stored() == []
    end

    test "the log's public read holds a put's size and digest and its key redacted, a stale refusal's too",
         %{source: source} do
      frame = framed!(source, @canvas, canvas!(source), "daily")

      assert {:ok, %{revision: revision}} =
               put(frame.ctx, "pinboard-7f3a", "porto-lisbon-91c2", 0)

      assert {:error, %Prima.Refusal{class: :stale, reason: {:stale, ^revision, value}}} =
               put(frame.ctx, "pinboard-7f3a", "madrid-0b4e", 0)

      # The value reaches the socket's answer alone.
      assert value == "porto-lisbon-91c2"

      assert {:ok, %{logs: logs}} =
               Sanctum.Gate.call_external("call_log", source, %{"action" => "list"})

      puts = Enum.filter(logs, &(&1.tool == "state"))
      assert [_, _] = puts
      read = inspect(puts)

      for secret <- ["pinboard-7f3a", "porto-lisbon-91c2", "madrid-0b4e"],
          do: refute(read =~ secret)

      for %{input: input} <- puts do
        assert %{"key" => redacted, "value" => %{"size" => _, "digest" => "sha256:" <> _}} =
                 input

        refute redacted == "pinboard-7f3a"
      end

      assert Enum.any?(puts, &(&1.error == Prima.Refusal.message({:stale, revision})))
    end
  end
end
