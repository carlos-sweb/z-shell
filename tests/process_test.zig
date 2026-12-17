const std = @import("std");
const builtin = @import("builtin");
const zshell = @import("zshell");

const is_windows = builtin.os.tag == .windows;

test "process: normal exit captures stdout cleanly" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var res = try zshell.execArgv(allocator, io, .{
        .argv = &.{ "echo", "hello z-shell" },
    });
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(res.signal == null);
    try std.testing.expectEqualStrings("hello z-shell\n", res.stdout);
    try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
    try std.testing.expect(!res.stdout_truncated);
    try std.testing.expect(!res.stderr_truncated);
}

test "process: non-zero exit is a valid ExecResult, not a Zig error" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var res = try zshell.execArgv(allocator, io, .{
        .argv = &.{"false"},
    });
    defer res.deinit(allocator);

    try std.testing.expect(res.exit_code != 0);
    try std.testing.expectEqual(@as(i32, 1), res.exit_code);
    try std.testing.expect(res.signal == null);
}

test "process: missing binary returns error.CommandNotFound" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const result = zshell.execArgv(allocator, io, .{
        .argv = &.{"__zshell_definitely_nonexistent_binary_9f8e7d__"},
    });
    try std.testing.expectError(error.CommandNotFound, result);
}

test "process: empty argv and invalid cwd return engine errors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectError(error.EmptyArgv, zshell.execArgv(allocator, io, .{
        .argv = &.{},
    }));
    try std.testing.expectError(error.EmptyArgv, zshell.execArgv(allocator, io, .{
        .argv = &.{""},
    }));
    try std.testing.expectError(error.InvalidCwd, zshell.execArgv(allocator, io, .{
        .argv = &.{"true"},
        .cwd = "",
    }));
}

