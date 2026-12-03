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

  A setting it refuses stops the boot with the core's sentence, which
  names the setting and the rule it breaks, every value the sentence
  quotes replaced by `"…"`: a value is never printed, since the S3
  settings hold a secret key.

  Options: `:getenv`, the environment's reader (default
  `System.get_env/1`).
  """

  @behaviour Config.Provider

  @impl true
  def init(opts) when is_list(opts), do: opts

  @impl true
  def load(config, opts) do
    getenv = Keyword.get(opts, :getenv, &System.get_env/1)

    paths = resolved!(Cyfr.RuntimeConfig.resolve_paths(getenv), getenv)
    storage = resolved!(Cyfr.RuntimeConfig.resolve_storage(getenv), getenv)

    Config.Reader.merge(config,
      cyfr: [instance_resolver: Enterprise.Hosting.Resolver],
      enterprise: [data_root: paths.base_path, storage: storage]
    )
  end

  defp resolved!({:ok, value}, _getenv), do: value

  # The core's sentence names the setting and its rule, and may quote the
  # value it refused, as `inspect/1` spells it: each setting it names has
  # its value's quoted spellings, as set, trimmed and lowercased, replaced.
  defp resolved!({:error, sentence}, getenv) do
    redacted =
      ~r/CYFR_[A-Z0-9_]+/
      |> Regex.scan(sentence)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.flat_map(&quoted(getenv.(&1)))
      |> Enum.sort_by(&(-String.length(&1)))
      |> Enum.reduce(sentence, &String.replace(&2, &1, ~s("…")))

    raise "[Enterprise] FATAL: the hosting release refuses its configuration: " <> redacted
  end

  defp quoted(nil), do: []

  defp quoted(value) do
    trimmed = String.trim(value)
    Enum.uniq(for spelling <- [value, trimmed, String.downcase(trimmed)], do: inspect(spelling))
  end
end
