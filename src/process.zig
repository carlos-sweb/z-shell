const std = @import("std");
const builtin = @import("builtin");
const limits_mod = @import("limits.zig");
const env_mod = @import("env.zig");

pub const Limits = limits_mod.Limits;
pub const OverflowBehavior = limits_mod.OverflowBehavior;
pub const VirtualEnv = env_mod.VirtualEnv;

const is_posix = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;

/// How child stdin is wired when `ExecOptions.stdin` is `null`.
pub const StdinMode = enum {
    /// Bind child stdin to the OS null device (default).
    ignore,
    /// Inherit the host process's stdin.
    inherit,
};

/// How child stdout or stderr is handled.
pub const OutputMode = enum {
    /// Capture bytes into `ExecResult` (corresponds to `.quiet()`).
    capture,
    /// Stream directly to the host terminal (corresponds to `.inherit`).
    inherit,
    /// Discard output to the OS null device.
    ignore,
};

/// Configuration for executing a single process via `std.process.spawn`.
pub const ExecOptions = struct {
    /// Argument vector (`argv[0]` is the executable name or path).
    argv: []const []const u8,

    /// Optional explicit working directory override.
    /// If `null`, falls back to `env.cwd` (if `env` is set), or inherits host cwd.
    cwd: ?[]const u8 = null,

    /// Optional virtual environment. If `null`, child inherits the host environment.
    env: ?*const VirtualEnv = null,

    /// Optional byte slice written to the child's stdin, followed by EOF.
    /// When non-null, overrides `stdin_mode`.
    stdin: ?[]const u8 = null,

    /// Stdin behavior when `stdin == null`.
    stdin_mode: StdinMode = .ignore,

    /// Stdout handling (`.capture`, `.inherit`, `.ignore`).
    stdout_mode: OutputMode = .capture,

    /// Stderr handling (`.capture`, `.inherit`, `.ignore`).
    stderr_mode: OutputMode = .capture,

    /// Maximum wall-clock execution time in milliseconds. `0` disables timeout.
    timeout_ms: u64 = 0,

    /// Resource ceilings (e.g., `max_output_bytes`, `max_argv_count`).
    limits: Limits = .default,

    /// Policy when captured output exceeds `limits.max_output_bytes`.
    overflow: OverflowBehavior = .err,

    /// Convenience helper matching Bun Shell `.quiet()`: captures stdout & stderr.
    pub fn quiet(self: ExecOptions) ExecOptions {
        var copy = self;
        copy.stdout_mode = .capture;
        copy.stderr_mode = .capture;
        return copy;
    }

    /// Convenience helper for live terminal output (inherits stdout & stderr).
    pub fn inheritOutput(self: ExecOptions) ExecOptions {
        var copy = self;
        copy.stdout_mode = .inherit;
        copy.stderr_mode = .inherit;
        return copy;
    }
};

/// Owned result of a completed process execution.
///
/// Non-zero exit codes are valid `ExecResult` values, NEVER Zig errors.
/// Signal terminations follow POSIX convention: `exit_code = 128 + signal`.
pub const ExecResult = struct {
    exit_code: i32,
    signal: ?u32 = null,
    stdout: []u8,
    stderr: []u8,
    stdout_truncated: bool = false,
    stderr_truncated: bool = false,

    /// Frees owned `stdout` and `stderr` buffers.
    pub fn deinit(self: *ExecResult, allocator: std.mem.Allocator) void {
        if (self.stdout.len > 0) {
            allocator.free(self.stdout);
        }
        if (self.stderr.len > 0) {
            allocator.free(self.stderr);
        }
        self.stdout = &.{};
        self.stderr = &.{};
    }
};

/// Infrastructure and engine errors strictly separated from child exit codes.
pub const ExecError = error{
    EmptyArgv,
    ArgvLimitExceeded,
    InvalidLimits,
    CommandNotFound,
    AccessDenied,
    InvalidCwd,
    Timeout,
    OutputLimitExceeded,
    ConcurrencyUnavailable,
    OutOfMemory,
    SpawnFailed,
    IoError,
};

pub const ChildId = blk: {
    const FieldT = @FieldType(std.process.Child, "id");
    break :blk switch (@typeInfo(FieldT)) {
        .optional => |opt| opt.child,
        else => FieldT,
    };
};

