const std = @import("std");
const builtin = @import("builtin");
const zshell = @import("zshell");

const is_windows = builtin.os.tag == .windows;

test "builtins: cd and pwd persist virtual cwd across commands without mutating host cwd" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const host_cwd_before = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(host_cwd_before);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.createDirPath(io, "sub/nested");

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // 1. `cd sub && pwd` persists virtual cwd across sequential/conditional commands
    {
        var res = try zshell.execScript(allocator, io, "cd sub && pwd && cd nested && pwd", .{
            .cwd = tmp_path,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        const expected_sub = try std.fs.path.join(allocator, &.{ tmp_path, "sub" });
        defer allocator.free(expected_sub);
        const expected_nested = try std.fs.path.join(allocator, &.{ tmp_path, "sub", "nested" });
        defer allocator.free(expected_nested);
        const expected_out = try std.fmt.allocPrint(allocator, "{s}\n{s}\n", .{ expected_sub, expected_nested });
        defer allocator.free(expected_out);

        try std.testing.expectEqualStrings(expected_out, res.stdout);
    }

    // 2. `cd -` switches back to OLDPWD and prints the directory
    {
        var res = try zshell.execScript(allocator, io, "cd sub && cd -", .{
            .cwd = tmp_path,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        const expected = try std.fmt.allocPrint(allocator, "{s}\n", .{tmp_path});
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, res.stdout);
    }

    // 3. `cd` with no args uses VirtualEnv HOME
    {
        var venv = zshell.VirtualEnv.initEmpty(allocator);
        defer venv.deinit();
        const sub_abs = try std.fs.path.join(allocator, &.{ tmp_path, "sub" });
        defer allocator.free(sub_abs);
        try venv.set("HOME", sub_abs);

        var res = try zshell.execScript(allocator, io, "cd && pwd", .{
            .cwd = tmp_path,
            .env = &venv,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        const expected = try std.fmt.allocPrint(allocator, "{s}\n", .{sub_abs});
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, res.stdout);
    }

    // 4. `cd` inside a multi-stage pipeline runs in subshell isolation (does NOT mutate parent cwd)
    {
        var res = try zshell.execScript(allocator, io, "cd sub | cat; pwd", .{
            .cwd = tmp_path,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        const expected = try std.fmt.allocPrint(allocator, "{s}\n", .{tmp_path});
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, res.stdout);
    }

    // 5. `cd` to missing directory returns exit_code 1 with stderr diagnostic
    {
        var res = try zshell.execScript(allocator, io, "cd does_not_exist", .{
            .cwd = tmp_path,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 1), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "does_not_exist") != null);
    }

    // Host process cwd must be completely unchanged
    const host_cwd_after = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(host_cwd_after);
    try std.testing.expectEqualStrings(host_cwd_before, host_cwd_after);
}

test "builtins: echo (-n, -e), true, false, and which" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // echo basic, -n, -e, -ne
    {
        var r1 = try zshell.execScript(allocator, io, "echo hello world", .{});
        defer r1.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), r1.exit_code);
        try std.testing.expectEqualStrings("hello world\n", r1.stdout);

        var r2 = try zshell.execScript(allocator, io, "echo -n no_newline", .{});
        defer r2.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), r2.exit_code);
        try std.testing.expectEqualStrings("no_newline", r2.stdout);

        var r3 = try zshell.execScript(allocator, io, "echo -ne 'a\\nb\\tc\\\\d'", .{});
        defer r3.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), r3.exit_code);
        try std.testing.expectEqualStrings("a\nb\tc\\d", r3.stdout);
    }

    // true and false
    {
        var rt = try zshell.execScript(allocator, io, "true", .{});
        defer rt.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), rt.exit_code);

        var rf = try zshell.execScript(allocator, io, "false", .{});
        defer rf.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 1), rf.exit_code);
    }

    // which resolves builtins, VirtualEnv PATH entries, and reports missing commands
    {
        var r_builtin = try zshell.execScript(allocator, io, "which cd", .{});
        defer r_builtin.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), r_builtin.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r_builtin.stdout, "cd") != null);

        var r_missing = try zshell.execScript(allocator, io, "which __zshell_nonexistent_cmd_999__", .{});
        defer r_missing.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 1), r_missing.exit_code);
        try std.testing.expect(r_missing.stderr.len > 0);
    }

    if (!is_windows) {
        var r_ext = try zshell.execScript(allocator, io, "which env", .{});
        defer r_ext.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), r_ext.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r_ext.stdout, "env") != null);
    }
}

