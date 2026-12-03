# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.OperatorTest do
  @moduledoc """
  The operator's commands (`Enterprise.Hosting.Operator`) on a hosting tree
  of the test's own (`Enterprise.Test.Hosting`): a create writes its row
  before any secret, its secrets private, and answers its setup link
  once; two addresses of one host are refused; a re-issued link admits and
  the one before it does not, across a close and an opening; a create
  stopped before its file is undone by recovery, and one stopped after it
  finished. No token or key appears in a log line or an error.

  A setup token is a credential: these cases compare digests, never the
  token, so a failure prints none.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Prima.Test.Wait

  alias Enterprise.Hosting.{Index, Layout, Operations, Operator}
  alias Enterprise.Test.Hosting

  setup do
    Hosting.start!()
  end

  defp digest(text), do: Prima.Digest.sha256_hex(text)

  defp token!(link) do
    assert [_origin, token] = String.split(link, "/setup#")
    assert Prima.Device.setup_token?(token)
    token
  end

  defp secrets(id), do: Layout.places(id).secrets

  # Whether `token` opens setup on A's live opening now, spending nothing.
  defp admits?(id, token) do
    {:ok, instance} = Cyfr.Instances.fetch(id)
    Sanctum.Newcomer.setup_open(instance, token) == :ok
  end

  # What `fun` answers and everything logged while it runs, at every
  # level: the suite's own level is `:warning`, and a secret must appear in
  # no line at all.
  defp logged(fun) do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)

    try do
      with_log([level: :debug], fun)
    after
      Logger.configure(level: level)
    end
  end

  # Whether any of `secrets` appears in `text`: answered as a boolean, so a
  # failing assertion prints no secret.
  defp leaks?(text, secrets), do: Enum.any?(secrets, &String.contains?(text, &1))

  defp keys(id) do
    json = File.read!(Path.join(secrets(id), "keyring.json")) |> Jason.decode!()
    keys = Map.values(json["keys"])
    keys ++ Enum.map(keys, &Base.decode64!/1)
  end

  describe "create/2" do
    test "writes the row before any secret, keeps the secrets private and answers the link once" do
      test = self()

      Hosting.step!(:create_row, fn _step ->
        [{id, row}] = for row <- Index.rows(), do: {row.id, row}
        send(test, {:at_row, row.state, File.exists?(Layout.places(id).folder)})
      end)

      {result, log} =
        logged(fn -> Operator.create(%{address: "https://a.hosting.test"}, open: false) end)

      assert_received {:at_row, :creating, false}
      assert {:ok, %{id: id, setup_link: link}} = result
      assert String.starts_with?(link, "https://a.hosting.test/setup#")
      token = token!(link)

      assert {:ok, %{state: :closed, operation: nil, address: "https://a.hosting.test"}} =
               Index.fetch(id)

      assert File.stat!(secrets(id)).mode |> Bitwise.band(0o777) == 0o700

      for file <- ["keyring.json", "setup_token"] do
        assert File.stat!(Path.join(secrets(id), file)).mode |> Bitwise.band(0o777) == 0o600
      end

      assert digest(File.read!(Path.join(secrets(id), "setup_token"))) == digest(token)
      assert {:ok, %{keyring: %{keys: keys}}} = Layout.read_secrets(id)
      assert [key] = Map.values(keys)
      assert byte_size(key) == 32
      assert File.dir?(Layout.places(id).storage)

      leaked = leaks?(log, [token | keys(id)])
      refute leaked
    end

    test "opens the CYFR it makes unless asked not to, and the link admits there" do
      assert {:ok, %{id: id, setup_link: link}} =
               Operator.create(%{address: "https://a.hosting.test"})

      admits = admits?(id, token!(link))
      assert admits
    end

    test "refuses a second address of one host, ports apart or not, making nothing" do
      %{id: _a} = Hosting.create!("a")

      for address <- ["https://a.hosting.test", "https://a.hosting.test:8443"] do
        assert Operator.create(%{address: address}, open: false) ==
                 {:error, {:address_taken, "a.hosting.test"}}
      end

      %{id: _b} = Hosting.create!("b")

      assert Operator.create(%{address: "https://b.hosting.test:8443"}, open: false) ==
               {:error, {:address_taken, "b.hosting.test"}}

      assert [_a, _b] = Index.rows()
      assert [_a_folder, _b_folder] = File.ls!(Path.join(Layout.data_root(), "cyfrs"))
    end

    test "refuses an address that is not a browser's https origin, making nothing" do
      for address <- [
            "http://a.hosting.test",
            "https://A.hosting.test",
            "https://a.hosting.test/",
            "https://a.hosting.test/setup",
            "https://a.hosting.test:443",
            "https://user@a.hosting.test",
            "https://localhost",
            "a.hosting.test",
            nil
          ] do
        assert Operator.create(%{address: address}, open: false) == {:error, :invalid_address},
               inspect(address)
      end

      assert Index.rows() == []
    end
  end

  describe "a create stopped part way" do
    # The create runs in a process of its own, killed at `step`.
    defp killed_at!(step) do
      for other <- [:create_row, :create_secrets, :create_file],
          do: Hosting.step!(other, fn _step -> :ok end)

      Hosting.step!(step, fn _step -> Process.exit(self(), :kill) end)
      {pid, ref} = spawn_monitor(fn -> Operator.create(%{address: "https://a.hosting.test"}) end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 30_000
      assert [%{state: :creating} = row] = Index.rows()
      row
    end

    test "after its row, before its file: recovery leaves no row and no secrets folder" do
      for step <- [:create_row, :create_secrets] do
        row = killed_at!(step)

        assert Operations.recover(row) == :ok
        assert Index.fetch(row.id) == :error
        refute File.exists?(Layout.places(row.id).folder)
        # Recovered twice, the second finds nothing to do.
        assert Operations.recover(row) == :ok
      end
    end

    test "after its file: recovery turns it closed, with its storage and its secrets" do
      row = killed_at!(:create_file)

      assert Operations.recover(row) == :ok
      assert {:ok, %{state: :closed, operation: nil}} = Index.fetch(row.id)
      assert File.dir?(Layout.places(row.id).storage)
      assert {:ok, %{setup_token: token}} = Layout.read_secrets(row.id)
      assert Prima.Device.setup_token?(token)
    end
  end

  describe "setup_link/1" do
    test "a re-issued link admits and the one before it does not, across a close and an opening" do
      {:ok, %{id: id, setup_link: first}} =
        Operator.create(%{address: "https://a.hosting.test"}, open: false)

      {tokens, log} =
        logged(fn ->
          # Re-issued while A is closed: its next opening reads it.
          {:ok, second} = Operator.setup_link(id)
          assert :ok = Operator.open(id)
          opened = [admits?(id, token!(first)), admits?(id, token!(second))]
          assert opened == [false, true]

          # Re-issued while A is open: handed to it at once.
          {:ok, third} = Operator.setup_link(id)
          live = Enum.map([first, second, third], &admits?(id, token!(&1)))
          assert live == [false, false, true]

          # Across a close and an opening.
          assert :ok = Operator.close(id)
          # The index writes `:closed` from the close's event.
          wait_until(
            fn -> match?({:ok, %{state: :closed}}, Index.fetch(id)) end,
            5_000,
            "A closed"
          )

          assert :ok = Operator.open(id)
          again = Enum.map([first, second, third], &admits?(id, token!(&1)))
          assert again == [false, false, true]

          Enum.map([first, second, third], &token!/1)
        end)

      assert tokens |> Enum.map(&digest/1) |> Enum.uniq() |> length() == 3
      leaked = leaks?(log, tokens ++ keys(id))
      refute leaked
    end

    test "is refused for a CYFR being made or removed, and names no token" do
      Hosting.step!(:create_secrets, fn _step ->
        [%{id: id}] = Index.rows()
        send(self(), {:refused, Operator.setup_link(id)})
      end)

      {:ok, %{id: id}} = Operator.create(%{address: "https://a.hosting.test"}, open: false)
      assert_received {:refused, {:error, {:not_allowed, :creating}}}
      assert {:ok, %{state: :closed}} = Index.fetch(id)

      assert Operator.setup_link(Prima.Instance.new_id()) == {:error, :not_found}
    end
  end
end
