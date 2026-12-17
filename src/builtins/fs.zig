//! Filesystem pure-Zig shell builtins: `mkdir`, `rm`, `cp`, `mv`, `cat`, `ls`, `touch`.
//!
//! All relative paths resolve strictly against the session's virtual `cwd`.

const std = @import("std");
const mod = @import("mod.zig");

const Context = mod.Context;
const BuiltinError = mod.BuiltinError;

/// `mkdir [-p] dir [dir...]`
pub fn runMkdir(ctx: *Context, argv: []const []const u8) BuiltinError!i32 {
    var parents = false;
    var idx: usize = 1;

    while (idx < argv.len) : (idx += 1) {
        const arg = argv[idx];
        if (std.mem.eql(u8, arg, "--")) {
            idx += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--parents")) {
            parents = true;
        } else if (arg.len > 1 and arg[0] == '-') {
            try mod.writeErrFmt(ctx, "mkdir: invalid option: {s}\n", .{arg});
            return 1;
        } else {
            break;
        }
    }

    if (idx >= argv.len) {
        try mod.writeErrFmt(ctx, "mkdir: missing operand\n", .{});
        return 1;
    }

    var exit_code: i32 = 0;
    for (argv[idx..]) |operand| {
        try ctx.checkTimeout();
        if (operand.len == 0) {
            try mod.writeErrFmt(ctx, "mkdir: cannot create directory '': invalid path\n", .{});
            exit_code = 1;
            continue;
        }
        const abs = try mod.resolvePath(ctx.allocator, ctx.io, ctx.env, operand);
        defer ctx.allocator.free(abs);

        if (parents) {
            createDirPathAbs(ctx, abs) catch |err| {
                if (err == error.Timeout) return error.Timeout;
                try mod.writeErrFmt(ctx, "mkdir: cannot create directory '{s}': {s}\n", .{ operand, @errorName(err) });
                exit_code = 1;
            };
        } else {
            const pb = (mod.openParentAndBase(ctx.io, abs) catch |err| {
                try mod.writeErrFmt(ctx, "mkdir: cannot create directory '{s}': {s}\n", .{ operand, @errorName(err) });
                exit_code = 1;
                continue;
            }) orelse {
                try mod.writeErrFmt(ctx, "mkdir: cannot create directory '{s}': PathAlreadyExists\n", .{operand});
                exit_code = 1;
                continue;
            };
            var parent_dir = pb.dir;
            defer parent_dir.close(ctx.io);

            parent_dir.createDir(ctx.io, pb.base, .default_dir) catch |err| {
                try mod.writeErrFmt(ctx, "mkdir: cannot create directory '{s}': {s}\n", .{ operand, @errorName(err) });
                exit_code = 1;
            };
        }
    }

    return exit_code;
}

