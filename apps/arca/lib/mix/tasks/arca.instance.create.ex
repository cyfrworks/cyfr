# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Mix.Tasks.Arca.Instance.Create do
  @shortdoc "Creates a CYFR's database file if it does not exist"

  @moduledoc """
  Create the database file of the CYFR `--instance ID` by its target, when
  no file is there: `Arca.Instance.Offline.create/2`, which migrates the
  fresh file, checks it and records the id. A file already there is left
  as it is, since its opening checks it.

      mix arca.instance.create --instance ID [--database PATH] [--quiet]

  `--database` defaults to the configured `Arca.Repo` database, the test
  partition's own file where the test configuration names one. It starts
  no application. `--no-compile` and `--no-deps-check` are passed on to the
  compile step, as Ecto's tasks pass them.
  """

  use Mix.Task
  use Boundary, classify_to: Arca

  @switches [
    instance: :string,
    database: :string,
    quiet: :boolean,
    no_compile: :boolean,
    no_deps_check: :boolean
  ]

  @impl true
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: @switches)

    # Compiled (unless `--no-compile`) and configured, starting nothing, as
    # Ecto's tasks prepare.
    Mix.Task.run("app.config", args)

    instance_id = opts[:instance] || Mix.raise("mix arca.instance.create needs --instance ID")

    database =
      opts[:database] || Application.get_env(:arca, Arca.Repo, [])[:database] ||
        Mix.raise("mix arca.instance.create needs --database PATH, or Arca.Repo's configured one")

    # The creation reads the target's file alone.
    target = %Arca.Instance.Target{database: database, storage: {:local, Path.dirname(database)}}

    case Arca.Instance.Offline.create(target, instance_id) do
      :ok -> unless opts[:quiet], do: Mix.shell().info("Created #{database}")
      {:error, :exists} -> unless opts[:quiet], do: Mix.shell().info("#{database} already exists")
      {:error, refusal} -> Mix.raise("#{database} could not be created: #{refused(refusal)}")
    end
  end

  defp refused({_kind, sentence}) when is_binary(sentence), do: sentence

  defp refused(:unbuilt),
    do:
      "it holds no CYFR yet: it was made and never built. " <>
        "Start CYFR, whose opening builds an empty file, or remove the file."

  defp refused(refusal), do: inspect(refusal)
end
