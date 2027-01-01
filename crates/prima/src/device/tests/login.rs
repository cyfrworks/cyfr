// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `login_directory.json`.

use crate::identity::grammar::Address;
use crate::testkit::{text, vectors};

use crate::device::login::{ATTRIBUTE, PATH, Unnamed, read, value};

fn page(directory: &str) -> String {
    let named = value(&Address::parse(directory).unwrap());
    format!("<!doctype html><html lang=\"en\" {ATTRIBUTE}=\"{named}\"><body></body></html>")
}

#[test]
fn a_directory_is_named_once_and_read_back() {
    let vectors = vectors("login_directory");
    vectors.assert_sections(
        &[
            "path",
            "attribute",
            "rendered",
            "pages",
            // What the file says of itself.
            "description",
        ],
        // The home's own answer.
        &["unsaid"],
    );
    assert_eq!(vectors.section("path"), PATH);
    assert_eq!(vectors.section("attribute"), ATTRIBUTE);
    let rendered = vectors.texts("rendered");
    assert_eq!(rendered.len(), 4);
    for directory in rendered {
        assert_eq!(value(&Address::parse(directory).unwrap()), directory);
        assert_eq!(read(&page(directory)).unwrap().as_str(), directory);
    }
    // What an attribute cannot hold as itself.
    let escaped = "https://a.example/a&b'c";
    assert_eq!(
        value(&Address::parse(escaped).unwrap()),
        "https://a.example/a&amp;b&#39;c"
    );
    assert_eq!(read(&page(escaped)).unwrap().as_str(), escaped);
}

#[test]
fn each_page_names_its_directory_or_none() {
    let vectors = vectors("login_directory");
    let pages = vectors.cases("pages");
    assert_eq!(pages.len(), 15);
    let mut named = 0;
    for case in pages {
        let read = read(text(&case["html"]));
        if let Some(refused) = case.get("refused") {
            let why = read.unwrap_err();
            assert_eq!(why.name(), text(refused), "{}", case["name"]);
            continue;
        }
        named += 1;
        let directory = read.unwrap_or_else(|why| panic!("{}: {why:?}", case["name"]));
        assert_eq!(directory.as_str(), text(&case["directory"]));
        assert_eq!(directory.home().as_str(), text(&case["origin"]));
    }
    assert_eq!(named, 6);
}

/// What HTML takes for an attribute, and what only looks like one.
#[test]
fn an_attribute_is_what_html_takes_for_one() {
    let on = |before: &str, after: &str| {
        read(&format!(
            "{before}<p data-account-directory=\"https://a.example\">{after}"
        ))
    };
    let own = "<b data-account-directory=x>";
    for before in [
        format!("<!--{own}-->"),
        format!("<!-- > -- {own} --!>"),
        "<!-->".to_owned(),
        "<!--->".to_owned(),
        "<!---->".to_owned(),
        format!("<!doctype {}>", &own[1..own.len() - 1]),
        "<? data-account-directory=x >".to_owned(),
        "</ data-account-directory=x >".to_owned(),
        "</b data-account-directory=x>".to_owned(),
        format!("<script>'{own}'</script>"),
        format!("<script><!--<script>{own}</script>{own}--></script>"),
        "<script><!--></script>".to_owned(),
        format!("<STYLE>{own}</styles></Style >"),
        format!("<title>{own}</title/>"),
        "1 < 2 <3 <<".to_owned(),
        "<a b='data-account-directory=x' =data-account-directory=x c>".to_owned(),
        "<a data-account-directory-x=y xdata-account-directory=z>".to_owned(),
    ] {
        let read = on(&before, "").map(|it| it.as_str().to_owned());
        assert_eq!(read.as_deref(), Ok("https://a.example"), "{before}");
    }
    for twice in [
        own,
        "<b DATA-Account-Directory = 'x'>",
        "<b/data-account-directory>",
        "<b a=b data-account-directory/>",
        "<!-->data<b data-account-directory>-->",
        "<script></scripts><!-- </script><b data-account-directory>",
        "<b x=\"\"data-account-directory>",
    ] {
        assert_eq!(on(twice, ""), Err(Unnamed::Duplicate), "{twice}");
        assert_eq!(on("", twice), Err(Unnamed::Duplicate), "{twice}");
    }
    // A page that ends within a tag has not that tag, and an element has an
    // attribute once, as it was given first.
    let cut = "<b data-account-directory=x";
    assert!(on("", cut).is_ok());
    assert_eq!(read(cut), Err(Unnamed::Missing));
    let first = "<b data-account-directory=https://a.example data-account-directory=x>";
    assert_eq!(read(first).unwrap().as_str(), "https://a.example");
    for value in [
        "https://a.example/&colon;",
        "https://a.example/a&b",
        "https://a.example/&#47;",
        "",
    ] {
        let page = format!("<b data-account-directory=\"{value}\">");
        assert_eq!(read(&page), Err(Unnamed::Invalid), "{value}");
    }
}
