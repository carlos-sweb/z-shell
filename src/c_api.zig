//! Panic-free C-ABI v1 boundary for z-shell (`libzshell.a` / `.so` / `.dll`).
//!
//! Every exported function validates all pointers and inputs before dereferencing,
//! never panics across the FFI boundary, and cleans up all resources with
//! `defer` / `errdefer`.

const std = @import("std");
const builtin = @import("builtin");
const limits_mod = @import("limits.zig");
const env_mod = @import("env.zig");
const process_mod = @import("process.zig");
const lexer_mod = @import("lexer.zig");
const eval_mod = @import("eval.zig");

pub const ABI_VERSION: u32 = 1;
pub const VERSION_STRING: [*:0]const u8 = "0.1.1";

pub const OPT_NONE: u32 = 0;
pub const OPT_STDOUT_INHERIT: u32 = 1 << 0;
pub const OPT_STDERR_INHERIT: u32 = 1 << 1;
pub const OPT_STDOUT_IGNORE: u32 = 1 << 2;
pub const OPT_STDERR_IGNORE: u32 = 1 << 3;
pub const OPT_STDIN_INHERIT: u32 = 1 << 4;
pub const OPT_CLEAR_ENV: u32 = 1 << 5;
pub const OPT_TRUNCATE_OUTPUT: u32 = 1 << 6;
pub const OPT_PIPEFAIL: u32 = 1 << 7;

pub const RES_NONE: u32 = 0;
pub const RES_STDOUT_TRUNCATED: u32 = 1 << 0;
pub const RES_STDERR_TRUNCATED: u32 = 1 << 1;

pub const VAL_NONE: u32 = 0;
pub const VAL_RAW: u32 = 1 << 0;

pub const ZshellErr = enum(c_int) {
    ok = 0,
    invalid_arg = 1,
    not_found = 2,
    access_denied = 3,
    timeout = 4,
    syntax = 5,
    output_limit_exceeded = 6,
    oom = 7,
    io = 8,
    spawn_failed = 9,
    invalid_cwd = 10,
};

pub const ZshellEnvEntry = extern struct {
    key: ?[*:0]const u8 = null,
    value: ?[*:0]const u8 = null,
};

pub const ZshellTemplateVal = extern struct {
    data: ?[*]const u8 = null,
    len: usize = 0,
    flags: u32 = 0,
    _reserved: u32 = 0,
};

pub const ZshellOptions = extern struct {
    abi_version: u32 = 0,
    flags: u32 = 0,
    cwd: ?[*:0]const u8 = null,
    env: ?[*]const ZshellEnvEntry = null,
    env_len: usize = 0,
    stdin_data: ?[*]const u8 = null,
    stdin_len: usize = 0,
    timeout_ms: u64 = 0,
    max_output_bytes: usize = 0,
};

pub const ZshellResult = extern struct {
    exit_code: i32 = 0,
    signal: u32 = 0,
    stdout_data: ?[*]u8 = null,
    stdout_len: usize = 0,
    stderr_data: ?[*]u8 = null,
    stderr_len: usize = 0,
    flags: u32 = 0,
    _reserved: u32 = 0,
};

pub const ZshellCtx = opaque {};

const CtxImpl = struct {
    host_env: std.process.Environ,
    threaded: std.Io.Threaded,
};

fn cAllocator() std.mem.Allocator {
    return if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
}

fn initThreaded(allocator: std.mem.Allocator, host_env: std.process.Environ) std.Io.Threaded {
    if (comptime builtin.os.tag == .windows) {
        return .init(allocator, .{ .environ = host_env });
    }
    // On POSIX, all process/pipeline I/O uses zero-thread non-blocking poll(),
    // so `init_single_threaded` avoids thread pools, signal handler overrides,
    // and zero-libc TLS issues in static libraries.
    var t: std.Io.Threaded = .init_single_threaded;
    t.allocator = allocator;
    t.environ = .{ .process_environ = host_env };
    t.environ_initialized = host_env.block.isEmpty();
    return t;
}

pub export fn zshell_abi_version() callconv(.c) u32 {
    return ABI_VERSION;
}

pub export fn zshell_version_string() callconv(.c) [*:0]const u8 {
    return VERSION_STRING;
}

