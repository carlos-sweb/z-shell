//! In-process AST evaluator for z-shell scripts and tagged templates.
//!
//! Executes command lists (`;`, `&&`, `||`), concurrent multi-stage pipelines (`|`),
//! command substitutions (`$(...)`), cross-platform pure-Zig builtins (`cd`, `pwd`,
//! `echo`, `true`, `false`, `which`, `mkdir`, `rm`, `cp`, `mv`, `cat`, `ls`, `touch`),
//! unquoted glob/brace expansion (`*`, `**`, `?`, `{a,b}`), scoped inline environment
//! assignments (`FOO=bar cmd`), and file/FD redirections (`<`, `>`, `>>`, `2>`, `2>>`,
//! `&>`, `&>>`, `2>&1`, `1>&2`) exclusively through `std.process.spawn` (for external
//! binaries) without ever invoking `/bin/sh` or `cmd.exe`.

const std = @import("std");
const builtin = @import("builtin");
const limits_mod = @import("limits.zig");
const env_mod = @import("env.zig");
const process_mod = @import("process.zig");
const lexer_mod = @import("lexer.zig");
const ast_mod = @import("ast.zig");
const parser_mod = @import("parser.zig");
const glob_mod = @import("glob.zig");
const builtins_mod = @import("builtins/mod.zig");

pub const Limits = limits_mod.Limits;
pub const OverflowBehavior = limits_mod.OverflowBehavior;
pub const VirtualEnv = env_mod.VirtualEnv;
pub const TemplateValue = lexer_mod.TemplateValue;
pub const ExecResult = process_mod.ExecResult;
pub const OutputMode = process_mod.OutputMode;
pub const StdinMode = process_mod.StdinMode;
pub const Ast = ast_mod.Ast;

const is_posix = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;

/// Configuration for script and tagged-template evaluation.
pub const EvalOptions = struct {
    /// Optional explicit working directory override.
    /// If `null`, falls back to `env.cwd` (if `env` is set), or inherits host cwd.
    cwd: ?[]const u8 = null,

    /// Optional isolated virtual environment. If `null`, inherits host environment.
    env: ?*const VirtualEnv = null,

    /// Optional byte slice piped into the first command's stdin.
    stdin: ?[]const u8 = null,

    /// Stdin behavior when `stdin == null`.
    stdin_mode: StdinMode = .ignore,

    /// Stdout handling (`.capture`, `.inherit`, `.ignore`).
    stdout_mode: OutputMode = .capture,

    /// Stderr handling (`.capture`, `.inherit`, `.ignore`).
    stderr_mode: OutputMode = .capture,

    /// Total wall-clock timeout across the entire script/pipeline in milliseconds (0 = unlimited).
    timeout_ms: u64 = 0,

    /// Resource ceilings enforced across lexing, parsing, globbing, and execution.
    limits: Limits = .default,

    /// Policy when captured output exceeds `limits.max_output_bytes`.
    overflow: OverflowBehavior = .err,

    /// When `true`, pipeline exit status is the rightmost non-zero stage (POSIX `pipefail`).
    pipefail: bool = false,
};

pub const EvalError = error{
    // Lex / parse errors
    SyntaxError,
    UnterminatedQuote,
    InvalidSubstitution,
    TrailingBackslash,
    TrailingOperator,
    MissingRedirectTarget,
    EmptyCommand,
    AstDepthExceeded,
    PipelineStageLimitExceeded,
    CommandLimitExceeded,
    InvalidTemplateArity,
    // Globbing / execution / process / I/O errors
    GlobLimitExceeded,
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
    RedirectFailed,
};

/// Parses and evaluates a plain shell script in-process.
pub fn execScript(
    allocator: std.mem.Allocator,
    io: std.Io,
    script: []const u8,
    options: EvalOptions,
) EvalError!ExecResult {
    return execTemplate(allocator, io, &.{script}, &.{}, options);
}

/// Parses and evaluates an injection-proof tagged template `(parts, values)` in-process.
pub fn execTemplate(
    allocator: std.mem.Allocator,
    io: std.Io,
    parts: []const []const u8,
    values: []const TemplateValue,
    options: EvalOptions,
) EvalError!ExecResult {
    try options.limits.validate();

    var parsed = parser_mod.parseTemplate(allocator, parts, values, options.env, options.limits) catch |err| {
        return mapParseError(err);
    };
    defer parsed.deinit();

    return evalAst(allocator, io, &parsed, options);
}

/// Evaluates a pre-parsed `Ast` in-process using a mutable isolated session `VirtualEnv`.
pub fn evalAst(
    allocator: std.mem.Allocator,
    io: std.Io,
    parsed: *const Ast,
    options: EvalOptions,
) EvalError!ExecResult {
    try options.limits.validate();

    // Initialize mutable session VirtualEnv isolated from both caller's env and host process.
    var session_env = try initSessionEnv(allocator, options);
    defer session_env.deinit();

    if (session_env.getCwd()) |path| {
        process_mod.validateCwdDir(io, path) catch |err| {
            return mapExecError(err);
        };
    }

    const root = parsed.root orelse {
        return .{
            .exit_code = 0,
            .signal = null,
            .stdout = &.{},
            .stderr = &.{},
        };
    };

    const effective_timeout_ms: u64 = if (options.timeout_ms > 0)
        options.timeout_ms
    else
        options.limits.default_timeout_ms;

    var stdout_col: SharedCollector = .{};
    defer stdout_col.collector.list.deinit(allocator);

    var stderr_col: SharedCollector = .{};
    defer stderr_col.collector.list.deinit(allocator);

    var runner = Evaluator{
        .allocator = allocator,
        .io = io,
        .options = options,
        .session_env = &session_env,
        .total_timeout_ms = effective_timeout_ms,
        .start_time = if (effective_timeout_ms > 0) std.Io.Clock.now(.awake, io) else null,
        .remaining_stdin = options.stdin,
        .stdout_col = &stdout_col,
        .stderr_col = &stderr_col,
    };

    const status = try runner.evalList(root, 1);

    const stdout_slice: []u8 = if (stdout_col.collector.list.items.len > 0)
        try stdout_col.collector.list.toOwnedSlice(allocator)
    else
        &.{};
    errdefer if (stdout_slice.len > 0) allocator.free(stdout_slice);

    const stderr_slice: []u8 = if (stderr_col.collector.list.items.len > 0)
        try stderr_col.collector.list.toOwnedSlice(allocator)
    else
        &.{};

    return .{
        .exit_code = status.exit_code,
        .signal = status.signal,
        .stdout = stdout_slice,
        .stderr = stderr_slice,
        .stdout_truncated = stdout_col.collector.truncated,
        .stderr_truncated = stderr_col.collector.truncated,
    };
}

fn initSessionEnv(allocator: std.mem.Allocator, options: EvalOptions) EvalError!VirtualEnv {
    var ve = if (options.env) |base|
        try base.clone(allocator)
    else blk: {
        var inherited = VirtualEnv.initFromEnviron(allocator, env_mod.hostEnviron()) catch {
            return error.OutOfMemory;
        };
        errdefer inherited.deinit();
        if (comptime is_posix) {
            if (inherited.count() == 0) {
                inherited.set("PATH", "/usr/local/bin:/usr/bin:/bin") catch |err| {
                    return mapEnvError(err);
                };
            }
        }
        break :blk inherited;
    };
    errdefer ve.deinit();

    if (options.cwd) |cwd_override| {
        ve.setCwd(cwd_override) catch |err| {
            return mapEnvError(err);
        };
    }

    return ve;
}

const SharedCollector = struct {
    mutex: std.Io.Mutex = .init,
    collector: process_mod.PipeCollector = .{},

    fn append(
        self: *SharedCollector,
        io: std.Io,
        allocator: std.mem.Allocator,
        chunk: []const u8,
        max_bytes: usize,
        overflow: OverflowBehavior,
    ) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.collector.err != null) return false;

        const current_len = self.collector.list.items.len;
        if (current_len >= max_bytes) {
            switch (overflow) {
                .err => {
                    self.collector.err = error.OutputLimitExceeded;
                    return false;
                },
                .truncate => {
                    self.collector.truncated = true;
                    return true;
                },
            }
        }

        const remaining = max_bytes - current_len;
        if (chunk.len <= remaining) {
            self.collector.list.appendSlice(allocator, chunk) catch {
                self.collector.err = error.OutOfMemory;
                return false;
            };
            return true;
        }

        switch (overflow) {
            .err => {
                self.collector.err = error.OutputLimitExceeded;
                return false;
            },
            .truncate => {
                if (remaining > 0) {
                    self.collector.list.appendSlice(allocator, chunk[0..remaining]) catch {
                        self.collector.err = error.OutOfMemory;
                        return false;
                    };
                }
                self.collector.truncated = true;
                return true;
            },
        }
    }

    fn setIoError(self: *SharedCollector, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.collector.err == null) {
            self.collector.err = error.IoError;
        }
    }
};

const SharedOutputFile = struct {
    mutex: std.Io.Mutex = .init,
    file: ?std.Io.File = null,
    offset: u64 = 0,
    err: ?EvalError = null,

    fn writeChunk(self: *SharedOutputFile, io: std.Io, chunk: []const u8) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const f = self.file orelse return false;
        f.writePositionalAll(io, chunk, self.offset) catch {
            if (self.err == null) self.err = error.IoError;
            return false;
        };
        self.offset += chunk.len;
        return true;
    }

    fn close(self: *SharedOutputFile, io: std.Io) void {
        if (self.file) |f| {
            f.close(io);
            self.file = null;
        }
    }
};

/// Bounded 64 KiB cross-platform in-memory pipe connecting any upstream stage
/// (external binary or builtin) to a downstream builtin stage with backpressure
/// and zero OS FD consumption.
const MemoryPipe = struct {
    mutex: std.Io.Mutex = .init,
    not_empty: std.Io.Condition = .init,
    not_full: std.Io.Condition = .init,
    buf: [64 * 1024]u8 = undefined,
    head: usize = 0,
    len: usize = 0,
    write_closed: bool = false,
    read_closed: bool = false,

    fn writeAll(self: *MemoryPipe, io: std.Io, data: []const u8) bool {
        var offset: usize = 0;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        while (offset < data.len) {
            if (self.read_closed or self.write_closed) return false;
            if (self.len == self.buf.len) {
                self.not_full.waitUncancelable(io, &self.mutex);
                continue;
            }
            const space = self.buf.len - self.len;
            const to_write = @min(space, data.len - offset);
            const tail = (self.head + self.len) % self.buf.len;
            const first = @min(to_write, self.buf.len - tail);
            @memcpy(self.buf[tail .. tail + first], data[offset .. offset + first]);
            if (to_write > first) {
                @memcpy(self.buf[0 .. to_write - first], data[offset + first .. offset + to_write]);
            }
            self.len += to_write;
            offset += to_write;
            self.not_empty.signal(io);
        }
        return true;
    }

    fn read(self: *MemoryPipe, io: std.Io, dst: []u8) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        while (self.len == 0) {
            if (self.write_closed or self.read_closed) return 0;
            self.not_empty.waitUncancelable(io, &self.mutex);
        }

        const to_read = @min(self.len, dst.len);
        const first = @min(to_read, self.buf.len - self.head);
        @memcpy(dst[0..first], self.buf[self.head .. self.head + first]);
        if (to_read > first) {
            @memcpy(dst[first..to_read], self.buf[0 .. to_read - first]);
        }
        self.head = (self.head + to_read) % self.buf.len;
        self.len -= to_read;
        self.not_full.signal(io);
        return to_read;
    }

    fn closeWrite(self: *MemoryPipe, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.write_closed = true;
        self.not_empty.broadcast(io);
        self.not_full.broadcast(io);
    }

    fn closeRead(self: *MemoryPipe, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.read_closed = true;
        self.not_full.broadcast(io);
        self.not_empty.broadcast(io);
    }

    fn forceClose(self: *MemoryPipe, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.write_closed = true;
        self.read_closed = true;
        self.not_empty.broadcast(io);
        self.not_full.broadcast(io);
    }
};

const PipeSinkTarget = union(enum) {
    none,
    os_file: std.Io.File,
    mem_pipe: *MemoryPipe,
};

