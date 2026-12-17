const std = @import("std");
const builtin = @import("builtin");
const c_api = @import("zshell_c");

const is_windows = builtin.os.tag == .windows;

test "c_api: ABI version and extern struct layout invariants" {
    try std.testing.expectEqual(@as(u32, 1), c_api.zshell_abi_version());
    try std.testing.expectEqualStrings("0.1.0", std.mem.span(c_api.zshell_version_string()));
    try std.testing.expectEqual(@sizeOf(c_int), @sizeOf(c_api.ZshellErr));

    // Verify expected C ABI layout and alignment guarantees for all extern structs
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(c_api.ZshellEnvEntry, "key"));
    try std.testing.expectEqual(@sizeOf(?[*:0]const u8), @offsetOf(c_api.ZshellEnvEntry, "value"));
    try std.testing.expectEqual(@sizeOf(?[*:0]const u8) * 2, @sizeOf(c_api.ZshellEnvEntry));

    try std.testing.expectEqual(@as(usize, 0), @offsetOf(c_api.ZshellTemplateVal, "data"));
    try std.testing.expectEqual(@sizeOf(?[*]const u8), @offsetOf(c_api.ZshellTemplateVal, "len"));
    try std.testing.expectEqual(@sizeOf(?[*]const u8) + @sizeOf(usize), @offsetOf(c_api.ZshellTemplateVal, "flags"));
    try std.testing.expectEqual(@sizeOf(?[*]const u8) + @sizeOf(usize) + 4, @offsetOf(c_api.ZshellTemplateVal, "_reserved"));

    try std.testing.expectEqual(@as(usize, 0), @offsetOf(c_api.ZshellOptions, "abi_version"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(c_api.ZshellOptions, "flags"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(c_api.ZshellOptions, "cwd"));

    try std.testing.expectEqual(@as(usize, 0), @offsetOf(c_api.ZshellResult, "exit_code"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(c_api.ZshellResult, "signal"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(c_api.ZshellResult, "stdout_data"));
}

test "c_api: error strings and panic-free invalid argument validation" {
    try std.testing.expectEqualStrings("ok", std.mem.span(c_api.zshell_err_string(.ok)));
    try std.testing.expectEqualStrings("command not found", std.mem.span(c_api.zshell_err_string(.not_found)));
    try std.testing.expectEqualStrings("execution timed out", std.mem.span(c_api.zshell_err_string(.timeout)));
    try std.testing.expectEqualStrings("output limit exceeded", std.mem.span(c_api.zshell_err_string(.output_limit_exceeded)));

    // Freeing null must never panic
    c_api.zshell_result_free(null);

    var res: c_api.ZshellResult = .{};

    // Null out_result
    const ok_argv = [_]?[*:0]const u8{"echo"};
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_exec_argv(&ok_argv, 1, null, null));

    // Null argv / argc == 0 / null element in argv
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_exec_argv(null, 1, null, &res));
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_exec_argv(&ok_argv, 0, null, &res));

    const null_elem = [_]?[*:0]const u8{null};
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_exec_argv(&null_elem, 1, null, &res));

    // Unsupported ABI version
    const bad_ver: c_api.ZshellOptions = .{ .abi_version = 99 };
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_exec_argv(&ok_argv, 1, &bad_ver, &res));

    // Conflicting stdout flags
    const bad_flags: c_api.ZshellOptions = .{
        .flags = c_api.OPT_STDOUT_INHERIT | c_api.OPT_STDOUT_IGNORE,
    };
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_exec_argv(&ok_argv, 1, &bad_flags, &res));

    // Conflicting stdin flags: OPT_STDIN_INHERIT combined with stdin_data or stdin_len > 0
    const stdin_sample = "conflict";
    const bad_stdin_data: c_api.ZshellOptions = .{
        .flags = c_api.OPT_STDIN_INHERIT,
        .stdin_data = stdin_sample.ptr,
        .stdin_len = stdin_sample.len,
    };
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_exec_argv(&ok_argv, 1, &bad_stdin_data, &res));

    const bad_stdin_ptr_only: c_api.ZshellOptions = .{
        .flags = c_api.OPT_STDIN_INHERIT,
        .stdin_data = stdin_sample.ptr,
        .stdin_len = 0,
    };
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_exec_argv(&ok_argv, 1, &bad_stdin_ptr_only, &res));

    const bad_stdin_len_only: c_api.ZshellOptions = .{
        .flags = c_api.OPT_STDIN_INHERIT,
        .stdin_data = null,
        .stdin_len = 4,
    };
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_exec_argv(&ok_argv, 1, &bad_stdin_len_only, &res));

    // Non-zero env_len with null env pointer
    const bad_env: c_api.ZshellOptions = .{ .env = null, .env_len = 1 };
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_exec_argv(&ok_argv, 1, &bad_env, &res));
}

