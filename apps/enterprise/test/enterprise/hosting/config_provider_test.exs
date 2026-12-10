# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.ConfigProviderTest do
  @moduledoc """
  The hosting release's configuration from its environment
  (`Enterprise.Hosting.ConfigProvider`), read through a stubbed reader.
  """

  use ExUnit.Case, async: true

  alias Enterprise.Hosting.ConfigProvider

  @secret "s3-secret-access-key-of-the-host"

  defp load(env, config \\ []) do
    getenv = fn name -> Map.get(env, name) end
    ConfigProvider.load(config, ConfigProvider.init(getenv: getenv))
  end

  test "names the hosting resolver, the data root and local storage" do
    config =
      load(%{"CYFR_DATA_PATH" => "/srv/cyfr"},
        cyfr: [instance_resolver: :the_configured_resolver, other: 1]
      )

    assert config[:cyfr][:instance_resolver] == Enterprise.Hosting.Resolver
    assert config[:cyfr][:other] == 1
    assert config[:enterprise][:data_root] == "/srv/cyfr"
    assert config[:enterprise][:storage] == :local
  end

  test "opens each CYFR on a pool of 4, or the pool CYFR_DB_POOL_SIZE names, over the repo's other settings" do
    config = [arca: [{Arca.Repo, [pool_size: 20, journal_mode: :wal]}]]

    assert Enum.sort(load(%{}, config)[:arca][Arca.Repo]) == [journal_mode: :wal, pool_size: 4]
    assert load(%{"CYFR_DB_POOL_SIZE" => "12"}, config)[:arca][Arca.Repo][:pool_size] == 12
  end

  test "resolves the data root as the ordinary release does" do
    {:ok, paths} =
      Cyfr.RuntimeConfig.resolve_paths(fn
        "CYFR_DATA_PATH" -> "relative/data"
        _other -> nil
      end)

    assert load(%{"CYFR_DATA_PATH" => "relative/data"})[:enterprise][:data_root] ==
             paths.base_path

    assert load(%{})[:enterprise][:data_root] == Path.expand("data")
  end

  test "names the host's bucket on S3 storage" do
    env = %{
      "CYFR_STORAGE" => "s3",
      "CYFR_S3_BUCKET" => "cyfrs",
      "CYFR_S3_REGION" => "eu-west-1",
      "CYFR_S3_ACCESS_KEY_ID" => "AKIA",
      "CYFR_S3_SECRET_ACCESS_KEY" => @secret,
      "CYFR_S3_PREFIX" => "hosted"
    }

    assert {:s3, options} = load(env)[:enterprise][:storage]
    assert options[:bucket] == "cyfrs"
    assert options[:prefix] == "hosted"
    assert options[:secret_access_key] == @secret
  end

  test "a refused setting stops the boot naming the setting and its rule, never the S3 secret" do
    cases = [
      {%{"CYFR_DATA_PATH" => "  "}, "CYFR_DATA_PATH", "blank"},
      {%{"CYFR_STORAGE" => "tape-library"}, "CYFR_STORAGE", ~s(expected "local" or "s3")},
      {%{"CYFR_STORAGE" => "s3", "CYFR_S3_SECRET_ACCESS_KEY" => @secret}, "CYFR_S3_BUCKET",
       "requires"},
      {%{
         "CYFR_STORAGE" => "s3",
         "CYFR_S3_BUCKET" => "cyfrs",
         "CYFR_S3_REGION" => "eu-west-1",
         "CYFR_S3_ACCESS_KEY_ID" => "AKIA",
         "CYFR_S3_SECRET_ACCESS_KEY" => @secret,
         "CYFR_S3_RECEIVE_TIMEOUT_MS" => "soon"
       }, "CYFR_S3_RECEIVE_TIMEOUT_MS", "must be a positive integer"},
      {%{"CYFR_DB_POOL_SIZE" => "0"}, "CYFR_DB_POOL_SIZE", "must be a positive integer"}
    ]

    for {env, setting, rule} <- cases do
      error = assert_raise RuntimeError, fn -> load(env) end
      assert error.message =~ "[Enterprise] FATAL"
      assert error.message =~ setting
      assert error.message =~ rule
      refute error.message =~ @secret
    end
  end
end
