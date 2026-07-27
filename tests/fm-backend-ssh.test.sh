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
#      that agent-state classification, config parsing, and the outbound
#      master-pull state signaling behave.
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

# --- master-pull state signaling (outbound only; docs/ssh-backend.md) --------
#
# The remote worker writes its OWN status/turn-end signals to files LOCAL to the
# remote; the master polls OUTBOUND over ssh, reads them, and reflects them into
# this home's local state files. The remote never connects back. These tests use
# a fake local `ssh` that logs its argv and evals the remote command against
# "remote" files (real local temp files), which is the ONLY connection in the
# flow and is always outbound to the configured host.

# make_pull_fakebin: a PATH dir whose fake `ssh` logs argv then evals the remote
# command it was asked to run (the master's read against the remote files).
make_pull_fakebin() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/ssh" <<'SH'
#!/usr/bin/env bash
set -u
{ printf 'ssh'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "${FM_SSH_LOG:?}"
eval "${!#}"
SH
  chmod +x "$fb/ssh"
  printf '%s\n' "$fb"
}

test_ssh_master_pull_state() {
  local dir fb remotedir localstate cfg sshlog id
  dir="$TMP_ROOT/pull"; mkdir -p "$dir"
  remotedir="$dir/remote-state"; mkdir -p "$remotedir"   # stands in for the REMOTE fs
  localstate="$dir/local-state"; mkdir -p "$localstate"  # this home's state/
  fb=$(make_pull_fakebin "$dir")
  cfg="$dir/cfg"; write_ssh_config "$cfg" "host=studio.ts.net" "remote_state_dir=$remotedir"
  FM_SSH_CONFIG="$cfg" fm_backend_source ssh
  sshlog="$dir/ssh.log"; : > "$sshlog"
  id="task-a"

  # The remote worker wrote its OWN local signals (no ssh involved on its side).
  printf 'working: remote crewmate up\n' > "$remotedir/$id.status"
  printf '1\n' > "$remotedir/$id.turn-ended"

  # Pull 1: master reads outbound and reflects into local state/.
  PATH="$fb:$PATH" FM_SSH_CONFIG="$cfg" FM_SSH_LOG="$sshlog" \
    fm_backend_ssh_pull_state "$id" "$localstate" || fail "pull 1 failed"
  [ "$(cat "$localstate/$id.status")" = "working: remote crewmate up" ] \
    || fail "pull 1 did not reflect the remote status line: '$(cat "$localstate/$id.status")'"
  [ -f "$localstate/$id.turn-ended" ] || fail "pull 1 did not touch local turn-ended"
  # Every connection was OUTBOUND to the configured host; there is no reverse channel.
  assert_contains "$(cat "$sshlog")" $'\x1f''studio.ts.net' "pull did not ssh out to the configured host"

  # Pull 2 (no remote change): idempotent - no duplicate status line, and a
  # deleted local turn-ended is NOT recreated because the counter is unchanged.
  rm -f "$localstate/$id.turn-ended"
  PATH="$fb:$PATH" FM_SSH_CONFIG="$cfg" FM_SSH_LOG="$sshlog" \
    fm_backend_ssh_pull_state "$id" "$localstate" || fail "pull 2 failed"
  [ "$(cat "$localstate/$id.status")" = "working: remote crewmate up" ] \
    || fail "pull 2 duplicated the status line"
  [ ! -f "$localstate/$id.turn-ended" ] \
    || fail "pull 2 re-touched turn-ended though the remote counter was unchanged"

  # Remote worker appends a new line and ends another turn (counter advances).
  printf 'done: PR https://example/pr/1\n' >> "$remotedir/$id.status"
  printf '2\n' > "$remotedir/$id.turn-ended"
  PATH="$fb:$PATH" FM_SSH_CONFIG="$cfg" FM_SSH_LOG="$sshlog" \
    fm_backend_ssh_pull_state "$id" "$localstate" || fail "pull 3 failed"
  [ "$(cat "$localstate/$id.status")" = $'working: remote crewmate up\ndone: PR https://example/pr/1' ] \
    || fail "pull 3 did not append exactly the one new status line: '$(cat "$localstate/$id.status")'"
  [ -f "$localstate/$id.turn-ended" ] \
    || fail "pull 3 did not re-touch turn-ended after the counter advanced"

  pass "fm_backend_ssh_pull_state: outbound-only master-pull reflects remote status/turn-end into local state (no dupes, idempotent)"
}

