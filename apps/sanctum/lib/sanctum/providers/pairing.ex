# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.Pairing do
  @moduledoc """
  The `pairing` tool: a person's paired clients in the athanor in focus,
  the devices of their account a hello paired here (`Sanctum.DeviceUnlock`)
  and the passkeys that signed in here: renew a paired device's
  certificate; remove one from this CYFR (`pairing_revocation`), which
  ends its client here, keeps a device out until its person allows it
  again (`pairing_readmission`) and leaves its key on the account, since
  only removing a key from the account ends it everywhere; list them; and list
  the passkeys browsers offered for the person's account here, which wait
  for a device of it to add them (`Sanctum.SignIn.waiting/2`); and allow
  an installation of the CYFR app onto this server's device list by its
  request (`pairing_approval`), or find the request its typed code names.
  Every
  action is a person's, through an interactive surface (`consent:
  :interactive`); a proof is the field `proof`, which the redaction
  vocabulary (`Prima.Sanitizer`) keeps out of every log.

  The decisions are `Sanctum.Pairing`'s. Here each action is read off the
  wire and answered on it:

    * `renew` answers the client's id and its replacement certificate. It
      is reached from the device channel's renewal exchange alone, under
      the renewal context the channel obtains for the client that proved
      its key; any other caller, an ordinary device intent among them, is
      refused.
    * `remove` answers the client's id and its standing: `removed` for a
      device, `revoked` for a passkey, which is signed out.
    * `allow_again` answers a removed device's id and its standing,
      `revoked`: its next hello pairs it anew. A removed installation's
      becomes `revoked` the same way, and its request can be approved
      again.
    * `approve` answers the install row's id and its standing, `active`:
      the link serves that installation from then on.
    * `resolve` answers the request a typed code names now and its
      `check`, which the person compares with the installation's screen
      before approving that request.
    * `list` answers the person's paired clients that are active or that
      they removed here, each with its `standing` (`active` or
      `removed`), the credential it stands on (`source`: `device_cert`, or `passkey` for a
      passkey that signed in here), what holds a device's key
      (`holder_kind`) and the name it shows (`display_name`) where it
      reported them, and what it last reported of its disks within the
      last minute (`storage`: `root` and `data`, each `encrypted`,
      `unencrypted` or `unknown`), and an installation's `code` and
      `path`, the way its connection takes now (`direct`, `relay`, or nil
      while it is not connected, `Sanctum.Link.path/2`), information a
      person reads and never an input to a decision.
    * `installs` answers every installation of the CYFR app on this
      CYFR's device list, whoever's, to the platform administrator alone
      (`scope: :platform`, and `Sanctum.Pairing.installs/1` refuses
      anyone else itself): each its `client_id`, its person's `user_id`
      and `name` here, its `code`, when it was allowed (`paired_at`) and
      its `path`, as `list` gives them.
    * `waiting` answers the passkeys waiting for the person's account,
      oldest first, or with `ref` that one alone: each its `ref`, its
      short `code`, its `key` as the account's log would list it, and
      when a browser offered it (`asked_at`). A device of the account
      reads one by its `ref`, draws its code, and adds the key with its
      own; nothing here adds it.
    * `settle` is that device's word that the person decided the one `ref`
      names, added or refused, after which `waiting` leaves it out; it
      answers the `ref`.
  """

  alias Prima.{Arg, DeviceCert, Operation}
  alias Prima.Identity.Encoding
  alias Sanctum.{Context, Pairing}

  @doc false
  # The tool's wire definition — schema and access annotations beside the
  # handler they gate; Sanctum.Provider assembles its roster from these.
  def definition do
    Operation.tool(
      [
        Operation.new(
          "pairing",
          "renew",
          "Renew a paired device's certificate",
          [
            client_id(),
            Arg.new("device_key", :string,
              required: true,
              description: "renew: the device's public key, unpadded base64url"
            ),
            proof("renew: the device key's signature over the renew challenge", true)
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new(
              "renewed",
              {:record,
               [
                 text("client_id"),
                 Arg.new("certificate", :json,
                   required: true,
                   description:
                     "The replacement certificate, as the device certificate protocol writes it"
                 )
               ]},
              description: "The device's new certificate"
            )
          ]
        ),
        Operation.new("pairing", "remove", "Remove a device from this CYFR", [client_id()],
          reduces_authority: true,
          kind: :destructive,
          planes: [:external],
          consent: :interactive,
          answers: [
            standing_answer(["removed", "revoked"], "removed for a device, revoked for a passkey")
          ],
          words: %{
            title: "End its access here",
            # `Sanctum.Pairing.remove/2` says which it is.
            sentence:
              {"kind",
               %{
                 "device" => "It stays out until you allow it again.",
                 "CYFR app" => "It stays out until you allow it again.",
                 "passkey" => "It can sign in again at once."
               }},
            labels: [{"kind", "Kind"}]
          }
        ),
        Operation.new(
          "pairing",
          "allow_again",
          "Allow a device removed from this CYFR again",
          [client_id()],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [standing_answer(["revoked"], "revoked: its next hello pairs it anew")],
          words: %{
            title: "Allow the removed device",
            sentence:
              "A device reaches this CYFR again when it next connects. An installation of the CYFR app still has its request to be allowed."
          }
        ),
        Operation.new(
          "pairing",
          "approve",
          "Allow an installation of the CYFR app onto this CYFR's device list",
          [
            Arg.new("request", :string,
              required: true,
              description: "approve: the installation's whole request, cyfr-join/1/<key>"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [standing_answer(["active"], "active: the link serves it from now on")],
          words: %{
            title: "Allow the device",
            sentence: "It joins this CYFR's devices and reaches what you reach here."
          }
        ),
        Operation.new(
          "pairing",
          "resolve",
          "Find the request of an installation of the CYFR app by its code",
          [
            Arg.new("code", :string,
              required: true,
              description: "resolve: the 16-character code the installation shows"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new(
              "request",
              {:record,
               [
                 text("request", description: "The installation's whole request"),
                 text("check",
                   description: "What the person compares with the installation's screen"
                 )
               ]},
              description: "The request the code names now"
            )
          ]
        ),
        Operation.new("pairing", "list", "List paired devices", [],
          kind: :read,
          planes: [:external],
          consent: :interactive,
          answers: [clients_answer()]
        ),
        Operation.new(
          "pairing",
          "installs",
          "List every installation of the CYFR app of the people in this CYFR",
          [],
          scope: :platform,
          kind: :read,
          planes: [:external],
          consent: :interactive,
          answers: [installs_answer()]
        ),
        Operation.new(
          "pairing",
          "waiting",
          "List the passkeys browsers offered for your account",
          [
            Arg.new("ref", :string,
              description: "waiting: one waiting passkey's ref, to read that one alone"
            )
          ],
          kind: :read,
          planes: [:external],
          consent: :interactive,
          answers: [waiting_answer()]
        ),
        Operation.new(
          "pairing",
          "settle",
          "Say that a waiting passkey was decided on your device",
          [
            Arg.new("ref", :string,
              required: true,
              description: "settle: the waiting passkey's ref"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new("settled", {:record, [text("ref")]},
              description: "The passkey that waits no more"
            )
          ],
          words: %{
            title: "Stop showing a waiting passkey",
            sentence:
              "Your pages show it no longer. It is added to your account only if a device of yours added it."
          }
        )
      ],
      description:
        "Your paired devices in the athanor in focus: renew a device's certificate, remove one from this CYFR or allow a removed one again, and list them; allow an installation of the CYFR app onto this CYFR's device list, and, for the platform administrator, list every installation on it with the path its connection takes; and the passkeys browsers offered for your account, waiting for a device of yours to add them.",
      title: "Paired Devices"
    )
  end

  defp client_id,
    do:
      Arg.new("client_id", :string,
        required: true,
        description: "The paired client (pcl_…) (renew, remove, allow_again)"
      )

  # What pairing's actions answer. No word of an entry names an action: a
  # view of the tool shows these to a caller shown only some of its actions.
  defp text(name, opts \\ []), do: Arg.new(name, :string, [required: true] ++ opts)

  defp path,
    do:
      text("path",
        nullable: true,
        description: "The way its connection takes now, null while it is not connected"
      )

  defp standing_answer(standings, description) do
    Arg.new(
      "standing",
      {:record,
       [
         text("client_id"),
         text("standing", enum: standings, description: description)
       ]},
      description: "The client's standing now"
    )
  end

  defp clients_answer do
    states =
      for word <- Prima.DeviceCert.Storage.words().root,
          {:ok, %{root: state}} = Prima.DeviceCert.Storage.read([word]),
          do: to_string(state)

    disk = &text(&1, enum: states)

    client =
      {:record,
       [
         text("client_id"),
         text("kid",
           nullable: true,
           description: "The key of the person's account it stands on, null for an installation"
         ),
         text("standing"),
         text("source",
           description: "The credential it stands on"
         ),
         text("paired_at", description: "ISO 8601"),
         text("certificate_expires_at", nullable: true, description: "ISO 8601"),
         Arg.new("current", :boolean, required: true),
         text("holder_kind", nullable: true, enum: Prima.Device.holder_kinds()),
         text("display_name", nullable: true),
         Arg.new("storage", {:record, [disk.("root"), disk.("data")]},
           required: true,
           nullable: true,
           description: "What it last reported of its disks within the last minute"
         ),
         text("code", nullable: true, description: "An installation's code"),
         path()
       ]}

    Arg.new(
      "clients",
      {:record, [Arg.new("clients", {:array, Arg.new(nil, client)}, required: true)]},
      description: "The person's paired clients, active or removed here"
    )
  end

  defp installs_answer do
    install =
      {:record,
       [
         text("client_id"),
         text("user_id"),
         text("name", nullable: true, description: "Its person's name here"),
         text("code"),
         text("paired_at", description: "ISO 8601"),
         path()
       ]}

    Arg.new(
      "installs",
      {:record, [Arg.new("installs", {:array, Arg.new(nil, install)}, required: true)]},
      description: "Every installation of the CYFR app allowed onto this CYFR's devices"
    )
  end

  defp waiting_answer do
    passkey =
      {:record,
       [
         text("ref"),
         text("code", description: "Its short code"),
         Arg.new("key", :json,
           required: true,
           description: "The passkey, as the account's log would show it"
         ),
         text("asked_at", description: "ISO 8601")
       ]}

    Arg.new(
      "waiting",
      {:record,
       [
         Arg.new("waiting", {:array, Arg.new(nil, passkey)},
           required: true,
           description: "Oldest first"
         )
       ]},
      description: "The passkeys browsers offered for the person's account"
    )
  end

  # A `Prima.DeviceCert.Proof` as JSON: the challenge's fields and the
  # device key's signature over them.
  defp proof(description, required) do
    Arg.new(
      "proof",
      {:record,
       [
         Arg.new("protocol", :string, required: true),
         Arg.new("purpose", :string, required: true, enum: ["renew"]),
         Arg.new("home", :string, required: true),
         Arg.new("athanor", :string, required: true),
         Arg.new("client_id", :string, required: true),
         Arg.new("device_key", :string, required: true),
         Arg.new("nonce", :string, required: true),
         Arg.new("expires_at", :integer, required: true),
         Arg.new("sig", :string, required: true)
       ]},
      required: required,
      description: description
    )
  end

  def handle(%Context{} = ctx, %{"action" => "renew"} = args) do
    with {:ok, device_key} <- device_key(args["device_key"]),
         {:ok, paired} <-
           Pairing.renew(ctx, %{
             client_id: args["client_id"],
             device_key: device_key,
             proof: args["proof"]
           }) do
      {:ok, completed(paired)}
    else
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "remove", "client_id" => client_id})
      when is_binary(client_id) do
    case Pairing.remove(ctx, client_id) do
      {:ok, row} -> {:ok, %{client_id: row.id, standing: row.standing}}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "allow_again", "client_id" => client_id})
      when is_binary(client_id) do
    case Pairing.allow_again(ctx, client_id) do
      {:ok, row} -> {:ok, %{client_id: row.id, standing: row.standing}}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "approve", "request" => request})
      when is_binary(request) do
    case Pairing.approve(ctx, request) do
      {:ok, row} -> {:ok, %{client_id: row.id, standing: row.standing}}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "resolve", "code" => code}) when is_binary(code) do
    case Pairing.resolve(ctx, code) do
      {:ok, found} -> {:ok, found}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "list"}) do
    case Pairing.list(ctx) do
      {:ok, clients} -> {:ok, %{clients: Enum.map(clients, &listed/1)}}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "installs"}) do
    case Pairing.installs(ctx) do
      {:ok, installs} -> {:ok, %{installs: Enum.map(installs, &install/1)}}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "waiting"} = args) do
    with {:ok, ref} <- ref(args["ref"]),
         {:ok, waiting} <- Sanctum.SignIn.waiting(ctx, ref) do
      {:ok, %{waiting: Enum.map(waiting, &offered/1)}}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "settle", "ref" => ref})
      when is_binary(ref) and ref != "" do
    with :ok <- Sanctum.SignIn.settle(ctx, ref), do: {:ok, %{ref: ref}}
  end

  def handle(_ctx, %{"action" => "settle"}),
    do: {:error, {:invalid_argument, "Missing required argument: ref"}}

  def handle(_ctx, %{"action" => action}) when action in ["remove", "allow_again"],
    do: {:error, {:invalid_argument, "Missing required argument: client_id"}}

  def handle(_ctx, %{"action" => "approve"}),
    do: {:error, {:invalid_argument, "Missing required argument: request"}}

  def handle(_ctx, %{"action" => "resolve"}),
    do: {:error, {:invalid_argument, "Missing required argument: code"}}

  def handle(_ctx, %{"action" => action}), do: {:error, {:unknown_action, "pairing.#{action}"}}
  def handle(_ctx, _args), do: {:error, :action_missing}

  defp device_key(value) do
    case Encoding.unb64(value, Encoding.key_bytes()) do
      {:ok, device_key} ->
        {:ok, device_key}

      :error ->
        {:error,
         {:invalid_argument, "The device key is not unpadded base64url of a 32-byte public key"}}
    end
  end

  defp ref(nil), do: {:ok, nil}
  defp ref(ref) when is_binary(ref) and ref != "", do: {:ok, ref}
  defp ref(_ref), do: {:error, {:invalid_argument, "A waiting passkey is named by its ref"}}

  defp offered(waiting) do
    %{
      ref: waiting.ref,
      code: waiting.code,
      key: Prima.Identity.Key.encode(waiting.key),
      asked_at: waiting.asked_at |> DateTime.from_unix!(:millisecond) |> Prima.Time.iso8601()
    }
  end

  defp completed(%{client_id: client_id, certificate: certificate}),
    do: %{client_id: client_id, certificate: DeviceCert.encode(certificate)}

  defp listed(client) do
    %{
      client_id: client.client_id,
      kid: client.kid,
      standing: client.standing,
      source: client.source,
      paired_at: Prima.Time.iso8601(client.paired_at),
      certificate_expires_at: Prima.Time.iso8601(client.certificate_expires_at),
      current: client.current,
      holder_kind: client.holder_kind,
      display_name: client.display_name,
      storage: storage(client.storage),
      code: client.code,
      path: client.path
    }
  end

  defp install(install),
    do: %{install | paired_at: Prima.Time.iso8601(install.paired_at)}

  defp storage(nil), do: nil
  defp storage(%{root: root, data: data}), do: %{root: to_string(root), data: to_string(data)}

  # The ceremony's own refusals in the one refusal shape every surface
  # renders (`Prima.Refusal`), each with the sentence its person reads; the
  # vocabulary's and the stores' own reasons (a confirmation signal, a
  # rate limit, a standing or tenancy refusal) pass as they are.
  defp refusal(:proof_refused),
    do: refused(:unauthenticated, :proof_refused, "The device's proof of its key was refused")

  defp refusal(:stale_head), do: Prima.Refusal.classify(:stale_head)

  defp refusal(:revoked),
    do: refused(:forbidden, :revoked, "This device's pairing was revoked; pair it again")

  defp refusal(:not_standing),
    do:
      refused(
        :forbidden,
        :not_standing,
        "The person this pairing is for no longer stands in this athanor"
      )

  defp refusal(:renewal_exchange_only),
    do:
      refused(
        :forbidden,
        :renewal_exchange_only,
        "A paired device renews its certificate only through its device channel's renewal exchange"
      )

  defp refusal(:replayed),
    do: refused(:unauthenticated, :replayed, "This renewal proof was already used")

  defp refusal({:rate_limited, retry_after_ms}) when is_integer(retry_after_ms),
    do: {:rate_limited, div(retry_after_ms + 999, 1_000)}

  defp refusal(reason), do: reason

  defp refused(class, reason, message),
    do: %Prima.Refusal{class: class, reason: reason, message: message}
end
