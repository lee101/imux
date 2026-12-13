const std = @import("std");
const Arg = [*:0]const u8;
extern "c" fn execvp(file: Arg, argv: [*:null]const ?Arg) c_int;
extern "c" fn write(fd: c_int, bytes: [*]const u8, len: usize) isize;

fn fail(msg: []const u8) u8 {
    _ = write(2, msg.ptr, msg.len);
    return 2;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    const argc = argv.len;
    const usage = "usage: skimux attach NAME [codex|agy|op|di] | history NAME\n";
    if (argc < 3 or argc > 4) return fail(usage);
    const op = std.mem.span(argv[1]);
    const name = std.mem.span(argv[2]);
    if (name.len == 0 or name.len > 128 or name[0] == '-') return fail(usage);
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return fail(usage);
    }

    if (std.mem.eql(u8, op, "history") and argc == 3) {
        var buf: [130]u8 = undefined;
        const target = std.fmt.bufPrintZ(&buf, "={s}:", .{name}) catch return fail(usage);
        _ = execvp("tmux", &.{ "tmux", "capture-pane", "-p", "-S", "-1000", "-t", target.ptr, null });
    } else if (std.mem.eql(u8, op, "attach")) {
        const base = [_]?Arg{ "tmux", "new-session", "-A", "-s", argv[2] };
        const settings = [_:null]?Arg{ ";", "set-option", "mouse", "on", ";", "set-option", "set-clipboard", "on" };
        if (argc == 4) {
            const agent = std.mem.span(argv[3]);
            for ([_][]const u8{ "codex", "agy", "op", "di" }) |allowed| {
                if (std.mem.eql(u8, agent, allowed)) break;
            } else return fail(usage);
            const args = base ++ [_]?Arg{argv[3]} ++ settings;
            _ = execvp("tmux", &args);
        } else {
            const args = base ++ settings;
            _ = execvp("tmux", &args);
        }
    } else return fail(usage);
    return fail("skimux: cannot execute tmux\n");
}
