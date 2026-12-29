// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// bounded is a wait sized for a loaded host: a runner's first attach and
// compile among it.
const bounded = 60 * time.Second

// waitFor waits for cond, bounded for a loaded host.
func waitFor(t *testing.T, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(bounded)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("the condition did not come within %v", bounded)
		}
		time.Sleep(5 * time.Millisecond) // sleep-ok: a bounded poll of a condition only the code's state shows
	}
}

// checkout is the checkout's root.
var checkout = func() string { p, _ := filepath.Abs("../../../../.."); return p }()

// vector decodes the named vector file's sections v names.
func vector(t *testing.T, file string, v any) {
	t.Helper()
	data, err := os.ReadFile(wiretest.Fixture(t, file))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, v); err != nil {
		t.Fatalf("%s: %v", file, err)
	}
}

const (
	testService = "wrk_4f3c2a1e9d8b7c6a"
	testHome    = "abcdefghijklmnop"
	testBoot    = "boot_01a09fee-2e4f-7a5b-9c6d-7e8f9a0b1c2d"
)

// testLog keeps every line the service logs, each checked for what no line
// may carry.
type testLog struct {
	mu    sync.Mutex
	lines []string
}

func (l *testLog) add(level, format string, args ...any) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.lines = append(l.lines, level+": "+fmt.Sprintf(format, args...))
}
func (l *testLog) Info(format string, args ...any)  { l.add("info", format, args...) }
func (l *testLog) Warn(format string, args ...any)  { l.add("warning", format, args...) }
func (l *testLog) Error(format string, args ...any) { l.add("error", format, args...) }

func (l *testLog) all() []string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]string(nil), l.lines...)
}

func (l *testLog) has(part string) bool { return l.count(part) > 0 }

// count is how many lines carry part.
func (l *testLog) count(part string) int {
	n := 0
	for _, line := range l.all() {
		if strings.Contains(line, part) {
			n++
		}
	}
	return n
}

func equal(t *testing.T, what string, got, want any) {
	t.Helper()
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("%s: got %v; want %v", what, got, want)
	}
}

// The listener's plain answers, as the tests read them.
const (
	okAnswer          = `{"v":4,"ok":true}`
	malformedAnswer   = `{"v":4,"error":"malformed"}`
	unavailableAnswer = `{"v":4,"error":"unavailable"}`
	notFoundAnswer    = `{"v":4,"error":"not_found"}`
)
