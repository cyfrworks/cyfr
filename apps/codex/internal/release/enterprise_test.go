// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package release

import (
	"errors"
	"strings"
	"testing"
)

func TestEnterpriseSource(t *testing.T) {
	if src, ok, err := EnterpriseSource(map[string]string{}); ok || err != nil || src != (Source{}) {
		t.Errorf("unset: %+v, %v, %v; want none", src, ok, err)
	}
	if _, ok, err := EnterpriseSource(map[string]string{EnterpriseImageVar: "  "}); ok || err != nil {
		t.Errorf("empty: %v, %v; want none", ok, err)
	}
	for _, repo := range []string{
		"registry.example.com/acme/cyfr-enterprise",
		"registry.example.com:5000/cyfr",
		"localhost:5000/cyfr-enterprise",
		"localhost/cyfr",
		"10.0.0.7:443/a/b/c",
		"ghcr.io/acme/cyfr_enterprise",
	} {
		src, ok, err := EnterpriseSource(map[string]string{EnterpriseImageVar: repo})
		if err != nil || !ok || src != (Source{File: "release-enterprise.json", Repository: repo, ImagesKey: "cyfr_enterprise"}) {
			t.Errorf("%q: %+v, %v, %v", repo, src, ok, err)
		}
	}
	for _, repo := range []string{
		"ghcr.io/cyfrworks/cyfr",
		"acme/cyfr",
		"cyfr",
		"Registry.example.com/acme/cyfr",
		"registry.example.com/acme/Cyfr",
		"registry.example.com/acme/cyfr:1.2.3",
		"registry.example.com/acme/cyfr@sha256:" + strings.Repeat("0", 64),
		"registry.example.com",
		"registry.example.com/",
		"registry.example.com/acme//cyfr",
		"https://registry.example.com/acme/cyfr",
	} {
		value := repo
		if _, ok, err := EnterpriseSource(map[string]string{EnterpriseImageVar: value}); ok || err == nil || !strings.Contains(err.Error(), EnterpriseImageVar) {
			t.Errorf("%q: %v, %v; want a refusal naming %s", repo, ok, err, EnterpriseImageVar)
		}
	}
}

// The enterprise vectors: the valid one parses as an enterprise machine's
// manifest, its cyfr digest the setting's repository's, and every refused
// one, the public manifest among them, is refused; the public reader
// refuses the valid enterprise one (the vector file's refused list holds
// it too).
func TestEnterpriseManifestVectors(t *testing.T) {
	f := readFixture(t)
	const repo = "registry.example.com/acme/cyfr-enterprise"
	src, _, err := EnterpriseSource(map[string]string{EnterpriseImageVar: repo})
	if err != nil {
		t.Fatal(err)
	}
	m, err := ParseManifest(f.ValidEnterprise, src)
	if err != nil {
		t.Fatalf("the valid enterprise manifest: %v", err)
	}
	public, err := ParseManifest(f.Valid, Public())
	if err != nil {
		t.Fatal(err)
	}
	if d, ok := m.Digest(repo); !ok || !digestPattern.MatchString(d) || d == public.Images.Cyfr {
		t.Errorf("Digest(%s) = %q, %v; want the private image's own digest", repo, d, ok)
	}
	if _, ok := m.Digest(RepoCyfr); ok {
		t.Error("an enterprise manifest answers the public cyfr repository")
	}
	if _, ok := public.Digest(repo); ok {
		t.Error("the public manifest answers the private repository")
	}
	for _, r := range []string{RepoCyfrLocus, RepoCaddy, RepoTailscale} {
		if a, _ := m.Digest(r); a != func() string { d, _ := public.Digest(r); return d }() {
			t.Errorf("Digest(%s) = %q, want the public manifest's", r, a)
		}
	}
	for _, v := range f.RefusedEnterprise {
		if _, err := ParseManifest(v.Manifest, src); !errors.Is(err, ErrUnverified) {
			t.Errorf("%s: ParseManifest = %v, want ErrUnverified", v.Name, err)
		}
	}
	if _, err := ParseManifest(f.ValidEnterprise, Public()); !errors.Is(err, ErrUnverified) || !strings.Contains(err.Error(), "release.json") {
		t.Errorf("the enterprise manifest read as release.json: %v, want ErrUnverified naming release.json", err)
	}
	if _, err := ParseManifest(f.Valid, src); !errors.Is(err, ErrUnverified) || !strings.Contains(err.Error(), "release-enterprise.json") {
		t.Errorf("release.json read as the enterprise manifest: %v, want ErrUnverified naming release-enterprise.json", err)
	}
}
