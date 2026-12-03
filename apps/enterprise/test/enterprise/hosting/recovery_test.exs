# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.RecoveryTest do
  @moduledoc """
  The recovery of the index's rows at a start (`Enterprise.Hosting.Recovery`):
  each row on its own, a row with an operation handed to the operations'
  recovery, a row whose description cannot be built marked failed, and
  every row recovered after it.
  """

  # The hosting tree is the BEAM's.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Enterprise.Hosting.{Index, Layout, Row}
  alias Enterprise.Test.Hosting

  defmodule Operations do
    @moduledoc false
    # The operations' recovery, standing in: the case's plan answers it.
    @plan {__MODULE__, :plan}

    def plan!(fun) when is_function(fun, 1), do: Prima.Test.Env.put_persistent_term(@plan, fun)

    def recover(row), do: :persistent_term.get(@plan).(row)
  end

  setup do
    Prima.Test.Env.put_app_env(:enterprise, :operations, Operations)
    Operations.plan!(fn _row -> :ok end)
    Hosting.start!()
  end

  defp manifest,
    do: %{"kind" => "create", "places" => %{}, "started_at" => "2026-12-03T00:00:00Z"}

  defp keyring, do: %{primary: "k", keys: %{"k" => :crypto.strong_rand_bytes(32)}}

  # A closed row with its secrets and its built file, under `id` when
  # given; with `file: false`, no file.
  defp closed!(label, id \\ Prima.Instance.new_id(), opts \\ []) do
    {:ok, _row} = Index.insert_creating(id, "https://#{label}.hosting.test", manifest())
    :ok = Layout.write_keyring(id, keyring())
    if Keyword.get(opts, :file, true), do: :ok = Hosting.make_file!(id)
    {:ok, row} = Index.transition(id, :closed)
    row
  end

  defp creating!(label, id \\ Prima.Instance.new_id()) do
    {:ok, row} = Index.insert_creating(id, "https://#{label}.hosting.test", manifest())
    row
  end

  defp recovered!(ids) do
    Prima.Test.Wait.wait_until(
      fn -> Enum.all?(ids, &Index.recovered?/1) end,
      5_000,
      "the rows recovered"
    )
  end

  test "a row whose keyring cannot be read is marked failed, and the others serve" do
    healthy = closed!("healthy")
    broken = closed!("broken")
    secret = Base.encode64(:crypto.strong_rand_bytes(32))
    # A key where its label belongs: unreadable, and a secret in the file.
    File.write!(
      Path.join(Layout.places(broken.id).secrets, "keyring.json"),
      Jason.encode!(%{"primary" => secret, "keys" => %{"k" => secret}})
    )

    log =
      capture_log(fn ->
        :ok = Hosting.restart!()
        recovered!([healthy.id, broken.id])
      end)

    assert {:ok, %Row{state: :failed}} = Index.fetch(broken.id)
    assert Index.claim_open(broken.id) == {:error, :unavailable}

    assert Index.fetch(healthy.id) == {:ok, healthy}
    assert Index.claim_open(healthy.id) == {:ok, healthy}

    assert log =~ broken.id
    refute log =~ secret
    refute log =~ healthy.id
  end

  test "a failed row, its fault mended, is turned closed and opened by the operator's open" do
    broken = closed!("broken")
    keyring_file = Path.join(Layout.places(broken.id).secrets, "keyring.json")
    kept = File.read!(keyring_file)
    File.write!(keyring_file, "not a keyring")

    capture_log(fn ->
      :ok = Hosting.restart!()
      recovered!([broken.id])
    end)

    assert {:ok, %Row{state: :failed}} = Index.fetch(broken.id)

    # The operator mends the fault: the keyring the CYFR was made with.
    File.write!(keyring_file, kept)

    assert Enterprise.Hosting.Operator.open(broken.id) == :ok
    assert {:ok, %Row{state: :open}} = Index.fetch(broken.id)
    assert {:ok, %Prima.Instance{id: id}} = Cyfr.Instances.fetch(broken.id)
    assert id == broken.id
  end

  test "a row whose database holds no CYFR is marked failed, and a healthy one beside it serves" do
    healthy = closed!("healthy")
    # Written where no connection of this BEAM has opened a file: a made
    # file's connections may still be closing after its creation returned,
    # and the close's checkpoint would write the whole file back over it.
    garbage = closed!("garbage", Prima.Instance.new_id(), file: false)
    database = Layout.places(garbage.id).database
    File.write!(database, :crypto.strong_rand_bytes(8192))

    log =
      capture_log(fn ->
        :ok = Hosting.restart!()
        recovered!([healthy.id, garbage.id])
      end)

    assert {:ok, %Row{state: :failed}} = Index.fetch(garbage.id)
    assert Index.claim_open(garbage.id) == {:error, :unavailable}
    assert Index.fetch(healthy.id) == {:ok, healthy}
    assert Index.claim_open(healthy.id) == {:ok, healthy}

    assert log =~ garbage.id
    assert log =~ "its database"
    refute log =~ database
  end

  test "a closed row with no database is marked failed" do
    missing = closed!("missing", Prima.Instance.new_id(), file: false)

    log =
      capture_log(fn ->
        :ok = Hosting.restart!()
        recovered!([missing.id])
      end)

    assert {:ok, %Row{state: :failed}} = Index.fetch(missing.id)
    assert log =~ "its database: missing"
  end

  test "a row with an operation is handed to the operations' recovery" do
    test = self()
    row = creating!("making")

    Operations.plan!(fn recovering ->
      send(test, {:recovering, recovering})
      :ok
    end)

    :ok = Hosting.restart!()
    recovered!([row.id])

    assert_received {:recovering, ^row}
  end

  test "an operation whose recovery raises is logged, its row left as its state stands" do
    making = creating!("making")
    healthy = closed!("healthy")
    Operations.plan!(fn _row -> raise "the operation's recovery failed" end)

    log =
      capture_log(fn ->
        :ok = Hosting.restart!()
        recovered!([making.id, healthy.id])
      end)

    # A creating row cannot be failed: its operation stays for the next
    # start, and no opener can claim it meanwhile.
    assert Index.fetch(making.id) == {:ok, making}
    assert Index.claim_open(making.id) == {:error, :unavailable}
    assert log =~ making.id
    refute log =~ "the operation's recovery failed"

    assert Index.claim_open(healthy.id) == {:ok, healthy}
  end

  test "an operation whose recovery answers an error is logged and the others go on" do
    making = creating!("making")
    healthy = closed!("healthy")
    Operations.plan!(fn _row -> {:error, :unreadable} end)

    log =
      capture_log(fn ->
        :ok = Hosting.restart!()
        recovered!([making.id, healthy.id])
      end)

    assert log =~ making.id
    assert Index.fetch(healthy.id) == {:ok, healthy}
  end

  test "a row is unavailable to a claim until recovery has reached it" do
    test = self()
    # Rows are recovered in their ids' order: the first holds the second.
    first = creating!("first", String.duplicate("a", 16))
    second = closed!("second", String.duplicate("b", 16))

    Operations.plan!(fn _row ->
      send(test, {:holding, self()})

      receive do
        :go -> :ok
      end
    end)

    :ok = Hosting.restart!()
    assert_receive {:holding, recovery}

    refute Index.recovered?(second.id)
    assert Index.claim_open(second.id) == {:error, :unavailable}

    send(recovery, :go)
    recovered!([first.id, second.id])
    assert Index.claim_open(second.id) == {:ok, second}
  end

  test "open and failed rows are left as they are" do
    open = closed!("open")
    instance = %Prima.Instance{id: open.id, activation: Prima.Instance.new_activation()}
    :ok = Index.subscribe()

    :ok =
      Cyfr.Bus.broadcast_host(
        Cyfr.Bus.instances(),
        Cyfr.Bus.InstanceEvent.new(:opened, instance)
      )

    id = open.id
    assert_receive {Index, :changed, %Row{id: ^id, state: :open} = open}
    failed = closed!("failed")
    {:ok, failed} = Index.transition(failed.id, :failed)

    # Recovery alone, as a start runs it, with no reconciliation before.
    assert Enterprise.Hosting.Recovery.run() == :ok

    assert Index.fetch(open.id) == {:ok, open}
    assert Index.fetch(failed.id) == {:ok, failed}
    assert Index.recovered?(failed.id)
  end
end
