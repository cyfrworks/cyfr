# OpenRouter

A reagent for the models OpenRouter reaches, through its Chat Completions API (`openrouter.ai`).

## The interface

It exports `model:chat/chat@1.0.0`, the same interface as the openai reagent, whose entry holds its WIT (`seed/entries/local/r/openai/2.0.3/src/wit/chat.wit`). Its three functions:

- `chat` answers a request whole. While it runs, the answer streams on the run's events: `text.delta`, `tool_call.start`, `tool_call.delta`, `tool_call.end`, `usage`, `stop`, and `declined` when the model or its provider does not answer.
- `describe` says what the reagent can do, without a key. Asked about a model, it adds that model's context window and output ceiling from OpenRouter's model listing, which needs no key, and declines a model the listing does not hold as `unknown-model`.
- `models` lists OpenRouter's models, with the limits the listing reports. The listing needs no key: OpenRouter lists its models to any key, a made-up one included, so a listing proves nothing of the key; a chat refused for its key says so in OpenRouter's words.

A provider's refusal is the result's `declined` case, part of the reagent's answer, never CYFR's error. A request that sets no `max-tokens` is sent 16,384, the default `describe` reports. The `web_search` provider tool is OpenRouter's `web` plugin.

## The source

This entry has no source of its own. It is built from the openai entry's crate (`seed/entries/local/r/openai/2.0.3/src`) with `--features openrouter`, and its build stamp names that source and that feature. This provider's mapping is in that crate's `src/openrouter.rs`.

## Credentials

The reagent declares one need, `api_key`, which a person binds to a key of theirs in the reagent's grant sheet. Every request it makes names that need as its `connection`. CYFR attaches the bound key as `Authorization: Bearer {value}`, and only to a request the key's destination admits, so the reagent never holds the key. With no key bound, `chat` and `models` are declined `secret-denied`.
