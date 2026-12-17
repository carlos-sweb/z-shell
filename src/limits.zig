const std = @import("std");

/// Behavior when a captured stream exceeds `Limits.max_output_bytes`.
pub const OverflowBehavior = enum {
    /// Terminate the process and return `error.OutputLimitExceeded`.
    err,
    /// Stop buffering additional bytes, mark the stream as truncated,
    /// and drain remaining output so the child can exit cleanly.
    truncate,
};

/// Anti-OOM and anti-DoS resource ceilings enforced across z-shell.
pub const Limits = struct {
    /// Maximum captured bytes per output stream (stdout / stderr).
    /// Default: 16 MiB.
    max_output_bytes: usize = 16 * 1024 * 1024,

    /// Maximum recursion depth for AST construction and evaluation (Phase 2+).
    max_ast_depth: u32 = 128,

    /// Maximum number of stages allowed in a single pipeline (Phase 2+).
    max_pipeline_stages: u32 = 64,

    /// Maximum number of paths produced by a single glob pattern (Phase 3+).
    max_glob_matches: usize = 10_000,

    /// Maximum number of arguments passed in a single argv vector.
    max_argv_count: usize = 4096,

    /// Maximum length in bytes of an input script or template fragment (Phase 2+).
    max_command_bytes: usize = 1024 * 1024,

    /// Default per-command timeout in milliseconds (0 = unlimited).
    default_timeout_ms: u64 = 0,

    pub const default: Limits = .{};

    pub const ValidationError = error{
        InvalidLimits,
    };

    /// Validates that resource limits are internally consistent and non-degenerate.
    pub fn validate(self: Limits) ValidationError!void {
        if (self.max_ast_depth == 0) return error.InvalidLimits;
        if (self.max_pipeline_stages == 0) return error.InvalidLimits;
        if (self.max_argv_count == 0) return error.InvalidLimits;
        if (self.max_command_bytes == 0) return error.InvalidLimits;
    }
};

test "Limits default values and validation" {
    const l = Limits.default;
    try std.testing.expectEqual(@as(usize, 16 * 1024 * 1024), l.max_output_bytes);
    try std.testing.expectEqual(@as(u32, 128), l.max_ast_depth);
    try std.testing.expectEqual(@as(u32, 64), l.max_pipeline_stages);
    try std.testing.expectEqual(@as(usize, 10_000), l.max_glob_matches);
    try l.validate();

    const invalid = Limits{ .max_ast_depth = 0 };
    try std.testing.expectError(error.InvalidLimits, invalid.validate());
}