const SharedPipeSink = struct {
    mutex: std.Io.Mutex = .init,
    target: PipeSinkTarget = .none,
    writers_remaining: std.atomic.Value(u32) = .init(0),

    fn isActive(self: *const SharedPipeSink) bool {
        return self.target != .none;
    }

    fn writeChunk(self: *SharedPipeSink, io: std.Io, chunk: []const u8) bool {
        self.mutex.lockUncancelable(io);
        const tgt = self.target;
        switch (tgt) {
            .none => {
                self.mutex.unlock(io);
                return false;
            },
            .os_file => |f| {
                defer self.mutex.unlock(io);
                f.writeStreamingAll(io, chunk) catch return false;
                return true;
            },
            .mem_pipe => |mp| {
                // MemoryPipe has its own mutex and blocks on backpressure; unlock before writing.
                self.mutex.unlock(io);
                return mp.writeAll(io, chunk);
            },
        }
    }

    fn releaseWriter(self: *SharedPipeSink, io: std.Io) void {
        const prev = self.writers_remaining.fetchSub(1, .acq_rel);
        if (prev == 1) {
            self.mutex.lockUncancelable(io);
            const tgt = self.target;
            self.target = .none;
            self.mutex.unlock(io);

            switch (tgt) {
                .none => {},
                .os_file => |f| f.close(io),
                .mem_pipe => |mp| mp.closeWrite(io),
            }
        }
    }

    fn forceClose(self: *SharedPipeSink, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        const tgt = self.target;
        self.target = .none;
        self.mutex.unlock(io);

        switch (tgt) {
            .none => {},
            .os_file => |f| f.close(io),
            .mem_pipe => |mp| mp.forceClose(io),
        }
    }
};

const KillEntry = struct {
    child_id: ?process_mod.ChildId,
    own_pgid: bool,
};

const KillGroup = struct {
    mutex: std.Io.Mutex = .init,
    entries: []KillEntry,
    count: usize = 0,
    mem_pipes: []?*MemoryPipe = &.{},
    killed: std.atomic.Value(bool) = .init(false),

    fn register(self: *KillGroup, io: std.Io, child_id: ?process_mod.ChildId, own_pgid: bool) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.count < self.entries.len) {
            self.entries[self.count] = .{ .child_id = child_id, .own_pgid = own_pgid };
            self.count += 1;
        }
        if (self.killed.load(.acquire)) {
            process_mod.killTarget(child_id, own_pgid);
        }
    }

    fn killAll(self: *KillGroup, io: std.Io) void {
        self.killed.store(true, .release);
        self.mutex.lockUncancelable(io);
        const n = self.count;
        const pipes = self.mem_pipes;
        for (self.entries[0..n]) |e| {
            process_mod.killTarget(e.child_id, e.own_pgid);
        }
        self.mutex.unlock(io);

        for (pipes) |maybe_mp| {
            if (maybe_mp) |mp| mp.forceClose(io);
        }
    }
};

const PipelineWatchdog = struct {
    done: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),
    timeout_ms: u64,
    kill_group: *KillGroup,
};

const StageInput = union(enum) {
    ignore,
    inherit,
    caller_bytes: []const u8,
    redir_file: usize,
    prev_pipe,
};

const StageDest = union(enum) {
    discard,
    capture_stdout,
    capture_stderr,
    inherit_stdout,
    inherit_stderr,
    file: usize,
    next_pipe,
};

const StagePlan = struct {
    input: StageInput = .ignore,
    stdout_dest: StageDest = .discard,
    stderr_dest: StageDest = .discard,
};

const SpawnedStage = struct {
    stage_idx: usize,
    child: std.process.Child,
    child_id: ?process_mod.ChildId,
    own_pgid: bool,
    stdin_file: ?std.Io.File = null,
    stdout_file: ?std.Io.File = null,
    stderr_file: ?std.Io.File = null,
    reaped: bool = false,
};

const BuiltinStageOutcome = struct {
    exit_code: i32 = 0,
    err: ?builtins_mod.BuiltinError = null,
};

const BuiltinReaderState = struct {
    io: std.Io,
    deadline: ?builtins_mod.Deadline = null,
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    kind: union(enum) {
        empty,
        bytes: struct { data: []const u8, pos: usize = 0 },
        file: std.Io.File,
        inherit,
        mem_pipe: *MemoryPipe,
    },

    fn streamReader(self: *BuiltinReaderState) builtins_mod.StreamReader {
        return .{
            .ptr = self,
            .readFn = readImpl,
        };
    }

    fn readImpl(ptr: *anyopaque, dst: []u8) builtins_mod.ReadError!usize {
        const self: *BuiltinReaderState = @ptrCast(@alignCast(ptr));
        if (self.cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Timeout;
        }
        if (self.deadline) |d| {
            if (d.isExpired(self.io)) return error.Timeout;
        }
        switch (self.kind) {
            .empty => return 0,
            .bytes => |*b| {
                if (b.pos >= b.data.len) return 0;
                const n = @min(dst.len, b.data.len - b.pos);
                @memcpy(dst[0..n], b.data[b.pos .. b.pos + n]);
                b.pos += n;
                return n;
            },
            .file => |f| {
                var iov = [_][]u8{dst};
                return f.readStreaming(self.io, &iov) catch |err| switch (process_mod.classifyReadError(err)) {
                    .eof, .canceled => 0,
                    .io_err => error.IoError,
                };
            },
            .inherit => {
                var iov = [_][]u8{dst};
                return std.Io.File.stdin().readStreaming(self.io, &iov) catch |err| switch (process_mod.classifyReadError(err)) {
                    .eof, .canceled => 0,
                    .io_err => error.IoError,
                };
            },
            .mem_pipe => |mp| {
                return mp.read(self.io, dst);
            },
        }
    }
};

const BuiltinWriterState = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    dest: StageDest,
    stdout_col: *SharedCollector,
    stderr_col: *SharedCollector,
    out_file: ?*SharedOutputFile,
    pipe_sink: ?*SharedPipeSink,
    max_bytes: usize,
    overflow: OverflowBehavior,
    kill_group: ?*KillGroup,
    deadline: ?builtins_mod.Deadline = null,
    cancel_flag: ?*const std.atomic.Value(bool) = null,

    fn streamWriter(self: *BuiltinWriterState) builtins_mod.StreamWriter {
        return .{
            .ptr = self,
            .writeFn = writeImpl,
        };
    }

    fn writeImpl(ptr: *anyopaque, data: []const u8) builtins_mod.WriteError!void {
        const self: *BuiltinWriterState = @ptrCast(@alignCast(ptr));
        if (self.cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Timeout;
        }
        if (self.deadline) |d| {
            if (d.isExpired(self.io)) return error.Timeout;
        }
        switch (self.dest) {
            .discard => return,
            .capture_stdout => {
                if (!self.stdout_col.append(self.io, self.allocator, data, self.max_bytes, self.overflow)) {
                    if (self.kill_group) |kg| kg.killAll(self.io);
                    return mapCollectorWriteErr(self.stdout_col.collector.err);
                }
            },
            .capture_stderr => {
                if (!self.stderr_col.append(self.io, self.allocator, data, self.max_bytes, self.overflow)) {
                    if (self.kill_group) |kg| kg.killAll(self.io);
                    return mapCollectorWriteErr(self.stderr_col.collector.err);
                }
            },
            .inherit_stdout => {
                std.Io.File.stdout().writeStreamingAll(self.io, data) catch return error.BrokenPipe;
            },
            .inherit_stderr => {
                std.Io.File.stderr().writeStreamingAll(self.io, data) catch return error.BrokenPipe;
            },
            .file => {
                if (self.out_file) |of| {
                    if (!of.writeChunk(self.io, data)) {
                        if (self.kill_group) |kg| kg.killAll(self.io);
                        return error.IoError;
                    }
                }
            },
            .next_pipe => {
                if (self.pipe_sink) |sink| {
                    if (!sink.writeChunk(self.io, data)) {
                        return error.BrokenPipe;
                    }
                } else {
                    return error.BrokenPipe;
                }
            },
        }
    }
};

fn mapCollectorWriteErr(err: ?process_mod.PipeReadError) builtins_mod.WriteError {
    if (err) |e| {
        return switch (e) {
            error.OutputLimitExceeded => error.OutputLimitExceeded,
            error.OutOfMemory => error.OutOfMemory,
            error.IoError => error.IoError,
        };
    }
    return error.IoError;
}

const BuiltinStageTaskArgs = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    builtin_id: builtins_mod.BuiltinId,
    argv: []const []const u8,
    env: *VirtualEnv,
    plan: StagePlan,
    redir_in_file: ?std.Io.File,
    in_mem_pipe: ?*MemoryPipe,
    stdout_col: *SharedCollector,
    stderr_col: *SharedCollector,
    stdout_file: ?*SharedOutputFile,
    stderr_file: ?*SharedOutputFile,
    stdout_sink: ?*SharedPipeSink,
    stderr_sink: ?*SharedPipeSink,
    max_bytes: usize,
    overflow: OverflowBehavior,
    kill_group: *KillGroup,
    deadline: ?builtins_mod.Deadline,
    cancel_flag: ?*const std.atomic.Value(bool),
    outcome: *BuiltinStageOutcome,
};

fn runBuiltinStageTask(args: BuiltinStageTaskArgs) void {
    defer if (args.redir_in_file) |f| f.close(args.io);
    defer if (args.in_mem_pipe) |mp| mp.closeRead(args.io);
    defer if (args.stdout_sink) |s| s.releaseWriter(args.io);
    defer if (args.stderr_sink) |s| s.releaseWriter(args.io);

    var reader_state = BuiltinReaderState{
        .io = args.io,
        .deadline = args.deadline,
        .cancel_flag = args.cancel_flag,
        .kind = switch (args.plan.input) {
            .ignore => .empty,
            .inherit => .inherit,
            .caller_bytes => |bytes| .{ .bytes = .{ .data = bytes } },
            .redir_file => if (args.redir_in_file) |f| .{ .file = f } else .empty,
            .prev_pipe => if (args.in_mem_pipe) |mp| .{ .mem_pipe = mp } else .empty,
        },
    };

    var stdout_writer = BuiltinWriterState{
        .io = args.io,
        .allocator = args.allocator,
        .dest = args.plan.stdout_dest,
        .stdout_col = args.stdout_col,
        .stderr_col = args.stderr_col,
        .out_file = args.stdout_file,
        .pipe_sink = args.stdout_sink,
        .max_bytes = args.max_bytes,
        .overflow = args.overflow,
        .kill_group = args.kill_group,
        .deadline = args.deadline,
        .cancel_flag = args.cancel_flag,
    };

    var stderr_writer = BuiltinWriterState{
        .io = args.io,
        .allocator = args.allocator,
        .dest = args.plan.stderr_dest,
        .stdout_col = args.stdout_col,
        .stderr_col = args.stderr_col,
        .out_file = args.stderr_file,
        .pipe_sink = args.stderr_sink,
        .max_bytes = args.max_bytes,
        .overflow = args.overflow,
        .kill_group = args.kill_group,
        .deadline = args.deadline,
        .cancel_flag = args.cancel_flag,
    };

    var ctx = builtins_mod.Context{
        .allocator = args.allocator,
        .io = args.io,
        .env = args.env,
        .allow_cwd_mutation = false, // Pipeline stages run in subshell isolation
        .deadline = args.deadline,
        .cancel_flag = args.cancel_flag,
        .stdin = reader_state.streamReader(),
        .stdout = stdout_writer.streamWriter(),
        .stderr = stderr_writer.streamWriter(),
    };

    const exit_code = builtins_mod.run(args.builtin_id, &ctx, args.argv) catch |err| {
        args.outcome.err = err;
        return;
    };
    args.outcome.exit_code = exit_code;
}

