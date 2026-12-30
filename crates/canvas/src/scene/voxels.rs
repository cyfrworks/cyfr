// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a `voxels` leaves standing: its fills in order, one without a block
//! emptying. A row of blocks is 256 bits, so a fill costs its rows and not
//! its blocks.

use crate::ops::canvas::VoxelsFillsItem;

const EDGE: usize = 256;
type Row = [u64; 4];

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Standing {
    pub(crate) blocks: u64,
    /// The faces no other block stands against.
    pub(crate) faces: u64,
}

/// The bits from `low` to `high`, both within.
fn span(low: usize, high: usize) -> Row {
    std::array::from_fn(|word| {
        let (first, last) = (word * 64, word * 64 + 63);
        if high < first || low > last {
            return 0;
        }
        let (from, to) = (low.max(first) - first, high.min(last) - first);
        (u64::MAX >> (63 - to)) & (u64::MAX << from)
    })
}

/// `row` moved by one block up along x.
fn up(row: &Row) -> Row {
    let below = |word: usize| word.checked_sub(1).map_or(0, |at| row[at] >> 63);
    std::array::from_fn(|word| row[word] << 1 | below(word))
}

fn down(row: &Row) -> Row {
    let above = |word: usize| row.get(word + 1).map_or(0, |next| next << 63);
    std::array::from_fn(|word| row[word] >> 1 | above(word))
}

fn count(row: &Row) -> u64 {
    row.iter().map(|word| u64::from(word.count_ones())).sum()
}

/// How many of `row` are not in `beside`.
fn bare(row: &Row, beside: &Row) -> u64 {
    let bare = std::array::from_fn(|word| row[word] & !beside[word]);
    count(&bare)
}

/// Every block between two corners, both among them: a row of them across,
/// how high and how deep, and whether they stand or are taken away.
struct Box {
    mask: Row,
    y: (usize, usize),
    z: (usize, usize),
    stands: bool,
}