pub fn extractChildId(child: *const std.process.Child) ?ChildId {
    const FieldT = @FieldType(std.process.Child, "id");
    return switch (@typeInfo(FieldT)) {
        .optional => child.id,
        else => child.id,
    };
}

pub const PipeReadError = error{
    OutputLimitExceeded,
    OutOfMemory,
    IoError,
};

pub const PipeCollector = struct {
    list: std.ArrayList(u8) = .empty,
    truncated: bool = false,
    err: ?PipeReadError = null,
};

const WatchdogState = struct {
    done: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),
    child_id: ?ChildId,
    own_pgid: bool,
    timeout_ms: u64,
};

/// Executes a process directly using `std.process.spawn` without invoking any host shell.
///
/// Concurrently feeds `stdin` (if provided) and drains `stdout`/`stderr` pipes while
/// enforcing `limits.max_output_bytes` and `timeout_ms` (killing the child process group
/// on expiration). Guarantees zero FD leaks and zero zombie processes on all paths.
pub fn exec(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: ExecOptions,
) ExecError!ExecResult {
    try options.limits.validate();

    if (options.argv.len == 0 or options.argv[0].len == 0) {
        return error.EmptyArgv;
    }
    if (options.argv.len > options.limits.max_argv_count) {
        return error.ArgvLimitExceeded;
    }

    const effective_timeout_ms: u64 = if (options.timeout_ms > 0)
        options.timeout_ms
    else
        options.limits.default_timeout_ms;

    const explicit_cwd: ?[]const u8 = if (options.cwd) |path|
        path
    else if (options.env) |virtual_env|
        virtual_env.getCwd()
    else
        null;

    if (explicit_cwd) |path| {
        try validateCwdDir(io, path);
    }

    const resolved_cwd: std.process.Child.Cwd = if (explicit_cwd) |path|
        .{ .path = path }
    else
        .inherit;

    const stdin_behavior: std.process.SpawnOptions.StdIo = if (options.stdin != null)
        .pipe
    else switch (options.stdin_mode) {
        .ignore => .ignore,
        .inherit => .inherit,
    };

    const stdout_behavior = toStdIo(options.stdout_mode);
    const stderr_behavior = toStdIo(options.stderr_mode);

    var spawn_opts: std.process.SpawnOptions = .{
        .argv = options.argv,
        .cwd = resolved_cwd,
        .environ_map = if (options.env) |virtual_env| virtual_env.environMap() else null,
        .stdin = stdin_behavior,
        .stdout = stdout_behavior,
        .stderr = stderr_behavior,
    };

    var own_pgid = false;
    if (comptime is_posix and @hasField(std.process.SpawnOptions, "pgid")) {
        spawn_opts.pgid = 0;
        own_pgid = true;
    }
    if (comptime builtin.os.tag == .windows and @hasField(std.process.SpawnOptions, "create_no_window")) {
        spawn_opts.create_no_window = true;
    }

    var stdout_collector: PipeCollector = .{};
    defer stdout_collector.list.deinit(allocator);

    var stderr_collector: PipeCollector = .{};
    defer stderr_collector.list.deinit(allocator);

    var child = std.process.spawn(io, spawn_opts) catch |err| {
        return mapSpawnError(err);
    };

    const child_id = extractChildId(&child);

    // If SpawnOptions did not isolate the process group before exec, attempt
    // to move the child into its own process group immediately on POSIX.
    if (comptime is_posix) {
        if (!own_pgid) {
            if (child_id) |pid| {
                if (pid > 0) {
                    own_pgid = trySetPgid(pid);
                }
            }
        }
    }

    // Take ownership of pipe handles so `child.kill(io)` never double-closes them.
    var stdin_file = child.stdin;
    child.stdin = null;
    defer if (stdin_file) |f| f.close(io);

    var stdout_file = child.stdout;
    child.stdout = null;
    defer if (stdout_file) |f| f.close(io);

    var stderr_file = child.stderr;
    child.stderr = null;
    defer if (stderr_file) |f| f.close(io);

    var reaped = false;
    defer if (!reaped) {
        killTarget(child_id, own_pgid);
        child.kill(io);
    };

    if (comptime is_posix) {
        return execPosixPoll(
            allocator,
            io,
            &child,
            child_id,
            own_pgid,
            &stdin_file,
            &stdout_file,
            &stderr_file,
            options.stdin,
            &stdout_collector,
            &stderr_collector,
            options.limits.max_output_bytes,
            options.overflow,
            effective_timeout_ms,
            &reaped,
        );
    }

    var watchdog_state: WatchdogState = .{
        .child_id = child_id,
        .own_pgid = own_pgid,
        .timeout_ms = effective_timeout_ms,
    };

    var watchdog_future: ?std.Io.Future(void) = null;
    defer if (watchdog_future) |*f| f.cancel(io);

    if (effective_timeout_ms > 0) {
        watchdog_future = io.concurrent(watchdogTask, .{ io, &watchdog_state }) catch |err| {
            return mapConcurrentError(err);
        };
    }

    var stdin_future: ?std.Io.Future(void) = null;
    defer if (stdin_future) |*f| f.cancel(io);

    if (options.stdin) |stdin_bytes| {
        if (stdin_file) |f| {
            stdin_future = io.concurrent(writeStdinTask, .{ io, f, stdin_bytes }) catch |err| {
                return mapConcurrentError(err);
            };
            // Ownership transferred to `writeStdinTask` (which closes `f` via defer).
            stdin_file = null;
        }
    }

    var stdout_future: ?std.Io.Future(void) = null;
    defer if (stdout_future) |*f| f.cancel(io);

    if (stdout_file) |f| {
        stdout_future = io.concurrent(readPipeTask, .{
            io,
            allocator,
            f,
            &stdout_collector,
            options.limits.max_output_bytes,
            options.overflow,
            child_id,
            own_pgid,
        }) catch |err| {
            return mapConcurrentError(err);
        };
        // Ownership transferred to `readPipeTask`.
        stdout_file = null;
    }

    var stderr_future: ?std.Io.Future(void) = null;
    defer if (stderr_future) |*f| f.cancel(io);

    if (stderr_file) |f| {
        stderr_future = io.concurrent(readPipeTask, .{
            io,
            allocator,
            f,
            &stderr_collector,
            options.limits.max_output_bytes,
            options.overflow,
            child_id,
            own_pgid,
        }) catch |err| {
            return mapConcurrentError(err);
        };
        // Ownership transferred to `readPipeTask`.
        stderr_file = null;
    }

    // Wait for all pipe tasks to drain and close their descriptors cleanly.
    if (stdin_future) |*f| {
        f.await(io);
        stdin_future = null;
    }
    if (stdout_future) |*f| {
        f.await(io);
        stdout_future = null;
    }
    if (stderr_future) |*f| {
        f.await(io);
        stderr_future = null;
    }

    const term = child.wait(io) catch |err| {
        return mapWaitError(err);
    };
    reaped = true;

    // Disarm and join watchdog immediately so short commands never wait for timeout_ms.
    watchdog_state.done.store(true, .release);
    if (watchdog_future) |*f| {
        f.cancel(io);
        watchdog_future = null;
    }

    if (watchdog_state.timed_out.load(.acquire)) {
        return error.Timeout;
    }

    if (stdout_collector.err) |pipe_err| {
        return mapPipeError(pipe_err);
    }
    if (stderr_collector.err) |pipe_err| {
        return mapPipeError(pipe_err);
    }

    const stdout_slice: []u8 = if (stdout_collector.list.items.len > 0)
        try stdout_collector.list.toOwnedSlice(allocator)
    else
        &.{};
    errdefer if (stdout_slice.len > 0) allocator.free(stdout_slice);

    const stderr_slice: []u8 = if (stderr_collector.list.items.len > 0)
        try stderr_collector.list.toOwnedSlice(allocator)
    else
        &.{};

    const status = mapTerm(term);
    return .{
        .exit_code = status.exit_code,
        .signal = status.signal,
        .stdout = stdout_slice,
        .stderr = stderr_slice,
        .stdout_truncated = stdout_collector.truncated,
        .stderr_truncated = stderr_collector.truncated,
    };
}

