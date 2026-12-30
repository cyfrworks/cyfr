// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package locusroles is the rows of Prima.LocusRoles in Go for the roles
// Go serves, the runtime, builds and backends: the facts of each, which the
// core, the image and the keeper's flags agree on. Prima's module is the
// one definition, and contracts/vectors/locus_roles.json holds this package to
// each row, every member of it. The release's facts are the compose file's
// and the image's: no Go role reads them.
package locusroles

// Role is a role's row of the role table, as locus_roles.json spells it: a
// member the role does not have is null there and a nil pointer here.
type Role struct {
	// Name is the role's name, and Homes the folder its homes have their files
	// in, where it starts: it has no key of its own.
	Name  string `json:"name"`
	Homes string `json:"homes"`
	// User and UID are the account its process runs as, its gid the same.
	User string `json:"user"`
	UID  int    `json:"uid"`
	// Port is its listener's default port.
	Port int `json:"port"`
	// Private is whether its spawns' spaces reach private addresses; Floor whether its runners are the warm floor's.
	Private bool `json:"private"`
	Floor   bool `json:"floor"`
	// RunDir and RunSize are its run folder and the size of its tmpfs;
	// HomeRoot and HomeSize its spawns' homes' root and theirs.
	RunDir   string `json:"run_dir"`
	RunSize  string `json:"run_size"`
	HomeRoot string `json:"home_root"`
	HomeSize string `json:"home_size"`
	// Pool is its uid pool, UserPrefix its pooled users' names' prefix,
	// FirstUID and LastUID its first and last pooled uid, and Reach its
	// spawns' spaces' reach, the keeper's --pool suffix.
	Pool       string `json:"pool"`
	UserPrefix string `json:"user_prefix"`
	FirstUID   int    `json:"first_uid"`
	LastUID    int    `json:"last_uid"`
	Reach      string `json:"reach"`
	// The kept folders of a role whose programs keep theirs, and the
	// machines' folder of a role whose sessions run in a person's
	// machine: none for the runtime.
	KeptRoot     *string `json:"kept_root"`
	KeptVolume   *string `json:"kept_volume"`
	KeptFirstUID *int    `json:"kept_first_uid"`
	KeptLastUID  *int    `json:"kept_last_uid"`
	KeptGroup    *string `json:"kept_group"`
	KeptGID      *int    `json:"kept_gid"`
	GuestRoot    *string `json:"guest_root"`
	GuestVolume  *string `json:"guest_volume"`
	// Memory is what the role's process holds of its own.
	Memory Memory `json:"memory"`
}

// Memory is a role's own holdings: its counted bounds and the runtime's
// uncounted figures, none for another role (what one pinned fetch reads of its
// answer's body ahead, the most of its head, and what Go keeps the process's memory
// to, whatever it holds: GoBytes).
//
// Of the bounds, Unread is what the role keeps of its sessions' output, none for
// a role that keeps none; Answering is the one count its answers draw on, none for
// the runtime, which holds no answer whole; and
// Bodies is what its homes' requests hold (listener.TakeBody), and of the runtime
// what its homes and their runs ask (runtime's room). A share is the most of its bound that one home's
// hold together, so that a home that takes all it may leaves the others room:
// AnsweringShare, none for a role whose answers are no home's to hold for long,
// and BodiesShare.
type Memory struct {
	Unread         *uint64 `json:"unread"`
	Answering      *uint64 `json:"answering"`
	AnsweringShare *uint64 `json:"answering_share"`
	Bodies         *uint64 `json:"bodies"`
	BodiesShare    *uint64 `json:"bodies_share"`
	FetchReadBytes *uint64 `json:"fetch_read_bytes"`
	FetchHeadBytes *uint64 `json:"fetch_head_bytes"`
	GoBytes        *uint64 `json:"go_bytes"`
}

// homes is the one folder homes have their files in, for every role.
const homes = "/srv/locus/homes"

// figure is a figure a row has.
func figure(n uint64) *uint64 { return &n }

// Runtime is the runtime role.
var Runtime = Role{
	Name:       "runtime",
	Homes:      homes,
	User:       "locus-runtime",
	UID:        10011,
	Port:       4200,
	Private:    true,
	Floor:      true,
	RunDir:     "/run/locus/runtime",
	RunSize:    "16m",
	HomeRoot:   "/var/lib/locus/homes/runtime",
	HomeSize:   "256m",
	Pool:       "runner",
	UserPrefix: "locus-runner",
	FirstUID:   30101,
	LastUID:    30196,
	Reach:      "relay",
	Memory: Memory{
		Bodies:         figure(18874368),
		BodiesShare:    figure(4718592),
		FetchReadBytes: figure(4096),
		FetchHeadBytes: figure(32768),
		GoBytes:        figure(314572800),
	},
}

// Builds is the builds role.
var Builds = Role{
	Name:       "builds",
	Homes:      homes,
	User:       "locus-builds",
	UID:        10012,
	Port:       4100,
	RunDir:     "/run/locus/builds",
	RunSize:    "16m",
	HomeRoot:   "/var/lib/locus/homes/builds",
	HomeSize:   "2g",
	Pool:       "build",
	UserPrefix: "locus-build",
	FirstUID:   30001,
	LastUID:    30016,
	Reach:      "routed",
	Memory:     Memory{Answering: figure(8388608), Bodies: figure(33554432), BodiesShare: figure(16777216)},
}

// Backends is the backends role: the only role with kept folders and
// people's machines, and an unread bound.
var Backends = Role{
	Name:         "backends",
	Homes:        homes,
	User:         "locus-backends",
	UID:          10013,
	Port:         4101,
	RunDir:       "/run/locus/backends",
	RunSize:      "16m",
	HomeRoot:     "/var/lib/locus/homes/backends",
	HomeSize:     "2g",
	Pool:         "backends",
	UserPrefix:   "locus-backend",
	FirstUID:     20001,
	LastUID:      20032,
	Reach:        "routed",
	KeptRoot:     text("/var/lib/locus/kept"),
	KeptVolume:   text("homes"),
	KeptFirstUID: number(40001),
	KeptLastUID:  number(49999),
	KeptGroup:    text("locus"),
	KeptGID:      number(10001),
	GuestRoot:    text("/var/lib/locus/guest"),
	GuestVolume:  text("guest"),
	Memory: Memory{
		Unread:         figure(67108864),
		Answering:      figure(27262976),
		AnsweringShare: figure(8388608),
		Bodies:         figure(67108864),
		BodiesShare:    figure(25165824),
	},
}

func text(s string) *string { return &s }
func number(n int) *int     { return &n }
