// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runner's own sentences: what an attempt's close records, and what a
//! guest is answered when the runner refuses it. Each names ids, kinds,
//! counts and the engine's words, never a guest's input, a field's value
//! or a guest's own names (backtraces are off, `engine`). A feature's
//! refusal is the contract's sentence (`crate::engine::unadmitted`).

use prima::json::MAX_DEPTH;
use prima::locus::envelope::{MAX_ARGUMENT_DEPTH, MAX_ARGUMENT_VALUES, MAX_BODY_BYTES};
use prima::locus::host_api::{self, Callback};

use crate::time::Over;

/// An attempt whose lease CYFR no longer holds for it.
pub const LEASE_LOST: &str = "Execution lease lost: the row is no longer this attempt's to finish";

/// An assignment whose authority or reagent the runner cannot read.
pub const UNRUNNABLE: &str = "Execution error: the assignment could not be run";

/// A run whose node allows no memory at all, refused before its
/// reagent is fetched.
pub const NO_MEMORY: &str = "Execution error: the engine raised an internal error";

/// A reagent whose bytes CYFR did not answer.
pub const NOT_FETCHED: &str = "Execution error: the reagent's bytes could not be fetched";

/// A reagent whose bytes are not the digest's.
pub const NOT_DIGEST: &str = "Execution error: the reagent's bytes do not match its digest";

/// An attempt the runner stopped for its waiter or its service's cancel.
pub const CANCELLED: &str = "Execution cancelled before it completed";

/// What a waiter is answered of an attempt left open, or of a child the
/// runner could not run to its close.
pub const ENDED: &str = "Execution attempt ended before it closed";

/// What a waiter is answered of an attempt whose row another's write
/// ended before its close was recorded: a cancel, a lapse or its parent's
/// close.
pub const ENDED_ELSEWHERE: &str = "Execution attempt was ended by CYFR before its close";

/// A run stopped at a line nobody watches: CYFR answered its ask `asked`
/// and ended its attempt, the question left for the person.
pub const UNWATCHED_ASK: &str =
    "Execution stopped at a question nobody is watching; it waits for the person";

/// What a guarded call is answered when the person said no to its line.
pub const LINE_DENIED: &str = "The person answered no to this call";

/// What a guarded call is answered when nobody answered its question.
pub const UNANSWERED: &str = "Nobody answered the card for this, so it was not done";

/// The uncertain end of a call never asked again.
pub const UNCERTAIN: &str = "The call's answer was lost and its effect is unknown";

/// A run that is over by `over`, of which `timeout_ms` was its own time.
pub fn timeout(over: Over, timeout_ms: u64) -> String {
    match over {
        Over::Own => host_api::out_of_time(timeout_ms),
        Over::Deadline => host_api::waited_too_long(),
        Over::Caller => host_api::caller_out_of_time(),
    }
}

/// The same, `timeout`, while a request of the run, or of a run it called,
/// waited for a connection.
pub fn unconnected(timeout: &str) -> String {
    format!(
        "{timeout} while a request waited for a connection: this run and those \
         beside it had as many open as they may"
    )
}

/// A reagent the engine did not compile: its words.
pub fn not_compiled(words: &str) -> String {
    format!(
        "Reagent compilation failed: {words}. Ensure the reagent is compiled as a WASI P2 \
         Component Model binary."
    )
}

/// A reagent whose instantiation would make `memories` core memories, more
/// than one more than the `libraries` its assignment says CYFR counted
/// in it. The rule runs one way: a reagent holding fewer
/// memories than one more than its libraries runs (a reagent may hold no
/// memory), so the count is a ceiling, never an exact figure.
pub fn memories_past_libraries(reference: &str, memories: usize, libraries: usize) -> String {
    let (noun, verb) = if libraries == 1 {
        ("library", "allows")
    } else {
        ("libraries", "allow")
    };
    format!(
        "The reagent {reference} holds {memories} memories, and the {libraries} {noun} CYFR \
         counted in it {verb} at most {}.",
        libraries + 1
    )
}

