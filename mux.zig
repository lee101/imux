const std = @import("std");
const c = std.c;
const linux = std.os.linux;
const config = @import("config.zig");

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname_r(fd: c_int, buf: [*]u8, buflen: usize) c_int;
extern "c" fn tcgetpgrp(fd: c_int) c.pid_t;
extern "c" fn cfmakeraw(termios_p: *c.termios) void;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn time(tloc: ?*i64) i64;
extern "c" fn access(pathname: [*:0]const u8, mode: c_int) c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

const NORMAL_RING_CAP: usize = 1024 * 1024; // 1 MiB native normal-screen scrollback
const ALT_BUF_CAP: usize = 256 * 1024; // 256 KiB active alt-screen buffer
const CLIENT_OUT_CAP: usize = 1024 * 1024; // 1 MiB per-client non-blocking outbound queue (fits full replay + alt-screen)
const DEFAULT_REPLAY_BYTES: u32 = 512 * 1024;
const MAX_PTY_TICK_BYTES: usize = 256 * 1024; // yield back to poll so Ctrl-C / input never starves under stdout floods
const MAX_FRAME_LEN: usize = 2 * 1024 * 1024;
const MAX_CLIENTS: usize = 16;

// Client -> Daemon frame tags
const TAG_HELLO_ATTACH: u8 = 0x01;
const TAG_INPUT: u8 = 0x02;
const TAG_RESIZE: u8 = 0x03;
const TAG_DETACH: u8 = 0x04;
const TAG_INFO: u8 = 0x05;
const TAG_HISTORY: u8 = 0x06;
const TAG_KILL: u8 = 0x07;
const TAG_RENAME: u8 = 0x08;
const TAG_SEND: u8 = 0x09;
const TAG_DETACH_ALL: u8 = 0x0A;

// Daemon -> Client frame tags
const TAG_REPLAY: u8 = 0x81;
const TAG_OUTPUT: u8 = 0x82;
const TAG_INFO_DATA: u8 = 0x83;
const TAG_HISTORY_DATA: u8 = 0x84;
const TAG_EXIT: u8 = 0x85;
const TAG_OK: u8 = 0x86;
const TAG_ERR: u8 = 0x87;

const REPLAY_FLAG_ALT_SCREEN: u8 = 0x01;

// Global signal self-pipe for client SIGWINCH / termination handling
var g_sig_pipe_write: c_int = -1;
var g_term_requested: bool = false;
var g_winch_requested: bool = false;

fn handleWinch(_: c.SIG) callconv(.c) void {
    g_winch_requested = true;
    if (g_sig_pipe_write >= 0) {
        const b = [1]u8{'W'};
        _ = c.write(g_sig_pipe_write, &b, 1);
    }
}

fn handleTerm(_: c.SIG) callconv(.c) void {
    g_term_requested = true;
    if (g_sig_pipe_write >= 0) {
        const b = [1]u8{'T'};
        _ = c.write(g_sig_pipe_write, &b, 1);
    }
}

var g_daemon_stop: bool = false;
fn handleDaemonStop(_: c.SIG) callconv(.c) void {
    g_daemon_stop = true;
}

fn setSignalHandler(sig: c.SIG, handler: ?c.Sigaction.handler_fn) void {
    const act = c.Sigaction{
        .handler = .{ .handler = handler },
        .mask = std.mem.zeroes(c.sigset_t),
        .flags = 0,
    };
    _ = c.sigaction(sig, &act, null);
}

fn getErrno() c.E {
    return @enumFromInt(c._errno().*);
}

pub fn validSessionName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or name[0] == '-') return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    return true;
}

