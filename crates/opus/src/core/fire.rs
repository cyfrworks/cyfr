// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! When something is due: once, or as five fields say, by a clock at a fixed
//! distance from UTC. Every time is in Unix milliseconds.

const MINUTE_MS: i64 = 60_000;
const DAY_MS: i64 = 24 * 60 * MINUTE_MS;
/// How far ahead a time is looked for: two leap days are eight years apart
/// where a century's year is none.
const DAYS_AHEAD: i64 = 8 * 366;
/// The farthest a clock is from UTC, in minutes.
const FARTHEST: i64 = 14 * 60;

/// When a schedule or a feed is due.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Due {
    Cron(Cron),
    /// Once, at this time.
    At(u64),
}

/// The five fields, each the values it admits as bits.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Cron {
    minutes: u64,
    hours: u64,
    days: u64,
    months: u64,
    weekdays: u64,
    /// How far its clock is from UTC.
    zone_ms: i64,
}

/// The values from `least` to `most`, a bit each.
const fn all(least: u32, most: u32) -> u64 {
    (u64::MAX >> (63 - most)) & (u64::MAX << least)
}

fn number(text: &str) -> Option<u32> {
    let digits = !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit());
    digits.then(|| text.parse().ok())?
}

/// One field: values, ranges and steps, with commas between them.
fn field(text: &str, least: u32, most: u32) -> Option<u64> {
    let part = |part: &str| -> Option<u64> {
        let (range, step) = match part.split_once('/') {
            Some((range, step)) => (range, number(step).filter(|step| *step > 0)?),
            None => (part, 1),
        };
        let (from, to) = match range.split_once('-') {
            _ if range == "*" => (least, most),
            Some((from, to)) => (number(from)?, number(to)?),
            // A step is of a range, and one value has none.
            None if part.contains('/') => return None,
            None => (number(range)?, number(range)?),
        };
        if from < least || to > most || from > to {
            return None;
        }
        let step = usize::try_from(step).ok()?;
        Some((from..=to).step_by(step).fold(0, |bits, at| bits | 1 << at))
    };
    let mut parts = text.split(',').map(part);
    parts.try_fold(0, |bits, part| Some(bits | part?))
}

const fn has(bits: u64, at: i64) -> bool {
    bits & (1 << at) != 0
}

impl Cron {
    /// Reads minute, hour, day, month and day of the week, by a clock `zone`
    /// minutes from UTC. None for what is no such thing.
    pub(crate) fn read(expression: &str, zone: i64) -> Option<Self> {
        let fields: Vec<&str> = expression.split_whitespace().collect();
        let [minutes, hours, days, months, weekdays] = fields.as_slice() else {
            return None;
        };
        // Sunday is 0, and 7 is another name for it.
        let weekdays = field(weekdays, 0, 7)?;
        let sunday = u64::from(has(weekdays, 7));
        Some(Self {
            minutes: field(minutes, 0, 59)?,
            hours: field(hours, 0, 23)?,
            days: field(days, 1, 31)?,
            months: field(months, 1, 12)?,
            weekdays: weekdays & all(0, 6) | sunday,
            zone_ms: (-FARTHEST..=FARTHEST)
                .contains(&zone)
                .then(|| zone * MINUTE_MS)?,
        })
    }

    /// Whether it is due at some time of `day`. Where both day fields leave
    /// some out, a day that either names is one.
    fn on(&self, day: i64) -> bool {
        let (_, month, date) = civil(day);
        let weekday = weekday(day);
        let (dated, named) = (has(self.days, date), has(self.weekdays, weekday));
        let either = self.days != all(1, 31) && self.weekdays != all(0, 6);
        has(self.months, month)
            && if either {
                dated || named
            } else {
                dated && named
            }
    }

    /// The first minute of a day it is due in, from `least` on.
    fn at(&self, least: i64) -> Option<i64> {
        let mut minutes = least..24 * 60;
        minutes.find(|minute| has(self.hours, minute / 60) && has(self.minutes, minute % 60))
    }