/// `rm [-r|-R] [-f] path [path...]`
pub fn runRm(ctx: *Context, argv: []const []const u8) BuiltinError!i32 {
    var recursive = false;
    var force = false;
    var idx: usize = 1;

    while (idx < argv.len) : (idx += 1) {
        const arg = argv[idx];
        if (std.mem.eql(u8, arg, "--")) {
            idx += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "--recursive")) {
            recursive = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--force")) {
            force = true;
            continue;
        }
        if (arg.len > 1 and arg[0] == '-') {
            for (arg[1..]) |c| {
                switch (c) {
                    'r', 'R' => recursive = true,
                    'f' => force = true,
                    else => {
                        try mod.writeErrFmt(ctx, "rm: invalid option: -{c}\n", .{c});
                        return 1;
                    },
                }
            }
        } else {
            break;
        }
    }

    if (idx >= argv.len) {
        if (force) return 0;
        try mod.writeErrFmt(ctx, "rm: missing operand\n", .{});
        return 1;
    }

    var exit_code: i32 = 0;
    for (argv[idx..]) |operand| {
        try ctx.checkTimeout();
        const abs = try mod.resolvePath(ctx.allocator, ctx.io, ctx.env, operand);
        defer ctx.allocator.free(abs);

        // Safety guard: never allow deleting filesystem root
        if (isFilesystemRoot(abs)) {
            try mod.writeErrFmt(ctx, "rm: refusing to remove root directory '{s}'\n", .{operand});
            exit_code = 1;
            continue;
        }

        // Use lstat semantics so symlinks to directories are unlinked directly
        // without ever recursing into their target directory.
        const stat = mod.lstatAbsPath(ctx.io, abs) catch |err| {
            if (force and err == error.FileNotFound) continue;
            try mod.writeErrFmt(ctx, "rm: cannot remove '{s}': {s}\n", .{ operand, @errorName(err) });
            exit_code = 1;
            continue;
        };

        if (stat.kind == .directory) {
            if (!recursive) {
                try mod.writeErrFmt(ctx, "rm: cannot remove '{s}': Is a directory\n", .{operand});
                exit_code = 1;
                continue;
            }
            removeTreeAbs(ctx, abs) catch |err| {
                if (err == error.Timeout) return error.Timeout;
                if (err == error.OutOfMemory) return error.OutOfMemory;
                if (force and err == error.FileNotFound) continue;
                try mod.writeErrFmt(ctx, "rm: cannot remove '{s}': {s}\n", .{ operand, @errorName(err) });
                exit_code = 1;
            };
        } else {
            const pb = (mod.openParentAndBase(ctx.io, abs) catch |err| {
                if (force and err == error.FileNotFound) continue;
                try mod.writeErrFmt(ctx, "rm: cannot remove '{s}': {s}\n", .{ operand, @errorName(err) });
                exit_code = 1;
                continue;
            }) orelse continue;
            var parent_dir = pb.dir;
            defer parent_dir.close(ctx.io);

            parent_dir.deleteFile(ctx.io, pb.base) catch |err| {
                if (force and @as(anyerror, err) == error.FileNotFound) continue;
                try mod.writeErrFmt(ctx, "rm: cannot remove '{s}': {s}\n", .{ operand, @errorName(err) });
                exit_code = 1;
            };
        }
    }

    return exit_code;
}