#[cfg(test)]
thread_local! {
    /// How many times that was worked out here.
    pub(crate) static WORKED_OUT: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

fn boxes(fills: &[VoxelsFillsItem]) -> Vec<Box> {
    // Each corner is held to 0 to 255 by the catalog.
    let range = |one: u64, other: u64| {
        let of = |at: u64| usize::try_from(at).map_or(EDGE - 1, |at| at.min(EDGE - 1));
        let (one, other) = (of(one), of(other));
        (one.min(other), one.max(other))
    };
    let boxes = fills.iter().map(|fill| {
        let (from, to) = (&fill.from, &fill.to);
        let across = range(from.x, to.x);
        Box {
            mask: span(across.0, across.1),
            y: range(from.y, to.y),
            z: range(from.z, to.z),
            stands: fill.block.is_some(),
        }
    });
    boxes.collect()
}

/// How high and how deep all of `boxes` reach.
fn reach(boxes: &[Box]) -> (usize, usize) {
    let most = |axis: fn(&Box) -> usize| {
        let most = boxes.iter().map(axis).max();
        most.map_or(0, |most| most + 1)
    };
    (most(|it| it.y.1), most(|it| it.z.1))
}

/// How many rows `standing` goes over for `fills`: those of each fill, and at
/// the end all there are. It is told without going over any.
pub(crate) fn rows(fills: &[VoxelsFillsItem]) -> u64 {
    let boxes = boxes(fills);
    let (high, deep) = reach(&boxes);
    let filled = boxes.iter();
    let filled = filled.map(|it| (it.y.1 - it.y.0 + 1) * (it.z.1 - it.z.0 + 1));
    (filled.sum::<usize>() + high * deep) as u64
}

pub(crate) fn standing(fills: &[VoxelsFillsItem]) -> Standing {
    #[cfg(test)]
    WORKED_OUT.with(|it| it.set(it.get() + 1));
    let boxes = boxes(fills);
    let (high, deep) = reach(&boxes);
    let mut rows = vec![Row::default(); high * deep];
    for one in &boxes {
        for z in one.z.0..=one.z.1 {
            for row in &mut rows[z * high + one.y.0..=z * high + one.y.1] {
                for (word, mask) in row.iter_mut().zip(&one.mask) {
                    *word = if one.stands {
                        *word | mask
                    } else {
                        *word & !mask
                    };
                }
            }
        }
    }
    let nothing = Row::default();
    let mut all = Standing::default();
    for z in 0..deep {
        for y in 0..high {
            let row = &rows[z * high + y];
            if *row == nothing {
                continue;
            }
            let at = |y: Option<usize>, z: Option<usize>| match (y, z) {
                (Some(y), Some(z)) if y < high && z < deep => &rows[z * high + y],
                _ => &nothing,
            };
            all.blocks += count(row);
            let beside = [
                at(y.checked_sub(1), Some(z)),
                at(Some(y + 1), Some(z)),
                at(Some(y), z.checked_sub(1)),
                at(Some(y), Some(z + 1)),
            ];
            all.faces += beside.iter().map(|other| bare(row, other)).sum::<u64>();
            all.faces += bare(row, &up(row)) + bare(row, &down(row));
        }
    }
    all
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use proptest::prelude::*;

    use super::*;
    use crate::ops::canvas::Cell;

    fn fill(from: [u64; 3], to: [u64; 3], stands: bool) -> VoxelsFillsItem {
        let cell = |[x, y, z]: [u64; 3]| Cell { x, y, z };
        VoxelsFillsItem {
            block: stands.then(|| "a".to_owned()),
            from: cell(from),
            to: cell(to),
        }
    }

    /// One block after the other, as anyone would count them.
    fn slowly(fills: &[VoxelsFillsItem]) -> Standing {
        let mut there = BTreeSet::new();
        for it in fills {
            let range = |a: u64, b: u64| a.min(b)..=a.max(b);
            for x in range(it.from.x, it.to.x) {
                for y in range(it.from.y, it.to.y) {
                    for z in range(it.from.z, it.to.z) {
                        let at = [x as i64, y as i64, z as i64];
                        if it.block.is_some() {
                            there.insert(at);
                        } else {
                            there.remove(&at);
                        }
                    }
                }
            }
        }
        let sides = [
            [1, 0, 0],
            [-1, 0, 0],
            [0, 1, 0],
            [0, -1, 0],
            [0, 0, 1],
            [0, 0, -1],
        ];
        let bare = there
            .iter()
            .flat_map(|at| sides.map(|side| [at[0] + side[0], at[1] + side[1], at[2] + side[2]]));
        Standing {
            faces: bare.filter(|at| !there.contains(at)).count() as u64,
            blocks: there.len() as u64,
        }
    }

    #[test]
    fn a_house_is_its_walls() {
        let hut = [
            fill([0, 0, 0], [7, 5, 7], true),
            fill([1, 1, 1], [6, 5, 6], false),
            fill([3, 2, 0], [4, 3, 0], true),
        ];
        assert_eq!(standing(&hut), slowly(&hut));
        assert_eq!(standing(&hut).blocks, 8 * 6 * 8 - 6 * 5 * 6);
        assert_eq!(standing(&[]), Standing::default());
        let one = standing(&[fill([255, 255, 255], [255, 255, 255], true)]);
        assert_eq!((one.blocks, one.faces), (1, 6));
        let all = standing(&[fill([255, 0, 0], [0, 255, 255], true)]);
        assert_eq!((all.blocks, all.faces), (1 << 24, 6 << 16));
    }

    #[test]
    fn what_it_takes_is_told_by_the_corners() {
        let whole = |x: u64| fill([x, 0, 0], [0, 255, 255], true);
        assert_eq!(rows(&[]), 0);
        assert_eq!(rows(&[whole(0)]), 2 << 16);
        assert_eq!(rows(&[whole(0), whole(255)]), 3 << 16);
        // Corners in any order, and what is taken away as what is put there.
        let away = fill([9, 4, 3], [0, 2, 1], false);
        assert_eq!(rows(&[away]), 3 * 3 + 5 * 4);
    }

    proptest! {
        #[test]
        fn blocks_are_counted_as_anyone_would(
            boxes in prop::collection::vec((
                prop::array::uniform3(58u64..70),
                prop::array::uniform3(58u64..70),
                any::<bool>(),
            ), 0..8)
        ) {
            let fills: Vec<_> = boxes.into_iter().map(|(a, b, s)| fill(a, b, s)).collect();
            prop_assert_eq!(standing(&fills), slowly(&fills));
        }
    }
}
