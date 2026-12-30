// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"slices"
	"testing"
)

// Compose reads a variable of its environment ahead of .env's line, so no
// device setting of cyfr's environment reaches a docker call, nor the proxy
// trust, nor a port of a domain's, in any case of its name, and the engine's own
// read of .env interpolates none of the devices: a shell's value can neither
// name another device nor take the devices away, nor choose whom the proxy
// listener trusts, nor have a domain served on another port than .env's, which
// cyfr says.
func TestDockersEnvironmentHoldsNoDeviceSetting(t *testing.T) {
	got := sanitizedEnv([]string{"COMPOSE_FILE=x", "CYFR_LOCUS_KVM=/dev/sda", "CYFR_LOCUS_TUN=", "cyfr_locus_kvm=/dev/sdb", "DOCKER_HOST=unix:///run/docker.sock",
		"CYFR_TRUSTED_PROXY_HOPS=3", "cyfr_trusted_proxy_cidrs=0.0.0.0/0", "CYFR_HTTP_PORT=8080", "cyfr_https_port=8443", "CYFR_LOCUS_APPARMOR=p"})
	if want := []string{"DOCKER_HOST=unix:///run/docker.sock"}; !slices.Equal(got, want) {
		t.Errorf("docker's environment is %q, want %q", got, want)
	}
	t.Setenv(KVMSetting, "/dev/sda")
	t.Setenv(TunSetting, "/dev/sdb")
	values, err := EnvValues([]byte(KVMSetting + "=${" + KVMSetting + "}\n" + TunSetting + "\n"))
	if err != nil {
		t.Fatal(err)
	}
	if v, ok := values[TunSetting]; values[KVMSetting] != "" || ok {
		t.Errorf("the engine read .env's devices as %q and %q (assigned %t), from the environment compose never sees", values[KVMSetting], v, ok)
	}
}

func TestDockersEnvironmentStripsAllCYFRLocusAndCaddyVars(t *testing.T) {
	in := []string{
		"PATH=/usr/bin",
		"DOCKER_HOST=unix:///run/docker.sock",
		"COMPOSE_FILE=other.yml",
		"COMPOSE_PROJECT_NAME=other",
		"CYFR_HOST=evil.example.com",
		"CYFR_LINK_KEY=secret-from-shell",
		"CYFR_PRIVATE_EGRESS_TARGETS=10.0.0.1",
		"CYFR_LOCUS_APPARMOR=unconfined",
		"cyfr_browser=domain",
		"CYFRD_IMAGE=evil/cyfr:latest",
		"LOCUS_RUNTIME_SERVICE_ID=wrk_other",
		"locus_core_reserve_bytes=1",
		"CADDY_ACME_EMAIL=evil@example.com",
		"caddy_admin=off",
		"HOME=/home/user",
	}
	got := sanitizedEnv(in)
	want := []string{
		"PATH=/usr/bin",
		"DOCKER_HOST=unix:///run/docker.sock",
		"HOME=/home/user",
	}
	if !slices.Equal(got, want) {
		t.Errorf("sanitizedEnv() = %q, want %q", got, want)
	}

	t.Setenv("CYFR_HOST", "evil.example.com")
	t.Setenv("CYFR_PRIVATE_EGRESS_TARGETS", "10.0.0.1")
	t.Setenv("LOCUS_RUNTIME_SERVICE_ID", "wrk_evil")
	t.Setenv("CADDY_ACME_EMAIL", "evil@example.com")
	t.Setenv("CYFRD_IMAGE", "evil/cyfr:latest")
	values, err := EnvValues([]byte(
		"CYFR_HOST=${CYFR_HOST:-localhost}\n" +
			"CYFR_PRIVATE_EGRESS_TARGETS\n" +
			"LOCUS_RUNTIME_SERVICE_ID=${LOCUS_RUNTIME_SERVICE_ID:-wrk_locus}\n" +
			"CADDY_ACME_EMAIL\n" +
			"CYFRD_IMAGE=${CYFRD_IMAGE:-good/cyfr:1}\n",
	))
	if err != nil {
		t.Fatal(err)
	}
	if values["CYFR_HOST"] != "localhost" {
		t.Errorf("CYFR_HOST = %q, want localhost", values["CYFR_HOST"])
	}
	if v, ok := values["CYFR_PRIVATE_EGRESS_TARGETS"]; ok || v != "" {
		t.Errorf("CYFR_PRIVATE_EGRESS_TARGETS = %q (present %t), want unset", v, ok)
	}
	if values["LOCUS_RUNTIME_SERVICE_ID"] != "wrk_locus" {
		t.Errorf("LOCUS_RUNTIME_SERVICE_ID = %q, want wrk_locus", values["LOCUS_RUNTIME_SERVICE_ID"])
	}
	if v, ok := values["CADDY_ACME_EMAIL"]; ok || v != "" {
		t.Errorf("CADDY_ACME_EMAIL = %q (present %t), want unset", v, ok)
	}
	if values["CYFRD_IMAGE"] != "good/cyfr:1" {
		t.Errorf("CYFRD_IMAGE = %q, want good/cyfr:1", values["CYFRD_IMAGE"])
	}
}
