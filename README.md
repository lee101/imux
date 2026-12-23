# imux (formerly skimux)

An open-source, ultra-lightweight Zig terminal multiplexer & client-server PTY
daemon built for SSH coding sessions, mobile terminals, and browser `xterm.js`
clients.

Type plain `imux` and drop straight into a persistent terminal session — just
like `tmux`, but with **native local scrollback** and automatic `~/.tmux.conf`
keybinding import.

## Why `imux` instead of `tmux`?

- **Zero-verbosity UX**: Just run `imux` (attaches/creates `main`) or
  `imux work` (or `imux work codex`). No subcommand boilerplate needed.
- **Native local scrollback in `xterm.js` & desktop terminals**: Raw PTY
  pass-through without outer screen takeover or forced mouse mode — touch
  momentum scrolling, edge scrubbing, text reflow, and local search run at
  60/120fps with 0ms network latency.
- **Alt-screen-aware 1 MiB+ server scrollback ring**: Separates normal-screen
  output from ephemeral full-screen TUIs (`vim`, `htop`, `less`). Reconnecting
  replays clean normal scrollback (trimmed to a newline boundary), plus the live
  alt-screen if a TUI is currently active.
- **Auto-imports `~/.tmux.conf`**: On first run, reads your `~/.tmux.conf`
  (prefix, splits, window/pane keys, history limit, vi mode) and writes
  `~/.config/imux/config` so your muscle memory works immediately.
- **Zero dependencies**: Single ~240 KiB static Linux binary (x86-64 & ARM64).
  Works even on minimal containers without `tmux` installed.
- **Legacy `skimux` compatibility**: Invoking via the `skimux` alias preserves
  classic tmux front-end subcommands while supporting `skimux mux ...`.

## Quick start

```sh
imux                       # create or reattach default session ("main")
imux work                  # create or reattach named session "work"
imux work codex            # create/reattach "work" launching codex (or claude/agy/op/di/pi)
imux new                   # create a fresh auto-numbered session
imux ls                    # list live native sessions (TSV)
imux history work [LINES]  # ANSI-stripped scrollback snapshot (add --ansi for raw)
imux info work             # live telemetry (scrollback bytes, fg cmd, cwd, alt-screen, pid)
imux rename work work-v2   # atomically rename a live session
imux send work 'git st\r'  # inject input into a running session
imux detach [work]         # detach attached clients without killing
imux kill work-v2          # terminate session and clean up socket
imux config [show|init]    # inspect or regenerate ~/.config/imux/config from ~/.tmux.conf
```

Inside an attached session, press your configured prefix (imported from
`~/.tmux.conf`, e.g. `Ctrl-a` or `Ctrl-b`, plus fallback `Ctrl-\`) followed by
`d` to detach without killing the process, or `<prefix> r` to reload config.

## Build and test

Requires Zig 0.16.0.

```sh
./build.sh                            # static Linux x86-64 (emits imux + skimux)
./build.sh aarch64-linux-musl imux-arm64
./smoke.sh                            # tests tmux.conf import, plain imux, native daemon & legacy skimux
```

MIT licensed.
