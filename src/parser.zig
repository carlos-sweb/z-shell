//! Recursive descent parser for z-shell scripts and tagged templates.
//!
//! Grammar:
//!   script   := sep* (list sep*)? EOF
//!   list     := and_or (sep+ and_or)*
//!   and_or   := pipeline (('&&' | '||') newline* pipeline)*
//!   pipeline := '!'? simple_command ('|' newline* simple_command)*
//!   simple_command := (assignment | redirect)* word (word | redirect)*
//!   sep      := ';' | '\n'

const std = @import("std");
const limits_mod = @import("limits.zig");
const env_mod = @import("env.zig");
const lexer_mod = @import("lexer.zig");
const ast_mod = @import("ast.zig");

pub const Limits = limits_mod.Limits;
pub const VirtualEnv = env_mod.VirtualEnv;
pub const TemplateValue = lexer_mod.TemplateValue;
pub const Token = lexer_mod.Token;
pub const TokenKind = lexer_mod.TokenKind;
pub const Ast = ast_mod.Ast;
pub const List = ast_mod.List;
pub const ListOp = ast_mod.ListOp;
pub const Pipeline = ast_mod.Pipeline;
pub const SimpleCommand = ast_mod.SimpleCommand;
pub const Assignment = ast_mod.Assignment;
pub const Redirect = ast_mod.Redirect;
pub const RedirectKind = ast_mod.RedirectKind;
pub const WordPart = ast_mod.WordPart;

pub const ParseError = error{
    SyntaxError,
    UnterminatedQuote,
    InvalidSubstitution,
    TrailingBackslash,
    TrailingOperator,
    MissingRedirectTarget,
    EmptyCommand,
    AstDepthExceeded,
    PipelineStageLimitExceeded,
    ArgvLimitExceeded,
    CommandLimitExceeded,
    InvalidTemplateArity,
    InvalidLimits,
    OutOfMemory,
};

/// Parses a plain shell script into an arena-owned `Ast`.
pub fn parseScript(
    allocator: std.mem.Allocator,
    script: []const u8,
    env: ?*const VirtualEnv,
    limits: Limits,
) ParseError!Ast {
    return parseTemplate(allocator, &.{script}, &.{}, env, limits);
}

/// Parses a tagged template `(parts, values)` into an arena-owned `Ast`.
pub fn parseTemplate(
    allocator: std.mem.Allocator,
    parts: []const []const u8,
    values: []const TemplateValue,
    env: ?*const VirtualEnv,
    limits: Limits,
) ParseError!Ast {
    try limits.validate();

    var token_list = lexer_mod.tokenizeTemplate(allocator, parts, values, env, limits) catch |err| {
        return mapLexError(err);
    };
    defer token_list.deinit(allocator);

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    var parser = Parser{
        .allocator = allocator,
        .arena = arena.allocator(),
        .env = env,
        .tokens = token_list.tokens,
        .limits = limits,
        .base_depth = 1,
    };

    const root = try parser.parseRoot();
    return .{
        .arena = arena,
        .root = root,
    };
}

