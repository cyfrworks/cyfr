// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"testing"
	"time"

	"github.com/cyfr/codex/internal/repotest"
	"gopkg.in/yaml.v3"
)

// The wait for the started stack outlasts every shipped health check's
// time to call its service unhealthy: start_period and retries × (interval
// + timeout), with Docker's defaults where a check leaves one out.
func TestStackHealthWindowCoversTheShippedHealthChecks(t *testing.T) {
	var compose struct {
		Services map[string]struct {
			Healthcheck *struct {
				Interval    string `yaml:"interval"`
				Timeout     string `yaml:"timeout"`
				StartPeriod string `yaml:"start_period"`
				Retries     int    `yaml:"retries"`
				Disable     bool   `yaml:"disable"`
			} `yaml:"healthcheck"`
		} `yaml:"services"`
	}
	if err := yaml.Unmarshal(repotest.Stack(t), &compose); err != nil {
		t.Fatal(err)
	}
	duration := func(s string, fallback time.Duration) time.Duration {
		if s == "" {
			return fallback
		}
		d, err := time.ParseDuration(s)
		if err != nil {
			t.Fatalf("a health check's duration %q does not read: %v", s, err)
		}
		return d
	}
	checks := 0
	for name, svc := range compose.Services {
		check := svc.Healthcheck
		if check == nil || check.Disable {
			continue
		}
		checks++
		retries := check.Retries
		if retries == 0 {
			retries = 3
		}
		worst := duration(check.StartPeriod, 0) + time.Duration(retries)*(duration(check.Interval, 30*time.Second)+duration(check.Timeout, 30*time.Second))
		if worst >= stackHealthWindow {
			t.Errorf("%s's health check takes up to %v to call it unhealthy, not within the wait's %v", name, worst, stackHealthWindow)
		}
	}
	if checks == 0 {
		t.Fatal("the shipped docker-compose.yml has no health check")
	}
}