/// A reagent that instantiates a core module it imports: how many memories
/// that makes depends on the module it is given, so the engine cannot count
/// them before instantiating it, and the runner refuses what it cannot
/// count rather than guess.
pub fn memories_uncounted(reference: &str) -> String {
    format!(
        "The reagent {reference} instantiates a module it imports, so the memories it would \
         hold cannot be counted before it runs; build it with every module it instantiates \
         inside it."
    )
}

/// A reagent the engine did not instantiate, the store's refusals among
/// them: its words.
pub fn not_instantiated(words: &str) -> String {
    format!("Reagent instantiation failed: {words}")
}

/// A call of `export` that failed as it ran: a trap's own text, which
/// begins `wasm trap: `, or the engine's words.
pub fn call_failed(export: &str, words: &str) -> String {
    format!("Reagent call failed for {export}: {words}")
}

/// A trap's `sentence` (`call_failed`) after the store refused the run's
/// memory a growth past the node's `limit` bytes, named in MiB when it is
/// a whole number of them.
pub fn out_of_memory(sentence: &str, limit: u64) -> String {
    const MIB: u64 = 1024 * 1024;
    let limit = if limit.is_multiple_of(MIB) {
        format!("{} MiB", limit / MIB)
    } else {
        format!("{limit} byte")
    };
    format!(
        "{sentence}. Before the trap, the reagent asked for more memory than its {limit} limit \
         and was refused, so it most likely ran out of memory."
    )
}

/// A guest's output whose complete would be past the host's bound on a
/// call's body.
pub fn output_too_large() -> String {
    format!(
        "Reagent returned output too large to record: its close is past the {MAX_BODY_BYTES} \
         bytes a host call carries, about 768 KiB of JSON"
    )
}

/// A guest's output of more values than CYFR records.
pub fn output_too_many() -> String {
    format!("Reagent returned more to record than {MAX_ARGUMENT_VALUES} values")
}

/// CYFR's answer to `op` nested past the depth a document is read to: the
/// attempt ends, whatever its guest makes of it.
pub fn answer_too_deep(op: Callback) -> String {
    let op = op.name();
    format!("Execution error: CYFR's answer to {op} is nested deeper than {MAX_DEPTH} levels")
}

/// A guest's request nested past the depth CYFR reads of one.
pub fn request_too_deep() -> String {
    format!("Request is nested deeper than {MAX_ARGUMENT_DEPTH} levels")
}

/// A guest's request of more values than CYFR reads of one.
pub fn request_too_many() -> String {
    format!("Request holds more than {MAX_ARGUMENT_VALUES} values")
}

// ============================================================================
// The run's host budget (`crate::budget`)
// ============================================================================
//
// The kinds of CYFR's refusals the runner makes itself. A guest reads a
// refusal's kind, and a person its sentence.

/// A post refused a permit.
pub const POSTS_KIND: &str = "posts_in_flight";
/// A post refused its room.
pub const ROOM_KIND: &str = "host_budget";
/// An argument past its room.
pub const TOO_LARGE_KIND: &str = "request_too_large";
/// An argument that does not read.
pub const INVALID_KIND: &str = "invalid_request";
/// A sleep while another is pending.
pub const SLEEP_KIND: &str = "sleep_pending";
/// CYFR's storage, unable to answer.
pub const STORAGE_KIND: &str = "storage_error";
/// CYFR's credential store, unable to answer.
pub const CREDENTIALS_KIND: &str = "credentials_unavailable";
/// A guarded call whose line the person answered no.
pub const LINE_DENIED_KIND: &str = "line_denied";
/// A host call CYFR did not answer as one.
pub const DISPATCH_KIND: &str = "dispatch_error";
/// A child whose run broke.
pub const CHILD_KIND: &str = "child_failed";

/// A post past the run's `most` posts in flight.
pub fn posts_in_flight(most: usize) -> String {
    format!("The call was not made: the run has {most} calls in flight, the most it may")
}

/// A fetch past the run's `most` fetches in flight.
pub fn fetches_in_flight(most: usize) -> String {
    format!("The request was not sent: the run has {most} requests in flight, the most it may")
}

/// An argument that does not fit the run's host budget beside what its
/// calls in flight hold.
pub const ARGUMENT_NO_ROOM: &str =
    "The call was not made: its arguments do not fit beside what the run's calls in flight hold";

/// An answer's room that will not come.
pub const ANSWER_NO_ROOM: &str = "The call was not made: the room its answer needs will not come while the run's calls hold theirs";

