//! Cross-platform pure-Zig shell builtins registry, I/O stream abstractions,
//! and virtual-cwd-aware path helpers.
//!
//! All builtins execute in-process without spawning external OS binaries and
//! resolve all relative paths strictly against the session's virtual `cwd`.

const std = @import("std");
const env_mod = @import("../env.zig");
const core = @import("core.zig");
const fs_builtins = @import("fs.zig");

pub const VirtualEnv = env_mod.VirtualEnv;

pub const BuiltinId = enum {
    cd,
    pwd,
    echo,
    true_cmd,
    false_cmd,
    which,
    mkdir,
    rm,
    cp,
    mv,
    cat,
    ls,
    touch,
};

pub const BuiltinError = error{
    OutputLimitExceeded,
    Timeout,
    OutOfMemory,
    IoError,
};

pub const WriteError = error{
    OutputLimitExceeded,
    Timeout,
    BrokenPipe,
    OutOfMemory,
    IoError,
};

pub const ReadError = error{
    Timeout,
    IoError,
};

/// Monotonic execution deadline checked cooperatively inside builtin I/O loops.
pub const Deadline = struct {
    start: std.Io.Timestamp,
    timeout_ms: u64,

    pub fn isExpired(self: Deadline, io: std.Io) bool {
        if (self.timeout_ms == 0) return false;
        const elapsed_raw = self.start.durationTo(std.Io.Clock.now(.awake, io)).toMilliseconds();
        const elapsed: u64 = if (elapsed_raw <= 0) 0 else @intCast(elapsed_raw);
        return elapsed >= self.timeout_ms;
    }
};

/// Pluggable output sink used by builtins so stdout/stderr integrate seamlessly
/// with capture collectors, inherit streams, redirect files, and pipelines.
pub const StreamWriter = struct {
    ptr: *anyopaque,
    writeFn: *const fn (ptr: *anyopaque, data: []const u8) WriteError!void,

    pub fn writeAll(self: StreamWriter, data: []const u8) WriteError!void {
        if (data.len == 0) return;
        return self.writeFn(self.ptr, data);
    }

    pub fn print(
        self: StreamWriter,
        allocator: std.mem.Allocator,
        comptime fmt: []const u8,
        args: anytype,
    ) WriteError!void {
        const msg = std.fmt.allocPrint(allocator, fmt, args) catch return error.OutOfMemory;
        defer allocator.free(msg);
        return self.writeAll(msg);
    }
};

/// Pluggable input source used by builtins (`cat`, etc.) to read from caller
/// stdin bytes, `< file` redirects, or upstream pipeline stages.
pub const StreamReader = struct {
    ptr: *anyopaque,
    readFn: *const fn (ptr: *anyopaque, dst: []u8) ReadError!usize,

    pub fn read(self: StreamReader, dst: []u8) ReadError!usize {
        if (dst.len == 0) return 0;
        return self.readFn(self.ptr, dst);
    }
};

/// Execution context passed into every builtin invocation.
pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *VirtualEnv,
    /// `true` for standalone commands (`cd` updates session virtual cwd).
    /// `false` inside multi-stage pipelines (`cd` runs in subshell isolation).
    allow_cwd_mutation: bool = true,
    /// Optional monotonic deadline enforced during active builtin execution.
    deadline: ?Deadline = null,
    /// Optional external cancellation flag (e.g. shared pipeline watchdog).
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    stdin: StreamReader,
    stdout: StreamWriter,
    stderr: StreamWriter,

    pub fn checkTimeout(self: *const Context) BuiltinError!void {
        if (self.cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Timeout;
        }
        if (self.deadline) |d| {
            if (d.isExpired(self.io)) return error.Timeout;
        }
    }
};

/// Looks up a command name in the builtin table.
pub fn lookup(name: []const u8) ?BuiltinId {
    const table = .{
        .{ "cd", BuiltinId.cd },
        .{ "pwd", BuiltinId.pwd },
        .{ "echo", BuiltinId.echo },
        .{ "true", BuiltinId.true_cmd },
        .{ "false", BuiltinId.false_cmd },
        .{ "which", BuiltinId.which },
        .{ "mkdir", BuiltinId.mkdir },
        .{ "rm", BuiltinId.rm },
        .{ "cp", BuiltinId.cp },
        .{ "mv", BuiltinId.mv },
        .{ "cat", BuiltinId.cat },
        .{ "ls", BuiltinId.ls },
        .{ "touch", BuiltinId.touch },
    };
    inline for (table) |entry| {
        if (std.mem.eql(u8, name, entry[0])) {
            return entry[1];
        }
    }
    return null;
}

pub fn isBuiltin(name: []const u8) bool {
    return lookup(name) != null;
}

