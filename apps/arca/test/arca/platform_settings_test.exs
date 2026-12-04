# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.PlatformSettingsTest do
  @moduledoc """
  The platform settings store and its one accessor: uninstalled until the
  host installs its declaration, then the pin, the row or the default;
  writes compare-and-set on the store revision; and, when the cache was invalidated and the store
  cannot answer, a `:refuse` key refused and a `:serve` key served its
  last value with the catalogued event.

  The installation is the server's and the cache is each opening's, so
  this runs alone and puts back whatever installation it found. A store that cannot
  answer is made by renaming the table inside the test's own sandbox
  transaction, which the sandbox rolls back.
  """

  use ExUnit.Case, async: false

  # The refused and stale reads log the database error they rode through.
  @moduletag :capture_log

  alias Arca.PlatformSettings

  @defaults %{
    "a_cap" => %{default: 50, stale: :refuse},
    "a_rate" => %{default: 120, stale: :serve},
    "a_label" => %{default: nil, stale: :serve},
    "a_level" => %{default: :info, stale: :serve}
  }

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    before = PlatformSettings.installed()

    on_exit(fn ->
      if before,
        do: PlatformSettings.install_defaults!(before),
        else: PlatformSettings.uninstall()
    end)

    PlatformSettings.install_defaults!(@defaults)
    :ok
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp revision do
    {:ok, %{revision: revision}} = PlatformSettings.all(instance())
    revision
  end

  defp break_store! do
    Arca.Repo.query!("ALTER TABLE platform_settings RENAME TO platform_settings_away")
  end

  describe "before the host installs the declaration" do
    test "every key is uninstalled, and nothing is read" do
      PlatformSettings.uninstall()

      assert PlatformSettings.installed() == nil
      assert PlatformSettings.effective(instance(), "a_cap") == {:error, :uninstalled}
      assert PlatformSettings.effective(instance(), "anything") == {:error, :uninstalled}
    end
  end

  describe "effective/2" do
    test "a key the declaration does not name is unknown" do
      assert PlatformSettings.effective(instance(), "not_a_setting") == {:error, :unknown_key}

      assert PlatformSettings.effective(instance(), PlatformSettings.revision_key()) ==
               {:error, :unknown_key}
    end

    test "a key with no row is its default, in the shape a stored value takes" do
      assert PlatformSettings.effective(instance(), "a_cap") == {:ok, 50}
      assert PlatformSettings.effective(instance(), "a_label") == {:ok, nil}
      # An atom default reads as its name, as it would once stored.
      assert PlatformSettings.effective(instance(), "a_level") == {:ok, "info"}
    end

    test "a row is the value, and a reset reads the default again" do
      rev = revision()

      assert {:ok, next} =
               PlatformSettings.put(instance(), "a_cap", 7, rev, "operator@example.com")

      assert next == rev + 1
      assert PlatformSettings.effective(instance(), "a_cap") == {:ok, 7}

      assert {:ok, after_reset} = PlatformSettings.delete(instance(), "a_cap", next)
      assert after_reset == next + 1
      assert PlatformSettings.effective(instance(), "a_cap") == {:ok, 50}
    end

    test "a cached value is answered until it is invalidated" do
      assert PlatformSettings.effective(instance(), "a_rate") == {:ok, 120}

      # A write this cache did not make (a raw insert here) reaches it
      # only through the invalidation or the cache's lifetime.
      {1, _} =
        Arca.Repo.insert_all(PlatformSettings.Row, [
          %{key: "a_rate", value: "240", revision: 99, set_at: DateTime.utc_now()}
        ])

      assert PlatformSettings.effective(instance(), "a_rate") == {:ok, 120}
      assert :ok = PlatformSettings.invalidate(instance(), "a_rate")
      assert PlatformSettings.effective(instance(), "a_rate") == {:ok, 240}

      {1, _} = Arca.Repo.update_all(row("a_rate"), set: [value: "480"])
      assert PlatformSettings.effective(instance(), "a_rate") == {:ok, 240}
      assert :ok = PlatformSettings.invalidate(instance(), :all)
      assert PlatformSettings.effective(instance(), "a_rate") == {:ok, 480}
    end

    test "a pinned key is its pin, over its row and with the store gone" do
      rev = revision()
      {:ok, _} = PlatformSettings.put(instance(), "a_cap", 7, rev, nil)

      PlatformSettings.install_defaults!(%{
        @defaults
        | "a_cap" => %{default: 50, stale: :refuse, pinned: 5},
          "a_level" => %{default: :info, stale: :serve, pinned: :debug}
      })

      assert PlatformSettings.effective(instance(), "a_cap") == {:ok, 5}
      # A pin reads in the shape a stored value takes, as a default does.
      assert PlatformSettings.effective(instance(), "a_level") == {:ok, "debug"}

      break_store!()
      assert PlatformSettings.effective(instance(), "a_cap") == {:ok, 5}
    end

    # A cold read paused after the store answered it and before it caches
    # what it read; a write commits and returns meanwhile. The read, let go,
    # answers what it read, and caches nothing the write's invalidation
    # does not already age: the next read answers the write.
    test "a read begun before a write never caches its value over the write" do
      test = self()
      handler = {__MODULE__, :paused_read}

      reader =
        spawn_link(fn ->
          receive do: (:start ->
                         send(test, {:answered, PlatformSettings.effective(instance(), "a_rate")}))
        end)

      # The query's event runs in the reader, once the store has answered.
      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measurements, metadata, %{reader: reader} ->
            if self() == reader and metadata[:source] == "platform_settings" do
              send(test, {:read, self()})
              receive do: (:go -> :ok)
            end
          end,
          %{reader: reader}
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      send(reader, :start)
      assert_receive {:read, ^reader}, 5_000

      assert {:ok, _} = PlatformSettings.put(instance(), "a_rate", 77, revision(), "operator")

      send(reader, :go)
      assert_receive {:answered, {:ok, 120}}, 5_000

      assert PlatformSettings.effective(instance(), "a_rate") == {:ok, 77}
    end

    test "a read begun before a write never replaces a newer read's value, which an outage then serves" do
      test = self()
      handler = {__MODULE__, :late_read}

      reader =
        spawn_link(fn ->
          receive do: (:start ->
                         send(test, {:answered, PlatformSettings.effective(instance(), "a_rate")}))
        end)

      # The query's event runs in the reader, once the store has answered.
      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measurements, metadata, %{reader: reader} ->
            if self() == reader and metadata[:source] == "platform_settings" do
              send(test, {:read, self()})
              receive do: (:go -> :ok)
            end
          end,
          %{reader: reader}
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      send(reader, :start)
      assert_receive {:read, ^reader}, 5_000

      assert {:ok, _} = PlatformSettings.put(instance(), "a_rate", 77, revision(), "operator")

      # A read begun after the write caches the write's value.
      assert PlatformSettings.effective(instance(), "a_rate") == {:ok, 77}

      send(reader, :go)
      assert_receive {:answered, {:ok, 120}}, 5_000

      # The older read's late answer replaced nothing: with the store
      # unable to answer, the last value read is the newer one.
      break_store!()
      assert PlatformSettings.effective(instance(), "a_rate") == {:ok, 77}
    end

    test "installing again drops every cached value" do
      assert PlatformSettings.effective(instance(), "a_cap") == {:ok, 50}
      PlatformSettings.install_defaults!(%{@defaults | "a_cap" => %{default: 60, stale: :refuse}})
      assert PlatformSettings.effective(instance(), "a_cap") == {:ok, 60}
    end

    test "an invalidated :refuse key whose store cannot answer is unavailable, never stale" do
      assert PlatformSettings.effective(instance(), "a_cap") == {:ok, 50}
      assert :ok = PlatformSettings.invalidate(instance(), "a_cap")
      break_store!()

      assert PlatformSettings.effective(instance(), "a_cap") == {:error, :unavailable}
    end

    test "an invalidated :serve key whose store cannot answer serves its last value and says so" do
      ref = :telemetry_test.attach_event_handlers(self(), [PlatformSettings.stale_event()])
      on_exit(fn -> :telemetry.detach(ref) end)

      rev = revision()
      {:ok, _} = PlatformSettings.put(instance(), "a_rate", 240, rev, nil)
      assert PlatformSettings.effective(instance(), "a_rate") == {:ok, 240}
      assert :ok = PlatformSettings.invalidate(instance(), "a_rate")
      break_store!()

      assert PlatformSettings.effective(instance(), "a_rate") == {:ok, 240}

      assert_received {[:cyfr, :platform_settings, :stale_served], ^ref, %{count: 1},
                       %{key: "a_rate"}}

      # Never read before the store went, a :serve key serves its default.
      assert PlatformSettings.effective(instance(), "a_label") == {:ok, nil}

      assert_received {[:cyfr, :platform_settings, :stale_served], ^ref, %{count: 1},
                       %{key: "a_label"}}
    end
  end

  describe "the store revision" do
    test "the baseline creates it at zero, and every write raises it by one" do
      rev = revision()
      assert rev >= 0

      assert {:ok, r1} = PlatformSettings.put(instance(), "a_cap", 1, rev, nil)
      assert {:ok, r2} = PlatformSettings.put(instance(), "a_rate", 2, r1, "someone")
      assert {:ok, r3} = PlatformSettings.delete(instance(), "a_label", r2)
      assert [r1, r2, r3] == [rev + 1, rev + 2, rev + 3]

      assert {:ok, %{revision: ^r3, settings: settings}} = PlatformSettings.all(instance())
      assert Enum.map(settings, & &1.key) == ["a_cap", "a_rate"]

      assert {:ok, %{value: 1, revision: ^r1, set_by: nil}} =
               PlatformSettings.get(instance(), "a_cap")

      assert {:ok, %{value: 2, revision: ^r2, set_by: "someone"}} =
               PlatformSettings.get(instance(), "a_rate")

      assert PlatformSettings.get(instance(), "a_label") == {:error, :not_found}
    end

    test "a write that read an older revision changes nothing" do
      rev = revision()
      assert {:ok, next} = PlatformSettings.put(instance(), "a_cap", 1, rev, nil)

      assert PlatformSettings.put(instance(), "a_cap", 2, rev, nil) == {:error, :stale}
      assert PlatformSettings.delete(instance(), "a_cap", rev) == {:error, :stale}
      assert revision() == next
      assert {:ok, %{value: 1}} = PlatformSettings.get(instance(), "a_cap")
    end

    test "a deleted key set again cannot make an old revision current" do
      rev = revision()
      {:ok, r1} = PlatformSettings.put(instance(), "a_cap", 1, rev, nil)
      {:ok, r2} = PlatformSettings.delete(instance(), "a_cap", r1)
      {:ok, r3} = PlatformSettings.put(instance(), "a_cap", 3, r2, nil)

      assert {:ok, %{revision: ^r3}} = PlatformSettings.get(instance(), "a_cap")
      assert PlatformSettings.put(instance(), "a_cap", 9, r1, nil) == {:error, :stale}
    end

    test "the reserved row is no setting's, and a value JSON cannot hold is refused" do
      key = PlatformSettings.revision_key()
      rev = revision()

      assert PlatformSettings.get(instance(), key) == {:error, :reserved}
      assert PlatformSettings.put(instance(), key, 1, rev, nil) == {:error, :reserved}
      assert PlatformSettings.delete(instance(), key, rev) == {:error, :reserved}

      assert PlatformSettings.put(instance(), "a_cap", {:not, :json}, rev, nil) ==
               {:error, :unencodable}

      assert revision() == rev
    end

    test "the store cannot answer: a database error, not a stale write" do
      rev = revision()
      break_store!()
      assert PlatformSettings.put(instance(), "a_cap", 1, rev, nil) == {:error, :database_error}
    end
  end

  describe "install_defaults!/1" do
    test "refuses a declaration that is not a default and a stale policy per key" do
      for bad <- [
            %{"k" => %{default: 1}},
            %{"k" => %{default: 1, stale: :maybe}},
            %{"k" => %{default: 1, stale: :serve, pin: 2}},
            %{"k" => %{default: 1, stale: :serve, pin: 2, pinned: 3}},
            %{k: %{default: 1, stale: :serve}},
            %{PlatformSettings.revision_key() => %{default: 1, stale: :serve}}
          ] do
        assert_raise ArgumentError, fn -> PlatformSettings.install_defaults!(bad) end
      end

      assert_raise Protocol.UndefinedError, fn ->
        PlatformSettings.install_defaults!(%{"k" => %{default: {:a, :tuple}, stale: :serve}})
      end
    end
  end

  describe "the tables" do
    test "the settings' table is the fingerprinted baseline's and no athanor's" do
      [baseline] =
        Path.wildcard(Path.expand("../../priv/repo/migrations/*_baseline.exs", __DIR__))

      source = File.read!(baseline)

      assert source =~ "create table(:platform_settings"
      assert "platform_settings" in Arca.TenantTables.not_athanor_scoped()
      refute "platform_settings" in Arca.TenantTables.roster()

      assert :ok = Arca.SchemaFingerprint.verify()
    end
  end

  describe "two CYFRs holding the same keys" do
    # A and B: two CYFRs opened beside the suite's, each on a file of its
    # own, so each holds its own platform settings with the same keys.
    setup do
      root =
        Path.join(
          System.tmp_dir!(),
          "arca-settings-" <> Integer.to_string(System.unique_integer([:positive]))
        )

      # The openings run on the SQL sandbox's pool, whose stop returns while
      # its connections still write the file's -wal beside it
      # (`Arca.Test.StoppedOpening`).
      on_exit(fn -> Arca.Test.StoppedOpening.remove_folder!(root) end)
      a = open!(root, "a")
      b = open!(root, "b")

      # ExUnit has stopped every opening the case started, a's later one
      # among them, before this runs: a CYFR still open here is an opening
      # its close left behind. It runs before the removal above.
      on_exit(fn -> assert Enum.map([a, b], &Arca.Instance.lookup(&1.id)) == [:none, :none] end)
      {:ok, a: a, b: b}
    end

    test "a setting A's administrator changes is not B's effective value", %{a: a, b: b} do
      assert {PlatformSettings.effective(a, "a_rate"), PlatformSettings.effective(b, "a_rate")} ==
               {{:ok, 120}, {:ok, 120}}

      {:ok, %{revision: rev}} = PlatformSettings.all(a)
      assert {:ok, _} = PlatformSettings.put(a, "a_rate", 240, rev, "admin@a.example")

      assert {PlatformSettings.effective(a, "a_rate"), PlatformSettings.effective(b, "a_rate")} ==
               {{:ok, 240}, {:ok, 120}}

      # B's own store is untouched, and B's cache answers B's.
      assert PlatformSettings.get(b, "a_rate") == {:error, :not_found}
      assert :ok = PlatformSettings.invalidate(b, :all)
      assert PlatformSettings.effective(b, "a_rate") == {:ok, 120}
    end

    test "one CYFR's invalidation ages its own cache and not the other's", %{a: a, b: b} do
      assert PlatformSettings.effective(a, "a_rate") == {:ok, 120}
      assert PlatformSettings.effective(b, "a_rate") == {:ok, 120}

      # The same row behind each cache.
      for instance <- [a, b] do
        {1, _} =
          Arca.Instance.bind(instance, fn ->
            Arca.Repo.insert_all(PlatformSettings.Row, [
              %{key: "a_rate", value: "480", revision: 99, set_at: DateTime.utc_now()}
            ])
          end)
      end

      assert :ok = PlatformSettings.invalidate(a, :all)

      assert {PlatformSettings.effective(a, "a_rate"), PlatformSettings.effective(b, "a_rate")} ==
               {{:ok, 480}, {:ok, 120}}
    end

    test "an installation of the defaults ages A's and B's cached values at once",
         %{a: a, b: b} do
      assert {PlatformSettings.effective(a, "a_rate"), PlatformSettings.effective(b, "a_rate")} ==
               {{:ok, 120}, {:ok, 120}}

      # The same row behind each cache, then the host installs again.
      for instance <- [a, b] do
        {1, _} =
          Arca.Instance.bind(instance, fn ->
            Arca.Repo.insert_all(PlatformSettings.Row, [
              %{key: "a_rate", value: "480", revision: 99, set_at: DateTime.utc_now()}
            ])
          end)
      end

      PlatformSettings.install_defaults!(@defaults)

      assert {PlatformSettings.effective(a, "a_rate"), PlatformSettings.effective(b, "a_rate")} ==
               {{:ok, 480}, {:ok, 480}}
    end

    test "a cached value goes with its opening: a later opening of the CYFR reads its store",
         %{a: a} do
      assert PlatformSettings.effective(a, "a_rate") == {:ok, 120}

      # Behind the cache, then the CYFR closed and opened again.
      {1, _} =
        Arca.Instance.bind(a, fn ->
          Arca.Repo.insert_all(PlatformSettings.Row, [
            %{key: "a_rate", value: "480", revision: 99, set_at: DateTime.utc_now()}
          ])
        end)

      again = reopen!(a)
      assert PlatformSettings.effective(again, "a_rate") == {:ok, 480}
    end
  end

  defp open!(root, name) do
    instance = %Prima.Instance{
      id: Prima.Instance.new_id(),
      activation: Prima.Instance.new_activation()
    }

    target = %Arca.Instance.Target{
      database: Path.join([root, name, "cyfr.db"]),
      storage: {:local, Path.join([root, name, "data"])}
    }

    start_supervised!(
      Supervisor.child_spec({Arca.Instance, {instance, target}}, id: {Arca.Instance, instance.id})
    )

    Process.put({__MODULE__, instance.id}, target)
    instance
  end

  defp reopen!(%Prima.Instance{id: id}) do
    target = Process.get({__MODULE__, id})
    :ok = stop_supervised({Arca.Instance, id})
    again = %Prima.Instance{id: id, activation: Prima.Instance.new_activation()}

    start_supervised!(
      Supervisor.child_spec({Arca.Instance, {again, target}}, id: {Arca.Instance, id})
    )

    again
  end

  defp row(key) do
    import Ecto.Query
    from(r in "platform_settings", where: r.key == ^key)
  end
end
