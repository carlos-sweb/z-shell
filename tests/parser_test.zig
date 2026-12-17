const std = @import("std");
const zshell = @import("zshell");

test "parser: quotes, backslash escaping, line continuation, comments, and env expansion" {
    const allocator = std.testing.allocator;

    var venv = zshell.VirtualEnv.initEmpty(allocator);
    defer venv.deinit();
    try venv.set("USER_NAME", "alice");
    try venv.set("GREETING", "hello world");

    const script =
        \\# leading comment
        \\echo 'literal $USER_NAME' "expanded $USER_NAME and ${GREETING}" escaped\ space \
        \\  "quote\"and\\slash\$raw" '' "" # trailing comment
    ;

    var parsed = try zshell.parseScript(allocator, script, &venv, .default);
    defer parsed.deinit();

    const root = parsed.root orelse return error.TestUnexpectedResult;
    const pl = switch (root.*) {
        .pipeline => |p| p,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(!pl.negated);
    try std.testing.expectEqual(@as(usize, 1), pl.stages.len);

    const cmd = pl.stages[0];
    try std.testing.expectEqual(@as(usize, 0), cmd.assignments.len);
    try std.testing.expectEqual(@as(usize, 7), cmd.argv.len);
    try std.testing.expectEqualStrings("echo", cmd.argv[0]);
    try std.testing.expectEqualStrings("literal $USER_NAME", cmd.argv[1]);
    try std.testing.expectEqualStrings("expanded alice and hello world", cmd.argv[2]);
    try std.testing.expectEqualStrings("escaped space", cmd.argv[3]);
    try std.testing.expectEqualStrings("quote\"and\\slash$raw", cmd.argv[4]);
    try std.testing.expectEqualStrings("", cmd.argv[5]);
    try std.testing.expectEqualStrings("", cmd.argv[6]);
}

test "parser: empty and comment-only scripts return null root" {
    const allocator = std.testing.allocator;

    const inputs = [_][]const u8{
        "",
        "   \t\r\n  ",
        "# just a comment",
        "# line 1\n# line 2\n",
    };

    for (inputs) |src| {
        var parsed = try zshell.parseScript(allocator, src, null, .default);
        defer parsed.deinit();
        try std.testing.expect(parsed.root == null);
    }
}

test "parser: tagged template non-raw values are atomic and immune to injection" {
    const allocator = std.testing.allocator;

    var venv = zshell.VirtualEnv.initEmpty(allocator);
    defer venv.deinit();
    try venv.set("SECRET", "topsecret");

    // Malicious payload containing operators, redirections, quotes, and $VAR
    const evil = "a; rm -rf / && echo pwned | cat > /tmp/x $SECRET 'unclosed";
    const parts = [_][]const u8{ "echo ", "" };
    const values = [_]zshell.TemplateValue{
        .{ .data = evil, .is_raw = false },
    };

    var parsed = try zshell.parseTemplate(allocator, &parts, &values, &venv, .default);
    defer parsed.deinit();

    const root = parsed.root orelse return error.TestUnexpectedResult;
    const pl = switch (root.*) {
        .pipeline => |p| p,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), pl.stages.len);
    const cmd = pl.stages[0];
    try std.testing.expectEqual(@as(usize, 0), cmd.assignments.len);
    try std.testing.expectEqual(@as(usize, 0), cmd.redirects.len);
    try std.testing.expectEqual(@as(usize, 2), cmd.argv.len);
    try std.testing.expectEqualStrings("echo", cmd.argv[0]);
    try std.testing.expectEqualStrings(evil, cmd.argv[1]);
}

test "parser: non-raw template value cannot inject inline env assignment or negation" {
    const allocator = std.testing.allocator;

    // Interpolated `FOO=bar` at position 0 must become argv[0], NOT an env assignment.
    {
        const parts = [_][]const u8{ "", " echo ok" };
        const values = [_]zshell.TemplateValue{
            .{ .data = "FOO=bar", .is_raw = false },
        };
        var parsed = try zshell.parseTemplate(allocator, &parts, &values, null, .default);
        defer parsed.deinit();

        const cmd = parsed.root.?.pipeline.stages[0];
        try std.testing.expectEqual(@as(usize, 0), cmd.assignments.len);
        try std.testing.expectEqual(@as(usize, 3), cmd.argv.len);
        try std.testing.expectEqualStrings("FOO=bar", cmd.argv[0]);
    }

    // Interpolated `!` at position 0 must become argv[0], NOT pipeline negation.
    {
        const parts = [_][]const u8{ "", " arg" };
        const values = [_]zshell.TemplateValue{
            .{ .data = "!", .is_raw = false },
        };
        var parsed = try zshell.parseTemplate(allocator, &parts, &values, null, .default);
        defer parsed.deinit();

        const pl = parsed.root.?.pipeline;
        try std.testing.expect(!pl.negated);
        try std.testing.expectEqualStrings("!", pl.stages[0].argv[0]);
    }
}

