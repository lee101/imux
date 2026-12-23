const std = @import("std");
const c = std.c;

extern "c" fn access(pathname: [*:0]const u8, mode: c_int) c_int;

pub const Config = struct {
    prefix: u8 = 0x02, // Ctrl+b default (overridden by ~/.tmux.conf e.g. C-a -> 0x01)
    prefix2: u8 = 0x1c, // Ctrl+\ secondary detach/prefix
    key_detach: u8 = 'd',
    key_reload: u8 = 'r',
    key_new: u8 = 'c',
    key_next: u8 = 'n',
    key_prev: u8 = 'p',
    key_split_h: u8 = '%',
    key_split_v: u8 = '"',
    key_copy: u8 = '[',
    key_zoom: u8 = 'z',
    key_sessions: u8 = 's',
    key_pane_left: u8 = 'h',
    key_pane_down: u8 = 'j',
    key_pane_up: u8 = 'k',
    key_pane_right: u8 = 'l',
    scrollback_kb: u32 = 1024, // 1 MiB default (512..8192)
    history_limit: u32 = 50000,
    escape_time_ms: u32 = 10,
    mouse: bool = true,
    vi_mode: bool = false,
    clipboard: bool = true,
    imported_from: [128]u8 = std.mem.zeroes([128]u8),
    imported_from_len: usize = 0,
};

pub fn parseKeySpec(raw_in: []const u8) ?u8 {
    const raw = std.mem.trim(u8, raw_in, " \t\r\n'\"");
    if (raw.len == 0) return null;
    if (raw.len == 1) return raw[0];

    // Match C-x / ^x / Ctrl-x / C-Space / C-\
    if (raw.len >= 3 and (std.mem.startsWith(u8, raw, "C-") or std.mem.startsWith(u8, raw, "c-"))) {
        const rest = raw[2..];
        if (std.ascii.eqlIgnoreCase(rest, "Space") or std.mem.eql(u8, rest, "@")) return 0x00;
        if (std.mem.eql(u8, rest, "\\")) return 0x1c;
        if (std.mem.eql(u8, rest, "]")) return 0x1d;
        if (std.mem.eql(u8, rest, "^")) return 0x1e;
        if (std.mem.eql(u8, rest, "_")) return 0x1f;
        if (rest.len == 1) {
            const up = std.ascii.toUpper(rest[0]);
            if (up >= 'A' and up <= 'Z') return up - 'A' + 1;
        }
        return null;
    }
    if (raw.len == 2 and raw[0] == '^') {
        if (raw[1] == '\\') return 0x1c;
        if (raw[1] == '@') return 0x00;
        const up = std.ascii.toUpper(raw[1]);
        if (up >= 'A' and up <= 'Z') return up - 'A' + 1;
        return null;
    }
    if (std.ascii.eqlIgnoreCase(raw, "Space")) return ' ';
    if (std.ascii.eqlIgnoreCase(raw, "Tab")) return '\t';
    if (std.ascii.eqlIgnoreCase(raw, "BSlash")) return '\\';
    return null;
}

pub fn formatKeySpec(buf: *[16]u8, key: u8) []const u8 {
    if (key == 0x00) return "C-Space";
    if (key >= 1 and key <= 26) {
        buf[0] = 'C';
        buf[1] = '-';
        buf[2] = 'a' + (key - 1);
        return buf[0..3];
    }
    if (key == 0x1c) return "C-\\";
    if (key == 0x1d) return "C-]";
    if (key == 0x1e) return "C-^";
    if (key == 0x1f) return "C-_";
    if (key >= 0x21 and key <= 0x7e) {
        buf[0] = key;
        return buf[0..1];
    }
    return "C-b";
}

