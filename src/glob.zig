//! Pure-Zig cross-platform globbing and brace expansion engine for z-shell.
//!
//! Supported syntax (only applied to unquoted words / `is_raw = true` template syntax):
//! - `*`      : matches any sequence of characters within a single path segment
//! - `**`     : matches zero or more directory levels recursively
//! - `?`      : matches any single character within a single path segment
//! - `{a,b,c}`: brace expansion (supports multiple and nested brace groups)
//!
//! Security & determinism:
//! - Enforces `limits.max_glob_matches` across brace expansion and filesystem walking.
//! - Resolves relative patterns strictly against the effective virtual cwd.
//! - Sorts wildcard matches deterministically in lexicographical byte order.
//! - Falls back to the literal pattern when a wildcard branch matches zero entries.

const std = @import("std");
const limits_mod = @import("limits.zig");

pub const Limits = limits_mod.Limits;

pub const GlobError = error{
    GlobLimitExceeded,
    OutOfMemory,
};

pub const ExpandArgvError = GlobError || error{
    ArgvLimitExceeded,
};

/// Returns `true` if `word` contains `*`, `?`, or a valid brace group `{a,b}`.
pub fn hasGlobSyntax(word: []const u8) bool {
    if (hasWildcard(word)) return true;
    return findTopLevelBrace(word) != null;
}

/// Returns `true` if `pattern` contains `*` or `?`.
pub fn hasWildcard(pattern: []const u8) bool {
    return std.mem.indexOfAny(u8, pattern, "*?") != null;
}

/// Matches a single path segment `name` against `pattern` supporting `*` and `?`.
/// Iterative O(N*M) worst-case with zero recursion stack growth.
pub fn matchSegment(pattern: []const u8, name: []const u8) bool {
    var pi: usize = 0;
    var ni: usize = 0;
    var star_pi: ?usize = null;
    var star_ni: usize = 0;

    while (ni < name.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == name[ni])) {
            pi += 1;
            ni += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            star_ni = ni;
            pi += 1;
        } else if (star_pi) |sp| {
            star_ni += 1;
            ni = star_ni;
            pi = sp + 1;
        } else {
            return false;
        }
    }

    while (pi < pattern.len and pattern[pi] == '*') {
        pi += 1;
    }
    return pi == pattern.len;
}

/// Frees a slice of heap-allocated strings returned by `expandBraces`, `expandPattern`, or `expandArgv`.
pub fn freeSliceList(allocator: std.mem.Allocator, list: [][]u8) void {
    for (list) |item| {
        allocator.free(item);
    }
    allocator.free(list);
}

/// Expands brace expressions `{a,b,c}` (including nested and sequential groups).
/// Enforces `max_expansions` to prevent exponential brace-bomb DoS.
pub fn expandBraces(
    allocator: std.mem.Allocator,
    pattern: []const u8,
    max_expansions: usize,
) GlobError![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }

    try expandBracesRecursive(allocator, pattern, max_expansions, &out);
    return try out.toOwnedSlice(allocator);
}

/// Expands a single unquoted word (brace expansion + filesystem globbing).
/// Relative patterns resolve against `base_cwd` (or host cwd if `base_cwd == null`).
/// Wildcard branches matching zero files fall back to the literal branch string.
pub fn expandPattern(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_cwd: ?[]const u8,
    pattern: []const u8,
    max_matches: usize,
) GlobError![][]u8 {
    const branches = try expandBraces(allocator, pattern, max_matches);
    defer freeSliceList(allocator, branches);

    var final_results: std.ArrayList([]u8) = .empty;
    errdefer {
        for (final_results.items) |s| allocator.free(s);
        final_results.deinit(allocator);
    }

    for (branches) |branch| {
        if (!hasWildcard(branch)) {
            if (final_results.items.len >= max_matches) {
                return error.GlobLimitExceeded;
            }
            const copy = try allocator.dupe(u8, branch);
            errdefer allocator.free(copy);
            try final_results.append(allocator, copy);
            continue;
        }

        const remaining_budget = if (max_matches > final_results.items.len)
            max_matches - final_results.items.len
        else
            return error.GlobLimitExceeded;

        var branch_matches: std.ArrayList([]u8) = .empty;
        errdefer {
            for (branch_matches.items) |s| allocator.free(s);
            branch_matches.deinit(allocator);
        }

        try globFilesystem(allocator, io, base_cwd, branch, remaining_budget, &branch_matches);

        if (branch_matches.items.len == 0) {
            // POSIX/Bun default: unmatched wildcard falls back to literal pattern
            if (final_results.items.len >= max_matches) {
                return error.GlobLimitExceeded;
            }
            const copy = try allocator.dupe(u8, branch);
            errdefer allocator.free(copy);
            try final_results.append(allocator, copy);
        } else {
            // Sort deterministically and deduplicate
            std.mem.sort([]u8, branch_matches.items, {}, sliceLessThan);
            var prev: ?[]const u8 = null;
            for (branch_matches.items) |m| {
                if (prev) |p| {
                    if (std.mem.eql(u8, p, m)) {
                        allocator.free(m);
                        continue;
                    }
                }
                prev = m;
                try final_results.append(allocator, m);
            }
            // Ownership transferred (or freed if duplicate); only free backing array
            branch_matches.deinit(allocator);
        }
    }

    return try final_results.toOwnedSlice(allocator);
}

