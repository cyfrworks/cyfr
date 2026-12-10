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
      which each hosted CYFR has a prefix of its own;
    * `:arca, Arca.Repo, :pool_size` — each CYFR's pool, `CYFR_DB_POOL_SIZE`
      where it is set (`Cyfr.RuntimeConfig.resolve_pool_size/2`), else
      4: a machine holds many CYFRs, and each open one's
      connections are most of what it holds.

  A setting it refuses stops the boot with the core's sentence as the
  ordinary release raises it, which names the setting and the rule it
  breaks and never quotes the S3 secret key.

  Options: `:getenv`, the environment's reader (default
  `System.get_env/1`).
  """

  @behaviour Config.Provider

  # Measured on the hosting image: an open CYFR held 12.8 MiB and 43 open
  # files at a pool of 20, 3.5 MiB and 11 at 4. A writer waits for the
  # file's one write lock holding its connection (`Arca.Repo`), so four
  # writers waiting at once hold the whole pool and reads queue behind them.
  @pool_size 4

  @impl true
  def init(opts) when is_list(opts), do: opts

  @impl true
  def load(config, opts) do
    getenv = Keyword.get(opts, :getenv, &System.get_env/1)

    paths = resolved!(Cyfr.RuntimeConfig.resolve_paths(getenv))
    storage = resolved!(Cyfr.RuntimeConfig.resolve_storage(getenv))
    pool_size = resolved!(Cyfr.RuntimeConfig.resolve_pool_size(getenv, @pool_size))

    Config.Reader.merge(config,
      arca: [{Arca.Repo, [pool_size: pool_size]}],
      cyfr: [instance_resolver: Enterprise.Hosting.Resolver],
      enterprise: [data_root: paths.base_path, storage: storage]
    )
  end

  defp resolved!({:ok, value}), do: value

  defp resolved!({:error, sentence}),
    do: raise("[Enterprise] FATAL: the hosting release refuses its configuration: " <> sentence)
end
