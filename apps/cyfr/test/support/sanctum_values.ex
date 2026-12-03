# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.SanctumValues do
  @moduledoc """
  A test's change to the values an open CYFR handed Sanctum at its opening
  (`Sanctum.open/2`): its addresses, exposure and keyring, and its setup
  token as its file holds it, which a release takes from the CYFR's description and no application
  environment reaches.

  `change!/2` hands the opening's values, `change` applied, to Sanctum
  again, as a restart under that description would, and registers before
  it the restore of the values it found, so the changes of one test unwind
  in reverse order when it exits. An opening that ended meanwhile is no
  one's and is left alone. The suite's opening is the BEAM's: a test that
  changes it runs with `async: false`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc """
  Apply `change`, a function of the opening's values (`Sanctum.Values.t()`)
  answering new ones, to `instance`'s opening for the calling test.
  """
  @spec change!(Prima.Instance.t(), (Sanctum.Values.t() -> Sanctum.Values.t())) :: :ok
  def change!(%Prima.Instance{} = instance \\ Arca.Test.SuiteBoot.instance(), change)
      when is_function(change, 1) do
    {:ok, found} = Sanctum.Values.fetch(instance)

    on_exit(fn ->
      if match?({:ok, _}, Sanctum.Values.fetch(instance)),
        do: :ok = Sanctum.open(instance, found)
    end)

    :ok = Sanctum.open(instance, change.(found))
  end

  @doc "`instance`'s opening with `browser` as its browser address (`{kind, origin}` or nil)."
  @spec browser!(Prima.Instance.t(), {atom(), String.t()} | nil) :: :ok
  def browser!(%Prima.Instance{} = instance \\ Arca.Test.SuiteBoot.instance(), browser),
    do: change!(instance, &put_in(&1.addresses.browser, browser))

  @doc "`instance`'s opening with `origin` (or nil) as its private address."
  @spec private!(Prima.Instance.t(), String.t() | nil) :: :ok
  def private!(%Prima.Instance{} = instance \\ Arca.Test.SuiteBoot.instance(), origin),
    do: change!(instance, &put_in(&1.addresses.private, origin))

  @doc "`instance`'s opening with `exposure` (`:public` or `:private`)."
  @spec exposure!(Prima.Instance.t(), :public | :private) :: :ok
  def exposure!(%Prima.Instance{} = instance \\ Arca.Test.SuiteBoot.instance(), exposure),
    do: change!(instance, &%{&1 | exposure: exposure})

  @doc """
  `instance`'s file with `token` (or nil) as its current setup token, a
  token it admits until it is spent (`Sanctum.TestContext.setup_token!/2`).
  """
  @spec setup_token!(Prima.Instance.t(), String.t() | nil) :: :ok
  def setup_token!(%Prima.Instance{} = instance \\ Arca.Test.SuiteBoot.instance(), token),
    do: Sanctum.TestContext.setup_token!(instance, token)
end
