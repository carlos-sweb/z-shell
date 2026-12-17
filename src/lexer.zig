//! Shell lexer with quoting, escaping, environment variable expansion,
//! command substitution (`$(...)`), redirection/operator recognition,
//! and injection-proof tagged templates.

const std = @import("std");
const limits_mod = @import("limits.zig");
const env_mod = @import("env.zig");

pub const Limits = limits_mod.Limits;
pub const VirtualEnv = env_mod.VirtualEnv;

/// A single interpolated value in a tagged-template shell invocation.
pub const TemplateValue = struct {
    data: []const u8,
    /// When `false` (default), `data` is injected as an atomic literal word
    /// fragment that is NEVER re-tokenized, split, or expanded.
    /// When `true`, `data` is tokenized as shell syntax.
    is_raw: bool = false,
};

/// Unparsed inner template segments captured inside a `$(...)` command substitution.
/// Preserves non-raw interpolated values inside `$(...)` as atomic literals.
pub const CmdSubSpec = struct {
    parts: []const []const u8,
    values: []const TemplateValue,
};

/// A piece of a word token when the word contains one or more `$(...)` substitutions.
pub const WordPart = union(enum) {
    literal: []const u8,
    cmd_sub: CmdSubSpec,
};

pub const TokenKind = enum {
    word,
    semicolon, // ;
    and_if, // &&
    or_if, // ||
    pipe, // |
    newline, // \n
    redir_in, // <
    redir_out, // >
    redir_append, // >>
    redir_err, // 2>
    redir_err_append, // 2>>
    redir_both, // &>
    redir_both_append, // &>>
    redir_err_to_out, // 2>&1
    redir_out_to_err, // 1>&2
    eof,
};

pub const Token = struct {
    kind: TokenKind,
    /// Owned slice for plain `.word` tokens (empty when `parts.len > 0` or non-word).
    text: []const u8 = "",
    /// Byte index of `=` if this word is an unquoted `IDENT=VALUE` assignment
    /// candidate (never set for quoted keys or non-raw template interpolations).
    assign_eq_pos: ?usize = null,
    /// True if any part of this word came from quotes, escapes, or a literal interpolation
    /// (prevents bang `!`, operators, or globs inside quotes from being treated as syntax).
    was_quoted: bool = false,
    /// Non-empty when this word contains one or more `$(...)` command substitutions.
    parts: []const WordPart = &.{},
};

pub const LexError = error{
    UnterminatedQuote,
    InvalidSubstitution,
    TrailingBackslash,
    UnexpectedToken,
    AstDepthExceeded,
    CommandLimitExceeded,
    InvalidTemplateArity,
    OutOfMemory,
};

pub const TokenList = struct {
    tokens: []Token,

    pub fn deinit(self: *TokenList, allocator: std.mem.Allocator) void {
        for (self.tokens) |tok| {
            freeToken(allocator, tok);
        }
        allocator.free(self.tokens);
        self.tokens = &.{};
    }
};

fn freeToken(allocator: std.mem.Allocator, tok: Token) void {
    if (tok.kind == .word) {
        if (tok.text.len > 0) {
            allocator.free(tok.text);
        }
        if (tok.parts.len > 0) {
            freeWordParts(allocator, tok.parts);
        }
    }
}

fn freeWordPart(allocator: std.mem.Allocator, part: WordPart) void {
    switch (part) {
        .literal => |s| {
            if (s.len > 0) allocator.free(s);
        },
        .cmd_sub => |spec| {
            for (spec.parts) |p| {
                if (p.len > 0) allocator.free(p);
            }
            if (spec.parts.len > 0) allocator.free(spec.parts);
            for (spec.values) |v| {
                if (v.data.len > 0) allocator.free(v.data);
            }
            if (spec.values.len > 0) allocator.free(spec.values);
        },
    }
}

fn freeWordParts(allocator: std.mem.Allocator, parts: []const WordPart) void {
    for (parts) |part| {
        freeWordPart(allocator, part);
    }
    allocator.free(parts);
}

