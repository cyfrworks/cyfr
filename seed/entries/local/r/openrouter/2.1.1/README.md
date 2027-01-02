# OpenRouter

A reagent for the models OpenRouter reaches, through its Chat Completions API (`openrouter.ai`).

## The interface

It exports `model:chat/chat@1.0.0`, the same interface as the openai reagent, whose entry holds its WIT (`seed/entries/local/r/openai/2.1.1/src/wit/chat.wit`). Its three functions:

- `chat` answers a request whole. While it runs, the answer streams on the run's events: `text.delta`, `tool_call.start`, `tool_call.delta`, `tool_call.end`, `usage`, `stop`, and `declined` when the model or its provider does not answer.
- `describe` says what the reagent can do, without a key. Asked about a model, it adds that model's context window and output ceiling from OpenRouter's model listing, and declines a model the listing does not hold as `unknown-model`.
- `models` lists OpenRouter's models, with the limits the listing reports. Both ask with your key, so without one that fits nothing is listed. OpenRouter lists its models to any key, a made-up one included, so a listing proves nothing of the key; a chat refused for its key says so in OpenRouter's words.

A provider's refusal is the result's `declined` case, part of the reagent's answer, never CYFR's error. A request that sets no `max-tokens` is sent 16,384, the default `describe` reports. Each tool is sent with `strict` off, so the model may leave out what the tool doesn't require. The `web_search` provider tool is OpenRouter's `web` plugin.

## The source

This entry has no source of its own. It is built from the openai entry's crate (`seed/entries/local/r/openai/2.1.1/src`) with `--features openrouter`, and its build stamp names that source and that feature. This provider's mapping is in that crate's `src/openrouter.rs`.

## Where it asks

One default may be changed: `base_url`, `https://openrouter.ai/api/v1` as it ships. It is an address that starts with `https://`, and has no port; a `/` at its end makes no difference. The reagent adds `/chat/completions` and `/models` to it. Its manifest names that address's host as the only one its requests and the key go to, so another address needs a key whose own destination is that host. Each request asks first, as any use of a key does.

## Credentials

The reagent declares one need, `api_key`. A person stores a key of theirs under **Settings → Credentials**, with the host it may be sent to: `openrouter.ai`, or that of the address they changed `base_url` to. Every request the reagent makes names the need as its `connection`. CYFR looks for a key whose own destination covers the request, asks the person whether it may be used, and attaches it as `Authorization: Bearer {value}`, so the reagent never holds it. With no key that fits, `chat`, `models` and `describe` of a model are declined `secret-denied`.