fn writeAll(fd: c_int, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            const err = getErrno();
            if (err == .INTR) continue;
            if (err == .AGAIN) {
                var pfd = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.OUT, .revents = 0 }};
                _ = c.poll(&pfd, 1, 100);
                continue;
            }
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn readExact(fd: c_int, buf: []u8, timeout_ms: c_int) bool {
    var off: usize = 0;
    while (off < buf.len) {
        if (timeout_ms >= 0) {
            var pfd = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
            const pr = c.poll(&pfd, 1, timeout_ms);
            if (pr < 0) {
                if (getErrno() == .INTR) continue;
                return false;
            }
            if (pr == 0) return false;
        }
        const n = c.read(fd, buf.ptr + off, buf.len - off);
        if (n < 0) {
            const err = getErrno();
            if (err == .INTR) continue;
            if (err == .AGAIN) continue;
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn sendFrame(fd: c_int, tag: u8, payload: []const u8) bool {
    var hdr: [5]u8 = undefined;
    hdr[0] = tag;
    std.mem.writeInt(u32, hdr[1..5], @intCast(payload.len), .little);
    if (!writeAll(fd, &hdr)) return false;
    if (payload.len > 0) return writeAll(fd, payload);
    return true;
}

fn setNonBlocking(fd: c_int) void {
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (flags >= 0) {
        const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
        _ = c.fcntl(fd, c.F.SETFL, flags | nonblock);
    }
}

fn setCloexec(fd: c_int) void {
    const flags = c.fcntl(fd, c.F.GETFD, @as(c_int, 0));
    if (flags >= 0) {
        _ = c.fcntl(fd, c.F.SETFD, flags | c.FD_CLOEXEC);
    }
}

fn getSocketDir(buf: *[256]u8) ?[:0]const u8 {
    if (c.getenv("IMUX_DIR")) |env_dir| {
        const slice = std.mem.span(env_dir);
        if (slice.len > 0 and slice.len < buf.len - 2) {
            return std.fmt.bufPrintZ(buf, "{s}", .{slice}) catch return null;
        }
    }
    if (c.getenv("SKIMUX_DIR")) |env_dir| {
        const slice = std.mem.span(env_dir);
        if (slice.len > 0 and slice.len < buf.len - 2) {
            return std.fmt.bufPrintZ(buf, "{s}", .{slice}) catch return null;
        }
    }
    if (c.getenv("XDG_RUNTIME_DIR")) |xdg| {
        const slice = std.mem.span(xdg);
        if (slice.len > 0 and slice.len < buf.len - 16) {
            return std.fmt.bufPrintZ(buf, "{s}/imux", .{slice}) catch return null;
        }
    }
    const uid = c.getuid();
    return std.fmt.bufPrintZ(buf, "/tmp/imux-{d}", .{uid}) catch return null;
}

fn ensureSocketDir(dir_z: [*:0]const u8) bool {
    if (c.mkdir(dir_z, 0o700) == 0) return true;
    if (getErrno() == .EXIST) {
        if (c.opendir(dir_z)) |dp| {
            _ = c.closedir(dp);
            _ = c.chmod(dir_z, 0o700);
            return true;
        }
    }
    return false;
}

fn buildSocketPath(buf: *[108]u8, dir: []const u8, name: []const u8) ?[:0]const u8 {
    const out = std.fmt.bufPrintZ(buf, "{s}/{s}.sock", .{ dir, name }) catch return null;
    if (out.len >= 107) return null;
    return out;
}

fn connectSocket(path_z: [:0]const u8) c_int {
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return -1;
    setCloexec(fd);
    var addr = linux.sockaddr.un{
        .family = c.AF.UNIX,
        .path = std.mem.zeroes([108]u8),
    };
    if (path_z.len >= addr.path.len) {
        _ = c.close(fd);
        return -1;
    }
    @memcpy(addr.path[0..path_z.len], path_z);
    const addr_len: c.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path_z.len + 1);
    if (c.connect(fd, @ptrCast(&addr), addr_len) != 0) {
        _ = c.close(fd);
        return -1;
    }
    return fd;
}

// Circular byte ring buffer for normal-screen scrollback
const RingBuffer = struct {
    data: []u8,
    head: usize = 0, // next write index
    len: usize = 0, // number of valid bytes (<= data.len)
    total_written: u64 = 0,

    fn init(allocator: std.mem.Allocator, cap: usize) !RingBuffer {
        const mem = try allocator.alloc(u8, cap);
        return .{ .data = mem };
    }

    fn deinit(self: *RingBuffer, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }

    fn clear(self: *RingBuffer) void {
        self.head = 0;
        self.len = 0;
    }

    fn push(self: *RingBuffer, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.total_written += bytes.len;
        const cap = self.data.len;
        if (bytes.len >= cap) {
            const tail = bytes[bytes.len - cap ..];
            @memcpy(self.data, tail);
            self.head = 0;
            self.len = cap;
            return;
        }
        const first = @min(bytes.len, cap - self.head);
        @memcpy(self.data[self.head .. self.head + first], bytes[0..first]);
        const rem = bytes.len - first;
        if (rem > 0) {
            @memcpy(self.data[0..rem], bytes[first..]);
        }
        self.head = (self.head + bytes.len) % cap;
        self.len = @min(cap, self.len + bytes.len);
    }

    // Copies up to max_bytes of the newest data into out, trimming forward to
    // the first newline if the ring wrapped or was truncated so replay never
    // starts mid-escape-sequence or mid-UTF-8 rune.
    fn copyRecent(self: *const RingBuffer, out: []u8, max_bytes: usize, trim_to_newline: bool) []u8 {
        const want = @min(self.len, @min(out.len, max_bytes));
        if (want == 0) return out[0..0];
        const cap = self.data.len;
        const start = (self.head + cap - want) % cap;
        const first = @min(want, cap - start);
        @memcpy(out[0..first], self.data[start .. start + first]);
        const rem = want - first;
        if (rem > 0) {
            @memcpy(out[first..want], self.data[0..rem]);
        }
        const was_trimmed = (self.total_written > want);
        if (trim_to_newline and was_trimmed) {
            if (std.mem.indexOfScalar(u8, out[0..want], '\n')) |nl| {
                if (nl + 1 < want) {
                    return out[nl + 1 .. want];
                }
            }
        }
        return out[0..want];
    }
};

// Streaming VT private-mode scanner that cleanly separates normal-screen
// scrollback from full-screen alternate-buffer TUIs (vim, htop, codex, etc.).
// Buffers candidate ESC[?... sequences so alt-screen toggles never leak into
// normal_ring even when split across PTY read() boundaries.
const ScreenTracker = struct {
    const ParseState = enum { ground, esc, csi_start, csi_priv };
    state: ParseState = .ground,
    in_alt_screen: bool = false,
    pending: [80]u8 = undefined,
    pending_len: usize = 0,
    param_start: usize = 0,
    normal_ring: *RingBuffer,
    alt_ring: *RingBuffer,

    fn activeRing(self: *ScreenTracker) *RingBuffer {
        return if (self.in_alt_screen) self.alt_ring else self.normal_ring;
    }

    fn flushPending(self: *ScreenTracker) void {
        if (self.pending_len > 0) {
            self.activeRing().push(self.pending[0..self.pending_len]);
            self.pending_len = 0;
        }
    }

    fn feed(self: *ScreenTracker, bytes: []const u8) void {
        var ground_start: usize = 0;
        var in_ground_run = (self.state == .ground);

        for (bytes, 0..) |b, i| {
            switch (self.state) {
                .ground => {
                    if (b == 0x1b) {
                        if (in_ground_run and i > ground_start) {
                            self.activeRing().push(bytes[ground_start..i]);
                        }
                        in_ground_run = false;
                        self.pending[0] = b;
                        self.pending_len = 1;
                        self.state = .esc;
                    } else if (!in_ground_run) {
                        ground_start = i;
                        in_ground_run = true;
                    }
                },
                .esc => {
                    if (b == '[') {
                        self.pending[self.pending_len] = b;
                        self.pending_len += 1;
                        self.state = .csi_start;
                    } else if (b == 0x1b) {
                        self.flushPending();
                        self.pending[0] = b;
                        self.pending_len = 1;
                        self.state = .esc;
                    } else {
                        self.pending[self.pending_len] = b;
                        self.pending_len += 1;
                        self.flushPending();
                        self.state = .ground;
                    }
                },
                .csi_start => {
                    if (b == '?') {
                        self.pending[self.pending_len] = b;
                        self.pending_len += 1;
                        self.param_start = self.pending_len;
                        self.state = .csi_priv;
                    } else if (b == 0x1b) {
                        self.flushPending();
                        self.pending[0] = b;
                        self.pending_len = 1;
                        self.state = .esc;
                    } else {
                        self.pending[self.pending_len] = b;
                        self.pending_len += 1;
                        self.flushPending();
                        self.state = .ground;
                    }
                },
                .csi_priv => {
                    if ((b >= '0' and b <= '9') or b == ';') {
                        if (self.pending_len < self.pending.len - 1) {
                            self.pending[self.pending_len] = b;
                            self.pending_len += 1;
                        } else {
                            self.flushPending();
                            self.activeRing().push(bytes[i .. i + 1]);
                            self.state = .ground;
                        }
                    } else if (b == 'h' or b == 'l') {
                        const params = self.pending[self.param_start..self.pending_len];
                        const touches_alt = hasAltModeParam(params);
                        self.state = .ground;
                        if (touches_alt) {
                            self.pending_len = 0;
                            if (b == 'h') {
                                if (!self.in_alt_screen) {
                                    self.in_alt_screen = true;
                                    self.alt_ring.clear();
                                }
                            } else {
                                if (self.in_alt_screen) {
                                    self.in_alt_screen = false;
                                    self.alt_ring.clear();
                                }
                            }
                        } else {
                            self.pending[self.pending_len] = b;
                            self.pending_len += 1;
                            self.flushPending();
                        }
                    } else if (b == 0x1b) {
                        self.flushPending();
                        self.pending[0] = b;
                        self.pending_len = 1;
                        self.state = .esc;
                    } else {
                        self.pending[self.pending_len] = b;
                        self.pending_len += 1;
                        self.flushPending();
                        self.state = .ground;
                    }
                },
            }
        }
        if (in_ground_run and ground_start < bytes.len) {
            self.activeRing().push(bytes[ground_start..]);
        }
    }

    fn hasAltModeParam(params: []const u8) bool {
        var it = std.mem.splitScalar(u8, params, ';');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, "1049") or
                std.mem.eql(u8, part, "1047") or
                std.mem.eql(u8, part, "47"))
            {
                return true;
            }
        }
        return false;
    }
};