pub export fn zshell_err_string(err: ZshellErr) callconv(.c) [*:0]const u8 {
    return switch (err) {
        .ok => "ok",
        .invalid_arg => "invalid argument",
        .not_found => "command not found",
        .access_denied => "access denied",
        .timeout => "execution timed out",
        .syntax => "syntax error",
        .output_limit_exceeded => "output limit exceeded",
        .oom => "out of memory",
        .io => "I/O error",
        .spawn_failed => "process spawn failed",
        .invalid_cwd => "invalid working directory",
    };
}

pub export fn zshell_ctx_create() callconv(.c) ?*ZshellCtx {
    const allocator = cAllocator();
    const impl = allocator.create(CtxImpl) catch return null;
    const host_env = env_mod.hostEnviron();
    impl.* = .{
        .host_env = host_env,
        .threaded = initThreaded(allocator, host_env),
    };
    return @ptrCast(impl);
}

pub export fn zshell_ctx_destroy(ctx_ptr: ?*ZshellCtx) callconv(.c) void {
    const ctx = ctx_ptr orelse return;
    const impl: *CtxImpl = @ptrCast(@alignCast(ctx));
    impl.threaded.deinit();
    cAllocator().destroy(impl);
}

pub export fn zshell_ctx_exec_argv(
    ctx_ptr: ?*ZshellCtx,
    argv_ptr: ?[*]const ?[*:0]const u8,
    argc: usize,
    options_ptr: ?*const ZshellOptions,
    out_result_ptr: ?*ZshellResult,
) callconv(.c) ZshellErr {
    const out_result = out_result_ptr orelse return .invalid_arg;
    out_result.* = std.mem.zeroes(ZshellResult);

    const ctx = ctx_ptr orelse return .invalid_arg;
    const impl: *CtxImpl = @ptrCast(@alignCast(ctx));

    return execArgvImpl(
        cAllocator(),
        impl.threaded.io(),
        impl.host_env,
        argv_ptr,
        argc,
        options_ptr,
        out_result,
    );
}

pub export fn zshell_exec_argv(
    argv_ptr: ?[*]const ?[*:0]const u8,
    argc: usize,
    options_ptr: ?*const ZshellOptions,
    out_result_ptr: ?*ZshellResult,
) callconv(.c) ZshellErr {
    const out_result = out_result_ptr orelse return .invalid_arg;
    out_result.* = std.mem.zeroes(ZshellResult);

    const allocator = cAllocator();
    const host_env = env_mod.hostEnviron();
    var threaded = initThreaded(allocator, host_env);
    defer threaded.deinit();

    return execArgvImpl(
        allocator,
        threaded.io(),
        host_env,
        argv_ptr,
        argc,
        options_ptr,
        out_result,
    );
}

pub export fn zshell_ctx_exec_script(
    ctx_ptr: ?*ZshellCtx,
    script_ptr: ?[*]const u8,
    script_len: usize,
    options_ptr: ?*const ZshellOptions,
    out_result_ptr: ?*ZshellResult,
) callconv(.c) ZshellErr {
    const out_result = out_result_ptr orelse return .invalid_arg;
    out_result.* = std.mem.zeroes(ZshellResult);

    const ctx = ctx_ptr orelse return .invalid_arg;
    const impl: *CtxImpl = @ptrCast(@alignCast(ctx));

    return execScriptImpl(
        cAllocator(),
        impl.threaded.io(),
        impl.host_env,
        script_ptr,
        script_len,
        options_ptr,
        out_result,
    );
}

pub export fn zshell_exec_script(
    script_ptr: ?[*]const u8,
    script_len: usize,
    options_ptr: ?*const ZshellOptions,
    out_result_ptr: ?*ZshellResult,
) callconv(.c) ZshellErr {
    const out_result = out_result_ptr orelse return .invalid_arg;
    out_result.* = std.mem.zeroes(ZshellResult);

    const allocator = cAllocator();
    const host_env = env_mod.hostEnviron();
    var threaded = initThreaded(allocator, host_env);
    defer threaded.deinit();

    return execScriptImpl(
        allocator,
        threaded.io(),
        host_env,
        script_ptr,
        script_len,
        options_ptr,
        out_result,
    );
}

