# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.MinimalPage do
  @moduledoc """
  The one no-session HTML shell.

  Renders standalone login, OAuth callback and sign-in error pages. A page
  carries its whole style, so its policy lets it load nothing: the console's
  roles, taken from the stylesheet that declares them
  (`assets/css/app.css`) as this module compiles, light and dark as the
  system is set. Escape every dynamic value through `h/1`.
  """

  import Plug.Conn

  @stylesheet Path.expand("../../assets/css/app.css", __DIR__)
  @external_resource @stylesheet
  # arca:bypass-ok=C — compile-time embed of the stylesheet's roles.
  @roles (case Regex.run(~r/@theme\s*\{([^}]*)\}/, File.read!(@stylesheet)) do
            [_, roles] -> String.trim(roles)
          end)

  @doc "Escape a dynamic value for interpolation into a page."
  @spec h(term()) :: String.t()
  def h(value), do: Plug.HTML.html_escape(to_string(value))

  @doc """
  Send a standalone page. `inner_html` is trusted markup — escape every
  dynamic value in it with `h/1` at the call site.

  `:outcome` draws how it ended over the title: `:done` a tick, `:failed` a
  cross; nothing without it.
  """
  @spec send_page(Plug.Conn.t(), pos_integer(), String.t(), iodata(), keyword()) :: Plug.Conn.t()
  def send_page(conn, status, title, inner_html, opts \\ []) do
    icon =
      case Keyword.get(opts, :outcome) do
        nil -> ""
        :done -> ~s(<div class="icon done">\u2713</div>)
        :failed -> ~s(<div class="icon failed">\u2717</div>)
      end

    body = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>CYFR &mdash; #{h(title)}</title>
      <style>
        :root {
          color-scheme: light dark;
          #{@roles}
        }
        * { margin: 0; padding: 0; box-sizing: border-box; }
        body {
          font: 1rem/1.5 ui-rounded, system-ui, sans-serif;
          background: var(--color-surface-base);
          color: var(--color-text-primary);
          display: flex;
          align-items: center;
          justify-content: center;
          min-height: 100vh;
          overflow-wrap: anywhere;
        }
        .card { text-align: center; max-width: 420px; padding: 3rem 2rem; }
        .icon {
          font-size: 2rem;
          width: 4rem;
          height: 4rem;
          line-height: 4rem;
          border-radius: 50%;
          margin: 0 auto 1.5rem;
        }
        .done { background: var(--color-work-surface); color: var(--color-status-success); }
        .failed { background: var(--color-error-surface); color: var(--color-status-error); }
        h1 { font-size: 1.625rem; line-height: 2rem; letter-spacing: -0.025em; margin-bottom: 0.75rem; }
        p { color: var(--color-text-secondary); margin-bottom: 0.5rem; }
        a { color: var(--color-text-primary); }
        .detail { font-family: ui-monospace, monospace; font-size: 0.875rem; margin-bottom: 1rem; }
      </style>
    </head>
    <body>
      <div class="card">
        #{icon}
        <h1>#{h(title)}</h1>
        #{inner_html}
      </div>
    </body>
    </html>
    """

    conn
    |> put_resp_content_type("text/html")
    |> send_resp(status, body)
  end
end
