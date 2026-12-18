# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.LayoutPublished do
  @moduledoc """
  A person's layout document was published, on `Cyfr.Bus.layouts/2` of
  that person (`user_id`): the revision it was published at (`revision`).
  With a `thread`, it is that workspace thread's arrangement that was
  written, at its own `revision` (`Arca.ThreadArrangements`), and the
  layout did not change. Broadcast after the write committed. The
  document itself does not travel: a subscriber reads it again under its
  own context. `:prefs` says instead that the person changed how Prism
  shows itself to them (`users.prefs`: whether the dock hides by itself,
  light or dark), and names no revision.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:published, :prefs]
  @fields [:thread]

  @enforce_keys [:athanor_id, :kind, :user_id, :revision]
  defstruct [:instance, :athanor_id, :kind, :user_id, :revision | @fields]

  @type kind :: :published | :prefs

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t(),
          kind: kind(),
          user_id: String.t(),
          revision: pos_integer() | nil,
          thread: String.t() | nil
        }

  @doc "The closed union of what this payload says happened."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The payload for `actor`'s athanor: `user_id`'s layout published at
  `revision`, or with `thread`, that workspace thread's arrangement
  written at `revision`, or with `:prefs` for the revision, their
  preferences changed.
  """
  @spec new(Prima.Actor.t(), String.t(), pos_integer() | :prefs, String.t() | nil) :: t()
  def new(actor, user_id, revision, thread \\ nil)

  def new(%Prima.Actor{} = actor, user_id, :prefs, nil)
      when is_binary(user_id) and user_id != "" do
    Payload.build(__MODULE__, @fields, %{}, %{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, :prefs, @kinds),
      user_id: user_id,
      revision: nil
    })
  end

  def new(%Prima.Actor{} = actor, user_id, revision, thread)
      when is_binary(user_id) and user_id != "" and is_integer(revision) and revision > 0 and
             (is_nil(thread) or (is_binary(thread) and thread != "")) do
    Payload.build(__MODULE__, @fields, %{thread: thread}, %{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, :published, @kinds),
      user_id: user_id,
      revision: revision
    })
  end
end
