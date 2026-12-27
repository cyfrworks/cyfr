// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import "fmt"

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
