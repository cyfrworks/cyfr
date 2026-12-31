// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The members of a glTF description, each read as what the schema of glTF
//! says it is. One that may be left out is none where it is, and one that is
//! there and is something else refuses the file.

use std::ops::RangeInclusive;

use prima::Refusal;
use prima::json::MAX_SAFE_INTEGER;

use super::json::Json;
use super::refuse::MALFORMED;

pub(super) type Read<T> = Result<T, Refusal>;

/// Any number there is.
pub(super) const ANY: RangeInclusive<f64> = f64::MIN..=f64::MAX;
/// Any that is not below zero.
pub(super) const NOT_NEGATIVE: RangeInclusive<f64> = 0.0..=f64::MAX;
/// A share of a whole.
pub(super) const SHARE: RangeInclusive<f64> = 0.0..=1.0;

/// What has to be there.
pub(super) fn needed<T>(found: Option<T>) -> Read<T> {
    found.ok_or(MALFORMED)
}

/// The member `name`, where `of` has one, by what `read` makes of it.
pub(super) fn member<'a, T>(
    of: &'a Json<'a>,
    name: &str,
    read: impl FnOnce(&'a Json<'a>) -> Option<T>,
) -> Read<Option<T>> {
    of.get(name).map(|value| needed(read(value))).transpose()
}

/// An integer that is not negative, as far as a double holds every one. glTF
/// lets it be written with a fraction of nothing: `4.0`.
pub(super) fn as_whole(value: &Json<'_>) -> Option<u64> {
    let number = value.as_number()?;
    let is_whole = number.fract() == 0.0 && (0.0..=MAX_SAFE_INTEGER as f64).contains(&number);
    is_whole.then_some(number as u64)
}

/// `N` numbers, each within `range`.
pub(super) fn as_numbers<const N: usize>(
    value: &Json<'_>,
    range: &RangeInclusive<f64>,
) -> Option<[f64; N]> {
    let numbers = value.as_list()?.iter().map(|number| {
        let number = number.as_number()?;
        range.contains(&number).then_some(number)
    });
    let numbers: Option<Vec<f64>> = numbers.collect();
    numbers?.try_into().ok()
}

pub(super) fn as_object<'a>(value: &'a Json<'a>) -> Option<&'a Json<'a>> {
    value.as_object().map(|_| value)
}

/// The one of `among` that `value` is the place of.
pub(super) fn as_named<'b, T>(value: &Json<'_>, among: &'b [T]) -> Option<&'b T> {
    among.get(usize::try_from(as_whole(value)?).ok()?)
}

/// `value` as a place among `many`.
pub(super) fn as_place(value: &Json<'_>, many: usize) -> Option<usize> {
    let place = usize::try_from(as_whole(value)?).ok()?;
    (place < many).then_some(place)
}

pub(super) fn whole(of: &Json<'_>, name: &str) -> Read<Option<u64>> {
    member(of, name, as_whole)
}

pub(super) fn number(of: &Json<'_>, name: &str, range: &RangeInclusive<f64>) -> Read<Option<f64>> {
    let read = |value: &Json<'_>| value.as_number().filter(|number| range.contains(number));
    member(of, name, read)
}

pub(super) fn numbers<const N: usize>(
    of: &Json<'_>,
    name: &str,
    range: &RangeInclusive<f64>,
) -> Read<Option<[f64; N]>> {
    member(of, name, |value| as_numbers(value, range))
}

pub(super) fn text<'a>(of: &'a Json<'a>, name: &str) -> Read<Option<&'a str>> {
    member(of, name, Json::as_text)
}

/// A word that is one of `words`.
pub(super) fn word<'a>(of: &'a Json<'a>, name: &str, words: &[&str]) -> Read<Option<&'a str>> {
    member(of, name, |value| {
        value.as_text().filter(|word| words.contains(word))
    })
}

pub(super) fn flag(of: &Json<'_>, name: &str) -> Read<Option<bool>> {
    member(of, name, Json::as_bool)
}

pub(super) fn place(of: &Json<'_>, name: &str, many: usize) -> Read<Option<usize>> {
    member(of, name, |value| as_place(value, many))
}

pub(super) fn named<'b, T>(of: &Json<'_>, name: &str, among: &'b [T]) -> Read<Option<&'b T>> {
    member(of, name, |value| as_named(value, among))
}

pub(super) fn object<'a>(of: &'a Json<'a>, name: &str) -> Read<Option<&'a Json<'a>>> {
    member(of, name, as_object)
}

/// The members of the object `name`, whatever each is called. None of an
/// object that is not there.
pub(super) fn members<'a>(
    of: &'a Json<'a>,
    name: &str,
) -> Read<impl Iterator<Item = (&'a str, &'a Json<'a>)>> {
    let members = member(of, name, Json::as_object)?.unwrap_or_default();
    Ok(members.iter().map(|(name, value)| (&**name, value)))
}

/// The list `name`, which is empty where it is left out.
pub(super) fn list<'a>(of: &'a Json<'a>, name: &str) -> Read<&'a [Json<'a>]> {
    member(of, name, Json::as_list).map(Option::unwrap_or_default)
}

/// The objects of the list `name`.
pub(super) fn objects<'a>(of: &'a Json<'a>, name: &str) -> Read<&'a [Json<'a>]> {
    let list = list(of, name)?;
    let all = list.iter().all(|one| one.as_object().is_some());
    needed(all.then_some(list))
}

/// What `of` says under the extension `name`.
pub(super) fn extension<'a>(of: &'a Json<'a>, name: &str) -> Read<Option<&'a Json<'a>>> {
    match object(of, "extensions")? {
        Some(extensions) => object(extensions, name),
        None => Ok(None),
    }
}
