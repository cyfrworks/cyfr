// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `stub-home`: serves a home that answers by the catalog alone, for a
//! surface to be built against. It is this machine's own: it lets in whoever
//! presents any token or any session cookie, and has nothing of anyone's.
#![forbid(unsafe_code)]

use std::net::{Ipv4Addr, TcpListener};
use std::process::ExitCode;

use contracts_gen::load;
use contracts_gen::stub_home::StubHome;

const USAGE: &str = "usage: stub-home [port]";

/// The command line does not name a port.
const EXIT_USAGE: u8 = 64;

fn main() -> ExitCode {
    let mut args = std::env::args().skip(1);
    let port = match (args.next().map(|port| port.parse::<u16>()), args.next()) {
        (None, _) => 0,
        (Some(Ok(port)), None) => port,
        _ => {
            eprintln!("{USAGE}");
            return ExitCode::from(EXIT_USAGE);
        }
    };
    match serve(port) {
        Ok(()) => ExitCode::SUCCESS,
        Err(why) => {
            eprintln!("stub-home: {why}");
            ExitCode::FAILURE
        }
    }
}

fn serve(port: u16) -> Result<(), String> {
    let home = StubHome::read(&load::root()?)?;
    let bound = TcpListener::bind((Ipv4Addr::LOCALHOST, port));
    let listener = bound.map_err(|why| format!("port {port}: {why}"))?;
    let address = listener.local_addr().map_err(|why| why.to_string())?;
    println!("http://{address}");
    home.serve(&listener);
    Ok(())
}
