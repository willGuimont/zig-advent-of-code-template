const std = @import("std");

pub const current_year = "2026";

fn maxDayForYear(year: usize) usize {
    return if (year >= 2025) 12 else 25;
}

fn hasPart2(year: usize, day: usize) bool {
    return day < maxDayForYear(year);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const run_step = b.step("solve", "Run and print solution(s)");
    const verify_step = b.step("verify", "Verify solution(s) against cached official AoC answers");
    const fetch_answers_step = b.step("fetch-answers", "Fetch and cache official AoC answers");
    const test_step = b.step("test", "Run unit tests for solution(s)");
    const test_lib_step = b.step("test-lib", "Run unit tests for lib modules");

    const days_option = b.option([]const u8, "days", "Solution day(s), e.g. '5', '1..7', '..12' (end-inclusive)");
    const year_option_raw = b.option([]const u8, "year", b.fmt("Solution directory (default: {s})", .{current_year}));
    const year_option = year_option_raw orelse current_year;
    const timer = b.option(bool, "time", "Print performance time of each solution (default: true)") orelse true;
    const color = b.option(bool, "color", "Print ANSI color-coded output (default: true)") orelse true;
    const part = b.option([]const u8, "part", "Select which solution part to run ('1','2','both')") orelse "both";
    const input_kind = b.option([]const u8, "input", "Which inputs to run ('example','real','both')") orelse "both";
    const refresh_answers = b.option(bool, "refresh", "Re-fetch cached AoC answer files (default: false)") orelse false;

    const allocator = b.allocator;
    const io = b.graph.io;

    var days_to_generate: []usize = &[_]usize{};
    if (days_option) |days_str| {
        const parsed = parseIntRange(allocator, days_str, usize) catch {
            run_step.dependOn(&b.addFail("Invalid range string for -Ddays").step);
            test_step.dependOn(&b.addFail("Invalid range string for -Ddays").step);
            return;
        };
        days_to_generate = parsed;
    }

    const write_runner = b.addWriteFiles();
    const runner_path = write_runner.add("aoc_runner.zig", buildRunnerSource(allocator, year_option, days_to_generate, timer, color, part, input_kind));

    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });

    const runner_mod = b.createModule(.{
        .root_source_file = runner_path,
        .target = target,
        .optimize = optimize,
    });
    runner_mod.addImport("lib", lib_mod);

    // lib tests
    const lib_test = b.addTest(.{ .name = "lib-test", .root_module = lib_mod });
    test_lib_step.dependOn(&b.addRunArtifact(lib_test).step);

    const runner_exe = b.addExecutable(.{ .name = "advent-of-code", .root_module = runner_mod });
    runner_exe.step.dependOn(&write_runner.step);
    b.installArtifact(runner_exe);

    // ZLS check step
    const runner_check = b.addExecutable(.{ .name = "advent-of-code-check", .root_module = runner_mod });
    runner_check.step.dependOn(&write_runner.step);
    const check_step = b.step("check", "Check if advent-of-code builds (for ZLS)");
    check_step.dependOn(&runner_check.step);

    // Register every existing day file of the selected year as a module importing `lib`,
    // regardless of -Ddays, so ZLS can resolve `@import("lib")` in them.
    // Zig caches the configure phase; declare the directory listing as an input so
    // adding a new dayNN.zig re-runs configuration instead of reusing a stale one.
    b.dependOnDirectoryContents(b.path("src"));
    if (std.Io.Dir.cwd().openDir(io, b.fmt("src/{s}", .{year_option}), .{ .iterate = true })) |year_dir| {
        defer year_dir.close(io);
        b.dependOnDirectoryContents(b.path(b.fmt("src/{s}", .{year_option})));
        var it = year_dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
            const check_mod = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/{s}/{s}", .{ year_option, entry.name })),
                .target = target,
                .optimize = optimize,
            });
            check_mod.addImport("lib", lib_mod);
            const check_test = b.addTest(.{
                .name = b.fmt("check-{s}", .{entry.name[0 .. entry.name.len - 4]}),
                .root_module = check_mod,
            });
            check_step.dependOn(&check_test.step);
        }
    } else |_| {}

    // Fetch inputs step
    const fetch_step = b.step("fetch-inputs", "Fetch missing Advent of Code inputs");
    if (days_option) |days_str| {
        const fetch_mod = b.createModule(.{
            .root_source_file = b.path("src/fetch_inputs_main.zig"),
            .target = target,
            .optimize = optimize,
        });
        const fetch_exe = b.addExecutable(.{ .name = "fetch-inputs", .root_module = fetch_mod });
        const fetch_cmd = b.addRunArtifact(fetch_exe);
        fetch_cmd.setCwd(b.path("./"));
        fetch_cmd.addArgs(&.{ year_option, days_str });
        fetch_step.dependOn(&fetch_cmd.step);
    }

    const run_cmd = b.addRunArtifact(runner_exe);
    run_cmd.step.dependOn(fetch_step);
    run_cmd.setCwd(b.path("./"));
    run_step.dependOn(&run_cmd.step);

    // Verify & fetch-answers steps (independent of -Ddays being required by solve/test)
    const verify_targets = collectVerifyTargets(b, allocator, io, year_option_raw, days_option, days_to_generate);
    if (verify_targets.len == 0) {
        const fail = b.addFail("No matching solution files found to verify");
        verify_step.dependOn(&fail.step);
        fetch_answers_step.dependOn(&fail.step);
    } else {
        const fetch_answers_mod = b.createModule(.{
            .root_source_file = b.path("src/fetch_answers.zig"),
            .target = target,
            .optimize = optimize,
        });
        const fetch_answers_exe = b.addExecutable(.{ .name = "fetch-answers", .root_module = fetch_answers_mod });
        const fetch_answers_cmd = b.addRunArtifact(fetch_answers_exe);
        fetch_answers_cmd.setCwd(b.path("./"));
        if (refresh_answers) {
            fetch_answers_cmd.addArg("--refresh");
        }
        for (verify_targets) |vt| {
            fetch_answers_cmd.addArg(b.fmt("{s}:{d}", .{ vt.year, vt.day }));
        }
        fetch_answers_step.dependOn(&fetch_answers_cmd.step);

        const write_verify_runner = b.addWriteFiles();
        const verify_runner_path = write_verify_runner.add(
            "aoc_verify_runner.zig",
            buildVerifyRunnerSource(allocator, verify_targets, timer, color, part),
        );
        const verify_mod = b.createModule(.{
            .root_source_file = verify_runner_path,
            .target = target,
            .optimize = optimize,
        });
        verify_mod.addImport("lib", lib_mod);
        for (verify_targets) |vt| {
            const day_file_path = b.fmt("src/{s}/day{d:0>2}.zig", .{ vt.year, vt.day });
            const day_mod = b.createModule(.{
                .root_source_file = b.path(day_file_path),
                .target = target,
                .optimize = optimize,
            });
            day_mod.addImport("lib", lib_mod);
            verify_mod.addImport(b.fmt("y{s}_d{d}", .{ vt.year, vt.day }), day_mod);
        }
        const verify_exe = b.addExecutable(.{ .name = "aoc-verify", .root_module = verify_mod });
        verify_exe.step.dependOn(&write_verify_runner.step);
        const verify_cmd = b.addRunArtifact(verify_exe);
        verify_cmd.step.dependOn(fetch_answers_step);
        verify_cmd.setCwd(b.path("./"));
        verify_step.dependOn(&verify_cmd.step);
    }

    if (days_option == null) {
        run_step.dependOn(&b.addFail("Please select the solution day(s) using -Ddays").step);
        test_step.dependOn(&b.addFail("Please select the solution day(s) using -Ddays").step);
        return;
    }

    const parsed_years = std.fmt.parseInt(usize, year_option, 10) catch {
        run_step.dependOn(&b.addFail("Invalid year for -Dyear").step);
        return;
    };

    for (days_to_generate) |day| {
        if (day == 0 or day > maxDayForYear(parsed_years)) break;

        const day_file_path = b.fmt("src/{d}/day{d:0>2}.zig", .{ parsed_years, day });

        std.Io.Dir.cwd().access(io, day_file_path, .{}) catch {
            std.Io.Dir.cwd().createDirPath(io, b.fmt("src/{d}", .{parsed_years})) catch |err| {
                std.debug.print("Failed to create directory src/{d}: {}\n", .{ parsed_years, err });
                return;
            };
            const template =
                \\const std = @import("std");
                \\
                \\var buf: [2048]u8 = undefined;
                \\
                \\pub fn part1(io: std.Io, gpa: std.mem.Allocator, input: []const u8) ![]const u8 {
                \\    _ = io;
                \\    _ = gpa;
                \\    _ = input;
                \\    // Your solution here
                \\    return std.fmt.bufPrint(&buf, "not implemented: {d}", .{0}) catch "error";
                \\}
                \\
                \\pub fn part2(io: std.Io, gpa: std.mem.Allocator, input: []const u8) ![]const u8 {
                \\    _ = io;
                \\    _ = gpa;
                \\    _ = input;
                \\    // Your solution here
                \\    return std.fmt.bufPrint(&buf, "not implemented: {d}", .{0}) catch "error";
                \\}
                \\
            ;
            var new_file = std.Io.Dir.cwd().createFile(io, day_file_path, .{}) catch |err| {
                std.debug.print("Failed to create file {s}: {}\n", .{ day_file_path, err });
                return;
            };
            new_file.writeStreamingAll(io, template) catch |err| {
                std.debug.print("Failed to write to file {s}: {}\n", .{ day_file_path, err });
                new_file.close(io);
                return;
            };
            new_file.close(io);
        };

        const day_mod = b.createModule(.{
            .root_source_file = b.path(day_file_path),
            .target = target,
            .optimize = optimize,
        });
        day_mod.addImport("lib", lib_mod);
        runner_mod.addImport(b.fmt("day{d}", .{day}), day_mod);

        const day_test = b.addTest(.{
            .name = b.fmt("day-{d}-test", .{day}),
            .root_module = day_mod,
        });
        test_step.dependOn(&b.addRunArtifact(day_test).step);
    }
}