    fn next(&self, after: i64) -> Option<i64> {
        let first = (after + self.zone_ms).div_euclid(MINUTE_MS) + 1;
        let (today, minute) = (first.div_euclid(24 * 60), first.rem_euclid(24 * 60));
        let mut days = today..=today + DAYS_AHEAD;
        let found = days.find_map(|day| {
            let least = if day == today { minute } else { 0 };
            let minute = self.on(day).then(|| self.at(least))??;
            Some(day * DAY_MS + minute * MINUTE_MS)
        });
        found.map(|local| local - self.zone_ms)
    }
}

/// The first time after `after` that `due` names. None when it names none.
pub(crate) fn next(due: &Due, after: u64) -> Option<u64> {
    match due {
        Due::At(at) => (*at > after).then_some(*at),
        Due::Cron(cron) => {
            let next = cron.next(i64::try_from(after).ok()?)?;
            u64::try_from(next).ok()
        }
    }
}

/// Times that were fired in unbroken order: the first of them, the last, and
/// every one that `due` names between the two.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Fired {
    pub(crate) first: u64,
    pub(crate) last: u64,
    pub(crate) due: Due,
}

impl Fired {
    /// Whether `at` is one of them.
    pub(crate) fn has(&self, at: u64) -> bool {
        let names = || next(&self.due, at.saturating_sub(1)) == Some(at);
        at == self.first || at == self.last || (self.first < at && at < self.last && names())
    }

    /// Whether `at`, as `due` names it, is the very next after the last of
    /// them, and one of them once it is fired.
    pub(crate) fn goes_on(&self, due: &Due, at: u64) -> bool {
        self.due == *due && next(due, self.last) == Some(at)
    }
}

/// The year, the month and the day of the month that is `days` after the
/// first of 1970, by the Gregorian calendar.
fn civil(days: i64) -> (i64, i64, i64) {
    // Counted from the first of March of the year 0, so that a leap day is
    // the last of its year, in eras of 400 years.
    let days = days + 719_468;
    let (era, of_era) = (days.div_euclid(146_097), days.rem_euclid(146_097));
    let year = (of_era - of_era / 1_460 + of_era / 36_524 - of_era / 146_096) / 365;
    let of_year = of_era - (365 * year + year / 4 - year / 100);
    let from_march = (5 * of_year + 2) / 153;
    let day = of_year - (153 * from_march + 2) / 5 + 1;
    let month = (from_march + 2) % 12 + 1;
    (year + era * 400 + i64::from(month <= 2), month, day)
}

/// The day of the week that is `days` after the first of 1970, a Thursday:
/// Sunday is 0.
const fn weekday(days: i64) -> i64 {
    (days + 4).rem_euclid(7)
}

const WEEKDAYS: [&str; 7] = [
    "Sunday",
    "Monday",
    "Tuesday",
    "Wednesday",
    "Thursday",
    "Friday",
    "Saturday",
];
const MONTHS: [&str; 12] = [
    "January",
    "February",
    "March",
    "April",
    "May",
    "June",
    "July",
    "August",
    "September",
    "October",
    "November",
    "December",
];

