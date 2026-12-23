# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.Standing do
  @moduledoc """
  How a brain's program stands, in the one state and the one set of words
  every page and the `programs` operation give it, read from what is known of
  it (`t:Opus.Brain.known/0`) and asking it nothing.
  """

  @doc """
  The state of a program: what runs of it now, a failed install, what its last
  status said or that it did not answer, or `not_known` where none has.
  """
  @spec state(Opus.Brain.known()) :: String.t()
  def state(%{installing: true}), do: "installing"
  def state(%{asking: true}), do: "asking"
  def state(%{install: %{}}), do: "install_failed"
  def state(%{program: :missing}), do: "not_installed"
  def state(%{program: :blocked}), do: "blocked"
  def state(%{program: :outdated}), do: "outdated"
  def state(%{program: :unknown}), do: "unread_version"
  def state(%{unanswered: %{}}), do: "no_answer"
  def state(%{account: nil}), do: "not_known"
  def state(%{account: account}), do: to_string(account)

  @doc """
  That state in words: Ready only once the program said signed in, its plan a
  label. One with no way to say cannot tell, or, when its own sign-in last
  ended well, says so with the time, between the words before and after it;
  one that needs no sign-in (`sign_in`, what CYFR ships of its driver) says
  that instead.
  """
  @spec words(Opus.Brain.known(), :required | :optional) ::
          String.t() | {String.t(), DateTime.t(), String.t()}
  def words(known, sign_in) do
    case {state(known), known} do
      {"signed_in", %{plan: plan}} -> labelled("Ready", plan)
      {"key", %{connections: named}} -> labelled("Key configured", Enum.join(named, ", "))
      {"signed_out", _known} -> "Needs sign-in"
      {"not_needed", _known} -> "No sign-in needed"
      {"unknown", _known} when sign_in == :optional -> "No sign-in needed"
      {"unknown", %{sign_in_finished: nil}} -> "Cannot tell"
      {"unknown", %{sign_in_finished: at}} -> {"Sign-in finished at ", at, ""}
      {"no_answer", _known} -> "No answer"
      {"not_known", _known} -> "Not known yet"
      {"asking", _known} -> "Checking…"
      {"installing", _known} -> "Installing…"
      {"install_failed", _known} -> "Install failed"
      {"not_installed", _known} -> "Not installed"
      {"blocked", _known} -> "Cannot run"
      {"outdated", _known} -> "Needs an update"
      {"unread_version", _known} -> "Cannot tell its version"
    end
  end

  defp labelled(word, label) when label in [nil, ""], do: word
  defp labelled(word, label), do: word <> " · " <> label

  @doc """
  Why the program did not answer its last status, in its driver's words or
  that no answer came, whatever is still known of it; nil for one that
  answered, and while it is asked again or installed, or its install failed.
  """
  @spec unanswered(Opus.Brain.known()) :: String.t() | nil
  def unanswered(%{
        asking: false,
        installing: false,
        install: nil,
        unanswered: %{reason: reason}
      }),
      do: reason || "It gave no answer."

  def unanswered(_answered), do: nil
end