/// A function the reagent does not export.
pub fn no_function(name: &str) -> String {
    format!("Execution error: the reagent exports no function {name}")
}

/// A trap at a crossing past the run's hostcall fuel.
pub fn crossing_past_fuel(sentence: &str, fuel: u64) -> String {
    format!(
        "{sentence}. A value crossing from the reagent to CYFR was past the {fuel} bytes one \
         crossing may take"
    )
}

/// A sleep while another of the run's is pending.
pub const SLEEP_PENDING: &str = "A sleep is pending: a run has one sleep at a time";

// ============================================================================
// A reagent's imports
// ============================================================================
//
// A sentence names the host the guest asked for, never its URL, whose path
// and query can carry a credential; nor a header's value.

/// A request past its node's `max_request_size`, or the relay's bound, or
/// the worker service's check.
pub const REQUEST_TOO_LARGE: &str = "Request exceeds the max_request_size for this reagent.";

/// A request's head past the relay's bounds.
pub const URL_TOO_LONG: &str = "Request refused: its URL is longer than 8192 bytes";
pub const TOO_MANY_HEADERS: &str = "Request refused: it has more than 128 headers";
pub const HEADER_TOO_LONG: &str =
    "Request refused: a header's name is longer than 256 bytes or its value longer than 8192";

/// A request that does not read as one.
pub const NO_HOSTNAME: &str = "Invalid URL: missing hostname";
pub const URL_CREDENTIALS: &str = "Invalid URL: URL credentials are refused";
pub const BAD_URL: &str = "Invalid URL";
pub const BAD_HEADERS: &str = "Invalid headers: a header's name is empty";
pub const UNSENDABLE: &str = "The request cannot be sent: its path or headers are malformed";

/// An attached request whose call to CYFR would be past a host call's bound.
pub const ATTACHED_TOO_LARGE: &str =
    "Request refused: a request that names a connection carries at most one host call's body";

/// An attached request carrying a credential header of its own, in the
/// sentence CYFR refuses one with (`credential_header_refused`).
pub const CREDENTIAL_HEADER: &str =
    "A request that names a connection carries no credential header.";

/// An attached request setting a header only the client making it sets.
pub fn attached_header(name: &str) -> String {
    format!("An attached request cannot set the {name} header.")
}

/// An attached request that does not read as CYFR reads one.
pub const ATTACHED_UNREAD: &str = "The attached request does not read.";

/// A request the runner holds back: its execution has as many requests in
/// flight as its relay carries.
pub fn requests_in_flight(most: usize) -> String {
    format!(
        "The request was not sent: the execution has {most} requests in flight, the most its \
         relay carries"
    )
}

/// A pin CYFR refused, and why, for a request to `host`.
pub fn pin_domain(scheme: &str, host: &str) -> String {
    format!(
        "HTTP egress refused: {scheme}://{host} is not among the domains and schemes the \
         manifest names"
    )
}
pub fn pin_denied(host: &str) -> String {
    format!("Address of {host} blocked: the egress policy refuses it")
}
pub fn pin_metadata(host: &str) -> String {
    format!("metadata IP blocked (resolved from {host})")
}
pub fn pin_resolution(host: &str) -> String {
    format!("DNS resolution failed for {host}")
}
pub fn redirect_refused(host: &str) -> String {
    format!("Redirect to {host} refused: the request's credentials may not follow it")
}

/// A pin the runner itself could not take, and why, for a request to
/// `host`.
pub fn pin_elsewhere(host: &str) -> String {
    format!("HTTP egress refused: {host} was pinned elsewhere")
}
pub fn pin_expired(host: &str) -> String {
    format!("HTTP egress refused: the pin for {host} expired before its request was sent")
}
pub fn pin_unavailable(host: &str) -> String {
    format!("HTTP egress refused: the address of {host} could not be pinned")
}
pub const PIN_NOT_CURRENT: &str = "HTTP egress refused: the execution attempt is not current";

/// The worker service's check of a request, as its code says which rule
/// refused it.
pub const SERVICE_METHOD: &str =
    "HTTP egress refused by the worker service's check: the method is not in the egress methods";