/// Expands all unquoted glob/brace-eligible arguments in `argv`.
/// Words where `argv_quoted[i] == true` are NEVER expanded and pass through verbatim.
pub fn expandArgv(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_cwd: ?[]const u8,
    argv: []const []const u8,
    argv_quoted: []const bool,
    limits: Limits,
) ExpandArgvError![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }

    for (argv, 0..) |word, i| {
        const is_quoted = if (i < argv_quoted.len) argv_quoted[i] else false;
        if (is_quoted or !hasGlobSyntax(word)) {
            if (out.items.len >= limits.max_argv_count) {
                return error.ArgvLimitExceeded;
            }
            const copy = try allocator.dupe(u8, word);
            errdefer allocator.free(copy);
            try out.append(allocator, copy);
            continue;
        }

        const expanded = try expandPattern(allocator, io, base_cwd, word, limits.max_glob_matches);
        defer allocator.free(expanded);

        if (out.items.len + expanded.len > limits.max_argv_count) {
            for (expanded) |item| allocator.free(item);
            return error.ArgvLimitExceeded;
        }

        var moved: usize = 0;
        errdefer {
            for (expanded[moved..]) |item| allocator.free(item);
        }
        for (expanded) |item| {
            try out.append(allocator, item);
            moved += 1;
        }
    }

    return try out.toOwnedSlice(allocator);
}

const BraceSpan = struct {
    open: usize,
    close: usize,
};

fn findTopLevelBrace(s: []const u8) ?BraceSpan {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '{') continue;
        var depth: usize = 1;
        var has_comma = false;
        var j = i + 1;
        while (j < s.len) : (j += 1) {
            if (s[j] == '{') {
                depth += 1;
            } else if (s[j] == '}') {
                depth -= 1;
                if (depth == 0) {
                    if (has_comma) {
                        return .{ .open = i, .close = j };
                    }
                    break;
                }
            } else if (s[j] == ',' and depth == 1) {
                has_comma = true;
            }
        }
    }
    return null;
}

fn expandBracesRecursive(
    allocator: std.mem.Allocator,
    pattern: []const u8,
    max_expansions: usize,
    out: *std.ArrayList([]u8),
) GlobError!void {
    const span = findTopLevelBrace(pattern) orelse {
        if (out.items.len >= max_expansions) {
            return error.GlobLimitExceeded;
        }
        const copy = try allocator.dupe(u8, pattern);
        errdefer allocator.free(copy);
        try out.append(allocator, copy);
        return;
    };

    const prefix = pattern[0..span.open];
    const body = pattern[span.open + 1 .. span.close];
    const suffix = pattern[span.close + 1 ..];

    var start: usize = 0;
    var depth: usize = 0;
    var i: usize = 0;
    while (i <= body.len) : (i += 1) {
        const at_end = (i == body.len);
        if (!at_end) {
            if (body[i] == '{') {
                depth += 1;
                continue;
            }
            if (body[i] == '}') {
                if (depth > 0) depth -= 1;
                continue;
            }
            if (body[i] != ',' or depth != 0) continue;
        }

        const alt = body[start..i];
        const combined = try std.mem.concat(allocator, u8, &.{ prefix, alt, suffix });
        defer allocator.free(combined);

        try expandBracesRecursive(allocator, combined, max_expansions, out);
        start = i + 1;
    }
}

