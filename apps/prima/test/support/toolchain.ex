# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Test.Toolchain do
  @moduledoc """
  Whether this machine builds Rust components: `cargo` and `rustc` on
  PATH, and the `wasm32-wasip2` target in rustup's default toolchain, the
  one a build takes, since it runs outside the checkout where
  `rust-toolchain.toml` chooses none and with no `RUSTUP_TOOLCHAIN` of
  this environment's (`Locus.Builder`). The suites tag a test that runs a
  real Rust build `:requires_rust`, and exclude it, and say so, where this
  is false.
  """

  @spec rust?() :: boolean()
  def rust? do
    with cargo when is_binary(cargo) <- System.find_executable("cargo"),
         rustc when is_binary(rustc) <- System.find_executable("rustc"),
         {libdir, 0} <-
           System.cmd(rustc, ["--print", "target-libdir", "--target", "wasm32-wasip2"],
             cd: System.tmp_dir!(),
             env: [{"RUSTUP_TOOLCHAIN", nil}]
           ) do
      File.dir?(String.trim(libdir))
    else
      _ -> false
    end
  end
end
