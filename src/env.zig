const std = @import("std");
const builtin = @import("builtin");

/// A single environment override entry.
/// A `null` value unsets the variable; a non-null slice sets or replaces it.
pub const Entry = struct {
    key: []const u8,
    value: ?[]const u8,
};

pub const EnvError = error{
    InvalidEnvKey,
    InvalidEnvValue,
    InvalidPath,
    OutOfMemory,
};

/// Isolated virtual working directory and environment variable map.
///
/// Mutating a `VirtualEnv` never calls `chdir`, `setenv`, or `unsetenv` on the
/// host process, making concurrent command execution safe.
pub const VirtualEnv = struct {
    allocator: std.mem.Allocator,
    cwd: ?[]u8 = null,
    vars: std.process.Environ.Map,

    /// Creates an empty isolated environment with no variables and inherited cwd.
    pub fn initEmpty(allocator: std.mem.Allocator) VirtualEnv {
        return .{
            .allocator = allocator,
            .cwd = null,
            .vars = std.process.Environ.Map.init(allocator),
        };
    }

    /// Creates an isolated environment populated from a `std.process.Environ` block.
    /// On Linux zero-libc builds where `std.c.environ` is unavailable, falls back to
    /// reading `/proc/self/environ` so host `PATH` and env vars are still inherited.
    pub fn initFromEnviron(allocator: std.mem.Allocator, environ: std.process.Environ) !VirtualEnv {
        var vars = try environ.createMap(allocator);
        errdefer vars.deinit();
        if (comptime builtin.os.tag == .linux and !builtin.link_libc) {
            if (vars.count() == 0) {
                populateFromProcSelfEnviron(allocator, &vars);
            }
        }
        return .{
            .allocator = allocator,
            .cwd = null,
            .vars = vars,
        };
    }

    /// Creates an isolated environment by cloning an existing `std.process.Environ.Map`.
    pub fn initFromMap(allocator: std.mem.Allocator, source: *const std.process.Environ.Map) !VirtualEnv {
        const vars = try source.clone(allocator);
        return .{
            .allocator = allocator,
            .cwd = null,
            .vars = vars,
        };
    }

    /// Releases all memory owned by this `VirtualEnv`.
    pub fn deinit(self: *VirtualEnv) void {
        if (self.cwd) |path| {
            self.allocator.free(path);
            self.cwd = null;
        }
        self.vars.deinit();
    }

    /// Deep-clones the virtual working directory and environment variables.
    pub fn clone(self: *const VirtualEnv, allocator: std.mem.Allocator) !VirtualEnv {
        var vars = try self.vars.clone(allocator);
        errdefer vars.deinit();

        const cwd_copy: ?[]u8 = if (self.cwd) |path|
            try allocator.dupe(u8, path)
        else
            null;

        return .{
            .allocator = allocator,
            .cwd = cwd_copy,
            .vars = vars,
        };
    }

    /// Sets or replaces an environment variable in the virtual map.
    pub fn set(self: *VirtualEnv, key: []const u8, value: []const u8) EnvError!void {
        try validateKey(key);
        try validateValue(value);
        try self.vars.put(key, value);
    }

    /// Removes an environment variable from the virtual map if present.
    pub fn unset(self: *VirtualEnv, key: []const u8) void {
        _ = self.vars.swapRemove(key);
    }

    /// Retrieves an environment variable value from the virtual map.
    pub fn get(self: *const VirtualEnv, key: []const u8) ?[]const u8 {
        return self.vars.get(key);
    }

    /// Returns the number of variables currently stored.
    pub fn count(self: *const VirtualEnv) usize {
        return self.vars.count();
    }

    /// Applies a slice of overrides in order (non-null sets, null unsets).
    pub fn applyOverrides(self: *VirtualEnv, overrides: []const Entry) EnvError!void {
        for (overrides) |entry| {
            if (entry.value) |val| {
                try self.set(entry.key, val);
            } else {
                try validateKey(entry.key);
                self.unset(entry.key);
            }
        }
    }

    /// Updates the virtual working directory without mutating the host process cwd.
    ///
    /// If `new_cwd` is relative and this `VirtualEnv` already has a virtual cwd,
    /// `new_cwd` is resolved against the existing virtual cwd.
    pub fn setCwd(self: *VirtualEnv, new_cwd: []const u8) EnvError!void {
        if (new_cwd.len == 0 or std.mem.indexOfScalar(u8, new_cwd, 0) != null) {
            return error.InvalidPath;
        }

        const next_path: []u8 = if (std.fs.path.isAbsolute(new_cwd))
            try std.fs.path.resolve(self.allocator, &.{new_cwd})
        else if (self.cwd) |current|
            try std.fs.path.resolve(self.allocator, &.{ current, new_cwd })
        else
            try self.allocator.dupe(u8, new_cwd);

        if (self.cwd) |old| {
            self.allocator.free(old);
        }
        self.cwd = next_path;
    }

    /// Clears the virtual working directory so commands inherit the host cwd.
    pub fn clearCwd(self: *VirtualEnv) void {
        if (self.cwd) |old| {
            self.allocator.free(old);
            self.cwd = null;
        }
    }

    /// Returns the currently configured virtual cwd, or `null` if inheriting host cwd.
    pub fn getCwd(self: *const VirtualEnv) ?[]const u8 {
        return self.cwd;
    }

    /// Resolves the effective absolute working directory path for this virtual state.
    /// Caller owns the returned slice and must free it with `allocator`.
    pub fn resolveCwd(self: *const VirtualEnv, io: std.Io, allocator: std.mem.Allocator) ![]u8 {
        if (self.cwd) |virtual_cwd| {
            if (std.fs.path.isAbsolute(virtual_cwd)) {
                return std.fs.path.resolve(allocator, &.{virtual_cwd});
            }
            const host_cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
            defer allocator.free(host_cwd);
            return std.fs.path.resolve(allocator, &.{ host_cwd, virtual_cwd });
        }
        return std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    }

    /// Converts the virtual cwd into `std.process.Child.Cwd` for `std.process.spawn`.
    pub fn childCwd(self: *const VirtualEnv) std.process.Child.Cwd {
        if (self.cwd) |path| {
            return .{ .path = path };
        }
        return .inherit;
    }

    /// Returns a read-only pointer to the underlying `std.process.Environ.Map`.
    pub fn environMap(self: *const VirtualEnv) *const std.process.Environ.Map {
        return &self.vars;
    }
};

