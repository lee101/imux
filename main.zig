const std = @import("std");
const mux = @import("mux.zig");
const Arg = [*:0]const u8;
extern "c" fn execvp(file: Arg, argv: [*:null]const ?Arg) c_int;
extern "c" fn write(fd: c_int, bytes: [*]const u8, len: usize) isize;

const VERSION = "imux 0.4.1 (native+tmux)\n";
const USAGE =
    \\usage:
    \\  imux                                           # attach/create default native session (main)
    \\  imux NAME [codex|agy|op|di|claude|pi]          # attach/create named native session
    \\  imux a | attach [NAME] [agent]                 # attach/create native session (default: main)
    \\  imux new [NAME] [agent]                        # create fresh native session
    \\  imux ls | list                                 # live native sessions (TSV)
    \\  imux history NAME [LINES] [--ansi]             # scrollback snapshot from daemon
    \\  imux info NAME                                 # detailed native session telemetry
    \\  imux rename OLD NEW                            # rename a native session
    \\  imux kill NAME                                 # stop a native session
    \\  imux detach [NAME]                             # detach clients without killing
    \\  imux send NAME TEXT                            # inject text into a native session
    \\  imux config [show|init [--force]]              # show or prepopulate ~/.config/imux/config from ~/.tmux.conf
    \\  imux tmux <attach|ls|history|windows|rename|kill> ...
    \\  imux --help | --version
    \\
;

const LS_FORMAT: Arg = "#{session_name}\t#{session_windows}\t#{session_attached}\t#{session_activity}\t#{pane_current_command}\t#{pane_current_path}";
const WINDOWS_FORMAT: Arg = "#{window_index}\t#{window_name}\t#{window_active}\t#{window_panes}\t#{pane_current_command}";

fn writeAll(fd: c_int, msg: []const u8) void {
    var off: usize = 0;
    while (off < msg.len) {
        const n = write(fd, msg.ptr + off, msg.len - off);
        if (n <= 0) break;
        off += @intCast(n);
    }
}

fn fail(msg: []const u8) u8 {
    writeAll(2, msg);
    return 2;
}

fn validSessionName(name: []const u8) bool {
    return mux.validSessionName(name);
}

fn isAllowedAgent(agent: []const u8) bool {
    for ([_][]const u8{ "codex", "agy", "op", "di", "claude", "pi" }) |allowed| {
        if (std.mem.eql(u8, agent, allowed)) return true;
    }
    return false;
}

fn parseHistoryLines(raw: []const u8) ?u32 {
    if (raw.len == 0 or raw.len > 5) return null;
    var val: u32 = 0;
    for (raw) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
        val = val * 10 + (ch - '0');
    }
    if (val < 1 or val > 20000) return null;
    return val;
}

fn exactTarget(buf: *[131]u8, name: []const u8) ?Arg {
    const target = std.fmt.bufPrintZ(buf, "={s}:", .{name}) catch return null;
    return target.ptr;
}

fn basename(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx| {
        return path[idx + 1 ..];
    }
    return path;
}

