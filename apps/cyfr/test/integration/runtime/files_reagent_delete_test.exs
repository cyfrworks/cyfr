# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.FilesReagentDeleteTest do
  @moduledoc """
  The shipped files reagent's `api#delete` answers whether there was a
  file, as its WIT and `cyfr:host`'s `storage.delete` say, against the
  real storage owner (`Opus.GuestStorage`): a file under its declared
  path deleted once answers true, and deleted again answers false, not a
  refusal.

  The reagent is `r:local.files`, installed from the repository's seed
  and run on its manifest by the runtime in a runner over the suite's
  wire (`Cyfr.Test.TwoServices`). The run is nobody's to watch, so the
  person stands answered "always" for the two storage lines it meets.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.{SeedBundle, TwoServices}

  @moduletag timeout: 120_000

  @seed_root Path.expand("../../../../../seed", __DIR__)
  @files "r:local.files"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    test_path =
      Path.join(System.tmp_dir!(), "files_reagent_delete_#{System.unique_integer([:positive])}")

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
    for line <- ["storage delete data/", "storage exists data/"], do: always!(ctx, line)

    {:ok, ctx: ctx}
  end

  test "deleting a declared file answers true, and deleting it again answers false", %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, ["data", "gone.txt"], "here")

    assert run!(ctx, "api#delete", %{"path" => "data/gone.txt"}) == %{"ok" => true}
    assert {:error, :not_found} = Arca.get(actor, ["data", "gone.txt"])
    assert run!(ctx, "api#delete", %{"path" => "data/gone.txt"}) == %{"ok" => false}
    assert run!(ctx, "api#exists", %{"path" => "data/gone.txt"}) == %{"ok" => false}
  end

  # The person's standing always for the files reagent's storage `line`,
  # for a run they start themselves.
  defp always!(ctx, line) do
    {:ok, _standing} =
      Sanctum.Questions.set(
        ctx,
        "local",
        "files",
        line,
        Sanctum.Questions.line_digest(line),
        %Prima.Question.Standing{effect: :allow, caller: :person}
      )
  end

  # A root run of one of the files reagent's functions: its result.
  defp run!(ctx, function, args) do
    call = %{"function" => function, "args" => args}

    assert {:ok, %{status: :completed, output: output}} =
             Opus.run_root(ctx, @files, call, execution_id: Prima.UUID7.execution_id())

    output
  end
end
