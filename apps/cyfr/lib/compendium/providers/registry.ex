# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.Registry do
  @moduledoc """
  Registry tool handlers for the Compendium's provider: a person's
  namespaces at cyfr.run, push tokens, members, abuse reports, the
  registry's policies and appeals. A person's name is claimed where their
  account is made, at the account pages.

  Every operation that speaks for the person at the registry (a token
  mint, an appeal, a publisher claim and its verification) is one request
  a key of their account signs, in two calls of the same action with the
  same arguments, the shape
  `confirmation.request` and `confirm` have. Without an `answer`, the
  action composes the registry request for the caller's account and
  answers `request`, the `Prima.SignIn` request of purpose `registry`
  that carries it (`Sanctum.SignIn`), bound to what asked: a protected
  device's channel, whose terminal signs the registry request itself, or
  the person's browser session, with `url`, the account pages' sign page
  where their passkey signs it. With the `answer` (the passkey's, as the
  account pages return it, or the registry request the terminal signed),
  the request held for it is taken, the answer checked against it and
  against this call's operation and body, and the signed request sent
  (`Compendium.Registry.Client.signed/2`); then `complete/2` does what
  the operation's success does: a token mint records the personal
  namespace the registry names and stores every push token, a
  verification the founding member's token. A browser's answer returns to
  the sign-in page, which completes it the same way
  (`Compendium.complete_registry/2`). This CYFR holds no key of anyone's
  and signs nothing. That signature, by a key of the account over this
  exact operation and body, is the operation's fresh confirmation, so the
  push tokens a mint stores ask for no other; a token issued under a
  stored push token, which no key signs, asks one
  (`Sanctum.RegistryCredentials.confirm_issuance/4`). Namespace
  administration (tokens, members) stays under the namespace's stored
  push token.
  """

  alias Sanctum.Context
  alias Compendium.Providers.Shared
  alias Compendium.Registry.{Client, CredentialStore}

  @identity_mutations ~w(claim_publisher verify_publisher tokens_issue tokens_revoke members_add members_update members_remove sync)

  # Every action that sends a change to the registry — a POST that claims,
  # verifies, mints, adds, updates, reports or appeals — reaches
  # outside the home and is `external`; a DELETE there (`tokens_revoke`,
  # `members_remove`) is `destructive`. The reads stay `read`.

  @doc false
  # The tool's wire definition — schema and access annotations beside the
  # handler they gate; Compendium.Provider assembles its roster from these.
  def definition do
    alias Prima.{Arg, Operation}

    Operation.tool(
      [
        Operation.new("registry", "sync", "Sync registry tokens", [answer_arg()],
          kind: :external,
          consent: :interactive,
          planes: [:external],
          permission: :entry_manage,
          answers: request_answers("tokens.mint") ++ [synced_answer()]
        ),
        Operation.new(
          "registry",
          "claim_publisher",
          "Claim publisher registry",
          [
            Arg.new("slug", :string,
              required: true,
              description: "Namespace slug. Claim and verification require a publisher domain."
            ),
            answer_arg()
          ],
          kind: :external,
          consent: :interactive,
          planes: [:external],
          permission: :entry_manage,
          answers:
            request_answers("publisher.claim") ++
              [registry_object("claimed", "With answer: the registry's answer to the claim")]
        ),
        Operation.new(
          "registry",
          "verify_publisher",
          "Verify publisher registry",
          [
            Arg.new("slug", :string,
              required: true,
              description: "Namespace slug. Claim and verification require a publisher domain."
            ),
            answer_arg()
          ],
          kind: :external,
          consent: :interactive,
          planes: [:external, :in_chain],
          permission: :entry_manage,
          answers: request_answers("publisher.verify") ++ [verified_answer()]
        ),
        Operation.new(
          "registry",
          "tokens_list",
          "Tokens list registry",
          [
            Arg.new("slug", :string,
              required: true,
              description: "Namespace slug. Claim and verification require a publisher domain."
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [
            registry_json("tokens", "The namespace's push tokens, as the registry lists them")
          ]
        ),
        Operation.new(
          "registry",
          "tokens_issue",
          "Tokens issue registry",
          [
            Arg.new("slug", :string,
              required: true,
              description: "Namespace slug. Claim and verification require a publisher domain."
            ),
            Arg.new("label", :string,
              description: "Human-readable label for the issued push token"
            )
          ],
          kind: :external,
          consent: :interactive,
          planes: [:external],
          permission: :entry_manage,
          answers: [
            registry_json(
              "issued",
              "The push token the registry issued, its secret in token, shown once"
            )
          ],
          words: %{
            title: "Issue a token for the registry namespace",
            sentence: "Whoever holds it publishes to this namespace until you revoke it.",
            labels: %{
              "label" => "Label",
              "registry" => "Registry"
            }
          }
        ),
        Operation.new(
          "registry",
          "tokens_revoke",
          "Tokens revoke registry",
          [
            Arg.new("slug", :string,
              required: true,
              description: "Namespace slug. Claim and verification require a publisher domain."
            ),
            Arg.new("token_id", :string,
              required: true,
              description: "Token id (for tokens_revoke)"
            )
          ],
          kind: :destructive,
          consent: :interactive,
          planes: [:external, :in_chain],
          permission: :entry_manage,
          destroys: "token_id",
          answers: [
            receipt_answer("revoked", "The push token's id", "The push token revoked")
          ],
          words: %{
            title: "Revoke the push token",
            sentence:
              "Anything publishing with it to its namespace stops being able to. If it is the " <>
                "token this CYFR holds, get a push token again afterwards.",
            labels: %{"revoked" => "Revoked token", "namespace" => "Namespace"}
          }
        ),
        Operation.new(
          "registry",
          "members_list",
          "Members list registry",
          [
            Arg.new("slug", :string,
              required: true,
              description: "Namespace slug. Claim and verification require a publisher domain."
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [
            registry_json("members", "The namespace's members, as the registry lists them")
          ]
        ),
        Operation.new(
          "registry",
          "members_add",
          "Members add registry",
          [
            Arg.new("slug", :string,
              required: true,
              description: "Namespace slug. Claim and verification require a publisher domain."
            ),
            Arg.new("target_personal_slug", :string,
              required: true,
              description: "Target user's personal namespace slug (for members_*)"
            ),
            Arg.new("role", :string,
              required: true,
              description: "Member role (for members_add / members_update)",
              enum: ["admin", "member"]
            )
          ],
          kind: :external,
          consent: :interactive,
          planes: [:external],
          permission: :entry_manage,
          answers: [registry_json("member", "The member added, as the registry answers it")]
        ),
        Operation.new(
          "registry",
          "members_update",
          "Members update registry",
          [
            Arg.new("slug", :string,
              required: true,
              description: "Namespace slug. Claim and verification require a publisher domain."
            ),
            Arg.new("target_personal_slug", :string,
              required: true,
              description: "Target user's personal namespace slug (for members_*)"
            ),
            Arg.new("role", :string,
              required: true,
              description: "Member role (for members_add / members_update)",
              enum: ["admin", "member"]
            )
          ],
          kind: :external,
          consent: :interactive,
          planes: [:external],
          permission: :entry_manage,
          answers: [registry_json("member", "The member's new role, as the registry answers it")]
        ),
        Operation.new(
          "registry",
          "members_remove",
          "Members remove registry",
          [
            Arg.new("slug", :string,
              required: true,
              description: "Namespace slug. Claim and verification require a publisher domain."
            ),
            Arg.new("target_personal_slug", :string,
              required: true,
              description: "Target user's personal namespace slug (for members_*)"
            )
          ],
          kind: :destructive,
          consent: :interactive,
          planes: [:external],
          permission: :entry_manage,
          destroys: "target_personal_slug",
          answers: [
            receipt_answer(
              "removed",
              "The member's personal namespace slug",
              "The member removed, whose push tokens for the namespace the registry revoked"
            )
          ],
          # The registry revokes the removed member's push tokens for the
          # namespace in the removal's own transaction
          # (`Compendium.Registry.Client.remove_member/3`).
          words: %{
            title: "Remove the member",
            sentence:
              "They stop being a member of the namespace, and every push token they made for " <>
                "it is revoked.",
            labels: %{"removed" => "Removed member", "namespace" => "Namespace"}
          }
        ),
        Operation.new(
          "registry",
          "whoami",
          "List the push tokens this CYFR holds at the registry",
          [],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [held_answer()]
        ),
        Operation.new(
          "registry",
          "get_namespace",
          "Get namespace registry",
          [
            Arg.new("slug", :string,
              required: true,
              description: "Namespace slug. Claim and verification require a publisher domain."
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [registry_json("namespace", "The namespace, as the registry describes it")]
        ),
        Operation.new(
          "registry",
          "report",
          "Report registry",
          [
            Arg.new("category", :string,
              required: true,
              description: "Abuse category (for report action)",
              enum: [
                "impersonation",
                "malware",
                "dmca",
                "spam",
                "other",
                "csam",
                "objectionable",
                "ip_infringement",
                "security",
                "policy_violation",
                "ncii"
              ]
            ),
            # The complaint's words and whom it names are the person's
            # alone: the call log keeps each as its size and digest
            # (`Prima.Arg.logged/2`), and the registry's receipt is what
            # the call answers.
            Arg.new("details", :string,
              required: true,
              bulk: true,
              description: "Report details (for report action; max 4096 chars)"
            ),
            Arg.new("target_namespace", :string,
              bulk: true,
              description:
                "Namespace being reported (for report action; required if no target_entry_ref)"
            ),
            Arg.new("target_entry_ref", :string,
              bulk: true,
              description:
                "The reported entry's reference, r: a reagent or t: a tincture (for report action; required if no target_namespace)"
            ),
            Arg.new("attestations_signed", :boolean,
              description:
                "Whether the person ticked the report sheet's three acknowledgements; a dmca report is refused without it, and no other category carries it"
            )
          ],
          # Filed by a person from their own signed-in session alone. What
          # each kind of context gets: a session (`auth_method: :session`)
          # files it; a paired device is admitted by the interactive class
          # and refused by the handler (`session_only/1`); an API key, a
          # schedule, a webhook, a tincture, the system and an anonymous
          # call are refused by the interactive class; a chain is refused
          # by the external plane; and no tincture may request it
          # (`Compendium.Tincture.Rules.request_operation/1`).
          kind: :external,
          consent: :interactive,
          planes: [:external],
          answers: [registry_json("filed", "The complaint as the registry filed it")]
        ),
        Operation.new(
          "registry",
          "list_my_reports",
          "List my reports registry",
          [
            Arg.new("limit", :integer,
              description: "Max rows to return (list_my_reports; default 50, max 200)"
            ),
            Arg.new("offset", :integer,
              description: "Starting row offset (list_my_reports; default 0)"
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [
            registry_json(
              "filed",
              "The person's complaints, newest first, as the registry lists them"
            )
          ]
        ),
        Operation.new(
          "registry",
          "legal_page",
          "Legal page registry",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Policy name (for legal_page action: terms / privacy / aup / content-policy / dmca / cookies / transparency)"
            )
          ],
          auth: :signed_in,
          kind: :read,
          planes: [:external, :in_chain],
          answers: [
            legal_page_answer(),
            registry_json("other", "The registry's answer when it carries no page text")
          ]
        ),
        Operation.new("registry", "legal_version", "Legal version registry", [],
          auth: :signed_in,
          kind: :read,
          planes: [:external, :in_chain],
          answers: [
            registry_json(
              "version",
              "The version of the registry's policies in force, as it gives it"
            )
          ]
        ),
        Operation.new(
          "registry",
          "appeal",
          "Appeal registry",
          [
            Arg.new("action_type", :string,
              required: true,
              description: "Appeal action_type (for appeal action)",
              enum: ["takedown", "ban"]
            ),
            Arg.new("action_ref", :string,
              required: true,
              description:
                "Appeal action_ref — the entry's id, or your identifier for a ban (for appeal action)"
            ),
            Arg.new("argument", :string,
              required: true,
              description: "Appeal argument, ≤4000 bytes (for appeal action)"
            ),
            answer_arg()
          ],
          kind: :external,
          consent: :interactive,
          planes: [:external, :in_chain],
          answers:
            request_answers("appeal.file") ++
              [registry_object("filed", "With answer: the registry's answer to the filing")]
        )
      ],
      description:
        "Registry operations, each a request your identity signs: get a push token, claim and verify a publisher namespace by DNS and file appeals; manage additional push tokens and members; and list the push tokens this CYFR holds, asking the registry nothing. Separate from `session` (local cyfr identity).",
      title: "Registry"
    )
  end

  # The one argument every signed action takes beside its own: the answer
  # to the request its first call answered.
  defp answer_arg,
    do:
      Prima.Arg.new("answer", :json,
        description:
          "The answer to the request this action answered without one, given with the same " <>
            "arguments: your passkey's from the account pages, or the registry request your " <>
            "device signed"
      )

  # What registry's actions answer. A signed action answers, without
  # `answer`, the request a key of the person's account signs, and with
  # it what the completed operation answers (`complete/2`). The
  # registry's own answers are its JSON as it gives it: an object where
  # `Compendium.Registry.Client.signed/2` reads one, any JSON value where
  # the client decodes the body as it comes. No word of an entry names
  # an action: a view of the tool shows these to a caller shown only some
  # of its actions.
  #
  # The request's binding decides whether it names a sign page
  # (`Sanctum.SignIn.request/4`): a device's channel never does, its
  # terminal signs; a browser session always does. Each is its own entry.
  defp request_answers(operation) do
    text = fn name, opts -> Prima.Arg.new(name, :string, [required: true] ++ opts) end
    ms = fn name -> Prima.Arg.new(name, :integer, required: true, description: "Unix ms") end

    registry_request =
      Prima.Arg.new(
        "registry_request",
        {:record,
         [
           text.("protocol", enum: [Prima.RegistryRequest.protocol()]),
           text.("registry", []),
           text.("operation", enum: [operation]),
           text.("identifier", []),
           text.("nonce", []),
           ms.("expires_at"),
           body(operation)
         ]},
        required: true,
        description: "The registry request to sign, without signer or signature"
      )

    request =
      Prima.Arg.new(
        "request",
        {:record,
         [
           text.("protocol", enum: [Prima.SignIn.protocol()]),
           text.("purpose", enum: ["registry"]),
           text.("audience", []),
           text.("challenge", []),
           ms.("expires_at"),
           text.("return", []),
           registry_request
         ]},
        required: true,
        description: "The sign-in request that carries it (`Prima.SignIn`)"
      )

    [
      Prima.Arg.new("request", {:record, [request]},
        description:
          "Without answer, asked from a device: the request to sign, which its terminal " <>
            "signs; nothing is sent"
      ),
      Prima.Arg.new(
        "sign_page",
        {:record,
         [
           request,
           text.("url", description: "The account pages' sign page, where the passkey signs it")
         ]},
        description:
          "Without answer, asked from a signed-in browser: the request to sign and the page " <>
            "where the person's passkey signs it; nothing is sent"
      )
    ]
  end

  # A signed body carries the keys its operation requires and may carry
  # those it allows, each a string (`Prima.RegistryRequest.body_keys/1`).
  defp body(operation) do
    {required, optional} = Prima.RegistryRequest.body_keys(operation)

    fields =
      Enum.map(required, &Prima.Arg.new(&1, :string, required: true)) ++
        Enum.map(optional, &Prima.Arg.new(&1, :string))

    Prima.Arg.new("body", {:record, fields},
      required: true,
      description: "What the operation asks, as the signer sees it"
    )
  end

  defp synced_answer do
    Prima.Arg.new(
      "synced",
      {:record,
       [
         Prima.Arg.new("personal_namespace", :string,
           required: true,
           nullable: true,
           description: "The personal namespace the registry names, null when it names none"
         ),
         Prima.Arg.new(
           "memberships",
           {:array,
            Prima.Arg.new(
              nil,
              {:record,
               [
                 Prima.Arg.new("slug", :string, required: true),
                 Prima.Arg.new("role", :string, required: true)
               ]}
            )},
           required: true,
           description: "Every other namespace a push token was stored for, and the role held"
         )
       ]},
      description: "With answer: the namespaces whose push tokens were stored, naming no token"
    )
  end

  defp verified_answer do
    Prima.Arg.new(
      "verified",
      {:record,
       [
         Prima.Arg.new("slug", :string, required: true),
         Prima.Arg.new("token_stored", :boolean,
           required: true,
           description: "Whether the founding member's push token was minted and stored"
         )
       ]},
      description: "With answer: the publisher namespace verified"
    )
  end

  defp receipt_answer(field, field_description, description) do
    Prima.Arg.new(
      field,
      {:record,
       [
         Prima.Arg.new(field, :string, required: true, description: field_description),
         Prima.Arg.new("namespace", :string, required: true)
       ]},
      description: description
    )
  end

  defp held_answer do
    text = fn name, opts -> Prima.Arg.new(name, :string, [required: true] ++ opts) end

    Prima.Arg.new(
      "held",
      {:record,
       [
         text.("registry", description: "The registry they are held for"),
         text.("name",
           nullable: true,
           description: "The person's name at the registry as recorded here, null when none is"
         ),
         Prima.Arg.new(
           "push_tokens",
           {:array,
            Prima.Arg.new(
              nil,
              {:record,
               [
                 text.("namespace", []),
                 text.("label", nullable: true, description: "Null when none was given"),
                 text.("issued_at", description: "ISO 8601")
               ]}
            )},
           required: true,
           description: "The push tokens held here, by namespace, never their secrets"
         ),
         Prima.Arg.new(
           "damaged_credentials",
           {:array,
            Prima.Arg.new(
              nil,
              {:record, [text.("id", []), text.("status", enum: ["corrupt"])]}
            )},
           required: true,
           description: "The stored rows that do not open, by id"
         )
       ]},
      description: "What this CYFR holds for the person at its registry"
    )
  end

  defp legal_page_answer,
    do:
      Prima.Arg.new("page", {:map, Prima.Arg.new(nil, :json)},
        description:
          "The policy page as the registry publishes it, its text in content_markdown, with " <>
            "registry, this CYFR's registry host, and base_url, the address a link naming a " <>
            "path alone is read against"
      )

  defp registry_object(name, description),
    do: Prima.Arg.new(name, {:map, Prima.Arg.new(nil, :json)}, description: description)

  defp registry_json(name, description),
    do: Prima.Arg.new(name, :json, description: description)

  def handle(%Context{} = ctx, %{"action" => action} = args)
      when action in @identity_mutations do
    handle_gated(ctx, args)
  end

  # What this CYFR holds names the registry it is held for, this
  # deployment's configured one, so a client says which registry it is.
  def handle(%Context{} = ctx, %{"action" => "whoami"}) do
    case Compendium.Registry.Identity.identity(ctx) do
      {:error, _unavailable} = refusal ->
        refusal

      identity ->
        {:ok, Map.put(identity, :registry, Compendium.RegistryHost.canonical_rest_host())}
    end
  end

  def handle(_ctx, %{"action" => "get_namespace", "slug" => slug}) do
    case Compendium.Registry.Client.get_namespace(slug) do
      {:ok, body} -> {:ok, body}
      {:error, err} -> refuse(err)
    end
  end

  def handle(%Context{} = ctx, %{"action" => "tokens_list", "slug" => slug}) do
    with {:ok, bearer} <- Shared.namespace_bearer(ctx, slug),
         {:ok, body} <- Compendium.Registry.Client.list_tokens(slug, bearer) do
      {:ok, body}
    else
      {:error, err} -> refuse(err)
    end
  end

  def handle(%Context{} = ctx, %{"action" => "members_list", "slug" => slug}) do
    with {:ok, bearer} <- Shared.namespace_bearer(ctx, slug),
         {:ok, body} <- Compendium.Registry.Client.list_members(slug, bearer) do
      {:ok, body}
    else
      {:error, err} -> refuse(err)
    end
  end

  # User-side abuse report submission. Auth: any push token belonging to the
  # caller — the head of the caller's stored push tokens. At
  # least one of target_namespace or target_entry_ref must be set.
  # A copyright claim (`dmca`) is the one category the registry asks a
  # signed statement of: it is refused here, before the registry, unless
  # the person ticked the report sheet's acknowledgements, and no other
  # category sends the statement, which its reporter never saw.
  def handle(%Context{} = ctx, %{"action" => "report"} = args) do
    category = Map.get(args, "category", "")
    target_namespace = Map.get(args, "target_namespace")
    target_entry_ref = Map.get(args, "target_entry_ref")
    details = Map.get(args, "details", "")

    with :ok <- session_only(ctx),
         :ok <- ensure_present(category, "category"),
         :ok <- ensure_present(details, "details"),
         :ok <- ensure_target(target_namespace, target_entry_ref),
         {:ok, attested} <- statement(category, Map.get(args, "attestations_signed")),
         {:ok, entry_id} <- resolve_entry_id(target_entry_ref),
         {:ok, bearer} <- any_push_token(ctx),
         {:ok, body} <-
           Compendium.Registry.Client.create_abuse_report(
             category,
             target_namespace,
             entry_id,
             details,
             attested,
             bearer
           ) do
      {:ok, body}
    else
      {:error, err} -> refuse(err)
    end
  end

  # list_my_reports returns the caller's filed abuse reports from cyfr.run.
  # Resolves any available push token (the same head-of-list choice) and hits
  # GET /v1/abuse-reports/mine. Pagination via optional limit/offset.
  def handle(%Context{} = ctx, %{"action" => "list_my_reports"} = args) do
    opts =
      []
      |> put_if_int(:limit, Map.get(args, "limit"))
      |> put_if_int(:offset, Map.get(args, "offset"))

    with {:ok, bearer} <- any_push_token(ctx),
         {:ok, body} <- Compendium.Registry.Client.list_my_reports(bearer, opts) do
      {:ok, body}
    else
      {:error, err} -> refuse(err)
    end
  end

  def handle(_ctx, %{"action" => "legal_page", "name" => name})
      when is_binary(name) and name != "" do
    case Compendium.Registry.Client.get_legal_page(name) do
      {:ok, body} -> {:ok, legal_page(body)}
      {:error, err} -> refuse(err)
    end
  end

  def handle(_ctx, %{"action" => "legal_page"}) do
    {:error,
     {:invalid_argument,
      "name (one of: terms, privacy, aup, content-policy, dmca, cookies, transparency) is required"}}
  end

  def handle(_ctx, %{"action" => "legal_version"}) do
    case Compendium.Registry.Client.get_legal_version() do
      {:ok, body} -> {:ok, body}
      {:error, err} -> refuse(err)
    end
  end

  def handle(%Context{user_id: user_id} = ctx, %{"action" => "appeal"} = args)
      when is_binary(user_id) do
    body = Map.take(args, ~w(action_type action_ref argument))

    with :ok <- ensure_present(body["action_type"], "action_type"),
         :ok <- ensure_present(body["action_ref"], "action_ref"),
         :ok <- ensure_present(body["argument"], "argument") do
      signed(ctx, "appeal.file", body, args)
    else
      {:error, reason} -> refuse(reason)
    end
  end

  def handle(_ctx, %{"action" => "appeal"}),
    do: {:error, {:invalid_argument, "authentication required"}}

  # ============================================================================
  # Private helpers
  # ============================================================================

  # A legal page as the registry publishes it, with the registry it came
  # from: `registry`, its host, and `base_url`, the address the page's
  # links that name a path alone are read against (on this CYFR such a
  # path names nothing). Both come from this deployment's configuration,
  # never from the page.
  defp legal_page(%{"content_markdown" => markdown} = body) when is_binary(markdown) do
    host = Compendium.RegistryHost.canonical_rest_host()
    Map.merge(body, %{"registry" => host, "base_url" => Compendium.RegistryHost.base_url(host)})
  end

  defp legal_page(body), do: body

  # Every registry call answers through one seam: a registry's own error
  # becomes its refusal here, and any other reason is the gate's to
  # classify.
  defp refuse(reason), do: {:error, Shared.refusal(reason)}

  # A request a key of the person's account signs (the module doc): the
  # request to sign, or with its answer the operation completed.
  defp signed(ctx, operation, body, %{"answer" => answer}) when not is_nil(answer) do
    with {:ok, binding, _opts} <- Sanctum.SignIn.binding(ctx),
         {:ok, answer} <- answer(answer),
         {:ok, outcome} <-
           Sanctum.SignIn.answer(ctx.instance, answer, binding,
             operation: operation,
             body: body,
             entry: ctx.entry
           ) do
      complete(ctx, outcome)
    else
      {:error, reason} -> refuse(refusal(reason))
    end
  end

  defp signed(ctx, operation, body, _args) do
    with {:ok, binding, opts} <- Sanctum.SignIn.binding(ctx),
         {:ok, %{request: request, url: url}} <-
           Sanctum.SignIn.request(
             ctx.instance,
             :registry,
             binding,
             [ctx: ctx, operation: operation, body: body] ++ opts
           ) do
      {:ok, Prima.MapUtil.put_present(%{request: Prima.SignIn.encode(request)}, :url, url)}
    else
      {:error, reason} -> refuse(refusal(reason))
    end
  end

  # A passkey's answer as the fragment the account pages returned, or the
  # registry request a terminal signed, as its JSON.
  defp answer(fragment) when is_binary(fragment), do: {:ok, fragment}

  defp answer(%{} = map) do
    case Prima.RegistryRequest.decode(map) do
      {:ok, signed} -> {:ok, signed}
      {:error, _malformed} -> {:error, :answer_refused}
    end
  end

  defp answer(_answer), do: {:error, :answer_refused}

  @doc """
  Complete a registry request a key of the person's account signed, as
  `Sanctum.SignIn.answer/3` answered it for `ctx`'s own person: the
  signed bytes sent (`Compendium.Registry.Client.signed/2`), and what the
  operation's success does, done. A token mint (`sync`) records the
  personal namespace the registry names (`Sanctum.SignIn.record_namespace/2`)
  and stores every push token it answers, and answers the namespaces and
  roles it minted for, never a token; a publisher's verification stores
  the founding member's token when one was minted, and answers whether it
  was; every other operation answers the registry's answer. Each answer
  that writes is read whole against its shape first, and the caller's
  standing again (`Sanctum.Caller.revalidate_session/1`), so nothing is
  written for a malformed answer or a session, key or device revoked
  while the registry answered.
  """
  @spec complete(Context.t(), map()) :: {:ok, term()} | {:error, term()}
  def complete(%Context{user_id: user_id} = ctx, %{
        purpose: :registry,
        user_id: user_id,
        signed: bytes,
        registry_request: %Prima.RegistryRequest{operation: operation, body: body}
      })
      when is_binary(user_id) do
    with {:ok, answer} <- Client.signed(operation, bytes),
         {:ok, result} <- succeeded(ctx, operation, body, answer) do
      {:ok, result}
    else
      {:error, reason} -> refuse(reason)
    end
  end

  def complete(%Context{}, _outcome), do: refuse(:unauthenticated)

  defp succeeded(ctx, "tokens.mint", _body, answer) do
    with {:ok, %{personal: personal, memberships: memberships}} <- minted(answer),
         {:ok, fresh} <- still_standing(ctx),
         :ok <- record_personal(ctx.instance, fresh.user_id, personal),
         :ok <- store_tokens(fresh, List.wrap(personal) ++ memberships) do
      {:ok,
       %{
         personal_namespace: personal && elem(personal, 0),
         memberships: for({slug, _token, role} <- memberships, do: %{slug: slug, role: role})
       }}
    end
  end

  # A repeat of a verification the registry already recorded answers it
  # verified with no token and mints nothing; `sync` then mints the token.
  defp succeeded(ctx, "publisher.verify", %{"slug" => slug}, answer) do
    with {:ok, token} <- verified(answer, slug),
         {:ok, fresh} <- still_standing(ctx),
         :ok <- store_tokens(fresh, List.wrap(token && {slug, token, "admin"})) do
      {:ok, %{slug: slug, token_stored: token != nil}}
    end
  end

  defp succeeded(_ctx, _operation, _body, answer), do: {:ok, answer}

  # The signed operations' own refusals in the one refusal shape every
  # surface renders (`Prima.Refusal`), each with the sentence its person
  # reads; every other reason passes as it is.
  defp refusal(:answer_refused),
    do: %Prima.Refusal{
      class: :unauthenticated,
      reason: :answer_refused,
      message: "That answer does not sign this request here: ask for it again"
    }

  defp refusal(:unauthenticated),
    do: %Prima.Refusal{
      class: :unauthenticated,
      reason: :unauthenticated,
      message: "Only a person signed in here, or on a device of theirs, can sign this"
    }

  defp refusal(reason), do: reason

  defp put_if_int(kw, key, n) when is_integer(n) and n >= 0, do: Keyword.put(kw, key, n)

  defp put_if_int(kw, _key, _), do: kw

  # ============================================================================
  # Abuse-report helpers
  # ============================================================================

  # A report speaks for the person: their own signed-in session files it
  # from the screen. A paired device, which the interactive class admits,
  # does not; nor does an Aqua turn or a schedule, whose context carries
  # the person's session (`Sanctum.Tenancy.continuation/5`) but comes in by
  # its own door (`Prima.Via`), which the console's call never does: it
  # stamps `screen` on whatever context it holds (`PrismWeb.Ops`).
  defp session_only(%Context{auth_method: :session, via: :screen}), do: :ok

  defp session_only(%Context{}),
    do:
      {:error,
       %Prima.Refusal{
         class: :forbidden,
         reason: :session_required,
         message:
           "A report is filed from your own signed-in session on CYFR, never from a paired " <>
             "device, a key or a run."
       }}

  defp ensure_present(value, _field) when is_binary(value) and value != "", do: :ok
  defp ensure_present(_, field), do: {:error, {:invalid_argument, "'#{field}' is required"}}

  defp statement("dmca", true), do: {:ok, true}

  defp statement("dmca", _unticked),
    do:
      {:error,
       {:invalid_argument,
        "A copyright claim needs the report sheet's three acknowledgements ticked before it is sent."}}

  defp statement(_category, _), do: {:ok, false}

  defp ensure_target(nil, nil),
    do:
      {:error,
       {:invalid_argument, "at least one of target_namespace or target_entry_ref required"}}

  defp ensure_target("", ""), do: ensure_target(nil, nil)
  defp ensure_target(nil, ""), do: ensure_target(nil, nil)
  defp ensure_target("", nil), do: ensure_target(nil, nil)
  defp ensure_target(_, _), do: :ok

  # MCP report action accepts an entry's reference (user-friendly). Server
  # wants a UUID. We resolve via the index —
  # GET /v1/entries/:namespace/:kind/:name/:version.
  # Nil ref is fine (namespace-only report); empty string same.
  defp resolve_entry_id(nil), do: {:ok, nil}
  defp resolve_entry_id(""), do: {:ok, nil}

  defp resolve_entry_id(ref) when is_binary(ref) do
    with {:ok, %Prima.EntryRef{} = r} <- Prima.EntryRef.parse(ref),
         :ok <- Shared.ensure_fully_qualified(r),
         {:ok, entry} <-
           Compendium.Registry.Client.get_entry(r.kind, r.namespace, r.name, r.version) do
      {:ok, entry["id"]}
    end
  end

  # First push token the caller holds — for non-namespace-scoped actions like
  # abuse-report submission: the head of the caller's stored push tokens.
  defp any_push_token(%Sanctum.Context{user_id: user_id} = ctx)
       when is_binary(user_id) and user_id != "" do
    case push_tokens(ctx) do
      {:ok, [%{token: token} | _]} ->
        {:ok, token}

      {:ok, []} ->
        {:error, no_push_token()}

      {:error, _refused} = refusal ->
        refusal
    end
  end

  defp any_push_token(_), do: {:error, {:invalid_argument, "authentication required"}}

  # The refusal of a report or a report listing to a person who holds no
  # push token yet. Its reason, `:no_push_token`, is what the Reports page
  # matches to offer the Registry page's sync.
  defp no_push_token do
    %Prima.Refusal{
      class: :setup_required,
      reason: :no_push_token,
      message: "You hold no push token yet: get a push token on the Registry page."
    }
  end

  # The caller's usable push tokens, personal first — the head is the
  # bearer the head-of-list heuristics above pick. A row that cannot be
  # opened refuses as the damaged credential it is, and a store that
  # cannot be read as unavailable: neither picks another bearer.
  defp push_tokens(ctx) do
    registry = Compendium.RegistryHost.canonical_host()

    case Compendium.Registry.CredentialStore.list_for_user(ctx, registry) do
      {:ok, entries} -> Compendium.Registry.CredentialStore.push_tokens(entries)
      {:error, _unreadable} -> {:error, {:unavailable, "Registry credentials"}}
    end
  end

  # ============================================================================
  # Gated identity mutations (dispatched from the @identity_mutations head)
  # ============================================================================

  defp handle_gated(
         %Context{user_id: user_id} = ctx,
         %{"action" => "claim_publisher", "slug" => slug} = args
       )
       when is_binary(user_id),
       do: signed(ctx, "publisher.claim", %{"slug" => slug}, args)

  # The verification mints the founding member's push token, and the sync
  # every push token of the person's namespaces, each under the label the
  # protocol takes: the signature of a key of the person's account is the
  # proof each needs, and nothing is minted without it.
  defp handle_gated(
         %Context{user_id: user_id} = ctx,
         %{"action" => "verify_publisher", "slug" => slug} = args
       )
       when is_binary(user_id) do
    body = %{"slug" => slug, "label" => CredentialStore.wire_label(ctx.instance)}
    signed(ctx, "publisher.verify", body, args)
  end

  defp handle_gated(%Context{user_id: user_id} = ctx, %{"action" => "sync"} = args)
       when is_binary(user_id),
       do:
         signed(ctx, "tokens.mint", %{"label" => CredentialStore.wire_label(ctx.instance)}, args)

  # A push token outlives the session that asks for it: the issuing is
  # confirmed fresh (`Sanctum.RegistryCredentials.confirm_issuance/4`)
  # once the caller is known to hold the namespace's bearer, and before
  # the registry is asked. The label is settled first, so the preview
  # names the one the token will carry.
  defp handle_gated(%Context{} = ctx, %{"action" => "tokens_issue", "slug" => slug} = args) do
    label =
      Map.get(args, "label") || Compendium.Registry.CredentialStore.device_label(ctx.instance)

    registry = Compendium.RegistryHost.canonical_host()

    with {:ok, bearer} <- Shared.namespace_bearer(ctx, slug),
         :ok <-
           Sanctum.RegistryCredentials.confirm_issuance(ctx, "registry.tokens_issue", registry, %{
             "slug" => slug,
             "label" => label
           }),
         {:ok, body} <-
           Compendium.Registry.Client.issue_additional_token(ctx.instance, slug, bearer, label) do
      {:ok, body}
    else
      {:error, err} -> refuse(err)
    end
  end

  defp handle_gated(%Context{} = ctx, %{
         "action" => "tokens_revoke",
         "slug" => slug,
         "token_id" => token_id
       }) do
    with {:ok, bearer} <- Shared.namespace_bearer(ctx, slug),
         :ok <- Compendium.Registry.Client.revoke_token(slug, token_id, bearer) do
      {:ok, %{revoked: token_id, namespace: slug}}
    else
      {:error, err} -> refuse(err)
    end
  end

  defp handle_gated(%Context{} = ctx, %{
         "action" => "members_add",
         "slug" => slug,
         "target_personal_slug" => target,
         "role" => role
       }) do
    with {:ok, bearer} <- Shared.namespace_bearer(ctx, slug),
         {:ok, body} <- Compendium.Registry.Client.add_member(slug, target, role, bearer) do
      {:ok, body}
    else
      {:error, err} -> refuse(err)
    end
  end

  defp handle_gated(%Context{} = ctx, %{
         "action" => "members_update",
         "slug" => slug,
         "target_personal_slug" => target,
         "role" => role
       }) do
    with {:ok, bearer} <- Shared.namespace_bearer(ctx, slug),
         {:ok, body} <- Compendium.Registry.Client.update_member(slug, target, role, bearer) do
      {:ok, body}
    else
      {:error, err} -> refuse(err)
    end
  end

  defp handle_gated(%Context{} = ctx, %{
         "action" => "members_remove",
         "slug" => slug,
         "target_personal_slug" => target
       }) do
    with {:ok, bearer} <- Shared.namespace_bearer(ctx, slug),
         :ok <- Compendium.Registry.Client.remove_member(slug, target, bearer) do
      {:ok, %{removed: target, namespace: slug}}
    else
      {:error, err} -> refuse(err)
    end
  end

  defp handle_gated(_ctx, _args), do: {:error, {:invalid_argument, "authentication required"}}

  # The registry answered after a round trip: the caller's standing is
  # read again before anything is written under it, so a session, key or
  # device revoked meanwhile stores nothing.
  defp still_standing(ctx) do
    case Sanctum.Caller.revalidate_session(ctx) do
      {:ok, fresh} -> {:ok, fresh}
      {:error, reason} when reason in [:unavailable, :identity_stale] -> {:error, reason}
      {:error, _reason} -> {:error, :unauthenticated}
    end
  end

  # The answers that write, each read whole against its shape before
  # anything is written: a key of the wrong type, a token that is no
  # non-empty text or a slug outside its grammar is `:malformed_answer`,
  # and nothing is written. An absent key is the one spelling of none; a
  # null is malformed.

  # `tokens.mint`: `memberships` a list, `personal_namespace` absent when
  # there is none, each entry a namespace, a role and its token.
  defp minted(%{"memberships" => memberships} = answer) when is_list(memberships) do
    with {:ok, personal} <- minted_personal(answer),
         {:ok, memberships} <- minted_memberships(memberships) do
      {:ok, %{personal: personal, memberships: memberships}}
    end
  end

  defp minted(_answer), do: {:error, :malformed_answer}

  defp minted_personal(%{"personal_namespace" => %{"slug" => slug, "token" => token}})
       when is_binary(slug) do
    if Prima.EntryRef.valid_personal_slug?(slug) and token?(token),
      do: {:ok, {slug, token, "personal"}},
      else: {:error, :malformed_answer}
  end

  defp minted_personal(%{"personal_namespace" => _malformed}), do: {:error, :malformed_answer}
  defp minted_personal(_none), do: {:ok, nil}

  defp minted_memberships(memberships) do
    Enum.reduce_while(memberships, {:ok, []}, fn
      %{"slug" => slug, "role" => role, "token" => token}, {:ok, acc}
      when is_binary(slug) and is_binary(role) and role != "" ->
        if Prima.EntryRef.validate_namespace(slug) == :ok and token?(token),
          do: {:cont, {:ok, acc ++ [{slug, token, role}]}},
          else: {:halt, {:error, :malformed_answer}}

      _malformed, _acc ->
        {:halt, {:error, :malformed_answer}}
    end)
  end

  # `publisher.verify`: the namespace asked for, and the founding member's
  # token only when one was minted.
  defp verified(%{"slug" => slug} = answer, slug) do
    case Map.fetch(answer, "token") do
      :error -> {:ok, nil}
      {:ok, token} -> if token?(token), do: {:ok, token}, else: {:error, :malformed_answer}
    end
  end

  defp verified(_answer, _slug), do: {:error, :malformed_answer}

  defp token?(token), do: is_binary(token) and token != ""

  # The personal namespace a mint answers, recorded on the person's row
  # (`Sanctum.SignIn.record_namespace/3`) before its token is stored.
  defp record_personal(_instance, _user_id, nil), do: :ok

  defp record_personal(instance, user_id, {slug, _token, _role}) do
    case Sanctum.SignIn.record_namespace(instance, user_id, slug) do
      {:ok, _user} ->
        :ok

      {:error, :namespace_owned_by_another_identity} ->
        {:error,
         {:conflict,
          "The registry names you a namespace another person on this CYFR already holds. " <>
            "Ask whoever runs this CYFR."}}

      {:error, :not_owner} ->
        {:error, :not_owner}

      {:error, :invalid_slug} ->
        {:error, :malformed_answer}

      {:error, _unanswered} ->
        {:error, {:unavailable, "Storage"}}
    end
  end

  # Each `{slug, token, role}` stored for the caller, each a holder's write
  # (`Arca.RegistryTokenStorage.put/1`). A member whose slot was taken
  # stores nothing more and refuses `:not_owner`; a store that cannot take
  # a token refuses as unavailable, the tokens before it kept, and a sync
  # mints them again. Once one was stored it is announced, so a Registry
  # page open in another tab reads what is held again.
  defp store_tokens(ctx, entries) do
    registry = Compendium.RegistryHost.canonical_host()
    actor = Context.actor(ctx)

    {answer, stored?} =
      Enum.reduce_while(entries, {:ok, false}, fn {slug, token, role}, {:ok, stored?} ->
        case CredentialStore.put_push_token(ctx, registry, slug, token, role) do
          :ok -> {:cont, {:ok, true}}
          {:error, :not_owner} -> {:halt, {{:error, :not_owner}, stored?}}
          {:error, _} -> {:halt, {{:error, {:unavailable, "Registry credentials"}}, stored?}}
        end
      end)

    if stored?,
      do:
        Cyfr.Bus.broadcast(actor, Cyfr.Bus.entries(actor), Cyfr.Bus.Entries.new(actor, :changed))

    answer
  end
end