/// Tokenizes a plain shell script string.
pub fn tokenizeScript(
    allocator: std.mem.Allocator,
    script: []const u8,
    env: ?*const VirtualEnv,
    limits: Limits,
) LexError!TokenList {
    return tokenizeTemplate(allocator, &.{script}, &.{}, env, limits);
}

/// Tokenizes a tagged template `(parts, values)`.
///
/// Expected arity:
/// - `parts.len == 0 and values.len == 0` (empty input)
/// - `parts.len == values.len + 1` (standard tagged template)
/// - `parts.len == values.len` (trailing interpolated value)
pub fn tokenizeTemplate(
    allocator: std.mem.Allocator,
    parts: []const []const u8,
    values: []const TemplateValue,
    env: ?*const VirtualEnv,
    limits: Limits,
) LexError!TokenList {
    if (values.len > parts.len) {
        return error.InvalidTemplateArity;
    }
    if (parts.len > 0 and parts.len > values.len + 1) {
        return error.InvalidTemplateArity;
    }

    // Enforce max_command_bytes across all static parts and interpolated values.
    var total_bytes: usize = 0;
    for (parts) |p| {
        total_bytes = std.math.add(usize, total_bytes, p.len) catch return error.CommandLimitExceeded;
        if (total_bytes > limits.max_command_bytes) return error.CommandLimitExceeded;
    }
    for (values) |v| {
        total_bytes = std.math.add(usize, total_bytes, v.data.len) catch return error.CommandLimitExceeded;
        if (total_bytes > limits.max_command_bytes) return error.CommandLimitExceeded;
    }

    var state = LexState{
        .allocator = allocator,
        .env = env,
        .max_command_bytes = limits.max_command_bytes,
        .max_ast_depth = @max(limits.max_ast_depth, 1),
    };
    errdefer state.deinitOnError();

    for (parts, 0..) |part, i| {
        try state.feedSyntax(part);
        if (i < values.len) {
            const val = values[i];
            if (val.is_raw) {
                try state.feedSyntax(val.data);
            } else {
                try state.feedLiteralValue(val.data);
            }
        }
    }

    if (state.cmd_sub != null) {
        return error.InvalidSubstitution;
    }
    if (state.quote != .none) {
        return error.UnterminatedQuote;
    }
    if (state.pending_escape) {
        return error.TrailingBackslash;
    }

    try state.flushWord();
    try state.tokens.append(allocator, .{ .kind = .eof });

    const owned = try state.tokens.toOwnedSlice(allocator);
    state.word_buf.deinit(allocator);
    state.word_parts.deinit(allocator);
    return .{ .tokens = owned };
}

const QuoteState = enum {
    none,
    single,
    double,
};

const SubFrame = struct {
    quote: QuoteState = .none,
    pending_escape: bool = false,
    in_comment: bool = false,
    at_word_start: bool = true,
};

const CmdSubCapture = struct {
    frames: std.ArrayList(SubFrame) = .empty,
    cur_part: std.ArrayList(u8) = .empty,
    parts: std.ArrayList([]const u8) = .empty,
    values: std.ArrayList(TemplateValue) = .empty,

    fn deinit(self: *CmdSubCapture, allocator: std.mem.Allocator) void {
        self.frames.deinit(allocator);
        self.cur_part.deinit(allocator);
        for (self.parts.items) |p| {
            if (p.len > 0) allocator.free(p);
        }
        self.parts.deinit(allocator);
        for (self.values.items) |v| {
            if (v.data.len > 0) allocator.free(v.data);
        }
        self.values.deinit(allocator);
    }
};

