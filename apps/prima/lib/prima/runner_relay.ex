# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.RunnerRelay do
  @moduledoc """
  The relay between a runner and its worker service: the one path a runner
  in a network namespace of its own has to CYFR's host API and to the
  addresses CYFR pins for its guests. The keeper gives every spawn of an
  isolated pool this channel as a socketpair on its file descriptor 4,
  beside `Prima.RunnerControl` on file descriptor 3, and carries it over
  the attach connection as the relay stream (`Prima.KeeperProtocol`), so
  control lines and relay frames never share a stream. The keeper sends
  nothing on that stream until the service has opened it, and the service
  opens it with a zero-length frame before it reads a runner's first call.
  `tests/fixtures/runner_relay.json` holds the vectors every encoder and
  decoder of it reproduces.

  ## Frames

  A frame is a 4-byte big-endian length and that many bytes of one JSON
  object, at most `max_frame_bytes/0`. Every frame carries `v` (1),
  `attempt` (the attempt it acts for), `seq` (its place among the frames
  its sender sent on this channel, from 0 in each direction) and `kind`,
  then the kind's members, always all of them, in this order:

  Runner to service:

    * `host_call` — `op` (a `Prima.HostAPI` callback a runner makes),
      `header` (the call's signed header, `Prima.WorkerWire.auth_header/0`'s
      value: printable ASCII, spaces included, at most
      `Prima.WorkerAuth.max_host_call_header_bytes/0`) and `body` (the
      sealed call). The runner signs and seals it under the attempt's keys;
      the service, holding the same keys, verifies the header names the
      frame's attempt, its runner, its boot and its member
      (`Prima.WorkerAuth.verify_host_call_header_under/3`), posts it
      unchanged to the member the attempt's assignment names and answers
      it once.
    * `fetch` — one of two shapes, told apart by the member it names:
      * a pinned fetch: `pin` (the id of a pin, `Prima.PinnedTarget`),
        `method`, `path` (the path and query, from `/`), `headers` and
        `body`. The service connects to the pin's address itself, and
        refuses a pin it did not see CYFR grant to the frame's attempt in
        an `egress_pin` answer it relayed: the runner names a pin, never
        an address.
      * an attached fetch: `call_id` (the runner's name for it,
        `Prima.AttachedRequest.valid_call_id?/1`), `ask_no` (its number,
        a guarded call's, `Prima.HostAPI.valid_ask_no?/1`), `connection`
        (the need it is made on), `purpose` (`fetch` or `stream`), `method`, `url`
        (the guest's absolute `http` or `https` URL), `headers` and
        `body`. It asks for no pin: the service posts it to CYFR as an
        `attached_fetch` host call (`Prima.AttachedRequest`, member for
        member, its body sent as base64 when not empty) and relays the
        answer.
      A pinned fetch carries none of `call_id`, `ask_no`, `connection`,
      `purpose` and `url`, an attached fetch neither `pin` nor `path`, and a fetch
      naming both a pin and a connection, or neither, is refused.
    * `credit` — `re` (the `fetch` it is for) and `bytes`: how many more
      bytes of that fetch's answer body the runner will take.

  Service to runner:

    * `host_answer` — `re` (the `host_call` it answers), `status` (CYFR's
      HTTP status, or null when no answer reached the service: a transport
      failure, a timeout or an answer past the bound) and `body`.
    * `fetch_chunk` — `re` (the `fetch`), `status` and `headers` (the
      answer's, on the first chunk of a fetch and null on every later one)
      and `body`, the next bytes of the answer body.
    * `fetch_end` — `re` (the `fetch`) and `error`: null for an answer
      delivered whole, else a code saying why the fetch ended early. It
      may come before any chunk.
    * `attached_frame` — `re` (an attached `fetch`) and `frame`: one of
      the answer's frames as CYFR sealed it, its kind byte and sealed
      value (`Prima.WorkerAuth.seal_frame/7`) without the length prefix,
      in standard base64. The service relays it unopened; the runner
      opens it for the fetch's `call_id` (`Prima.WorkerAuth.read_frame/2`).
    * `attached_refusal` — `re` (an attached `fetch`), `header` (the
      `attached_fetch` call's signed header as posted) and `body` (CYFR's
      sealed answer as received): a refusal before the request was
      admitted. The runner verifies the header under the attempt's call
      key, opens the answer as that call's, and takes it only when it
      names the fetch's `call_id`; a refusal by the fetch's number
      (`asked`, `line_denied`, `Prima.HostAPI`'s "A guarded call's
      number") names its `ask_no` beside it. It comes before any
      `attached_frame`, and none follows it.

  Either side:

    * `close` — `reason`, a code (`close_code/1`); the sender closes the
      channel after it.

  ## Codes

  A `fetch_end`'s `error` and a `close`'s `reason` are codes: a lowercase
  letter, then up to 63 lowercase letters, digits or `_`. Decoding holds a
  code to that form alone. The codes a worker service names, each with
  what it means, are `fetch_end_codes/0` and `close_codes/0`: a fetch's
  end names one of the first, or the transport's own name for a failure
  after the request was sent (`econnrefused`, say), which a runner reads
  as such; a channel closes with one of the second, and with no other.
  A fetch the service's own ask for its pin got none for ends with the
  code `pin_code/1` names for why.

  ## In flight

  A worker service carries at most `max_calls/0` host calls and
  `max_fetches/0` fetches of a runner unanswered at once, a fetch counted
  until its `fetch_end`, whether or not its runner still reads it, and
  closes the channel for the one past either (`too_many_calls`,
  `too_many_fetches`). A runner holds itself to both, refusing its guest
  rather than sending past them.

  A body travels in standard base64 with padding and is at most
  `max_body_bytes/0` decoded, `Prima.HostAPI.max_answer_bytes/0`.

  ## What a service holds

  A worker service counts what it holds for its runners in one count,
  and these are its figures for a frame it writes, one definition for
  every service that speaks this channel: a body of `bytes` in `frames`
  frames holds the bytes, their base64 and each frame's envelope of
  `envelope_bytes/0` (`held/2`); a fetch's piece is written in
  `fetch_chunk` frames of at most `chunk_bytes/0` body bytes
  (`piece_held/1`); CYFR's refusal of an attached fetch is one frame with
  its signed header beside it (`refusal_held/1`). `answer_room/0` is the
  largest of those, a refusal at the answer bound: the room a fetch's ask
  that waits on a runner or an upstream leaves free for the answers.

  ## Flow control

  The service sends a fetch's answer body only against credit the runner
  granted for that fetch: `initial_credit/0` when the fetch is sent, and
  each `credit` frame's `bytes` after. A `fetch_chunk` whose body is
  larger than the credit outstanding is never sent (`encode/2` answers
  `{:error, :credit_exceeded}`), and one received closes the channel. An
  attached fetch is charged in one unit too: each `attached_frame`'s
  decoded bytes, its kind byte and sealed value.

  ## The channel's state

  A channel (`t:t/0`) is one side's view: `new/2` opens it for the
  assigned attempt, and `admit/2` adds each attempt of the runner's
  subtree the channel then carries. `encode/2` numbers what a side sends
  and `decode/2` checks what it receives against the same state, so each
  side knows the calls still unanswered, the fetches still open and each
  fetch's credit.

  ## Decoding

  `decode/2` answers the complete frames at the head of a buffer and the
  bytes after them, or the first reason the channel closes, in this order:

    1. `:frame_too_large` — a length above `max_frame_bytes/0`, as soon as
       the length is in;
    2. `:malformed` — the frame is not one JSON object;
    3. `:bad_version` — `v` is absent or is not `1`;
    4. `:unknown_kind` — `kind` is absent or is not one of the nine;
    5. `:wrong_direction` — a kind the peer does not send;
    6. `{:unknown_field, name}` — a member the kind does not carry (the
       first, by name);
    7. per member, `attempt`, `seq`, then the kind's in order:
       `{:missing_field, name}`, `{:wrong_type, name}`,
       `{:invalid_field, name}`, or `:body_too_large` for a body above
       `max_body_bytes/0`;
    8. `:out_of_order` — a `seq` other than the next one;
    9. `:unknown_attempt` — an attempt the channel does not carry, or not
       the one of the frame `re` names;
    10. `:unknown_reference` — an `re` naming no unanswered call or open
        fetch;
    11. `:wrong_answer` — an answer its fetch does not take: a
        `fetch_chunk` for an attached fetch, an `attached_frame` or an
        `attached_refusal` for a pinned one, an `attached_frame` after a
        refusal, an `attached_refusal` after a frame or a refusal;
    12. `{:invalid_field, "status"}` — a chunk's head where it does not
        belong or missing where it does;
    13. `:credit_exceeded` — a chunk or a frame larger than the fetch's
        credit.

  A `fetch`'s shape is read from the member it names: one naming
  `connection` is an attached fetch, so a `pin` beside it is an unknown
  field; any other is a pinned fetch, so a missing `pin` is a missing
  field.

  The channel is at fault on any refusal, and nothing after it is read.
  """

  alias Prima.{AttachedRequest, HostAPI, PinnedTarget, RunnerControl}

  @version 1

  @max_body_bytes HostAPI.max_answer_bytes()

  # A frame holds the largest body in base64 and, beside it, the envelope
  # and a fetch's head, whose own bounds (@max_headers of at most
  # @max_header_name_bytes and @max_header_value_bytes, a path of at most
  # @max_path_bytes) keep them under the margin.
  @max_frame_bytes 8 * 1024 * 1024
  # A fetch's head is held to the attached request's bounds, its owner.
  @max_headers AttachedRequest.max_headers()
  @max_header_name_bytes AttachedRequest.max_header_name_bytes()
  @max_header_value_bytes AttachedRequest.max_header_value_bytes()
  @max_path_bytes 8192
  @max_url_bytes AttachedRequest.max_url_bytes()
  @max_signed_header_bytes Prima.WorkerAuth.max_host_call_header_bytes()
  @max_answer_frame_bytes Prima.WorkerAuth.max_frame_bytes()

  # 2^53 − 1: the largest integer every JSON reader holds exactly.
  @max_integer 9_007_199_254_740_991

  @max_calls 64
  @max_fetches 16

  # A frame's own bytes beside its body's base64, at their longest: the
  # length, the members' names and values (an attempt id of 256
  # characters, each escaped, and a sequence and an `re` of 16 digits) and
  # the base64's padding.
  @envelope_bytes 1024
  # The most body bytes one `fetch_chunk` a service sends carries: a slice
  # of the credit, so no one chunk holds the channel's writer for long.
  @chunk_bytes 262_144
  # A fetch's opening credit, four chunks: the most of its answer body a
  # runner holds unread before it grants more, which its run's host budget
  # counts.
  @initial_credit 4 * @chunk_bytes

  # Why a service's ask for a fetch's pin got none: a refusal CYFR
  # answered, or the service's own reading of the answer.
  @pin_whys PinnedTarget.refusals() ++ [:unavailable, :lost, :elsewhere, :expired]

  # Every code a service ends a fetch with, and what it means.
  @fetch_end_codes [
                     {"timeout",
                      "the attempt's deadline or the node's timeout passed before the answer ended"},
                     {"connect_timeout", "the pinned address was not connected to in time"},
                     {"rate_limited", "the consented rate is exhausted"},
                     {"method_blocked", "the method is outside the edge's egress methods"},
                     {"scheme_blocked", "the scheme is outside the edge's egress schemes"},
                     {"domain_blocked", "the host is outside the edge's egress domains"},
                     {"invalid_request",
                      "a header frames or routes the request or overrides its method or target"},
                     {"request_too_large",
                      "the body, URL and headers pass the node's max_request_size"},
                     {"response_too_large", "the answer passed the node's max_response_size"},
                     {"private_ip_blocked", "the pinned address is a metadata address"},
                     {"http_error", "the request failed after it was sent"},
                     {"fetch_failed", "the service's worker for the fetch ended without an end"},
                     {"refused",
                      "CYFR refused the attached request before admitting it (its attached_refusal)"},
                     {"bad_frame", "CYFR's attached answer does not read"},
                     {"lost", "CYFR did not answer the attached request as admitted"},
                     {"uncertain", "no answer to the attached request reached the service"}
                   ] ++
                     Enum.map(
                       @pin_whys,
                       &{"pin_" <> Atom.to_string(&1),
                        "the service's own ask for the fetch's pin was answered #{&1}"}
                     )

  # Every code a channel closes with, and what it means: the decoder's
  # refusals, the end of the channel's work, and the service's own
  # refusals of a runner's frame.
  @close_codes [
    {"frame_too_large", "a frame's length is past max_frame_bytes"},
    {"malformed",
     "a frame is no JSON object, or a member is missing, of another type or invalid"},
    {"bad_version", "a frame's v is not the version"},
    {"unknown_kind", "a frame's kind is none of the nine"},
    {"wrong_direction", "a frame of a kind its sender does not send"},
    {"body_too_large", "a body past max_body_bytes"},
    {"out_of_order", "a seq other than the next"},
    {"unknown_attempt", "an attempt the channel does not carry"},
    {"unknown_reference", "an re naming no unanswered call or open fetch"},
    {"wrong_answer", "an answer its fetch does not take"},
    {"credit_exceeded", "a chunk or frame past its fetch's credit"},
    {"done", "the channel's work is over"},
    {"take_rate", "a runner's take_rate, which is the service's own call"},
    {"too_many_calls", "a host call past max_calls unanswered"},
    {"too_many_fetches", "a fetch past max_fetches open"},
    {"unknown_pin", "a pinned fetch naming a pin the service holds none of"},
    {"attempt_mismatch", "a host call's header naming another attempt"},
    {"runner_mismatch", "a host call's header naming another runner"},
    {"boot_mismatch", "a host call's header naming another boot"},
    {"member_mismatch", "a host call's header naming another member"},
    {"unknown_version", "a host call's header of another version"},
    {"outside_window", "a host call's header outside the window"},
    {"bad_mac", "a host call's header or body that does not verify"},
    {"malformed_call", "a host call's body that does not open as its operation"},
    {"request_too_large", "an emitted event past the node's max_request_size"}
  ]
  @close_by_reason Map.new(@close_codes, fn {code, _why} -> {String.to_atom(code), code} end)

  # A worker service makes its reports itself (`HostAPI.reports/0`), and
  # posts an `attached_fetch` for the runner's attached `fetch`: none is a
  # runner's host call.
  @ops HostAPI.callbacks() -- [:attached_fetch | HostAPI.reports()]
  @op_by_name Map.new(@ops, &{Atom.to_string(&1), &1})
  @methods Prima.Destination.methods()

  @id ~r/\A[\x21-\x7E]{1,256}\z/
  # The longest JSON an attempt id takes: the most characters `@id`
  # admits, each one JSON escapes to two.
  @longest_id String.duplicate(~s("), 256)
  @signed_header ~r/\A[\x20-\x7E]+\z/
  @path ~r/\A\/[\x21-\x7E]*\z/
  @url ~r/\A[\x21-\x7E]+\z/
  @connection ~r/\A[a-z][a-z0-9_-]{0,31}\z/
  @purposes ~w(fetch stream)
  @code ~r/\A[a-z][a-z0-9_]{0,63}\z/
  @header_name ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
  @header_value ~r/\A[^\x00-\x08\x0A-\x1F\x7F]*\z/u

  # Every kind, its wire name, its sender and its members in wire order.
  @kinds [
    {:host_call, :runner, [op: :op, header: :signed_header, body: :body]},
    {:host_answer, :service, [re: :seq, status: {:nullable, :status}, body: :body]},
    {:fetch, :runner, [pin: :pin, method: :method, path: :path, headers: :headers, body: :body]},
    {:fetch_chunk, :service,
     [re: :seq, status: {:nullable, :status}, headers: {:nullable, :headers}, body: :body]},
    {:fetch_end, :service, [re: :seq, error: {:nullable, :code}]},
    {:credit, :runner, [re: :seq, bytes: :credit]},
    {:close, :either, [reason: :code]},
    {:attached_frame, :service, [re: :seq, frame: :frame]},
    {:attached_refusal, :service, [re: :seq, header: :signed_header, body: :body]}
  ]

  # An attached fetch's members, in wire order: the `fetch` kind's other
  # shape.
  @attached_fetch [
    call_id: :call_id,
    ask_no: :ask_no,
    connection: :connection,
    purpose: :purpose,
    method: :method,
    url: :url,
    headers: :headers,
    body: :body
  ]

  @by_kind Map.new(@kinds, fn {kind, sender, members} -> {kind, {sender, members}} end)
  @by_name Map.new(@kinds, fn {kind, _sender, _members} -> {Atom.to_string(kind), kind} end)

  @enforce_keys [:side, :attempts]
  defstruct [:side, :attempts, sent: 0, received: 0, calls: %{}, fetches: %{}]

  @typedoc "Which end of the channel: the runner's or its worker service's."
  @type side :: :runner | :service

  @typedoc "A frame kind."
  @type kind ::
          :host_call
          | :host_answer
          | :fetch
          | :fetch_chunk
          | :fetch_end
          | :credit
          | :close
          | :attached_frame
          | :attached_refusal

  @typedoc "An answer or request header: its name and its value."
  @type header :: {String.t(), String.t()}

  @typedoc """
  A frame, as `encode/2` takes it (without `seq`, which the channel
  assigns) and `decode/2` answers it (with `seq`): its `kind`, its
  `attempt` and its kind's members, `op` as the callback's atom and every
  body as its bytes.
  """
  @type frame :: %{
          required(:kind) => kind(),
          required(:attempt) => String.t(),
          optional(:seq) => non_neg_integer(),
          optional(atom()) => term()
        }

  @typedoc "Why a channel closes (see the module's decoding order)."
  @type reason ::
          :frame_too_large
          | :malformed
          | :bad_version
          | :unknown_kind
          | :wrong_direction
          | {:unknown_field, String.t()}
          | {:missing_field, String.t()}
          | {:wrong_type, String.t()}
          | {:invalid_field, String.t()}
          | :body_too_large
          | :out_of_order
          | :unknown_attempt
          | :unknown_reference
          | :wrong_answer
          | :credit_exceeded

  @typedoc "One side's view of a channel."
  @type t :: %__MODULE__{
          side: side(),
          attempts: MapSet.t(String.t()),
          sent: non_neg_integer(),
          received: non_neg_integer(),
          calls: %{non_neg_integer() => String.t()},
          fetches: %{
            non_neg_integer() => %{
              attempt: String.t(),
              mode: :pin | :attached,
              credit: non_neg_integer(),
              headed: boolean(),
              refused: boolean()
            }
          }
        }

  @doc "The protocol version every frame carries as `v`."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "The most bytes a body carries, decoded: `Prima.HostAPI.max_answer_bytes/0`."
  @spec max_body_bytes() :: pos_integer()
  def max_body_bytes, do: @max_body_bytes

  @doc "The most bytes a frame's JSON spans, its length prefix excluded."
  @spec max_frame_bytes() :: pos_integer()
  def max_frame_bytes, do: @max_frame_bytes

  @doc """
  The most bytes a `host_answer`'s body carries, decoded: at most
  `max_body_bytes/0`, and no more than the longest such frame holds
  within `max_frame_bytes/0`, its attempt and every member at their
  longest and the body in base64.
  """
  @spec max_answer_body_bytes() :: pos_integer()
  def max_answer_body_bytes do
    {:host_answer, :service, members} = List.keyfind(@kinds, :host_answer, 0)
    written = for {member, type} <- members, do: {Atom.to_string(member), longest(type)}
    envelope = IO.iodata_length(frame_json(@longest_id, @max_integer, :host_answer, written))

    min(@max_body_bytes, div(@max_frame_bytes - envelope, 4) * 3)
  end

  @doc "The credit a fetch starts with: four chunks of `chunk_bytes/0`, 1 MiB."
  @spec initial_credit() :: pos_integer()
  def initial_credit, do: @initial_credit

  @doc "The frame kinds, in the order the module documents them."
  @spec kinds() :: [kind()]
  def kinds, do: Enum.map(@kinds, &elem(&1, 0))

  @doc "Which side sends a frame of `kind`: `:runner`, `:service` or `:either`."
  @spec sender(kind()) :: side() | :either
  def sender(kind) when is_map_key(@by_kind, kind), do: @by_kind |> Map.fetch!(kind) |> elem(0)

  @doc "The host API callbacks a `host_call` may name."
  @spec ops() :: [atom()]
  def ops, do: @ops

  @doc """
  The code a `close` frame carries for `reason`: the reason's own name, or
  `malformed` for a refusal naming a member. `:done` closes a channel
  whose work is over. A reason off `close_codes/0` raises
  `ArgumentError`: no channel closes with a code this module does not name.
  """
  @spec close_code(reason() | atom()) :: String.t()
  def close_code(reason) when is_map_key(@close_by_reason, reason),
    do: Map.fetch!(@close_by_reason, reason)

  def close_code({_refusal, _name}), do: "malformed"

  def close_code(reason),
    do: raise(ArgumentError, "not a close code: #{Prima.LoggerContext.shape(reason)}")

  @doc "Every code a channel closes with, in order, each with what it means."
  @spec close_codes() :: [{String.t(), String.t()}]
  def close_codes, do: @close_codes

  @doc """
  Every code a service ends a fetch with, in order, each with what it
  means. A `fetch_end` naming any other code ends it for the transport's
  own failure, which that code names.
  """
  @spec fetch_end_codes() :: [{String.t(), String.t()}]
  def fetch_end_codes, do: @fetch_end_codes

  @doc """
  The code a service ends a fetch with when its own ask for the fetch's
  pin got none, for `why`: a refusal `Prima.PinnedTarget.refusals/0`
  names, `:unavailable` or `:lost` (CYFR's answer), `:elsewhere` (a pin
  naming another target than the request's) or `:expired` (the runner's
  pin past its `expires_at` when its fetch arrived). Any other reason is a
  lost answer, `pin_lost`.
  """
  @spec pin_code(term()) :: String.t()
  def pin_code(why) when why in @pin_whys, do: "pin_" <> Atom.to_string(why)
  def pin_code(_why), do: "pin_lost"

  @doc "Why a fetch ended with the code `pin_code/1` names for it, or `:error` for another code."
  @spec pin_why(term()) :: {:ok, atom()} | :error
  def pin_why(code) do
    case Enum.find(@pin_whys, &(pin_code(&1) == code)) do
      nil -> :error
      why -> {:ok, why}
    end
  end

  @doc "The most host calls a service carries of a runner unanswered at once."
  @spec max_calls() :: pos_integer()
  def max_calls, do: @max_calls

  @doc "The most fetches a service carries of a runner open at once, each until its `fetch_end`."
  @spec max_fetches() :: pos_integer()
  def max_fetches, do: @max_fetches

  @doc """
  The deepest a host call's body nests, the body itself the first, that a
  worker service reads. A guest's output, which the runner reads to one
  level under `Prima.RunnerControl.max_input_depth/0`, sits three levels
  into `complete`'s body (`{"v": 4, "op": "complete", "args": {"outcome":
  {"output": ...}}}`), and no other part of a guest's document a call
  carries sits deeper: `max_input_depth/0` and two. CYFR reads a body of
  any depth; a service reads one to this depth and closes the channel for
  one deeper (`malformed_call`), so no body recurses its reader without
  end, and the runner sends none deeper.
  """
  @spec max_call_depth() :: pos_integer()
  def max_call_depth, do: RunnerControl.max_input_depth() + 2

  @doc "The most bytes a frame's envelope takes beside its body's base64."
  @spec envelope_bytes() :: pos_integer()
  def envelope_bytes, do: @envelope_bytes

  @doc "The most body bytes one `fetch_chunk` a service sends carries."
  @spec chunk_bytes() :: pos_integer()
  def chunk_bytes, do: @chunk_bytes

  @doc """
  What a service holds of `bytes` of a body it writes to a runner in
  `frames` frames: the bytes, their base64 in the frames and each frame's
  envelope. No body holds nothing.
  """
  @spec held(non_neg_integer(), pos_integer()) :: non_neg_integer()
  def held(0, _frames), do: 0

  def held(bytes, frames)
      when is_integer(bytes) and bytes > 0 and is_integer(frames) and frames > 0,
      do: bytes + 4 * div(bytes + 2, 3) + frames * @envelope_bytes

  @doc """
  What a service holds of a fetch's piece of `bytes`, written in
  `fetch_chunk` frames of at most `chunk_bytes/0` body bytes each, one
  frame at least.
  """
  @spec piece_held(non_neg_integer()) :: non_neg_integer()
  def piece_held(bytes) when is_integer(bytes) and bytes >= 0,
    do: held(bytes, max(div(bytes + @chunk_bytes - 1, @chunk_bytes), 1))

  @doc """
  What a service holds of CYFR's refusal of an attached fetch, `bytes`
  long: its one frame, and the call's signed header beside it, at most
  `Prima.WorkerAuth.max_host_call_header_bytes/0` and as long again
  escaped.
  """
  @spec refusal_held(non_neg_integer()) :: non_neg_integer()
  def refusal_held(bytes) when is_integer(bytes) and bytes >= 0,
    do: held(bytes, 1) + 2 * @max_signed_header_bytes

  @doc """
  What a service holds of a pinned fetch's head it writes to a runner,
  `headers` as it filters them: each name and value at most three times
  over (its bytes, and in the frame's JSON escaped as long again twice),
  each pair's punctuation, and the frame's envelope.
  """
  @spec head_held([{String.t(), String.t()}]) :: pos_integer()
  def head_held(headers) when is_list(headers),
    do: 3 * header_bytes(headers, 0) + 8 * length(headers) + @envelope_bytes

  # The bytes of a head's names and values, an integer at every step.
  defp header_bytes([], sum), do: sum

  defp header_bytes([{name, value} | rest], sum),
    do: header_bytes(rest, sum + byte_size(name) + byte_size(value))

  @doc """
  The room a fetch's ask leaves free in a service's count, for the
  answers: the largest one ask a service makes of it, CYFR's refusal of
  an attached fetch at the host answer bound
  (`Prima.HostAPI.max_answer_bytes/0`, `refusal_held/1`). Every other ask
  is at most this. A fetch's asks are those that wait on the runner's
  credit or on the upstream before they give their room back: a pinned
  fetch's piece, an attached fetch's frame and a pinned fetch's
  read-ahead.
  """
  @spec answer_room() :: pos_integer()
  def answer_room, do: refusal_held(HostAPI.max_answer_bytes())

  @doc "The channel as `side` opens it, carrying the assigned `attempt`."
  @spec new(side(), String.t()) :: t()
  def new(side, attempt) when side in [:runner, :service] do
    unless id?(attempt), do: invalid("attempt")
    %__MODULE__{side: side, attempts: MapSet.new([attempt])}
  end

  @doc "The channel carrying `attempt` too: another attempt of the runner's subtree."
  @spec admit(t(), String.t()) :: t()
  def admit(%__MODULE__{} = channel, attempt) do
    unless id?(attempt), do: invalid("attempt")
    %{channel | attempts: MapSet.put(channel.attempts, attempt)}
  end

  @doc """
  The credit the service may still spend on fetch `re`'s answer body, or
  nil for a fetch that is not open.
  """
  @spec credit(t(), non_neg_integer()) :: non_neg_integer() | nil
  def credit(%__MODULE__{fetches: fetches}, re) do
    case Map.fetch(fetches, re) do
      {:ok, fetch} -> fetch.credit
      :error -> nil
    end
  end

  # ============================================================================
  # Encoding
  # ============================================================================

  @doc """
  The bytes of `frame` as the next frame this side sends, and the channel
  after it. A frame the channel's state refuses — an attempt it does not
  carry, an `re` naming nothing open, a chunk past the fetch's credit —
  is `{:error, reason}` and changes nothing. A frame of a kind this side
  does not send, a member it lacks or does not carry, or a value
  `decode/2` would refuse raises `ArgumentError`, since it is the
  caller's own data.
  """
  @spec encode(t(), frame()) :: {:ok, iodata(), t()} | {:error, reason()}
  def encode(%__MODULE__{} = channel, %{kind: kind} = frame) when is_map_key(@by_kind, kind) do
    {sender, members} = Map.fetch!(@by_kind, kind)
    members = members_of(kind, members, Map.has_key?(frame, :connection))

    unless sender in [channel.side, :either],
      do: raise(ArgumentError, "a #{channel.side} does not send #{kind}")

    fields = Map.drop(frame, [:kind])

    case Map.keys(fields) -- [:attempt | Keyword.keys(members)] do
      [] -> :ok
      [extra | _rest] -> raise ArgumentError, "#{extra} is not a member of #{kind}"
    end

    attempt = Map.get(fields, :attempt)
    unless id?(attempt), do: invalid("attempt")

    written =
      Enum.map(members, fn {member, type} ->
        case Map.fetch(fields, member) do
          {:ok, value} -> {Atom.to_string(member), write(type, Atom.to_string(member), value)}
          :error -> raise ArgumentError, "#{member} is missing"
        end
      end)

    read = Map.put(fields, :seq, channel.sent)

    with {:ok, channel} <- step(channel, kind, read) do
      json = frame_json(attempt, read.seq, kind, written)
      length = IO.iodata_length(json)
      if length > @max_frame_bytes, do: raise(ArgumentError, "the frame is over the bound")
      {:ok, [<<length::32>>, json], %{channel | sent: channel.sent + 1}}
    end
  end

  def encode(%__MODULE__{}, _frame), do: raise(ArgumentError, "kind is not a frame kind")

  # A frame's JSON: `v`, `attempt`, `seq` and `kind`, then its kind's
  # members as written.
  defp frame_json(attempt, seq, kind, written) do
    [{"v", @version}, {"attempt", attempt}, {"seq", seq}, {"kind", Atom.to_string(kind)}]
    |> Kernel.++(written)
    |> Jason.OrderedObject.new()
    |> Jason.encode_to_iodata!()
  end

  # Each `host_answer` member at its longest written form but the body,
  # which is empty: `null` is longer than any status.
  defp longest(:seq), do: @max_integer
  defp longest({:nullable, :status}), do: nil
  defp longest(:body), do: ""

  # A fetch naming a connection is an attached fetch; every other frame of
  # a kind has that kind's one shape.
  defp members_of(:fetch, _members, true), do: @attached_fetch
  defp members_of(_kind, members, _attached), do: members

  defp write(:op, _name, op) when op in @ops, do: Atom.to_string(op)

  defp write(:call_id, name, value),
    do: if(AttachedRequest.valid_call_id?(value), do: value, else: invalid(name))

  defp write(:ask_no, name, value),
    do: if(HostAPI.valid_ask_no?(value), do: value, else: invalid(name))

  defp write(:connection, name, value), do: write_matching(@connection, name, value)
  defp write(:purpose, _name, value) when value in @purposes, do: value
  defp write(:url, name, value), do: if(url?(value), do: value, else: invalid(name))

  defp write(:frame, _name, value)
       when is_binary(value) and byte_size(value) in 2..@max_answer_frame_bytes,
       do: Base.encode64(value)

  defp write(:signed_header, name, value), do: write_matching(@signed_header, name, value)

  defp write(:pin, name, value),
    do: if(PinnedTarget.valid_id?(value), do: value, else: invalid(name))

  defp write(:method, _name, value) when value in @methods, do: value
  defp write(:path, name, value), do: write_matching(@path, name, value)
  defp write(:code, name, value), do: write_matching(@code, name, value)

  defp write(:seq, _name, value) when is_integer(value) and value >= 0 and value <= @max_integer,
    do: value

  defp write(:status, _name, value) when is_integer(value) and value in 100..599, do: value

  defp write(:credit, _name, value)
       when is_integer(value) and value >= 1 and value <= @max_body_bytes,
       do: value

  defp write(:body, _name, value) when is_binary(value) and byte_size(value) <= @max_body_bytes,
    do: Base.encode64(value)

  defp write(:headers, name, headers) when is_list(headers) do
    if headers?(headers),
      do: Enum.map(headers, fn {header, value} -> [header, value] end),
      else: invalid(name)
  end

  defp write({:nullable, _type}, _name, nil), do: nil
  defp write({:nullable, type}, name, value), do: write(type, name, value)
  defp write(_type, name, _value), do: invalid(name)

  defp write_matching(regex, name, value) do
    if is_binary(value) and String.valid?(value) and within?(name, value) and
         Regex.match?(regex, value),
       do: value,
       else: invalid(name)
  end

  defp within?("header", value), do: byte_size(value) <= @max_signed_header_bytes
  defp within?("path", value), do: byte_size(value) <= @max_path_bytes
  defp within?(_name, _value), do: true

  defp headers?(headers) do
    length(headers) <= @max_headers and
      Enum.all?(headers, fn
        {name, value} -> header_name?(name) and header_value?(value)
        _other -> false
      end)
  end

  defp header_name?(name) do
    is_binary(name) and byte_size(name) <= @max_header_name_bytes and
      Regex.match?(@header_name, name)
  end

  defp header_value?(value) do
    is_binary(value) and byte_size(value) <= @max_header_value_bytes and String.valid?(value) and
      Regex.match?(@header_value, value)
  end

  @spec invalid(String.t()) :: no_return()
  defp invalid(name), do: raise(ArgumentError, "#{name} is not of its type or bound")

  # ============================================================================
  # Decoding
  # ============================================================================

  @doc """
  The complete frames at the head of `buffer`, in order, the bytes after
  them, which wait for more, and the channel after them; or the first
  reason the channel closes (`t:reason/0`, the module's decoding order).
  """
  @spec decode(t(), binary()) :: {:ok, [frame()], binary(), t()} | {:error, reason()}
  def decode(%__MODULE__{} = channel, buffer) when is_binary(buffer),
    do: decode(channel, buffer, [])

  defp decode(_channel, <<length::32, _rest::binary>>, _frames) when length > @max_frame_bytes,
    do: {:error, :frame_too_large}

  defp decode(channel, <<length::32, json::binary-size(length), rest::binary>>, frames) do
    with {:ok, frame} <- read_frame(channel, json),
         {:ok, channel} <- step(channel, frame.kind, frame) do
      decode(%{channel | received: channel.received + 1}, rest, [frame | frames])
    end
  end

  defp decode(channel, rest, frames), do: {:ok, Enum.reverse(frames), rest, channel}

  defp read_frame(channel, json) do
    with {:ok, object} <- json_object(json),
         :ok <- known_version(object),
         {:ok, kind, sender, members} <- known_kind(object),
         :ok <- from_peer(channel, sender),
         members = members_of(kind, members, Map.has_key?(object, "connection")),
         members = [attempt: :id, seq: :seq] ++ members,
         :ok <- no_unknown_field(members, Map.drop(object, ["v", "kind"])),
         {:ok, frame} <- read_members(members, object),
         :ok <- in_order(channel, frame) do
      {:ok, Map.put(frame, :kind, kind)}
    end
  end

  defp json_object(json) do
    case Jason.decode(json) do
      {:ok, %{} = object} -> {:ok, object}
      _other -> {:error, :malformed}
    end
  end

  defp known_version(%{"v" => @version}), do: :ok
  defp known_version(_object), do: {:error, :bad_version}

  defp known_kind(%{"kind" => name}) when is_map_key(@by_name, name) do
    kind = Map.fetch!(@by_name, name)
    {sender, members} = Map.fetch!(@by_kind, kind)
    {:ok, kind, sender, members}
  end

  defp known_kind(_object), do: {:error, :unknown_kind}

  defp from_peer(%__MODULE__{side: side}, sender) when sender != side, do: :ok
  defp from_peer(_channel, _sender), do: {:error, :wrong_direction}

  defp no_unknown_field(members, object) do
    known = Enum.map(members, fn {member, _type} -> Atom.to_string(member) end)

    case Enum.sort(Map.keys(object) -- known) do
      [] -> :ok
      [unknown | _rest] -> {:error, {:unknown_field, unknown}}
    end
  end

  defp read_members(members, object) do
    Enum.reduce_while(members, {:ok, %{}}, fn {member, type}, {:ok, read} ->
      name = Atom.to_string(member)

      with {:ok, value} <- fetch_member(object, name),
           {:ok, value} <- read(type, name, value) do
        {:cont, {:ok, Map.put(read, member, value)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp fetch_member(object, name) do
    case Map.fetch(object, name) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:missing_field, name}}
    end
  end

  defp in_order(%__MODULE__{received: seq}, %{seq: seq}), do: :ok
  defp in_order(_channel, _frame), do: {:error, :out_of_order}

  defp read({:nullable, _type}, _name, nil), do: {:ok, nil}
  defp read({:nullable, type}, name, value), do: read(type, name, value)
  defp read(:id, name, value) when is_binary(value), do: matching(@id, name, value)

  defp read(:op, name, value) when is_binary(value) do
    case Map.fetch(@op_by_name, value) do
      {:ok, op} -> {:ok, op}
      :error -> {:error, {:invalid_field, name}}
    end
  end

  defp read(:signed_header, name, value) when is_binary(value) do
    if byte_size(value) <= @max_signed_header_bytes,
      do: matching(@signed_header, name, value),
      else: {:error, {:invalid_field, name}}
  end

  defp read(:pin, name, value) when is_binary(value) do
    if PinnedTarget.valid_id?(value), do: {:ok, value}, else: {:error, {:invalid_field, name}}
  end

  defp read(:call_id, name, value) when is_binary(value) do
    if AttachedRequest.valid_call_id?(value),
      do: {:ok, value},
      else: {:error, {:invalid_field, name}}
  end

  defp read(:connection, name, value) when is_binary(value),
    do: matching(@connection, name, value)

  defp read(:ask_no, name, value) when is_integer(value) do
    if HostAPI.valid_ask_no?(value), do: {:ok, value}, else: {:error, {:invalid_field, name}}
  end

  defp read(:purpose, name, value) when is_binary(value) do
    if value in @purposes, do: {:ok, value}, else: {:error, {:invalid_field, name}}
  end

  defp read(:url, name, value) when is_binary(value) do
    if url?(value), do: {:ok, value}, else: {:error, {:invalid_field, name}}
  end

  defp read(:frame, name, value) when is_binary(value) do
    if byte_size(value) > div(@max_answer_frame_bytes + 2, 3) * 4 do
      {:error, {:invalid_field, name}}
    else
      case Base.decode64(value) do
        {:ok, bytes} when byte_size(bytes) in 2..@max_answer_frame_bytes -> {:ok, bytes}
        _other -> {:error, {:invalid_field, name}}
      end
    end
  end

  defp read(:method, name, value) when is_binary(value) do
    if value in @methods, do: {:ok, value}, else: {:error, {:invalid_field, name}}
  end

  defp read(:path, name, value) when is_binary(value) do
    if byte_size(value) <= @max_path_bytes,
      do: matching(@path, name, value),
      else: {:error, {:invalid_field, name}}
  end

  defp read(:code, name, value) when is_binary(value), do: matching(@code, name, value)

  defp read(:seq, _name, value) when is_integer(value) and value >= 0 and value <= @max_integer,
    do: {:ok, value}

  defp read(:status, _name, value) when is_integer(value) and value in 100..599, do: {:ok, value}

  defp read(:credit, _name, value)
       when is_integer(value) and value >= 1 and value <= @max_body_bytes,
       do: {:ok, value}

  defp read(type, name, value) when type in [:seq, :status, :credit] and is_integer(value),
    do: {:error, {:invalid_field, name}}

  defp read(:body, _name, value)
       when is_binary(value) and byte_size(value) > div(@max_body_bytes + 2, 3) * 4,
       do: {:error, :body_too_large}

  defp read(:body, name, value) when is_binary(value) do
    case Base.decode64(value) do
      {:ok, bytes} when byte_size(bytes) <= @max_body_bytes -> {:ok, bytes}
      {:ok, _bytes} -> {:error, :body_too_large}
      :error -> {:error, {:invalid_field, name}}
    end
  end

  defp read(:headers, name, value) when is_list(value) do
    headers =
      Enum.map(value, fn
        [header, header_value] -> {header, header_value}
        _other -> :error
      end)

    if headers?(headers), do: {:ok, headers}, else: {:error, {:invalid_field, name}}
  end

  defp read(_type, name, _value), do: {:error, {:wrong_type, name}}

  defp url?(value) do
    is_binary(value) and byte_size(value) <= @max_url_bytes and String.valid?(value) and
      Regex.match?(@url, value) and match?({:ok, _uri}, Prima.Network.parse_url(value))
  end

  defp matching(regex, name, value) do
    if String.valid?(value) and Regex.match?(regex, value),
      do: {:ok, value},
      else: {:error, {:invalid_field, name}}
  end

  # ============================================================================
  # The channel's state
  # ============================================================================

  # One frame's effect on the channel, the same whichever side sent it: a
  # call or a fetch opens, an answer or an end closes what it names, a
  # chunk spends its fetch's credit and a credit frame grants more.
  defp step(channel, kind, %{attempt: attempt} = frame) do
    if MapSet.member?(channel.attempts, attempt),
      do: step_kind(channel, kind, frame),
      else: {:error, :unknown_attempt}
  end

  defp step_kind(channel, :host_call, %{seq: seq, attempt: attempt}),
    do: {:ok, %{channel | calls: Map.put(channel.calls, seq, attempt)}}

  defp step_kind(channel, :host_answer, %{re: re, attempt: attempt}) do
    case Map.fetch(channel.calls, re) do
      {:ok, ^attempt} -> {:ok, %{channel | calls: Map.delete(channel.calls, re)}}
      {:ok, _other} -> {:error, :unknown_attempt}
      :error -> {:error, :unknown_reference}
    end
  end

  defp step_kind(channel, :fetch, %{seq: seq, attempt: attempt} = frame) do
    mode = if Map.has_key?(frame, :connection), do: :attached, else: :pin

    fetch = %{
      attempt: attempt,
      mode: mode,
      credit: @initial_credit,
      headed: false,
      refused: false
    }

    {:ok, %{channel | fetches: Map.put(channel.fetches, seq, fetch)}}
  end

  defp step_kind(channel, :fetch_chunk, %{re: re} = frame) do
    with {:ok, fetch} <- open_fetch(channel, frame),
         :ok <- answered_as(fetch, :pin),
         :ok <- head_in_place(fetch, frame),
         :ok <- within_credit(fetch, frame.body) do
      fetch = %{fetch | credit: fetch.credit - byte_size(frame.body), headed: true}
      {:ok, %{channel | fetches: Map.put(channel.fetches, re, fetch)}}
    end
  end

  defp step_kind(channel, :fetch_end, %{re: re} = frame) do
    with {:ok, _fetch} <- open_fetch(channel, frame),
         do: {:ok, %{channel | fetches: Map.delete(channel.fetches, re)}}
  end

  defp step_kind(channel, :credit, %{re: re, bytes: bytes} = frame) do
    with {:ok, fetch} <- open_fetch(channel, frame) do
      fetch = %{fetch | credit: min(fetch.credit + bytes, @max_integer)}
      {:ok, %{channel | fetches: Map.put(channel.fetches, re, fetch)}}
    end
  end

  defp step_kind(channel, :close, _frame), do: {:ok, channel}

  defp step_kind(channel, :attached_frame, %{re: re, frame: bytes} = frame) do
    with {:ok, fetch} <- open_fetch(channel, frame),
         :ok <- answered_as(fetch, :attached),
         :ok <- not_refused(fetch),
         :ok <- within_credit(fetch, bytes) do
      fetch = %{fetch | credit: fetch.credit - byte_size(bytes), headed: true}
      {:ok, %{channel | fetches: Map.put(channel.fetches, re, fetch)}}
    end
  end

  defp step_kind(channel, :attached_refusal, %{re: re} = frame) do
    with {:ok, fetch} <- open_fetch(channel, frame),
         :ok <- answered_as(fetch, :attached),
         :ok <- not_answered(fetch) do
      fetch = %{fetch | refused: true}
      {:ok, %{channel | fetches: Map.put(channel.fetches, re, fetch)}}
    end
  end

  # An answer kind fits one shape of fetch: chunks a pinned one, frames
  # and a refusal an attached one, a refusal before any frame and no frame
  # after it.
  defp answered_as(%{mode: mode}, mode), do: :ok
  defp answered_as(_fetch, _mode), do: {:error, :wrong_answer}

  defp not_refused(%{refused: false}), do: :ok
  defp not_refused(_fetch), do: {:error, :wrong_answer}

  defp not_answered(%{refused: false, headed: false}), do: :ok
  defp not_answered(_fetch), do: {:error, :wrong_answer}

  defp open_fetch(channel, %{re: re, attempt: attempt}) do
    case Map.fetch(channel.fetches, re) do
      {:ok, %{attempt: ^attempt} = fetch} -> {:ok, fetch}
      {:ok, _other} -> {:error, :unknown_attempt}
      :error -> {:error, :unknown_reference}
    end
  end

  # The first chunk of a fetch carries the answer's status and headers and
  # no later one does.
  defp head_in_place(%{headed: false}, %{status: status, headers: headers})
       when is_integer(status) and is_list(headers),
       do: :ok

  defp head_in_place(%{headed: true}, %{status: nil, headers: nil}), do: :ok
  defp head_in_place(_fetch, _frame), do: {:error, {:invalid_field, "status"}}

  defp within_credit(%{credit: credit}, body) when byte_size(body) <= credit, do: :ok
  defp within_credit(_fetch, _body), do: {:error, :credit_exceeded}

  defp id?(value), do: is_binary(value) and Regex.match?(@id, value)
end
