# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.Vault do
  @moduledoc """
  Vault tool handlers for Sanctum's provider — thin argument
  mapping over `Sanctum.Vault`, which owns every rule. External plane
  only: guests have no enumeration API and no vault verbs. `list`
  answers the living entries, each with the standing answers that name
  it (`used_by`, by asker and caller, `null` when they cannot be read),
  beside the athanor's
  default per provider, an object keyed by provider hint naming one entry
  by id, and
  `set_default` makes one of the athanor's entries a provider's default:
  what a credential card suggests, binding nothing. `status`
  answers each living entry's name, kind, status, created and updated
  times and whether a standing answer names it, under no consent class,
  and never
  a value or a field.

  Material flows one way: `create` and `rotate` accept field values,
  nothing ever returns them. Every entry names its `destination`, where
  its material may go, and is attach-only unless `disclose` is true:
  `create` requires the destination, `authorize` requires it of a new
  entry, and `rebind` moves it, its disclosure or its field schema.
  """

  alias Sanctum.Context

  require Logger
  require Prima.ConsentSignal
  require Sanctum.Issuance
  alias Sanctum.Vault

  # What a revoke or a delete answers in `affected` when the standing
  # answers cannot be read.
  @unread "could not be read"

  # Where a credential may be sent, as its confirmation says it, its
  # provider before it and, for an account, its other addresses and its
  # scopes after it; a stored
  # destination that does not read admits nothing.
  @sent [
    {"provider", "Provider"},
    {"destination", "May be sent to"},
    {"hosts", "May be sent to"},
    {"scheme", "Scheme"},
    {"port", "Port"},
    {"methods", "Methods"},
    {"paths", "Paths"},
    {"refresh_address", "Its refresh token is sent to"},
    {"sign_in_address", "Signs you in at"},
    {"sign_in_extras", "And asks there for"},
    {"scopes", "Scopes"}
  ]

  @doc false
  # The tool's wire definition — schema and access annotations beside the
  # handler they gate; Sanctum.Provider assembles its roster from these.
  def definition do
    alias Prima.{Arg, Operation}
    # Mutations are interactive-consent surfaces (a signed-in session or a
    # paired device, by owner decision — no permission conjunct); list
    # admits the staging class so keys can enumerate entries.
    destination = fn opts ->
      Arg.new(
        "destination",
        {:record,
         [
           destination_field("hosts",
             required: true,
             description: "Hosts the material may go to: exact names, or *. and a name"
           ),
           destination_field("scheme", description: "https unless http is stated"),
           destination_field("port", description: "The port; the scheme's default when absent"),
           destination_field("methods",
             nullable: true,
             description:
               "HTTP methods admitted; null for any; a rebind names it, a new entry " <>
                 "admits any when absent"
           ),
           destination_field("paths",
             nullable: true,
             description:
               "Path prefixes admitted, each beginning with /; null for any; a rebind " <>
                 "names it, a new entry admits any when absent"
           )
         ]},
        opts
      )
    end

    disclose = fn description ->
      Arg.new("disclose", :boolean, default: false, description: description)
    end

    Operation.tool(
      [
        Operation.new("vault", "list", "List vault", [],
          kind: :read,
          planes: [:external],
          consent: :staging,
          answers: [listing_answer()]
        ),
        Operation.new(
          "vault",
          "status",
          "Vault entry status",
          [],
          kind: :read,
          planes: [:external],
          answers: [statuses_answer()]
        ),
        Operation.new(
          "vault",
          "set_default",
          "Set the default entry of a provider",
          [
            Arg.new("provider_hint", :string,
              required: true,
              description: "The provider whose default this becomes (e.g. 'openai.com')"
            ),
            Arg.new("entry_id", :string,
              required: true,
              description: "The entry of the athanor that becomes the default (vlt_…)"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new(
              "default",
              {:record,
               [
                 text("status", enum: ["default_set"]),
                 Arg.new(
                   "default",
                   {:record, [text("vault_entry_id"), text("provider_hint")]},
                   required: true
                 )
               ]},
              description: "The provider's default now"
            )
          ]
        ),
        Operation.new(
          "vault",
          "create",
          "Create vault",
          [
            Arg.new("name", :string,
              required: true,
              description: "Entry label — unique among living entries in the tenant"
            ),
            Arg.new("kind", :string,
              required: true,
              description: "What the entry holds",
              enum: Prima.CredentialKinds.all()
            ),
            Arg.new("fields", {:map, Arg.new(nil, :string)},
              description: "Secret material as name → value; names mirror field_names"
            ),
            Arg.new("provider_hint", :string,
              description:
                "Optional label (e.g. 'openai.com'), set at create only: it ranks the " <>
                  "entry first for a need of that provider, and an OAuth entry requires it"
            ),
            Arg.new("oauth_scopes", {:array, Arg.new(nil, :string)},
              description: "Binding field: scopes this credential was authorized for"
            ),
            Arg.new(
              "oauth_endpoints",
              {:record,
               [
                 Arg.new("authorize_url", :string),
                 Arg.new("token_url", :string),
                 Arg.new("provider", :string),
                 Arg.new("auth_style", :string, enum: ["params", "header"]),
                 Arg.new("extra_params", {:map, Arg.new(nil, :string)})
               ]}
            ),
            destination.(
              description: "Binding field: where the material may go — required, never defaulted"
            ),
            disclose.(
              "Binding field: true lets a reagent read the fields; " <>
                "otherwise they are never handed to a reagent"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new("created", {:record, [Arg.new("entry", entry(true), required: true)]},
              description: "The entry made, never its material"
            )
          ],
          words: %{
            title: "Add the credential",
            sentence: "Only what you allow can use it.",
            labels: @sent ++ [{"field_names", "Stored as"}, {"disclosed", "Reagents may read it"}]
          }
        ),
        Operation.new(
          "vault",
          "rename",
          "Rename vault",
          [
            Arg.new("id", :string, required: true, description: "Vault entry id (vlt_…)"),
            Arg.new("name", :string,
              required: true,
              description: "Entry label — unique among living entries in the tenant"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new(
              "renamed",
              {:record, [text("status", enum: ["renamed"]), text("id"), text("name")]},
              description: "The entry renamed"
            )
          ]
        ),
        Operation.new(
          "vault",
          "rotate",
          "Rotate vault",
          [
            Arg.new("id", :string, required: true, description: "Vault entry id (vlt_…)"),
            Arg.new("fields", {:map, Arg.new(nil, :string)},
              required: true,
              description: "Secret material as name → value; names mirror field_names"
            ),
            Arg.new("expected_payload_rev", :integer,
              required: true,
              description: "CAS token for rotate — the revision the caller last saw"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new(
              "rotated",
              {:record,
               [
                 text("status", enum: ["rotated"]),
                 text("id"),
                 Arg.new("payload_rev", :integer,
                   required: true,
                   min: 1,
                   description: "The revision its material is at now"
                 )
               ]},
              description: "The entry's material replaced"
            )
          ],
          words: %{
            title: "Replace the value of the credential",
            sentence: "The old value is gone for good."
          }
        ),
        Operation.new(
          "vault",
          "rebind",
          "Rebind vault",
          [
            Arg.new("id", :string, required: true, description: "Vault entry id (vlt_…)"),
            Arg.new("field_names", {:array, Arg.new(nil, :string)},
              description: "Binding field: the material's field schema (rebind only)"
            ),
            destination.(description: "Binding field: where the material may go"),
            Arg.new("disclose", :boolean,
              description:
                "Binding field: true lets a reagent read the fields; false makes the " <>
                  "entry attach-only"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new(
              "rebound",
              {:record,
               [
                 text("binding_digest",
                   description: "The digest of the binding it stands on now"
                 ),
                 text("status", enum: ["rebound"])
               ]},
              description: "The entry rebound"
            )
          ],
          words: %{
            title: "Widen the reach of the credential",
            sentence: nil,
            labels: [
              {"destination", "Destination"},
              {"destination_before", "Destination before"},
              {"hosts", "Hosts"},
              {"hosts_before", "Hosts before"},
              {"scheme", "Scheme"},
              {"scheme_before", "Scheme before"},
              {"port", "Port"},
              {"port_before", "Port before"},
              {"methods", "Methods"},
              {"methods_before", "Methods before"},
              {"paths", "Paths"},
              {"paths_before", "Paths before"},
              {"field_names", "Fields"},
              {"field_names_before", "Fields before"},
              {"disclosed", "Fields shown"},
              {"disclosed_before", "Fields shown before"}
            ]
          }
        ),
        Operation.new(
          "vault",
          "authorize",
          "Authorize vault",
          [
            Arg.new("id", :string, description: "Vault entry id (vlt_…)"),
            Arg.new("name", :string,
              description: "Entry label — unique among living entries in the tenant"
            ),
            Arg.new("provider_hint", :string,
              description: "Immutable provider tag (e.g. 'google'); set at create only"
            ),
            Arg.new("oauth_scopes", {:array, Arg.new(nil, :string)},
              description:
                "Scopes to authorize: a new entry's, or a re-authorization's (the one way " <>
                  "an entry's scopes change)"
            ),
            Arg.new(
              "oauth_endpoints",
              {:record,
               [
                 Arg.new("authorize_url", :string),
                 Arg.new("token_url", :string),
                 Arg.new("provider", :string),
                 Arg.new("auth_style", :string, enum: ["params", "header"]),
                 Arg.new("extra_params", {:map, Arg.new(nil, :string)})
               ]},
              description:
                "A new entry's endpoints, for a provider with no preset; fixed once created"
            ),
            destination.(
              description:
                "A new entry's destination, where its token may go — required for a new entry"
            ),
            disclose.(
              "A new entry's disclosure: true lets a reagent be dispensed its token; " <>
                "otherwise it is never handed to a reagent"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new(
              "grant",
              {:record,
               [
                 text("url", description: "Where the person signs in to the provider"),
                 text("state", description: "The grant's state, which its return names")
               ]},
              description: "The grant begun"
            )
          ],
          words: %{
            title: "Connect an account as the credential",
            sentence: "Only what you allow can use it.",
            labels: @sent ++ [{"disclosed", "Reagents may read it"}]
          }
        ),
        Operation.new(
          "vault",
          "revoke",
          "Revoke vault",
          [Arg.new("id", :string, required: true, description: "Vault entry id (vlt_…)")],
          reduces_authority: true,
          kind: :destructive,
          planes: [:external],
          consent: :interactive,
          answers: [took("revoked", [])],
          describe: {__MODULE__, :described_revoke},
          words: %{
            title: "Revoke the credential",
            sentence: nil,
            labels: effect_labels()
          }
        ),
        Operation.new(
          "vault",
          "delete",
          "Delete vault",
          [Arg.new("id", :string, required: true, description: "Vault entry id (vlt_…)")],
          kind: :destructive,
          planes: [:external],
          consent: :interactive,
          answers: [took("deleted", [text("value", enum: ["erased"])])],
          describe: {__MODULE__, :described_delete},
          words: %{
            title: "Delete the credential",
            sentence: nil,
            labels: effect_labels()
          }
        )
      ],
      description:
        "Manage vault entries — the operator's credentials, used by the reagents a person's answer allows. Material is sealed at rest and never read back; rotate replaces material, rebind changes what the credential talks to, and revoke and delete end the entry's shares and answer which reagents' standing answers, which stay, no longer serve.",
      title: "Vault"
    )
  end

  # A destination's fields as `Prima.Destination`'s grammar bounds them: one
  # definition for the argument that sets a destination and the answer that
  # shows one, each giving its own presence and words.
  defp destination_field(name, opts) do
    alias Prima.Arg

    {type, bounds} =
      case name do
        "hosts" -> {{:array, Arg.new(nil, :string)}, min: 1, max: Prima.Destination.max_entries()}
        "scheme" -> {:string, enum: ["http", "https"]}
        "port" -> {:integer, min: 1, max: 65_535}
        "methods" -> {{:array, Arg.new(nil, :string, enum: Prima.Destination.methods())}, min: 1}
        "paths" -> {{:array, Arg.new(nil, :string)}, min: 1, max: Prima.Destination.max_entries()}
      end

    Arg.new(name, type, bounds ++ opts)
  end

  # What vault's actions answer, never a value or a field's material. No
  # word of an entry names an action: a view of the tool shows these to a
  # caller shown only some of its actions.

  defp text(name, opts \\ []), do: Prima.Arg.new(name, :string, [required: true] ++ opts)

  defp strings, do: {:array, Prima.Arg.new(nil, :string)}

  defp entry_status,
    do: text("status")

  defp kind, do: text("kind", enum: Prima.CredentialKinds.all())

  # An entry as `Sanctum.Vault` shows it: its metadata and binding, with
  # the standing answers that name it.
  # A creation answers the entry it wrote: active, its destination, no
  # uses and revision 0.
  defp entry(created \\ false) do
    {:record,
     [
       text("id"),
       text("name"),
       kind(),
       text("provider_hint", description: "Empty when the entry names none"),
       if(created, do: text("status", enum: ["active"]), else: entry_status()),
       Prima.Arg.new("field_names", strings(), required: true),
       Prima.Arg.new("oauth_scopes", strings(), required: true),
       Prima.Arg.new(
         "destination",
         {:record,
          [
            destination_field("hosts", required: true, example: ["example.org"]),
            destination_field("scheme", required: true),
            destination_field("port", description: "Absent, the scheme's default"),
            destination_field("methods", description: "Absent, any"),
            destination_field("paths", example: ["/"], description: "Absent, any")
          ]},
         required: true,
         nullable: not created,
         description: "Where its material may go"
       ),
       Prima.Arg.new("attach_only", :boolean, required: true),
       Prima.Arg.new(
         "payload_rev",
         :integer,
         [required: true, min: 0, description: "The revision its material is at"] ++
           if(created, do: [max: 0], else: [])
       ),
       text("last_used_at", nullable: true, description: "ISO 8601"),
       text("created_at", description: "ISO 8601"),
       Prima.Arg.new(
         "used_by",
         {:array, Prima.Arg.new(nil, {:record, [text("asker"), text("caller")]})},
         required: true,
         nullable: not created,
         max: if(created, do: 0),
         description: "The standing answers that name it, null when they cannot be read"
       )
     ]}
  end

  defp listing_answer do
    Prima.Arg.new(
      "listing",
      {:record,
       [
         Prima.Arg.new("entries", {:array, Prima.Arg.new(nil, entry())}, required: true),
         Prima.Arg.new(
           "defaults",
           {:map, Prima.Arg.new(nil, {:record, [text("vault_entry_id")]})},
           required: true,
           description: "The athanor's default entry, by provider hint"
         )
       ]},
      description: "The athanor's living entries and its defaults"
    )
  end

  defp statuses_answer do
    Prima.Arg.new(
      "statuses",
      {:record,
       [
         Prima.Arg.new(
           "entries",
           {:array,
            Prima.Arg.new(
              nil,
              {:record,
               [
                 text("id"),
                 text("name"),
                 kind(),
                 entry_status(),
                 text("created_at", description: "ISO 8601"),
                 text("updated_at", description: "ISO 8601"),
                 Prima.Arg.new("bound", :boolean,
                   required: true,
                   description: "Whether a standing answer names it"
                 )
               ]}
            )},
           required: true
         )
       ]},
      description: "Each living entry's standing"
    )
  end

  # What a revoke or a delete took: the entry by its name, the shares it
  # ended and the reagents whose standing answers no longer serve.
  defp took(status, more) do
    Prima.Arg.new(
      "receipt",
      {:record,
       [
         text("status", enum: [status]),
         text("id"),
         text("entry", description: "The entry's name"),
         Prima.Arg.new(
           "shares",
           {:array,
            Prima.Arg.new(
              nil,
              {:record, [text("id"), text("audience", description: "Who it was offered to")]}
            )},
           required: true,
           description: "The shares it ended"
         ),
         Prima.Arg.new("affected", :json,
           required: true,
           example: [],
           description:
             "The reagents whose standing answers no longer serve, by their " <>
               "references, or the sentence \"#{@unread}\" when they cannot be read"
         )
       ] ++ more},
      description: "What went"
    )
  end

  @doc """
  The one stream a canvas reads of the vault, `vault.changes`: each
  standing entry of the athanor by its `name`, its credential kind as
  `type` and its `status` (`fine` or `needs_reauthorisation`), `changed`
  as a committed write left it and `removed` by name once a delete, a
  revoke or a rename takes the name away (`Sanctum.Vault.standing/2`,
  published by the host's bridge). Never a value, a field, a destination
  or a last use. Its refresh is every standing entry, each as `changed`.
  Under the delivery contract (`Compendium.Canvas.catalog/1`) an item is
  an entry by its name, and its picture is read again after fifteen
  minutes.
  """
  def streams do
    [
      %Prima.Provider.Stream{
        name: "vault.changes",
        topic: :vault_entries,
        projection: ["kind", "name", "type", "status" | Prima.Provider.Stream.delivery_fields()],
        deadline_bound: 86_400,
        shape: Prima.Provider.Stream.delivered(vault_changes_shape()),
        reads: "reads your vault's entries by name, type and state, never their values",
        refresh: {__MODULE__, :standing},
        key: "name",
        removal: "removed",
        stale_after: 900
      }
    ]
  end

  @doc """
  The refresh of `vault.changes`: every standing entry of the caller's
  athanor as `changed` (`Sanctum.Vault.standing_entries/1`). The subject
  is none.
  """
  @spec standing(Context.t(), nil) :: {:ok, [map()]} | {:error, term()}
  def standing(%Context{athanor_id: athanor_id} = ctx, _subject)
      when is_binary(athanor_id) and athanor_id != "" do
    began = DateTime.utc_now()

    with {:ok, entries} <- Vault.standing_entries(ctx) do
      {:ok,
       Enum.map(
         entries,
         &(&1 |> Map.put(:kind, :changed) |> Prima.Provider.Stream.stamped(began))
       )}
    end
  end

  def standing(%Context{}, _subject), do: {:error, :no_athanor}

  defp vault_changes_shape do
    {:ok, shape} =
      Prima.Canvas.Shape.validate(%{
        "type" => "object",
        "fields" => %{
          "kind" => %{"type" => "enum", "values" => ["changed", "removed"]},
          "name" => %{"type" => "string"},
          "type" => %{
            "type" => "enum",
            "nullable" => true,
            "values" => Prima.CredentialKinds.all()
          },
          "status" => %{
            "type" => "enum",
            "nullable" => true,
            "values" => ["fine", "needs_reauthorisation"]
          }
        },
        "required" => ["kind", "name"]
      })

    shape
  end

  def handle(%Context{} = ctx, %{"action" => "list"}) do
    # Enumeration is operator data: a person's own surfaces may see each
    # living entry's metadata (`entry_view`, never material) and the
    # athanor's default per provider. The registry gate already applies consent:
    # :staging from the annotation — this arm is deliberate defense in
    # depth for direct callers of the handler. The entries and their
    # defaults answer together or not at all.
    with :ok <- Sanctum.Consent.Authz.authorize_staging(ctx),
         {:ok, entries} <- Vault.list(ctx),
         {:ok, defaults} <- Vault.defaults(ctx) do
      {:ok, %{entries: entries, defaults: defaults}}
    else
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  # Each living entry's name, kind, status, created and updated times and
  # whether a standing answer names it: a read of standing that carries no
  # material and no field.
  def handle(%Context{} = ctx, %{"action" => "status"}) do
    case Vault.status(ctx) do
      {:ok, entries} -> {:ok, %{entries: Enum.map(entries, &status_json/1)}}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  # The default a credential card suggests for a provider: one of the
  # athanor's entries. It binds nothing.
  def handle(%Context{} = ctx, %{"action" => "set_default"} = args) do
    params =
      %{provider_hint: args["provider_hint"]}
      |> Prima.MapUtil.put_present(:entry_id, args["entry_id"])

    case Vault.set_default(ctx, params) do
      {:ok, default} -> {:ok, %{status: "default_set", default: default}}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "create", "name" => name, "kind" => kind} = args) do
    params =
      %{name: name, kind: kind, fields: Map.get(args, "fields", %{})}
      |> Prima.MapUtil.put_present(:provider_hint, args["provider_hint"])
      |> Prima.MapUtil.put_present(:oauth_endpoints, args["oauth_endpoints"])
      |> Prima.MapUtil.put_present(:oauth_scopes, args["oauth_scopes"])
      |> Prima.MapUtil.put_present(:destination, args["destination"])
      |> Prima.MapUtil.put_present(:disclose, args["disclose"])

    case Vault.create(ctx, params) do
      {:ok, view} -> {:ok, %{entry: view}}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  def handle(_ctx, %{"action" => "create"}) do
    {:error,
     {:invalid_argument,
      "create requires name and kind (#{Enum.join(Prima.CredentialKinds.all(), " | ")})"}}
  end

  def handle(%Context{} = ctx, %{"action" => "rename", "id" => id, "name" => name}) do
    case Vault.rename(ctx, id, name) do
      :ok -> {:ok, %{status: "renamed", id: id, name: name}}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  def handle(_ctx, %{"action" => "rename"}) do
    {:error, {:invalid_argument, "rename requires id and name"}}
  end

  def handle(%Context{} = ctx, %{
        "action" => "rotate",
        "id" => id,
        "fields" => fields,
        "expected_payload_rev" => expected
      })
      when is_map(fields) and is_integer(expected) do
    case Vault.rotate(ctx, %{id: id, fields: fields, expected_payload_rev: expected}) do
      {:ok, new_rev} -> {:ok, %{status: "rotated", id: id, payload_rev: new_rev}}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  def handle(_ctx, %{"action" => "rotate"}) do
    {:error,
     {:invalid_argument, "rotate requires id, fields and expected_payload_rev (the CAS token)"}}
  end

  # Start a browser OAuth grant for a vault entry: `id` re-authorizes an
  # existing oauth entry (+ optional `oauth_scopes`, the scopes it is
  # re-granted for); `name` + `provider_hint` + `destination` (+ optional
  # `oauth_scopes` / `oauth_endpoints` / `disclose`) mints a new one on
  # completion. Endpoints named beside an `id` go to the grant, which
  # refuses them: an entry's endpoints are fixed, and dropping them would
  # answer a request other than the one made. A destination or a
  # disclosure beside an `id` is refused here for the same reason: an
  # existing entry's are moved by `rebind`.
  def handle(%Context{} = ctx, %{"action" => "authorize"} = args) do
    params =
      case args do
        %{"id" => id} when is_binary(id) ->
          if Map.has_key?(args, "destination") or Map.has_key?(args, "disclose") do
            :rebind_fields
          else
            %{entry_id: id}
            |> Prima.MapUtil.put_present(:endpoints, args["oauth_endpoints"])
            |> Prima.MapUtil.put_present(:scopes, args["oauth_scopes"])
          end

        %{"name" => name, "provider_hint" => provider} ->
          %{
            name: name,
            provider: provider,
            scopes: Map.get(args, "oauth_scopes", []),
            endpoints: args["oauth_endpoints"]
          }
          |> Prima.MapUtil.put_present(:destination, args["destination"])
          |> Prima.MapUtil.put_present(:disclose, args["disclose"])

        _ ->
          :invalid
      end

    with %{} <- params,
         {:ok, result} <- Sanctum.Vault.OAuthGrant.authorize_url(ctx, params) do
      {:ok, %{url: result.url, state: result.state}}
    else
      :invalid ->
        {:error,
         {:invalid_argument,
          "authorize requires id (re-auth) or name + provider_hint + destination " <>
            "(new connection)"}}

      :rebind_fields ->
        {:error,
         {:invalid_argument,
          "destination and disclose name a new entry's; change an existing entry's with rebind"}}

      {:error, reason} ->
        {:error, fmt(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "rebind", "id" => id} = args) do
    # The declaration names no OAuth endpoints or scopes; a caller that
    # hands them to the handler past it is refused for them by the vault
    # (`:endpoints_immutable`, `:scopes_need_reauthorization`), never
    # answered as though it had asked for less.
    params =
      %{id: id}
      |> Prima.MapUtil.put_present(:oauth_endpoints, args["oauth_endpoints"])
      |> Prima.MapUtil.put_present(:oauth_scopes, args["oauth_scopes"])
      |> Prima.MapUtil.put_present(:field_names, args["field_names"])
      |> Prima.MapUtil.put_present(:destination, args["destination"])
      |> Prima.MapUtil.put_present(:disclose, args["disclose"])

    case Vault.rebind(ctx, params) do
      {:ok, result} -> {:ok, Map.put(result, :status, "rebound")}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  def handle(_ctx, %{"action" => "rebind"}) do
    {:error, {:invalid_argument, "rebind requires id and at least one binding field"}}
  end

  def handle(%Context{} = ctx, %{"action" => "revoke", "id" => id}) do
    case Vault.revoke(ctx, id) do
      {:ok, took} -> {:ok, took_answer(took, id, :revoke)}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  def handle(_ctx, %{"action" => "revoke"}) do
    {:error, {:invalid_argument, "revoke requires id"}}
  end

  def handle(%Context{} = ctx, %{"action" => "delete", "id" => id}) do
    case Vault.delete(ctx, id) do
      {:ok, took} -> {:ok, took_answer(took, id, :delete)}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  def handle(_ctx, %{"action" => "delete"}) do
    {:error, {:invalid_argument, "delete requires id"}}
  end

  def handle(_ctx, _args) do
    {:error, Prima.Provider.invalid_action("vault", action_enum())}
  end

  # ---------------------------------------------------------------------------
  # What a revoke or a delete takes, before and after
  # ---------------------------------------------------------------------------

  @doc false
  # What revoking the entry would take now, as the vault reads it
  # (`Sanctum.Vault.impact/3`), for a card and a page to show before the
  # act, what still uses the entry its one sentence; and, from what the act
  # answered, what it took.
  def described_revoke(%Context{} = ctx, %{"id" => id}) when is_binary(id),
    do: described_effect(ctx, id, :revoke)

  def described_revoke(_ctx, _args), do: {:error, {:invalid_argument, "revoke requires id"}}

  @doc false
  def described_revoke(_ctx, _args, took), do: took_receipt(took)

  @doc false
  # The same, of deleting the entry. That its value was erased is the
  # receipt's fact alone.
  def described_delete(%Context{} = ctx, %{"id" => id}) when is_binary(id),
    do: described_effect(ctx, id, :delete)

  def described_delete(_ctx, _args), do: {:error, {:invalid_argument, "delete requires id"}}

  @doc false
  def described_delete(_ctx, _args, took), do: took_receipt(took)

  defp described_effect(ctx, id, act) do
    case Vault.impact(ctx, id, act) do
      {:ok, impact} ->
        took = impact |> took_answer(id, act) |> Map.delete(:value)
        {:ok, %{details: effect_details(took), takes: %{}, sentence: still_used(impact)}}

      {:error, reason} ->
        {:error, fmt(reason)}
    end
  end

  # What still uses an entry, one of a kind by its name and several by
  # their count, or nil when nothing does. A revoked entry serves nothing.
  # Where any of it could not be read, that is said rather than a list
  # that might be short.
  defp still_used(%{status: "revoked"}), do: nil

  defp still_used(%{readers: readers, affected: affected})
       when readers == :unread or affected == :unread,
       do: "What uses it could not be read."

  defp still_used(%{readers: readers, affected: affected, shares: shares}) do
    named = [
      {"the program", "program", readers.programs},
      {"the connection", "connection", readers.connections}
    ]

    used =
      for({one, many, [_ | _] = names} <- named, do: named(one, many, names)) ++
        for {what, [_ | _] = some} <- [{"reagent", affected}, {"share", shares}],
            do: counted(some, what)

    case {used, length(readers.programs ++ readers.connections ++ affected ++ shares)} do
      {[], 0} -> nil
      {used, 1} -> listed(used) <> " still uses it."
      {used, _several} -> listed(used) <> " still use it."
    end
  end

  defp named(one, _many, [name]), do: "#{one} #{name}"
  defp named(_one, many, names), do: counted(names, many)

  defp counted([_one], what), do: "1 #{what}"
  defp counted(many, what), do: "#{length(many)} #{what}s"

  defp listed(used) do
    said =
      case Enum.split(used, -1) do
        {[], [one]} -> one
        {init, [last]} -> Enum.join(init, ", ") <> " and " <> last
      end

    String.replace_prefix(said, "the ", "The ")
  end

  # What a revoke or a delete answers it took: the entry by its name, the
  # shares it ended, each by its id and who it was offered to, the
  # reagents whose standing answers no longer serve (or that they could
  # not be read), and for a delete that the value is erased.
  defp took_answer(%{name: name, shares: shares, affected: affected}, id, act) do
    answer = %{
      status: if(act == :revoke, do: "revoked", else: "deleted"),
      id: id,
      entry: name,
      shares: shares,
      affected: if(affected == :unread, do: @unread, else: affected)
    }

    if act == :delete, do: Map.put(answer, :value, "erased"), else: answer
  end

  defp took_receipt(%{entry: _, shares: _, affected: _} = took) do
    kept = Map.take(took, [:status, :id, :entry, :shares, :affected, :value])
    {:ok, %{details: effect_details(kept), kept: kept}}
  end

  defp took_receipt(_other), do: {:error, :unreadable}

  defp effect_details(%{entry: name, shares: shares, affected: affected} = took) do
    details = %{
      "entry" => name,
      "shares" => lines(Enum.map(shares, & &1.audience)),
      "affected" => if(is_list(affected), do: lines(affected), else: affected)
    }

    case took do
      %{value: value} -> Map.put(details, "value", value)
      _revoked -> details
    end
  end

  defp lines([]), do: "none"
  defp lines(lines), do: lines

  # Read in the question and in the receipt alike, so each label is true
  # before the act and after it.
  defp effect_labels,
    do: [
      {"entry", "Credential"},
      {"shares", "Its shares"},
      {"affected", "Will ask again"},
      {"value", "Its value"}
    ]

  # ---------------------------------------------------------------------------

  defp status_json(entry) do
    %{
      id: entry.id,
      name: entry.name,
      kind: entry.kind,
      status: entry.status,
      created_at: iso8601(entry.created_at),
      updated_at: iso8601(entry.updated_at),
      bound: entry.bound
    }
  end

  defp iso8601(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  defp iso8601(_absent), do: nil

  defp fmt({:surface_not_permitted, method}) do
    "consent_class_required: vault mutations need a person's signed-in session or a paired device, got #{method}"
  end

  defp fmt(:guest_plane),
    do: "consent_class_required: guest-plane contexts cannot reach the vault"

  # A credential entry's own answers (`Sanctum.Consent.Authz`) pass as they
  # are: the confirmation signal, whose id the surface confirms, and the
  # refusals the decision gives.
  defp fmt({:confirmation_required, payload} = signal)
       when Prima.ConsentSignal.is_signal(:confirmation_required, payload),
       do: signal

  defp fmt(reason) when reason in [:identity_stale, :identity_gone, :missing_tenant, :not_owner],
    do: reason

  defp fmt({:conflict, message} = conflict) when is_binary(message), do: conflict

  defp fmt(:name_taken), do: "name_taken: a living entry already holds that name"

  defp fmt(:payload_conflict),
    do: "payload_conflict: re-read the entry and retry with its revision"

  defp fmt(:field_names_changed),
    do: "field_names_changed: a rotation replaces values only; each field keeps its name"

  defp fmt(:field_named_twice),
    do:
      {:invalid_argument,
       "field_named_twice: the field list names a field twice; name each field once"}

  defp fmt(:not_found), do: "not_found"

  defp fmt({:invalid_argument, message} = refusal) when is_binary(message), do: refusal

  # A change that cannot be shown whole where it is confirmed, as the
  # confirmation refuses it (`Sanctum.Consent.Authz`).
  defp fmt(%Prima.Refusal{} = refusal), do: refusal

  defp fmt({:provider_mismatch, hint}) when is_binary(hint),
    do: "provider_mismatch: the entry is not of the provider #{hint}"

  # The caller's standing, refused where the entry is written
  # (`Sanctum.Issuance`, held from a paired device): a standing refusal in
  # its own sentence, never an unavailable store.
  defp fmt(reason) when Sanctum.Issuance.standing_refusal?(reason),
    do: Sanctum.Issuance.standing_refusal(reason)

  defp fmt(:name_required), do: "name_required: an entry needs a name"

  defp fmt(:destination_required),
    do:
      "destination_required: an entry names where its material may go " <>
        "(destination: hosts, and optionally scheme, port, methods and paths)"

  defp fmt({:invalid_destination, reason}),
    do: "invalid_destination: " <> destination_refusal(reason)

  defp fmt(:invalid_disclose), do: "invalid_disclose: disclose is true or false"

  defp fmt(:no_binding_changes),
    do: "no_binding_changes: rebind needs at least one field to change"

  defp fmt(:binding_moved),
    do: "binding_moved: the entry was rebound since you read it; re-read and retry"

  # A rebind of an entry an active share names (`Arca.VaultStorage`): it
  # stays shareable, attach-only and to named methods and paths.
  defp fmt({:shared, _id}), do: "shared: this key is shared, so it stays attach-only"

  defp fmt({:shared_destination_incomplete, _id}),
    do:
      "shared_destination_incomplete: this key is shared, so its destination must " <>
        "name methods and paths"

  defp fmt({:entry_unavailable, status}),
    do: "entry_unavailable: the entry is #{status}"

  # An OAuth grant for a provider with no OAuth client set travels as data:
  # each surface says it in its own words, the Vault page offering Set
  # client with the return address to register.
  defp fmt({:oauth_client_required, provider} = refusal) when is_binary(provider), do: refusal

  # An OAuth entry's endpoints, fixed when it is created
  # (`Sanctum.Vault.OAuth`): refusals of the request's own shape, each in
  # its own sentence, never an unavailable vault.
  defp fmt(:endpoints_immutable),
    do:
      "endpoints_immutable: an OAuth entry's endpoints are fixed when it is created; " <>
        "create a new entry for other endpoints"

  defp fmt(:endpoints_preset_conflict),
    do:
      "endpoints_preset_conflict: this provider's endpoints are preset; " <>
        "leave oauth_endpoints out"

  defp fmt(:endpoints_required),
    do:
      "endpoints_required: this provider has no preset; " <>
        "oauth_endpoints must name an authorize_url and a token_url"

  defp fmt(:endpoints_must_use_https),
    do: "endpoints_must_use_https: an authorize_url and a token_url must both use https://"

  defp fmt({:secret_in_endpoint, key} = reason),
    do: %Prima.Refusal{
      class: :invalid_argument,
      reason: reason,
      message:
        "The #{address(key)} holds a user name, a password or a secret, which would be stored and " <>
          "shown in clear. Take it out: CYFR sends the sign-in app's secret itself."
    }

  defp fmt({:unread_endpoint, key} = reason),
    do: %Prima.Refusal{
      class: :invalid_argument,
      reason: reason,
      message: "The #{address(key)} does not read as an address: type it again."
    }

  defp fmt({:reserved_extra_param, name}) when is_binary(name),
    do:
      "reserved_extra_param: extra_params may not set #{inspect(name)}, " <>
        "which the authorization flow sets itself"

  defp fmt(:scopes_need_reauthorization),
    do:
      "scopes_need_reauthorization: an OAuth entry's scopes are the ones its token was " <>
        "granted for; re-authorize the entry (authorize with its id and the new oauth_scopes)"

  defp fmt(:provider_required),
    do: "provider_required: an OAuth entry names its provider in provider_hint"

  defp fmt(:scopes_required),
    do:
      "scopes_required: a re-authorization names at least one scope, " <>
        "or leaves oauth_scopes out to keep the entry's"

  # A reason this tool has no sentence for is not rendered here: a typed
  # refusal travels as data and each surface says it in its own words
  # (the external wire, the console, the in-chain guest view). What the
  # vault still owns is the sanitizing — an internal reason on THIS
  # surface can carry credential material, and a renderer that inspects
  # an unknown term would spell it out — so the term is logged sanitized
  # and bounded here, and what leaves is one word carrying none of it.
  defp fmt(reason) do
    Logger.warning(
      "[Sanctum.Providers.Vault] unrenderable reason: " <>
        inspect(Prima.Sanitizer.sanitize(reason), limit: 20, printable_limit: 200)
    )

    {:unavailable, "Vault"}
  end

  # The destination grammar's refusal, in fixed words: the offending value
  # is the caller's own input and is not repeated back.
  defp destination_refusal(:hosts_required), do: "it names at least one host"
  defp destination_refusal(:not_a_map), do: "it is an object"
  defp destination_refusal({:unknown_key, _key}), do: "it names an unknown field"

  defp destination_refusal({:invalid_host, _host}),
    do: "a host is a name alone, such as api.example.com. Leave out https:// and the path."

  defp destination_refusal({:invalid_scheme, _}), do: "the scheme is http or https"
  defp destination_refusal({:invalid_port, _}), do: "the port is 1 to 65535"
  defp destination_refusal({:invalid_method, _}), do: "a method is outside the HTTP vocabulary"
  defp destination_refusal({:invalid_path, _}), do: "a path is outside the path grammar"
  defp destination_refusal({:invalid_list, field}), do: "#{field} is a list"
  defp destination_refusal({:empty, field}), do: "#{field}, when present, is not empty"
  defp destination_refusal({:too_many, field}), do: "#{field} names too many entries"

  defp destination_refusal({:omitted, field}),
    do: "a rebind names #{field}: a list, or null for any"

  defp destination_refusal(_other), do: "it is outside the destination grammar"

  defp action_enum, do: Prima.Provider.action_enum(definition())

  defp address("authorize_url"), do: "Authorize URL"
  defp address("token_url"), do: "Token URL"
end