fn toStdIo(mode: OutputMode) std.process.SpawnOptions.StdIo {
    return switch (mode) {
        .capture => .pipe,
        .inherit => .inherit,
        .ignore => .ignore,
    };
}

pub fn setCloexec(fd: std.posix.fd_t) void {
    _ = std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(usize, std.posix.FD_CLOEXEC));
}

pub fn setNonBlocking(fd: std.posix.fd_t) void {
    setCloexec(fd);
    const fl_rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(usize, 0));
    if (std.posix.errno(fl_rc) != .SUCCESS) return;
    const fl_flags: usize = @intCast(fl_rc);
    const nonblock_bit: usize = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    _ = std.posix.system.fcntl(fd, std.posix.F.SETFL, fl_flags | nonblock_bit);
}

pub const NonBlockingWriteResult = union(enum) {
    wrote: usize,
    would_block,
    closed,
};

fn drainPendingSigpipe(pipe_mask: *const std.posix.sigset_t) void {
    if (comptime builtin.os.tag == .linux) {
        const zero_ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.syscall4(
            .rt_sigtimedwait,
            @intFromPtr(pipe_mask),
            0,
            @intFromPtr(&zero_ts),
            std.os.linux.NSIG / 8,
        );
    } else if (comptime builtin.link_libc) {
        const c_sigwait = struct {
            extern "c" fn sigwait(set: *const std.posix.sigset_t, sig: *c_int) callconv(.c) c_int;
        }.sigwait;
        var sig: c_int = 0;
        _ = c_sigwait(pipe_mask, &sig);
    }
}