fn buildRunnerSource(gpa: std.mem.Allocator, year: []const u8, days: []usize, use_timer: bool, use_color: bool, part_opt: []const u8, input_opt: []const u8) []const u8 {
    var buf: std.ArrayList(u8) = .empty;

    const do_p1 = std.mem.eql(u8, part_opt, "1") or std.mem.eql(u8, part_opt, "both");
    const do_p2 = std.mem.eql(u8, part_opt, "2") or std.mem.eql(u8, part_opt, "both");
    const run_example = std.mem.eql(u8, input_opt, "example") or std.mem.eql(u8, input_opt, "both");
    const run_real = std.mem.eql(u8, input_opt, "real") or std.mem.eql(u8, input_opt, "both");

    buf.appendSlice(gpa, "const std = @import(\"std\");\n\n") catch unreachable;
    buf.print(gpa, "const USE_TIMER: bool = {};\n", .{use_timer}) catch unreachable;
    buf.print(gpa, "const USE_COLOR: bool = {};\n", .{use_color}) catch unreachable;
    buf.appendSlice(gpa, "const COLOR_RED = \"\\x1b[31m\";\nconst COLOR_GREEN = \"\\x1b[32m\";\nconst COLOR_RESET = \"\\x1b[0m\";\n\n") catch unreachable;
    buf.print(gpa, "const RUN_EXAMPLE: bool = {};\n", .{run_example}) catch unreachable;
    buf.print(gpa, "const RUN_REAL: bool = {};\n\n", .{run_real}) catch unreachable;

    buf.appendSlice(gpa, "pub fn main(init: std.process.Init) !void {\n") catch unreachable;
    buf.appendSlice(gpa, "    const io = init.io;\n") catch unreachable;
    buf.appendSlice(gpa, "    const gpa = init.gpa;\n\n") catch unreachable;

    if (days.len == 0) {
        buf.appendSlice(gpa, "    _ = gpa;\n\n") catch unreachable;
    }

    buf.appendSlice(gpa, "    const TOTAL_START: i96 = if (USE_TIMER) std.Io.Timestamp.now(io, .awake).nanoseconds else 0;\n\n") catch unreachable;

    for (days) |d| {
        buf.print(gpa, "    const day{d} = @import(\"day{d}\");\n", .{ d, d }) catch unreachable;
        buf.print(gpa, "    // Day {d}\n", .{d}) catch unreachable;
        buf.print(gpa, "    const example_path_{d} = \"input/{s}/day{d:0>2}_example.txt\";\n", .{ d, year, d }) catch unreachable;
        buf.print(gpa, "    const real_path_{d} = \"input/{s}/day{d:0>2}.txt\";\n", .{ d, year, d }) catch unreachable;
        buf.print(gpa, "    const example_{d} = try std.Io.Dir.cwd().readFileAlloc(io, example_path_{d}, gpa, std.Io.Limit.limited(8192));\n", .{ d, d }) catch unreachable;
        buf.print(gpa, "    defer gpa.free(example_{d});\n", .{d}) catch unreachable;
        buf.print(gpa, "    const real_{d} = try std.Io.Dir.cwd().readFileAlloc(io, real_path_{d}, gpa, std.Io.Limit.limited(65536));\n", .{ d, d }) catch unreachable;
        buf.print(gpa, "    defer gpa.free(real_{d});\n", .{d}) catch unreachable;

        if (do_p1) emitPart(&buf, gpa, 1, d);
        if (do_p2) emitPart(&buf, gpa, 2, d);
    }

    buf.appendSlice(gpa, "    if (USE_TIMER) {\n") catch unreachable;
    buf.appendSlice(gpa, "        const total_ns: i96 = std.Io.Timestamp.now(io, .awake).nanoseconds - TOTAL_START;\n") catch unreachable;
    buf.appendSlice(gpa, "        const total_ms: f64 = @as(f64, @floatFromInt(total_ns)) / std.time.ns_per_ms;\n") catch unreachable;
    buf.appendSlice(gpa, "        std.debug.print(\"Total time: {d:.1}ms\\n\", .{total_ms});\n") catch unreachable;
    buf.appendSlice(gpa, "    }\n}\n") catch unreachable;

    return buf.toOwnedSlice(gpa) catch unreachable;
}

