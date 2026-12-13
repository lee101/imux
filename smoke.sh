#!/bin/sh
set -eu

BIN=${1:-./skimux}
[ -x "$BIN" ] || { printf 'FAIL: %s not found or not executable\n' "$BIN" >&2; exit 1; }
command -v tmux >/dev/null 2>&1 || { printf 'FAIL: tmux not found\n' >&2; exit 1; }

unset TMUX
TMUX_TMPDIR=$(mktemp -d)
export TMUX_TMPDIR

cleanup() {
    tmux kill-server >/dev/null 2>&1 || true
    rm -rf "$TMUX_TMPDIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

expect_fail() {
    if "$@" >/dev/null 2>&1; then
        printf 'FAIL: expected non-zero exit for: %s\n' "$*" >&2
        exit 1
    fi
}

# Reject missing or unknown arguments
expect_fail "$BIN"
expect_fail "$BIN" bogus
expect_fail "$BIN" history
expect_fail "$BIN" attach
expect_fail "$BIN" attach foo "codex;exit"

# Reject invalid session names for both subcommands
for cmd in history attach; do
    expect_fail "$BIN" "$cmd" ""
    expect_fail "$BIN" "$cmd" "-bad"
    expect_fail "$BIN" "$cmd" "bad:name"
    expect_fail "$BIN" "$cmd" "bad.name"
    expect_fail "$BIN" "$cmd" "bad name"
    expect_fail "$BIN" "$cmd" "bad/name"
done

# Start a live detached session in the isolated tmux server
SESSION="smoke_demo"
TOKEN="skimux-smoke-ok-42"
tmux -f /dev/null new-session -d -s "$SESSION" "printf '%s\n' '$TOKEN'; sleep 60"

# Poll briefly for pane output, then verify history captures it
OUT=""
i=0
while [ "$i" -lt 5 ]; do
    if OUT=$("$BIN" history "$SESSION" 2>&1); then
        case "$OUT" in
            *"$TOKEN"*) break ;;
        esac
    fi
    i=$((i + 1))
    sleep 1
done

case "$OUT" in
    *"$TOKEN"*) ;;
    *)
        printf 'FAIL: expected %s in history output, got:\n%s\n' "$TOKEN" "$OUT" >&2
        exit 1
        ;;
esac

# Exact session matching (=NAME): prefix and nonexistent names must fail
expect_fail "$BIN" history "smoke_"
expect_fail "$BIN" history "nonexistent_session"

printf 'PASS: smoke tests succeeded\n'