pub fn writeNonBlocking(fd: std.posix.fd_t, data: []const u8) NonBlockingWriteResult {
    if (data.len == 0) return .{ .wrote = 0 };
    const max_count: usize = switch (builtin.os.tag) {
        .linux => 0x7ffff000,
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => std.math.maxInt(i32),
        else => std.math.maxInt(isize),
    };

    // Block SIGPIPE on the calling thread during write() so a closed downstream
    // pipe returns EPIPE cleanly instead of terminating host processes with SIGPIPE,
    // without mutating any process-wide signal handlers.
    var pipe_mask = std.posix.sigemptyset();
    std.posix.sigaddset(&pipe_mask, .PIPE);
    var old_mask: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &pipe_mask, &old_mask);
    const was_blocked = std.posix.sigismember(&old_mask, .PIPE);
    defer if (!was_blocked) {
        std.posix.sigprocmask(std.posix.SIG.SETMASK, &old_mask, null);
    };

    while (true) {
        const rc = std.posix.system.write(fd, data.ptr, @min(data.len, max_count));
        switch (std.posix.errno(rc)) {
            .SUCCESS => return .{ .wrote = @intCast(rc) },
            .INTR => continue,
            .AGAIN => return .would_block,
            .PIPE => {
                if (!was_blocked) drainPendingSigpipe(&pipe_mask);
                return .closed;
            },
            else => return .closed,
        }
    }
}

pub fn remainingPollTimeoutMs(
    io: std.Io,
    start_time: ?std.Io.Timestamp,
    timeout_ms: u64,
) ?i32 {
    const start = start_time orelse return -1;
    const elapsed_raw = start.durationTo(std.Io.Clock.now(.awake, io)).toMilliseconds();
    const elapsed: u64 = if (elapsed_raw < 0) 0 else @intCast(elapsed_raw);
    if (elapsed >= timeout_ms) return null;
    const rem = timeout_ms - elapsed;
    return @intCast(@min(rem, @as(u64, std.math.maxInt(i32))));
}

fn appendCollectorChunk(
    allocator: std.mem.Allocator,
    collector: *PipeCollector,
    chunk: []const u8,
    max_bytes: usize,
    overflow: OverflowBehavior,
    child_id: ?ChildId,
    own_pgid: bool,
) bool {
    const current_len = collector.list.items.len;
    if (current_len >= max_bytes) {
        switch (overflow) {
            .err => {
                collector.err = error.OutputLimitExceeded;
                killTarget(child_id, own_pgid);
                return false;
            },
            .truncate => {
                collector.truncated = true;
                return true;
            },
        }
    }

    const remaining = max_bytes - current_len;
    if (chunk.len <= remaining) {
        collector.list.appendSlice(allocator, chunk) catch {
            collector.err = error.OutOfMemory;
            killTarget(child_id, own_pgid);
            return false;
        };
        return true;
    }

    switch (overflow) {
        .err => {
            collector.err = error.OutputLimitExceeded;
            killTarget(child_id, own_pgid);
            return false;
        },
        .truncate => {
            if (remaining > 0) {
                collector.list.appendSlice(allocator, chunk[0..remaining]) catch {
                    collector.err = error.OutOfMemory;
                    killTarget(child_id, own_pgid);
                    return false;
                };
            }
            collector.truncated = true;
            return true;
        },
    }
}

