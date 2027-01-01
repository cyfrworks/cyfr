// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package control

import (
	"encoding/json"
	"fmt"
)

// Description is what a hosted home is told of itself when it starts. It is
// the whole of it: nothing is said in the environment or in an argument.
type Description struct {
	Version   int       `json:"version"`
	HomeID    string    `json:"home_id"`
	Folder    string    `json:"folder"`
	Teller    string    `json:"teller"`
	Directory string    `json:"directory"`
	Listeners Listeners `json:"listeners"`
	Ways      Ways      `json:"ways"`
	StatusFD  int       `json:"status_fd"`
	Prism     string    `json:"prism,omitempty"`
	Seed      string    `json:"seed,omitempty"`
	Locus     *Locus    `json:"locus,omitempty"`
	Replica   *Replica  `json:"replica,omitempty"`
	// Witness is the socket that the home is told at how far it had come, and says
	// that it has come further (contracts/vectors/witness_wire.json).
	Witness string `json:"witness"`
	// Place is the socket that the home asks at for a place on a node that runs virtual
	// machines (contracts/vectors/place_wire.json), or empty where no node does.
	Place  string  `json:"place,omitempty"`
	Limits *Limits `json:"limits,omitempty"`
}

// Listeners are the ways into a home, of which a hosted one has one.
type Listeners struct {
	Home Listener `json:"home"`
}

// Listener is a socket the home is handed, and the one name it has there.
type Listener struct {
	FD    int       `json:"fd"`
	Hosts [1]string `json:"hosts"`
}

// Ways are where a browser opens the home, as its devices and whoever is
// invited are told.
type Ways struct {
	Browser string `json:"browser"`
}

// Locus is where the home dials for its runs, its builds and its programs, the
// file of whom it takes there for its Locus, and what it is known by itself.
type Locus struct {
	Address    string `json:"address"`
	Builds     string `json:"builds"`
	Backends   string `json:"backends"`
	Service    string `json:"service"`
	Identities string `json:"identities"`
	Secret     Secret `json:"secret"`
}

// Replica is how the home is claimed in the object storage it is kept in as
// well: where cyfr-hostd relays to that, this node's id, and that of the one
// that may take the home over from it, if one stands by. Takeover is the version of
// the claim in whose place this node, which stands by, takes the home over.
type Replica struct {
	Socket   string `json:"socket"`
	Node     string `json:"node"`
	Standby  string `json:"standby,omitempty"`
	Takeover string `json:"takeover,omitempty"`
}

// Limits are the connections one listener of the home takes at once, and how
// many of them may be one peer's.
type Limits struct {
	Connections     int `json:"connections"`
	PeerConnections int `json:"peer_connections"`
}

// Secret is a credential. It is written into a description, and prints as
// nothing of itself.
type Secret string

func (Secret) String() string   { return "[secret]" }
func (Secret) GoString() string { return "[secret]" }

// Hosted is the least a hosted home is told: who it is, the one name it has,
// its folder, its teller's and its witness's sockets and the account directory's
// address.
func Hosted(id, host, folder, teller, witness, directory string) Description {
	return Description{
		Version: Version, HomeID: id, Folder: folder, Teller: teller, Witness: witness, Directory: directory,
		Listeners: Listeners{Home: Listener{FD: ListenerFD, Hosts: [1]string{host}}},
		Ways:      Ways{Browser: "https://" + host},
		StatusFD:  StatusFD,
	}
}

// Encode is the document the home reads.
func (d Description) Encode() ([]byte, error) {
	text, err := json.Marshal(d)
	if err != nil {
		return nil, err
	}
	if len(text) > MaxDescription {
		return nil, fmt.Errorf("the description has %d bytes, and may have %d", len(text), MaxDescription)
	}
	return text, nil
}
