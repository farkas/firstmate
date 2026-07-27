# ssh runtime backend (remote machine)

ssh is an experimental supervision backend that runs the reference tmux adapter's operations against a REMOTE host's tmux over `ssh`.
It lets the first mate spawn and supervise a crewmate on a second machine - a separate Claude account, or Codex/Grok/OpenCode/Kimi - in parallel with the local fleet.
[`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns shared selection and metadata semantics; this document owns the ssh backend's connection config, state signaling, verification, and provisioning steps.

The maintainer-verification record for this backend is [`docs/verification/runtime-backends.md`](verification/runtime-backends.md).

## What it is, and what it is not

It is a thin adapter, not a new backend.
Every remote operation reuses the exact tmux command sequences in [`bin/backends/tmux.sh`](../bin/backends/tmux.sh) and the shared composer/verify-and-retry submit core in [`bin/fm-tmux-lib.sh`](../bin/fm-tmux-lib.sh), executed against the remote's tmux through an ssh shim rather than reimplemented.
The shim (`fm_backend_ssh_via_tmux` in [`bin/backends/ssh.sh`](../bin/backends/ssh.sh)) runs a tmux-adapter function inside a subshell that defines a local `tmux` shell function; that function shadows the tmux binary for every call the tmux adapter makes and forwards it to `ssh <host> <remote-tmux> ...` with each argument shell-quoted, so argument boundaries survive ssh's remote-shell re-parsing.
The shim lives only inside the subshell, so it never affects a caller that also drives a local tmux.

ssh is registered as a KNOWN backend but is NOT spawn-capable through `fm-spawn.sh`, and it is never auto-detected: it must be selected explicitly.
See "Remote spawn integration" below for why full `fm-spawn.sh --backend ssh` is a deliberate boundary, and what the adapter does own today.

## Selection

ssh is explicit-only.
Select it with a local, gitignored `config/backend` file containing the single word `ssh`, or by exporting `FM_BACKEND=ssh`.
The connection details come from `config/ssh-backend` (below).
Like `config/backend`, `config/ssh-backend` is not inherited by secondmate homes; each home configures its own remote.

## config/ssh-backend

`config/ssh-backend` is LOCAL and gitignored.
It holds `key=value` lines (one per line, `#` comments allowed); [`bin/backends/ssh.sh`](../bin/backends/ssh.sh)'s header is the single owner of the exact field list.

| Key | Required | Default | Meaning |
| --- | --- | --- | --- |
| `host` | Yes | - | The ssh target: a hostname or an `ssh_config` alias, e.g. `studio.tailnet.ts.net`. |
| `remote_tmux` | No | `tmux` | Path to tmux ON THE REMOTE. |
| `ssh_opts` | No | (none) | Extra ssh options, word-split. |
| `remote_session` | No | `firstmate` | The remote tmux session name the first mate reuses. |
| `remote_state_dir` | No | `/tmp/firstmate-remote-state` | Absolute directory ON THE REMOTE where the remote worker writes its own `<id>.status` / `<id>.turn-ended` signals, which the master pulls. Do not use `~` (paths are single-quoted, so it is not expanded). |

A non-interactive ssh session gets a minimal `PATH` (on macOS, `/usr/bin:/bin:/usr/sbin:/sbin`).
A Homebrew tmux is not on that PATH, so set `remote_tmux` to the full path, e.g. `/opt/homebrew/bin/tmux`.
Recommended `ssh_opts`: `-o BatchMode=yes -o ConnectTimeout=10`.
There is no `local_host` or any other field describing this machine: the remote never needs to reach the master.

Example:

```
host = studio.tailnet.ts.net
remote_tmux = /opt/homebrew/bin/tmux
remote_session = firstmate
remote_state_dir = /tmp/firstmate-remote-state
ssh_opts = -o BatchMode=yes -o ConnectTimeout=10
```

## State signaling (master-pull)

A remote worker's `state/<id>.status` appends and `state/<id>.turn-ended` touch must reach the LOCAL first mate's watcher, which reads local files.

The trust direction is **master -> slave only**: the remote (slave) has no write access to this machine (master) and never opens a connection to it.
Every ssh connection is initiated by the local first mate, outbound to the remote, and it only reads.

The mechanism:

- The remote worker writes its own signals to files LOCAL to the remote, under `remote_state_dir`: it appends its status line to `<remote_state_dir>/<id>.status` and advances a monotonic counter in `<remote_state_dir>/<id>.turn-ended`. No ssh is involved on the remote's side. [`bin/backends/ssh.sh`](../bin/backends/ssh.sh) builds the exact remote-local commands (`fm_backend_ssh_remote_status_cmd`, `fm_backend_ssh_remote_turnend_cmd`) for a remote worker's brief and turn-end hook to embed.
- A master-side poller, [`bin/fm-ssh-pull.sh`](../bin/fm-ssh-pull.sh) (which calls `fm_backend_ssh_pull_state`), SSHes OUT to the remote in one connection, reads those two files, and reflects them into this home's local `state/<id>.status` / `state/<id>.turn-ended`. It appends only status lines not yet propagated (tracked by a local sidecar) so no line duplicates, and touches the local `.turn-ended` only when the remote counter advances. The local writes are byte-identical to a local crewmate's own, so the watcher wakes with NO watcher change.

Wiring the poller needs no watcher change: `fm-ssh-pull.sh <id>` is a drop-in custom check, so the first mate copies it to `state/<id>.check.sh` and binds it with [`bin/fm-check-register.sh`](../bin/fm-check-register.sh); the watcher then runs it on its slow-poll cadence, and the wake arrives through the ordinary local status-change path.
Because the master polls rather than the remote pushing, signal latency is bounded by that poll cadence.

The master treats the remote file contents purely as data (it only `cat`s them and appends the bytes locally; it never evaluates them), and every remote path is shell-quoted, so a `remote_state_dir` with spaces or quotes and a status line with shell metacharacters both land as one exact file with no injection.

Graceful degradation: even before the poller is wired, the watcher's own supervision polling already reaches the remote over the same outbound ssh channel (`fm_backend_capture`, `fm_backend_agent_state`), so the captain is not blind - only less prompt, and without the worker's structured status lines.

## Provisioning and auth (captain, one-time)

Some steps require interactive login or a security-sensitive grant on the captain's machines; the first mate cannot do them unattended and documents them here.

All provisioning is on the REMOTE host; the master needs no inbound setup at all, because the remote never connects to it.

1. Install tmux (`brew install tmux`) and note its path (`command -v tmux`, e.g. `/opt/homebrew/bin/tmux`).
2. For a real agent (not just the plumbing): install the agent CLI (a SECOND Claude account, or Codex/Grok) and interactively authenticate it, and install [treehouse](https://github.com/kunchenguid/treehouse) for worktrees. This login cannot be automated.
3. Confirm forward ssh works: `ssh <host> hostname`.
4. Optionally pre-create `remote_state_dir` (the master's poller also creates it, and the remote-write commands `mkdir -p` it on first use), and confirm the remote user can write there.

Because signaling is master-pull, this machine (the master) does NOT enable Remote Login, does NOT authorize any remote key in its `~/.ssh/authorized_keys`, and exposes no inbound path: the remote has no write access to the master and never initiates a connection to it.

Targeting a Qwen or other open-source model: no backend code is involved - point a harness that supports a custom provider (OpenCode or Kimi) at a Qwen endpoint via that harness's own provider config, then run it on the remote like any other agent. Codex and Grok are already verified crewmate harnesses; the ssh backend simply runs the chosen harness on the second machine.

## Remote spawn integration (boundary)

`fm-spawn.sh` acquires a LOCAL git worktree (via `treehouse get`, polling the pane's cwd) and installs the per-harness turn-end hook into that local worktree.
A remote task's worktree is on the remote machine, so those steps do not hold, and wiring `fm-spawn.sh --backend ssh` would require reworking fm-spawn's worktree and hook handling - out of scope for this targeted backend.

Until that integration lands, the ssh adapter owns:

- Supervision of a remote endpoint recorded in a task's `state/<id>.meta` with `backend=ssh` and `window=<remote session:window>`: capture, send (keys and verified text submit), liveness (`fm_backend_agent_state`), and kill all dispatch over ssh with no change to `fm-peek.sh`, `fm-send.sh`, `fm-watch.sh`, or `fm-teardown.sh`.
- The `fm_backend_ssh_container_ensure` / `fm_backend_ssh_create_task` primitives that create and drive a remote endpoint, exercised directly by the plumbing test.
- The master-pull state-signaling helpers: the remote-local write-command builders and the outbound `fm_backend_ssh_pull_state` poller ([`bin/fm-ssh-pull.sh`](../bin/fm-ssh-pull.sh)).

## Verification

Verified live against a real remote (macOS arm64, tmux 3.7b) over Tailscale:

- Forward plumbing end to end: `container_ensure`, `create_task` (+ duplicate refusal), `target_exists`, `send_text_line` + `capture` with spaces/quoting preserved, `send_literal` + `send_key Enter`, the full composer + verify-and-retry submit core, `agent_state` (a bare shell classifies `dead`), and `kill` (a readable remote session then classifies the window `missing`).
- Master-pull state signaling: the remote worker's own status/turn-end files, written locally on the remote, are read by one outbound ssh and reflected byte-for-byte into the exact local `state/` files the watcher reads, with zero connections initiated by the remote.

[`tests/fm-backend-ssh.test.sh`](../tests/fm-backend-ssh.test.sh) runs the unit/conformance layer with a fake ssh in CI, and an opt-in live smoke against a real remote when `FM_SSH_LIVE_HOST` is set.

## Maintaining this file

Keep this file to the ssh backend's current behavior, config, signaling, and provisioning.
Point to [`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) for shared selection/metadata semantics and to the script headers for exact mechanics, rather than restating them here.