fn emitPart(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime part: u8, d: usize) void {
    const part_str = if (part == 1) "1" else "2";
    buf.print(gpa, "    if (@hasDecl(day{d}, \"part{s}\")) {{\n", .{ d, part_str }) catch unreachable;
    buf.print(gpa, "        if (RUN_EXAMPLE and example_{d}.len > 0) {{\n", .{d}) catch unreachable;
    buf.appendSlice(gpa, "            const start_ex: i96 = if (USE_TIMER) std.Io.Timestamp.now(io, .awake).nanoseconds else 0;\n") catch unreachable;
    buf.print(gpa, "            if (day{d}.part{s}(io, gpa, example_{d})) |res_ex| {{\n", .{ d, part_str, d }) catch unreachable;
    buf.appendSlice(gpa, "                const dur_ex: i96 = if (USE_TIMER) (std.Io.Timestamp.now(io, .awake).nanoseconds - start_ex) else 0;\n") catch unreachable;
    buf.appendSlice(gpa, "                const pre_ex = if (USE_COLOR) COLOR_GREEN else \"\";\n") catch unreachable;
    buf.appendSlice(gpa, "                const post_ex = if (USE_COLOR) COLOR_RESET else \"\";\n") catch unreachable;
    buf.print(gpa, "                std.debug.print(\"{{s}}[{d}/{s} example]{{s}} {{s}}\\n ╰─ ⏱ {{d}} ns\\n\", .{{pre_ex, post_ex, res_ex, dur_ex}});\n", .{ d, part_str }) catch unreachable;
    buf.print(gpa, "            }} else |err| {{\n", .{}) catch unreachable;
    buf.print(gpa, "                std.debug.print(\"[{d}/{s} example] skipped: {{}}\\n\", .{{err}});\n", .{ d, part_str }) catch unreachable;
    buf.appendSlice(gpa, "            }\n") catch unreachable;
    buf.appendSlice(gpa, "        }\n") catch unreachable;
    buf.appendSlice(gpa, "        if (RUN_REAL) {\n") catch unreachable;
    buf.appendSlice(gpa, "            const start: i96 = if (USE_TIMER) std.Io.Timestamp.now(io, .awake).nanoseconds else 0;\n") catch unreachable;
    buf.print(gpa, "            const res = try day{d}.part{s}(io, gpa, real_{d});\n", .{ d, part_str, d }) catch unreachable;
    buf.appendSlice(gpa, "            const dur: i96 = if (USE_TIMER) (std.Io.Timestamp.now(io, .awake).nanoseconds - start) else 0;\n") catch unreachable;
    buf.appendSlice(gpa, "            const pre = if (USE_COLOR) COLOR_RED else \"\";\n") catch unreachable;
    buf.appendSlice(gpa, "            const post = if (USE_COLOR) COLOR_RESET else \"\";\n") catch unreachable;
    buf.print(gpa, "            std.debug.print(\"{{s}}[{d}/{s} input]{{s}} {{s}}\\n ╰─ ⏱ {{d}} ns\\n\", .{{pre, post, res, dur}});\n", .{ d, part_str }) catch unreachable;
    buf.appendSlice(gpa, "        }\n") catch unreachable;
    buf.appendSlice(gpa, "    }\n\n") catch unreachable;
}