pub const SERVICE_SCHEME: &str =
    "HTTP egress refused by the worker service's check: the scheme is not in the egress schemes";
pub const SERVICE_HEADER: &str = "HTTP egress refused by the worker service's check: the request \
                                  sets a header only the client making it sets";
pub const SERVICE_SIZE: &str = "HTTP egress refused by the worker service's check: the request's \
                                body, URL and headers exceed the max_request_size";
pub const SERVICE_METADATA: &str = "metadata IP blocked";

/// The worker service's check of a request to `host`, outside the egress
/// domains: the host the guest asked for, an attached request's too.
pub fn service_domain(host: &str) -> String {
    format!(
        "HTTP egress refused by the worker service's check: {host} is not in the egress domains"
    )
}

/// A URL of `scheme`, or of none, where the runner fetches http and https
/// alone: no manifest admits another.
pub fn scheme_blocked(scheme: Option<&str>) -> String {
    const ONLY: &str = "and only http and https URLs are fetched";
    match scheme {
        Some(scheme) => format!("HTTP egress refused: the URL's scheme is {scheme}, {ONLY}"),
        None => format!("HTTP egress refused: the URL has no scheme, {ONLY}"),
    }
}
pub const RATE_LIMITED: &str = "HTTP egress refused: the rate limit is exhausted";

/// A request that timed out, or whose connection did, after `ms`.
pub fn request_timeout(ms: u64) -> String {
    format!("HTTP request timed out after {ms}ms")
}
pub fn connect_timeout(ms: u64) -> String {
    format!("HTTP request could not connect within {ms}ms")
}

/// An answer past the node's `max_response_size`, `size` bytes when they
/// were counted.
pub fn response_too_large(max: u64) -> String {
    format!("Response body exceeds limit ({max} bytes)")
}
pub fn response_counted(size: u64, max: u64) -> String {
    format!("Response body ({size} bytes) exceeds limit ({max} bytes)")
}

/// A request that failed after it was sent: its transport's code, or none.
pub const HTTP_FAILED: &str = "HTTP request failed";
pub fn http_failed(code: &str) -> String {
    format!("HTTP request failed: {code}")
}

/// A replace that does not say what the file held.
pub const STORAGE_WAS: &str =
    "Storage refused: `was` is sha256: and the 64 lower-case hexadecimal digits of what was read";
/// A storage write past its node's `max_request_size`.
pub fn storage_too_large(max: u64) -> String {
    format!("Storage refused: the contents are past the max_request_size ({max} bytes)")
}

/// A storage write whose call would be past a host call's bound.
pub fn storage_past_call(max: usize) -> String {
    format!("Storage refused: the contents are past what one call of {max} bytes carries")
}

pub const STORAGE_UNAVAILABLE: &str = "Storage refused: the execution store is unavailable.";
pub const LIST_TOO_LARGE: &str =
    "Storage refused: the list names more than one answer holds; list a narrower prefix";
pub const STORAGE_NOT_CURRENT: &str = "Storage refused: the execution attempt is not current.";

/// A token call naming no provider, or one past its bound.
pub const PROVIDER_NAME: &str = "A provider's name is 1 to 256 bytes";
/// A secret's get naming no field, one past its bound, or one with a
/// control character.
pub const FIELD_NAME: &str = "A field's name is 1 to 256 bytes with no control character";
pub const CREDENTIALS_UNAVAILABLE: &str = "the credential store is unavailable";

/// An event past its node's `max_request_size`, or past one call.
pub const EVENT_TOO_LARGE: &str = "Event exceeds the max_request_size for this reagent.";
pub const EMIT_FAILED: &str = "The emit call failed.";

/// A host call CYFR did not answer as one, or refused in no words of its own.
pub const CALL_FAILED: &str = "The call failed.";

/// A child's or a tool's arguments past their room.
pub const INVOKE_TOO_LARGE: &str = "Request exceeds the max_request_size for this reagent.";

/// A child that names no reagent.
pub const NO_REFERENCE: &str = "A child names its reagent's reference";

/// An argument of `what` that is no JSON object.
pub fn not_object(what: &str) -> String {
    format!("{what} is a JSON object")
}

/// An argument of `what` that is no JSON.
pub fn not_json(what: &str) -> String {
    format!("{what} is not valid JSON")
}