test "process: stdin piping small and large (>128 KiB) payloads without deadlock" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Small stdin round-trip
    {
        const payload = "line one\nline two\n0123456789";
        var res = try zshell.execArgv(allocator, io, .{
            .argv = &.{"cat"},
            .stdin = payload,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings(payload, res.stdout);
    }

    // Large payload (> OS pipe buffer size) proves concurrent stdin write + stdout read
    {
        const large_len: usize = 160 * 1024;
        const large_input = try allocator.alloc(u8, large_len);
        defer allocator.free(large_input);
        for (large_input, 0..) |*b, idx| {
            b.* = @intCast('A' + (idx % 26));
        }

        var res = try zshell.execArgv(allocator, io, .{
            .argv = &.{"cat"},
            .stdin = large_input,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqual(large_len, res.stdout.len);
        try std.testing.expectEqualSlices(u8, large_input, res.stdout);
    }
}

test "process: virtual cwd and virtual env isolation do not mutate host" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const host_cwd_before = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(host_cwd_before);

    var venv = zshell.VirtualEnv.initEmpty(allocator);
    defer venv.deinit();
    try venv.set("PATH", "/usr/bin:/bin:/usr/local/bin");
    try venv.set("ZSHELL_ISOLATED_VAR", "secret_value_42");
    try venv.setCwd("/tmp");

    // Verify virtual env variables are visible to child
    {
        var res = try zshell.execArgv(allocator, io, .{
            .argv = &.{"env"},
            .env = &venv,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "ZSHELL_ISOLATED_VAR=secret_value_42") != null);
    }

    // Verify virtual cwd is applied to child
    {
        var res = try zshell.execArgv(allocator, io, .{
            .argv = &.{"pwd"},
            .env = &venv,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        const trimmed = std.mem.trimEnd(u8, res.stdout, "\r\n");
        // /tmp may resolve to /private/tmp on macOS
        try std.testing.expect(std.mem.endsWith(u8, trimmed, "/tmp"));
    }

    // Host cwd must remain completely unchanged
    const host_cwd_after = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(host_cwd_after);
    try std.testing.expectEqualStrings(host_cwd_before, host_cwd_after);
}

test "process: timeout enforcement kills hung child promptly and fast child cancels watchdog" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 1. Long-running child must be killed when timeout expires
    {
        const start = std.Io.Clock.now(.awake, io);
        const result = zshell.execArgv(allocator, io, .{
            .argv = &.{ "sleep", "10" },
            .timeout_ms = 120,
        });
        const elapsed_ms = start.durationTo(std.Io.Clock.now(.awake, io)).toMilliseconds();

        try std.testing.expectError(error.Timeout, result);
        try std.testing.expect(elapsed_ms < 2500);
    }

    // 2. Fast child with a large timeout must return immediately (watchdog canceled)
    {
        const start = std.Io.Clock.now(.awake, io);
        var res = try zshell.execArgv(allocator, io, .{
            .argv = &.{"true"},
            .timeout_ms = 10_000,
        });
        defer res.deinit(allocator);
        const elapsed_ms = start.durationTo(std.Io.Clock.now(.awake, io)).toMilliseconds();

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expect(elapsed_ms < 2500);
    }
}

test "process: max_output_bytes error and truncation modes" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const payload_len: usize = 4096;
    const payload = try allocator.alloc(u8, payload_len);
    defer allocator.free(payload);
    @memset(payload, 'x');

    // 1. Strict error mode (default): returns error.OutputLimitExceeded with 0 leaks
    {
        const result = zshell.execArgv(allocator, io, .{
            .argv = &.{"cat"},
            .stdin = payload,
            .limits = .{ .max_output_bytes = 256 },
            .overflow = .err,
        });
        try std.testing.expectError(error.OutputLimitExceeded, result);
    }

    // 2. Truncation mode: caps captured buffer at max_output_bytes and drains cleanly
    {
        var res = try zshell.execArgv(allocator, io, .{
            .argv = &.{"cat"},
            .stdin = payload,
            .limits = .{ .max_output_bytes = 256 },
            .overflow = .truncate,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqual(@as(usize, 256), res.stdout.len);
        try std.testing.expect(res.stdout_truncated);
        try std.testing.expect(!res.stderr_truncated);
        try std.testing.expectEqualSlices(u8, payload[0..256], res.stdout);
    }
}

test "process: ignore output mode discards streams cleanly" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var res = try zshell.execArgv(allocator, io, .{
        .argv = &.{ "echo", "discarded" },
        .stdout_mode = .ignore,
        .stderr_mode = .ignore,
    });
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqual(@as(usize, 0), res.stdout.len);
    try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
}

test "process: non-existent or non-directory cwd returns error.InvalidCwd, distinct from CommandNotFound" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 1. Non-existent explicit options.cwd returns InvalidCwd (not CommandNotFound)
    try std.testing.expectError(error.InvalidCwd, zshell.execArgv(allocator, io, .{
        .argv = &.{"true"},
        .cwd = "/__zshell_nonexistent_dir_9f8e7d__",
    }));

    // 2. Non-existent VirtualEnv cwd returns InvalidCwd (not CommandNotFound)
    {
        var venv = zshell.VirtualEnv.initEmpty(allocator);
        defer venv.deinit();
        try venv.set("PATH", "/usr/bin:/bin:/usr/local/bin");
        try venv.setCwd("/__zshell_nonexistent_venv_dir_9f8e7d__");

        try std.testing.expectError(error.InvalidCwd, zshell.execArgv(allocator, io, .{
            .argv = &.{"true"},
            .env = &venv,
        }));
    }

    // 3. Regular file passed as cwd returns InvalidCwd
    try std.testing.expectError(error.InvalidCwd, zshell.execArgv(allocator, io, .{
        .argv = &.{"true"},
        .cwd = "build.zig",
    }));

    // 4. Valid cwd with missing binary still returns CommandNotFound
    try std.testing.expectError(error.CommandNotFound, zshell.execArgv(allocator, io, .{
        .argv = &.{"__zshell_definitely_nonexistent_binary_9f8e7d__"},
        .cwd = "/tmp",
    }));
}
