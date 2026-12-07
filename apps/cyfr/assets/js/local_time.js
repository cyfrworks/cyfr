// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The one form of a time a person reads on the pages they open after
// signing in (Settings, Devices and the account pages): the day, month,
// year, hour and minute in the browser's own time zone, with that zone
// named, so a time never reads as another zone's.

const FORM = {day: "numeric", month: "short", year: "numeric", hour: "numeric", minute: "2-digit", timeZoneName: "short"}

/**
 * `at` (a Date, or anything `new Date` reads) as a person reads it, in
 * `locale` (the browser's own when undefined) and the browser's time zone;
 * `null` for a value that names no time.
 */
export function shownTime(at, locale = undefined) {
  const date = at instanceof Date ? at : new Date(at)
  return Number.isNaN(date.getTime()) ? null : date.toLocaleString(locale, FORM)
}