fn readFileAlloc(allocator: std.mem.Allocator, path_z: [*:0]const u8, max_bytes: usize) ?[]u8 {
    const fd = c.open(path_z, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var list: std.ArrayList(u8) = .empty;
    var tmp: [4096]u8 = undefined;
    while (list.items.len < max_bytes) {
        const want = @min(tmp.len, max_bytes - list.items.len);
        const n = c.read(fd, &tmp, want);
        if (n <= 0) break;
        list.appendSlice(allocator, tmp[0..@intCast(n)]) catch {
            list.deinit(allocator);
            return null;
        };
    }
    return list.toOwnedSlice(allocator) catch {
        list.deinit(allocator);
        return null;
    };
}

fn writeFileAll(path_z: [*:0]const u8, data: []const u8) bool {
    const fd = c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return false;
    defer _ = c.close(fd);
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn ensureParentDir(dir: []const u8) void {
    var tmp: [512]u8 = undefined;
    if (dir.len == 0 or dir.len >= tmp.len) return;
    @memcpy(tmp[0..dir.len], dir);
    tmp[dir.len] = 0;
    var i: usize = 1;
    while (i < dir.len) : (i += 1) {
        if (tmp[i] == '/') {
            tmp[i] = 0;
            _ = c.mkdir(@ptrCast(&tmp), 0o700);
            tmp[i] = '/';
        }
    }
    _ = c.mkdir(@ptrCast(&tmp), 0o700);
}

pub fn getConfigPath(buf: *[512]u8, dir_buf: *[512]u8) ?struct { path: [:0]const u8, dir: [:0]const u8 } {
    if (c.getenv("IMUX_CONFIG")) |env_cfg| {
        const s = std.mem.span(env_cfg);
        if (s.len > 0 and s.len < buf.len - 2) {
            const p = std.fmt.bufPrintZ(buf, "{s}", .{s}) catch return null;
            const slash = std.mem.lastIndexOfScalar(u8, p, '/') orelse 0;
            const d = std.fmt.bufPrintZ(dir_buf, "{s}", .{if (slash > 0) p[0..slash] else "."}) catch return null;
            return .{ .path = p, .dir = d };
        }
    }
    if (c.getenv("XDG_CONFIG_HOME")) |xdg| {
        const s = std.mem.span(xdg);
        if (s.len > 0 and s.len < buf.len - 24) {
            const d = std.fmt.bufPrintZ(dir_buf, "{s}/imux", .{s}) catch return null;
            const p = std.fmt.bufPrintZ(buf, "{s}/imux/config", .{s}) catch return null;
            return .{ .path = p, .dir = d };
        }
    }
    if (c.getenv("HOME")) |home| {
        const s = std.mem.span(home);
        if (s.len > 0 and s.len < buf.len - 32) {
            // Ensure ~/.config exists first
            var cfg_root: [512]u8 = undefined;
            if (std.fmt.bufPrintZ(&cfg_root, "{s}/.config", .{s})) |cr| {
                _ = c.mkdir(cr.ptr, 0o700);
            } else |_| {}
            const d = std.fmt.bufPrintZ(dir_buf, "{s}/.config/imux", .{s}) catch return null;
            const p = std.fmt.bufPrintZ(buf, "{s}/.config/imux/config", .{s}) catch return null;
            return .{ .path = p, .dir = d };
        }
    }
    return null;
}

fn findTmuxConfPath(buf: *[512]u8) ?[:0]const u8 {
    if (c.getenv("IMUX_TMUX_CONF")) |env_tc| {
        const s = std.mem.span(env_tc);
        if (s.len > 0 and s.len < buf.len - 2) {
            const p = std.fmt.bufPrintZ(buf, "{s}", .{s}) catch return null;
            if (access(p.ptr, 4) == 0) return p;
        }
    }
    if (c.getenv("HOME")) |home| {
        const h = std.mem.span(home);
        if (std.fmt.bufPrintZ(buf, "{s}/.tmux.conf", .{h})) |p| {
            if (access(p.ptr, 4) == 0) return p;
        } else |_| {}
        if (std.fmt.bufPrintZ(buf, "{s}/.config/tmux/tmux.conf", .{h})) |p| {
            if (access(p.ptr, 4) == 0) return p;
        } else |_| {}
    }
    if (c.getenv("XDG_CONFIG_HOME")) |xdg| {
        const x = std.mem.span(xdg);
        if (std.fmt.bufPrintZ(buf, "{s}/tmux/tmux.conf", .{x})) |p| {
            if (access(p.ptr, 4) == 0) return p;
        } else |_| {}
    }
    return null;
}

fn stripInlineComment(line: []const u8) []const u8 {
    var in_single = false;
    var in_double = false;
    for (line, 0..) |ch, i| {
        if (ch == '\'' and !in_double) in_single = !in_single;
        if (ch == '"' and !in_single) in_double = !in_double;
        if (ch == '#' and !in_single and !in_double) return line[0..i];
    }
    return line;
}

fn splitTokens(line: []const u8, out: *[16][]const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < line.len and count < out.len) {
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i >= line.len) break;
        const start = i;
        if (line[i] == '\'' or line[i] == '"') {
            const q = line[i];
            i += 1;
            const inner_start = i;
            while (i < line.len and line[i] != q) i += 1;
            out[count] = line[inner_start..i];
            count += 1;
            if (i < line.len) i += 1;
        } else {
            while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
            out[count] = line[start..i];
            count += 1;
        }
    }
    return count;
}

