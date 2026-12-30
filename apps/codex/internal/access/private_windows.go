// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Windows has no modes: who may open a file or enter a folder is said by its
// access list, and one made without a list of its own takes its folder's. So
// what is this account's alone, which a mode with no bit for anybody else says,
// is made with a list of its own (own), and what others may read takes its
// folder's (inherited). A list is written here as Windows writes one in text
// (SDDL).

// inherited is the list of a file that has none of its own.
const inherited = "D:"

// own is the list of what is this account's alone: full control for it and for
// the system, passed on to what is made in it, and nothing of the folders above;
// and the two it names.
func own() (list string, mine []*windows.SID, err error) {
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return "", nil, err
	}
	system, err := windows.CreateWellKnownSid(windows.WinLocalSystemSid)
	if err != nil {
		return "", nil, err
	}
	list = "D:P"
	mine = []*windows.SID{user.User.Sid, system}
	for _, sid := range mine {
		list += "(A;OICI;FA;;;" + sid.String() + ")"
	}
	return list, mine, nil
}

func ownSecurity() (*windows.SecurityAttributes, error) {
	list, _, err := own()
	if err != nil {
		return nil, err
	}
	sd, err := windows.SecurityDescriptorFromString(list)
	if err != nil {
		return nil, err
	}
	return &windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd}, nil
}

// MkdirPrivate makes the folder dir, which no other account may enter from
// its first instant on, nor what is made in it. On a disk that keeps no access
// lists it makes none and fails. A dir that is there already is fs.ErrExist.
func MkdirPrivate(dir string) error {
	name, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return err
	}
	security, err := ownSecurity()
	if err != nil {
		return err
	}
	if err := windows.CreateDirectory(name, security); err != nil {
		return &os.PathError{Op: "mkdir", Path: dir, Err: err}
	}
	if err := OthersOpen(dir); err != nil {
		os.Remove(dir)
		return &os.PathError{Op: "mkdir", Path: dir, Err: err}
	}
	return nil
}

// CreatePrivate makes a new file in dir for writing, named by pattern as
// os.CreateTemp names one, which no other account may open, whatever dir lets
// them.
func CreatePrivate(dir, pattern string) (*os.File, error) {
	before, after, _ := strings.Cut(pattern, "*")
	for {
		var id [8]byte
		rand.Read(id[:])
		f, err := CreatePrivateAt(filepath.Join(dir, before+hex.EncodeToString(id[:])+after))
		if !errors.Is(err, fs.ErrExist) {
			return f, err
		}
	}
}

// CreatePrivateAt is CreatePrivate of the file name. One that is there already
// is fs.ErrExist.
func CreatePrivateAt(name string) (*os.File, error) {
	at, err := windows.UTF16PtrFromString(name)
	if err != nil {
		return nil, err
	}
	security, err := ownSecurity()
	if err != nil {
		return nil, err
	}
	h, err := windows.CreateFile(at, windows.GENERIC_WRITE, windows.FILE_SHARE_READ, security, windows.CREATE_NEW, windows.FILE_ATTRIBUTE_NORMAL, 0)
	if err != nil {
		return nil, &os.PathError{Op: "open", Path: name, Err: err}
	}
	return os.NewFile(uintptr(h), name), nil
}

// OthersOpen is why another account than this one and the system may open the
// file or enter the folder at name, nil where none may. A disk without access
// lists answers that every one may.
func OthersOpen(name string) error {
	_, mine, err := own()
	if err != nil {
		return err
	}
	sd, err := windows.GetNamedSecurityInfo(name, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return err
	}
	acl, _, err := sd.DACL()
	if err != nil || acl == nil {
		return errors.New("the disk keeps no access list for it, so every account may open it")
	}
	for i := range uint32(acl.AceCount) {
		var ace *windows.ACCESS_ALLOWED_ACE
		if err := windows.GetAce(acl, i, &ace); err != nil {
			return err
		}
		sid := (*windows.SID)(unsafe.Pointer(&ace.SidStart))
		if !sid.Equals(mine[0]) && !sid.Equals(mine[1]) {
			return errors.New("another account may open it")
		}
	}
	return nil
}

// ModeOf is the permissions of the file at name as a system with modes has
// them: 0600 where no other account may open it, and else 0644.
func ModeOf(name string, _ os.FileInfo) os.FileMode {
	if OthersOpen(name) == nil {
		return 0o600
	}
	return 0o644
}

// ListOf is the list of the file at name.
func ListOf(name string) (string, error) {
	sd, err := windows.GetNamedSecurityInfo(name, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return "", &os.PathError{Op: "read the access list of", Path: name, Err: err}
	}
	return sd.String(), nil
}

// Settle lets those open the file at name, made by CreatePrivate, who are to:
// those of list where there is one, as ListOf answered it, and else those the
// permissions mode are for, this account alone or whoever its folder lets.
func Settle(name string, mode os.FileMode, list string) error {
	switch {
	case list != "":
		return GiveList(name, list)
	case mode&0o077 == 0 || OthersOpen(name) != nil:
		return nil
	}
	return GiveList(name, inherited)
}

// GiveList gives the file at name the list, as ListOf answered it: what of it is
// the folder's comes from the folder again, and nothing does where the list is of
// its own alone.
func GiveList(name, list string) error {
	refused := func(err error) error { return &os.PathError{Op: "give an access list to", Path: name, Err: err} }
	sd, err := windows.SecurityDescriptorFromString(list)
	if err != nil {
		return refused(err)
	}
	control, _, err := sd.Control()
	if err != nil {
		return refused(err)
	}
	acl, _, err := sd.DACL()
	if err != nil {
		return refused(err)
	}
	what := windows.SECURITY_INFORMATION(windows.DACL_SECURITY_INFORMATION | windows.UNPROTECTED_DACL_SECURITY_INFORMATION)
	if control&windows.SE_DACL_PROTECTED != 0 {
		what = windows.DACL_SECURITY_INFORMATION | windows.PROTECTED_DACL_SECURITY_INFORMATION
	}
	if err := windows.SetNamedSecurityInfo(name, windows.SE_FILE_OBJECT, what, nil, nil, acl, nil); err != nil {
		return refused(err)
	}
	return nil
}
