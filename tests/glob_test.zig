const std = @import("std");
const zshell = @import("zshell");

test "glob: *, **, ?, {a,b}, deterministic sorting, and literal fallback" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/nested");
    try tmp.dir.createDirPath(io, "docs");

    const files = [_][]const u8{
        "b.zig",
        "a.zig",
        "a1.txt",
        "a2.txt",
        "a10.txt",
        ".hidden.zig",
        "src/mod.zig",
        "src/nested/deep.zig",
        "docs/readme.md",
    };
    for (files) |path| {
        const f = try tmp.dir.createFile(io, path, .{});
        f.close(io);
    }

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // 1. `*` matches non-hidden files in deterministic lexicographical order
    {
        var res = try zshell.execScript(allocator, io, "echo *.zig", .{ .cwd = tmp_path });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("a.zig b.zig\n", res.stdout);
    }

    // 2. `?` matches a single character only
    {
        var res = try zshell.execScript(allocator, io, "echo a?.txt", .{ .cwd = tmp_path });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("a1.txt a2.txt\n", res.stdout);
    }

    // 3. `**` matches recursively (0 or more directories), sorted deterministically
    {
        var res = try zshell.execScript(allocator, io, "echo **/*.zig", .{ .cwd = tmp_path });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("a.zig b.zig src/mod.zig src/nested/deep.zig\n", res.stdout);
    }

    // 4. `{a,b}` brace expansion (both literal and combined with wildcards)
    {
        var r_lit = try zshell.execScript(allocator, io, "echo file.{zig,c,h}", .{ .cwd = tmp_path });
        defer r_lit.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), r_lit.exit_code);
        try std.testing.expectEqualStrings("file.zig file.c file.h\n", r_lit.stdout);

        var r_comb = try zshell.execScript(allocator, io, "echo {src/*.zig,docs/*.md}", .{ .cwd = tmp_path });
        defer r_comb.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), r_comb.exit_code);
        try std.testing.expectEqualStrings("src/mod.zig docs/readme.md\n", r_comb.stdout);
    }

    // 5. Unmatched wildcard falls back to literal argument (POSIX/Bun default)
    {
        var res = try zshell.execScript(allocator, io, "echo *.nonexistent", .{ .cwd = tmp_path });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("*.nonexistent\n", res.stdout);
    }

    // 6. Glob resolves dynamically against updated virtual cwd after `cd`
    {
        var res = try zshell.execScript(allocator, io, "cd src && echo **/*.zig", .{ .cwd = tmp_path });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("mod.zig nested/deep.zig\n", res.stdout);
    }
}

test "glob: security - quoted patterns and non-raw template values are NEVER expanded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const f1 = try tmp.dir.createFile(io, "one.zig", .{});
    f1.close(io);
    const f2 = try tmp.dir.createFile(io, "two.zig", .{});
    f2.close(io);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // 1. Single-quoted, double-quoted, and backslash-escaped globs/braces stay literal
    {
        var res = try zshell.execScript(
            allocator,
            io,
            "echo '*.zig' \"*.zig\" \\*.zig '{a,b}'",
            .{ .cwd = tmp_path },
        );
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("*.zig *.zig *.zig {a,b}\n", res.stdout);
    }

    // 2. Non-raw interpolated template values are NEVER glob- or brace-expanded
    {
        const parts = [_][]const u8{ "echo ", " ", "" };
        const values = [_]zshell.TemplateValue{
            .{ .data = "*.zig", .is_raw = false },
            .{ .data = "{one,two}.zig", .is_raw = false },
        };

        var res = try zshell.execTemplate(allocator, io, &parts, &values, .{ .cwd = tmp_path });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("*.zig {one,two}.zig\n", res.stdout);
    }

    // 3. Explicit raw template values (`is_raw = true`) DO expand unquoted globs
    {
        const parts = [_][]const u8{ "echo ", "" };
        const values = [_]zshell.TemplateValue{
            .{ .data = "*.zig", .is_raw = true },
        };

        var res = try zshell.execTemplate(allocator, io, &parts, &values, .{ .cwd = tmp_path });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("one.zig two.zig\n", res.stdout);
    }
}

test "glob: enforces limits.max_glob_matches for both filesystem globs and brace bombs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const names = [_][]const u8{ "f1.txt", "f2.txt", "f3.txt", "f4.txt", "f5.txt" };
    for (names) |name| {
        const f = try tmp.dir.createFile(io, name, .{});
        f.close(io);
    }

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var lim = zshell.Limits.default;
    lim.max_glob_matches = 3;

    // Filesystem wildcard exceeding max_glob_matches returns error.GlobLimitExceeded
    try std.testing.expectError(
        error.GlobLimitExceeded,
        zshell.execScript(allocator, io, "echo *.txt", .{
            .cwd = tmp_path,
            .limits = lim,
        }),
    );

    // Exponential brace expansion exceeding max_glob_matches returns error.GlobLimitExceeded
    try std.testing.expectError(
        error.GlobLimitExceeded,
        zshell.execScript(allocator, io, "echo {a,b}{c,d}{e,f}", .{
            .cwd = tmp_path,
            .limits = lim,
        }),
    );
}