pub export fn zshell_ctx_exec_template(
    ctx_ptr: ?*ZshellCtx,
    parts_ptr: ?[*]const ?[*]const u8,
    part_lens_ptr: ?[*]const usize,
    parts_len: usize,
    vals_ptr: ?[*]const ZshellTemplateVal,
    vals_len: usize,
    options_ptr: ?*const ZshellOptions,
    out_result_ptr: ?*ZshellResult,
) callconv(.c) ZshellErr {
    const out_result = out_result_ptr orelse return .invalid_arg;
    out_result.* = std.mem.zeroes(ZshellResult);

    const ctx = ctx_ptr orelse return .invalid_arg;
    const impl: *CtxImpl = @ptrCast(@alignCast(ctx));

    return execTemplateImpl(
        cAllocator(),
        impl.threaded.io(),
        impl.host_env,
        parts_ptr,
        part_lens_ptr,
        parts_len,
        vals_ptr,
        vals_len,
        options_ptr,
        out_result,
    );
}

pub export fn zshell_exec_template(
    parts_ptr: ?[*]const ?[*]const u8,
    part_lens_ptr: ?[*]const usize,
    parts_len: usize,
    vals_ptr: ?[*]const ZshellTemplateVal,
    vals_len: usize,
    options_ptr: ?*const ZshellOptions,
    out_result_ptr: ?*ZshellResult,
) callconv(.c) ZshellErr {
    const out_result = out_result_ptr orelse return .invalid_arg;
    out_result.* = std.mem.zeroes(ZshellResult);

    const allocator = cAllocator();
    const host_env = env_mod.hostEnviron();
    var threaded = initThreaded(allocator, host_env);
    defer threaded.deinit();

    return execTemplateImpl(
        allocator,
        threaded.io(),
        host_env,
        parts_ptr,
        part_lens_ptr,
        parts_len,
        vals_ptr,
        vals_len,
        options_ptr,
        out_result,
    );
}

pub export fn zshell_result_free(result_ptr: ?*ZshellResult) callconv(.c) void {
    const result = result_ptr orelse return;
    const allocator = cAllocator();

    if (result.stdout_data) |ptr| {
        allocator.free(ptr[0 .. result.stdout_len + 1]);
    }
    if (result.stderr_data) |ptr| {
        allocator.free(ptr[0 .. result.stderr_len + 1]);
    }
    result.* = std.mem.zeroes(ZshellResult);
}

const ParsedOptions = struct {
    cwd: ?[]const u8,
    virtual_env: ?env_mod.VirtualEnv,
    stdin: ?[]const u8,
    stdin_mode: process_mod.StdinMode,
    stdout_mode: process_mod.OutputMode,
    stderr_mode: process_mod.OutputMode,
    timeout_ms: u64,
    limits: limits_mod.Limits,
    overflow: limits_mod.OverflowBehavior,
    pipefail: bool,

    fn deinit(self: *ParsedOptions) void {
        if (self.virtual_env) |*ve| {
            ve.deinit();
            self.virtual_env = null;
        }
    }
};

