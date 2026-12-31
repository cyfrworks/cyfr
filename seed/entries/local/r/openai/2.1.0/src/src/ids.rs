// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A model id a caller names: refused before any request unless it keeps
//! to a strict grammar.

/// The longest identifier accepted, in bytes.
pub const MAX_LEN: usize = 128;

/// Whether `id` is 1 to `MAX_LEN` ASCII letters, digits, `.`, `_` and `-`,
/// and the characters of `also` a provider's own ids use, with no empty,
/// `.` or `..` segment between slashes.
pub fn valid(id: &str, also: &[char]) -> bool {
    id.len() <= MAX_LEN
        && id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') || also.contains(&c))
        && id.split('/').all(|segment| !matches!(segment, "" | "." | ".."))
}

#[cfg(test)]
mod tests {
    use super::*;

    const OPENROUTER: &[char] = &['/', ':', '~'];

    #[test]
    fn an_identifier_keeps_to_the_grammar_or_is_refused() {
        for id in ["claude-sonnet-4-6", "grok-build-0.1", "msgbatch_01Hk", "a..b", "x"] {
            assert!(valid(id, &[]), "{id}");
        }
        assert!(valid("vendor/model:free", &['/', ':']));
        assert!(valid(&"a".repeat(MAX_LEN), &[]));
        for id in [
            "openai/gpt-6-astra",
            "meta-llama/llama-3.3-70b-instruct:free",
            "~anthropic/claude-sonnet-latest",
            "openrouter/auto",
        ] {
            assert!(valid(id, OPENROUTER), "{id}");
        }

        for id in [
            "",
            ".",
            "..",
            "../messages",
            "%2e%2e",
            "%2E%2E/messages",
            "model?alt=json",
            "model#frag",
            "model name",
            " model",
            "model\t",
            "model\n",
            "vendor/model",
            "model:countTokens",
            "modèle",
        ] {
            assert!(!valid(id, &[]), "{id:?}");
        }
        for id in [
            "../models",
            "vendor/../model",
            "vendor/./model",
            "/model",
            "vendor/",
            "vendor//model",
            "%2e%2e/models",
            "vendor%2Fmodel",
            "vendor/model?x=1",
            "vendor/model#frag",
            "vendor/model name",
            " vendor/model",
            "vendor/model\n",
            "@preset/mine",
        ] {
            assert!(!valid(id, OPENROUTER), "{id:?}");
        }
        assert!(!valid(&"a".repeat(MAX_LEN + 1), &[]));
        assert!(!valid(&"a".repeat(MAX_LEN + 1), OPENROUTER));
    }
}
