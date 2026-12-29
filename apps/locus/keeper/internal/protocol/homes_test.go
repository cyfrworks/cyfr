// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package protocol

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// A home is unknown without its file, and with one that is not as it should be,
// which the keeper's log is told; one whose file this machine could not read is
// neither known nor unknown.
func TestAHomeKeyIsOfAHomeWhoseFileIsAsItShouldBe(t *testing.T) {
	const home = "abcdefghijklmnop"
	folder := locushomes.Folder(t.TempDir())
	homes := filepath.Join(string(folder), "homes")
	if err := os.Mkdir(homes, 0o700); err != nil {
		t.Fatal(err)
	}
	asks := func(code string, logs bool) {
		t.Helper()
		reply, err := HomesReply(folder, locushomes.Identity{}, "runtime", &Request{Type: TypeHomeKey, ID: "1", HomeID: home, Service: "wrk_a"})
		refused, is := reply.(ErrorReply)
		if is != (code != "") || is && refused.Code != code || (err != nil) != logs {
			t.Errorf("it is answered %+v, and the log is told %v", reply, err)
		}
	}
	asks(CodeUnknownHome, false)
	path := filepath.Join(homes, home+".json")
	text := `{"memory_bytes":null,"processors":null,"secret":"` + strings.Repeat("0f", 32) + `","v":1}`
	if err := locushomes.WriteFile(path, []byte(text), 0o400); err != nil {
		t.Fatal(err)
	}
	asks("", false)
	if err := os.Chmod(path, 0o444); err != nil {
		t.Fatal(err)
	}
	asks(CodeUnknownHome, true)
	if os.Geteuid() == 0 {
		return // Nothing keeps root from its own folder.
	}
	if err := os.Chmod(homes, 0); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.Chmod(homes, 0o700) }()
	asks(CodeUnavailable, true)
}
