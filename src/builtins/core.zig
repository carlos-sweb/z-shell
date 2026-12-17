//! Core pure-Zig shell builtins: `cd`, `pwd`, `echo`, `which`.

const std = @import("std");
const builtin = @import("builtin");
const mod = @import("mod.zig");

const Context = mod.Context;
const BuiltinError = mod.BuiltinError;

const is_windows = builtin.os.tag == .windows;

/// `cd [dir | -]`
/// Updates the session virtual cwd (and `PWD`/`OLDPWD`) without calling host `chdir`.
pub fn runCd(ctx: *Context, argv: []const []const u8) BuiltinError!i32 {
    if (argv.len > 2) {
        try mod.writeErrFmt(ctx, "cd: too many arguments\n", .{});
        return 1;
    }

    var print_new_dir = false;
    var target_owned: ?[]u8 = null;
    defer if (target_owned) |t| ctx.allocator.free(t);

    const raw_target: []const u8 = if (argv.len < 2) blk: {
        const home = ctx.env.get("HOME") orelse {
            try mod.writeErrFmt(ctx, "cd: HOME not set\n", .{});
            return 1;
        };
        if (home.len == 0) {
            try mod.writeErrFmt(ctx, "cd: HOME not set\n", .{});
            return 1;
        }
        break :blk home;
    } else if (std.mem.eql(u8, argv[1], "-")) blk: {
        const oldpwd = ctx.env.get("OLDPWD") orelse {
            try mod.writeErrFmt(ctx, "cd: OLDPWD not set\n", .{});
            return 1;
        };
        if (oldpwd.len == 0) {
            try mod.writeErrFmt(ctx, "cd: OLDPWD not set\n", .{});
            return 1;
        }
        print_new_dir = true;
        target_owned = ctx.allocator.dupe(u8, oldpwd) catch return error.OutOfMemory;
        break :blk target_owned.?;
    } else argv[1];

    const prev_cwd = try mod.resolveVirtualCwd(ctx.allocator, ctx.io, ctx.env);
    defer ctx.allocator.free(prev_cwd);

    const candidate = try mod.resolvePath(ctx.allocator, ctx.io, ctx.env, raw_target);
    defer ctx.allocator.free(candidate);

    // Validate the target directory exists and is accessible without mutating host cwd.
    var dir = std.Io.Dir.openDirAbsolute(ctx.io, candidate, .{}) catch |err| {
        try mod.writeErrFmt(ctx, "cd: {s}: {s}\n", .{ raw_target, @errorName(err) });
        return 1;
    };
    defer dir.close(ctx.io);

    const canonical = dir.realPathFileAlloc(ctx.io, ".", ctx.allocator) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try mod.writeErrFmt(ctx, "cd: {s}: {s}\n", .{ raw_target, @errorName(err) });
        return 1;
    };
    defer ctx.allocator.free(canonical);

    if (ctx.allow_cwd_mutation) {
        ctx.env.setCwd(canonical) catch |err| {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => blk: {
                    try mod.writeErrFmt(ctx, "cd: invalid directory path\n", .{});
                    break :blk 1;
                },
            };
        };
        ctx.env.set("OLDPWD", prev_cwd) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
        };
        ctx.env.set("PWD", canonical) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
        };
    }

    if (print_new_dir) {
        ctx.stdout.print(ctx.allocator, "{s}\n", .{canonical}) catch |err| {
            try mod.handleWriteError(err);
        };
    }

    return 0;
}

