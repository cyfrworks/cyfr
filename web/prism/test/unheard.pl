# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Starts a program that hears nothing of this Linux's network interfaces, in
# this process's place: perl unheard.pl PROGRAM ARGUMENTS...
#
# Chromium ends each connection it is making as an address of the machine's comes
# or goes (ERR_NETWORK_CHANGED): as any container's does that begins or ends
# here, whoever's it is. So the program and all that it starts open no socket to
# hear that by, and Chromium goes on as one that is online. It is the rule that
# tests/browser/seccomp.json has Docker lay on a container. Here there is none,
# so that it is this machine's own browser, and the program asks for it itself.
# None that is under it gets a right that it had not.
use strict;
use warnings;
use POSIX ();

# What the kernel calls each processor (AUDIT_ARCH_*), and the numbers that
# prctl(2) and socket(2) have there.
my %systems = (x86_64 => [0xC000003E, 157, 41], aarch64 => [0xC00000B7, 167, 198]);
my $machine = (POSIX::uname())[4];
my ($arch, $prctl, $socket) = @{ $systems{$machine} // die "unheard.pl knows no $machine\n" };

# struct seccomp_data: the call's number is at 0, the processor at 4 and the
# first argument at 16. Each row is a struct sock_filter: what it does, how many
# rows it goes on where that holds and where not, and its value.
my ($load, $equals, $answer) = (0x20, 0x15, 0x06);
my $filter = pack '(SCCL)*',
  $load,   0, 0, 4,
  $equals, 0, 5, $arch,
  $load,   0, 0, 0,
  $equals, 0, 3, $socket,
  $load,   0, 0, 16,
  $equals, 0, 1, 16,            # AF_NETLINK
  $answer, 0, 0, 0x00050000 | 97, # SECCOMP_RET_ERRNO: EAFNOSUPPORT
  $answer, 0, 0, 0x7FFF0000;    # SECCOMP_RET_ALLOW
my $program = pack 'S x![P] P', length($filter) / 8, $filter;

syscall($prctl, 38, 1, 0, 0, 0) == 0 or die "PR_SET_NO_NEW_PRIVS: $!\n";
syscall($prctl, 22, 2, $program) == 0 or die "PR_SET_SECCOMP: $!\n";
exec { $ARGV[0] } @ARGV or die "$ARGV[0]: $!\n";