fn drainPosixPipe(
    allocator: std.mem.Allocator,
    io: std.Io,
    file_slot: *?std.Io.File,
    collector: *PipeCollector,
    max_bytes: usize,
    overflow: OverflowBehavior,
    child_id: ?ChildId,
    own_pgid: bool,
    hangup_or_err: bool,
) void {
    const f = file_slot.* orelse return;
    var buf: [8192]u8 = undefined;
    var read_any = false;
    while (true) {
        const n = std.posix.read(f.handle, &buf) catch |err| switch (err) {
            error.WouldBlock => {
                if (hangup_or_err and !read_any) {
                    f.close(io);
                    file_slot.* = null;
                }
                return;
            },
            else => {
                collector.err = error.IoError;
                f.close(io);
                file_slot.* = null;
                return;
            },
        };
        if (n == 0) {
            f.close(io);
            file_slot.* = null;
            return;
        }
        read_any = true;
        if (!appendCollectorChunk(allocator, collector, buf[0..n], max_bytes, overflow, child_id, own_pgid)) {
            f.close(io);
            file_slot.* = null;
            return;
        }
    }
}

pub fn statusToTermPosix(status: u32) std.process.Child.Term {
    return if (std.posix.W.IFEXITED(status))
        .{ .exited = std.posix.W.EXITSTATUS(status) }
    else if (std.posix.W.IFSIGNALED(status))
        .{ .signal = std.posix.W.TERMSIG(status) }
    else if (std.posix.W.IFSTOPPED(status))
        .{ .stopped = std.posix.W.STOPSIG(status) }
    else
        .{ .unknown = status };
}

fn waitChildWithTimeoutPosix(
    io: std.Io,
    child: *std.process.Child,
    child_id: ?ChildId,
    own_pgid: bool,
    start_time: std.Io.Timestamp,
    timeout_ms: u64,
    reaped: *bool,
) ExecError!std.process.Child.Term {
    const pid = child_id orelse {
        const term = child.wait(io) catch |err| return mapWaitError(err);
        reaped.* = true;
        return term;
    };

    var status: if (builtin.link_libc) c_int else i32 = 0;
    while (true) {
        const rc = std.posix.system.waitpid(pid, &status, std.posix.W.NOHANG);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc > 0) {
                    reaped.* = true;
                    child.id = null;
                    return statusToTermPosix(@bitCast(status));
                }
            },
            .INTR => continue,
            else => {
                const term = child.wait(io) catch |err| return mapWaitError(err);
                reaped.* = true;
                return term;
            },
        }

        const rem = remainingPollTimeoutMs(io, start_time, timeout_ms) orelse {
            killTarget(child_id, own_pgid);
            child.kill(io);
            reaped.* = true;
            return error.Timeout;
        };
        const step_ms: i32 = @min(rem, 5);
        _ = std.posix.poll(&.{}, step_ms) catch {};
    }
}