/// `pwd`
/// Prints the resolved virtual cwd.
pub fn runPwd(ctx: *Context, argv: []const []const u8) BuiltinError!i32 {
    // Ignore optional standard `-L` / `-P` flags
    for (argv[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-L") or std.mem.eql(u8, arg, "-P")) continue;
        if (arg.len > 0 and arg[0] == '-') {
            try mod.writeErrFmt(ctx, "pwd: invalid option: {s}\n", .{arg});
            return 1;
        }
    }

    const cwd = try mod.resolveVirtualCwd(ctx.allocator, ctx.io, ctx.env);
    defer ctx.allocator.free(cwd);

    ctx.stdout.print(ctx.allocator, "{s}\n", .{cwd}) catch |err| {
        try mod.handleWriteError(err);
    };
    return 0;
}

/// `echo [-n] [-e] [-E] [args...]`
pub fn runEcho(ctx: *Context, argv: []const []const u8) BuiltinError!i32 {
    var no_newline = false;
    var interpret_escapes = false;
    var idx: usize = 1;

    while (idx < argv.len) : (idx += 1) {
        const arg = argv[idx];
        if (arg.len < 2 or arg[0] != '-') break;

        var valid_flag = true;
        for (arg[1..]) |c| {
            if (c != 'n' and c != 'e' and c != 'E') {
                valid_flag = false;
                break;
            }
        }
        if (!valid_flag) break;

        for (arg[1..]) |c| {
            switch (c) {
                'n' => no_newline = true,
                'e' => interpret_escapes = true,
                'E' => interpret_escapes = false,
                else => unreachable,
            }
        }
    }

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(ctx.allocator);

    var stop_output = false;
    for (argv[idx..], 0..) |arg, i| {
        try ctx.checkTimeout();
        if (i > 0) {
            buf.append(ctx.allocator, ' ') catch return error.OutOfMemory;
        }
        if (!interpret_escapes) {
            buf.appendSlice(ctx.allocator, arg) catch return error.OutOfMemory;
        } else {
            var j: usize = 0;
            while (j < arg.len) {
                if (arg[j] == '\\' and j + 1 < arg.len) {
                    const next = arg[j + 1];
                    switch (next) {
                        'n' => buf.append(ctx.allocator, '\n') catch return error.OutOfMemory,
                        't' => buf.append(ctx.allocator, '\t') catch return error.OutOfMemory,
                        'r' => buf.append(ctx.allocator, '\r') catch return error.OutOfMemory,
                        '\\' => buf.append(ctx.allocator, '\\') catch return error.OutOfMemory,
                        'a' => buf.append(ctx.allocator, 0x07) catch return error.OutOfMemory,
                        'b' => buf.append(ctx.allocator, 0x08) catch return error.OutOfMemory,
                        'v' => buf.append(ctx.allocator, 0x0B) catch return error.OutOfMemory,
                        'f' => buf.append(ctx.allocator, 0x0C) catch return error.OutOfMemory,
                        '0' => buf.append(ctx.allocator, 0) catch return error.OutOfMemory,
                        'c' => {
                            stop_output = true;
                            no_newline = true;
                            break;
                        },
                        else => {
                            buf.append(ctx.allocator, '\\') catch return error.OutOfMemory;
                            buf.append(ctx.allocator, next) catch return error.OutOfMemory;
                        },
                    }
                    j += 2;
                } else {
                    buf.append(ctx.allocator, arg[j]) catch return error.OutOfMemory;
                    j += 1;
                }
            }
            if (stop_output) break;
        }
    }

    if (!no_newline) {
        buf.append(ctx.allocator, '\n') catch return error.OutOfMemory;
    }

    ctx.stdout.writeAll(buf.items) catch |err| {
        try mod.handleWriteError(err);
    };
    return 0;
}

/// `which [-a] name [name...]`
/// Resolves z-shell builtins or searches `PATH` in VirtualEnv.
pub fn runWhich(ctx: *Context, argv: []const []const u8) BuiltinError!i32 {
    var show_all = false;
    var idx: usize = 1;
    while (idx < argv.len) : (idx += 1) {
        const arg = argv[idx];
        if (std.mem.eql(u8, arg, "--")) {
            idx += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "-a")) {
            show_all = true;
        } else if (arg.len > 1 and arg[0] == '-') {
            try mod.writeErrFmt(ctx, "which: invalid option: {s}\n", .{arg});
            return 1;
        } else {
            break;
        }
    }

    if (idx >= argv.len) {
        return 1;
    }

    const path_env = ctx.env.get("PATH") orelse "";
    var all_found = true;

    for (argv[idx..]) |name| {
        try ctx.checkTimeout();
        if (name.len == 0) {
            all_found = false;
            continue;
        }

        var found_this = false;

        // 1. Check builtins (only when name has no path separator)
        const has_sep = std.mem.indexOfAny(u8, name, "/\\") != null;
        if (!has_sep and mod.isBuiltin(name)) {
            ctx.stdout.print(ctx.allocator, "{s}: shell built-in command\n", .{name}) catch |err| {
                try mod.handleWriteError(err);
            };
            found_this = true;
            if (!show_all) continue;
        }

        // 2. Direct path with separator
        if (has_sep) {
            const abs = try mod.resolvePath(ctx.allocator, ctx.io, ctx.env, name);
            defer ctx.allocator.free(abs);
            if (isExecutableFile(ctx.io, abs)) {
                ctx.stdout.print(ctx.allocator, "{s}\n", .{abs}) catch |err| {
                    try mod.handleWriteError(err);
                };
                found_this = true;
            }
            if (!found_this) {
                try mod.writeErrFmt(ctx, "which: {s}: not found\n", .{name});
                all_found = false;
            }
            continue;
        }

        // 3. Search VirtualEnv PATH entries
        var path_iter = std.mem.splitScalar(u8, path_env, std.fs.path.delimiter);
        while (path_iter.next()) |dir_entry| {
            try ctx.checkTimeout();
            const dir_str = if (dir_entry.len == 0) "." else dir_entry;
            const resolved_dir = try mod.resolvePath(ctx.allocator, ctx.io, ctx.env, dir_str);
            defer ctx.allocator.free(resolved_dir);

            if (try findInDir(ctx, resolved_dir, name)) |matched| {
                defer ctx.allocator.free(matched);
                ctx.stdout.print(ctx.allocator, "{s}\n", .{matched}) catch |err| {
                    try mod.handleWriteError(err);
                };
                found_this = true;
                if (!show_all) break;
            }
        }

        if (!found_this) {
            try mod.writeErrFmt(ctx, "which: {s}: not found\n", .{name});
            all_found = false;
        }
    }

    return if (all_found) 0 else 1;
}

