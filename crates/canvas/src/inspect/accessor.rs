// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The lists of numbers a description names in the bytes beside it. One is
//! made only where the file holds all of it, and nothing is copied out: a
//! file can name the same bytes thousands of times.

use std::cell::OnceCell;
use std::ops::Range;
use std::slice::{Chunks, ChunksExact};

use super::bytes::stretch;
use super::form::{Read, as_whole, flag, member, named, needed, object, objects, whole};
use super::json::Json;
use super::refuse::{BEYOND, ELEMENTS, ELSEWHERE, ENDLESS, INDEX, MALFORMED};

/// The bytes that are named as one: all of them are there.
#[derive(Clone, Copy)]
pub(super) struct View<'a> {
    pub(super) bytes: &'a [u8],
    /// How far apart the elements in it begin, where they are not one after
    /// the other.
    stride: Option<usize>,
}

/// The views of a file whose binary chunk is `beside`.
pub(super) fn views<'a>(json: &Json<'_>, beside: &'a [u8]) -> Read<Vec<View<'a>>> {
    let buffers = objects(json, "buffers")?;
    // One buffer is the binary chunk, and it alone has no address.
    if buffers.len() > 1 || buffers.iter().any(|buffer| buffer.get("uri").is_some()) {
        return Err(ELSEWHERE);
    }
    let held = match buffers.first() {
        Some(buffer) => {
            let length = needed(whole(buffer, "byteLength")?)?;
            stretch(beside, 0, length).ok_or(BEYOND)?
        }
        None => &[],
    };
    let view = |said: &Json<'_>| {
        needed(named(said, "buffer", buffers)?)?;
        let offset = whole(said, "byteOffset")?.unwrap_or(0);
        let length = needed(whole(said, "byteLength")?)?;
        let stride = member(said, "byteStride", |stride| {
            let stride = as_whole(stride)?;
            let is_one = (4..=252).contains(&stride) && stride % 4 == 0;
            is_one.then(|| usize::try_from(stride).ok())?
        })?;
        Ok(View {
            bytes: stretch(held, offset, length).ok_or(BEYOND)?,
            stride,
        })
    };
    objects(json, "bufferViews")?.iter().map(view).collect()
}

/// What one number of an element is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Number {
    I8,
    U8,
    I16,
    U16,
    U32,
    F32,
}

impl Number {
    fn read(value: &Json<'_>) -> Option<Self> {
        Some(match as_whole(value)? {
            5120 => Self::I8,
            5121 => Self::U8,
            5122 => Self::I16,
            5123 => Self::U16,
            5125 => Self::U32,
            5126 => Self::F32,
            _ => return None,
        })
    }

    const fn bytes(self) -> usize {
        match self {
            Self::I8 | Self::U8 => 1,
            Self::I16 | Self::U16 => 2,
            Self::U32 | Self::F32 => 4,
        }
    }

    /// The number that is not negative and is written in `bytes`: a place in
    /// a list, or a share of a whole in as many parts as fit. None of any
    /// other kind of number.
    fn place(self, bytes: &[u8]) -> Option<u32> {
        match (self, bytes) {
            (Self::U8, [a]) => Some(u32::from(*a)),
            (Self::U16, [a, b]) => Some(u32::from(u16::from_le_bytes([*a, *b]))),
            (Self::U32, [a, b, c, d]) => Some(u32::from_le_bytes([*a, *b, *c, *d])),
            _ => None,
        }
    }

    /// The most `place` can answer.
    pub(super) const fn most(self) -> u32 {
        match self {
            Self::U8 => u8::MAX as u32,
            Self::U16 => u16::MAX as u32,
            _ => u32::MAX,
        }
    }
}

/// How the numbers of an element are laid.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Shape {
    Scalar,
    Vec2,
    Vec3,
    Vec4,
    Mat2,
    Mat3,
    Mat4,
}

impl Shape {
    fn read(value: &Json<'_>) -> Option<Self> {
        Some(match value.as_text()? {
            "SCALAR" => Self::Scalar,
            "VEC2" => Self::Vec2,
            "VEC3" => Self::Vec3,
            "VEC4" => Self::Vec4,
            "MAT2" => Self::Mat2,
            "MAT3" => Self::Mat3,
            "MAT4" => Self::Mat4,
            _ => return None,
        })
    }

