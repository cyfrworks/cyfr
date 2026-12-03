# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise do
  @moduledoc """
  The hosting application: many CYFRs in one BEAM, each in places of its
  own under the data root, listed in an index of the host's
  (`Enterprise.Hosting.Index`), opened on a request or a due time and
  closed when idle.

  It sits above every layer of the core and reaches it through the
  host's public modules (`Cyfr.Instances`, its resolver port and the
  bus) and Arca's judgement of a file (`Arca.Instance`); no core
  application names it.
  """

  use Boundary, deps: [Arca, Cyfr, Opus], exports: []
end
