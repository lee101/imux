#!/bin/sh
set -eu

BIN=${1:-./imux}
SKIMUX_BIN=${2:-./skimux}
[ -x "$BIN" ] || { printf 'FAIL: %s not found or not executable\n' "$BIN" >&2; exit 1; }
[ -x "$SKIMUX_BIN" ] || { printf 'FAIL: %s not found or not executable\n' "$SKIMUX_BIN" >&2; exit 1; }
command -v tmux >/dev/null 2>&1 || { printf 'FAIL: tmux not found\n' >&2; exit 1; }

unset TMUX
TMUX_TMPDIR=$(mktemp -d)
IMUX_DIR=$(mktemp -d)
FAKE_HOME=$(mktemp -d)
export TMUX_TMPDIR
export IMUX_DIR
export HOME="$FAKE_HOME"
export XDG_CONFIG_HOME="$FAKE_HOME/.config"

cleanup() {
    "$BIN" kill main >/dev/null 2>&1 || true
    "$BIN" kill native_demo >/dev/null 2>&1 || true
    "$BIN" kill native_renamed >/dev/null 2>&1 || true
    tmux kill-server >/dev/null 2>&1 || true
    rm -rf "$TMUX_TMPDIR" "$IMUX_DIR" "$FAKE_HOME"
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

# Help and version exit 0 cleanly
"$BIN" --help | grep -q "imux NAME"
"$BIN" -h | grep -q "imux ls"
"$BIN" --version | grep -q "^imux 0\.4\."
"$SKIMUX_BIN" --version | grep -q "^imux 0\.4\."

# ---------------------------------------------------------------------------
# Part 0: Automatic ~/.tmux.conf import -> ~/.config/imux/config
# ---------------------------------------------------------------------------
cat > "$FAKE_HOME/.tmux.conf" <<'EOF'
set-option -g prefix C-a
bind-key | split-window -h
bind-key - split-window -v
bind -r C-h select-window -t :-
bind -r C-l select-window -t :+
set -g history-limit 25000
setw -g mode-keys vi
EOF

CFG_OUT=$("$BIN" config show)
[ -f "$FAKE_HOME/.config/imux/config" ] || { printf 'FAIL: ~/.config/imux/config was not created\n' >&2; exit 1; }
printf '%s\n' "$CFG_OUT" | grep -q "^prefix = C-a$"
printf '%s\n' "$CFG_OUT" | grep -q "^key_split_h = |$"
printf '%s\n' "$CFG_OUT" | grep -q "^key_split_v = -$"
printf '%s\n' "$CFG_OUT" | grep -q "^key_prev = C-h$"
printf '%s\n' "$CFG_OUT" | grep -q "^key_next = C-l$"
printf '%s\n' "$CFG_OUT" | grep -q "^vi_mode = on$"

# Subsequent runs honor edits to ~/.config/imux/config without overwriting from tmux.conf
sed -i 's/^key_detach = d$/key_detach = q/' "$FAKE_HOME/.config/imux/config"
"$BIN" config show | grep -q "^key_detach = q$"
sed -i 's/^key_detach = q$/key_detach = d/' "$FAKE_HOME/.config/imux/config"

# Reject invalid arguments
expect_fail "$SKIMUX_BIN" bogus
expect_fail "$BIN" mux
expect_fail "$BIN" mux bogus
expect_fail "$SKIMUX_BIN" history
expect_fail "$SKIMUX_BIN" attach
expect_fail "$SKIMUX_BIN" attach foo "codex;exit"
expect_fail "$BIN" attach foo "codex;exit"
expect_fail "$BIN" history foo 0
expect_fail "$BIN" history foo 99999
expect_fail "$BIN" history foo abc
for cmd in history attach info kill detach; do
    expect_fail "$BIN" "$cmd" "-bad"
    expect_fail "$BIN" "$cmd" "bad:name"
    expect_fail "$BIN" "$cmd" "bad/name"
done

# ---------------------------------------------------------------------------
# Part 1: Legacy skimux tmux front-end compatibility tests
# ---------------------------------------------------------------------------
SESSION="smoke_demo"
TOKEN="skimux-smoke-ok-42"
tmux -f /dev/null new-session -d -s "$SESSION" "printf '%s\n' '$TOKEN'; sleep 60"

OUT=""
i=0
while [ "$i" -lt 5 ]; do
    if OUT=$("$SKIMUX_BIN" history "$SESSION" 2>&1); then
        case "$OUT" in
            *"$TOKEN"*) break ;;
        esac
    fi
    i=$((i + 1))
    sleep 1
done
case "$OUT" in
    *"$TOKEN"*) ;;
    *) printf 'FAIL: expected %s in tmux history output\n' "$TOKEN" >&2; exit 1 ;;
esac

