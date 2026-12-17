//! Abstract Syntax Tree (AST) definitions for z-shell.
//!
//! All AST nodes and duplicated strings live inside a single `ArenaAllocator`
//! owned by `Ast`, allowing O(1) leak-free teardown on both normal and error paths.

const std = @import("std");

/// A segment of a shell word when the word contains `$(...)` command substitutions.
pub const WordPart = union(enum) {
    literal: []const u8,
    /// Parsed inner AST for a `$(...)` substitution (`null` for empty `$()`).
    cmd_sub: ?*const List,
};

/// Inline environment variable assignment scoped to a single `SimpleCommand`.
pub const Assignment = struct {
    key: []const u8,
    value: []const u8,
    /// Non-empty when the assignment value contains `$(...)` substitutions.
    value_parts: []const WordPart = &.{},
};

pub const RedirectKind = enum {
    stdin_file, // < file
    stdout_truncate, // > file
    stdout_append, // >> file
    stderr_truncate, // 2> file
    stderr_append, // 2>> file
    both_truncate, // &> file
    both_append, // &>> file
    stderr_to_stdout, // 2>&1
    stdout_to_stderr, // 1>&2
};

pub const Redirect = struct {
    kind: RedirectKind,
    /// Path target for file redirections; `null` for fd-duplication redirects (`2>&1`, `1>&2`).
    target: ?[]const u8 = null,
    /// Non-empty when the redirect target contains `$(...)` substitutions.
    target_parts: []const WordPart = &.{},
};

/// A single executable command with scoped env assignments, argv, and redirections.
pub const SimpleCommand = struct {
    assignments: []const Assignment,
    argv: []const []const u8,
    /// Parallel to `argv`: `true` if the word contained quotes, escapes, or a non-raw
    /// template interpolation (must NEVER undergo glob or brace expansion).
    argv_quoted: []const bool = &.{},
    /// Optional parallel slice to `argv`: non-empty `WordPart` slice for any arg
    /// containing `$(...)` command substitutions.
    argv_parts: []const []const WordPart = &.{},
    redirects: []const Redirect,
};

/// One or more commands connected by `|` pipes, optionally negated with leading `!`.
pub const Pipeline = struct {
    stages: []const SimpleCommand,
    negated: bool = false,
};

/// Binary list combinator operators.
pub const ListOp = enum {
    seq, // ; or newline
    and_if, // &&
    or_if, // ||
};

/// Recursive list expression node.
pub const List = union(enum) {
    pipeline: Pipeline,
    binary: struct {
        op: ListOp,
        left: *const List,
        right: *const List,
    },
};

/// Owned parsed script/template AST.
pub const Ast = struct {
    arena: std.heap.ArenaAllocator,
    /// `null` for an empty or comment-only script.
    root: ?*const List = null,

    pub fn deinit(self: *Ast) void {
        self.arena.deinit();
        self.root = null;
    }
};