test "parser: tagged template raw values inject shell syntax explicitly" {
    const allocator = std.testing.allocator;

    const parts = [_][]const u8{ "echo ", " ", "" };
    const values = [_]zshell.TemplateValue{
        .{ .data = "hello world", .is_raw = false },
        .{ .data = "| tr a-z A-Z && echo done", .is_raw = true },
    };

    var parsed = try zshell.parseTemplate(allocator, &parts, &values, null, .default);
    defer parsed.deinit();

    const root = parsed.root orelse return error.TestUnexpectedResult;
    const bin = switch (root.*) {
        .binary => |b| b,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(zshell.ast.ListOp.and_if, bin.op);

    const left_pl = bin.left.pipeline;
    try std.testing.expectEqual(@as(usize, 2), left_pl.stages.len);
    try std.testing.expectEqualStrings("echo", left_pl.stages[0].argv[0]);
    try std.testing.expectEqualStrings("hello world", left_pl.stages[0].argv[1]);
    try std.testing.expectEqualStrings("tr", left_pl.stages[1].argv[0]);

    const right_pl = bin.right.pipeline;
    try std.testing.expectEqual(@as(usize, 1), right_pl.stages.len);
    try std.testing.expectEqualStrings("echo", right_pl.stages[0].argv[0]);
    try std.testing.expectEqualStrings("done", right_pl.stages[0].argv[1]);
}

test "parser: pipelines, inline assignments, negation, lists, and all redirections" {
    const allocator = std.testing.allocator;

    const script =
        "! FOO=1 BAR='two three' cmd1 < in.txt > out.txt 2>> err.txt | cmd2 2>&1 1>&2 &> all.txt &>> all2.txt && cmd3 || cmd4; cmd5";

    var parsed = try zshell.parseScript(allocator, script, null, .default);
    defer parsed.deinit();

    // Top level: (and_or) ; cmd5
    const top = parsed.root.?.binary;
    try std.testing.expectEqual(zshell.ast.ListOp.seq, top.op);
    try std.testing.expectEqualStrings("cmd5", top.right.pipeline.stages[0].argv[0]);

    // Left of `;`: ((pipeline && cmd3) || cmd4)
    const or_node = top.left.binary;
    try std.testing.expectEqual(zshell.ast.ListOp.or_if, or_node.op);
    try std.testing.expectEqualStrings("cmd4", or_node.right.pipeline.stages[0].argv[0]);

    const and_node = or_node.left.binary;
    try std.testing.expectEqual(zshell.ast.ListOp.and_if, and_node.op);
    try std.testing.expectEqualStrings("cmd3", and_node.right.pipeline.stages[0].argv[0]);

    const pl = and_node.left.pipeline;
    try std.testing.expect(pl.negated);
    try std.testing.expectEqual(@as(usize, 2), pl.stages.len);

    // Stage 0: assignments + argv + redirects
    const s0 = pl.stages[0];
    try std.testing.expectEqual(@as(usize, 2), s0.assignments.len);
    try std.testing.expectEqualStrings("FOO", s0.assignments[0].key);
    try std.testing.expectEqualStrings("1", s0.assignments[0].value);
    try std.testing.expectEqualStrings("BAR", s0.assignments[1].key);
    try std.testing.expectEqualStrings("two three", s0.assignments[1].value);
    try std.testing.expectEqualStrings("cmd1", s0.argv[0]);
    try std.testing.expectEqual(@as(usize, 3), s0.redirects.len);
    try std.testing.expectEqual(zshell.ast.RedirectKind.stdin_file, s0.redirects[0].kind);
    try std.testing.expectEqualStrings("in.txt", s0.redirects[0].target.?);
    try std.testing.expectEqual(zshell.ast.RedirectKind.stdout_truncate, s0.redirects[1].kind);
    try std.testing.expectEqualStrings("out.txt", s0.redirects[1].target.?);
    try std.testing.expectEqual(zshell.ast.RedirectKind.stderr_append, s0.redirects[2].kind);
    try std.testing.expectEqualStrings("err.txt", s0.redirects[2].target.?);

    // Stage 1: fd dup & combined redirects
    const s1 = pl.stages[1];
    try std.testing.expectEqual(@as(usize, 4), s1.redirects.len);
    try std.testing.expectEqual(zshell.ast.RedirectKind.stderr_to_stdout, s1.redirects[0].kind);
    try std.testing.expect(s1.redirects[0].target == null);
    try std.testing.expectEqual(zshell.ast.RedirectKind.stdout_to_stderr, s1.redirects[1].kind);
    try std.testing.expect(s1.redirects[1].target == null);
    try std.testing.expectEqual(zshell.ast.RedirectKind.both_truncate, s1.redirects[2].kind);
    try std.testing.expectEqualStrings("all.txt", s1.redirects[2].target.?);
    try std.testing.expectEqual(zshell.ast.RedirectKind.both_append, s1.redirects[3].kind);
    try std.testing.expectEqualStrings("all2.txt", s1.redirects[3].target.?);
}

test "parser: syntax errors on malformed inputs" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.UnterminatedQuote, zshell.parseScript(allocator, "echo 'unclosed", null, .default));
    try std.testing.expectError(error.UnterminatedQuote, zshell.parseScript(allocator, "echo \"unclosed", null, .default));
    try std.testing.expectError(error.TrailingBackslash, zshell.parseScript(allocator, "echo trailing\\", null, .default));
    try std.testing.expectError(error.InvalidSubstitution, zshell.parseScript(allocator, "echo ${UNCLOSED", null, .default));
    try std.testing.expectError(error.InvalidSubstitution, zshell.parseScript(allocator, "echo ${}", null, .default));
    try std.testing.expectError(error.InvalidSubstitution, zshell.parseScript(allocator, "echo ${1BAD}", null, .default));
    try std.testing.expectError(error.TrailingOperator, zshell.parseScript(allocator, "echo hi |", null, .default));
    try std.testing.expectError(error.TrailingOperator, zshell.parseScript(allocator, "echo hi &&", null, .default));
    try std.testing.expectError(error.TrailingOperator, zshell.parseScript(allocator, "echo hi ||", null, .default));
    try std.testing.expectError(error.TrailingOperator, zshell.parseScript(allocator, "echo hi && || echo no", null, .default));
    try std.testing.expectError(error.MissingRedirectTarget, zshell.parseScript(allocator, "echo hi >", null, .default));
    try std.testing.expectError(error.MissingRedirectTarget, zshell.parseScript(allocator, "echo hi < | cat", null, .default));
    try std.testing.expectError(error.MissingRedirectTarget, zshell.parseScript(allocator, "echo hi 2>>", null, .default));
    try std.testing.expectError(error.SyntaxError, zshell.parseScript(allocator, "; echo hi", null, .default));
    try std.testing.expectError(error.SyntaxError, zshell.parseScript(allocator, "echo a ;; echo b", null, .default));
    try std.testing.expectError(error.SyntaxError, zshell.parseScript(allocator, "&& echo hi", null, .default));
    try std.testing.expectError(error.SyntaxError, zshell.parseScript(allocator, "| echo hi", null, .default));
    try std.testing.expectError(error.SyntaxError, zshell.parseScript(allocator, "echo hi & echo bg", null, .default));
    try std.testing.expectError(error.SyntaxError, zshell.parseScript(allocator, "!", null, .default));
    try std.testing.expectError(error.EmptyCommand, zshell.parseScript(allocator, "FOO=bar", null, .default));
    try std.testing.expectError(error.EmptyCommand, zshell.parseScript(allocator, "> out.txt", null, .default));
}

test "parser: anti-DoS limit enforcement (command bytes, ast depth, pipeline stages, argv count)" {
    const allocator = std.testing.allocator;

    // Command byte ceiling
    {
        var lim = zshell.Limits.default;
        lim.max_command_bytes = 10;
        try std.testing.expectError(
            error.CommandLimitExceeded,
            zshell.parseScript(allocator, "echo 1234567890", null, lim),
        );
    }

    // Pipeline stage ceiling
    {
        var lim = zshell.Limits.default;
        lim.max_pipeline_stages = 2;
        try std.testing.expectError(
            error.PipelineStageLimitExceeded,
            zshell.parseScript(allocator, "a | b | c", null, lim),
        );
    }

    // AST depth ceiling
    {
        var lim = zshell.Limits.default;
        lim.max_ast_depth = 3;
        try std.testing.expectError(
            error.AstDepthExceeded,
            zshell.parseScript(allocator, "a && b && c && d", null, lim),
        );
    }

    // Argv count ceiling
    {
        var lim = zshell.Limits.default;
        lim.max_argv_count = 3;
        try std.testing.expectError(
            error.ArgvLimitExceeded,
            zshell.parseScript(allocator, "echo a b c", null, lim),
        );
    }
}
