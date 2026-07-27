#!/usr/bin/env bash
# bin/backends/ssh.sh - the remote-machine session-provider adapter.
#
# Runs the reference tmux adapter's operations against a REMOTE host's tmux
# over `ssh`, so firstmate can spawn and supervise a crewmate on a second
# machine (a separate Claude account, or Codex/Grok/etc.) in parallel with the
# local fleet. It is a thin adapter, not a new backend: every remote operation
# REUSES the exact tmux command sequences in bin/backends/tmux.sh and the shared
# composer/verify-and-retry submit core in bin/fm-tmux-lib.sh, executed against
# the remote's tmux through an ssh shim rather than reimplemented. Sourced only
# through bin/fm-backend.sh's fm_backend_source, never directly.
#
# How the reuse works: fm_backend_ssh_via_tmux runs a tmux-adapter function
# inside a SUBSHELL that defines a local `tmux` shell function. That function
# shadows the tmux binary for every call the tmux adapter and fm-tmux-lib.sh
# make (capture-pane, send-keys, display-message, list-windows, ...) and
# forwards them to `ssh <host> <remote-tmux> ...` with each argument
# shell-quoted, so argument boundaries (e.g. a `send-keys -l "text with
# spaces"`) survive ssh's remote-shell re-parsing. The shim lives only inside
# the subshell, so it never leaks into a caller that also drives a LOCAL tmux
# (e.g. the primary firstmate's own supervisor pane). Verified live against a
# real remote (docs/ssh-backend.md "Verification").
#
# Explicit selection only. ssh is registered as a KNOWN backend but NOT as a
# spawn backend in bin/fm-backend.sh: fm-spawn.sh's worktree acquisition and
# per-harness turn-end hook install assume a LOCAL worktree, which a remote task
# does not have, so wiring `fm-spawn.sh --backend ssh` would require reworking
# fm-spawn's remote-worktree handling. That is a deliberate, documented boundary
# (docs/ssh-backend.md "Remote spawn integration"); until then this adapter owns
# supervision of a remote endpoint (capture/send/kill/liveness) plus the
# create/container primitives the plumbing test drives directly, and the
# remote-worker state signaling reaches the local watcher by MASTER-PULL: every
# ssh connection is initiated by the local firstmate outbound to the remote, and
# the remote NEVER connects back (docs/ssh-backend.md "State signaling").
#
# Trust direction is master -> slave only. The remote (slave) has no write
# access to this machine (master) and never opens a connection to it. It writes
# its own status/turn-end signals to files LOCAL to the remote; the master polls
# outbound over ssh, reads them, and writes them into this home's local state/,
# so the watcher wakes with no change.
#
# config/ssh-backend (LOCAL, gitignored) is the single owner of the connection
# parameters; fm_backend_ssh_config_get reads it. Fields (key=value, one per
# line, `#` comments allowed):
#   host             REQUIRED. The ssh target, e.g. host.tailnet.ts.net or an
#                    ssh_config alias.
#   remote_tmux      Path to tmux ON THE REMOTE. Default `tmux`. A non-interactive
#                    ssh session gets a minimal PATH (/usr/bin:/bin:/usr/sbin:/sbin
#                    on macOS), so a Homebrew tmux needs the full path here, e.g.
#                    /opt/homebrew/bin/tmux.
#   ssh_opts         Extra ssh options, word-split. Recommended:
#                    "-o BatchMode=yes -o ConnectTimeout=10".
#   remote_session   The remote tmux session name firstmate reuses. Default
#                    `firstmate`.
#   remote_state_dir Absolute directory ON THE REMOTE where the remote worker
#                    writes its own <id>.status / <id>.turn-ended signals, which
#                    the master pulls. Both sides derive the same per-task paths
#                    from this value. Default `/tmp/firstmate-remote-state`. Do
#                    not use `~` (paths are single-quoted, so it is not expanded).

# Reuse the tmux adapter (and, through it, bin/fm-tmux-lib.sh's submit core).
# Guarded with the same flag fm_backend_source uses, so a caller that already
# sourced the tmux adapter does not re-source it, and vice versa.
if [ -z "${_FM_BACKEND_TMUX_SOURCED:-}" ]; then
  # shellcheck source=bin/backends/tmux.sh
  . "$FM_BACKEND_LIB_DIR/backends/tmux.sh"
  _FM_BACKEND_TMUX_SOURCED=1
