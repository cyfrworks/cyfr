// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a text means, as numbers: two texts that mean alike are near each
//! other. A home without an embedder finds by words alone.

use std::time::Duration;

use prima::task::BoxFuture;
use prima::{Refusal, ScopeId};

/// The most numbers one meaning is.
const MAX_DIMENSIONS: usize = 4_096;

/// What says what a text means. Neither what is remembered nor finding it
/// waits for one that fails: both go on by words.
pub trait Embedder: Send + Sync {
    /// Its name and its version: what two of them say is not compared.
    fn id(&self) -> &str;

    /// What `text` means, of something in `whose` rows or asked for there.
    fn embed<'a>(
        &'a self,
        whose: ScopeId,
        text: &'a str,
    ) -> BoxFuture<'a, Result<Vec<f32>, Refusal>>;
}

/// What one embedder says a text means, of length one.
#[derive(Clone, PartialEq)]
pub struct Meaning {
    embedder: String,
    vector: Vec<f32>,
}

prima::lengths_only! { Meaning { vector } }

impl Meaning {
    /// None of numbers that point nowhere, and of more than anyone says.
    pub fn new(embedder: &str, vector: &[f32]) -> Option<Self> {
        if vector.len() > MAX_DIMENSIONS {
            return None;
        }
        let length = vector.iter().map(|it| f64::from(*it).powi(2)).sum::<f64>();
        let length = length.sqrt();
        if !length.is_finite() || length <= 0.0 {
            return None;
        }
        let unit = |it: &f32| (f64::from(*it) / length) as f32;
        Some(Self {
            embedder: embedder.to_owned(),
            vector: vector.iter().map(unit).collect(),
        })
    }

    /// What `embedder` says of `text`, if it says anything within `within`.
    pub(crate) async fn of(
        embedder: &dyn Embedder,
        whose: ScopeId,
        text: &str,
        within: Duration,
    ) -> Option<Self> {
        let said = tokio::time::timeout(within, embedder.embed(whose, text));
        Self::new(embedder.id(), &said.await.ok()?.ok()?)
    }

    pub(crate) fn embedder(&self) -> &str {
        &self.embedder
    }

    pub(crate) fn bytes(&self) -> Vec<u8> {
        self.vector.iter().flat_map(|it| it.to_le_bytes()).collect()
    }

    /// How near `other` is, as `bytes` wrote it: 1 for the same, and none for
    /// one of another size.
    pub(crate) fn nearness(&self, other: &[u8]) -> Option<f32> {
        let (numbers, rest) = other.as_chunks::<4>();
        if numbers.len() != self.vector.len() || !rest.is_empty() {
            return None;
        }
        let pairs = self.vector.iter().zip(numbers);
        Some(pairs.map(|(a, b)| a * f32::from_le_bytes(*b)).sum())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_meaning_is_nearest_to_itself() {
        let one = Meaning::new("test", &[3.0, 4.0]).unwrap();
        let other = Meaning::new("test", &[4.0, -3.0]).unwrap();
        assert!((one.nearness(&one.bytes()).unwrap() - 1.0).abs() < 1e-6);
        assert!(one.nearness(&other.bytes()).unwrap().abs() < 1e-6);
        let of_three = Meaning::new("test", &[1.0, 0.0, 0.0]).unwrap();
        assert_eq!(one.nearness(&of_three.bytes()), None);
        assert_eq!(one.nearness(&[0; 7]), None);
    }

    #[test]
    fn numbers_that_point_nowhere_are_no_meaning() {
        for nowhere in [&[][..], &[0.0, 0.0], &[f32::NAN], &[f32::INFINITY, 1.0]] {
            assert!(Meaning::new("test", nowhere).is_none());
        }
        assert!(Meaning::new("test", &vec![1.0; MAX_DIMENSIONS + 1]).is_none());
    }
}
