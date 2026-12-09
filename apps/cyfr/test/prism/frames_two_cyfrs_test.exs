# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism.FramesTwoCyfrsTest do
  @moduledoc """
  A thread's frame under two CYFRs open in one BEAM: B is seeded with A's
  local ids (`Cyfr.Test.Instances`), so the same person, athanor and
  thread id stand in both, and a frame that reached the other CYFR's row
  has crossed a CYFR, not an id. A shell's frames are a value in its own
  view; what keeps state is each frame's credential row, in its CYFR's
  file.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances
  alias Prism.Frames
  alias Sanctum.TinctureAuth

  setup_all do
    Instances.open_b!()
    :ok
  end

  setup tags do
    Instances.checkout!(tags)
    :ok
  end

  test "frames opened for one thread id in two CYFRs stand apart, each with its own row, and discarding one leaves the other" do
    thread_id = Prima.UUID7.generate_id("thread")
    a = shell!(Instances.a(), :loopback, nil, thread_id)
    b = shell!(Instances.b(), :proxy, Instances.origin(:b), thread_id)

    a_id = Frames.get(a.frames, {:canvas, thread_id}).credential_id
    b_id = Frames.get(b.frames, {:canvas, thread_id}).credential_id

    assert {:ok, %{thread: ^thread_id}} = binding(a, a_id)
    assert {:ok, %{thread: ^thread_id}} = binding(b, b_id)
    assert binding(a, b_id) == {:error, :not_found}
    assert binding(b, a_id) == {:error, :not_found}

    a = %{a | frames: in_cyfr(a, fn -> Frames.discard_thread(a.source, a.frames, thread_id) end)}

    assert Frames.get(a.frames, {:canvas, thread_id}) == nil
    assert binding(a, a_id) == {:error, :revoked}
    assert {:ok, %{thread: ^thread_id}} = binding(b, b_id)
    assert %{state: :live} = Frames.get(b.frames, {:canvas, thread_id})
  end

  # A shell of the test athanor's owner in `instance`, signed in at
  # `address` (the CYFR's private address for nil) and reached by `entry`:
  # their session, the canvas installed and granted, the workspace thread
  # `thread_id` and its frame opened and shown, run bound to that CYFR as
  # the shell's view is.
  defp shell!(instance, entry, address, thread_id) do
    in_cyfr(%{instance: instance}, fn ->
      source = source!(instance, entry, address || Sanctum.private_address(instance))
      actor = Sanctum.Context.actor(source)
      board = canvas!(source)
      workspace!(actor, thread_id)
      thread = %{kind: "workspace", id: thread_id, title: "Moon report"}
      arrangement = %{postures: %{}, browser: nil, playground: nil}

      frames =
        Frames.new()
        |> then(&Frames.show_thread(source, &1, thread_id, arrangement, [board], "desk"))
        |> then(&Frames.open_thread(source, &1, thread, board))

      %{instance: instance, source: source, frames: frames}
    end)
  end

  defp in_cyfr(%{instance: instance}, fun), do: Arca.Instance.bind(instance, fun)

  defp binding(shell, id),
    do: in_cyfr(shell, fn -> TinctureAuth.frame_binding(shell.source, id) end)

  # The owner's session in `instance`, made at `address` and established
  # there as a request by `entry` is.
  defp source!(instance, entry, address) do
    person = owner!(instance)

    ctx =
      Sanctum.Context.build(
        instance: instance,
        user_id: person.id,
        provider: "local",
        athanor_id: Sanctum.TestContext.athanor_id(),
        permissions: Sanctum.Context.person_permissions(),
        auth_method: :session
      )

    {:ok, %{token: token}} = Sanctum.TestContext.create_session(ctx, address)
    {:ok, source} = Sanctum.Caller.establish(instance, token, entry: entry)
    source
  end

  # The test athanor's owner in `instance`'s file, with their account's
  # identity row: B is seeded with A's local ids, so the owner's id is the
  # same in both.
  defp owner!(instance) do
    id = Arca.Test.Actor.owner_id()

    person =
      case Sanctum.Tenancy.Users.get(instance, id) do
        {:ok, person} ->
          person

        {:error, :not_found} ->
          now = DateTime.utc_now()

          {:ok, person} =
            Arca.Test.People.mint(Prima.Actor.system(instance), %{
              id: id,
              namespace: Sanctum.TestContext.local().namespace,
              prefs: "{}",
              first_seen_at: now,
              last_seen_at: now,
              created_at: now,
              updated_at: now
            })

          person
      end

    Sanctum.TestContext.account!(id, instance: instance)
    person
  end

  defp canvas!(source) do
    manifest = %{
      "name" => "board",
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html", "canvas" => %{"data" => ["runs.changes"]}}
    }

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, "board"), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(source), %{
        id: "cmp_board",
        name: "board",
        version: "1.0.0",
        kind: "t",
        description: "board",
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

    Sanctum.Test.ConsentFixtures.grant_tincture!(source, "t:local.board")

    %{
      id: "t:local.board",
      publisher: "local",
      name: "board",
      version: "1.0.0",
      manifest: manifest,
      entry: "index.html",
      athanor_segment: nil,
      public: false
    }
  end

  defp workspace!(actor, thread_id) do
    {:ok, daily} = Arca.ThreadStorage.daily(actor, Date.utc_today())

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: thread_id,
        title: "Moon report",
        opened_from: "msg_ask",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: actor.user_id,
          content: "write the moon report",
          payload: %{"ask" => "write the moon report"}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: "Moon report", payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: actor.user_id,
        origin: :interactive
      })

    workspace
  end
end