fi

# fm_backend_ssh_config_path: the effective config/ssh-backend file. FM_SSH_CONFIG
# overrides it outright (tests); otherwise it sits under the resolved config dir.
fm_backend_ssh_config_path() {
  if [ -n "${FM_SSH_CONFIG:-}" ]; then
    printf '%s' "$FM_SSH_CONFIG"
  else
    printf '%s/ssh-backend' "${FM_SSH_CONFIG_DIR:-$FM_BACKEND_CONFIG_DIR}"
  fi
}

# fm_backend_ssh_config_get: the value of <key> from config/ssh-backend, or a
# non-zero return when the file or key is absent. Trims surrounding whitespace;
# skips blank lines and `#` comments; first match wins.
fm_backend_ssh_config_get() {  # <key>
  local key=$1 file line k v
  file=$(fm_backend_ssh_config_path)
  [ -f "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ''|'#'*) continue ;;
      *'='*) ;;
      *) continue ;;
    esac
    k=${line%%=*}
    v=${line#*=}
    k=$(printf '%s' "$k" | tr -d '[:space:]')
    [ "$k" = "$key" ] || continue
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
    return 0
  done < "$file"
  return 1
}

# fm_backend_ssh_host: the required ssh target, or a loud non-zero return.
fm_backend_ssh_host() {
  local h
  h=$(fm_backend_ssh_config_get host) || h=""
  if [ -z "$h" ]; then
    echo "error: config/ssh-backend has no host= (see docs/ssh-backend.md)" >&2
    return 1
  fi
  printf '%s' "$h"
}

fm_backend_ssh_remote_tmux() {
  local t
  t=$(fm_backend_ssh_config_get remote_tmux 2>/dev/null) || t=""
  printf '%s' "${t:-tmux}"
}

fm_backend_ssh_opts() {
  fm_backend_ssh_config_get ssh_opts 2>/dev/null || true
}

fm_backend_ssh_session() {
  local s
  s=$(fm_backend_ssh_config_get remote_session 2>/dev/null) || s=""
  printf '%s' "${s:-firstmate}"
}

# fm_backend_ssh_remote_state_dir: the remote directory both sides use for the
# remote worker's own state signals. Default /tmp/firstmate-remote-state.
fm_backend_ssh_remote_state_dir() {
  local d
  d=$(fm_backend_ssh_config_get remote_state_dir 2>/dev/null) || d=""
  printf '%s' "${d:-/tmp/firstmate-remote-state}"
}

