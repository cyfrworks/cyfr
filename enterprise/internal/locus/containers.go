// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locus

import (
	"fmt"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// The two containers of a Locus, each as docker-compose.yml has it at the
// root of this repository, which says why of every right it has and has not.
// There is no device for a person's own machine: a hosted home's programs run
// in spaces.

const (
	controlFolder = "/run/cyfr-guard-control"
	noDevice      = "/dev/null"
	// serviceBytes is what of a Locus's memory is its own services', and not
	// its work's.
	serviceBytes = 800 << 20
	guardBytes   = 256 << 20
)

func device(in string) map[string]string {
	return map[string]string{"PathOnHost": noDevice, "PathInContainer": in, "CgroupPermissions": "rwm"}
}

func volume(home store.Home, what, in string, readOnly bool) map[string]any {
	return map[string]any{"Type": "volume", "Source": name(home, what), "Target": in, "ReadOnly": readOnly}
}

// contained is what both have: a root that nobody writes to, no right that
// is not named, and a core limit of 1, at which the kernel hands no core to
// anybody.
func contained(of map[string]any) map[string]any {
	for option, is := range map[string]any{
		"Init": true, "ReadonlyRootfs": true, "IpcMode": "none", "CapDrop": []string{"ALL"},
		"RestartPolicy": map[string]string{"Name": "unless-stopped"},
		"Ulimits":       []any{map[string]any{"Name": "core", "Soft": 1, "Hard": 1}},
		"LogConfig":     map[string]any{"Type": "json-file", "Config": map[string]string{"max-size": "10m", "max-file": "3"}},
	} {
		of[option] = is
	}
	return of
}

func (l *Loci) guard(home store.Home) map[string]any {
	_, machine, guard := l.addresses(home)
	return map[string]any{
		"Image": l.Image, "Labels": map[string]string{label: home.ID},
		"Entrypoint": []string{"cyfr-locus", "guard-control"},
		"Env": []string{
			// The machine is what no run is to reach, but for the home on it.
			"CYFR_GUARD_CONTROL_PLANE=" + machine.String(),
			fmt.Sprintf("CYFR_GUARD_HOST_API=%s:%d", machine, homePort),
			"CYFR_GUARD_CONTROL=" + controlFolder + "/guard.sock",
			"CYFR_PRIVATE_EGRESS_TARGETS=locus",
		},
		"Healthcheck": map[string]any{
			"Test": []string{"CMD", "cyfr-locus", "guard-check"}, "Interval": 10 * time.Second, "Timeout": 3 * time.Second,
			"StartPeriod": healthyWithin, "StartInterval": 500 * time.Millisecond, "Retries": 3,
		},
		"HostConfig": contained(map[string]any{
			"NetworkMode": name(home, "locus"), "CapAdd": []string{"NET_ADMIN"},
			"SecurityOpt": []string{"no-new-privileges:true", "seccomp=" + string(l.Guard)},
			"Sysctls":     map[string]string{"net.ipv4.ip_forward": "1", "net.ipv4.icmp_ratelimit": "0"},
			"Tmpfs":       map[string]string{"/run/cyfr-guard": "mode=0755,size=1m"},
			"Devices":     []any{device("/dev/net/tun")},
			"Mounts":      []any{volume(home, socket, controlFolder, false)},
			"Memory":      guardBytes,
		}),
		"NetworkingConfig": map[string]any{"EndpointsConfig": map[string]any{name(home, "locus"): map[string]any{
			"Aliases": []string{"locus"}, "IPAMConfig": map[string]string{"IPv4Address": guard.String()},
		}}},
	}
}

func (l *Loci) keeper(home store.Home, guard, key string) map[string]any {
	_, machine, _ := l.addresses(home)
	options := []string{"no-new-privileges:true", "writable-cgroups=true", "seccomp=" + string(l.Keeper)}
	if l.AppArmor != "" {
		options = append(options, "apparmor="+l.AppArmor)
	}
	return map[string]any{
		"Image": l.Image, "Labels": map[string]string{label: home.ID},
		"Env": []string{
			// The home knows one service of its Locus, the runtime. The others
			// have no key, and do not start.
			"LOCUS_RUNTIME_KEY=" + key, "LOCUS_RUNTIME_SERVICE_ID=" + service,
			fmt.Sprintf("LOCUS_RUNTIME_HOST_API_URL=http://%s:%d", machine, homePort),
			"LOCUS_RUNTIME_BIND=0.0.0.0", fmt.Sprintf("LOCUS_RUNTIME_PORT=%d", workerPort),
			// What it may have is its container's, whatever the machine has.
			"LOCUS_CORE_RESERVE_BYTES=0", fmt.Sprintf("LOCUS_SERVICE_BYTES=%d", serviceBytes),
			fmt.Sprintf("LOCUS_RUNTIME_CPU_LIMIT=%d", l.Processors),
		},
		"StopTimeout": int(keeperStopsWithin.Seconds()),
		"HostConfig": contained(map[string]any{
			"NetworkMode": "container:" + guard, "CapAdd": []string{"SETUID", "SETGID", "KILL"},
			"SecurityOpt": options, "CgroupnsMode": "private",
			// No path of its /proc is masked: a space mounts one of its own.
			"MaskedPaths": []string{}, "ReadonlyPaths": []string{},
			"Tmpfs": map[string]string{
				"/var/lib/locus/homes/runtime": "mode=1733,exec,size=256m", "/var/lib/locus/homes/builds": "mode=1733,exec,size=2g",
				"/var/lib/locus/homes/backends": "mode=1733,exec,size=2g", "/run/locus": "mode=0711,size=1m",
				"/run/locus/runtime":  "uid=10011,gid=10011,mode=0700,size=16m",
				"/run/locus/builds":   "uid=10012,gid=10012,mode=0700,size=16m",
				"/run/locus/backends": "uid=10013,gid=10013,mode=0700,size=16m",
			},
			"Devices": []any{device("/dev/kvm"), device("/dev/net/tun")},
			"Mounts": []any{
				volume(home, kept, "/var/lib/locus/kept", false), volume(home, socket, controlFolder, true),
				volume(home, guest, "/var/lib/locus/guest", false),
			},
			"Memory": l.Memory, "MemorySwap": l.Memory, "NanoCpus": int64(l.Processors) * 1e9,
		}),
	}
}