fn parseIntRange(allocator: std.mem.Allocator, string: []const u8, comptime T: type) ![]T {
    var dot_index: ?usize = null;
    for (0..string.len) |i| {
        if (string[i] == '.') {
            dot_index = i;
            break;
        }
    }
    if (dot_index) |first_dot_index| {
        if (first_dot_index == 0 and string.len > 1 and string[1] == '.') {
            if (string.len <= 2) return error.InvalidCharacter;
            const last = try std.fmt.parseUnsigned(T, string[2..], 10);
            const list = try allocator.alloc(T, last);
            for (0..list.len) |i| list[i] = @as(T, i + 1);
            return list;
        } else if (string.len > first_dot_index + 2 and string[first_dot_index + 1] == '.') {
            const first = try std.fmt.parseUnsigned(T, string[0..first_dot_index], 10);
            const last = try std.fmt.parseUnsigned(T, string[first_dot_index + 2 ..], 10);
            if (last < first) return error.InvalidCharacter;
            const list = try allocator.alloc(T, last - first + 1);
            for (0..list.len) |i| list[i] = @as(T, first + i);
            return list;
        } else return error.InvalidCharacter;
    } else {
        const v = try std.fmt.parseUnsigned(T, string, 10);
        const list = try allocator.alloc(T, 1);
        list[0] = v;
        return list;
    }
}

