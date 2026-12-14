# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.Invitation do
  @moduledoc """
  The `invitation` tool: invitations to become a person at this CYFR
  (`Sanctum.Invitations`) — create, revoke, list.

  `create` issues one naming a shared thread the caller sits in, or, for
  the platform administrator, one naming none, optionally
  offering its newcomer a `name` their invitation page fills in, and
  answers its
  code once with the link that opens it, `invitation_url`:
  `<this CYFR's shared address>/invite#<code>` (`Sanctum.shared_address/1`):
  its browser address when it has one. With a `request`, the request the
  newcomer's CYFR app shows, it is a private invitation instead: bound to
  that installation alone, which reaches this CYFR through its link while
  the invitation is open, its `invitation_url` this CYFR's link with
  `/invite#<code>` (`Sanctum.Link.link/1`), never `local_only`, refused
  `link_unavailable` while the link service has not connected. The code travels in the fragment,
  so no server log records it; both keys are ones the call log redacts
  (`Prima.Sanitizer`), and the code is never stored or shown again. A
  CYFR with no browser address shares its private address, which names
  this computer alone: the answer carries `local_only: true`, since the
  link opens nowhere else; otherwise it has no such key. `revoke` closes one still open, as its
  issuer or the administrator, and answers it with `message`, its sentence of what went; `list` answers every invitation to the
  administrator and the caller's own to anyone else, a private one with the
  `app_code` its installation shows. Each is a person's
  act: an API-key context is refused. An answer carries no null: an
  invitation that names no thread has no thread keys.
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
                "The name offered to the newcomer, filled in on their invitation page; they may choose another (create)"
            ),
            Arg.new("request", :string,
              description:
                "A private invitation: the request the newcomer's CYFR app shows, cyfr-join/1/<key>. That installation alone reaches this CYFR through its link until the invitation is used, and is on the newcomer's device list after (create)"
            )
          ],
          kind: :write,
          planes: [:external],
          answers: [
            Arg.new(
              "issued",
              {:record,
               [
                 Arg.new("invitation", {:record, invitation_fields(["pending"])}, required: true),
                 Arg.new("code", :string,
                   required: true,
                   description: "The invitation's code, given once"
                 ),
                 Arg.new("invitation_url", :string,
                   required: true,
                   description: "The link that opens the invitation, the code in its fragment"
                 ),
                 Arg.new("local_only", :boolean,
                   description:
                     "Present, and true, when the link names this computer alone and opens nowhere else"
                 )
               ]},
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
            title: "Revoke the invitation",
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
        Operation.new("invitation", "list", "List invitations", [],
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
        "Invitations to become a person here. Anyone invites someone into a shared thread they sit in; the platform administrator may invite someone into no thread. The link is given once, expires after seven days and admits one person. The administrator lists and revokes every invitation; anyone else their own.",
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
      text.("thread_id", description: "The shared thread it seats the newcomer in"),
      text.("thread_title", description: "That thread's title, when the caller sits in it"),
      text.("name", description: "The name it offers the newcomer"),
      text.("app_code",
        description: "The code the installation a private invitation is bound to shows"
      )
    ]
  end

  def handle(%Context{auth_method: :api_key}, %{"action" => action})
      when action in ~w(create revoke list) do
    {:error,
     {:invalid_argument,
      "invitation.#{action} is a person's act — sign in; an API key cannot do it"}}
  end

  def handle(%Context{} = ctx, %{"action" => "create", "request" => request} = args)
      when is_binary(request) do
    with {:ok, link} <- linked(ctx.instance),
         {:ok, %{invitation: invitation, code: code}} <-
           Invitations.create(ctx, Map.get(args, "thread_id"), Map.get(args, "name"), request) do
      {:ok,
       %{invitation: render(invitation), code: code, invitation_url: link <> "/invite#" <> code}}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "create"} = args) do
    with {:ok, %{invitation: invitation, code: code}} <-
           Invitations.create(ctx, Map.get(args, "thread_id"), Map.get(args, "name")) do
      origin = Sanctum.shared_address(ctx.instance)

      answer = %{
        invitation: render(invitation),
        code: code,
        invitation_url: origin <> "/invite#" <> code
      }

      {:ok,
       if(local_only?(ctx.instance, origin), do: Map.put(answer, :local_only, true), else: answer)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "revoke", "invitation_id" => id})
      when is_binary(id) do
    with {:ok, invitation} <- Invitations.revoke(ctx, id) do
      {:ok,
       %{
         invitation: render(invitation),
         message: "#{invitation_named(invitation)} is revoked: its link admits no one."
       }}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "list"}) do
    with {:ok, invitations} <- Invitations.list(ctx) do
      {:ok, %{invitations: Enum.map(invitations, &render/1), count: length(invitations)}}
    end
  end

  def handle(_ctx, %{"action" => action}),
    do: {:error, {:unknown_action, "invitation.#{action}"}}

  def handle(_ctx, _args), do: {:error, :action_missing}

  # A private invitation travels as the link: one the link service has not
  # sent yet makes none.
  defp linked(instance) do
    case Sanctum.Link.link(instance) do
      link when is_binary(link) -> {:ok, link}
      nil -> {:error, :link_unavailable}
    end
  end

  defp local_only?(instance, origin) do
    case URI.parse(origin) do
      %URI{host: host} when is_binary(host) ->
        Sanctum.loopback_host?(host, Sanctum.private_address(instance))

      _unparsed ->
        false
    end
  end

  defp invitation_named(%{name: name}) when is_binary(name), do: "The invitation for #{name}"
  defp invitation_named(_unnamed), do: "The invitation"

  defp render(invitation), do: Map.update!(invitation, :expires_at, &DateTime.to_iso8601/1)
end
