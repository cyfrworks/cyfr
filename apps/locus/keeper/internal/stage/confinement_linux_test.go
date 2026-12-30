// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package stage

import (
	_ "embed"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

//go:embed docker_paths.json
var dockerPathsJSON []byte

// releaseProfileName is the file that names this tree's profile.
const releaseProfileName = "../../../../codex/internal/apparmor/name"

// The keeper goes on where the host enforces no AppArmor, an SELinux host
// whose Docker leaves its containers alone among them, and where it runs
// under its image's profile, enforced. A container that Docker confines by
// SELinux refuses its start, and so does every other answer of an AppArmor
// host: another profile, this one in complain mode, none, a label that
// cannot be read or is not there, and an image that names no profile.
func TestTheKeeperStartsWithoutAppArmorOrUnderItsProfileAlone(t *testing.T) {
	const profile = "cyfr-locus-0123456789ab"
	const selinux = "system_u:system_r:container_runtime_t:s0\x00"
	type answers map[string]any
	for _, c := range []struct {
		host     string
		answers  answers
		enforced bool
		refusal  string
	}{
		{"SELinux, and a kernel without AppArmor", answers{modulesFile: selinux}, false, ""},
		{"SELinux, and AppArmor off", answers{modulesFile: selinux, labelFile: unix.EINVAL, enabledFile: "N\n"}, false, ""},
		{"SELinux, and Docker with selinux-enabled", answers{modulesFile: "system_u:system_r:container_t:s0:c12,c345\x00"}, false, `selinux-enabled, which Locus does not support (the container's SELinux label is "system_u:system_r:container_t:s0:c12,c345"). Run it on a host whose Docker daemon does not have that setting, or give it a Docker daemon of its own. Turning the setting off in this daemon would take SELinux's separation from every other container`},
		{"no such module", answers{modulesFile: unix.EINVAL}, false, ""},
		{"AppArmor off", answers{labelFile: unix.EINVAL, enabledFile: "N\n"}, false, ""},
		{"AppArmor on, its label's file not there", answers{modulesFile: "docker-default (enforce)\n", enabledFile: "Y\n"}, true, "this host's AppArmor is on, and the container has no AppArmor label"},
		{"AppArmor on, its label refused as if it were off", answers{labelFile: unix.EINVAL, enabledFile: "Y\n"}, true, "this host's AppArmor is on, and the container has no AppArmor label"},
		{"AppArmor on, a blank label", answers{labelFile: "\n", enabledFile: "Y\n"}, true, "this host's AppArmor is on, and the container has no AppArmor label"},
		{"no label, and a module that cannot be asked", answers{enabledFile: unix.EACCES}, true, "whether this host's AppArmor is on cannot be read"},
		{"no label, and a module that says neither", answers{labelFile: unix.EINVAL, enabledFile: "0\n"}, true, `whether this host's AppArmor is on is not known from "0"`},
		{"no label, and a module that says nothing", answers{labelFile: unix.EINVAL, enabledFile: ""}, true, "whether this host's AppArmor is on is not known"},
		{"AppArmor, this profile", answers{modulesFile: profile + " (enforce)\n", labelFile: profile + " (enforce)\n"}, true, ""},
		{"AppArmor beside SELinux, this profile", answers{modulesFile: selinux, labelFile: profile + " (enforce)\n"}, true, ""},
		{"AppArmor, Docker's own profile", answers{labelFile: "docker-default (enforce)\n"}, true, `the AppArmor label "docker-default (enforce)", not this release's profile ` + profile},
		{"AppArmor beside SELinux, Docker's own profile", answers{modulesFile: selinux, labelFile: "docker-default (enforce)\n"}, true, `the AppArmor label "docker-default (enforce)"`},
		{"AppArmor, this profile in complain mode", answers{labelFile: profile + " (complain)\n"}, true, `the AppArmor label "` + profile + ` (complain)"`},
		{"AppArmor, no profile", answers{labelFile: "unconfined\n"}, true, `the AppArmor label "unconfined"`},
		{"AppArmor, a label that cannot be read", answers{labelFile: unix.EACCES}, true, "reading the container's AppArmor label"},
		{"AppArmor, an image that names no profile", answers{labelFile: profile + " (enforce)\n", ProfileNameFile: unix.ENOENT}, true, "names no AppArmor profile"},
	} {
		t.Run(c.host, func(t *testing.T) {
			enforced, err := confinement(func(path string) ([]byte, error) {
				answer, ok := c.answers[path]
				if !ok && path == ProfileNameFile {
					answer = profile + "\n"
				}
				switch answer := answer.(type) {
				case string:
					return []byte(answer), nil
				case unix.Errno:
					return nil, &fs.PathError{Op: "read", Path: path, Err: answer}
				}
				return nil, &fs.PathError{Op: "open", Path: path, Err: unix.ENOENT}
			})
			if enforced != c.enforced {
				t.Errorf("AppArmor enforced: %v, want %v", enforced, c.enforced)
			}
			if c.refusal == "" && err != nil {
				t.Errorf("the keeper refuses to start: %v", err)
			}
			if c.refusal != "" && (err == nil || !strings.Contains(err.Error(), c.refusal)) {
				t.Errorf("the refusal is %v, want it to say %q", err, c.refusal)
			}
			// What an AppArmor host is to do is said by name.
			if enforced && err != nil && c.answers[ProfileNameFile] == nil && (!strings.Contains(err.Error(), "/etc/apparmor.d/"+profile) || !strings.Contains(err.Error(), "CYFR_LOCUS_APPARMOR")) {
				t.Errorf("the refusal %q does not name the profile to load and the setting it is started under", err)
			}
		})
	}
}

// Under this release's profile, with the system paths unmasked as every
// Locus container runs, every path Docker 29.1.3 masks (docker_paths.json)
// refuses a read and every file below a path it makes read-only refuses a
// write, to root: the profile stands in for Docker's two lists whole. Only
// the policy's EACCES counts as a denial; any other error fails, and so
// does an open. A masked directory refuses its own listing, so its own
// refusal is what is seen of it. Keeper CI's real-kernel step runs this as
// root under the profile and refuses a skip.
func TestTheProfileDeniesWhatDockerMasks(t *testing.T) {
	if os.Getuid() != 0 {
		t.Skip("the denials are root's to try: needs root")
	}
	name := profileName(os.ReadFile, releaseProfileName)
	label, err := appArmorLabel(os.ReadFile)
	if err != nil {
		t.Fatal(err)
	}
	if name == "" || label != name+" (enforce)" {
		t.Skipf("this process runs under %q, not this release's profile %q", label, name)
	}
	var lists struct{ Masked, Readonly []string }
	if err := json.Unmarshal(dockerPathsJSON, &lists); err != nil || len(lists.Masked) == 0 || len(lists.Readonly) == 0 {
		t.Fatalf("Docker's lists: %+v %v", lists, err)
	}
	tried := 0
	try := func(path string, flags int, what string) {
		tried++
		fd, err := unix.Open(path, flags|unix.O_CLOEXEC|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
		switch {
		case err == nil:
			_ = unix.Close(fd)
			t.Errorf("%s, which Docker %s, opens under the profile", path, what)
		case errors.Is(err, unix.ENOENT):
			tried--
		case !errors.Is(err, unix.EACCES):
			t.Errorf("%s, which Docker %s: %v, which is no denial of the policy", path, what, err)
		}
	}
	for _, pattern := range lists.Masked {
		paths, _ := filepath.Glob(pattern)
		for _, path := range paths {
			try(path, unix.O_RDONLY, "masks")
		}
	}
	for _, top := range lists.Readonly {
		_ = filepath.WalkDir(top, func(path string, d fs.DirEntry, err error) error {
			if err != nil {
				return nil
			}
			if info, err := d.Info(); err == nil && d.Type().IsRegular() && info.Mode().Perm()&0o200 != 0 {
				try(path, unix.O_WRONLY, "makes read-only")
			}
			return nil
		})
	}
	if tried == 0 {
		t.Fatal("no path of Docker's lists exists here to try")
	}
	t.Logf("%d paths refused", tried)
}
