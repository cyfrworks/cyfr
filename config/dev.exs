# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
import Config

# Prometheus metrics stay on in dev (loopback bind, no exposure).
config :cyfr, :prometheus_metrics_enabled, true

# Development enables debugging and code reloading. The listeners, the URL and the origins are
# the access settings', which `config/runtime.exs` writes in development as in a
# release: a checkout whose .env sets no CYFR_BROWSER has none, on
# 127.0.0.1:4000 unless CYFR_BIND_ADDRESS or CYFR_PORT says otherwise.
config :cyfr, CyfrWeb.Endpoint,
  code_reloader: true,
  debug_errors: true,
  # The development key base, which signs sessions and credentials.
  secret_key_base: "dev_secret_key_base_min_64_chars_for_aes256_key_derivation_padding!",
  watchers: [
    esbuild: {Esbuild, :install_and_run, [:prism, ~w(--sourcemap=inline --watch)]},
    novnc: {Esbuild, :install_and_run, [:novnc, ~w(--watch)]},
    tailwind: {Tailwind, :install_and_run, [:prism, ~w(--watch)]}
  ],
  live_reload: [
    patterns: [
      ~r"apps/cyfr/priv/static/.*(js|css|png|jpeg|jpg|gif|svg)$",
      ~r"apps/cyfr/lib/prism_web/(controllers|live|components)/.*(ex|heex)$",
      ~r"apps/cyfr/lib/cyfr_web/.*(ex|heex)$",
      ~r"apps/cyfr/lib/emissary/web/.*(ex)$"
    ]
  ]

# Set a higher stacktrace during development
config :phoenix, :stacktrace_depth, 20

# Initialize plugs at runtime for faster development compilation
config :phoenix, :plug_init_mode, :runtime

# Development connection options; runtime.exs resolves the database path.
config :arca, Arca.Repo, show_sensitive_data_on_connection_error: true

# Sanctum dev configuration. The at-rest keyring is the development one
# unless CYFR_CRYPTO_KEYRING sets another (config/runtime.exs); nothing
# derives it from the key base.
config :sanctum,
  secret_key_base: "dev_secret_key_base_min_64_chars_for_aes256_key_derivation_padding!"

# The development CYFR's id, unless CYFR_INSTANCE_ID sets another
# (config/runtime.exs): its file records it.
config :cyfr, :instance_id, "devdevdevdevdev2"

config :sanctum, :crypto_keyring, %{
  primary: "dev",
  keys: %{"dev" => :crypto.hash(:sha256, "cyfr-dev-keyring")}
}

# Omit timestamps in development logs; retain request, user and athanor metadata.
config :logger, :default_formatter, format: "$metadata[$level] $message\n"

# The checkout's pinned wasm-tools (scripts/wasm-tools.sh install _tools).
config :prima, :wasm_tools, Path.expand("../_tools/wasm-tools", __DIR__)

# Enable telemetry console reporter in development
config :cyfr, telemetry_console_enabled: true