// Strips ANSI escape sequences (CSI/OSC/DCS/2-byte ESC) from raw PTY output
// and extracts the last max_lines lines of clean UTF-8 text.
fn extractPlainHistory(allocator: std.mem.Allocator, raw: []const u8, max_lines: u32) ![]u8 {
    var clean: std.ArrayList(u8) = .empty;
    errdefer clean.deinit(allocator);
    try clean.ensureTotalCapacity(allocator, @min(raw.len, 256 * 1024));

    const State = enum { normal, esc, esc_charset, csi, osc, osc_esc, st_str, st_esc };
    var st: State = .normal;
    var line_start: usize = 0;
    var pending_cr = false;

    for (raw) |b| {
        switch (st) {
            .normal => {
                if (b == 0x1b) {
                    st = .esc;
                } else if (b == '\r') {
                    pending_cr = true;
                } else if (b == '\n') {
                    pending_cr = false;
                    try clean.append(allocator, '\n');
                    line_start = clean.items.len;
                } else if (b == '\t' or b >= 0x20) {
                    if (pending_cr) {
                        clean.items.len = line_start;
                        pending_cr = false;
                    }
                    try clean.append(allocator, b);
                } else if (b == 0x08) {
                    pending_cr = false;
                    if (clean.items.len > line_start) {
                        clean.items.len -= 1;
                    }
                }
            },
            .esc => {
                if (b == '[') {
                    st = .csi;
                } else if (b == ']') {
                    st = .osc;
                } else if (b == 'P' or b == '_' or b == '^' or b == 'X') {
                    st = .st_str;
                } else if (b == '(' or b == ')' or b == '*' or b == '+') {
                    st = .esc_charset;
                } else {
                    st = .normal;
                }
            },
            .esc_charset => {
                st = .normal;
            },
            .csi => {
                if (b >= 0x40 and b <= 0x7e) {
                    st = .normal;
                }
            },
            .osc => {
                if (b == 0x07) {
                    st = .normal;
                } else if (b == 0x1b) {
                    st = .osc_esc;
                }
            },
            .osc_esc => {
                st = if (b == '\\') .normal else .osc;
            },
            .st_str => {
                if (b == 0x1b) st = .st_esc;
            },
            .st_esc => {
                st = if (b == '\\') .normal else .st_str;
            },
        }
    }

    // Trim to last max_lines lines
    const all = clean.items;
    var lines_seen: u32 = 0;
    var cut: usize = all.len;
    while (cut > 0) {
        cut -= 1;
        if (all[cut] == '\n') {
            if (cut + 1 < all.len) {
                lines_seen += 1;
                if (lines_seen >= max_lines) {
                    cut += 1;
                    break;
                }
            }
        }
    }
    if (cut > 0) {
        const slice = all[cut..];
        const out = try allocator.alloc(u8, slice.len);
        @memcpy(out, slice);
        clean.deinit(allocator);
        return out;
    }
    return try clean.toOwnedSlice(allocator);
}

const ClientSlot = struct {
    fd: c_int = -1,
    interactive: bool = false,
    in_buf: [8192]u8 = undefined,
    in_len: usize = 0,
    out_buf: ?[]u8 = null,
    out_head: usize = 0,
    out_len: usize = 0,

    fn close(self: *ClientSlot, allocator: std.mem.Allocator) void {
        if (self.fd >= 0) {
            _ = c.close(self.fd);
            self.fd = -1;
        }
        self.interactive = false;
        self.in_len = 0;
        self.out_head = 0;
        self.out_len = 0;
        if (self.out_buf) |buf| {
            allocator.free(buf);
            self.out_buf = null;
        }
    }

    fn queueBytes(self: *ClientSlot, allocator: std.mem.Allocator, data: []const u8) bool {
        if (data.len == 0) return true;
        if (self.out_buf == null) {
            self.out_buf = allocator.alloc(u8, CLIENT_OUT_CAP) catch return false;
            self.out_head = 0;
            self.out_len = 0;
        }
        const buf = self.out_buf.?;
        if (data.len > buf.len - self.out_len) {
            return false;
        }
        const tail = (self.out_head + self.out_len) % buf.len;
        const first = @min(data.len, buf.len - tail);
        @memcpy(buf[tail .. tail + first], data[0..first]);
        const rem = data.len - first;
        if (rem > 0) {
            @memcpy(buf[0..rem], data[first..]);
        }
        self.out_len += data.len;
        return true;
    }

    fn queueFrame(self: *ClientSlot, allocator: std.mem.Allocator, tag: u8, payload: []const u8) bool {
        var hdr: [5]u8 = undefined;
        hdr[0] = tag;
        std.mem.writeInt(u32, hdr[1..5], @intCast(payload.len), .little);
        if (self.out_buf) |buf| {
            if (5 + payload.len > buf.len - self.out_len) return false;
        } else if (5 + payload.len > CLIENT_OUT_CAP) {
            return false;
        }
        if (!self.queueBytes(allocator, &hdr)) return false;
        return self.queueBytes(allocator, payload);
    }

    fn flushOut(self: *ClientSlot) bool {
        const buf = self.out_buf orelse return true;
        while (self.out_len > 0) {
            const chunk = @min(self.out_len, buf.len - self.out_head);
            const n = c.write(self.fd, buf.ptr + self.out_head, chunk);
            if (n < 0) {
                const err = getErrno();
                if (err == .INTR) continue;
                if (err == .AGAIN) return true;
                return false;
            }
            if (n == 0) return false;
            const written: usize = @intCast(n);
            self.out_head = (self.out_head + written) % buf.len;
            self.out_len -= written;
        }
        return true;
    }
};

fn readProcMeta(pty_fd: c_int, child_pid: c.pid_t, cmd_buf: *[64]u8, cwd_buf: *[256]u8) struct { cmd: []const u8, cwd: []const u8 } {
    var target_pid: c.pid_t = tcgetpgrp(pty_fd);
    if (target_pid <= 0) target_pid = child_pid;

    var cmd: []const u8 = "shell";
    var path_buf: [64]u8 = undefined;
    if (std.fmt.bufPrintZ(&path_buf, "/proc/{d}/comm", .{target_pid})) |p| {
        const fd = c.open(p.ptr, .{ .ACCMODE = .RDONLY });
        if (fd >= 0) {
            defer _ = c.close(fd);
            const n = c.read(fd, cmd_buf, cmd_buf.len);
            if (n > 0) {
                cmd = std.mem.trimEnd(u8, cmd_buf[0..@intCast(n)], "\r\n\t ");
            }
        }
    } else |_| {}

    var cwd: []const u8 = "";
    if (std.fmt.bufPrintZ(&path_buf, "/proc/{d}/cwd", .{target_pid})) |p| {
        const n = c.readlink(p.ptr, cwd_buf, cwd_buf.len);
        if (n > 0) {
            cwd = cwd_buf[0..@intCast(n)];
        }
    } else |_| {}

    return .{ .cmd = cmd, .cwd = cwd };
}

fn spawnPtyChild(cols: u16, rows: u16, session_name: []const u8, agent: ?[]const u8) !struct { master_fd: c_int, pid: c.pid_t } {
    const open_flags: c_int = @bitCast(c.O{ .ACCMODE = .RDWR, .NOCTTY = true });
    const master = posix_openpt(open_flags);
    if (master < 0) return error.OpenPtyFailed;
    errdefer _ = c.close(master);

    if (grantpt(master) != 0 or unlockpt(master) != 0) return error.GrantPtyFailed;

    var slave_name_buf: [128]u8 = undefined;
    if (ptsname_r(master, &slave_name_buf, slave_name_buf.len) != 0) return error.PtsNameFailed;

    var ws = c.winsize{
        .row = if (rows > 0) rows else 40,
        .col = if (cols > 0) cols else 120,
        .xpixel = 0,
        .ypixel = 0,
    };
    _ = c.ioctl(master, @intCast(linux.T.IOCSWINSZ), &ws);
    setCloexec(master);

    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = c.setsid();
        const slave_z: [*:0]const u8 = @ptrCast(&slave_name_buf);
        const slave = c.open(slave_z, .{ .ACCMODE = .RDWR });
        if (slave < 0) c._exit(126);
        _ = c.ioctl(slave, @intCast(linux.T.IOCSCTTY), @as(c_int, 0));
        _ = c.ioctl(slave, @intCast(linux.T.IOCSWINSZ), &ws);
        _ = c.dup2(slave, 0);
        _ = c.dup2(slave, 1);
        _ = c.dup2(slave, 2);
        if (slave > 2) _ = c.close(slave);
        _ = c.close(master);

        // Reset signals for child shell/agent
        setSignalHandler(.INT, c.SIG.DFL);
        setSignalHandler(.QUIT, c.SIG.DFL);
        setSignalHandler(.TERM, c.SIG.DFL);
        setSignalHandler(.HUP, c.SIG.DFL);
        setSignalHandler(.PIPE, c.SIG.DFL);
        setSignalHandler(.CHLD, c.SIG.DFL);

        _ = setenv("TERM", "xterm-256color", 1);
        _ = setenv("COLORTERM", "truecolor", 1);
        _ = setenv("IMUX_BACKEND", "native", 1);
        _ = setenv("SKIMUX_BACKEND", "native", 1);
        var sname_z: [130]u8 = undefined;
        if (std.fmt.bufPrintZ(&sname_z, "{s}", .{session_name})) |sz| {
            _ = setenv("IMUX_SESSION", sz.ptr, 1);
            _ = setenv("SKIMUX_SESSION", sz.ptr, 1);
        } else |_| {}

        if (agent) |ag| {
            var ag_z: [64]u8 = undefined;
            if (std.fmt.bufPrintZ(&ag_z, "{s}", .{ag})) |az| {
                const argv = [_:null]?[*:0]const u8{az.ptr};
                _ = execvp(az.ptr, &argv);
            } else |_| {}
            c._exit(127);
        }

        // Launch login shell
        var shell_z: [*:0]const u8 = "/bin/bash";
        if (c.getenv("SHELL")) |sh| {
            if (sh[0] != 0) shell_z = sh;
        }
        const argv_login = [_:null]?[*:0]const u8{ shell_z, "-l" };
        _ = execvp(shell_z, &argv_login);
        const argv_sh = [_:null]?[*:0]const u8{ "/bin/sh", "-l" };
        _ = execvp("/bin/sh", &argv_sh);
        c._exit(127);
    }

    setNonBlocking(master);
    return .{ .master_fd = master, .pid = pid };
}

