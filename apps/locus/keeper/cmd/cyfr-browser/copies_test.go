// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"path/filepath"
	"testing"
)

// What a site gives again goes, a stop that found a profile with none of it
// is no failure, and what a person would miss stays.
func TestAProfileKeepsWhatAPersonWouldMiss(t *testing.T) {
	profile := t.TempDir()
	gone := []string{"Default/Cache/Cache_Data/data_1", "Default/Code Cache/js/index", "Default/GPUCache/data_1",
		"Default/Service Worker/Database/LOG", "Default/Service Worker/CacheStorage/1/index",
		"Default/WebStorage/3/CacheStorage/2/index", "ShaderCache/data_1", "BrowserMetrics/BrowserMetrics-1.pma",
		"BrowserMetrics-spare.pma"}
	kept := []string{"Default/Cookies", "Default/Local Storage/leveldb/LOG", "Default/IndexedDB/a/LOG",
		"Default/WebStorage/3/IndexedDB/LOG", "Default/WebStorage/QuotaManager", "Default/Preferences", "Local State"}
	for _, path := range append(gone, kept...) {
		write(t, filepath.Join(profile, path), "held")
	}
	var log bytes.Buffer
	for range 2 {
		removeCopies(profile, &log)
	}
	if log.Len() != 0 {
		t.Errorf("it said %q", log.String())
	}
	for _, path := range gone {
		if exists(filepath.Join(profile, path)) {
			t.Errorf("%s is still there", path)
		}
	}
	for _, path := range kept {
		if !exists(filepath.Join(profile, path)) {
			t.Errorf("%s was removed", path)
		}
	}
}
