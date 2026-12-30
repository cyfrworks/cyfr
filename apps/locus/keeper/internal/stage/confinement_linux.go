// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package stage

import (
	"errors"
	"fmt"
	"os"
	"strings"

	"golang.org/x/sys/unix"
)

// The confinement a space's files need. Every Locus container runs with its
// system paths unmasked, since a /proc that Docker has masked lets no space
// mount its own, and on a host with AppArmor under this release's profile,
// which denies again what Docker masked or made read-only and lets a space
// mount its files and make its own message queues. The profile's name
// carries its content (cyfr's package apparmor), Docker starts a container
// only under a profile the host has loaded by that name, and the keeper
// proves at boot that it runs under its image's name, enforced
// (Confinement). The profile's content is its tests' to prove. Where the
// host enforces no AppArmor, nothing stands in the masks' place, and the
// keeper alone, never a space, may write /proc/sys.

// ProfileNameFile is where the image keeps the name of the profile its
// release runs under: cyfr's apps/codex/internal/apparmor/name.
const ProfileNameFile = "/etc/cyfr/apparmor-profile"

// LoadProfile is the one command that loads this release's profile on the
// host, its name in place of %[1]s: cyfr prints the profile built into it,
// and root writes and loads it.
const LoadProfile = "cyfr apparmor-profile | sudo sh -c 'cat > /etc/apparmor.d/%[1]s && apparmor_parser -r -W /etc/apparmor.d/%[1]s'"

// labelFile is where the kernel says this process's AppArmor label, and no
// other module's: /proc/self/attr/current is whichever module answers there,
// so a host with SELinux gives an SELinux label.
const labelFile = "/proc/self/attr/apparmor/current"

// enabledFile is where the AppArmor module says whether it is on, "Y" where it
// is: the kernel's word beside the label's, where there is no label.
const enabledFile = "/sys/module/apparmor/parameters/enabled"

// modulesFile is where whichever module answers there says this process's
// label. dockerSELinuxType is in it where Docker's daemon runs with
// selinux-enabled: the type it gives a container, whose policy lets no space
// mount its files and opens no folder of the host's that has not been given
// to containers.
const (
	modulesFile       = "/proc/self/attr/current"
	dockerSELinuxType = ":container_t:"
)

// appArmorLabel is this process's AppArmor label, or "" where the host
// enforces no AppArmor, which two of the kernel's answers say together: there
// is no label, its file not there, or EINVAL for a module that is off, and the
// module is not there or says "N". A label that cannot be read, or is not there
// while the module says anything else, is an error, never "".
func appArmorLabel(read func(string) ([]byte, error)) (string, error) {
	raw, err := read(labelFile)
	if err != nil && !errors.Is(err, unix.ENOENT) && !errors.Is(err, unix.EINVAL) {
		return "", fmt.Errorf("reading the container's AppArmor label: %w", err)
	}
	if label := strings.TrimRight(string(raw), "\x00\n"); label != "" {
		return label, nil
	}
	on, err := read(enabledFile)
	switch {
	case errors.Is(err, unix.ENOENT):
		return "", nil
	case err != nil:
		return "", fmt.Errorf("the container has no AppArmor label, and whether this host's AppArmor is on cannot be read: %w", err)
	}
	switch says := strings.TrimSpace(string(on)); says {
	case "N":
		return "", nil
	case "Y":
		return "", errors.New("this host's AppArmor is on, and the container has no AppArmor label")
	default:
		return "", fmt.Errorf("the container has no AppArmor label, and whether this host's AppArmor is on is not known from %q", says)
	}
}

// profileName is the name of the profile the file at path names, "" when
// it names none.
func profileName(read func(string) ([]byte, error), path string) string {
	raw, err := read(path)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(raw))
}

// Confinement proves, in the keeper's own container, that the host
// enforces this release's profile: the container's label is the image's
// profile name, in enforce mode. It answers false, and no error, where the
// host enforces no AppArmor: nothing then stands in the masks' place. A
// container that Docker confines by SELinux is refused.
func Confinement() (enforced bool, err error) { return confinement(os.ReadFile) }

func confinement(read func(string) ([]byte, error)) (enforced bool, err error) {
	label, unread := appArmorLabel(read)
	if unread == nil && label == "" {
		if raw, err := read(modulesFile); err == nil && strings.Contains(string(raw), dockerSELinuxType) {
			return false, fmt.Errorf("this Docker daemon runs with selinux-enabled, which Locus does not support (the container's SELinux label is %q). Run it on a host whose Docker daemon does not have that setting, or give it a Docker daemon of its own. Turning the setting off in this daemon would take SELinux's separation from every other container it runs",
				strings.TrimRight(string(raw), "\x00\n"))
		}
		return false, nil
	}
	name := profileName(read, ProfileNameFile)
	if name == "" {
		return true, fmt.Errorf("the image names no AppArmor profile at %s", ProfileNameFile)
	}
	under := fmt.Sprintf("Run `%s` on the host, and start the stack under it as docker-compose.yml names it from .env's CYFR_LOCUS_APPARMOR, which cyfr up and cyfr update write",
		fmt.Sprintf(LoadProfile, name))
	if unread != nil {
		return true, fmt.Errorf("%w, so nothing shows that this release's profile %s is enforced. %s", unread, name, under)
	}
	if label != name+" (enforce)" {
		return true, fmt.Errorf("the container runs under the AppArmor label %q, not this release's profile %s (enforce). %s", label, name, under)
	}
	return true, nil
}
