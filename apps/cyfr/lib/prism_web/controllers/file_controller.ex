# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.FileController do
  @moduledoc """
  The bytes of one of the athanor's files, for the person browsing them:
  `GET /a/:athanor/files/download/*path`, where the path is the console's
  (`data/reports/q3.csv`).

  The session cookie names the person, who is established before the
  URL's athanor is resolved: a visitor with no standing session is sent
  to sign in whether the athanor exists or not, so the route tells an
  outsider nothing of which athanors exist. The athanor is then focused
  the way a LiveView mount focuses it (so anyone but its person gets the 404 a
  missing athanor gets); the
  path is resolved by `Arca.Files.locate/2`, so only a shown folder can
  be named and the server's own storage has no address. What comes back
  is a download with a content type from a short allowlist (anything
  else is `application/octet-stream`), `nosniff`, and no caching.

  `GET /a/:athanor/scrolls/download/:pack` is one pack as the archive it
  would be brought in by, a `.tar.gz` without CYFR's record of it
  (`Compendium.download_pack/2`), under the same session and focus.
  """

  use PrismWeb, :controller

  alias Sanctum.Tenancy.Athanors

  # Types a browser may render inline safely; everything else downloads as
  # opaque bytes. Never text/html or image/svg+xml — both run script.
  @inline_types ~w(image/png image/jpeg image/gif image/webp application/pdf text/plain text/csv text/markdown application/json)

  def show(conn, %{"athanor" => route, "path" => segments}) when is_list(segments) do
    with {:ok, person} <- authenticate(conn, nil),
         {:ok, athanor} <- Athanors.by_route_slug(person.instance, route),
         {:ok, ctx} <- authenticate(conn, athanor.id),
         {:ok, physical} <- located(ctx, Enum.join(segments, "/")) do
      serve(conn, ctx, physical, List.last(segments))
    else
      :sign_in -> redirect(conn, to: PrismWeb.AuthHelpers.sign_in_path())
      :unavailable -> send_resp(conn, 503, "Try again shortly")
      _ -> send_resp(conn, 404, "Not found")
    end
  end

  def show(conn, _params), do: send_resp(conn, 404, "Not found")

  def pack(conn, %{"athanor" => route, "pack" => pack}) when is_binary(pack) do
    with {:ok, person} <- authenticate(conn, nil),
         {:ok, athanor} <- Athanors.by_route_slug(person.instance, route),
         {:ok, ctx} <- authenticate(conn, athanor.id),
         {:ok, %{filename: filename, stream: stream}} <- packed(ctx, pack) do
      conn
      |> put_resp_header("content-type", "application/gzip")
      |> put_resp_header("content-disposition", disposition(filename))
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("cache-control", "private, no-store")
      |> send_chunked(200)
      |> stream_pack(stream)
    else
      :sign_in -> redirect(conn, to: PrismWeb.AuthHelpers.sign_in_path())
      :unavailable -> send_resp(conn, 503, "Try again shortly")
      _ -> send_resp(conn, 404, "Not found")
    end
  end

  def pack(conn, _params), do: send_resp(conn, 404, "Not found")

  # The archive goes out as it is made, one compressed file at a time; a
  # browser that goes away ends it.
  defp stream_pack(conn, stream) do
    Enum.reduce_while(stream, conn, fn data, conn ->
      case chunk(conn, data) do
        {:ok, conn} -> {:cont, conn}
        {:error, _closed} -> {:halt, conn}
      end
    end)
  end

  defp packed(ctx, pack) do
    case Compendium.download_pack(ctx, pack) do
      {:ok, archive} -> {:ok, archive}
      {:error, _} -> :not_found
    end
  end

  # A session refusal is rendered by its disposition; a path the tree does
  # not show is simply not found, whatever the reason.
  defp authenticate(conn, athanor_id) do
    case CyfrWeb.ContextGuard.authenticate(conn, athanor_id) do
      {:ok, ctx} -> {:ok, ctx}
      {:error, refusal} -> PrismWeb.AuthHelpers.disposition(refusal)
    end
  end

  defp located(ctx, path) do
    case Arca.Files.locate(Sanctum.Context.actor(ctx), path) do
      {:ok, physical, _tier} -> {:ok, physical}
      {:error, _} -> :not_found
    end
  end

  # A file that is not there answers a plain 404, without the download's
  # headers: a browser reads an error that names an attachment as a broken
  # response, and shows the server as unreachable.
  defp serve(conn, ctx, physical, name) do
    download =
      conn
      |> put_resp_header("content-type", serve_type(name))
      |> put_resp_header("content-disposition", disposition(name))
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("cache-control", "private, no-store")

    case Arca.serve_to_conn(download, Sanctum.Context.actor(ctx), physical) do
      {:ok, %Plug.Conn{} = served} -> served
      _ -> send_resp(conn, 404, "Not found")
    end
  end

  defp serve_type(name) do
    type = MIME.from_path(name)
    if type in @inline_types, do: type, else: Prima.MediaType.binary()
  end

  defp disposition(name) do
    safe = name |> Aqua.strip_attachment_name() |> String.replace(~r/["\\]/, "")

    if safe == name do
      ~s(attachment; filename="#{safe}")
    else
      encoded = URI.encode(name, &URI.char_unreserved?/1)
      ~s(attachment; filename="#{safe}"; filename*=UTF-8''#{encoded})
    end
  end
end