const Parser = struct {
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    env: ?*const VirtualEnv,
    tokens: []const Token,
    pos: usize = 0,
    limits: Limits,
    base_depth: u32 = 1,

    fn peek(self: *const Parser) Token {
        if (self.pos >= self.tokens.len) {
            return .{ .kind = .eof };
        }
        return self.tokens[self.pos];
    }

    fn advance(self: *Parser) Token {
        const tok = self.peek();
        if (self.pos < self.tokens.len) {
            self.pos += 1;
        }
        return tok;
    }

    fn skipNewlines(self: *Parser) void {
        while (self.peek().kind == .newline) {
            _ = self.advance();
        }
    }

    fn parseRoot(self: *Parser) ParseError!?*const List {
        if (self.base_depth > self.limits.max_ast_depth) {
            return error.AstDepthExceeded;
        }
        self.skipNewlines();
        if (self.peek().kind == .eof) {
            return null;
        }
        if (self.peek().kind == .semicolon) {
            return error.SyntaxError;
        }

        const root = try self.parseList(self.base_depth);
        self.skipNewlines();
        if (self.peek().kind != .eof) {
            return error.SyntaxError;
        }
        return root;
    }

    fn parseList(self: *Parser, start_depth: u32) ParseError!*const List {
        if (start_depth > self.limits.max_ast_depth) {
            return error.AstDepthExceeded;
        }

        var depth = start_depth;
        var left = try self.parseAndOr(depth);

        while (true) {
            const kind = self.peek().kind;
            if (kind != .semicolon and kind != .newline) break;

            const saw_semi = (kind == .semicolon);
            _ = self.advance();
            self.skipNewlines();

            // Double semicolon (`;;` or `; ;`) is a syntax error.
            if (saw_semi and self.peek().kind == .semicolon) {
                return error.SyntaxError;
            }
            if (self.peek().kind == .eof) {
                break;
            }

            depth += 1;
            if (depth > self.limits.max_ast_depth) {
                return error.AstDepthExceeded;
            }

            const right = try self.parseAndOr(depth);
            const node = try self.arena.create(List);
            node.* = .{
                .binary = .{
                    .op = .seq,
                    .left = left,
                    .right = right,
                },
            };
            left = node;
        }

        return left;
    }

    fn parseAndOr(self: *Parser, start_depth: u32) ParseError!*const List {
        if (start_depth > self.limits.max_ast_depth) {
            return error.AstDepthExceeded;
        }

        var depth = start_depth;
        var left = try self.parsePipelineNode(depth);

        while (true) {
            const op: ListOp = switch (self.peek().kind) {
                .and_if => .and_if,
                .or_if => .or_if,
                else => break,
            };
            _ = self.advance();
            self.skipNewlines();

            if (isTerminatorOrBinaryOp(self.peek().kind)) {
                return error.TrailingOperator;
            }

            depth += 1;
            if (depth > self.limits.max_ast_depth) {
                return error.AstDepthExceeded;
            }

            const right = try self.parsePipelineNode(depth);
            const node = try self.arena.create(List);
            node.* = .{
                .binary = .{
                    .op = op,
                    .left = left,
                    .right = right,
                },
            };
            left = node;
        }

        return left;
    }

    fn parsePipelineNode(self: *Parser, depth: u32) ParseError!*const List {
        var negated = false;
        if (self.peek().kind == .word and !self.peek().was_quoted and self.peek().parts.len == 0 and std.mem.eql(u8, self.peek().text, "!")) {
            _ = self.advance();
            negated = true;
            if (isTerminatorOrBinaryOp(self.peek().kind) or self.peek().kind == .pipe) {
                return error.SyntaxError;
            }
        }

        var stages: std.ArrayList(SimpleCommand) = .empty;
        const first_cmd = try self.parseSimpleCommand(depth);
        try stages.append(self.arena, first_cmd);

        while (self.peek().kind == .pipe) {
            _ = self.advance();
            self.skipNewlines();

            if (isTerminatorOrBinaryOp(self.peek().kind) or self.peek().kind == .pipe) {
                return error.TrailingOperator;
            }

            if (stages.items.len >= self.limits.max_pipeline_stages) {
                return error.PipelineStageLimitExceeded;
            }

            const next_cmd = try self.parseSimpleCommand(depth);
            try stages.append(self.arena, next_cmd);
        }

        const node = try self.arena.create(List);
        node.* = .{
            .pipeline = .{
                .stages = try stages.toOwnedSlice(self.arena),
                .negated = negated,
            },
        };
        return node;
    }

    fn parseSimpleCommand(self: *Parser, depth: u32) ParseError!SimpleCommand {
        var assignments: std.ArrayList(Assignment) = .empty;
        var argv: std.ArrayList([]const u8) = .empty;
        var argv_quoted: std.ArrayList(bool) = .empty;
        var argv_parts: std.ArrayList([]const WordPart) = .empty;
        var has_any_argv_parts = false;
        var redirects: std.ArrayList(Redirect) = .empty;

        while (true) {
            const tok = self.peek();
            switch (tok.kind) {
                .word => {
                    _ = self.advance();
                    if (argv.items.len == 0) {
                        if (tok.assign_eq_pos) |eq_pos| {
                            if (tok.parts.len > 0) {
                                const first_lit = switch (tok.parts[0]) {
                                    .literal => |s| s,
                                    .cmd_sub => return error.SyntaxError,
                                };
                                if (eq_pos >= first_lit.len) return error.SyntaxError;
                                const key = try self.arena.dupe(u8, first_lit[0..eq_pos]);
                                const val_parts = try self.convertAssignmentParts(first_lit[eq_pos + 1 ..], tok.parts[1..], depth);
                                try assignments.append(self.arena, .{
                                    .key = key,
                                    .value = "",
                                    .value_parts = val_parts,
                                });
                            } else {
                                const key = try self.arena.dupe(u8, tok.text[0..eq_pos]);
                                const val = try self.arena.dupe(u8, tok.text[eq_pos + 1 ..]);
                                try assignments.append(self.arena, .{ .key = key, .value = val });
                            }
                            continue;
                        }
                    }
                    if (argv.items.len >= self.limits.max_argv_count) {
                        return error.ArgvLimitExceeded;
                    }
                    if (tok.parts.len > 0) {
                        const converted = try self.convertWordParts(tok.parts, depth);
                        try argv.append(self.arena, "");
                        try argv_quoted.append(self.arena, tok.was_quoted);
                        try argv_parts.append(self.arena, converted);
                        has_any_argv_parts = true;
                    } else {
                        const arg_copy = try self.arena.dupe(u8, tok.text);
                        try argv.append(self.arena, arg_copy);
                        try argv_quoted.append(self.arena, tok.was_quoted);
                        try argv_parts.append(self.arena, &.{});
                    }
                },
                .redir_in,
                .redir_out,
                .redir_append,
                .redir_err,
                .redir_err_append,
                .redir_both,
                .redir_both_append,
                => {
                    _ = self.advance();
                    const target_tok = self.peek();
                    if (target_tok.kind != .word or (target_tok.text.len == 0 and target_tok.parts.len == 0)) {
                        return error.MissingRedirectTarget;
                    }
                    _ = self.advance();
                    if (target_tok.parts.len > 0) {
                        const converted = try self.convertWordParts(target_tok.parts, depth);
                        try redirects.append(self.arena, .{
                            .kind = mapRedirectKind(tok.kind),
                            .target = "",
                            .target_parts = converted,
                        });
                    } else {
                        const target_copy = try self.arena.dupe(u8, target_tok.text);
                        try redirects.append(self.arena, .{
                            .kind = mapRedirectKind(tok.kind),
                            .target = target_copy,
                        });
                    }
                },
                .redir_err_to_out => {
                    _ = self.advance();
                    try redirects.append(self.arena, .{
                        .kind = .stderr_to_stdout,
                        .target = null,
                    });
                },
                .redir_out_to_err => {
                    _ = self.advance();
                    try redirects.append(self.arena, .{
                        .kind = .stdout_to_stderr,
                        .target = null,
                    });
                },
                .semicolon, .and_if, .or_if, .pipe, .newline, .eof => break,
            }
        }

        if (argv.items.len == 0) {
            if (assignments.items.len == 0 and redirects.items.len == 0) {
                return error.SyntaxError;
            }
            return error.EmptyCommand;
        }

        return .{
            .assignments = try assignments.toOwnedSlice(self.arena),
            .argv = try argv.toOwnedSlice(self.arena),
            .argv_quoted = try argv_quoted.toOwnedSlice(self.arena),
            .argv_parts = if (has_any_argv_parts) try argv_parts.toOwnedSlice(self.arena) else &.{},
            .redirects = try redirects.toOwnedSlice(self.arena),
        };
    }

    fn convertWordParts(
        self: *Parser,
        lex_parts: []const lexer_mod.WordPart,
        depth: u32,
    ) ParseError![]const WordPart {
        var out: std.ArrayList(WordPart) = .empty;
        for (lex_parts) |part| {
            switch (part) {
                .literal => |s| {
                    const copy = try self.arena.dupe(u8, s);
                    try out.append(self.arena, .{ .literal = copy });
                },
                .cmd_sub => |spec| {
                    const sub_root = try self.parseCmdSub(spec, depth + 1);
                    try out.append(self.arena, .{ .cmd_sub = sub_root });
                },
            }
        }
        return try out.toOwnedSlice(self.arena);
    }

    fn convertAssignmentParts(
        self: *Parser,
        prefix_val: []const u8,
        rest: []const lexer_mod.WordPart,
        depth: u32,
    ) ParseError![]const WordPart {
        var out: std.ArrayList(WordPart) = .empty;
        if (prefix_val.len > 0) {
            const copy = try self.arena.dupe(u8, prefix_val);
            try out.append(self.arena, .{ .literal = copy });
        }
        for (rest) |part| {
            switch (part) {
                .literal => |s| {
                    const copy = try self.arena.dupe(u8, s);
                    try out.append(self.arena, .{ .literal = copy });
                },
                .cmd_sub => |spec| {
                    const sub_root = try self.parseCmdSub(spec, depth + 1);
                    try out.append(self.arena, .{ .cmd_sub = sub_root });
                },
            }
        }
        return try out.toOwnedSlice(self.arena);
    }

    fn parseCmdSub(
        self: *Parser,
        spec: lexer_mod.CmdSubSpec,
        next_depth: u32,
    ) ParseError!?*const List {
        if (next_depth > self.limits.max_ast_depth) {
            return error.AstDepthExceeded;
        }

        var sub_tokens = lexer_mod.tokenizeTemplate(
            self.allocator,
            spec.parts,
            spec.values,
            self.env,
            self.limits,
        ) catch |err| {
            return mapLexError(err);
        };
        defer sub_tokens.deinit(self.allocator);

        var sub_parser = Parser{
            .allocator = self.allocator,
            .arena = self.arena,
            .env = self.env,
            .tokens = sub_tokens.tokens,
            .limits = self.limits,
            .base_depth = next_depth,
        };
        return try sub_parser.parseRoot();
    }
};

