// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !windows

package access

import "os"

// MkdirPrivate makes the folder dir, which no other account may enter from
// its first instant on. A dir that is there already is fs.ErrExist.
func MkdirPrivate(dir string) error { return os.Mkdir(dir, 0o700) }

// CreatePrivate makes a new file in dir for writing, named by pattern as
// os.CreateTemp names one, which no other account may open.
func CreatePrivate(dir, pattern string) (*os.File, error) { return os.CreateTemp(dir, pattern) }

// ModeOf is the permissions of the file at name, which info is of.
func ModeOf(_ string, info os.FileInfo) os.FileMode { return info.Mode().Perm() }

// What follows is of the access lists by which Windows says who may open a file.
// Here its mode says it: no file has one, and each does nothing.

func ListOf(string) (string, error) { return "", nil }

func Effective(string) string { return "" }

func Shut(string) bool { return false }

func ListFor(os.FileMode) string { return "" }

func Settle(string, os.FileMode) error { return nil }

func SettleLike(string, string, os.FileMode) error { return nil }

func GiveList(string, string) error { return nil }

func KeepList(string, string) error { return nil }
