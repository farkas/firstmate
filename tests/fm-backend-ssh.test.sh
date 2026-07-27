#!/usr/bin/env bash
# tests/fm-backend-ssh.test.sh - the remote-machine (ssh) session-provider
# adapter (bin/backends/ssh.sh). The ssh adapter runs the tmux adapter's
# operations against a REMOTE host's tmux over ssh, reusing the exact tmux
# command sequences and the shared submit core through an ssh shim.
#
# Two layers:
#   1. Unit/conformance (default): a fake `ssh` on PATH evals the remote command
#      against a fake `tmux` (also on PATH) that logs its argv and returns canned
#      output. This proves, WITHOUT a real remote, that dispatch routes ssh to
#      the adapter, that the shim forwards the correct tmux subcommands with
#      argument boundaries preserved across ssh's remote-shell re-parsing, and
#      that agent-state classification, config parsing, and the reverse-ssh
#      write-back builders behave.
#   2. Live smoke (opt-in): set FM_SSH_LIVE_HOST=<ssh-target> (and optionally
#      FM_SSH_LIVE_TMUX=<remote tmux path>) to drive a REAL remote tmux end to
#      end. Skipped by default so CI never needs a remote.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"

# fm_test_tmproot runs in a command-substitution subshell whose EXIT trap
# removes the just-made dir, so recreate it here (the other backend suites
# instead mkdir -p each per-test subdir; a few tests below write directly under
# TMP_ROOT, so ensure it exists once).
TMP_ROOT=$(fm_test_tmproot fm-backend-ssh-tests)
mkdir -p "$TMP_ROOT"

# make_ssh_fakebin: a PATH dir with fake `ssh` and `tmux`.
#   ssh:  logs its full argv to $FM_SSH_LOG, then evals the LAST argument (the
#         remote command the shim built). remote_tmux is set to this fake tmux's
#         path in each test, so the eval runs the fake tmux with the exact args
#         the shim quoted - the boundary-preservation proof.
#   tmux: logs its argv (\x1f-separated) to $FM_TMUX_LOG and answers the handful
#         of subcommands the adapter uses from canned files, mirroring the fake
#         tmux the other backend suites use.
make_ssh_fakebin() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/ssh" <<'SH'
#!/usr/bin/env bash
set -u
{ printf 'ssh'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "${FM_SSH_LOG:?}"
# The remote command is the final positional argument.
remote=${!#}
eval "$remote"
SH
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
{ printf 'tmux'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "${FM_TMUX_LOG:?}"
case "${1:-}" in
  has-session) exit "${FM_FAKE_HAS_SESSION:-0}" ;;
  new-session) exit 0 ;;
  new-window)
    printf '%s\n' "${FM_FAKE_WINDOW_ID:-@9}"; exit 0 ;;
  list-windows)
    if [ -n "${FM_FAKE_LISTWINDOWS_OUT:-}" ]; then printf '%s\n' "$FM_FAKE_LISTWINDOWS_OUT"; exit "${FM_FAKE_LISTWINDOWS_RC:-0}"; fi
    printf '%s\n' "${FM_FAKE_LISTWINDOWS_ERR:-no server running on /tmp/x}" >&2; exit "${FM_FAKE_LISTWINDOWS_RC:-1}" ;;
  capture-pane) printf '%s' "${FM_FAKE_CAPTURE:-fake capture}"; exit 0 ;;
  display-message)
    for a in "$@"; do case "$a" in
      *pane_current_command*) printf '%s\n' "${FM_FAKE_COMM:-zsh}"; exit 0 ;;
      *pane_id*) printf '%s\n' "${FM_FAKE_PANE_ID:-%1}"; exit "${FM_FAKE_PANE_RC:-0}" ;;
      *cursor_y*) printf '1\n'; exit 0 ;;
    esac; done
    printf 'fake\n'; exit 0 ;;
  send-keys|kill-window|kill-session|kill-server|set-window-option) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/ssh" "$fb/tmux"
  printf '%s\n' "$fb"
}

write_ssh_config() {  # <path> <lines...>
  local path=$1; shift
  : > "$path"
  local line
  for line in "$@"; do printf '%s\n' "$line" >> "$path"; done
}

# --- config parsing ---------------------------------------------------------