fn parseCommonOptions(
    allocator: std.mem.Allocator,
    host_env: std.process.Environ,
    options_ptr: ?*const ZshellOptions,
    always_materialize_env: bool,
) union(enum) { ok: ParsedOptions, err: ZshellErr } {
    const opts: ZshellOptions = if (options_ptr) |p| p.* else .{};
    if (opts.abi_version != 0 and opts.abi_version != ABI_VERSION) {
        return .{ .err = .invalid_arg };
    }

    // Reject conflicting stdio flags.
    if ((opts.flags & OPT_STDOUT_INHERIT) != 0 and (opts.flags & OPT_STDOUT_IGNORE) != 0) {
        return .{ .err = .invalid_arg };
    }
    if ((opts.flags & OPT_STDERR_INHERIT) != 0 and (opts.flags & OPT_STDERR_IGNORE) != 0) {
        return .{ .err = .invalid_arg };
    }
    if ((opts.flags & OPT_STDIN_INHERIT) != 0 and (opts.stdin_data != null or opts.stdin_len > 0)) {
        return .{ .err = .invalid_arg };
    }
    if (opts.env_len > 0 and opts.env == null) {
        return .{ .err = .invalid_arg };
    }
    if (opts.stdin_len > 0 and opts.stdin_data == null) {
        return .{ .err = .invalid_arg };
    }

    const cwd_slice: ?[]const u8 = if (opts.cwd) |c_cwd| blk: {
        const s = std.mem.span(c_cwd);
        if (s.len == 0) return .{ .err = .invalid_cwd };
        break :blk s;
    } else null;

    const clear_env = (opts.flags & OPT_CLEAR_ENV) != 0;
    var virtual_env: ?env_mod.VirtualEnv = null;
    errdefer if (virtual_env) |*ve| ve.deinit();

    if (clear_env or opts.env_len > 0 or always_materialize_env) {
        virtual_env = if (clear_env)
            env_mod.VirtualEnv.initEmpty(allocator)
        else
            env_mod.VirtualEnv.initFromEnviron(allocator, host_env) catch return .{ .err = .oom };

        if (opts.env_len > 0) {
            const entries = opts.env.?;
            for (0..opts.env_len) |i| {
                const c_key = entries[i].key orelse {
                    if (virtual_env) |*ve| ve.deinit();
                    return .{ .err = .invalid_arg };
                };
                const key = std.mem.span(c_key);
                if (entries[i].value) |c_val| {
                    virtual_env.?.set(key, std.mem.span(c_val)) catch |err| {
                        if (virtual_env) |*ve| ve.deinit();
                        return .{ .err = mapEnvError(err) };
                    };
                } else {
                    if (key.len == 0 or std.mem.indexOfScalar(u8, key, '=') != null) {
                        if (virtual_env) |*ve| ve.deinit();
                        return .{ .err = .invalid_arg };
                    }
                    virtual_env.?.unset(key);
                }
            }
        }
    }

    const stdin_slice: ?[]const u8 = if (opts.stdin_data) |ptr|
        ptr[0..opts.stdin_len]
    else
        null;

    var exec_limits = limits_mod.Limits.default;
    if (opts.max_output_bytes > 0) {
        exec_limits.max_output_bytes = opts.max_output_bytes;
    }

    const stdout_mode: process_mod.OutputMode = if ((opts.flags & OPT_STDOUT_INHERIT) != 0)
        .inherit
    else if ((opts.flags & OPT_STDOUT_IGNORE) != 0)
        .ignore
    else
        .capture;

    const stderr_mode: process_mod.OutputMode = if ((opts.flags & OPT_STDERR_INHERIT) != 0)
        .inherit
    else if ((opts.flags & OPT_STDERR_IGNORE) != 0)
        .ignore
    else
        .capture;

    const stdin_mode: process_mod.StdinMode = if ((opts.flags & OPT_STDIN_INHERIT) != 0)
        .inherit
    else
        .ignore;

    const overflow: limits_mod.OverflowBehavior = if ((opts.flags & OPT_TRUNCATE_OUTPUT) != 0)
        .truncate
    else
        .err;

    return .{
        .ok = .{
            .cwd = cwd_slice,
            .virtual_env = virtual_env,
            .stdin = stdin_slice,
            .stdin_mode = stdin_mode,
            .stdout_mode = stdout_mode,
            .stderr_mode = stderr_mode,
            .timeout_ms = opts.timeout_ms,
            .limits = exec_limits,
            .overflow = overflow,
            .pipefail = (opts.flags & OPT_PIPEFAIL) != 0,
        },
    };
}

fn populateOutResult(
    allocator: std.mem.Allocator,
    res: *const process_mod.ExecResult,
    out_result: *ZshellResult,
) ZshellErr {
    const out_stdout = allocCBuffer(allocator, res.stdout) catch return .oom;
    errdefer if (out_stdout) |buf| allocator.free(buf[0 .. res.stdout.len + 1]);

    const out_stderr = allocCBuffer(allocator, res.stderr) catch return .oom;

    var res_flags: u32 = RES_NONE;
    if (res.stdout_truncated) res_flags |= RES_STDOUT_TRUNCATED;
    if (res.stderr_truncated) res_flags |= RES_STDERR_TRUNCATED;

    out_result.* = .{
        .exit_code = res.exit_code,
        .signal = res.signal orelse 0,
        .stdout_data = out_stdout,
        .stdout_len = res.stdout.len,
        .stderr_data = out_stderr,
        .stderr_len = res.stderr.len,
        .flags = res_flags,
        ._reserved = 0,
    };
    return .ok;
}

