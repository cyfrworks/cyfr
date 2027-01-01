// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Windows: the number over the app's button in the taskbar. Windows has none of
//! its own, and lays a small picture over the button of a window for as long as
//! that window is there.

use std::sync::atomic::{AtomicUsize, Ordering};

use prism_host::commands::{MAIN, SYSTEM};
use tauri::image::Image;
use tauri::{AppHandle, Manager as _, include_image};

static COUNT: AtomicUsize = AtomicUsize::new(0);

/// One for each number, and one for all that are more. They are drawn by
/// `icons/number/draw.mjs`.
const PICTURES: [Image<'static>; 10] = [
    include_image!("icons/number/1.png"),
    include_image!("icons/number/2.png"),
    include_image!("icons/number/3.png"),
    include_image!("icons/number/4.png"),
    include_image!("icons/number/5.png"),
    include_image!("icons/number/6.png"),
    include_image!("icons/number/7.png"),
    include_image!("icons/number/8.png"),
    include_image!("icons/number/9.png"),
    include_image!("icons/number/more.png"),
];

fn picture(count: usize) -> Option<Image<'static>> {
    let nth = count.checked_sub(1)?.min(PICTURES.len() - 1);
    Some(PICTURES[nth].clone())
}

pub(super) fn counts(app: &AppHandle, count: usize) {
    COUNT.store(count, Ordering::Release);
    stands(app);
}

/// Lays it over the button of each window there is.
pub(super) fn stands(app: &AppHandle) {
    let count = COUNT.load(Ordering::Acquire);
    for label in [MAIN, SYSTEM] {
        if let Some(window) = app.get_webview_window(label) {
            let _ = window.set_overlay_icon(picture(count));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_number_has_its_picture_and_none_has_none() {
        assert!(picture(0).is_none());
        for count in [1, 9, 10, 99] {
            let picture = picture(count).unwrap();
            assert_eq!((picture.width(), picture.height()), (32, 32));
        }
        let of = |count| picture(count).unwrap().rgba().to_vec();
        assert_ne!(of(1), of(2));
        assert_ne!(of(9), of(10));
        assert_eq!(of(10), of(99));
    }
}