test_ssh_config_get() {
  local cfg="$TMP_ROOT/cfg1"
  write_ssh_config "$cfg" \
    "# a comment" \
    "host = remote.example.ts.net" \
    "remote_tmux=/opt/homebrew/bin/tmux" \
    "  ssh_opts =  -o BatchMode=yes -o ConnectTimeout=10  " \
    "blank_below="
  FM_SSH_CONFIG="$cfg" fm_backend_source ssh || fail "fm_backend_source ssh failed"

  [ "$(FM_SSH_CONFIG="$cfg" fm_backend_ssh_config_get host)" = "remote.example.ts.net" ] \
    || fail "config_get host did not trim/parse"
  [ "$(FM_SSH_CONFIG="$cfg" fm_backend_ssh_config_get remote_tmux)" = "/opt/homebrew/bin/tmux" ] \
    || fail "config_get remote_tmux wrong"
  [ "$(FM_SSH_CONFIG="$cfg" fm_backend_ssh_config_get ssh_opts)" = "-o BatchMode=yes -o ConnectTimeout=10" ] \
    || fail "config_get ssh_opts did not trim surrounding whitespace"
  FM_SSH_CONFIG="$cfg" fm_backend_ssh_config_get missing_key && fail "config_get should fail for an absent key"

  # Defaults when keys are absent.
  local cfg2="$TMP_ROOT/cfg2"; write_ssh_config "$cfg2" "host=only-host"
  [ "$(FM_SSH_CONFIG="$cfg2" fm_backend_ssh_remote_tmux)" = "tmux" ] \
    || fail "remote_tmux should default to bare tmux"
  [ "$(FM_SSH_CONFIG="$cfg2" fm_backend_ssh_session)" = "firstmate" ] \
    || fail "remote_session should default to firstmate"

  pass "fm_backend_ssh_config_get: parses key=value with comments/whitespace, defaults remote_tmux/session"
}

test_ssh_host_required() {
  local cfg="$TMP_ROOT/cfg-nohost"; write_ssh_config "$cfg" "# no host here" "remote_tmux=tmux"
  local out
  out=$(FM_SSH_CONFIG="$cfg" fm_backend_ssh_host 2>&1) && fail "fm_backend_ssh_host should fail with no host="
  assert_contains "$out" "config/ssh-backend has no host=" "host-missing error text changed"
  pass "fm_backend_ssh_host: fails closed and loudly when host= is absent"
}

