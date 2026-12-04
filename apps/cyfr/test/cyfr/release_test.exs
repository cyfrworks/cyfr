# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.ReleaseTest do
  # The release tasks reach the files the configured resolver's `held/0`
  # names, read cold: here a resolver of the test's own naming two files of
  # its own, outside the suite's sandboxed one.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Cyfr.Instances.Description

  @root Path.expand("../../../..", __DIR__)

  defmodule TwoFiles do
    @moduledoc false
    @behaviour Cyfr.Instances.Resolver

    @impl true
    def boot, do: []

    @impl true
    def held, do: Application.fetch_env!(:cyfr, :release_test_held)

    @impl true
    def ready?, do: true

    @impl true
    def acquire(_route), do: {:error, :unknown}
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  describe "the held files" do
    setup do
      dir = Path.join(System.tmp_dir!(), "release-test-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)
      File.mkdir_p!(dir)

      held = for name <- ~w(a b), do: description(Path.join([dir, name, "cyfr.db"]))
      Prima.Test.Env.put_app_env(:cyfr, :release_test_held, held)
      Prima.Test.Env.put_app_env(:cyfr, :instance_resolver, TwoFiles)
      %{held: held}
    end

    test "migrate/0 makes each held file for its CYFR, and refuses one already there",
         %{held: [a, b]} do
      assert :ok = Cyfr.Release.migrate()

      for d <- [a, b], do: assert(recorded_id(d) == {:ok, d.id})

      message = assert_raise(RuntimeError, fn -> Cyfr.Release.migrate() end).message
      assert message =~ "CYFR #{a.id}'s database already exists at #{a.database}"
    end

    test "holders/0 reads every held file: none for no file, none when idle, a live lease as it stands",
         %{held: [a, b]} do
      assert Cyfr.Release.holders() == []
      # Reading a file that is not there makes none.
      refute File.exists?(a.database) or File.exists?(b.database)

      :ok = Cyfr.Release.migrate()
      assert Cyfr.Release.holders() == []

      {:ok, slot} =
        on_file(b, fn -> Arca.ControlPlane.take_row("elsewhere@host", "b-holder", 60_000) end)

      assert [holder] = Cyfr.Release.holders()

      assert holder == %{
               instance: b.id,
               node: "elsewhere@host",
               owner: "b-holder",
               generation: 1,
               release: Prima.Version.current(),
               lease_until: DateTime.to_iso8601(slot.lease_until)
             }

      # What `cyfr update` reads it through, naming the CYFR.
      assert [%{"instance" => b_id, "owner" => "b-holder", "release" => _}] =
               [holder] |> JSON.encode!() |> JSON.decode!()

      assert b_id == b.id
      assert Cyfr.Release.holders(a) == []
    end

    test "mark_restore/0 declares a restore in every held file, one line each and the count, " <>
           "and leaves no holder",
         %{held: [a, b]} do
      :ok = Cyfr.Release.migrate()

      {output, declared} = declare!()
      assert [{a_id, restore_a}, {b_id, restore_b}] = declared
      assert {a_id, b_id} == {a.id, b.id}
      assert meta(a, "restore_pending") == {:ok, restore_a}
      assert meta(b, "restore_pending") == {:ok, restore_b}
      assert Cyfr.Release.holders() == []

      # A second run declares the same restores, each marker as it stands.
      assert declare!() == {output, declared}
    end

    test "mark_restore/0 of a machine that holds no CYFR declares none, a declared restore" do
      Prima.Test.Env.put_app_env(:cyfr, :release_test_held, [])

      assert {"#{barrier()["count_prefix"]}0\n", []} == declare!()
    end

    test "mark_restore/0 that fails after the first mark raises with that line printed " <>
           "and no count",
         %{held: [a, b]} do
      :ok = Cyfr.Release.migrate()

      {:ok, _slot} =
        on_file(b, fn -> Arca.ControlPlane.take_row("elsewhere@host", "b-holder", 60_000) end)

      output =
        capture_io(fn ->
          message = assert_raise(RuntimeError, fn -> Cyfr.Release.mark_restore() end).message
          assert message =~ "CYFR #{b.id}'s database at #{b.database} is held by a running server"
        end)

      {:ok, restore_a} = meta(a, "restore_pending")
      assert output == "#{barrier()["declared_prefix"]}#{a.id}:#{restore_a}\n"
      refute output =~ barrier()["count_prefix"]
      assert meta(b, "restore_pending") == {:error, :not_found}
    end

    test "mark_restore/0 refuses a missing file, naming it, and a file a server holds",
         %{held: [a, b]} do
      :ok = Cyfr.Release.migrate(a)

      output =
        capture_io(fn ->
          message = assert_raise(RuntimeError, fn -> Cyfr.Release.mark_restore() end).message
          assert message =~ "CYFR #{b.id}'s database is not at #{b.database}"
        end)

      # Nothing was declared anywhere, and nothing said so.
      assert output == ""
      assert meta(a, "restore_pending") == {:error, :not_found}

      :ok = Cyfr.Release.migrate(b)

      {:ok, _slot} =
        on_file(b, fn -> Arca.ControlPlane.take_row("elsewhere@host", "b-holder", 60_000) end)

      message = assert_raise(RuntimeError, fn -> Cyfr.Release.mark_restore(b) end).message
      assert message =~ "is held by a running server"
      assert meta(b, "restore_pending") == {:error, :not_found}
    end

    test "a file made and never built, and a half-made one, are said as they are, " <>
           "each task leaving it as it was",
         %{held: [a, b]} do
      File.mkdir_p!(Path.dirname(a.database))
      File.write!(a.database, "")

      for task <- tasks() do
        message = assert_raise(RuntimeError, fn -> task.(a) end).message
        assert message =~ "The file at #{a.database} holds no CYFR yet"
        assert message =~ "Start CYFR, whose opening builds an empty file, or remove the file"
        refute message =~ "Cyfr.Release.migrate()"
        refute message =~ "Run this again"
        assert File.read!(a.database) == ""
      end

      before = half_made!(b)

      for task <- tasks() do
        message = assert_raise(RuntimeError, fn -> task.(b) end).message

        assert message =~
                 "#{b.database} holds no CYFR: it holds only the record of its migrations"

        assert message =~ "Remove it"
        refute message =~ "FATAL"
        assert length(String.split(message, ~r/nothing was changed/i)) == 2
        refute message =~ "Run this again"
        assert File.read!(b.database) == before
      end
    end

    test "cipher_audit/0 and a dry rotation read each held file", %{held: [a, b]} do
      :ok = Cyfr.Release.migrate()

      assert %{} = audits = Cyfr.Release.cipher_audit()
      assert Map.keys(audits) |> Enum.sort() == Enum.sort([a.id, b.id])
      assert Enum.all?(Map.values(audits), &match?({:ok, %{}}, &1))

      assert %{} = rotations = Cyfr.Release.rotate_cipher_keys(dry_run: true)
      assert Enum.all?(Map.values(rotations), &match?({:ok, %{dry_run: true}}, &1))
      assert Cyfr.Release.holders() == []
    end

    # Each CYFR's task seals with that CYFR's own keyring, handed Sanctum
    # for the offline activation alone and taken back when the task ends.
    test "a CYFR's task runs under its own keyring, which Sanctum holds only while it runs",
         %{held: [a, _b]} do
      :ok = Cyfr.Release.migrate(a)
      opened = :ets.tab2list(Sanctum.Values)

      own = %{
        a
        | keyring: %{a.keyring | ring: %{primary: "x", keys: %{"x" => :binary.copy(<<1>>, 32)}}}
      }

      assert {:ok, %{}} = Cyfr.Release.cipher_audit(own)
      assert {:ok, %{dry_run: true}} = Cyfr.Release.rotate_cipher_keys(own, dry_run: true)
      assert :ets.tab2list(Sanctum.Values) == opened
    end

    test "a CYFR whose keyring Sanctum cannot take is refused naming the field, never a key",
         %{held: [a, _b]} do
      :ok = Cyfr.Release.migrate(a)
      opened = :ets.tab2list(Sanctum.Values)

      broken = %{
        a
        | keyring: %{a.keyring | ring: %{primary: "x", keys: %{"y" => :binary.copy(<<1>>, 32)}}}
      }

      message = assert_raise(RuntimeError, fn -> Cyfr.Release.cipher_audit(broken) end).message
      assert message =~ "CYFR #{a.id}'s keyring"
      assert message =~ "Nothing was read or changed"
      refute message =~ Base.encode64(:binary.copy(<<1>>, 32))
      assert :ets.tab2list(Sanctum.Values) == opened
    end

    # A task runs in `bin/cyfr eval`, where no application start installs
    # the filter: the task installs it, ahead of Logger's translator.
    test "a release task installs the log filter" do
      _ = :logger.remove_primary_filter(:prima_log_filter)
      on_exit(fn -> :ok = Prima.LogFilter.install() end)

      assert Cyfr.Release.holders() == []

      filters = Enum.map(:logger.get_primary_config().filters, &elem(&1, 0))
      assert :prima_log_filter in filters

      assert Enum.find_index(filters, &(&1 == :prima_log_filter)) <
               Enum.find_index(filters, &(&1 == :logger_translator))
    end
  end

  # No task starts a repo through Ecto's migrator: each reaches its file
  # through `Arca.Instance.Offline`.
  test "no application's code calls Ecto.Migrator.with_repo" do
    root = Path.expand("../../../..", __DIR__)
    sources = Path.wildcard(Path.join(root, "apps/*/lib/**/*.ex"))
    assert Path.join(root, "apps/cyfr/lib/cyfr/release.ex") in sources

    calling = Enum.filter(sources, &(File.read!(&1) =~ "Ecto.Migrator.with_repo"))
    assert calling == []
  end

  # `cyfr restore` declares a restore with the server stopped; the next
  # opening's step before its gate consumes it
  # (`Cyfr.Instances.Owner.declare_restore/1`). The marker is written here
  # as `Cyfr.Release.mark_restore/1` writes it in a held file, in the
  # suite's own.
  describe "a declared restore" do
    setup do
      {:ok, instance: Arca.Test.SuiteBoot.instance()}
    end

    test "the boot's step consumes it before the gate, once, and then finds none", %{
      instance: instance
    } do
      {:ok, restore_id} = mark_restore(instance)

      assert :ok = Cyfr.Instances.Owner.declare_restore(instance)
      assert {:error, :not_found} = Arca.ServerMetaStorage.get(instance, "restore_pending")

      # The next opening runs the step again: no marker, nothing applied.
      assert :ok = Cyfr.Instances.Owner.declare_restore(instance)

      assert {:error, :not_found} = Arca.ServerMetaStorage.get(instance, "restore_pending")

      assert is_binary(restore_id)
    end

    # The transition revokes every active share on the server, and the
    # step announces each once it committed, before the gate opens, so the
    # recipients' pages read what they are offered again. No person acts.
    test "the boot's step announces every share the restore revoked, once", %{
      instance: instance
    } do
      terry = Arca.Test.Shares.owner!()
      share = Arca.Test.Shares.share!(terry.actor, Arca.Test.Shares.entry!(terry.actor).id)
      {:ok, _restore_id} = mark_restore(instance)

      Sanctum.Test.ShareAnnouncements.listen()
      assert :ok = Cyfr.Instances.Owner.declare_restore(instance)

      share_id = share.id

      assert_receive {:share_announced, :revoked,
                      %{share_id: ^share_id, kind: :revoked, user_id: nil}}

      # The step announces from this process, before it returns.
      refute_received {:share_announced, _kind, %{share_id: ^share_id}}
      assert Arca.Test.Shares.share_status(terry.actor, share.id) == "revoked"
    end

    test "a step whose transition fails refuses the boot and keeps the marker", %{
      instance: instance
    } do
      {:ok, restore_id} = mark_restore(instance)
      name = "release_restore_fail"

      Arca.Repo.query!(
        "CREATE TRIGGER #{name} BEFORE DELETE ON server_meta " <>
          "BEGIN SELECT RAISE(ABORT, 'injected failure'); END"
      )

      assert {:error, {:restore_refused, :database_error}} =
               Cyfr.Instances.Owner.declare_restore(instance)

      assert {:ok, ^restore_id} = Arca.ServerMetaStorage.get(instance, "restore_pending")
    end
  end

  # The declaration as `cyfr restore` runs it, the fixture's expression in
  # `bin/cyfr eval`, and what it printed read by the fixture's grammar
  # (`tests/fixtures/restore_barrier.json`): every line is one of the
  # release's own two, each CYFR's line right before the count, and the
  # count their number. Answers the output and the [{CYFR id, restore id}]
  # it declares, in order.
  defp declare! do
    %{"declared_prefix" => declared, "count_prefix" => count, "id_pattern" => pattern} =
      fixture = barrier()

    id = Regex.compile!(pattern)
    output = capture_io(fn -> Code.eval_string(fixture["declare_expr"]) end)
    lines = String.split(output, "\n")
    assert List.last(lines) == ""
    {marks, [last, ""]} = Enum.split(lines, -2)
    assert last == count <> Integer.to_string(length(marks))

    pairs =
      for line <- marks do
        assert [instance, restore] =
                 line |> String.replace_prefix(declared, "") |> String.split(":")

        assert String.starts_with?(line, declared)
        assert Regex.match?(id, instance) and Regex.match?(id, restore)
        {instance, restore}
      end

    assert Enum.uniq_by(pairs, &elem(&1, 0)) == pairs
    {output, pairs}
  end

  defp barrier,
    do: Jason.decode!(File.read!(Path.join(@root, "tests/fixtures/restore_barrier.json")))

  # The suite runs no claimant, so no slot (`Arca.ControlPlane.verify_held/1`).
  defp mark_restore(instance),
    do: Arca.SecurityTransitions.mark_restore(Prima.Actor.system(instance), :none)

  # Every task that reaches one CYFR's file.
  defp tasks do
    [
      &Cyfr.Release.migrate/1,
      &Cyfr.Release.holders/1,
      &Cyfr.Release.mark_restore/1,
      &Cyfr.Release.cipher_audit/1,
      &Cyfr.Release.rotate_cipher_keys(&1, [])
    ]
  end

  # What a making of the file stopped mid-migration leaves: the migrator's
  # ledger and nothing else. Answers the file's bytes.
  defp half_made!(description) do
    File.mkdir_p!(Path.dirname(description.database))
    {:ok, conn} = Exqlite.Sqlite3.open(description.database)

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, inserted_at TEXT)"
      )

    :ok = Exqlite.Sqlite3.close(conn)
    File.read!(description.database)
  end

  defp description(database) do
    suite = Map.from_struct(Cyfr.RuntimeConfig.instance_description())

    {:ok, description} =
      Description.new(%{suite | id: Prima.Instance.new_id(), database: database})

    description
  end

  defp recorded_id(description), do: meta(description, Arca.Instance.instance_key())

  defp meta(description, key),
    do: on_file(description, fn -> Arca.ServerMetaStorage.get(key) end)

  defp on_file(description, fun),
    do: Arca.Instance.on_own_repo(description.database, fn _repo -> fun.() end)
end
