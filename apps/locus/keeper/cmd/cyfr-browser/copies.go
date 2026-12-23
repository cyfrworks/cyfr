// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
)

// copies are what Chrome's profile holds that Chrome itself makes or fetches
// again, and that grows with use: the cache of what it loaded, those of the
// code, the drawing and the shaders it compiled, and the reports on itself
// that nothing sends (main.go). What a site put there stays, its service
// workers and the caches its pages fill among it: that may be the one copy a
// person has.
var copies = []string{
	"Default/Cache", "Default/Code Cache", "Default/Shared Dictionary",
	"Default/GPUCache", "Default/DawnGraphiteCache", "Default/DawnWebGPUCache",
	"GrShaderCache", "GraphiteDawnCache", "ShaderCache", "GPUPersistentCache",
	"BrowserMetrics*",
}

// removeCopies removes copies from profile, whose Chrome has exited, and
// follows no link out of it. What a stop did not get to, since it was killed
// or a removal failed, which log is told, the next removes.
func removeCopies(profile string, log io.Writer) {
	held, err := os.OpenRoot(profile)
	if errors.Is(err, fs.ErrNotExist) {
		return
	}
	if err != nil {
		fmt.Fprintf(log, "cyfr-browser: the copies the profile holds are not removed yet: %v\n", err)
		return
	}
	defer held.Close()
	for _, pattern := range copies {
		found, _ := fs.Glob(held.FS(), pattern)
		for _, path := range found {
			if err := held.RemoveAll(path); err != nil {
				fmt.Fprintf(log, "cyfr-browser: a copy the profile holds is not removed yet: %v\n", err)
			}
		}
	}
}
