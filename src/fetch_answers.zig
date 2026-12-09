const std = @import("std");

const Target = struct {
    year: []const u8,
    day: usize,
    answer_path: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;

    const args = try init.minimal.args.toSlice(arena);

    var refresh = false;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--refresh")) {
            refresh = true;
        }
    }

    var pending: std.ArrayList(Target) = .empty;
    defer pending.deinit(gpa);

    const cwd = std.Io.Dir.cwd();

    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--refresh")) continue;

        const colon = std.mem.indexOfScalar(u8, arg, ':') orelse {
            std.debug.print("Invalid target '{s}', expected <year>:<day>\n", .{arg});
            return error.InvalidTarget;
        };
        const year = arg[0..colon];
        const day = try std.fmt.parseUnsigned(usize, arg[colon + 1 ..], 10);

        const answer_path = try std.fmt.allocPrint(arena, "input/{s}/day{d:0>2}_answers.txt", .{ year, day });
        if (!refresh) {
            if (cwd.access(io, answer_path, .{})) |_| {
                continue;
            } else |err| {
                if (err != error.FileNotFound) return err;
            }
        }

        try pending.append(gpa, .{
            .year = year,
            .day = day,
            .answer_path = answer_path,
        });
    }

    if (pending.items.len == 0) return;

    const token = env.get("AOC_TOKEN") orelse {
        std.debug.print("Error: AOC_TOKEN environment variable not set (needed to fetch missing answer files)\n", .{});
        return error.MissingToken;
    };
    const user_agent = env.get("AOC_USER_AGENT") orelse "zadvent-verify";

    const session_cookie = try std.fmt.allocPrint(arena, "session={s}", .{token});

    for (pending.items, 0..) |target, idx| {
        if (idx > 0) {
            try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(250), .awake);
        }

        try fetchAnswersForDay(gpa, arena, io, target, session_cookie, user_agent);
    }
}

fn fetchAnswersForDay(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    target: Target,
    session_cookie: []const u8,
    user_agent: []const u8,
) !void {
    const url_str = try std.fmt.allocPrint(arena, "https://adventofcode.com/{s}/day/{d}", .{ target.year, target.day });
    const argv = &[_][]const u8{ "curl", "-sS", "--fail", "-A", user_agent, "-b", session_cookie, url_str };

    const result = try std.process.run(gpa, io, .{ .argv = argv });
    defer {
        gpa.free(result.stdout);
        gpa.free(result.stderr);
    }

    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("Error fetching {s} day {d:0>2}: {s}\n", .{ target.year, target.day, result.stderr });
        return error.CurlError;
    }

    if (result.stdout.len == 0) {
        std.debug.print("Error: empty response for {s} day {d:0>2}\n", .{ target.year, target.day });
        return error.EmptyResponse;
    }

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);

    const prefix = "Your puzzle answer was <code>";
    const suffix = "</code>";
    var search_pos: usize = 0;
    var count: usize = 0;

    while (std.mem.indexOfPos(u8, result.stdout, search_pos, prefix)) |start_idx| {
        const val_start = start_idx + prefix.len;
        const val_end = std.mem.indexOfPos(u8, result.stdout, val_start, suffix) orelse break;
        const answer = result.stdout[val_start..val_end];
        try content.appendSlice(gpa, answer);
        try content.append(gpa, '\n');
        count += 1;
        search_pos = val_end + suffix.len;
    }

    const cwd = std.Io.Dir.cwd();
    const output_dir = try std.fmt.allocPrint(arena, "input/{s}", .{target.year});
    try cwd.createDirPath(io, output_dir);

    var file = try cwd.createFile(io, target.answer_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, content.items);

    std.debug.print("Fetched {d} answer(s) for {s} day {d:0>2} -> {s}\n", .{ count, target.year, target.day, target.answer_path });
}
