// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What GTK shows, told as it does. Its bindings have no word for hearing of
//! every widget at once.

use std::ffi::{c_char, c_int, c_uint, c_ulong, c_void};

type Hook = extern "C" fn(*mut c_void, c_uint, *const c_void, *mut c_void) -> c_int;
type Destroy = extern "C" fn(*mut c_void);

// The library is the shell's to link, which has the widgets of it.
#[expect(unsafe_code, reason = "GObject is C")]
unsafe extern "C" {
    fn g_type_from_name(name: *const c_char) -> usize;
    fn g_signal_lookup(name: *const c_char, of: usize) -> c_uint;
    fn g_signal_add_emission_hook(
        signal: c_uint,
        detail: c_uint,
        hook: Hook,
        with: *mut c_void,
        destroy: Destroy,
    ) -> c_ulong;
    fn g_signal_remove_emission_hook(signal: c_uint, hook: c_ulong);
}

type Told = Box<dyn Fn()>;

/// Tells of what is shown for as long as it is kept.
pub struct Shown {
    signal: c_uint,
    hook: c_ulong,
    /// It is GTK's thread's alone.
    _here: std::marker::PhantomData<*const ()>,
}

/// Has `told` called each time that GTK shows a widget of the program's, once
/// that is there and before it is drawn. It is called on the main thread, once
/// there is a widget, and so is `told`.
#[expect(unsafe_code, reason = "GObject is C")]
pub fn shown(told: impl Fn() + 'static) -> Shown {
    let told: Box<Told> = Box::new(Box::new(told));
    // SAFETY: the name is the program's own and ends in a zero.
    let widget = unsafe { g_type_from_name(c"GtkWidget".as_ptr()) };
    // SAFETY: so does this one, and the type is GTK's.
    let signal = unsafe { g_signal_lookup(c"show".as_ptr(), widget) };
    // SAFETY: the signal is GTK's. What goes with the hook is handed over here,
    // and `forget` takes it back once GObject has let go of the hook.
    let hook =
        unsafe { g_signal_add_emission_hook(signal, 0, tell, Box::into_raw(told).cast(), forget) };
    Shown {
        signal,
        hook,
        _here: std::marker::PhantomData,
    }
}

impl Drop for Shown {
    #[expect(unsafe_code, reason = "GObject is C")]
    fn drop(&mut self) {
        // SAFETY: the hook is of this signal, and is removed here alone.
        unsafe { g_signal_remove_emission_hook(self.signal, self.hook) };
    }
}

#[expect(unsafe_code, reason = "GObject is C")]
extern "C" fn tell(_: *mut c_void, _: c_uint, _: *const c_void, with: *mut c_void) -> c_int {
    // SAFETY: it is what `shown` handed over, and is there until `forget`.
    let told = unsafe { &*with.cast::<Told>() };
    told();
    // It goes on hearing.
    1
}

#[expect(unsafe_code, reason = "GObject is C")]
extern "C" fn forget(with: *mut c_void) {
    // SAFETY: it is what `shown` handed over, and nobody calls the hook again.
    drop(unsafe { Box::from_raw(with.cast::<Told>()) });
}
