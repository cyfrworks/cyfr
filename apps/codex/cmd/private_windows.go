// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"os"
	"unsafe"

	"golang.org/x/sys/windows"
)

// mkdirPrivate makes the folder dir, which no other account may enter from
// its first instant on: Windows gives a new folder its parent's access list,
// so it is made with one of its own (private), which what is made in it
// takes. On a disk that keeps no access lists it makes none and fails. A dir
// that is there already is fs.ErrExist.
func mkdirPrivate(dir string) error {
	name, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return err
	}
	security, mine, err := private()
	if err != nil {
		return err
	}
	if err := windows.CreateDirectory(name, security); err != nil {
		return &os.PathError{Op: "mkdir", Path: dir, Err: err}
	}
	if err := heldPrivate(dir, mine); err != nil {
		os.Remove(dir)
		return &os.PathError{Op: "mkdir", Path: dir, Err: err}
	}
	return nil
}

// createPrivate makes the new file name for writing, which no other account
// may open, whatever its folder lets them. One that is there already is
// fs.ErrExist.
func createPrivate(name string) (*os.File, error) {
	at, err := windows.UTF16PtrFromString(name)
	if err != nil {
		return nil, err
	}
	security, _, err := private()
	if err != nil {
		return nil, err
	}
	h, err := windows.CreateFile(at, windows.GENERIC_WRITE, windows.FILE_SHARE_READ, security, windows.CREATE_NEW, windows.FILE_ATTRIBUTE_NORMAL, 0)
	if err != nil {
		return nil, &os.PathError{Op: "open", Path: name, Err: err}
	}
	return os.NewFile(uintptr(h), name), nil
}

// private is the access list of what is this account's alone: full control
// for it and for the system, passed on to what is made in it, and nothing of
// the folders above; and the two it names.
func private() (*windows.SecurityAttributes, []*windows.SID, error) {
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return nil, nil, err
	}
	system, err := windows.CreateWellKnownSid(windows.WinLocalSystemSid)
	if err != nil {
		return nil, nil, err
	}
	list := "D:P"
	mine := []*windows.SID{user.User.Sid, system}
	for _, sid := range mine {
		list += "(A;OICI;FA;;;" + sid.String() + ")"
	}
	sd, err := windows.SecurityDescriptorFromString(list)
	if err != nil {
		return nil, nil, err
	}
	return &windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd}, mine, nil
}

// heldPrivate is why the access list of the file or folder at name lets in
// another than mine: a disk without access lists answers none.
func heldPrivate(name string, mine []*windows.SID) error {
	sd, err := windows.GetNamedSecurityInfo(name, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return err
	}
	acl, _, err := sd.DACL()
	if err != nil || acl == nil {
		return errors.New("the disk keeps no access list for it, so every account could read what is in it")
	}
	for i := range uint32(acl.AceCount) {
		var ace *windows.ACCESS_ALLOWED_ACE
		if err := windows.GetAce(acl, i, &ace); err != nil {
			return err
		}
		sid := (*windows.SID)(unsafe.Pointer(&ace.SidStart))
		if !sid.Equals(mine[0]) && !sid.Equals(mine[1]) {
			return errors.New("another account may read what is in it")
		}
	}
	return nil
}