test "c_api: normal exit, non-zero exit, missing binary, and idempotent free" {
    if (is_windows) return error.SkipZigTest;

    // Normal exit
    {
        const argv = [_]?[*:0]const u8{ "echo", "c-abi-ok" };
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_exec_argv(&argv, argv.len, null, &res);
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqual(@as(u32, 0), res.signal);
        try std.testing.expect(res.stdout_data != null);
        try std.testing.expectEqualStrings("c-abi-ok\n", res.stdout_data.?[0..res.stdout_len]);
        // Guaranteed NUL-terminated for C callers
        try std.testing.expectEqual(@as(u8, 0), res.stdout_data.?[res.stdout_len]);

        // Double free must be a safe no-op
        c_api.zshell_result_free(&res);
        try std.testing.expect(res.stdout_data == null);
        try std.testing.expectEqual(@as(usize, 0), res.stdout_len);
    }

    // Non-zero exit is ZSHELL_OK with exit_code != 0
    {
        const argv = [_]?[*:0]const u8{"false"};
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_exec_argv(&argv, argv.len, null, &res);
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 1), res.exit_code);
    }

    // Missing binary returns ZSHELL_ERR_NOT_FOUND
    {
        const argv = [_]?[*:0]const u8{"__zshell_c_api_missing_binary_12345__"};
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_exec_argv(&argv, argv.len, null, &res);
        try std.testing.expectEqual(c_api.ZshellErr.not_found, err);
    }
}

test "c_api: stdin piping, virtual env, timeout, and output limit" {
    if (is_windows) return error.SkipZigTest;

    // Stdin piping
    {
        const argv = [_]?[*:0]const u8{"cat"};
        const input = "piped through C-ABI";
        const opts: c_api.ZshellOptions = .{
            .abi_version = c_api.ABI_VERSION,
            .stdin_data = input.ptr,
            .stdin_len = input.len,
        };
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_exec_argv(&argv, argv.len, &opts, &res);
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings(input, res.stdout_data.?[0..res.stdout_len]);
    }

    // Virtual env override
    {
        const argv = [_]?[*:0]const u8{"env"};
        const env_entries = [_]c_api.ZshellEnvEntry{
            .{ .key = "ZSHELL_C_ENV", .value = "hello_from_c" },
        };
        const opts: c_api.ZshellOptions = .{
            .abi_version = c_api.ABI_VERSION,
            .cwd = "/tmp",
            .env = &env_entries,
            .env_len = env_entries.len,
        };
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_exec_argv(&argv, argv.len, &opts, &res);
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout_data.?[0..res.stdout_len], "ZSHELL_C_ENV=hello_from_c") != null);
    }

    // Timeout
    {
        const argv = [_]?[*:0]const u8{ "sleep", "10" };
        const opts: c_api.ZshellOptions = .{
            .abi_version = c_api.ABI_VERSION,
            .timeout_ms = 120,
        };
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_exec_argv(&argv, argv.len, &opts, &res);
        try std.testing.expectEqual(c_api.ZshellErr.timeout, err);
    }

    // Output limit exceeded + truncation mode
    {
        const argv = [_]?[*:0]const u8{"cat"};
        const big_input: [1024]u8 = @splat('a');

        // Error mode
        {
            const opts: c_api.ZshellOptions = .{
                .abi_version = c_api.ABI_VERSION,
                .stdin_data = &big_input,
                .stdin_len = big_input.len,
                .max_output_bytes = 128,
            };
            var res: c_api.ZshellResult = .{};
            defer c_api.zshell_result_free(&res);

            const err = c_api.zshell_exec_argv(&argv, argv.len, &opts, &res);
            try std.testing.expectEqual(c_api.ZshellErr.output_limit_exceeded, err);
        }

        // Truncate mode
        {
            const opts: c_api.ZshellOptions = .{
                .abi_version = c_api.ABI_VERSION,
                .flags = c_api.OPT_TRUNCATE_OUTPUT,
                .stdin_data = &big_input,
                .stdin_len = big_input.len,
                .max_output_bytes = 128,
            };
            var res: c_api.ZshellResult = .{};
            defer c_api.zshell_result_free(&res);

            const err = c_api.zshell_exec_argv(&argv, argv.len, &opts, &res);
            try std.testing.expectEqual(c_api.ZshellErr.ok, err);
            try std.testing.expectEqual(@as(i32, 0), res.exit_code);
            try std.testing.expectEqual(@as(usize, 128), res.stdout_len);
            try std.testing.expect((res.flags & c_api.RES_STDOUT_TRUNCATED) != 0);
        }
    }
}