const VerifyTarget = struct {
    year: []const u8,
    day: usize,
};

fn lessThanYear(_: void, a: []const u8, b: []const u8) bool {
    const ya = std.fmt.parseUnsigned(usize, a, 10) catch 0;
    const yb = std.fmt.parseUnsigned(usize, b, 10) catch 0;
    return ya < yb;
}

fn discoverYearDays(b: *std.Build, allocator: std.mem.Allocator, io: std.Io, year: []const u8) []usize {
    var days: std.ArrayList(usize) = .empty;
    const dir_path = b.fmt("src/{s}", .{year});
    b.dependOnDirectoryContents(b.path("src"));
    if (std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true })) |year_dir| {
        defer year_dir.close(io);
        b.dependOnDirectoryContents(b.path(dir_path));
        var it = year_dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (entry.name.len != 9) continue;
            if (!std.mem.startsWith(u8, entry.name, "day")) continue;
            if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
            const day = std.fmt.parseUnsigned(usize, entry.name[3..5], 10) catch continue;
            days.append(allocator, day) catch unreachable;
        }
    } else |_| {}
    std.mem.sort(usize, days.items, {}, std.sort.asc(usize));
    return days.toOwnedSlice(allocator) catch unreachable;
}

fn collectVerifyTargets(
    b: *std.Build,
    allocator: std.mem.Allocator,
    io: std.Io,
    year_option_raw: ?[]const u8,
    days_option: ?[]const u8,
    days_to_generate: []usize,
) []VerifyTarget {
    var targets: std.ArrayList(VerifyTarget) = .empty;

    if (year_option_raw == null and days_option == null) {
        // Discover all numeric year directories under src/
        var years: std.ArrayList([]const u8) = .empty;
        b.dependOnDirectoryContents(b.path("src"));
        if (std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true })) |src_dir| {
            defer src_dir.close(io);
            var it = src_dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .directory) continue;
                _ = std.fmt.parseUnsigned(usize, entry.name, 10) catch continue;
                years.append(allocator, allocator.dupe(u8, entry.name) catch unreachable) catch unreachable;
            }
        } else |_| {}
        std.mem.sort([]const u8, years.items, {}, lessThanYear);
        for (years.items) |year| {
            for (discoverYearDays(b, allocator, io, year)) |day| {
                targets.append(allocator, .{ .year = year, .day = day }) catch unreachable;
            }
        }
    } else if (days_option == null) {
        const year = year_option_raw.?;
        for (discoverYearDays(b, allocator, io, year)) |day| {
            targets.append(allocator, .{ .year = year, .day = day }) catch unreachable;
        }
    } else {
        const year = year_option_raw orelse current_year;
        for (days_to_generate) |day| {
            const path = b.fmt("src/{s}/day{d:0>2}.zig", .{ year, day });
            std.Io.Dir.cwd().access(io, path, .{}) catch continue;
            targets.append(allocator, .{ .year = year, .day = day }) catch unreachable;
        }
    }

    return targets.toOwnedSlice(allocator) catch unreachable;
}