fn parseTmuxConfInto(cfg: *Config, content: []const u8) void {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const trimmed = std.mem.trim(u8, stripInlineComment(raw_line), " \t\r");
        if (trimmed.len == 0) continue;

        var toks: [16][]const u8 = undefined;
        const n = splitTokens(trimmed, &toks);
        if (n < 2) continue;

        const cmd = toks[0];
        if (std.mem.eql(u8, cmd, "set") or std.mem.eql(u8, cmd, "set-option") or
            std.mem.eql(u8, cmd, "setw") or std.mem.eql(u8, cmd, "set-window-option"))
        {
            var idx: usize = 1;
            while (idx < n and toks[idx].len > 1 and toks[idx][0] == '-') idx += 1;
            if (idx + 1 >= n) continue;
            const opt = toks[idx];
            const val = toks[idx + 1];

            if (std.mem.eql(u8, opt, "prefix")) {
                if (parseKeySpec(val)) |k| cfg.prefix = k;
            } else if (std.mem.eql(u8, opt, "prefix2")) {
                if (parseKeySpec(val)) |k| cfg.prefix2 = k;
            } else if (std.mem.eql(u8, opt, "history-limit")) {
                if (std.fmt.parseInt(u32, val, 10)) |hl| {
                    cfg.history_limit = @max(1000, @min(hl, 500000));
                    // Scale ring buffer smoothly (~64 bytes per line, clamped 512..8192 KB)
                    const est_kb: u32 = @max(1024, @min((hl * 64) / 1024, 8192));
                    cfg.scrollback_kb = est_kb;
                } else |_| {}
            } else if (std.mem.eql(u8, opt, "escape-time")) {
                if (std.fmt.parseInt(u32, val, 10)) |et| {
                    cfg.escape_time_ms = @min(et, 500);
                } else |_| {}
            } else if (std.mem.eql(u8, opt, "mouse")) {
                cfg.mouse = std.ascii.eqlIgnoreCase(val, "on") or std.mem.eql(u8, val, "1");
            } else if (std.mem.eql(u8, opt, "mode-keys")) {
                cfg.vi_mode = std.ascii.eqlIgnoreCase(val, "vi");
            } else if (std.mem.eql(u8, opt, "set-clipboard")) {
                cfg.clipboard = !std.ascii.eqlIgnoreCase(val, "off");
            }
        } else if (std.mem.eql(u8, cmd, "bind") or std.mem.eql(u8, cmd, "bind-key")) {
            var idx: usize = 1;
            var root_table = false;
            var custom_table = false;
            while (idx < n and toks[idx].len > 1 and toks[idx][0] == '-') {
                if (std.mem.eql(u8, toks[idx], "-n")) {
                    root_table = true;
                    idx += 1;
                } else if (std.mem.eql(u8, toks[idx], "-T")) {
                    custom_table = true;
                    idx += 2; // skip -T <table_name>
                } else {
                    idx += 1;
                }
            }
            if (root_table or custom_table or idx + 1 >= n) continue;
            const key_tok = toks[idx];
            const action = toks[idx + 1];
            const k = parseKeySpec(key_tok) orelse continue;

            if (std.mem.eql(u8, action, "detach-client") or std.mem.eql(u8, action, "detach")) {
                cfg.key_detach = k;
            } else if (std.mem.eql(u8, action, "source-file")) {
                cfg.key_reload = k;
            } else if (std.mem.eql(u8, action, "new-window") or std.mem.eql(u8, action, "new-session")) {
                cfg.key_new = k;
            } else if (std.mem.eql(u8, action, "next-window")) {
                cfg.key_next = k;
            } else if (std.mem.eql(u8, action, "previous-window")) {
                cfg.key_prev = k;
            } else if (std.mem.eql(u8, action, "select-window")) {
                var j: usize = idx + 2;
                while (j < n) : (j += 1) {
                    if (std.mem.eql(u8, toks[j], ":-") or std.mem.eql(u8, toks[j], "-p")) cfg.key_prev = k;
                    if (std.mem.eql(u8, toks[j], ":+") or std.mem.eql(u8, toks[j], "-n")) cfg.key_next = k;
                }
            } else if (std.mem.eql(u8, action, "split-window")) {
                var is_h = false;
                var is_v = false;
                var j: usize = idx + 2;
                while (j < n) : (j += 1) {
                    if (std.mem.eql(u8, toks[j], "-h")) is_h = true;
                    if (std.mem.eql(u8, toks[j], "-v")) is_v = true;
                }
                if (is_h) cfg.key_split_h = k else if (is_v) cfg.key_split_v = k;
            } else if (std.mem.eql(u8, action, "copy-mode")) {
                cfg.key_copy = k;
            } else if (std.mem.eql(u8, action, "choose-session") or std.mem.eql(u8, action, "choose-tree")) {
                cfg.key_sessions = k;
            } else if (std.mem.eql(u8, action, "select-pane")) {
                var j: usize = idx + 2;
                while (j < n) : (j += 1) {
                    if (std.mem.eql(u8, toks[j], "-L")) cfg.key_pane_left = k;
                    if (std.mem.eql(u8, toks[j], "-D")) cfg.key_pane_down = k;
                    if (std.mem.eql(u8, toks[j], "-U")) cfg.key_pane_up = k;
                    if (std.mem.eql(u8, toks[j], "-R")) cfg.key_pane_right = k;
                }
            } else if (std.mem.eql(u8, action, "resize-pane")) {
                var j: usize = idx + 2;
                while (j < n) : (j += 1) {
                    if (std.mem.eql(u8, toks[j], "-Z")) cfg.key_zoom = k;
                }
            }
        }
    }
}