/// `cp [-r|-R] [-f] src... dst`
pub fn runCp(ctx: *Context, argv: []const []const u8) BuiltinError!i32 {
    var recursive = false;
    var idx: usize = 1;

    while (idx < argv.len) : (idx += 1) {
        const arg = argv[idx];
        if (std.mem.eql(u8, arg, "--")) {
            idx += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "--recursive")) {
            recursive = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--force")) {
            continue;
        }
        if (arg.len > 1 and arg[0] == '-') {
            for (arg[1..]) |c| {
                switch (c) {
                    'r', 'R' => recursive = true,
                    'f' => {},
                    else => {
                        try mod.writeErrFmt(ctx, "cp: invalid option: -{c}\n", .{c});
                        return 1;
                    },
                }
            }
        } else {
            break;
        }
    }

    const operands = argv[idx..];
    if (operands.len < 2) {
        try mod.writeErrFmt(ctx, "cp: missing file operand\n", .{});
        return 1;
    }

    const sources = operands[0 .. operands.len - 1];
    const dst_raw = operands[operands.len - 1];
    const dst_abs = try mod.resolvePath(ctx.allocator, ctx.io, ctx.env, dst_raw);
    defer ctx.allocator.free(dst_abs);

    const dst_stat = mod.statAbsPath(ctx.io, dst_abs) catch null;
    const dst_is_dir = if (dst_stat) |s| s.kind == .directory else false;

    if (sources.len > 1 and !dst_is_dir) {
        try mod.writeErrFmt(ctx, "cp: target '{s}' is not a directory\n", .{dst_raw});
        return 1;
    }

    var exit_code: i32 = 0;
    for (sources) |src_raw| {
        try ctx.checkTimeout();
        const src_abs = try mod.resolvePath(ctx.allocator, ctx.io, ctx.env, src_raw);
        defer ctx.allocator.free(src_abs);

        const src_stat = (if (recursive)
            mod.lstatAbsPath(ctx.io, src_abs)
        else
            mod.statAbsPath(ctx.io, src_abs)) catch |err| {
            try mod.writeErrFmt(ctx, "cp: cannot stat '{s}': {s}\n", .{ src_raw, @errorName(err) });
            exit_code = 1;
            continue;
        };

        const target_abs = if (dst_is_dir)
            std.fs.path.join(ctx.allocator, &.{ dst_abs, std.fs.path.basename(src_abs) }) catch return error.OutOfMemory
        else
            ctx.allocator.dupe(u8, dst_abs) catch return error.OutOfMemory;
        defer ctx.allocator.free(target_abs);

        if (src_stat.kind == .sym_link) {
            copySymlink(ctx, src_abs, target_abs) catch |err| {
                if (err == error.Timeout) return error.Timeout;
                try mod.writeErrFmt(ctx, "cp: cannot copy symlink '{s}': {s}\n", .{ src_raw, @errorName(err) });
                exit_code = 1;
            };
        } else if (src_stat.kind == .directory) {
            if (!recursive) {
                try mod.writeErrFmt(ctx, "cp: -r not specified; omitting directory '{s}'\n", .{src_raw});
                exit_code = 1;
                continue;
            }
            if (isSameOrSubpath(src_abs, target_abs)) {
                try mod.writeErrFmt(ctx, "cp: cannot copy directory '{s}' into itself\n", .{src_raw});
                exit_code = 1;
                continue;
            }
            copyDirRecursive(ctx, src_abs, target_abs) catch |err| {
                if (err == error.Timeout) return error.Timeout;
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try mod.writeErrFmt(ctx, "cp: cannot copy '{s}': {s}\n", .{ src_raw, @errorName(err) });
                exit_code = 1;
            };
        } else {
            if (std.mem.eql(u8, src_abs, target_abs)) {
                try mod.writeErrFmt(ctx, "cp: '{s}' and '{s}' are the same file\n", .{ src_raw, dst_raw });
                exit_code = 1;
                continue;
            }
            copySingleFile(ctx, src_abs, target_abs) catch |err| {
                if (err == error.Timeout) return error.Timeout;
                try mod.writeErrFmt(ctx, "cp: cannot copy '{s}': {s}\n", .{ src_raw, @errorName(err) });
                exit_code = 1;
            };
        }
    }

    return exit_code;
}

/// `mv [-f] src... dst`
pub fn runMv(ctx: *Context, argv: []const []const u8) BuiltinError!i32 {
    var idx: usize = 1;
    while (idx < argv.len) : (idx += 1) {
        const arg = argv[idx];
        if (std.mem.eql(u8, arg, "--")) {
            idx += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--force")) {
            continue;
        }
        if (arg.len > 1 and arg[0] == '-') {
            try mod.writeErrFmt(ctx, "mv: invalid option: {s}\n", .{arg});
            return 1;
        }
        break;
    }

    const operands = argv[idx..];
    if (operands.len < 2) {
        try mod.writeErrFmt(ctx, "mv: missing file operand\n", .{});
        return 1;
    }

    const sources = operands[0 .. operands.len - 1];
    const dst_raw = operands[operands.len - 1];
    const dst_abs = try mod.resolvePath(ctx.allocator, ctx.io, ctx.env, dst_raw);
    defer ctx.allocator.free(dst_abs);

    const dst_stat = mod.statAbsPath(ctx.io, dst_abs) catch null;
    const dst_is_dir = if (dst_stat) |s| s.kind == .directory else false;

    if (sources.len > 1 and !dst_is_dir) {
        try mod.writeErrFmt(ctx, "mv: target '{s}' is not a directory\n", .{dst_raw});
        return 1;
    }

    var exit_code: i32 = 0;
    for (sources) |src_raw| {
        try ctx.checkTimeout();
        const src_abs = try mod.resolvePath(ctx.allocator, ctx.io, ctx.env, src_raw);
        defer ctx.allocator.free(src_abs);

        const target_abs = if (dst_is_dir)
            std.fs.path.join(ctx.allocator, &.{ dst_abs, std.fs.path.basename(src_abs) }) catch return error.OutOfMemory
        else
            ctx.allocator.dupe(u8, dst_abs) catch return error.OutOfMemory;
        defer ctx.allocator.free(target_abs);

        if (std.mem.eql(u8, src_abs, target_abs)) continue;

        moveEntryAbs(ctx, src_abs, target_abs) catch |err| {
            if (err == error.Timeout) return error.Timeout;
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try mod.writeErrFmt(ctx, "mv: cannot move '{s}' to '{s}': {s}\n", .{ src_raw, dst_raw, @errorName(err) });
            exit_code = 1;
        };
    }

    return exit_code;
}

