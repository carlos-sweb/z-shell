const std = @import("std");
const builtin = @import("builtin");
const zshell = @import("zshell");

const is_windows = builtin.os.tag == .windows;

test "eval: injection-proof tagged template vs explicit raw interpolation" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 1. Non-raw interpolated payload is NEVER re-tokenized or executed
    {
        const evil = "a; rm -rf / && echo pwned";
        const parts = [_][]const u8{ "echo ", "" };
        const values = [_]zshell.TemplateValue{
            .{ .data = evil, .is_raw = false },
        };

        var res = try zshell.execTemplate(allocator, io, &parts, &values, .{});
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("a; rm -rf / && echo pwned\n", res.stdout);
        try std.testing.expectEqualStrings("", res.stderr);
    }

    // 2. Explicit raw interpolation injects pipeline and list syntax
    {
        const parts = [_][]const u8{ "echo ", " ", "" };
        const values = [_]zshell.TemplateValue{
            .{ .data = "safe value", .is_raw = false },
            .{ .data = "| tr a-z A-Z", .is_raw = true },
        };

        var res = try zshell.execTemplate(allocator, io, &parts, &values, .{});
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("SAFE VALUE\n", res.stdout);
    }
}

test "eval: multi-stage pipelines and large payload streaming without deadlock" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 3-stage pipeline
    {
        var res = try zshell.execScript(
            allocator,
            io,
            "echo 'hello native pipeline' | tr a-z A-Z | tr ' ' '_'",
            .{},
        );
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("HELLO_NATIVE_PIPELINE\n", res.stdout);
    }

    // >128 KiB flowing through a 3-stage pipeline proves concurrent I/O pumps do not deadlock
    {
        const payload = try allocator.alloc(u8, 192 * 1024);
        defer allocator.free(payload);
        @memset(payload, 'a');

        var res = try zshell.execScript(allocator, io, "cat | tr a b | cat", .{
            .stdin = payload,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqual(payload.len, res.stdout.len);
        try std.testing.expectEqual(@as(u8, 'b'), res.stdout[0]);
        try std.testing.expectEqual(@as(u8, 'b'), res.stdout[res.stdout.len - 1]);
    }
}

test "eval: command lists (;, &&, ||), negation (!), and empty scripts" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Empty / comment-only script returns exit_code 0
    {
        var res = try zshell.execScript(allocator, io, "  # nothing to run\n", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("", res.stdout);
    }

    // Sequential `;` runs both commands and accumulates stdout
    {
        var res = try zshell.execScript(allocator, io, "echo first; echo second", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("first\nsecond\n", res.stdout);
    }

    // `&&` short-circuits on failure and continues on success
    {
        var res_fail = try zshell.execScript(allocator, io, "false && echo should_not_run", .{});
        defer res_fail.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 1), res_fail.exit_code);
        try std.testing.expectEqualStrings("", res_fail.stdout);

        var res_ok = try zshell.execScript(allocator, io, "true && echo did_run", .{});
        defer res_ok.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res_ok.exit_code);
        try std.testing.expectEqualStrings("did_run\n", res_ok.stdout);
    }

    // `||` runs fallback on failure and skips fallback on success
    {
        var res_fb = try zshell.execScript(allocator, io, "false || echo fallback", .{});
        defer res_fb.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res_fb.exit_code);
        try std.testing.expectEqualStrings("fallback\n", res_fb.stdout);

        var res_skip = try zshell.execScript(allocator, io, "true || echo skipped", .{});
        defer res_skip.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res_skip.exit_code);
        try std.testing.expectEqualStrings("", res_skip.stdout);
    }

    // `!` pipeline negation
    {
        var res = try zshell.execScript(allocator, io, "! false && echo negated_ok", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("negated_ok\n", res.stdout);
    }
}

test "eval: pipefail propagation across pipeline stages" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Without pipefail, `false | true` returns the last stage's exit code (0)
    {
        var res = try zshell.execScript(allocator, io, "false | true", .{
            .pipefail = false,
        });
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    }

    // With pipefail, `false | true` and `true | false | true` return 1
    {
        var res1 = try zshell.execScript(allocator, io, "false | true", .{
            .pipefail = true,
        });
        defer res1.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 1), res1.exit_code);

        var res2 = try zshell.execScript(allocator, io, "true | false | true", .{
            .pipefail = true,
        });
        defer res2.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 1), res2.exit_code);
    }
}

test "eval: inline env assignments are scoped without mutating VirtualEnv" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var venv = try zshell.VirtualEnv.initFromEnviron(allocator, zshell.env.hostEnviron());
    defer venv.deinit();
    if (venv.get("PATH") == null) {
        try venv.set("PATH", "/usr/local/bin:/usr/bin:/bin");
    }
    try venv.set("BASE_VAR", "original");

    var res = try zshell.execScript(
        allocator,
        io,
        "SCOPED_VAR=ephemeral BASE_VAR=overridden env; echo $BASE_VAR",
        .{ .env = &venv },
    );
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "SCOPED_VAR=ephemeral") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "BASE_VAR=overridden") != null);
    try std.testing.expect(std.mem.endsWith(u8, res.stdout, "original\n"));

    // Parent VirtualEnv must remain completely untouched
    try std.testing.expect(venv.get("SCOPED_VAR") == null);
    try std.testing.expectEqualStrings("original", venv.get("BASE_VAR").?);
}

