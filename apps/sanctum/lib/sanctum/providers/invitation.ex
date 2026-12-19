# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.Invitation do
  @moduledoc """
  The `invitation` tool: invitations to become a person at this CYFR
  (`Sanctum.Invitations`) — create, revoke, list.

  `create` issues one naming a shared thread the caller sits in, or, for
  the platform administrator, one naming none, optionally for the one
  person whose @name is `name`, through the one function that makes an
  invitation (`Sanctum.Invitations.create/3`), and answers its code once
  with the link to send, `invitation_url`: this CYFR's link with
  `/invite#<code>`, which the CYFR app opens, while the link service is
  connected; otherwise its browser address with `/invite#<code>`; with
  neither, its private address, which names the computer that runs CYFR alone, and the
  answer carries `local_only: true`. Where the registry answers that
  nobody has the @name yet, the answer carries `unheld: true`. Beside an app's link, a CYFR with a
  browser address answers that one as `browser_url` too: the same code,
  spent by whichever opens it first. While the link is on and not
  connected and there is no browser address it is refused
  `link_unavailable`. The code travels in the fragment, so no server log
  records it; every key that carries it is one the call log redacts
  (`Prima.Sanitizer`), and the code is never stored or shown again.
  `revoke` closes one still open, as its issuer or the administrator, and
  answers it with `message`, its sentence of what went; `list` answers
  every invitation to the administrator and the caller's own to anyone
  else. Each is a person's act: an API-key context is refused. An answer
  carries no null: an invitation that names no thread has no thread keys.
  """

  alias Prima.{Arg, Operation}
  alias Sanctum.Context
  alias Sanctum.Invitations

  @doc false
  # The tool's wire definition — schema and access annotations beside the
  # handler they gate; Sanctum.Provider assembles its roster from these.
  def definition do
    Operation.tool(
      [
        Operation.new(
          "invitation",
          "create",
          "Create an invitation",
          [
            Arg.new("thread_id", :string,
              description:
                "The shared thread the newcomer is seated in, which you sit in. " <>
                  "Left out, the invitation seats them in no thread: the platform administrator's alone (create)"
            ),
            Arg.new("name", :string,
              description:
                "The @name of the one person it is for: only that account can use it. Left out, the first person to open it gets in (create)"
            )
          ],
          kind: :write,
          planes: [:external],
          answers: [
            Arg.new("issued", {:record, issued_fields()},
              description: "The invitation issued, with its code and link"
            )
          ]
        ),
        Operation.new(
          "invitation",
          "revoke",
          "Revoke an invitation",
          [
            Arg.new("invitation_id", :string,
              required: true,
              description: "The invitation's id, as list answers it (revoke)"
            )
          ],
          reduces_authority: true,
          kind: :write,
          planes: [:external],
          destroys: "invitation_id",
          words: %{
            title: "Cancel the invitation",
            sentence: "Its link admits no one from now on."
          },
          answers: [
            Arg.new(
              "revoked",
              {:record,
               [
                 Arg.new("invitation", {:record, invitation_fields(["revoked"])}, required: true),
                 Arg.new("message", :string,
                   required: true,
                   description: "The sentence of what went"
                 )
               ]},
              description: "The invitation closed"
            )
          ]
        ),
        Operation.new(
          "invitation",
          "list",
          "List invitations",
          [
            Arg.new("pending", :boolean, description: "true: only those still to be used (list)")
          ],
          kind: :read,
          planes: [:external],
          answers: [
            Arg.new(
              "invitations",
              {:record,
               [
                 Arg.new(
                   "invitations",
                   {:array,
                    Arg.new(
                      nil,
                      {:record, invitation_fields(["pending", "expired", "redeemed", "revoked"])}
                    )},
                   required: true
                 ),
                 Arg.new("count", :integer, required: true)
               ]},
              description: "The invitations the caller may see, newest first"
            )
          ]
        )
      ],
      description:
        "Invitations to become a person here. Anyone invites someone into a shared thread they sit in; the platform administrator may invite someone into no thread. With an @name, only that person can use it. The link is given once, works once, for the CYFR app and a browser alike, and expires after seven days. The administrator lists and revokes every invitation; anyone else their own.",
      title: "Invitations"
    )
  end

  # An invitation as `Sanctum.Invitations` shows it to its issuer or the
  # administrator, `expires_at` written as ISO 8601: a key it has no value
  # for is absent, never null. Each operation names the states its
  # handler answers: one issued is pending, one revoked is revoked.
  defp invitation_fields(states) do
    text = fn name, opts -> Arg.new(name, :string, opts) end

    [
      text.("id", required: true),
      text.("state", required: true, enum: states),
      text.("issued_by", required: true, description: "The issuer's user id"),
      text.("expires_at", required: true, description: "ISO 8601"),
      text.("made_at", required: true, description: "When it was made, ISO 8601"),
      text.("used_by",
        description: "Who came in by it, by the name they are shown by, once it was used"
      ),
      text.("used_at", description: "When it was used, ISO 8601"),
      text.("thread_id", description: "The shared thread it seats the newcomer in"),
      text.("thread_title", description: "That thread's title, when the caller sits in it"),
      text.("name", description: "The @name of the one person it is for")
    ]
  end

  def handle(%Context{auth_method: :api_key}, %{"action" => action})
      when action in ~w(create revoke list) do
    {:error,
     {:invalid_argument,
      "invitation.#{action} is a person's act — sign in; an API key cannot do it"}}
  end

  def handle(%Context{} = ctx, %{"action" => "create"} = args) do
    with {:ok, issued} <-
           Invitations.create(ctx, Map.get(args, "thread_id"), Map.get(args, "name")),
         do: {:ok, issued(issued)}
  end

  def handle(%Context{} = ctx, %{"action" => "revoke", "invitation_id" => id})
      when is_binary(id) do
    with {:ok, invitation} <- Invitations.revoke(ctx, id) do
      {:ok,
       %{
         invitation: render(invitation),
         message: "#{invitation_named(invitation)} is cancelled: its link admits no one."
       }}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "list"} = args) do
    with {:ok, invitations} <- Invitations.list(ctx, pending: args["pending"] == true) do
      {:ok, %{invitations: Enum.map(invitations, &render/1), count: length(invitations)}}
    end
  end

  def handle(_ctx, %{"action" => action}),
    do: {:error, {:unknown_action, "invitation.#{action}"}}

  def handle(_ctx, _args), do: {:error, :action_missing}

  @doc """
  The fields of an invitation issued as `create` answers it, which a
  chat's add of someone not here answers too (`Sanctum.Providers.SharedThread`).
  """
  @spec issued_fields() :: [Arg.t()]
  def issued_fields,
    do: [
      Arg.new("invitation", {:record, invitation_fields(["pending"])}, required: true),
      Arg.new("code", :string,
        required: true,
        description: "The invitation's code, given once"
      ),
      Arg.new("invitation_url", :string,
        required: true,
        description:
          "The link to send, the code in its fragment: this CYFR's link, which the CYFR app opens, or else its browser address"
      ),
      Arg.new("browser_url", :string,
        description:
          "Beside the CYFR app's link, the same invitation at this CYFR's browser address"
      ),
      Arg.new("unheld", :boolean,
        description:
          "Present, and true, when the registry answers that nobody has the @name yet: they make it first"
      ),
      Arg.new("local_only", :boolean,
        description:
          "Present, and true, when the link names the computer that runs CYFR alone and opens nowhere else"
      )
    ]

  @doc "An invitation issued (`Sanctum.Invitations.create/3`) as `issued_fields/0` read."
  @spec issued(Invitations.issued()) :: map()
  def issued(issued) do
    %{invitation: render(issued.invitation), code: issued.code, invitation_url: issued.link}
    |> put_some(:browser_url, issued[:browser_link])
    |> put_some(:local_only, issued[:local_only])
    |> put_some(:unheld, issued[:unheld])
  end

  defp put_some(answer, _key, nil), do: answer
  defp put_some(answer, key, value), do: Map.put(answer, key, value)

  defp invitation_named(%{name: name}) when is_binary(name), do: "The invitation for @#{name}"
  defp invitation_named(_unnamed), do: "The invitation"

  defp render(invitation) do
    for {key, %DateTime{} = at} <- invitation,
        into: invitation,
        do: {key, DateTime.to_iso8601(at)}
  end
end