test "builtins: mkdir -p, touch, cp -r, mv, rm -rf, cat, and ls (-a, -l, -1)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // 1. mkdir -p + touch + echo > file + cat
    {
        var res = try zshell.execScript(
            allocator,
            io,
            "mkdir -p a/b/c && touch a/empty.txt a/.hidden && echo 'hello file' > a/b/data.txt && cat a/b/data.txt",
            .{ .cwd = tmp_path },
        );
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("hello file\n", res.stdout);
    }

    // 2. touch updates existing file without truncating
    {
        var res = try zshell.execScript(allocator, io, "touch a/b/data.txt && cat a/b/data.txt", .{
            .cwd = tmp_path,
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("hello file\n", res.stdout);
    }

    // 3. ls default (sorted, hides dotfiles), ls -a (shows dotfiles), ls -l (long format), ls -1
    {
        var r_def = try zshell.execScript(allocator, io, "ls -1 a", .{ .cwd = tmp_path });
        defer r_def.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), r_def.exit_code);
        try std.testing.expectEqualStrings("b\nempty.txt\n", r_def.stdout);

        var r_all = try zshell.execScript(allocator, io, "ls -a a", .{ .cwd = tmp_path });
        defer r_all.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), r_all.exit_code);
        try std.testing.expectEqualStrings(".\n..\n.hidden\nb\nempty.txt\n", r_all.stdout);

        var r_long = try zshell.execScript(allocator, io, "ls -l a/b", .{ .cwd = tmp_path });
        defer r_long.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), r_long.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r_long.stdout, "data.txt") != null);
        try std.testing.expect(std.mem.indexOf(u8, r_long.stdout, "c") != null);
    }

    // 4. cp and cp -r
    {
        var res = try zshell.execScript(
            allocator,
            io,
            "cp a/b/data.txt a/copy.txt && cp -r a a_clone && cat a_clone/b/data.txt && cat a_clone/copy.txt",
            .{ .cwd = tmp_path },
        );
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("hello file\nhello file\n", res.stdout);
    }

    // 5. mv file and directory
    {
        var res = try zshell.execScript(
            allocator,
            io,
            "mv a_clone/copy.txt a_clone/moved.txt && mv a_clone moved_dir && cat moved_dir/moved.txt",
            .{ .cwd = tmp_path },
        );
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("hello file\n", res.stdout);
    }

    // 6. rm without -r rejects directories; rm -rf deletes recursively and ignores missing paths
    {
        var r_fail = try zshell.execScript(allocator, io, "rm moved_dir", .{ .cwd = tmp_path });
        defer r_fail.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 1), r_fail.exit_code);
        try std.testing.expect(r_fail.stderr.len > 0);

        var r_ok = try zshell.execScript(
            allocator,
            io,
            "rm -rf moved_dir a nonexistent_path && ls",
            .{ .cwd = tmp_path },
        );
        defer r_ok.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), r_ok.exit_code);
        try std.testing.expectEqualStrings("", r_ok.stdout);
    }
}

test "builtins: pipelines and redirections (builtin|builtin, builtin|ext, ext|builtin)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // 1. builtin -> builtin -> file redirect
    {
        var res = try zshell.execScript(
            allocator,
            io,
            "echo 'hello builtin pipe' | cat > out.txt && cat < out.txt | cat",
            .{ .cwd = tmp_path },
        );
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("hello builtin pipe\n", res.stdout);
    }

    // 2. builtin respects max_output_bytes (error & truncate)
    {
        var lim = zshell.Limits.default;
        lim.max_output_bytes = 5;

        try std.testing.expectError(
            error.OutputLimitExceeded,
            zshell.execScript(allocator, io, "echo '0123456789'", .{
                .limits = lim,
                .overflow = .err,
            }),
        );

        var r_trunc = try zshell.execScript(allocator, io, "echo '0123456789'", .{
            .limits = lim,
            .overflow = .truncate,
        });
        defer r_trunc.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), r_trunc.exit_code);
        try std.testing.expectEqualStrings("01234", r_trunc.stdout);
        try std.testing.expect(r_trunc.stdout_truncated);
    }

    // 3. Mixed builtin <-> external process pipelines (POSIX)
    if (!is_windows) {
        // builtin -> external -> builtin
        var res = try zshell.execScript(
            allocator,
            io,
            "echo 'mixed pipeline works' | tr a-z A-Z | cat",
            .{ .cwd = tmp_path },
        );
        defer res.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
        try std.testing.expectEqualStrings("MIXED PIPELINE WORKS\n", res.stdout);

        // external -> builtin -> file redirect
        var res2 = try zshell.execScript(
            allocator,
            io,
            "printf 'from_external\\n' | cat > ext_out.txt && cat ext_out.txt",
            .{ .cwd = tmp_path },
        );
        defer res2.deinit(allocator);

        try std.testing.expectEqual(@as(i32, 0), res2.exit_code);
        try std.testing.expectEqualStrings("from_external\n", res2.stdout);
    }
}

