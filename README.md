# skimux

A tiny Zig front end for tmux on SSH hosts. Start a coding agent, detach
and come back from a phone or laptop. Take a plain-text snapshot for local
scrolling without putting the live pane into copy mode.

## Build and use

Requires Zig 0.16.0 to build and tmux on the target (tested with 3.4).

```sh
./build.sh                     # static Linux x86-64
./smoke.sh                     # isolated local tmux server
./build.sh aarch64-linux-musl  # optional: overwrites skimux for ARM64
```

Install the matching binary on the host in the noninteractive SSH PATH
(e.g. `install -m 755 skimux /usr/local/bin/skimux` as an administrator).

```sh
ssh -t box skimux attach work codex
# Ctrl-b d to detach
ssh box skimux history work | less
ssh -t box skimux attach work
```

Omit the agent for a shell. The optional command (codex, agy, op or di)
must be installed on the host. It runs only on creation. If it exits,
normal tmux pane lifetime applies. For custom commands or flags, start a
shell and run them there. Session names are 1-128 ASCII letters, digits,
underscores or hyphens, with no leading hyphen. Attach enables mouse and
clipboard integration; only attach to trusted environments.

## Browser bridge

Use an authenticated PTY for attach. On explicit user request, open a
second non-PTY channel over the same SSH connection for history. Render
stdout as text, never as HTML or terminal input. Capture targets the named
session's active pane, up to 1,000 prior lines plus the visible screen.
It is a point-in-time view, not a lossless log of alternate-screen apps.
Keep the live stream running underneath and discard the snapshot on close.

The helper uses fixed-size arguments and replaces itself via execvp.
No extra daemon, database, agent SDK or output cache. tmux still owns
the PTYs and scrollback, so this does **not** reduce tmux's own memory.
A snapshot costs an extra SSH channel and burst of text but subsequent
scroll gestures need no network round trips. Compare bytes transferred,
time to first history page and scroll latency at realistic RTTs before
choosing snapshots over live mouse forwarding.

MIT licensed.
