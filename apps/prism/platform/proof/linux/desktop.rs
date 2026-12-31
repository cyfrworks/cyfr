// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the app keeps on the computer, beside another account of it, and a
//! desktop that ends its person's session.

use std::fs;
use std::os::unix::fs::PermissionsExt as _;

use prism_platform::{own, session_ends};
use zbus::blocking::connection::Builder;

use crate::person::{Computer, attempt, sh, step};

/// KDE's session server, as far as a program asks it. What it is called, and
/// by which name it says whether it ends, is by its own interface file.
struct Sessions(bool);

#[zbus::interface(name = "org.kde.KSMServerInterface")]
impl Sessions {
    #[zbus(name = "isShuttingDown")]
    fn is_shutting_down(&self) -> bool {
        self.0
    }
}

pub fn proof(computer: &Computer) {
    println!("The desktop around it");
    step("another account of the computer reads nothing that the app keeps");
    let folder = computer.folder();
    let app = computer.starts();
    app.platform.holder.create_pending(&attempt()).unwrap();
    own::file(&folder.join("another")).unwrap();
    // The folders above it keep nobody out.
    sh("chmod 755 ~");
    let eve_reads = || {
        let all = format!("ls {0}; cat {0}/pending.pub", folder.display());
        sh(&format!(
            "sudo runuser -u eve -- sh -c '{all}' 2>/dev/null || true"
        ))
    };
    assert_eq!(eve_reads(), "");

    step("nor once it is started where an earlier one left it open");
    let opens = |path: &std::path::Path, mode: u32| {
        fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
    };
    opens(folder, 0o775);
    opens(&folder.join("pending.pub"), 0o664);
    assert!(eve_reads().contains("pending.pub"), "it is open to her");
    let again = computer.starts();
    assert_eq!(eve_reads(), "");
    again.platform.holder.destroy_pending().unwrap();
    fs::remove_file(folder.join("another")).unwrap();

    step("a desktop that ends the session says so, and any other says nothing");
    assert!(!session_ends());
    for ends in [false, true] {
        let desktop = Builder::session()
            .and_then(|it| it.name("org.kde.ksmserver"))
            .and_then(|it| it.serve_at("/KSMServer", Sessions(ends)))
            .and_then(|it| it.build())
            .unwrap();
        assert_eq!(session_ends(), ends);
        drop(desktop);
    }
}