const LexState = struct {
    allocator: std.mem.Allocator,
    env: ?*const VirtualEnv,
    max_command_bytes: usize,
    max_ast_depth: u32,

    tokens: std.ArrayList(Token) = .empty,
    word_buf: std.ArrayList(u8) = .empty,
    word_parts: std.ArrayList(WordPart) = .empty,
    has_word: bool = false,
    word_quoted: bool = false,
    word_has_unquoted_prefix: bool = true,
    assign_eq_pos: ?usize = null,
    quote: QuoteState = .none,
    pending_escape: bool = false,
    in_comment: bool = false,
    cmd_sub: ?CmdSubCapture = null,

    fn deinitOnError(self: *LexState) void {
        if (self.cmd_sub) |*cs| {
            cs.deinit(self.allocator);
            self.cmd_sub = null;
        }
        for (self.word_parts.items) |part| {
            freeWordPart(self.allocator, part);
        }
        self.word_parts.deinit(self.allocator);
        for (self.tokens.items) |tok| {
            freeToken(self.allocator, tok);
        }
        self.tokens.deinit(self.allocator);
        self.word_buf.deinit(self.allocator);
    }

    fn appendWordByte(self: *LexState, b: u8) LexError!void {
        if (self.word_buf.items.len >= self.max_command_bytes) {
            return error.CommandLimitExceeded;
        }
        try self.word_buf.append(self.allocator, b);
    }

    fn appendWordSlice(self: *LexState, s: []const u8) LexError!void {
        const next_len = std.math.add(usize, self.word_buf.items.len, s.len) catch {
            return error.CommandLimitExceeded;
        };
        if (next_len > self.max_command_bytes) {
            return error.CommandLimitExceeded;
        }
        try self.word_buf.appendSlice(self.allocator, s);
    }

    fn flushLiteralIntoParts(self: *LexState) LexError!void {
        if (self.word_buf.items.len == 0) return;
        const owned = try self.word_buf.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned);
        try self.word_parts.append(self.allocator, .{ .literal = owned });
    }

    fn flushWord(self: *LexState) LexError!void {
        if (!self.has_word) return;

        if (self.word_parts.items.len > 0) {
            try self.flushLiteralIntoParts();
            const owned_parts = try self.word_parts.toOwnedSlice(self.allocator);
            errdefer freeWordParts(self.allocator, owned_parts);

            try self.tokens.append(self.allocator, .{
                .kind = .word,
                .text = "",
                .assign_eq_pos = self.assign_eq_pos,
                .was_quoted = self.word_quoted,
                .parts = owned_parts,
            });
        } else {
            const owned: []const u8 = if (self.word_buf.items.len > 0)
                try self.word_buf.toOwnedSlice(self.allocator)
            else
                "";
            errdefer if (owned.len > 0) self.allocator.free(owned);

            try self.tokens.append(self.allocator, .{
                .kind = .word,
                .text = owned,
                .assign_eq_pos = self.assign_eq_pos,
                .was_quoted = self.word_quoted,
            });
        }

        self.has_word = false;
        self.word_quoted = false;
        self.word_has_unquoted_prefix = true;
        self.assign_eq_pos = null;
    }

    fn emitOp(self: *LexState, kind: TokenKind) LexError!void {
        try self.flushWord();
        try self.tokens.append(self.allocator, .{ .kind = kind });
    }

    /// Appends a non-raw interpolated template value verbatim.
    /// Never re-tokenizes, never splits, never expands `$VAR` or `$(...)`, never
    /// closes quotes, and never marks the value itself as an assignment key.
    fn feedLiteralValue(self: *LexState, data: []const u8) LexError!void {
        if (self.cmd_sub) |*cs| {
            {
                const part_slice: []const u8 = if (cs.cur_part.items.len > 0)
                    try cs.cur_part.toOwnedSlice(self.allocator)
                else
                    "";
                errdefer if (part_slice.len > 0) self.allocator.free(part_slice);
                try cs.parts.append(self.allocator, part_slice);
            }

            {
                const val_copy: []const u8 = if (data.len > 0)
                    try self.allocator.dupe(u8, data)
                else
                    "";
                errdefer if (val_copy.len > 0) self.allocator.free(val_copy);
                try cs.values.append(self.allocator, .{ .data = val_copy, .is_raw = false });
            }

            if (cs.frames.items.len > 0) {
                cs.frames.items[cs.frames.items.len - 1].at_word_start = false;
            }
            return;
        }

        if (self.in_comment) return;
        if (self.pending_escape) {
            // A backslash right before `${val}` outside single quotes escapes nothing inside val;
            // emit literal backslash if we had a pending escape.
            try self.appendWordByte('\\');
            self.pending_escape = false;
        }
        if (self.assign_eq_pos == null) {
            // Interpolated content cannot form an assignment key (prevents `FOO=bar` injection).
            self.word_has_unquoted_prefix = false;
        }
        self.has_word = true;
        self.word_quoted = true;
        try self.appendWordSlice(data);
    }

    fn feedCmdSubSyntax(self: *LexState, src: []const u8, i_ptr: *usize) LexError!void {
        const cs = &self.cmd_sub.?;
        const i = i_ptr.*;
        const c = src[i];
        const top = &cs.frames.items[cs.frames.items.len - 1];

        if (top.in_comment) {
            try cs.cur_part.append(self.allocator, c);
            if (c == '\n') {
                top.in_comment = false;
                top.at_word_start = true;
            }
            i_ptr.* = i + 1;
            return;
        }

        if (top.pending_escape) {
            top.pending_escape = false;
            try cs.cur_part.append(self.allocator, c);
            top.at_word_start = (c == '\n');
            i_ptr.* = i + 1;
            return;
        }

        switch (top.quote) {
            .single => {
                try cs.cur_part.append(self.allocator, c);
                if (c == '\'') {
                    top.quote = .none;
                }
                i_ptr.* = i + 1;
                return;
            },
            .double => {
                if (c == '$' and i + 1 < src.len and src[i + 1] == '(') {
                    if (cs.frames.items.len >= self.max_ast_depth) {
                        return error.AstDepthExceeded;
                    }
                    try cs.cur_part.appendSlice(self.allocator, "$(");
                    try cs.frames.append(self.allocator, .{});
                    i_ptr.* = i + 2;
                    return;
                }
                try cs.cur_part.append(self.allocator, c);
                if (c == '\\') {
                    top.pending_escape = true;
                } else if (c == '"') {
                    top.quote = .none;
                }
                i_ptr.* = i + 1;
                return;
            },
            .none => {},
        }

        // Unquoted inside command substitution
        if (c == '$' and i + 1 < src.len and src[i + 1] == '(') {
            if (cs.frames.items.len >= self.max_ast_depth) {
                return error.AstDepthExceeded;
            }
            top.at_word_start = false;
            try cs.cur_part.appendSlice(self.allocator, "$(");
            try cs.frames.append(self.allocator, .{});
            i_ptr.* = i + 2;
            return;
        }

        if (c == '(') {
            if (cs.frames.items.len >= self.max_ast_depth) {
                return error.AstDepthExceeded;
            }
            top.at_word_start = false;
            try cs.cur_part.append(self.allocator, '(');
            try cs.frames.append(self.allocator, .{});
            i_ptr.* = i + 1;
            return;
        }

        if (c == ')') {
            _ = cs.frames.pop();
            if (cs.frames.items.len == 0) {
                try self.finalizeCmdSub();
            } else {
                try cs.cur_part.append(self.allocator, ')');
            }
            i_ptr.* = i + 1;
            return;
        }

        if (c == '\'') {
            top.quote = .single;
            top.at_word_start = false;
            try cs.cur_part.append(self.allocator, c);
            i_ptr.* = i + 1;
            return;
        }

        if (c == '"') {
            top.quote = .double;
            top.at_word_start = false;
            try cs.cur_part.append(self.allocator, c);
            i_ptr.* = i + 1;
            return;
        }

        if (c == '\\') {
            top.pending_escape = true;
            top.at_word_start = false;
            try cs.cur_part.append(self.allocator, c);
            i_ptr.* = i + 1;
            return;
        }

        if (c == '#' and top.at_word_start) {
            top.in_comment = true;
            try cs.cur_part.append(self.allocator, c);
            i_ptr.* = i + 1;
            return;
        }

        top.at_word_start = isDelimiter(c);
        try cs.cur_part.append(self.allocator, c);
        i_ptr.* = i + 1;
    }

    fn finalizeCmdSub(self: *LexState) LexError!void {
        var cs = self.cmd_sub.?;
        self.cmd_sub = null;
        defer cs.frames.deinit(self.allocator);
        defer cs.cur_part.deinit(self.allocator);

        const final_part: []const u8 = if (cs.cur_part.items.len > 0)
            cs.cur_part.toOwnedSlice(self.allocator) catch |err| {
                for (cs.parts.items) |p| {
                    if (p.len > 0) self.allocator.free(p);
                }
                cs.parts.deinit(self.allocator);
                for (cs.values.items) |v| {
                    if (v.data.len > 0) self.allocator.free(v.data);
                }
                cs.values.deinit(self.allocator);
                return err;
            }
        else
            "";

        cs.parts.append(self.allocator, final_part) catch |err| {
            if (final_part.len > 0) self.allocator.free(final_part);
            for (cs.parts.items) |p| {
                if (p.len > 0) self.allocator.free(p);
            }
            cs.parts.deinit(self.allocator);
            for (cs.values.items) |v| {
                if (v.data.len > 0) self.allocator.free(v.data);
            }
            cs.values.deinit(self.allocator);
            return err;
        };

        const owned_parts = cs.parts.toOwnedSlice(self.allocator) catch |err| {
            for (cs.parts.items) |p| {
                if (p.len > 0) self.allocator.free(p);
            }
            cs.parts.deinit(self.allocator);
            for (cs.values.items) |v| {
                if (v.data.len > 0) self.allocator.free(v.data);
            }
            cs.values.deinit(self.allocator);
            return err;
        };
        errdefer {
            for (owned_parts) |p| {
                if (p.len > 0) self.allocator.free(p);
            }
            self.allocator.free(owned_parts);
        }

        const owned_values: []const TemplateValue = if (cs.values.items.len > 0)
            cs.values.toOwnedSlice(self.allocator) catch |err| {
                for (cs.values.items) |v| {
                    if (v.data.len > 0) self.allocator.free(v.data);
                }
                cs.values.deinit(self.allocator);
                return err;
            }
        else blk: {
            cs.values.deinit(self.allocator);
            break :blk &.{};
        };
        errdefer {
            for (owned_values) |v| {
                if (v.data.len > 0) self.allocator.free(v.data);
            }
            if (owned_values.len > 0) self.allocator.free(owned_values);
        }

        try self.word_parts.append(self.allocator, .{
            .cmd_sub = .{
                .parts = owned_parts,
                .values = owned_values,
            },
        });
    }

    fn feedSyntax(self: *LexState, src: []const u8) LexError!void {
        var i: usize = 0;
        while (i < src.len) {
            if (self.cmd_sub != null) {
                try self.feedCmdSubSyntax(src, &i);
                continue;
            }

            const c = src[i];

            if (self.in_comment) {
                if (c == '\n') {
                    self.in_comment = false;
                    try self.emitOp(.newline);
                }
                i += 1;
                continue;
            }

            if (self.pending_escape) {
                self.pending_escape = false;
                if (c == '\n') {
                    // Line continuation: discard `\<newline>`
                    i += 1;
                    continue;
                }
                switch (self.quote) {
                    .double => {
                        if (c == '"' or c == '\\' or c == '$' or c == '`') {
                            try self.appendWordByte(c);
                        } else {
                            try self.appendWordByte('\\');
                            try self.appendWordByte(c);
                        }
                    },
                    .none => {
                        self.has_word = true;
                        self.word_quoted = true;
                        if (self.assign_eq_pos == null) {
                            self.word_has_unquoted_prefix = false;
                        }
                        try self.appendWordByte(c);
                    },
                    .single => unreachable,
                }
                i += 1;
                continue;
            }

            switch (self.quote) {
                .single => {
                    if (c == '\'') {
                        self.quote = .none;
                    } else {
                        try self.appendWordByte(c);
                    }
                    i += 1;
                    continue;
                },
                .double => {
                    if (c == '"') {
                        self.quote = .none;
                        i += 1;
                        continue;
                    }
                    if (c == '\\') {
                        self.pending_escape = true;
                        i += 1;
                        continue;
                    }
                    if (c == '$') {
                        i = try self.expandDollar(src, i, true);
                        continue;
                    }
                    try self.appendWordByte(c);
                    i += 1;
                    continue;
                },
                .none => {},
            }

            // Unquoted state
            if (c == ' ' or c == '\t' or c == '\r') {
                try self.flushWord();
                i += 1;
                continue;
            }

            if (c == '\n') {
                try self.emitOp(.newline);
                i += 1;
                continue;
            }

            if (c == '#' and !self.has_word) {
                self.in_comment = true;
                i += 1;
                continue;
            }

            if (c == '\'') {
                if (self.assign_eq_pos == null) {
                    self.word_has_unquoted_prefix = false;
                }
                self.has_word = true;
                self.word_quoted = true;
                self.quote = .single;
                i += 1;
                continue;
            }

            if (c == '"') {
                if (self.assign_eq_pos == null) {
                    self.word_has_unquoted_prefix = false;
                }
                self.has_word = true;
                self.word_quoted = true;
                self.quote = .double;
                i += 1;
                continue;
            }

            if (c == '\\') {
                self.pending_escape = true;
                i += 1;
                continue;
            }

            if (c == '$') {
                i = try self.expandDollar(src, i, false);
                continue;
            }

            // FD-prefixed redirections at word start: 2>&1, 1>&2, 2>>, 2>, 1>>, 1>
            if (!self.has_word and (c == '1' or c == '2')) {
                if (matchFdRedirect(src[i..])) |m| {
                    try self.emitOp(m.kind);
                    i += m.len;
                    continue;
                }
            }

            // Operators and redirections
            switch (c) {
                ';' => {
                    try self.emitOp(.semicolon);
                    i += 1;
                    continue;
                },
                '|' => {
                    if (i + 1 < src.len and src[i + 1] == '|') {
                        try self.emitOp(.or_if);
                        i += 2;
                    } else {
                        try self.emitOp(.pipe);
                        i += 1;
                    }
                    continue;
                },
                '&' => {
                    if (i + 1 < src.len and src[i + 1] == '&') {
                        try self.emitOp(.and_if);
                        i += 2;
                        continue;
                    }
                    if (i + 1 < src.len and src[i + 1] == '>') {
                        if (i + 2 < src.len and src[i + 2] == '>') {
                            try self.emitOp(.redir_both_append);
                            i += 3;
                        } else {
                            try self.emitOp(.redir_both);
                            i += 2;
                        }
                        continue;
                    }
                    return error.UnexpectedToken;
                },
                '<' => {
                    try self.emitOp(.redir_in);
                    i += 1;
                    continue;
                },
                '>' => {
                    if (i + 1 < src.len and src[i + 1] == '>') {
                        try self.emitOp(.redir_append);
                        i += 2;
                    } else {
                        try self.emitOp(.redir_out);
                        i += 1;
                    }
                    continue;
                },
                else => {},
            }

            // Regular unquoted word character
            if (c == '=' and self.assign_eq_pos == null and self.word_has_unquoted_prefix and self.word_parts.items.len == 0) {
                if (isValidEnvIdent(self.word_buf.items)) {
                    self.assign_eq_pos = self.word_buf.items.len;
                }
            }
            self.has_word = true;
            try self.appendWordByte(c);
            i += 1;
        }
    }

    fn expandDollar(self: *LexState, src: []const u8, start: usize, in_double_quote: bool) LexError!usize {
        if (start + 1 >= src.len) {
            self.has_word = true;
            try self.appendWordByte('$');
            return start + 1;
        }

        const next = src[start + 1];
        if (next == '(') {
            self.has_word = true;
            if (self.assign_eq_pos == null) {
                self.word_has_unquoted_prefix = false;
            }
            try self.flushLiteralIntoParts();

            var cs = CmdSubCapture{};
            errdefer cs.deinit(self.allocator);
            try cs.frames.append(self.allocator, .{});
            self.cmd_sub = cs;
            return start + 2;
        }

        if (next == '{') {
            const close_rel = std.mem.indexOfScalar(u8, src[start + 2 ..], '}') orelse {
                return error.InvalidSubstitution;
            };
            const name = src[start + 2 .. start + 2 + close_rel];
            if (!isValidEnvIdent(name)) {
                return error.InvalidSubstitution;
            }
            const val = self.lookupEnv(name);
            if (val.len > 0 or in_double_quote or self.has_word) {
                self.has_word = true;
                try self.appendWordSlice(val);
            }
            return start + 2 + close_rel + 1;
        }

        if (isIdentStart(next)) {
            var end = start + 2;
            while (end < src.len and isIdentCont(src[end])) {
                end += 1;
            }
            const name = src[start + 1 .. end];
            const val = self.lookupEnv(name);
            if (val.len > 0 or in_double_quote or self.has_word) {
                self.has_word = true;
                try self.appendWordSlice(val);
            }
            return end;
        }

        // Literal '$' when not followed by valid identifier, '{', or '('
        self.has_word = true;
        try self.appendWordByte('$');
        return start + 1;
    }

    fn lookupEnv(self: *const LexState, name: []const u8) []const u8 {
        if (self.env) |ve| {
            return ve.get(name) orelse "";
        }
        return "";
    }
};