/// `cat [file...]`
/// Reads from stdin when given no file arguments or `-`.
pub fn runCat(ctx: *Context, argv: []const []const u8) BuiltinError!i32 {
    var idx: usize = 1;
    while (idx < argv.len) : (idx += 1) {
        if (std.mem.eql(u8, argv[idx], "--")) {
            idx += 1;
            break;
        }
        break;
    }

    if (idx >= argv.len) {
        try copyStdinToStdout(ctx);
        return 0;
    }

    var exit_code: i32 = 0;
    var buf: [16 * 1024]u8 = undefined;

    for (argv[idx..]) |operand| {
        try ctx.checkTimeout();
        if (std.mem.eql(u8, operand, "-")) {
            try copyStdinToStdout(ctx);
            continue;
        }

        const abs = try mod.resolvePath(ctx.allocator, ctx.io, ctx.env, operand);
        defer ctx.allocator.free(abs);

        const file = std.Io.Dir.openFileAbsolute(ctx.io, abs, .{ .mode = .read_only }) catch |err| {
            try mod.writeErrFmt(ctx, "cat: {s}: {s}\n", .{ operand, @errorName(err) });
            exit_code = 1;
            continue;
        };
        defer file.close(ctx.io);

        while (true) {
            try ctx.checkTimeout();
            var iov = [_][]u8{&buf};
            const n = file.readStreaming(ctx.io, &iov) catch |err| {
                if (@as(anyerror, err) == error.EndOfStream) break;
                try mod.writeErrFmt(ctx, "cat: {s}: {s}\n", .{ operand, @errorName(err) });
                exit_code = 1;
                break;
            };
            if (n == 0) break;

            ctx.stdout.writeAll(buf[0..n]) catch |err| {
                if (err == error.BrokenPipe) return exit_code;
                try mod.handleWriteError(err);
                return exit_code;
            };
        }
    }

    return exit_code;
}