# fm_backend_ssh_shquote: single-quote-wrap <arg> for a POSIX remote shell, so
# ssh's argument concatenation cannot lose a boundary or let a metacharacter
# reach the remote shell unquoted.
fm_backend_ssh_shquote() {  # <arg>
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

# fm_backend_ssh_env: resolve the connection parameters into FM_SSH_* for the
# shim. Meant to run inside the fm_backend_ssh_via_tmux subshell, so the exports
# never leak. Fails closed when no host is configured.
fm_backend_ssh_env() {
  FM_SSH_HOST=$(fm_backend_ssh_host) || return 1
  FM_SSH_REMOTE_TMUX=$(fm_backend_ssh_remote_tmux)
  FM_SSH_OPTS=$(fm_backend_ssh_opts)
  return 0
}

# fm_backend_ssh_run: the shim body. Called as `tmux <args...>` inside the
# subshell; forwards to the remote tmux over ssh with every argument quoted.
fm_backend_ssh_run() {  # <tmux-args...>
  local a cmd
  cmd=$(fm_backend_ssh_shquote "$FM_SSH_REMOTE_TMUX")
  for a in "$@"; do
    cmd="$cmd $(fm_backend_ssh_shquote "$a")"
  done
  # $cmd is deliberately the pre-quoted remote command line, meant to expand
  # client-side into a single ssh argument the remote shell then re-parses.
  # shellcheck disable=SC2086,SC2029  # SC2086: FM_SSH_OPTS is deliberately word-split ssh options; SC2029: $cmd is the intended remote command
  ssh $FM_SSH_OPTS "$FM_SSH_HOST" "$cmd"
}

# fm_backend_ssh_via_tmux: run a tmux-adapter (or fm-tmux-lib) function with
# `tmux` shimmed to the remote, in a subshell so the shim never leaks.
fm_backend_ssh_via_tmux() {  # <fn> <args...>
  local fn=$1
  shift
  (
    fm_backend_ssh_env || return 1
    # shellcheck disable=SC2329  # Invoked indirectly: the tmux-adapter/fm-tmux-lib function "$fn" calls `tmux`, which resolves to this shim.
    tmux() { fm_backend_ssh_run "$@"; }
    "$fn" "$@"
  )
}

# --- backend contract ops (mirror bin/backends/tmux.sh, run over ssh) ---------

fm_backend_ssh_capture() {  # <target> <lines> [expected-label]
  fm_backend_ssh_via_tmux fm_backend_tmux_capture "$@"
}

fm_backend_ssh_send_key() {  # <target> <key> [expected-label]
  fm_backend_ssh_via_tmux fm_backend_tmux_send_key "$@"
}

fm_backend_ssh_send_text_submit() {  # <target> <text> <retries> <enter-sleep> <settle> [expected-label]
  fm_backend_ssh_via_tmux fm_backend_tmux_send_text_submit "$@"
}

fm_backend_ssh_send_text_line() {  # <target> <text>
  fm_backend_ssh_via_tmux fm_backend_tmux_send_text_line "$@"
}

fm_backend_ssh_send_literal() {  # <target> <text>
  fm_backend_ssh_via_tmux fm_backend_tmux_send_literal "$@"
}

fm_backend_ssh_current_path() {  # <target>
  fm_backend_ssh_via_tmux fm_backend_tmux_current_path "$@"
}

fm_backend_ssh_current_command() {  # <target>
  fm_backend_ssh_via_tmux fm_backend_tmux_current_command "$@"
}

fm_backend_ssh_kill() {  # <target>
  fm_backend_ssh_via_tmux fm_backend_tmux_kill "$@"
}

fm_backend_ssh_composer_state() {  # <target> -> empty|pending|pending-unproven|unknown
  fm_backend_ssh_via_tmux fm_tmux_composer_state "$@"
}

fm_backend_ssh_resolve_bare_selector() {  # <name>
  fm_backend_ssh_via_tmux fm_backend_tmux_resolve_bare_selector "$@"
}

# fm_backend_ssh_agent_state: recovery-grade harness-agent state for the remote
# endpoint. Reuses fm_backend_tmux_agent_state over the shim: a definitive
# remote missing-session/server response is `missing`, a shell-only pane is
# `dead`, a recognized agent is `alive`, and any inconclusive read - including
# an ssh transport failure, whose message never matches tmux's own
# missing-session strings - is `unreadable`, which never licenses recovery.
fm_backend_ssh_agent_state() {  # <target>
  fm_backend_ssh_via_tmux fm_backend_tmux_agent_state "$@"
}

fm_backend_ssh_target_exists() {  # <target>
  fm_backend_ssh_via_tmux tmux display-message -p -t "$1" '#{pane_id}' >/dev/null 2>&1
}

# --- spawn primitives (remote container + task window) ------------------------

# fm_backend_ssh_container_ensure: ensure the configured remote tmux SESSION
# exists (detached) and print its name. Unlike the tmux adapter's version this
# never reuses an ambient $TMUX session, because firstmate is not running inside
# the remote's tmux; it always targets the configured remote_session.
fm_backend_ssh_container_ensure() {
  local session
  session=$(fm_backend_ssh_session)
  (
    fm_backend_ssh_env || return 1
    tmux() { fm_backend_ssh_run "$@"; }
    tmux has-session -t "$session" 2>/dev/null || tmux new-session -d -s "$session" || return 1
  ) || return 1
  printf '%s' "$session"
}

# fm_backend_ssh_create_task: create the task window on the remote in <proj-abs>
# (a REMOTE path), refusing a duplicate window name. Prints the stable remote
# window id, exactly like fm_backend_tmux_create_task.
fm_backend_ssh_create_task() {  # <session> <window-name> <remote-proj-abs> -> prints window id
  fm_backend_ssh_via_tmux fm_backend_tmux_create_task "$@"
}

# --- state signaling (MASTER-PULL; docs/ssh-backend.md) -----------------------
#
# A remote worker's state/<id>.status appends and state/<id>.turn-ended touch
# must reach the LOCAL firstmate's watcher, which reads local files. Trust runs
# master -> slave ONLY: the remote never connects to this machine. The remote
# writes its own signals to files LOCAL to the remote under remote_state_dir;
# the master polls outbound over ssh (fm_backend_ssh_pull_state), reads them,
# and appends/touches the local state/<id>.status / state/<id>.turn-ended files
# the watcher already scans, so it wakes with no watcher change.

# fm_backend_ssh_remote_status_path / _turnend_path: the per-task paths ON THE
# REMOTE. Both the remote-write builders and the master pull derive them from
# remote_state_dir, so the two sides always agree.
fm_backend_ssh_remote_status_path() {  # <id>
  printf '%s/%s.status' "$(fm_backend_ssh_remote_state_dir)" "$1"
}

fm_backend_ssh_remote_turnend_path() {  # <id>
  printf '%s/%s.turn-ended' "$(fm_backend_ssh_remote_state_dir)" "$1"
}

# fm_backend_ssh_remote_status_cmd: the command the REMOTE worker runs, on the
# remote's own filesystem with NO ssh, to append its status line (fed on stdin)
# to its local <id>.status. Embed it in the remote worker's brief; use it as a
# pipeline consumer, e.g. `printf '%s\n' "<line>" | <cmd>`. The brace group makes
# that pipe reach `cat` regardless of the surrounding invocation.
fm_backend_ssh_remote_status_cmd() {  # <id>
  local dir status_path
  dir=$(fm_backend_ssh_remote_state_dir)
  status_path=$(fm_backend_ssh_remote_status_path "$1")
  printf '{ mkdir -p %s && cat >> %s; }' \
    "$(fm_backend_ssh_shquote "$dir")" "$(fm_backend_ssh_shquote "$status_path")"
}

# fm_backend_ssh_remote_turnend_cmd: the command the REMOTE turn-end hook runs,
# on the remote's own filesystem with NO ssh, to advance a monotonic counter in
# its local <id>.turn-ended. The counter (clock-independent) lets the master
# detect each distinct turn-end exactly once when it pulls.
fm_backend_ssh_remote_turnend_cmd() {  # <id>
  local dir turnend q_dir q_te
  dir=$(fm_backend_ssh_remote_state_dir)
  turnend=$(fm_backend_ssh_remote_turnend_path "$1")
  q_dir=$(fm_backend_ssh_shquote "$dir")
  q_te=$(fm_backend_ssh_shquote "$turnend")
  # The $(...) and $((n+1)) are deliberately literal: they run in the REMOTE
  # shell that executes this built command, not here.
  # shellcheck disable=SC2016
  printf 'mkdir -p %s && { n=$(cat %s 2>/dev/null || echo 0); printf "%%s\\n" "$((n+1))" > %s; }' \
    "$q_dir" "$q_te" "$q_te"
}

# fm_backend_ssh_pull_exec: run one remote command over ssh, master -> slave.
# Prints the remote stdout. Fails closed when no host is configured.
fm_backend_ssh_pull_exec() {  # <remote-cmd>
  local host opts
  host=$(fm_backend_ssh_host) || return 1
  opts=$(fm_backend_ssh_opts)
  # SC2086: opts is deliberately word-split ssh options. SC2029: $1 is the
  # intended remote command, meant to expand in the remote shell.
  # shellcheck disable=SC2086,SC2029
  ssh $opts "$host" "$1"
}

# fm_backend_ssh_pull_state: the MASTER-side poller. SSHes OUT to the remote in
# ONE connection, reads the remote worker's own <id>.status and <id>.turn-ended,
# and reflects them into this home's local state files:
#   - status: appends only the lines not yet propagated (tracked by a local
#     line-count sidecar), so each remote line lands in local state/<id>.status
#     exactly once - no duplicate wakes;
#   - turn-end: touches local state/<id>.turn-ended when the remote counter
#     advances (tracked by a local sidecar), so each distinct remote turn-end
#     propagates once.
# The remote command only cats the two files and prints a monotonic counter; the
# master treats the file contents purely as data (never evals them). No slave ->
# master connection is ever made. Returns non-zero only on an ssh transport or
# config failure; a remote with no signals yet is a clean no-op.
fm_backend_ssh_pull_state() {  # <id> <local-state-dir>
  local id=$1 state_dir=$2
  local status_path turnend_path q_status q_turnend remote_cmd out
  status_path=$(fm_backend_ssh_remote_status_path "$id")
  turnend_path=$(fm_backend_ssh_remote_turnend_path "$id")
  q_status=$(fm_backend_ssh_shquote "$status_path")
  q_turnend=$(fm_backend_ssh_shquote "$turnend_path")
  # One remote read: a TE=<counter> header line, a STATUS_BEGIN sentinel, then
  # the verbatim status content. The sentinel is master-emitted, so status text
  # after it can never be mistaken for the header. The $(cat ...) runs in the
  # REMOTE shell that executes this built command, not here.
  # shellcheck disable=SC2016
  remote_cmd=$(printf 'printf "TE=%%s\\n" "$(cat %s 2>/dev/null)"; printf "STATUS_BEGIN\\n"; cat %s 2>/dev/null; true' \
    "$q_turnend" "$q_status")
  out=$(fm_backend_ssh_pull_exec "$remote_cmd") || return 1

  mkdir -p "$state_dir" || return 1

  # Split the header from the status body at the first STATUS_BEGIN line.
  local te_line te body
  te_line=${out%%$'\n'*}
  te=${te_line#TE=}
  body=${out#*$'STATUS_BEGIN'$'\n'}
  # If STATUS_BEGIN was the last line, the body is empty (no trailing content).
  case "$out" in
    *$'STATUS_BEGIN'$'\n'*) ;;
    *) body="" ;;
  esac

  fm_backend_ssh_pull_apply_status "$id" "$state_dir" "$body"
  fm_backend_ssh_pull_apply_turnend "$id" "$state_dir" "$te"
  return 0
}

# fm_backend_ssh_pull_apply_status: append only not-yet-seen remote status lines
# to local state/<id>.status, tracking the propagated line count in a sidecar.
fm_backend_ssh_pull_apply_status() {  # <id> <local-state-dir> <remote-status-body>
  local id=$1 state_dir=$2 body=$3
  local seen_file="$state_dir/$id.ssh-pull.n" local_status="$state_dir/$id.status"
  local remote_count seen
  # `$(...)` around the remote read strips the status file's trailing newline, so
  # normalize with `printf '%s\n'` for both counting and appending: each line is
  # then newline-terminated, and consecutive pulls never concatenate onto the
  # previous last line. An empty body is zero lines (no spurious blank append).
  if [ -z "$body" ]; then
    remote_count=0
  else
    remote_count=$(printf '%s\n' "$body" | grep -c '' 2>/dev/null || printf 0)
  fi
  seen=$(cat "$seen_file" 2>/dev/null || printf 0)
  case "$seen" in ''|*[!0-9]*) seen=0 ;; esac
  if [ "$remote_count" -gt "$seen" ]; then
    # Append only the new suffix (lines seen+1..remote_count), newline-terminated.
    printf '%s\n' "$body" | tail -n +"$((seen + 1))" >> "$local_status" || return 1
  fi
  # Persist the current remote count (also resets on a remote truncation).
  printf '%s\n' "$remote_count" > "$seen_file" || return 1
}

# fm_backend_ssh_pull_apply_turnend: touch local state/<id>.turn-ended when the
# remote turn-end counter advances past the last one this master propagated.
fm_backend_ssh_pull_apply_turnend() {  # <id> <local-state-dir> <remote-counter>
  local id=$1 state_dir=$2 te=$3
  local seen_file="$state_dir/$id.ssh-pull.te" local_turnend="$state_dir/$id.turn-ended"
  local seen
  # A blank or non-numeric counter means "no turn-end yet"; nothing to do.
  case "$te" in ''|*[!0-9]*) return 0 ;; esac
  seen=$(cat "$seen_file" 2>/dev/null || printf '')
  if [ "$te" != "$seen" ]; then
    touch "$local_turnend" || return 1
    printf '%s\n' "$te" > "$seen_file" || return 1
  fi
  return 0
}
