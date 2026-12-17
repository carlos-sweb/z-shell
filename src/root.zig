//! z-shell: standalone, zero-dependency, cross-platform shell execution library.
//!
//! Exposes anti-OOM/DoS limits, virtual isolated cwd/env state, direct argv
//! execution built exclusively on `std.process.spawn`, and an in-process lexer,
//! recursive descent parser, AST, and native pipeline/redirection evaluator.

pub const limits = @import("limits.zig");
pub const env = @import("env.zig");
pub const process = @import("process.zig");
pub const lexer = @import("lexer.zig");
pub const ast = @import("ast.zig");
pub const parser = @import("parser.zig");
pub const glob = @import("glob.zig");
pub const builtins = @import("builtins/mod.zig");
pub const eval = @import("eval.zig");

pub const Limits = limits.Limits;
pub const OverflowBehavior = limits.OverflowBehavior;

pub const VirtualEnv = env.VirtualEnv;
pub const EnvEntry = env.Entry;
pub const EnvError = env.EnvError;
pub const hostEnviron = env.hostEnviron;

pub const ExecOptions = process.ExecOptions;
pub const ExecResult = process.ExecResult;
pub const ExecError = process.ExecError;
pub const OutputMode = process.OutputMode;
pub const StdinMode = process.StdinMode;
pub const execArgv = process.exec;

pub const TemplateValue = lexer.TemplateValue;
pub const Token = lexer.Token;
pub const TokenKind = lexer.TokenKind;
pub const LexError = lexer.LexError;

pub const Ast = ast.Ast;
pub const List = ast.List;
pub const ListOp = ast.ListOp;
pub const Pipeline = ast.Pipeline;
pub const SimpleCommand = ast.SimpleCommand;
pub const Assignment = ast.Assignment;
pub const Redirect = ast.Redirect;
pub const RedirectKind = ast.RedirectKind;
pub const WordPart = ast.WordPart;

pub const ParseError = parser.ParseError;
pub const parseScript = parser.parseScript;
pub const parseTemplate = parser.parseTemplate;

pub const GlobError = glob.GlobError;
pub const BuiltinId = builtins.BuiltinId;

pub const EvalOptions = eval.EvalOptions;
pub const EvalError = eval.EvalError;
pub const evalAst = eval.evalAst;
pub const execScript = eval.execScript;
pub const execTemplate = eval.execTemplate;

test {
    _ = limits;
    _ = env;
    _ = process;
    _ = lexer;
    _ = ast;
    _ = parser;
    _ = glob;
    _ = builtins;
    _ = eval;
}
