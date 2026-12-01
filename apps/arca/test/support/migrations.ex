# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.Migrations do
  @moduledoc """
  The repo's migrations as `{version, module}`, for a test that migrates a
  database of its own (`Ecto.Migrator.run/4` takes the list where it would
  take a path).

  Each module is the one this VM already holds when one is loaded: the
  `mix test` alias migrates a database that does not exist yet, loading
  the baseline, and recompiling a file whose module is loaded redefines
  it, a warning that fails a warnings-as-errors run. A file whose module
  is not loaded is compiled, and names its module itself.
  """

  @doc "Every migration of `Arca.Repo`, oldest first."
  @spec loaded() :: [{pos_integer(), module()}]
  def loaded do
    for file <- Enum.sort(Path.wildcard(Path.join(Arca.Repo.migrations_path(), "*.exs"))) do
      [version, name] = file |> Path.basename(".exs") |> String.split("_", parts: 2)
      {String.to_integer(version), migration_module(file, name)}
    end
  end

  defp migration_module(file, name) do
    with nil <- loaded_module(Arca.Repo.Migrations, Macro.camelize(name)) do
      [{module, _binary}] = Code.compile_file(file)
      module
    end
  end

  # Module.safe_concat/2 answers only a name that already exists, and
  # raises for one that does not.
  defp loaded_module(namespace, name) do
    module = Module.safe_concat(namespace, name)
    if Code.ensure_loaded?(module), do: module
  rescue
    ArgumentError -> nil
  end
end