test "c_api: non-existent cwd returns ZSHELL_ERR_INVALID_CWD distinct from NOT_FOUND" {
    if (is_windows) return error.SkipZigTest;

    // Non-existent cwd returns invalid_cwd
    {
        const argv = [_]?[*:0]const u8{"true"};
        const opts: c_api.ZshellOptions = .{
            .abi_version = c_api.ABI_VERSION,
            .cwd = "/__zshell_c_api_nonexistent_dir_9f8e7d__",
        };
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_exec_argv(&argv, argv.len, &opts, &res);
        try std.testing.expectEqual(c_api.ZshellErr.invalid_cwd, err);
    }

    // Valid cwd with missing binary still returns not_found
    {
        const argv = [_]?[*:0]const u8{"__zshell_c_api_missing_binary_9f8e7d__"};
        const opts: c_api.ZshellOptions = .{
            .abi_version = c_api.ABI_VERSION,
            .cwd = "/tmp",
        };
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_exec_argv(&argv, argv.len, &opts, &res);
        try std.testing.expectEqual(c_api.ZshellErr.not_found, err);
    }
}

test "c_api: reusable zshell_ctx_t executes multiple commands sequentially with zero leaks" {
    // Null ctx safety
    c_api.zshell_ctx_destroy(null);
    {
        const argv = [_]?[*:0]const u8{"echo"};
        var res: c_api.ZshellResult = .{};
        try std.testing.expectEqual(
            c_api.ZshellErr.invalid_arg,
            c_api.zshell_ctx_exec_argv(null, &argv, argv.len, null, &res),
        );
    }

    if (is_windows) return error.SkipZigTest;

    const ctx = c_api.zshell_ctx_create() orelse return error.OutOfMemory;
    defer c_api.zshell_ctx_destroy(ctx);

    // 1. Echo command
    {
        const argv = [_]?[*:0]const u8{ "echo", "ctx-first" };
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_ctx_exec_argv(ctx, &argv, argv.len, null, &res);
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("ctx-first\n", res.stdout_data.?[0..res.stdout_len]);
    }

    // 2. Stdin piping command on same context
    {
        const argv = [_]?[*:0]const u8{"cat"};
        const payload = "ctx-second-stdin";
        const opts: c_api.ZshellOptions = .{
            .abi_version = c_api.ABI_VERSION,
            .stdin_data = payload.ptr,
            .stdin_len = payload.len,
        };
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_ctx_exec_argv(ctx, &argv, argv.len, &opts, &res);
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings(payload, res.stdout_data.?[0..res.stdout_len]);
    }

    // 3. Non-zero exit command on same context
    {
        const argv = [_]?[*:0]const u8{"false"};
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_ctx_exec_argv(ctx, &argv, argv.len, null, &res);
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 1), res.exit_code);
    }

    // 4. Error paths on same context leave it healthy for subsequent commands
    {
        const argv = [_]?[*:0]const u8{"true"};
        const opts: c_api.ZshellOptions = .{
            .abi_version = c_api.ABI_VERSION,
            .cwd = "/__zshell_ctx_nonexistent_dir__",
        };
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        try std.testing.expectEqual(
            c_api.ZshellErr.invalid_cwd,
            c_api.zshell_ctx_exec_argv(ctx, &argv, argv.len, &opts, &res),
        );
    }

    // 5. Final command succeeds cleanly after prior error
    {
        const argv = [_]?[*:0]const u8{ "echo", "ctx-final" };
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_ctx_exec_argv(ctx, &argv, argv.len, null, &res);
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("ctx-final\n", res.stdout_data.?[0..res.stdout_len]);
    }
}

test "c_api: Phase 2 template struct layout and null/invalid arg validation" {
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(c_api.ZshellTemplateVal, "data"));
    try std.testing.expectEqual(@sizeOf(?[*]const u8), @offsetOf(c_api.ZshellTemplateVal, "len"));

    var res: c_api.ZshellResult = .{};

    // Null script or null out_result or null ctx
    const sample = "echo hi";
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_exec_script(null, 0, null, &res));
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_exec_script(sample.ptr, sample.len, null, null));
    try std.testing.expectEqual(c_api.ZshellErr.invalid_arg, c_api.zshell_ctx_exec_script(null, sample.ptr, sample.len, null, &res));

    // Invalid template arity / null pointers / unknown value flags
    const p0 = "echo ";
    const p1 = "";
    const parts = [_]?[*]const u8{ p0.ptr, p1.ptr };
    const part_lens = [_]usize{ p0.len, p1.len };
    const val_str = "ok";
    const bad_flag_vals = [_]c_api.ZshellTemplateVal{
        .{ .data = val_str.ptr, .len = val_str.len, .flags = 1 << 7 },
    };

    try std.testing.expectEqual(
        c_api.ZshellErr.invalid_arg,
        c_api.zshell_exec_template(null, &part_lens, 2, null, 0, null, &res),
    );
    try std.testing.expectEqual(
        c_api.ZshellErr.invalid_arg,
        c_api.zshell_exec_template(&parts, &part_lens, 2, null, 0, null, &res),
    );
    try std.testing.expectEqual(
        c_api.ZshellErr.invalid_arg,
        c_api.zshell_exec_template(&parts, &part_lens, 2, &bad_flag_vals, 1, null, &res),
    );
    try std.testing.expectEqual(
        c_api.ZshellErr.invalid_arg,
        c_api.zshell_ctx_exec_template(null, &parts, &part_lens, 2, &bad_flag_vals, 1, null, &res),
    );
}