/// `ls [-a] [-l] [-1] [path...]`
pub fn runLs(ctx: *Context, argv: []const []const u8) BuiltinError!i32 {
    var show_all = false;
    var long_fmt = false;
    var idx: usize = 1;

    while (idx < argv.len) : (idx += 1) {
        const arg = argv[idx];
        if (std.mem.eql(u8, arg, "--")) {
            idx += 1;
            break;
        }
        if (arg.len > 1 and arg[0] == '-') {
            for (arg[1..]) |c| {
                switch (c) {
                    'a' => show_all = true,
                    'l' => long_fmt = true,
                    '1' => {}, // One entry per line is the default deterministic format
                    else => {
                        try mod.writeErrFmt(ctx, "ls: invalid option: -{c}\n", .{c});
                        return 1;
                    },
                }
            }
        } else {
            break;
        }
    }

    const targets: []const []const u8 = if (idx < argv.len) argv[idx..] else &.{"."};
    const show_headers = targets.len > 1;
    var exit_code: i32 = 0;

    for (targets, 0..) |target, t_idx| {
        try ctx.checkTimeout();
        const abs = try mod.resolvePath(ctx.allocator, ctx.io, ctx.env, target);
        defer ctx.allocator.free(abs);

        const stat = mod.statAbsPath(ctx.io, abs) catch |err| {
            try mod.writeErrFmt(ctx, "ls: cannot access '{s}': {s}\n", .{ target, @errorName(err) });
            exit_code = 1;
            continue;
        };

        if (stat.kind != .directory) {
            try writeLsLine(ctx, target, stat, long_fmt);
            continue;
        }

        if (show_headers) {
            if (t_idx > 0) {
                ctx.stdout.writeAll("\n") catch |err| try mod.handleWriteError(err);
            }
            ctx.stdout.print(ctx.allocator, "{s}:\n", .{target}) catch |err| try mod.handleWriteError(err);
        }

        var dir = std.Io.Dir.openDirAbsolute(ctx.io, abs, .{ .iterate = true }) catch |err| {
            try mod.writeErrFmt(ctx, "ls: cannot open directory '{s}': {s}\n", .{ target, @errorName(err) });
            exit_code = 1;
            continue;
        };
        defer dir.close(ctx.io);

        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| ctx.allocator.free(n);
            names.deinit(ctx.allocator);
        }

        if (show_all) {
            {
                const dot = ctx.allocator.dupe(u8, ".") catch return error.OutOfMemory;
                names.append(ctx.allocator, dot) catch {
                    ctx.allocator.free(dot);
                    return error.OutOfMemory;
                };
            }
            {
                const dotdot = ctx.allocator.dupe(u8, "..") catch return error.OutOfMemory;
                names.append(ctx.allocator, dotdot) catch {
                    ctx.allocator.free(dotdot);
                    return error.OutOfMemory;
                };
            }
        }

        var it = dir.iterate();
        while (it.next(ctx.io) catch null) |entry| {
            try ctx.checkTimeout();
            if (!show_all and entry.name.len > 0 and entry.name[0] == '.') continue;
            const copy = ctx.allocator.dupe(u8, entry.name) catch return error.OutOfMemory;
            names.append(ctx.allocator, copy) catch {
                ctx.allocator.free(copy);
                return error.OutOfMemory;
            };
        }

        std.mem.sort([]u8, names.items, {}, sliceLessThan);

        for (names.items) |name| {
            try ctx.checkTimeout();
            if (long_fmt) {
                const entry_stat = dir.statFile(ctx.io, name, .{}) catch stat;
                try writeLsLine(ctx, name, entry_stat, true);
            } else {
                ctx.stdout.print(ctx.allocator, "{s}\n", .{name}) catch |err| {
                    if (err == error.BrokenPipe) return exit_code;
                    try mod.handleWriteError(err);
                };
            }
        }
    }

    return exit_code;
}

/// `touch file [file...]`
pub fn runTouch(ctx: *Context, argv: []const []const u8) BuiltinError!i32 {
    var idx: usize = 1;
    while (idx < argv.len) : (idx += 1) {
        if (std.mem.eql(u8, argv[idx], "--")) {
            idx += 1;
            break;
        }
        if (argv[idx].len > 1 and argv[idx][0] == '-') {
            try mod.writeErrFmt(ctx, "touch: invalid option: {s}\n", .{argv[idx]});
            return 1;
        }
        break;
    }

    if (idx >= argv.len) {
        try mod.writeErrFmt(ctx, "touch: missing file operand\n", .{});
        return 1;
    }

    var exit_code: i32 = 0;
    for (argv[idx..]) |operand| {
        try ctx.checkTimeout();
        const abs = try mod.resolvePath(ctx.allocator, ctx.io, ctx.env, operand);
        defer ctx.allocator.free(abs);

        if (std.Io.Dir.openFileAbsolute(ctx.io, abs, .{ .mode = .write_only })) |file| {
            defer file.close(ctx.io);
            const ts_res = if (comptime @hasDecl(std.Io.File, "setTimestampsNow"))
                file.setTimestampsNow(ctx.io)
            else
                file.setTimestamps(ctx.io, .{});
            ts_res catch |err| {
                try mod.writeErrFmt(ctx, "touch: cannot update timestamps of '{s}': {s}\n", .{ operand, @errorName(err) });
                exit_code = 1;
            };
        } else |open_err| switch (@as(anyerror, open_err)) {
            error.FileNotFound => {
                const created = std.Io.Dir.createFileAbsolute(ctx.io, abs, .{ .truncate = false }) catch |err| {
                    try mod.writeErrFmt(ctx, "touch: cannot touch '{s}': {s}\n", .{ operand, @errorName(err) });
                    exit_code = 1;
                    continue;
                };
                created.close(ctx.io);
            },
            error.IsDir => {
                // Existing directory: touch succeeds
            },
            else => {
                try mod.writeErrFmt(ctx, "touch: cannot touch '{s}': {s}\n", .{ operand, @errorName(open_err) });
                exit_code = 1;
            },
        }
    }

    return exit_code;
}