fn findInDir(ctx: *const Context, dir_abs: []const u8, name: []const u8) BuiltinError!?[]u8 {
    if (comptime is_windows) {
        const exts = [_][]const u8{ "", ".exe", ".cmd", ".bat", ".com" };
        for (exts) |ext| {
            const file_name = if (ext.len == 0)
                ctx.allocator.dupe(u8, name) catch return error.OutOfMemory
            else
                std.mem.concat(ctx.allocator, u8, &.{ name, ext }) catch return error.OutOfMemory;
            defer ctx.allocator.free(file_name);

            const candidate = std.fs.path.join(ctx.allocator, &.{ dir_abs, file_name }) catch return error.OutOfMemory;
            if (isExecutableFile(ctx.io, candidate)) {
                return candidate;
            }
            ctx.allocator.free(candidate);
        }
        return null;
    } else {
        const candidate = std.fs.path.join(ctx.allocator, &.{ dir_abs, name }) catch return error.OutOfMemory;
        if (isExecutableFile(ctx.io, candidate)) {
            return candidate;
        }
        ctx.allocator.free(candidate);
        return null;
    }
}

fn isExecutableFile(io: std.Io, abs_path: []const u8) bool {
    const stat = mod.statAbsPath(io, abs_path) catch return false;
    if (stat.kind != .file) return false;

    if (comptime is_windows) {
        return true;
    }
    if (comptime @hasField(mod.FileStat, "permissions")) {
        if (comptime @hasDecl(@TypeOf(stat.permissions), "toMode")) {
            const mode = stat.permissions.toMode();
            return (mode & 0o111) != 0;
        }
    } else if (comptime @hasField(mod.FileStat, "mode")) {
        return (stat.mode & 0o111) != 0;
    }
    return true;
}
