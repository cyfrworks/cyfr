# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Sanitizer do
  @moduledoc """
  Sanitization utilities for sensitive data.

  Recursively traverses maps and lists, redacting any values whose
  keys match known sensitive patterns (passwords, tokens, API keys, etc.).
  A second layer recognises a credential by its value, whatever key it is
  under: every string, at any depth, has each credential of a shape the
  platform issues (`Prima.CredentialShape`) replaced, whole or embedded in
  longer text.

  Used by the call log and any other context where user input
  may contain secrets that should not be persisted.
  """

  # The `*_key` family is enumerated rather than matched by suffix, for the
  # same reason `code` is exact-matched below: a `_key` rule would redact
  # `sort_key`, `cache_key`, `partition_key` and `idempotency_key`, which are
  # the values you most want to read when one of those goes wrong. The
  # crypto names are listed whole: `keyring` and `crypto_keyring` name the
  # boot config the entire at-rest scheme hangs on, and `master_key`,
  # `encryption_key`, `hmac_key`, `derived_key` and `key_material` are the
  # material itself.
  #
  # `terminal_input` is what a person types into a program's terminal
  # (`PrismWeb.TerminalComponent`): a pasted code or a password, whatever
  # the program asks. `terminal_args` are the words a person types after a
  # program's command to start it (`programs.open`), which can be such a
  # password too; the name is the open action's own, so listing it hides
  # no other `args`.
  #
  # `browser_input` is what a person types and clicks into the window of
  # Aqua's browser they watch (`PrismWeb.ShellLive.BrowserLive`), which
  # may be a password a site asks for.
  #
  # `confirmation_id` and `confirmationId` are a pending confirmation's
  # secret, which only the asking client holds, under the names it travels
  # by: a context's `confirmation_id` and the MCP request metadata key
  # `cyfr/confirmationId`. Both spellings are listed because Phoenix's
  # `:filter_parameters` matches case-sensitive substrings.
  #
  # `recovery_code` is a person's recovery code (`Prima.RecoveryCode`), the
  # one line that restores them: as a two-word pattern it covers
  # `recovery_code`, `recoveryCode` and `recovery-code` under any longer
  # key, while `error_code` and `recovery_phase` stay readable.
  @sensitive_keys ~w(
    password secret token api_key apikey access_token refresh_token
    private_key secret_key auth bearer credential credentials
    passwd pwd api-key x-api-key authorization session_token
    session_id registry_token cosign_key signing_key jwt client_secret
    device_code stripe basic_auth cookie signature code_verifier
    proof ticket confirmation_id confirmationId recovery_code
    keyring crypto_keyring master_key encryption_key hmac_key
    derived_key key_material keystore passphrase terminal_input terminal_args
    browser_input
  )

  # Match code, state, key, fields, invitation_url, browser_url and
  # fragment only as whole keys after stripping separators. These can carry
  # credentials — `fields` is a vault entry's material, name → value,
  # whatever the names are; `invitation_url` and `browser_url` are an
  # invitation's links, whose fragment is the bearer invitation; and
  # `fragment` is a sign-in carry's URL fragment as a page
  # hands it to its LiveView or posts it (a carry, a challenge, an
  # assertion). Longer names such as error_code, keyboard,
  # connection_state, field_names and fragment_id, and a plain `url`, must
  # remain readable.
  @exact_sensitive_keys ~w(code state key fields invitation_url browser_url fragment)
  @exact_sensitive_normalized Enum.map(@exact_sensitive_keys, &String.replace(&1, ["-", "_"], ""))

  # Compared against the key as written, separators and all. `_t` and
  # `_session` are the tincture credential query params
  # (`Sanctum.TinctureAuth.sensitive_query_keys/0`, pinned to this roster by
  # test): the plug scrubs them from `conn.query_string`, but the same names
  # arrive again as decoded params, where it cannot reach them. They stay
  # here rather than in the list above because their bare spellings are not
  # credentials — `session` is usually a session object worth reading in an
  # error, and `t` is a short name for anything.
  @exact_raw_sensitive_keys ~w(_t _session)

  # Under the whole key `state`, the words CYFR's own answers say how a
  # thing stands in: a workspace thread, a card's job, a file of Aqua's
  # tree, a confirmation, a question, an invitation, a chat's person. One
  # of them is no credential, being public, so it stays readable; any
  # other value under `state` may be a sign-in's single-use one, and is
  # redacted. The list is exactly the words the answers' `state`s hold
  # (`Sanctum.Gate.CallLogTest` compares the two): a new one joins it, and
  # no other word does.
  @state_words ~w(
    open needs_you done stopped error asked failed uncertain
    bundled bundled_modified user
    pending confirmed consumed cancelled voided expired
    allowed denied left
    redeemed revoked
    added invited removed
  ) ++ ["at work"]

  @placeholder "[REDACTED]"

  @camel_case_boundary ~r/([a-z0-9])([A-Z])/
  @token_separator ~r/[^a-z0-9]+/

  # Prepare the fixed vocabulary once; runtime work scales with actual keys,
  # including the metadata of every file transition recorded by the audit trail.
  @sensitive_matchers Enum.map(@sensitive_keys, fn pattern ->
                        tokens =
                          pattern
                          |> String.replace(@camel_case_boundary, "\\1 \\2")
                          |> String.downcase()
                          |> String.split(@token_separator, trim: true)

                        case tokens do
                          [single] ->
                            {:token, single}

                          _ ->
                            {:substring,
                             String.downcase(pattern) |> String.replace(["-", "_"], "")}
                        end
                      end)

  @doc """
  The redaction vocabulary as Phoenix's `:filter_parameters` consumes it.

  Set into `config :phoenix, :filter_parameters` at boot by
  `Cyfr.Application`, so inbound request-param logging redacts by the same
  roster as everything else. Phoenix matches by substring, which
  over-covers relative to `sensitive_key?/1`'s token matching — the safe
  direction for a log.
  """
  @spec filter_parameters() :: [String.t()]
  def filter_parameters,
    do: @sensitive_keys ++ @exact_sensitive_keys ++ @exact_raw_sensitive_keys

  @doc "What a redacted value is replaced with: `\"[REDACTED]\"`."
  @spec placeholder() :: String.t()
  def placeholder, do: @placeholder

  @doc "The words a `state` is kept for (`sanitize/1`), any other being replaced."
  @spec state_words() :: [String.t()]
  def state_words, do: @state_words

  @doc """
  Sanitize data by redacting values under sensitive keys, and credentials
  by their shape wherever they appear.

  Recursively traverses maps and lists. Keys matching known sensitive
  patterns are replaced with `"[REDACTED]"`, and so is each credential of
  a `Prima.CredentialShape` shape inside any string value. A `state` that is
  one of the words CYFR says how a thing stands in is kept; any other is
  replaced, as a sign-in's `state` is a secret.

  ## Examples

      iex> Prima.Sanitizer.sanitize(%{"password" => "s3cret", "name" => "test"})
      %{"password" => "[REDACTED]", "name" => "test"}

      iex> Prima.Sanitizer.sanitize(%{"nested" => %{"api_key" => "abc123"}})
      %{"nested" => %{"api_key" => "[REDACTED]"}}

      iex> Prima.Sanitizer.sanitize(%{"workspace" => %{"state" => "open"}, "state" => "kT3xq"})
      %{"workspace" => %{"state" => "open"}, "state" => "[REDACTED]"}

      iex> Prima.Sanitizer.sanitize(%{"note" => "use whsec_" <> String.duplicate("x", 32) <> " here"})
      %{"note" => "use [REDACTED] here"}
  """
  @spec sanitize(term()) :: term()
  # Structs are traversed field-by-field and rebuilt, so one carrying a
  # sensitive field (a session token, a credential) is redacted like any other
  # map rather than passing through whole. Calendar and URI value structs
  # declare no sensitive field names, so they round-trip unchanged.
  def sanitize(%mod{} = data) do
    data
    |> Map.from_struct()
    |> sanitize()
    |> then(&struct(mod, &1))
  end

  def sanitize(data) when is_map(data),
    do: Map.new(data, fn {key, value} -> {key, sanitized(key, value)} end)

  # A list may be improper, as iodata is (`["<p>" | "text"]`): its tail is
  # sanitized as any other value, so no shape raises.
  def sanitize([head | tail]), do: [sanitize(head) | sanitize_tail(tail)]
  def sanitize([]), do: []

  # Check two-tuples as key/value pairs before traversing general tuples.
  # This redacts credential headers such as {"authorization", "Bearer ..."}.
  # Structs are handled by the preceding clause.
  def sanitize({key, value}) when is_binary(key) or is_atom(key),
    do: {key, sanitized(key, value)}

  def sanitize(data) when is_tuple(data) do
    data
    |> Tuple.to_list()
    |> Enum.map(&sanitize/1)
    |> List.to_tuple()
  end

  # Keys are left as they are: only values are rewritten, so two keys can
  # never collapse into one.
  def sanitize(data) when is_binary(data), do: Prima.CredentialShape.redact(data, @placeholder)

  def sanitize(data), do: data

  defp sanitized(key, value) when key in ["state", :state] and value in @state_words, do: value

  defp sanitized(key, value),
    do: if(sensitive_key?(key), do: @placeholder, else: sanitize(value))

  defp sanitize_tail([head | tail]), do: [sanitize(head) | sanitize_tail(tail)]
  defp sanitize_tail(tail), do: sanitize(tail)

  @doc """
  Check if a key matches a known sensitive pattern.

  Single-word patterns (`auth`, `token`, `secret`) match whole tokens.
  Multi-word patterns (`api_key`, `access_token`) match substrings after
  separator removal, including `apiKey` and `x-api-key`.

  A third rule covers keys sensitive only in full: `code` is an OAuth
  authorization code, but `error_code` and `code_challenge` are not secrets.
  """
  @spec sensitive_key?(term()) :: boolean()
  def sensitive_key?(key) when is_binary(key) do
    tokens = tokenize(key)
    lowercase = String.downcase(key)
    normalized = String.replace(lowercase, ["-", "_"], "")

    lowercase in @exact_raw_sensitive_keys or
      normalized in @exact_sensitive_normalized or
      Enum.any?(@sensitive_matchers, fn
        {:token, single} -> single in tokens
        {:substring, pattern} -> String.contains?(normalized, pattern)
      end)
  end

  def sensitive_key?(key) when is_atom(key) do
    sensitive_key?(Atom.to_string(key))
  end

  def sensitive_key?(_), do: false

  # Split a key into lowercased alphanumeric tokens, breaking on separators
  # (`_`, `-`, `.`, space, …) AND camelCase boundaries so `apiKey` → ["api","key"].
  defp tokenize(string) do
    string
    |> String.replace(@camel_case_boundary, "\\1 \\2")
    |> String.downcase()
    |> String.split(@token_separator, trim: true)
  end

  @foreign_max 2_048
  # A control character but a tab and a line break: C0, DEL and C1.
  @control ~r/[\x{0}-\x{8}\x{B}-\x{1F}\x{7F}-\x{9F}]/u

  @doc """
  Another party's words as CYFR passes them on to a person's page and the
  logs, the one treatment for every such word (a program's, a provider's,
  a registry's): masked first, control characters out, then held to `max`
  bytes (default #{@foreign_max}), cut between two characters with the
  cut's mark, `…`, inside the bound. Masking first leaves no credential
  the cut split unmasked. A page draws the result as text in an element
  of its own after CYFR's sentence (`Prima.Refusal.words/1`).

  Masked, each replaced by `#{@placeholder}`:

    * a credential of a shape CYFR issues (`sanitize/1`);
    * the value of an `Authorization`, `Proxy-Authorization`, `Cookie` or
      `Set-Cookie` header, whatever the case and spacing of its name, to
      the end of its unit: its line and each line after it that begins
      with a space or a tab, the header's fold;
    * the word after a `Bearer` or `Basic` word, whatever it is, on its
      line or across a fold, so "Basic authentication" loses its second
      word: the price of a rule that misses no token;
    * a URL's userinfo (`https://[REDACTED]@host`) and each value of its
      query, a URL running to white space, a double quote or an angle
      bracket.

  Each control character but a tab and a line break (C0, DEL and C1, a
  carriage return among them) is then a space, so no escape sequence
  reaches a page or a terminal; the page's element of their own keeps a
  line of theirs from passing as CYFR's. A vendor's own key standing bare in the prose has no shape
  CYFR knows, and passes on as written.
  """
  @spec foreign(String.t(), pos_integer()) :: String.t()
  def foreign(text, max \\ @foreign_max) when is_binary(text) and is_integer(max) and max > 0 do
    text
    |> String.replace_invalid()
    |> sanitize()
    |> carriers_masked()
    |> then(&Regex.replace(@control, &1, " "))
    |> held(max)
  end

  @redacted @placeholder
  # A named header and its value to the end of its unit: its line and each
  # line after it that begins with a space or a tab, the header's fold.
  @header ~r/(\b(?:(?:proxy-)?authorization|set-cookie|cookie)[ \t]*:)(?:[^\r\n]|\r?\n[ \t])+/i
  # The word after a scheme word, on its line or across a fold.
  @scheme ~r/\b(bearer|basic)((?:[ \t]*\r?\n)?[ \t]+)\S+/i
  @url ~r/\b[a-z][a-z0-9+.\-]*:\/\/[^\s"<>]+/i
  @userinfo ~r/\A([^:]+:\/\/)[^\/?#]*@/
  @query_value ~r/((?:\A|&)[^=&#]*=)[^&#]+/

  # The carriers of a credential `foreign/2` names, in its order: a header's
  # value first, so a scheme word inside one is masked with it.
  defp carriers_masked(text) do
    text
    |> then(&Regex.replace(@header, &1, "\\1 " <> @redacted))
    |> then(&Regex.replace(@scheme, &1, "\\1\\2" <> @redacted))
    |> then(&Regex.replace(@url, &1, fn url -> url_masked(url) end))
  end

  defp url_masked(url) do
    case :binary.split(Regex.replace(@userinfo, url, "\\1" <> @redacted <> "@"), "?") do
      [base, query] -> base <> "?" <> Regex.replace(@query_value, query, "\\1" <> @redacted)
      [base] -> base
    end
  end

  @cut "…"

  defp held(text, max) when byte_size(text) <= max, do: text
  defp held(text, max), do: whole(binary_part(text, 0, max - byte_size(@cut))) <> @cut

  defp whole(cut) do
    if String.valid?(cut), do: cut, else: whole(binary_part(cut, 0, byte_size(cut) - 1))
  end
end