// ============================================================================
// Internal helpers
// ============================================================================

fn copyStdinToStdout(ctx: *const Context) BuiltinError!void {
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        try ctx.checkTimeout();
        const n = ctx.stdin.read(&buf) catch |err| return switch (err) {
            error.Timeout => error.Timeout,
            error.IoError => error.IoError,
        };
        if (n == 0) break;
        ctx.stdout.writeAll(buf[0..n]) catch |err| {
            if (err == error.BrokenPipe) return;
            try mod.handleWriteError(err);
            return;
        };
    }
}

fn createDirPathAbs(ctx: *const Context, abs_path: []const u8) anyerror!void {
    const io = ctx.io;
    if (abs_path.len == 0) return error.BadPathName;

    var prefix_len: usize = 0;
    if (abs_path[0] == '/') {
        prefix_len = 1;
    } else if (abs_path.len >= 3 and std.ascii.isAlphabetic(abs_path[0]) and abs_path[1] == ':' and (abs_path[2] == '/' or abs_path[2] == '\\')) {
        prefix_len = 3;
    } else {
        return error.BadPathName;
    }

    var cur_dir = try std.Io.Dir.openDirAbsolute(io, abs_path[0..prefix_len], .{});
    defer cur_dir.close(io);

    var comp_it = std.mem.tokenizeAny(u8, abs_path[prefix_len..], "/\\");
    while (comp_it.next()) |comp| {
        try ctx.checkTimeout();
        cur_dir.createDir(io, comp, .default_dir) catch |err| switch (@as(anyerror, err)) {
            error.PathAlreadyExists => {
                const stat = try cur_dir.statFile(io, comp, .{});
                if (stat.kind != .directory) return error.NotDir;
            },
            else => return err,
        };

        const next_dir = try cur_dir.openDir(io, comp, .{});
        cur_dir.close(io);
        cur_dir = next_dir;
    }
}

fn removeTreeAbs(ctx: *const Context, abs_dir: []const u8) anyerror!void {
    const allocator = ctx.allocator;
    const io = ctx.io;
    try ctx.checkTimeout();

    {
        var dir = try std.Io.Dir.openDirAbsolute(io, abs_dir, .{ .iterate = true });
        defer dir.close(io);

        // Collect child entries before mutating directory to avoid iterator invalidation.
        const ChildEntry = struct {
            name: []u8,
            is_dir: bool,
        };
        var children: std.ArrayList(ChildEntry) = .empty;
        defer {
            for (children.items) |ch| allocator.free(ch.name);
            children.deinit(allocator);
        }

        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            try ctx.checkTimeout();
            const entry_kind = if (entry.kind == .unknown)
                (try dir.statFile(io, entry.name, .{ .follow_symlinks = false })).kind
            else
                entry.kind;
            const name_copy = try allocator.dupe(u8, entry.name);
            children.append(allocator, .{
                .name = name_copy,
                // Never follow symlinks when recursing; unlink them as files.
                .is_dir = (entry_kind == .directory),
            }) catch |err| {
                allocator.free(name_copy);
                return err;
            };
        }

        for (children.items) |ch| {
            try ctx.checkTimeout();
            if (ch.is_dir) {
                const child_abs = try std.fs.path.join(allocator, &.{ abs_dir, ch.name });
                defer allocator.free(child_abs);
                try removeTreeAbs(ctx, child_abs);
            } else {
                try dir.deleteFile(io, ch.name);
            }
        }
    }

    try ctx.checkTimeout();
    const pb = (try mod.openParentAndBase(io, abs_dir)) orelse return error.AccessDenied;
    var parent_dir = pb.dir;
    defer parent_dir.close(io);
    try parent_dir.deleteDir(io, pb.base);
}

