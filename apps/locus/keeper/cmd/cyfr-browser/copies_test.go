// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"io"
	"os"
	"path/filepath"
	"testing"
)

// What Chrome makes or fetches again goes, a stop that found a profile with
// none of it is no failure, and what a site put there stays, which may be the
// one copy a person has.
func TestAProfileKeepsWhatAPersonWouldMiss(t *testing.T) {
	profile := t.TempDir()
	gone := []string{"Default/Cache/Cache_Data/data_1", "Default/Code Cache/js/index", "Default/GPUCache/data_1",
		"ShaderCache/data_1", "BrowserMetrics/BrowserMetrics-1.pma",
		"BrowserMetrics-spare.pma"}
	kept := []string{"Default/Cookies", "Default/Local Storage/leveldb/LOG", "Default/IndexedDB/a/LOG",
		"Default/Service Worker/Database/LOG", "Default/Service Worker/CacheStorage/1/index",
		"Default/WebStorage/3/CacheStorage/2/index", "Default/WebStorage/3/IndexedDB/LOG", "Default/WebStorage/QuotaManager", "Default/Preferences", "Local State"}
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

// A folder of the profile may be a link to anywhere of the person's: nothing
// outside the profile goes by it.
func TestAProfilesCopiesAreItsOwn(t *testing.T) {
	for _, link := range []string{"Default", "Default/Cache", "BrowserMetrics"} {
		at := t.TempDir()
		profile, outside := filepath.Join(at, "profile"), filepath.Join(at, "outside")
		write(t, filepath.Join(outside, "Cache", "keep"), "held")
		write(t, filepath.Join(profile, "ShaderCache", "data_1"), "held")
		if err := os.MkdirAll(filepath.Dir(filepath.Join(profile, link)), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(outside, filepath.Join(profile, link)); err != nil {
			t.Fatal(err)
		}
		removeCopies(profile, io.Discard)
		if !exists(filepath.Join(outside, "Cache", "keep")) {
			t.Errorf("a file outside the profile went by its link %s", link)
		}
		if exists(filepath.Join(profile, "ShaderCache")) {
			t.Errorf("the profile's own copies stayed beside its link %s", link)
		}
	}
}