/// The word of `of` at `place`, counted from 0.
fn word(of: &[&'static str], place: i64) -> &'static str {
    let place = usize::try_from(place).ok();
    place.and_then(|at| of.get(at).copied()).unwrap_or_default()
}

/// How far a clock is from UTC, as a person reads it.
pub(crate) fn zone_said(zone: i64) -> String {
    let ahead = if zone < 0 { '-' } else { '+' };
    let zone = zone.unsigned_abs();
    format!("UTC{ahead}{:02}:{:02}", zone / 60, zone % 60)
}

/// `at`, to the minute, as a person reads it by a clock `zone` minutes from
/// UTC: `Thursday, 31 December 2026, 11:34 at UTC+08:00`.
pub fn by_clock(at: u64, zone: i64) -> String {
    let at = i64::try_from(at).unwrap_or(i64::MAX);
    let local = at.saturating_add(zone.saturating_mul(MINUTE_MS));
    let (days, minutes) = (
        local.div_euclid(DAY_MS),
        local.rem_euclid(DAY_MS) / MINUTE_MS,
    );
    let (year, month, day) = civil(days);
    let weekday = word(&WEEKDAYS, weekday(days));
    let month = word(&MONTHS, month - 1);
    let (hour, minute) = (minutes / 60, minutes % 60);
    let zone = zone_said(zone);
    format!("{weekday}, {day} {month} {year}, {hour:02}:{minute:02} at {zone}")
}

/// How often `expression` is due, in words, where it says no more than an hour
/// and a minute of every day, of Monday to Friday or of one day of the week, or
/// a minute of every hour. None for any other.
pub(crate) fn often(expression: &str) -> Option<String> {
    let fields: Vec<&str> = expression.split_whitespace().collect();
    let [minute, hour, "*", "*", weekday] = fields.as_slice() else {
        return None;
    };
    let minute = number(minute).filter(|it| *it < 60)?;
    if (*hour, *weekday) == ("*", "*") {
        return Some(format!("Every hour at minute {minute}"));
    }
    let hour = number(hour).filter(|it| *it < 24)?;
    let days = match *weekday {
        "*" => "Every day".to_owned(),
        "1-5" => "Monday to Friday".to_owned(),
        // Sunday is 0, and 7 is another name for it.
        day => {
            let day = number(day).filter(|it| *it <= 7)?;
            format!("Every {}", word(&WEEKDAYS, i64::from(day % 7)))
        }
    };
    Some(format!("{days} at {hour:02}:{minute:02}"))
}

/// `at` as an ISO 8601 time in UTC, to the millisecond.
pub fn utc(at: u64) -> String {
    let at = i64::try_from(at).unwrap_or(i64::MAX);
    let (year, month, day) = civil(at.div_euclid(DAY_MS));
    let of_day = at.rem_euclid(DAY_MS);
    let (minutes, ms) = (of_day / MINUTE_MS, of_day % MINUTE_MS);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{:03}Z",
        minutes / 60,
        minutes % 60,
        ms / 1_000,
        ms % 1_000
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The Unix milliseconds of a time in UTC, found the slow way: a day at
    /// a time from 1970.
    fn at(text: &str) -> u64 {
        let part = |from: usize, to: usize| -> i64 { text[from..to].parse().unwrap() };
        let date = (part(0, 4), part(5, 7), part(8, 10));
        let day = (0..).find(|day| civil(*day) == date).unwrap();
        let minutes = part(11, 13) * 60 + part(14, 16);
        u64::try_from(day * DAY_MS + minutes * MINUTE_MS + part(17, 19) * 1_000).unwrap()
    }

    fn cron(expression: &str, zone: i64) -> Due {
        Due::Cron(Cron::read(expression, zone).unwrap_or_else(|| panic!("{expression}")))
    }

    #[test]
    fn the_calendar_goes_a_day_at_a_time_through_every_leap_year() {
        let leap = |year: i64| (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
        let (mut year, mut month, mut date) = (1970, 1, 1);
        // As far as an era of the calendar goes, and then some.
        for day in 0..160_000 {
            assert_eq!(civil(day), (year, month, date), "{day}");
            let last = match month {
                2 => 28 + i64::from(leap(year)),
                4 | 6 | 9 | 11 => 30,
                _ => 31,
            };
            (year, month, date) = match (month, date) {
                (12, 31) => (year + 1, 1, 1),
                (_, date) if date == last => (year, month + 1, 1),
                (_, date) => (year, month, date + 1),
            };
        }
        assert_eq!(utc(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(utc(1_791_115_200_250), "2026-10-04T12:00:00.250Z");
    }

    #[test]
    fn five_fields_are_read_as_they_are_written() {
        let of = |values: &[u32]| values.iter().fold(0, |bits, at| bits | 1u64 << at);
        let read = |expression| Cron::read(expression, 0).unwrap();
        let every = read("* * * * *");
        assert_eq!(every.minutes, all(0, 59));
        assert_eq!(every.hours, all(0, 23));
        assert_eq!(every.days, all(1, 31));
        assert_eq!(every.months, all(1, 12));
        assert_eq!(every.weekdays, all(0, 6));
        let some = read(" 0,30  9-17 1,15 */5 1-5 ");
        assert_eq!(some.minutes, of(&[0, 30]));
        assert_eq!(some.hours, all(9, 17));
        assert_eq!(some.days, of(&[1, 15]));
        assert_eq!(some.months, of(&[1, 6, 11]));
        assert_eq!(some.weekdays, all(1, 5));
        assert_eq!(read("0-30/10 * * * *").minutes, of(&[0, 10, 20, 30]));
        assert_eq!(read("*/100 * * * *").minutes, of(&[0]));
        assert_eq!(read("0 9 * * 7").weekdays, of(&[0]));
        assert_eq!(read("0 9 * * 5-7").weekdays, of(&[0, 5, 6]));
    }

    #[test]
    fn what_is_no_five_fields_is_not_read() {
        for no in [
            "",
            "* * *",
            "* * * * * *",
            "60 * * * *",
            "* 24 * * *",
            "* * 0 * *",
            "* * 32 * *",
            "* * * 13 *",
            "* * * * 8",
            "*/0 * * * *",
            "5/15 * * * *",
            "30-10 * * * *",
            "1- * * * *",
            "1,,2 * * * *",
            "+5 * * * *",
            "* * * JAN *",
            "@daily",
            "*/99999999999 * * * *",
        ] {
            assert_eq!(Cron::read(no, 0), None, "{no}");
        }
        assert_eq!(Cron::read("* * * * *", 841), None);
        assert_eq!(Cron::read("* * * * *", -841), None);
    }

    #[test]
    fn the_next_time_is_the_first_after_the_one_given() {
        for (expression, zone, after, expected) in [
            ("* * * * *", 0, "2025-01-01 12:00:00", "2025-01-01 12:01:00"),
            ("* * * * *", 0, "2025-01-01 12:00:59", "2025-01-01 12:01:00"),
            (
                "30 9 * * *",
                0,
                "2025-01-01 08:00:00",
                "2025-01-01 09:30:00",
            ),
            ("0 9 * * *", 0, "2025-01-01 09:00:00", "2025-01-02 09:00:00"),
            ("0 0 1 * *", 0, "2025-01-15 00:00:00", "2025-02-01 00:00:00"),
            (
                "*/15 * * * *",
                0,
                "2025-01-01 12:03:00",
                "2025-01-01 12:15:00",
            ),
            (
                "59 23 31 12 *",
                0,
                "2025-12-31 23:59:00",
                "2026-12-31 23:59:00",
            ),
            // 2025-01-01 is a Wednesday.
            ("0 9 * * 1", 0, "2025-01-01 00:00:00", "2025-01-06 09:00:00"),
            ("0 9 * * 7", 0, "2025-01-01 00:00:00", "2025-01-05 09:00:00"),
            // The 13th or any Friday, and not a Friday that is the 13th.
            (
                "0 0 13 * 5",
                0,
                "2025-01-01 00:00:00",
                "2025-01-03 00:00:00",
            ),
            (
                "0 0 13 * 5",
                0,
                "2025-01-11 00:00:00",
                "2025-01-13 00:00:00",
            ),
            ("0 0 * * 5", 0, "2025-01-01 00:00:00", "2025-01-03 00:00:00"),
            (
                "0 0 13 * *",
                0,
                "2025-01-01 00:00:00",
                "2025-01-13 00:00:00",
            ),
            // The next leap day, across a year that a century leaves out.
            (
                "0 0 29 2 *",
                0,
                "2028-03-01 00:00:00",
                "2032-02-29 00:00:00",
            ),
            (
                "0 0 29 2 *",
                0,
                "2096-02-29 00:00:00",
                "2104-02-29 00:00:00",
            ),
            // Eight in the morning where it is eight hours later, and five
            // and a half hours earlier.
            (
                "0 8 * * 1-5",
                480,
                "2025-01-03 01:00:00",
                "2025-01-06 00:00:00",
            ),
            (
                "0 8 * * *",
                -330,
                "2025-01-01 13:30:00",
                "2025-01-02 13:30:00",
            ),
            (
                "0 0 1 1 *",
                840,
                "2025-01-01 00:00:00",
                "2025-12-31 10:00:00",
            ),
        ] {
            let next = next(&cron(expression, zone), at(after)).unwrap();
            let shown = utc(next).replace('T', " ").replace(".000Z", "");
            assert_eq!(shown, expected, "{expression} at {zone} after {after}");
        }
        assert_eq!(
            next(&cron("0 0 30 2 *", 0), at("2025-01-01 00:00:00")),
            None
        );
    }

    /// Every time there is of one, against a clock that goes a minute at a
    /// time.
    #[test]
    fn no_time_is_left_out_and_none_comes_twice() {
        let due = cron("*/20 22-23,0-1 */10 * 0", 345);
        let (from, days) = (at("2027-02-01 00:00:00"), 60);
        let Due::Cron(fields) = &due else {
            panic!("it is one");
        };
        let mut expected = Vec::new();
        for minute in 1..=days * 24 * 60 {
            let at = from as i64 + minute * MINUTE_MS;
            let local = (at + fields.zone_ms) / MINUTE_MS;
            let of_day = local % (24 * 60);
            let due = fields.on(local / (24 * 60))
                && has(fields.hours, of_day / 60)
                && has(fields.minutes, of_day % 60);
            if due {
                expected.push(at as u64);
            }
        }
        let mut met = Vec::new();
        let mut after = from;
        while let Some(next) = next(&due, after).filter(|_| met.len() < expected.len()) {
            met.push(next);
            after = next;
        }
        assert!(expected.len() > 100);
        assert_eq!(met, expected);
    }

    #[test]
    fn a_line_that_few_words_say_is_said_in_them() {
        for (line, says) in [
            ("0 8 * * *", Some("Every day at 08:00")),
            ("5 17 * * 1-5", Some("Monday to Friday at 17:05")),
            ("0 9 * * 3", Some("Every Wednesday at 09:00")),
            ("0 9 * * 0", Some("Every Sunday at 09:00")),
            ("0 9 * * 7", Some("Every Sunday at 09:00")),
            ("30 * * * *", Some("Every hour at minute 30")),
            ("30 * * * 1", None),
            ("*/5 * * * *", None),
            ("0 8 1 * *", None),
            ("0 8 * 2 *", None),
            ("0 8,20 * * *", None),
            ("0 24 * * *", None),
            ("60 8 * * *", None),
            ("0 8 * * 8", None),
        ] {
            assert_eq!(often(line).as_deref(), says, "{line}");
        }
    }

    #[test]
    fn a_time_is_said_by_the_clock_it_is_read_by() {
        let late = at("2026-12-31 20:34:59");
        for (zone, says) in [
            (0, "Thursday, 31 December 2026, 20:34 at UTC+00:00"),
            (480, "Friday, 1 January 2027, 04:34 at UTC+08:00"),
            (-210, "Thursday, 31 December 2026, 17:04 at UTC-03:30"),
        ] {
            assert_eq!(by_clock(late, zone), says);
        }
        let leap = at("2028-02-29 00:05:00");
        let says = "Tuesday, 29 February 2028, 00:05 at UTC+00:00";
        assert_eq!(by_clock(leap, 0), says);
        assert_eq!(
            by_clock(0, -60),
            "Wednesday, 31 December 1969, 23:00 at UTC-01:00"
        );
    }

    #[test]
    fn a_single_time_is_due_until_it_has_passed() {
        let once = Due::At(1_000);
        assert_eq!(next(&once, 999), Some(1_000));
        assert_eq!(next(&once, 1_000), None);
        assert_eq!(next(&once, 5_000), None);
    }

    #[test]
    fn what_was_fired_in_unbroken_order_is_known_by_its_ends() {
        let hourly = cron("0 * * * *", 0);
        let hour = 60 * 60_000;
        let fired = Fired {
            first: 3 * hour,
            last: 7 * hour,
            due: hourly.clone(),
        };
        for at in 3..=7 {
            assert!(fired.has(at * hour), "{at}");
        }
        for at in [
            2 * hour,
            8 * hour,
            5 * hour + 1,
            5 * hour - 1,
            5 * hour + 30 * 60_000,
        ] {
            assert!(!fired.has(at), "{at}");
        }
        assert!(fired.goes_on(&hourly, 8 * hour));
        assert!(!fired.goes_on(&hourly, 9 * hour));
        assert!(!fired.goes_on(&cron("0 */2 * * *", 0), 8 * hour));
        // One that was fired off its hour is known all the same.
        let once = Fired {
            first: 17,
            last: 17,
            due: hourly.clone(),
        };
        assert!(once.has(17) && !once.has(18));
        assert!(once.goes_on(&hourly, hour));
    }
}