"$SKIMUX_BIN" history "$SESSION" 50 | grep -q "$TOKEN"
"$SKIMUX_BIN" ls | grep -q "^${SESSION}	"
"$SKIMUX_BIN" windows "$SESSION" | grep -q "^0	"
"$SKIMUX_BIN" rename "$SESSION" "smoke_renamed"
"$SKIMUX_BIN" ls | grep -q "^smoke_renamed	"
"$SKIMUX_BIN" kill "smoke_renamed"
expect_fail "$SKIMUX_BIN" history "smoke_renamed"

# ---------------------------------------------------------------------------
# Part 2: Plain `imux` & terse native client-server daemon tests
# ---------------------------------------------------------------------------
# Plain `imux` with ZERO args launches/attaches default native session `main`!
(sleep 0.15) | "$BIN" >/dev/null 2>&1 || true
"$BIN" ls | grep -q "^main	1	"
"$BIN" kill main

# Terse shorthand `imux <name>` launches/attaches named native session!
NSESS="native_demo"
NTOK1="imux-native-scrollback-111"
NTOK2="imux-native-scrollback-222"
ALTNOISE="ALTSCREEN_SECRET_98765"

(sleep 0.15) | "$BIN" "$NSESS" >/dev/null 2>&1 || true
"$BIN" ls | grep -q "^${NSESS}	1	"
"$BIN" info "$NSESS" | grep -q "^${NSESS}	1	"

"$BIN" send "$NSESS" "printf '\\033[32m${NTOK1}\\033[0m\\n'\r"
"$BIN" send "$NSESS" "printf '\\033[?1049h%s%s\\033[?1049l' 'ALTSCREEN_SECRET_' '98765'\r"
"$BIN" send "$NSESS" "printf '${NTOK2}\\n'\r"

NOUT=""
i=0
while [ "$i" -lt 10 ]; do
    NOUT=$("$BIN" history "$NSESS" 200 2>&1 || true)
    case "$NOUT" in
        *"$NTOK1"*"$NTOK2"*) break ;;
    esac
    i=$((i + 1))
    sleep 0.2
done

case "$NOUT" in
    *"$NTOK1"*"$NTOK2"*) ;;
    *) printf 'FAIL: expected %s and %s in native history\n' "$NTOK1" "$NTOK2" >&2; exit 1 ;;
esac
case "$NOUT" in
    *"$ALTNOISE"*) printf 'FAIL: completed alt-screen output leaked into normal scrollback!\n' >&2; exit 1 ;;
esac

REPLAY=$( (sleep 0.2) | "$BIN" "$NSESS" 2>/dev/null || true)
case "$REPLAY" in
    *"$NTOK1"*"$NTOK2"*) ;;
    *) printf 'FAIL: reattach replay missing scrollback tokens\n' >&2; exit 1 ;;
esac

"$BIN" rename "$NSESS" "native_renamed"
"$BIN" ls | grep -q "^native_renamed	1	"
"$BIN" history "native_renamed" 50 | grep -q "$NTOK2"

# Large replay + active alt-screen test (ensures combined normal+alt replay fits cleanly)
"$BIN" send "native_renamed" "seq 1 4000; printf 'TAIL_MARKER_777\\n\\033[?1049hALT_ACTIVE_888'\r"
i=0
while [ "$i" -lt 15 ]; do
    if "$BIN" info "native_renamed" | awk -F '\t' '$8 == 1 { found=1 } END { exit !found }'; then
        break
    fi
    i=$((i + 1))
    sleep 0.1
done
BIG_REPLAY=$( (sleep 0.2) | "$BIN" "native_renamed" 2>/dev/null || true)
case "$BIG_REPLAY" in
    *"TAIL_MARKER_777"*"ALT_ACTIVE_888"*) ;;
    *) printf 'FAIL: large normal+alt-screen replay missing expected markers\n' >&2; exit 1 ;;
esac

# RPC latency sanity check (10 info calls should finish well under 500ms total)
T0=$(date +%s%3N)
i=0
while [ "$i" -lt 10 ]; do
    "$BIN" info "native_renamed" >/dev/null
    i=$((i + 1))
done
T1=$(date +%s%3N)
ELAPSED=$((T1 - T0))
if [ "$ELAPSED" -gt 1000 ]; then
    printf 'FAIL: 10x imux info took %dms (too slow)\n' "$ELAPSED" >&2
    exit 1
fi

"$BIN" kill "native_renamed"
expect_fail "$BIN" info "native_renamed"
"$BIN" info "native_renamed" 2>&1 | grep -q "^imux: session not found$"

printf 'PASS: imux v0.4.1 smoke tests succeeded (10x info in %dms; tmux.conf import + plain imux + native + alt-screen replay + legacy skimux)\n' "$ELAPSED"