fn buildVerifyRunnerSource(
    gpa: std.mem.Allocator,
    targets: []const VerifyTarget,
    use_timer: bool,
    use_color: bool,
    part_opt: []const u8,
) []const u8 {
    var buf: std.ArrayList(u8) = .empty;

    const do_p1 = std.mem.eql(u8, part_opt, "1") or std.mem.eql(u8, part_opt, "both");
    const do_p2 = std.mem.eql(u8, part_opt, "2") or std.mem.eql(u8, part_opt, "both");

    buf.appendSlice(gpa,
        \\const std = @import("std");
        \\
    ) catch unreachable;
    buf.print(gpa, "const USE_TIMER: bool = {};\n", .{use_timer}) catch unreachable;
    buf.print(gpa, "const USE_COLOR: bool = {};\n", .{use_color}) catch unreachable;
    buf.appendSlice(gpa,
        \\const COLOR_RED = "\x1b[31m";
        \\const COLOR_GREEN = "\x1b[32m";
        \\const COLOR_YELLOW = "\x1b[33m";
        \\const COLOR_RESET = "\x1b[0m";
        \\
        \\fn readAnswerLines(io: std.Io, gpa: std.mem.Allocator, path: []const u8) struct { buf: ?[]u8, p1: ?[]const u8, p2: ?[]const u8 } {
        \\    const data = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, std.Io.Limit.limited(4096)) catch {
        \\        return .{ .buf = null, .p1 = null, .p2 = null };
        \\    };
        \\    var it = std.mem.splitScalar(u8, data, '\n');
        \\    var p1: ?[]const u8 = null;
        \\    var p2: ?[]const u8 = null;
        \\    if (it.next()) |line1| {
        \\        const trimmed = std.mem.trim(u8, line1, " \r\t");
        \\        if (trimmed.len > 0) p1 = trimmed;
        \\    }
        \\    if (it.next()) |line2| {
        \\        const trimmed = std.mem.trim(u8, line2, " \r\t");
        \\        if (trimmed.len > 0) p2 = trimmed;
        \\    }
        \\    return .{ .buf = data, .p1 = p1, .p2 = p2 };
        \\}
        \\
        \\fn printDuration(dur_ns: i96) void {
        \\    if (!USE_TIMER) return;
        \\    if (dur_ns >= 1_000_000) {
        \\        const ms: f64 = @as(f64, @floatFromInt(dur_ns)) / 1_000_000.0;
        \\        std.debug.print(" ({d:.2}ms)", .{ms});
        \\    } else if (dur_ns >= 1_000) {
        \\        const us: f64 = @as(f64, @floatFromInt(dur_ns)) / 1_000.0;
        \\        std.debug.print(" ({d:.1}us)", .{us});
        \\    } else {
        \\        std.debug.print(" ({d}ns)", .{dur_ns});
        \\    }
        \\}
        \\
        \\pub fn main(init: std.process.Init) !void {
        \\    const io = init.io;
        \\    const gpa = init.gpa;
        \\
        \\    const green = if (USE_COLOR) COLOR_GREEN else "";
        \\    const red = if (USE_COLOR) COLOR_RED else "";
        \\    const yellow = if (USE_COLOR) COLOR_YELLOW else "";
        \\    const reset = if (USE_COLOR) COLOR_RESET else "";
        \\
        \\    var passed: usize = 0;
        \\    var failed: usize = 0;
        \\    var skipped: usize = 0;
        \\
        \\    const total_start: i96 = if (USE_TIMER) std.Io.Timestamp.now(io, .awake).nanoseconds else 0;
        \\
    ) catch unreachable;

    for (targets) |vt| {
        const mod_name = std.fmt.allocPrint(gpa, "y{s}_d{d}", .{ vt.year, vt.day }) catch unreachable;
        buf.print(gpa,
            \\    {{
            \\        const mod = @import("{s}");
            \\        const real_input = try std.Io.Dir.cwd().readFileAlloc(io, "input/{s}/day{d:0>2}.txt", gpa, std.Io.Limit.limited(65536));
            \\        defer gpa.free(real_input);
            \\        const ans = readAnswerLines(io, gpa, "input/{s}/day{d:0>2}_answers.txt");
            \\        defer if (ans.buf) |b_slice| gpa.free(b_slice);
            \\
        , .{ mod_name, vt.year, vt.day, vt.year, vt.day }) catch unreachable;

        const parsed_year = std.fmt.parseUnsigned(usize, vt.year, 10) catch 0;
        if (do_p1) emitVerifyPart(&buf, gpa, 1, vt.year, vt.day);
        if (do_p2 and hasPart2(parsed_year, vt.day)) emitVerifyPart(&buf, gpa, 2, vt.year, vt.day);

        buf.appendSlice(gpa, "    }\n") catch unreachable;
    }

    buf.appendSlice(gpa,
        \\
        \\    if (USE_TIMER) {
        \\        const total_ns: i96 = std.Io.Timestamp.now(io, .awake).nanoseconds - total_start;
        \\        const total_ms: f64 = @as(f64, @floatFromInt(total_ns)) / std.time.ns_per_ms;
        \\        std.debug.print("\nSummary: {s}{d} passed{s}, {s}{d} failed{s}, {s}{d} skipped{s} ({d:.1}ms)\n", .{
        \\            green, passed, reset,
        \\            if (failed > 0) red else "", failed, if (failed > 0) reset else "",
        \\            if (skipped > 0) yellow else "", skipped, if (skipped > 0) reset else "",
        \\            total_ms,
        \\        });
        \\    } else {
        \\        std.debug.print("\nSummary: {s}{d} passed{s}, {s}{d} failed{s}, {s}{d} skipped{s}\n", .{
        \\            green, passed, reset,
        \\            if (failed > 0) red else "", failed, if (failed > 0) reset else "",
        \\            if (skipped > 0) yellow else "", skipped, if (skipped > 0) reset else "",
        \\        });
        \\    }
        \\    if (failed > 0) std.process.exit(1);
        \\}
        \\
    ) catch unreachable;

    return buf.toOwnedSlice(gpa) catch unreachable;
}

fn emitVerifyPart(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime part: u8, year: []const u8, day: usize) void {
    const part_str = if (part == 1) "1" else "2";
    const ans_field = if (part == 1) "p1" else "p2";
    buf.print(gpa,
        \\        if (@hasDecl(mod, "part{s}")) {{
        \\            if (ans.{s}) |expected| {{
        \\                const start: i96 = if (USE_TIMER) std.Io.Timestamp.now(io, .awake).nanoseconds else 0;
        \\                const res = try mod.part{s}(io, gpa, real_input);
        \\                const dur: i96 = if (USE_TIMER) (std.Io.Timestamp.now(io, .awake).nanoseconds - start) else 0;
        \\                if (std.mem.eql(u8, res, expected)) {{
        \\                    passed += 1;
        \\                    std.debug.print("[{s}/{d:0>2} P{s}] {{s}}PASS{{s}} {{s}}", .{{ green, reset, res }});
        \\                    printDuration(dur);
        \\                    std.debug.print("\n", .{{}});
        \\                }} else {{
        \\                    failed += 1;
        \\                    std.debug.print("[{s}/{d:0>2} P{s}] {{s}}FAIL{{s}} got=\"{{s}}\" expected=\"{{s}}\"", .{{ red, reset, res, expected }});
        \\                    printDuration(dur);
        \\                    std.debug.print("\n", .{{}});
        \\                }}
        \\            }} else {{
        \\                skipped += 1;
        \\                std.debug.print("[{s}/{d:0>2} P{s}] {{s}}SKIP{{s}} (no cached answer)\n", .{{ yellow, reset }});
        \\            }}
        \\        }}
        \\
    , .{ part_str, ans_field, part_str, year, day, part_str, year, day, part_str, year, day, part_str }) catch unreachable;
}
