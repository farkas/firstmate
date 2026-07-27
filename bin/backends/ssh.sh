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
# remote-worker state signaling reaches the local watcher over reverse ssh
# (docs/ssh-backend.md "State signaling").
#
# config/ssh-backend (LOCAL, gitignored) is the single owner of the connection
# parameters; fm_backend_ssh_config_get reads it. Fields (key=value, one per
# line, `#` comments allowed):
#   host           REQUIRED. The ssh target, e.g. host.tailnet.ts.net or an
#                  ssh_config alias.
#   remote_tmux    Path to tmux ON THE REMOTE. Default `tmux`. A non-interactive
#                  ssh session gets a minimal PATH (/usr/bin:/bin:/usr/sbin:/sbin
#                  on macOS), so a Homebrew tmux needs the full path here, e.g.
#                  /opt/homebrew/bin/tmux.
#   ssh_opts       Extra ssh options, word-split. Recommended:
#                  "-o BatchMode=yes -o ConnectTimeout=10".
#   remote_session The remote tmux session name firstmate reuses. Default
#                  `firstmate`.
#   local_host     For reverse-ssh state signaling: this machine's hostname as
#                  the REMOTE reaches it (e.g. its tailnet name). Optional.
#   local_ssh_opts Extra ssh options the remote uses when writing back. Optional.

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

# --- state signaling (reverse ssh write-back; docs/ssh-backend.md) ------------
#
# A remote worker's state/<id>.status appends and state/<id>.turn-ended touch
# must reach the LOCAL firstmate's watcher, which reads local files. The
# simplest mechanism that needs no new daemon, no shared filesystem, and NO
# watcher change is a reverse ssh write-back: the remote runs one `ssh
# <local_host> ...` that appends/touches directly into this home's state/ over
# the tailnet. These helpers BUILD that exact remote command so the crewmate
# brief and turn-end hook can embed it; they do not run it (the remote does).

# fm_backend_ssh_reverse_status_cmd: the command a remote worker runs to append
# "<state>: <note>" to this home's state/<id>.status over reverse ssh.
fm_backend_ssh_reverse_status_cmd() {  # <local-host> <local-status-abs> <local-ssh-opts>
  local local_host=$1 status_path=$2 local_opts=${3:-} inner
  inner="cat >> $(fm_backend_ssh_shquote "$status_path")"
  printf 'ssh %s %s %s' "$local_opts" "$(fm_backend_ssh_shquote "$local_host")" "$(fm_backend_ssh_shquote "$inner")"
}

# fm_backend_ssh_reverse_touch_cmd: the command a remote turn-end hook runs to
# touch this home's state/<id>.turn-ended over reverse ssh.
fm_backend_ssh_reverse_touch_cmd() {  # <local-host> <local-turnend-abs> <local-ssh-opts>
  local local_host=$1 turnend_path=$2 local_opts=${3:-} inner
  inner="touch $(fm_backend_ssh_shquote "$turnend_path")"
  printf 'ssh %s %s %s' "$local_opts" "$(fm_backend_ssh_shquote "$local_host")" "$(fm_backend_ssh_shquote "$inner")"
}