fn runDaemon(dir: []const u8, initial_name: []const u8, cols: u16, rows: u16, agent: ?[]const u8, ready_fd: c_int) noreturn {
    const gpa = std.heap.c_allocator;

    setSignalHandler(.PIPE, c.SIG.IGN);
    setSignalHandler(.HUP, c.SIG.IGN);
    setSignalHandler(.TERM, handleDaemonStop);

    var sess_name_buf: [130]u8 = undefined;
    var sess_name_len: usize = @min(initial_name.len, 128);
    @memcpy(sess_name_buf[0..sess_name_len], initial_name[0..sess_name_len]);

    var sock_path_buf: [108]u8 = undefined;
    var sock_path = buildSocketPath(&sock_path_buf, dir, sess_name_buf[0..sess_name_len]) orelse {
        _ = c.close(ready_fd);
        c._exit(1);
    };

    const prev_umask = c.umask(0o077);
    const listen_fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (listen_fd < 0) {
        _ = c.umask(prev_umask);
        _ = c.close(ready_fd);
        c._exit(1);
    }
    setCloexec(listen_fd);
    setNonBlocking(listen_fd);

    _ = c.unlink(sock_path.ptr);
    var addr = linux.sockaddr.un{
        .family = c.AF.UNIX,
        .path = std.mem.zeroes([108]u8),
    };
    @memcpy(addr.path[0..sock_path.len], sock_path);
    const addr_len: c.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + sock_path.len + 1);
    if (c.bind(listen_fd, @ptrCast(&addr), addr_len) != 0 or c.listen(listen_fd, 16) != 0) {
        _ = c.umask(prev_umask);
        _ = c.close(listen_fd);
        _ = c.close(ready_fd);
        c._exit(1);
    }
    _ = c.umask(prev_umask);

    const spawned = spawnPtyChild(cols, rows, sess_name_buf[0..sess_name_len], agent) catch {
        _ = c.unlink(sock_path.ptr);
        _ = c.close(listen_fd);
        _ = c.close(ready_fd);
        c._exit(1);
    };
    const pty_fd = spawned.master_fd;
    const child_pid = spawned.pid;

    const cfg = config.loadOrInit(false);
    const ring_cap: usize = @as(usize, @max(256, @min(cfg.scrollback_kb, 8192))) * 1024;
    var normal_ring = RingBuffer.init(gpa, ring_cap) catch {
        _ = c.unlink(sock_path.ptr);
        c._exit(1);
    };
    defer normal_ring.deinit(gpa);
    var alt_ring = RingBuffer.init(gpa, ALT_BUF_CAP) catch {
        _ = c.unlink(sock_path.ptr);
        c._exit(1);
    };
    defer alt_ring.deinit(gpa);
    var tracker = ScreenTracker{
        .normal_ring = &normal_ring,
        .alt_ring = &alt_ring,
    };

    var cur_cols: u16 = if (cols > 0) cols else 120;
    var cur_rows: u16 = if (rows > 0) rows else 40;
    var last_activity: i64 = time(null);

    // Signal parent that socket is bound and PTY is alive!
    const ok_byte = [1]u8{'1'};
    _ = c.write(ready_fd, &ok_byte, 1);
    _ = c.close(ready_fd);

    var clients: [MAX_CLIENTS]ClientSlot = [_]ClientSlot{.{}} ** MAX_CLIENTS;
    var pty_buf: [32768]u8 = undefined;
    var kill_requested = false;
    var exit_code: i32 = 0;

    while (!g_daemon_stop and !kill_requested) {
        var wstatus: c_int = 0;
        const wr = c.waitpid(child_pid, &wstatus, c.W.NOHANG);
        if (wr == child_pid) {
            exit_code = @intCast((wstatus >> 8) & 0xff);
            break;
        }

        var pfds: [2 + MAX_CLIENTS]c.pollfd = undefined;
        var slot_map: [2 + MAX_CLIENTS]usize = undefined;
        var nfds: usize = 0;

        pfds[nfds] = .{ .fd = pty_fd, .events = c.POLL.IN, .revents = 0 };
        nfds += 1;

        pfds[nfds] = .{ .fd = listen_fd, .events = c.POLL.IN, .revents = 0 };
        nfds += 1;

        for (&clients, 0..) |*cl, idx| {
            if (cl.fd < 0) continue;
            var ev: i16 = c.POLL.IN;
            if (cl.out_len > 0) ev |= c.POLL.OUT;
            pfds[nfds] = .{ .fd = cl.fd, .events = ev, .revents = 0 };
            slot_map[nfds] = idx;
            nfds += 1;
        }

        const pr = c.poll(&pfds, @intCast(nfds), 250);
        if (pr < 0) {
            if (getErrno() == .INTR) continue;
            break;
        }
        if (pr == 0) continue;

        // 1. Read from PTY master (bounded per tick so Ctrl-C / client input stays responsive under floods)
        if ((pfds[0].revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0) {
            var pty_eof = false;
            var tick_bytes: usize = 0;
            while (tick_bytes < MAX_PTY_TICK_BYTES) {
                const n = c.read(pty_fd, &pty_buf, pty_buf.len);
                if (n > 0) {
                    const chunk = pty_buf[0..@intCast(n)];
                    tick_bytes += chunk.len;
                    last_activity = time(null);
                    tracker.feed(chunk);
                    for (&clients) |*cl| {
                        if (cl.fd >= 0 and cl.interactive) {
                            if (!cl.queueFrame(gpa, TAG_OUTPUT, chunk)) {
                                cl.close(gpa);
                            } else {
                                _ = cl.flushOut();
                            }
                        }
                    }
                } else if (n == 0) {
                    pty_eof = true;
                    break;
                } else {
                    const err = getErrno();
                    if (err == .INTR) continue;
                    if (err == .AGAIN) break;
                    pty_eof = true;
                    break;
                }
            }
            if (pty_eof) break;
        }

        // 2. Accept new client connections
        if ((pfds[1].revents & c.POLL.IN) != 0) {
            while (true) {
                const cfd = c.accept(listen_fd, null, null);
                if (cfd < 0) break;
                setCloexec(cfd);
                setNonBlocking(cfd);
                var placed = false;
                for (&clients) |*cl| {
                    if (cl.fd < 0) {
                        cl.* = .{ .fd = cfd };
                        placed = true;
                        break;
                    }
                }
                if (!placed) {
                    _ = c.close(cfd);
                }
            }
        }

        // 3. Process client I/O
        var pi: usize = 2;
        while (pi < nfds) : (pi += 1) {
            const idx = slot_map[pi];
            const cl = &clients[idx];
            if (cl.fd < 0) continue;
            const rev = pfds[pi].revents;

            if ((rev & c.POLL.OUT) != 0) {
                if (!cl.flushOut()) {
                    cl.close(gpa);
                    continue;
                }
            }

            if ((rev & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0) {
                var drop = false;
                while (!drop and cl.fd >= 0) {
                    const space = cl.in_buf.len - cl.in_len;
                    if (space == 0) {
                        drop = true;
                        break;
                    }
                    const n = c.read(cl.fd, cl.in_buf[cl.in_len..].ptr, space);
                    if (n > 0) {
                        cl.in_len += @intCast(n);
                        var off: usize = 0;
                        while (cl.in_len - off >= 5) {
                            const tag = cl.in_buf[off];
                            const plen = std.mem.readInt(u32, cl.in_buf[off + 1 ..][0..4], .little);
                            if (plen > cl.in_buf.len - 5) {
                                drop = true;
                                break;
                            }
                            if (cl.in_len - off < 5 + plen) break;
                            const payload = cl.in_buf[off + 5 .. off + 5 + plen];
                            off += 5 + plen;

                            switch (tag) {
                                TAG_HELLO_ATTACH => {
                                    if (payload.len >= 8) {
                                        const req_cols = std.mem.readInt(u16, payload[0..2], .little);
                                        const req_rows = std.mem.readInt(u16, payload[2..4], .little);
                                        const req_replay = std.mem.readInt(u32, payload[4..8], .little);
                                        cl.interactive = true;

                                        const max_frame_payload: usize = CLIENT_OUT_CAP - 16;
                                        const alt_reserve: usize = if (tracker.in_alt_screen) (@min(alt_ring.len, ALT_BUF_CAP) + 16) else 0;
                                        const norm_cap: usize = max_frame_payload -| alt_reserve;
                                        const max_r: usize = @min(
                                            if (req_replay == 0) DEFAULT_REPLAY_BYTES else req_replay,
                                            @as(u32, @intCast(norm_cap)),
                                        );
                                        const tmp = gpa.alloc(u8, max_frame_payload) catch null;
                                        if (tmp) |rbuf| {
                                            defer gpa.free(rbuf);
                                            var rpos: usize = 5; // reserve [flags:1][total:4]
                                            const reset_seq = "\x1b[0m\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?25h";
                                            @memcpy(rbuf[rpos .. rpos + reset_seq.len], reset_seq);
                                            rpos += reset_seq.len;

                                            const norm_avail = @min(max_r -| (reset_seq.len + 32), rbuf.len -| (rpos + alt_reserve));
                                            const norm_slice = normal_ring.copyRecent(rbuf[rpos .. rpos + norm_avail], norm_avail, true);
                                            if (norm_slice.len > 0) {
                                                std.mem.copyForwards(u8, rbuf[rpos .. rpos + norm_slice.len], norm_slice);
                                                rpos += norm_slice.len;
                                            }
                                            var flags: u8 = 0;
                                            if (tracker.in_alt_screen) {
                                                flags |= REPLAY_FLAG_ALT_SCREEN;
                                                const enter_alt = "\x1b[?1049h";
                                                if (rpos + enter_alt.len < rbuf.len) {
                                                    @memcpy(rbuf[rpos .. rpos + enter_alt.len], enter_alt);
                                                    rpos += enter_alt.len;
                                                }
                                                const alt_avail = @min(alt_ring.len, rbuf.len - rpos);
                                                if (alt_avail > 0) {
                                                    const alt_slice = alt_ring.copyRecent(rbuf[rpos .. rpos + alt_avail], alt_avail, false);
                                                    std.mem.copyForwards(u8, rbuf[rpos .. rpos + alt_slice.len], alt_slice);
                                                    rpos += alt_slice.len;
                                                }
                                            }
                                            rbuf[0] = flags;
                                            std.mem.writeInt(u32, rbuf[1..5], @intCast(@min(normal_ring.len, std.math.maxInt(u32))), .little);
                                            _ = cl.queueFrame(gpa, TAG_REPLAY, rbuf[0..rpos]);
                                            _ = cl.flushOut();
                                        }

                                        if (req_cols >= 10 and req_rows >= 3) {
                                            const size_changed = (req_cols != cur_cols or req_rows != cur_rows);
                                            cur_cols = req_cols;
                                            cur_rows = req_rows;
                                            var ws = c.winsize{
                                                .row = cur_rows,
                                                .col = cur_cols,
                                                .xpixel = 0,
                                                .ypixel = 0,
                                            };
                                            _ = c.ioctl(pty_fd, @intCast(linux.T.IOCSWINSZ), &ws);
                                            if (size_changed or tracker.in_alt_screen) {
                                                const pgrp = tcgetpgrp(pty_fd);
                                                if (pgrp > 0) _ = c.kill(-pgrp, .WINCH);
                                            }
                                        }
                                    }
                                },
                                TAG_INPUT => {
                                    if (payload.len > 0) {
                                        last_activity = time(null);
                                        _ = writeAll(pty_fd, payload);
                                    }
                                },
                                TAG_SEND => {
                                    if (payload.len > 0) {
                                        last_activity = time(null);
                                        _ = writeAll(pty_fd, payload);
                                    }
                                    _ = cl.queueFrame(gpa, TAG_OK, "");
                                    _ = cl.flushOut();
                                    drop = true;
                                },
                                TAG_RESIZE => {
                                    if (payload.len >= 4) {
                                        const req_cols = std.mem.readInt(u16, payload[0..2], .little);
                                        const req_rows = std.mem.readInt(u16, payload[2..4], .little);
                                        if (req_cols >= 10 and req_rows >= 3 and (req_cols != cur_cols or req_rows != cur_rows)) {
                                            cur_cols = req_cols;
                                            cur_rows = req_rows;
                                            var ws = c.winsize{
                                                .row = cur_rows,
                                                .col = cur_cols,
                                                .xpixel = 0,
                                                .ypixel = 0,
                                            };
                                            _ = c.ioctl(pty_fd, @intCast(linux.T.IOCSWINSZ), &ws);
                                        }
                                    }
                                },
                                TAG_DETACH => {
                                    drop = true;
                                },
                                TAG_DETACH_ALL => {
                                    for (&clients, 0..) |*other, oidx| {
                                        if (oidx != idx and other.fd >= 0 and other.interactive) {
                                            other.close(gpa);
                                        }
                                    }
                                    _ = cl.queueFrame(gpa, TAG_OK, "");
                                    _ = cl.flushOut();
                                    drop = true;
                                },
                                TAG_INFO => {
                                    var attached_count: usize = 0;
                                    for (&clients) |*other| {
                                        if (other.fd >= 0 and other.interactive) attached_count += 1;
                                    }
                                    var cmd_buf: [64]u8 = undefined;
                                    var cwd_buf: [256]u8 = undefined;
                                    const meta = readProcMeta(pty_fd, child_pid, &cmd_buf, &cwd_buf);
                                    var info_buf: [512]u8 = undefined;
                                    const info_line = std.fmt.bufPrint(
                                        &info_buf,
                                        "{s}\t1\t{d}\t{d}\t{s}\t{s}\t{d}\t{d}\t{d}\t{d}\t{d}",
                                        .{
                                            sess_name_buf[0..sess_name_len],
                                            attached_count,
                                            last_activity,
                                            meta.cmd,
                                            meta.cwd,
                                            normal_ring.len,
                                            @as(u8, if (tracker.in_alt_screen) 1 else 0),
                                            cur_cols,
                                            cur_rows,
                                            child_pid,
                                        },
                                    ) catch "";
                                    _ = cl.queueFrame(gpa, TAG_INFO_DATA, info_line);
                                    _ = cl.flushOut();
                                    drop = true;
                                },
                                TAG_HISTORY => {
                                    var max_lines: u32 = 1000;
                                    var include_ansi = false;
                                    if (payload.len >= 4) {
                                        max_lines = std.mem.readInt(u32, payload[0..4], .little);
                                        if (max_lines == 0 or max_lines > 20000) max_lines = 1000;
                                    }
                                    if (payload.len >= 5) {
                                        include_ansi = (payload[4] & 1) != 0;
                                    }
                                    if (gpa.alloc(u8, normal_ring.data.len)) |raw_copy| {
                                        defer gpa.free(raw_copy);
                                        const slice = normal_ring.copyRecent(raw_copy, normal_ring.data.len, true);
                                        if (include_ansi) {
                                            const send_slice = if (slice.len > 256 * 1024) slice[slice.len - 256 * 1024 ..] else slice;
                                            _ = cl.queueFrame(gpa, TAG_HISTORY_DATA, send_slice);
                                        } else if (extractPlainHistory(gpa, slice, max_lines)) |plain| {
                                            defer gpa.free(plain);
                                            const send_slice = if (plain.len > 256 * 1024) plain[plain.len - 256 * 1024 ..] else plain;
                                            _ = cl.queueFrame(gpa, TAG_HISTORY_DATA, send_slice);
                                        } else |_| {
                                            _ = cl.queueFrame(gpa, TAG_HISTORY_DATA, "");
                                        }
                                    } else |_| {
                                        _ = cl.queueFrame(gpa, TAG_HISTORY_DATA, "");
                                    }
                                    _ = cl.flushOut();
                                    drop = true;
                                },
                                TAG_RENAME => {
                                    if (!validSessionName(payload)) {
                                        _ = cl.queueFrame(gpa, TAG_ERR, "invalid session name");
                                    } else {
                                        var new_path_buf: [108]u8 = undefined;
                                        if (buildSocketPath(&new_path_buf, dir, payload)) |new_path| {
                                            if (access(new_path.ptr, 0) == 0) {
                                                _ = cl.queueFrame(gpa, TAG_ERR, "session already exists");
                                            } else if (c.rename(sock_path.ptr, new_path.ptr) == 0) {
                                                sess_name_len = payload.len;
                                                @memcpy(sess_name_buf[0..sess_name_len], payload);
                                                sock_path = buildSocketPath(&sock_path_buf, dir, sess_name_buf[0..sess_name_len]).?;
                                                _ = cl.queueFrame(gpa, TAG_OK, "");
                                            } else {
                                                _ = cl.queueFrame(gpa, TAG_ERR, "rename failed");
                                            }
                                        } else {
                                            _ = cl.queueFrame(gpa, TAG_ERR, "socket path too long");
                                        }
                                    }
                                    _ = cl.flushOut();
                                    drop = true;
                                },
                                TAG_KILL => {
                                    _ = cl.queueFrame(gpa, TAG_OK, "");
                                    _ = cl.flushOut();
                                    kill_requested = true;
                                    drop = true;
                                },
                                else => {
                                    drop = true;
                                },
                            }
                        }
                        if (off > 0) {
                            const rem = cl.in_len - off;
                            if (rem > 0) {
                                std.mem.copyForwards(u8, cl.in_buf[0..rem], cl.in_buf[off..cl.in_len]);
                            }
                            cl.in_len = rem;
                        }
                    } else if (n == 0) {
                        drop = true;
                    } else {
                        const err = getErrno();
                        if (err == .INTR) continue;
                        if (err == .AGAIN) break;
                        drop = true;
                    }
                }
                if (drop) {
                    if (cl.out_len > 0) {
                        var tries: usize = 0;
                        while (cl.out_len > 0 and tries < 20) : (tries += 1) {
                            if (!cl.flushOut()) break;
                            if (cl.out_len > 0) {
                                var wpfd = [1]c.pollfd{.{ .fd = cl.fd, .events = c.POLL.OUT, .revents = 0 }};
                                _ = c.poll(&wpfd, 1, 20);
                            }
                        }
                    }
                    cl.close(gpa);
                }
            }
        }
    }

    var exit_payload: [4]u8 = undefined;
    std.mem.writeInt(i32, &exit_payload, exit_code, .little);
    for (&clients) |*cl| {
        if (cl.fd >= 0 and cl.interactive) {
            _ = cl.queueFrame(gpa, TAG_EXIT, &exit_payload);
            _ = cl.flushOut();
        }
        cl.close(gpa);
    }

    _ = c.kill(-child_pid, .HUP);
    _ = c.kill(-child_pid, .TERM);
    _ = c.close(pty_fd);
    _ = c.close(listen_fd);
    _ = c.unlink(sock_path.ptr);
    c._exit(0);
}

fn ensureSessionStarted(dir: []const u8, sock_path: [:0]const u8, name: []const u8, cols: u16, rows: u16, agent: ?[]const u8) c_int {
    const existing = connectSocket(sock_path);
    if (existing >= 0) return existing;

    _ = c.unlink(sock_path.ptr);

    var pipe_fds: [2]c_int = undefined;
    if (c.pipe(&pipe_fds) != 0) return -1;
    setCloexec(pipe_fds[0]);
    setCloexec(pipe_fds[1]);

    const pid1 = c.fork();
    if (pid1 < 0) {
        _ = c.close(pipe_fds[0]);
        _ = c.close(pipe_fds[1]);
        return -1;
    }
    if (pid1 == 0) {
        _ = c.close(pipe_fds[0]);
        _ = c.setsid();
        const pid2 = c.fork();
        if (pid2 < 0) c._exit(1);
        if (pid2 > 0) c._exit(0);

        const devnull = c.open("/dev/null", .{ .ACCMODE = .RDWR });
        if (devnull >= 0) {
            _ = c.dup2(devnull, 0);
            _ = c.dup2(devnull, 1);
            _ = c.dup2(devnull, 2);
            if (devnull > 2) _ = c.close(devnull);
        }
        runDaemon(dir, name, cols, rows, agent, pipe_fds[1]);
    }

    _ = c.close(pipe_fds[1]);
    var wstatus: c_int = 0;
    _ = c.waitpid(pid1, &wstatus, 0);

    var ready_byte: [1]u8 = undefined;
    const got_ready = readExact(pipe_fds[0], &ready_byte, 3000);
    _ = c.close(pipe_fds[0]);
    if (!got_ready or ready_byte[0] != '1') return -1;

    return connectSocket(sock_path);
}

fn queryWinsize() struct { cols: u16, rows: u16 } {
    var ws: c.winsize = std.mem.zeroes(c.winsize);
    if (c.ioctl(0, @intCast(linux.T.IOCGWINSZ), &ws) == 0 and ws.col >= 10 and ws.row >= 3) {
        return .{ .cols = ws.col, .rows = ws.row };
    }
    if (c.ioctl(1, @intCast(linux.T.IOCGWINSZ), &ws) == 0 and ws.col >= 10 and ws.row >= 3) {
        return .{ .cols = ws.col, .rows = ws.row };
    }
    return .{ .cols = 120, .rows = 40 };
}

fn getReplayBytesFromEnv() u32 {
    if (c.getenv("IMUX_REPLAY_BYTES")) |raw| {
        const s = std.mem.span(raw);
        if (std.fmt.parseInt(u32, s, 10)) |v| {
            return @min(v, @as(u32, CLIENT_OUT_CAP - 64));
        } else |_| {}
    }
    if (c.getenv("SKIMUX_REPLAY_BYTES")) |raw| {
        const s = std.mem.span(raw);
        if (std.fmt.parseInt(u32, s, 10)) |v| {
            return @min(v, @as(u32, CLIENT_OUT_CAP - 64));
        } else |_| {}
    }
    return DEFAULT_REPLAY_BYTES;
}

pub fn cmdAttach(name: []const u8, agent: ?[]const u8) u8 {
    var cfg = config.loadOrInit(false);
    var dir_buf: [256]u8 = undefined;
    const dir = getSocketDir(&dir_buf) orelse return 2;
    if (!ensureSocketDir(dir.ptr)) {
        _ = writeAll(2, "imux: cannot create socket directory\n");
        return 1;
    }
    var sock_buf: [108]u8 = undefined;
    const sock_path = buildSocketPath(&sock_buf, dir, name) orelse {
        _ = writeAll(2, "imux: socket path too long\n");
        return 2;
    };

    const sz = queryWinsize();
    const sock_fd = ensureSessionStarted(dir, sock_path, name, sz.cols, sz.rows, agent);
    if (sock_fd < 0) {
        _ = writeAll(2, "imux: failed to start or attach native session\n");
        return 1;
    }
    defer _ = c.close(sock_fd);

    var hello: [8]u8 = undefined;
    std.mem.writeInt(u16, hello[0..2], sz.cols, .little);
    std.mem.writeInt(u16, hello[2..4], sz.rows, .little);
    std.mem.writeInt(u32, hello[4..8], getReplayBytesFromEnv(), .little);
    if (!sendFrame(sock_fd, TAG_HELLO_ATTACH, &hello)) {
        _ = writeAll(2, "imux: handshake failed\n");
        return 1;
    }

    var orig_termios: c.termios = undefined;
    const is_tty = (c.isatty(0) == 1);
    var raw_enabled = false;
    if (is_tty and c.tcgetattr(0, &orig_termios) == 0) {
        var raw = orig_termios;
        cfmakeraw(&raw);
        if (c.tcsetattr(0, .NOW, &raw) == 0) {
            raw_enabled = true;
        }
    }
    defer if (raw_enabled) {
        _ = c.tcsetattr(0, .NOW, &orig_termios);
    };

    var sig_pipe: [2]c_int = .{ -1, -1 };
    if (c.pipe(&sig_pipe) == 0) {
        setNonBlocking(sig_pipe[0]);
        setNonBlocking(sig_pipe[1]);
        setCloexec(sig_pipe[0]);
        setCloexec(sig_pipe[1]);
        g_sig_pipe_write = sig_pipe[1];
    }
    defer {
        g_sig_pipe_write = -1;
        if (sig_pipe[0] >= 0) _ = c.close(sig_pipe[0]);
        if (sig_pipe[1] >= 0) _ = c.close(sig_pipe[1]);
    }
    g_term_requested = false;
    g_winch_requested = false;
    setSignalHandler(.PIPE, c.SIG.IGN);
    setSignalHandler(.WINCH, handleWinch);
    setSignalHandler(.HUP, handleTerm);
    setSignalHandler(.TERM, handleTerm);

    const gpa = std.heap.c_allocator;
    var rx_buf: std.ArrayList(u8) = .empty;
    defer rx_buf.deinit(gpa);
    rx_buf.ensureTotalCapacity(gpa, 65536) catch return 1;

    var read_chunk: [65536]u8 = undefined;
    var stdin_buf: [4096]u8 = undefined;
    var pending_prefix: ?u8 = null;
    var exit_status: u8 = 0;

    while (!g_term_requested) {
        var pfds: [3]c.pollfd = undefined;
        var nfds: usize = 0;

        pfds[nfds] = .{ .fd = sock_fd, .events = c.POLL.IN, .revents = 0 };
        const sock_i = nfds;
        nfds += 1;

        pfds[nfds] = .{ .fd = 0, .events = c.POLL.IN, .revents = 0 };
        const stdin_i = nfds;
        nfds += 1;

        var sig_i: usize = 99;
        if (sig_pipe[0] >= 0) {
            pfds[nfds] = .{ .fd = sig_pipe[0], .events = c.POLL.IN, .revents = 0 };
            sig_i = nfds;
            nfds += 1;
        }

        const pr = c.poll(&pfds, @intCast(nfds), -1);
        if (pr < 0) {
            if (getErrno() == .INTR) continue;
            break;
        }

        if (sig_i < nfds and (pfds[sig_i].revents & c.POLL.IN) != 0) {
            var drain: [64]u8 = undefined;
            while (c.read(sig_pipe[0], &drain, drain.len) > 0) {}
        }
        if (g_term_requested) {
            _ = sendFrame(sock_fd, TAG_DETACH, "");
            break;
        }
        if (g_winch_requested) {
            g_winch_requested = false;
            const nsz = queryWinsize();
            var rpay: [4]u8 = undefined;
            std.mem.writeInt(u16, rpay[0..2], nsz.cols, .little);
            std.mem.writeInt(u16, rpay[2..4], nsz.rows, .little);
            _ = sendFrame(sock_fd, TAG_RESIZE, &rpay);
        }

        if ((pfds[sock_i].revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0) {
            const n = c.read(sock_fd, &read_chunk, read_chunk.len);
            if (n <= 0) break;
            rx_buf.appendSlice(gpa, read_chunk[0..@intCast(n)]) catch break;

            var off: usize = 0;
            var done = false;
            while (rx_buf.items.len - off >= 5) {
                const tag = rx_buf.items[off];
                const plen = std.mem.readInt(u32, rx_buf.items[off + 1 ..][0..4], .little);
                if (plen > MAX_FRAME_LEN) {
                    done = true;
                    break;
                }
                if (rx_buf.items.len - off < 5 + plen) break;
                const payload = rx_buf.items[off + 5 .. off + 5 + plen];
                off += 5 + plen;

                switch (tag) {
                    TAG_REPLAY => {
                        if (payload.len > 5) {
                            _ = writeAll(1, payload[5..]);
                        }
                    },
                    TAG_OUTPUT => {
                        if (payload.len > 0) {
                            _ = writeAll(1, payload);
                        }
                    },
                    TAG_EXIT => {
                        if (payload.len >= 4) {
                            const code = std.mem.readInt(i32, payload[0..4], .little);
                            exit_status = @intCast(@as(u32, @bitCast(code)) & 0xff);
                        }
                        done = true;
                        break;
                    },
                    else => {},
                }
            }
            if (off > 0) {
                const rem = rx_buf.items.len - off;
                if (rem > 0) {
                    std.mem.copyForwards(u8, rx_buf.items[0..rem], rx_buf.items[off..rx_buf.items.len]);
                }
                rx_buf.items.len = rem;
            }
            if (done) break;
        }

        if ((pfds[stdin_i].revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0) {
            const n = c.read(0, &stdin_buf, stdin_buf.len);
            if (n <= 0) {
                _ = sendFrame(sock_fd, TAG_DETACH, "");
                break;
            }
            const raw_in = stdin_buf[0..@intCast(n)];
            var out_in: [8192]u8 = undefined;
            var out_len: usize = 0;
            var detach_now = false;

            for (raw_in) |b| {
                if (pending_prefix) |pfx| {
                    pending_prefix = null;
                    if (b == cfg.key_detach or (std.ascii.isAlphabetic(cfg.key_detach) and std.ascii.toLower(b) == std.ascii.toLower(cfg.key_detach))) {
                        detach_now = true;
                        break;
                    } else if (b == cfg.key_reload and pfx == cfg.prefix) {
                        cfg = config.loadOrInit(false);
                    } else if (b == pfx) {
                        out_in[out_len] = pfx;
                        out_len += 1;
                    } else {
                        out_in[out_len] = pfx;
                        out_len += 1;
                        out_in[out_len] = b;
                        out_len += 1;
                    }
                } else if (is_tty and (b == cfg.prefix or b == cfg.prefix2 or b == 0x1c)) {
                    pending_prefix = b;
                } else {
                    out_in[out_len] = b;
                    out_len += 1;
                }
            }

            if (out_len > 0) {
                if (!sendFrame(sock_fd, TAG_INPUT, out_in[0..out_len])) break;
            }
            if (detach_now) {
                _ = sendFrame(sock_fd, TAG_DETACH, "");
                break;
            }
        }
    }

    return exit_status;
}

pub fn cmdConfig(force_init: bool) u8 {
    const cfg = config.loadOrInit(force_init);
    var out_buf: [2048]u8 = undefined;
    const serialized = config.serializeConfig(&out_buf, &cfg);
    if (serialized.len > 0) {
        _ = writeAll(1, serialized);
    }
    return 0;
}

pub fn nextAutoSessionName(buf: *[32]u8) []const u8 {
    var dir_buf: [256]u8 = undefined;
    const dir = getSocketDir(&dir_buf) orelse return "main";
    var idx: u32 = 1;
    while (idx < 999) : (idx += 1) {
        const candidate = if (idx == 1)
            (std.fmt.bufPrint(buf, "main", .{}) catch return "main")
        else
            (std.fmt.bufPrint(buf, "s{d}", .{idx}) catch return "main");
        var sock_buf: [108]u8 = undefined;
        const sock_path = buildSocketPath(&sock_buf, dir, candidate) orelse return candidate;
        const fd = connectSocket(sock_path);
        if (fd < 0) return candidate;
        _ = c.close(fd);
    }
    return "main";
}

fn rpcCall(sock_path: [:0]const u8, req_tag: u8, req_payload: []const u8, allocator: std.mem.Allocator) ?struct { tag: u8, data: []u8 } {
    const fd = connectSocket(sock_path);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    if (!sendFrame(fd, req_tag, req_payload)) return null;

    var hdr: [5]u8 = undefined;
    if (!readExact(fd, &hdr, 3000)) return null;
    const tag = hdr[0];
    const plen = std.mem.readInt(u32, hdr[1..5], .little);
    if (plen > MAX_FRAME_LEN) return null;
    const data = allocator.alloc(u8, plen) catch return null;
    if (plen > 0 and !readExact(fd, data, 3000)) {
        allocator.free(data);
        return null;
    }
    return .{ .tag = tag, .data = data };
}

pub fn cmdLs() u8 {
    var dir_buf: [256]u8 = undefined;
    const dir = getSocketDir(&dir_buf) orelse return 0;
    const dp = c.opendir(dir.ptr) orelse return 0;
    defer _ = c.closedir(dp);

    const gpa = std.heap.c_allocator;
    while (c.readdir(dp)) |entry| {
        const dname = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
        if (!std.mem.endsWith(u8, dname, ".sock")) continue;
        const sname = dname[0 .. dname.len - 5];
        if (!validSessionName(sname)) continue;
        var sock_buf: [108]u8 = undefined;
        const sock_path = buildSocketPath(&sock_buf, dir, sname) orelse continue;

        if (rpcCall(sock_path, TAG_INFO, "", gpa)) |resp| {
            defer gpa.free(resp.data);
            if (resp.tag == TAG_INFO_DATA and resp.data.len > 0) {
                var field_count: usize = 0;
                var end_idx: usize = resp.data.len;
                for (resp.data, 0..) |ch, idx| {
                    if (ch == '\t') {
                        field_count += 1;
                        if (field_count == 6) {
                            end_idx = idx;
                            break;
                        }
                    }
                }
                _ = writeAll(1, resp.data[0..end_idx]);
                _ = writeAll(1, "\n");
            }
        } else {
            _ = c.unlink(sock_path.ptr);
        }
    }
    return 0;
}

pub fn cmdInfo(name: []const u8) u8 {
    var dir_buf: [256]u8 = undefined;
    const dir = getSocketDir(&dir_buf) orelse return 1;
    var sock_buf: [108]u8 = undefined;
    const sock_path = buildSocketPath(&sock_buf, dir, name) orelse return 2;
    const gpa = std.heap.c_allocator;
    const resp = rpcCall(sock_path, TAG_INFO, "", gpa) orelse {
        _ = writeAll(2, "imux: session not found\n");
        return 1;
    };
    defer gpa.free(resp.data);
    if (resp.tag != TAG_INFO_DATA) return 1;
    _ = writeAll(1, resp.data);
    _ = writeAll(1, "\n");
    return 0;
}

pub fn cmdHistory(name: []const u8, lines: u32, include_ansi: bool) u8 {
    var dir_buf: [256]u8 = undefined;
    const dir = getSocketDir(&dir_buf) orelse return 1;
    var sock_buf: [108]u8 = undefined;
    const sock_path = buildSocketPath(&sock_buf, dir, name) orelse return 2;
    const gpa = std.heap.c_allocator;
    var req: [5]u8 = undefined;
    std.mem.writeInt(u32, req[0..4], lines, .little);
    req[4] = if (include_ansi) 1 else 0;
    const resp = rpcCall(sock_path, TAG_HISTORY, &req, gpa) orelse {
        _ = writeAll(2, "imux: session not found\n");
        return 1;
    };
    defer gpa.free(resp.data);
    if (resp.tag != TAG_HISTORY_DATA) return 1;
    _ = writeAll(1, resp.data);
    return 0;
}

pub fn cmdKill(name: []const u8) u8 {
    var dir_buf: [256]u8 = undefined;
    const dir = getSocketDir(&dir_buf) orelse return 1;
    var sock_buf: [108]u8 = undefined;
    const sock_path = buildSocketPath(&sock_buf, dir, name) orelse return 2;
    const gpa = std.heap.c_allocator;
    const resp = rpcCall(sock_path, TAG_KILL, "", gpa) orelse {
        _ = c.unlink(sock_path.ptr);
        _ = writeAll(2, "imux: session not found\n");
        return 1;
    };
    defer gpa.free(resp.data);
    return if (resp.tag == TAG_OK) 0 else 1;
}

pub fn cmdRename(old_name: []const u8, new_name: []const u8) u8 {
    var dir_buf: [256]u8 = undefined;
    const dir = getSocketDir(&dir_buf) orelse return 1;
    var sock_buf: [108]u8 = undefined;
    const sock_path = buildSocketPath(&sock_buf, dir, old_name) orelse return 2;
    const gpa = std.heap.c_allocator;
    const resp = rpcCall(sock_path, TAG_RENAME, new_name, gpa) orelse {
        _ = writeAll(2, "imux: session not found\n");
        return 1;
    };
    defer gpa.free(resp.data);
    if (resp.tag == TAG_OK) return 0;
    if (resp.data.len > 0) {
        _ = writeAll(2, "imux: ");
        _ = writeAll(2, resp.data);
        _ = writeAll(2, "\n");
    }
    return 1;
}

pub fn cmdSend(name: []const u8, text: []const u8) u8 {
    var dir_buf: [256]u8 = undefined;
    const dir = getSocketDir(&dir_buf) orelse return 1;
    var sock_buf: [108]u8 = undefined;
    const sock_path = buildSocketPath(&sock_buf, dir, name) orelse return 2;
    const gpa = std.heap.c_allocator;
    const resp = rpcCall(sock_path, TAG_SEND, text, gpa) orelse {
        _ = writeAll(2, "imux: session not found\n");
        return 1;
    };
    defer gpa.free(resp.data);
    return if (resp.tag == TAG_OK) 0 else 1;
}

pub fn cmdDetach(name: []const u8) u8 {
    var dir_buf: [256]u8 = undefined;
    const dir = getSocketDir(&dir_buf) orelse return 1;
    var sock_buf: [108]u8 = undefined;
    const sock_path = buildSocketPath(&sock_buf, dir, name) orelse return 2;
    const gpa = std.heap.c_allocator;
    const resp = rpcCall(sock_path, TAG_DETACH_ALL, "", gpa) orelse {
        _ = writeAll(2, "imux: session not found\n");
        return 1;
    };
    defer gpa.free(resp.data);
    return if (resp.tag == TAG_OK) 0 else 1;
}
