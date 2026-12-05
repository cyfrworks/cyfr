// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The model reagents: one crate, built once for each provider. Each build
//! exports `model:chat/chat@1.0.0` (`wit/chat.wit`), the interface's
//! `chat`, `describe` and `models`, and imports what CYFR offers a
//! reagent. A Cargo feature picks the provider: `openai`, OpenAI's
//! Responses API, or `openrouter`, OpenRouter's Chat Completions API.
//!
//! What the two share is here and in `chat`, `stream` and `ids`; what each
//! has alone is its own module. Every request names the need `api_key` as
//! its connection, so CYFR attaches the key and the reagent never holds
//! it. Whatever the provider answers, the reagent answers it as its
//! result: a provider's refusal is `declined`, never CYFR's error.

#[cfg(not(any(feature = "openai", feature = "openrouter")))]
compile_error!("a build names its provider: --features openai or --features openrouter");
#[cfg(all(feature = "openai", feature = "openrouter"))]
compile_error!("a build is one provider's reagent: openai or openrouter, not both");

wit_bindgen::generate!({ path: "wit", world: "model-reagent", generate_all });

mod chat;
mod host;
mod ids;
mod stream;

#[cfg(feature = "openai")]
mod openai;
#[cfg(feature = "openai")]
use openai as provider;
#[cfg(feature = "openrouter")]
mod openrouter;
#[cfg(feature = "openrouter")]
use openrouter as provider;

#[cfg(test)]
mod form;
#[cfg(test)]
mod testing;

use exports::model::chat::chat::{Declined, Description, Guest, Model, Request, Response};

struct Reagent;

impl Guest for Reagent {
    async fn chat(request: Request) -> Result<Response, Declined> {
        chat::chat(&host::Cyfr::new(), request).await
    }

    async fn describe(model: Option<String>) -> Result<Description, Declined> {
        chat::describe(&host::Cyfr::new(), model).await
    }

    async fn models() -> Result<Vec<Model>, Declined> {
        chat::models(&host::Cyfr::new()).await
    }
}

export!(Reagent);
