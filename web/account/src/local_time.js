// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The one form of a time a person reads on the pages they open after
// signing in (Settings, Security and the account pages): the day, month,
// year, hour and minute in the browser's own time zone, with that zone
// named, so a time never reads as another zone's.

const FORM = {day: "numeric", month: "short", year: "numeric", hour: "numeric", minute: "2-digit", timeZoneName: "short"}

/**
 * `at` (a Date, or anything `new Date` reads) as a person reads it, in
 * `locale` (the browser's own when undefined) and the browser's time zone,
 * to the second when `seconds` (where the second tells one thing from
 * another, as two terminals of one program); `null` for a value that names
 * no time.
 */
export function shownTime(at, locale = undefined, seconds = false) {
  const date = at instanceof Date ? at : new Date(at)
  if (Number.isNaN(date.getTime())) return null
  return date.toLocaleString(locale, seconds ? {...FORM, second: "2-digit"} : FORM)
}