fn parseImuxConfigInto(cfg: *Config, content: []const u8) void {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, stripInlineComment(raw_line), " \t\r");
        if (line.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t\"'");
        if (std.mem.eql(u8, key, "prefix")) {
            if (parseKeySpec(val)) |k| cfg.prefix = k;
        } else if (std.mem.eql(u8, key, "prefix2")) {
            if (parseKeySpec(val)) |k| cfg.prefix2 = k;
        } else if (std.mem.eql(u8, key, "key_detach")) {
            if (parseKeySpec(val)) |k| cfg.key_detach = k;
        } else if (std.mem.eql(u8, key, "key_reload")) {
            if (parseKeySpec(val)) |k| cfg.key_reload = k;
        } else if (std.mem.eql(u8, key, "key_new")) {
            if (parseKeySpec(val)) |k| cfg.key_new = k;
        } else if (std.mem.eql(u8, key, "key_next")) {
            if (parseKeySpec(val)) |k| cfg.key_next = k;
        } else if (std.mem.eql(u8, key, "key_prev")) {
            if (parseKeySpec(val)) |k| cfg.key_prev = k;
        } else if (std.mem.eql(u8, key, "key_split_h")) {
            if (parseKeySpec(val)) |k| cfg.key_split_h = k;
        } else if (std.mem.eql(u8, key, "key_split_v")) {
            if (parseKeySpec(val)) |k| cfg.key_split_v = k;
        } else if (std.mem.eql(u8, key, "key_copy")) {
            if (parseKeySpec(val)) |k| cfg.key_copy = k;
        } else if (std.mem.eql(u8, key, "key_zoom")) {
            if (parseKeySpec(val)) |k| cfg.key_zoom = k;
        } else if (std.mem.eql(u8, key, "key_sessions")) {
            if (parseKeySpec(val)) |k| cfg.key_sessions = k;
        } else if (std.mem.eql(u8, key, "key_pane_left")) {
            if (parseKeySpec(val)) |k| cfg.key_pane_left = k;
        } else if (std.mem.eql(u8, key, "key_pane_down")) {
            if (parseKeySpec(val)) |k| cfg.key_pane_down = k;
        } else if (std.mem.eql(u8, key, "key_pane_up")) {
            if (parseKeySpec(val)) |k| cfg.key_pane_up = k;
        } else if (std.mem.eql(u8, key, "key_pane_right")) {
            if (parseKeySpec(val)) |k| cfg.key_pane_right = k;
        } else if (std.mem.eql(u8, key, "scrollback_kb")) {
            if (std.fmt.parseInt(u32, val, 10)) |v| cfg.scrollback_kb = @max(256, @min(v, 8192)) else |_| {}
        } else if (std.mem.eql(u8, key, "history_limit")) {
            if (std.fmt.parseInt(u32, val, 10)) |v| cfg.history_limit = @max(1000, @min(v, 500000)) else |_| {}
        } else if (std.mem.eql(u8, key, "escape_time_ms")) {
            if (std.fmt.parseInt(u32, val, 10)) |v| cfg.escape_time_ms = @min(v, 500) else |_| {}
        } else if (std.mem.eql(u8, key, "mouse")) {
            cfg.mouse = std.ascii.eqlIgnoreCase(val, "on") or std.ascii.eqlIgnoreCase(val, "true");
        } else if (std.mem.eql(u8, key, "vi_mode")) {
            cfg.vi_mode = std.ascii.eqlIgnoreCase(val, "on") or std.ascii.eqlIgnoreCase(val, "true");
        } else if (std.mem.eql(u8, key, "clipboard")) {
            cfg.clipboard = !std.ascii.eqlIgnoreCase(val, "off") and !std.ascii.eqlIgnoreCase(val, "false");
        } else if (std.mem.eql(u8, key, "imported_from")) {
            cfg.imported_from_len = @min(val.len, cfg.imported_from.len);
            @memcpy(cfg.imported_from[0..cfg.imported_from_len], val[0..cfg.imported_from_len]);
        }
    }
}

