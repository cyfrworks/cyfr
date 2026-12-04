# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.ConfigProvider do
  @moduledoc """
  The hosting release's configuration, read from its environment at boot
  (`Config.Provider`), beside what `config/runtime.exs` sets for the host:

    * `:cyfr, :instance_resolver` — `Enterprise.Hosting.Resolver`, so the
      host routes every request through the index;
    * `:enterprise, :data_root` — `CYFR_DATA_PATH`'s base path, resolved
      as `config/runtime.exs` resolves it (`Cyfr.RuntimeConfig.resolve_paths/1`),
      under which every hosted CYFR's places lie;
    * `:enterprise, :storage` — `:local`, or `{:s3, options}` from
      `CYFR_STORAGE=s3` and the S3 settings
      (`Cyfr.RuntimeConfig.resolve_storage/1`): the host's bucket, under
      which each hosted CYFR has a prefix of its own.

  A setting it refuses stops the boot with the core's sentence as the
  ordinary release raises it, which names the setting and the rule it
  breaks and never quotes the S3 secret key.

  Options: `:getenv`, the environment's reader (default
  `System.get_env/1`).
  """

  @behaviour Config.Provider

  @impl true
  def init(opts) when is_list(opts), do: opts

  @impl true
  def load(config, opts) do
    getenv = Keyword.get(opts, :getenv, &System.get_env/1)

    paths = resolved!(Cyfr.RuntimeConfig.resolve_paths(getenv))
    storage = resolved!(Cyfr.RuntimeConfig.resolve_storage(getenv))

    Config.Reader.merge(config,
      cyfr: [instance_resolver: Enterprise.Hosting.Resolver],
      enterprise: [data_root: paths.base_path, storage: storage]
    )
  end

  defp resolved!({:ok, value}), do: value

  defp resolved!({:error, sentence}),
    do: raise("[Enterprise] FATAL: the hosting release refuses its configuration: " <> sentence)
end
