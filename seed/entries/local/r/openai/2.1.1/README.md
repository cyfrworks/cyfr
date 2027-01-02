# OpenAI

A reagent for OpenAI's models, through OpenAI's Responses API (`api.openai.com`).

## The interface

It exports `model:chat/chat@1.0.0`, whose WIT is `src/wit/chat.wit`. Any later model reagent can copy that file to speak the same interface. Its three functions:

- `chat` answers a request whole. While it runs, the answer streams on the run's events: `text.delta`, `tool_call.start`, `tool_call.delta`, `tool_call.end`, `usage`, `stop`, and `declined` when the model or its provider does not answer.
- `describe` says what the reagent can do, without a key. Asked about a model, it adds that model's context window and output ceiling from a table in `src/src/openai.rs` (OpenAI's model listing reports neither), and declines a model it does not know as `unknown-model`.
- `models` lists the models the key reaches.

A provider's refusal is the result's `declined` case, part of the reagent's answer, never CYFR's error. A request that sets no `max-tokens` is sent 16,384, the default `describe` reports. Each tool is sent with `strict` off, so the model may leave out what the tool doesn't require.

## The source

The source is one crate, `src/`, built for this reagent with `--features openai`. The openrouter reagent is built from the same source with `--features openrouter`. What the two share is in `src/src/chat.rs`, `stream.rs` and `ids.rs`; this provider's mapping is in `src/src/openai.rs`. Its library tests read the vector that every model reagent shares, `contracts/vectors/model_chat.json` in CYFR's repository, where `scripts/test-reagents.sh` puts it beside a copy of the crate and runs them for both builds.

## Where it asks

One default may be changed: `base_url`, `https://api.openai.com` as it ships. It is an address that starts with `https://`, and has no port; a `/` at its end makes no difference. The reagent adds `/v1/responses` and `/v1/models` to it. Its manifest names that address's host as the only one its requests and the key go to, so another address needs a key whose own destination is that host. Each request asks first, as any use of a key does.

## Credentials

The reagent declares one need, `api_key`. A person stores a key of theirs under **Settings → Credentials**, with the host it may be sent to: `api.openai.com`, or that of the address they changed `base_url` to. Every request the reagent makes names the need as its `connection`. CYFR looks for a key whose own destination covers the request, asks the person whether it may be used, and attaches it as `Authorization: Bearer {value}`, so the reagent never holds it. With no key that fits, `chat` and `models` are declined `secret-denied`.