const FdRedirectMatch = struct {
    kind: TokenKind,
    len: usize,
};

fn matchFdRedirect(slice: []const u8) ?FdRedirectMatch {
    if (std.mem.startsWith(u8, slice, "2>&1")) {
        if (slice.len == 4 or isDelimiter(slice[4])) {
            return .{ .kind = .redir_err_to_out, .len = 4 };
        }
        return null;
    }
    if (std.mem.startsWith(u8, slice, "1>&2")) {
        if (slice.len == 4 or isDelimiter(slice[4])) {
            return .{ .kind = .redir_out_to_err, .len = 4 };
        }
        return null;
    }
    if (std.mem.startsWith(u8, slice, "2>>")) {
        return .{ .kind = .redir_err_append, .len = 3 };
    }
    if (std.mem.startsWith(u8, slice, "2>")) {
        return .{ .kind = .redir_err, .len = 2 };
    }
    if (std.mem.startsWith(u8, slice, "1>>")) {
        return .{ .kind = .redir_append, .len = 3 };
    }
    if (std.mem.startsWith(u8, slice, "1>")) {
        return .{ .kind = .redir_out, .len = 2 };
    }
    return null;
}

fn isDelimiter(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == ';' or c == '|' or c == '&' or c == '<' or c == '>';
}

