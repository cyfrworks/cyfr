// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
)

// pathMark ends the line that the installer (scripts/install.sh) adds to a
// person's own shell file, where they say yes, so that a new terminal finds
// cyfr by its name.
const pathMark = "# added by the CYFR installer"

// shellFiles are the files the installer may have added it to: bash's, zsh's
// and fish's, each where that shell reads it.
func shellFiles() []string {
	home, err := os.UserHomeDir()
	if err != nil {
		return nil
	}
	files := []string{
		filepath.Join(home, ".bashrc"), filepath.Join(home, ".bash_profile"), filepath.Join(home, ".bash_login"), filepath.Join(home, ".profile"),
		filepath.Join(home, ".zshrc"), filepath.Join(home, ".config", "fish", "config.fish"),
	}
	if own := os.Getenv("ZDOTDIR"); own != "" && own != home {
		files = append(files, filepath.Join(own, ".zshrc"))
	}
	if own := os.Getenv("XDG_CONFIG_HOME"); own != "" && own != filepath.Join(home, ".config") {
		files = append(files, filepath.Join(own, "fish", "config.fish"))
	}
	return files
}

// withoutPathLine answers data without the lines that end with pathMark, and
// whether it had one.
func withoutPathLine(data []byte) ([]byte, bool) {
	var kept []byte
	for _, line := range bytes.SplitAfter(data, []byte("\n")) {
		if !strings.HasSuffix(strings.TrimRight(string(line), "\r\n"), pathMark) {
			kept = append(kept, line...)
		}
	}
	return kept, len(kept) != len(data)
}

// pathLines are the shell files that have such a line.
func pathLines() []string {
	var have []string
	for _, file := range shellFiles() {
		if data, err := os.ReadFile(file); err == nil {
			if _, has := withoutPathLine(data); has {
				have = append(have, file)
			}
		}
	}
	return have
}

// removePathLine takes the line out of file and leaves everything else of it as
// it is, its mode too. A file that is a link stays one. It is replaced whole,
// so that it is never there by half.
func removePathLine(file string) error {
	file, err := filepath.EvalSymlinks(file)
	if err != nil {
		return err
	}
	info, err := os.Stat(file)
	if err != nil {
		return err
	}
	data, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	kept, _ := withoutPathLine(data)
	staged, err := os.CreateTemp(filepath.Dir(file), ".cyfr-*")
	if err != nil {
		return err
	}
	defer os.Remove(staged.Name())
	_, err = staged.Write(kept)
	if synced := staged.Sync(); err == nil {
		err = synced
	}
	if closed := staged.Close(); err == nil {
		err = closed
	}
	if err == nil {
		err = os.Chmod(staged.Name(), info.Mode().Perm())
	}
	if err != nil {
		return err
	}
	return os.Rename(staged.Name(), file)
}

// lineWords names the line in file, as a person reads it.
func lineWords(file string) string {
	return "the line in " + file + " that adds the cyfr command to your PATH"
}