test_ssh_shquote() {
  [ "$(fm_backend_ssh_shquote "plain")" = "'plain'" ] || fail "shquote plain"
  [ "$(fm_backend_ssh_shquote "a b")" = "'a b'" ] || fail "shquote spaces"
  [ "$(fm_backend_ssh_shquote "it's")" = "'it'\\''s'" ] || fail "shquote single-quote escaping"
  pass "fm_backend_ssh_shquote: single-quote wraps and escapes embedded quotes"
}

# --- shim: dispatch routes ssh -> adapter -> remote tmux, quoting preserved ---

test_ssh_capture_dispatch_and_quoting() {
  local dir fb cfg tmuxlog sshlog out
  dir="$TMP_ROOT/capture"; mkdir -p "$dir"
  fb=$(make_ssh_fakebin "$dir")
  cfg="$dir/cfg"; write_ssh_config "$cfg" "host=remote.ts.net" "remote_tmux=$fb/tmux" "remote_session=firstmate"
  tmuxlog="$dir/tmux.log"; sshlog="$dir/ssh.log"
  : > "$tmuxlog"; : > "$sshlog"

  out=$(PATH="$fb:$PATH" FM_SSH_CONFIG="$cfg" FM_TMUX_LOG="$tmuxlog" FM_SSH_LOG="$sshlog" \
    FM_FAKE_CAPTURE=$'remote pane line\ncaptain on deck' \
    fm_backend_capture ssh "firstmate:fm-x" 40 "fm-x")
  [ "$out" = $'remote pane line\ncaptain on deck' ] || fail "ssh capture did not pass remote output through: '$out'"

  # The shim reached ssh with the configured host.
  assert_contains "$(cat "$sshlog")" $'\x1f''remote.ts.net' "ssh shim did not target the configured host"
  # The remote tmux ran the exact capture-pane sequence with the target and -S -40 intact.
  assert_contains "$(cat "$tmuxlog")" $'tmux\x1fcapture-pane\x1f-p\x1f-t\x1ffirstmate:fm-x\x1f-S\x1f-40' \
    "remote tmux did not receive capture-pane -p -t <target> -S -40 exactly"
  pass "fm_backend_capture ssh: routes through the shim to remote tmux with the target and bounds intact"
}

test_ssh_send_text_quoting_boundaries() {
  local dir fb cfg tmuxlog sshlog
  dir="$TMP_ROOT/send"; mkdir -p "$dir"
  fb=$(make_ssh_fakebin "$dir")
  cfg="$dir/cfg"; write_ssh_config "$cfg" "host=h" "remote_tmux=$fb/tmux"
  tmuxlog="$dir/tmux.log"; sshlog="$dir/ssh.log"; : > "$tmuxlog"; : > "$sshlog"

  PATH="$fb:$PATH" FM_SSH_CONFIG="$cfg" FM_TMUX_LOG="$tmuxlog" FM_SSH_LOG="$sshlog" \
    fm_backend_ssh_send_text_line "firstmate:fm-x" "printf 'hello captain' now"
  # The whole text stayed ONE tmux argument across ssh's concatenation + remote
  # re-parse - the core correctness property of the ssh shim.
  assert_contains "$(cat "$tmuxlog")" $'tmux\x1fsend-keys\x1f-t\x1ffirstmate:fm-x\x1fprintf \'hello captain\' now\x1fEnter' \
    "the ssh shim did not preserve a spaced/quoted text argument as a single remote tmux arg"
  pass "fm_backend_ssh_send_text_line: text with spaces and quotes survives ssh as one remote tmux argument"
}

test_ssh_kill_best_effort() {
  local dir fb cfg tmuxlog sshlog
  dir="$TMP_ROOT/kill"; mkdir -p "$dir"
  fb=$(make_ssh_fakebin "$dir")
  cfg="$dir/cfg"; write_ssh_config "$cfg" "host=h" "remote_tmux=$fb/tmux"
  tmuxlog="$dir/tmux.log"; sshlog="$dir/ssh.log"; : > "$tmuxlog"; : > "$sshlog"
  PATH="$fb:$PATH" FM_SSH_CONFIG="$cfg" FM_TMUX_LOG="$tmuxlog" FM_SSH_LOG="$sshlog" \
    fm_backend_kill ssh "firstmate:fm-x" || fail "fm_backend_kill ssh should be best-effort (0)"
  assert_contains "$(cat "$tmuxlog")" $'tmux\x1fkill-window\x1f-t\x1ffirstmate:fm-x' \
    "ssh kill did not run remote kill-window"
  pass "fm_backend_kill ssh: runs remote kill-window and stays best-effort"
}

# --- agent_state classification over the shim --------------------------------

test_ssh_agent_state_alive_dead_missing() {
  local dir fb cfg tmuxlog sshlog st
  dir="$TMP_ROOT/agent"; mkdir -p "$dir"
  fb=$(make_ssh_fakebin "$dir")
  cfg="$dir/cfg"; write_ssh_config "$cfg" "host=h" "remote_tmux=$fb/tmux"
  tmuxlog="$dir/tmux.log"; sshlog="$dir/ssh.log"

  # alive: window present in the inventory and the pane runs a known agent.
  st=$(PATH="$fb:$PATH" FM_SSH_CONFIG="$cfg" FM_TMUX_LOG="$tmuxlog" FM_SSH_LOG="$sshlog" \
    FM_FAKE_LISTWINDOWS_OUT="fm-x" FM_FAKE_LISTWINDOWS_RC=0 FM_FAKE_COMM="claude" \
    fm_backend_agent_state ssh "firstmate:fm-x")
  [ "$st" = alive ] || fail "agent_state should be alive for a known agent in a present window, got '$st'"

  # dead: window present but the pane is a bare shell.
  st=$(PATH="$fb:$PATH" FM_SSH_CONFIG="$cfg" FM_TMUX_LOG="$tmuxlog" FM_SSH_LOG="$sshlog" \
    FM_FAKE_LISTWINDOWS_OUT="fm-x" FM_FAKE_LISTWINDOWS_RC=0 FM_FAKE_COMM="zsh" \
    fm_backend_agent_state ssh "firstmate:fm-x")
  [ "$st" = dead ] || fail "agent_state should be dead for a bare shell, got '$st'"

  # missing: the window is absent from a readable inventory.
  st=$(PATH="$fb:$PATH" FM_SSH_CONFIG="$cfg" FM_TMUX_LOG="$tmuxlog" FM_SSH_LOG="$sshlog" \
    FM_FAKE_LISTWINDOWS_OUT="other-win" FM_FAKE_LISTWINDOWS_RC=0 \
    fm_backend_agent_state ssh "firstmate:fm-x")
  [ "$st" = missing ] || fail "agent_state should be missing when the window is absent, got '$st'"

  # missing: a definitive remote no-server response.
  st=$(PATH="$fb:$PATH" FM_SSH_CONFIG="$cfg" FM_TMUX_LOG="$tmuxlog" FM_SSH_LOG="$sshlog" \
    FM_FAKE_LISTWINDOWS_RC=1 FM_FAKE_LISTWINDOWS_ERR="no server running on /tmp/x" \
    fm_backend_agent_state ssh "firstmate:fm-x")
  [ "$st" = missing ] || fail "agent_state should be missing on a no-server response, got '$st'"

  pass "fm_backend_agent_state ssh: alive/dead/missing via the remote tmux inventory + pane command"
}

# --- reverse-ssh write-back builders (state signaling) -----------------------

test_ssh_reverse_writeback_builders() {
  local dir fb cfg statedir sshlog status_cmd touch_cmd
  dir="$TMP_ROOT/reverse"; mkdir -p "$dir"; statedir="$dir/state"; mkdir -p "$statedir"
  # A fake local `ssh` that stands in for the LOCAL host receiving the write-back:
  # it evals the remote command (the `cat >>`/`touch` the remote worker would run
  # against this home's state/), proving the built command's quoting produces the
  # right file operation on the right path with no injection.
  fb="$dir/fakebin"; mkdir -p "$fb"
  cat > "$fb/ssh" <<'SH'
#!/usr/bin/env bash
set -u
{ printf 'ssh'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "${FM_SSH_LOG:?}"
eval "${!#}"
SH
  chmod +x "$fb/ssh"
  cfg="$dir/cfg"; write_ssh_config "$cfg" "host=h"
  FM_SSH_CONFIG="$cfg" fm_backend_source ssh
  sshlog="$dir/ssh.log"; : > "$sshlog"

  # Status: build the remote command, pipe a status line into it; the append must
  # land byte-for-byte in the exact local status file - what the watcher reads.
  status_cmd=$(fm_backend_ssh_reverse_status_cmd "my.local.ts.net" "$statedir/task-a.status" "-o BatchMode=yes")
  printf 'working: remote crewmate reporting\n' | env PATH="$fb:$PATH" FM_SSH_LOG="$sshlog" bash -c "$status_cmd"
  printf 'done: PR https://example/pr/1\n' | env PATH="$fb:$PATH" FM_SSH_LOG="$sshlog" bash -c "$status_cmd"
  [ "$(cat "$statedir/task-a.status")" = $'working: remote crewmate reporting\ndone: PR https://example/pr/1' ] \
    || fail "reverse status write-back did not append byte-for-byte to the local status file"
  # It targeted the local host with the given opts.
  assert_contains "$(cat "$sshlog")" $'ssh\x1f-o\x1fBatchMode=yes\x1fmy.local.ts.net' \
    "reverse status write-back did not ssh to the local host with the configured opts"

  # Turn-end: the touch must create the exact local .turn-ended file.
  touch_cmd=$(fm_backend_ssh_reverse_touch_cmd "my.local.ts.net" "$statedir/task-a.turn-ended" "")
  env PATH="$fb:$PATH" FM_SSH_LOG="$sshlog" bash -c "$touch_cmd"
  [ -f "$statedir/task-a.turn-ended" ] || fail "reverse turn-end write-back did not create the local .turn-ended file"

  # Injection safety: a path with a single quote and a space lands as one exact
  # file, never splitting or executing.
  mkdir -p "$statedir/it's dir"
  local tricky_path="$statedir/it's dir/x.status" tricky_cmd
  tricky_cmd=$(fm_backend_ssh_reverse_status_cmd "h" "$tricky_path" "")
  printf 'blocked: needs a key\n' | env PATH="$fb:$PATH" FM_SSH_LOG="$sshlog" bash -c "$tricky_cmd"
  [ "$(cat "$tricky_path")" = "blocked: needs a key" ] \
    || fail "reverse write-back did not safely handle a path with a single quote and space"

  pass "fm_backend_ssh_reverse_*_cmd: reverse-ssh append/touch land byte-for-byte on the exact local path (quoting/injection-safe)"
}

# --- registration: known but not spawn-capable; required tools ---------------

test_ssh_registration() {
  fm_backend_validate ssh 2>/dev/null || fail "ssh should be a KNOWN backend"
  local out
  out=$(fm_backend_validate_spawn ssh 2>&1) && fail "ssh must NOT be spawn-capable via fm-spawn yet"
  assert_contains "$out" "does not support task spawning yet" "ssh spawn-refusal text changed"
  [ "$(fm_backend_required_tools ssh)" = "ssh" ] || fail "ssh required tools should be just 'ssh'"
  # ssh is never a runtime auto-detect target: it must be selected explicitly.
  local det
  det=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID; fm_backend_detect 2>/dev/null || true)
  [ "$det" != ssh ] || fail "ssh must never be auto-detected"
  pass "ssh: KNOWN + explicit-only + not spawn-capable; required tool is the local ssh client"
}

# --- optional live smoke against a real remote -------------------------------

test_ssh_live_smoke() {
  if [ -z "${FM_SSH_LIVE_HOST:-}" ]; then
    pass "live smoke skipped (set FM_SSH_LIVE_HOST=<ssh-target> [FM_SSH_LIVE_TMUX=<remote tmux>] to run)"
    return 0
  fi
  local dir cfg ses t out i
  dir="$TMP_ROOT/live"; mkdir -p "$dir"; cfg="$dir/cfg"
  write_ssh_config "$cfg" \
    "host=$FM_SSH_LIVE_HOST" \
    "remote_tmux=${FM_SSH_LIVE_TMUX:-tmux}" \
    "remote_session=fm-ssh-selftest" \
    "ssh_opts=-o BatchMode=yes -o ConnectTimeout=10"
  export FM_SSH_CONFIG="$cfg"
  fm_backend_source ssh
  ses=$(fm_backend_ssh_container_ensure) || fail "live: container_ensure"
  t="$ses:fm-live1"
  fm_backend_ssh_create_task "$ses" fm-live1 "\$HOME" >/dev/null || fail "live: create_task"
  sleep 1
  fm_backend_ssh_send_key "$t" C-c 2>/dev/null || true
  fm_backend_ssh_send_text_line "$t" "printf 'live-token %s\\n' ok" || fail "live: send_text_line"
  out=""; i=0
  while [ "$i" -lt 50 ]; do
    out=$(fm_backend_capture ssh "$t" 40 fm-live1 2>/dev/null || true)
    case "$out" in *"live-token ok"*) break ;; esac
    sleep 0.2; i=$((i + 1))
  done
  case "$out" in *"live-token ok"*) : ;; *) fail "live: capture never saw the remote output" ;; esac
  [ "$(fm_backend_agent_state ssh "$t")" = dead ] || fail "live: a bare remote shell should be dead"
  fm_backend_ssh_kill "$t"
  [ "$(fm_backend_agent_state ssh "$t")" = missing ] || fail "live: killed window should be missing"
  ( fm_backend_ssh_env; tmux() { fm_backend_ssh_run "$@"; }; tmux kill-session -t "$ses" 2>/dev/null ) || true
  unset FM_SSH_CONFIG
  pass "live smoke: spawn/send/capture/agent-state/kill against the real remote $FM_SSH_LIVE_HOST"
}

test_ssh_config_get
test_ssh_host_required
test_ssh_shquote
test_ssh_capture_dispatch_and_quoting
test_ssh_send_text_quoting_boundaries
test_ssh_kill_best_effort
test_ssh_agent_state_alive_dead_missing
test_ssh_reverse_writeback_builders
test_ssh_registration
test_ssh_live_smoke
