// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Windows: the key sealed by the machine's chip or for its user, the
//! session's lock, and Windows Hello.

use std::path::Path;
use std::sync::Arc;

use prism_host::outside::Clock;

use crate::Platform;
use crate::sealed::Files;

mod active;
mod alone;
mod clipboard;
mod drawn;
mod ended;
mod front;
mod later;
mod lock;
pub mod notices;
mod presence;
mod presses;
mod publish;
mod refuse;
mod seal;
mod still;
mod tie;
mod zone;

pub use active::{changes_front, goes_from_front, is_another_in_front, is_in_front, page_hears};
pub(crate) use alone::alone;
pub use clipboard::{copy, copy_secret};
pub use drawn::drawn;
pub use ended::page_ends;
pub use front::{front, hands_on_front, shows_put_away, stands_alone};
pub(crate) use later::calls_back;
pub use presence::asks_no_more;
pub use presses::presses;
pub use publish::{NO_LINKS, move_new};
pub use refuse::{hold, refuse};
pub use still::{Still, still};
pub use tie::ends_with_this;
pub use zone::came_from_elsewhere;

pub fn open(folder: &Path, clock: Arc<dyn Clock>) -> Platform {
    let watch = Arc::new(lock::Watch::default());
    Platform {
        holder: Arc::new(Files::new(seal::Windows(seal::Tpm), folder, watch.clone())),
        watch,
        presence: Arc::new(presence::Hello(clock)),
        sessions: None,
    }
}
