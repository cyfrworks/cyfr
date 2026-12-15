#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
set -e

# `cyfr restore` sets CYFR_RESTORE_INCOMPLETE in .env, which the cyfr
# service reads, from before the first part of a snapshot lands until the
# restore is declared; until then the database may be the snapshot's with
# nothing to suspend the authority it carried, so nothing runs. The
# restore's own offline evals set it empty. The name and the exit are
# tests/fixtures/restore_barrier.json's, which the CLI's tests and the
# Compose proof's restore case hold this script to.
if [ -n "${CYFR_RESTORE_INCOMPLETE:-}" ]; then
    echo "cyfr: the restore of ${CYFR_RESTORE_INCOMPLETE} has not been declared (CYFR_RESTORE_INCOMPLETE is set in .env); refusing to start. Run 'cyfr restore ${CYFR_RESTORE_INCOMPLETE}' again." >&2
    exit 78
fi

# Seed /app/seed/aqua from /app/aqua-defaults when the soul file is absent.
# This supports both image filesystems and host mounts. A start leaves a
# mount that holds the soul file as it is; `cyfr update` replaces the
# shipped Aqua files in ./aqua (the soul, the rules default and CYFR's own
# scrolls) with the release's, and keeps the ones it replaced in its
# snapshot's scaffold part.
if [ -d /app/aqua-defaults ] && [ ! -f /app/seed/aqua/aqua.md ]; then
    mkdir -p /app/seed/aqua
    cp -r /app/aqua-defaults/. /app/seed/aqua/
fi

# Fix ownership of the bind-mounted data directory.
# No-op when using a Docker named volume; needed for a host bind mount on Linux.
# /app/seed/aqua stays its owner's: the server only reads it, and it is the
# operator's to edit and `cyfr update`'s to write.
chown -R app:app /app/data 2>/dev/null || true

# Close data/ to every other account of the machine: each person's files,
# every database and whatever is made later lie under this one folder, so
# its mode covers them all. The server's user sets it, since only a
# folder's owner may: a mount that user reaches by its group keeps its mode.
setpriv --reuid=app --regid=app --init-groups chmod 0700 /app/data 2>/dev/null ||
    echo "cyfr: other accounts of this machine may be able to read CYFR's data/, because this disk or its owner does not let CYFR close it." >&2

# Drop to the non-root user (util-linux's setpriv, part of the base image)
# and exec the release command.
exec setpriv --reuid=app --regid=app --init-groups "$@"
