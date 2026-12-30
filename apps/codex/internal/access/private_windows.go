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
	"regexp"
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
	h, err := windows.CreateFile(at, windows.GENERIC_READ|windows.GENERIC_WRITE, windows.FILE_SHARE_READ, security, windows.CREATE_NEW, windows.FILE_ATTRIBUTE_NORMAL, 0)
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
// them: 0644 where it is open to whom its folder is and those are others too, and
// 0600 where it is this account's alone, somebody shut it (Shut), or who may open
// it cannot be read.
func ModeOf(name string, _ os.FileInfo) os.FileMode {
	list, err := ListOf(name)
	if err != nil || Shut(list) || list != "" && OthersOpen(name) == nil {
		return 0o600
	}
	return 0o644
}

// ListOf is the list of the file at name, "" on a disk that keeps none.
func ListOf(name string) (string, error) {
	sd, err := windows.GetNamedSecurityInfo(name, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return "", &os.PathError{Op: "read the access list of", Path: name, Err: err}
	}
	if acl, _, err := sd.DACL(); err != nil || acl == nil {
		return "", nil
	}
	return sd.String(), nil
}

// Shut reports whether list takes nothing from the folder: somebody said for
// the file itself who may open it.
func Shut(list string) bool {
	flags, _, _ := strings.Cut(list, "(")
	return strings.Contains(strings.TrimPrefix(flags, "D:"), "P")
}

// entry begins an entry of a list: its kind, and how it is inherited.
var entry = regexp.MustCompile(`(\([A-Z]+;)[A-Z]*;`)

// Effective is list as one of the file's own that lets the same accounts do the
// same, wherever the file lies: what of it came from a folder is said for the file
// itself. "" for none, or one Windows does not read.
func Effective(list string) string {
	sd, err := windows.SecurityDescriptorFromString(list)
	if list == "" || err != nil {
		return ""
	}
	_, entries, _ := strings.Cut(sd.String(), "(")
	if entries == "" {
		return ""
	}
	return "D:P" + entry.ReplaceAllString("("+entries, "$1;")
}

// ListFor is the list, as Effective has one, of a file whose permissions mode are
// for this account alone, and "" for others, who are whoever its folder lets.
func ListFor(mode os.FileMode) string {
	list, _, err := own()
	if err != nil || mode&0o077 != 0 {
		return ""
	}
	return Effective(list)
}

// Settle, SettleLike, GiveList and KeepList say who may open the file at name,
// which CreatePrivate made and which has no byte in it yet. Settle says it by the
// permissions mode: this account alone, or whoever its folder lets.
func Settle(name string, mode os.FileMode) error {
	if mode&0o077 == 0 || OthersOpen(name) != nil {
		return nil
	}
	return GiveList(name, inherited)
}

// SettleLike says it by the file it takes the place of, like: whoever may open
// that one, and nobody else where that cannot be read. By mode where there is
// none.
func SettleLike(name, like string, mode os.FileMode) error {
	if _, err := os.Lstat(like); errors.Is(err, fs.ErrNotExist) {
		return Settle(name, mode)
	}
	list, err := ListOf(like)
	switch {
	case err != nil:
		return nil
	case list == "":
		return Settle(name, mode)
	}
	return GiveList(name, list)
}

// GiveList gives the file the list, as ListOf answered it: what of it is the
// folder's comes from the folder again, and nothing does where the list is of the
// file's own alone. One that Windows does not take, or that would keep this
// account from the file, as another machine's may, leaves it this account's alone.
func GiveList(name, list string) error {
	if give(name, list) == nil && opens(name) {
		return nil
	}
	mine, _, err := own()
	if err != nil {
		return err
	}
	return give(name, mine)
}

// opens reports whether the file's list lets this account read it. It is asked
// with no privilege of an administrator's, which would open any.
func opens(name string) bool {
	at, err := windows.UTF16PtrFromString(name)
	if err != nil {
		return false
	}
	h, err := windows.CreateFile(at, windows.GENERIC_READ, windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE, nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0)
	if err != nil {
		return false
	}
	windows.CloseHandle(h)
	return true
}

// KeepList gives the file the list of another place or time, as Effective has it:
// no account more than those of it. Where its folder lets the very same accounts,
// it takes them from the folder.
func KeepList(name, list string) error {
	if folderGives(filepath.Dir(name)) == list {
		return GiveList(name, inherited)
	}
	return GiveList(name, list)
}

// folderGives is the list, as Effective has it, of a file that takes its own from
// the folder dir, "" where that cannot be told. An empty file is asked.
func folderGives(dir string) string {
	f, err := CreatePrivate(dir, ".list-*")
	if err != nil {
		return ""
	}
	f.Close()
	defer os.Remove(f.Name())
	if give(f.Name(), inherited) != nil {
		return ""
	}
	list, _ := ListOf(f.Name())
	return Effective(list)
}

func give(name, list string) error {
	refused := func(err error) error {
		return &os.PathError{Op: "give an access list to", Path: name, Err: err}
	}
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
	if acl == nil {
		return refused(errors.New("it lets every account do everything"))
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
