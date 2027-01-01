// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What WebKitGTK offers a page and has a switch for, but no property.

use std::ffi::{CStr, c_char, c_int, c_void};
use std::ptr::NonNull;

/// WebKit's own name for having a name looked up that a page speaks of. The
/// system's resolver does that, by no proxy, and whoever answers for the name
/// is told it.
const REFUSED: &CStr = c"LinkDNSPrefetch";

// The library is the shell's to link, which has the WebView of it.
#[expect(
    unsafe_code,
    reason = "WebKitGTK is C, and its bindings leave these out"
)]
unsafe extern "C" {
    fn webkit_web_view_get_settings(view: *mut c_void) -> *mut c_void;
    fn webkit_settings_get_all_features() -> *mut c_void;
    fn webkit_settings_set_feature_enabled(settings: *mut c_void, feature: *mut c_void, is: c_int);
    fn webkit_feature_list_get_length(list: *mut c_void) -> usize;
    fn webkit_feature_list_get(list: *mut c_void, at: usize) -> *mut c_void;
    fn webkit_feature_list_unref(list: *mut c_void);
    fn webkit_feature_get_identifier(feature: *mut c_void) -> *const c_char;
}

/// Has the pages of `view`, a `WebKitWebView` that is held by who calls, have
/// no name looked up. It is called on the main thread.
#[expect(
    unsafe_code,
    reason = "WebKitGTK is C, and its bindings leave these out"
)]
pub fn refuse(view: NonNull<c_void>) {
    // SAFETY: the view is held, and has settings for as long.
    let settings = unsafe { webkit_web_view_get_settings(view.as_ptr()) };
    // SAFETY: the list is this function's until it gives it back.
    let features = unsafe { webkit_settings_get_all_features() };
    // SAFETY: the list is there.
    for at in 0..unsafe { webkit_feature_list_get_length(features) } {
        // SAFETY: the list has one there, and lends it.
        let feature = unsafe { webkit_feature_list_get(features, at) };
        // SAFETY: the feature is lent for as long as the list is there.
        let name = unsafe { webkit_feature_get_identifier(feature) };
        // SAFETY: a feature has a name, which ends in a zero.
        if unsafe { CStr::from_ptr(name) } == REFUSED {
            // SAFETY: both are there, and the settings keep what they need.
            unsafe { webkit_settings_set_feature_enabled(settings, feature, 0) };
        }
    }
    // SAFETY: nothing of the list is held any more.
    unsafe { webkit_feature_list_unref(features) };
}