fn isTerminatorOrBinaryOp(kind: TokenKind) bool {
    return switch (kind) {
        .eof, .semicolon, .newline, .and_if, .or_if => true,
        else => false,
    };
}

fn mapRedirectKind(kind: TokenKind) RedirectKind {
    return switch (kind) {
        .redir_in => .stdin_file,
        .redir_out => .stdout_truncate,
        .redir_append => .stdout_append,
        .redir_err => .stderr_truncate,
        .redir_err_append => .stderr_append,
        .redir_both => .both_truncate,
        .redir_both_append => .both_append,
        .redir_err_to_out => .stderr_to_stdout,
        .redir_out_to_err => .stdout_to_stderr,
        else => unreachable,
    };
}

fn mapLexError(err: lexer_mod.LexError) ParseError {
    return switch (err) {
        error.UnterminatedQuote => error.UnterminatedQuote,
        error.InvalidSubstitution => error.InvalidSubstitution,
        error.TrailingBackslash => error.TrailingBackslash,
        error.UnexpectedToken => error.SyntaxError,
        error.AstDepthExceeded => error.AstDepthExceeded,
        error.CommandLimitExceeded => error.CommandLimitExceeded,
        error.InvalidTemplateArity => error.InvalidTemplateArity,
        error.OutOfMemory => error.OutOfMemory,
    };
}