pub fn serializeConfig(buf: *[2048]u8, cfg: *const Config) []const u8 {
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    var b3: [16]u8 = undefined;
    var b4: [16]u8 = undefined;
    var b5: [16]u8 = undefined;
    var b6: [16]u8 = undefined;
    var b7: [16]u8 = undefined;
    var b8: [16]u8 = undefined;
    var b9: [16]u8 = undefined;
    var b10: [16]u8 = undefined;
    var b11: [16]u8 = undefined;
    var b12: [16]u8 = undefined;
    var b13: [16]u8 = undefined;
    var b14: [16]u8 = undefined;
    var b15: [16]u8 = undefined;
    var b16: [16]u8 = undefined;

    const src = if (cfg.imported_from_len > 0) cfg.imported_from[0..cfg.imported_from_len] else "defaults";
    return std.fmt.bufPrint(
        buf,
        \\# imux configuration (prepopulated from {s})
        \\# Edit anytime; reload inside an attached session with <prefix> + {s}.
        \\imported_from = {s}
        \\prefix = {s}
        \\prefix2 = {s}
        \\key_detach = {s}
        \\key_reload = {s}
        \\key_new = {s}
        \\key_next = {s}
        \\key_prev = {s}
        \\key_split_h = {s}
        \\key_split_v = {s}
        \\key_copy = {s}
        \\key_zoom = {s}
        \\key_sessions = {s}
        \\key_pane_left = {s}
        \\key_pane_down = {s}
        \\key_pane_up = {s}
        \\key_pane_right = {s}
        \\scrollback_kb = {d}
        \\history_limit = {d}
        \\escape_time_ms = {d}
        \\mouse = {s}
        \\vi_mode = {s}
        \\clipboard = {s}
        \\
    ,
        .{
            src,
            formatKeySpec(&b4, cfg.key_reload),
            src,
            formatKeySpec(&b1, cfg.prefix),
            formatKeySpec(&b2, cfg.prefix2),
            formatKeySpec(&b3, cfg.key_detach),
            formatKeySpec(&b4, cfg.key_reload),
            formatKeySpec(&b5, cfg.key_new),
            formatKeySpec(&b6, cfg.key_next),
            formatKeySpec(&b7, cfg.key_prev),
            formatKeySpec(&b8, cfg.key_split_h),
            formatKeySpec(&b9, cfg.key_split_v),
            formatKeySpec(&b10, cfg.key_copy),
            formatKeySpec(&b11, cfg.key_zoom),
            formatKeySpec(&b12, cfg.key_sessions),
            formatKeySpec(&b13, cfg.key_pane_left),
            formatKeySpec(&b14, cfg.key_pane_down),
            formatKeySpec(&b15, cfg.key_pane_up),
            formatKeySpec(&b16, cfg.key_pane_right),
            cfg.scrollback_kb,
            cfg.history_limit,
            cfg.escape_time_ms,
            if (cfg.mouse) "on" else "off",
            if (cfg.vi_mode) "on" else "off",
            if (cfg.clipboard) "on" else "off",
        },
    ) catch "";
}

