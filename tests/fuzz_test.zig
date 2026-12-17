const std = @import("std");
const zshell = @import("zshell");

/// Self-contained deterministic SplitMix64 PRNG for reproducible fuzzing
/// across platforms and Zig versions.
const FuzzRng = struct {
    state: u64,

    fn init(seed: u64) FuzzRng {
        return .{ .state = seed };
    }

    fn nextU64(self: *FuzzRng) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    fn nextByte(self: *FuzzRng) u8 {
        return @truncate(self.nextU64());
    }

    fn below(self: *FuzzRng, bound: usize) usize {
        if (bound <= 1) return 0;
        return @intCast(self.nextU64() % @as(u64, @intCast(bound)));
    }
};

fn repeatString(allocator: std.mem.Allocator, unit: []const u8, count: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, unit.len * count);
    for (0..count) |_| {
        try out.appendSlice(allocator, unit);
    }
    return try out.toOwnedSlice(allocator);
}

// ============================================================================
// Command Substitution $(...) Tests
// ============================================================================

test "cmd_sub: basic unquoted, double-quoted, multiple, empty, and trailing newline stripping" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 1. Basic unquoted substitution
    {
        var res = try zshell.execScript(allocator, io, "echo $(echo hello)", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("hello\n", res.stdout);
    }

    // 2. Inside double quotes with surrounding text
    {
        var res = try zshell.execScript(allocator, io, "echo \"hello $(echo world)!\"", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("hello world!\n", res.stdout);
    }

    // 3. Multiple substitutions concatenated in a single word
    {
        var res = try zshell.execScript(allocator, io, "echo $(echo alpha)-$(echo beta)", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("alpha-beta\n", res.stdout);
    }

    // 4. Quoted parentheses inside command substitution
    {
        var res = try zshell.execScript(allocator, io, "echo \"pre$(echo \"inner ) paren\")post\"", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("preinner ) parenpost\n", res.stdout);
    }

    // 5. Empty command substitution expands to empty string
    {
        var res = try zshell.execScript(allocator, io, "echo \"x$()y\"", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("xy\n", res.stdout);
    }

    // 6. All trailing newlines are stripped while internal newlines are preserved
    {
        var res = try zshell.execScript(allocator, io, "echo \"$(echo a; echo b; echo; echo)\"", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("a\nb\n", res.stdout);
    }
}

test "cmd_sub: nested substitutions, pipelines, assignments, and redirect targets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 1. Nested $(echo $(echo hi))
    {
        var res = try zshell.execScript(allocator, io, "echo $(echo $(echo hi))", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("hi\n", res.stdout);
    }

    // 2. Three levels deep
    {
        var res = try zshell.execScript(allocator, io, "echo $(echo $(echo $(echo deep)))", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("deep\n", res.stdout);
    }

    // 3. Pipeline inside command substitution
    {
        var res = try zshell.execScript(allocator, io, "echo $(echo piped | cat)", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("piped\n", res.stdout);
    }

    // 4. Command substitution in redirect target
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();

        const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
        defer allocator.free(tmp_path);

        var res = try zshell.execScript(
            allocator,
            io,
            "echo dynamic_content > $(echo out.txt) && cat out.txt",
            .{ .cwd = tmp_path },
        );
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("dynamic_content\n", res.stdout);
    }
}

test "cmd_sub: isolated subshell virtual cwd does not mutate parent session" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const host_cwd_before = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(host_cwd_before);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "sub", .default_dir);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const sub_path = try std.fs.path.join(allocator, &.{ tmp_path, "sub" });
    defer allocator.free(sub_path);

    var res = try zshell.execScript(allocator, io, "echo $(cd sub && pwd); pwd", .{
        .cwd = tmp_path,
    });
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    const expected = try std.fmt.allocPrint(allocator, "{s}\n{s}\n", .{ sub_path, tmp_path });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, res.stdout);

    const host_cwd_after = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(host_cwd_after);
    try std.testing.expectEqualStrings(host_cwd_before, host_cwd_after);
}

test "cmd_sub: single quotes and non-raw template values never execute substitutions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 1. Single quotes treat $(...) as literal text
    {
        var res = try zshell.execScript(allocator, io, "echo '$(echo no)'", .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("$(echo no)\n", res.stdout);
    }

    // 2. Non-raw template interpolation is never executed as $(...)
    {
        const parts = [_][]const u8{ "echo ", "" };
        const values = [_]zshell.TemplateValue{
            .{ .data = "$(echo pwned)", .is_raw = false },
        };

        var res = try zshell.execTemplate(allocator, io, &parts, &values, .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("$(echo pwned)\n", res.stdout);
    }

    // 3. Non-raw value interpolated INSIDE $(echo ...) cannot break out of $(...)
    {
        const parts = [_][]const u8{ "echo $(echo ", ")" };
        const values = [_]zshell.TemplateValue{
            .{ .data = ") ; echo pwned", .is_raw = false },
        };

        var res = try zshell.execTemplate(allocator, io, &parts, &values, .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings(") ; echo pwned\n", res.stdout);
    }

    // 4. Explicit raw template fragment CAN inject $(...)
    {
        const parts = [_][]const u8{ "echo ", "" };
        const values = [_]zshell.TemplateValue{
            .{ .data = "$(echo allowed)", .is_raw = true },
        };

        var res = try zshell.execTemplate(allocator, io, &parts, &values, .{});
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("allowed\n", res.stdout);
    }
}

test "cmd_sub: unclosed syntax errors, max_ast_depth, and max_output_bytes enforcement" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 1. Unclosed $(... returns InvalidSubstitution
    try std.testing.expectError(
        error.InvalidSubstitution,
        zshell.execScript(allocator, io, "echo $(echo hi", .{}),
    );
    try std.testing.expectError(
        error.InvalidSubstitution,
        zshell.execScript(allocator, io, "echo $(echo $(echo hi)", .{}),
    );
    try std.testing.expectError(
        error.InvalidSubstitution,
        zshell.execScript(allocator, io, "echo \"hello $(echo hi\"", .{}),
    );

    // 2. Depth limit enforced via limits.max_ast_depth
    var lim = zshell.Limits.default;
    lim.max_ast_depth = 2;
    try std.testing.expectError(
        error.AstDepthExceeded,
        zshell.execScript(allocator, io, "echo $(echo $(echo hi))", .{ .limits = lim }),
    );

    // 3. Shared limits.max_output_bytes enforced inside $(...)
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const payload = try allocator.alloc(u8, 4096);
    defer allocator.free(payload);
    @memset(payload, 'A');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = payload });

    var out_lim = zshell.Limits.default;
    out_lim.max_output_bytes = 64;
    try std.testing.expectError(
        error.OutputLimitExceeded,
        zshell.execScript(allocator, io, "echo $(cat big.txt)", .{
            .cwd = tmp_path,
            .limits = out_lim,
        }),
    );
}

// ============================================================================
// Deterministic Fuzzing & Malformed-Input Hardening Tests
// ============================================================================

test "fuzz: lexer and parser handle random shell-special and arbitrary byte streams safely" {
    const allocator = std.testing.allocator;

    var env = zshell.VirtualEnv.initEmpty(allocator);
    defer env.deinit();
    try env.set("FOO", "bar");
    try env.set("X", "1");

    const fuzz_limits: zshell.Limits = .{
        .max_command_bytes = 4096,
        .max_ast_depth = 16,
        .max_pipeline_stages = 16,
        .max_argv_count = 64,
        .max_output_bytes = 4096,
        .max_glob_matches = 64,
    };

    const shell_alphabet = " \t\n;'\"\\|$(){}&<>#*?=!a1_\x00";
    var rng = FuzzRng.init(0x5a53_4845_4c4c_0001);
    var buf: [160]u8 = undefined;

    // 1. 256 deterministic shell-special byte streams
    for (0..256) |_| {
        const len = rng.below(buf.len + 1);
        for (0..len) |i| {
            buf[i] = shell_alphabet[rng.below(shell_alphabet.len)];
        }
        const input = buf[0..len];

        if (zshell.lexer.tokenizeScript(allocator, input, &env, fuzz_limits)) |tokens| {
            var owned = tokens;
            owned.deinit(allocator);
        } else |_| {}

        if (zshell.parseScript(allocator, input, &env, fuzz_limits)) |ast| {
            var owned = ast;
            owned.deinit();
        } else |_| {}
    }

    // 2. 128 deterministic arbitrary raw byte streams (0x00..0xFF)
    for (0..128) |_| {
        const len = rng.below(129);
        for (0..len) |i| {
            buf[i] = rng.nextByte();
        }
        const input = buf[0..len];

        if (zshell.lexer.tokenizeScript(allocator, input, &env, fuzz_limits)) |tokens| {
            var owned = tokens;
            owned.deinit(allocator);
        } else |_| {}

        if (zshell.parseScript(allocator, input, &env, fuzz_limits)) |ast| {
            var owned = ast;
            owned.deinit();
        } else |_| {}
    }
}

test "fuzz: tagged templates handle random raw/non-raw values and invalid arities" {
    const allocator = std.testing.allocator;

    const fuzz_limits: zshell.Limits = .{
        .max_command_bytes = 4096,
        .max_ast_depth = 12,
        .max_pipeline_stages = 12,
        .max_argv_count = 64,
        .max_output_bytes = 4096,
        .max_glob_matches = 64,
    };

    // Invalid arities must return InvalidTemplateArity cleanly
    {
        const parts_one = [_][]const u8{"echo "};
        const vals_two = [_]zshell.TemplateValue{
            .{ .data = "a", .is_raw = false },
            .{ .data = "b", .is_raw = false },
        };
        try std.testing.expectError(
            error.InvalidTemplateArity,
            zshell.lexer.tokenizeTemplate(allocator, &parts_one, &vals_two, null, fuzz_limits),
        );
        try std.testing.expectError(
            error.InvalidTemplateArity,
            zshell.parseTemplate(allocator, &parts_one, &vals_two, null, fuzz_limits),
        );

        const parts_three = [_][]const u8{ "a", "b", "c" };
        const vals_one = [_]zshell.TemplateValue{.{ .data = "x", .is_raw = false }};
        try std.testing.expectError(
            error.InvalidTemplateArity,
            zshell.lexer.tokenizeTemplate(allocator, &parts_three, &vals_one, null, fuzz_limits),
        );
    }

    const alphabet = " \t;'\"\\|$(){}<>#a0\x00";
    var rng = FuzzRng.init(0x5a53_4845_4c4c_0002);
    var p0: [32]u8 = undefined;
    var p1: [32]u8 = undefined;
    var p2: [32]u8 = undefined;
    var v0: [32]u8 = undefined;
    var v1: [32]u8 = undefined;

    for (0..128) |_| {
        const l_p0 = rng.below(p0.len + 1);
        const l_p1 = rng.below(p1.len + 1);
        const l_p2 = rng.below(p2.len + 1);
        const l_v0 = rng.below(v0.len + 1);
        const l_v1 = rng.below(v1.len + 1);

        for (0..l_p0) |i| p0[i] = alphabet[rng.below(alphabet.len)];
        for (0..l_p1) |i| p1[i] = alphabet[rng.below(alphabet.len)];
        for (0..l_p2) |i| p2[i] = alphabet[rng.below(alphabet.len)];
        for (0..l_v0) |i| v0[i] = alphabet[rng.below(alphabet.len)];
        for (0..l_v1) |i| v1[i] = alphabet[rng.below(alphabet.len)];

        const parts = [_][]const u8{ p0[0..l_p0], p1[0..l_p1], p2[0..l_p2] };
        const vals = [_]zshell.TemplateValue{
            .{ .data = v0[0..l_v0], .is_raw = (rng.nextU64() & 1) != 0 },
            .{ .data = v1[0..l_v1], .is_raw = (rng.nextU64() & 1) != 0 },
        };

        if (zshell.parseTemplate(allocator, &parts, &vals, null, fuzz_limits)) |ast| {
            var owned = ast;
            owned.deinit();
        } else |_| {}
    }
}

test "fuzz: adversarial deeply nested substitutions, chains, unbalanced tokens, and oversized scripts" {
    const allocator = std.testing.allocator;
    const lim = zshell.Limits.default;

    // 1. 200 unclosed nested $( -> caught by lexer depth guard with zero recursion
    {
        const deep_open = try allocator.alloc(u8, 400);
        defer allocator.free(deep_open);
        for (0..200) |i| {
            deep_open[i * 2] = '$';
            deep_open[i * 2 + 1] = '(';
        }
        try std.testing.expectError(
            error.AstDepthExceeded,
            zshell.parseScript(allocator, deep_open, null, lim),
        );
    }

    // 2. Balanced nested $(echo ...) exceeding max_ast_depth -> AstDepthExceeded
    {
        var sb: std.ArrayList(u8) = .empty;
        defer sb.deinit(allocator);
        const nest_count = lim.max_ast_depth + 5;
        for (0..nest_count) |_| try sb.appendSlice(allocator, "$(echo ");
        try sb.appendSlice(allocator, "x");
        for (0..nest_count) |_| try sb.append(allocator, ')');

        try std.testing.expectError(
            error.AstDepthExceeded,
            zshell.parseScript(allocator, sb.items, null, lim),
        );
    }

    // 3. Long pipeline chain exceeds max_pipeline_stages
    {
        var sb: std.ArrayList(u8) = .empty;
        defer sb.deinit(allocator);
        try sb.appendSlice(allocator, "a");
        for (0..lim.max_pipeline_stages + 5) |_| {
            try sb.appendSlice(allocator, " | a");
        }
        try std.testing.expectError(
            error.PipelineStageLimitExceeded,
            zshell.parseScript(allocator, sb.items, null, lim),
        );
    }

    // 4. Long list chains (&&, ||, ;) enforce max_ast_depth and clean up without leaks
    for ([_][]const u8{ " && a", " || a", " ; a" }) |sep| {
        var sb: std.ArrayList(u8) = .empty;
        defer sb.deinit(allocator);
        try sb.appendSlice(allocator, "a");
        for (0..lim.max_ast_depth + 5) |_| {
            try sb.appendSlice(allocator, sep);
        }
        try std.testing.expectError(
            error.AstDepthExceeded,
            zshell.parseScript(allocator, sb.items, null, lim),
        );

        sb.clearRetainingCapacity();
        try sb.appendSlice(allocator, "a");
        for (0..32) |_| {
            try sb.appendSlice(allocator, sep);
        }
        var ast = try zshell.parseScript(allocator, sb.items, null, lim);
        ast.deinit();
    }

    // 5. Oversized script exceeding max_command_bytes
    {
        var small_lim = lim;
        small_lim.max_command_bytes = 64;
        var huge: [128]u8 = undefined;
        @memset(&huge, 'a');
        try std.testing.expectError(
            error.CommandLimitExceeded,
            zshell.parseScript(allocator, &huge, null, small_lim),
        );
    }

    // 6. Malformed single-edge cases
    const bad_cases = [_][]const u8{
        "'unterminated",
        "\"unterminated",
        "echo \\",
        "| echo",
        "echo |",
        "&& echo",
        "echo &&",
        "|| echo",
        "echo ||",
        "echo >",
        "echo <",
        "echo 2>",
        "echo ${UNCLOSED",
        "echo ${}",
        "echo $(",
        "echo $(echo 'unclosed)",
        "echo $(echo \"unclosed)",
        "echo \x00\x00\x00",
    };
    for (bad_cases) |case| {
        if (zshell.parseScript(allocator, case, null, lim)) |ast| {
            var owned = ast;
            owned.deinit();
        } else |_| {}
    }
}

test "fuzz: glob brace expansion bombs and random wildcard matching" {
    const allocator = std.testing.allocator;

    // 1. Exponential brace bomb: {a,b} repeated 25 times (33.5M combinations)
    {
        const bomb = try repeatString(allocator, "{a,b}", 25);
        defer allocator.free(bomb);
        try std.testing.expectError(
            error.GlobLimitExceeded,
            zshell.glob.expandBraces(allocator, bomb, 128),
        );
    }

    // 2. Nested brace bomb
    {
        const nested_bomb = try repeatString(allocator, "{a,{b,{c,{d,e}}}}", 10);
        defer allocator.free(nested_bomb);
        try std.testing.expectError(
            error.GlobLimitExceeded,
            zshell.glob.expandBraces(allocator, nested_bomb, 128),
        );
    }

    // 3. Adversarial pathological wildcard matching must remain fast (iterative O(N*M))
    {
        const pattern = "*a*a*a*a*a*a*a*a*a*a*b";
        var non_match: [128]u8 = undefined;
        @memset(&non_match, 'a');
        try std.testing.expect(!zshell.glob.matchSegment(pattern, &non_match));
    }

    // 4. 256 deterministic random patterns for expandBraces and matchSegment
    const glob_alphabet = "ab{,}*?/\x00\\";
    var rng = FuzzRng.init(0x5a53_4845_4c4c_0003);
    var pbuf: [64]u8 = undefined;
    var sbuf: [64]u8 = undefined;

    for (0..256) |_| {
        const plen = rng.below(pbuf.len + 1);
        const slen = rng.below(sbuf.len + 1);
        for (0..plen) |i| pbuf[i] = glob_alphabet[rng.below(glob_alphabet.len)];
        for (0..slen) |i| sbuf[i] = glob_alphabet[rng.below(glob_alphabet.len)];

        const pat = pbuf[0..plen];
        const txt = sbuf[0..slen];

        _ = zshell.glob.matchSegment(pat, txt);

        if (zshell.glob.expandBraces(allocator, pat, 64)) |expanded| {
            zshell.glob.freeSliceList(allocator, expanded);
        } else |_| {}
    }
}
