# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.OwnerTest do
  @moduledoc """
  Openings beside each other in one BEAM: another CYFR's opening runs
  pieces of its own, and the CYFR open beside it goes on; one whose
  database or storage equals, holds or lies inside an open CYFR's, its
  links resolved, is refused naming its own field; one that has just ended holds nothing, so
  another CYFR on its file opens at once and the file answers it.
  """
  # Opens CYFRs beside the suite's, or in its place, in the one registry:
  # alone.
  use ExUnit.Case, async: false

  alias Cyfr.Instances.Registry, as: Openings

  @moduletag :tmp_dir

  test "another CYFR's opening runs pieces of its own and leaves the open one open",
       %{tmp_dir: dir} do
    {:ok, suite} = Cyfr.Instances.fetch(Cyfr.RuntimeConfig.instance_description().id)
    running = Arca.Instance.whereis(suite, Arca.Instance)
    other = addressed(description(dir))
    on_exit(fn -> close(other.id) end)

    assert {:ok, %Prima.Instance{id: id} = opened} = Cyfr.Instances.open(other)
    assert id == other.id
    assert Cyfr.Instances.fetch(other.id) == {:ok, opened}

    theirs = Arca.Instance.whereis(opened, Arca.Instance)
    assert is_pid(theirs) and theirs != running

    assert Process.alive?(running)
    assert Arca.Instance.whereis(suite, Arca.Instance) == running
    assert Cyfr.Instances.fetch(suite.id) == {:ok, suite}
  end

  test "a caller that found an owner before it closed is told that it ended", %{tmp_dir: dir} do
    description = addressed(description(dir))
    on_exit(fn -> close(description.id) end)
    assert {:ok, instance} = Cyfr.Instances.open(description)
    {:ok, owner, _footprint} = Openings.lookup({:owner, description.id})
    assert Cyfr.Instances.Owner.instance(owner) == {:ok, instance}

    monitor = Process.monitor(owner)
    assert {:ok, _wake_at} = Cyfr.Instances.close(description.id, :operator, fn _state -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^owner, {:shutdown, :closed}}, 5_000

    assert Cyfr.Instances.Owner.instance(owner) == :ended
  end

  describe "an opening beside an open CYFR's places" do
    # Each case holds an open CYFR's footprint in the registry under an id
    # of its own, as that CYFR's owner holds it, and opens another CYFR:
    # the registry's table is all the check reads. Every path but `/` is
    # in the case's folder, so an opening the check lets through writes
    # nowhere else.
    test "is refused when one of its places equals, holds or lies inside one of the other's, " <>
           "naming its own field",
         %{tmp_dir: dir} do
      at = &Path.join(dir, &1)

      cases = [
        # A whole bucket and a prefix in it, both ways.
        {s3(dir, "b", nil), s3(dir, "b", "cyfrs/x"), :storage},
        {s3(dir, "b", "cyfrs/x"), s3(dir, "b", nil), :storage},
        {s3(dir, "b", "/"), s3(dir, "b", "x"), :storage},
        {s3(dir, "b", "cyfrs"), s3(dir, "b", "/cyfrs/x/"), :storage},
        # The root holds every path, both ways.
        {local(at.("a/cyfr.db"), "/"), local(at.("b/cyfr.db"), at.("b")), :database},
        {local(at.("a/cyfr.db"), at.("a")), local(at.("b/cyfr.db"), "/"), :storage},
        # A database inside the other's storage root, both ways.
        {local(at.("a/cyfr.db"), at.("a")), local(at.("a/x/cyfr.db"), at.("b")), :database},
        {local(at.("a/s/cyfr.db"), at.("a/t")), local(at.("b/cyfr.db"), at.("a/s")), :storage},
        # Equal paths, spelled apart.
        {local(at.("a/cyfr.db"), at.("a/s")), local(at.("a/../a/cyfr.db"), at.("b")), :database},
        {local(at.("a/cyfr.db"), at.("s")), local(at.("b/cyfr.db"), at.("s/")), :storage},
        {s3(dir, "b", "x"), s3(dir, "b", "/x/"), :storage}
      ]

      # Every case's answer, so a case let through shows beside the rest.
      assert answers(cases) ==
               for(
                 {open, opening, field} <- cases,
                 do: answer(open, opening, {:error, {:shared, field}})
               )
    end

    test "is refused when one of its places reaches one of the other's through a link, " <>
           "naming its own field",
         %{tmp_dir: dir} do
      at = &Path.join(dir, &1)
      File.mkdir_p!(at.("a/s"))
      # An absolute link, a relative one, a link to a link, and one whose
      # target climbs out and back.
      File.ln_s!(at.("a"), at.("abs"))
      File.ln_s!("a", at.("rel"))
      File.ln_s!(at.("abs"), at.("chain"))
      File.ln_s!("../" <> Path.basename(dir) <> "/a/s", at.("up"))
      File.ln_s!(at.("a/s"), at.("deep"))

      cases = [
        {local(at.("a/cyfr.db"), at.("a/s")), local(at.("abs/cyfr.db"), at.("b")), :database},
        {local(at.("a/cyfr.db"), at.("a/s")), local(at.("rel/cyfr.db"), at.("b")), :database},
        {local(at.("a/cyfr.db"), at.("a/s")), local(at.("b/cyfr.db"), at.("chain/s")), :storage},
        {local(at.("a/cyfr.db"), at.("a/s")), local(at.("b/cyfr.db"), at.("up/x")), :storage},
        # `..` after a link climbs from its target, not from its spelling.
        {local(at.("a/cyfr.db"), at.("a/t")), local(at.("b/cyfr.db"), at.("deep/../t")),
         :storage},
        # The open CYFR's own places through a link, the opening's spelled
        # plainly.
        {local(at.("abs/cyfr.db"), at.("rel/s")), local(at.("a/cyfr.db"), at.("b")), :database},
        # A link inside a place not made yet: the rest is as spelled.
        {local(at.("a/cyfr.db"), at.("a/s")), local(at.("b/cyfr.db"), at.("abs/new/../s")),
         :storage}
      ]

      assert answers(cases) ==
               for(
                 {open, opening, field} <- cases,
                 do: answer(open, opening, {:error, {:shared, field}})
               )
    end

    test "is not refused beside places that only share a string prefix or are elsewhere",
         %{tmp_dir: dir} do
      at = &Path.join(dir, &1)

      cases = [
        {local(at.("a/b/cyfr.db"), at.("a/b")), local(at.("a/bc/cyfr.db"), at.("a/bc")), nil},
        {s3(dir, "b", "x/a"), s3(dir, "b", "x/ab"), nil},
        {s3(dir, "b", nil), s3(dir, "c", nil), nil}
      ]

      # Each reaches its opening's pieces, which refuse at the values the
      # CYFR hands Sanctum (`Sanctum.open/2`): its description names no
      # address.
      started =
        {:error,
         {:values, {:addresses, "names no private or browser address, or a malformed one"}}}

      assert answers(cases) ==
               for({open, opening, nil} <- cases, do: answer(open, opening, started))
    end
  end

  describe "an opening that has just ended" do
    setup :close_the_suites_opening

    test "holds nothing: another CYFR on its file opens at once, and the file refuses its id",
         %{tmp_dir: dir} do
      first = addressed(description(dir))
      second = %{first | id: Prima.Instance.new_id()}
      assert {:ok, _instance} = Cyfr.Instances.open(first)
      {:ok, owner, _footprint} = Openings.lookup({:owner, first.id})

      answer =
        holding_the_registry(fn ->
          :ok = DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, owner)

          # The ended owner is still in the registry's table, as it is
          # until the registry handles its exit.
          refute Process.alive?(owner)

          assert Registry.select(Openings, [{{{:owner, first.id}, :"$1", :_}, [], [:"$1"]}]) ==
                   [owner]

          Cyfr.Instances.open(second)
        end)

      assert answer == {:error, :wrong_instance}
    end
  end

  defp description(dir) do
    %{
      Cyfr.RuntimeConfig.instance_description()
      | id: Prima.Instance.new_id(),
        database: Path.join(dir, "cyfr.db"),
        storage: {:local, dir},
        addresses: %{private: nil, browser: nil}
    }
  end

  # A description with a private address, which Sanctum takes at its
  # opening (`Sanctum.open/2`); no browser address, so its footprint holds
  # no routing host.
  defp addressed(description),
    do: %{description | addresses: %{private: "http://other.localhost:4000", browser: nil}}

  # The owner of the CYFR `id` stopped, when one runs: its opening's
  # pieces in reverse, its pools last.
  defp close(id) do
    case Openings.lookup({:owner, id}) do
      {:ok, owner, _footprint} ->
        :ok = DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, owner)

      :error ->
        :ok
    end
  end

  defp local(database, root),
    do: %{description(Path.dirname(database)) | database: database, storage: {:local, root}}

  # A CYFR on an S3 store, with a database of its own in `dir`.
  defp s3(dir, bucket, prefix) do
    options = if prefix, do: [bucket: bucket, prefix: prefix], else: [bucket: bucket]
    description = description(dir)

    %{
      description
      | database: Path.join([dir, description.id, "cyfr.db"]),
        storage: {:s3, options}
    }
  end

  # Each case's opening answered beside its open CYFR, with the two
  # storages that tell the cases apart.
  defp answers(cases) do
    for {open, opening, _expected} <- cases do
      answer(open, opening, holding(open, fn -> Cyfr.Instances.open(opening) end))
    end
  end

  defp answer(open, opening, result), do: {open.storage, opening.storage, result}

  # `fun` run while this process holds `open`'s footprint in the registry
  # under `open`'s id, as an open CYFR's owner holds it.
  defp holding(open, fun) do
    {:ok, _owner} =
      Registry.register(Openings, {:owner, open.id}, Cyfr.Instances.Owner.footprint(open))

    try do
      fun.()
    after
      :ok = Registry.unregister(Openings, {:owner, open.id})
    end
  end

  # The suite's CYFR closes for the case, and opens again after it as the
  # boot opens it, once every opening the case left has closed. The restore
  # is registered before the close, so it runs whatever the close does.
  defp close_the_suites_opening(_context) do
    on_exit(fn ->
      for {_id, left, _type, _modules} <-
            DynamicSupervisor.which_children(Cyfr.Instances.Supervisor),
          is_pid(left),
          do: DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, left)

      :ignore = Cyfr.Application.open_at_boot()
      :ok = Arca.Test.SuiteBoot.manual!(Arca.Test.SuiteBoot.instance())
    end)

    {:ok, owner, _footprint} =
      Openings.lookup({:owner, Cyfr.RuntimeConfig.instance_description().id})

    :ok = DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, owner)
  end

  # The registry's partitions held still while `fun` runs, so a key whose
  # process has died stays in the table.
  defp holding_the_registry(fun) do
    partitions = for {_id, pid, _type, _modules} <- Supervisor.which_children(Openings), do: pid
    Enum.each(partitions, &:sys.suspend/1)

    try do
      fun.()
    after
      Enum.each(partitions, &:sys.resume/1)
    end
  end
end
