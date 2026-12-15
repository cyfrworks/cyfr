# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.StorageAnswerBoundTest do
  @moduledoc """
  A storage read crosses back to its runner as one host answer, sealed,
  within the bound every host answer has on its way: CYFR's and the relay
  frame's. A read on each side of that room, run through the files
  reagent as the seed ships it: the largest file whose answer fits is
  answered whole, and one byte more is refused by the storage owner as
  `response_too_large`, in its own sentence, whatever the node's
  `max_response_size` allows. The reagent hands the refusal on as its
  result, and neither read fails in transport: each storage call crosses
  the wire and is answered.

  The reagent is `r:local.files`, installed from the repository's seed
  and run on its manifest by the runtime in a runner over the suite's
  wire (`Cyfr.Test.TwoServices`). The run is nobody's to watch, so the
  person stands answered "always" for its storage read line. Its
  `api#read-text` reads the whole file through `cyfr:host/storage` and
  answers a few of its bytes beside its size, so the run's own result
  stays far inside what a close carries.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.{SeedBundle, TwoServices}

  @moduletag timeout: 120_000

  @seed_root Path.expand("../../../../../seed", __DIR__)
  @files "r:local.files"
  # Two paths of one length, so their answers differ only by their content.
  @at "data/at.txt"
  @up "data/up.txt"
  # The bytes of a file the run answers.
  @shown 16

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    test_path =
      Path.join(System.tmp_dir!(), "storage_bound_#{System.unique_integer([:positive])}")

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    # The real tracked bundle, served in place through the seed overlay.
    Prima.Test.Env.put_app_env(:arca, :seed_path, @seed_root)

    # A person signed in, whose own runs over the API nobody watches.
    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:api))
    Sanctum.TestContext.ready!(ctx.athanor_id)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )

      File.rm_rf!(test_path)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    files = SeedBundle.local_unit!(@seed_root, "r", "files")
    unit = Compendium.EntryPath.version_dir("r", "local", files.name, files.version)
    :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), unit)
    {:ok, _entry} = Compendium.Registry.register_from_arca(ctx, unit)

    line = "storage read data/"

    {:ok, _standing} =
      Sanctum.Questions.set(
        ctx,
        "local",
        "files",
        line,
        Sanctum.Questions.line_digest(line),
        %Prima.Question.Standing{effect: :allow, caller: :person}
      )

    {:ok, ctx: ctx}
  end

  test "a read whose answer one host answer carries is answered whole, and one byte more is " <>
         "refused by the storage owner, neither failing in transport",
       %{ctx: ctx} do
    room = answer_room()
    n = largest(0, room, &(answer_text(@at, &1) <= room))
    assert answer_text(@up, n + 1) > room

    # The manifest allows both reads: what refuses the longer is the
    # answer's room, not the node's response limit.
    {:ok, %{authority: authority}} = Opus.Admission.root(ctx, @files)
    assert n + 1 <= Prima.Authority.limits(authority).max_response_size

    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, ["data", "at.txt"], :binary.copy("x", n))
    :ok = Arca.put(actor, ["data", "up.txt"], :binary.copy("x", n + 1))

    {whole, at_id} = read_text!(ctx, @at)

    assert whole == %{
             "ok" => %{
               "content" => String.duplicate("x", @shown),
               "size" => n,
               "offset" => 0,
               "length" => @shown
             }
           }

    {refused, up_id} = read_text!(ctx, @up)
    sentence = "Storage read (#{n + 1} bytes) exceeds what one answer carries back"

    assert refused == %{
             "err" => %{"refused" => %{"reason" => "response_too_large", "message" => sentence}}
           }

    # Each storage call crossed the wire and was answered: the whole file,
    # then the storage owner's refusal.
    TwoServices.settled!()

    assert [%{action: :forward, answer: %{"ok" => %{"path" => @at, "size" => ^n}}}] =
             TwoServices.calls(:storage, at_id)

    assert [
             %{
               action: :forward,
               answer: %{
                 "error" => "guest_error",
                 "type" => "response_too_large",
                 "message" => ^sentence
               }
             }
           ] = TwoServices.calls(:storage, up_id)
  end

  # A root run of the files reagent's `api#read-text` on `path`, answering
  # `@shown` bytes of it: its result and its execution's id.
  defp read_text!(ctx, path) do
    id = Prima.UUID7.execution_id()
    call = %{"function" => "api#read-text", "args" => %{"path" => path, "limit" => @shown}}

    assert {:ok, %{status: :completed, output: output}} =
             Opus.run_root(ctx, @files, call, execution_id: id)

    {output, id}
  end

  # The longest answer text whose seal fits the bound every host answer has
  # on its way back to the runner, CYFR's and the relay frame's, found as
  # the storage owner finds it (`Opus.GuestStorage`).
  defp answer_room do
    max = min(Prima.HostAPI.max_answer_bytes(), Prima.RunnerRelay.max_answer_body_bytes())
    Enum.find(div(3 * max, 4)..0//-1, &(Prima.WorkerAuth.sealed_bytes(&1) <= max))
  end

  # The text of the answer to a whole read of a file of `n` bytes at
  # `path`, as the host call answers it.
  defp answer_text(path, n) do
    answer = %{
      "path" => path,
      "content" => Base.encode64(:binary.copy("x", n)),
      "size" => n,
      "encoding" => "base64"
    }

    byte_size(Jason.encode!(Prima.WorkerWire.ok(answer)))
  end

  # The largest n in lo..hi that `fits?` holds for, given it holds at lo
  # and, past the first n it fails for, holds for no larger one.
  defp largest(lo, hi, _fits?) when lo >= hi, do: lo

  defp largest(lo, hi, fits?) do
    mid = div(lo + hi + 1, 2)
    if fits?.(mid), do: largest(mid, hi, fits?), else: largest(lo, mid - 1, fits?)
  end

  test "the shipped files reagent gives its person five minutes to answer", %{ctx: ctx} do
    {:ok, %{authority: authority}} = Opus.Admission.root(ctx, @files)
    assert {:ok, 300_000} = Prima.Limits.timeout_ms(Prima.Authority.limits(authority))
  end
end