test_ssh_master_pull_quoting_safety() {
  local dir fb remotedir localstate cfg sshlog id tricky_line
  dir="$TMP_ROOT/pull-quote"; mkdir -p "$dir"
  # A remote_state_dir path with a space AND a single quote - the shim must quote it.
  remotedir="$dir/it's remote"; mkdir -p "$remotedir"
  localstate="$dir/local"; mkdir -p "$localstate"
  fb=$(make_pull_fakebin "$dir")
  cfg="$dir/cfg"; write_ssh_config "$cfg" "host=h" "remote_state_dir=$remotedir"
  FM_SSH_CONFIG="$cfg" fm_backend_source ssh
  sshlog="$dir/ssh.log"; : > "$sshlog"
  id="task-b"
  # A status line with a single quote and shell metacharacters. The pull only
  # cats the file and appends the bytes, so it must land verbatim - never
  # expanded or executed.
  # The literal $HOME / `id` / quote are deliberate: they must land verbatim.
  # shellcheck disable=SC2016
  tricky_line='blocked: $HOME `id` stays literal - it'\''s fine'
  printf '%s\n' "$tricky_line" > "$remotedir/$id.status"
  printf '1\n' > "$remotedir/$id.turn-ended"
  PATH="$fb:$PATH" FM_SSH_CONFIG="$cfg" FM_SSH_LOG="$sshlog" \
    fm_backend_ssh_pull_state "$id" "$localstate" || fail "quoting pull failed"
  [ "$(cat "$localstate/$id.status")" = "$tricky_line" ] \
    || fail "master-pull did not land a quoted/metachar status line byte-for-byte: '$(cat "$localstate/$id.status")'"
  [ -f "$localstate/$id.turn-ended" ] || fail "master-pull did not touch turn-ended for a quoted remote path"
  pass "fm_backend_ssh_pull_state: a remote path with space+quote and a metachar status line survive byte-for-byte"
}

test_ssh_remote_write_commands() {
  local dir cfg rd id scmd tcmd
  dir="$TMP_ROOT/remote-write"; mkdir -p "$dir"
  rd="$dir/rstate"    # NOT pre-created: the command must mkdir it (like a fresh remote).
  cfg="$dir/cfg"; write_ssh_config "$cfg" "host=h" "remote_state_dir=$rd"
  FM_SSH_CONFIG="$cfg" fm_backend_source ssh
  id="task-w"
  scmd=$(FM_SSH_CONFIG="$cfg" fm_backend_ssh_remote_status_cmd "$id")
  tcmd=$(FM_SSH_CONFIG="$cfg" fm_backend_ssh_remote_turnend_cmd "$id")
  # These run on the remote's OWN shell/fs; running them locally mirrors that
  # exactly. The status command is a stdin consumer: fed a line via a pipe, it
  # creates the dir and appends. Two appends accumulate.
  printf 'working: one\n' | bash -c "$scmd"
  printf 'done: two\n'    | bash -c "$scmd"
  [ "$(cat "$rd/$id.status")" = $'working: one\ndone: two' ] \
    || fail "remote status-write command did not append both lines: '$(cat "$rd/$id.status")'"
  # The turn-end command advances a monotonic, clock-independent counter each run.
  bash -c "$tcmd"; [ "$(cat "$rd/$id.turn-ended")" = 1 ] || fail "turn-end counter should start at 1"
  bash -c "$tcmd"; [ "$(cat "$rd/$id.turn-ended")" = 2 ] || fail "turn-end counter should advance to 2"
  pass "fm_backend_ssh_remote_*_cmd: remote-local status append + monotonic turn-end counter, no ssh"
}

