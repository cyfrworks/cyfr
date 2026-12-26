// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether a request may be pinned at all, before its person is asked and
//! before anything is looked up, and what one that carries a credential may
//! say itself.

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

/// The headers that have an answer come in parts. The teller masks an answer
/// that comes whole: of a credential that is echoed in two, it finds
/// neither.
const IN_PARTS: [&str; 3] = ["range", "if-range", "request-range"];

/// Whether the header `name` asks for a part of an answer.
pub(crate) fn asks_for_a_part(name: &str) -> bool {
    IN_PARTS.iter().any(|part| name.eq_ignore_ascii_case(part))
}

/// Whether an answer of `status` with `headers` is a part, asked for or not.
pub(crate) fn is_a_part(status: u16, headers: &[(String, String)]) -> bool {
    let says_so = |(name, _): &(String, String)| name.eq_ignore_ascii_case("content-range");
    status == 206 || headers.iter().any(says_so)
}

/// The name one member of a query has as whoever reads it may read it:
/// decoded, and without case or the space around it. None where it does not
/// decode.
fn named(member: &str) -> Option<String> {
    let name = member.split('=').next()?;
    let mut bytes = Vec::with_capacity(name.len());
    let mut rest = name.bytes();
    while let Some(byte) = rest.next() {
        bytes.push(match byte {
            b'+' => b' ',
            b'%' => {
                let mut digit = || char::from(rest.next()?).to_digit(16);
                let (high, low) = (digit()?, digit()?);
                u8::try_from(high * 16 + low).ok()?
            }
            byte => byte,
        });
    }
    Some(String::from_utf8(bytes).ok()?.trim().to_lowercase())
}

/// Whether `query` has a parameter of its own that may be read as `name`,
/// where the home places a credential: in any case, encoded or not, once or
/// often, or as a list of that name. One that cannot be read may be it.
pub(crate) fn fills(query: &str, name: &str) -> bool {
    let name = name.trim().to_lowercase();
    query.split(['&', ';']).any(|member| {
        named(member).is_none_or(|own| {
            let list = own.split('[').next().unwrap_or_default().trim_end();
            own == name || list == name
        })
    })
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
    fn a_parameter_is_the_credential_s_however_it_is_spelled() {
        for query in [
            "key",
            "key=",
            "a=1&key=2",
            "a;KEY=2",
            "%6b%65%79=1",
            "%4Bey=1",
            "+key+=1",
            "key[]=1",
            "key[a]=1",
            "%6bey%5B0%5D=1",
            "a%=1",
            "a%4=1",
            "a%zz=1",
            "%ff=1",
            "a%+1=1",
        ] {
            assert!(fills(query, "key"), "{query}");
        }
        for query in [
            "", "a=key", "keys=1", "akey=1", "a=%", "a[key]=1", "k%20ey=1",
        ] {
            assert!(!fills(query, "key"), "{query}");
        }
        assert!(fills("FILTER[key]=1", "filter[Key]"));
        assert!(!fills("filter[other]=1", "filter[key]"));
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
