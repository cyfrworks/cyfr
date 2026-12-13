# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.FrameAdmission do
  @moduledoc """
  Who a tincture's frame is when it asks: the admission the data routes (`Emissary.Web.TinctureDataController`)
  and a frame's stream connection (`Emissary.Web.FrameSocket`) share.

  ## Who is asking

  A frame presents its per-open credential as a bearer and nothing else:
  `Sanctum.Caller.establish(instance, {:frame_credential, bearer}, …)` holds it to
  its row and its source's rows at every request, so a suspended,
  revoked, expired or retired-source credential is refused at the next
  request (`frame/3`). The context it builds is the frame's person in the
  frame's athanor, bound to the tincture version the frame opened, which
  must still stand: the thread's copy of its page for a frame bound to a
  shared thread, the owner's release through the share for a visit's
  frame (one whose row names a tincture share), while the share admits
  the person, the installed release for any other
  (`Compendium.frame_version/2`, given the frame's binding, the one
  comparison the shell's dispatcher of a canvas's acts makes too): a
  credential presented for another release is refused. A bearer copied out of its frame carries
  exactly this authority and nothing wider.

  On a canvas's own data path the bearer is established first and refused
  `forbidden` (`frame_path_mismatch`) unless it is the credential of the
  frame the path names, before its version is read, any charge is made
  or anything is reached.

  The context carries the origin `interactive` (`Prima.Origin`): the
  frame admission path is an interactive surface's, and nothing a frame
  sends names another origin. The origin says how the call was admitted,
  not that a person is present: a hidden frame keeps a standing
  credential only under its tincture's background grant (the shell
  suspends every other hidden frame, `Prism.Frames`), and its calls
  follow that grant's lifecycle rather than any assumption that hidden
  means suspended.

  ## The rate

  Each frame credential holds an invocation rate, charged on every
  request (`frame_invocation_max` per `frame_invocation_window_ms`,
  `charge/1`), refused over its bound with a typed refusal. Both settings serve a
  stale value, so a store outage answers the last one read.
  """

  alias Cyfr.Bus.{AthanorArchived, CallerInvalidated, FrameCredential, Session}
  alias Sanctum.Context

  @typedoc """
  An admitted frame: its context, its tincture, the manifest and
  declaration of the version it opened, its rate key, and the bearer and
  address it asked with.
  """
  @type caller :: %{
          required(:ctx) => Context.t(),
          required(:tincture) => map(),
          required(:manifest) => map(),
          required(:declaration) => term(),
          required(:rate_key) => term(),
          optional(atom()) => term()
        }

  @doc """
  The frame whose credential `bearer` is, asking from `client_ip`: its
  credential established, then, on a canvas path, that it is the
  credential of the frame the path names, then the version it opened,
  read again now.

  Options: `path:` is `:shared` (the default) or `{:canvas, frame_id}`;
  `entry:` is the listener the request or its stream came in by, which
  the context carries and the credential's session source is held to;
  `held: true` reads the credential for what it already holds open, held
  to its row rather than to the bearer's own deadline
  (`Sanctum.TinctureAuth.verify_frame_credential/2`), never for a new
  request; `share:`, the share a held visit's frame was admitted under,
  ends it by one refusal (`visit_ended/1`).
  """
  @spec frame(Prima.Instance.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, caller()} | {:error, Prima.Refusal.t()}
  def frame(%Prima.Instance{} = instance, bearer, client_ip, opts \\ []) when is_binary(bearer) do
    path = Keyword.get(opts, :path, :shared)

    with {:ok, ctx} <-
           establish(instance, bearer, client_ip, Keyword.take(opts, [:held, :entry])),
         :ok <- on_path(ctx, path),
         {:ok, opened} <- frame_version(ctx) do
      {:ok,
       Map.merge(opened, %{
         ctx: ctx,
         tincture: ctx.frame.reference,
         bearer: bearer,
         client_ip: client_ip,
         rate_key: {:frame, ctx.frame.id}
       })}
    else
      {:error, refusal} -> {:error, visit_ended(refusal, opts)}
    end
  end

  @doc """
  The share a held frame was admitted under, which its holder passes as
  `share:` when it establishes the frame again: a visit's, or nil.
  """
  @spec held_share(Context.t()) :: String.t() | nil
  def held_share(%Context{frame: frame}) when is_map(frame), do: Map.get(frame, :share_id)
  def held_share(%Context{}), do: nil

  # A held visit's frame ends by one refusal whatever ended it: its
  # credential revoked, its share refusing or its release moved. Each end
  # of a visit's right commits the share's change and the revocation of
  # its credentials together, and `frame/4` reads the credential and then
  # the share, so a revoke landing between the two reads and one landing
  # after both would otherwise answer two refusals; a visitor learns
  # nothing of why. An outage and a suspension are not ends: each keeps
  # its own refusal, which the frame acts on.
  defp visit_ended(%Prima.Refusal{class: :unavailable} = refusal, _opts), do: refusal
  defp visit_ended(%Prima.Refusal{reason: :frame_suspended} = refusal, _opts), do: refusal

  defp visit_ended(%Prima.Refusal{} = refusal, opts) do
    if Keyword.get(opts, :held, false) and is_binary(Keyword.get(opts, :share)),
      do: Compendium.frame_moved(),
      else: refusal
  end

  # The context carries the frame path's origin from here on, which the
  # runs it starts record: how the call was admitted, not that a person is
  # watching.
  defp establish(instance, bearer, client_ip, opts) do
    case Sanctum.Caller.establish(
           instance,
           {:frame_credential, bearer},
           [client_ip: client_ip, via: :frame] ++ opts
         ) do
      {:ok, %Context{frame: %{}} = ctx} -> {:ok, %{ctx | origin: :interactive}}
      {:error, reason} -> {:error, credential_refusal(reason)}
    end
  end

  # A canvas path is its own open's: a bearer of any other frame derives
  # nothing on it, its version unread.
  defp on_path(%Context{frame: %{frame_id: frame_id}}, {:canvas, frame_id}), do: :ok
  defp on_path(%Context{}, {:canvas, _another}), do: {:error, frame_path_mismatch()}
  defp on_path(%Context{}, :shared), do: :ok

  # The frame's release, read by the one function that decides it from
  # the frame's binding: a shared thread's copy for a frame bound to a
  # shared thread, the owner's release through the share for a visit's,
  # the registry for any other.
  defp frame_version(
         %Context{frame: %{reference: reference, version_digest: digest}, frame_thread: thread} =
           ctx
       ) do
    # The binding as `Sanctum.TinctureAuth.frame_binding/2` answers it: no
    # thread for a frame bound to none, and a visit's share.
    thread = if thread == :unbound, do: nil, else: thread

    binding = %{
      thread: thread,
      share: Map.get(ctx.frame, :share_id),
      reference: reference,
      version_digest: digest
    }

    with {:ok, manifest} <- Compendium.frame_version(ctx, binding),
         {:ok, declaration} <- declaration(manifest) do
      {:ok, %{manifest: manifest, declaration: declaration}}
    end
  end

  @doc """
  The declaration of `manifest` (`Compendium.tincture_declaration/1`), or
  the refusal of a tincture whose declaration does not read.
  """
  @spec declaration(map()) :: {:ok, term()} | {:error, Prima.Refusal.t()}
  def declaration(manifest) do
    case Compendium.tincture_declaration(manifest) do
      {:ok, declaration} -> {:ok, declaration}
      {:error, _unreadable} -> {:error, Prima.Refusal.undeclared("its declaration does not read")}
    end
  end

  @doc "Whether `declaration` is a canvas's: a tincture that declares the `tincture.canvas` block."
  @spec canvas?(term()) :: boolean()
  def canvas?(%Prima.Manifest.Tincture{} = declaration),
    do: Prima.Manifest.Tincture.canvas?(declaration)

  def canvas?(_declaration), do: false

  @doc """
  Charge `caller` one request of its invocation rate: per frame
  credential, in its CYFR's own bucket, so a frame of one CYFR spends
  nothing of another's frame of the same ids.
  """
  @spec charge(caller()) :: :ok | {:error, Prima.Refusal.t()}
  def charge(%{rate_key: key, ctx: %Context{instance: instance}}) do
    {:ok, max} = Arca.PlatformSettings.effective(instance, "frame_invocation_max")
    {:ok, window} = Arca.PlatformSettings.effective(instance, "frame_invocation_window_ms")

    case Prima.RateLimiter.check({:frame_invocation, instance.id, key}, max, window) do
      :ok -> :ok
      {:deny, retry_after} -> {:error, Prima.Refusal.classify({:rate_limited, retry_after})}
    end
  end

  @doc """
  Whether the standing announcement `message` is about the frame whose
  context is `ctx`, so a holder of that frame establishes it again: its
  person's session ended or changed (not one made), its athanor archived,
  any caller's cached decision dropped, or its own frame credential
  suspended or revoked. Every holder of a frame reads its news here: its
  stream connection (`Emissary.Web.FrameSocket`) and a frame's invoke
  (`Emissary.Web.TinctureDataController`).
  """
  @spec about?(struct(), Context.t()) :: boolean()
  def about?(%Session{kind: kind, user_id: user_id}, %Context{} = ctx),
    do: kind != :created and user_id == ctx.user_id

  def about?(%AthanorArchived{athanor_id: athanor_id}, %Context{} = ctx),
    do: athanor_id == ctx.athanor_id

  def about?(%CallerInvalidated{}, %Context{}), do: true

  def about?(%FrameCredential{id: id}, %Context{frame: %{id: frame_credential}}),
    do: id == frame_credential

  # ---------------------------------------------------------------------------
  # Refusals
  # ---------------------------------------------------------------------------

  @doc "The refusal of a request that carries no frame credential."
  @spec no_frame() :: Prima.Refusal.t()
  def no_frame do
    %Prima.Refusal{
      class: :unauthenticated,
      reason: :no_frame,
      message: "This request carries no frame credential"
    }
  end

  @doc "The refusal of a frame that is not a canvas's, on a canvas data path."
  @spec not_a_canvas() :: Prima.Refusal.t()
  def not_a_canvas,
    do:
      undeclared_refusal(
        :not_a_canvas,
        "Only a canvas reads its streams on a canvas data path (not_a_canvas)"
      )

  @doc "The refusal of a canvas's frame on a route every frame shares."
  @spec canvas_path_required() :: Prima.Refusal.t()
  def canvas_path_required,
    do:
      undeclared_refusal(
        :canvas_path_required,
        "A canvas reads its streams on its own data path alone, and invokes or runs " <>
          "nothing (canvas_path_required)"
      )

  # The canvas refusals: each sentence names its code, and no credential or
  # frame id.
  defp frame_path_mismatch,
    do:
      undeclared_refusal(
        :frame_path_mismatch,
        "This frame credential opens only its own frame's data path (frame_path_mismatch)"
      )

  defp undeclared_refusal(reason, message),
    do: %Prima.Refusal{class: :forbidden, reason: reason, message: message}

  # A suspended frame is the shell's to show again; every other refusal of
  # a presented credential is the table's.
  defp credential_refusal(:suspended) do
    %Prima.Refusal{
      class: :forbidden,
      reason: :frame_suspended,
      message: "This frame is suspended — it opens nothing until it is shown again"
    }
  end

  defp credential_refusal(reason), do: Sanctum.Refusals.classify(reason)
end