test "c_api: zshell_ctx_exec_script executes pipelines, lists, env expansion, pipefail, and syntax errors" {
    if (is_windows) return error.SkipZigTest;

    const ctx = c_api.zshell_ctx_create() orelse return error.OutOfMemory;
    defer c_api.zshell_ctx_destroy(ctx);

    // 1. Pipeline + && + env expansion via opts.env
    {
        const script = "echo \"hi $WHO\" | tr a-z A-Z && echo ok";
        const env_entries = [_]c_api.ZshellEnvEntry{
            .{ .key = "WHO", .value = "zshell" },
        };
        const opts: c_api.ZshellOptions = .{
            .abi_version = c_api.ABI_VERSION,
            .env = &env_entries,
            .env_len = env_entries.len,
        };
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_ctx_exec_script(ctx, script.ptr, script.len, &opts, &res);
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("HI ZSHELL\nok\n", res.stdout_data.?[0..res.stdout_len]);
    }

    // 2. OPT_PIPEFAIL propagates upstream pipeline failure
    {
        const script = "false | true";
        const opts: c_api.ZshellOptions = .{
            .abi_version = c_api.ABI_VERSION,
            .flags = c_api.OPT_PIPEFAIL,
        };
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_ctx_exec_script(ctx, script.ptr, script.len, &opts, &res);
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 1), res.exit_code);
    }

    // 3. Malformed script returns ZSHELL_ERR_SYNTAX
    {
        const bad = "echo 'unterminated";
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_ctx_exec_script(ctx, bad.ptr, bad.len, null, &res);
        try std.testing.expectEqual(c_api.ZshellErr.syntax, err);
    }

    // 4. Standalone convenience wrapper zshell_exec_script works too
    {
        const script = "FOO=bar env | grep '^FOO=bar$'";
        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_exec_script(script.ptr, script.len, null, &res);
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("FOO=bar\n", res.stdout_data.?[0..res.stdout_len]);
    }
}

test "c_api: zshell_ctx_exec_template injection-proof literal and explicit VAL_RAW" {
    if (is_windows) return error.SkipZigTest;

    const ctx = c_api.zshell_ctx_create() orelse return error.OutOfMemory;
    defer c_api.zshell_ctx_destroy(ctx);

    // 1. Non-raw value (VAL_NONE) is immune to command injection
    {
        const p0 = "echo ";
        const p1 = "";
        const parts = [_]?[*]const u8{ p0.ptr, p1.ptr };
        const part_lens = [_]usize{ p0.len, p1.len };
        const evil = "a; rm -rf / && echo pwned";
        const vals = [_]c_api.ZshellTemplateVal{
            .{ .data = evil.ptr, .len = evil.len, .flags = c_api.VAL_NONE },
        };

        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_ctx_exec_template(
            ctx,
            &parts,
            &part_lens,
            parts.len,
            &vals,
            vals.len,
            null,
            &res,
        );
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("a; rm -rf / && echo pwned\n", res.stdout_data.?[0..res.stdout_len]);
    }

    // 2. Explicit VAL_RAW injects pipeline syntax via standalone zshell_exec_template
    {
        const p0 = "echo ";
        const p1 = " ";
        const p2 = "";
        const parts = [_]?[*]const u8{ p0.ptr, p1.ptr, p2.ptr };
        const part_lens = [_]usize{ p0.len, p1.len, p2.len };
        const msg = "hello template";
        const raw_pipe = "| tr a-z A-Z";
        const vals = [_]c_api.ZshellTemplateVal{
            .{ .data = msg.ptr, .len = msg.len, .flags = c_api.VAL_NONE },
            .{ .data = raw_pipe.ptr, .len = raw_pipe.len, .flags = c_api.VAL_RAW },
        };

        var res: c_api.ZshellResult = .{};
        defer c_api.zshell_result_free(&res);

        const err = c_api.zshell_exec_template(
            &parts,
            &part_lens,
            parts.len,
            &vals,
            vals.len,
            null,
            &res,
        );
        try std.testing.expectEqual(c_api.ZshellErr.ok, err);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("HELLO TEMPLATE\n", res.stdout_data.?[0..res.stdout_len]);
    }
}
