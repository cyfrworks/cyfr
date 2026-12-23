# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.LiveSerializer do
  @moduledoc """
  The console socket's one serializer (`CyfrWeb.Endpoint`'s `/live`):
  Phoenix's own for its 2.0 protocol, with every secret a person typed
  taken out of its event before the message leaves the socket's
  process (`CyfrWeb.TypedSecrets`, which owns what is marked, held and
  dropped), and the secret a page joins by (`page_secret`) replaced by its
  digest. The page is known by the digest, and joining as it takes the
  secret, so what a log, a trace or a crashed join's report says of it
  opens nothing.

  It runs on the raw frame, ahead of the page, its telemetry and its
  logger. It is the socket's only protocol, so a client cannot choose one
  that skips it. Phoenix decodes a large frame in a process the socket
  spawns for it and waits on (`:max_parse_heap_size`): what that frame
  carries is held for the socket all the same.
  """

  @behaviour Phoenix.Socket.Serializer

  alias CyfrWeb.LiveInstances
  alias CyfrWeb.TypedSecrets
  alias Phoenix.Socket.Message
  alias Phoenix.Socket.V2.JSONSerializer

  @impl true
  defdelegate fastlane!(broadcast), to: JSONSerializer

  @impl true
  defdelegate encode!(message), to: JSONSerializer

  @impl true
  def decode!(frame, opts), do: frame |> JSONSerializer.decode!(opts) |> kept()

  defp kept(
         %Message{
           event: "event",
           topic: topic,
           payload: %{"type" => "form", "value" => form} = payload
         } = message
       )
       when is_binary(form) do
    swap =
      if change?(payload),
        do: fn _value -> "" end,
        else: &TypedSecrets.hold(socket(), topic, &1)

    %{message | payload: %{payload | "value" => pairs(form, swap)}}
  end

  # What a hook of the page's own script pushes.
  defp kept(
         %Message{
           event: "event",
           topic: topic,
           payload: %{"type" => "hook", "value" => %{"typed_secret" => secrets} = value} = payload
         } = message
       ) do
    tokens =
      if is_map(secrets) do
        Map.new(secrets, fn
          {field, typed} when is_binary(typed) ->
            {field, TypedSecrets.hold(socket(), topic, :binary.copy(typed))}

          {field, _not_text} ->
            {field, ""}
        end)
      else
        %{}
      end

    %{message | payload: %{payload | "value" => %{value | "typed_secret" => tokens}}}
  end

  defp kept(
         %Message{
           event: "phx_join",
           payload: %{"params" => %{"page_secret" => secret} = params} = payload
         } = message
       ) do
    digest = if is_binary(secret), do: Base.encode64(:crypto.hash(:sha256, secret))
    %{message | payload: %{payload | "params" => %{params | "page_secret" => digest}}}
  end

  defp kept(message), do: message

  # The socket this frame came in on: the process that spawned this one when
  # that is a socket's, and this one otherwise.
  defp socket do
    case Process.info(self(), :parent) do
      {:parent, parent} when is_pid(parent) ->
        if LiveInstances.socket?(parent), do: parent, else: self()

      _none ->
        self()
    end
  end

  # What LiveView's client sends of a changed field names the field, and a
  # submit names none.
  defp change?(%{"meta" => %{"_target" => _field}}), do: true
  defp change?(_submit), do: false

  # Pair by pair, so every pair that is not marked goes on as it came. Text
  # that is no encoding decodes to itself.
  defp pairs(form, swap) do
    form
    |> String.split("&")
    |> Enum.map_join("&", fn pair ->
      case String.split(pair, "=", parts: 2) do
        [name, value] when value != "" ->
          if TypedSecrets.marked?(URI.decode_www_form(name)),
            do: name <> "=" <> swap.(URI.decode_www_form(value)),
            else: pair

        _no_value ->
          pair
      end
    end)
  end
end