fn execPosixPoll(
    allocator: std.mem.Allocator,
    io: std.Io,
    child: *std.process.Child,
    child_id: ?ChildId,
    own_pgid: bool,
    stdin_file: *?std.Io.File,
    stdout_file: *?std.Io.File,
    stderr_file: *?std.Io.File,
    stdin_opt: ?[]const u8,
    stdout_collector: *PipeCollector,
    stderr_collector: *PipeCollector,
    max_output_bytes: usize,
    overflow: OverflowBehavior,
    effective_timeout_ms: u64,
    reaped: *bool,
) ExecError!ExecResult {
    const stdin_bytes: []const u8 = stdin_opt orelse &.{};
    var stdin_offset: usize = 0;

    if (stdin_file.*) |f| {
        if (stdin_bytes.len == 0) {
            f.close(io);
            stdin_file.* = null;
        } else {
            setNonBlocking(f.handle);
        }
    }
    if (stdout_file.*) |f| setNonBlocking(f.handle);
    if (stderr_file.*) |f| setNonBlocking(f.handle);

    const start_time: ?std.Io.Timestamp = if (effective_timeout_ms > 0)
        std.Io.Clock.now(.awake, io)
    else
        null;

    var timed_out = false;

    while (stdin_file.* != null or stdout_file.* != null or stderr_file.* != null) {
        var pfds: [3]std.posix.pollfd = undefined;
        var nfds: usize = 0;
        var stdin_idx: ?usize = null;
        var stdout_idx: ?usize = null;
        var stderr_idx: ?usize = null;

        if (stdin_file.*) |f| {
            stdin_idx = nfds;
            pfds[nfds] = .{ .fd = f.handle, .events = std.posix.POLL.OUT, .revents = 0 };
            nfds += 1;
        }
        if (stdout_file.*) |f| {
            stdout_idx = nfds;
            pfds[nfds] = .{ .fd = f.handle, .events = std.posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (stderr_file.*) |f| {
            stderr_idx = nfds;
            pfds[nfds] = .{ .fd = f.handle, .events = std.posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }

        const poll_timeout = remainingPollTimeoutMs(io, start_time, effective_timeout_ms) orelse {
            timed_out = true;
            killTarget(child_id, own_pgid);
            break;
        };

        const ready = std.posix.poll(pfds[0..nfds], poll_timeout) catch return error.IoError;
        if (ready == 0) {
            if (effective_timeout_ms > 0) {
                timed_out = true;
                killTarget(child_id, own_pgid);
                break;
            }
            continue;
        }

        if (stdin_idx) |idx| {
            const rev = pfds[idx].revents;
            if ((rev & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) {
                if (stdin_file.*) |f| {
                    f.close(io);
                    stdin_file.* = null;
                }
            } else if ((rev & std.posix.POLL.OUT) != 0) {
                if (stdin_file.*) |f| {
                    while (stdin_offset < stdin_bytes.len) {
                        switch (writeNonBlocking(f.handle, stdin_bytes[stdin_offset..])) {
                            .wrote => |n| {
                                stdin_offset += n;
                                if (stdin_offset >= stdin_bytes.len) {
                                    f.close(io);
                                    stdin_file.* = null;
                                    break;
                                }
                            },
                            .would_block => break,
                            .closed => {
                                f.close(io);
                                stdin_file.* = null;
                                break;
                            },
                        }
                    }
                }
            }
        }

        if (stdout_idx) |idx| {
            const rev = pfds[idx].revents;
            if ((rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                drainPosixPipe(
                    allocator,
                    io,
                    stdout_file,
                    stdout_collector,
                    max_output_bytes,
                    overflow,
                    child_id,
                    own_pgid,
                    (rev & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0,
                );
            } else if ((rev & std.posix.POLL.NVAL) != 0) {
                if (stdout_file.*) |f| {
                    f.close(io);
                    stdout_file.* = null;
                }
            }
        }

        if (stderr_idx) |idx| {
            const rev = pfds[idx].revents;
            if ((rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                drainPosixPipe(
                    allocator,
                    io,
                    stderr_file,
                    stderr_collector,
                    max_output_bytes,
                    overflow,
                    child_id,
                    own_pgid,
                    (rev & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0,
                );
            } else if ((rev & std.posix.POLL.NVAL) != 0) {
                if (stderr_file.*) |f| {
                    f.close(io);
                    stderr_file.* = null;
                }
            }
        }

        if (stdout_collector.err != null or stderr_collector.err != null) {
            break;
        }
    }

    if (stdin_file.*) |f| {
        f.close(io);
        stdin_file.* = null;
    }
    if (stdout_file.*) |f| {
        f.close(io);
        stdout_file.* = null;
    }
    if (stderr_file.*) |f| {
        f.close(io);
        stderr_file.* = null;
    }

    if (timed_out) {
        killTarget(child_id, own_pgid);
        child.kill(io);
        reaped.* = true;
        return error.Timeout;
    }

    if (stdout_collector.err) |pipe_err| {
        killTarget(child_id, own_pgid);
        child.kill(io);
        reaped.* = true;
        return mapPipeError(pipe_err);
    }
    if (stderr_collector.err) |pipe_err| {
        killTarget(child_id, own_pgid);
        child.kill(io);
        reaped.* = true;
        return mapPipeError(pipe_err);
    }

    const term = if (start_time) |st|
        try waitChildWithTimeoutPosix(io, child, child_id, own_pgid, st, effective_timeout_ms, reaped)
    else blk: {
        const t = child.wait(io) catch |err| return mapWaitError(err);
        reaped.* = true;
        break :blk t;
    };

    const stdout_slice: []u8 = if (stdout_collector.list.items.len > 0)
        try stdout_collector.list.toOwnedSlice(allocator)
    else
        &.{};
    errdefer if (stdout_slice.len > 0) allocator.free(stdout_slice);

    const stderr_slice: []u8 = if (stderr_collector.list.items.len > 0)
        try stderr_collector.list.toOwnedSlice(allocator)
    else
        &.{};

    const status = mapTerm(term);
    return .{
        .exit_code = status.exit_code,
        .signal = status.signal,
        .stdout = stdout_slice,
        .stderr = stderr_slice,
        .stdout_truncated = stdout_collector.truncated,
        .stderr_truncated = stderr_collector.truncated,
    };
}

fn watchdogTask(io: std.Io, state: *WatchdogState) void {
    const clamped_ms: i64 = @intCast(@min(state.timeout_ms, @as(u64, std.math.maxInt(i64))));
    io.sleep(.fromMilliseconds(clamped_ms), .awake) catch {
        // Canceled because the child process finished before the deadline.
        return;
    };

    if (state.done.swap(true, .acq_rel) == false) {
        state.timed_out.store(true, .release);
        killTarget(state.child_id, state.own_pgid);
    }
}

fn writeStdinTask(io: std.Io, file: std.Io.File, data: []const u8) void {
    defer file.close(io);
    if (data.len == 0) return;
    // Ignore BrokenPipe/Canceled if the child closes stdin or terminates early.
    file.writeStreamingAll(io, data) catch {};
}

fn readPipeTask(
    io: std.Io,
    allocator: std.mem.Allocator,
    file: std.Io.File,
    collector: *PipeCollector,
    max_bytes: usize,
    overflow: OverflowBehavior,
    child_id: ?ChildId,
    own_pgid: bool,
) void {
    defer file.close(io);

    var buf: [8192]u8 = undefined;
    while (true) {
        var iov = [_][]u8{&buf};
        const n = file.readStreaming(io, &iov) catch |err| switch (classifyReadError(err)) {
            .eof, .canceled => break,
            .io_err => {
                collector.err = error.IoError;
                break;
            },
        };
        if (n == 0) break;

        const chunk = buf[0..n];
        const current_len = collector.list.items.len;

        if (current_len >= max_bytes) {
            switch (overflow) {
                .err => {
                    collector.err = error.OutputLimitExceeded;
                    killTarget(child_id, own_pgid);
                    break;
                },
                .truncate => {
                    collector.truncated = true;
                    // Continue draining so the child does not stall on a full pipe.
                    continue;
                },
            }
        }

        const remaining = max_bytes - current_len;
        if (chunk.len <= remaining) {
            collector.list.appendSlice(allocator, chunk) catch {
                collector.err = error.OutOfMemory;
                killTarget(child_id, own_pgid);
                break;
            };
        } else {
            switch (overflow) {
                .err => {
                    collector.err = error.OutputLimitExceeded;
                    killTarget(child_id, own_pgid);
                    break;
                },
                .truncate => {
                    if (remaining > 0) {
                        collector.list.appendSlice(allocator, chunk[0..remaining]) catch {
                            collector.err = error.OutOfMemory;
                            killTarget(child_id, own_pgid);
                            break;
                        };
                    }
                    collector.truncated = true;
                },
            }
        }
    }
}

pub const TermStatus = struct {
    exit_code: i32,
    signal: ?u32,
};

pub fn mapTerm(term: std.process.Child.Term) TermStatus {
    return switch (term) {
        .exited => |code| .{
            .exit_code = @as(i32, code),
            .signal = null,
        },
        .signal => |sig| blk: {
            const sig_num = signalToU32(sig);
            break :blk .{
                .exit_code = 128 + @as(i32, @intCast(sig_num)),
                .signal = sig_num,
            };
        },
        .stopped => |sig| blk: {
            const sig_num = signalToU32(sig);
            break :blk .{
                .exit_code = 128 + @as(i32, @intCast(sig_num)),
                .signal = sig_num,
            };
        },
        .unknown => |val| .{
            .exit_code = @as(i32, @intCast(val)),
            .signal = null,
        },
    };
}

fn signalToU32(sig: anytype) u32 {
    const T = @TypeOf(sig);
    return switch (@typeInfo(T)) {
        .@"enum" => @intCast(@backingInt(sig)),
        .int => @intCast(sig),
        else => @compileError("unsupported signal type"),
    };
}

pub fn trySetPgid(pid: std.posix.pid_t) bool {
    if (comptime builtin.os.tag == .linux) {
        if (@hasDecl(std.os.linux, "setpgid")) {
            return std.os.linux.setpgid(pid, pid) == 0;
        }
        const pid_u: usize = @bitCast(@as(isize, pid));
        return std.os.linux.syscall2(.setpgid, pid_u, pid_u) == 0;
    } else if (comptime builtin.link_libc) {
        const c_setpgid = struct {
            extern "c" fn setpgid(p: std.posix.pid_t, pg: std.posix.pid_t) callconv(.c) c_int;
        }.setpgid;
        return c_setpgid(pid, pid) == 0;
    }
    return false;
}

pub fn sendSigKill(target_pid: std.posix.pid_t) void {
    if (comptime @hasDecl(std.posix, "kill")) {
        std.posix.kill(target_pid, std.posix.SIG.KILL) catch {};
    } else if (comptime builtin.os.tag == .linux) {
        if (@hasDecl(std.os.linux, "kill")) {
            _ = std.os.linux.kill(target_pid, std.os.linux.SIG.KILL);
        } else {
            const pid_u: usize = @bitCast(@as(isize, target_pid));
            _ = std.os.linux.syscall2(.kill, pid_u, 9);
        }
    } else if (comptime builtin.link_libc) {
        const c_kill = struct {
            extern "c" fn kill(p: std.posix.pid_t, sig: c_int) callconv(.c) c_int;
        }.kill;
        _ = c_kill(target_pid, 9);
    }
}

pub fn killTarget(maybe_id: ?ChildId, own_pgid: bool) void {
    const id = maybe_id orelse return;
    if (comptime is_posix) {
        if (id <= 0) return;
        if (own_pgid) {
            // Negative PID targets the entire child process group.
            sendSigKill(-id);
        }
        sendSigKill(id);
    } else if (comptime builtin.os.tag == .windows) {
        const win32 = struct {
            extern "kernel32" fn TerminateProcess(
                hProcess: std.os.windows.HANDLE,
                uExitCode: std.os.windows.UINT,
            ) callconv(.winapi) std.os.windows.BOOL;
        };
        _ = win32.TerminateProcess(id, 1);
    }
}

pub const ReadErrorKind = enum {
    eof,
    canceled,
    io_err,
};

pub fn classifyReadError(err: anyerror) ReadErrorKind {
    return switch (err) {
        error.EndOfStream => .eof,
        error.Canceled => .canceled,
        else => .io_err,
    };
}

pub fn validateCwdDir(io: std.Io, path: []const u8) ExecError!void {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) {
        return error.InvalidCwd;
    }
    var dir = if (std.fs.path.isAbsolute(path))
        std.Io.Dir.openDirAbsolute(io, path, .{}) catch |err| return mapCwdError(err)
    else
        std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| return mapCwdError(err);
    dir.close(io);
}

fn mapCwdError(err: anyerror) ExecError {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        else => error.InvalidCwd,
    };
}

pub fn mapSpawnError(err: anyerror) ExecError {
    return switch (err) {
        error.FileNotFound => error.CommandNotFound,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.NotDir => error.InvalidCwd,
        error.OutOfMemory => error.OutOfMemory,
        else => error.SpawnFailed,
    };
}

pub fn mapWaitError(err: anyerror) ExecError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.IoError,
    };
}

pub fn mapConcurrentError(err: anyerror) ExecError {
    return switch (err) {
        error.ConcurrencyUnavailable => error.ConcurrencyUnavailable,
        error.OutOfMemory => error.OutOfMemory,
        else => error.IoError,
    };
}

pub fn mapPipeError(err: PipeReadError) ExecError {
    return switch (err) {
        error.OutputLimitExceeded => error.OutputLimitExceeded,
        error.OutOfMemory => error.OutOfMemory,
        error.IoError => error.IoError,
    };
}