fn globFilesystem(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_cwd: ?[]const u8,
    pattern: []const u8,
    max_matches: usize,
    out: *std.ArrayList([]u8),
) GlobError!void {
    if (pattern.len == 0) return;

    const trailing_slash = pattern.len > 1 and pattern[pattern.len - 1] == '/';

    // Determine starting directory and leading output prefix.
    var is_abs = false;
    var scan_slice = pattern;
    var root_prefix: []const u8 = "";

    if (pattern[0] == '/') {
        is_abs = true;
        root_prefix = "/";
        var start: usize = 0;
        while (start < pattern.len and pattern[start] == '/') : (start += 1) {}
        scan_slice = pattern[start..];
    } else if (pattern.len >= 3 and std.ascii.isAlphabetic(pattern[0]) and pattern[1] == ':' and (pattern[2] == '/' or pattern[2] == '\\')) {
        is_abs = true;
        root_prefix = pattern[0..3];
        var start: usize = 3;
        while (start < pattern.len and (pattern[start] == '/' or pattern[start] == '\\')) : (start += 1) {}
        scan_slice = pattern[start..];
    }

    // Split remaining pattern into non-empty segments, collapsing redundant `**` runs.
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);

    var keep_dot_prefix = false;
    var seg_iter = std.mem.tokenizeScalar(u8, scan_slice, '/');
    var first_seg = true;
    while (seg_iter.next()) |seg| {
        if (first_seg and !is_abs and std.mem.eql(u8, seg, ".")) {
            keep_dot_prefix = true;
            first_seg = false;
            continue;
        }
        first_seg = false;

        if (std.mem.eql(u8, seg, "**") and segments.items.len > 0 and std.mem.eql(u8, segments.items[segments.items.len - 1], "**")) {
            continue;
        }
        try segments.append(allocator, seg);
    }

    if (segments.items.len == 0) return;

    const initial_prefix: []const u8 = if (is_abs)
        root_prefix
    else if (keep_dot_prefix)
        "./"
    else
        "";

    // Open starting directory handle.
    var start_dir: std.Io.Dir = undefined;
    var owns_start_dir = false;
    if (is_abs) {
        start_dir = std.Io.Dir.openDirAbsolute(io, root_prefix, .{ .iterate = true }) catch return;
        owns_start_dir = true;
    } else if (base_cwd) |cwd_path| {
        start_dir = if (std.fs.path.isAbsolute(cwd_path))
            std.Io.Dir.openDirAbsolute(io, cwd_path, .{ .iterate = true }) catch return
        else
            std.Io.Dir.cwd().openDir(io, cwd_path, .{ .iterate = true }) catch return;
        owns_start_dir = true;
    } else {
        start_dir = std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true }) catch return;
        owns_start_dir = true;
    }
    defer if (owns_start_dir) start_dir.close(io);

    try walkSegments(
        allocator,
        io,
        start_dir,
        initial_prefix,
        segments.items,
        0,
        trailing_slash,
        max_matches,
        out,
    );
}