test "builtins: standalone builtin enforces active timeout_ms cleanly without leaks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create a 512 KiB file once; passing it 400 times to standalone `cat` into a
    // redirected output file would require ~200 MiB of read/write syscalls if un-aborted,
    // ensuring a 2 ms timeout triggers reliably mid-loop in both Debug and ReleaseSafe.
    {
        const chunk = try allocator.alloc(u8, 512 * 1024);
        defer allocator.free(chunk);
        @memset(chunk, 'x');

        const f = try tmp.dir.createFile(io, "big.bin", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, chunk);
    }

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(allocator);
    try script.appendSlice(allocator, "cat");
    for (0..400) |_| {
        try script.appendSlice(allocator, " big.bin");
    }
    try script.appendSlice(allocator, " > out.bin");

    try std.testing.expectError(
        error.Timeout,
        zshell.execScript(allocator, io, script.items, .{
            .cwd = tmp_path,
            .timeout_ms = 2,
        }),
    );

    // Confirm output file was closed cleanly (deletable on all OSes) and aborted early.
    const stat = try tmp.dir.statFile(io, "out.bin", .{});
    try std.testing.expect(stat.size < 400 * 512 * 1024);
    try tmp.dir.deleteFile(io, "out.bin");
}

test "builtins: rm -rf and cp -r never follow symlinks into external directories" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // External target directory that must remain completely untouched.
    var ext_tmp = std.testing.tmpDir(.{});
    defer ext_tmp.cleanup();
    {
        const f = try ext_tmp.dir.createFile(io, "keep.txt", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "precious-data");
    }
    const ext_path = try ext_tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(ext_path);

    // Working directory containing symlinks pointing to `ext_path`.
    var work_tmp = std.testing.tmpDir(.{});
    defer work_tmp.cleanup();
    const work_path = try work_tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(work_path);

    // 1. Direct `rm -rf link_to_ext` unlinks only the symlink, leaving `ext_path/keep.txt` intact.
    try work_tmp.dir.symLink(io, ext_path, "link_to_ext", .{});
    {
        var res = try zshell.execScript(allocator, io, "rm -rf link_to_ext", .{ .cwd = work_path });
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    }
    try std.testing.expectError(
        error.FileNotFound,
        work_tmp.dir.statFile(io, "link_to_ext", .{ .follow_symlinks = false }),
    );
    const keep1 = try ext_tmp.dir.readFileAlloc(io, "keep.txt", allocator, .limited(64));
    defer allocator.free(keep1);
    try std.testing.expectEqualStrings("precious-data", keep1);

    // 2. `cp -r src dst` preserves nested symlinks without traversing into `ext_path`,
    //    and `rm -rf src dst` deletes both trees while leaving `ext_path/keep.txt` intact.
    try work_tmp.dir.createDir(io, "src", .default_dir);
    {
        var src_dir = try work_tmp.dir.openDir(io, "src", .{});
        defer src_dir.close(io);
        try src_dir.symLink(io, ext_path, "nested_link", .{});
    }
    {
        var res = try zshell.execScript(allocator, io, "cp -r src dst", .{ .cwd = work_path });
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    }
    const dst_link_stat = try work_tmp.dir.statFile(io, "dst/nested_link", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, dst_link_stat.kind);

    {
        var res = try zshell.execScript(allocator, io, "rm -rf src dst", .{ .cwd = work_path });
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    }
    const keep2 = try ext_tmp.dir.readFileAlloc(io, "keep.txt", allocator, .limited(64));
    defer allocator.free(keep2);
    try std.testing.expectEqualStrings("precious-data", keep2);
}