fn execArgvImpl(
    allocator: std.mem.Allocator,
    io: std.Io,
    host_env: std.process.Environ,
    argv_ptr: ?[*]const ?[*:0]const u8,
    argc: usize,
    options_ptr: ?*const ZshellOptions,
    out_result: *ZshellResult,
) ZshellErr {
    const raw_argv = argv_ptr orelse return .invalid_arg;
    if (argc == 0 or argc > limits_mod.Limits.default.max_argv_count) {
        return .invalid_arg;
    }

    const need_proc_env = comptime (builtin.os.tag == .linux and !builtin.link_libc);
    var parsed_opts = switch (parseCommonOptions(allocator, host_env, options_ptr, need_proc_env)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    defer parsed_opts.deinit();

    const argv_slices = allocator.alloc([]const u8, argc) catch return .oom;
    defer allocator.free(argv_slices);

    for (0..argc) |i| {
        const c_arg = raw_argv[i] orelse return .invalid_arg;
        argv_slices[i] = std.mem.span(c_arg);
    }
    if (argv_slices[0].len == 0) {
        return .invalid_arg;
    }

    var res = process_mod.exec(allocator, io, .{
        .argv = argv_slices,
        .cwd = parsed_opts.cwd,
        .env = if (parsed_opts.virtual_env) |*ve| ve else null,
        .stdin = parsed_opts.stdin,
        .stdin_mode = parsed_opts.stdin_mode,
        .stdout_mode = parsed_opts.stdout_mode,
        .stderr_mode = parsed_opts.stderr_mode,
        .timeout_ms = parsed_opts.timeout_ms,
        .limits = parsed_opts.limits,
        .overflow = parsed_opts.overflow,
    }) catch |err| {
        return mapExecError(err);
    };
    defer res.deinit(allocator);

    return populateOutResult(allocator, &res, out_result);
}

fn execScriptImpl(
    allocator: std.mem.Allocator,
    io: std.Io,
    host_env: std.process.Environ,
    script_ptr: ?[*]const u8,
    script_len: usize,
    options_ptr: ?*const ZshellOptions,
    out_result: *ZshellResult,
) ZshellErr {
    const raw_script = script_ptr orelse return .invalid_arg;
    const script = raw_script[0..script_len];

    var parsed_opts = switch (parseCommonOptions(allocator, host_env, options_ptr, true)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    defer parsed_opts.deinit();

    var res = eval_mod.execScript(allocator, io, script, .{
        .cwd = parsed_opts.cwd,
        .env = if (parsed_opts.virtual_env) |*ve| ve else null,
        .stdin = parsed_opts.stdin,
        .stdin_mode = parsed_opts.stdin_mode,
        .stdout_mode = parsed_opts.stdout_mode,
        .stderr_mode = parsed_opts.stderr_mode,
        .timeout_ms = parsed_opts.timeout_ms,
        .limits = parsed_opts.limits,
        .overflow = parsed_opts.overflow,
        .pipefail = parsed_opts.pipefail,
    }) catch |err| {
        return mapEvalError(err);
    };
    defer res.deinit(allocator);

    return populateOutResult(allocator, &res, out_result);
}

fn execTemplateImpl(
    allocator: std.mem.Allocator,
    io: std.Io,
    host_env: std.process.Environ,
    parts_ptr: ?[*]const ?[*]const u8,
    part_lens_ptr: ?[*]const usize,
    parts_len: usize,
    vals_ptr: ?[*]const ZshellTemplateVal,
    vals_len: usize,
    options_ptr: ?*const ZshellOptions,
    out_result: *ZshellResult,
) ZshellErr {
    if (parts_len > 0 and (parts_ptr == null or part_lens_ptr == null)) {
        return .invalid_arg;
    }
    if (vals_len > 0 and vals_ptr == null) {
        return .invalid_arg;
    }
    if (vals_len > parts_len) {
        return .invalid_arg;
    }
    if (parts_len > 0 and parts_len > vals_len + 1) {
        return .invalid_arg;
    }

    var parsed_opts = switch (parseCommonOptions(allocator, host_env, options_ptr, true)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    defer parsed_opts.deinit();

    const part_slices = allocator.alloc([]const u8, parts_len) catch return .oom;
    defer allocator.free(part_slices);

    if (parts_len > 0) {
        const raw_parts = parts_ptr.?;
        const raw_lens = part_lens_ptr.?;
        for (0..parts_len) |i| {
            const len = raw_lens[i];
            if (len == 0) {
                part_slices[i] = "";
            } else {
                const p = raw_parts[i] orelse return .invalid_arg;
                part_slices[i] = p[0..len];
            }
        }
    }

    const val_slices = allocator.alloc(lexer_mod.TemplateValue, vals_len) catch return .oom;
    defer allocator.free(val_slices);

    if (vals_len > 0) {
        const raw_vals = vals_ptr.?;
        for (0..vals_len) |i| {
            const v = raw_vals[i];
            if ((v.flags & ~VAL_RAW) != 0) {
                return .invalid_arg;
            }
            const data: []const u8 = if (v.len == 0)
                ""
            else blk: {
                const d = v.data orelse return .invalid_arg;
                break :blk d[0..v.len];
            };
            val_slices[i] = .{
                .data = data,
                .is_raw = (v.flags & VAL_RAW) != 0,
            };
        }
    }

    var res = eval_mod.execTemplate(allocator, io, part_slices, val_slices, .{
        .cwd = parsed_opts.cwd,
        .env = if (parsed_opts.virtual_env) |*ve| ve else null,
        .stdin = parsed_opts.stdin,
        .stdin_mode = parsed_opts.stdin_mode,
        .stdout_mode = parsed_opts.stdout_mode,
        .stderr_mode = parsed_opts.stderr_mode,
        .timeout_ms = parsed_opts.timeout_ms,
        .limits = parsed_opts.limits,
        .overflow = parsed_opts.overflow,
        .pipefail = parsed_opts.pipefail,
    }) catch |err| {
        return mapEvalError(err);
    };
    defer res.deinit(allocator);

    return populateOutResult(allocator, &res, out_result);
}

fn allocCBuffer(allocator: std.mem.Allocator, data: []const u8) error{OutOfMemory}!?[*]u8 {
    if (data.len == 0) return null;
    const buf = try allocator.alloc(u8, data.len + 1);
    @memcpy(buf[0..data.len], data);
    buf[data.len] = 0;
    return buf.ptr;
}

fn mapEnvError(err: env_mod.EnvError) ZshellErr {
    return switch (err) {
        error.InvalidEnvKey, error.InvalidEnvValue => .invalid_arg,
        error.InvalidPath => .invalid_cwd,
        error.OutOfMemory => .oom,
    };
}

fn mapExecError(err: process_mod.ExecError) ZshellErr {
    return switch (err) {
        error.EmptyArgv, error.ArgvLimitExceeded, error.InvalidLimits => .invalid_arg,
        error.CommandNotFound => .not_found,
        error.AccessDenied => .access_denied,
        error.InvalidCwd => .invalid_cwd,
        error.Timeout => .timeout,
        error.OutputLimitExceeded => .output_limit_exceeded,
        error.OutOfMemory => .oom,
        error.SpawnFailed => .spawn_failed,
        error.IoError, error.ConcurrencyUnavailable => .io,
    };
}

fn mapEvalError(err: eval_mod.EvalError) ZshellErr {
    return switch (err) {
        error.SyntaxError,
        error.UnterminatedQuote,
        error.InvalidSubstitution,
        error.TrailingBackslash,
        error.TrailingOperator,
        error.MissingRedirectTarget,
        error.EmptyCommand,
        error.AstDepthExceeded,
        error.PipelineStageLimitExceeded,
        error.CommandLimitExceeded,
        => .syntax,
        error.InvalidTemplateArity,
        error.GlobLimitExceeded,
        error.EmptyArgv,
        error.ArgvLimitExceeded,
        error.InvalidLimits,
        => .invalid_arg,
        error.CommandNotFound => .not_found,
        error.AccessDenied => .access_denied,
        error.InvalidCwd => .invalid_cwd,
        error.Timeout => .timeout,
        error.OutputLimitExceeded => .output_limit_exceeded,
        error.OutOfMemory => .oom,
        error.SpawnFailed => .spawn_failed,
        error.IoError, error.ConcurrencyUnavailable, error.RedirectFailed => .io,
    };
}
