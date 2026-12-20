# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.WorkspaceStateOrdersTest do
  @moduledoc """
  Orders of up to four of ten events in a workspace thread's room, each
  order from a fresh opening whose parent turn P runs, with one crew
  member C: P's pause, resume, steer, report, end and recovery; C asked
  and started, and C's pause; the person's stop of the room, and of C.
  After each step the stored state is the plan's table over a model of
  the room this test keeps from the events alone, independent of the
  code; a write is admitted exactly when the model says it is, each
  refused write with the reason the model gives, and a refused write
  moves nothing; every admitted report, and every error ending of a turn
  that left no line of its own, has its report row in the workspace
  thread; a room with work that can run never
  reads Stopped.

  The orders are a set of 1,108 that reaches every pair of a modelled
  state and an event the whole enumeration reaches (1,230 pairs), and
  beside it the minimum pair and every order of four of P's pauses and
  resumes (16), each of which catches a broken writer the set alone
  could pass (a second resume refused among the latter). The whole
  enumeration, every order of
  up to four events (`every_order/1`), is 11,110 orders: to run it by
  hand, have `orders/1` answer `every_order(4)` and run this file alone;
  it took about 322 seconds on one quarter of the verification host.

  The model takes two facts from the store, never from the rule: the
  workspace thread's highest `seq` before each event, its report rows
  aside (a report is no position of its own), the position at
  which an ending that event records stands, and after it, the position
  of the row the event wrote (a request, or the person's steer).
  """

  use ExUnit.Case, async: false

  import Arca.Test.Room
  import Ecto.Query, only: [from: 2]

  alias Arca.TurnStorage

  @moduletag timeout: 120_000

  @events [
    :p_pause,
    :p_resume,
    :p_steer,
    :p_report,
    :p_end,
    :p_recovery,
    :c_start,
    :c_pause,
    :stop_room,
    :stop_c
  ]

  # The set, one order a line, its events in order.
  @set """
  p_pause c_pause
  p_pause c_start c_pause c_pause
  p_pause c_start c_pause c_start
  p_pause c_start c_pause p_end
  p_pause c_start c_pause p_pause
  p_pause c_start c_pause p_recovery
  p_pause c_start c_pause p_report
  p_pause c_start c_pause p_resume
  p_pause c_start c_pause p_steer
  p_pause c_start c_pause stop_c
  p_pause c_start c_pause stop_room
  p_pause c_start c_start c_pause
  p_pause c_start c_start c_start
  p_pause c_start c_start p_end
  p_pause c_start c_start p_pause
  p_pause c_start c_start p_recovery
  p_pause c_start c_start p_report
  p_pause c_start c_start p_resume
  p_pause c_start c_start p_steer
  p_pause c_start c_start stop_c
  p_pause c_start c_start stop_room
  p_pause c_start p_end
  p_pause c_start p_pause
  p_pause c_start p_recovery
  p_pause c_start p_report
  p_pause c_start p_resume
  p_pause c_start p_steer c_pause
  p_pause c_start p_steer c_start
  p_pause c_start p_steer p_end
  p_pause c_start p_steer p_pause
  p_pause c_start p_steer p_recovery
  p_pause c_start p_steer p_report
  p_pause c_start p_steer p_resume
  p_pause c_start p_steer p_steer
  p_pause c_start p_steer stop_c
  p_pause c_start p_steer stop_room
  p_pause c_start stop_c c_pause
  p_pause c_start stop_c c_start
  p_pause c_start stop_c p_end
  p_pause c_start stop_c p_pause
  p_pause c_start stop_c p_recovery
  p_pause c_start stop_c p_report
  p_pause c_start stop_c p_resume
  p_pause c_start stop_c p_steer
  p_pause c_start stop_c stop_c
  p_pause c_start stop_c stop_room
  p_pause c_start stop_room
  p_pause p_end
  p_pause p_pause
  p_pause p_recovery
  p_pause p_report
  p_pause p_resume
  p_pause p_steer c_pause
  p_pause p_steer c_start
  p_pause p_steer p_end
  p_pause p_steer p_pause
  p_pause p_steer p_recovery
  p_pause p_steer p_report
  p_pause p_steer p_resume
  p_pause p_steer p_steer
  p_pause p_steer stop_c
  p_pause p_steer stop_room
  p_pause stop_c
  p_pause stop_room
  p_resume
  p_steer c_pause
  p_steer c_start
  p_steer p_end c_pause
  p_steer p_end c_start c_pause
  p_steer p_end c_start c_start
  p_steer p_end c_start p_end
  p_steer p_end c_start p_pause
  p_steer p_end c_start p_recovery
  p_steer p_end c_start p_report
  p_steer p_end c_start p_resume
  p_steer p_end c_start p_steer
  p_steer p_end c_start stop_c
  p_steer p_end c_start stop_room
  p_steer p_end p_end
  p_steer p_end p_pause
  p_steer p_end p_recovery
  p_steer p_end p_report
  p_steer p_end p_resume
  p_steer p_end p_steer
  p_steer p_end stop_c
  p_steer p_end stop_room
  p_steer p_pause
  p_steer p_recovery
  p_steer p_report c_pause
  p_steer p_report c_start c_pause
  p_steer p_report c_start c_start
  p_steer p_report c_start p_end
  p_steer p_report c_start p_pause
  p_steer p_report c_start p_recovery
  p_steer p_report c_start p_report
  p_steer p_report c_start p_resume
  p_steer p_report c_start p_steer
  p_steer p_report c_start stop_c
  p_steer p_report c_start stop_room
  p_steer p_report p_end c_pause
  p_steer p_report p_end c_start
  p_steer p_report p_end p_end
  p_steer p_report p_end p_pause
  p_steer p_report p_end p_recovery
  p_steer p_report p_end p_report
  p_steer p_report p_end p_resume
  p_steer p_report p_end p_steer
  p_steer p_report p_end stop_c
  p_steer p_report p_end stop_room
  p_steer p_report p_pause c_pause
  p_steer p_report p_pause c_start
  p_steer p_report p_pause p_end
  p_steer p_report p_pause p_pause
  p_steer p_report p_pause p_recovery
  p_steer p_report p_pause p_report
  p_steer p_report p_pause p_resume
  p_steer p_report p_pause p_steer
  p_steer p_report p_pause stop_c
  p_steer p_report p_pause stop_room
  p_steer p_report p_recovery c_pause
  p_steer p_report p_recovery c_start
  p_steer p_report p_recovery p_end
  p_steer p_report p_recovery p_pause
  p_steer p_report p_recovery p_recovery
  p_steer p_report p_recovery p_report
  p_steer p_report p_recovery p_resume
  p_steer p_report p_recovery p_steer
  p_steer p_report p_recovery stop_c
  p_steer p_report p_recovery stop_room
  p_steer p_report p_report
  p_steer p_report p_resume
  p_steer p_report p_steer
  p_steer p_report stop_c
  p_steer p_report stop_room
  p_steer p_resume
  p_steer p_steer
  p_steer stop_c
  p_steer stop_room c_pause
  p_steer stop_room c_start c_pause
  p_steer stop_room c_start c_start
  p_steer stop_room c_start p_end
  p_steer stop_room c_start p_pause
  p_steer stop_room c_start p_recovery
  p_steer stop_room c_start p_report
  p_steer stop_room c_start p_resume
  p_steer stop_room c_start p_steer
  p_steer stop_room c_start stop_c
  p_steer stop_room c_start stop_room
  p_steer stop_room p_end
  p_steer stop_room p_pause
  p_steer stop_room p_recovery
  p_steer stop_room p_report
  p_steer stop_room p_resume
  p_steer stop_room p_steer
  p_steer stop_room stop_c
  p_steer stop_room stop_room
  p_report c_pause
  p_report c_start c_pause c_pause
  p_report c_start c_pause c_start
  p_report c_start c_pause p_end
  p_report c_start c_pause p_pause
  p_report c_start c_pause p_recovery
  p_report c_start c_pause p_report
  p_report c_start c_pause p_resume
  p_report c_start c_pause p_steer
  p_report c_start c_pause stop_c
  p_report c_start c_pause stop_room
  p_report c_start c_start c_pause
  p_report c_start c_start c_start
  p_report c_start c_start p_end
  p_report c_start c_start p_pause
  p_report c_start c_start p_recovery
  p_report c_start c_start p_report
  p_report c_start c_start p_resume
  p_report c_start c_start p_steer
  p_report c_start c_start stop_c
  p_report c_start c_start stop_room
  p_report c_start p_end
  p_report c_start p_pause c_pause
  p_report c_start p_pause c_start
  p_report c_start p_pause p_end
  p_report c_start p_pause p_pause
  p_report c_start p_pause p_recovery
  p_report c_start p_pause p_report
  p_report c_start p_pause p_resume
  p_report c_start p_pause p_steer
  p_report c_start p_pause stop_c
  p_report c_start p_pause stop_room
  p_report c_start p_recovery c_pause
  p_report c_start p_recovery c_start
  p_report c_start p_recovery p_end
  p_report c_start p_recovery p_pause
  p_report c_start p_recovery p_recovery
  p_report c_start p_recovery p_report
  p_report c_start p_recovery p_resume
  p_report c_start p_recovery p_steer
  p_report c_start p_recovery stop_c
  p_report c_start p_recovery stop_room
  p_report c_start p_report
  p_report c_start p_resume
  p_report c_start p_steer c_pause
  p_report c_start p_steer c_start
  p_report c_start p_steer p_end
  p_report c_start p_steer p_pause
  p_report c_start p_steer p_recovery
  p_report c_start p_steer p_report
  p_report c_start p_steer p_resume
  p_report c_start p_steer p_steer
  p_report c_start p_steer stop_c
  p_report c_start p_steer stop_room
  p_report c_start stop_c c_pause
  p_report c_start stop_c c_start
  p_report c_start stop_c p_end
  p_report c_start stop_c p_pause
  p_report c_start stop_c p_recovery
  p_report c_start stop_c p_report
  p_report c_start stop_c p_resume
  p_report c_start stop_c p_steer
  p_report c_start stop_c stop_c
  p_report c_start stop_c stop_room
  p_report c_start stop_room
  p_report p_end c_pause
  p_report p_end c_start c_pause
  p_report p_end c_start c_start
  p_report p_end c_start p_end
  p_report p_end c_start p_pause
  p_report p_end c_start p_recovery
  p_report p_end c_start p_report
  p_report p_end c_start p_resume
  p_report p_end c_start p_steer
  p_report p_end c_start stop_c
  p_report p_end c_start stop_room
  p_report p_end p_end
  p_report p_end p_pause
  p_report p_end p_recovery
  p_report p_end p_report
  p_report p_end p_resume
  p_report p_end p_steer
  p_report p_end stop_c
  p_report p_end stop_room
  p_report p_pause c_pause
  p_report p_pause c_start c_pause
  p_report p_pause c_start c_start
  p_report p_pause c_start p_end
  p_report p_pause c_start p_pause
  p_report p_pause c_start p_recovery
  p_report p_pause c_start p_report
  p_report p_pause c_start p_resume
  p_report p_pause c_start p_steer
  p_report p_pause c_start stop_c
  p_report p_pause c_start stop_room
  p_report p_pause p_end c_pause
  p_report p_pause p_end c_start
  p_report p_pause p_end p_end
  p_report p_pause p_end p_pause
  p_report p_pause p_end p_recovery
  p_report p_pause p_end p_report
  p_report p_pause p_end p_resume
  p_report p_pause p_end p_steer
  p_report p_pause p_end stop_c
  p_report p_pause p_end stop_room
  p_report p_pause p_pause
  p_report p_pause p_recovery
  p_report p_pause p_report
  p_report p_pause p_resume c_pause
  p_report p_pause p_resume c_start
  p_report p_pause p_resume p_end
  p_report p_pause p_resume p_pause
  p_report p_pause p_resume p_recovery
  p_report p_pause p_resume p_report
  p_report p_pause p_resume p_resume
  p_report p_pause p_resume p_steer
  p_report p_pause p_resume stop_c
  p_report p_pause p_resume stop_room
  p_report p_pause p_steer c_pause
  p_report p_pause p_steer c_start
  p_report p_pause p_steer p_end
  p_report p_pause p_steer p_pause
  p_report p_pause p_steer p_recovery
  p_report p_pause p_steer p_report
  p_report p_pause p_steer p_resume
  p_report p_pause p_steer p_steer
  p_report p_pause p_steer stop_c
  p_report p_pause p_steer stop_room
  p_report p_pause stop_c
  p_report p_pause stop_room
  p_report p_recovery c_pause
  p_report p_recovery c_start c_pause
  p_report p_recovery c_start c_start
  p_report p_recovery c_start p_end
  p_report p_recovery c_start p_pause
  p_report p_recovery c_start p_recovery
  p_report p_recovery c_start p_report
  p_report p_recovery c_start p_resume
  p_report p_recovery c_start p_steer
  p_report p_recovery c_start stop_c
  p_report p_recovery c_start stop_room
  p_report p_recovery p_end c_pause
  p_report p_recovery p_end c_start
  p_report p_recovery p_end p_end
  p_report p_recovery p_end p_pause
  p_report p_recovery p_end p_recovery
  p_report p_recovery p_end p_report
  p_report p_recovery p_end p_resume
  p_report p_recovery p_end p_steer
  p_report p_recovery p_end stop_c
  p_report p_recovery p_end stop_room
  p_report p_recovery p_pause
  p_report p_recovery p_recovery
  p_report p_recovery p_report
  p_report p_recovery p_resume c_pause
  p_report p_recovery p_resume c_start
  p_report p_recovery p_resume p_end
  p_report p_recovery p_resume p_pause
  p_report p_recovery p_resume p_recovery
  p_report p_recovery p_resume p_report
  p_report p_recovery p_resume p_resume
  p_report p_recovery p_resume p_steer
  p_report p_recovery p_resume stop_c
  p_report p_recovery p_resume stop_room
  p_report p_recovery p_steer c_pause
  p_report p_recovery p_steer c_start
  p_report p_recovery p_steer p_end
  p_report p_recovery p_steer p_pause
  p_report p_recovery p_steer p_recovery
  p_report p_recovery p_steer p_report
  p_report p_recovery p_steer p_resume
  p_report p_recovery p_steer p_steer
  p_report p_recovery p_steer stop_c
  p_report p_recovery p_steer stop_room
  p_report p_recovery stop_c
  p_report p_recovery stop_room
  p_report p_report
  p_report p_resume
  p_report p_steer c_pause
  p_report p_steer c_start c_pause
  p_report p_steer c_start c_start
  p_report p_steer c_start p_end
  p_report p_steer c_start p_pause
  p_report p_steer c_start p_recovery
  p_report p_steer c_start p_report
  p_report p_steer c_start p_resume
  p_report p_steer c_start p_steer
  p_report p_steer c_start stop_c
  p_report p_steer c_start stop_room
  p_report p_steer p_end
  p_report p_steer p_pause c_pause
  p_report p_steer p_pause c_start
  p_report p_steer p_pause p_end
  p_report p_steer p_pause p_pause
  p_report p_steer p_pause p_recovery
  p_report p_steer p_pause p_report
  p_report p_steer p_pause p_resume
  p_report p_steer p_pause p_steer
  p_report p_steer p_pause stop_c
  p_report p_steer p_pause stop_room
  p_report p_steer p_recovery c_pause
  p_report p_steer p_recovery c_start
  p_report p_steer p_recovery p_end
  p_report p_steer p_recovery p_pause
  p_report p_steer p_recovery p_recovery
  p_report p_steer p_recovery p_report
  p_report p_steer p_recovery p_resume
  p_report p_steer p_recovery p_steer
  p_report p_steer p_recovery stop_c
  p_report p_steer p_recovery stop_room
  p_report p_steer p_report
  p_report p_steer p_resume
  p_report p_steer p_steer
  p_report p_steer stop_c
  p_report p_steer stop_room
  p_report stop_c
  p_report stop_room
  p_end c_pause
  p_end c_start c_pause c_pause
  p_end c_start c_pause c_start
  p_end c_start c_pause p_end
  p_end c_start c_pause p_pause
  p_end c_start c_pause p_recovery
  p_end c_start c_pause p_report
  p_end c_start c_pause p_resume
  p_end c_start c_pause p_steer
  p_end c_start c_pause stop_c
  p_end c_start c_pause stop_room
  p_end c_start c_start c_pause
  p_end c_start c_start c_start
  p_end c_start c_start p_end
  p_end c_start c_start p_pause
  p_end c_start c_start p_recovery
  p_end c_start c_start p_report
  p_end c_start c_start p_resume
  p_end c_start c_start p_steer
  p_end c_start c_start stop_c
  p_end c_start c_start stop_room
  p_end c_start p_end
  p_end c_start p_pause
  p_end c_start p_recovery
  p_end c_start p_report
  p_end c_start p_resume
  p_end c_start p_steer
  p_end c_start stop_c
  p_end c_start stop_room c_pause
  p_end c_start stop_room c_start
  p_end c_start stop_room p_end
  p_end c_start stop_room p_pause
  p_end c_start stop_room p_recovery
  p_end c_start stop_room p_report
  p_end c_start stop_room p_resume
  p_end c_start stop_room p_steer
  p_end c_start stop_room stop_c
  p_end c_start stop_room stop_room
  p_end p_end
  p_end p_pause
  p_end p_recovery
  p_end p_report
  p_end p_resume
  p_end p_steer
  p_end stop_c
  p_end stop_room
  p_recovery c_pause
  p_recovery c_start c_pause c_pause
  p_recovery c_start c_pause c_start
  p_recovery c_start c_pause p_end
  p_recovery c_start c_pause p_pause
  p_recovery c_start c_pause p_recovery
  p_recovery c_start c_pause p_report
  p_recovery c_start c_pause p_resume
  p_recovery c_start c_pause p_steer
  p_recovery c_start c_pause stop_c
  p_recovery c_start c_pause stop_room
  p_recovery c_start c_start c_pause
  p_recovery c_start c_start c_start
  p_recovery c_start c_start p_end
  p_recovery c_start c_start p_pause
  p_recovery c_start c_start p_recovery
  p_recovery c_start c_start p_report
  p_recovery c_start c_start p_resume
  p_recovery c_start c_start p_steer
  p_recovery c_start c_start stop_c
  p_recovery c_start c_start stop_room
  p_recovery c_start p_end c_pause
  p_recovery c_start p_end c_start
  p_recovery c_start p_end p_end
  p_recovery c_start p_end p_pause
  p_recovery c_start p_end p_recovery
  p_recovery c_start p_end p_report
  p_recovery c_start p_end p_resume
  p_recovery c_start p_end p_steer
  p_recovery c_start p_end stop_c
  p_recovery c_start p_end stop_room
  p_recovery c_start p_pause
  p_recovery c_start p_recovery
  p_recovery c_start p_report
  p_recovery c_start p_resume
  p_recovery c_start p_steer c_pause
  p_recovery c_start p_steer c_start
  p_recovery c_start p_steer p_end
  p_recovery c_start p_steer p_pause
  p_recovery c_start p_steer p_recovery
  p_recovery c_start p_steer p_report
  p_recovery c_start p_steer p_resume
  p_recovery c_start p_steer p_steer
  p_recovery c_start p_steer stop_c
  p_recovery c_start p_steer stop_room
  p_recovery c_start stop_c c_pause
  p_recovery c_start stop_c c_start
  p_recovery c_start stop_c p_end
  p_recovery c_start stop_c p_pause
  p_recovery c_start stop_c p_recovery
  p_recovery c_start stop_c p_report
  p_recovery c_start stop_c p_resume
  p_recovery c_start stop_c p_steer
  p_recovery c_start stop_c stop_c
  p_recovery c_start stop_c stop_room
  p_recovery c_start stop_room c_pause
  p_recovery c_start stop_room c_start
  p_recovery c_start stop_room p_end
  p_recovery c_start stop_room p_pause
  p_recovery c_start stop_room p_recovery
  p_recovery c_start stop_room p_report
  p_recovery c_start stop_room p_resume
  p_recovery c_start stop_room p_steer
  p_recovery c_start stop_room stop_c
  p_recovery c_start stop_room stop_room
  p_recovery p_end c_pause
  p_recovery p_end c_start c_pause
  p_recovery p_end c_start c_start
  p_recovery p_end c_start p_end
  p_recovery p_end c_start p_pause
  p_recovery p_end c_start p_recovery
  p_recovery p_end c_start p_report
  p_recovery p_end c_start p_resume
  p_recovery p_end c_start p_steer
  p_recovery p_end c_start stop_c
  p_recovery p_end c_start stop_room
  p_recovery p_end p_end
  p_recovery p_end p_pause
  p_recovery p_end p_recovery
  p_recovery p_end p_report
  p_recovery p_end p_resume
  p_recovery p_end p_steer
  p_recovery p_end stop_c
  p_recovery p_end stop_room
  p_recovery p_pause
  p_recovery p_recovery
  p_recovery p_report
  p_recovery p_resume c_pause
  p_recovery p_resume c_start c_pause
  p_recovery p_resume c_start c_start
  p_recovery p_resume c_start p_end
  p_recovery p_resume c_start p_pause
  p_recovery p_resume c_start p_recovery
  p_recovery p_resume c_start p_report
  p_recovery p_resume c_start p_resume
  p_recovery p_resume c_start p_steer
  p_recovery p_resume c_start stop_c
  p_recovery p_resume c_start stop_room
  p_recovery p_resume p_end
  p_recovery p_resume p_pause
  p_recovery p_resume p_recovery c_pause
  p_recovery p_resume p_recovery c_start
  p_recovery p_resume p_recovery p_end
  p_recovery p_resume p_recovery p_pause
  p_recovery p_resume p_recovery p_recovery
  p_recovery p_resume p_recovery p_report
  p_recovery p_resume p_recovery p_resume
  p_recovery p_resume p_recovery p_steer
  p_recovery p_resume p_recovery stop_c
  p_recovery p_resume p_recovery stop_room
  p_recovery p_resume p_report c_pause
  p_recovery p_resume p_report c_start
  p_recovery p_resume p_report p_end
  p_recovery p_resume p_report p_pause
  p_recovery p_resume p_report p_recovery
  p_recovery p_resume p_report p_report
  p_recovery p_resume p_report p_resume
  p_recovery p_resume p_report p_steer
  p_recovery p_resume p_report stop_c
  p_recovery p_resume p_report stop_room
  p_recovery p_resume p_resume
  p_recovery p_resume p_steer c_pause
  p_recovery p_resume p_steer c_start
  p_recovery p_resume p_steer p_end
  p_recovery p_resume p_steer p_pause
  p_recovery p_resume p_steer p_recovery
  p_recovery p_resume p_steer p_report
  p_recovery p_resume p_steer p_resume
  p_recovery p_resume p_steer p_steer
  p_recovery p_resume p_steer stop_c
  p_recovery p_resume p_steer stop_room
  p_recovery p_resume stop_c
  p_recovery p_resume stop_room
  p_recovery p_steer c_pause
  p_recovery p_steer c_start
  p_recovery p_steer p_end c_pause
  p_recovery p_steer p_end c_start
  p_recovery p_steer p_end p_end
  p_recovery p_steer p_end p_pause
  p_recovery p_steer p_end p_recovery
  p_recovery p_steer p_end p_report
  p_recovery p_steer p_end p_resume
  p_recovery p_steer p_end p_steer
  p_recovery p_steer p_end stop_c
  p_recovery p_steer p_end stop_room
  p_recovery p_steer p_pause
  p_recovery p_steer p_recovery
  p_recovery p_steer p_report
  p_recovery p_steer p_resume
  p_recovery p_steer p_steer
  p_recovery p_steer stop_c
  p_recovery p_steer stop_room c_pause
  p_recovery p_steer stop_room c_start
  p_recovery p_steer stop_room p_end
  p_recovery p_steer stop_room p_pause
  p_recovery p_steer stop_room p_recovery
  p_recovery p_steer stop_room p_report
  p_recovery p_steer stop_room p_resume
  p_recovery p_steer stop_room p_steer
  p_recovery p_steer stop_room stop_c
  p_recovery p_steer stop_room stop_room
  p_recovery stop_c
  p_recovery stop_room c_pause
  p_recovery stop_room c_start c_pause
  p_recovery stop_room c_start c_start
  p_recovery stop_room c_start p_end
  p_recovery stop_room c_start p_pause
  p_recovery stop_room c_start p_recovery
  p_recovery stop_room c_start p_report
  p_recovery stop_room c_start p_resume
  p_recovery stop_room c_start p_steer
  p_recovery stop_room c_start stop_c
  p_recovery stop_room c_start stop_room
  p_recovery stop_room p_end
  p_recovery stop_room p_pause
  p_recovery stop_room p_recovery
  p_recovery stop_room p_report
  p_recovery stop_room p_resume
  p_recovery stop_room p_steer
  p_recovery stop_room stop_c
  p_recovery stop_room stop_room
  c_start c_pause c_pause
  c_start c_pause c_start
  c_start c_pause p_end
  c_start c_pause p_pause
  c_start c_pause p_recovery
  c_start c_pause p_report
  c_start c_pause p_resume
  c_start c_pause p_steer
  c_start c_pause stop_c
  c_start c_pause stop_room
  c_start c_start c_pause c_pause
  c_start c_start c_pause c_start
  c_start c_start c_pause p_end
  c_start c_start c_pause p_pause
  c_start c_start c_pause p_recovery
  c_start c_start c_pause p_report
  c_start c_start c_pause p_resume
  c_start c_start c_pause p_steer
  c_start c_start c_pause stop_c
  c_start c_start c_pause stop_room
  c_start c_start c_start c_pause
  c_start c_start c_start c_start
  c_start c_start c_start p_end
  c_start c_start c_start p_pause
  c_start c_start c_start p_recovery
  c_start c_start c_start p_report
  c_start c_start c_start p_resume
  c_start c_start c_start p_steer
  c_start c_start c_start stop_c
  c_start c_start c_start stop_room
  c_start c_start p_end c_pause
  c_start c_start p_end c_start
  c_start c_start p_end p_end
  c_start c_start p_end p_pause
  c_start c_start p_end p_recovery
  c_start c_start p_end p_report
  c_start c_start p_end p_resume
  c_start c_start p_end p_steer
  c_start c_start p_end stop_c
  c_start c_start p_end stop_room
  c_start c_start p_pause c_pause
  c_start c_start p_pause c_start
  c_start c_start p_pause p_end
  c_start c_start p_pause p_pause
  c_start c_start p_pause p_recovery
  c_start c_start p_pause p_report
  c_start c_start p_pause p_resume
  c_start c_start p_pause p_steer
  c_start c_start p_pause stop_c
  c_start c_start p_pause stop_room
  c_start c_start p_recovery c_pause
  c_start c_start p_recovery c_start
  c_start c_start p_recovery p_end
  c_start c_start p_recovery p_pause
  c_start c_start p_recovery p_recovery
  c_start c_start p_recovery p_report
  c_start c_start p_recovery p_resume
  c_start c_start p_recovery p_steer
  c_start c_start p_recovery stop_c
  c_start c_start p_recovery stop_room
  c_start c_start p_report c_pause
  c_start c_start p_report c_start
  c_start c_start p_report p_end
  c_start c_start p_report p_pause
  c_start c_start p_report p_recovery
  c_start c_start p_report p_report
  c_start c_start p_report p_resume
  c_start c_start p_report p_steer
  c_start c_start p_report stop_c
  c_start c_start p_report stop_room
  c_start c_start p_resume
  c_start c_start p_steer c_pause
  c_start c_start p_steer c_start
  c_start c_start p_steer p_end
  c_start c_start p_steer p_pause
  c_start c_start p_steer p_recovery
  c_start c_start p_steer p_report
  c_start c_start p_steer p_resume
  c_start c_start p_steer p_steer
  c_start c_start p_steer stop_c
  c_start c_start p_steer stop_room
  c_start c_start stop_c c_pause
  c_start c_start stop_c c_start
  c_start c_start stop_c p_end
  c_start c_start stop_c p_pause
  c_start c_start stop_c p_recovery
  c_start c_start stop_c p_report
  c_start c_start stop_c p_resume
  c_start c_start stop_c p_steer
  c_start c_start stop_c stop_c
  c_start c_start stop_c stop_room
  c_start c_start stop_room c_pause
  c_start c_start stop_room c_start
  c_start c_start stop_room p_end
  c_start c_start stop_room p_pause
  c_start c_start stop_room p_recovery
  c_start c_start stop_room p_report
  c_start c_start stop_room p_resume
  c_start c_start stop_room p_steer
  c_start c_start stop_room stop_c
  c_start c_start stop_room stop_room
  c_start p_end c_pause c_pause
  c_start p_end c_pause c_start
  c_start p_end c_pause p_end
  c_start p_end c_pause p_pause
  c_start p_end c_pause p_recovery
  c_start p_end c_pause p_report
  c_start p_end c_pause p_resume
  c_start p_end c_pause p_steer
  c_start p_end c_pause stop_c
  c_start p_end c_pause stop_room
  c_start p_end c_start c_pause
  c_start p_end c_start c_start
  c_start p_end c_start p_end
  c_start p_end c_start p_pause
  c_start p_end c_start p_recovery
  c_start p_end c_start p_report
  c_start p_end c_start p_resume
  c_start p_end c_start p_steer
  c_start p_end c_start stop_c
  c_start p_end c_start stop_room
  c_start p_end p_end
  c_start p_end p_pause
  c_start p_end p_recovery
  c_start p_end p_report
  c_start p_end p_resume
  c_start p_end p_steer
  c_start p_end stop_c
  c_start p_end stop_room c_pause
  c_start p_end stop_room c_start
  c_start p_end stop_room p_end
  c_start p_end stop_room p_pause
  c_start p_end stop_room p_recovery
  c_start p_end stop_room p_report
  c_start p_end stop_room p_resume
  c_start p_end stop_room p_steer
  c_start p_end stop_room stop_c
  c_start p_end stop_room stop_room
  c_start p_pause c_pause c_pause
  c_start p_pause c_pause c_start
  c_start p_pause c_pause p_end
  c_start p_pause c_pause p_pause
  c_start p_pause c_pause p_recovery
  c_start p_pause c_pause p_report
  c_start p_pause c_pause p_resume
  c_start p_pause c_pause p_steer
  c_start p_pause c_pause stop_c
  c_start p_pause c_pause stop_room
  c_start p_pause c_start
  c_start p_pause p_end c_pause
  c_start p_pause p_end c_start
  c_start p_pause p_end p_end
  c_start p_pause p_end p_pause
  c_start p_pause p_end p_recovery
  c_start p_pause p_end p_report
  c_start p_pause p_end p_resume
  c_start p_pause p_end p_steer
  c_start p_pause p_end stop_c
  c_start p_pause p_end stop_room
  c_start p_pause p_pause
  c_start p_pause p_recovery
  c_start p_pause p_report
  c_start p_pause p_resume c_pause
  c_start p_pause p_resume c_start
  c_start p_pause p_resume p_end
  c_start p_pause p_resume p_pause
  c_start p_pause p_resume p_recovery
  c_start p_pause p_resume p_report
  c_start p_pause p_resume p_resume
  c_start p_pause p_resume p_steer
  c_start p_pause p_resume stop_c
  c_start p_pause p_resume stop_room
  c_start p_pause p_steer
  c_start p_pause stop_c c_pause
  c_start p_pause stop_c c_start
  c_start p_pause stop_c p_end
  c_start p_pause stop_c p_pause
  c_start p_pause stop_c p_recovery
  c_start p_pause stop_c p_report
  c_start p_pause stop_c p_resume
  c_start p_pause stop_c p_steer
  c_start p_pause stop_c stop_c
  c_start p_pause stop_c stop_room
  c_start p_pause stop_room c_pause
  c_start p_pause stop_room c_start
  c_start p_pause stop_room p_end
  c_start p_pause stop_room p_pause
  c_start p_pause stop_room p_recovery
  c_start p_pause stop_room p_report
  c_start p_pause stop_room p_resume
  c_start p_pause stop_room p_steer
  c_start p_pause stop_room stop_c
  c_start p_pause stop_room stop_room
  c_start p_recovery c_pause c_pause
  c_start p_recovery c_pause c_start
  c_start p_recovery c_pause p_end
  c_start p_recovery c_pause p_pause
  c_start p_recovery c_pause p_recovery
  c_start p_recovery c_pause p_report
  c_start p_recovery c_pause p_resume
  c_start p_recovery c_pause p_steer
  c_start p_recovery c_pause stop_c
  c_start p_recovery c_pause stop_room
  c_start p_recovery c_start
  c_start p_recovery p_end c_pause
  c_start p_recovery p_end c_start
  c_start p_recovery p_end p_end
  c_start p_recovery p_end p_pause
  c_start p_recovery p_end p_recovery
  c_start p_recovery p_end p_report
  c_start p_recovery p_end p_resume
  c_start p_recovery p_end p_steer
  c_start p_recovery p_end stop_c
  c_start p_recovery p_end stop_room
  c_start p_recovery p_pause
  c_start p_recovery p_recovery
  c_start p_recovery p_report
  c_start p_recovery p_resume c_pause
  c_start p_recovery p_resume c_start
  c_start p_recovery p_resume p_end
  c_start p_recovery p_resume p_pause
  c_start p_recovery p_resume p_recovery
  c_start p_recovery p_resume p_report
  c_start p_recovery p_resume p_resume
  c_start p_recovery p_resume p_steer
  c_start p_recovery p_resume stop_c
  c_start p_recovery p_resume stop_room
  c_start p_recovery p_steer
  c_start p_recovery stop_c c_pause
  c_start p_recovery stop_c c_start
  c_start p_recovery stop_c p_end
  c_start p_recovery stop_c p_pause
  c_start p_recovery stop_c p_recovery
  c_start p_recovery stop_c p_report
  c_start p_recovery stop_c p_resume
  c_start p_recovery stop_c p_steer
  c_start p_recovery stop_c stop_c
  c_start p_recovery stop_c stop_room
  c_start p_recovery stop_room c_pause
  c_start p_recovery stop_room c_start
  c_start p_recovery stop_room p_end
  c_start p_recovery stop_room p_pause
  c_start p_recovery stop_room p_recovery
  c_start p_recovery stop_room p_report
  c_start p_recovery stop_room p_resume
  c_start p_recovery stop_room p_steer
  c_start p_recovery stop_room stop_c
  c_start p_recovery stop_room stop_room
  c_start p_report c_pause c_pause
  c_start p_report c_pause c_start
  c_start p_report c_pause p_end
  c_start p_report c_pause p_pause
  c_start p_report c_pause p_recovery
  c_start p_report c_pause p_report
  c_start p_report c_pause p_resume
  c_start p_report c_pause p_steer
  c_start p_report c_pause stop_c
  c_start p_report c_pause stop_room
  c_start p_report c_start c_pause
  c_start p_report c_start c_start
  c_start p_report c_start p_end
  c_start p_report c_start p_pause
  c_start p_report c_start p_recovery
  c_start p_report c_start p_report
  c_start p_report c_start p_resume
  c_start p_report c_start p_steer
  c_start p_report c_start stop_c
  c_start p_report c_start stop_room
  c_start p_report p_end c_pause
  c_start p_report p_end c_start
  c_start p_report p_end p_end
  c_start p_report p_end p_pause
  c_start p_report p_end p_recovery
  c_start p_report p_end p_report
  c_start p_report p_end p_resume
  c_start p_report p_end p_steer
  c_start p_report p_end stop_c
  c_start p_report p_end stop_room
  c_start p_report p_pause c_pause
  c_start p_report p_pause c_start
  c_start p_report p_pause p_end
  c_start p_report p_pause p_pause
  c_start p_report p_pause p_recovery
  c_start p_report p_pause p_report
  c_start p_report p_pause p_resume
  c_start p_report p_pause p_steer
  c_start p_report p_pause stop_c
  c_start p_report p_pause stop_room
  c_start p_report p_recovery c_pause
  c_start p_report p_recovery c_start
  c_start p_report p_recovery p_end
  c_start p_report p_recovery p_pause
  c_start p_report p_recovery p_recovery
  c_start p_report p_recovery p_report
  c_start p_report p_recovery p_resume
  c_start p_report p_recovery p_steer
  c_start p_report p_recovery stop_c
  c_start p_report p_recovery stop_room
  c_start p_report p_report
  c_start p_report p_resume
  c_start p_report p_steer
  c_start p_report stop_c c_pause
  c_start p_report stop_c c_start
  c_start p_report stop_c p_end
  c_start p_report stop_c p_pause
  c_start p_report stop_c p_recovery
  c_start p_report stop_c p_report
  c_start p_report stop_c p_resume
  c_start p_report stop_c p_steer
  c_start p_report stop_c stop_c
  c_start p_report stop_c stop_room
  c_start p_report stop_room
  c_start p_resume
  c_start p_steer c_pause c_pause
  c_start p_steer c_pause c_start
  c_start p_steer c_pause p_end
  c_start p_steer c_pause p_pause
  c_start p_steer c_pause p_recovery
  c_start p_steer c_pause p_report
  c_start p_steer c_pause p_resume
  c_start p_steer c_pause p_steer
  c_start p_steer c_pause stop_c
  c_start p_steer c_pause stop_room
  c_start p_steer c_start c_pause
  c_start p_steer c_start c_start
  c_start p_steer c_start p_end
  c_start p_steer c_start p_pause
  c_start p_steer c_start p_recovery
  c_start p_steer c_start p_report
  c_start p_steer c_start p_resume
  c_start p_steer c_start p_steer
  c_start p_steer c_start stop_c
  c_start p_steer c_start stop_room
  c_start p_steer p_end c_pause
  c_start p_steer p_end c_start
  c_start p_steer p_end p_end
  c_start p_steer p_end p_pause
  c_start p_steer p_end p_recovery
  c_start p_steer p_end p_report
  c_start p_steer p_end p_resume
  c_start p_steer p_end p_steer
  c_start p_steer p_end stop_c
  c_start p_steer p_end stop_room
  c_start p_steer p_pause c_pause
  c_start p_steer p_pause c_start
  c_start p_steer p_pause p_end
  c_start p_steer p_pause p_pause
  c_start p_steer p_pause p_recovery
  c_start p_steer p_pause p_report
  c_start p_steer p_pause p_resume
  c_start p_steer p_pause p_steer
  c_start p_steer p_pause stop_c
  c_start p_steer p_pause stop_room
  c_start p_steer p_recovery c_pause
  c_start p_steer p_recovery c_start
  c_start p_steer p_recovery p_end
  c_start p_steer p_recovery p_pause
  c_start p_steer p_recovery p_recovery
  c_start p_steer p_recovery p_report
  c_start p_steer p_recovery p_resume
  c_start p_steer p_recovery p_steer
  c_start p_steer p_recovery stop_c
  c_start p_steer p_recovery stop_room
  c_start p_steer p_report c_pause
  c_start p_steer p_report c_start
  c_start p_steer p_report p_end
  c_start p_steer p_report p_pause
  c_start p_steer p_report p_recovery
  c_start p_steer p_report p_report
  c_start p_steer p_report p_resume
  c_start p_steer p_report p_steer
  c_start p_steer p_report stop_c
  c_start p_steer p_report stop_room
  c_start p_steer p_resume
  c_start p_steer p_steer
  c_start p_steer stop_c c_pause
  c_start p_steer stop_c c_start
  c_start p_steer stop_c p_end
  c_start p_steer stop_c p_pause
  c_start p_steer stop_c p_recovery
  c_start p_steer stop_c p_report
  c_start p_steer stop_c p_resume
  c_start p_steer stop_c p_steer
  c_start p_steer stop_c stop_c
  c_start p_steer stop_c stop_room
  c_start p_steer stop_room c_pause
  c_start p_steer stop_room c_start
  c_start p_steer stop_room p_end
  c_start p_steer stop_room p_pause
  c_start p_steer stop_room p_recovery
  c_start p_steer stop_room p_report
  c_start p_steer stop_room p_resume
  c_start p_steer stop_room p_steer
  c_start p_steer stop_room stop_c
  c_start p_steer stop_room stop_room
  c_start stop_c c_pause
  c_start stop_c c_start c_pause
  c_start stop_c c_start c_start
  c_start stop_c c_start p_end
  c_start stop_c c_start p_pause
  c_start stop_c c_start p_recovery
  c_start stop_c c_start p_report
  c_start stop_c c_start p_resume
  c_start stop_c c_start p_steer
  c_start stop_c c_start stop_c
  c_start stop_c c_start stop_room
  c_start stop_c p_end
  c_start stop_c p_pause c_pause
  c_start stop_c p_pause c_start
  c_start stop_c p_pause p_end
  c_start stop_c p_pause p_pause
  c_start stop_c p_pause p_recovery
  c_start stop_c p_pause p_report
  c_start stop_c p_pause p_resume
  c_start stop_c p_pause p_steer
  c_start stop_c p_pause stop_c
  c_start stop_c p_pause stop_room
  c_start stop_c p_recovery c_pause
  c_start stop_c p_recovery c_start
  c_start stop_c p_recovery p_end
  c_start stop_c p_recovery p_pause
  c_start stop_c p_recovery p_recovery
  c_start stop_c p_recovery p_report
  c_start stop_c p_recovery p_resume
  c_start stop_c p_recovery p_steer
  c_start stop_c p_recovery stop_c
  c_start stop_c p_recovery stop_room
  c_start stop_c p_report
  c_start stop_c p_resume
  c_start stop_c p_steer c_pause
  c_start stop_c p_steer c_start
  c_start stop_c p_steer p_end
  c_start stop_c p_steer p_pause
  c_start stop_c p_steer p_recovery
  c_start stop_c p_steer p_report
  c_start stop_c p_steer p_resume
  c_start stop_c p_steer p_steer
  c_start stop_c p_steer stop_c
  c_start stop_c p_steer stop_room
  c_start stop_c stop_c
  c_start stop_c stop_room
  c_start stop_room c_pause
  c_start stop_room c_start c_pause
  c_start stop_room c_start c_start
  c_start stop_room c_start p_end
  c_start stop_room c_start p_pause
  c_start stop_room c_start p_recovery
  c_start stop_room c_start p_report
  c_start stop_room c_start p_resume
  c_start stop_room c_start p_steer
  c_start stop_room c_start stop_c
  c_start stop_room c_start stop_room
  c_start stop_room p_end
  c_start stop_room p_pause
  c_start stop_room p_recovery
  c_start stop_room p_report
  c_start stop_room p_resume
  c_start stop_room p_steer
  c_start stop_room stop_c
  c_start stop_room stop_room
  c_pause
  stop_room c_pause
  stop_room c_start c_pause c_pause
  stop_room c_start c_pause c_start
  stop_room c_start c_pause p_end
  stop_room c_start c_pause p_pause
  stop_room c_start c_pause p_recovery
  stop_room c_start c_pause p_report
  stop_room c_start c_pause p_resume
  stop_room c_start c_pause p_steer
  stop_room c_start c_pause stop_c
  stop_room c_start c_pause stop_room
  stop_room c_start c_start c_pause
  stop_room c_start c_start c_start
  stop_room c_start c_start p_end
  stop_room c_start c_start p_pause
  stop_room c_start c_start p_recovery
  stop_room c_start c_start p_report
  stop_room c_start c_start p_resume
  stop_room c_start c_start p_steer
  stop_room c_start c_start stop_c
  stop_room c_start c_start stop_room
  stop_room c_start p_end
  stop_room c_start p_pause
  stop_room c_start p_recovery
  stop_room c_start p_report
  stop_room c_start p_resume
  stop_room c_start p_steer
  stop_room c_start stop_c
  stop_room c_start stop_room c_pause
  stop_room c_start stop_room c_start
  stop_room c_start stop_room p_end
  stop_room c_start stop_room p_pause
  stop_room c_start stop_room p_recovery
  stop_room c_start stop_room p_report
  stop_room c_start stop_room p_resume
  stop_room c_start stop_room p_steer
  stop_room c_start stop_room stop_c
  stop_room c_start stop_room stop_room
  stop_room p_end
  stop_room p_pause
  stop_room p_recovery
  stop_room p_report
  stop_room p_resume
  stop_room p_steer
  stop_room stop_c
  stop_room stop_room
  stop_c
  """

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Arca.Test.Actor.athanor!()
    actor = Arca.Test.Actor.local()
    {:ok, daily} = Arca.Test.Days.thread(actor)
    {:ok, actor: actor, daily: daily}
  end

  describe "the minimum pair" do
    test "a crew member's pause hides neither P's report nor its second report's refusal",
         %{actor: a, daily: d} do
      run!(a, d, [:c_start, :c_pause, :p_report, :p_report])
    end

    test "the person's steer opens a window a second report is admitted in, and the stop " <>
           "keeps both",
         %{actor: a, daily: d} do
      run!(a, d, [:p_report, :p_steer, :p_report, :stop_room])
    end
  end

  describe "every order of four of P's pauses and resumes" do
    for order <-
          for(
            a <- [:p_pause, :p_resume],
            b <- [:p_pause, :p_resume],
            c <- [:p_pause, :p_resume],
            d <- [:p_pause, :p_resume],
            do: [a, b, c, d]
          ) do
      @order order
      test Enum.join(order, " "), %{actor: a, daily: d} do
        run!(a, d, @order)
      end
    end
  end

  for first <- @events do
    @first first
    test "the set's orders that begin with #{first}", %{actor: a, daily: d} do
      for order <- orders(@first), do: run!(a, d, order)
    end
  end

  # The set's orders that begin with `first`.
  defp orders(first) do
    for line <- String.split(@set, "\n", trim: true),
        order = Enum.map(String.split(line), &String.to_existing_atom/1),
        hd(order) == first,
        do: order
  end

  @doc false
  # Every order of one to `depth` events, the whole enumeration the set
  # was cut from: `every_order(4)` is its 11,110 orders.
  def every_order(depth), do: Enum.flat_map(1..depth, &tails/1)

  defp tails(0), do: [[]]
  defp tails(n), do: for(event <- @events, tail <- tails(n - 1), do: [event | tail])

  defp run!(a, d, order) do
    {w, p} = open!(a, d)

    model = %{
      turns: %{p.id => %{who: :p, status: "running", ending: nil, spoke: false}},
      p: p.id,
      requests: [],
      window: 0,
      reports: 0
    }

    order
    |> Enum.with_index()
    |> Enum.reduce(model, fn {event, i}, model ->
      done = Enum.take(order, i + 1)
      expected = admitted(model, event)
      at = position(a, w)
      {answer, written} = act!(a, w, model, event)

      assert admitted?(answer) == expected,
             "#{inspect(done)}: #{event} answered #{inspect(answer)}"

      if not expected,
        do:
          assert(refused(answer) == refusal(model, event), "#{inspect(done)}: #{inspect(answer)}")

      model = if expected, do: step(model, event, at, written, answer), else: model

      state = state(a, w)
      oracle = oracle(model)
      assert state == oracle, "#{inspect(done)}: read #{state}, the table says #{oracle}"

      if live?(model),
        do: refute(state == "stopped", "#{inspect(done)}: work can run and it reads Stopped")

      assert reported(a, w) == model.reports,
             "#{inspect(done)}: #{model.reports} reports and error endings, records differ"

      for {id, %{status: status, ending: ending}} <- model.turns do
        row = turn(a, %{id: id})
        assert {row.status, ended(row)} == {status, ending}, "#{inspect(done)}: #{id}"
      end

      model
    end)
  end

  # ---- the writes, as their writers send them ------------------------------

  # Each event's write, and the position of the row it wrote in the
  # workspace thread when it wrote one.
  defp act!(a, _w, model, :p_pause), do: {pause_running(a, p(a, model)), nil}

  defp act!(a, _w, model, :p_resume) do
    p = p(a, model)
    {TurnStorage.resume(a, p.id, grant(p)), nil}
  end

  defp act!(a, w, model, :p_steer) do
    answer =
      TurnStorage.accept_message(a, w.id, %{
        message: %{sent_by: "person", author: a.user_id, content: "go on"},
        steer_turn_id: model.p
      })

    {answer, position(a, w)}
  end

  defp act!(a, _w, model, :p_report), do: {report(a, p(a, model)), nil}

  defp act!(a, _w, model, :p_end),
    do: {finish(a, p(a, model), "failed", %{error: "the model could not be reached"}), nil}

  defp act!(a, _w, model, :p_recovery) do
    p = p(a, model)

    case p.status do
      "running" -> {recovered(a, p), nil}
      _not_running -> {TurnStorage.pause_recovered(a, p.id, grant(p)), nil}
    end
  end

  # Aqua's request delivered into C's thread, its turn started: the
  # start is refused while another turn of C's holds the thread, and the
  # request and its turn stay.
  defp act!(a, w, _model, :c_start) do
    {_request, c} = ask!(a, w)
    seq = position(a, w)
    {{start(a, c), c}, seq}
  end

  defp act!(a, _w, model, :c_pause) do
    case Enum.find(crew(model), fn {_id, turn} -> turn.status == "running" end) ||
           List.last(crew(model)) do
      {id, _turn} -> {pause_running(a, turn(a, %{id: id})), nil}
      nil -> {:none, nil}
    end
  end

  defp act!(a, w, _model, :stop_room), do: {stop(a, w.id), nil}

  defp act!(a, w, _model, :stop_c) do
    case Arca.ThreadStorage.children(a, w.id) do
      [%{id: thread_id}] -> {stop(a, thread_id), nil}
      [] -> {:none, nil}
    end
  end

  # A pause asked of a running turn, its call dispatched first; any other
  # turn refuses it before anything is written.
  defp pause_running(a, %{status: "running"} = turn), do: pause(a, turn)

  defp pause_running(a, turn) do
    TurnStorage.pause_uncertain(
      a,
      turn.id,
      Map.merge(grant(turn), %{step_id: "none", generation: 0})
    )
  end

  defp p(a, model), do: turn(a, %{id: model.p})

  # ---- the model -----------------------------------------------------------

  # Whether the model admits `event`.
  defp admitted(model, event) do
    p = model.turns[model.p]

    case event do
      :p_pause ->
        p.status == "running"

      :p_resume ->
        p.status == "paused"

      :p_steer ->
        p.status in ~w(accepted running paused)

      :p_report ->
        p.status == "running" and not reported?(model, p)

      :p_end ->
        p.status in ~w(accepted running paused)

      :p_recovery ->
        p.status == "running"

      :c_start ->
        true

      :c_pause ->
        Enum.any?(crew(model), fn {_id, turn} -> turn.status == "running" end)

      :stop_room ->
        open?(model) or Enum.any?(model.requests, &(&1.status == "pending"))

      :stop_c ->
        Enum.any?(crew(model), fn {_id, turn} -> turn.status in ~w(accepted running paused) end)
    end
  end

  # The reason the model refuses `event` with, as each writer's contract
  # states it. P's report: a running P already reported inside the
  # window, a paused one is not running, an ended one is not open. A
  # pause names the step of its call, which no turn that is not running
  # holds, open or over; a resume asks for a paused
  # turn; a recovery's set-down for a running one, open or over; a
  # steer for an open turn; an end for a turn not yet over. A stop with
  # nothing open answers that it stopped nothing; a crew event with no
  # crew turn writes nothing.
  defp refusal(model, event) do
    p = model.turns[model.p]

    case event do
      :p_report ->
        case p.status do
          "running" -> {:error, :reported}
          "paused" -> {:error, :not_running}
          _ended -> {:error, :not_open}
        end

      :p_pause ->
        {:error, :step_not_found}

      :p_resume ->
        {:error, :not_paused}

      :p_steer ->
        {:error, :turn_over}

      :p_end ->
        {:error, :already_finished}

      :p_recovery ->
        {:error, :not_running}

      :c_pause ->
        if crew(model) == [], do: :none, else: {:error, :step_not_found}

      :stop_room ->
        :stopped_nothing

      :stop_c ->
        if crew(model) == [], do: :none, else: :stopped_nothing
    end
  end

  # A refusal as the model names it: a stop that stopped nothing, or the
  # answer itself.
  defp refused({:ok, %{cancelled: []}}), do: :stopped_nothing
  defp refused(answer), do: answer

  defp admitted?({:ok, %{cancelled: []}}), do: false
  defp admitted?({:ok, _}), do: true
  defp admitted?({{:ok, _}, _c}), do: true
  defp admitted?({{:error, _}, _c}), do: true
  defp admitted?(_refused), do: false

  # The model after an admitted `event`, which recorded its endings at `at`.
  # A pause, the loop's or a recovery's, leaves P's own line of why it
  # stopped (its `turn_aborted` row), which says its end from then on.
  defp step(model, :p_pause, _at, _row, _answer), do: put_p(model, status: "paused", spoke: true)
  defp step(model, :p_resume, _at, _row, _answer), do: put_p(model, status: "running")
  defp step(model, :p_steer, _at, row, _answer), do: %{model | window: row}

  defp step(model, :p_recovery, _at, _row, _answer),
    do: put_p(model, status: "paused", spoke: true)

  defp step(model, :p_report, at, _row, _answer),
    do: %{put_p(model, ending: {"done", at}) | reports: model.reports + 1}

  # P's end records an error unless P reported inside the window, with a
  # report row unless P left a line of its own saying why it stopped.
  defp step(model, :p_end, at, _row, _answer) do
    p = model.turns[model.p]

    cond do
      reported?(model, p) ->
        put_p(model, status: "failed")

      p.spoke ->
        put_p(model, status: "failed", ending: {"error", at})

      true ->
        %{put_p(model, status: "failed", ending: {"error", at}) | reports: model.reports + 1}
    end
  end

  # The request lands pending; its turn starts unless another turn of C's
  # holds the thread.
  defp step(model, :c_start, _at, row, {started, c}) do
    status = if match?({:ok, _}, started), do: "running", else: "accepted"

    %{
      model
      | turns: Map.put(model.turns, c.id, %{who: :c, status: status, ending: nil}),
        requests: model.requests ++ [%{turn: c.id, status: "pending", seq: row}]
    }
  end

  defp step(model, :c_pause, _at, _row, _answer) do
    {id, turn} = Enum.find(crew(model), fn {_id, turn} -> turn.status == "running" end)
    %{model | turns: Map.put(model.turns, id, %{turn | status: "paused"})}
  end

  # Every open turn is stopped, and every request still waiting expired.
  defp step(model, :stop_room, at, _row, _answer) do
    %{
      model
      | turns: Map.new(model.turns, fn {id, turn} -> {id, stopped(turn, at)} end),
        requests: Enum.map(model.requests, &expired/1)
    }
  end

  # C's open turns are stopped, and the requests they answer expired.
  defp step(model, :stop_c, at, _row, _answer) do
    open = for {id, %{who: :c} = turn} <- model.turns, open?(turn), into: MapSet.new(), do: id

    %{
      model
      | turns:
          Map.new(model.turns, fn {id, turn} ->
            {id, if(MapSet.member?(open, id), do: stopped(turn, at), else: turn)}
          end),
        requests:
          Enum.map(model.requests, fn request ->
            if MapSet.member?(open, request.turn), do: expired(request), else: request
          end)
    }
  end

  defp stopped(turn, at) do
    if open?(turn), do: %{turn | status: "cancelled", ending: {"stopped", at}}, else: turn
  end

  defp expired(%{status: "pending"} = request), do: %{request | status: "expired"}
  defp expired(request), do: request

  defp put_p(model, sets),
    do: %{model | turns: Map.update!(model.turns, model.p, &Map.merge(&1, Map.new(sets)))}

  defp crew(model), do: Enum.sort(for {id, %{who: :c} = turn} <- model.turns, do: {id, turn})

  defp open?(%{turns: turns}), do: Enum.any?(turns, fn {_id, turn} -> open?(turn) end)
  defp open?(%{status: status}), do: status in ~w(accepted running paused)

  defp reported?(model, %{ending: {"done", at}}), do: at >= model.window
  defp reported?(_model, _turn), do: false

  # ---- the table, from the plan --------------------------------------------

  # 1 is a card, which no event here writes. 2: work that can run reads
  # Working; 3: a paused turn reads Stopped, whatever waits behind it; 4:
  # the newest ending inside the window, where at one position P's own
  # ending decides and C's endings tie error, then stopped, then done; 5:
  # Working when nothing ended it.
  defp oracle(model) do
    cond do
      live?(model) -> "open"
      paused_c?(model) or paused_p?(model) -> "stopped"
      ending = newest(model) -> ending
      true -> "open"
    end
  end

  # P is the workspace thread's one turn, C's turns share one thread, and
  # every request is C's.
  defp live?(model) do
    p = model.turns[model.p]
    c_paused = paused_c?(model)

    (p.status == "running" and not reported?(model, p)) or
      Enum.any?(crew(model), fn
        {_id, %{status: "running"}} -> true
        {_id, %{status: "accepted"}} -> not c_paused
        _other -> false
      end) or
      Enum.any?(model.requests, &(&1.status == "pending" and not c_paused))
  end

  defp paused_c?(model), do: Enum.any?(crew(model), fn {_id, turn} -> turn.status == "paused" end)
  defp paused_p?(model), do: model.turns[model.p].status == "paused"

  defp newest(model) do
    endings =
      for(
        %{who: who, ending: {ending, at}} <- Map.values(model.turns),
        at >= model.window,
        do: {at, if(who == :p, do: 1, else: 0), ending}
      ) ++
        for %{status: "expired", seq: seq} <- model.requests,
            seq >= model.window,
            do: {seq, 0, "stopped"}

    case Enum.max_by(endings, fn {at, own, ending} -> {at, own, rank(ending)} end, fn -> nil end) do
      {_at, _own, ending} -> ending
      nil -> nil
    end
  end

  defp rank("error"), do: 3
  defp rank("stopped"), do: 2
  defp rank("done"), do: 1

  # ---- facts from the store ------------------------------------------------

  defp ended(%{ended_as: nil}), do: nil
  defp ended(%{ended_as: ending, ended_seq: at}), do: {ending, at}

  # The workspace thread's `workspace_report` records, read by the
  # thread's own key, never the athanor's whole outbox.
  defp reported(a, w) do
    Arca.Repo.one(
      from(m in Arca.Schemas.Message,
        where: m.athanor_id == ^a.athanor_id and m.thread_id == ^w.id and m.kind == "report",
        select: count()
      )
    )
  end

  # The workspace thread's highest `seq`, its report rows aside.
  defp position(a, w) do
    Arca.Repo.one(
      from(m in Arca.Schemas.Message,
        where: m.athanor_id == ^a.athanor_id and m.thread_id == ^w.id and m.kind != "report",
        select: coalesce(max(m.seq), 0)
      )
    )
  end
end
