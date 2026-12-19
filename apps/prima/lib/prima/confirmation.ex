# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Confirmation.Preview do
  @moduledoc """
  What a person is shown before they confirm a sensitive change, built by
  the site that decides the change from the request and stored with the
  pending confirmation, so another of the person's devices renders the
  home's record rather than the asking client's word.

  It names the `home`, the `athanor` (as the person knows it), the
  `operation` (`tool.action`) and, when there is one, the affected
  `resource` by name. `details` holds any further public facts the change
  binds, such as a derived public recovery set or a genesis digest: each a
  lowercase name and a string or list of strings. `labels` gives each
  detail what a person reads for it, as `{name, label}` in the order they
  are read, one for every detail and for nothing else; a preview without
  them has its details read by their own names. `known`, `true` or
  absent, marks a change CYFR itself ships, asked for on its own screen,
  as the deciding site found it (`Opus.Programs.Operations` for a program
  CYFR knows): the digest binds it, so a confirming client reads it from
  the stored record alone.

  The labels are the only words it carries. They are the operation's own
  (`Prima.Operation`'s `words.labels`), written in code, and they are here
  because the record's digest binds the preview: every surface a person
  confirms on, the card, the device's window and the account pages, draws
  the same facts in the same words and order from what is signed. The
  title and the sentence stay the surface's, beside the record.

  It never carries a secret. A detail whose name `Prima.Sanitizer` treats
  as sensitive (`recovery_secret`, a token, a password, ...) is refused
  here; nothing here can tell a secret under any other name, so the
  deciding site never places a secret argument's value in a detail.

  It is shown whole wherever it is confirmed, so it is refused as
  `{:too_long, name}`, `name` its longest detail, past any of its bounds:
  `max_details/0` details (no name then), `max_list/0` items in a list
  and `max_bytes/0` in all, which alone decides how long one text may be.
  A detail whose text is empty or holds a control character (a line break,
  a tab) could not be drawn as it is, and is refused as
  `{:not_shown, name}`.
  """

  alias Prima.Identity.Encoding
  alias Prima.OperationName

  @required ~w(home athanor operation)
  @optional ~w(resource details labels known)
  @detail_name ~r/\A[a-z][a-z0-9_]{0,63}\z/
  @max_text 1024
  @max_details 32
  @max_list 64
  @max_label 255

  # What a confirm request carries beside the preview, at its longest: the
  # rest of the record, the request's own fields and its title.
  @beside_bytes 3_072
  @max_bytes div(Prima.SignIn.max_fragment_bytes() * 3, 4) - @beside_bytes

  @type details :: %{optional(String.t()) => String.t() | [String.t()]}
  @type t :: %__MODULE__{
          home: String.t(),
          athanor: String.t(),
          operation: String.t(),
          resource: String.t() | nil,
          details: details(),
          labels: [{String.t(), String.t()}],
          known: boolean()
        }

  @typedoc "Why a preview is refused."
  @type reason ::
          Encoding.reason()
          | :secret_in_preview
          | {:too_long, String.t() | nil}
          | {:not_shown, String.t()}

  @enforce_keys [:home, :athanor, :operation]
  defstruct [:home, :athanor, :operation, resource: nil, details: %{}, labels: [], known: false]

  @doc "A preview from its fields (atom keys)."
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, reason()}
  def new(attrs) do
    attrs = Map.new(attrs)

    %{
      "home" => attrs[:home],
      "athanor" => attrs[:athanor],
      "operation" => attrs[:operation],
      "resource" => attrs[:resource],
      "details" => if(attrs[:details] in [nil, %{}], do: nil, else: attrs[:details]),
      "labels" => pairs(attrs[:labels]),
      "known" => if(attrs[:known] == true, do: true)
    }
    |> Encoding.compact()
    |> decode()
  end

  @doc "Read a preview from its JSON map."
  @spec decode(term()) :: {:ok, t()} | {:error, reason()}
  def decode(map) when is_map(map) and not is_struct(map) do
    with :ok <- Encoding.fields(map, @required, @optional),
         {:ok, home} <- Encoding.check(map, "home", &Encoding.home?/1),
         {:ok, athanor} <- Encoding.check(map, "athanor", &Encoding.text?(&1, @max_text)),
         {:ok, operation} <-
           Encoding.check(map, "operation", &(OperationName.parse(&1) != :error)),
         {:ok, resource} <- Encoding.optional(map, "resource", &Encoding.text?(&1, @max_text)),
         {:ok, details} <- details(Map.get(map, "details", %{})),
         {:ok, labels} <- labels(Map.get(map, "labels"), details),
         {:ok, known} <- Encoding.optional(map, "known", &(&1 == true)),
         :ok <- whole(map, details) do
      {:ok,
       %__MODULE__{
         home: home,
         athanor: athanor,
         operation: operation,
         resource: resource,
         details: details,
         labels: labels,
         known: known == true
       }}
    end
  end

  def decode(_value), do: {:error, {:invalid_field, "preview"}}

  @doc """
  The longest name a preview holds, in bytes: its `athanor`'s and its
  `resource`'s. A detail's text is held by `max_bytes/0` alone.
  """
  @spec max_text() :: pos_integer()
  def max_text, do: @max_text

  @doc "The most details a preview holds."
  @spec max_details() :: pos_integer()
  def max_details, do: @max_details

  @doc "The most items a list detail holds."
  @spec max_list() :: pos_integer()
  def max_list, do: @max_list

  @doc """
  The most a preview holds in all, in bytes of its JCS form: what the link
  to the account pages carries (`Prima.SignIn.max_fragment_bytes/0`) with
  the rest of the request at its longest taken off.
  """
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  The JSON map of a preview; `resource`, empty `details`, its `labels` when
  it has none and a `known` not set are absent.
  """
  @spec encode(t()) :: map()
  def encode(%__MODULE__{} = preview) do
    Encoding.compact(%{
      "home" => preview.home,
      "athanor" => preview.athanor,
      "operation" => preview.operation,
      "resource" => preview.resource,
      "details" => if(preview.details == %{}, do: nil, else: preview.details),
      "labels" => pairs(preview.labels),
      "known" => if(preview.known, do: true)
    })
  end

  # Labels as JSON holds them, a name and its label a pair; none is absent.
  defp pairs(none) when none in [nil, []], do: nil
  defp pairs(labels), do: Enum.map(labels, fn {name, label} -> [name, label] end)

  defp details(details) when is_map(details) and not is_struct(details) do
    cond do
      Enum.any?(Map.keys(details), &Prima.Sanitizer.sensitive_key?/1) ->
        {:error, :secret_in_preview}

      not Enum.all?(details, &detail?/1) ->
        {:error, {:invalid_field, "details"}}

      unread = Enum.find(Enum.sort(details), fn {_name, value} -> not shown?(value) end) ->
        {:error, {:not_shown, elem(unread, 0)}}

      map_size(details) > @max_details ->
        {:error, {:too_long, nil}}

      long = Enum.find(Enum.sort(details), fn {_name, value} -> long?(value) end) ->
        {:error, {:too_long, elem(long, 0)}}

      true ->
        {:ok, details}
    end
  end

  defp details(_details), do: {:error, {:invalid_field, "details"}}

  defp detail?({name, value}) when is_binary(name) do
    Regex.match?(@detail_name, name) and
      ((is_list(value) and Enum.all?(value, &is_binary/1)) or is_binary(value))
  end

  defp detail?(_detail), do: false

  defp shown?(value) when is_list(value), do: Enum.all?(value, &shown?/1)
  defp shown?(value), do: Encoding.text?(value, max(byte_size(value), 1))

  defp long?(value), do: is_list(value) and length(value) > @max_list

  # One label for each detail and none for anything else, in their order:
  # no detail goes unnamed and no label names what is not there.
  defp labels(nil, _details), do: {:ok, []}

  defp labels([_ | _] = labels, details) do
    if Enum.all?(labels, &label?/1) and
         Enum.sort(Enum.map(labels, &hd/1)) == Enum.sort(Map.keys(details)),
       do: {:ok, Enum.map(labels, fn [name, label] -> {name, label} end)},
       else: {:error, {:invalid_field, "labels"}}
  end

  defp labels(_labels, _details), do: {:error, {:invalid_field, "labels"}}

  defp label?([name, label]), do: is_binary(name) and Encoding.text?(label, @max_label)
  defp label?(_label), do: false

  # The whole preview within its bound, its longest detail named otherwise.
  defp whole(map, details) do
    if byte_size(Encoding.jcs!(map)) <= @max_bytes do
      :ok
    else
      {name, _value} =
        Enum.max_by(details, &byte_size(Encoding.jcs!(elem(&1, 1))), fn -> {nil, nil} end)

      {:error, {:too_long, name}}
    end
  end
end

defmodule Prima.Confirmation do
  @moduledoc """
  A pending confirmation of one sensitive change, as the deciding home
  records it: `cyfr-confirmation/v1`, its `id` (the record's public
  `ref/1`, below), the deciding `home` and the
  WebAuthn `rp_id` pinned to it, the `athanor`, the `person` (a local
  `usr_` id), the `operation` (`tool.action`), `args_digest`, the digest of
  the exact arguments, the `action` it confirms (a name from Sanctum's
  action table), its secret-free `preview` (`Prima.Confirmation.Preview`),
  a 32-byte random `challenge` its opener drew, and `expires_at` in Unix
  milliseconds. `tests/fixtures/confirmation.json` holds its vectors.

  `digest/1` is over the JCS bytes of the whole record, the protocol
  string, `home`, `rp_id` and the preview included: it is the challenge a
  passkey assertion signs and the nonce a re-authentication binds, so a
  proof for one record never confirms another, a changed preview or
  another relying party. The `rp_id` is the home's host or a parent domain
  of it; which RP a record names never follows the person's identity
  provenance.

  ## The secret and the ref

  The home answers the `confirmation_required` signal with a secret, 256
  random bits spelled `cnf_` and 43 base64url characters, to the request
  that asked alone: only that request's client repeats the change, by
  presenting it. The record is named everywhere else by its `ref/1`, the
  unpadded base64url SHA-256 of `cyfr-confirmation-ref/v1` followed by
  the secret, prefixed `cnr_`. The record's `id` is that ref, so the
  record, its digest and everything the home stores, announces or lists
  carry no secret. Any holder of the secret computes its ref (a glass
  recognizes its own record's events so), and no ref reveals its secret.
  `tests/fixtures/confirmation.json` holds a vector of the derivation.

  A confirmation is never a permission for a similar change: it is
  proven, consumed and voided by Sanctum and Arca, one record at a time.
  """

  alias Prima.Confirmation.Preview
  alias Prima.Identity.Encoding
  alias Prima.OperationName

  @protocol "cyfr-confirmation/v1"
  @ref_protocol "cyfr-confirmation-ref/v1"
  @challenge_bytes 32
  @ref ~r/\Acnr_[A-Za-z0-9_-]{43}\z/
  @action ~r/\A[a-z][a-z0-9_]{0,62}\z/

  # Raised to the release that carries it whenever what `confirmation.pending`
  # answers changes so that an app before it cannot read it: such an app
  # shows nothing and tells the CYFR nothing, so only this number has its
  # page say why (`PrismWeb.DeviceUnlockController.older_app?/1`).
  @first_app "0.6.0-alpha.23"

  @required ~w(protocol id home rp_id athanor person operation args_digest action preview challenge expires_at)

  @type t :: %__MODULE__{
          id: String.t(),
          home: String.t(),
          rp_id: String.t(),
          athanor: String.t(),
          person: String.t(),
          operation: String.t(),
          args_digest: String.t(),
          action: String.t(),
          preview: Preview.t(),
          challenge: binary(),
          expires_at: non_neg_integer()
        }

  @type reason ::
          Encoding.reason()
          | :wrong_protocol
          | :invalid_rp_id
          | :preview_mismatch
          | Preview.reason()

  @enforce_keys [
    :id,
    :home,
    :rp_id,
    :athanor,
    :person,
    :operation,
    :args_digest,
    :action,
    :preview,
    :challenge,
    :expires_at
  ]
  defstruct [
    :id,
    :home,
    :rp_id,
    :athanor,
    :person,
    :operation,
    :args_digest,
    :action,
    :preview,
    :challenge,
    :expires_at
  ]

  @doc "The protocol string a record carries in the bytes it digests."
  @spec protocol() :: String.t()
  def protocol, do: @protocol

  @doc """
  The first release of the CYFR app that can show this CYFR's
  confirmations. It chooses what a page tells a person whose app is older,
  never what is accepted.
  """
  @spec first_app() :: String.t()
  def first_app, do: @first_app

  @doc "The length of a record's challenge, in bytes."
  @spec challenge_bytes() :: pos_integer()
  def challenge_bytes, do: @challenge_bytes

  @doc """
  The public ref of the secret `id` the `confirmation_required` signal
  answered: `cnr_` and the unpadded base64url SHA-256 of
  `cyfr-confirmation-ref/v1` followed by the secret. One-way: the ref
  names the record, and no ref reveals the secret it was derived from.
  """
  @spec ref(String.t()) :: String.t()
  def ref(id) when is_binary(id),
    do: "cnr_" <> Encoding.b64(:crypto.hash(:sha256, @ref_protocol <> id))

  @doc "Whether `value` is spelled as a ref (`ref/1`)."
  @spec ref?(term()) :: boolean()
  def ref?(value), do: is_binary(value) and Regex.match?(@ref, value)

  @doc """
  A record from its fields (atom keys; `:preview` a `Prima.Confirmation.Preview`
  or its attributes; `:challenge` the raw bytes its opener drew).
  """
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, reason()}
  def new(attrs) do
    attrs = Map.new(attrs)

    with {:ok, preview} <- preview(attrs[:preview]) do
      %{
        "protocol" => @protocol,
        "id" => attrs[:id],
        "home" => attrs[:home],
        "rp_id" => attrs[:rp_id],
        "athanor" => attrs[:athanor],
        "person" => attrs[:person],
        "operation" => attrs[:operation],
        "args_digest" => attrs[:args_digest],
        "action" => attrs[:action],
        "preview" => Preview.encode(preview),
        "challenge" => is_binary(attrs[:challenge]) && Encoding.b64(attrs[:challenge]),
        "expires_at" => attrs[:expires_at]
      }
      |> Encoding.compact()
      |> decode()
    end
  end

  @doc "Read a record from its JSON map."
  @spec decode(term()) :: {:ok, t()} | {:error, reason()}
  def decode(map) when is_map(map) and not is_struct(map) do
    with :ok <- Encoding.protocol(map, @protocol),
         :ok <- Encoding.fields(map, @required, []),
         {:ok, id} <- Encoding.check(map, "id", &Encoding.id?/1),
         {:ok, home} <- Encoding.check(map, "home", &Encoding.home?/1),
         {:ok, rp_id} <- rp_id(map["rp_id"], home),
         {:ok, athanor} <- Encoding.check(map, "athanor", &Encoding.id?/1),
         {:ok, person} <- Encoding.check(map, "person", &person?/1),
         {:ok, operation} <-
           Encoding.check(map, "operation", &(OperationName.parse(&1) != :error)),
         {:ok, args_digest} <- Encoding.check(map, "args_digest", &Encoding.digest?/1),
         {:ok, action} <- Encoding.check(map, "action", &action?/1),
         {:ok, preview} <- Preview.decode(map["preview"]),
         :ok <- previews(preview, home, operation),
         {:ok, challenge} <- Encoding.binary(map, "challenge", @challenge_bytes),
         {:ok, expires_at} <- Encoding.check(map, "expires_at", &Encoding.ms?/1) do
      {:ok,
       %__MODULE__{
         id: id,
         home: home,
         rp_id: rp_id,
         athanor: athanor,
         person: person,
         operation: operation,
         args_digest: args_digest,
         action: action,
         preview: preview,
         challenge: challenge,
         expires_at: expires_at
       }}
    end
  end

  def decode(_value), do: {:error, {:invalid_field, "confirmation"}}

  @doc "The JSON map of a record: exactly the bytes its digest covers."
  @spec encode(t()) :: map()
  def encode(%__MODULE__{} = record) do
    %{
      "protocol" => @protocol,
      "id" => record.id,
      "home" => record.home,
      "rp_id" => record.rp_id,
      "athanor" => record.athanor,
      "person" => record.person,
      "operation" => record.operation,
      "args_digest" => record.args_digest,
      "action" => record.action,
      "preview" => Preview.encode(record.preview),
      "challenge" => Encoding.b64(record.challenge),
      "expires_at" => record.expires_at
    }
  end

  @doc """
  The record's digest, `sha256:<hex>` over the JCS bytes of the whole
  record, preview, home and RP included.
  """
  @spec digest(t()) :: String.t()
  def digest(%__MODULE__{} = record),
    do: record |> encode() |> Encoding.jcs!() |> Prima.Digest.sha256()

  defp preview(%Preview{} = preview), do: {:ok, preview}
  defp preview(attrs) when is_map(attrs) or is_list(attrs), do: Preview.new(attrs)
  defp preview(_other), do: {:error, {:missing_field, "preview"}}

  defp person?(value), do: Encoding.id?(value) and Prima.PersonId.person?(value)
  defp action?(value), do: is_binary(value) and Regex.match?(@action, value)

  # WebAuthn scopes a credential to an RP ID that is the origin's host or a
  # registrable parent of it; a record names that one RP and no other.
  defp rp_id(rp_id, home) when is_binary(rp_id) do
    host = Encoding.home_host(home)

    if Encoding.host?(rp_id) and (host == rp_id or String.ends_with?(host, "." <> rp_id)),
      do: {:ok, rp_id},
      else: {:error, :invalid_rp_id}
  end

  defp rp_id(_rp_id, _home), do: {:error, {:invalid_field, "rp_id"}}

  defp previews(%Preview{home: home, operation: operation}, home, operation), do: :ok
  defp previews(%Preview{}, _home, _operation), do: {:error, :preview_mismatch}
end
