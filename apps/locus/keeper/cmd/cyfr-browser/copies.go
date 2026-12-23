// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
)

// copies are what Chrome's profile holds that a site gives again or Chrome
// makes again, and that grows with use: the cache of what it loaded, those
// of the code and the drawing it compiled, those pages fill themselves with
// the service workers that answer from them, and the reports on itself that
// nothing sends (main.go). A worker goes with its cache: one left standing
// has filled its cache already and would answer its page nothing, while a
// page without one loads from its site and installs it again. What a person
// would miss stays: a site's cookies, storage and databases, and Chrome's
// own settings.
var copies = []string{
	"Default/Cache", "Default/Code Cache", "Default/Shared Dictionary",
	"Default/GPUCache", "Default/DawnGraphiteCache", "Default/DawnWebGPUCache",
	"GrShaderCache", "GraphiteDawnCache", "ShaderCache", "GPUPersistentCache",
	"Default/Service Worker", "Default/WebStorage/*/CacheStorage",
	"BrowserMetrics*",
}

// removeCopies removes copies from profile, whose Chrome has exited. What a
// stop did not get to, since it was killed or a removal failed, which log is
// told, the next removes.
func removeCopies(profile string, log io.Writer) {
	for _, pattern := range copies {
		found, _ := filepath.Glob(filepath.Join(profile, pattern))
		for _, path := range found {
			if err := os.RemoveAll(path); err != nil {
				fmt.Fprintf(log, "cyfr-browser: a copy the profile holds is not removed yet: %v\n", err)
			}
		}
	}
}