    /// The bytes of one element of numbers of `each` bytes. A column of a
    /// matrix is filled up to a fourth byte (glTF 2.0 §3.6.2.4).
    #[expect(
        clippy::arithmetic_side_effects,
        reason = "the most is four columns of four numbers of four bytes"
    )]
    const fn bytes(self, each: usize) -> usize {
        match self {
            Self::Scalar => each,
            Self::Vec2 => 2 * each,
            Self::Vec3 => 3 * each,
            Self::Vec4 => 4 * each,
            Self::Mat2 => 2 * (2 * each).next_multiple_of(4),
            Self::Mat3 => 3 * (3 * each).next_multiple_of(4),
            Self::Mat4 => 4 * (4 * each).next_multiple_of(4),
        }
    }
}

/// The bytes of the largest element there is, for one that is not in the
/// file and so is nothing but zeros.
const NOTHING: &[u8] = &[0; Shape::Mat4.bytes(4)];

/// A list of elements, all of which are in the file or are zeros.
pub(super) struct Accessor<'a> {
    pub(super) shape: Shape,
    pub(super) number: Number,
    /// Whether an integer in it is a share of the most it can be.
    pub(super) normalized: bool,
    pub(super) count: usize,
    /// The bytes of one element.
    size: usize,
    /// The elements, and how far apart they begin.
    base: Option<(&'a [u8], usize)>,
    sparse: Option<Sparse<'a>>,
    greatest: OnceCell<u32>,
}

/// The elements that stand in the place of others.
#[derive(Clone, Copy)]
struct Sparse<'a> {
    /// Which they stand for, one after the other.
    places: &'a [u8],
    number: Number,
    values: &'a [u8],
    /// The bytes of one value.
    size: usize,
}

impl<'a> Accessor<'a> {
    /// Reads what `said` names, and nothing of what is in it.
    pub(super) fn read(said: &Json<'_>, views: &[View<'a>]) -> Read<Self> {
        let number = needed(member(said, "componentType", Number::read)?)?;
        let shape = needed(member(said, "type", Shape::read)?)?;
        let count = needed(whole(said, "count")?)?;
        ELEMENTS.holds(count)?;
        let count = usize::try_from(count).map_err(|_| BEYOND)?;
        let size = shape.bytes(number.bytes());
        let offset = whole(said, "byteOffset")?.unwrap_or(0);
        let base = match named(said, "bufferView", views)? {
            Some(view) => {
                let stride = view.stride.unwrap_or(size);
                if stride < size {
                    return Err(MALFORMED);
                }
                Some((spanned(view, offset, count, stride, size)?, stride))
            }
            None => None,
        };
        let sparse = match object(said, "sparse")? {
            Some(sparse) => Some(Sparse::read(sparse, views, count, size)?),
            None => None,
        };
        Ok(Self {
            shape,
            number,
            normalized: flag(said, "normalized")?.unwrap_or(false),
            count,
            size,
            base,
            sparse,
            greatest: OnceCell::new(),
        })
    }

    /// What it takes in memory, each element beside the last.
    pub(super) fn memory(&self) -> u64 {
        let bytes = self.count.saturating_mul(self.size);
        u64::try_from(bytes).unwrap_or(u64::MAX)
    }

    /// Its elements in their order, each as its bytes.
    pub(super) fn elements(&self) -> Elements<'a> {
        let mut patches = self.sparse.map(Sparse::patches);
        Elements {
            places: 0..self.count,
            size: self.size,
            base: self.base.map(|(bytes, stride)| bytes.chunks(stride)),
            patch: patches.as_mut().and_then(Iterator::next),
            patches,
        }
    }

    /// Reads all of it: what stands in the place of others is in their
    /// order and among them, and every fraction is finite.
    pub(super) fn check(&self) -> Read<()> {
        if let Some(sparse) = self.sparse {
            let mut last = None;
            for (place, _) in sparse.patches() {
                if place >= self.count {
                    return Err(INDEX);
                }
                if last.is_some_and(|last| place <= last) {
                    return Err(MALFORMED);
                }
                last = Some(place);
            }
        }
        let is_finite = |element: &[u8]| {
            let (numbers, _) = element.as_chunks();
            numbers.iter().all(|it| f32::from_le_bytes(*it).is_finite())
        };
        if self.number == Number::F32 && !self.elements().all(is_finite) {
            return Err(ENDLESS);
        }
        Ok(())
    }

    /// The greatest place it names in another list, or none of one that is
    /// empty. It is read once, whoever names it.
    pub(super) fn greatest(&self) -> Option<u32> {
        let read = || {
            let elements = self.elements();
            let each = elements.flat_map(|it| it.chunks_exact(self.number.bytes()));
            each.filter_map(|it| self.number.place(it)).max()
        };
        (self.count > 0).then(|| *self.greatest.get_or_init(|| read().unwrap_or(0)))
    }

    /// The first `N` numbers of one of its elements, an integer as the share
    /// it is of the most it can be.
    pub(super) fn shares<const N: usize>(&self, element: &[u8]) -> [f64; N] {
        if self.number == Number::F32 {
            return floats(element);
        }
        let most = f64::from(self.number.most());
        self.places(element).map(|share| f64::from(share) / most)
    }

    /// The first `N` numbers of one of its elements, each a place in a list.
    pub(super) fn places<const N: usize>(&self, element: &[u8]) -> [u32; N] {
        let mut each = element.chunks_exact(self.number.bytes());
        [0; N].map(|none| {
            each.next()
                .and_then(|it| self.number.place(it))
                .unwrap_or(none)
        })
    }
}

