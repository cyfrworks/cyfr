// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"errors"
	"io/fs"
	"os"
	"sync"
)

// TakeShared takes the lock at path, which every account of this computer may
// take, at once or not at all, and answers what lets it go. busy is that another
// holds it. The lock goes with this process, however that ends.
func TakeShared(path string) (release func(), busy bool, err error) {
	for {
		f, err := openShared(path)
		if err != nil {
			return nil, false, err
		}
		held, err := f.Stat()
		if err == nil && !held.Mode().IsRegular() {
			err = &fs.PathError{Op: "lock", Path: path, Err: errors.New("it is no file")}
		}
		if err == nil {
			busy, err = lockExclusive(f)
		}
		if err != nil || busy {
			f.Close()
			return nil, busy, err
		}
		release := sync.OnceFunc(func() {
			unlockExclusive(f)
			f.Close()
		})
		// One that was cleaned away meanwhile keeps nobody out.
		if now, err := os.Stat(path); err == nil && os.SameFile(held, now) {
			return release, false, nil
		}
		release()
	}
}
