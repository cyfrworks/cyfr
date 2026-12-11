# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Regenerates the signed and sealed values of the wire vectors from their
# plaintexts, after a change to what an assignment's authority carries or
# to a host call's plaintext:
#
#   * every assignment token in tests/fixtures/worker_auth.json,
#     host_api.json, worker_api.json and runner_control.json whose
#     authority carries a member named on the command line, one
#     Prima.Authority.to_wire/1 no longer writes, at its top or in one of
#     its edges: that member dropped from its payload's text wherever the
#     authority holds it (a member no authority ever carried, which a
#     refused vector names on purpose, is left as it stands), every
#     malformation the
#     token carries kept (a padded payload, a character outside the
#     alphabet before the change, a last character carrying bits past its
#     bytes), and its MAC signed again with worker_auth.json's
#     keys.assign_hex (Prima.Assignment.sign/2) where the old MAC was that
#     key's, kept as it stands where it was not;
#   * worker_auth.json's `assignment` (its payload text and MAC) and every
#     assignment read's payload, as the tokens now read;
#   * every host call of host_api.json: its body sealed and its header
#     signed, and its answer sealed, under the attempt keys its fields
#     derive from keys.root_hex, with its own fixed IVs, wherever the
#     stored value no longer seals the vector's plaintext;
#   * every WorkerAPI request header of worker_api.json, signed with the
#     dispatch key of worker_auth.json (keys.dispatch_hex), wherever it no
#     longer names its body.
#
# Every rewrite is an exact text replacement, so the files keep their
# layout. It prints what it changed; a second run changes nothing.
#
# Run from the worktree root, naming the authority members that go, or
# none to re-seal only:
#
#   mix run --no-start scripts/reseal-assignment-vectors.exs [member ...]