test_ssh_no_reverse_channel() {
  FM_SSH_CONFIG=/dev/null fm_backend_source ssh
  # The reverse-ssh write-back builders are GONE: the slave must never connect to
  # the master.
  ! declare -F fm_backend_ssh_reverse_status_cmd >/dev/null 2>&1 \
    || fail "reverse-ssh status builder must be removed (slave must never connect to master)"
  ! declare -F fm_backend_ssh_reverse_touch_cmd >/dev/null 2>&1 \
    || fail "reverse-ssh touch builder must be removed"
  # The remote-write commands the remote worker embeds contain NO ssh: they run
  # on the remote's own filesystem.
  local scmd tcmd
  scmd=$(FM_SSH_CONFIG=/dev/null fm_backend_ssh_remote_status_cmd task-x)
  tcmd=$(FM_SSH_CONFIG=/dev/null fm_backend_ssh_remote_turnend_cmd task-x)
  case "$scmd" in *ssh*) fail "remote status-write command must not contain ssh: '$scmd'" ;; esac
  case "$tcmd" in *ssh*) fail "remote turn-end-write command must not contain ssh: '$tcmd'" ;; esac
  # And they target the configured per-task remote paths under remote_state_dir.
  assert_contains "$scmd" "task-x.status" "remote status-write command lost its per-task path"
  assert_contains "$tcmd" "task-x.turn-ended" "remote turn-end-write command lost its per-task path"
  pass "no reverse channel: reverse builders removed; remote-write commands are local-only (no ssh)"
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
    "remote_state_dir=/tmp/fm-ssh-selftest-state" \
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

  # Master-pull state signaling, end to end, with ZERO reverse connections: seed
  # the remote's OWN signal files by running the remote-write commands on the
  # remote over one OUTBOUND ssh (exactly what a remote worker runs locally),
  # then pull them home and verify the local state files.
  local localstate rscmd rtcmd
  localstate="$dir/live-state"; mkdir -p "$localstate"
  rscmd=$(fm_backend_ssh_remote_status_cmd fm-live1)
  fm_backend_ssh_pull_exec "printf 'working: live remote up\n' | $rscmd" \
    || fail "live: seed remote status"
  rtcmd=$(fm_backend_ssh_remote_turnend_cmd fm-live1)
  fm_backend_ssh_pull_exec "$rtcmd" || fail "live: seed remote turn-end"
  fm_backend_ssh_pull_state fm-live1 "$localstate" || fail "live: pull_state"
  [ "$(cat "$localstate/fm-live1.status" 2>/dev/null)" = "working: live remote up" ] \
    || fail "live: master-pull did not reflect the remote status line"
  [ -f "$localstate/fm-live1.turn-ended" ] || fail "live: master-pull did not reflect the remote turn-end"
  fm_backend_ssh_pull_exec "rm -rf /tmp/fm-ssh-selftest-state" || true

  ( fm_backend_ssh_env; tmux() { fm_backend_ssh_run "$@"; }; tmux kill-session -t "$ses" 2>/dev/null ) || true
  unset FM_SSH_CONFIG
  pass "live smoke: spawn/send/capture/agent-state/kill + outbound master-pull state signaling against the real remote $FM_SSH_LIVE_HOST"
}

test_ssh_config_get
test_ssh_host_required
test_ssh_shquote
test_ssh_capture_dispatch_and_quoting
test_ssh_send_text_quoting_boundaries
test_ssh_kill_best_effort
test_ssh_agent_state_alive_dead_missing
test_ssh_master_pull_state
test_ssh_master_pull_quoting_safety
test_ssh_remote_write_commands
test_ssh_no_reverse_channel
test_ssh_registration
test_ssh_live_smoke
