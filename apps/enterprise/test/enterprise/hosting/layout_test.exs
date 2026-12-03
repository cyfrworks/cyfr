# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.LayoutTest do
  @moduledoc """
  A hosted CYFR's places, its secrets folder and the description built
  from its row (`Enterprise.Hosting.Layout`).
  """

  # The data root is the application environment's.
  use ExUnit.Case, async: false

  alias Cyfr.Instances.Description
  alias Enterprise.Hosting.{Layout, Row}

  setup do
    root =
      Path.join(
        Path.dirname(Arca.Test.SuiteBoot.storage_root()),
        "layout-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(root) end)
    Prima.Test.Env.put_app_env(:enterprise, :data_root, root)
    Prima.Test.Env.delete_app_env(:enterprise, :storage)
    {:ok, root: root, id: Prima.Instance.new_id()}
  end

  defp ring(label \\ "k1"),
    do: %{primary: label, keys: %{label => :crypto.strong_rand_bytes(32)}}

  defp token, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  defp row(id, address \\ "https://gamma.hosting.test:8443"),
    do: %Row{id: id, state: :closed, address: address, updated_at: DateTime.utc_now()}

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  test "a CYFR's places are siblings under its id", %{root: root, id: id} do
    folder = Path.join([root, "cyfrs", id])

    assert Layout.places(id) == %{
             folder: folder,
             database: Path.join(folder, "cyfr.db"),
             storage: Path.join(folder, "storage"),
             secrets: Path.join(folder, "secrets")
           }

    assert Layout.data_root() == root
    assert_raise ArgumentError, fn -> Layout.places("../escape") end
  end

  test "on the host's S3 storage a CYFR's storage is the bucket under <prefix>/<id>", %{id: id} do
    base = [bucket: "cyfrs", region: "eu", access_key_id: "a", secret_access_key: "s"]

    Prima.Test.Env.put_app_env(:enterprise, :storage, {:s3, base ++ [prefix: "/hosted/"]})
    assert Layout.places(id).storage == {:s3, base ++ [prefix: "hosted/" <> id]}

    Prima.Test.Env.put_app_env(:enterprise, :storage, {:s3, base})
    assert Layout.places(id).storage == {:s3, base ++ [prefix: id]}
  end

  test "the secrets are written folder 0700 and files 0600, durably and in place", %{id: id} do
    ring = ring()
    first = token()
    assert Layout.write_keyring(id, ring) == :ok
    assert Layout.write_setup_token(id, first) == :ok

    secrets = Layout.places(id).secrets
    assert mode(secrets) == 0o700
    assert mode(Path.join(secrets, "keyring.json")) == 0o600
    assert mode(Path.join(secrets, "setup_token")) == 0o600
    assert File.read!(Path.join(secrets, "setup_token")) == first
    # The keyring is the CYFR_CRYPTO_KEYRING form, read by its reader.
    assert {:ok, ^ring} =
             Cyfr.RuntimeConfig.crypto_keyring(
               fn "CYFR_CRYPTO_KEYRING" -> File.read!(Path.join(secrets, "keyring.json")) end,
               true
             )

    assert Layout.read_secrets(id) == {:ok, %{keyring: ring, setup_token: first}}

    # A new token replaces the old one, and no temporary file is left.
    second = token()
    assert Layout.write_setup_token(id, second) == :ok
    assert Layout.read_secrets(id) == {:ok, %{keyring: ring, setup_token: second}}
    assert Enum.sort(File.ls!(secrets)) == ["keyring.json", "setup_token"]
  end

  test "a secret that cannot be written is refused by its reason alone", %{id: id} do
    # A file where the CYFR's folder belongs.
    folder = Layout.places(id).folder
    :ok = File.mkdir_p(Path.dirname(folder))
    File.write!(folder, "")

    assert {:error, reason} = Layout.write_setup_token(id, token())
    assert reason in [:eexist, :enotdir]
    assert File.read!(folder) == ""
  end

  test "a token that is not 64 lowercase hexadecimal digits is refused, naming no value", %{
    id: id
  } do
    assert Layout.write_setup_token(id, String.upcase(token())) == {:error, :invalid_token}
    assert Layout.write_setup_token(id, "short") == {:error, :invalid_token}
    refute File.exists?(Layout.places(id).secrets)
  end

  test "no token written reads as none", %{id: id} do
    ring = ring()
    :ok = Layout.write_keyring(id, ring)
    assert Layout.read_secrets(id) == {:ok, %{keyring: ring, setup_token: nil}}
  end

  test "an unreadable keyring or token is refused by field, quoting no secret", %{id: id} do
    assert {:error, {:keyring, sentence}} = Layout.read_secrets(id)
    assert sentence =~ "keyring.json"

    secrets = Layout.places(id).secrets
    key = :crypto.strong_rand_bytes(32)
    # A key where its label belongs: the slip that would print a key.
    :ok = File.mkdir_p(secrets)
    encoded = Base.encode64(key)

    File.write!(
      Path.join(secrets, "keyring.json"),
      Jason.encode!(%{"primary" => encoded, "keys" => %{"k1" => encoded}})
    )

    assert {:error, {:keyring, sentence}} = Layout.read_secrets(id)
    refute sentence =~ encoded

    :ok = Layout.write_keyring(id, ring())
    File.write!(Path.join(secrets, "setup_token"), "not-a-token")
    assert {:error, {:setup_token, sentence}} = Layout.read_secrets(id)
    refute sentence =~ "not-a-token"
  end

  test "description/1 builds the CYFR's description from its row and its secrets", %{id: id} do
    ring = ring()
    first = token()
    :ok = Layout.write_keyring(id, ring)
    :ok = Layout.write_setup_token(id, first)
    places = Layout.places(id)

    assert {:ok, %Description{} = description} = Layout.description(row(id))

    assert description == %Description{
             id: id,
             database: places.database,
             storage: {:local, places.storage},
             keyring: %{ring: ring, accept: nil},
             addresses: %{private: nil, browser: {:proxy, "https://gamma.hosting.test:8443"}},
             link: :off,
             setup_token: first
           }

    # The routing key is the host alone; the origin keeps its port.
    assert Description.browser_host(description) == "gamma.hosting.test"
    # It is what Description.new/1 builds from the same fields.
    assert Description.new(Map.from_struct(description)) == {:ok, description}

    # Each call reads the files: the newest token is the one described.
    second = token()
    :ok = Layout.write_setup_token(id, second)
    assert {:ok, %Description{setup_token: ^second}} = Layout.description(row(id))
  end

  test "description/1 on the host's S3 storage names the bucket and the CYFR's prefix", %{id: id} do
    base = [bucket: "cyfrs", region: "eu", access_key_id: "a", secret_access_key: "s"]
    Prima.Test.Env.put_app_env(:enterprise, :storage, {:s3, base})
    :ok = Layout.write_keyring(id, ring())

    assert {:ok, %Description{storage: {:s3, options}, setup_token: nil}} =
             Layout.description(row(id))

    assert options[:prefix] == id
  end

  test "description/1 refuses a row whose secrets cannot be read, or whose address is no origin",
       %{id: id} do
    assert {:error, {:keyring, _sentence}} = Layout.description(row(id))

    :ok = Layout.write_keyring(id, ring())
    assert {:error, {:addresses, _sentence}} = Layout.description(row(id, "gamma.hosting.test"))
  end
end