/// Returns the host process `std.process.Environ` when accessible (e.g. libc C-ABI builds).
/// On non-libc POSIX builds or Windows, returns `.empty` (Windows child processes
/// inherit the host environment automatically when `environ_map` is `null`, and
/// `Environ.createMap` reads the native Win32 environment block).
pub fn hostEnviron() std.process.Environ {
    if (builtin.os.tag == .windows) {
        return .empty;
    }
    if (builtin.link_libc) {
        return .{
            .block = .{
                .slice = std.mem.sliceTo(std.c.environ, null),
            },
        };
    }
    return .empty;
}

fn validateKey(key: []const u8) EnvError!void {
    if (key.len == 0) return error.InvalidEnvKey;
    if (std.mem.indexOfScalar(u8, key, '=') != null) return error.InvalidEnvKey;
    if (std.mem.indexOfScalar(u8, key, 0) != null) return error.InvalidEnvKey;
}

fn validateValue(value: []const u8) EnvError!void {
    if (std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidEnvValue;
}

fn populateFromProcSelfEnviron(allocator: std.mem.Allocator, vars: *std.process.Environ.Map) void {
    const fd = std.posix.openat(
        std.posix.AT.FDCWD,
        "/proc/self/environ",
        .{ .ACCMODE = .RDONLY, .CLOEXEC = true },
        0,
    ) catch return;
    defer _ = std.posix.system.close(fd);

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);

    // Strict 1 MiB cap to prevent OOM from oversized environment blocks.
    const max_environ_bytes: usize = 1 * 1024 * 1024;
    var chunk: [4096]u8 = undefined;
    while (raw.items.len < max_environ_bytes) {
        const n = std.posix.read(fd, &chunk) catch break;
        if (n == 0) break;
        const take = @min(n, max_environ_bytes - raw.items.len);
        raw.appendSlice(allocator, chunk[0..take]) catch return;
    }

    var it = std.mem.splitScalar(u8, raw.items, 0);
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (eq == 0) continue;
        vars.put(entry[0..eq], entry[eq + 1 ..]) catch return;
    }
}

test "VirtualEnv set, get, unset, clone, and cwd resolution" {
    const allocator = std.testing.allocator;

    var env = VirtualEnv.initEmpty(allocator);
    defer env.deinit();

    try env.set("ZSHELL_KEY", "hello");
    try std.testing.expectEqualStrings("hello", env.get("ZSHELL_KEY").?);
    try std.testing.expectError(error.InvalidEnvKey, env.set("BAD=KEY", "v"));
    try std.testing.expectError(error.InvalidEnvKey, env.set("", "v"));

    try env.applyOverrides(&.{
        .{ .key = "A", .value = "1" },
        .{ .key = "B", .value = "2" },
        .{ .key = "ZSHELL_KEY", .value = null },
    });
    try std.testing.expect(env.get("ZSHELL_KEY") == null);
    try std.testing.expectEqualStrings("1", env.get("A").?);
    try std.testing.expectEqualStrings("2", env.get("B").?);

    const root_dir = if (builtin.os.tag == .windows) "C:\\tmp\\zshell" else "/tmp/zshell";
    try env.setCwd(root_dir);
    try env.setCwd("sub/../child");

    const expected_cwd = if (builtin.os.tag == .windows) "C:\\tmp\\zshell\\child" else "/tmp/zshell/child";
    try std.testing.expectEqualStrings(expected_cwd, env.getCwd().?);

    var cloned = try env.clone(allocator);
    defer cloned.deinit();

    try cloned.set("A", "mutated");
    try std.testing.expectEqualStrings("1", env.get("A").?);
    try std.testing.expectEqualStrings("mutated", cloned.get("A").?);
}
