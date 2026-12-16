// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !darwin && !windows

package presence

import "context"

func available() bool { return false }

func prove(context.Context, string) error { return ErrUnavailable }
