# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Refusal do
  @moduledoc """
  The closed refusal table: every reason a call can be refused for, the
  class it belongs to and the public sentence it reads as.

  A producer returns its own reason term; `classify/1` turns it into
  `%Prima.Refusal{class, reason, message}`, the normalized form every edge
  reads — the wire, the console, stored rows, bus payloads. The class is
  one of sixteen (`classes/0`) and decides status and code at each
  surface; the message is a sentence with no internal field name, no
  Elixir syntax and no `inspect/1` of a term.

  `confirmation_required` is a class of its own: the change stands and
  waits for the person's fresh confirmation, so it is no denial
  (`forbidden`).

  `stale` is a class of its own too: a change or a put named the revision
  it began on, and another landed first. Its reason, `{:stale, revision}`,
  carries the revision that stands now, which the wire hands back beside
  the class so the page reads again and edits over it.

  A refused action of Aqua's browser that met a box a page shows carries
  the box in its reason, `{:page_box, %{kind: kind, words: words}}`. The
  words are the page's content, as what `browser.read` answers is: they
  reach the model beside the sentence, in the outside frame, and are never
  part of the message, which is what every record, log and event holds.

  The authorization vocabulary is `Sanctum.Unauthorized`'s, which
  classifies its own reasons; `Sanctum.Refusals.classify/1` tries it first
  and comes here for everything else. A reason this table does not know —
  a Sanctum term included, since the contracts do not name Sanctum — is
  `internal`, reads "The outcome could not be confirmed." and is
  logged by its shape (`Prima.LoggerContext.unexpected/3`), never its
  value.

  A refusal's `stage` says where it was made. The gate's own refusals —
  of the plane, the caller's authorization, the arguments, the chain's
  authority, an unknown tool or action — are made before any handler
  runs and carry `:admission`; everything a handler or the call's own
  ending answers is `:execution`, the default. A surface that answers the
  two differently (a JSON-RPC error for an admission refusal, a failed
  tool result for an execution one) reads the stage, never the reason.

  A run that was admitted and broke is refused under its id
  (`execution_id`, nil on every other refusal), which finds its record.
  """

  @enforce_keys [:class, :reason, :message]
  defstruct [:class, :reason, :message, :execution_id, stage: :execution]

  @type class ::
          :unauthenticated
          | :forbidden
          | :confirmation_required
          | :setup_required
          | :invalid_argument
          | :not_found
          | :conflict
          | :stale
          | :rate_limited
          | :not_owner
          | :unavailable
          | :corrupt
          | :timeout
          | :cancelled
          | :uncertain
          | :internal

  @type stage :: :admission | :execution

  @type t :: %__MODULE__{
          class: class(),
          reason: term(),
          message: String.t(),
          execution_id: String.t() | nil,
          stage: stage()
        }

  @classes [
    :unauthenticated,
    :forbidden,
    :confirmation_required,
    :setup_required,
    :invalid_argument,
    :not_found,
    :conflict,
    :stale,
    :rate_limited,
    :not_owner,
    :unavailable,
    :corrupt,
    :timeout,
    :cancelled,
    :uncertain,
    :internal
  ]

  @unconfirmed "The outcome could not be confirmed."

  # A program's driver on another brain wire than this CYFR's
  # (`Opus.Brain`), and what brings the two to one release: CYFR's drivers
  # ship in the image of the part that runs programs, and `cyfr update`
  # brings CYFR to the newest release and pins that image to it.
  @old_wire "driver speaks an older brain wire than this CYFR."
  @old_wire_remedy "Run `cyfr update` on the machine CYFR runs on, which brings the part " <>
                     "that runs programs to this CYFR's release."
  @new_wire "driver speaks a newer brain wire than this CYFR, so this CYFR is the older."
  @new_wire_remedy "Run `cyfr update` on the machine CYFR runs on, which brings CYFR and " <>
                     "the part that runs programs to the newest release."

  # The consent signals' tags and shape, read from their owner rather
  # than spelled: this table, `is_consent_signal/2` and every surface that
  # keeps a signal typed through it recognise the same signals.
  require Prima.ConsentSignal
  require Prima.Manifest

  @signal_tags Prima.ConsentSignal.tags()

  @doc """
  Whether `{tag, payload}` is a consent signal (`Prima.ConsentSignal`):
  a tag of `signal_tags/0` with a map payload, and for
  `confirmation_required` a payload naming its confirmation's `id`.
  Usable in guards.
  """
  defguard is_consent_signal(tag, payload) when Prima.ConsentSignal.is_signal(tag, payload)

  # The class a guest error's `type` reads as on the worker wire.
  @guest_error_classes %{
    "invalid_request" => :invalid_argument,
    "tool_denied" => :forbidden,
    "action_denied" => :forbidden,
    "storage_path_denied" => :forbidden,
    "resource_limit" => :rate_limited,
    "storage_quota_exceeded" => :rate_limited,
    "storage_unavailable" => :unavailable,
    "not_found" => :not_found,
    "setup_required" => :setup_required,
    "timeout" => :timeout,
    "storage_error" => :internal,
    "encoding_error" => :internal,
    "dispatch_error" => :internal,
    # A credential's refusals, by the reason a host call's guest error
    # names (`credential_reasons/0`).
    "destination_mismatch" => :forbidden,
    "scope_not_attenuable" => :forbidden,
    "disclosure_refused" => :forbidden,
    "credential_holder" => :forbidden,
    "not_offered" => :forbidden,
    "owner_not_standing" => :forbidden,
    "provider_mismatch" => :invalid_argument,
    "credential_header_refused" => :invalid_argument,
    "endpoints_immutable" => :invalid_argument,
    "connection_not_granted" => :setup_required,
    "connection_cap" => :rate_limited,
    # An attached request's egress refusals, by the type a guest's own
    # fetch is refused with, and the rate and size it is charged against.
    "method_blocked" => :forbidden,
    "scheme_blocked" => :forbidden,
    "domain_blocked" => :forbidden,
    "private_ip_blocked" => :forbidden,
    "dns_error" => :unavailable,
    "rate_limited" => :rate_limited,
    "request_too_large" => :invalid_argument
  }

  # The credential refusals, each with its class and its fixed sentence:
  # the condition in words, never the entry, its value or its address.
  @credential %{
    destination_mismatch:
      {:forbidden, "The request goes outside the destination its credential is bound to."},
    scope_not_attenuable: {:forbidden, "This entry's scopes are granted whole or not at all."},
    disclosure_refused:
      {:forbidden, "This credential is attached by CYFR and never disclosed to a reagent."},
    not_offered: {:forbidden, "This key is not offered to you."},
    # A share whose owner does not stand: the recipient learns nothing of
    # another person's account, only that the key is not there for them.
    owner_not_standing: {:forbidden, "This key is not available."},
    provider_mismatch: {:invalid_argument, "The entry is for another provider."},
    credential_header_refused:
      {:invalid_argument, "A request that names a connection carries no credential header."},
    endpoints_immutable:
      {:invalid_argument, "An OAuth entry's endpoints are fixed when it is created."},
    connection_not_granted:
      {:setup_required,
       "This connection is none of your own vault entries the reagent can use; name one of " <>
         "them, or none."},
    connection_cap: {:rate_limited, "This share's request cap for today is reached."}
  }

  # A turn or a runner refused a transition the caller asked for: the
  # state moved on, and reading it again is what to do.
  @turn_conflicts [
    :superseded,
    :not_open,
    :not_running,
    :not_suspended,
    :recovery_exhausted,
    :held,
    :not_accepted,
    :not_paused,
    :already_finished,
    :steer_pending,
    :turn_over,
    :turn_exists,
    :stale,
    :brain_pinned,
    :not_proposed,
    :not_dispatched,
    :agent_moved,
    :no_pin
  ]

  # A run's own record refused the write it was handed — no fence, a lost
  # sequence race, or a transition its rows do not allow: an internal
  # fault of the writer, never something the caller can change.
  @turn_internal [:fence_required, :seq_conflict, :illegal_transition]

  @turn_not_found [
    :brain_not_found,
    :step_not_found,
    :thread_not_found,
    :turn_not_found
  ]

  # An execution barrier refused a child: the parent moved on.
  @barrier_conflicts [:hold_expired, :step_superseded, :parent_ended, :occurrence_not_claimed]

  # The MCP transport's own refusals of a request it could not read.
  @transport_invalid [
    :header_mismatch,
    :unsupported_protocol_version,
    :parse_error,
    :invalid_request
  ]

  # How the server is reached: the boot's and the access engine's refusals
  # that carry nothing but their code.
  @access %{
    access_missing:
      {:setup_required,
       "CYFR_BROWSER is not set in .env, so CYFR's first run is not finished. Nothing " <>
         "started. Run `cyfr up` to finish it."},
    access_link_missing:
      {:setup_required,
       "CYFR_LINK_PUBLIC is not set in .env, so this CYFR has no private address. Nothing " <>
         "started. `cyfr up` writes it with the tunnel key it mints when it sets a new CYFR " <>
         "up; a CYFR installed by an earlier build is not carried across."},
    access_link_invalid:
      {:invalid_argument,
       "CYFR_LINK_PUBLIC in .env is not a tunnel public key: it is 64 lowercase hexadecimal " <>
         "digits, as `cyfr up` writes it. Nothing started."},
    access_proxy_trust_missing:
      {:setup_required,
       "Your own proxy's forwarded headers are trusted only as you state, and .env states " <>
         "no trust: neither CYFR_TRUSTED_PROXY_HOPS nor CYFR_TRUSTED_PROXY_CIDRS is set. " <>
         "Nothing was started or changed. Run `cyfr access browser proxy --domain <your " <>
         "domain> --proxy-hops 1`, with the number of proxies in front of CYFR (1 for your " <>
         "proxy alone), or give `--proxy-cidrs` the addresses your proxy connects from."},
    access_assertion_from_file:
      {:forbidden,
       "CYFR_LOCAL_INGRESS_ASSERTED is the compose file's assertion and cannot come from " <>
         ".env. Remove it from .env."},
    tailnet_not_joined:
      {:setup_required,
       "This machine has not joined your tailnet. Nothing was changed. Run `cyfr access browser " <>
         "tailnet` and approve the machine with the link it prints."},
    tailnet_join_expired:
      {:timeout,
       "The approval link expired before the machine was approved. How CYFR is " <>
         "reached was not changed. Run `cyfr access browser tailnet` for a new link."},
    tailnet_join_cancelled:
      {:cancelled, "Joining your tailnet was cancelled. How CYFR is reached was not changed."},
    # A join that ended before its machine joined: given an auth key,
    # Tailscale refused the key; given none, the join stopped waiting for
    # the machine's approval.
    tailnet_join_ended:
      {:unauthenticated,
       "Tailscale did not accept the auth key this machine's join was given: it may be " <>
         "wrong, already used or expired. How CYFR is reached was not changed. Check the " <>
         "key, then run `cyfr access browser tailnet` again."},
    tailnet_join_unapproved:
      {:setup_required,
       "The join ended before this machine was approved on your tailnet; no auth key was " <>
         "given, so only its approval link could have joined it. How CYFR is reached was " <>
         "not changed. Run `cyfr access browser tailnet` again and approve the machine with the " <>
         "link it prints."},
    tailnet_join_not_current:
      {:conflict, "That join attempt is no longer the one in progress. Nothing was changed."}
  }

  # The form an access setting's value must take, by the setting.
  @access_setting_forms %{
    "CYFR_PORT" => "a port from 1 to 65535",
    "CYFR_PROXY_PORT" => "a port from 1 to 65535",
    "CYFR_BIND_ADDRESS" => "an IPv4 or IPv6 address",
    "CYFR_PROXY_BIND_ADDRESS" => "an IPv4 or IPv6 address",
    "CYFR_LOCAL_INGRESS_ASSERTED" => "true, the one value the compose file asserts",
    "CYFR_TRUSTED_PROXY_HOPS" => "a whole number of proxy hops from 0 to 16",
    "CYFR_TRUSTED_PROXY_CIDRS" => "a comma-separated list of IP addresses and CIDRs",
    "CYFR_PROXY_PUBLISH" => "an IPv4 loopback address and a port, as 127.0.0.1:4001",
    "CYFR_LINK" => "on or off",
    "CYFR_LINK_SOCKET" => "a clean absolute path of at most 107 bytes"
  }

  # What each `cyfr access browser` option is for, and the kind it names.
  @access_options %{
    "--domain" => {"a domain, through Caddy or your own proxy", "domain"},
    "--acme-email" => {"a domain through Caddy", "domain"},
    "--publish" => {"your own proxy", "proxy"},
    "--proxy-hops" => {"your own proxy", "proxy"},
    "--proxy-cidrs" => {"your own proxy", "proxy"}
  }

  # The kinds each option is refused with: every kind but those it is for.
  @access_option_refused for {option, browsers} <- [
                               {"--domain", ~w(none tailnet)},
                               {"--acme-email", ~w(none tailnet proxy)},
                               {"--publish", ~w(none tailnet domain)},
                               {"--proxy-hops", ~w(none tailnet domain)},
                               {"--proxy-cidrs", ~w(none tailnet domain)}
                             ],
                             browser <- browsers,
                             into: %{},
                             do: {{option, browser}, true}

  # What a `cyfr access` input was meant to be.
  @access_input_kinds %{
    "domain" => "domain",
    "tailnet_name" => "tailnet machine name",
    "email" => "email address",
    "proxy_hops" => "number of proxies",
    "proxy_cidrs" => "list of proxy addresses"
  }

  # Why a server put back after a failed change answers on this machine only,
  # and the step that serves it on the tailnet again.
  @rolled_back_local %{
    "tailnet_node_mismatch" =>
      {"this machine's tailnet identity is not the one .env names",
       "run `cyfr access browser tailnet`, which offers to move CYFR to the machine's tailnet name"},
    "tailnet_not_joined" =>
      {"this machine has not joined your tailnet",
       "run `cyfr access browser tailnet` and approve the machine with the link it prints"},
    "tailnet_https_off" =>
      {"your tailnet has HTTPS certificates turned off",
       "turn on HTTPS on the DNS page of the Tailscale admin console, then run `cyfr access browser tailnet`"}
  }

  @doc "The sixteen refusal classes."
  @spec classes() :: [class()]
  def classes, do: @classes

  @http_statuses %{
    invalid_argument: 400,
    unauthenticated: 401,
    forbidden: 403,
    # RFC 6585 §3: the request stands and needs its confirmation first —
    # neither a denial (403) nor a conflict (409).
    confirmation_required: 428,
    not_found: 404,
    conflict: 409,
    stale: 409,
    not_owner: 409,
    rate_limited: 429,
    setup_required: 503,
    unavailable: 503,
    timeout: 504,
    corrupt: 500,
    cancelled: 500,
    uncertain: 500,
    internal: 500
  }

  @doc """
  The HTTP status a refusal of `class` answers with on every surface that
  answers over HTTP: a plain endpoint's rejection, and the tincture
  wire's refusal (`Prima.TinctureWire.refusal/1`) wherever a page's call
  is answered.
  """
  @spec http_status(class()) :: pos_integer()
  def http_status(class), do: Map.fetch!(@http_statuses, class)

  @doc """
  The refusal of what a tincture does not declare: a reagent, an
  action, a stream, or, as a sentence, why it declares nothing it can
  reach. A frame's call is held to its declaration with it, and so is a
  page's call in Aqua's browser (`Aqua.PageCalls`).
  """
  @spec undeclared(:reagent | :action | :stream | String.t()) :: t()
  def undeclared(:reagent),
    do: undeclared(:undeclared_reagent, "This tincture does not declare that reagent.")

  def undeclared(:action),
    do: undeclared(:undeclared_action, "This tincture does not declare that action.")

  def undeclared(:stream),
    do: undeclared(:undeclared_stream, "This tincture does not declare that stream.")

  def undeclared(why) when is_binary(why),
    do: undeclared(:undeclared, "This tincture declares nothing it can reach: #{why}.")

  defp undeclared(reason, message),
    do: %__MODULE__{class: :forbidden, reason: reason, message: message}

  @doc """
  The credential refusals' reasons, each a typed reason of this table and
  a guest error `type` a host call may answer: where a credential may go,
  how it is disclosed, which provider and account it is for, how a share
  is offered and capped, and whether the person who shared a key stands
  to lend it.
  """
  @spec credential_reasons() :: [atom()]
  def credential_reasons, do: @credential |> Map.keys() |> Enum.sort()

  @doc """
  The turn refusals' reasons, each a typed reason of this table: what a
  turn's own record or its runner refuses a write or a read of the turn
  for, and what a turn's start finds moved. `Aqua.Loop` ends a turn with
  each as it is answered, and its end and line read as its sentence here.
  """
  @spec turn_reasons() :: [atom()]
  def turn_reasons, do: Enum.sort(@turn_conflicts ++ @turn_internal ++ @turn_not_found)

  @doc """
  The normalized refusal for `reason`. A `%Prima.Refusal{}` classifies as
  itself; a reason the table does not know is `internal`, with the fixed
  sentence, and is logged by its shape.
  """
  @spec classify(term()) :: t()
  def classify(%__MODULE__{} = refusal), do: refusal

  def classify(reason) do
    case row(reason) do
      {class, message} ->
        %__MODULE__{class: class, reason: reason, message: message}

      nil ->
        Prima.LoggerContext.unexpected(__MODULE__, reason)
        %__MODULE__{class: :internal, reason: reason, message: @unconfirmed}
    end
  end

  @doc "The tags of the consent signals, the roster `is_consent_signal/2` reads."
  @spec signal_tags() :: [Prima.ConsentSignal.tag()]
  def signal_tags, do: @signal_tags

  @doc """
  Whether `reason`, bare or refused, is an outside source's own words for
  why it failed, `{:outside_error, message}`: what an MCP server answered
  as its error, or a tool's result it marked an error, tagged where the
  MCP client both kinds of tool server share reads its answer
  (`Opus.Programs.Mcp`); or carries a page's, `{:page_box, box}`. Every
  other refusal is CYFR's own sentence.
  """
  @spec outside?(term()) :: boolean()
  def outside?(%__MODULE__{reason: reason}), do: outside?(reason)
  def outside?({:outside_error, message}) when is_binary(message), do: true
  def outside?({:page_box, %{words: _}}), do: true
  def outside?(_reason), do: false

  @doc "The sentence an unknown reason reads as."
  @spec unconfirmed() :: String.t()
  def unconfirmed, do: @unconfirmed

  @doc """
  Whether `reason` is a typed reason this table knows. A bare binary is a
  producer's sentence, which the table renders but which is no typed
  reason.
  """
  @spec reason?(term()) :: boolean()
  def reason?(%__MODULE__{}), do: true
  def reason?(reason) when is_binary(reason), do: false
  def reason?(reason), do: row(reason) != nil

  @doc "The public sentence for `reason` (`classify/1`'s message)."
  @spec message(term()) :: String.t()
  def message(reason), do: classify(reason).message

  # What CYFR says before the words of a member's program or model
  # provider (`{:harness, member, {:provider, type, text}}`), and before
  # another party's words it carries whole on a line of their own
  # (`said/2`: a registry's refusal): `words/1` tells them apart by these.
  @provider_said " could not answer: "
  @party_said " said:\n"

  @doc """
  CYFR's line that carries another party's words (a registry's refusal):
  who said them, then the words on a line of their own, which `words/1`
  tells apart. The words are already treated as another party's
  (`Prima.Sanitizer.foreign/2`); a command line prints the line as it is,
  so the words stand under CYFR's sentence, never as one of its lines.
  """
  @spec said(String.t(), String.t()) :: String.t()
  def said(who, words) when is_binary(who) and is_binary(words), do: who <> @party_said <> words

  @doc """
  CYFR's `note` added to a line: within CYFR's naming of the party whose
  words the line carries (`said/2`), before its " said:", so the words
  stay last and alone; at the end of a line that carries none. A
  registry's status of its answer is such a note.
  """
  @spec noted(String.t(), String.t()) :: String.t()
  def noted(line, note) when is_binary(line) and is_binary(note) do
    case :binary.split(line, @party_said) do
      [naming, words] -> naming <> note <> @party_said <> words
      [_line] -> line <> note
    end
  end

  @doc """
  CYFR's `advice` added to a line as a sentence of its own: before the
  naming of a party whose words the line carries (`said/2`), so the words
  stay last and alone; after a line of CYFR's alone, with the full stop
  between them. An empty advice leaves the line as it is.
  """
  @spec advised(String.t(), String.t()) :: String.t()
  def advised(line, ""), do: line

  def advised(line, advice) when is_binary(line) and is_binary(advice) do
    cond do
      String.contains?(line, @party_said) -> advice <> " " <> line
      String.ends_with?(line, ".") -> line <> " " <> advice
      true -> line <> ". " <> advice
    end
  end

  @doc """
  A line told apart into CYFR's own sentence and the words of another
  party it carries: a member's program or model provider
  (`{:harness, member, {:provider, type, text}}`) or a registry
  (`said/2`). `{sentence, words}`, or `{line, nil}` for a line that
  carries none; the first marker in the line decides, so words that
  imitate one are still words. A page draws the words as text in an
  element of their own after the sentence, never as Markdown.
  """
  @spec words(String.t()) :: {String.t(), String.t() | nil}
  def words(line) when is_binary(line) do
    case :binary.match(line, [@provider_said, @party_said]) do
      {at, size} ->
        marker = binary_part(line, at, size)

        {binary_part(line, 0, at) <> String.trim_trailing(marker),
         binary_part(line, at + size, byte_size(line) - at - size)}

      :nomatch ->
        {line, nil}
    end
  end

  @doc """
  What a log line says of `reason`: the sentence this table gives it,
  which names a refused manifest's input only as `Prima.Manifest.show/1`
  and `Prima.Manifest.key/1` do, or for a reason the table does not know
  its shape (`Prima.LoggerContext.shape/1`), never its value. A log line
  about a refusal carries this, never the raw term.
  """
  @spec log_text(term()) :: String.t()
  def log_text(%__MODULE__{message: message}), do: message

  def log_text(reason) do
    case row(reason) do
      {_class, message} -> message
      nil -> Prima.LoggerContext.shape(reason)
    end
  end

  @doc """
  The JSON-RPC code name a row answers with in place of its class's code,
  or `nil`. The presented-credential refusals keep the `auth_invalid` code
  they have always carried.
  """
  @spec code_override(t() | term()) :: atom() | nil
  def code_override(%__MODULE__{reason: reason}), do: code_override(reason)

  def code_override(reason)
      when reason in [:invalid_api_key, :api_key_revoked, :api_key_suspended],
      do: :auth_invalid

  def code_override(_reason), do: nil

  # ---------------------------------------------------------------------------
  # The table: one clause per rostered reason, `{class, sentence}` or nil.
  # ---------------------------------------------------------------------------

  # Named resources, arguments and conflicts carry the caller's own words.
  defp row({:not_found, resource, id}) when is_binary(resource) and is_binary(id),
    do: {:not_found, "#{resource} not found: #{id}"}

  defp row({:not_found, {:entry, ref}}) when is_binary(ref),
    do: {:not_found, "Entry not found: #{ref}"}

  # A call whose decision stands and whose row is gone, by its retention
  # (`Arca.Retention.CallLogs`, 30 days by default) or by an update
  # (`Arca.CallLog.retire/1`): nothing kept tells which, so it says both.
  defp row(:call_not_kept),
    do:
      {:not_found,
       "CYFR no longer keeps this call's detail. A call's detail is kept for 30 days unless " <>
         "you set another time, and an update can remove it sooner."}

  # The registry row names bytes the store no longer holds.
  defp row({:not_found, {:blob, digest}}) when is_binary(digest),
    do: {:not_found, "The reagent's bytes were not found (#{digest})"}

  # A reference the grammar refuses, in `Prima.EntryRef`'s own words
  # about the caller's string.
  defp row({:invalid_reference, reason}) when is_binary(reason),
    do: {:invalid_argument, "Invalid reference: #{reason}"}

  defp row({:invalid_reference, _reason}), do: {:invalid_argument, "Invalid reference"}

  defp row({:invalid_argument, message}) when is_binary(message),
    do: {:invalid_argument, message}

  # A manifest refused as a register, a publish, a pull or a compile
  # meets it: a block its grammar refuses, in `Prima.Manifest.words/1`'s
  # one wording; text that reads as no manifest, in the sentence that
  # says so; a value the release digest cannot cover, in
  # `Prima.JCS.words/1`'s.
  defp row({:invalid_manifest, [{tag, detail} = failure | _]})
       when Prima.Manifest.is_failure(tag, detail),
       do: {:invalid_argument, "The manifest is refused: #{Prima.Manifest.words(failure)}."}

  defp row({:invalid_manifest, sentence}) when is_binary(sentence),
    do: {:invalid_argument, "The manifest is refused: #{sentence}."}

  defp row({:invalid_manifest, {:invalid_value, path, _reason} = refused}) when is_list(path),
    do: {:invalid_argument, "The manifest is refused: #{Prima.JCS.words(refused)}."}

  # A manifest whose name, version, publisher or kind is not the one its
  # entry's place names, in the registry's sentence.
  defp row({:manifest_identity_mismatch, sentence}) when is_binary(sentence),
    do: {:invalid_argument, "The manifest is refused: #{sentence}."}

  # An entry's version registered with no manifest file, in the
  # registry's sentence of where it goes.
  defp row({:missing_manifest, sentence}) when is_binary(sentence),
    do: {:not_found, "The manifest is missing: #{sentence}."}

  # An OAuth grant or refresh for a provider this athanor holds no OAuth
  # client for (`Sanctum.ProviderCredentials`): the client is set on the
  # Vault page, which shows the return address to register with it.
  defp row({:oauth_client_required, provider}) when is_binary(provider),
    do:
      {:setup_required,
       "No OAuth client is set for #{provider}. Set one with Set client on the Vault page, " <>
         "which shows the return address to register with #{provider}."}

  defp row({:conflict, message}) when is_binary(message), do: {:conflict, message}

  # An outside tool server whose configuration moved since the call was
  # offered or admitted (`Opus.ToolServers.Proxy`): the call is refused
  # before anything reaches the server, and only a fresh read of the
  # server's tools can offer it again.
  defp row({:server_moved, server}) when is_binary(server),
    do:
      {:conflict,
       "Server '#{server}' changed since its tools were read, so nothing was sent to it."}

  defp row({:unavailable, what}) when is_binary(what),
    do: {:unavailable, "#{what} is unavailable — retry shortly"}

  # A stored registry credential that no longer opens: minting the
  # person's tokens again replaces it.
  defp row({:corrupt, :registry_credential}),
    do:
      {:corrupt,
       "The stored registry credential is damaged; get a push token on the Registry " <>
         "page to replace it."}

  defp row(:registry_unavailable),
    do: {:unavailable, "The registry could not be reached just now; try again shortly."}

  # A push for a namespace this server holds no usable token for, or whose
  # token the registry no longer accepts: the stale token is removed, and a
  # sync mints the person's tokens again.
  defp row(:registry_token_missing),
    do:
      {:unauthenticated,
       "There is no valid push token for this namespace; get a push token on the " <>
         "Registry page, then push again."}

  # The registry's own refusals of a signed request that CYFR passes on
  # (`Prima.RegistryRequest.refusals/0` names each one's code); the last
  # three answer for the account the request names.
  defp row(:malformed_answer),
    do: {:unavailable, "The registry's answer could not be read; try again shortly."}

  defp row(:handle_taken), do: {:conflict, "That @name is already taken; pick another."}

  defp row(:has_other_handle),
    do: {:conflict, "You already have another @name at the registry."}

  defp row(:handle_invalid), do: {:invalid_argument, "The registry does not accept that @name."}
  defp row(:handle_reserved), do: {:invalid_argument, "That @name is reserved; pick another."}

  defp row(:namespace_reserved),
    do: {:forbidden, "That namespace is reserved at the registry."}

  defp row(:claim_not_pending),
    do: {:conflict, "No pending claim of yours names that namespace; claim it first."}

  defp row(:dns_unverified),
    do: {:conflict, "The registry did not find the DNS record the claim asked for yet."}

  defp row(:dns_timeout),
    do: {:unavailable, "The registry's DNS lookup timed out; try again shortly."}

  # An account accepts the registry's terms when it is made, and a later
  # version asks nobody again: the registry refuses only an account with
  # no acceptance of any version on record.
  defp row({:policy_required, version}) when is_binary(version),
    do:
      {:conflict,
       "The account service has no record that your account accepted its terms " <>
         "(version #{version}), so it refused this."}

  defp row({:policy_required, nil}),
    do:
      {:conflict,
       "The account service has no record that your account accepted its terms, so it refused this."}

  defp row(:banned), do: {:forbidden, "The registry has banned this identity."}

  defp row(:not_appellant), do: {:forbidden, "This action is not yours to appeal."}

  defp row(:action_not_found), do: {:not_found, "The registry has no such action to appeal."}

  defp row(:appeal_too_early),
    do: {:forbidden, "This ban's cool-off has not passed; appeal once it has."}

  defp row(:namespace_unowned),
    do:
      {:forbidden,
       "That namespace has no owner at the registry, so its operator handles this appeal by hand."}

  defp row(:wrong_directory),
    do:
      {:forbidden, "This account was made with another registry, so this one does not accept it."}

  defp row(:unknown_identity), do: {:not_found, "This account is not registered."}

  defp row(:directory_unavailable),
    do: {:unavailable, "The registry could not read your account just now. Try again shortly."}

  # A name another holds: a vault entry's, or a handle's at the registry.
  defp row(:name_taken), do: {:conflict, "Someone holds that name. Choose another."}

  # Stored bytes that no longer match the digest their row recorded: an
  # integrity refusal, not an outage — a retry will not help, and the
  # bytes are not served under the digest a caller would trust.
  defp row({:corrupt, {:digest, what}}) when is_binary(what),
    do: {:corrupt, "#{what} does not match its recorded digest and was not served"}

  defp row({:corrupt, {:manifest, _ref}}), do: {:corrupt, "The stored manifest is damaged."}

  # A dependency whose stored manifest or dependency block does not read:
  # its subtree is unknown, which is damage, never an empty one.
  defp row({:dependency_unreadable, ref, _reason}) when is_binary(ref),
    do:
      {:corrupt, "A dependency's stored manifest is damaged, so its dependencies cannot be read."}

  # A person's identity row is minted with their person row; one missing
  # is damage, never a local person who has not enrolled.
  defp row({:corrupt, :person_identity}),
    do: {:corrupt, "This person's identity record is missing, so it cannot be used."}

  defp row({:corrupt, {:execution, _id}}),
    do: {:corrupt, "The stored execution record is damaged."}

  # A run's entry graph whose stored rows do not hash, so the run cannot
  # be admitted on it. The ref rides in the reason; the sentence names the
  # damaged thing.
  defp row({:corrupt, {:entry_graph, _ref}}),
    do: {:corrupt, "The graph of reagents this run needs is stored damaged and cannot be used."}

  defp row({:corrupt, {:settings, :retention}}),
    do: {:corrupt, "The stored retention settings are damaged."}

  # A supervised call's own ending, already a client-safe sentence.
  defp row({:crashed, message}) when is_binary(message), do: {:internal, message}
  defp row({:exit, message}) when is_binary(message), do: {:internal, message}
  defp row({:cancelled, message}) when is_binary(message), do: {:cancelled, message}
  defp row({:timeout, message}) when is_binary(message), do: {:timeout, message}

  # A child asked for after its parent's subtree deadline passed.
  defp row({:timeout, :parent_deadline}),
    do: {:timeout, "The parent execution's deadline has passed"}

  defp row(:action_missing), do: {:invalid_argument, "Missing required argument: action"}

  defp row({:unknown_action, name_action}) when is_binary(name_action),
    do: {:invalid_argument, "Unknown action: #{name_action}"}

  # A lost control-plane lease blocks admission until ownership is restored.
  defp row(:control_plane_lost),
    do:
      {:not_owner,
       "This server does not currently own its database's control plane — retry shortly"}

  defp row(:not_owner),
    do: {:not_owner, "This server does not currently own its control plane — retry shortly"}

  # The CYFR is closing: its opening admits no new work, and the next
  # request opens it again.
  defp row(:closing), do: {:unavailable, "This CYFR is resting. Try again in a moment."}

  defp row(:slot_not_held),
    do: {:not_owner, "This server does not hold its slot on its database — retry shortly"}

  # The entry index has not caught up with the tree it projects: an
  # answer from it would be stale, so none is given.
  defp row(:projection_unavailable),
    do: {:unavailable, "The entry index is catching up with its files — retry shortly"}

  # The athanor exists and is being filled. A turn waits for that; reads of
  # the tree answer meanwhile.
  defp row(:not_provisioned),
    do: {:unavailable, "This athanor is still being prepared — retry shortly"}

  # A Stop or another brain's turn writes that what a program has running ended
  # before it ends anything (`Aqua.Runner`).
  defp row(:background_unsaved),
    do:
      {:unavailable, "What still runs in the background could not be saved as ended. Try again."}

  # The runner's queue is full: the one `:busy`. A live peer holding the
  # thread is `:held_elsewhere`.
  defp row(:busy),
    do: {:rate_limited, "The turn queue is full — send again after the current turn"}

  defp row(:held_elsewhere),
    do: {:conflict, "Another server is running this thread — send again once it finishes"}

  defp row({:held_elsewhere, turn_id}) when is_binary(turn_id),
    do: {:conflict, "Another turn holds this thread — send again once it finishes"}

  defp row(:not_member), do: {:forbidden, "Only the athanor's person can act in its threads"}
  defp row(:archived), do: {:forbidden, "This athanor is archived — nothing runs in it"}

  # A chain's call whose lineage names no open attempt of a run of the
  # caller's athanor: its run ended, or its row is missing or another
  # athanor's, which the sentence does not tell apart.
  defp row(:calling_run_not_running),
    do: {:conflict, "The run making this call is no longer running, or is not this athanor's"}

  # A turn's call naming no turn of the caller's running at that fence: it
  # ended or moved on, or it is missing or another person's, which the
  # sentence does not tell apart.
  defp row(:calling_turn_not_running),
    do: {:conflict, "The turn this call was made in has moved on, or is not yours"}

  # Who may post where (`Aqua.Runner.Admission`), and a crew member's
  # retired thread: true of every sender it refuses, a person, a client,
  # a member or a turn's call.
  defp row(:not_addressable),
    do:
      {:forbidden,
       "That thread or crew member cannot be reached from here: a person writes to Aqua in a " <>
         "daily or workspace thread, only Aqua hands a job to a crew member, and a crew " <>
         "member answers only the thread that asked it"}

  # A person's shared threads are read and written by their own Aqua, from
  # a turn of its own (`Aqua.Tape.calling_turn/2`), and by no other chain.
  defp row(:not_in_a_turn),
    do: {:forbidden, "Only your Aqua does this, in a turn of its own"}

  # A change or a put that named an older revision than the one standing:
  # `revision` is the one standing now (`Prima.TinctureWire.card_answer/5`).
  defp row({:stale, revision}) when is_integer(revision) and revision >= 0,
    do:
      {:stale,
       "Someone changed this since you read it: revision #{revision} stands — read it again and change it from that revision"}

  defp row(:thread_retired),
    do: {:forbidden, "This crew member's thread is retired — ask the member again from its room"}

  # A turn a schedule starts, by its line for Aqua or by what a run Aqua set answers,
  # runs as its person with nobody present, so only the person makes or
  # changes what starts one, signed in or through a turn of theirs
  # (`Opus.Schedules.Provider`).
  defp row(:schedule_turns_by_person),
    do:
      {:forbidden,
       "Only you, signed in or through Aqua's turn, can set what asks Aqua on a schedule, or change what a schedule Aqua set runs or when"}

  # A turn's own schedule write that is not its person's: under a key or a
  # tincture's frame, or in work neither the person nor a schedule's fire
  # began (`Opus.Schedules.Provider`).
  defp row(:schedule_turn_not_yours),
    do:
      {:forbidden,
       "A turn makes or changes a schedule only when you started it signed in, or a schedule of yours did; a key's or a tincture's turn cannot"}

  # A schedule write a page in Aqua's browser made through the turn: the
  # page's call, not the turn's own (`Opus.Schedules.Provider`).
  defp row(:schedule_by_page),
    do:
      {:forbidden,
       "A page in Aqua's browser cannot make or change a schedule; Aqua or one of its members does, in its own turn"}

  # A wait (`aqua.wait`) is a turn's own call, as a program's wait is: a
  # reagent's, a page's or a call of no running turn of the person's
  # waits for nothing (`Aqua.Providers.Aqua`).
  defp row(:wait_not_a_turn),
    do:
      {:forbidden,
       "Only Aqua or one of its members waits, in a turn of its own; a reagent or a page cannot"}

  # A pack or a share a chain offers the person is a turn's own call: a
  # reagent's, a page's or a call of no open turn of the person's offers
  # nothing (`Aqua.Providers.Aqua`).
  defp row(:propose_not_a_turn),
    do:
      {:forbidden,
       "Only Aqua or one of its members offers you a pack or a share, in a turn of its own; a reagent or a page cannot"}

  # A thread's cards are written and read from a turn of Aqua's own
  # (`Aqua.Providers.Card`): a crew member's turn, a reagent's call, a
  # page's through the turn and a call of no open turn touch none.
  defp row(:cards_not_a_turn),
    do:
      {:forbidden,
       "Only Aqua writes and reads a thread's cards, in a turn of its own; a crew member, a reagent or a page cannot"}

  # An act on a card from anything but a thread's canvas: no frame, an
  # app's frame, or a trial of a canvas's version (`Aqua.Providers.Card`).
  # A card is acted on where it is drawn, on its thread's canvas.
  defp row(:card_not_by_canvas),
    do: {:forbidden, "Only a thread's canvas acts on its cards; answer them on the canvas"}

  # One entry of a list a call writes in order, refused for its own
  # reason: the place it holds in the list, counted from 0, then that
  # reason's class and sentence (`Aqua.Providers.Card`).
  defp row({:entry, index, reason}) when is_integer(index) and index >= 0 do
    case row(reason) do
      {class, sentence} -> {class, "The list's entry #{index}, counted from 0: #{sentence}"}
      nil -> nil
    end
  end

  # A turn's schedule write that names a turn no longer open.
  defp row(:schedule_turn_ended),
    do:
      {:conflict,
       "The turn that made this call has ended, so it can no longer make or change a schedule"}

  # A schedule is made or changed from a chain only by a turn's own call
  # (`Opus.Schedules.Provider`): a reagent a turn or a key started is
  # not Aqua or a crew member.
  defp row(:schedule_by_reagent),
    do:
      {:forbidden,
       "A reagent cannot make or change a schedule; Aqua or one of its members does, in its own turn"}

  # A schedule's update made against a definition the schedule no longer
  # has (`Arca.CronSchedule.update/4`'s `definition:`).
  defp row(:schedule_changed),
    do:
      {:conflict,
       "This schedule changed since it was read; read it again and make the change there"}

  # Aqua runs on the crew member its file names (`Aqua.Files.Agent`),
  # which supplies its brain: a turn of Aqua whose member does not stand is
  # refused with the sentence the Aqua page says too where one is named; with
  # none, that page's own steps, whose words this one takes, say what is left.
  defp row({:aqua_runs_on, :none, _member}),
    do:
      {:setup_required,
       "Aqua isn't set up yet. On your Aqua page, connect a program or a key, then choose " <>
         "the default crew member."}

  defp row({:aqua_runs_on, :invalid, member}) when is_binary(member),
    do:
      {:setup_required,
       "Aqua's file names #{member} as the default crew member, a name no crew member " <>
         "can have — on the Aqua page, press Make default on one of your crew"}

  defp row({:aqua_runs_on, :missing, member}) when is_binary(member),
    do:
      {:setup_required,
       "The default crew member, #{member}, is not in the crew — on the Aqua page, press " <>
         "Make default on a crew member, adding one if there is none"}

  defp row({:aqua_runs_on, :disabled, member}) when is_binary(member),
    do:
      {:setup_required,
       "The default crew member, #{member}, is disabled — enable it on the Aqua page, or press Make " <>
         "default there on another crew member"}

  defp row({:aqua_runs_on, :refused, member}) when is_binary(member),
    do:
      {:setup_required,
       "The file of the default crew member, #{member}, is refused — the Aqua page says what to change " <>
         "in it, or press Make default there on another crew member"}

  # Aqua in a thread that names a crew member of its own
  # (`Aqua.Tape.thread_member/2`), which Aqua's card does not change: how
  # that member stands, or what its account or key met, after whose it is
  # and where another is chosen.
  defp row({:thread_runs_on, member, why}) when is_binary(member) do
    with {class, sentence} <- thread_member(member, why) do
      {class,
       "This thread runs on #{member}. To go on with another crew member, choose it under " <>
         "Runs on in this thread's menu. #{sentence}"}
    end
  end

  # A crew member whose brain cannot take a job yet (`Aqua.Crew.ready/2`):
  # the sentence says what the person does about it.
  defp row({:crew_unready, member, :no_brain}) when is_binary(member),
    do: {:setup_required, "#{member} has no brain yet — pick its model on the Aqua page"}

  defp row({:crew_unready, member, :not_installed}) when is_binary(member),
    do:
      {:setup_required,
       "#{member}'s brain is not installed here — install it from its card on the Aqua page"}

  defp row({:crew_unready, member, :no_key}) when is_binary(member),
    do:
      {:setup_required,
       "#{member}'s brain has no key bound yet — connect one from its card on the Aqua page"}

  defp row({:crew_unready, member, :no_model}) when is_binary(member),
    do:
      {:setup_required,
       "#{member} has no model chosen yet — choose one on its card on the Aqua page"}

  # A brain that is a program stands on the row of its name alone
  # (`Aqua.Models`).
  defp row({:crew_unready, member, :program_missing}) when is_binary(member),
    do:
      {:setup_required,
       "#{member}'s program is not installed here — install it from its card on the Aqua page"}

  defp row({:crew_unready, member, :program_disabled}) when is_binary(member),
    do: {:setup_required, "#{member}'s program is disabled — enable it on the Programs page"}

  defp row({:crew_unready, member, :program_unfit}) when is_binary(member),
    do:
      {:setup_required,
       "#{member}'s program is not one a crew member can run on — on the Programs page, choose " <>
         "or add a program whose talk is brain, with a kept folder and a command that starts " <>
         "with its driver"}

  defp row({:crew_unready, member, :program_left_out}) when is_binary(member),
    do:
      {:setup_required,
       "#{member}'s program documents no way to be given instructions, so it runs only in its " <>
         "own terminal — choose another program or key on its card on the Aqua page"}

  defp row({:crew_unready, member, :signed_out}) when is_binary(member),
    do:
      {:setup_required,
       "#{member}'s program is signed out. Sign it in, or choose another, on the Aqua page."}

  # A program, a terminal, a tool or the browser whose start the backends
  # refused for want of room: what holds the memory (`held`, the keeper's),
  # the person's own holdings named by the names CYFR read for them under
  # the person's own scope (`Prima.LocusPool.refusal_sentence/2`), or
  # nothing of it, `:withheld`, for a caller told no name, size or sum; or, with
  # no `held`, for want of a program's place on this CYFR or of a session
  # of this one program's own, which the wire does not tell apart: one
  # sentence true of both, naming no count.
  defp row({:program_full, member, nil, _names}) when is_binary(member),
    do:
      {:rate_limited,
       "#{member} could not start: no more programs, or no more of this program's " <>
         "sessions, may run on this CYFR at once. Stop one on the Programs page, or wait."}

  defp row({:program_full, member, :withheld, _names}) when is_binary(member),
    do:
      {:rate_limited,
       "#{member} could not start: " <>
         lower_first(Prima.LocusPool.refusal_sentence(:withheld))}

  defp row({:program_full, member, %{} = held, %{} = names}) when is_binary(member),
    do:
      {:rate_limited,
       "#{member} could not start: " <>
         lower_first(Prima.LocusPool.refusal_sentence(held, names))}

  # Work the machine ended for memory, by the cause the kernel's counts
  # gave: its own cap, a limit above it, or one of the two where the
  # counts cannot say which. A limit above it is the memory it shares: all
  # of CYFR's work, or a person's computer, which had grown as far as it may
  # or found no room to grow, so its sentence names neither. `what` is the
  # work as the person knows it, a sentence's subject.
  defp row({:memory, what, :cap}) when is_binary(what),
    do:
      {:unavailable,
       "#{what} stopped: it needed more memory than one piece of work may use on this machine."}

  defp row({:memory, what, :machine}) when is_binary(what),
    do: {:unavailable, "#{what} stopped: the memory it shares with other work ran out."}

  defp row({:memory, what, :either}) when is_binary(what),
    do:
      {:unavailable,
       "#{what} stopped: it ran out of memory, and CYFR could not tell whether its own cap " <>
         "or a limit above it did it."}

  # A program that loads the person's packs starts only once its box holds
  # them (`Opus.Programs.Session`): a copy not made ready, or a selection
  # that moved on at every try, ends the start with nothing of it spent.
  defp row(:packs_unready),
    do: {:unavailable, "Your packs could not be made ready for this program."}

  defp row(:packs_moved),
    do: {:conflict, "Your packs changed while this program was starting; start it again."}

  # A program's update, which runs beside nothing else in its folder
  # (`Opus.Programs.Box`, "Sessions").
  defp row(:program_updating),
    do: {:conflict, "The program is being updated. Try again once that is over."}

  defp row(:program_in_use),
    do:
      {:conflict,
       "The program is in use: close its terminal or its sign-in, or let its work end, then update it."}

  # A program's driver on another brain wire, as a one command of it
  # answers; a turn says it as its start's failure (`start_failed/2`).
  defp row(:old_driver), do: {:unavailable, "The program's #{@old_wire} #{@old_wire_remedy}"}
  defp row(:new_driver), do: {:unavailable, "The program's #{@new_wire} #{@new_wire_remedy}"}

  # How a turn's work on a harness ends short of done (`Aqua.Harness.Program`): the
  # kind is a name, and carries what its sentence names.
  defp row({:harness, member, kind}) when is_binary(member), do: harness(member, kind)

  # What the model's brain answered for a turn (`Aqua.Harness.Api`):
  # the key it refused, or no answer at all; its own refusal is the
  # harness's (`{:harness, member, {:provider, type, text}}`).
  defp row({:model_key_refused, message}) when is_binary(message),
    do: {:unauthenticated, "The model refused its key: #{message}"}

  defp row({:model_key_refused, _none}), do: {:unauthenticated, "The model refused its key."}

  defp row({:model_unreached, text}) when is_binary(text),
    do: {:unavailable, "The model could not be reached: #{text}"}

  defp row({:crew_unready, member, :unavailable}) when is_binary(member),
    do: {:unavailable, "#{member}'s brain cannot be read right now — retry shortly"}

  # A deletion that turns kept starting or reading while it chose the
  # ones it stops (`Arca.ThreadStorage.delete/4`): the thread is in use,
  # and nothing about the queue or a send caused it.
  defp row(:thread_in_use),
    do: {:conflict, "This thread is in use — try deleting it again in a moment"}

  # A shared thread's rules (`Sanctum.SharedThreads`).
  defp row({:shared_thread, :archived}),
    do: {:forbidden, "This thread has been archived — no one can talk or add people in it"}

  defp row({:shared_thread, :pair}),
    do:
      {:invalid_argument,
       "A pair's two people were set when it opened — start a thread with a title to talk with more"}

  defp row({:shared_thread, :self}),
    do: {:invalid_argument, "A pair is two people — pick someone else"}

  defp row({:shared_thread, :not_admitted}),
    do: {:invalid_argument, "You can only pair with someone on this CYFR"}

  defp row({:limit_reached, :max_shared_threads_per_person, _limit}),
    do:
      {:rate_limited,
       "You have made as many open threads as this CYFR allows — " <>
         "one you archived still counts while anyone sits in it"}

  defp row({:limit_reached, :max_people_per_thread, _limit}),
    do: {:rate_limited, "This thread holds as many people as this CYFR allows"}

  # An invitation into a chat that filled before it was used: the
  # redemption is refused whole, the invitation kept for later.
  defp row(:chat_full), do: {:rate_limited, "This chat is full. Ask whoever invited you."}

  defp row({:limit_reached, :max_pairs_per_person, _limit}),
    do:
      {:rate_limited,
       "One of you holds as many pairs as this CYFR allows — talk in a pair you " <>
         "already have, or ask whoever runs this CYFR to raise the limit"}

  defp row(:execution_unavailable),
    do: {:unavailable, "The execution engine is unavailable — retry shortly"}

  defp row(:no_worker_for_target),
    do: {:unavailable, "No worker serves this webhook's target; try again when one does."}

  defp row(:message_too_long),
    do: {:invalid_argument, "The message is longer than the 32 KiB bound"}

  defp row(:client_id_reused),
    do:
      {:conflict,
       "That client id already names a different send — offer the same send, or a new client id"}

  defp row(:message_id_reused), do: {:conflict, "That message id already names another message"}

  # An effect that may have happened with no result to show for it; one
  # that happened whose result could not be kept; one whose record of
  # ending could not be written.
  defp row({:uncertain, message}) when is_binary(message), do: {:uncertain, message}
  defp row({:result_lost, message}) when is_binary(message), do: {:uncertain, message}
  defp row({:not_recorded, message}) when is_binary(message), do: {:uncertain, message}

  # What a unit write refused, and what the caller does about it. A
  # write that is gone holds nothing (`Arca.StorageUnits.register_draft/4`),
  # so a unit held is held by a write running now. A write whose hold was
  # taken before its commit kept nothing; one whose commit landed answers
  # as landed (`Arca.Overlay.commit_unit/4`), never with this.
  defp row(:unit_busy),
    do: {:conflict, "Another write to this unit is running now; try again when it finishes"}

  defp row(:stale_writer),
    do:
      {:conflict, "This write lost its hold on the unit before it landed; nothing of it was kept"}

  defp row(:stale_revision),
    do: {:conflict, "Another write to this unit landed first — read it again and retry"}

  defp row(:missing_unit), do: {:not_found, "This unit was removed while it was being written"}

  # A plain write inside a unit no committed row names: nothing lands
  # inside a unit before the unit exists, and an entry exists by its
  # own verbs.
  defp row(:no_unit),
    do:
      {:not_found,
       "Nothing is here to write into yet: an entry is created by scaffold, pull, fork " <>
         "or publish, and a role, the soul or a scroll by writing its own file first"}

  # A plain write, edit or delete in a shaped folder's `.staging/`, where
  # every unit's revisions are kept and served from: only the server's own
  # commits, repairs and collector change it, and a unit is changed or
  # removed at its own path.
  defp row({:reserved_path, path}) when is_list(path),
    do:
      {:invalid_argument,
       "This folder holds the server's stored unit revisions and only the server changes " <>
         "it — edit or remove a unit at its own path, one unit at a time"}

  defp row(:invalid_objects),
    do:
      {:corrupt, "What was staged for this unit is not what was written — nothing was published"}

  # A call whose store could not say what it did: the sentence asks the
  # caller to look rather than to retry, because retrying an effect that
  # may have happened is the dangerous mistake.
  defp row(:outcome_unknown),
    do:
      {:uncertain,
       "Unavailable — what was asked may or may not have been done; check before asking again"}

  # A store or a check that could not answer, where nothing was done.
  defp row(:unavailable), do: {:unavailable, "The service could not answer — retry shortly"}

  # A host call CYFR could not answer at all.
  defp row(:lost),
    do:
      {:uncertain,
       "The call was lost — what was asked may or may not have been done; check before asking again"}

  # A host call on a run another write already ended (a cancel, a lapse,
  # its parent's close): final, and never asked again (`Prima.HostAPI`).
  defp row(:ended), do: {:cancelled, "The run had already ended — nothing more was done for it"}

  # What a runner's wire carries: a guest error already rendered on the
  # other side, a failure sentence, a setup signal.
  defp row({:guest_error, type, message}) when is_binary(type) and is_binary(message),
    do: {Map.get(@guest_error_classes, type, :internal), message}

  defp row({:guest_error, type, message, %{}}) when is_binary(type) and is_binary(message),
    do: {Map.get(@guest_error_classes, type, :internal), message}

  defp row({:failed, message}) when is_binary(message), do: {:internal, message}

  # A credential's refusals. Two carry a detail beside the reason — the
  # provider the need asked for, the instant a cap resets — which the
  # reason keeps and the sentence never names.
  defp row(reason) when is_map_key(@credential, reason), do: Map.fetch!(@credential, reason)

  # A run that can read its credential runs no reagent, itself included,
  # and calls no tool (`Prima.Authority.credential_holder?/1`); a guest
  # error of the same name reads as it.
  defp row(:credential_holder),
    do:
      {:forbidden,
       "A reagent that can read its credential runs no reagent, itself included, " <>
         "and calls no tool."}

  defp row({:provider_mismatch, _provider}), do: Map.fetch!(@credential, :provider_mismatch)
  defp row({:connection_cap, _reset_at}), do: Map.fetch!(@credential, :connection_cap)

  # An entry's stored bytes that do not hash to the digest its registry
  # row records: never run, and only registering it again repairs it.
  defp row({:corrupt, {:artifact, digest}}) when is_binary(digest),
    do: {:corrupt, "The entry's bytes do not match their recorded digest; register it again."}

  # A reagent that uses a WebAssembly feature the runtime refuses
  # (`Prima.ReagentFeatures`), refused where it is published, registered
  # or built and again before it is compiled; which feature is the log
  # line's. The digest is the one `Prima.Digest.sha256/1` computed of its
  # bytes, so nothing of the reagent is in the sentence.
  defp row({:reagent_feature_refused, digest}) when is_binary(digest) do
    if sha256_digest?(digest),
      do:
        {:invalid_argument,
         "The reagent #{digest} uses a WebAssembly feature this runtime does not admit: " <>
           "the component model's async extensions, maps or implements, GC, exception " <>
           "handling, threads, 64-bit memories or compact imports."}
  end

  # A reagent larger than a runner can fetch (`Prima.Wasm`), refused
  # where it is published, registered or built.
  defp row({:too_large, size, max}) when is_integer(size) and is_integer(max),
    do:
      {:invalid_argument,
       "The reagent is #{size} bytes, and a reagent runs only up to #{max} bytes; " <>
         "make it smaller to register it."}

  # A core WebAssembly module where a component is published, registered
  # or built (`Prima.Wasm`), refused in that module's own sentence.
  defp row({:core_module, sentence}) when is_binary(sentence), do: {:invalid_argument, sentence}

  # A reagent the validator refuses with every feature it knows on.
  defp row({:reagent_invalid, digest}) when is_binary(digest) do
    if sha256_digest?(digest),
      do: {:invalid_argument, "The reagent #{digest} is not valid WebAssembly."}
  end

  # A reagent whose WIT folder does not describe its component
  # (`Prima.JsonForm.functions/2`), refused where it is registered: the
  # first difference, in WIT's own names, cut when long.
  defp row({:wit_mismatch, path}) when is_binary(path) do
    detail = if String.length(path) > 200, do: String.slice(path, 0, 200) <> "…", else: path

    {:invalid_argument, "The reagent's WIT folder does not describe its component: #{detail}."}
  end

  # A WIT folder, or a reagent's WIT, the validator does not read
  # (`Prima.ReagentFeatures.wit/1`).
  defp row(:wit_invalid),
    do: {:invalid_argument, "The reagent's WIT could not be read; check its wit/ folder."}

  # The same, with what the validator says is wrong and in which file.
  defp row({:wit_invalid, why}) when is_binary(why),
    do: {:invalid_argument, "The reagent's WIT could not be read: #{why}."}

  # A reagent whose imports' or exports' names do not read whole
  # (`Prima.Wasm.validate/1`'s complete), refused where it is registered.
  defp row({:reagent_unreadable, digest}) when is_binary(digest) do
    if sha256_digest?(digest),
      do:
        {:invalid_argument,
         "The reagent #{digest} names its imports or exports in a form that cannot be read."}
  end

  # The validator could not answer (not installed, not started, killed at
  # its deadline): the reagent is refused unchecked.
  defp row(:reagent_validator_unavailable),
    do:
      {:unavailable, "The reagent could not be checked, so it was not admitted; try again later."}

  defp row({:attestation_failed, cause})
       when cause in [:signer_mismatch, :pinned_signer_unverified],
       do: {:forbidden, "The entry's signer is not the one this run pins."}

  # An entry whose signature or attestation does not verify.
  defp row({:attestation_failed, _what}),
    do: {:forbidden, "The entry's signature could not be verified; signed pulls are required."}

  # A chain's authority refused what the chain asked, in the authority
  # vocabulary's own sentence (`Prima.Authority.Transition.deny_message/1`)
  # after the words a reader of a closed step or a guest's answer matches
  # a denial by.
  defp row({:invoke_denied, reason}) do
    if Prima.Authority.Transition.refusal?(reason),
      do:
        {:forbidden,
         "Denied by chain authority: " <> Prima.Authority.Transition.deny_message(reason)}
  end

  defp row({tag, _detail} = refusal)
       when tag in [:invoke_invalid, :invalid_need] do
    if Prima.Authority.Transition.refusal?(refusal),
      do: {:forbidden, Prima.Authority.Transition.deny_message(refusal)}
  end

  # The consent signals (`Prima.ConsentSignal`).
  defp row({tag, payload} = signal) when is_consent_signal(tag, payload),
    do: {signal_class(tag), Prima.ConsentSignal.message(signal)}

  defp row(:rate_limited), do: {:rate_limited, "Too many requests — slow down and retry"}

  defp row({:rate_limited, retry_after_s}) when is_integer(retry_after_s) and retry_after_s >= 0,
    do: {:rate_limited, "Too many requests; retry in #{retry_after_s} s."}

  defp row(:stream_limit),
    do: {:rate_limited, "Too many open streams — close one and retry"}

  # The two ceilings a sign-in meets minting the person their athanor:
  # how fast strangers arrive, and how many athanors the server holds.
  defp row({:limit_reached, :mint_per_hour, _limit}),
    do:
      {:rate_limited, "This server is admitting new people slowly right now — try again shortly"}

  defp row({:limit_reached, :max_athanors, _limit}),
    do: {:rate_limited, "This server holds as many athanors as it may — ask its operator"}

  # The athanor's storage cap (`Prima.Caps.check_storage/2`): a write it
  # refuses wrote nothing, and room is made by removing something.
  defp row({:limit_reached, :athanor_storage_bytes, cap}) when is_integer(cap),
    do:
      {:invalid_argument,
       "The athanor's storage is at its limit (#{cap} bytes) — remove something first"}

  defp row({:limit_reached, _what, _limit}),
    do: {:rate_limited, "A limit on this account was reached — try again later"}

  # A counted cap whose ceiling or count the store could not answer
  # (`Prima.Caps`): refused, and not the caller's to fix.
  defp row({:cap_unverifiable, key}) when is_atom(key),
    do: {:unavailable, "A limit on this account could not be checked — retry shortly"}

  # A page whose own session a retirement ended, told why
  # (`Cyfr.Bus.Session.reasons/0`), or only that it ended.
  defp row({:session_ended, :denied}),
    do: {:unauthenticated, "Your access to this CYFR was removed, so you were signed out."}

  defp row({:session_ended, :device_removed}),
    do: {:unauthenticated, "This device was removed from your account, so its sign-in ended."}

  defp row({:session_ended, :signed_out}),
    do: {:unauthenticated, "This sign-in was ended. Sign in again to go on."}

  # A page whose session is gone, which no announcement named.
  defp row({:session_ended, :ended}),
    do: {:unauthenticated, "Your sign-in ended. Sign in again to go on."}

  defp row(:invalid_api_key), do: {:unauthenticated, "Invalid API key"}
  defp row(:api_key_revoked), do: {:unauthenticated, "API key has been revoked"}

  # A key a declared restore suspended: it waits for its person, where the
  # restore checklist stands on their pages.
  defp row(:api_key_suspended),
    do:
      {:unauthenticated,
       "This API key waits to be re-enabled, since this CYFR was restored from a backup — " <>
         "open CYFR and press Re-enable beside the key, under This CYFR was restored from a backup"}

  defp row(:invalid_credential),
    do: {:unauthenticated, "The presented credential is not valid — sign in again"}

  defp row(:revoked), do: {:unauthenticated, "The presented credential has been revoked"}

  defp row(reason) when reason in [:expired_token, :expired_credential],
    do: {:unauthenticated, "The presented credential has expired — sign in again"}

  defp row(:no_athanor),
    do: {:unauthenticated, "This credential names no athanor — sign in to one"}

  defp row(:missing_generation),
    do: {:unauthenticated, "This session cannot vouch for its standing — sign in again"}

  defp row(:stale_generation),
    do: {:unauthenticated, "Your standing changed since this session was read — sign in again"}

  # A webhook delivery whose signature was not verified, by its reason.
  # `header` is the header the reason concerns, as the webhook names it:
  # for a mismatch, the timestamp header when the time is signed with the
  # body, else nil; for a missing or malformed signature, the signature
  # header and that timestamp header or nil. Each sentence gives the
  # format a sender signs in and never anything of the secret.
  defp row({:webhook_signature, :missing_signature, {header, timestamp}}),
    do:
      {:unauthenticated,
       "This delivery carries no #{header} header: send sha256=<hex>, the HMAC-SHA256 " <>
         "of #{signed_text(timestamp)} under the webhook's secret, in lowercase hex"}

  defp row({:webhook_signature, :malformed_signature, {header, timestamp}}),
    do:
      {:unauthenticated,
       "The #{header} header is not sha256=<hex>, the HMAC-SHA256 of " <>
         "#{signed_text(timestamp)} under the webhook's secret, in lowercase hex"}

  defp row({:webhook_signature, :missing_timestamp, header}),
    do:
      {:unauthenticated,
       "This webhook requires the #{header} header: the time the delivery is sent, in " <>
         "Unix seconds, signed with the body as <time>.<body>"}

  defp row({:webhook_signature, :malformed_timestamp, header}),
    do: {:unauthenticated, "The #{header} header is not a time in whole Unix seconds"}

  defp row({:webhook_signature, :timestamp_skew, header}),
    do:
      {:unauthenticated,
       "The #{header} header's time is too far from now to accept: sign each delivery " <>
         "with the time it is sent"}

  defp row({:webhook_signature, :signature_mismatch, nil}),
    do:
      {:unauthenticated,
       "The signature does not match: sign the exact body with the webhook's current secret"}

  defp row({:webhook_signature, :signature_mismatch, header}),
    do:
      {:unauthenticated,
       "The signature does not match: sign <time>.<body>, the #{header} header's value, " <>
         "a dot and the exact body, with the webhook's current secret"}

  defp row(:invalid_session), do: {:unauthenticated, "Invalid session token"}

  defp row(:denied), do: {:forbidden, "This account is not admitted on this server"}

  # A minted tincture token presented to mint its own successor.
  defp row(:not_primary), do: {:forbidden, "A minted tincture token cannot mint another"}

  defp row(:ip_not_allowed), do: {:forbidden, "Request IP not in API key allowlist"}
  defp row(:origin_rejected), do: {:forbidden, "Origin not allowed"}

  defp row(:link_peer_invalid),
    do:
      {:invalid_argument,
       "A request through the link names exactly one installation of the CYFR app."}

  defp row(:link_refused),
    do:
      {:forbidden,
       "This installation of the CYFR app is not on this CYFR's device list. A device " <>
         "already in can allow it under Devices, or a person on this CYFR's own machine."}

  defp row(:install_request_invalid),
    do:
      {:invalid_argument,
       "That is not a request from the CYFR app. Paste the whole request it shows, " <>
         "which begins cyfr-join/1/, or type the 16-character code beside it."}

  defp row(:install_code_unknown),
    do:
      {:not_found,
       "No installation of the CYFR app is asking with that code now. Check the code, " <>
         "and that the app is open and trying to connect to this CYFR."}

  defp row(:install_code_ambiguous),
    do:
      {:conflict,
       "Two installations asked with that code, so neither was allowed and both must ask " <>
         "again. Paste the whole request instead of typing the code."}

  defp row(:link_unavailable),
    do:
      {:unavailable,
       "This CYFR's link is not connected yet, so an invitation cannot be made now. " <>
         "Try again in a minute."}

  # The joining surface's sockets at their bound (`CyfrWeb.Ingress`): the
  # newcomer waits, and nobody who is in is refused.
  defp row(:joining_full),
    do: {:rate_limited, "Too many people are joining this CYFR at once. Try again in a minute."}

  # One joining computer's own bounds there, its requests a minute and its
  # sockets at once (`CyfrWeb.Ingress`): its own asks, never told as other
  # people's.
  defp row(:asking_too_often),
    do:
      {:rate_limited, "This computer asked this CYFR too often just now. Try again in a minute."}

  defp row(:install_listed),
    do: {:conflict, "That installation of the CYFR app is already on this CYFR's device list."}

  defp row(:install_removed),
    do:
      {:forbidden,
       "That installation of the CYFR app was removed from this CYFR. Whoever removed it " <>
         "can allow it again under Devices; then allow its request."}

  defp row(:frame_request), do: {:forbidden, "A request made by a frame is refused"}

  # A context that was admitted, whose later action its standing no
  # longer covers. A credential presented and refused is `:unauthenticated`.
  defp row(:not_standing),
    do: {:forbidden, "The credential behind this request no longer stands"}

  defp row(:auth_provider_error),
    do: {:unavailable, "Authentication service unavailable — retry shortly"}

  defp row(reason) when reason in @transport_invalid,
    do: {:invalid_argument, "The request could not be read"}

  defp row(:method_not_found), do: {:not_found, "Unknown method"}

  defp row({:unknown_tool, name}) when is_binary(name),
    do: {:not_found, "Unknown tool: #{name}"}

  # A `server:tool` name no external server of the caller's athanor
  # answers (`Sanctum.Proxy`).
  defp row(:not_external), do: {:not_found, "Unknown tool"}

  defp row(:database_error),
    do: {:unavailable, "The store could not answer — retry shortly"}

  # A read that is refused answers as absent, so nothing about the row
  # leaks; `:not_found` is the same answer.
  defp row(reason) when reason in [:forbidden, :not_found], do: {:not_found, "Not found"}

  # A tincture invocation's outcomes (`Opus.invoke_tincture/3`).
  defp row(:invalid_params), do: {:invalid_argument, "The request's arguments are not valid"}

  # More than one active profile answers the route: nothing says which.
  defp row({:ambiguous, ids}) when is_list(ids),
    do: {:conflict, "The reference matches more than one tincture."}

  defp row(:service_unavailable),
    do: {:unavailable, "The service is unavailable — retry shortly"}

  # The door's refusal of a person or an account at a sign-in
  # (`Sanctum.Door`): one sentence whichever entry refused, so a stranger
  # learns nothing of the list. A door that could not be read is an
  # outage, never a refusal.
  defp row({:door, :unavailable}), do: row(:unavailable)

  defp row({:door, reason}) when reason in [:denied, :not_allowed],
    do: {:forbidden, "This CYFR has not let you in. Whoever runs it can let you in."}

  # The door's refusal at a sign-in, by the @name of the account that
  # signed (`Sanctum.SignIn`): one sentence whichever entry refused.
  defp row({:not_invited, name}) when is_binary(name),
    do:
      {:forbidden, "@#{name} is not invited to this CYFR. Ask whoever runs it for an invitation."}

  defp row({:not_invited, nil}),
    do:
      {:forbidden,
       "This account is not invited to this CYFR. Ask whoever runs it for an invitation."}

  # An invitation for one person, opened by another account or checked
  # without an answer (`Sanctum.Invitations.named/3`): the invitation is
  # left unspent.
  defp row({:invitation_for, name, {:another, as}}) when is_binary(name) and is_binary(as),
    do: {:forbidden, "This invitation is for @#{name}, and you are signed in as @#{as}."}

  defp row({:invitation_for, name, {:another, nil}}) when is_binary(name),
    do:
      {:forbidden, "This invitation is for @#{name}, and you are signed in with another account."}

  defp row({:invitation_for, name, :unheld}) when is_binary(name),
    do:
      {:forbidden,
       "This invitation is only for @#{name}, and nobody has that @name yet. " <>
         "Get @#{name} first, then open the invitation again."}

  defp row({:invitation_for, name, :unchecked}) when is_binary(name),
    do:
      {:unavailable,
       "This CYFR could not check that you are @#{name}: the registry did not answer in " <>
         "time. Try again in a moment."}

  defp row({:invitation_for, name, :malformed}) when is_binary(name),
    do:
      {:unavailable,
       "This CYFR could not check that you are @#{name}: the registry's answer could not be " <>
         "read. Try again later."}

  defp row({:invitation_for, name, :busy}) when is_binary(name),
    do:
      {:rate_limited,
       "This CYFR could not check that you are @#{name}: too many people are joining at " <>
         "once. Try again in a minute."}

  # An answer to a sign-in request this CYFR refused: spent, expired, for
  # another browser or channel, or not signed by a key the account lists.
  # The precise reason is the log's, never the answer's.
  defp row(:answer_refused),
    do: {:unauthenticated, "That sign-in answer was not accepted. Sign in again."}

  # A pending confirmation a proof or a cancel came too late for: already
  # confirmed, consumed, cancelled, withdrawn or expired, or gone. Its
  # change may have been made by its asker's repeat, so the sentence says
  # only that this answer changed nothing, which is true of every end.
  defp row(:not_pending),
    do:
      {:conflict,
       "This request is no longer waiting for a confirmation, so this answer changed nothing."}

  # A setup token that is not the CYFR's current one, or one spent: it
  # opens nothing, whoever presents it. Its reader may be a CYFR's first
  # person or one more administrator, whose link was replaced, or one of
  # its people.
  defp row(:setup_closed),
    do:
      {:forbidden,
       "This setup link no longer works. Ask whoever gave it to you for a new one. If this " <>
         "CYFR has let you in already, sign in with your passkey, a device you connected, or " <>
         "a sign-in method you linked."}

  # A device's hello at a CYFR its person removed it from: it stays out
  # until they allow it again there (`Sanctum.Pairing.allow_again/2`).
  defp row(:removed_here),
    do:
      {:forbidden,
       "This device was removed from this CYFR. To use it here again, press Allow again " <>
         "beside it in Settings, under Devices, signed in here another way."}

  # An admission other than setup onto a CYFR with no person:
  # its first person is its administrator, made only by its setup.
  defp row(:not_set_up),
    do: {:setup_required, "This CYFR is not set up yet. Its operator opens the setup link first."}

  # A linked sign-in method no person here holds: a method unlocks a person
  # and never makes one.
  defp row(:no_person),
    do:
      {:not_found,
       "No one here signs in with this account. Sign in another way, then link it in Settings."}

  # An invitation code that admits no one: unknown, expired, redeemed,
  # revoked, or issued by someone who has since lost the seat or the
  # standing it was issued under. One answer for all of them.
  defp row(:invitation_invalid),
    do:
      {:not_found,
       "This invitation can no longer be used. Ask whoever invited you for a new one."}

  # More sign-ins begun from one address than its one bound takes
  # (`Sanctum.SignIn.request/4`): a page's or a device's at the browser
  # address alike.
  defp row(:sign_ins_from_here),
    do: {:rate_limited, "Too many sign-ins from here. Try again in a minute."}

  # A handle the registry answers no one for, a reserved one included.
  defp row(:handle_not_found),
    do: {:not_found, "No one has that @name yet: check the spelling, or ask them to get one."}

  # An account whose head this CYFR could not read fresh within its
  # bound: the person's work here pauses and their session stands, so it
  # is no sign-out and no denial.
  defp row(:identity_stale),
    do: {:unavailable, "Your account could not be checked just now; try again shortly."}

  # An account its directory answered gone: every binding of it here is
  # retired and nothing binds again, so it is a denial, never a pause.
  defp row(:identity_gone),
    do: {:forbidden, "This account has been closed. It can no longer sign in here."}

  # A write that binds a key named an account head that moved while it was
  # decided (the issuance fence): nothing was written, and the next try
  # reads the account as it stands now.
  defp row(:stale_head),
    do:
      {:conflict,
       "Your account's keys changed while this was being checked. Nothing was changed; try " <>
         "again."}

  defp row(:execution_failed), do: {:internal, "The execution failed"}

  # Webhook ingress.
  defp row(:missing_idempotency_key),
    do: {:invalid_argument, "This webhook requires an idempotency key on every delivery"}

  defp row(:unsupported_content_type),
    do: {:invalid_argument, "Unsupported content type — send the delivery as application/json"}

  # The endpoint's parsers: a multipart body is refused before it is read.
  defp row(:multipart_refused), do: {:invalid_argument, "This endpoint takes no multipart bodies"}

  # A socket transport's body, bounded before the transport reads any of it.
  defp row(:socket_body_too_large),
    do: {:invalid_argument, "The request body exceeds the size limit"}

  defp row(:socket_body_length_required),
    do: {:invalid_argument, "The request body's length must be declared"}

  defp row(:internal_error), do: {:internal, "Internal error"}

  defp row(:missing_grant),
    do: {:internal, "The execution's standing could not be read"}

  defp row(:attempt_not_owner),
    do: {:conflict, "This attempt no longer owns the execution"}

  defp row(:conflict), do: {:conflict, "Another change landed first — read again and retry"}

  # A run an API key narrowed to named tools may not start
  # (`Sanctum.ApiKey.admit_tool/2`).
  defp row(:key_tool_not_named),
    do:
      {:forbidden,
       "This API key may run only the tools named when it was made, and this is not one of them."}

  defp row(reason) when reason in @barrier_conflicts,
    do: {:conflict, "The parent execution moved on — the child was not admitted"}

  defp row({:payload_not_retained, _why}),
    do: {:unavailable, "The payload this needs is no longer retained"}

  defp row(:not_cancellable), do: {:conflict, "The execution can no longer be cancelled"}

  # A root admitted under an id its caller minted, which another run's row
  # already has: nothing was admitted.
  defp row(:execution_id_taken),
    do: {:conflict, "Another run already has this run's id — nothing was started"}

  defp row(:replayed), do: {:conflict, "This call was already answered"}

  defp row({:slot_refused, sentence}) when is_binary(sentence), do: {:conflict, sentence}

  # `Prima.Slots` refusals.
  defp row(reason) when reason in [:capacity, :key_cap, :key_unreaped],
    do: {:rate_limited, "The server is at capacity — retry shortly"}

  defp row(:timeout), do: {:timeout, "The call timed out"}
  defp row(:cancelled), do: {:cancelled, "The call was cancelled"}

  defp row(reason) when reason in @turn_conflicts,
    do: {:conflict, "The turn moved on — read the thread again and retry"}

  defp row({:no_claim, _id}), do: {:conflict, "The thread's claim moved on — read it again"}

  defp row(reason) when reason in @turn_internal,
    do: {:internal, "The turn's record refused the write"}

  defp row({:execution_not_in, _from}),
    do: {:internal, "The execution is not in the state the write expected"}

  defp row(reason) when reason in @turn_not_found, do: {:not_found, "Not found"}
  defp row(:empty), do: {:invalid_argument, "The message is empty"}

  # A send's own limits.
  defp row(:storage_full),
    do: {:rate_limited, "The athanor's storage is full — free some space and retry"}

  # A file a delivery names whose bytes are gone (`Aqua.Attachments.carried/3`).
  defp row(:attachment_missing), do: {:not_found, "A file it carried is no longer kept"}

  defp row(:storage_unverifiable),
    do: {:unavailable, "The athanor's storage use could not be read — retry shortly"}

  # The home's storage reserve is depleted (`Arca.StorageReserve`): what
  # Arca's write gate refuses, and the gate's refusal of every operation
  # but a read and one that takes authority away.
  defp row({:unavailable, :storage_reserve}),
    do:
      {:unavailable,
       "This CYFR is nearly out of storage: until space is freed it accepts only reads " <>
         "and changes that take authority away, such as signing out or revoking"}

  defp row(:context_too_long),
    do: {:invalid_argument, "The thread is longer than the model accepts"}

  defp row(:too_many_attachments), do: {:invalid_argument, "Too many attachments"}
  defp row(:attachment_too_large), do: {:invalid_argument, "An attachment is too large"}
  defp row(:storage_error), do: {:internal, "Storage failed"}

  defp row(reason) when is_map_key(@access, reason), do: Map.fetch!(@access, reason)

  # An access code carried with its payload, as the boot's resolver answers
  # it, reads as the same row.
  defp row({reason, payload})
       when is_map_key(@access, reason) and is_map(payload) and map_size(payload) == 0,
       do: Map.fetch!(@access, reason)

  # How the server is reached, as the boot reads it (`Cyfr.RuntimeConfig.resolve_access/1`):
  # each sentence names what is wrong and the command that writes it right.
  # Every payload is a setting's name or its non-secret value.
  defp row({:access_unknown_browser, %{value: value}}) when is_binary(value),
    do:
      {:invalid_argument,
       "CYFR_BROWSER is `#{value}`; it must be `none`, `tailnet`, `domain` or `proxy`. Run " <>
         "`cyfr access browser <kind>` to set it with the address it implies."}

  defp row({:access_none_mismatch, %{key: key, value: value}})
       when key in ["CYFR_HOST", "CYFR_PUBLIC_URL"] and is_binary(value) do
    what = "#{key} is `#{value}`"

    {:invalid_argument,
     "CYFR_BROWSER is `none`, which serves this computer alone at its private address, " <>
       "but #{what}. Run `cyfr access browser none` to write the matching settings, or " <>
       "`cyfr access browser tailnet|domain|proxy` to reach it from other devices."}
  end

  defp row({:access_tailnet_host_invalid, payload}) when is_map(payload) do
    what =
      case payload do
        %{host: host} when is_binary(host) -> "CYFR_HOST `#{host}` is not"
        _ -> "CYFR_HOST is not set to"
      end

    {:invalid_argument,
     tailnet_sentence("#{what} a tailnet machine name (<machine>.<tailnet>.ts.net)")}
  end

  defp row({:access_tailnet_node_invalid, payload}) when is_map(payload) do
    what =
      case payload do
        %{value: value} when is_binary(value) ->
          "CYFR_TAILNET_NODE_ID `#{value}` is malformed"

        _ ->
          "CYFR_TAILNET_NODE_ID is missing"
      end

    {:invalid_argument, tailnet_sentence(what)}
  end

  # A proxy's host with the default port written out: the one fault a
  # browser address of that host has, named with what to write instead.
  defp row({:access_domain_host_invalid, %{browser: "proxy", host: host, port: "443"}})
       when is_binary(host) do
    name = String.replace_suffix(host, ":443", "")

    {:invalid_argument,
     "CYFR_BROWSER is `proxy`, but CYFR_HOST `#{host}` writes out port 443, which a browser " <>
       "leaves out of the address, so no page's origin would match it. Run `cyfr access " <>
       "browser proxy --domain #{name}`, which writes CYFR_HOST without the port."}
  end

  defp row({:access_domain_host_invalid, %{browser: browser} = payload})
       when browser in ["domain", "proxy"] do
    what =
      case payload do
        %{host: host} when is_binary(host) -> "CYFR_HOST `#{host}` is not"
        _ -> "CYFR_HOST is not set to"
      end

    {:invalid_argument,
     "CYFR_BROWSER is `#{browser}`, but #{what} a public domain name (not localhost, an IP " <>
       "address or a ts.net name). Run `cyfr access browser #{browser} --domain <your domain>`."}
  end

  defp row({:access_public_url_mismatch, %{browser: browser, expected: expected} = payload})
       when browser in ["tailnet", "domain", "proxy"] and is_binary(expected) do
    now =
      case payload do
        %{value: url} when is_binary(url) -> "it is `#{url}`"
        _ -> "it is not set"
      end

    {:invalid_argument,
     "CYFR_PUBLIC_URL must be exactly #{expected} when CYFR_BROWSER is `#{browser}`; #{now}. " <>
       "Run `cyfr access browser #{browser}` to rewrite both."}
  end

  defp row({:access_key_outside_browser, %{key: key, browser: browser, needs: needs}})
       when key in ["CADDY_ACME_EMAIL", "CYFR_TAILNET_NODE_ID", "CYFR_PROXY_PUBLISH"] and
              browser in ["none", "tailnet", "domain", "proxy"] and
              needs in ["tailnet", "domain", "proxy"],
       do:
         {:invalid_argument,
          "`#{key}` is set, but only `#{needs}` uses it (CYFR_BROWSER is `#{browser}`). " <>
            "Remove it, or run `cyfr access browser #{needs}`."}

  defp row({:access_source_conflict, %{key: key, file_value: file, process_value: process}})
       when is_binary(key) and is_binary(file) and is_binary(process) do
    there = if process == "", do: "blank", else: "`#{process}`"

    {:conflict,
     "`#{key}` is `#{file}` in .env and #{there} in this process's environment; CYFR is " <>
       "reached one way. Remove one of them."}
  end

  defp row({:access_bind_not_loopback, %{address: address}}) when is_binary(address),
    do:
      {:forbidden,
       "CYFR_BIND_ADDRESS `#{address}` is not a loopback address, so other machines could " <>
         "reach CYFR's loopback listener. Bind 127.0.0.1 or ::1; to reach CYFR from " <>
         "other devices, give it a browser address with `cyfr access browser`."}

  defp row({:access_setting_invalid, %{key: key, value: value} = payload})
       when map_size(payload) == 2 and is_map_key(@access_setting_forms, key) and
              is_binary(value),
       do:
         {:invalid_argument,
          "`#{key}` is `#{value}`, which is not #{Map.fetch!(@access_setting_forms, key)}. " <>
            "Nothing started. Correct it, or remove it to take the default."}

  # The proxy listener on the loopback listener's port, at an address the
  # loopback listener's overlaps, where it could not bind.
  defp row(
         {:access_setting_invalid,
          %{key: "CYFR_PROXY_PORT", value: value, address: address, bind: bind, port: port} =
            payload}
       )
       when map_size(payload) == 5 and is_binary(value) and is_binary(address) and
              is_binary(bind) and is_binary(port),
       do:
         {:invalid_argument,
          "`CYFR_PROXY_PORT` is `#{value}` on `#{address}`, and the loopback listener takes " <>
            "CYFR_PORT `#{port}` on `#{bind}`: the proxy listener's port must differ from the " <>
            "loopback listener's on the same address. Nothing started. Set CYFR_PROXY_PORT to " <>
            "another port."}

  # The proxy listener published at the loopback listener's own
  # publication, 127.0.0.1 on CYFR_PORT, where Docker could not publish it.
  defp row(
         {:access_setting_invalid,
          %{key: "CYFR_PROXY_PUBLISH", value: value, port: port} = payload}
       )
       when map_size(payload) == 3 and is_binary(value) and is_binary(port),
       do:
         {:invalid_argument,
          "`CYFR_PROXY_PUBLISH` is `#{value}`, where the loopback listener is published " <>
            "already (127.0.0.1 on CYFR_PORT `#{port}`). Nothing started. Publish the proxy " <>
            "listener at another port."}

  # A value no rule can read: its name alone, never its bytes.
  defp row({:access_setting_invalid, %{key: key} = payload})
       when is_binary(key) and map_size(payload) == 1,
       do:
         {:invalid_argument,
          "`#{key}` is not valid UTF-8 text. Nothing started. Correct it, or remove it."}

  # A `cyfr access browser` option given for a kind that takes none of it.
  defp row({:access_option_outside_browser, %{option: option, browser: browser}})
       when is_map_key(@access_option_refused, {option, browser}) do
    {kinds, kind} = Map.fetch!(@access_options, option)

    {:invalid_argument,
     "`#{option}` is for #{kinds}, and this command chooses `#{browser}`. Nothing was " <>
       "changed. Run it again without `#{option}`, or run `cyfr access browser #{kind}` with it."}
  end

  # A proxy trust .env takes from another variable, which the caller's
  # environment would choose: the trust is .env's own word alone.
  defp row({:access_trust_interpolated, %{key: key} = payload})
       when key in ["CYFR_TRUSTED_PROXY_CIDRS", "CYFR_TRUSTED_PROXY_HOPS"] and
              map_size(payload) == 1,
       do:
         {:invalid_argument,
          "`#{key}` in .env takes its value from another variable, and the proxy listener " <>
            "trusts only what .env itself says. Nothing was started or changed. Write the " <>
            "value itself in .env, with no `$` and not as a bare name."}

  defp row({:tailnet_node_id_unsupported, %{value: value}}) when is_binary(value),
    do:
      {:invalid_argument,
       "Tailscale reported a machine identity CYFR cannot store (`#{value}`). How CYFR " <>
         "is reached was not changed. Report this with your Tailscale version."}

  defp row({:compose_env_refused, %{key: "COMPOSE_" <> _ = key}}),
    do:
      {:invalid_argument,
       "`.env` sets `#{key}`, which Docker Compose would read to choose this stack's files, " <>
         "project or services behind cyfr's back. Nothing started. Remove it; cyfr chooses " <>
         "them from CYFR_BROWSER."}

  # A .env line Docker Compose does not read: cyfr neither reads nor
  # writes a file it cannot read as compose does, and names the line,
  # never its text, which may hold a secret.
  defp row({:compose_env_refused, %{line: line} = payload})
       when is_binary(line) and map_size(payload) == 1,
       do:
         {:invalid_argument,
          "Line #{line} of `.env` does not read as Docker Compose reads it, so cyfr cannot " <>
            "read or change .env as compose would. Nothing was changed. Correct that line, " <>
            "then run the command again."}

  # A compose file that would change, behind .env, how the home is
  # reached: an access setting assigned in the service's own environment, a name
  # written with `$` in any service's environment, which cyfr does not
  # resolve, or a service that does not read .env at all.
  defp row({:compose_override_refused, %{file: file, service: service, key: key} = payload})
       when map_size(payload) == 3 and is_binary(file) and is_binary(service) and is_binary(key),
       do:
         {:invalid_argument,
          "`#{file}` sets `#{key}` in the `#{service}` service's environment, where it would " <>
            "override how .env says CYFR is reached. Nothing started. Remove `#{key}` " <>
            "from `#{file}`; .env alone holds it, and `cyfr access` writes it."}

  defp row(
         {:compose_override_refused,
          %{file: file, service: service, key: key, why: :interpolated} = payload}
       )
       when map_size(payload) == 4 and is_binary(file) and is_binary(service) and
              is_binary(key),
       do:
         {:invalid_argument,
          "`#{file}` names `#{key}` in the `#{service}` service's environment, a name with " <>
            "`$` in it, which cyfr cannot check before Docker Compose reads it. Nothing " <>
            "started. Write the name in `#{file}` without `$`."}

  defp row({:compose_override_refused, %{file: file, service: service} = payload})
       when map_size(payload) == 2 and is_binary(file) and is_binary(service),
       do:
         {:invalid_argument,
          "`#{file}` does not give the `#{service}` service .env through its env_file, so it " <>
            "would not read how CYFR is reached. Nothing started. Add `env_file: .env` " <>
            "to the `#{service}` service in `#{file}`, as the shipped docker-compose.yml has it."}

  # The access engine's refusals and outcomes, in the words `cyfr access`
  # prints them. A sentence that follows a change that may have landed
  # says so and names the recovery, never a bare "try again".
  defp row({:access_busy, %{holder: holder, pid: pid, until: until}})
       when is_binary(holder) and is_binary(pid) and is_binary(until),
       do:
         {:conflict,
          "Another cyfr command holds CYFR's lock (`#{holder}`), or a docker command it " <>
            "started is still running (watchdog pid `#{pid}`, which ends by `#{until}` at the " <>
            "latest). Nothing was changed. Wait until it has finished, then run this command " <>
            "again; if the holder was interrupted, run `cyfr access --resume` after that time."}

  # The holder itself, between its docker commands, named with its pid
  # where its record or the kernel's lock table gives one.
  defp row({:access_busy, %{holder: holder} = payload})
       when map_size(payload) == 1 and is_binary(holder),
       do:
         {:conflict,
          "Another cyfr command holds CYFR's lock (`#{holder}`). Nothing was changed. Wait " <>
            "until it has finished, then run this command again."}

  defp row({:access_busy, %{holder: holder, pid: pid} = payload})
       when map_size(payload) == 2 and is_binary(holder) and is_binary(pid),
       do:
         {:conflict,
          "Another cyfr command holds CYFR's lock (`#{holder}`, pid `#{pid}`). Nothing was " <>
            "changed. Wait until it has finished, then run this command again."}

  # A tailnet join whose command has ended, still waiting for its approval
  # until its own deadline.
  defp row({:access_busy, %{join_id: join_id, until: until} = payload})
       when map_size(payload) == 2 and is_binary(join_id) and is_binary(until),
       do:
         {:conflict,
          "A tailnet join (`#{join_id}`) is still waiting for this machine's approval, until " <>
            "`#{until}` at the latest. Nothing was changed. Approve the machine with the link " <>
            "that join printed, or wait until then, and run this command again."}

  defp row({:access_stale, %{words: words}}) when is_binary(words),
    do:
      {:conflict,
       "How CYFR is reached changed after the change was shown to you (it is now: " <>
         "#{words}). Nothing was changed. Run the command again to review the change."}

  defp row({:access_unchanged, %{address: address}}) when is_binary(address),
    do:
      {:invalid_argument, "CYFR is already reached that way, at #{address}. Nothing was changed."}

  defp row({:access_invalid, %{input: input, kind: kind, rule: rule}})
       when is_binary(input) and is_map_key(@access_input_kinds, kind) and is_binary(rule),
       do:
         {:invalid_argument,
          invalid_input(input, kind, rule) <>
            " Nothing was changed. Correct it and run the command again."}

  defp row({:tailnet_https_off, %{name: name}}) when is_binary(name),
    do:
      {:setup_required,
       "This machine joined your tailnet as `#{name}`, but your tailnet has HTTPS " <>
         "certificates turned off, and CYFR needs them. How CYFR is reached was " <>
         "not changed. Turn on HTTPS on the DNS page of the Tailscale admin console, then " <>
         "run `cyfr access browser tailnet` again, which uses this machine as it is. If you do not " <>
         "want it in your tailnet, remove `#{name}` on the Machines page of the admin console."}

  defp row({:tailnet_active, %{name: name}}) when is_binary(name),
    do:
      {:conflict,
       "CYFR is already on your tailnet as `#{name}`. Nothing was changed. To give it " <>
         "another name, run `cyfr access browser none`, then `cyfr access browser tailnet --new-node`, and " <>
         "remove `#{name}` on the Machines page of the Tailscale admin console."}

  defp row({:tailnet_name_changed, %{frozen: frozen, now: now}})
       when is_binary(frozen) and is_binary(now),
       do:
         {:conflict,
          "The machine's tailnet name or identity changed from `#{frozen}` to `#{now}` after " <>
            "the change was shown. Nothing was changed. Run the command again to review it."}

  defp row({:tailnet_node_mismatch, %{node: node, env: env}})
       when is_binary(node) and is_binary(env),
       do:
         {:conflict,
          "This machine's tailnet identity is `#{node}`, but .env says CYFR is " <>
            "`#{env}`, so it is not being served on your tailnet: it answers on this machine " <>
            "only, and nothing else was changed. Run `cyfr access browser tailnet`, which offers to " <>
            "move CYFR to https://#{node} after you confirm."}

  defp row({:docker_unavailable, %{reason: why}}) when is_binary(why),
    do:
      {:unavailable,
       "Docker did not answer (#{why}) before the change was accepted. Nothing was changed. " <>
         "Start Docker, then run the command again."}

  defp row({:access_rolled_back, %{new: new, old: old, reason: why} = payload})
       when map_size(payload) == 3 and is_binary(new) and is_binary(old) and is_binary(why),
       do:
         {:conflict,
          "CYFR could not start as #{new} (#{why}). What it started was stopped and " <>
            "checked stopped, and CYFR was put back: it is reached as before, #{old}, and " <>
            "running. Fix what the reason names, then run the command again."}

  # Put back as before, but the old head's tailnet machine is not ready to
  # serve it, so it answers on this machine only, and why.
  defp row({:access_rolled_back, %{new: new, old: old, reason: why, local: local} = payload})
       when map_size(payload) == 4 and is_binary(new) and is_binary(old) and is_binary(why) and
              is_map_key(@rolled_back_local, local) do
    {because, next} = Map.fetch!(@rolled_back_local, local)

    {:conflict,
     "CYFR could not start as #{new} (#{why}). What it started was stopped and checked " <>
       "stopped, and CYFR was put back as before, #{old}, but it answers on this machine " <>
       "only, because #{because}. Fix what the reason names, then run the command again; " <>
       "#{next}."}
  end

  defp row({:access_failed, %{new: new, env: env}}) when is_binary(new) and is_binary(env),
    do:
      {:unavailable,
       "CYFR could not start as #{new}, nor as before; cyfr and the proxy services a " <>
         "browser address starts were stopped and checked stopped, and the rest of the " <>
         "stack was left as it was. .env says: #{env}. Run `cyfr up` to start it as .env says, or " <>
         "`cyfr access browser <kind>` to choose again."}

  # A switch interrupted, then recovered after .env was edited meanwhile:
  # what the recovery did, in the one order it does it, and the next step.
  defp row({:access_env_edited, %{then: "started", env: env} = payload})
       when map_size(payload) == 2 and is_binary(env),
       do:
         {:conflict,
          env_edited() <>
            " CYFR stopped the stack, checked it stopped, left .env as edited, and started " <>
            "CYFR as it says: #{env}. If that is not how CYFR should be reached, run " <>
            "`cyfr access browser <kind>`."}

  defp row({:access_env_edited, %{then: "not_running", env: env} = payload})
       when map_size(payload) == 2 and is_binary(env),
       do:
         {:conflict,
          env_edited() <>
            " CYFR stopped the stack, checked it stopped, and left .env as edited, which says: " <>
            "#{env}. The stack was not running, so nothing was started. Run `cyfr up` to start " <>
            "it as .env says, or `cyfr access browser <kind>` to choose again."}

  defp row({:access_env_edited, %{then: "failed", env: env} = payload})
       when map_size(payload) == 2 and is_binary(env),
       do:
         {:conflict,
          env_edited() <>
            " CYFR stopped the stack, checked it stopped, and left .env as edited, but " <>
            "CYFR did not start as it says (#{env}), and everything is stopped. Fix .env, then " <>
            "run `cyfr up`, or run `cyfr access browser <kind>` to choose again."}

  defp row({:access_env_edited, %{then: "incoherent"} = payload}) when map_size(payload) == 1,
    do:
      {:conflict,
       env_edited() <>
         " CYFR stopped the stack, checked it stopped, and left .env as edited; nothing was " <>
         "started, because .env no longer says one coherent way CYFR is reached. Run " <>
         "`cyfr up` to see what is wrong with it, or `cyfr access browser <kind>` to choose again."}

  defp row({:access_uncertain, %{observed: observed}}) when is_binary(observed),
    do:
      {:uncertain,
       "CYFR could not be brought to a known state: #{observed} were still running " <>
         "after the stop. It may be partly reachable. Nothing more was done. On the machine, " <>
         "run `cyfr access --resume`, which stops what is running, checks, and starts " <>
         "CYFR as .env says; if it reports the same, run `cyfr down`, check `docker ps`, " <>
         "then `cyfr up`."}

  defp row({:access_outcome_unknown, %{reason: why}}) when is_binary(why),
    do:
      {:uncertain,
       "This command lost track of the change before it finished (#{why}), so it may have " <>
         "been applied. Do not ask for it again: run `cyfr access --resume`, which finishes it " <>
         "under the lock and reports what happened."}

  # An outside source's own words for why it failed (`outside?/1`), read
  # as a producer's sentence is.
  defp row({:outside_error, message}) when is_binary(message),
    do: {:internal, Prima.Sanitizer.sanitize(message)}

  # A crafted sentence a producer returned as a bare binary: internal,
  # and its words as they are.
  defp row(reason) when is_binary(reason), do: {:internal, Prima.Sanitizer.sanitize(reason)}

  defp row(_reason), do: nil

  # What a webhook's signature is over: the body, or, where the webhook
  # names a timestamp header, the time and the body as `<time>.<body>`.
  defp signed_text(nil), do: "the body"

  defp signed_text(timestamp),
    do: "<time>.<body> (the #{timestamp} header's value, a dot and the exact body)"

  defp env_edited,
    do:
      "A change of how CYFR is reached was interrupted, and .env was edited before the " <>
        "change finished."

  defp tailnet_sentence(what),
    do:
      "CYFR_BROWSER is `tailnet`, but #{what}. Run `cyfr access browser tailnet`, which reads both from " <>
        "Tailscale."

  defp signal_class(:confirmation_required), do: :confirmation_required

  defp sha256_digest?(digest), do: Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, digest)

  defp harness(member, :not_admitted),
    do: {:forbidden, "#{member} may not start for this work any more."}

  defp harness(member, {:not_admitted, :working}),
    do: {:forbidden, "#{member} may not go on with this work any more."}

  defp harness(member, :unreached),
    do: {:unavailable, "#{member} could not be reached: its program did not open."}

  defp harness(member, :start_failed), do: {:unavailable, "#{member} could not start."}

  defp harness(member, {:start_failed, :died}),
    do: {:unavailable, "#{member} stopped before it started."}

  defp harness(member, {:start_failed, :session}),
    do: {:unavailable, "#{member} could not start: this thread's session could not be read."}

  defp harness(member, {:start_failed, :over}),
    do: {:unavailable, "#{member} could not start over."}

  defp harness(member, {:start_failed, :restart}),
    do: {:unavailable, "#{member} could not go on after a restart."}

  defp harness(member, {:start_failed, :unstarted}),
    do: {:unavailable, "#{member} did not start."}

  # A start that failed for a reason its program's driver, CYFR's start
  # clock or the service named (`Aqua.Harness.Program`): what happened,
  # then what the person can do from where they read it. `then` says what
  # starts the member again there (`Aqua.Loop.Turn.again/1`): a message in
  # the thread (`:message`), asking it again (`:ask`, a crew member's job),
  # or nothing that reader can do (`:none`, a schedule's or another
  # source's turn).
  # What stands in the thread for good: what to do about it is said beside
  # its offer while that stands (`Aqua.Tape.end_line/2`).
  defp harness(member, {:start_failed, :uncertain, then}) when then in [:message, :ask, :none],
    do: {:unavailable, "#{member} couldn't reopen this thread."}

  defp harness(member, {:start_failed, why, then}) when then in [:message, :ask, :none] do
    case start_failed(member, why) do
      {said, :again} -> {:unavailable, said <> again(member, then)}
      {said, nil} -> {:unavailable, said}
      {said, action} when is_binary(action) -> {:unavailable, said <> " " <> action}
      nil -> nil
    end
  end

  defp harness(member, {:start_unfit, options}) when is_list(options) do
    if Enum.all?(options, &is_binary/1) do
      {:invalid_argument,
       "#{member} could not start with what this work gives it: one of its options " <>
         "(#{Enum.join(options, ", ")}), its instructions or its tools is not one it takes."}
    end
  end

  defp harness(member, :work_refused),
    do: {:conflict, "#{member} could not be given this work."}

  defp harness(member, {:work_refused, text}) when is_binary(text),
    do: {:conflict, "#{member} could not be given this work: #{text}"}

  defp harness(member, {:post_refused, :gone}),
    do:
      {:conflict,
       "#{member} could not be given this message: a thread it came from has since been deleted."}

  defp harness(member, {:post_refused, text}) when is_binary(text),
    do: {:conflict, "#{member} refused the message: #{text}"}

  defp harness(member, :foreign_ask),
    do: {:forbidden, "#{member} asked for a tool for other work than this, so it was stopped."}

  defp harness(member, :uncertain),
    do:
      {:uncertain,
       "#{member} was interrupted after it was handed your last message, and it is not " <>
         "handed that message again. Send a message to go on."}

  # A question of the program's own that no driver answers for the person.
  # A question no one can answer from here, by the program's own title.
  defp harness(_member, {:asked, program}) when is_binary(program),
    do: {:unavailable, "#{program} asked a question and stopped before you could answer."}

  defp harness(_member, {:not_answered, program}) when is_binary(program),
    do: {:timeout, "#{program}'s question went unanswered, so the work stopped."}

  defp harness(member, :ended), do: {:unavailable, "#{member} stopped before it finished."}

  # A turn of what a program began by itself that found none of it.
  defp harness(member, :unheard),
    do:
      {:unavailable,
       "What #{member} went on with by itself ended before it said anything: its program " <>
         "ended, or its sign-in or settings changed."}

  defp harness(member, {:ended, stop}) when is_binary(stop),
    do: {:unavailable, "#{member} stopped before it finished (#{stop})."}

  defp harness(member, {:silent, minutes}) when is_integer(minutes),
    do: {:timeout, "#{member} said nothing for #{minutes} minutes, so its work here ended."}

  defp harness(member, {:silent, minutes, running}) when is_integer(minutes) and is_list(running),
    do:
      {:timeout,
       "#{member} said nothing for #{div(minutes, 60)} hours while it was still running " <>
         "#{Enum.join(running, ", ")}, so its work here was stopped."}

  defp harness(member, :forgotten),
    do:
      {:conflict,
       "#{member} stopped: its record of this thread was removed while it worked. Send a " <>
         "message to start over."}

  # A usage or rate limit, as a program's driver or a model reagent names
  # it: that it answers again, what another model is worth and where one is
  # chosen, then the words as below, which say when it lifts where known.
  defp harness(member, {:provider, limited, text})
       when limited in ["rate_limited", "rate-limited"] and is_binary(text) do
    {class, said} = harness(member, {:provider, "limit", text})

    {class,
     "#{member} reached a usage or rate limit. It answers again once the limit lifts. Another " <>
       "model may meet the same limit; to try one, press Edit on the crew member's row on the " <>
       "Aqua page. " <> said}
  end

  # A plan's, a credit's or a spending limit used up, which waiting a moment
  # does not lift.
  defp harness(member, {:provider, "usage_limited", text}) when is_binary(text) do
    {class, said} = harness(member, {:provider, "limit", text})

    {class,
     "#{member} used up what its plan or key allows. It answers again once that resets or is " <>
       "raised; to use another program or key, press Edit on the crew member's row on the Aqua " <>
       "page. " <> said}
  end

  # The provider's or the program's own words, masked of credential shapes
  # as every sentence a guest is answered is.
  defp harness(member, {:provider, type, text}) when is_binary(type) and is_binary(text),
    do: {:unavailable, member <> @provider_said <> Prima.Sanitizer.sanitize(text)}

  # A turn's own limit, the model's harness's (`Aqua.Harness.Api`).
  defp harness(member, :step_cap),
    do:
      {:conflict,
       "#{member} stopped: it reached the most steps one turn may take. Send a message to go on."}

  defp harness(_member, _unknown), do: nil

  # Why the crew member a thread names cannot answer there: its place in
  # the crew, its brain, or its harness's end.
  defp thread_member(member, :disabled),
    do: {:setup_required, "#{member} is disabled."}

  defp thread_member(member, :refused),
    do: {:setup_required, "#{member}'s file is refused: the Aqua page says what to change in it."}

  defp thread_member(member, gone) when gone in [:missing, :invalid],
    do: {:setup_required, "#{member} is not in the crew any more."}

  defp thread_member(member, state) when is_atom(state), do: row({:crew_unready, member, state})
  defp thread_member(_member, reason), do: row(reason)

  # What a failed start says, by its reason, and the action that follows
  # it: `:again` for whatever starts the member again where it is read
  # (`again/2`), a sentence for a place to fix it, or nil for none. A
  # driver's reasons are `Opus.Brain.Wire.endings/0`, its own findings.
  defp start_failed(member, :unanswered),
    do: {"#{member} could not start: its program did not answer in time.", :again}

  defp start_failed(member, :servers_unlisted),
    do:
      {"#{member} could not start: its program did not list its MCP servers.",
       "Open its terminal on the Programs page to check them."}

  defp start_failed(member, :refused),
    do:
      {"#{member} could not start: its program refused to start a session.",
       "Open its terminal on the Programs page to see why."}

  defp start_failed(member, :outdated),
    do:
      {"#{member} could not start: its program needs an update.",
       "Update it on the Programs page."}

  defp start_failed(member, :unsupported),
    do:
      {"#{member} could not start: this version of its program is not one CYFR can drive.",
       "Check its command on the Programs page."}

  defp start_failed(member, :ended),
    do: {"#{member} could not start: its program ended while starting.", :again}

  defp start_failed(member, :unrunnable),
    do:
      {"#{member} could not start: its program could not be run.",
       "Check its command on the Programs page."}

  defp start_failed(member, :unreadable),
    do: {"#{member} could not start: its program answered in a way CYFR could not read.", nil}

  defp start_failed(member, :unfit),
    do:
      {"#{member} could not start: its program does not take the model, effort or access " <>
         "chosen for it.", "Check them on #{member}'s card on the Aqua page."}

  defp start_failed(member, :too_many_tools),
    do:
      {"#{member} could not start: its program takes fewer tools than Aqua offers its crew.",
       "Turn some off on the Aqua page."}

  defp start_failed(member, :broken),
    do:
      {"#{member} could not start: CYFR and its program's driver did not understand each other.",
       nil}

  defp start_failed(member, :restarted),
    do: {"#{member} could not start because CYFR restarted the part that runs programs.", :again}

  defp start_failed(member, :old_driver),
    do: {"#{member} could not start: its program's #{@old_wire}", @old_wire_remedy}

  defp start_failed(member, :new_driver),
    do: {"#{member} could not start: its program's #{@new_wire}", @new_wire_remedy}

  defp start_failed(member, {:within, 1}),
    do: {"#{member} did not start within a minute.", :again}

  defp start_failed(member, {:within, minutes}) when is_integer(minutes) and minutes > 1,
    do: {"#{member} did not start within #{minutes} minutes.", :again}

  defp start_failed(_member, _unknown), do: nil

  defp again(_member, :message), do: " Send a message to try again."
  defp again(member, :ask), do: " Ask #{member} for it again."
  defp again(_member, :none), do: ""

  # A sentence carried on after a colon: its first letter in lower case.
  defp lower_first(<<first::utf8, rest::binary>>), do: String.downcase(<<first::utf8>>) <> rest

  # Why a `cyfr access` input of kind is refused, the reason both the
  # command's refusal and `cyfr up`'s question give.
  defp invalid_input(input, kind, rule),
    do: "`#{input}` is not a valid #{Map.fetch!(@access_input_kinds, kind)}: #{rule}."
end
