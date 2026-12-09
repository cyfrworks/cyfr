# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.TinctureAssets do
  @moduledoc """
  Tincture bytes over HTTP: one file of a tincture version — its entry
  page with the SDK and a `<base>` injected into its head, another page,
  or an asset — with the headers every tincture response carries.

  Every read goes through `Arca` under the actor the authorized context
  projects, so the Local FS adapter and any configured object-store
  adapter produce identical observable behaviour. Which files may be
  served and with which type are the Compendium's rules
  (`Compendium.tincture_served_type/1`), a document's Content Security
  Policy with its `sandbox` directive is derived whole from the version's
  declaration by the frame's rules (`Compendium.tincture_frame_policy/2`),
  and the SDK and the tags that hand it to an entry page are the
  domain's too (`Compendium.tincture_sdk/0`,
  `Compendium.tincture_head_tags/3`), so Aqua's browser hands over the
  same page; the headers, the nonce and compression live here.

  ## Every response

    * `Referrer-Policy: no-referrer`, so no URL of a tincture — a private
      one's carries its asset credential — leaves in a `Referer`;
    * `Cache-Control` as the route asks: `public` for a public tincture's
      files, `no-cache` for its address (which follows its latest
      version), and `private` with `max-age` never above the asset
      credential's remaining seconds for a private one's. Bytes a browser
      already holds are not recalled: a retired credential refuses the
      next fetch, and a cached copy serves until its `max-age` runs out;
    * `Access-Control-Allow-Origin: *`: the consumer is a sandboxed frame
      with an opaque origin (`Origin: null`), whose fetches could not read
      these responses otherwise. What authorizes a read is the URL — a
      public tincture's address, or the credential in a private one's path
      — never the requesting origin, so the wildcard grants nothing;
    * compression (`gzip`, when the request accepts it) for text, scripts,
      JSON and WebAssembly up to 16 MiB, with
      `Vary: Accept-Encoding`.

  ## Every document

  An HTML file is served with the policy derived from the declaration and
  the path its version is served under, a fresh nonce and a `sandbox`
  directive opening what the declared frame capabilities open and nothing
  else, so a document navigated to directly — outside the shell's frame —
  is never a first-party page of this origin. The entry page is also
  given the SDK, compile-embedded so it never round-trips to storage, as
  an inline script under the nonce.

  A canvas holds no page here: its page is its entry served at its own
  route under the canvas's policy (`Emissary.Web.CanvasController`, which
  assembles it with `canvas_page/5`), and an HTML file of a canvas version
  is not found here, so no page of a canvas is ever served under the
  ordinary policy. A version whose declaration cannot be read, refused by
  today's rules, is served as a canvas version is.
  The SDK a canvas page loads is served at one path named by its digest
  (`canvas_sdk_path/0`), since no inline script runs in a canvas page.
  """

  import Plug.Conn

  @sdk_digest :sha256 |> :crypto.hash(Compendium.tincture_sdk()) |> Base.encode16(case: :lower)

  # Compressed on the fly, so bounded: a larger file is sent as it is
  # stored rather than holding a request's CPU for it.
  @compress_limit 16 * 1024 * 1024
  @compressible_prefixes ["text/"]
  @compressible_types ~w(application/json application/wasm image/svg+xml model/gltf+json)

  @typedoc """
  How a response may be cached: a public tincture's for the given seconds,
  or a private one's for at most the seconds its credential has left.
  """
  @type cache :: {:public, pos_integer()} | {:private, pos_integer()} | :revalidate

  @doc """
  Serve `file` (its segments inside the version) of `tincture`, a row
  carrying its `segments` and decoded `manifest`, under `ctx`.

  Options: `cache:` (`t:cache/0`, required), and `base:` — the URL every
  file of the version is served under, ending in `/`, which a page's
  policy names as its own files and from which the entry page's `<base>`
  names the entry's own directory, so a built entry at `dist/index.html`
  resolves its relative assets from `dist/`.

  A version holds pages only when the frame's rules read its declaration
  and it is no canvas (it declares no `tincture.canvas` block). Any
  other version — a desktop, or one whose declaration today's rules
  refuse — serves no document: its `.html` file answers the not-found
  refusal below, as an `.htm` file of any version does, and every other
  file is served as its type. A canvas's chrome declaration
  (`tincture.canvas.chrome`) is never served: Prism reads it as tokens,
  never as a stylesheet, and it answers the not-found refusal too.

  A reserved file, a dotfile, an unsafe path, a type the rules do not
  serve and an absent file all answer the same JSON `not_found` refusal
  (`CyfrWeb.ApiError`).
  """
  @spec serve(Plug.Conn.t(), Sanctum.Context.t(), map(), [String.t()], keyword()) ::
          Plug.Conn.t()
  def serve(conn, %Sanctum.Context{} = ctx, tincture, file, opts) when is_list(file) do
    cache = Keyword.fetch!(opts, :cache)
    files = Keyword.fetch!(opts, :base)

    with {:ok, type} <- Compendium.tincture_served_type(file) do
      conn = headers(conn, cache)
      path = Enum.join(file, "/")

      cond do
        type == "text/html" and not holds_pages?(tincture) ->
          not_found(conn)

        type == "text/css" and chrome?(tincture, path) ->
          not_found(conn)

        entry_document?(tincture, path) ->
          document(conn, ctx, tincture, file, files, files <> entry_dir(path))

        type == "text/html" ->
          document(conn, ctx, tincture, file, files, nil)

        compressible?(type) ->
          read_and_send(conn, ctx, tincture, file, type)

        true ->
          conn = put_resp_header(conn, "content-type", type)

          case Arca.serve_to_conn(conn, Sanctum.Context.actor(ctx), tincture.segments ++ file, []) do
            {:ok, conn} -> conn
            {:error, _} -> not_found(conn)
          end
      end
    else
      _refused -> not_found(conn)
    end
  end

  # A document's `Content-Security-Policy`: the frame's rules' derivation
  # from the version's manifest under `nonce` and the path its files are
  # served under, with a `sandbox` directive opening exactly what the
  # declared frame capabilities open. A document is served only for a
  # version whose manifest is a decoded object (`holds_pages?/1`).
  @spec csp(Plug.Conn.t(), map(), String.t(), String.t()) :: String.t()
  defp csp(conn, manifest, nonce, files) when is_map(manifest) and is_binary(nonce),
    do:
      Compendium.tincture_frame_policy(manifest, %{
        endpoint: endpoint_origin(conn),
        nonce: nonce,
        files: files
      })

  @doc """
  The endpoint's origin as a tincture document's policy names it, from the
  address in `conn`'s CYFR of the listener that accepted it
  (`Sanctum.address/2`), so a frame served at one address is framed and
  fetches at that one alone:
  `scheme://host[:port]`, an IPv6 host in brackets, the port only when it
  is not the scheme's own. A canvas's page names it too
  (`Emissary.Web.CanvasController`).
  """
  @spec endpoint_origin(Plug.Conn.t()) :: String.t()
  def endpoint_origin(%Plug.Conn{} = conn) do
    %URI{scheme: scheme, host: host, port: port} =
      URI.parse(Sanctum.address(CyfrWeb.Ingress.instance!(conn), Sanctum.ClientIp.ingress(conn)))

    host = if String.contains?(host, ":"), do: "[#{host}]", else: host

    if port && port != URI.default_port(scheme),
      do: "#{scheme}://#{host}:#{port}",
      else: "#{scheme}://#{host}"
  end

  # ---------------------------------------------------------------------------
  # A canvas's page and the SDK it loads
  # ---------------------------------------------------------------------------

  @doc """
  The one path the SDK a canvas page loads is served at:
  `/_c/v1/sdk/<sha-256 of its bytes, lowercase hex>.js`, under the canvas
  page prefix (`Prima.TinctureWire.page_prefix/0`). A canvas page's policy
  names exactly this path (`Compendium.tincture_canvas_page_csp/1`), and
  new bytes are a new path.
  """
  @spec canvas_sdk_path() :: String.t()
  def canvas_sdk_path, do: Prima.TinctureWire.page_prefix() <> "sdk/" <> @sdk_digest <> ".js"

  @doc """
  A canvas's page: CYFR's prefix, `<!doctype html>`, `<base href="base">`
  and `<script src="sdk_src"></script>` in that order and with no nonce,
  since no inline script runs in a canvas page; then the version's entry
  document (`entry`, its path inside the version), read through `Arca`
  under `ctx` as every served file is, byte for byte as published.
  Nothing of the entry is read or matched, so no markup of its own moves
  where CYFR's tags land (`Emissary.Web.CanvasController` says how the
  browser parses the two together). `:error` when the entry cannot be read.
  """
  @spec canvas_page(Sanctum.Context.t(), map(), String.t(), String.t(), String.t()) ::
          {:ok, binary()} | :error
  def canvas_page(%Sanctum.Context{} = ctx, tincture, entry, base, sdk_src)
      when is_binary(entry) and is_binary(base) and is_binary(sdk_src) do
    case Arca.get(Sanctum.Context.actor(ctx), tincture.segments ++ String.split(entry, "/")) do
      {:ok, content} -> {:ok, canvas_prefix(base, sdk_src) <> content}
      {:error, _} -> :error
    end
  end

  @doc """
  A thread's playground page: the athanor's one file
  `data/playground/<thread>/index.html` (`Prima.TinctureUrl.playground_file/1`),
  read through `Arca` under `ctx` and answered byte for byte as Aqua wrote
  it. No other file of the folder is read here. `:error` when it cannot be
  read.
  """
  @spec playground_page(Sanctum.Context.t(), String.t()) :: {:ok, binary()} | :error
  def playground_page(%Sanctum.Context{} = ctx, thread) do
    case Arca.get(Sanctum.Context.actor(ctx), Prima.TinctureUrl.playground_file(thread)) do
      {:ok, content} -> {:ok, content}
      {:error, _} -> :error
    end
  end

  defp canvas_prefix(base, sdk_src) do
    "<!doctype html>" <>
      ~s(<base href="#{Plug.HTML.html_escape(base)}">) <>
      ~s(<script src="#{Plug.HTML.html_escape(sdk_src)}"></script>)
  end

  # ---------------------------------------------------------------------------
  # The file, and what it is served as
  # ---------------------------------------------------------------------------

  # Whether `path` is the tincture's entry page. Only a version that holds
  # pages has one: a desktop's entry is served at its own route, and a
  # version whose declaration cannot be read is held as a desktop.
  defp entry_document?(tincture, path),
    do: Compendium.tincture_entry(tincture) == {:ok, path} and holds_pages?(tincture)

  # Whether the version holds pages: only when its manifest is a decoded
  # object, the frame's rules read its declaration
  # (`Compendium.tincture_declaration/1`) and it is no desktop. A
  # declaration today's rules refuse fails closed, held as a desktop,
  # whatever its raw manifest says, and so does a manifest that is not a
  # map, which the declaration's parse would read as an empty one.
  defp holds_pages?(%{manifest: manifest}) when is_map(manifest) do
    case Compendium.tincture_declaration(manifest) do
      {:ok, declaration} -> not Prima.Manifest.Tincture.canvas?(declaration)
      {:error, _refused} -> false
    end
  end

  defp holds_pages?(_no_manifest), do: false

  # Whether `path` is the chrome declaration a canvas's block names.
  defp chrome?(%{manifest: manifest}, path) when is_map(manifest) do
    match?({:ok, %{desktop: %{chrome: ^path}}}, Compendium.tincture_declaration(manifest))
  end

  defp chrome?(_no_manifest, _path), do: false

  defp headers(conn, cache) do
    conn
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header("cache-control", cache_control(cache))
    |> put_resp_header("access-control-allow-origin", "*")
    # Framed by the shell on this same origin; the document's own
    # `frame-ancestors` says the same to browsers that read it.
    |> put_resp_header("x-frame-options", "SAMEORIGIN")
  end

  defp cache_control({visibility, seconds})
       when visibility in [:public, :private] and is_integer(seconds) and seconds > 0,
       do: "#{visibility}, max-age=#{seconds}"

  defp cache_control(:revalidate), do: "no-cache"

  # A page of the version, its files served under `files`: the policy
  # under a fresh nonce, and — for the entry — the `<base>` and the SDK
  # under that nonce. A page with no `<head>` is served without them.
  defp document(conn, ctx, tincture, file, files, base) do
    case Arca.get(Sanctum.Context.actor(ctx), tincture.segments ++ file) do
      {:ok, content} ->
        nonce = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
        content = if base, do: Compendium.tincture_head_tags(content, base, nonce), else: content

        conn
        |> put_resp_header("content-security-policy", csp(conn, tincture.manifest, nonce, files))
        |> send_body("text/html", content)

      {:error, _} ->
        not_found(conn)
    end
  end

  defp read_and_send(conn, ctx, tincture, file, type) do
    case Arca.get(Sanctum.Context.actor(ctx), tincture.segments ++ file) do
      {:ok, content} -> send_body(conn, type, content)
      {:error, _} -> not_found(conn)
    end
  end

  # Text, scripts, JSON and WebAssembly are compressed for a client that
  # accepts it; the response varies on that either way.
  # The body is a tincture version's immutable file, served under its own
  # content type, the derived CSP and the sandbox directive; nothing in it
  # is echoed from the request, so Sobelow's send_resp finding does not
  # apply here.
  # sobelow_skip ["XSS.SendResp"]
  defp send_body(conn, type, content) do
    conn =
      conn
      |> put_resp_header("content-type", content_type(type))
      |> put_resp_header("vary", "accept-encoding")

    if byte_size(content) <= @compress_limit and accepts_gzip?(conn) do
      conn
      |> put_resp_header("content-encoding", "gzip")
      |> send_resp(200, :zlib.gzip(content))
    else
      send_resp(conn, 200, content)
    end
  end

  defp compressible?(type),
    do:
      type in @compressible_types or
        Enum.any?(@compressible_prefixes, &String.starts_with?(type, &1))

  # A textual type names its charset; WebAssembly and binary types do not,
  # since a parameter a browser does not expect can refuse the response.
  defp content_type(type) do
    if String.starts_with?(type, "text/") or
         type in ~w(application/json image/svg+xml model/gltf+json),
       do: type <> "; charset=utf-8",
       else: type
  end

  defp accepts_gzip?(conn) do
    conn
    |> get_req_header("accept-encoding")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.any?(fn coding ->
      case coding |> String.trim() |> String.split(";") do
        ["gzip" | params] -> not Enum.any?(params, &(String.trim(&1) in ["q=0", "q=0.0"]))
        _ -> false
      end
    end)
  end

  # Every miss answers the same JSON refusal, so a reserved file, an unsafe
  # path, a type the rules do not serve and an absent one read alike. The
  # file's headers were set before the read and describe the file, not the
  # refusal: they go, and the JSON body names its own type.
  defp not_found(conn) do
    conn
    |> delete_resp_header("content-type")
    |> delete_resp_header("cache-control")
    |> delete_resp_header("content-encoding")
    |> delete_resp_header("vary")
    |> CyfrWeb.ApiError.send(404, :not_found, nil)
  end

  defp entry_dir(entry) do
    case Path.dirname(entry) do
      "." -> ""
      dir -> dir <> "/"
    end
  end
end
