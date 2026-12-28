// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"errors"
	"fmt"
	"io/fs"
	"net"
	neturl "net/url"
	"os"
	"strings"

	"github.com/cyfr/codex/internal/config"
	"github.com/cyfr/codex/internal/output"
	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(contextCmd)
	contextCmd.AddCommand(contextListCmd)
	contextCmd.AddCommand(contextSetCmd)
	contextCmd.AddCommand(contextAddCmd)
}

var contextCmd = &cobra.Command{
	Use:     "context",
	Short:   "Manage server connections (local only)",
	GroupID: "admin",
	Long:    "Add, list, and switch between CYFR server connections. Use contexts to manage multiple instances (e.g. local, staging, production) from a single CLI installation.",
}

// savedContext is what adding or choosing a context prints under --json.
type savedContext struct {
	Name    string `json:"name"`
	URL     string `json:"url"`
	Current bool   `json:"current"`
}

var contextListCmd = &cobra.Command{
	Use:     "list",
	Short:   "Show all contexts",
	Long:    "Show all configured server contexts. The active context is marked with an asterisk (*).",
	Example: "  cyfr context list",
	Args:    cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg, err := config.Load()
		if err != nil {
			return fmt.Errorf("Failed to load config: %w", err)
		}

		if flagJSON {
			output.JSON(cfg)
			return nil
		}

		for name, ctx := range cfg.Contexts {
			marker := "  "
			if name == cfg.CurrentContext {
				marker = "* "
			}
			fmt.Printf("%s%-15s %s\n", marker, name, ctx.URL)
		}
		return nil
	},
}

var contextSetCmd = &cobra.Command{
	Use:     "set <name>",
	Short:   "Switch active context",
	Long:    "Set the named context as the active server connection; --url or --context names another for one command.",
	Example: "  cyfr context set production",
	Args:    cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name := args[0]

		cfg, err := config.Load()
		if err != nil {
			return fmt.Errorf("Failed to load config: %w", err)
		}

		if _, ok := cfg.Contexts[name]; !ok {
			return fmt.Errorf("Context '%s' not found. Use 'cyfr context add' first.", name)
		}

		cfg.CurrentContext = name
		if err := cfg.Save(); err != nil {
			return fmt.Errorf("Failed to save config: %w", err)
		}

		if flagJSON {
			output.JSON(savedContext{Name: name, URL: cfg.Contexts[name].URL, Current: true})
			return nil
		}
		fmt.Printf("Switched to context '%s' (%s)\n", name, cfg.Contexts[name].URL)
		return nil
	},
}

var contextAddCmd = &cobra.Command{
	Use:   "add <name> <url>",
	Short: "Add a new server connection",
	Long:  "Register a new CYFR server connection by name and URL.",
	Example: `  cyfr context add local http://127.0.0.1:4000
  cyfr context add cloud https://cyfr.example.com
  cyfr context add enterprise https://cyfr.corp.internal:4000`,
	Args: cobra.ExactArgs(2),
	RunE: func(cmd *cobra.Command, args []string) error {
		name := args[0]
		url := args[1]

		if err := validateContextURL(url); err != nil {
			return fmt.Errorf("Invalid server URL: %w", err)
		}

		path, err := config.DefaultConfigPath()
		if err != nil {
			return fmt.Errorf("Failed to load config: %w", err)
		}
		// With no saved config, the active context is the default's local,
		// which nobody chose: the first context a person adds is then the
		// one later commands use, as it is when the saved one names none.
		_, statErr := os.Stat(path)
		unchosen := errors.Is(statErr, fs.ErrNotExist)
		cfg, err := config.LoadFrom(path)
		if err != nil {
			return fmt.Errorf("Failed to load config: %w", err)
		}

		cfg.Contexts[name] = &config.Context{URL: url}
		if unchosen || cfg.Current() == nil {
			cfg.CurrentContext = name
		}
		if err := cfg.SaveTo(path); err != nil {
			return fmt.Errorf("Failed to save config: %w", err)
		}

		if flagJSON {
			output.JSON(savedContext{Name: name, URL: url, Current: cfg.CurrentContext == name})
			return nil
		}
		if cfg.CurrentContext == name {
			fmt.Printf("Added context '%s' (%s), the one commands now use\n", name, url)
		} else {
			fmt.Printf("Added context '%s' (%s); %s makes it the one commands use\n", name, url, commandSaid([]string{"context", "set", name}))
		}
		return nil
	},
}

// validateContextURL rejects malformed or non-HTTP(S) server URLs and warns when
// a non-local server is configured over plaintext http:// (tokens would then be
// sent in the clear).
func validateContextURL(raw string) error {
	u, err := neturl.Parse(raw)
	if err != nil {
		return err
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return fmt.Errorf("URL must use http:// or https:// (got %q)", u.Scheme)
	}
	if u.Host == "" {
		return fmt.Errorf("URL must include a host")
	}
	if u.Scheme == "http" && !isLoopbackHost(u.Hostname()) {
		fmt.Fprintf(os.Stderr,
			"Warning: %s uses http:// — credentials and tokens will be sent in plaintext. "+
				"Prefer https:// for non-local servers.\n", raw)
	}
	return nil
}

func isLoopbackHost(host string) bool {
	// localhost and every name under .localhost are this machine's (RFC
	// 6761), a CYFR's private address among them.
	host = strings.ToLower(host)
	if host == "localhost" || strings.HasSuffix(host, ".localhost") {
		return true
	}
	// Treat as loopback only if it's a real loopback IP literal (127.0.0.0/8 or
	// ::1) — not a hostname that merely starts with "127." like "127.example.com".
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}