defmodule ResealAssignmentVectors do
  @fixtures "tests/fixtures"
  @files ~w(worker_auth.json host_api.json worker_api.json runner_control.json)
  @token ~r/[A-Za-z0-9_\-+\/=]{20,}(?:\.[A-Za-z0-9_\-+\/=]+)?/
  @alphabet ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
  @call_fields ~w(athanor_id execution_id attempt fence generation service boot runner member ts nonce)a
  @request_fields ~w(service boot ts nonce)a

  def run do
    auth = @fixtures |> Path.join("worker_auth.json") |> File.read!() |> Jason.decode!()
    assign_key = hex!(auth["keys"]["assign_hex"])
    written = Prima.Authority.zero() |> Prima.Authority.to_wire() |> Map.keys()
    gone = System.argv()

    case gone -- (gone -- written) do
      [] -> :ok
      kept -> raise "Prima.Authority.to_wire/1 still writes #{inspect(kept)}"
    end

    texts = Map.new(@files, &{&1, File.read!(Path.join(@fixtures, &1))})

    rewrites =
      texts
      |> Map.values()
      |> Enum.flat_map(&(@token |> Regex.scan(&1) |> List.flatten()))
      |> Enum.uniq()
      |> Enum.flat_map(&rewrite(&1, gone, assign_key))
      # A token without its MAC is the start of the one with it: the longer
      # is rewritten first, so its MAC is signed again where it is.
      |> Enum.sort_by(&(-byte_size(elem(&1.token, 0))))

    texts =
      Map.new(texts, fn {file, text} -> {file, Enum.reduce(rewrites, text, &apply_rewrite/2)} end)

    texts = Map.update!(texts, "worker_auth.json", &drop_read_members(&1, rewrites))
    texts = Map.update!(texts, "host_api.json", &reseal_calls/1)

    texts =
      Map.update!(
        texts,
        "worker_api.json",
        &resign_requests(&1, hex!(auth["keys"]["dispatch_hex"]))
      )

    for {file, text} <- texts, text != File.read!(Path.join(@fixtures, file)) do
      Jason.decode!(text)
      File.write!(Path.join(@fixtures, file), text)
      IO.puts("rewrote tests/fixtures/#{file}")
    end

    IO.puts("#{length(rewrites)} assignment tokens re-signed or rewritten")
  end

  # ---------------------------------------------------------------------------
  # Tokens
  # ---------------------------------------------------------------------------

  defp rewrite(token, gone, assign_key) do
    {payload64, mac64} =
      case String.split(token, ".", parts: 2) do
        [payload64, mac64] -> {payload64, mac64}
        [payload64] -> {payload64, nil}
      end

    with {:ok, bytes} <- lenient_decode(payload64),
         {:ok, start, object, authority} <- authority(bytes),
         [_ | _] = dropped <- authority |> named_members(gone) |> Enum.uniq() do
      new_object =
        Enum.reduce(dropped, object, fn {name, value}, text -> drop_member(text, name, value) end)

      after_object = start + byte_size(object)

      new_bytes =
        binary_part(bytes, 0, start) <>
          new_object <> binary_part(bytes, after_object, byte_size(bytes) - after_object)

      new64 = reencode(payload64, bytes, new_bytes)
      {:ok, ^new_bytes} = lenient_decode(new64)

      signed? = mac64 == encode64(:crypto.mac(:hmac, :sha256, assign_key, bytes))

      new_token =
        cond do
          signed? -> sign!(new64, mac64, assign_key)
          mac64 -> new64 <> "." <> mac64
          true -> new64
        end

      [
        %{
          token: {token, new_token},
          mac: {mac64, mac64 && new_token |> String.split(".") |> List.last()},
          payload: {bytes, new_bytes},
          dropped: dropped
        }
      ]
    else
      _ -> []
    end
  end

  # The token Prima signs for the payload `payload64` reads as: the
  # payload is canonical, so the token is that payload and its new MAC.
  defp sign!(payload64, placeholder_mac64, assign_key) do
    {:ok, assignment} = Prima.Assignment.read(payload64 <> "." <> placeholder_mac64)
    {:ok, token} = Prima.Assignment.sign(assignment, assign_key)
    [^payload64, _mac] = String.split(token, ".")
    token
  end

  # A payload's bytes, read past the malformations a vector carries on
  # purpose: padding, `+` and `/` for `-` and `_`, and a last character
  # carrying bits past its bytes.
  defp lenient_decode(payload64) do
    text =
      payload64
      |> String.trim_trailing("=")
      |> String.replace("+", "-")
      |> String.replace("/", "_")

    case Base.url_decode64(text, padding: false) do
      {:ok, bytes} ->
        {:ok, bytes}

      :error ->
        if extra_bits?(text),
          do: Base.url_decode64(clear_extra_bits(text), padding: false),
          else: :error
    end
  end

  # The authority object a payload names, by where its text starts.
  defp authority(bytes) do
    with {at, len} <- :binary.match(bytes, ~s("authority":{)),
         start = at + len - 1,
         {:ok, object} <- object_at(bytes, start),
         {:ok, %{} = authority} <- Jason.decode(object) do
      {:ok, start, object, authority}
    else
      _ -> :none
    end
  end

  defp object_at(bytes, start), do: scan(bytes, start, start, 0, false, false)

  defp scan(bytes, start, i, depth, string?, escaped?) when i < byte_size(bytes) do
    char = :binary.at(bytes, i)

    cond do
      string? and escaped? -> scan(bytes, start, i + 1, depth, true, false)
      string? and char == ?\\ -> scan(bytes, start, i + 1, depth, true, true)
      string? and char == ?" -> scan(bytes, start, i + 1, depth, false, false)
      string? -> scan(bytes, start, i + 1, depth, true, false)
      char == ?" -> scan(bytes, start, i + 1, depth, true, false)
      char == ?{ -> scan(bytes, start, i + 1, depth + 1, false, false)
      char == ?} and depth == 1 -> {:ok, binary_part(bytes, start, i - start + 1)}
      char == ?} -> scan(bytes, start, i + 1, depth - 1, false, false)
      true -> scan(bytes, start, i + 1, depth, false, false)
    end
  end

  defp scan(_bytes, _start, _i, _depth, _string?, _escaped?), do: :error

  # A member out of an object's canonical text, wherever it is written:
  # after a comma, first with a comma after it, or alone.
  defp drop_member(object, name, value) do
    member = Jason.encode!(name) <> ":" <> Jason.encode!(value)

    dropped =
      object
      |> String.replace("," <> member, "")
      |> String.replace(member <> ",", "")
      |> String.replace("{" <> member <> "}", "{}")

    if dropped == object, do: raise("#{member} is not spelled where it is held: #{object}")
    dropped
  end

  # Every member of `gone`, by its name and value, wherever `term` holds
  # one: the authority's own and its edges'.
  defp named_members(%{} = map, gone) do
    Enum.flat_map(map, fn {key, value} ->
      if key in gone, do: [{key, value}], else: named_members(value, gone)
    end)
  end

  defp named_members(list, gone) when is_list(list),
    do: Enum.flat_map(list, &named_members(&1, gone))

  defp named_members(_value, _gone), do: []

  defp count(text, part), do: length(String.split(text, part)) - 1

  # The new payload's base64url, carrying the old token's malformations:
  # its padding, every character it spelled otherwise before the first
  # block the change reaches, and a last character carrying bits past its
  # bytes.
  defp reencode(old64, old_bytes, new_bytes) do
    padded? = String.ends_with?(old64, "=")
    base = Base.url_encode64(new_bytes, padding: padded?)
    kept = div(common_prefix(old_bytes, new_bytes), 3) * 4
    old_body = String.trim_trailing(old64, "=")

    unless old_body
           |> binary_part(kept, byte_size(old_body) - kept)
           |> to_charlist()
           |> Enum.all?(&(&1 in @alphabet)) do
      raise "a token spells a character outside the alphabet past the change: #{old64}"
    end

    base = binary_part(old64, 0, kept) <> binary_part(base, kept, byte_size(base) - kept)

    if extra_bits?(old_body) and not padded? do
      body = String.trim_trailing(base, "=")

      unless rem(byte_size(body), 4) in [2, 3],
        do: raise("no bits past the bytes to carry: #{old64}")

      last = :binary.last(body)
      index = Enum.find_index(@alphabet, &(&1 == last))
      binary_part(body, 0, byte_size(body) - 1) <> <<Enum.at(@alphabet, Bitwise.bor(index, 1))>>
    else
      base
    end
  end

  defp common_prefix(<<a, rest_a::binary>>, <<a, rest_b::binary>>),
    do: 1 + common_prefix(rest_a, rest_b)

  defp common_prefix(_a, _b), do: 0

  # Whether the last character of an unpadded base64url text sets bits its
  # bytes do not hold.
  defp extra_bits?(text) do
    case rem(byte_size(text), 4) do
      tail when tail in [2, 3] ->
        index = Enum.find_index(@alphabet, &(&1 == :binary.last(text)))
        index != nil and Bitwise.band(index, unused_mask(tail)) != 0

      _ ->
        false
    end
  end

  defp clear_extra_bits(text) do
    tail = rem(byte_size(text), 4)
    index = Enum.find_index(@alphabet, &(&1 == :binary.last(text)))
    cleared = Bitwise.band(index, Bitwise.bnot(unused_mask(tail)))
    binary_part(text, 0, byte_size(text) - 1) <> <<Enum.at(@alphabet, cleared)>>
  end

  defp unused_mask(2), do: 0b1111
  defp unused_mask(3), do: 0b11

  defp encode64(bytes), do: Base.url_encode64(bytes, padding: false)

  # A token, its MAC and its payload's JSON-escaped text, wherever a file
  # holds them.
  defp apply_rewrite(
         %{token: {old, new}, mac: {old_mac, new_mac}, payload: {bytes, new_bytes}},
         text
       ) do
    text = String.replace(text, old, new)
    text = if old_mac, do: String.replace(text, old_mac, new_mac), else: text

    if String.valid?(bytes),
      do: String.replace(text, escaped(bytes), escaped(new_bytes)),
      else: text
  end

  defp escaped(text),
    do: text |> Jason.encode!() |> binary_part(1, byte_size(Jason.encode!(text)) - 2)

  # A read's payload, as worker_auth.json writes it laid out: each dropped
  # member's line after the one before it.
  defp drop_read_members(text, rewrites) do
    rewrites
    |> Enum.flat_map(& &1.dropped)
    |> Enum.uniq()
    |> Enum.reduce(text, fn {name, value}, text ->
      Regex.replace(
        ~r/,\n[ ]*#{Regex.escape(Jason.encode!(name))}: #{Regex.escape(Jason.encode!(value))}(?=\n)/,
        text,
        ""
      )
    end)
  end

  # ---------------------------------------------------------------------------
  # Host calls and WorkerAPI requests
  # ---------------------------------------------------------------------------

  defp reseal_calls(text) do
    json = Jason.decode!(text)
    root = hex!(json["keys"]["root_hex"])

    json
    |> maps()
    |> Enum.filter(
      &(is_map_key(&1, "fields") and
          (is_map_key(&1, "body_iv_hex") or is_map_key(&1, "answer_iv_hex")))
    )
    |> Enum.reduce(text, fn call, text ->
      fields = Map.new(@call_fields, &{&1, Map.fetch!(call["fields"], Atom.to_string(&1))})
      {:ok, keys} = Prima.WorkerAuth.attempt_keys(root, fields)

      text =
        if call["body_iv_hex"] do
          {:ok, sealed} =
            Prima.WorkerAuth.seal_call(
              keys.seal,
              :body,
              fields,
              call["body"],
              hex!(call["body_iv_hex"])
            )

          {:ok, header} = Prima.WorkerAuth.host_call_header(keys.call, fields, sealed)

          text
          |> replace_stale(call["body_sealed"], sealed, "body of #{call["fields"]["nonce"]}")
          |> replace_stale(call["header"], header, "header of #{call["fields"]["nonce"]}")
        else
          text
        end

      if call["answer_iv_hex"] && call["answer"] do
        {:ok, sealed} =
          Prima.WorkerAuth.seal_call(
            keys.seal,
            :answer,
            fields,
            call["answer"],
            hex!(call["answer_iv_hex"])
          )

        replace_stale(text, call["answer_sealed"], sealed, "answer of #{call["fields"]["nonce"]}")
      else
        text
      end
    end)
  end

  defp resign_requests(text, dispatch_key) do
    text
    |> Jason.decode!()
    |> maps()
    |> Enum.filter(
      &(is_map_key(&1, "header") and is_map_key(&1, "body") and
          String.starts_with?(&1["header"], "v1 kind=request "))
    )
    |> Enum.reduce(text, fn request, text ->
      fields = Map.new(@request_fields, &{&1, Map.fetch!(request["fields"], Atom.to_string(&1))})
      {:ok, header} = Prima.WorkerAuth.request_header(dispatch_key, fields, request["body"])
      replace_stale(text, request["header"], header, "request #{request["fields"]["nonce"]}")
    end)
  end

  defp replace_stale(text, same, same, _what), do: text

  defp replace_stale(text, old, new, what) do
    1 = count(text, old)
    IO.puts("resealed the #{what}")
    String.replace(text, old, new)
  end

  defp maps(%{} = map), do: [map | map |> Map.values() |> Enum.flat_map(&maps/1)]
  defp maps(list) when is_list(list), do: Enum.flat_map(list, &maps/1)
  defp maps(_value), do: []

  defp hex!(hex), do: Base.decode16!(hex, case: :lower)
end

ResealAssignmentVectors.run()
