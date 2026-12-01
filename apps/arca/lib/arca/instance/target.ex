# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Instance.Target do
  @moduledoc """
  Where one CYFR's data lives, as Arca opens it: the absolute path of its
  SQLite file and the root of its storage tree. Built by its owner from the
  CYFR's description; Arca reads nothing else of it.

  `storage` is `{:local, root}`, the whole mutable tree, or `{:s3, options}`,
  whose parsed options carry the bucket and the prefix.
  """

  @enforce_keys [:database, :storage]
  defstruct [:database, :storage]

  @type storage :: {:local, Path.t()} | {:s3, keyword()}
  @type t :: %__MODULE__{database: Path.t(), storage: storage()}
end