const Evaluator = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    options: EvalOptions,
    session_env: *VirtualEnv,
    total_timeout_ms: u64,
    start_time: ?std.Io.Timestamp,
    remaining_stdin: ?[]const u8,
    stdout_col: *SharedCollector,
    stderr_col: *SharedCollector,

    fn effectiveCwd(self: *const Evaluator) ?[]const u8 {
        return self.session_env.getCwd();
    }

    fn currentDeadline(self: *const Evaluator) ?builtins_mod.Deadline {
        if (self.total_timeout_ms == 0) return null;
        const start = self.start_time orelse return null;
        return .{
            .start = start,
            .timeout_ms = self.total_timeout_ms,
        };
    }

    fn remainingTimeoutMs(self: *const Evaluator) EvalError!u64 {
        if (self.total_timeout_ms == 0) return 0;
        const start = self.start_time orelse return self.total_timeout_ms;
        const elapsed_raw = start.durationTo(std.Io.Clock.now(.awake, self.io)).toMilliseconds();
        const elapsed: u64 = if (elapsed_raw <= 0) 0 else @intCast(elapsed_raw);
        if (elapsed >= self.total_timeout_ms) {
            return error.Timeout;
        }
        return self.total_timeout_ms - elapsed;
    }

    fn evalList(self: *Evaluator, node: *const ast_mod.List, depth: u32) EvalError!process_mod.TermStatus {
        if (depth > self.options.limits.max_ast_depth) {
            return error.AstDepthExceeded;
        }

        switch (node.*) {
            .pipeline => |pl| return self.evalPipeline(pl, depth),
            .binary => |bin| {
                const left_status = try self.evalList(bin.left, depth + 1);
                switch (bin.op) {
                    .seq => return self.evalList(bin.right, depth + 1),
                    .and_if => {
                        if (left_status.exit_code == 0) {
                            return self.evalList(bin.right, depth + 1);
                        }
                        return left_status;
                    },
                    .or_if => {
                        if (left_status.exit_code != 0) {
                            return self.evalList(bin.right, depth + 1);
                        }
                        return left_status;
                    },
                }
            },
        }
    }

    fn evalCommandSub(self: *Evaluator, sub_root: ?*const ast_mod.List, depth: u32) EvalError![]u8 {
        if (depth > self.options.limits.max_ast_depth) {
            return error.AstDepthExceeded;
        }
        _ = try self.remainingTimeoutMs();

        const root = sub_root orelse return try self.allocator.dupe(u8, "");

        // Subshell isolation: clone session VirtualEnv so `cd` inside `$(...)` never mutates parent cwd.
        var sub_env = try self.session_env.clone(self.allocator);
        defer sub_env.deinit();

        var sub_stdout_col: SharedCollector = .{};
        defer sub_stdout_col.collector.list.deinit(self.allocator);

        var sub_options = self.options;
        sub_options.stdin = null;
        sub_options.stdin_mode = .ignore;
        sub_options.stdout_mode = .capture;

        var sub_eval = Evaluator{
            .allocator = self.allocator,
            .io = self.io,
            .options = sub_options,
            .session_env = &sub_env,
            .total_timeout_ms = self.total_timeout_ms,
            .start_time = self.start_time,
            .remaining_stdin = null,
            .stdout_col = &sub_stdout_col,
            .stderr_col = self.stderr_col,
        };

        _ = try sub_eval.evalList(root, depth);

        if (sub_stdout_col.collector.err) |pipe_err| {
            return mapExecError(process_mod.mapPipeError(pipe_err));
        }

        // Strip trailing newlines per POSIX/Bun Shell semantics.
        const raw = sub_stdout_col.collector.list.items;
        var out_len = raw.len;
        while (out_len > 0 and raw[out_len - 1] == '\n') {
            out_len -= 1;
            if (comptime builtin.os.tag == .windows) {
                if (out_len > 0 and raw[out_len - 1] == '\r') {
                    out_len -= 1;
                }
            }
        }

        return try self.allocator.dupe(u8, raw[0..out_len]);
    }

    fn expandWordParts(self: *Evaluator, parts: []const ast_mod.WordPart, depth: u32) EvalError![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.allocator);

        const max_bytes = self.options.limits.max_output_bytes;
        for (parts) |part| {
            switch (part) {
                .literal => |s| {
                    const next_len = std.math.add(usize, buf.items.len, s.len) catch {
                        return error.OutputLimitExceeded;
                    };
                    if (next_len > max_bytes) {
                        return error.OutputLimitExceeded;
                    }
                    try buf.appendSlice(self.allocator, s);
                },
                .cmd_sub => |sub_root| {
                    const sub_out = try self.evalCommandSub(sub_root, depth + 1);
                    defer self.allocator.free(sub_out);

                    const next_len = std.math.add(usize, buf.items.len, sub_out.len) catch {
                        return error.OutputLimitExceeded;
                    };
                    if (next_len > max_bytes) {
                        return error.OutputLimitExceeded;
                    }
                    try buf.appendSlice(self.allocator, sub_out);
                },
            }
        }

        return try buf.toOwnedSlice(self.allocator);
    }

    fn evalPipeline(self: *Evaluator, pipeline: ast_mod.Pipeline, depth: u32) EvalError!process_mod.TermStatus {
        const n = pipeline.stages.len;
        if (n == 0) return error.EmptyCommand;
        if (n > self.options.limits.max_pipeline_stages) {
            return error.PipelineStageLimitExceeded;
        }

        const rem_timeout_ms = try self.remainingTimeoutMs();

        // 0. Expand command substitutions `$(...)` and unquoted globs/braces for every stage.
        const expanded_argvs = try self.allocator.alloc(?[][]u8, n);
        for (expanded_argvs) |*slot| slot.* = null;
        defer {
            for (expanded_argvs) |maybe_list| {
                if (maybe_list) |list| glob_mod.freeSliceList(self.allocator, list);
            }
            self.allocator.free(expanded_argvs);
        }

        const stage_argvs = try self.allocator.alloc(?[][]const u8, n);
        for (stage_argvs) |*slot| slot.* = null;
        defer {
            for (stage_argvs) |maybe_view| {
                if (maybe_view) |view| self.allocator.free(view);
            }
            self.allocator.free(stage_argvs);
        }

        const stage_builtins = try self.allocator.alloc(?builtins_mod.BuiltinId, n);
        defer self.allocator.free(stage_builtins);

        for (pipeline.stages, 0..) |stage, i| {
            if (stage.argv.len == 0) {
                return error.EmptyArgv;
            }

            const expanded = if (stage.argv_parts.len > 0) blk: {
                var sub_owned: std.ArrayList([]u8) = .empty;
                defer {
                    for (sub_owned.items) |s| self.allocator.free(s);
                    sub_owned.deinit(self.allocator);
                }

                const raw_view = try self.allocator.alloc([]const u8, stage.argv.len);
                defer self.allocator.free(raw_view);

                for (stage.argv, 0..) |raw_arg, j| {
                    if (j < stage.argv_parts.len and stage.argv_parts[j].len > 0) {
                        const resolved = try self.expandWordParts(stage.argv_parts[j], depth);
                        sub_owned.append(self.allocator, resolved) catch |err| {
                            self.allocator.free(resolved);
                            return err;
                        };
                        raw_view[j] = resolved;
                    } else {
                        raw_view[j] = raw_arg;
                    }
                }

                if (raw_view[0].len == 0) {
                    return error.EmptyArgv;
                }

                break :blk glob_mod.expandArgv(
                    self.allocator,
                    self.io,
                    self.effectiveCwd(),
                    raw_view,
                    stage.argv_quoted,
                    self.options.limits,
                ) catch |err| {
                    return mapGlobError(err);
                };
            } else blk: {
                if (stage.argv[0].len == 0) {
                    return error.EmptyArgv;
                }
                break :blk glob_mod.expandArgv(
                    self.allocator,
                    self.io,
                    self.effectiveCwd(),
                    stage.argv,
                    stage.argv_quoted,
                    self.options.limits,
                ) catch |err| {
                    return mapGlobError(err);
                };
            };

            expanded_argvs[i] = expanded;
            if (expanded.len == 0 or expanded[0].len == 0) {
                return error.EmptyArgv;
            }
            const const_view = try self.allocator.alloc([]const u8, expanded.len);
            for (expanded, 0..) |item, j| {
                const_view[j] = item;
            }
            stage_argvs[i] = const_view;
            stage_builtins[i] = builtins_mod.lookup(expanded[0]);
        }

        const plans = try self.allocator.alloc(StagePlan, n);
        defer self.allocator.free(plans);

        var input_files: std.ArrayList(?std.Io.File) = .empty;
        defer {
            for (input_files.items) |maybe_f| {
                if (maybe_f) |f| f.close(self.io);
            }
            input_files.deinit(self.allocator);
        }

        // Output redirect files are heap-allocated individually so pointers remain stable
        // while concurrent reader/builtin tasks write into them.
        var output_files: std.ArrayList(*SharedOutputFile) = .empty;
        defer {
            for (output_files.items) |of| {
                of.close(self.io);
                self.allocator.destroy(of);
            }
            output_files.deinit(self.allocator);
        }

        // Consume caller stdin once on the first executed pipeline.
        const caller_stdin = self.remaining_stdin;
        self.remaining_stdin = null;

        // 1. Resolve redirections and stream plans for every stage in left-to-right POSIX order.
        for (pipeline.stages, 0..) |stage, i| {
            if (stage_argvs[i].?.len > self.options.limits.max_argv_count) {
                return error.ArgvLimitExceeded;
            }

            var plan = StagePlan{
                .input = if (i > 0)
                    .prev_pipe
                else if (caller_stdin) |bytes|
                    .{ .caller_bytes = bytes }
                else switch (self.options.stdin_mode) {
                    .ignore => .ignore,
                    .inherit => .inherit,
                },
                .stdout_dest = if (i + 1 < n)
                    .next_pipe
                else
                    outputModeToDest(self.options.stdout_mode, true),
                .stderr_dest = outputModeToDest(self.options.stderr_mode, false),
            };

            for (stage.redirects) |redir| {
                switch (redir.kind) {
                    .stdin_file => {
                        const target_owned = if (redir.target_parts.len > 0)
                            try self.expandWordParts(redir.target_parts, depth)
                        else
                            null;
                        defer if (target_owned) |t| self.allocator.free(t);
                        const target = target_owned orelse (redir.target orelse return error.MissingRedirectTarget);
                        const file = try self.openRedirectRead(target);
                        errdefer file.close(self.io);
                        const idx = input_files.items.len;
                        try input_files.append(self.allocator, file);
                        plan.input = .{ .redir_file = idx };
                    },
                    .stdout_truncate => {
                        const target_owned = if (redir.target_parts.len > 0)
                            try self.expandWordParts(redir.target_parts, depth)
                        else
                            null;
                        defer if (target_owned) |t| self.allocator.free(t);
                        const target = target_owned orelse (redir.target orelse return error.MissingRedirectTarget);
                        const idx = try self.openRedirectWrite(&output_files, target, false);
                        plan.stdout_dest = .{ .file = idx };
                    },
                    .stdout_append => {
                        const target_owned = if (redir.target_parts.len > 0)
                            try self.expandWordParts(redir.target_parts, depth)
                        else
                            null;
                        defer if (target_owned) |t| self.allocator.free(t);
                        const target = target_owned orelse (redir.target orelse return error.MissingRedirectTarget);
                        const idx = try self.openRedirectWrite(&output_files, target, true);
                        plan.stdout_dest = .{ .file = idx };
                    },
                    .stderr_truncate => {
                        const target_owned = if (redir.target_parts.len > 0)
                            try self.expandWordParts(redir.target_parts, depth)
                        else
                            null;
                        defer if (target_owned) |t| self.allocator.free(t);
                        const target = target_owned orelse (redir.target orelse return error.MissingRedirectTarget);
                        const idx = try self.openRedirectWrite(&output_files, target, false);
                        plan.stderr_dest = .{ .file = idx };
                    },
                    .stderr_append => {
                        const target_owned = if (redir.target_parts.len > 0)
                            try self.expandWordParts(redir.target_parts, depth)
                        else
                            null;
                        defer if (target_owned) |t| self.allocator.free(t);
                        const target = target_owned orelse (redir.target orelse return error.MissingRedirectTarget);
                        const idx = try self.openRedirectWrite(&output_files, target, true);
                        plan.stderr_dest = .{ .file = idx };
                    },
                    .both_truncate => {
                        const target_owned = if (redir.target_parts.len > 0)
                            try self.expandWordParts(redir.target_parts, depth)
                        else
                            null;
                        defer if (target_owned) |t| self.allocator.free(t);
                        const target = target_owned orelse (redir.target orelse return error.MissingRedirectTarget);
                        const idx = try self.openRedirectWrite(&output_files, target, false);
                        plan.stdout_dest = .{ .file = idx };
                        plan.stderr_dest = .{ .file = idx };
                    },
                    .both_append => {
                        const target_owned = if (redir.target_parts.len > 0)
                            try self.expandWordParts(redir.target_parts, depth)
                        else
                            null;
                        defer if (target_owned) |t| self.allocator.free(t);
                        const target = target_owned orelse (redir.target orelse return error.MissingRedirectTarget);
                        const idx = try self.openRedirectWrite(&output_files, target, true);
                        plan.stdout_dest = .{ .file = idx };
                        plan.stderr_dest = .{ .file = idx };
                    },
                    .stderr_to_stdout => {
                        plan.stderr_dest = plan.stdout_dest;
                    },
                    .stdout_to_stderr => {
                        plan.stdout_dest = plan.stderr_dest;
                    },
                }
            }

            plans[i] = plan;
        }

        // Fast path: single-stage standalone builtin (can mutate session VirtualEnv cwd, zero threads).
        if (n == 1) {
            if (stage_builtins[0]) |builtin_id| {
                return self.evalStandaloneBuiltin(
                    builtin_id,
                    pipeline.stages[0],
                    stage_argvs[0].?,
                    plans[0],
                    &input_files,
                    &output_files,
                    pipeline.negated,
                    depth,
                );
            }
        }

        // POSIX zero-thread sequential pipeline path (avoids io.concurrent / TLS issues
        // in zero-libc static libraries such as libzshell.a).
        if (comptime is_posix) {
            return self.evalPipelinePosix(
                pipeline,
                stage_builtins,
                stage_argvs,
                plans,
                &input_files,
                &output_files,
                depth,
            );
        }

        // 2. Allocate stage runtime tracking, kill group, inter-stage pipe sinks, and builtin contexts.
        const kill_entries = try self.allocator.alloc(KillEntry, n);
        defer self.allocator.free(kill_entries);

        const pipe_sink_count = if (n > 1) n - 1 else 0;
        const pipe_sinks = try self.allocator.alloc(SharedPipeSink, pipe_sink_count);
        for (pipe_sinks) |*sink| sink.* = .{};
        defer {
            for (pipe_sinks) |*sink| {
                sink.forceClose(self.io);
            }
            self.allocator.free(pipe_sinks);
        }

        const mem_pipes = try self.allocator.alloc(?*MemoryPipe, pipe_sink_count);
        for (mem_pipes) |*slot| slot.* = null;
        defer {
            for (mem_pipes) |maybe_mp| {
                if (maybe_mp) |mp| {
                    mp.forceClose(self.io);
                    self.allocator.destroy(mp);
                }
            }
            self.allocator.free(mem_pipes);
        }

        var kill_group = KillGroup{
            .entries = kill_entries,
            .mem_pipes = mem_pipes,
        };

        var spawned: std.ArrayList(SpawnedStage) = .empty;
        defer {
            var idx = spawned.items.len;
            while (idx > 0) {
                idx -= 1;
                const st = &spawned.items[idx];
                if (st.stdin_file) |f| {
                    f.close(self.io);
                    st.stdin_file = null;
                }
                if (st.stdout_file) |f| {
                    f.close(self.io);
                    st.stdout_file = null;
                }
                if (st.stderr_file) |f| {
                    f.close(self.io);
                    st.stderr_file = null;
                }
                if (!st.reaped) {
                    process_mod.killTarget(st.child_id, st.own_pgid);
                    st.child.kill(self.io);
                    st.reaped = true;
                }
            }
            spawned.deinit(self.allocator);
        }

        // Map stage_idx -> index in `spawned` (for external stages).
        const spawned_slot = try self.allocator.alloc(?usize, n);
        defer self.allocator.free(spawned_slot);
        for (spawned_slot) |*s| s.* = null;

        // Isolated cloned VirtualEnvs and outcomes for builtin pipeline stages.
        const builtin_envs = try self.allocator.alloc(?*VirtualEnv, n);
        for (builtin_envs) |*slot| slot.* = null;
        defer {
            for (builtin_envs) |maybe_ve| {
                if (maybe_ve) |ve| {
                    ve.deinit();
                    self.allocator.destroy(ve);
                }
            }
            self.allocator.free(builtin_envs);
        }

        const builtin_outcomes = try self.allocator.alloc(BuiltinStageOutcome, n);
        defer self.allocator.free(builtin_outcomes);
        for (builtin_outcomes) |*o| o.* = .{};

        const resolved_cwd: std.process.Child.Cwd = if (self.effectiveCwd()) |path|
            .{ .path = path }
        else
            .inherit;

        // 3. Spawn external stages via `std.process.spawn` and prepare isolated envs for builtin stages.
        for (pipeline.stages, 0..) |stage, i| {
            if (stage_builtins[i] != null) {
                const ve_ptr = try self.allocator.create(VirtualEnv);
                errdefer self.allocator.destroy(ve_ptr);
                ve_ptr.* = try self.buildStageEnv(stage.assignments, depth);
                builtin_envs[i] = ve_ptr;
                continue;
            }

            const plan = plans[i];

            var scoped_env: ?VirtualEnv = null;
            defer if (scoped_env) |*ve| ve.deinit();

            const env_map_ptr: ?*const std.process.Environ.Map = if (stage.assignments.len > 0) blk: {
                var ve = try self.buildStageEnv(stage.assignments, depth);
                errdefer ve.deinit();
                scoped_env = ve;
                break :blk scoped_env.?.environMap();
            } else self.session_env.environMap();

            var spawn_opts: std.process.SpawnOptions = .{
                .argv = stage_argvs[i].?,
                .cwd = resolved_cwd,
                .environ_map = env_map_ptr,
                .stdin = inputToStdIo(plan.input),
                .stdout = destToStdIo(plan.stdout_dest, true),
                .stderr = destToStdIo(plan.stderr_dest, false),
            };

            var own_pgid = false;
            if (comptime is_posix and @hasField(std.process.SpawnOptions, "pgid")) {
                spawn_opts.pgid = 0;
                own_pgid = true;
            }
            if (comptime builtin.os.tag == .windows and @hasField(std.process.SpawnOptions, "create_no_window")) {
                spawn_opts.create_no_window = true;
            }

            var child = std.process.spawn(self.io, spawn_opts) catch |err| {
                return mapExecError(process_mod.mapSpawnError(err));
            };

            const child_id = process_mod.extractChildId(&child);
            if (comptime is_posix) {
                if (!own_pgid) {
                    if (child_id) |pid| {
                        if (pid > 0) {
                            own_pgid = process_mod.trySetPgid(pid);
                        }
                    }
                }
            }

            const stdin_file = child.stdin;
            child.stdin = null;
            const stdout_file = child.stdout;
            child.stdout = null;
            const stderr_file = child.stderr;
            child.stderr = null;

            const sp_idx = spawned.items.len;
            try spawned.append(self.allocator, .{
                .stage_idx = i,
                .child = child,
                .child_id = child_id,
                .own_pgid = own_pgid,
                .stdin_file = stdin_file,
                .stdout_file = stdout_file,
                .stderr_file = stderr_file,
            });
            spawned_slot[i] = sp_idx;
            kill_group.register(self.io, child_id, own_pgid);
        }

        // 4. Wire inter-stage pipe sinks between stage `i` and stage `i + 1`.
        for (0..pipe_sink_count) |i| {
            const upstream_plan = plans[i];
            const downstream_plan = plans[i + 1];

            var writer_count: u32 = 0;
            if (upstream_plan.stdout_dest == .next_pipe) writer_count += 1;
            if (upstream_plan.stderr_dest == .next_pipe) writer_count += 1;

            if (downstream_plan.input != .prev_pipe) continue;

            if (stage_builtins[i + 1] != null) {
                // Downstream stage is a builtin: back the pipe with a bounded MemoryPipe.
                const mp = try self.allocator.create(MemoryPipe);
                mp.* = .{};
                mem_pipes[i] = mp;
                if (writer_count == 0) {
                    mp.closeWrite(self.io);
                } else {
                    pipe_sinks[i].target = .{ .mem_pipe = mp };
                    pipe_sinks[i].writers_remaining.store(writer_count, .release);
                }
            } else if (spawned_slot[i + 1]) |sp_idx| {
                // Downstream stage is an external process: wire its OS stdin pipe.
                if (spawned.items[sp_idx].stdin_file) |downstream_stdin| {
                    spawned.items[sp_idx].stdin_file = null;
                    if (writer_count == 0) {
                        downstream_stdin.close(self.io);
                    } else {
                        pipe_sinks[i].target = .{ .os_file = downstream_stdin };
                        pipe_sinks[i].writers_remaining.store(writer_count, .release);
                    }
                }
            }
        }

        // 5. Start shared pipeline timeout watchdog (if configured).
        var watchdog_state = PipelineWatchdog{
            .timeout_ms = rem_timeout_ms,
            .kill_group = &kill_group,
        };
        var watchdog_future: ?std.Io.Future(void) = null;
        defer if (watchdog_future) |*f| f.cancel(self.io);

        if (rem_timeout_ms > 0) {
            watchdog_future = self.io.concurrent(pipelineWatchdogTask, .{ self.io, &watchdog_state }) catch |err| {
                return mapExecError(process_mod.mapConcurrentError(err));
            };
        }

        // 6. Launch concurrent tasks for all builtin stages and external stage I/O pumps.
        var futures: std.ArrayList(std.Io.Future(void)) = .empty;
        defer {
            if (futures.items.len > 0) {
                kill_group.killAll(self.io);
                for (futures.items) |*f| {
                    f.cancel(self.io);
                }
            }
            futures.deinit(self.allocator);
        }

        for (0..n) |i| {
            const plan = plans[i];

            if (stage_builtins[i]) |builtin_id| {
                const redir_in: ?std.Io.File = switch (plan.input) {
                    .redir_file => |file_idx| blk: {
                        const f = input_files.items[file_idx];
                        input_files.items[file_idx] = null;
                        break :blk f;
                    },
                    else => null,
                };
                const in_mp: ?*MemoryPipe = if (plan.input == .prev_pipe and i > 0)
                    mem_pipes[i - 1]
                else
                    null;

                const stdout_sink: ?*SharedPipeSink = if (plan.stdout_dest == .next_pipe and i < pipe_sink_count and pipe_sinks[i].isActive())
                    &pipe_sinks[i]
                else
                    null;
                const stderr_sink: ?*SharedPipeSink = if (plan.stderr_dest == .next_pipe and i < pipe_sink_count and pipe_sinks[i].isActive())
                    &pipe_sinks[i]
                else
                    null;

                const stdout_out_file: ?*SharedOutputFile = switch (plan.stdout_dest) {
                    .file => |idx| output_files.items[idx],
                    else => null,
                };
                const stderr_out_file: ?*SharedOutputFile = switch (plan.stderr_dest) {
                    .file => |idx| output_files.items[idx],
                    else => null,
                };

                const f = self.io.concurrent(runBuiltinStageTask, .{BuiltinStageTaskArgs{
                    .allocator = self.allocator,
                    .io = self.io,
                    .builtin_id = builtin_id,
                    .argv = stage_argvs[i].?,
                    .env = builtin_envs[i].?,
                    .plan = plan,
                    .redir_in_file = redir_in,
                    .in_mem_pipe = in_mp,
                    .stdout_col = self.stdout_col,
                    .stderr_col = self.stderr_col,
                    .stdout_file = stdout_out_file,
                    .stderr_file = stderr_out_file,
                    .stdout_sink = stdout_sink,
                    .stderr_sink = stderr_sink,
                    .max_bytes = self.options.limits.max_output_bytes,
                    .overflow = self.options.overflow,
                    .kill_group = &kill_group,
                    .deadline = self.currentDeadline(),
                    .cancel_flag = if (rem_timeout_ms > 0) &watchdog_state.timed_out else null,
                    .outcome = &builtin_outcomes[i],
                }}) catch |err| {
                    if (redir_in) |rf| rf.close(self.io);
                    return mapExecError(process_mod.mapConcurrentError(err));
                };
                try futures.append(self.allocator, f);
                continue;
            }

            const sp_idx = spawned_slot[i].?;
            const st = &spawned.items[sp_idx];

            // Input pumps
            switch (plan.input) {
                .caller_bytes => |bytes| {
                    if (st.stdin_file) |dst| {
                        const f = self.io.concurrent(writeBytesTask, .{ self.io, dst, bytes }) catch |err| {
                            return mapExecError(process_mod.mapConcurrentError(err));
                        };
                        st.stdin_file = null;
                        try futures.append(self.allocator, f);
                    }
                },
                .redir_file => |file_idx| {
                    if (st.stdin_file) |dst| {
                        if (input_files.items[file_idx]) |src| {
                            const f = self.io.concurrent(pumpFileToPipeTask, .{ self.io, src, dst }) catch |err| {
                                return mapExecError(process_mod.mapConcurrentError(err));
                            };
                            input_files.items[file_idx] = null;
                            st.stdin_file = null;
                            try futures.append(self.allocator, f);
                        }
                    }
                },
                .prev_pipe, .ignore, .inherit => {},
            }

            // Stdout pump
            if (st.stdout_file) |src| {
                const sink_ptr: ?*SharedPipeSink = if (plan.stdout_dest == .next_pipe and i < pipe_sink_count and pipe_sinks[i].isActive())
                    &pipe_sinks[i]
                else
                    null;
                const file_ptr: ?*SharedOutputFile = switch (plan.stdout_dest) {
                    .file => |idx| output_files.items[idx],
                    else => null,
                };
                const f = self.io.concurrent(pumpStageOutputTask, .{
                    self.io,
                    self.allocator,
                    src,
                    plan.stdout_dest,
                    self.stdout_col,
                    self.stderr_col,
                    file_ptr,
                    sink_ptr,
                    self.options.limits.max_output_bytes,
                    self.options.overflow,
                    &kill_group,
                }) catch |err| {
                    return mapExecError(process_mod.mapConcurrentError(err));
                };
                st.stdout_file = null;
                try futures.append(self.allocator, f);
            }

            // Stderr pump
            if (st.stderr_file) |src| {
                const sink_ptr: ?*SharedPipeSink = if (plan.stderr_dest == .next_pipe and i < pipe_sink_count and pipe_sinks[i].isActive())
                    &pipe_sinks[i]
                else
                    null;
                const file_ptr: ?*SharedOutputFile = switch (plan.stderr_dest) {
                    .file => |idx| output_files.items[idx],
                    else => null,
                };
                const f = self.io.concurrent(pumpStageOutputTask, .{
                    self.io,
                    self.allocator,
                    src,
                    plan.stderr_dest,
                    self.stdout_col,
                    self.stderr_col,
                    file_ptr,
                    sink_ptr,
                    self.options.limits.max_output_bytes,
                    self.options.overflow,
                    &kill_group,
                }) catch |err| {
                    return mapExecError(process_mod.mapConcurrentError(err));
                };
                st.stderr_file = null;
                try futures.append(self.allocator, f);
            }
        }

        // 7. Await all concurrent tasks cleanly.
        for (futures.items) |*f| {
            f.await(self.io);
        }
        futures.clearRetainingCapacity();

        // 8. Reap all external stages and collect exit statuses across all stages.
        const statuses = try self.allocator.alloc(process_mod.TermStatus, n);
        defer self.allocator.free(statuses);

        for (0..n) |i| {
            if (stage_builtins[i] != null) {
                statuses[i] = .{
                    .exit_code = builtin_outcomes[i].exit_code,
                    .signal = null,
                };
            } else {
                const st = &spawned.items[spawned_slot[i].?];
                const term = st.child.wait(self.io) catch |err| {
                    return mapExecError(process_mod.mapWaitError(err));
                };
                st.reaped = true;
                statuses[i] = process_mod.mapTerm(term);
            }
        }

        // 9. Disarm and join watchdog immediately.
        watchdog_state.done.store(true, .release);
        if (watchdog_future) |*f| {
            f.cancel(self.io);
            watchdog_future = null;
        }

        if (watchdog_state.timed_out.load(.acquire)) {
            return error.Timeout;
        }

        if (self.stdout_col.collector.err) |pipe_err| {
            return mapExecError(process_mod.mapPipeError(pipe_err));
        }
        if (self.stderr_col.collector.err) |pipe_err| {
            return mapExecError(process_mod.mapPipeError(pipe_err));
        }
        for (output_files.items) |of| {
            if (of.err) |file_err| {
                return file_err;
            }
        }
        for (builtin_outcomes) |outcome| {
            if (outcome.err) |b_err| {
                return mapBuiltinError(b_err);
            }
        }

        // 10. Propagate pipeline exit code (rightmost non-zero with pipefail, else last stage).
        var final_status = statuses[n - 1];
        if (self.options.pipefail) {
            var idx = n;
            while (idx > 0) {
                idx -= 1;
                if (statuses[idx].exit_code != 0) {
                    final_status = statuses[idx];
                    break;
                }
            }
        }

        if (pipeline.negated) {
            final_status = .{
                .exit_code = if (final_status.exit_code == 0) 1 else 0,
                .signal = null,
            };
        }

        return final_status;
    }

    fn evalPipelinePosix(
        self: *Evaluator,
        pipeline: ast_mod.Pipeline,
        stage_builtins: []const ?builtins_mod.BuiltinId,
        stage_argvs: []const ?[]const []const u8,
        plans: []const StagePlan,
        input_files: *std.ArrayList(?std.Io.File),
        output_files: *std.ArrayList(*SharedOutputFile),
        depth: u32,
    ) EvalError!process_mod.TermStatus {
        const n = pipeline.stages.len;
        const statuses = try self.allocator.alloc(process_mod.TermStatus, n);
        defer self.allocator.free(statuses);

        var prev_pipe_buf: ?[]u8 = null;
        defer if (prev_pipe_buf) |b| self.allocator.free(b);

        const max_bytes = self.options.limits.max_output_bytes;
        const overflow = self.options.overflow;

        var i: usize = 0;
        while (i < n) {
            _ = try self.remainingTimeoutMs();

            var next_pipe_col: SharedCollector = .{};
            defer next_pipe_col.collector.list.deinit(self.allocator);

            var next_idx: usize = i + 1;

            if (stage_builtins[i]) |builtin_id| {
                const stage = pipeline.stages[i];
                const plan = plans[i];

                const redir_in: ?std.Io.File = switch (plan.input) {
                    .redir_file => |file_idx| blk: {
                        const f = input_files.items[file_idx];
                        input_files.items[file_idx] = null;
                        break :blk f;
                    },
                    else => null,
                };
                defer if (redir_in) |f| f.close(self.io);

                const deadline = self.currentDeadline();
                var reader_state = BuiltinReaderState{
                    .io = self.io,
                    .deadline = deadline,
                    .kind = switch (plan.input) {
                        .ignore => .empty,
                        .inherit => .inherit,
                        .caller_bytes => |bytes| .{ .bytes = .{ .data = bytes } },
                        .prev_pipe => .{ .bytes = .{ .data = prev_pipe_buf orelse &.{} } },
                        .redir_file => if (redir_in) |f| .{ .file = f } else .empty,
                    },
                };

                const stdout_out_file: ?*SharedOutputFile = switch (plan.stdout_dest) {
                    .file => |idx| output_files.items[idx],
                    else => null,
                };
                const stderr_out_file: ?*SharedOutputFile = switch (plan.stderr_dest) {
                    .file => |idx| output_files.items[idx],
                    else => null,
                };

                var stdout_writer = BuiltinWriterState{
                    .io = self.io,
                    .allocator = self.allocator,
                    .dest = if (plan.stdout_dest == .next_pipe) .capture_stdout else plan.stdout_dest,
                    .stdout_col = if (plan.stdout_dest == .next_pipe) &next_pipe_col else self.stdout_col,
                    .stderr_col = self.stderr_col,
                    .out_file = stdout_out_file,
                    .pipe_sink = null,
                    .max_bytes = max_bytes,
                    .overflow = overflow,
                    .kill_group = null,
                    .deadline = deadline,
                };

                var stderr_writer = BuiltinWriterState{
                    .io = self.io,
                    .allocator = self.allocator,
                    .dest = if (plan.stderr_dest == .next_pipe) .capture_stdout else plan.stderr_dest,
                    .stdout_col = if (plan.stderr_dest == .next_pipe) &next_pipe_col else self.stdout_col,
                    .stderr_col = self.stderr_col,
                    .out_file = stderr_out_file,
                    .pipe_sink = null,
                    .max_bytes = max_bytes,
                    .overflow = overflow,
                    .kill_group = null,
                    .deadline = deadline,
                };

                var stage_env = try self.buildStageEnv(stage.assignments, depth);
                defer stage_env.deinit();

                var ctx = builtins_mod.Context{
                    .allocator = self.allocator,
                    .io = self.io,
                    .env = &stage_env,
                    .allow_cwd_mutation = false,
                    .deadline = deadline,
                    .stdin = reader_state.streamReader(),
                    .stdout = stdout_writer.streamWriter(),
                    .stderr = stderr_writer.streamWriter(),
                };

                const raw_code = builtins_mod.run(builtin_id, &ctx, stage_argvs[i].?) catch |err| {
                    return mapBuiltinError(err);
                };
                statuses[i] = .{
                    .exit_code = raw_code,
                    .signal = null,
                };
            } else {
                // Find maximal contiguous segment of external stages and run all of them
                // concurrently in a single zero-thread POSIX poll() multiplexer.
                var seg_end = i + 1;
                while (seg_end < n and stage_builtins[seg_end] == null) {
                    seg_end += 1;
                }
                next_idx = seg_end;

                try self.runExternalSegmentPosix(
                    pipeline.stages[i..seg_end],
                    stage_argvs[i..seg_end],
                    plans[i..seg_end],
                    input_files,
                    output_files,
                    prev_pipe_buf,
                    &next_pipe_col,
                    statuses[i..seg_end],
                    depth,
                );
            }

            if (self.stdout_col.collector.err) |pipe_err| {
                return mapExecError(process_mod.mapPipeError(pipe_err));
            }
            if (self.stderr_col.collector.err) |pipe_err| {
                return mapExecError(process_mod.mapPipeError(pipe_err));
            }
            if (next_pipe_col.collector.err) |pipe_err| {
                return mapExecError(process_mod.mapPipeError(pipe_err));
            }
            for (output_files.items) |of| {
                if (of.err) |file_err| {
                    return file_err;
                }
            }

            if (prev_pipe_buf) |old| {
                self.allocator.free(old);
                prev_pipe_buf = null;
            }
            if (next_idx < n and plans[next_idx].input == .prev_pipe) {
                if (next_pipe_col.collector.truncated) {
                    self.stdout_col.collector.truncated = true;
                }
                if (next_pipe_col.collector.list.items.len > 0) {
                    prev_pipe_buf = try next_pipe_col.collector.list.toOwnedSlice(self.allocator);
                }
            }

            i = next_idx;
        }

        var final_status = statuses[n - 1];
        if (self.options.pipefail) {
            var idx = n;
            while (idx > 0) {
                idx -= 1;
                if (statuses[idx].exit_code != 0) {
                    final_status = statuses[idx];
                    break;
                }
            }
        }

        if (pipeline.negated) {
            final_status = .{
                .exit_code = if (final_status.exit_code == 0) 1 else 0,
                .signal = null,
            };
        }

        return final_status;
    }

    const PosixRingBuf = struct {
        buf: [32 * 1024]u8 = undefined,
        head: usize = 0,
        len: usize = 0,
        upstream_writers_open: u32 = 0,
        downstream_closed: bool = false,

        fn freeSpace(self: *const PosixRingBuf) usize {
            return self.buf.len - self.len;
        }

        fn readableSlice(self: *const PosixRingBuf) []const u8 {
            if (self.len == 0) return &.{};
            const first = @min(self.len, self.buf.len - self.head);
            return self.buf[self.head .. self.head + first];
        }

        fn consume(self: *PosixRingBuf, n: usize) void {
            const take = @min(n, self.len);
            self.head = (self.head + take) % self.buf.len;
            self.len -= take;
        }

        fn writeSlice(self: *PosixRingBuf, data: []const u8) usize {
            const to_write = @min(data.len, self.buf.len - self.len);
            if (to_write == 0) return 0;
            const tail = (self.head + self.len) % self.buf.len;
            const first = @min(to_write, self.buf.len - tail);
            @memcpy(self.buf[tail .. tail + first], data[0..first]);
            if (to_write > first) {
                @memcpy(self.buf[0 .. to_write - first], data[first..to_write]);
            }
            self.len += to_write;
            return to_write;
        }
    };

    const PosixExtStage = struct {
        child: std.process.Child,
        child_id: ?process_mod.ChildId,
        own_pgid: bool,
        reaped: bool = false,
        stdin_file: ?std.Io.File = null,
        stdout_file: ?std.Io.File = null,
        stderr_file: ?std.Io.File = null,
        stdin_bytes: []const u8 = &.{},
        stdin_owned: ?[]u8 = null,
        stdin_offset: usize = 0,
    };

    const PosixFdKind = enum { stdin, stdout, stderr };
    const PosixFdRef = struct {
        stage: usize,
        kind: PosixFdKind,
    };

    fn closeStagePipeFile(io: std.Io, slot: *?std.Io.File) void {
        if (slot.*) |f| {
            f.close(io);
            slot.* = null;
        }
    }

    fn killAndReapPosixStages(io: std.Io, stages: []PosixExtStage) void {
        for (stages) |*st| {
            closeStagePipeFile(io, &st.stdin_file);
            closeStagePipeFile(io, &st.stdout_file);
            closeStagePipeFile(io, &st.stderr_file);
            if (!st.reaped) {
                process_mod.killTarget(st.child_id, st.own_pgid);
                st.child.kill(io);
                st.reaped = true;
            }
        }
    }

    fn runExternalSegmentPosix(
        self: *Evaluator,
        seg_stages: []const ast_mod.SimpleCommand,
        seg_argvs: []const ?[]const []const u8,
        seg_plans: []const StagePlan,
        input_files: *std.ArrayList(?std.Io.File),
        output_files: *std.ArrayList(*SharedOutputFile),
        prev_pipe_buf: ?[]u8,
        next_pipe_col: *SharedCollector,
        statuses_out: []process_mod.TermStatus,
        depth: u32,
    ) EvalError!void {
        const m = seg_stages.len;
        const max_bytes = self.options.limits.max_output_bytes;
        const overflow = self.options.overflow;

        var stages: std.ArrayList(PosixExtStage) = .empty;
        try stages.ensureTotalCapacity(self.allocator, m);
        defer {
            killAndReapPosixStages(self.io, stages.items);
            for (stages.items) |*st| {
                if (st.stdin_owned) |b| self.allocator.free(b);
            }
            stages.deinit(self.allocator);
        }

        const ring_count = if (m > 1) m - 1 else 0;
        const rings = try self.allocator.alloc(PosixRingBuf, ring_count);
        defer self.allocator.free(rings);
        for (rings) |*r| r.* = .{};

        const resolved_cwd: std.process.Child.Cwd = if (self.effectiveCwd()) |path|
            .{ .path = path }
        else
            .inherit;

        // 1. Spawn all external stages in this segment concurrently with O_NONBLOCK pipes.
        for (seg_stages, 0..) |stage, j| {
            const plan = seg_plans[j];

            var scoped_env: ?VirtualEnv = null;
            defer if (scoped_env) |*ve| ve.deinit();

            const env_map_ptr: ?*const std.process.Environ.Map = if (stage.assignments.len > 0) blk: {
                var ve = try self.buildStageEnv(stage.assignments, depth);
                errdefer ve.deinit();
                scoped_env = ve;
                break :blk scoped_env.?.environMap();
            } else self.session_env.environMap();

            var spawn_opts: std.process.SpawnOptions = .{
                .argv = seg_argvs[j].?,
                .cwd = resolved_cwd,
                .environ_map = env_map_ptr,
                .stdin = inputToStdIo(plan.input),
                .stdout = destToStdIo(plan.stdout_dest, true),
                .stderr = destToStdIo(plan.stderr_dest, false),
            };

            var own_pgid = false;
            if (comptime @hasField(std.process.SpawnOptions, "pgid")) {
                spawn_opts.pgid = 0;
                own_pgid = true;
            }

            var child = std.process.spawn(self.io, spawn_opts) catch |err| {
                return mapExecError(process_mod.mapSpawnError(err));
            };

            const child_id = process_mod.extractChildId(&child);
            if (!own_pgid) {
                if (child_id) |pid| {
                    if (pid > 0) {
                        own_pgid = process_mod.trySetPgid(pid);
                    }
                }
            }

            var stdin_file = child.stdin;
            child.stdin = null;
            var stdout_file = child.stdout;
            child.stdout = null;
            var stderr_file = child.stderr;
            child.stderr = null;

            var stdin_bytes: []const u8 = &.{};
            var stdin_owned: ?[]u8 = null;

            if (j == 0 or plan.input != .prev_pipe) {
                switch (plan.input) {
                    .caller_bytes => |bytes| stdin_bytes = bytes,
                    .prev_pipe => stdin_bytes = prev_pipe_buf orelse &.{},
                    .redir_file => |file_idx| {
                        if (input_files.items[file_idx]) |f| {
                            input_files.items[file_idx] = null;
                            defer f.close(self.io);
                            stdin_owned = try self.readStdinFilePosix(f);
                            stdin_bytes = stdin_owned.?;
                        }
                    },
                    .ignore, .inherit => {},
                }
                if (stdin_file) |f| {
                    if (stdin_bytes.len == 0) {
                        f.close(self.io);
                        stdin_file = null;
                    } else {
                        process_mod.setNonBlocking(f.handle);
                    }
                }
            } else {
                // Inter-stage pipe from `j - 1` -> `j`.
                var writers: u32 = 0;
                if (seg_plans[j - 1].stdout_dest == .next_pipe) writers += 1;
                if (seg_plans[j - 1].stderr_dest == .next_pipe) writers += 1;
                rings[j - 1].upstream_writers_open = writers;
                if (stdin_file) |f| {
                    if (writers == 0) {
                        f.close(self.io);
                        stdin_file = null;
                    } else {
                        process_mod.setNonBlocking(f.handle);
                    }
                }
            }

            if (j + 1 < m and seg_plans[j + 1].input != .prev_pipe) {
                if (plan.stdout_dest == .next_pipe) closeStagePipeFile(self.io, &stdout_file);
                if (plan.stderr_dest == .next_pipe) closeStagePipeFile(self.io, &stderr_file);
            }

            if (stdout_file) |f| process_mod.setNonBlocking(f.handle);
            if (stderr_file) |f| process_mod.setNonBlocking(f.handle);

            stages.appendAssumeCapacity(.{
                .child = child,
                .child_id = child_id,
                .own_pgid = own_pgid,
                .stdin_file = stdin_file,
                .stdout_file = stdout_file,
                .stderr_file = stderr_file,
                .stdin_bytes = stdin_bytes,
                .stdin_owned = stdin_owned,
            });
        }

        // 2. Drive the entire segment in a single non-blocking poll() loop with backpressure.
        const pfds = try self.allocator.alloc(std.posix.pollfd, 3 * m);
        defer self.allocator.free(pfds);
        const fd_refs = try self.allocator.alloc(PosixFdRef, 3 * m);
        defer self.allocator.free(fd_refs);

        var timed_out = false;
        var aborted = false;

        while (true) {
            // Propagate ring-buffer EOFs and downstream early exits before building pollfd set.
            for (0..ring_count) |r_idx| {
                const ring = &rings[r_idx];
                if (seg_plans[r_idx + 1].input != .prev_pipe) continue;

                if (ring.downstream_closed) {
                    if (seg_plans[r_idx].stdout_dest == .next_pipe) {
                        closeStagePipeFile(self.io, &stages.items[r_idx].stdout_file);
                    }
                    if (seg_plans[r_idx].stderr_dest == .next_pipe) {
                        closeStagePipeFile(self.io, &stages.items[r_idx].stderr_file);
                    }
                    ring.upstream_writers_open = 0;
                    ring.len = 0;
                } else if (ring.upstream_writers_open == 0 and ring.len == 0) {
                    closeStagePipeFile(self.io, &stages.items[r_idx + 1].stdin_file);
                }
            }

            var nfds: usize = 0;
            for (0..m) |j| {
                const st = &stages.items[j];
                const plan = seg_plans[j];

                if (st.stdin_file) |f| {
                    if (j > 0 and plan.input == .prev_pipe) {
                        // Only poll POLLOUT when the ring buffer has bytes; with events=0
                        // poll() still delivers POLLERR/POLLHUP immediately on early exit.
                        const ev: i16 = if (rings[j - 1].len > 0) std.posix.POLL.OUT else 0;
                        pfds[nfds] = .{ .fd = f.handle, .events = ev, .revents = 0 };
                        fd_refs[nfds] = .{ .stage = j, .kind = .stdin };
                        nfds += 1;
                    } else if (st.stdin_offset < st.stdin_bytes.len) {
                        pfds[nfds] = .{ .fd = f.handle, .events = std.posix.POLL.OUT, .revents = 0 };
                        fd_refs[nfds] = .{ .stage = j, .kind = .stdin };
                        nfds += 1;
                    } else {
                        closeStagePipeFile(self.io, &st.stdin_file);
                    }
                }

                if (st.stdout_file) |f| {
                    const is_internal_pipe = (plan.stdout_dest == .next_pipe and j + 1 < m and seg_plans[j + 1].input == .prev_pipe);
                    if (!is_internal_pipe or rings[j].freeSpace() > 0) {
                        pfds[nfds] = .{ .fd = f.handle, .events = std.posix.POLL.IN, .revents = 0 };
                        fd_refs[nfds] = .{ .stage = j, .kind = .stdout };
                        nfds += 1;
                    }
                }

                if (st.stderr_file) |f| {
                    const is_internal_pipe = (plan.stderr_dest == .next_pipe and j + 1 < m and seg_plans[j + 1].input == .prev_pipe);
                    if (!is_internal_pipe or rings[j].freeSpace() > 0) {
                        pfds[nfds] = .{ .fd = f.handle, .events = std.posix.POLL.IN, .revents = 0 };
                        fd_refs[nfds] = .{ .stage = j, .kind = .stderr };
                        nfds += 1;
                    }
                }
            }

            if (nfds == 0) break;

            const poll_timeout = process_mod.remainingPollTimeoutMs(
                self.io,
                self.start_time,
                self.total_timeout_ms,
            ) orelse {
                timed_out = true;
                break;
            };

            const ready = std.posix.poll(pfds[0..nfds], poll_timeout) catch return error.IoError;
            if (ready == 0) {
                if (self.start_time != null) {
                    timed_out = true;
                    break;
                }
                continue;
            }

            for (0..nfds) |k| {
                const rev = pfds[k].revents;
                if (rev == 0) continue;

                const ref = fd_refs[k];
                const j = ref.stage;
                const st = &stages.items[j];
                const plan = seg_plans[j];

                switch (ref.kind) {
                    .stdin => {
                        const is_ring_in = (j > 0 and plan.input == .prev_pipe);
                        if ((rev & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) {
                            closeStagePipeFile(self.io, &st.stdin_file);
                            if (is_ring_in) {
                                rings[j - 1].downstream_closed = true;
                                rings[j - 1].len = 0;
                                if (seg_plans[j - 1].stdout_dest == .next_pipe) {
                                    closeStagePipeFile(self.io, &stages.items[j - 1].stdout_file);
                                }
                                if (seg_plans[j - 1].stderr_dest == .next_pipe) {
                                    closeStagePipeFile(self.io, &stages.items[j - 1].stderr_file);
                                }
                                rings[j - 1].upstream_writers_open = 0;
                            }
                        } else if ((rev & std.posix.POLL.OUT) != 0) {
                            if (st.stdin_file) |f| {
                                if (is_ring_in) {
                                    const ring = &rings[j - 1];
                                    while (ring.len > 0) {
                                        const slice = ring.readableSlice();
                                        switch (process_mod.writeNonBlocking(f.handle, slice)) {
                                            .wrote => |nw| ring.consume(nw),
                                            .would_block => break,
                                            .closed => {
                                                closeStagePipeFile(self.io, &st.stdin_file);
                                                ring.downstream_closed = true;
                                                ring.len = 0;
                                                if (seg_plans[j - 1].stdout_dest == .next_pipe) {
                                                    closeStagePipeFile(self.io, &stages.items[j - 1].stdout_file);
                                                }
                                                if (seg_plans[j - 1].stderr_dest == .next_pipe) {
                                                    closeStagePipeFile(self.io, &stages.items[j - 1].stderr_file);
                                                }
                                                ring.upstream_writers_open = 0;
                                                break;
                                            },
                                        }
                                    }
                                    if (ring.upstream_writers_open == 0 and ring.len == 0) {
                                        closeStagePipeFile(self.io, &st.stdin_file);
                                    }
                                } else {
                                    while (st.stdin_offset < st.stdin_bytes.len) {
                                        switch (process_mod.writeNonBlocking(f.handle, st.stdin_bytes[st.stdin_offset..])) {
                                            .wrote => |nw| {
                                                st.stdin_offset += nw;
                                                if (st.stdin_offset >= st.stdin_bytes.len) {
                                                    closeStagePipeFile(self.io, &st.stdin_file);
                                                    break;
                                                }
                                            },
                                            .would_block => break,
                                            .closed => {
                                                closeStagePipeFile(self.io, &st.stdin_file);
                                                break;
                                            },
                                        }
                                    }
                                }
                            }
                        }
                    },
                    .stdout, .stderr => {
                        const dest = if (ref.kind == .stdout) plan.stdout_dest else plan.stderr_dest;
                        const file_slot = if (ref.kind == .stdout) &st.stdout_file else &st.stderr_file;
                        const is_internal_pipe = (dest == .next_pipe and j + 1 < m and seg_plans[j + 1].input == .prev_pipe);

                        if ((rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                            const hangup_or_err = (rev & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0;
                            if (is_internal_pipe) {
                                const ring = &rings[j];
                                var buf: [8192]u8 = undefined;
                                var read_any = false;
                                while (ring.freeSpace() > 0) {
                                    const f = file_slot.* orelse break;
                                    const want = @min(buf.len, ring.freeSpace());
                                    const nr = std.posix.read(f.handle, buf[0..want]) catch |err| switch (err) {
                                        error.WouldBlock => {
                                            if (hangup_or_err and !read_any) {
                                                closeStagePipeFile(self.io, file_slot);
                                                if (ring.upstream_writers_open > 0) ring.upstream_writers_open -= 1;
                                            }
                                            break;
                                        },
                                        else => {
                                            closeStagePipeFile(self.io, file_slot);
                                            if (ring.upstream_writers_open > 0) ring.upstream_writers_open -= 1;
                                            break;
                                        },
                                    };
                                    if (nr == 0) {
                                        closeStagePipeFile(self.io, file_slot);
                                        if (ring.upstream_writers_open > 0) ring.upstream_writers_open -= 1;
                                        break;
                                    }
                                    read_any = true;
                                    _ = ring.writeSlice(buf[0..nr]);
                                }
                            } else {
                                var buf: [8192]u8 = undefined;
                                var read_any = false;
                                while (true) {
                                    const f = file_slot.* orelse break;
                                    const nr = std.posix.read(f.handle, &buf) catch |err| switch (err) {
                                        error.WouldBlock => {
                                            if (hangup_or_err and !read_any) {
                                                closeStagePipeFile(self.io, file_slot);
                                            }
                                            break;
                                        },
                                        else => {
                                            switch (dest) {
                                                .capture_stdout => self.stdout_col.setIoError(self.io),
                                                .capture_stderr => self.stderr_col.setIoError(self.io),
                                                else => {},
                                            }
                                            closeStagePipeFile(self.io, file_slot);
                                            aborted = true;
                                            break;
                                        },
                                    };
                                    if (nr == 0) {
                                        closeStagePipeFile(self.io, file_slot);
                                        break;
                                    }
                                    read_any = true;
                                    const ok = self.routeChunkPosix(
                                        buf[0..nr],
                                        dest,
                                        output_files,
                                        next_pipe_col,
                                        max_bytes,
                                        overflow,
                                    );
                                    if (!ok) {
                                        closeStagePipeFile(self.io, file_slot);
                                        aborted = true;
                                        break;
                                    }
                                }
                            }
                        } else if ((rev & std.posix.POLL.NVAL) != 0) {
                            closeStagePipeFile(self.io, file_slot);
                            if (is_internal_pipe and rings[j].upstream_writers_open > 0) {
                                rings[j].upstream_writers_open -= 1;
                            }
                        }
                    },
                }

                if (aborted) break;
            }

            if (aborted) break;
        }

        if (timed_out) {
            killAndReapPosixStages(self.io, stages.items);
            return error.Timeout;
        }

        if (aborted or
            self.stdout_col.collector.err != null or
            self.stderr_col.collector.err != null or
            next_pipe_col.collector.err != null)
        {
            killAndReapPosixStages(self.io, stages.items);
            if (self.stdout_col.collector.err) |pipe_err| {
                return mapExecError(process_mod.mapPipeError(pipe_err));
            }
            if (self.stderr_col.collector.err) |pipe_err| {
                return mapExecError(process_mod.mapPipeError(pipe_err));
            }
            if (next_pipe_col.collector.err) |pipe_err| {
                return mapExecError(process_mod.mapPipeError(pipe_err));
            }
            for (output_files.items) |of| {
                if (of.err) |file_err| return file_err;
            }
            return error.IoError;
        }

        // 3. Reap all external stages in this segment while honoring the shared deadline.
        if (self.start_time != null) {
            var remaining = m;
            var status: if (builtin.link_libc) c_int else i32 = 0;
            while (remaining > 0) {
                var reaped_any = false;
                for (stages.items, 0..) |*st, j| {
                    if (st.reaped) continue;
                    const pid = st.child_id orelse {
                        const term = st.child.wait(self.io) catch |err| {
                            return mapExecError(process_mod.mapWaitError(err));
                        };
                        st.reaped = true;
                        statuses_out[j] = process_mod.mapTerm(term);
                        remaining -= 1;
                        reaped_any = true;
                        continue;
                    };
                    const rc = std.posix.system.waitpid(pid, &status, std.posix.W.NOHANG);
                    switch (std.posix.errno(rc)) {
                        .SUCCESS => {
                            if (rc > 0) {
                                st.reaped = true;
                                st.child.id = null;
                                statuses_out[j] = process_mod.mapTerm(process_mod.statusToTermPosix(@bitCast(status)));
                                remaining -= 1;
                                reaped_any = true;
                            }
                        },
                        .INTR => reaped_any = true,
                        else => {
                            const term = st.child.wait(self.io) catch |err| {
                                return mapExecError(process_mod.mapWaitError(err));
                            };
                            st.reaped = true;
                            statuses_out[j] = process_mod.mapTerm(term);
                            remaining -= 1;
                            reaped_any = true;
                        },
                    }
                }
                if (remaining == 0) break;
                if (!reaped_any) {
                    const rem_ms = process_mod.remainingPollTimeoutMs(
                        self.io,
                        self.start_time,
                        self.total_timeout_ms,
                    ) orelse {
                        killAndReapPosixStages(self.io, stages.items);
                        return error.Timeout;
                    };
                    const step_ms: i32 = @min(rem_ms, 5);
                    _ = std.posix.poll(&.{}, step_ms) catch {};
                }
            }
        } else {
            for (stages.items, 0..) |*st, j| {
                const term = st.child.wait(self.io) catch |err| {
                    return mapExecError(process_mod.mapWaitError(err));
                };
                st.reaped = true;
                statuses_out[j] = process_mod.mapTerm(term);
            }
        }
    }

    fn routeChunkPosix(
        self: *Evaluator,
        chunk: []const u8,
        dest: StageDest,
        output_files: *std.ArrayList(*SharedOutputFile),
        next_pipe_col: *SharedCollector,
        max_bytes: usize,
        overflow: OverflowBehavior,
    ) bool {
        switch (dest) {
            .discard => return true,
            .capture_stdout => return self.stdout_col.append(self.io, self.allocator, chunk, max_bytes, overflow),
            .capture_stderr => return self.stderr_col.append(self.io, self.allocator, chunk, max_bytes, overflow),
            .inherit_stdout => {
                std.Io.File.stdout().writeStreamingAll(self.io, chunk) catch return false;
                return true;
            },
            .inherit_stderr => {
                std.Io.File.stderr().writeStreamingAll(self.io, chunk) catch return false;
                return true;
            },
            .file => |idx| return output_files.items[idx].writeChunk(self.io, chunk),
            .next_pipe => return next_pipe_col.append(self.io, self.allocator, chunk, max_bytes, overflow),
        }
    }

    fn readStdinFilePosix(self: *Evaluator, file: std.Io.File) EvalError![]u8 {
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(self.allocator);

        const cap = @max(self.options.limits.max_output_bytes, 16 * 1024 * 1024);
        var buf: [16 * 1024]u8 = undefined;
        while (true) {
            var iov = [_][]u8{&buf};
            const n = file.readStreaming(self.io, &iov) catch |err| switch (process_mod.classifyReadError(err)) {
                .eof, .canceled => break,
                .io_err => return error.IoError,
            };
            if (n == 0) break;
            if (list.items.len + n > cap) return error.OutputLimitExceeded;
            try list.appendSlice(self.allocator, buf[0..n]);
        }
        return list.toOwnedSlice(self.allocator);
    }

    fn evalStandaloneBuiltin(
        self: *Evaluator,
        builtin_id: builtins_mod.BuiltinId,
        stage: ast_mod.SimpleCommand,
        argv: []const []const u8,
        plan: StagePlan,
        input_files: *std.ArrayList(?std.Io.File),
        output_files: *std.ArrayList(*SharedOutputFile),
        negated: bool,
        depth: u32,
    ) EvalError!process_mod.TermStatus {
        const redir_in: ?std.Io.File = switch (plan.input) {
            .redir_file => |file_idx| blk: {
                const f = input_files.items[file_idx];
                input_files.items[file_idx] = null;
                break :blk f;
            },
            else => null,
        };
        defer if (redir_in) |f| f.close(self.io);

        const deadline = self.currentDeadline();

        var reader_state = BuiltinReaderState{
            .io = self.io,
            .deadline = deadline,
            .kind = switch (plan.input) {
                .ignore, .prev_pipe => .empty,
                .inherit => .inherit,
                .caller_bytes => |bytes| .{ .bytes = .{ .data = bytes } },
                .redir_file => if (redir_in) |f| .{ .file = f } else .empty,
            },
        };

        const stdout_out_file: ?*SharedOutputFile = switch (plan.stdout_dest) {
            .file => |idx| output_files.items[idx],
            else => null,
        };
        const stderr_out_file: ?*SharedOutputFile = switch (plan.stderr_dest) {
            .file => |idx| output_files.items[idx],
            else => null,
        };

        var stdout_writer = BuiltinWriterState{
            .io = self.io,
            .allocator = self.allocator,
            .dest = plan.stdout_dest,
            .stdout_col = self.stdout_col,
            .stderr_col = self.stderr_col,
            .out_file = stdout_out_file,
            .pipe_sink = null,
            .max_bytes = self.options.limits.max_output_bytes,
            .overflow = self.options.overflow,
            .kill_group = null,
            .deadline = deadline,
        };

        var stderr_writer = BuiltinWriterState{
            .io = self.io,
            .allocator = self.allocator,
            .dest = plan.stderr_dest,
            .stdout_col = self.stdout_col,
            .stderr_col = self.stderr_col,
            .out_file = stderr_out_file,
            .pipe_sink = null,
            .max_bytes = self.options.limits.max_output_bytes,
            .overflow = self.options.overflow,
            .kill_group = null,
            .deadline = deadline,
        };

        var scoped_env: ?VirtualEnv = null;
        defer if (scoped_env) |*ve| ve.deinit();

        const target_env: *VirtualEnv = if (stage.assignments.len > 0) blk: {
            scoped_env = try self.buildStageEnv(stage.assignments, depth);
            break :blk &scoped_env.?;
        } else self.session_env;

        var ctx = builtins_mod.Context{
            .allocator = self.allocator,
            .io = self.io,
            .env = target_env,
            .allow_cwd_mutation = true,
            .deadline = deadline,
            .stdin = reader_state.streamReader(),
            .stdout = stdout_writer.streamWriter(),
            .stderr = stderr_writer.streamWriter(),
        };

        const raw_code = builtins_mod.run(builtin_id, &ctx, argv) catch |err| {
            return mapBuiltinError(err);
        };

        // If `cd` ran with scoped inline assignments (`FOO=1 cd sub`), propagate cwd/PWD/OLDPWD
        // back to the session env while discarding the scoped assignment `FOO=1`.
        if (scoped_env != null and builtin_id == .cd and raw_code == 0) {
            if (scoped_env.?.getCwd()) |new_cwd| {
                self.session_env.setCwd(new_cwd) catch |err| return mapEnvError(err);
            }
            if (scoped_env.?.get("PWD")) |pwd_val| {
                self.session_env.set("PWD", pwd_val) catch |err| return mapEnvError(err);
            }
            if (scoped_env.?.get("OLDPWD")) |old_val| {
                self.session_env.set("OLDPWD", old_val) catch |err| return mapEnvError(err);
            }
        }

        if (self.stdout_col.collector.err) |pipe_err| {
            return mapExecError(process_mod.mapPipeError(pipe_err));
        }
        if (self.stderr_col.collector.err) |pipe_err| {
            return mapExecError(process_mod.mapPipeError(pipe_err));
        }
        for (output_files.items) |of| {
            if (of.err) |file_err| {
                return file_err;
            }
        }

        const exit_code: i32 = if (negated)
            (if (raw_code == 0) 1 else 0)
        else
            raw_code;

        return .{
            .exit_code = exit_code,
            .signal = null,
        };
    }

    fn buildStageEnv(self: *Evaluator, assignments: []const ast_mod.Assignment, depth: u32) EvalError!VirtualEnv {
        var ve = try self.session_env.clone(self.allocator);
        errdefer ve.deinit();

        for (assignments) |a| {
            if (a.value_parts.len > 0) {
                const expanded = try self.expandWordParts(a.value_parts, depth);
                defer self.allocator.free(expanded);
                ve.set(a.key, expanded) catch |err| {
                    return mapEnvError(err);
                };
            } else {
                ve.set(a.key, a.value) catch |err| {
                    return mapEnvError(err);
                };
            }
        }
        return ve;
    }

    fn openRedirectRead(self: *const Evaluator, target: []const u8) EvalError!std.Io.File {
        if (target.len == 0 or std.mem.indexOfScalar(u8, target, 0) != null) {
            return error.RedirectFailed;
        }
        const file = if (std.fs.path.isAbsolute(target))
            std.Io.Dir.openFileAbsolute(self.io, target, .{}) catch |err| return mapRedirectOpenError(err)
        else if (self.effectiveCwd()) |cwd_path| blk: {
            var dir = if (std.fs.path.isAbsolute(cwd_path))
                std.Io.Dir.openDirAbsolute(self.io, cwd_path, .{}) catch |err| return mapRedirectOpenError(err)
            else
                std.Io.Dir.cwd().openDir(self.io, cwd_path, .{}) catch |err| return mapRedirectOpenError(err);
            defer dir.close(self.io);
            break :blk dir.openFile(self.io, target, .{}) catch |err| return mapRedirectOpenError(err);
        } else std.Io.Dir.cwd().openFile(self.io, target, .{}) catch |err| return mapRedirectOpenError(err);

        if (comptime is_posix) {
            process_mod.setCloexec(file.handle);
        }
        return file;
    }

    fn openRedirectWrite(
        self: *const Evaluator,
        output_files: *std.ArrayList(*SharedOutputFile),
        target: []const u8,
        append: bool,
    ) EvalError!usize {
        if (target.len == 0 or std.mem.indexOfScalar(u8, target, 0) != null) {
            return error.RedirectFailed;
        }

        const file = if (std.fs.path.isAbsolute(target))
            std.Io.Dir.createFileAbsolute(self.io, target, .{ .truncate = !append }) catch |err| return mapRedirectOpenError(err)
        else if (self.effectiveCwd()) |cwd_path| blk: {
            var dir = if (std.fs.path.isAbsolute(cwd_path))
                std.Io.Dir.openDirAbsolute(self.io, cwd_path, .{}) catch |err| return mapRedirectOpenError(err)
            else
                std.Io.Dir.cwd().openDir(self.io, cwd_path, .{}) catch |err| return mapRedirectOpenError(err);
            defer dir.close(self.io);
            break :blk dir.createFile(self.io, target, .{ .truncate = !append }) catch |err| return mapRedirectOpenError(err);
        } else std.Io.Dir.cwd().createFile(self.io, target, .{ .truncate = !append }) catch |err| return mapRedirectOpenError(err);
        errdefer file.close(self.io);

        if (comptime is_posix) {
            process_mod.setCloexec(file.handle);
        }

        const start_offset: u64 = if (append)
            file.length(self.io) catch 0
        else
            0;

        const shared = try self.allocator.create(SharedOutputFile);
        errdefer self.allocator.destroy(shared);
        shared.* = .{
            .file = file,
            .offset = start_offset,
        };

        const idx = output_files.items.len;
        try output_files.append(self.allocator, shared);
        return idx;
    }
};

fn outputModeToDest(mode: OutputMode, is_stdout: bool) StageDest {
    return switch (mode) {
        .capture => if (is_stdout) .capture_stdout else .capture_stderr,
        .inherit => if (is_stdout) .inherit_stdout else .inherit_stderr,
        .ignore => .discard,
    };
}

fn inputToStdIo(input: StageInput) std.process.SpawnOptions.StdIo {
    return switch (input) {
        .ignore => .ignore,
        .inherit => .inherit,
        .caller_bytes, .redir_file, .prev_pipe => .pipe,
    };
}

fn destToStdIo(dest: StageDest, is_stdout: bool) std.process.SpawnOptions.StdIo {
    return switch (dest) {
        .discard => .ignore,
        .inherit_stdout => if (is_stdout) .inherit else .pipe,
        .inherit_stderr => if (!is_stdout) .inherit else .pipe,
        .capture_stdout, .capture_stderr, .file, .next_pipe => .pipe,
    };
}

fn pipelineWatchdogTask(io: std.Io, state: *PipelineWatchdog) void {
    const clamped_ms: i64 = @intCast(@min(state.timeout_ms, @as(u64, std.math.maxInt(i64))));
    io.sleep(.fromMilliseconds(clamped_ms), .awake) catch return;

    if (state.done.swap(true, .acq_rel) == false) {
        state.timed_out.store(true, .release);
        state.kill_group.killAll(io);
    }
}

fn writeBytesTask(io: std.Io, dst: std.Io.File, data: []const u8) void {
    defer dst.close(io);
    if (data.len == 0) return;
    dst.writeStreamingAll(io, data) catch {};
}

fn pumpFileToPipeTask(io: std.Io, src: std.Io.File, dst: std.Io.File) void {
    defer src.close(io);
    defer dst.close(io);

    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        var iov = [_][]u8{&buf};
        const n = src.readStreaming(io, &iov) catch break;
        if (n == 0) break;
        dst.writeStreamingAll(io, buf[0..n]) catch break;
    }
}

fn pumpStageOutputTask(
    io: std.Io,
    allocator: std.mem.Allocator,
    src: std.Io.File,
    dest: StageDest,
    stdout_col: *SharedCollector,
    stderr_col: *SharedCollector,
    out_file: ?*SharedOutputFile,
    pipe_sink: ?*SharedPipeSink,
    max_bytes: usize,
    overflow: OverflowBehavior,
    kill_group: *KillGroup,
) void {
    defer src.close(io);
    defer if (pipe_sink) |sink| sink.releaseWriter(io);

    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        var iov = [_][]u8{&buf};
        const n = src.readStreaming(io, &iov) catch |err| switch (process_mod.classifyReadError(err)) {
            .eof, .canceled => break,
            .io_err => {
                switch (dest) {
                    .capture_stdout => stdout_col.setIoError(io),
                    .capture_stderr => stderr_col.setIoError(io),
                    else => {},
                }
                break;
            },
        };
        if (n == 0) break;

        const chunk = buf[0..n];
        switch (dest) {
            .discard => {},
            .capture_stdout => {
                if (!stdout_col.append(io, allocator, chunk, max_bytes, overflow)) {
                    kill_group.killAll(io);
                    break;
                }
            },
            .capture_stderr => {
                if (!stderr_col.append(io, allocator, chunk, max_bytes, overflow)) {
                    kill_group.killAll(io);
                    break;
                }
            },
            .inherit_stdout => {
                std.Io.File.stdout().writeStreamingAll(io, chunk) catch break;
            },
            .inherit_stderr => {
                std.Io.File.stderr().writeStreamingAll(io, chunk) catch break;
            },
            .file => {
                if (out_file) |of| {
                    if (!of.writeChunk(io, chunk)) {
                        kill_group.killAll(io);
                        break;
                    }
                }
            },
            .next_pipe => {
                if (pipe_sink) |sink| {
                    if (!sink.writeChunk(io, chunk)) {
                        break;
                    }
                } else {
                    break;
                }
            },
        }
    }
}