/// The first `N` numbers of an element of fractions.
pub(super) fn floats<const N: usize>(element: &[u8]) -> [f64; N] {
    let mut each = element.as_chunks().0.iter();
    [0.0; N].map(|none| {
        each.next()
            .map_or(none, |it| f32::from_le_bytes(*it).into())
    })
}

/// The stretch of `view` that `count` elements of `size` bytes are in, each
/// `stride` after the last. It ends with the last of them.
fn spanned<'a>(
    view: &View<'a>,
    offset: u64,
    count: usize,
    stride: usize,
    size: usize,
) -> Read<&'a [u8]> {
    let Some(more) = count.checked_sub(1) else {
        return Ok(&[]);
    };
    let span = more.checked_mul(stride).and_then(|it| it.checked_add(size));
    let span = span.and_then(|it| u64::try_from(it).ok()).ok_or(BEYOND)?;
    stretch(view.bytes, offset, span).ok_or(BEYOND)
}

impl<'a> Sparse<'a> {
    fn read(said: &Json<'_>, views: &[View<'a>], among: usize, size: usize) -> Read<Self> {
        let count = needed(member(said, "count", |count| {
            let count = usize::try_from(as_whole(count)?).ok()?;
            (count <= among).then_some(count)
        })?)?;
        let packed = |part: &Json<'_>, size: usize| {
            let view = needed(named(part, "bufferView", views)?)?;
            let offset = whole(part, "byteOffset")?.unwrap_or(0);
            spanned(view, offset, count, size, size)
        };
        let places = needed(object(said, "indices")?)?;
        let number = needed(member(places, "componentType", |number| {
            Number::read(number).filter(|it| is_place(*it))
        })?)?;
        Ok(Self {
            places: packed(places, number.bytes())?,
            number,
            values: packed(needed(object(said, "values")?)?, size)?,
            size,
        })
    }

    fn patches(self) -> Patches<'a> {
        Patches {
            places: self.places.chunks_exact(self.number.bytes()),
            number: self.number,
            values: self.values.chunks_exact(self.size),
        }
    }
}

/// Whether a number is one that names a place in a list.
pub(super) const fn is_place(number: Number) -> bool {
    matches!(number, Number::U8 | Number::U16 | Number::U32)
}

/// Each element that stands in the place of another, and which.
struct Patches<'a> {
    places: ChunksExact<'a, u8>,
    number: Number,
    values: ChunksExact<'a, u8>,
}

impl<'a> Iterator for Patches<'a> {
    type Item = (usize, &'a [u8]);

    fn next(&mut self) -> Option<Self::Item> {
        let place = self.number.place(self.places.next()?)?;
        Some((usize::try_from(place).ok()?, self.values.next()?))
    }
}

pub(super) struct Elements<'a> {
    places: Range<usize>,
    size: usize,
    base: Option<Chunks<'a, u8>>,
    patches: Option<Patches<'a>>,
    /// The next that stands in the place of another.
    patch: Option<(usize, &'a [u8])>,
}

impl<'a> Iterator for Elements<'a> {
    type Item = &'a [u8];

    #[inline]
    fn next(&mut self) -> Option<&'a [u8]> {
        let place = self.places.next()?;
        let bytes = match &mut self.base {
            Some(base) => base.next()?,
            None => NOTHING,
        };
        match self.patch {
            Some((at, value)) if at == place => {
                self.patch = self.patches.as_mut().and_then(Iterator::next);
                Some(value)
            }
            _ => bytes.get(..self.size),
        }
    }
}