fn copySingleFile(ctx: *const Context, src_abs: []const u8, dst_abs: []const u8) anyerror!void {
    const io = ctx.io;
    try ctx.checkTimeout();

    const src = try std.Io.Dir.openFileAbsolute(io, src_abs, .{ .mode = .read_only });
    defer src.close(io);

    const dst = try std.Io.Dir.createFileAbsolute(io, dst_abs, .{ .truncate = true });
    defer dst.close(io);

    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        try ctx.checkTimeout();
        var iov = [_][]u8{&buf};
        const n = src.readStreaming(io, &iov) catch |err| {
            if (@as(anyerror, err) == error.EndOfStream) break;
            return err;
        };
        if (n == 0) break;
        try dst.writeStreamingAll(io, buf[0..n]);
    }
}

fn copySymlink(ctx: *const Context, src_abs: []const u8, dst_abs: []const u8) anyerror!void {
    const io = ctx.io;
    try ctx.checkTimeout();

    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.readLinkAbsolute(io, src_abs, &link_buf);
    const link_target = link_buf[0..n];

    if (try mod.openParentAndBase(io, dst_abs)) |pb| {
        var parent_dir = pb.dir;
        defer parent_dir.close(io);
        parent_dir.deleteFile(io, pb.base) catch {};
    }
    try std.Io.Dir.symLinkAbsolute(io, link_target, dst_abs, .{});
}

fn copyDirRecursive(ctx: *const Context, src_abs: []const u8, dst_abs: []const u8) anyerror!void {
    const allocator = ctx.allocator;
    const io = ctx.io;
    try ctx.checkTimeout();
    try createDirPathAbs(ctx, dst_abs);

    var src_dir = try std.Io.Dir.openDirAbsolute(io, src_abs, .{ .iterate = true });
    defer src_dir.close(io);

    var it = src_dir.iterate();
    while (try it.next(io)) |entry| {
        try ctx.checkTimeout();
        const entry_kind = if (entry.kind == .unknown)
            (try src_dir.statFile(io, entry.name, .{ .follow_symlinks = false })).kind
        else
            entry.kind;

        const src_child = try std.fs.path.join(allocator, &.{ src_abs, entry.name });
        defer allocator.free(src_child);

        const dst_child = try std.fs.path.join(allocator, &.{ dst_abs, entry.name });
        defer allocator.free(dst_child);

        switch (entry_kind) {
            .directory => try copyDirRecursive(ctx, src_child, dst_child),
            .sym_link => try copySymlink(ctx, src_child, dst_child),
            else => try copySingleFile(ctx, src_child, dst_child),
        }
    }
}

fn moveEntryAbs(ctx: *const Context, src_abs: []const u8, dst_abs: []const u8) anyerror!void {
    const io = ctx.io;
    try ctx.checkTimeout();

    const src_pb = (try mod.openParentAndBase(io, src_abs)) orelse return error.AccessDenied;
    var src_parent = src_pb.dir;
    defer src_parent.close(io);

    const dst_pb = (try mod.openParentAndBase(io, dst_abs)) orelse return error.AccessDenied;
    var dst_parent = dst_pb.dir;
    defer dst_parent.close(io);

    src_parent.rename(src_pb.base, dst_parent, dst_pb.base, io) catch |err| {
        switch (@as(anyerror, err)) {
            error.RenameAcrossMountPoints, error.CrossDevice => {
                const stat = try mod.lstatAbsPath(io, src_abs);
                switch (stat.kind) {
                    .directory => {
                        try copyDirRecursive(ctx, src_abs, dst_abs);
                        try removeTreeAbs(ctx, src_abs);
                    },
                    .sym_link => {
                        try copySymlink(ctx, src_abs, dst_abs);
                        try src_parent.deleteFile(io, src_pb.base);
                    },
                    else => {
                        try copySingleFile(ctx, src_abs, dst_abs);
                        try src_parent.deleteFile(io, src_pb.base);
                    },
                }
                return;
            },
            else => return err,
        }
    };
}

