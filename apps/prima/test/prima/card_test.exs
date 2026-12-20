# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.CardTest do
  use ExUnit.Case, async: true

  alias Prima.Card

  @canvas "t:alice.board:1.2.0"

  # Rows as a card's storage hands them over: plain maps, payload decoded.
  defp at(minute), do: DateTime.add(~U[2026-12-04 09:00:00.000000Z], minute * 60)

  defp first(id, set, opts \\ []) do
    %{
      id: id,
      kind: "card",
      card_id: nil,
      card_rev: 1,
      seq: Keyword.get(opts, :seq, 17),
      thread_id: Keyword.get(opts, :thread, "thread-1"),
      payload: %{"set" => set},
      inserted_at: at(0)
    }
  end

  defp put(id, card, rev, set),
    do: %{
      id: id,
      kind: "card",
      card_id: card,
      card_rev: rev,
      payload: %{"set" => set},
      inserted_at: at(rev)
    }

  defp person(id, card, rev, act),
    do: %{
      id: id,
      kind: "text",
      card_id: card,
      card_rev: rev,
      payload: %{"card" => act},
      inserted_at: at(rev)
    }

  defp canvas(id, card, rev, act),
    do: %{
      id: id,
      kind: "card",
      card_id: card,
      card_rev: rev,
      payload: %{"card" => Map.put(act, "canvas", @canvas)},
      inserted_at: at(rev)
    }

  defp answer(question, picked, labels, words \\ nil) do
    base = %{"act" => "answer", "question" => question, "picked" => picked, "labels" => labels}
    if words, do: Map.put(base, "words", words), else: base
  end

  defp change(set), do: %{"act" => "change", "set" => set}

  defp fold!(rows) do
    {:ok, card} = Card.fold(rows)
    card
  end

  defp fold_set!(rows) do
    {:ok, cards} = Card.fold_set(rows)
    cards
  end

  @question %{
    "title" => "Which database?",
    "kind" => "question",
    "asks" => "one",
    "choices" => ["PostgreSQL", "SQLite"]
  }

  describe "the fold" do
    test "ids ordered opposite to their revisions fold by revision" do
      rows = [
        first("c1", %{"title" => "First"}),
        put("z2", "c1", 2, %{"title" => "Second"}),
        put("a3", "c1", 3, %{"title" => "Third"})
      ]

      card = fold!(rows)
      assert card.fields["title"] == "Third"
      assert card.set_by["title"] == "a3"
    end

    test "a card closes at the row that moved its mark, not at a later row that states it again" do
      monday = first("c1", %{"title" => "Ship", "kind" => "task"})
      done = put("r2", "c1", 2, %{"mark" => "done"})
      again = put("r3", "c1", 3, %{"title" => "Shipped", "mark" => "done"})

      card = fold!([monday, done, again])
      assert card.closed_at == at(2)
      assert card.closed_by == "r2"
      assert card.changed_at == at(3)
      assert card.set_by["mark"] == "r3"

      # Dropped once done, it stays closed by the row that closed it.
      dropped = fold!([monday, done, again, put("r4", "c1", 4, %{"mark" => "dropped"})])
      assert {dropped.stands, dropped.closed_by, dropped.closed_at} == {"dropped", "r2", at(2)}

      # Opened again and closed again, it is closed by the later row.
      reopened = [monday, done, put("r3", "c1", 3, %{"mark" => "open"})]
      assert {fold!(reopened).closed_by, fold!(reopened).closed_at} == {nil, nil}
      closed = fold!(reopened ++ [put("r4", "c1", 4, %{"mark" => "done"})])
      assert {closed.closed_by, closed.closed_at} == {"r4", at(4)}

      dismissed = fold!([monday, person("r2", "c1", 2, %{"act" => "dismiss"})])
      assert {dismissed.closed_by, dismissed.closed_at} == {"r2", at(2)}
    end

    test "rows given out of order fold by revision, the newest value of each field winning" do
      rows = [
        put("r3", "c1", 3, %{"title" => "Third", "mark" => "done"}),
        first("c1", %{"title" => "First", "text" => "one", "kind" => "task"}),
        put("r2", "c1", 2, %{"title" => "Second", "text" => "two"})
      ]

      card = fold!(rows)

      assert card.fields == %{
               "title" => "Third",
               "text" => "two",
               "kind" => "task",
               "mark" => "done"
             }

      assert card.set_by == %{"title" => "r3", "text" => "r2", "kind" => "c1", "mark" => "r3"}
      assert card.revision == 3
      assert card.stands == "done"
      assert card.made_at == at(0)
      assert card.changed_at == at(3)
      assert card.closed_at == at(3)

      assert fold!(Enum.reverse(rows)) == card
    end

    test "a field set to its clearing value is cleared, and asks none takes choices with it" do
      rows = [
        first(
          "c1",
          Map.merge(@question, %{"inside" => "g1", "params" => %{"a" => 1}, "text" => "why"})
        ),
        put("r2", "c1", 2, %{"asks" => "none", "inside" => "", "params" => %{}, "text" => ""})
      ]

      card = fold!(rows)
      assert card.fields == %{"title" => "Which database?", "kind" => "question"}
      refute Map.has_key?(card.set_by, "choices")
      refute card.waits
    end

    test "a question of choices becomes one asked in words, its choices cleared with it" do
      card = fold!([first("c1", @question)])

      assert {:ok, _} = Card.check_put(%{"asks" => "words"}, card)

      words = fold!([first("c1", @question), put("r2", "c1", 2, %{"asks" => "words"})])
      assert words.fields["asks"] == "words"
      refute Map.has_key?(words.fields, "choices")
      assert words.waits

      assert {:error, {"choices", :disagrees_with_asks}} =
               Card.check_put(%{"asks" => "none", "choices" => ["a"]}, card)

      assert {:error, {"choices", :required}} =
               Card.check_put(%{"title" => "Q", "asks" => "many"}, nil)

      assert {:error, {"choices", :disagrees_with_asks}} =
               Card.check_put(%{"title" => "Q", "choices" => ["a"]}, nil)

      assert {:error, {"title", :required}} = Card.check_put(%{"text" => "no title"}, nil)
      assert {:ok, _} = Card.check_put(%{"asks" => "many"}, card)
    end

    test "rows that make no valid card are refused" do
      assert {:error, {:no_first_row, nil, :missing}} =
               Card.fold([put("r2", "c1", 2, %{"title" => "x"})])

      assert {:error, {:no_first_row, nil, :missing}} = Card.fold([])

      assert {:error, {:invalid_row, "c1", {"title", :required}}} =
               Card.fold([first("c1", %{"text" => "t"})])

      assert {:error, {:invalid_row, "r2", :revision_repeated}} =
               Card.fold([
                 first("c1", %{"title" => "t"}),
                 put("r2", "c1", 2, %{"text" => "a"}),
                 put("r3", "c1", 2, %{"text" => "b"})
               ])

      assert {:error, {:invalid_row, "r2", :other_card}} =
               Card.fold([first("c1", %{"title" => "t"}), put("r2", "c9", 2, %{"text" => "a"})])

      assert {:error, {:invalid_row, "r2", :not_a_card_row}} =
               Card.fold([
                 first("c1", %{"title" => "t"}),
                 %{put("r2", "c1", 2, %{"text" => "a"}) | kind: "text"}
               ])

      assert {:error, {:invalid_row, "r2", :unknown_act}} =
               Card.fold([
                 first("c1", %{"title" => "t"}),
                 person("r2", "c1", 2, %{"act" => "move"})
               ])
    end
  end

  describe "the question's identity" do
    test "each of the four rows that supply the question moves it alone, and params does not" do
      monday = first("c1", Map.put(@question, "text", "Why"))
      before = fold!([monday]).question

      for set <- [
            %{"title" => "Which store?"},
            %{"text" => "Why not"},
            %{"asks" => "many"},
            %{"choices" => ["MySQL", "SQLite"]}
          ] do
        refute fold!([monday, put("r2", "c1", 2, set)]).question == before, inspect(set)
      end

      assert fold!([monday, put("r2", "c1", 2, %{"params" => 1})]).question == before
    end

    test "choices the card does not read supply nothing to its question" do
      monday = first("c1", %{"title" => "Why?", "asks" => "words"})
      asked = fold!([monday]).question
      answered = person("r2", "c1", 2, answer(asked, [], [], "because"))
      tuesday = put("r3", "c1", 3, %{"asks" => "one", "choices" => ["A"]})
      wednesday = put("r4", "c1", 4, %{"choices" => ["B"]})

      assert fold!([monday, answered, tuesday, wednesday]).waits

      card = fold!([monday, answered, wednesday])
      refute Map.has_key?(card.fields, "choices")
      assert card.question == asked
      assert card.answer.row == "r2"
      refute card.waits

      # Deleting the last row then changes nothing the card reads.
      read = [:fields, :set_by, :question, :answer, :waits, :stands]
      assert Map.take(fold!([monday, answered]), read) == Map.take(card, read)
    end

    test "removing the text's row moves the identity though the newest setter is unchanged" do
      monday = first("c1", Map.put(@question, "text", "Monday's"))
      tuesday = put("r2", "c1", 2, %{"text" => "Tuesday's"})
      wednesday = put("r3", "c1", 3, %{"choices" => ["MySQL", "SQLite"]})

      whole = fold!([monday, tuesday, wednesday])
      assert whole.set_by["choices"] == "r3"
      assert whole.fields["text"] == "Tuesday's"
      assert Card.question(whole) == whole.question

      answered =
        fold!([
          monday,
          tuesday,
          wednesday,
          person("r4", "c1", 4, answer(whole.question, [1], ["SQLite"]))
        ])

      assert answered.answer.row == "r4"
      assert answered.answer.labels == ["SQLite"]
      refute answered.waits

      without_tuesday = fold!([monday, wednesday])
      assert without_tuesday.set_by["choices"] == "r3"
      assert without_tuesday.fields["text"] == "Monday's"
      refute without_tuesday.question == whole.question

      # The answer prepared on the old identity no longer answers the card.
      stale =
        fold!([monday, wednesday, person("r4", "c1", 4, answer(whole.question, [1], ["SQLite"]))])

      assert stale.answer == nil
      assert stale.waits
    end

    test "an identity brought back by a deletion is answered by the answer given to it" do
      monday = first("c1", @question)
      before = fold!([monday])
      first_answer = person("r2", "c1", 2, answer(before.question, [0], ["PostgreSQL"]))
      reworded = put("r3", "c1", 3, %{"title" => "Which store?"})

      moved = fold!([monday, first_answer, reworded])
      assert moved.answer == nil
      assert moved.waits

      assert fold!([monday, first_answer]).answer.row == "r2"
    end
  end

  describe "a person's change in the fold" do
    test "a change of the text is the card's text and moves the question, so an earlier answer no longer answers" do
      monday = first("c1", @question)
      question = fold!([monday]).question
      answered = person("r2", "c1", 2, answer(question, [0], ["PostgreSQL"]))
      reworded = person("r3", "c1", 3, change(%{"text" => "Asked again"}))

      card = fold!([monday, answered, reworded])
      assert card.fields["text"] == "Asked again"
      assert card.set_by["text"] == "r3"
      refute card.question == question
      assert card.answer == nil
      assert card.waits
    end

    test "a change of params alone leaves the identity and the answer as they were" do
      monday = first("c1", @question)
      question = fold!([monday]).question
      answered = person("r2", "c1", 2, answer(question, [0], ["PostgreSQL"]))
      moved = person("r3", "c1", 3, change(%{"params" => %{"column" => "doing"}}))

      card = fold!([monday, answered, moved])
      assert card.fields["params"] == %{"column" => "doing"}
      assert card.question == question
      assert card.answer.row == "r2"
      refute card.waits
    end

    test "a change row that carries one of Aqua's fields is no valid row" do
      for field <- ~w(kind mark asks choices inside after) do
        value =
          case field do
            "kind" -> "task"
            "mark" -> "done"
            "asks" -> "words"
            "choices" -> ["a"]
            "inside" -> "c2"
            "after" -> ["c2"]
          end

        rows = [first("c1", %{"title" => "t"}), person("r2", "c1", 2, change(%{field => value}))]
        assert {:error, {:invalid_row, "r2", {^field, :unknown}}} = Card.fold(rows)
        assert {:error, {^field, :unknown}} = Card.check_set(%{field => value}, :person)
      end

      assert {:error, {nil, :nothing_set}} = Card.check_set(%{}, :person)
      assert {:ok, _} = Card.check_set(%{"title" => "t", "text" => "", "params" => %{}}, :person)
    end
  end

  describe "a canvas's act in the fold" do
    test "a canvas's pinned reference whose name the grammar refuses is no valid row" do
      for ref <- ["t:alice.bad name:1.2.0", "t:alice.-board:1.2.0"] do
        row =
          put_in(canvas("r2", "c1", 2, %{"act" => "dismiss"}), [:payload, "card", "canvas"], ref)

        assert {:error, {:invalid_row, "r2", {"canvas", :invalid}}} =
                 Card.fold([first("c1", %{"title" => "t"}), row])
      end
    end

    test "an answer and a change of kind card, in the server's voice and naming a canvas, fold as the person's do" do
      monday = first("c1", @question)
      question = fold!([monday]).question
      reworded = change(%{"title" => "Which store?", "params" => [1, 2.5]})
      asked_now = fold!([monday, person("r2", "c1", 2, reworded)]).question
      answered = answer(asked_now, [1], ["SQLite"], "fine")

      by_person = [monday, person("r2", "c1", 2, reworded), person("r3", "c1", 3, answered)]
      by_canvas = [monday, canvas("r2", "c1", 2, reworded), canvas("r3", "c1", 3, answered)]

      person_card = fold!(by_person)
      canvas_card = fold!(by_canvas)

      refute person_card.question == question
      assert person_card.answer.row == "r3"
      assert person_card.answer.canvas == nil
      assert canvas_card.answer.canvas == @canvas

      assert canvas_card.params_by == %{canvas: @canvas, at: at(2)}

      assert %{
               canvas_card
               | answer: %{canvas_card.answer | canvas: nil},
                 params_by: %{canvas_card.params_by | canvas: nil}
             } == person_card
    end

    test "params_by names the canvas and the time of the act that last set params, and is nil once Aqua's row set them" do
      rows = [first("c1", %{"title" => "t", "params" => %{"column" => "new"}})]
      assert fold!(rows).params_by == nil

      rows = rows ++ [canvas("r2", "c1", 2, change(%{"params" => %{"column" => "doing"}}))]
      assert fold!(rows).params_by == %{canvas: @canvas, at: at(2)}

      # A row that sets another field leaves who set params as it was.
      rows = rows ++ [put("r3", "c1", 3, %{"text" => "Soon"})]
      rows = rows ++ [person("r4", "c1", 4, change(%{"title" => "u"}))]
      assert fold!(rows).params_by == %{canvas: @canvas, at: at(2)}

      rows = rows ++ [put("r5", "c1", 5, %{"params" => %{"column" => "next"}})]
      assert fold!(rows).params_by == nil

      # The person's own act names no canvas; a clearing sets them too.
      rows = rows ++ [person("r6", "c1", 6, change(%{"params" => %{}}))]
      card = fold!(rows)
      assert card.params_by == %{canvas: nil, at: at(6)}
      refute Map.has_key?(card.fields, "params")
    end

    test "a canvas's dismissal folds as the person's, and an act names its canvas only as a canvas's" do
      rows = [first("c1", %{"title" => "t"}), canvas("r2", "c1", 2, %{"act" => "dismiss"})]
      card = fold!(rows)
      assert card.stands == "dismissed"
      assert card.dismissal == %{row: "r2", at: at(2), canvas: @canvas}
      assert card.closed_at == at(2)

      unpinned = put_in(Enum.at(rows, 1), [:payload, "card", "canvas"], "t:alice.board")

      assert {:error, {:invalid_row, "r2", {"canvas", :invalid}}} =
               Card.fold([hd(rows), unpinned])

      nameless = %{Enum.at(rows, 1) | payload: %{"card" => %{"act" => "dismiss"}}}

      assert {:error, {:invalid_row, "r2", {"canvas", :invalid}}} =
               Card.fold([hd(rows), nameless])

      voiced = %{Enum.at(rows, 1) | kind: "text"}
      assert {:error, {:invalid_row, "r2", {"canvas", :invalid}}} = Card.fold([hd(rows), voiced])
    end
  end

  describe "each row's member" do
    # In a shared thread a canvas's act names the member whose screen sent
    # it, and an Aqua's row the member whose Aqua wrote it.
    defp by(row, member) do
      case row.payload do
        %{"card" => act} -> %{row | payload: %{"card" => Map.put(act, "by", member)}}
        payload -> %{row | payload: Map.put(payload, "by", member)}
      end
    end

    test "names each field's member, and whether an act or an Aqua set it" do
      card =
        fold!([
          by(first("c1", %{"title" => "Plan", "kind" => "task"}), "usr_ada"),
          by(put("c2", "c1", 2, %{"text" => "Book the train"}), "usr_ben"),
          by(canvas("c3", "c1", 3, change(%{"params" => %{"column" => "doing"}})), "usr_cy")
        ])

      assert card.field_by == %{
               "title" => %{by: "usr_ada", kind: :aqua},
               "kind" => %{by: "usr_ada", kind: :aqua},
               "text" => %{by: "usr_ben", kind: :aqua},
               "params" => %{by: "usr_cy", kind: :person}
             }

      # A later act takes the field over, naming its own member.
      card =
        fold!([
          by(first("c1", %{"title" => "Plan", "kind" => "task"}), "usr_ada"),
          by(canvas("c2", "c1", 2, change(%{"title" => "Plan B"})), "usr_ben"),
          by(put("c3", "c1", 3, %{"text" => "Ask Cy"}), "usr_cy")
        ])

      assert card.field_by["title"] == %{by: "usr_ben", kind: :person}
      assert card.field_by["text"] == %{by: "usr_cy", kind: :aqua}
      assert card.fields["title"] == "Plan B"
    end

    test "an own thread's rows name no member" do
      card =
        fold!([
          first("c1", %{"title" => "Plan", "kind" => "task"}),
          person("c2", "c1", 2, change(%{"title" => "Plan B"}))
        ])

      assert card.field_by == %{
               "title" => %{by: nil, kind: :person},
               "kind" => %{by: nil, kind: :aqua}
             }
    end

    test "a member that is no person's id is no card row" do
      for member <- ["", 7, nil] do
        assert {:error, {:invalid_row, "c1", {"by", :invalid}}} =
                 Card.fold([by(first("c1", %{"title" => "Plan"}), member)])

        assert {:error, {:invalid_row, "c2", {"by", :invalid}}} =
                 Card.fold([
                   first("c1", %{"title" => "Plan"}),
                   by(canvas("c2", "c1", 2, change(%{"title" => "x"})), member)
                 ])
      end
    end
  end

  describe "params, whole" do
    test "params of an empty list or an empty string are values, and only the empty object clears them" do
      for empty <- [[], ""] do
        assert fold!([first("c1", %{"title" => "t", "params" => empty})]).fields["params"] ==
                 empty

        held = first("c1", %{"title" => "t", "params" => %{"a" => 1}})

        for row <- [
              put("r2", "c1", 2, %{"params" => empty}),
              person("r2", "c1", 2, change(%{"params" => empty})),
              canvas("r2", "c1", 2, change(%{"params" => empty}))
            ] do
          assert fold!([held, row]).fields["params"] == empty
        end
      end
    end

    test "a row that sets params replaces it, and the empty object clears it" do
      rows = [
        first("c1", %{"title" => "t", "params" => %{"a" => 1}}),
        put("r2", "c1", 2, %{"params" => %{"b" => 2}})
      ]

      assert fold!(rows).fields["params"] == %{"b" => 2}

      assert fold!(rows ++ [put("r3", "c1", 3, %{"params" => %{}})]).fields
             |> Map.has_key?("params") == false
    end

    test "a list, a number with a fraction and an object with a null inside are each taken as they are" do
      for params <- [[1, "two", %{"three" => 3}], 2.5, %{"a" => nil, "b" => [nil]}] do
        assert {:ok, _} = Card.check_set(%{"params" => params}, :aqua)

        assert fold!([first("c1", %{"title" => "t", "params" => params})]).fields["params"] ==
                 params
      end
    end

    test "one a byte past 4,096 as JSON is refused" do
      # {"p":"…"} is eight bytes around the string.
      at_bound = %{"p" => String.duplicate("x", 4096 - 8)}
      assert byte_size(Jason.encode!(at_bound)) == 4096
      assert {:ok, _} = Card.check_set(%{"params" => at_bound}, :aqua)
      assert {:ok, _} = Card.check_set(%{"params" => at_bound}, :person)

      past = %{"p" => String.duplicate("x", 4096 - 7)}
      assert {:error, {"params", :too_long}} = Card.check_set(%{"params" => past}, :aqua)
      assert {:error, {"params", :too_long}} = Card.check_set(%{"params" => past}, :person)

      assert {:error, {:invalid_row, "r2", {"params", :too_long}}} =
               Card.fold([
                 first("c1", %{"title" => "t"}),
                 person("r2", "c1", 2, change(%{"params" => past}))
               ])
    end

    test "with the middle row of three removed, the card holds the newest remaining row's value as it wrote it" do
      monday = first("c1", %{"title" => "t", "params" => %{"column" => "todo", "n" => 1.5}})
      tuesday = put("r2", "c1", 2, %{"params" => %{}})
      wednesday = person("r3", "c1", 3, change(%{"params" => [%{"column" => "done"}, nil]}))

      assert fold!([monday, tuesday]).fields |> Map.has_key?("params") == false
      assert fold!([monday, tuesday, wednesday]).fields["params"] == [%{"column" => "done"}, nil]
      assert fold!([monday, wednesday]).fields["params"] == [%{"column" => "done"}, nil]

      assert fold!([
               monday,
               put("r2", "c1", 2, %{"params" => %{"x" => 1}}),
               put("r3", "c1", 3, %{"text" => "t"})
             ]).fields["params"] == %{"x" => 1}

      assert fold!([monday, put("r3", "c1", 3, %{"text" => "t"})]).fields["params"] == %{
               "column" => "todo",
               "n" => 1.5
             }
    end
  end

  describe "a set of cards" do
    test "a card named twice in after is taken as written" do
      card = fold!([first("a", %{"title" => "a"})])
      assert {:ok, %{"after" => ["b", "b"]}} = Card.check_put(%{"after" => ["b", "b"]}, card)

      cards =
        fold_set!([
          first("a", %{"title" => "a", "after" => ["b", "b"]}),
          first("b", %{"title" => "b"})
        ])

      assert cards["a"].fields["after"] == ["b", "b"]
    end

    test "a relation to a card that is gone, and one on a loop, read both as absent" do
      rows = [
        first("a", %{"title" => "a", "inside" => "gone", "after" => ["gone", "b"]}),
        first("b", %{"title" => "b", "inside" => "c"}),
        first("c", %{"title" => "c", "inside" => "b", "after" => ["d"]}),
        first("d", %{"title" => "d", "after" => ["c"]}),
        first("e", %{"title" => "e", "inside" => "e", "after" => ["e", "a"]})
      ]

      cards = fold_set!(rows)
      refute Map.has_key?(cards["a"].fields, "inside")
      assert cards["a"].fields["after"] == ["b"]
      refute Map.has_key?(cards["b"].fields, "inside")
      refute Map.has_key?(cards["c"].fields, "inside")
      refute Map.has_key?(cards["c"].fields, "after")
      refute Map.has_key?(cards["d"].fields, "after")
      refute Map.has_key?(cards["e"].fields, "inside")
      assert cards["e"].fields["after"] == ["a"]

      # fold/1 answers the relations as written.
      assert fold!([hd(rows)]).fields["inside"] == "gone"
    end

    test "a card inside a dismissed group is hidden and keeps its own mark; shown again when the dismissal or the relation goes" do
      group = first("g", %{"title" => "Group", "kind" => "group"})
      question = first("q", Map.put(@question, "inside", "g"))
      dismissal = person("g2", "g", 2, %{"act" => "dismiss"})

      cards = fold_set!([group, question, dismissal])
      assert cards["g"].stands == "dismissed"
      assert cards["q"].hidden
      assert cards["q"].stands == "open"
      assert cards["q"].waits
      refute Card.visible_and_waiting?(cards["q"])

      # The dismissal removed, as a deletion takes its row.
      cards = fold_set!([group, question])
      refute cards["q"].hidden
      assert Card.visible_and_waiting?(cards["q"])

      # The card moved out of the group.
      cards = fold_set!([group, question, dismissal, put("q2", "q", 2, %{"inside" => ""})])
      refute cards["q"].hidden
      assert Card.visible_and_waiting?(cards["q"])

      # Hidden at a second level too.
      inner = first("i", %{"title" => "inner", "kind" => "group", "inside" => "g"})
      deep = first("d", Map.put(@question, "inside", "i"))
      assert fold_set!([group, inner, deep, dismissal])["d"].hidden
    end

    test "a group counts tasks at two levels, leaving out a dropped, a dismissed and a hidden one" do
      rows = [
        first("g", %{"title" => "Release", "kind" => "group"}),
        first("t1", %{"title" => "done", "kind" => "task", "inside" => "g", "mark" => "done"}),
        first("t2", %{"title" => "open", "kind" => "task", "inside" => "g"}),
        first("t3", %{
          "title" => "dropped",
          "kind" => "task",
          "inside" => "g",
          "mark" => "dropped"
        }),
        first("t4", %{"title" => "dismissed", "kind" => "task", "inside" => "g"}),
        person("t4d", "t4", 2, %{"act" => "dismiss"}),
        first("n", %{"title" => "a note", "kind" => "note", "inside" => "g"}),
        first("s", %{"title" => "Subgroup", "kind" => "group", "inside" => "g"}),
        first("s1", %{"title" => "deep done", "kind" => "task", "inside" => "s", "mark" => "done"}),
        first("s2", %{"title" => "deep open", "kind" => "task", "inside" => "s"}),
        first("h", %{"title" => "Hidden group", "kind" => "group", "inside" => "g"}),
        person("hd", "h", 2, %{"act" => "dismiss"}),
        first("h1", %{
          "title" => "hidden task",
          "kind" => "task",
          "inside" => "h",
          "mark" => "done"
        })
      ]

      cards = fold_set!(rows)
      assert {cards["g"].done, cards["g"].of} == {2, 4}
      assert {cards["s"].done, cards["s"].of} == {1, 2}
      assert cards["h1"].hidden
      assert cards["h1"].stands == "done"
      assert {cards["t1"].done, cards["t1"].of} == {0, 0}
    end

    test "a set refuses as the fold does, naming the row" do
      rows = [first("a", %{"title" => "a"}), person("b2", "b", 2, %{"act" => "dismiss"})]
      assert {:error, {:no_first_row, nil, :missing}} = Card.fold_set(rows)
    end
  end

  describe "bounds" do
    test "a bound counts code points, a decomposed character as two" do
      # "e" and a combining acute: one grapheme, two code points.
      e = "é"
      assert {:ok, _} = Card.check_set(%{"title" => String.duplicate(e, 60)}, :aqua)

      assert {:error, {"title", :too_long}} =
               Card.check_set(%{"title" => String.duplicate(e, 61)}, :aqua)

      assert {:ok, _} = Card.check_set(%{"text" => String.duplicate(e, 2048)}, :aqua)

      assert {:error, {"text", :too_long}} =
               Card.check_set(%{"text" => String.duplicate(e, 2049)}, :aqua)

      label = fn n -> %{"asks" => "one", "choices" => [String.duplicate(e, n)]} end
      assert {:ok, _} = Card.check_set(label.(50), :aqua)
      assert {:error, {"choices", :too_long}} = Card.check_set(label.(51), :aqua)
    end

    test "the grammar exports no field lists" do
      Code.ensure_loaded!(Card)
      refute function_exported?(Card, :fields, 0)
      refute function_exported?(Card, :person_fields, 0)
    end

    test "each bound takes its limit and refuses one past it" do
      ok = [
        %{"title" => String.duplicate("é", 120)},
        %{"text" => String.duplicate("é", 4096)},
        %{"kind" => String.duplicate("a", 32)},
        %{"choices" => Enum.map(1..8, &"choice #{&1}"), "asks" => "many"},
        %{"choices" => [String.duplicate("é", 100)], "asks" => "one"},
        %{"after" => Enum.map(1..16, &"id-#{&1}")}
      ]

      for set <- ok, do: assert({:ok, _} = Card.check_set(set, :aqua))

      refused = [
        {%{"title" => String.duplicate("é", 121)}, {"title", :too_long}},
        {%{"title" => ""}, {"title", :empty}},
        {%{"title" => "two\nlines"}, {"title", :not_one_line}},
        {%{"title" => nil}, {"title", :invalid}},
        {%{"text" => String.duplicate("é", 4097)}, {"text", :too_long}},
        {%{"text" => nil}, {"text", :invalid}},
        {%{"kind" => String.duplicate("a", 33)}, {"kind", :too_long}},
        {%{"kind" => "Task"}, {"kind", :invalid}},
        {%{"kind" => ""}, {"kind", :empty}},
        {%{"mark" => "closed"}, {"mark", :invalid}},
        {%{"mark" => nil}, {"mark", :invalid}},
        {%{"asks" => "two"}, {"asks", :invalid}},
        {%{"choices" => Enum.map(1..9, &"choice #{&1}"), "asks" => "many"},
         {"choices", :too_many}},
        {%{"choices" => [String.duplicate("é", 101)], "asks" => "one"}, {"choices", :too_long}},
        {%{"choices" => ["same", "same"], "asks" => "one"}, {"choices", :duplicate}},
        {%{"choices" => [], "asks" => "one"}, {"choices", :empty}},
        {%{"choices" => ["a"], "asks" => "words"}, {"choices", :disagrees_with_asks}},
        {%{"after" => Enum.map(1..17, &"id-#{&1}")}, {"after", :too_many}},
        {%{"after" => nil}, {"after", :invalid}},
        {%{"asks" => nil}, {"asks", :invalid}},
        {%{"inside" => nil}, {"inside", :invalid}},
        {%{"params" => nil}, {"params", :invalid}},
        {%{"params" => {:tuple}}, {"params", :invalid}},
        {%{"colour" => "red"}, {"colour", :unknown}}
      ]

      for {set, refusal} <- refused, do: assert({:error, ^refusal} = Card.check_set(set, :aqua))
    end

    test "kinds are the one list the shipped pieces know" do
      assert Card.kinds() == ~w(task question note group)
    end
  end

  describe "a key" do
    test "a key round-trips, with and without its day" do
      assert Card.key(17) == "C17"
      assert Card.key(17, ~D[2026-11-29]) == "2026-11-29/C17"
      assert Card.parse_key("C17") == {:ok, {nil, 17}}
      assert Card.parse_key("2026-11-29/C17") == {:ok, {~D[2026-11-29], 17}}

      for bad <- ["C0", "C017", "c17", "17", "2026-13-01/C1", "2026-11-29/C", "a/b/C1"] do
        assert Card.parse_key(bad) == :error
      end
    end

    test "a line's plain keys read as their cards' titles; a key with a day, of no card or inside a word stays" do
      line = "C3 is done, (C5) waits; C9, 2026-11-29/C3, C3x and aC5 stay."
      assert Card.keys_in(line) == [3, 5, 9]

      assert Card.titled(line, %{3 => "Buy coffee", 5 => "Which stall?"}) ==
               "«Buy coffee» is done, («Which stall?») waits; C9, 2026-11-29/C3, C3x and aC5 stay."
    end

    test "a title already named is text: a key inside it stays as written, however often it is repeated" do
      line = Card.titled("Finished C7.", %{7 => "Inspect seat C4"})
      assert line == "Finished «Inspect seat C4»."
      assert Card.keys_in(line) == []
      assert Card.titled(line, %{4 => "Call Ana?"}) == line
    end
  end
end
