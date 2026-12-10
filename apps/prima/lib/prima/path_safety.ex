# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.PathSafety do
  @moduledoc """
  Canonical path-safety denylist for storage paths.

  Single source of truth shared by `Arca.Storage.validate_path!/1`
  (raising, segment-list contract) and the guest storage boundary,
  `Opus.GuestStorage` (tuple-returning, string contract).

  It refuses:

    * literal `..` and `.` segments (and their URI-encoded spellings,
      multi-layer included — `%2e%2e`, `%252e...`)
    * empty segments (`""` is not a name; on the segment-list contract it
      is refused rather than silently collapsed, because a filesystem
      join collapses it where an object key keeps it, so the two storage
      adapters would name different objects for one path)
    * null bytes
    * absolute paths (leading `/`)
    * backslashes (Windows separators that sidestep `/`-based checks)
    * over-long names and trees: a segment past 240 bytes (POSIX
      NAME_MAX is 255; the margin covers the Local adapter's `.tmp.<n>`
      rename suffix), more than 32 segments, or a joined path past
      1024 bytes — one ceiling for both adapters, so a path S3 would
      store cannot be one Local `:enametoolong`s on

  No unicode normalization happens here — this module validates, it never
  transforms, and the layer stores exactly the bytes it is given. The one
  ingress of user-chosen names (`Aqua.Attachments.safe_filename/1`)
  NFC-normalizes before the bytes get here.
  """

  @max_segment_bytes 240
  @max_depth 32
  @max_path_bytes 1024

  @doc "The most bytes one segment of a storage path holds."
  @spec max_segment_bytes() :: pos_integer()
  def max_segment_bytes, do: @max_segment_bytes

  @doc "The most segments a storage path holds."
  @spec max_depth() :: pos_integer()
  def max_depth, do: @max_depth

  @doc "The most bytes a storage path holds, its segments joined by `/`."
  @spec max_path_bytes() :: pos_integer()
  def max_path_bytes, do: @max_path_bytes

  @doc """
  Validate a list of path segments. Raises `ArgumentError` on the first
  unsafe segment. Returns `:ok`.
  """
  @spec validate_segments!([String.t()]) :: :ok
  def validate_segments!(segments) when is_list(segments) do
    case validate_segments(segments) do
      :ok -> :ok
      {:error, {_reason, message}} -> raise ArgumentError, message
    end
  end

  @doc """
  Validate a list of path segments. Returns `:ok` or
  `{:error, {reason, message}}` — the same denylist as
  `validate_segments!/1`, for callers whose contract answers rather than
  raises (`Arca.exists?/2`). `reason` is the typed refusal (see
  `t:refusal/0`); a caller branches on it, never on the message's wording.
  """
  @spec validate_segments([String.t()]) :: :ok | {:error, {refusal(), String.t()}}
  def validate_segments(segments) when is_list(segments) do
    with :ok <- check_shape(segments) do
      Enum.reduce_while(segments, :ok, fn segment, :ok ->
        case check_segment(segment) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  @typedoc """
  Structured reasons for path refusals. Callers branch on these atoms
  and render the accompanying message for display.
  """
  @type refusal ::
          :empty_segment
          | :dot_segment
          | :null_bytes
          | :backslash
          | :absolute_path
          | :encoded_dots
          | :segment_too_long
          | :too_deep
          | :too_long
          | :non_string_segment

  @doc """
  Validate a relative, slash-separated path string.

  Returns `:ok` or `{:error, {reason, message}}`.
  """
  @spec validate_relative_path(String.t()) :: :ok | {:error, {refusal(), String.t()}}
  def validate_relative_path(path) when is_binary(path) do
    if String.starts_with?(path, "/") do
      {:error, {:absolute_path, "Absolute paths are not allowed."}}
    else
      path
      |> String.split("/")
      |> Enum.reject(&(&1 == ""))
      |> validate_segments()
    end
  end

  # The length/depth ceilings, checked once per path rather than per
  # segment. Non-binary members don't count bytes here — check_segment/1
  # refuses them with its own message.
  defp check_shape(segments) do
    total =
      Enum.reduce(segments, 0, fn
        segment, acc when is_binary(segment) -> acc + byte_size(segment)
        _segment, acc -> acc
      end) + max(length(segments) - 1, 0)

    cond do
      length(segments) > @max_depth ->
        {:error, {:too_deep, "Path rejected: more than #{@max_depth} segments"}}

      total > @max_path_bytes ->
        {:error, {:too_long, "Path rejected: longer than #{@max_path_bytes} bytes"}}

      true ->
        :ok
    end
  end

  defp check_segment(segment) when is_binary(segment) do
    decoded = fully_decode(segment)

    cond do
      segment == "" ->
        {:error, {:empty_segment, "Path rejected: empty segments are not allowed"}}

      segment in [".", ".."] ->
        {:error,
         {:dot_segment, "Path traversal rejected: segment #{inspect(segment)} is not allowed"}}

      String.contains?(segment, <<0>>) ->
        {:error, {:null_bytes, "Path traversal rejected: null bytes are not allowed"}}

      String.contains?(segment, "\\") ->
        {:error, {:backslash, "Path traversal rejected: backslashes are not allowed"}}

      String.starts_with?(segment, "/") ->
        {:error, {:absolute_path, "Path traversal rejected: absolute segments are not allowed"}}

      decoded in [".", ".."] or decoded =~ ~r/(^|[\/\\])\.\.($|[\/\\])/ ->
        {:error, {:encoded_dots, "Path traversal rejected: encoded dot segments are not allowed"}}

      byte_size(segment) > @max_segment_bytes ->
        {:error,
         {:segment_too_long, "Path rejected: segment longer than #{@max_segment_bytes} bytes"}}

      true ->
        :ok
    end
  end

  defp check_segment(_other) do
    {:error, {:non_string_segment, "Path traversal rejected: non-string segment"}}
  end

  # Decode URI-encoded segments until output stabilizes, catching multi-layer encoding.
  defp fully_decode(segment) do
    decoded = URI.decode(segment)
    if decoded == segment, do: segment, else: fully_decode(decoded)
  rescue
    # Malformed percent-encoding — treat the raw value as final.
    ArgumentError -> segment
  end
end
