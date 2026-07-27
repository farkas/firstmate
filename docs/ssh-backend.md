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
| `local_host` | For signaling | - | This machine's hostname as the REMOTE reaches it (its tailnet name), for reverse-ssh state signaling. |
| `local_ssh_opts` | No | (none) | Extra ssh options the remote uses writing back. |

A non-interactive ssh session gets a minimal `PATH` (on macOS, `/usr/bin:/bin:/usr/sbin:/sbin`).
A Homebrew tmux is not on that PATH, so set `remote_tmux` to the full path, e.g. `/opt/homebrew/bin/tmux`.
Recommended `ssh_opts`: `-o BatchMode=yes -o ConnectTimeout=10`.

Example:

```
host = studio.tailnet.ts.net
remote_tmux = /opt/homebrew/bin/tmux
remote_session = firstmate
ssh_opts = -o BatchMode=yes -o ConnectTimeout=10
local_host = laptop.tailnet.ts.net
```

## State signaling (reverse-ssh write-back)

A remote worker's `state/<id>.status` appends and `state/<id>.turn-ended` touch must reach the LOCAL first mate's watcher, which reads local files.
Three options were considered:

1. Reverse-ssh write-back: the remote runs one `ssh <local_host> ...` that appends/touches directly into this home's `state/` over the tailnet.
2. The first mate reads remote state over ssh during polling.
3. A shared filesystem (sshfs / Taildrive).

Reverse-ssh write-back (1) is the chosen mechanism because it is the simplest that needs no new daemon, no shared filesystem, and - crucially - NO watcher change: the write lands in the same local `state/<id>.status` / `state/<id>.turn-ended` files a local crewmate writes, so the watcher wakes exactly as it already does.
Option (2) would require teaching the watcher to read remote state, and option (3) adds a mount to maintain.

[`bin/backends/ssh.sh`](../bin/backends/ssh.sh) builds the exact reverse-ssh commands (`fm_backend_ssh_reverse_status_cmd`, `fm_backend_ssh_reverse_touch_cmd`) so a crewmate brief and turn-end hook can embed them; the remote runs them.
The status append is `ssh <local_host> "cat >> <local state/<id>.status>"` fed the worker's status line on stdin; the turn-end touch is `ssh <local_host> "touch <local state/<id>.turn-ended>"`.
Both paths are shell-quoted, so a path with spaces or quotes lands as one exact file with no injection.

Graceful degradation: even without reverse-ssh write-back, the watcher's own supervision polling already reaches the remote over the forward ssh channel (`fm_backend_capture`, `fm_backend_agent_state`), so the captain is not blind - only less prompt, and without the worker's structured status lines.

## Provisioning and auth (captain, one-time)

Some steps require interactive login or a security-sensitive grant on the captain's machines; the first mate cannot do them unattended and documents them here.

On the REMOTE host:

1. Install tmux (`brew install tmux`) and note its path (`command -v tmux`, e.g. `/opt/homebrew/bin/tmux`).
2. For a real agent (not just the plumbing): install the agent CLI (a SECOND Claude account, or Codex/Grok) and interactively authenticate it, and install [treehouse](https://github.com/kunchenguid/treehouse) for worktrees. This login cannot be automated.
3. Confirm forward ssh works: `ssh <host> hostname`.

On the LOCAL machine (for reverse-ssh state signaling):

4. Enable Remote Login (System Settings > General > Sharing) so the remote can reach this machine's sshd over the tailnet.
5. Authorize the remote's SSH key in this machine's `~/.ssh/authorized_keys` (a persistent grant - a captain decision, not something the first mate sets up unattended).
6. Set `local_host` in `config/ssh-backend` to this machine's tailnet name and verify: from the remote, `ssh <local_host> hostname`.

Targeting a Qwen or other open-source model: no backend code is involved - point a harness that supports a custom provider (OpenCode or Kimi) at a Qwen endpoint via that harness's own provider config, then run it on the remote like any other agent. Codex and Grok are already verified crewmate harnesses; the ssh backend simply runs the chosen harness on the second machine.

## Remote spawn integration (boundary)

`fm-spawn.sh` acquires a LOCAL git worktree (via `treehouse get`, polling the pane's cwd) and installs the per-harness turn-end hook into that local worktree.
A remote task's worktree is on the remote machine, so those steps do not hold, and wiring `fm-spawn.sh --backend ssh` would require reworking fm-spawn's worktree and hook handling - out of scope for this targeted backend.

Until that integration lands, the ssh adapter owns:

- Supervision of a remote endpoint recorded in a task's `state/<id>.meta` with `backend=ssh` and `window=<remote session:window>`: capture, send (keys and verified text submit), liveness (`fm_backend_agent_state`), and kill all dispatch over ssh with no change to `fm-peek.sh`, `fm-send.sh`, `fm-watch.sh`, or `fm-teardown.sh`.
- The `fm_backend_ssh_container_ensure` / `fm_backend_ssh_create_task` primitives that create and drive a remote endpoint, exercised directly by the plumbing test.
- The reverse-ssh state-signaling command builders.

## Verification

Verified live against a real remote (macOS arm64, tmux 3.7b) over Tailscale:

- Forward plumbing end to end: `container_ensure`, `create_task` (+ duplicate refusal), `target_exists`, `send_text_line` + `capture` with spaces/quoting preserved, `send_literal` + `send_key Enter`, the full composer + verify-and-retry submit core, `agent_state` (a bare shell classifies `dead`), and `kill` (a readable remote session then classifies the window `missing`).
- Reverse connectivity: the remote reaches the local machine's sshd over the tailnet (pending only the key grant in step 5 above).
- Reverse write-back receipt: the status append and turn-end touch land byte-for-byte in the exact local `state/` files the watcher reads.

[`tests/fm-backend-ssh.test.sh`](../tests/fm-backend-ssh.test.sh) runs the unit/conformance layer with a fake ssh in CI, and an opt-in live smoke against a real remote when `FM_SSH_LIVE_HOST` is set.

## Maintaining this file

Keep this file to the ssh backend's current behavior, config, signaling, and provisioning.
Point to [`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) for shared selection/metadata semantics and to the script headers for exact mechanics, rather than restating them here.
