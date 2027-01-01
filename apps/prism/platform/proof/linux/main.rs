// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What `prism-platform` brings on Linux, held to a desktop's own services:
//! its login manager, its keyring and polkit. run.sh starts it as a desktop
//! starts a program, for `ada`, in the container of the Dockerfile beside it.
//! It is run nowhere else.

#[cfg(target_os = "linux")]
mod bare;
#[cfg(target_os = "linux")]
mod desktop;
#[cfg(target_os = "linux")]
mod key;
#[cfg(target_os = "linux")]
mod lock;
#[cfg(target_os = "linux")]
mod locker;
#[cfg(target_os = "linux")]
mod person;
#[cfg(target_os = "linux")]
mod prompt;

fn main() {
    #[cfg(target_os = "linux")]
    {
        let told = std::env::args().nth(1);
        if told.as_deref() == Some(bare::NOTHING) {
            return bare::holds();
        }
        let computer = person::Computer::new();
        if told.as_deref() == Some(person::ELSEWHERE) {
            return println!("{:?}", computer.starts().platform.watch.state());
        }
        key::proof(&computer);
        prompt::proof(&computer);
        desktop::proof(&computer);
        lock::proof(&computer);
        bare::proof();
        println!("proved");
    }
}
