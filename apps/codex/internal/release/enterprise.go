// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package release

import (
	"fmt"
	"strings"
)

// EnterpriseVar is the .env setting that makes a machine a hosting
// machine: `on`, and it runs the enterprise image (RepoCyfrEnterprise),
// whose `bin/cyfr` is the `cyfr_enterprise` release's. Unset or empty, the
// machine runs the ordinary image and everything is as before.
const EnterpriseVar = "CYFR_ENTERPRISE"

// Enterprise reads the setting from a .env's values: true for `on`,
// false where it is unset or empty, and an error for any other value,
// naming the setting and its two values.
func Enterprise(values map[string]string) (bool, error) {
	switch value := strings.TrimSpace(values[EnterpriseVar]); value {
	case "on":
		return true, nil
	case "":
		return false, nil
	default:
		return false, fmt.Errorf("%s is %q; it is `on` on a hosting machine, or left unset (or empty) on an ordinary one. Nothing was changed", EnterpriseVar, value)
	}
}