test "eval: file and FD redirections resolve relative to virtual cwd" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Seed input files inside tmpDir
    {
        const f_in = try tmp.dir.createFile(io, "input.txt", .{});
        defer f_in.close(io);
        try f_in.writeStreamingAll(io, "alpha\nbeta\n");

        const f_ok = try tmp.dir.createFile(io, "exists.txt", .{});
        defer f_ok.close(io);
        try f_ok.writeStreamingAll(io, "ok");
    }

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // 1. `<` input, `>` truncate, `>>` append resolved relative to virtual cwd
    {
        var res = try zshell.execScript(
            allocator,
            io,
            "cat < input.txt > out.txt && echo gamma >> out.txt",
            .{ .cwd = tmp_path },
        );
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("", res.stdout);

        const out_data = try tmp.dir.readFileAlloc(io, "out.txt", allocator, .limited(4096));
        defer allocator.free(out_data);
        try std.testing.expectEqualStrings("alpha\nbeta\ngamma\n", out_data);
    }

    // 2. `2>` and `2>>` capture stderr to file without leaking into stdout
    {
        var res = try zshell.execScript(
            allocator,
            io,
            "ls exists.txt __missing_1__ 2> err.txt; ls __missing_2__ 2>> err.txt",
            .{ .cwd = tmp_path },
        );
        defer res.deinit(allocator);

        try std.testing.expectEqualStrings("exists.txt\n", res.stdout);
        try std.testing.expectEqualStrings("", res.stderr);

        const err_data = try tmp.dir.readFileAlloc(io, "err.txt", allocator, .limited(8192));
        defer allocator.free(err_data);
        try std.testing.expect(std.mem.indexOf(u8, err_data, "__missing_1__") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_data, "__missing_2__") != null);
    }

    // 3. `2>&1` merges stderr into stdout and into a downstream pipeline
    {
        var res = try zshell.execScript(
            allocator,
            io,
            "ls exists.txt __missing_pipe__ 2>&1 | cat",
            .{ .cwd = tmp_path },
        );
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("", res.stderr);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "exists.txt") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "__missing_pipe__") != null);
    }

    // 4. `1>&2` redirects stdout into stderr (and respects left-to-right ordering)
    {
        var res = try zshell.execScript(allocator, io, "echo on_stderr 1>&2", .{ .cwd = tmp_path });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("", res.stdout);
        try std.testing.expectEqualStrings("on_stderr\n", res.stderr);
    }

    // 5. Left-to-right order: `2> lr.txt 1>&2` sends stdout into `lr.txt`
    {
        var res = try zshell.execScript(
            allocator,
            io,
            "echo merged_lr 2> lr.txt 1>&2",
            .{ .cwd = tmp_path },
        );
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("", res.stdout);
        try std.testing.expectEqualStrings("", res.stderr);

        const lr_data = try tmp.dir.readFileAlloc(io, "lr.txt", allocator, .limited(4096));
        defer allocator.free(lr_data);
        try std.testing.expectEqualStrings("merged_lr\n", lr_data);
    }

    // 6. `&>` redirects both stdout and stderr to the same file
    {
        var res = try zshell.execScript(
            allocator,
            io,
            "ls exists.txt __missing_both__ &> both.txt",
            .{ .cwd = tmp_path },
        );
        defer res.deinit(allocator);

        try std.testing.expect(res.exit_code != 0);
        try std.testing.expectEqualStrings("", res.stdout);
        try std.testing.expectEqualStrings("", res.stderr);

        const both_data = try tmp.dir.readFileAlloc(io, "both.txt", allocator, .limited(8192));
        defer allocator.free(both_data);
        try std.testing.expect(std.mem.indexOf(u8, both_data, "exists.txt") != null);
        try std.testing.expect(std.mem.indexOf(u8, both_data, "__missing_both__") != null);
    }
}

test "eval: timeout and max_output_bytes enforcement across pipelines" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Pipeline timeout kills all stages and returns error.Timeout
    {
        try std.testing.expectError(
            error.Timeout,
            zshell.execScript(allocator, io, "sleep 10 | cat", .{ .timeout_ms = 120 }),
        );
    }

    // Output limit enforcement in error and truncate modes
    {
        const big_in: [2048]u8 = @splat('z');
        var lim = zshell.Limits.default;
        lim.max_output_bytes = 256;

        try std.testing.expectError(
            error.OutputLimitExceeded,
            zshell.execScript(allocator, io, "cat | cat", .{
                .stdin = &big_in,
                .limits = lim,
                .overflow = .err,
            }),
        );

        var res = try zshell.execScript(allocator, io, "cat | cat", .{
            .stdin = &big_in,
            .limits = lim,
            .overflow = .truncate,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqual(@as(usize, 256), res.stdout.len);
        try std.testing.expect(res.stdout_truncated);
    }
}

test "eval: infinite producer pipeline terminates cleanly on downstream early exit (SIGPIPE)" {
    if (is_windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var res = try zshell.execScript(allocator, io, "yes | head -n 1", .{
        .timeout_ms = 5000,
    });
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqualStrings("y\n", res.stdout);
}
