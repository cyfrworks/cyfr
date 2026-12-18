# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.SignIn do
  @moduledoc """
  Sign-in, fresh confirmation and registry signatures by a request this
  CYFR mints and an answer a key of the person's account signs
  (`Prima.SignIn`, `ARCHITECTURE.md` §9.2–§9.3). The CYFR decides
  everything: it mints the request, verifies the answer against the
  account's log, asks its own rules and mints its own session.

  ## The request

  `request/4` mints a request for one purpose, `:sign_in`, `:confirm` or
  `:registry`, at the entry that asked for it: the address of that entry
  (`Sanctum.address/2`, in its one spelling) is its audience and the
  sign-in page on it, `/login`, its return. A request minted at one
  address is answered at no other: `answer/4` takes the entry that
  delivered the answer and refuses an audience that is not its address. It is held here, keyed by its challenge, for its lifetime
  (`Prima.SignIn.lifetime_ms/0`, five minutes), bound to what asked for
  it, as its browser's session cookie or its channel holds it: a browser
  not signed in yet, by its session's forgery token (`{:browser, token}`,
  the value the sign-in tickets are bound to); a person's browser, by
  their session's token hash (`{:session, hash}`), so the answer is taken
  only under the session that asked; or a device's channel (`{:channel,
  id}`, its paired client, with the identifier the channel speaks for). A
  browser is sent to the account pages of this deployment's directory
  (`Sanctum.directory_url/0`) with the request in the fragment: the sign
  page (`url`), or for a new account the new page with the name a
  surface offers. What each purpose holds beside its request:

    * `:sign_in` — the admission the person comes in under, when the
      surface that asked carries one: the setup token (`{:setup, token}`,
      held as its digest alone, `Sanctum.Newcomer.setup_digest/1`)
      or an invitation's code hash (`{:invitation, hash}`,
      `Sanctum.Invitations.code_hash/1`). Without one a new person is
      admitted only as the door admits their identifier. A channel's
      sign-in is a device's hello (`Sanctum.DeviceUnlock.hello/2`): it
      holds the `kid` the hello named, the one key that may answer it, and
      the holder and name the device is paired with. A browser sent to the
      new page with a name (`{:new, name}`) holds that name.
    * `:confirm` — the pending confirmation `ref` of the asking context's
      own person in its athanor, still pending; the request's `subject` is
      the record's digest, which the system layer previewed before the
      hop, and `back` is where the browser returns to.
    * `:registry` — the `Prima.RegistryRequest` the caller is asked to
      sign, without signer and signature, which this CYFR composes for the
      operation and body asked: this deployment's registry
      (`Sanctum.registry_host/0`), the caller's identifier, a fresh nonce,
      and the request's own expiry, so the registry takes it as long as
      this CYFR takes its answer; and `back`. It is found by its nonce
      too, which a terminal's signed request carries in place of the
      challenge.

  `binding/1` is what a person's own client binds a request to: a
  protected device by its channel, a browser by its session.

  ## The answer

  `answer/4` takes a passkey's answer, as the fragment the account pages
  returned to `/login` or decoded, or a device's
  (`Prima.SignIn.DeviceAnswer`), with the binding of what delivered it,
  and checks it in this order, the first failure refusing:

    1. the answer's challenge names a request held here, which is taken
       and so spent whichever way the rest goes (`:answer_refused`
       otherwise: unknown, spent, or past its lifetime);
    2. the request is bound to what delivered the answer, is for the
       confirmation the caller names when it names one (`:ref`), and is
       unexpired and for the address of the entry that delivered the
       answer (`:answer_refused`): a replayed answer meets a spent
       request, and an answer from another browser or channel, at the
       other address, or past the request's expiry, signs no one in;
    3. the answering account's log (`:identity_stale`, `:identity_gone`,
       `:unavailable`). A sign-in's is read now
       (`Sanctum.IdentityFreshness.fresh!/3`), the entries after the
       cached head walked before anything binds, a directory that does not
       answer left to the exposure: what it binds lasts, so a key
       removed and added again binds the head that lists it again, where
       the walk that retired its older bindings never reaches it, and a
       key just removed signs no one in. A confirmation's is read within
       freshness's policy (`Sanctum.IdentityFreshness`): the cached head
       within its bound. For an account this CYFR never read, either reads
       its whole log at this deployment's directory;
    4. the signature over the request's digest by a key the log lists
       (`Prima.SignIn.verify/4`, `:answer_refused`); for a confirmation, a
       key the cached log does not list yet is looked for once more in the
       log read now, so a passkey or device just added to the account
       answers at once;
    5. what the purpose does:
       * `:sign_in` asks about the identifier's person here. An
         invitation that names a person is asked first whether it names
         this account (`Sanctum.Invitations.named/3`), and refuses in its
         own words otherwise, with nothing redeemed and no other way in
         tried. Through a tunnel peer on no install row, a joining one
         (`Sanctum.Link`), the sign-in comes in under the setup token or
         an invitation, or as a newcomer while the switch (`*`) is on, and
         its admission lists that installation; a person this CYFR holds
         without either is refused `:link_refused`, to be let in under
         Devices, and anyone else reads that they are not invited. A
         device's hello with neither through a key whose install row a
         declared restore suspended (`Sanctum.Link.returning/2`) signs in
         that row's own person alone, as the door admits them, and its
         pairing makes that row active again in its transaction
         (`Sanctum.DeviceUnlock.pair/5`). A
         person this CYFR holds is asked about by the door
         (`Sanctum.Door.sign_in/2`); one the setup token came with is
         made its administrator first (`Sanctum.Newcomer.promote/3`), and
         is refused `:setup_closed` when the token no longer admits; one
         an invitation came with redeems it first
         (`Sanctum.Invitations.redeem_for/5`), and an invitation that can
         no longer be used grants nothing: a person the door admits
         anyway, through a browser or an installation already listed, is
         signed in, so an app whose answer to a redemption was lost signs
         in again under its key, and anyone else is refused
         `:invitation_invalid`. A new person is admitted under the
         request's admission or the door (`Sanctum.Newcomer.admit/4`). A
         door that admits no one reads `{:not_invited, name}`: one
         sentence, by the account's @name, whichever entry refused. A browser's answer then records
         the passkey that signed as a paired client of the person's, in
         their own athanor, by its key and the head it was verified under
         (`Arca.PairedClients.record_passkey/2`, the one that stands when
         it signed in here before), and mints a session on that client,
         bound to the same key and head, each under the issuance fence
         (`Sanctum.Session.create/2`, `:stale_head` when the head moved
         meanwhile). A request that offered a name at the new page then
         records it as the person's name, once the registry says the
         answering account holds it (`record_name/3`); a registry that
         does not, or does not answer, records nothing and the sign-in
         stands. A device's answer
         to its hello, by the key the hello named, pairs the device
         instead (`Sanctum.DeviceUnlock.pair/5`): in the new person's
         admission, in the redemption of the invitation a person this
         CYFR holds came with, or right after the door admitted them, and
         answers the key that signed.
       * `:confirm` requires the answer's identifier to be the
         confirmation's person's (`Sanctum.Tenancy.Users.identifier/2`, a
         `usr_` id never compared with a `per_` one), then confirms the
         record by that key at that head, under the fence
         (`Arca.PendingConfirmations.confirm/3`), and announces it
         (`Sanctum.Consent.Authz.announce/3`); the asking client repeats
         the change, which consumes it.
       * `:registry` requires the answer's identifier to be the caller's,
         and answers the signed request's bytes
         (`Prima.SignIn.registry_bytes/2`) for the registry client to
         send, with the registry request they sign.

  A terminal signs a `:registry` request's registry request itself, with
  its own key as `signer` (`Prima.RegistryRequest`), and answers with
  that signed request (`answer/4` takes it decoded). Its nonce names the
  request held for it, which is taken and so spent; it must be bound to
  what delivered the answer and unexpired, as above, and be exactly the
  registry request held, every field but `signer` and `sig` equal, so it
  names the caller's identifier, the operation and the body this CYFR
  composed. Whether the signature is a key of that account's is the
  registry's check, which reads the log itself; its bytes are answered as
  a passkey's are.

  Every refusal of steps 1, 2 and 4, and of a terminal's request that is
  not the one held, is `:answer_refused`, with no detail, but a sign-in
  signed by a passkey that waits to be added (below), which is
  `:passkey_waiting`: the precise reason is logged by its shape. A
  request held on another member, or after this one restarted, is
  unknown here.

  ## A passkey for an account a browser holds none of

  The account pages may answer a browser's `:sign_in` request with a new
  passkey instead (`Prima.SignIn.NewPasskey`): the passkey they made for
  the account the person named. `answer/4` takes it through steps 1 and 2
  and `Prima.SignIn.offered/3` (a `:sign_in` request, `:answer_refused`
  otherwise), reads no log, since it signs nothing and admits no one, and
  holds it for the request's lifetime, keyed by the account and a fresh
  public `ref`, with its short code (`Prima.SignIn.NewPasskey.code/1`),
  which the browser's page then shows. Anyone who knows a name can offer
  one, so at most `max_waiting/0` wait for an account at once: another is
  refused `:too_many_waiting` until one is added or expires, and the
  person approves only the code the browser in front of them shows.
  Whether the identifier names a person here, or an account at all, is
  never said: the page and the bound read the same for any account. `waiting/2` lists a person's own waiting
  passkeys, which their devices list (`pairing.waiting`), and their open
  pages are told as one comes and as a device of theirs decided it
  (`settle/2`, `Sanctum.Notify`'s `:passkey_waiting`): a device of the
  account adds one to the account's log with its own key, after the
  person compares its code, and the browser then signs in with it like
  any passkey. A waiting passkey leaves only when its time ends, added or
  not, so nothing an outsider can see of the bound says whether anyone
  signed in here: the owner's own list leaves out one the account's log
  already lists, read for the owner now, and one a device of theirs
  decided, added or refused. One never added adds nothing.
  A sign-in signed by one still waiting, which the account's log read now
  does not list, is refused `:passkey_waiting` once its key, as the
  browser offered it, verifies the answer: only the holder of that
  passkey can make such an answer, to a request bound to its own browser,
  and it learns only what its own offer told it.

  ## Registry answers

  `record_namespace/3`: the namespace lands on the `users` row the moment
  a registry answer names it. A sign-in asks for the account's name by its
  identifier (`Sanctum.Handle.name_of/1`) while this CYFR has no name for
  the person, and nothing that lookup meets refuses the sign-in. A token
  mint's answer records it before, and regardless of, the push tokens. That row is what every request reads
  (`Sanctum.Namespace`). `record_name/3` records a name the person says is
  theirs, once the registry's answer for that name names their account.
  """

  require Logger

  alias Prima.Identity.Encoding
  alias Prima.SignIn.{DeviceAnswer, NewPasskey, PasskeyAnswer}
  alias Sanctum.Context
  alias Sanctum.Tenancy.Users

  @return_path "/login"

  @typedoc """
  What a request is bound to: a browser not signed in yet, by its
  session's forgery token; a person's browser, by their session's token
  hash; or a device's channel, by its paired client's id.
  """
  @type binding :: {:browser, String.t()} | {:session, binary()} | {:channel, String.t()}

  @typedoc """
  The admission a person comes in under at a sign-in: the setup token
  (held as its digest), an invitation's code hash, or none (the door's
  verdict on the identifier).
  """
  @type admission :: {:setup, String.t()} | {:invitation, String.t()} | nil

  @typedoc """
  The account page a browser is sent to: the sign page, or the new page
  with the name it offers (nil for none).
  """
  @type page :: :sign | {:new, String.t() | nil}

  @typedoc """
  A minted request, and for a browser the account page it is sent to with
  the request in the fragment.
  """
  @type minted :: %{request: Prima.SignIn.t(), url: String.t() | nil}

  @typedoc """
  A passkey a browser offered for an account, waiting for a device of the
  account to add it: its public `ref`, the account's `identifier`, the
  `key`, its short `code` and when it was offered (`asked_at`, in
  milliseconds).
  """
  @type waiting :: %{
          ref: String.t(),
          identifier: String.t(),
          key: Prima.Identity.Key.t(),
          code: String.t(),
          asked_at: non_neg_integer()
        }

  @typedoc "What an accepted answer did, by its purpose."
  @type outcome ::
          %{
            required(:purpose) => :sign_in,
            required(:user) => Users.user(),
            required(:session_token) => String.t(),
            optional(:invited_to) => String.t()
          }
          | %{purpose: :sign_in, waiting: String.t()}
          | %{
              required(:purpose) => :sign_in,
              required(:user) => Users.user(),
              required(:kid) => String.t(),
              optional(:invited_to) => String.t()
            }
          | %{purpose: :confirm, ref: String.t(), back: String.t() | nil}
          | %{
              purpose: :registry,
              user_id: String.t(),
              signed: binary(),
              back: String.t() | nil,
              registry_request: Prima.RegistryRequest.t()
            }

  # ---- the request -------------------------------------------------------------

  @doc """
  Mint and hold a request for `purpose`, bound to `binding` (the module
  doc). `opts`:

    * `:entry` — the listener that asked (`Sanctum.ClientIp.ingress/1`),
      whose address is the request's audience; required, and a request
      with none, or at the proxy entry of a server with no browser
      address, is `:unavailable`;
    * `:admission` — `:sign_in`'s `t:admission/0`;
    * `:page` — the account page a browser is sent to (`t:page/0`,
      `:sign` by default);
    * `:ctx` — the asking context, for `:confirm` and `:registry`: a person
      signed in, in an athanor;
    * `:ref` — `:confirm`'s pending confirmation;
    * `:operation` and `:body` — `:registry`'s registry operation and its
      body, which the registry request this CYFR composes carries;
    * `:back` — where a browser returns after a `:confirm` or `:registry`
      answer: a path on this CYFR;
    * `:identifier` — the account a channel speaks for, for a
      `{:channel, id}` binding;
    * `:kid` — the device key a channel's `:sign_in` (a hello) is
      answered by;
    * `:holder_kind`, `:display_name` — what holds that key and the name
      the device shows, as its hello reported them;
    * `:source` — the address a sign-in is begun from, counted in its one
      bound on starts (`@starts` in `@starts_window_ms`): a page's at any
      entry, a device's hello at the browser address
      (`Sanctum.DeviceUnlock.hello/6`).

  Refusals: `{:not_found, "confirmation", ref}`, `:not_pending`,
  `:unauthenticated`, `{:invalid_argument, sentence}`, `:unavailable`,
  `:sign_ins_from_here`.
  """
  @spec request(Prima.Instance.t(), Prima.SignIn.purpose(), binding(), keyword()) ::
          {:ok, minted()} | {:error, term()}
  def request(%Prima.Instance{} = instance, purpose, binding, opts \\ []) when is_list(opts) do
    with :ok <- binding(binding, opts),
         :ok <- started(Keyword.get(opts, :source)),
         {:ok, home} <- home(instance, Keyword.get(opts, :entry)),
         {:ok, held} <- held(instance, purpose, opts),
         {:ok, request} <- minted(purpose, home, shown(held, binding)),
         url = url(binding, request, Keyword.get(opts, :page, :sign)),
         :ok <- hold(instance, request, binding, held) do
      {:ok, %{request: request, url: url}}
    end
  end

  # The one bound on sign-ins begun from one address, whatever begins them.
  @starts 30
  @starts_window_ms 60_000

  defp started(nil), do: :ok

  defp started(source) do
    case Prima.RateLimiter.check({:sign_in, source}, @starts, @starts_window_ms) do
      :ok -> :ok
      _spent -> {:error, :sign_ins_from_here}
    end
  end

  defp binding({kind, token}, _opts)
       when kind in [:browser, :session] and is_binary(token) and token != "",
       do: :ok

  defp binding({:channel, id}, opts) when is_binary(id) and id != "" do
    if Encoding.identifier?(opts[:identifier]),
      do: :ok,
      else: {:error, {:invalid_argument, "A channel's request names the account it speaks for"}}
  end

  defp binding(_binding, _opts),
    do: {:error, {:invalid_argument, "A request is bound to a browser or a device's channel"}}

  @doc """
  What a request the caller's own client asks for is bound to, and its
  answer taken under, with the options `request/4` and `answer/4` take
  for it: a protected device's own channel, with the account it speaks
  for (`identifier:`), or the person's browser by their session; each
  with the context's entry (`entry:`).
  `:unauthenticated` for any other caller, `:unavailable` when the store
  cannot answer.
  """
  @spec binding(Context.t()) ::
          {:ok, binding(), keyword()} | {:error, :unauthenticated | :unavailable}
  def binding(%Context{auth_method: :device, client_id: client_id, user_id: user_id} = ctx)
      when is_binary(client_id) and is_binary(user_id) do
    with {:ok, identifier} <- account_of(ctx.instance, user_id),
         do: {:ok, {:channel, client_id}, [identifier: identifier, entry: ctx.entry]}
  end

  def binding(%Context{session_token_hash: hash} = ctx) when is_binary(hash) and hash != "",
    do: {:ok, {:session, hash}, [entry: ctx.entry]}

  def binding(%Context{}), do: {:error, :unauthenticated}

  # The account a person here speaks for: none is a caller who cannot.
  defp account_of(instance, user_id) do
    case Users.identifier(instance, user_id) do
      {:ok, identifier} when is_binary(identifier) -> {:ok, identifier}
      {:ok, nil} -> {:error, :unauthenticated}
      {:error, :not_found} -> {:error, :unauthenticated}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  @doc """
  The address of `entry` (`Sanctum.address/2`) in its one spelling (its
  scheme and host lowercased, a default port and any path dropped): the
  audience of every request this CYFR mints there and of every device
  certificate it issues there. `:unavailable` for no entry, the proxy
  entry of a server with no browser address, and, logged, an address that
  names no scheme and host.
  """
  @spec audience(Prima.Instance.t(), Sanctum.entry() | nil) ::
          {:ok, String.t()} | {:error, :unavailable}
  def audience(instance, entry), do: home(instance, entry)

  # An address served under a path names no audience a request can carry.
  defp home(instance, entry) do
    case Sanctum.address(instance, entry) do
      nil ->
        {:error, :unavailable}

      address ->
        case Encoding.canonical_home(address) do
          {:ok, home} ->
            {:ok, home}

          :error ->
            Logger.error(
              "[Sanctum.SignIn] this CYFR's address is no scheme and host a request can name " <>
                "as its audience; no request is minted"
            )

            {:error, :unavailable}
        end
    end
  end

  # What each purpose holds beside its request.
  defp held(_instance, :sign_in, opts) do
    with {:ok, admission} <- admission(opts[:admission]) do
      {:ok,
       %{
         admission: admission,
         identifier: opts[:identifier],
         kid: opts[:kid],
         holder_kind: opts[:holder_kind],
         display_name: opts[:display_name],
         name: offered(opts[:page])
       }}
    end
  end

  defp held(_instance, :confirm, opts) do
    with {:ok, ctx} <- person(opts[:ctx]),
         {:ok, row} <- pending(ctx, opts[:ref]) do
      {:ok,
       %{
         subject: row.digest,
         record: record_of(row),
         title: title_of(row.operation),
         ref: row.ref,
         athanor_id: ctx.athanor_id,
         user_id: ctx.user_id,
         identifier: opts[:identifier],
         back: back(opts[:back])
       }}
    end
  end

  defp held(instance, :registry, opts) do
    with {:ok, ctx} <- person(opts[:ctx]),
         {:ok, identifier} <- account_of(instance, ctx.user_id),
         {:ok, registry} <- registry_request(identifier, opts) do
      {:ok,
       %{
         registry_request: registry,
         user_id: ctx.user_id,
         identifier: identifier,
         back: back(opts[:back])
       }}
    end
  end

  defp held(_instance, _purpose, _opts),
    do: {:error, {:invalid_argument, "A request is for sign_in, confirm or registry"}}

  # The stored record of a confirmation, as `Prima.Confirmation` writes it,
  # when it reads back to the digest the record holds; nil otherwise, and
  # the request carries none.
  defp record_of(row) do
    map = %{
      "protocol" => Prima.Confirmation.protocol(),
      "id" => row.ref,
      "home" => row.home,
      "rp_id" => row.rp_id,
      "athanor" => row.athanor_id,
      "person" => row.user_id,
      "operation" => row.operation,
      "args_digest" => row.args_digest,
      "action" => row.action,
      "preview" => Jason.decode!(row.preview),
      "challenge" => Encoding.b64(row.challenge),
      "expires_at" => DateTime.to_unix(row.expires_at, :millisecond)
    }

    with {:ok, record} <- Prima.Confirmation.decode(map),
         true <- Prima.Confirmation.digest(record) == row.digest do
      map
    else
      _unread -> nil
    end
  end

  defp title_of(operation) do
    case Sanctum.Catalog.words(operation) do
      %{title: title} when is_binary(title) -> title
      _none -> nil
    end
  end

  # What a request carries to the account pages beyond what every version
  # of them reads: a confirmation's record and its title, to a browser
  # whose pages read them (`Sanctum.AccountPages`) and within the longest
  # fragment they read; a device's channel reads the record itself.
  defp shown(%{record: record} = held, {kind, _token})
       when kind in [:browser, :session] and is_map(record) do
    shown? =
      Sanctum.AccountPages.reads_confirm?("record") and
        Sanctum.AccountPages.reads_confirm?("title")

    if shown? and fits?(held), do: held, else: Map.drop(held, [:record, :title])
  end

  defp shown(held, _binding), do: Map.drop(held, [:record, :title])

  # Whether the request's fragment stays within what the pages read, with
  # room for the rest of the request.
  defp fits?(held) do
    bytes = byte_size(Jason.encode!(%{"record" => held.record, "title" => held[:title]}))
    div(bytes * 4, 3) + 1_024 <= Prima.SignIn.max_fragment_bytes()
  end

  # The name the new page was offered, which the answer may record.
  defp offered({:new, name}) when is_binary(name) and name != "", do: name
  defp offered(_page), do: nil

  # The registry request a `:registry` request carries, which expires with
  # it: the registry allows an expiry this far ahead
  # (`Prima.RegistryRequest.max_ahead_ms/0`), and a request this CYFR
  # still takes an answer to is one the registry still takes.
  defp registry_request(identifier, opts) do
    %{
      "protocol" => Prima.RegistryRequest.protocol(),
      "registry" => Sanctum.registry_host(),
      "operation" => opts[:operation],
      "identifier" => identifier,
      "nonce" => Encoding.b64(:crypto.strong_rand_bytes(Prima.RegistryRequest.nonce_bytes())),
      "expires_at" => System.system_time(:millisecond) + Prima.SignIn.lifetime_ms(),
      "body" => opts[:body]
    }
    |> Prima.RegistryRequest.to_sign()
    |> case do
      {:ok, request} ->
        {:ok, request}

      {:error, :unknown_operation} ->
        {:error, {:invalid_argument, "The registry knows no such operation"}}

      {:error, _malformed} ->
        {:error, {:invalid_argument, "The registry request's arguments are not valid"}}
    end
  end

  # The setup token is held as its digest: past this boundary the token
  # itself is nowhere.
  defp admission(nil), do: {:ok, nil}

  defp admission({:setup, token}) do
    with {:ok, digest} <- Sanctum.Newcomer.setup_digest(token), do: {:ok, {:setup, digest}}
  end

  defp admission({:invitation, hash} = admission) when is_binary(hash), do: {:ok, admission}

  defp admission(_other),
    do: {:error, {:invalid_argument, "A sign-in comes in under the setup token or an invitation"}}

  # A person signed in, in an athanor, off the guest plane.
  defp person(%Context{plane: plane, user_id: user_id, athanor_id: athanor_id} = ctx)
       when plane != :guest and is_binary(user_id) and is_binary(athanor_id) and athanor_id != "" do
    if ctx.authenticated and Prima.PersonId.person?(user_id),
      do: {:ok, ctx},
      else: {:error, :unauthenticated}
  end

  defp person(_ctx), do: {:error, :unauthenticated}

  # The context's own pending confirmation, by its public ref.
  defp pending(%Context{user_id: user_id} = ctx, ref) when is_binary(ref) do
    case Arca.PendingConfirmations.get(Context.actor(ctx), ref) do
      {:ok, %{user_id: ^user_id, state: "pending"} = row} -> {:ok, row}
      {:ok, %{user_id: ^user_id}} -> {:error, :not_pending}
      {:ok, _another} -> {:error, {:not_found, "confirmation", ref}}
      {:error, :not_found} -> {:error, {:not_found, "confirmation", ref}}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp pending(_ctx, _ref),
    do: {:error, {:invalid_argument, "A confirmation is named by its ref"}}

  # A path on this CYFR, never another origin's.
  defp back("/" <> rest = path) do
    if String.starts_with?(rest, ["/", "\\"]) or String.contains?(path, ["#", "\\"]),
      do: nil,
      else: path
  end

  defp back(_path), do: nil

  defp minted(purpose, home, held) do
    Prima.SignIn.new(
      purpose: purpose,
      audience: home,
      challenge: :crypto.strong_rand_bytes(Prima.SignIn.challenge_bytes()),
      expires_at: System.system_time(:millisecond) + Prima.SignIn.lifetime_ms(),
      return: home <> @return_path,
      subject: held[:subject],
      record: held[:record],
      title: held[:title],
      registry_request: held[:registry_request]
    )
    |> case do
      {:ok, request} ->
        {:ok, request}

      {:error, reason} ->
        Logger.error(
          "[Sanctum.SignIn] a request could not be minted: " <> Prima.LoggerContext.shape(reason)
        )

        {:error, :unavailable}
    end
  end

  # A browser goes to the account pages of this deployment's directory;
  # a channel's request travels over the channel.
  defp url({:channel, _id}, _request, _page), do: nil

  defp url({_browser, _token}, request, page) do
    directory = directory()
    fragment = Prima.SignIn.fragment(request)

    case page do
      :sign ->
        directory <> "/account/sign#" <> fragment

      {:new, name} ->
        directory <>
          "/account/new#name=" <> URI.encode_www_form(name || "") <> "&request=" <> fragment
    end
  end

  @doc """
  The host of the account pages a browser is sent to (`request/4`'s url),
  which the setup and invitation pages name before they send it there.
  """
  @spec directory_host() :: String.t()
  def directory_host do
    # The boot refused a directory URL with no host (`directory/0`).
    case URI.parse(directory()) do
      %URI{host: host} when is_binary(host) -> host
    end
  end

  # The directory's origin: its account pages are served at its root. The
  # boot refused a deployment naming none, or one that is no directory URL
  # (`Sanctum.Supervisor`).
  defp directory, do: Sanctum.directory_url() |> Encoding.directory_origin() |> elem(0)

  defp hold(instance, request, binding, held) do
    entry = Map.merge(held, %{request: request, binding: binding})
    lifetime = Prima.SignIn.lifetime_ms()

    with :ok <- Sanctum.CyfrCache.put(instance, key(request.challenge), entry, lifetime),
         :ok <- by_nonce(instance, request, lifetime) do
      :ok
    else
      {:error, _unavailable} -> {:error, :unavailable}
    end
  end

  # A terminal answers a registry request with the registry request it
  # signed, which names no challenge: its nonce finds the challenge.
  defp by_nonce(
         instance,
         %Prima.SignIn{purpose: :registry, registry_request: registry} = request,
         lifetime
       ),
       do: Sanctum.CyfrCache.put(instance, nonce_key(registry.nonce), request.challenge, lifetime)

  defp by_nonce(_instance, _request, _lifetime), do: :ok

  # Each is a key beside the CYFR's id, held for one opening
  # (`Sanctum.CyfrCache`).
  defp key(challenge), do: {:sign_in_request, challenge}
  defp nonce_key(nonce), do: {:sign_in_registry_nonce, nonce}
  defp waiting_key(identifier, ref), do: {:sign_in_new_passkey, identifier, ref}

  @max_waiting 3

  @doc "How many passkeys browsers offered may wait for one account at once."
  @spec max_waiting() :: pos_integer()
  def max_waiting, do: @max_waiting

  # ---- the answer --------------------------------------------------------------

  @doc """
  Check an answer against the request held for its challenge, delivered
  by `binding` (or by any binding of a list, as a browser holds its
  forgery token and its session together), and do what its purpose does
  (the module doc). `answer`
  is the account pages' answer as its fragment, or a decoded
  `Prima.SignIn.PasskeyAnswer`, `Prima.SignIn.NewPasskey` or
  `Prima.SignIn.DeviceAnswer`. A new passkey is held, not checked against
  a log, and answers its short code (`%{purpose: :sign_in, waiting:
  code}`). `opts`:
  `:ref`, the confirmation the answer must be for, and `:operation` with
  `:body`, the registry operation and body it must be for, so an answer
  to any other request is refused before it does anything; `:entry`, the
  listener that delivered the answer, whose address must be the request's
  audience (required: none refuses the answer); `:now`, the
  clock in milliseconds, the system's by default; `:user_agent`, the
  user agent of the browser a sign-in's session is for, whose browser and
  system the session records (`Sanctum.Session.create/2`). A terminal's answer to
  a `:registry` request is the `Prima.RegistryRequest` it signed (the
  module doc).

  Refusals: `:answer_refused`, `:passkey_waiting` (a sign-in signed by a
  passkey still waiting to be added), `:too_many_waiting` (a new passkey past
  `max_waiting/0`), `:identity_stale`, `:identity_gone`,
  `:stale_head`, `{:not_invited, name}`, `{:door, :unavailable}`,
  `{:invitation_for, name, why}`, `:link_refused`, `:invitation_invalid`,
  `:setup_closed`, `:not_set_up`, `:not_standing`, the newcomer's own
  refusals (`Sanctum.Newcomer.admit/3`), a `:confirm`'s `:not_pending`
  (its record no longer waits: ended, expired or gone) and `:revoked`,
  `:unavailable`. `:not_pending` is a confirmation's alone: it is answered
  only for a `:confirm` request held here, bound to what delivered the
  answer and signed by its person (steps 1 to 5).
  """
  @spec answer(
          Prima.Instance.t(),
          String.t()
          | PasskeyAnswer.t()
          | NewPasskey.t()
          | DeviceAnswer.t()
          | Prima.RegistryRequest.t(),
          binding() | [binding()],
          keyword()
        ) ::
          {:ok, outcome()} | {:error, term()}
  def answer(instance, answer, binding, opts \\ [])

  def answer(%Prima.Instance{} = instance, fragment, binding, opts) when is_binary(fragment) do
    with {:ok, map} <- Prima.SignIn.parse_fragment(fragment),
         {:ok, answer} <- Prima.SignIn.decode_answer(map) do
      answer(instance, answer, binding, opts)
    else
      {:error, reason} -> refused(reason)
    end
  end

  def answer(%Prima.Instance{} = instance, %NewPasskey{} = answer, binding, opts)
      when is_list(opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:millisecond) end)

    with {:ok, held} <- spent(instance, answer.challenge),
         :ok <- bound(held.binding, binding),
         :ok <- expected(held, opts),
         {:ok, home} <- answered_at(instance, opts),
         {:ok, key} <- offered(answer, held.request, home, now),
         :ok <- wait(instance, answer.identifier, key, now) do
      tell_owner(instance, answer.identifier)
      {:ok, %{purpose: :sign_in, waiting: NewPasskey.code(key)}}
    end
  end

  def answer(%Prima.Instance{} = instance, %struct{} = answer, binding, opts)
      when struct in [PasskeyAnswer, DeviceAnswer] and is_list(opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:millisecond) end)

    with {:ok, held} <- spent(instance, answer.challenge),
         :ok <- bound(held.binding, binding),
         :ok <- expected(held, opts),
         {:ok, home} <- answered_at(instance, opts),
         :ok <- current(held.request, home, now),
         {:ok, identifier} <- answering(answer, held),
         {:ok, key, head} <- signed_by(instance, answer, held.request, identifier, home, now) do
      done(instance, held, answer, identifier, key, head, opts)
    end
  end

  def answer(%Prima.Instance{} = instance, %Prima.RegistryRequest{} = signed, binding, opts)
      when is_list(opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:millisecond) end)

    with {:ok, held} <- spent_by_nonce(instance, signed.nonce),
         :ok <- bound(held.binding, binding),
         :ok <- expected(held, opts),
         {:ok, home} <- answered_at(instance, opts),
         :ok <- current(held.request, home, now),
         :ok <- composed(held.request, signed),
         {:ok, bytes} <- sent(signed) do
      {:ok, registry_outcome(held, bytes)}
    end
  end

  def answer(%Prima.Instance{}, _answer, _binding, _opts), do: refused(:invalid_answer)

  defp offered(answer, request, home, now) do
    case Prima.SignIn.offered(answer, request, home: home, now: now) do
      {:ok, key} -> {:ok, key}
      {:error, reason} -> refused(reason)
    end
  end

  # Held for a request's lifetime, keyed by the account and its own public
  # ref: a device of that account reads it there, and nothing else does.
  # It is counted once held, and taken back when more than the bound wait,
  # so answers that race each other never leave more than the bound held.
  defp wait(instance, identifier, key, now) do
    ref = Encoding.b64(:crypto.strong_rand_bytes(16))

    waiting = %{
      ref: ref,
      identifier: identifier,
      key: key,
      code: NewPasskey.code(key),
      asked_at: now
    }

    held = waiting_key(identifier, ref)

    with :ok <- put(instance, held, waiting) do
      if length(Sanctum.CyfrCache.match(instance, waiting_key(identifier, :_))) > @max_waiting do
        Sanctum.CyfrCache.invalidate(instance, held)
        {:error, :too_many_waiting}
      else
        :ok
      end
    end
  end

  # The person's open pages hear that what waits changed (`Sanctum.Notify`). Whether
  # the account has a person here is read off the answer's path, so the
  # answer takes as long for any account.
  defp tell_owner(instance, identifier) do
    Task.Supervisor.start_child(Sanctum.TaskSupervisor, fn ->
      with {:ok, %{id: user_id}} <- Users.get_by_identifier(instance, identifier),
           {:ok, %{id: athanor_id}} <- Sanctum.Tenancy.Athanors.get_by_owner(instance, user_id),
           do: Sanctum.Notify.broadcast(instance, athanor_id, :passkey_waiting)
    end)
  end

  defp put(instance, key, waiting, lifetime \\ Prima.SignIn.lifetime_ms()) do
    case Sanctum.CyfrCache.put(instance, key, waiting, lifetime) do
      :ok -> :ok
      {:error, _unavailable} -> {:error, :unavailable}
    end
  end

  @doc """
  The passkeys browsers offered for the caller's own account and that wait
  for a device of it to add them (the module doc), oldest first; with a
  `ref`, that one alone, or none. One a device of theirs decided
  (`settle/2`) is left out, and so is one the account's log lists now,
  read for the caller from its directory: it was added. A log
  that cannot be read leaves out none, and the device that adds one says
  when the account lists it already. Only a person here with an account
  has any: `:unauthenticated` for any other caller, `:unavailable` when
  the store cannot answer. A passkey offered before this server last
  started is not listed here.
  """
  @spec waiting(Context.t(), String.t() | nil) ::
          {:ok, [waiting()]} | {:error, :unauthenticated | :unavailable}
  def waiting(%Context{user_id: user_id, instance: instance}, ref) when is_binary(user_id) do
    with {:ok, identifier} <- account_of(instance, user_id) do
      offered =
        instance
        |> Sanctum.CyfrCache.match(waiting_key(identifier, ref || :_))
        |> Enum.map(&elem(&1, 1))
        |> Enum.reject(&Map.has_key?(&1, :decided))

      listed = if offered == [], do: [], else: listed(instance, identifier)

      {:ok,
       offered
       |> Enum.reject(&(&1.key.kid in listed))
       |> Enum.sort_by(&{&1.asked_at, &1.ref})}
    end
  end

  def waiting(%Context{}, _ref), do: {:error, :unauthenticated}

  @doc """
  A device of the caller's decided the passkey that waits under `ref`,
  added or refused: the caller's lists leave it out from now on, and their
  open pages are told. It is still held, and counted against
  `max_waiting/0`, until its time ends (the module doc). One no longer
  held is decided already.
  """
  @spec settle(Context.t(), String.t()) :: :ok | {:error, :unauthenticated | :unavailable}
  def settle(%Context{user_id: user_id, instance: instance}, ref)
      when is_binary(user_id) and is_binary(ref) do
    with {:ok, identifier} <- account_of(instance, user_id) do
      key = waiting_key(identifier, ref)

      with {:ok, waiting} <- Sanctum.CyfrCache.get(instance, key),
           left = waiting.asked_at + Prima.SignIn.lifetime_ms() - System.system_time(:millisecond),
           true <- left > 0,
           :ok <- put(instance, key, Map.put(waiting, :decided, true), left) do
        tell_owner(instance, identifier)
        :ok
      else
        {:error, _unanswered} = error -> error
        _no_longer_held -> :ok
      end
    end
  end

  def settle(%Context{}, _ref), do: {:error, :unauthenticated}

  # The kids the account's log lists now, read from its directory.
  defp listed(instance, identifier) do
    with {:ok, head} <- Sanctum.IdentityFreshness.fresh!(instance, identifier),
         {:ok, state} <- state(head) do
      Enum.map(state.keys, & &1.kid)
    else
      _unread -> []
    end
  end

  # Taken, so spent on this answer whatever the rest says.
  defp spent(instance, challenge) do
    case Sanctum.CyfrCache.take(instance, key(challenge)) do
      {:ok, %{request: %Prima.SignIn{}} = held} -> {:ok, held}
      _miss -> refused(:unknown_challenge)
    end
  end

  defp spent_by_nonce(instance, nonce) do
    case Sanctum.CyfrCache.take(instance, nonce_key(nonce)) do
      {:ok, challenge} when is_binary(challenge) -> spent(instance, challenge)
      _miss -> refused(:unknown_challenge)
    end
  end

  # A terminal's signed request is the registry request held, signed: every
  # field but its signer and signature is the one this CYFR composed.
  defp composed(%Prima.SignIn{purpose: :registry, registry_request: held}, signed) do
    if %{signed | signer: nil, sig: nil} == held, do: :ok, else: refused(:wrong_request)
  end

  defp composed(_request, _signed), do: refused(:wrong_purpose)

  # The bytes the registry is sent, bounded as a signer's are.
  defp sent(signed) do
    bytes = signed |> Prima.RegistryRequest.encode() |> Encoding.jcs!()

    if byte_size(bytes) > Prima.RegistryRequest.max_bytes(),
      do: refused(:request_malformed),
      else: {:ok, bytes}
  end

  # What delivered the answer holds a binding of the held one's kind, and
  # it is the same: a browser hands every binding its session cookie holds.
  defp bound(held, delivered) when is_list(delivered) do
    if Enum.any?(delivered, &(bound(held, &1) == :ok)), do: :ok, else: refused(:wrong_binding)
  end

  defp bound({kind, held}, {kind, delivered}) when is_binary(delivered) do
    if Plug.Crypto.secure_compare(held, delivered), do: :ok, else: refused(:wrong_binding)
  end

  defp bound(_held, _delivered), do: refused(:wrong_binding)

  # The confirmation, or the registry operation and body, the caller names
  # when it names one: an answer to any other request does nothing.
  defp expected(held, opts) do
    cond do
      Keyword.has_key?(opts, :ref) and Map.get(held, :ref) != opts[:ref] ->
        refused(:wrong_record)

      Keyword.has_key?(opts, :operation) and not for_operation?(held.request, opts) ->
        refused(:wrong_request)

      true ->
        :ok
    end
  end

  defp for_operation?(%Prima.SignIn{purpose: :registry, registry_request: registry}, opts),
    do: registry.operation == opts[:operation] and registry.body == opts[:body]

  defp for_operation?(_request, _opts), do: false

  # The audience of the entry that delivered the answer: an answer at no
  # address, or at one this CYFR cannot spell, signs no one in.
  defp answered_at(instance, opts) do
    case home(instance, Keyword.get(opts, :entry)) do
      {:ok, home} -> {:ok, home}
      {:error, :unavailable} -> refused(:wrong_audience)
    end
  end

  # Unexpired and for the address that delivered it, before any log is
  # read for it.
  defp current(%Prima.SignIn{expires_at: expires_at, audience: audience}, home, now) do
    cond do
      now >= expires_at -> refused(:expired)
      home != audience -> refused(:wrong_audience)
      true -> :ok
    end
  end

  # The account that answers: a passkey's names it; a device answers for
  # the account its channel speaks for.
  defp answering(%PasskeyAnswer{identifier: identifier}, _held), do: {:ok, identifier}

  defp answering(%DeviceAnswer{}, %{binding: {:channel, _id}, identifier: identifier})
       when is_binary(identifier),
       do: {:ok, identifier}

  defp answering(_answer, _held), do: refused(:wrong_answer)

  # The key of the account that signed. A sign-in's log is read now, since
  # a binding made on a cached head from before a key's removal would be
  # retired by the next refresh even after the key was added again. A
  # confirmation's is read within freshness's policy: the cached head, or
  # for an account never read here, its whole log at this deployment's
  # directory; a key the cached log does not list yet is looked for once
  # more in the log read now, so a passkey or device just added to the
  # account answers at once.
  defp signed_by(instance, answer, request, identifier, home, now) do
    with {:ok, head, state, read} <- account(instance, identifier, request.purpose) do
      case verify(answer, request, state, home, now) do
        {:ok, key} ->
          {:ok, key, head}

        {:error, :unknown_key} when read == :cached ->
          signed_now(instance, answer, request, head, home, now)

        {:error, :unknown_key} ->
          unlisted(instance, answer, request, state, home, now)

        {:error, reason} ->
          refused(reason)
      end
    end
  end

  # A sign-in signed by a passkey a browser offered for this account and
  # no device of it added yet (`:passkey_waiting`): the waiting passkey's
  # own key verifies the answer, so only its holder is told.
  defp unlisted(
         instance,
         %PasskeyAnswer{} = answer,
         %Prima.SignIn{purpose: :sign_in} = request,
         state,
         home,
         now
       ) do
    signed_by_waiting? =
      instance
      |> Sanctum.CyfrCache.match(waiting_key(answer.identifier, :_))
      |> Enum.any?(fn {_key, %{key: key}} ->
        match?({:ok, _key}, verify(answer, request, %{state | keys: [key]}, home, now))
      end)

    if signed_by_waiting?,
      do: refused(:passkey_waiting, :passkey_waiting),
      else: refused(:unknown_key)
  end

  defp unlisted(_instance, _answer, _request, _state, _home, _now), do: refused(:unknown_key)

  defp signed_now(instance, answer, request, cached, home, now) do
    case Sanctum.IdentityFreshness.fresh!(instance, cached.identifier) do
      {:ok, %{head_hash: same}} when same == cached.head_hash ->
        refused(:unknown_key)

      {:ok, head} ->
        with {:ok, state} <- state(head) do
          case verify(answer, request, state, home, now) do
            {:ok, key} -> {:ok, key, head}
            {:error, reason} -> refused(reason)
          end
        end

      {:refused, reason} ->
        {:error, reason}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  defp account(instance, identifier, purpose) do
    fresh =
      case {purpose, Arca.DirectoryHeads.get(Prima.Actor.system(instance), identifier)} do
        {_purpose, {:error, :not_found}} ->
          read(
            Sanctum.IdentityFreshness.fresh!(instance, identifier,
              directory: Sanctum.directory_url()
            ),
            :read
          )

        {:sign_in, {:ok, _cached}} ->
          read(Sanctum.IdentityFreshness.fresh!(instance, identifier), :read)

        {_purpose, {:ok, _cached}} ->
          read(Sanctum.IdentityFreshness.fresh?(instance, identifier), :cached)

        {_purpose, {:error, _unanswered}} ->
          {:error, :unavailable}
      end

    case fresh do
      {:ok, head, read} ->
        with {:ok, state} <- state(head), do: {:ok, head, state, read}

      {:refused, reason} ->
        {:error, reason}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  defp read({:ok, head}, read), do: {:ok, head, read}
  defp read(other, _read), do: other

  defp state(head) do
    case Sanctum.IdentityFreshness.state(head) do
      {:ok, state} -> {:ok, state}
      {:error, :corrupt} -> {:error, :unavailable}
    end
  end

  defp verify(answer, request, state, home, now),
    do: Prima.SignIn.verify(answer, request, state, home: home, now: now)

  # Logged by its shape and counted as a refused answer, and answered as
  # `said`, `:answer_refused` unless the answer may be told more.
  defp refused(reason, said \\ :answer_refused) do
    Logger.info("[Sanctum.SignIn] an answer was refused: " <> Prima.LoggerContext.shape(reason))
    Sanctum.Telemetry.auth_event(:unknown, :failure, %{reason: :answer_refused})
    {:error, said}
  end

  # ---- what each purpose does --------------------------------------------------

  # A device's hello: answered by the key it named, which is paired here
  # with the person's admission.
  defp done(
         instance,
         %{request: %{purpose: :sign_in}, binding: {:channel, client_id}} = held,
         _answer,
         identifier,
         %Prima.Identity.Key{kind: :device, kid: kid} = key,
         head,
         opts
       ) do
    if held[:kid] == kid do
      device = %{
        client_id: client_id,
        holder_kind: held[:holder_kind],
        display_name: held[:display_name],
        entry: opts[:entry],
        peer: opts[:peer]
      }

      pair = &Sanctum.DeviceUnlock.pair(instance, &1, device, key, head.head_hash)

      with {:ok, user} <- signed_in(instance, identifier, held.admission, head, pair, opts),
           do:
             {:ok,
              %{purpose: :sign_in, user: learned(instance, user), kid: kid}
              |> Prima.MapUtil.put_present(:invited_to, invited_to(instance, held.admission))}
    else
      refused(:wrong_key)
    end
  end

  defp done(
         _instance,
         %{request: %{purpose: :sign_in}, binding: {:channel, _id}},
         _answer,
         _id2,
         _k,
         _h,
         _opts
       ),
       do: refused(:wrong_key)

  defp done(
         instance,
         %{request: %{purpose: :sign_in}} = held,
         _answer,
         identifier,
         key,
         head,
         opts
       ) do
    with {:ok, user} <- signed_in(instance, identifier, held.admission, head, nil, opts),
         {:ok, token} <- session(instance, user, key, head, opts) do
      {:ok,
       %{purpose: :sign_in, user: named(instance, user, held[:name]), session_token: token}
       |> Prima.MapUtil.put_present(:invited_to, invited_to(instance, held.admission))}
    end
  end

  defp done(
         instance,
         %{request: %{purpose: :confirm}} = held,
         _answer,
         identifier,
         key,
         head,
         _opts
       ) do
    with :ok <- theirs(instance, held.user_id, identifier) do
      proof =
        %{proof: proof(key), kid: key.kid, head: head.head_hash}
        |> Map.merge(confirming_client(held.binding, key))

      case Arca.PendingConfirmations.confirm(
             Prima.Actor.in_athanor(instance, held.athanor_id),
             held.ref,
             proof
           ) do
        {:ok, row} ->
          Sanctum.Consent.Authz.announce(instance, :confirmed, row)
          {:ok, %{purpose: :confirm, ref: row.ref, back: held.back}}

        # A record that ended, expired or went before its proof: the one
        # refusal its person reads, wherever the answer came back.
        {:error, reason} when reason in [:not_pending, :expired, :not_found] ->
          {:error, :not_pending}

        {:error, reason} when reason in [:revoked, :stale_head] ->
          {:error, reason}

        {:error, reason} ->
          Logger.warning(
            "[Sanctum.SignIn] a confirmation could not be recorded: " <>
              Prima.LoggerContext.shape(reason)
          )

          {:error, :unavailable}
      end
    end
  end

  defp done(
         instance,
         %{request: %{purpose: :registry} = request} = held,
         answer,
         identifier,
         _key,
         _head,
         _opts
       ) do
    with :ok <- theirs(instance, held.user_id, identifier) do
      case Prima.SignIn.registry_bytes(request, answer) do
        {:ok, signed} -> {:ok, registry_outcome(held, signed)}
        {:error, reason} -> refused(reason)
      end
    end
  end

  # The name the new page was offered, recorded once the registry says the
  # account that answered holds it; with none offered, the name the registry
  # records for the account, asked by its identifier while this CYFR has no
  # name for the person. Nothing either meets refuses the sign-in, which is
  # made already: the person can still name themselves in Settings.
  # The chat an invitation's sign-in came in by, a browser's or a device's,
  # where the person lands (`PrismWeb.LoginLive.landing/3`): the
  # invitation's thread, whatever became of it, which opens only where the
  # person sits.
  defp invited_to(instance, {:invitation, hash}) do
    case Sanctum.Invitations.thread_of(instance, hash) do
      {:ok, thread_id} -> thread_id
      {:error, :unavailable} -> nil
    end
  end

  defp invited_to(_instance, _admission), do: nil

  defp named(instance, user, nil), do: learned(instance, user)

  defp named(instance, user, name) do
    case record_name(instance, user.id, name) do
      {:ok, named} ->
        named

      {:error, reason} ->
        Logger.info(
          "[Sanctum.SignIn] the name offered at sign-in was not recorded: " <>
            Prima.LoggerContext.shape(reason)
        )

        user
    end
  end

  defp learned(instance, %{namespace: nil} = user) do
    with {:ok, identifier} <- account_of(instance, user.id),
         {:ok, %Prima.HandleAnswer{handle: name}} <- Sanctum.Handle.name_of(identifier),
         {:ok, named} <- record_namespace(instance, user.id, name) do
      named
    else
      {:error, reason} ->
        Logger.info(
          "[Sanctum.SignIn] the account's name was not learned at sign-in: " <>
            Prima.LoggerContext.shape(reason)
        )

        user
    end
  end

  defp learned(_instance, user), do: user

  defp registry_outcome(held, signed) do
    %{
      purpose: :registry,
      user_id: held.user_id,
      signed: signed,
      back: held.back,
      registry_request: held.request.registry_request
    }
  end

  # The person a confirmation or a registry request is for, as their
  # account: a `usr_` id mapped to its identifier, never compared with one.
  defp theirs(instance, user_id, identifier) do
    case Users.identifier(instance, user_id) do
      {:ok, ^identifier} -> :ok
      {:ok, _another} -> refused(:wrong_person)
      {:error, :not_found} -> refused(:wrong_person)
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp proof(%Prima.Identity.Key{kind: :passkey}), do: "passkey"
  defp proof(%Prima.Identity.Key{kind: :device}), do: "device"

  # A device confirms over its own channel, which names its paired client.
  defp confirming_client({:channel, client_id}, %Prima.Identity.Key{kind: :device}),
    do: %{client_id: client_id}

  defp confirming_client(_binding, _key), do: %{}

  # The person the identifier names here, or a new one, and what `also`
  # writes for them: in a new person's admission, or once the door
  # admitted a person this CYFR holds. A named invitation is asked first,
  # outside any transaction, whether it is for this account
  # (`Sanctum.Invitations.named/3`). A sign-in at the tunnel entry carries
  # its peer to the admission, which lists that installation when it
  # stands on no install row (`Sanctum.Newcomer.admit/4`,
  # `Sanctum.Invitations`). A door that does not admit the person reads as
  # one sentence, whose @name they are (`{:not_invited, name}`).
  # A person signed in is in: one `*` let in gets an allow of their own,
  # as every admission writes one, so the switch going off keeps them
  # (`Sanctum.Door.Store.came_in/2`), and their private chats a block or a
  # removal closed open again for both of their people
  # (`Sanctum.SharedThreads.returned/2`).
  defp signed_in(instance, identifier, admission, head, also, opts) do
    with {:ok, user} <- entered(instance, identifier, admission, head, also, opts),
         :ok <- Sanctum.Door.Store.came_in(instance, user.id) do
      :ok = Sanctum.SharedThreads.returned(instance, user.id)
      {:ok, user}
    end
  end

  defp entered(instance, identifier, admission, head, also, opts) do
    with :ok <- named(instance, admission, identifier, head),
         :ok <- entering(instance, identifier, admission, tunnel_peer(opts), also) do
      case Users.get_by_identifier(instance, identifier) do
        {:ok, user} ->
          instance |> redeemed(user, admission, also, opts) |> not_invited(user[:namespace])

        {:error, :not_found} ->
          instance
          |> newcomer(identifier, admission, head, also, tunnel_peer(opts))
          |> not_invited(fn -> name_of(instance, identifier) end)

        {:error, _unanswered} ->
          {:error, :unavailable}
      end
    end
  end

  defp named(instance, {:invitation, hash}, identifier, head),
    do:
      Sanctum.Invitations.named(instance, hash, %{
        identifier: identifier,
        directory_url: head.directory_url
      })

  defp named(_instance, _admission, _identifier, _head), do: :ok

  # Through the tunnel a session or a device stands only on its peer's
  # install row (`Sanctum.Link.via/3`). A peer on none is joining
  # (`Sanctum.Link`): it comes in under the setup token or an invitation,
  # whose admission lists it, or, without either, as a newcomer while the
  # switch is on (`*`), whose admission lists it too. A person in this
  # CYFR who comes without either through a new installation is let in
  # under Devices (`:link_refused`), and anyone else, a person removed or
  # blocked here among them, reads that they are not invited, before
  # anything is redeemed or made. A device's hello (`pair`, its pairing)
  # with neither, through a key whose install row a declared restore
  # suspended, is that row's own person coming back: let in as the door
  # admits them, the pairing making the row active again.
  defp entering(instance, identifier, admission, peer, pair) when is_binary(peer) do
    cond do
      Sanctum.Link.via(instance, :tunnel, peer) != :none -> :ok
      admission == nil and pair != nil -> returning(instance, identifier, peer)
      true -> unlisted(instance, identifier, admission)
    end
  end

  defp entering(_instance, _identifier, _admission, _peer, _pair), do: :ok

  defp returning(instance, identifier, peer) do
    with {:ok, user_id} <- Sanctum.Link.returning(instance, peer),
         {:ok, %{id: ^user_id}} <- Users.get_by_identifier(instance, identifier) do
      :ok
    else
      {:error, :unavailable} -> {:error, :unavailable}
      _another_or_none -> unlisted(instance, identifier, nil)
    end
  end

  defp unlisted(_instance, _identifier, {kind, _held}) when kind in [:setup, :invitation],
    do: :ok

  defp unlisted(instance, identifier, nil) do
    case Users.get_by_identifier(instance, identifier) do
      {:ok, person} ->
        case Sanctum.Door.admit_person(instance, person) do
          {:ok, :allowed} -> {:error, :link_refused}
          {:error, :unavailable} -> {:error, :unavailable}
          {:error, _refused} -> {:error, {:not_invited, name_of(instance, identifier)}}
        end

      {:error, :not_found} ->
        case Sanctum.Door.Store.wildcard(instance) do
          {:ok, true} -> :ok
          {:ok, false} -> {:error, {:not_invited, name_of(instance, identifier)}}
          {:error, _unanswered} -> {:error, :unavailable}
        end

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  # The door's refusal at a sign-in, as the person reads it: by their
  # @name, or none, whichever entry refused (`Sanctum.Door`).
  defp not_invited({:error, {:door, reason}}, name) when reason in [:denied, :not_allowed],
    do: {:error, {:not_invited, if(is_function(name, 0), do: name.(), else: name)}}

  defp not_invited(result, _name), do: result

  # The name an account holds at the registry, for a refusal's sentence,
  # asked within the bound of names said (`Sanctum.Invitations.names?/1`):
  # none when the registry does not say or the bound is spent.
  defp name_of(instance, identifier) do
    with true <- Sanctum.Invitations.names?(instance),
         {:ok, %Prima.HandleAnswer{handle: name}} <- Sanctum.Handle.name_of(identifier) do
      name
    else
      _unsaid -> nil
    end
  end

  defp also(nil, user), do: {:ok, user}

  defp also(also, user) do
    with :ok <- also.(user), do: {:ok, user}
  end

  # A person this CYFR holds, with the invitation they came with redeemed
  # first, through the tunnel peer the answer came by, and what `also`
  # writes for them (a device's pairing) in the redemption's transaction:
  # a pairing refused, or a person this CYFR no longer admits, rolls the
  # redemption back whole, the invitation unspent. An invitation that can
  # no longer be used grants nothing: the door decides, and a person it
  # refuses is told the invitation failed.
  defp redeemed(instance, user, {:invitation, hash}, also, opts) do
    case Sanctum.Invitations.redeem_for(instance, hash, user.id, tunnel_peer(opts),
           also: also && fn -> within(also, user) end
         ) do
      {:ok, :unspent} ->
        with {:ok, user} <- admitted(instance, user, nil), do: also(also, user)

      {:ok, _redeemed} ->
        admitted(instance, user, nil)

      # The person's own redemption whose answer was lost, through the
      # installation it listed or a browser, is finished by the door; a
      # code another spent, or one no longer good, says so, whoever brings
      # it: the person was not added (`Sanctum.Invitations.spent_by?/3`).
      {:error, :invitation_invalid} ->
        if not unlisted?(instance, opts) and
             Sanctum.Invitations.spent_by?(instance, hash, user.id) do
          case admitted(instance, user, nil) do
            {:ok, user} -> also(also, user)
            {:error, {:door, _reason}} -> {:error, :invitation_invalid}
            {:error, reason} -> {:error, reason}
          end
        else
          {:error, :invitation_invalid}
        end

      {:error, {:door, _reason} = refused} ->
        {:error, refused}

      {:error, {:also, reason}} ->
        {:error, reason}

      # Refused for its installation: final, told as a newcomer is told it.
      {:error, reason} when reason in [:install_removed, :install_listed, :not_standing] ->
        {:error, reason}

      # A full chat is said as one, the invitation left for later, as a
      # cap reached is.
      {:error, :chat_full} ->
        {:error, :chat_full}

      {:error, {:limit_reached, _key, _cap} = full} ->
        {:error, full}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  # A person this CYFR holds who came with the setup token is made its
  # administrator first, the token spent in that transaction; a token that
  # no longer admits refuses the sign-in and grants nothing.
  defp redeemed(instance, user, {:setup, digest}, also, _opts) do
    with {:ok, _promoted} <- Sanctum.Newcomer.promote(instance, user, digest),
         {:ok, user} <- admitted(instance, user, nil),
         do: also(also, user)
  end

  defp redeemed(instance, user, admission, also, _opts) do
    with {:ok, user} <- admitted(instance, user, admission), do: also(also, user)
  end

  # `also` inside a redemption, its refusal told apart from the
  # redemption's own; a person no longer admitted is the door's refusal.
  defp within(also, %{status: "active"} = user) do
    with {:error, reason} <- also.(user), do: {:error, {:also, reason}}
  end

  defp within(_also, _user), do: {:error, {:also, {:door, :denied}}}

  defp admitted(instance, %{status: "active"} = user, _admission) do
    with {:ok, :allowed} <- Sanctum.Door.sign_in(instance, user), do: unlocked(instance, user.id)
  end

  # A person this CYFR held and no longer admits reads what a stranger
  # reads: the door's one refusal, so no sentence tells a denied person
  # from one nobody listed.
  defp admitted(_instance, _user, _admission), do: {:error, {:door, :denied}}

  # A new person: admitted under the request's admission, or as the door
  # admits their identifier. One another answer made meanwhile is the
  # person this answer signs in.
  defp tunnel_peer(opts), do: if(opts[:entry] == :tunnel, do: opts[:peer])

  defp unlisted?(instance, opts) do
    case tunnel_peer(opts) do
      peer when is_binary(peer) -> Sanctum.Link.via(instance, :tunnel, peer) == :none
      nil -> false
    end
  end

  defp newcomer(instance, identifier, admission, head, also, peer) do
    account = %{
      identifier: identifier,
      directory_url: head.directory_url,
      head_hash: head.head_hash
    }

    case Sanctum.Newcomer.admit(instance, admission || :open, account, also: also, peer: peer) do
      {:ok, %{person: user}} ->
        {:ok, user}

      {:error, :conflict} ->
        case Users.get_by_identifier(instance, identifier) do
          {:ok, user} -> with {:ok, user} <- admitted(instance, user, nil), do: also(also, user)
          {:error, _unread} -> {:error, :unavailable}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Fills are asked for without refusing the sign-in: a fill's failure
  # lands on its athanor's row.
  defp unlocked(instance, user_id) do
    :ok = Sanctum.Provisioning.after_sign_in(instance, user_id)

    case Users.get(instance, user_id) do
      {:ok, user} -> {:ok, user}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # The session, on the passkey's client and bound to the key that signed
  # and the head it was verified under: a head that moved since is refused
  # by the fence, the client's and the session's. The client is recorded
  # first, so a revocation of it that commits before the session leaves
  # the session unminted (`Arca.SessionStorage.create_session/3`). It
  # records the browser and system the browser's user agent names.
  defp session(instance, user, key, head, opts) do
    ctx =
      Context.build(
        instance: instance,
        user_id: user.id,
        email: user[:email],
        provider: proof(key),
        athanor_id: nil,
        permissions: Context.person_permissions(),
        via: :system
      )

    with {:ok, client} <- passkey_client(instance, user, key, head),
         {:ok, ctx} <-
           Sanctum.Tenancy.resolve_status(%{ctx | namespace: user[:namespace]}, force: true),
         {:ok, session} <-
           Sanctum.Session.create(ctx,
             address: Sanctum.address(instance, opts[:entry]),
             via: Sanctum.Link.via(instance, opts[:entry], opts[:peer]),
             kid: key.kid,
             head: head.head_hash,
             client_id: client.id,
             user_agent: opts[:user_agent]
           ) do
      Sanctum.Telemetry.auth_event(key.kind, :success)
      {:ok, session.token}
    else
      {:error, reason} when reason in [:stale_head, :unavailable, :not_owner, :not_standing] ->
        {:error, if(reason == :not_owner, do: :unavailable, else: reason)}

      {:error, reason} ->
        Logger.warning(
          "[Sanctum.SignIn] #{user.id} was admitted and no session minted: " <>
            Prima.LoggerContext.shape(reason)
        )

        {:error, :unavailable}
    end
  end

  # The passkey's client in the person's own athanor: the one that stands,
  # or a new one at the head the answer was verified under.
  defp passkey_client(instance, user, %Prima.Identity.Key{kind: :passkey, kid: kid}, head) do
    with {:ok, athanor_id} <- own_athanor(instance, user.id) do
      Prima.Actor.in_athanor(instance, athanor_id)
      |> Arca.PairedClients.record_passkey(%{user_id: user.id, kid: kid, head: head.head_hash})
      |> case do
        {:ok, client} -> {:ok, client}
        {:error, reason} when reason in [:stale_head, :not_owner] -> {:error, reason}
        {:error, _unrecorded} -> {:error, :unavailable}
      end
    end
  end

  defp own_athanor(instance, user_id) do
    case Arca.Athanors.get_by_owner(Prima.Actor.system(instance), user_id) do
      {:ok, %{id: athanor_id}} -> {:ok, athanor_id}
      {:error, :not_found} -> {:error, :not_standing}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # ---- registry answers --------------------------------------------------------

  @doc """
  Record `name` as the person `user_id`'s name here (`record_namespace/3`)
  once the registry says their account holds it: its answer for that name
  (`Sanctum.Handle.resolve/2`, which also reads the account it names at
  its directory) names the person's own identifier. A sign-in asks the
  registry for the account's name by its identifier
  (`Sanctum.Handle.name_of/1`); this is the way the person names
  themselves when that could not be answered, and the registry confirms
  it.

  Refusals: `:invalid_name` (not a name's spelling, before any request),
  `:name_not_theirs` (the registry names another account by it),
  `:name_unheld` (no account holds it, or the one that did is closed),
  `:registry_unavailable` (no usable answer),
  `:unauthenticated` (a person here with no account), `:unavailable`, and
  `record_namespace/3`'s own.
  """
  @spec record_name(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, Sanctum.Tenancy.Users.user()}
          | {:error,
             :invalid_name
             | :name_not_theirs
             | :name_unheld
             | :registry_unavailable
             | :unauthenticated
             | :unavailable
             | term()}
  def record_name(instance, user_id, name) when is_binary(user_id) and is_binary(name) do
    with {:ok, identifier} <- account_of(instance, user_id),
         :ok <- holds(instance, identifier, name),
         do: record_namespace(instance, user_id, name)
  end

  defp holds(instance, identifier, name) do
    case Sanctum.Handle.resolve(instance, name) do
      {:ok, %Prima.HandleAnswer{identifier: ^identifier}} -> :ok
      {:ok, %Prima.HandleAnswer{}} -> {:error, :name_not_theirs}
      {:error, :invalid_handle} -> {:error, :invalid_name}
      {:error, :not_found} -> {:error, :name_unheld}
      {:error, _unanswered} -> {:error, :registry_unavailable}
    end
  end

  @doc """
  Record the person's cyfr.run namespace, as a registry answer names it:
  the durable copy on `users.namespace` that every request reads. Their own athanor was minted at admission; this
  only reruns the provisioning hook so a namespace-holding person's groups
  retry. Refuses a slug another identity on this server already holds; a
  row that already carries a *different* slug keeps it (logged — the
  registry, not this server, would have to say which is right).
  """
  @spec record_namespace(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, Sanctum.Tenancy.Users.user()}
          | {:error, :not_found | :invalid_slug | :namespace_owned_by_another_identity | term()}
  def record_namespace(instance, user_id, slug) when is_binary(user_id) and is_binary(slug) do
    with :ok <- personal_slug(slug),
         {:ok, user} <- Users.get(instance, user_id) do
      cond do
        user.namespace == slug ->
          {:ok, user}

        is_binary(user.namespace) ->
          # The namespace is meant to be the same person everywhere. When the
          # registry names another one, this server keeps what it recorded —
          # its athanor slug, its paths and its push attribution are all built
          # on it — and says so loudly enough to be noticed, because the
          # divergence is permanent until someone reconciles it at cyfr.run.
          Logger.warning(
            "[Sanctum.SignIn] cyfr.run names #{user_id} #{inspect(slug)} but this server " <>
              "recorded #{inspect(user.namespace)} — keeping the recorded one; reconcile at " <>
              "cyfr.run if the registry is right"
          )

          :telemetry.execute(
            [:cyfr, :sanctum, :identity, :namespace_divergence],
            %{count: 1},
            %{user_id: user_id, recorded: user.namespace, registry: slug}
          )

          {:ok, user}

        true ->
          case Users.get_by_namespace(instance, slug) do
            {:ok, %{id: other}} when other != user_id ->
              {:error, :namespace_owned_by_another_identity}

            {:error, :database_error} = err ->
              err

            _ ->
              with {:ok, user} <- Users.set_namespace(instance, user, slug) do
                # The athanor exists since admission; the hook retries any
                # provisioning that failed. It never undoes the identity.
                _ = Sanctum.Provisioning.after_sign_in(instance, user_id)
                Users.get(instance, user_id) |> or_user(user)
              end
          end
      end
    end
  end

  # The row as reread after a write, or the row the write returned when
  # the reread fails.
  defp or_user({:ok, user}, _fallback), do: {:ok, user}
  defp or_user(_, fallback), do: {:ok, fallback}

  defp personal_slug(slug) do
    if Prima.EntryRef.valid_personal_slug?(slug), do: :ok, else: {:error, :invalid_slug}
  end
end
