# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.CargoToml do
  @moduledoc """
  The canonical Cargo.toml a reagent builds with: one template for the
  scaffold (`Compendium.Scaffold`) and the Go builds role, which embeds it
  (`mix cyfr.gen.builder_sources`).

  It is plain Cargo for `wasm32-wasip2`: the crate's `src/lib.rs` names
  its world in `wit_bindgen::generate!`, which reads the world and its
  `deps/` (CYFR's `cyfr:host`, `Prima.WIT`) from the crate's `wit/`
  folder, so the manifest names neither. wit-bindgen's `async` feature
  generates the Component Model's native async calls, and `futures` joins
  them. wit-bindgen is pinned exactly, so a build that resolves its lock
  resolves this release of it.
  """

  @doc "The Cargo.toml template every reagent starts from."
  @spec template() :: String.t()
  def template do
    """
    [package]
    name = "cyfr-reagent"
    version = "0.1.0"
    edition = "2021"

    [lib]
    crate-type = ["cdylib"]

    [dependencies]
    wit-bindgen = { version = "=0.63.0", default-features = false, features = ["macros", "realloc", "async", "std"] }
    futures = "0.3.31"

    [profile.release]
    opt-level = "s"
    lto = true
    codegen-units = 1
    strip = true
    """
  end
end