/// Dispatches and executes a builtin command.
/// Returns the POSIX exit code (`0` on success, non-zero on command error).
/// Returns `BuiltinError` only on engine/infrastructure failures.
pub fn run(id: BuiltinId, ctx: *Context, argv: []const []const u8) BuiltinError!i32 {
    try ctx.checkTimeout();
    return switch (id) {
        .cd => core.runCd(ctx, argv),
        .pwd => core.runPwd(ctx, argv),
        .echo => core.runEcho(ctx, argv),
        .true_cmd => 0,
        .false_cmd => 1,
        .which => core.runWhich(ctx, argv),
        .mkdir => fs_builtins.runMkdir(ctx, argv),
        .rm => fs_builtins.runRm(ctx, argv),
        .cp => fs_builtins.runCp(ctx, argv),
        .mv => fs_builtins.runMv(ctx, argv),
        .cat => fs_builtins.runCat(ctx, argv),
        .ls => fs_builtins.runLs(ctx, argv),
        .touch => fs_builtins.runTouch(ctx, argv),
    };
}

/// Maps `WriteError` into `BuiltinError` or ignores broken-pipe termination.
pub fn handleWriteError(err: WriteError) BuiltinError!void {
    return switch (err) {
        error.BrokenPipe => {},
        error.OutputLimitExceeded => error.OutputLimitExceeded,
        error.Timeout => error.Timeout,
        error.OutOfMemory => error.OutOfMemory,
        error.IoError => error.IoError,
    };
}

/// Writes an error message to `ctx.stderr`, propagating `OutputLimitExceeded` / `OutOfMemory`.
pub fn writeErrFmt(
    ctx: *const Context,
    comptime fmt: []const u8,
    args: anytype,
) BuiltinError!void {
    ctx.stderr.print(ctx.allocator, fmt, args) catch |err| {
        try handleWriteError(err);
    };
}

/// Resolves the effective virtual cwd to an owned absolute path.
/// Caller owns the returned slice (`allocator.free`).
pub fn resolveVirtualCwd(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const VirtualEnv,
) BuiltinError![]u8 {
    if (env.getCwd()) |cwd_path| {
        if (std.fs.path.isAbsolute(cwd_path)) {
            return std.fs.path.resolve(allocator, &.{cwd_path}) catch return error.OutOfMemory;
        }
        const host_cwd = std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator) catch |err| {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.IoError,
            };
        };
        defer allocator.free(host_cwd);
        return std.fs.path.resolve(allocator, &.{ host_cwd, cwd_path }) catch return error.OutOfMemory;
    }

    const host_cwd = std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.IoError,
        };
    };
    defer allocator.free(host_cwd);
    return allocator.dupe(u8, host_cwd) catch return error.OutOfMemory;
}

/// Resolves `path` (absolute or relative) against the effective virtual cwd,
/// returning a normalized owned absolute path. Caller owns the returned slice.
pub fn resolvePath(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const VirtualEnv,
    path: []const u8,
) BuiltinError![]u8 {
    if (std.fs.path.isAbsolute(path)) {
        return std.fs.path.resolve(allocator, &.{path}) catch return error.OutOfMemory;
    }
    const base = try resolveVirtualCwd(allocator, io, env);
    defer allocator.free(base);
    return std.fs.path.resolve(allocator, &.{ base, path }) catch return error.OutOfMemory;
}

pub const ParentAndBase = struct {
    dir: std.Io.Dir,
    base: []const u8,
};

/// Opens the parent directory of an absolute normalized `abs_path` and returns
/// `(parent_dir, basename)`. Caller must close `parent_dir.close(io)`.
/// Returns `null` if `abs_path` is a filesystem root (no parent/basename).
pub fn openParentAndBase(
    io: std.Io,
    abs_path: []const u8,
) anyerror!?ParentAndBase {
    const parent = std.fs.path.dirname(abs_path) orelse return null;
    const base = std.fs.path.basename(abs_path);
    if (base.len == 0) return null;

    const dir = try std.Io.Dir.openDirAbsolute(io, parent, .{});
    return .{ .dir = dir, .base = base };
}

/// Exact stat struct type returned by `std.Io.Dir.statFile` in the active Zig stdlib.
pub const FileStat = @typeInfo(@typeInfo(@TypeOf(std.Io.Dir.statFile)).@"fn".return_type.?).error_union.payload;

/// Stats an absolute path (works for both files and directories).
pub fn statAbsPath(io: std.Io, abs_path: []const u8) anyerror!FileStat {
    if (try openParentAndBase(io, abs_path)) |pb| {
        var parent_dir = pb.dir;
        defer parent_dir.close(io);
        return parent_dir.statFile(io, pb.base, .{});
    }
    // Filesystem root (e.g. "/")
    var dir = try std.Io.Dir.openDirAbsolute(io, abs_path, .{});
    defer dir.close(io);
    return dir.statFile(io, ".", .{});
}

/// Stats an absolute path without following the final symlink component (`lstat` semantics).
pub fn lstatAbsPath(io: std.Io, abs_path: []const u8) anyerror!FileStat {
    if (try openParentAndBase(io, abs_path)) |pb| {
        var parent_dir = pb.dir;
        defer parent_dir.close(io);
        return parent_dir.statFile(io, pb.base, .{ .follow_symlinks = false });
    }
    // Filesystem root (e.g. "/")
    var dir = try std.Io.Dir.openDirAbsolute(io, abs_path, .{});
    defer dir.close(io);
    return dir.statFile(io, ".", .{ .follow_symlinks = false });
}
