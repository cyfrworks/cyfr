// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package release

import (
	"fmt"
	"regexp"
	"strings"
)

// EnterpriseImageVar is the .env setting that makes a machine an
// enterprise machine: the repository of the private image whose
// `bin/cyfr` is the `cyfr_enterprise` release's. Unset or empty, the
// machine runs the public image and everything is as before.
const EnterpriseImageVar = "CYFR_ENTERPRISE_IMAGE"

// enterpriseManifestFile is the enterprise manifest, beside release.json
// on the same release and signed by the same workflow identity.
const enterpriseManifestFile = "release-enterprise.json"

// Source is where a release's manifest is read and which repository its
// cyfr digest is for: File is the release's file, Repository the cyfr
// image's repository as a compose image line names it once normalized,
// and ImagesKey the key under `images` that holds that image's digest.
// The key differs between the public and the enterprise manifests, so a
// signed file of one is never read as the other.
type Source struct {
	File       string
	Repository string
	ImagesKey  string
}

// Public is the public release's manifest: release.json, the public cyfr
// image.
func Public() Source {
	return Source{File: "release.json", Repository: RepoCyfr, ImagesKey: "cyfr"}
}

// enterpriseRepository is a repository as the setting names it: a
// registry host (a name or an IPv4 address, with an optional port) and a
// path of one or more lower-case segments, with no tag and no digest.
var enterpriseRepository = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*(:[0-9]{1,5})?(/[a-z0-9]+([._-][a-z0-9]+)*)+$`)

// EnterpriseSource reads the image setting from a .env's values: ok is
// false where it is unset or empty, and an error refuses a value that is
// not a private repository, naming the setting and the form it takes.
func EnterpriseSource(values map[string]string) (src Source, ok bool, err error) {
	value := strings.TrimSpace(values[EnterpriseImageVar])
	if value == "" {
		return Source{}, false, nil
	}
	if value == RepoCyfr {
		return Source{}, false, fmt.Errorf("%s names %s, the public image; it names the private image's repository, or is left unset on a machine that runs the public one. Nothing was changed", EnterpriseImageVar, RepoCyfr)
	}
	if !enterpriseRepository.MatchString(value) || !registryHost(value) {
		return Source{}, false, fmt.Errorf("%s is %q, which is not the private image's repository: a registry host with an optional port, then its path, in lower case, with no tag and no digest (registry.example.com/acme/cyfr-enterprise). Nothing was changed", EnterpriseImageVar, value)
	}
	return Source{File: enterpriseManifestFile, Repository: value, ImagesKey: "cyfr_enterprise"}, true, nil
}

// registryHost reports whether repository's first segment names a
// registry, as Docker reads one: a name with a dot or a port, or
// localhost. Without one Docker would read it as a Docker Hub path.
func registryHost(repository string) bool {
	host, _, _ := strings.Cut(repository, "/")
	return strings.ContainsAny(host, ".:") || host == "localhost"
}