fn writeLsLine(ctx: *const Context, name: []const u8, stat: mod.FileStat, long_fmt: bool) BuiltinError!void {
    if (!long_fmt) {
        ctx.stdout.print(ctx.allocator, "{s}\n", .{name}) catch |err| try mod.handleWriteError(err);
        return;
    }

    const kind_char: u8 = switch (stat.kind) {
        .directory => 'd',
        .sym_link => 'l',
        else => '-',
    };

    var perm_buf: [9]u8 = undefined;
    formatPermissions(stat, &perm_buf);
    const mtime_secs: i64 = if (comptime @hasField(mod.FileStat, "mtime"))
        extractMtimeSeconds(stat.mtime)
    else
        0;

    ctx.stdout.print(
        ctx.allocator,
        "{c}{s} {d:>8} {d} {s}\n",
        .{ kind_char, &perm_buf, stat.size, mtime_secs, name },
    ) catch |err| try mod.handleWriteError(err);
}

fn formatPermissions(stat: mod.FileStat, out: *[9]u8) void {
    if (comptime @hasField(mod.FileStat, "permissions")) {
        if (comptime @hasDecl(@TypeOf(stat.permissions), "toMode")) {
            const mode = stat.permissions.toMode();
            formatPosixMode(mode, out);
            return;
        }
    } else if (comptime @hasField(mod.FileStat, "mode")) {
        formatPosixMode(stat.mode, out);
        return;
    }
    out.* = if (stat.kind == .directory) "rwxr-xr-x".* else "rw-r--r--".*;
}

fn formatPosixMode(mode: anytype, out: *[9]u8) void {
    out[0] = if ((mode & 0o400) != 0) 'r' else '-';
    out[1] = if ((mode & 0o200) != 0) 'w' else '-';
    out[2] = if ((mode & 0o100) != 0) 'x' else '-';
    out[3] = if ((mode & 0o040) != 0) 'r' else '-';
    out[4] = if ((mode & 0o020) != 0) 'w' else '-';
    out[5] = if ((mode & 0o010) != 0) 'x' else '-';
    out[6] = if ((mode & 0o004) != 0) 'r' else '-';
    out[7] = if ((mode & 0o002) != 0) 'w' else '-';
    out[8] = if ((mode & 0o001) != 0) 'x' else '-';
}

fn extractMtimeSeconds(mtime: anytype) i64 {
    const T = @TypeOf(mtime);
    switch (@typeInfo(T)) {
        .int => return @intCast(@divFloor(mtime, std.time.ns_per_s)),
        .@"struct" => {
            if (comptime @hasDecl(T, "toSeconds")) {
                return @intCast(mtime.toSeconds());
            }
            if (comptime @hasField(T, "nanoseconds")) {
                return @intCast(@divFloor(mtime.nanoseconds, std.time.ns_per_s));
            }
            return 0;
        },
        else => return 0,
    }
}

fn isFilesystemRoot(abs_path: []const u8) bool {
    if (std.mem.eql(u8, abs_path, "/")) return true;
    if (abs_path.len == 3 and std.ascii.isAlphabetic(abs_path[0]) and abs_path[1] == ':' and (abs_path[2] == '/' or abs_path[2] == '\\')) {
        return true;
    }
    return false;
}

fn isSameOrSubpath(parent: []const u8, candidate: []const u8) bool {
    if (std.mem.eql(u8, parent, candidate)) return true;
    if (candidate.len > parent.len and std.mem.startsWith(u8, candidate, parent)) {
        const next = candidate[parent.len];
        return next == '/' or next == '\\';
    }
    return false;
}

fn sliceLessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}