fn runTmuxFrontend(args: []const [*:0]const u8) u8 {
    // args[0] = subcommand (ls, attach, history, windows, kill, rename)
    if (args.len == 0) return fail(USAGE);
    const op = std.mem.span(args[0]);

    if (args.len == 1) {
        if (std.mem.eql(u8, op, "ls") or std.mem.eql(u8, op, "list")) {
            _ = execvp("tmux", &.{ "tmux", "list-sessions", "-F", LS_FORMAT, null });
            return fail("imux: cannot execute tmux\n");
        }
        return fail(USAGE);
    }

    if (args.len > 3) return fail(USAGE);
    const name = std.mem.span(args[1]);
    if (!validSessionName(name)) return fail(USAGE);

    if (std.mem.eql(u8, op, "history")) {
        var lines: u32 = 1000;
        if (args.len == 3) {
            lines = parseHistoryLines(std.mem.span(args[2])) orelse return fail(USAGE);
        }
        var target_buf: [131]u8 = undefined;
        const target = exactTarget(&target_buf, name) orelse return fail(USAGE);
        var start_buf: [16]u8 = undefined;
        const start = std.fmt.bufPrintZ(&start_buf, "-{d}", .{lines}) catch return fail(USAGE);
        _ = execvp("tmux", &.{ "tmux", "capture-pane", "-p", "-J", "-S", start.ptr, "-t", target, null });
    } else if (std.mem.eql(u8, op, "attach")) {
        const base = [_]?Arg{ "tmux", "new-session", "-A", "-s", args[1] };
        const settings = [_:null]?Arg{
            ";", "set-option", "-q", "mouse", "on",
            ";", "set-option", "-sq", "set-clipboard", "on",
            ";", "set-option", "-wq", "window-size", "latest",
            ";", "set-option", "-gwq", "window-size", "latest",
            ";", "set-option", "-q", "history-limit", "50000",
            ";", "set-option", "-sq", "focus-events", "on",
            ";", "set-option", "-sq", "escape-time", "10",
        };
        if (args.len == 3) {
            const agent = std.mem.span(args[2]);
            if (!isAllowedAgent(agent)) return fail(USAGE);
            const targs = base ++ [_]?Arg{args[2]} ++ settings;
            _ = execvp("tmux", &targs);
        } else {
            const targs = base ++ settings;
            _ = execvp("tmux", &targs);
        }
    } else if (std.mem.eql(u8, op, "windows") and args.len == 2) {
        var target_buf: [131]u8 = undefined;
        const target = exactTarget(&target_buf, name) orelse return fail(USAGE);
        _ = execvp("tmux", &.{ "tmux", "list-windows", "-t", target, "-F", WINDOWS_FORMAT, null });
    } else if (std.mem.eql(u8, op, "kill") and args.len == 2) {
        var target_buf: [131]u8 = undefined;
        const target = exactTarget(&target_buf, name) orelse return fail(USAGE);
        _ = execvp("tmux", &.{ "tmux", "kill-session", "-t", target, null });
    } else if (std.mem.eql(u8, op, "rename") and args.len == 3) {
        const new_name = std.mem.span(args[2]);
        if (!validSessionName(new_name)) return fail(USAGE);
        var target_buf: [131]u8 = undefined;
        const target = exactTarget(&target_buf, name) orelse return fail(USAGE);
        _ = execvp("tmux", &.{ "tmux", "rename-session", "-t", target, args[2], null });
    } else {
        return fail(USAGE);
    }

    return fail("imux: cannot execute tmux\n");
}

