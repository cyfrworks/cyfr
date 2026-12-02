# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.PublicationContractS3Test do
  @moduledoc """
  `Arca.PublicationContract` against a real S3-compatible store: the same
  body `publication_contract_test.exs` runs, with `Arca.Adapters.S3`
  under the faults.

  This is where the write protocol meets a store that has no rename, no
  directories and a conditional write it must ask the server for. The
  double stands in for that shape in every run; only a real store proves
  it — the ETag a precondition is, the key listing a staging area is
  read with, and a revision served key by key from the prefix it was
  staged under, since `c:Arca.Storage.replace_tree/3` is not there and
  nothing is swapped into place.

  Excluded from ordinary runs. The `s3-minio` CI job runs it with
  `mix test --only s3_integration` against its pinned
  MinIO container; `Arca.Test.S3Env` names the variables that point it
  at another store instead. Each run stages under a prefix of its own
  (`Arca.Test.S3Env.run_prefix/1`), deleted on exit, so two runs against
  one bucket never meet.
  """

  use Arca.PublicationContract,
    adapters: [%{adapter: Arca.Adapters.S3}],
    moduletag: :s3_integration

  alias Arca.Test.S3Env

  setup_all do
    prefix = S3Env.run_prefix("publication")
    put_s3_storage!(prefix)
    :ok = S3Env.create_bucket!()
    S3Env.guard!(prefix)

    :ok
  end

  # The object store this run's prefix names, as the bound storage every
  # S3 call reads (`:test_storage`), put back when the suite ends.
  defp put_s3_storage!(prefix) do
    previous = Application.fetch_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:s3, S3Env.config(prefix: prefix)})

    on_exit(fn ->
      case previous do
        {:ok, storage} -> Application.put_env(:arca, :test_storage, storage)
        :error -> Application.delete_env(:arca, :test_storage)
      end
    end)
  end
end
