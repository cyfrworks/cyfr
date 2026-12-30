// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Values that must not be printed, copied or kept.
//!
//! A `Secret` has none of the traits that would let one out by accident:
//! it is not printed, copied, written to a wire or compared with `==`, and
//! the compile-fail suite holds the compiler to each.

use subtle::ConstantTimeEq;
use zeroize::Zeroize;

/// A value behind one allocation, zeroed when it is dropped. Moving a
/// `Secret` moves a pointer, so it leaves no copy behind.
pub struct Secret<T: Zeroize>(Box<T>);

impl<T: Zeroize> Secret<T> {
    pub fn new(value: T) -> Self {
        Self(Box::new(value))
    }

    /// A value `write` puts into the secret's own allocation, which holds
    /// its default until then: no copy of it is made on the way. What was
    /// written of a value `write` refuses is zeroed with the rest.
    pub fn written<E>(write: impl FnOnce(&mut T) -> Result<(), E>) -> Result<Self, E>
    where
        T: Default,
    {
        let mut secret = Self(Box::default());
        write(&mut secret.0)?;
        Ok(secret)
    }

    /// The value itself. The structure check allows a call of this in the
    /// files it lists and in no other.
    pub fn expose_secret(&self) -> &T {
        &self.0
    }

    /// Whether both hold the same bytes, in time that depends on their
    /// lengths alone.
    pub fn eq_ct(&self, other: &Self) -> bool
    where
        T: AsRef<[u8]>,
    {
        eq_ct(self.0.as_ref().as_ref(), other.0.as_ref().as_ref())
    }
}

impl<T: Zeroize> Drop for Secret<T> {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

/// The secret `source` holds as it came off a wire. The bytes are moved
/// into the box and `source` is zeroed. This is the only way a `Secret` is
/// read from outside.
pub fn from_wire(source: &mut [u8]) -> Secret<Vec<u8>> {
    let secret = Secret::new(source.to_vec());
    source.zeroize();
    secret
}

/// The stack that is zeroed below `leaving_nothing`'s frame: more than one
/// cipher or one MAC writes there, on x86_64 and on arm64, in a debug or a
/// release build and on any backend picked at run time. The most that was
/// measured is about 26,200 bytes, those of AES-GCM over VAES-512 in a debug
/// build for a message of 1 KiB or more, and the deepest copy of a key lay
/// 18,096 bytes down.
const STACK_BYTES: usize = 28 * 1024;

/// What `work` gives, once the stack that it used is zeroed. A library makes
/// copies of the key it is given there, whole or in a form the key is read
/// back from, and they stand in the thread's stack after the call until
/// something happens to write over them. `work` puts what is secret of its
/// own answer into memory the caller holds, since what it returns is moved
/// through frames that this does not reach. The processor's registers are not
/// cleared: one may hold a piece of a key until other code uses it.
#[inline(never)]
pub(crate) fn leaving_nothing<T>(work: impl FnOnce() -> T) -> T {
    let done = below(work);
    wipe_below();
    done
}

/// The whole of `work` in a frame of its own below its caller's, so that the
/// wipe reaches every copy it makes: inlined, a key's first copy would stand
/// in the caller's frame.
#[inline(never)]
fn below<T>(work: impl FnOnce() -> T) -> T {
    work()
}

/// Zeroes the stack below its caller's frame.
#[inline(never)]
fn wipe_below() {
    let mut below = [0u64; STACK_BYTES / 8];
    below.zeroize();
    std::hint::black_box(&below);
}

/// Whether two texts of bytes are the same, in time that depends on their
/// lengths alone: every MAC, digest and token is compared by this.
pub fn eq_ct(a: &[u8], b: &[u8]) -> bool {
    a.ct_eq(b).into()
}

/// `Debug` for a type that holds what somebody wrote or a machine answered:
/// its name and how long each such field is, and nothing any of them says.
///
/// ```
/// struct Note {
///     body: String,
/// }
/// prima::lengths_only! { Note { body } }
/// let note = Note { body: "between us".to_owned() };
/// assert_eq!(format!("{note:?}"), "Note { body: 10, .. }");
/// ```
#[macro_export]
macro_rules! lengths_only {
    ($($name:ident { $($field:ident),+ $(,)? })+) => {$(
        impl ::core::fmt::Debug for $name {
            fn fmt(&self, f: &mut ::core::fmt::Formatter<'_>) -> ::core::fmt::Result {
                f.debug_struct(stringify!($name))
                    $(.field(stringify!($field), &self.$field.len()))+
                    .finish_non_exhaustive()
            }
        }
    )+};
}

#[cfg(test)]
mod tests {
    use std::fmt::{Debug, Display};
    use std::hash::Hash;
    use std::ops::Deref;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};

    use super::*;

    static_assertions::assert_not_impl_any!(
        Secret<Vec<u8>>: Clone, Copy, Debug, Display, serde::Serialize, Hash, PartialEq, Deref,
        AsRef<[u8]>, AsRef<Vec<u8>>, serde::de::DeserializeOwned
    );

    #[test]
    fn equality_is_of_bytes() {
        let a = Secret::new(b"one".to_vec());
        assert!(a.eq_ct(&Secret::new(b"one".to_vec())));
        assert!(!a.eq_ct(&Secret::new(b"two".to_vec())));
        assert!(!a.eq_ct(&Secret::new(b"ones".to_vec())));
    }

    #[test]
    fn the_source_of_a_secret_is_zeroed() {
        let mut wire = b"key".to_vec();
        let secret = from_wire(&mut wire);
        assert_eq!(secret.expose_secret(), b"key");
        assert_eq!(wire, [0, 0, 0]);
    }

    #[test]
    fn a_secret_is_written_where_it_is_held() {
        let written = Secret::<[u8; 3]>::written(|bytes| {
            assert_eq!(*bytes, [0; 3]);
            bytes.copy_from_slice(b"key");
            Ok::<(), ()>(())
        });
        assert_eq!(written.ok().unwrap().expose_secret(), b"key");
        let refused = Secret::<[u8; 3]>::written(|_| Err("no key"));
        assert_eq!(refused.err(), Some("no key"));
    }

    #[test]
    fn a_dropped_secret_is_zeroed() {
        struct Probe(Arc<AtomicBool>);
        impl Zeroize for Probe {
            fn zeroize(&mut self) {
                self.0.store(true, Ordering::Relaxed);
            }
        }
        let zeroed = Arc::new(AtomicBool::new(false));
        drop(Secret::new(Probe(zeroed.clone())));
        assert!(zeroed.load(Ordering::Relaxed));
    }
}
