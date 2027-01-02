// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::io;
use std::os::unix::fs::MetadataExt as _;
use std::path::Path;

use rustix::fs::{XattrFlags, getxattr, removexattr, setxattr};
use rustix::io::Errno;

/// The attribute that holds a file's access list.
const LIST: &str = "system.posix_acl_access";
/// The most bytes that an attribute holds.
const MOST: usize = 64 * 1024;

/// Gives the file at `to` the access list of the one at `from`, or none where that
/// has none, though its folder gives one to every new file. What it says of the file's own group is meant for the group `from` is of,
/// so it is given to no file of another.
pub fn keeps_list(from: &Path, to: &Path) -> io::Result<()> {
    let mut list = vec![0; MOST];
    let length = match getxattr(from, LIST, &mut list[..]) {
        Err(Errno::NODATA | Errno::OPNOTSUPP) => {
            return match removexattr(to, LIST) {
                Err(Errno::NODATA | Errno::OPNOTSUPP) => Ok(()),
                removed => Ok(removed?),
            };
        }
        read => read?,
    };
    if from.metadata()?.gid() != to.metadata()?.gid() {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    Ok(setxattr(to, LIST, &list[..length], XattrFlags::empty())?)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Its owner writes, and one person beside them reads: nobody of its group does,
    /// though that is where its mode has what the list lets anybody have at most.
    #[test]
    fn whoever_an_access_list_names_is_all_it_opens_a_file_to() {
        const NOBODY: u32 = 65_534;
        const NONE: u32 = u32::MAX;
        let mut list = 2_u32.to_le_bytes().to_vec();
        for (tag, may, whom) in [
            (1_u16, 6_u16, NONE),
            (2, 4, NOBODY),
            (4, 0, NONE),
            (16, 4, NONE),
            (32, 0, NONE),
        ] {
            list.extend(tag.to_le_bytes());
            list.extend(may.to_le_bytes());
            list.extend(whom.to_le_bytes());
        }
        let folder = std::env::temp_dir().join(format!("cyfr-list-{}", std::process::id()));
        std::fs::create_dir(&folder).unwrap();
        let (from, to) = (folder.join("from"), folder.join("to"));
        for at in [&from, &to] {
            std::fs::write(at, "one").unwrap();
        }
        keeps_list(&from, &to).unwrap();
        assert_eq!(getxattr(&to, LIST, &mut [0; MOST][..]), Err(Errno::NODATA));
        setxattr(&from, LIST, &list, XattrFlags::empty()).unwrap();
        keeps_list(&from, &to).unwrap();
        let mut has = [0; MOST];
        let length = getxattr(&to, LIST, &mut has[..]).unwrap();
        removexattr(&from, LIST).unwrap();
        keeps_list(&from, &to).unwrap();
        let left = getxattr(&to, LIST, &mut [0; MOST][..]);
        std::fs::remove_dir_all(&folder).unwrap();
        assert_eq!(has[..length], list);
        assert_eq!(left, Err(Errno::NODATA));
    }
}
