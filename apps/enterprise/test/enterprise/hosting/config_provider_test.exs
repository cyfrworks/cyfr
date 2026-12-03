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
        cyfr: [instance_resolver: Cyfr.Instances.Configured, other: 1]
      )

    assert config[:cyfr][:instance_resolver] == Enterprise.Hosting.Resolver
    assert config[:cyfr][:other] == 1
    assert config[:enterprise][:data_root] == "/srv/cyfr"
    assert config[:enterprise][:storage] == :local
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

  test "a refused setting stops the boot naming the setting and its rule, never its value" do
    cases = [
      {%{"CYFR_DATA_PATH" => "  "}, "CYFR_DATA_PATH", "  ", "blank"},
      {%{"CYFR_STORAGE" => "tape-library"}, "CYFR_STORAGE", "tape-library",
       ~s(expected "local" or "s3")},
      {%{"CYFR_STORAGE" => "s3", "CYFR_S3_SECRET_ACCESS_KEY" => @secret}, "CYFR_S3_BUCKET",
       @secret, "requires"},
      {%{
         "CYFR_STORAGE" => "s3",
         "CYFR_S3_BUCKET" => "cyfrs",
         "CYFR_S3_REGION" => "eu-west-1",
         "CYFR_S3_ACCESS_KEY_ID" => "AKIA",
         "CYFR_S3_SECRET_ACCESS_KEY" => @secret,
         "CYFR_S3_RECEIVE_TIMEOUT_MS" => "soon"
       }, "CYFR_S3_RECEIVE_TIMEOUT_MS", "soon", "must be a positive integer"}
    ]

    for {env, setting, value, rule} <- cases do
      error = assert_raise RuntimeError, fn -> load(env) end
      assert error.message =~ setting
      assert error.message =~ rule
      refute error.message =~ value
      refute error.message =~ @secret
    end
  end
end
