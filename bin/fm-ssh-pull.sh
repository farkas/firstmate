#!/usr/bin/env bash
# fm-ssh-pull.sh - the MASTER-side state poller for the ssh remote-machine
# backend. Runs ONE outbound ssh to the configured remote, reads that remote
# worker's own state/<id>.status and state/<id>.turn-ended signals, and reflects
# them into this home's local state/<id>.status / state/<id>.turn-ended so the
# watcher wakes with no change (bin/backends/ssh.sh owns the pull mechanics).
#
# Trust runs master -> slave only: this is the only side that opens a connection,
# and it only READS the remote. The remote never connects back.
#
# Usage: fm-ssh-pull.sh <id>
#
# Prints nothing on success; the local status/turn-ended writes are what wake the
# watcher, exactly as a local crewmate's own writes do. That makes this script a
# drop-in custom watcher check: firstmate copies it to state/<id>.check.sh and
# binds it with bin/fm-check-register.sh, and the watcher then runs it on its
# slow-poll cadence (docs/ssh-backend.md "State signaling"). Returns non-zero
# only on a config or ssh transport failure.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"

if [ "$#" -ne 1 ] || ! fm_pr_task_id_valid "$1"; then
  echo "error: usage: fm-ssh-pull.sh <id>" >&2
  exit 2
fi

ID=$1

fm_backend_source ssh || { echo "error: ssh backend unavailable" >&2; exit 1; }
fm_backend_ssh_pull_state "$ID" "$STATE"
