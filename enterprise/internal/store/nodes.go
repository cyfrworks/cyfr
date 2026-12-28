// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import "database/sql"

// Node is what a node of the hosting group said last of itself: how much it
// has, and how many of what. What any of it is for is not said, and is not
// known here.
type Node struct {
	ID, Address string
	// KVM is whether virtual machines run on it.
	KVM bool
	// Capacity is how much memory it has for them, in bytes, Available what is
	// left of that, and Reserved what is promised and not in use yet.
	Capacity, Available, Reserved int64
	// Processors are how many it has for them, and DiskFree how many bytes.
	Processors, DiskFree int64
	// Active are how many run, and Hibernated how many are on its disk alone.
	Active, Hibernated int64
	State              string
	// Epoch and At place what it says among all it ever said: At is in Unix
	// milliseconds by its own clock, which counts within one epoch.
	Epoch, At int64
}

// Nodes are all there are, by their ids.
func (s *Store) Nodes() ([]Node, error) {
	rows, err := s.db.Query(`SELECT id, address, kvm, capacity_bytes, available_bytes, cpu_capacity, active_vms, reserved_bytes, hibernated_vms, disk_free_bytes, state, report_epoch, reported_at
		FROM nodes ORDER BY id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var nodes []Node
	for rows.Next() {
		var n Node
		if err := rows.Scan(&n.ID, &n.Address, &n.KVM, &n.Capacity, &n.Available, &n.Processors, &n.Active, &n.Reserved, &n.Hibernated, &n.DiskFree, &n.State, &n.Epoch, &n.At); err != nil {
			return nil, err
		}
		nodes = append(nodes, n)
	}
	return nodes, rows.Err()
}

// Report writes down what a node says of itself, in the place of what it said
// before, and answers whether that is what is written down of it now. What
// comes after something later is passed over, and so is what is of the same
// moment and says something else. The same may be said again.
func (s *Store) Report(n Node) (written bool, err error) {
	err = s.write(func(tx *sql.Tx) error {
		done, err := tx.Exec(`INSERT INTO nodes (id, address, kvm, capacity_bytes, available_bytes, cpu_capacity, active_vms, reserved_bytes, hibernated_vms, disk_free_bytes, state, report_epoch, reported_at)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT (id) DO UPDATE SET address = excluded.address, kvm = excluded.kvm, capacity_bytes = excluded.capacity_bytes,
				available_bytes = excluded.available_bytes, cpu_capacity = excluded.cpu_capacity, active_vms = excluded.active_vms,
				reserved_bytes = excluded.reserved_bytes, hibernated_vms = excluded.hibernated_vms, disk_free_bytes = excluded.disk_free_bytes,
				state = excluded.state, report_epoch = excluded.report_epoch, reported_at = excluded.reported_at
			WHERE (excluded.report_epoch, excluded.reported_at) > (nodes.report_epoch, nodes.reported_at)
				OR (excluded.address, excluded.kvm, excluded.capacity_bytes, excluded.available_bytes, excluded.cpu_capacity, excluded.active_vms, excluded.reserved_bytes, excluded.hibernated_vms, excluded.disk_free_bytes, excluded.state, excluded.report_epoch, excluded.reported_at)
				= (nodes.address, nodes.kvm, nodes.capacity_bytes, nodes.available_bytes, nodes.cpu_capacity, nodes.active_vms, nodes.reserved_bytes, nodes.hibernated_vms, nodes.disk_free_bytes, nodes.state, nodes.report_epoch, nodes.reported_at)`,
			n.ID, n.Address, n.KVM, n.Capacity, n.Available, n.Processors, n.Active, n.Reserved, n.Hibernated, n.DiskFree, n.State, n.Epoch, n.At)
		if err != nil {
			return err
		}
		rows, err := done.RowsAffected()
		written = rows == 1
		return err
	})
	return written && err == nil, err
}

// RemoveNode takes the row of a node away that is of the group no more.
func (s *Store) RemoveNode(id string) error {
	return s.one("node "+id, "DELETE FROM nodes WHERE id = ?", id)
}