fn runNativeSubcommand(args: []const [*:0]const u8, allow_bare_session: bool) u8 {
    // args[0] = subcmd or session name
    if (args.len == 0) {
        return mux.cmdAttach("main", null);
    }
    const sub = std.mem.span(args[0]);

    if (std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "help")) {
        writeAll(1, USAGE);
        return 0;
    }
    if (std.mem.eql(u8, sub, "-V") or std.mem.eql(u8, sub, "--version") or std.mem.eql(u8, sub, "version")) {
        writeAll(1, VERSION);
        return 0;
    }
    if (std.mem.eql(u8, sub, "ls") or std.mem.eql(u8, sub, "list")) {
        if (args.len != 1) return fail(USAGE);
        return mux.cmdLs();
    }
    if (std.mem.eql(u8, sub, "config")) {
        if (args.len == 1) return mux.cmdConfig(false);
        const action = std.mem.span(args[1]);
        if (std.mem.eql(u8, action, "show")) return mux.cmdConfig(false);
        if (std.mem.eql(u8, action, "init")) {
            const force = (args.len >= 3 and std.mem.eql(u8, std.mem.span(args[2]), "--force"));
            return mux.cmdConfig(force);
        }
        return fail(USAGE);
    }
    if (std.mem.eql(u8, sub, "new")) {
        if (args.len == 1) {
            var auto_buf: [32]u8 = undefined;
            const auto_name = mux.nextAutoSessionName(&auto_buf);
            return mux.cmdAttach(auto_name, null);
        }
        const name = std.mem.span(args[1]);
        if (!validSessionName(name)) return fail(USAGE);
        if (args.len == 2) return mux.cmdAttach(name, null);
        if (args.len == 3) {
            const agent = std.mem.span(args[2]);
            if (!isAllowedAgent(agent)) return fail(USAGE);
            return mux.cmdAttach(name, agent);
        }
        return fail(USAGE);
    }
    if (std.mem.eql(u8, sub, "a") or std.mem.eql(u8, sub, "attach")) {
        if (args.len == 1) {
            return mux.cmdAttach("main", null);
        }
        const name = std.mem.span(args[1]);
        if (!validSessionName(name)) return fail(USAGE);
        if (args.len == 2) return mux.cmdAttach(name, null);
        if (args.len == 3) {
            const agent = std.mem.span(args[2]);
            if (!isAllowedAgent(agent)) return fail(USAGE);
            return mux.cmdAttach(name, agent);
        }
        return fail(USAGE);
    }
    if (std.mem.eql(u8, sub, "detach")) {
        if (args.len == 1) {
            if (std.c.getenv("IMUX_SESSION")) |s| {
                const sn = std.mem.span(s);
                if (validSessionName(sn)) return mux.cmdDetach(sn);
            }
            return mux.cmdDetach("main");
        }
        if (args.len == 2) {
            const name = std.mem.span(args[1]);
            if (!validSessionName(name)) return fail(USAGE);
            return mux.cmdDetach(name);
        }
        return fail(USAGE);
    }
    if (std.mem.eql(u8, sub, "history")) {
        if (args.len < 2 or args.len > 4) return fail(USAGE);
        const name = std.mem.span(args[1]);
        if (!validSessionName(name)) return fail(USAGE);
        var lines: u32 = 1000;
        var include_ansi = false;
        if (args.len >= 3) {
            const a2 = std.mem.span(args[2]);
            if (std.mem.eql(u8, a2, "--ansi")) {
                include_ansi = true;
                if (args.len == 4) return fail(USAGE);
            } else {
                lines = parseHistoryLines(a2) orelse return fail(USAGE);
                if (args.len == 4) {
                    const a3 = std.mem.span(args[3]);
                    if (std.mem.eql(u8, a3, "--ansi")) {
                        include_ansi = true;
                    } else {
                        return fail(USAGE);
                    }
                }
            }
        }
        return mux.cmdHistory(name, lines, include_ansi);
    }
    if (std.mem.eql(u8, sub, "info")) {
        if (args.len != 2) return fail(USAGE);
        const name = std.mem.span(args[1]);
        if (!validSessionName(name)) return fail(USAGE);
        return mux.cmdInfo(name);
    }
    if (std.mem.eql(u8, sub, "kill")) {
        if (args.len != 2) return fail(USAGE);
        const name = std.mem.span(args[1]);
        if (!validSessionName(name)) return fail(USAGE);
        return mux.cmdKill(name);
    }
    if (std.mem.eql(u8, sub, "rename")) {
        if (args.len != 3) return fail(USAGE);
        const old_name = std.mem.span(args[1]);
        const new_name = std.mem.span(args[2]);
        if (!validSessionName(old_name) or !validSessionName(new_name)) return fail(USAGE);
        return mux.cmdRename(old_name, new_name);
    }
    if (std.mem.eql(u8, sub, "send")) {
        if (args.len != 3) return fail(USAGE);
        const name = std.mem.span(args[1]);
        if (!validSessionName(name)) return fail(USAGE);
        return mux.cmdSend(name, std.mem.span(args[2]));
    }

    // Concise ergonomic shorthand: `imux work` or `imux work codex`
    if (allow_bare_session and validSessionName(sub)) {
        if (args.len == 1) return mux.cmdAttach(sub, null);
        if (args.len == 2) {
            const agent = std.mem.span(args[1]);
            if (!isAllowedAgent(agent)) return fail(USAGE);
            return mux.cmdAttach(sub, agent);
        }
    }

    return fail(USAGE);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    const argc = argv.len;
    const prog = if (argc > 0) basename(std.mem.span(argv[0])) else "imux";
    const invoked_as_skimux = std.mem.eql(u8, prog, "skimux");

    // Plain `imux` (or `skimux` with 0 args) launches/attaches default native session immediately!
    if (argc < 2) {
        return mux.cmdAttach("main", null);
    }

    const op = std.mem.span(argv[1]);

    if (std.mem.eql(u8, op, "-h") or std.mem.eql(u8, op, "--help") or std.mem.eql(u8, op, "help")) {
        writeAll(1, USAGE);
        return 0;
    }
    if (std.mem.eql(u8, op, "-V") or std.mem.eql(u8, op, "--version") or std.mem.eql(u8, op, "version")) {
        writeAll(1, VERSION);
        return 0;
    }
    if (std.mem.eql(u8, op, "mux") or std.mem.eql(u8, op, "native")) {
        if (argc < 3) return fail(USAGE);
        return runNativeSubcommand(argv[2..], false);
    }
    if (std.mem.eql(u8, op, "tmux")) {
        return runTmuxFrontend(argv[2..]);
    }
    if (std.mem.eql(u8, op, "config")) {
        return runNativeSubcommand(argv[1..], false);
    }

    // Preserve legacy `skimux attach|history|ls|windows|rename|kill` tmux front-end behavior
    // for `/terminal` and existing scripts when invoked as `skimux`.
    if (invoked_as_skimux) {
        return runTmuxFrontend(argv[1..]);
    }

    // Primary `imux` UX: native client-server mode by default with concise shorthand!
    return runNativeSubcommand(argv[1..], true);
}
