// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The index of what is generated into this crate. The build script finds
//! the fragments, so adding a family touches nothing here.

/// The digest of the catalog all of it is generated from.
#[path = "gen/catalog_digest.rs"]
mod catalog_digest;
#[path = "gen/roster.rs"]
pub(crate) mod roster;

pub(crate) use catalog_digest::CATALOG_DIGEST;

#[cfg(test)]
mod tests {
    use prima::digest::Digest;
    use prima::testkit::own_vectors;
    use prima::{jcs, json};

    use super::CATALOG_DIGEST;

    /// `contracts/vectors/catalog_digest.json`, as a home reads it: it has no
    /// catalog to project, and holds what is hashed to its digest by the same
    /// codecs that every other digest of the home's is made with. That the
    /// constant is the catalog's is `contracts-gen check`'s to hold.
    #[test]
    fn a_catalogs_digest_is_that_of_its_canonical_projection() {
        let vectors = own_vectors("catalog_digest");
        vectors.assert_sections(
            &["projection", "digest"],
            // The generator reads these, which alone has the catalog.
            &["catalog", "keeps", "changes"],
        );
        let projection = vectors.section("projection").to_string();
        let projection = json::read(projection.as_bytes()).unwrap();
        let hashed = Digest::of(jcs::canonical(&projection).unwrap().as_bytes());
        assert_eq!(hashed.to_string(), *vectors.section("digest"));
        assert!(Digest::parse(CATALOG_DIGEST).is_ok());
    }
}
