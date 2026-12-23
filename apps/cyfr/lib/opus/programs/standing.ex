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

  @words %{
    "installing" => "Installing…",
    "asking" => "Checking…",
    "install_failed" => "Install failed",
    "not_installed" => "Not installed",
    "blocked" => "Cannot run",
    "outdated" => "Needs an update",
    "unread_version" => "Cannot tell its version",
    "no_answer" => "No answer",
    "not_known" => "Not known yet",
    "signed_in" => "Ready",
    "key" => "Key configured",
    "signed_out" => "Needs sign-in",
    "not_needed" => "No sign-in needed",
    "unknown" => "Cannot tell"
  }

  @doc """
  A state's word: Ready only once the program said signed in. One with no way
  to say cannot tell, but one that needs no sign-in (`sign_in`, what CYFR
  ships of its driver) says that instead.
  """
  @spec word(String.t(), :required | :optional) :: String.t()
  def word("unknown", :optional), do: word("not_needed", :optional)
  def word(state, _sign_in), do: Map.fetch!(@words, state)

  @doc """
  A program's state in words: its word, with the plan or the providers it
  named, or, of one that cannot tell and whose own sign-in last ended well,
  that with the time, between the words before and after it.
  """
  @spec words(Opus.Brain.known(), :required | :optional) ::
          String.t() | {String.t(), DateTime.t(), String.t()}
  def words(known, sign_in) do
    state = state(known)
    word = word(state, sign_in)

    case {state, known} do
      {"signed_in", %{plan: plan}} ->
        labelled(word, plan)

      {"key", %{connections: named}} ->
        labelled(word, Enum.join(named, ", "))

      {"unknown", %{sign_in_finished: at}} when at != nil and sign_in != :optional ->
        {"Sign-in finished at ", at, ""}

      _plain ->
        word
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