pub fn isValidEnvIdent(s: []const u8) bool {
    if (s.len == 0 or !isIdentStart(s[0])) return false;
    for (s[1..]) |c| {
        if (!isIdentCont(c)) return false;
    }
    return true;
}

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isIdentCont(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

test "lexer: quotes, escapes, operators, redirects, and env expansion" {
    const allocator = std.testing.allocator;
    var venv = VirtualEnv.initEmpty(allocator);
    defer venv.deinit();
    try venv.set("GREET", "world");

    var list = try tokenizeScript(
        allocator,
        "FOO=1 echo 'hi $GREET' \"hi ${GREET}\" a\\ b 2>&1 | cat >> out.txt",
        &venv,
        .default,
    );
    defer list.deinit(allocator);

    try std.testing.expectEqual(TokenKind.word, list.tokens[0].kind);
    try std.testing.expectEqualStrings("FOO=1", list.tokens[0].text);
    try std.testing.expectEqual(@as(?usize, 3), list.tokens[0].assign_eq_pos);

    try std.testing.expectEqualStrings("echo", list.tokens[1].text);
    try std.testing.expectEqualStrings("hi $GREET", list.tokens[2].text);
    try std.testing.expectEqualStrings("hi world", list.tokens[3].text);
    try std.testing.expectEqualStrings("a b", list.tokens[4].text);
    try std.testing.expectEqual(TokenKind.redir_err_to_out, list.tokens[5].kind);
    try std.testing.expectEqual(TokenKind.pipe, list.tokens[6].kind);
    try std.testing.expectEqualStrings("cat", list.tokens[7].text);
    try std.testing.expectEqual(TokenKind.redir_append, list.tokens[8].kind);
    try std.testing.expectEqualStrings("out.txt", list.tokens[9].text);
    try std.testing.expectEqual(TokenKind.eof, list.tokens[10].kind);
}