fn mapParseError(err: parser_mod.ParseError) EvalError {
    return switch (err) {
        error.SyntaxError => error.SyntaxError,
        error.UnterminatedQuote => error.UnterminatedQuote,
        error.InvalidSubstitution => error.InvalidSubstitution,
        error.TrailingBackslash => error.TrailingBackslash,
        error.TrailingOperator => error.TrailingOperator,
        error.MissingRedirectTarget => error.MissingRedirectTarget,
        error.EmptyCommand => error.EmptyCommand,
        error.AstDepthExceeded => error.AstDepthExceeded,
        error.PipelineStageLimitExceeded => error.PipelineStageLimitExceeded,
        error.ArgvLimitExceeded => error.ArgvLimitExceeded,
        error.CommandLimitExceeded => error.CommandLimitExceeded,
        error.InvalidTemplateArity => error.InvalidTemplateArity,
        error.InvalidLimits => error.InvalidLimits,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn mapGlobError(err: glob_mod.ExpandArgvError) EvalError {
    return switch (err) {
        error.GlobLimitExceeded => error.GlobLimitExceeded,
        error.ArgvLimitExceeded => error.ArgvLimitExceeded,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn mapBuiltinError(err: builtins_mod.BuiltinError) EvalError {
    return switch (err) {
        error.OutputLimitExceeded => error.OutputLimitExceeded,
        error.Timeout => error.Timeout,
        error.OutOfMemory => error.OutOfMemory,
        error.IoError => error.IoError,
    };
}

fn mapExecError(err: process_mod.ExecError) EvalError {
    return switch (err) {
        error.EmptyArgv => error.EmptyArgv,
        error.ArgvLimitExceeded => error.ArgvLimitExceeded,
        error.InvalidLimits => error.InvalidLimits,
        error.CommandNotFound => error.CommandNotFound,
        error.AccessDenied => error.AccessDenied,
        error.InvalidCwd => error.InvalidCwd,
        error.Timeout => error.Timeout,
        error.OutputLimitExceeded => error.OutputLimitExceeded,
        error.ConcurrencyUnavailable => error.ConcurrencyUnavailable,
        error.OutOfMemory => error.OutOfMemory,
        error.SpawnFailed => error.SpawnFailed,
        error.IoError => error.IoError,
    };
}

fn mapEnvError(err: env_mod.EnvError) EvalError {
    return switch (err) {
        error.InvalidEnvKey, error.InvalidEnvValue => error.SyntaxError,
        error.InvalidPath => error.InvalidCwd,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn mapRedirectOpenError(err: anyerror) EvalError {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.OutOfMemory => error.OutOfMemory,
        else => error.RedirectFailed,
    };
}