fn walkSegments(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    prefix: []const u8,
    segments: []const []const u8,
    seg_idx: usize,
    dirs_only: bool,
    max_matches: usize,
    out: *std.ArrayList([]u8),
) GlobError!void {
    if (seg_idx >= segments.len) return;

    const seg = segments[seg_idx];
    const is_last = (seg_idx + 1 == segments.len);

    // Recursive globstar `**`
    if (std.mem.eql(u8, seg, "**")) {
        // 1. Zero-directory match: try matching remaining segments in current `dir`.
        if (!is_last) {
            try walkSegments(allocator, io, dir, prefix, segments, seg_idx + 1, dirs_only, max_matches, out);
        }

        // 2. Recurse into subdirectories (and emit entries if `**` is the last segment).
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;

            const child_path = try joinOutputPath(allocator, prefix, entry.name);
            defer allocator.free(child_path);

            if (is_last) {
                if (!dirs_only or entry.kind == .directory) {
                    try appendMatch(allocator, child_path, dirs_only, max_matches, out);
                }
            }

            if (entry.kind == .directory) {
                var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                defer sub.close(io);

                try walkSegments(allocator, io, sub, child_path, segments, seg_idx, dirs_only, max_matches, out);
            }
        }
        return;
    }

    // Literal segment (no wildcards)
    if (!hasWildcard(seg)) {
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            const next_prefix = try joinOutputPath(allocator, prefix, seg);
            defer allocator.free(next_prefix);
            if (is_last) {
                try appendMatch(allocator, next_prefix, dirs_only, max_matches, out);
                return;
            }
            var sub = dir.openDir(io, seg, .{ .iterate = true }) catch return;
            defer sub.close(io);
            try walkSegments(allocator, io, sub, next_prefix, segments, seg_idx + 1, dirs_only, max_matches, out);
            return;
        }

        const stat = dir.statFile(io, seg, .{}) catch return;
        const next_path = try joinOutputPath(allocator, prefix, seg);
        defer allocator.free(next_path);

        if (is_last) {
            if (!dirs_only or stat.kind == .directory) {
                try appendMatch(allocator, next_path, dirs_only, max_matches, out);
            }
            return;
        }

        if (stat.kind == .directory) {
            var sub = dir.openDir(io, seg, .{ .iterate = true }) catch return;
            defer sub.close(io);
            try walkSegments(allocator, io, sub, next_path, segments, seg_idx + 1, dirs_only, max_matches, out);
        }
        return;
    }

    // Wildcard segment (`*`, `?`)
    const allow_dot = (seg.len > 0 and seg[0] == '.');
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.name.len == 0) continue;
        if (!allow_dot and entry.name[0] == '.') continue;
        if (!matchSegment(seg, entry.name)) continue;

        const next_path = try joinOutputPath(allocator, prefix, entry.name);
        defer allocator.free(next_path);

        if (is_last) {
            if (!dirs_only or entry.kind == .directory) {
                try appendMatch(allocator, next_path, dirs_only, max_matches, out);
            }
        } else if (entry.kind == .directory) {
            var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            try walkSegments(allocator, io, sub, next_path, segments, seg_idx + 1, dirs_only, max_matches, out);
        }
    }
}

fn joinOutputPath(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) error{OutOfMemory}![]u8 {
    if (prefix.len == 0) {
        return try allocator.dupe(u8, name);
    }
    if (prefix[prefix.len - 1] == '/' or prefix[prefix.len - 1] == '\\') {
        return try std.mem.concat(allocator, u8, &.{ prefix, name });
    }
    return try std.mem.concat(allocator, u8, &.{ prefix, "/", name });
}

fn appendMatch(
    allocator: std.mem.Allocator,
    path: []const u8,
    trailing_slash: bool,
    max_matches: usize,
    out: *std.ArrayList([]u8),
) GlobError!void {
    if (out.items.len >= max_matches) {
        return error.GlobLimitExceeded;
    }
    const owned = if (trailing_slash and (path.len == 0 or path[path.len - 1] != '/'))
        try std.mem.concat(allocator, u8, &.{ path, "/" })
    else
        try allocator.dupe(u8, path);
    errdefer allocator.free(owned);
    try out.append(allocator, owned);
}

fn sliceLessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "glob: matchSegment and brace expansion" {
    try std.testing.expect(matchSegment("*.zig", "main.zig"));
    try std.testing.expect(!matchSegment("*.zig", "main.c"));
    try std.testing.expect(matchSegment("a?c", "abc"));
    try std.testing.expect(!matchSegment("a?c", "abbc"));
    try std.testing.expect(matchSegment("f*o??r", "foobar"));
    try std.testing.expect(matchSegment("f*b?r", "foobar"));
    try std.testing.expect(!matchSegment("f*o?r", "foobar"));

    const allocator = std.testing.allocator;
    const expanded = try expandBraces(allocator, "src/{a,b}/{c,d}.zig", 64);
    defer freeSliceList(allocator, expanded);

    try std.testing.expectEqual(@as(usize, 4), expanded.len);
    try std.testing.expectEqualStrings("src/a/c.zig", expanded[0]);
    try std.testing.expectEqualStrings("src/a/d.zig", expanded[1]);
    try std.testing.expectEqualStrings("src/b/c.zig", expanded[2]);
    try std.testing.expectEqualStrings("src/b/d.zig", expanded[3]);
}