// Loads ~/.config/imux/config. If it does not exist (or force_init is true),
// automatically imports keybindings & options from ~/.tmux.conf (if present)
// and persists ~/.config/imux/config for future runs.
pub fn loadOrInit(force_init: bool) Config {
    const gpa = std.heap.c_allocator;
    var cfg = Config{};

    var path_buf: [512]u8 = undefined;
    var dir_buf: [512]u8 = undefined;
    const loc = getConfigPath(&path_buf, &dir_buf) orelse return cfg;

    if (!force_init) {
        if (readFileAlloc(gpa, loc.path.ptr, 64 * 1024)) |existing| {
            defer gpa.free(existing);
            parseImuxConfigInto(&cfg, existing);
            return cfg;
        }
    }

    // Prepopulate from ~/.tmux.conf if available
    var tc_buf: [512]u8 = undefined;
    if (findTmuxConfPath(&tc_buf)) |tc_path| {
        if (readFileAlloc(gpa, tc_path.ptr, 256 * 1024)) |tc_data| {
            defer gpa.free(tc_data);
            parseTmuxConfInto(&cfg, tc_data);
            cfg.imported_from_len = @min(tc_path.len, cfg.imported_from.len);
            @memcpy(cfg.imported_from[0..cfg.imported_from_len], tc_path[0..cfg.imported_from_len]);
        }
    }

    ensureParentDir(loc.dir);
    var out_buf: [2048]u8 = undefined;
    const serialized = serializeConfig(&out_buf, &cfg);
    if (serialized.len > 0) {
        _ = writeFileAll(loc.path.ptr, serialized);
    }
    return cfg;
}
