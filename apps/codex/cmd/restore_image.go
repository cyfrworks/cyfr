// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
)

// haveImage makes sure the image the restored cyfr service runs is on this
// machine, pulling it, said first, when it is not: a restore onto a new
// machine has no image of the snapshot's release until it is pulled.
func (r *restorer) haveImage() error {
	ctx, cancel := r.detached(composeRunTimeout)
	_, err := r.dockerOutput(ctx, "image", "inspect", "--format", "{{.Id}}", r.config.image)
	cancel()
	if err == nil {
		return nil
	}
	fmt.Fprintf(r.out, "The snapshot's image %s is not on this machine; pulling it...\n", shortDigest(r.config.image))
	ctx, cancel = r.detached(pullTimeout)
	defer cancel()
	if err := r.docker(ctx, nil, nil, "pull", r.config.image); err != nil {
		return fmt.Errorf("docker pull %s failed (%v), and cyfr restore writes the storage through that image", r.config.image, err)
	}
	return nil
}

// makeAbsent makes p, an empty file 0600 when file or else a directory
// 0700, its directories first, when nothing is there, and answers what it
// may have made, the topmost first; nothing is changed where something
// is, or where this person may not look.
func makeAbsent(p string, file bool) ([]string, error) {
	var made []string
	for q := p; ; q = filepath.Dir(q) {
		if _, err := os.Lstat(q); !errors.Is(err, fs.ErrNotExist) || filepath.Dir(q) == q {
			break
		}
		made = append([]string{q}, made...)
	}
	if len(made) == 0 {
		return nil, nil
	}
	if !file {
		return made, os.MkdirAll(p, 0700)
	}
	if err := os.MkdirAll(filepath.Dir(p), 0700); err != nil {
		return made, err
	}
	f, err := os.OpenFile(p, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return made, err
	}
	return made, f.Close()
}
