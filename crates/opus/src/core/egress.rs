// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether a request may be pinned at all, before its person is asked and
//! before anything is looked up.

use prima::locus::authority::Egress;
use prima::net;

use crate::core::Url;

/// Whether a manifest's `egress` reaches `url`, or the name of what refuses
/// it. A redirect's hop is `from` the request that was answered with it: one
/// to another origin would carry that request's credentials there, and is
/// refused whether or not the manifest reaches it.
pub(crate) fn reaches(egress: &Egress, url: &Url, from: Option<&Url>) -> Result<(), &'static str> {
    if from.is_some_and(|from| !from.same_origin(url)) {
        return Err("redirect_credentials");
    }
    let scheme = egress.schemes.iter().any(|scheme| scheme == url.scheme);
    (scheme && net::domain_allowed(url.name(), &egress.domains))
        .then_some(())
        .ok_or("domain")
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use prima::json;
    use prima::locus::host_api::{PinPurpose, read_call, read_egress_pin};
    use prima::testkit::{text, vectors};

    use super::*;

    fn egress(domains: Vec<String>) -> Egress {
        Egress {
            domains,
            methods: vec!["GET".to_owned()],
            schemes: vec!["https".to_owned(), "http".to_owned()],
            private_ips: Vec::new(),
        }
    }

    /// The calls one attempt makes, in order: a hop is held to the request
    /// its pin was given to.
    #[test]
    fn a_first_request_is_held_to_the_domains_and_a_hop_to_its_origin() {
        let vectors = vectors("host_api");
        let mut pinned = BTreeMap::new();
        for case in vectors.cases("egress_policy_cases") {
            let named = text(&case["name"]);
            let callback = prima::locus::host_api::Callback::EgressPin;
            let args = read_call(callback, text(&case["body"]).as_bytes()).unwrap();
            let request = read_egress_pin(&args).unwrap();
            let url = Url::parse(&request.url).unwrap();
            let domains = case["domains"].as_array().unwrap();
            let egress = egress(domains.iter().map(|it| text(it).to_owned()).collect());
            let from: Option<&Url> = match &request.purpose {
                PinPurpose::Redirect { from } => Some(&pinned[from]),
                PinPurpose::Fetch | PinPurpose::Stream => None,
            };

            let expect = &case["expect"];
            let allowed = net::domain_allowed(url.name(), &egress.domains);
            assert_eq!(expect["domain_allowed"], allowed, "{named}");
            let origin = from.map(|from| from.same_origin(&url));
            assert_eq!(
                expect.get("same_origin").and_then(|it| it.as_bool()),
                origin
            );

            let answer = json::read(text(&case["answer"]).as_bytes()).unwrap();
            let refused = answer.get("error").and_then(json::Value::as_text);
            let reached = reaches(&egress, &url, from);
            assert_eq!(reached.err(), refused, "{named}");
            if let Some(pin) = answer.get("ok") {
                let id = pin.get("id").and_then(json::Value::as_text).unwrap();
                pinned.insert(id.to_owned(), url);
            }
        }
        // A hop elsewhere is told so though the manifest does not reach it.
        let first = Url::parse("https://api.example.test/v1").unwrap();
        let hop = Url::parse("http://login.other.test/session").unwrap();
        let egress = egress(vec!["api.example.test".to_owned()]);
        assert_eq!(reaches(&egress, &hop, None), Err("domain"));
        assert_eq!(
            reaches(&egress, &hop, Some(&first)),
            Err("redirect_credentials")
        );
    }

    #[test]
    fn a_scheme_the_manifest_does_not_name_is_not_reached() {
        let mut only = egress(vec!["*".to_owned()]);
        only.schemes = vec!["https".to_owned()];
        let url = |text| Url::parse(text).unwrap();
        assert_eq!(reaches(&only, &url("https://a.test/"), None), Ok(()));
        assert_eq!(reaches(&only, &url("http://a.test/"), None), Err("domain"));
        let nothing = Egress::default();
        assert_eq!(
            reaches(&nothing, &url("https://a.test/"), None),
            Err("domain")
        );
    }
}
