// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where things are: what a node does to all that is under it, and the
//! corners of what is drawn.

use prima::Refusal;
use prima::canvas::MAX_LENGTH;

use super::ops::canvas::Vector;
use super::refuse::WIDE;

pub(super) type Point = [f64; 3];

/// What a node does to a place under it: where one unit along each axis of
/// its own goes, and where its middle is.
#[derive(Clone, Copy)]
pub(super) struct Placing {
    x: Point,
    y: Point,
    z: Point,
    middle: Point,
}

impl Placing {
    pub(super) const NONE: Self = Self {
        x: [1.0, 0.0, 0.0],
        y: [0.0, 1.0, 0.0],
        z: [0.0, 0.0, 1.0],
        middle: [0.0; 3],
    };

    /// What a matrix does, given a column after another. Its last row is
    /// always 0, 0, 0, 1 in glTF, and is not read.
    pub(super) const fn of_matrix(matrix: [f64; 16]) -> Self {
        let [a, b, c, _, d, e, f, _, g, h, i, _, x, y, z, _] = matrix;
        Self {
            x: [a, b, c],
            y: [d, e, f],
            z: [g, h, i],
            middle: [x, y, z],
        }
    }

    /// What is made `scale` as large, then turned by the quaternion
    /// `rotation`, then moved.
    pub(super) fn of_steps(translation: Point, rotation: [f64; 4], scale: Point) -> Self {
        let [x, y, z, w] = rotation;
        let [along_x, along_y, along_z] = scale;
        let of = |axis: Point, by: f64| axis.map(|part| part * by);
        Self {
            x: of(
                [
                    1.0 - 2.0 * (y * y + z * z),
                    2.0 * (x * y + z * w),
                    2.0 * (x * z - y * w),
                ],
                along_x,
            ),
            y: of(
                [
                    2.0 * (x * y - z * w),
                    1.0 - 2.0 * (x * x + z * z),
                    2.0 * (y * z + x * w),
                ],
                along_y,
            ),
            z: of(
                [
                    2.0 * (x * z + y * w),
                    2.0 * (y * z - x * w),
                    1.0 - 2.0 * (x * x + y * y),
                ],
                along_z,
            ),
            middle: translation,
        }
    }

    fn turn(&self, [x, y, z]: Point) -> Point {
        let ([a, b, c], [d, e, f], [g, h, i]) = (self.x, self.y, self.z);
        [
            a * x + d * y + g * z,
            b * x + e * y + h * z,
            c * x + f * y + i * z,
        ]
    }

    pub(super) fn place(&self, point: Point) -> Point {
        plus(self.turn(point), self.middle)
    }

    /// What `inner` does, and this after it.
    pub(super) fn after(&self, inner: &Self) -> Self {
        Self {
            x: self.turn(inner.x),
            y: self.turn(inner.y),
            z: self.turn(inner.z),
            middle: self.place(inner.middle),
        }
    }
}

pub(super) fn plus([a, b, c]: Point, [x, y, z]: Point) -> Point {
    [a + x, b + y, c + z]
}

pub(super) fn times([a, b, c]: Point, by: f64) -> Point {
    [a * by, b * by, c * by]
}

/// The corners of every point that was taken.
pub(super) struct Corners {
    low: Point,
    high: Point,
}

impl Corners {
    pub(super) const NONE: Self = Self {
        low: [f64::INFINITY; 3],
        high: [f64::NEG_INFINITY; 3],
    };

    /// Takes a point in, or refuses one that a chain of placings brought
    /// past every number: it would pass every comparison unseen.
    pub(super) fn take(&mut self, point: Point) -> Result<(), Refusal> {
        let ([a, b, c], [d, e, f], [x, y, z]) = (self.low, self.high, point);
        if !(x + y + z).is_finite() {
            return Err(WIDE);
        }
        self.low = [a.min(x), b.min(y), c.min(z)];
        self.high = [d.max(x), e.max(y), f.max(z)];
        Ok(())
    }

    /// Includes another box after placing each of its eight corners.
    pub(super) fn take_box(&mut self, other: &Self, placing: &Placing) -> Result<(), Refusal> {
        if other.low > other.high {
            return Ok(());
        }
        let ([a, b, c], [d, e, f]) = (other.low, other.high);
        for x in [a, d] {
            for y in [b, e] {
                for z in [c, f] {
                    self.take(placing.place([x, y, z]))?;
                }
            }
        }
        Ok(())
    }

    /// Both, in micrometres, each to the nearest whole one. A file has its
    /// points as fractions of 24 bits, which put a corner made at 0.1 m a
    /// little past it: rounded outwards it would be told as 100,001, and
    /// to the nearest it is what its maker wrote. So a point may be half a
    /// micrometre outside. Where nothing was taken, both are the middle.
    pub(super) fn micrometres(&self) -> Result<(Vector, Vector), Refusal> {
        if self.low > self.high {
            let middle = || Vector { x: 0, y: 0, z: 0 };
            return Ok((middle(), middle()));
        }
        Ok((vector(self.low)?, vector(self.high)?))
    }
}

fn vector([x, y, z]: Point) -> Result<Vector, Refusal> {
    Ok(Vector {
        x: micrometres(x)?,
        y: micrometres(y)?,
        z: micrometres(z)?,
    })
}

fn micrometres(metres: f64) -> Result<i64, Refusal> {
    // A double holds every whole number up to the bound exactly.
    let whole = (metres * 1e6).round();
    if whole.abs() <= MAX_LENGTH as f64 {
        Ok(whole as i64)
    } else {
        Err(WIDE)
    }
}
