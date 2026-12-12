// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package output

import (
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"strings"
	"text/tabwriter"
)

// JSON prints a value as formatted JSON.
func JSON(v any) {
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error formatting JSON: %v\n", err)
		return
	}
	fmt.Println(string(data))
}

// Table prints a list of maps as a formatted table.
func Table(headers []string, rows []map[string]string) {
	w := tabwriter.NewWriter(os.Stdout, 0, 0, 2, ' ', 0)
	fmt.Fprintln(w, strings.Join(headers, "\t"))
	rules := make([]string, len(headers))
	for i, h := range headers {
		rules[i] = strings.Repeat("-", len(h))
	}
	fmt.Fprintln(w, strings.Join(rules, "\t"))

	for _, row := range rows {
		vals := make([]string, len(headers))
		for i, h := range headers {
			vals[i] = row[h]
		}
		fmt.Fprintln(w, strings.Join(vals, "\t"))
	}
	w.Flush()
}

// KeyValue prints a map as key: value pairs, sorted by key. A nested map's
// pairs are rows under its key, indented two spaces, and a list's items
// rows marked "- "; an empty one reads none. The values of every depth
// line up in one column.
func KeyValue(data map[string]any) {
	keyValues("", data)
}

func keyValues(indent string, data map[string]any) {
	keys := make([]string, 0, len(data))
	for k := range data {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		row(indent, k+":", data[k])
	}
}

// row prints label and its value at indent: a scalar beside it, a nested
// value under it.
func row(indent, label string, v any) {
	switch val := v.(type) {
	case map[string]any:
		if len(val) == 0 {
			fmt.Printf("%-20s none\n", indent+label)
			return
		}
		fmt.Println(indent + label)
		keyValues(indent+"  ", val)
	case []any:
		if len(val) == 0 {
			fmt.Printf("%-20s none\n", indent+label)
			return
		}
		fmt.Println(indent + label)
		for _, item := range val {
			switch item.(type) {
			case map[string]any, []any:
				row(indent+"  ", "-", item)
			default:
				fmt.Printf("%s  - %v\n", indent, item)
			}
		}
	default:
		fmt.Printf("%-20s %v\n", indent+label, val)
	}
}

// Success prints a success message.
func Success(msg string) {
	fmt.Println(msg)
}
