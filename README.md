# z-shell

A standalone, zero-dependency, cross-platform shell execution library written in **Zig 0.17**, exposing both a pure-Zig module (`zshell`) and a panic-free **C-ABI v1** (`libzshell.a`, `libzshell.so`, `zshell.lib` / `zshell.dll`, `include/zshell.h`).

Designed to be embedded directly in Zig applications or loaded as an optional modular plugin (`shell = true/false` in `zrun.toml`) for [`z-run`](https://github.com/carlos-sweb/z-run).

## Core Design Principles

1. **No `/bin/sh` or `cmd.exe` delegation**: Custom in-process lexer, recursive descent parser, AST, and evaluator.
2. **Injection-proof by design**: Tagged-template execution inserts interpolated values as atomic literal arguments that are never re-tokenized, split, globbed, or evaluated as `$(...)`. Only explicit `is_raw = true` (`ZSHELL_VAL_RAW`) fragments inject shell syntax.
3. **Single process execution path**: Built exclusively on `std.process.spawn` with concurrent pipe draining, process-group timeout termination, and zero FD leaks.
4. **Virtual isolated state**: Per-session virtual `cwd` and environment map (`VirtualEnv`) without mutating host process state.
5. **Strict error separation**: Non-zero child exit codes are valid `ExecResult` values (`exit_code: i32`, signals mapped to `128 + signal`). Zig errors and `zshell_err_t` codes are reserved for engine/infrastructure failures.
6. **FFI & memory safety**: Zero-libc static builds, zero panics across `extern "C"`, full `defer`/`errdefer` cleanup, and anti-DoS/anti-OOM limits (`Limits`).

## Feature Overview

- **Shell Grammar**: Single quotes (`'...'`), double quotes (`"..."`), backslash escapes, comments (`#`), env expansion (`$VAR`, `${VAR}`), command lists (`;`, `&&`, `||`), negation (`!`), native OS pipelines (`|`) with optional `pipefail`, and command-scoped env assignments (`FOO=bar cmd`).
- **Redirections**: `<`, `>`, `>>`, `2>`, `2>>`, `&>`, `&>>`, `2>&1`, `1>&2` (resolved against virtual `cwd`).
- **Command Substitution `$(...)`**: Nested substitutions, isolated subshell `VirtualEnv`, trailing newline stripping, shared parent timeout and `max_output_bytes`, and `max_ast_depth` guard.
- **Cross-Platform Pure-Zig Builtins**: `cd`, `pwd`, `echo`, `true`, `false`, `which`, `mkdir` (`-p`), `rm` (`-r`, `-f`), `cp` (`-r`), `mv`, `cat`, `ls` (`-a`, `-l`, `-1`), and `touch`.
- **Pure-Zig Globbing & Brace Expansion**: `*`, `**`, `?`, and `{a,b}` applied only to unquoted words, sorted deterministically and bounded by `limits.max_glob_matches`.

## Zig Installation (`build.zig.zon`)

Requires **Zig 0.17+**. Add `z-shell` to your `build.zig.zon`:

```zig
.dependencies = .{
    .z_shell = .{
        .url = "https://github.com/carlos-sweb/z-shell/archive/refs/tags/v0.1.1.tar.gz",
        .hash = "...",
    },
},
```

Wire the `zshell` module in your `build.zig`:

```zig
const zshell_dep = b.dependency("z_shell", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("zshell", zshell_dep.module("zshell"));
```

## Zig Examples

### 1. Execute a Shell Script (Pipelines, Builtins & Command Substitution)

```zig
const std = @import("std");
const zshell = @import("zshell");

pub fn main() !void {
    const allocator = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var res = try zshell.execScript(
        allocator,
        io,
        "mkdir -p demo && cd demo && echo \"in $(pwd)\" | cat",
        .{
            .cwd = "/tmp",
            .pipefail = true,
            .timeout_ms = 5_000,
        },
    );
    defer res.deinit(allocator);

    std.debug.print("exit={d}\nstdout={s}", .{ res.exit_code, res.stdout });
}
```

### 2. Injection-Proof Tagged Templates (`execTemplate`)

Interpolated values default to `is_raw = false` and are injected as atomic literal arguments — never re-parsed as shell syntax:

```zig
const untrusted = "hello; rm -rf / && $(id)";
const parts = [_][]const u8{ "echo ", "" };
const values = [_]zshell.TemplateValue{
    .{ .data = untrusted, .is_raw = false },
};

var res = try zshell.execTemplate(allocator, io, &parts, &values, .{
    .cwd = "/tmp",
    .timeout_ms = 5_000,
});
defer res.deinit(allocator);
// res.exit_code == 0
// res.stdout == "hello; rm -rf / && $(id)\n"
```

### 3. Direct `argv` Execution with `stdin`, Custom Env & Limits (`execArgv`)

Bypasses the lexer/parser completely for zero-overhead direct process spawning:

```zig
const env_overrides = [_]zshell.EnvEntry{
    .{ .key = "LC_ALL", .value = "C" },
    .{ .key = "DEBUG", .value = null }, // unset DEBUG
};

var res = try zshell.execArgv(allocator, io, .{
    .argv = &.{ "grep", "zig" },
    .cwd = "/tmp",
    .env_overrides = &env_overrides,
    .stdin = .{ .bytes = "rust\nzig 0.17\nc\n" },
    .timeout_ms = 2_000,
    .limits = .{ .max_output_bytes = 1024 * 1024 },
});
defer res.deinit(allocator);
// res.stdout == "zig 0.17\n"
```

### 4. Parse Once, Inspect or Evaluate AST (`parseScript` / `evalAst`)

```zig
var ast = try zshell.parseScript(allocator, "FOO=bar echo $FOO && true", .{});
defer ast.deinit(allocator);

var res = try zshell.evalAst(allocator, io, &ast, .{});
defer res.deinit(allocator);
// res.stdout == "bar\n"
```

## C-ABI v1 Usage

Reuse a single `zshell_ctx_t` per host runtime to share the underlying I/O thread pool across commands. Define `ZSHELL_STATIC` when linking statically against `libzshell.a` / `zshell.lib`.

```c
#include <stdio.h>
#include <string.h>
#include "zshell.h"

int main(void) {
    printf("z-shell C-ABI v%u (%s)\n", zshell_abi_version(), zshell_version_string());

    zshell_ctx_t *ctx = zshell_ctx_create();
    if (!ctx) return 1;

    const char *parts[2] = { "echo ", "" };
    const size_t part_lens[2] = { 5, 0 };
    const char *user_input = "$(whoami); echo pwned";
    zshell_template_val_t vals[1] = {
        { (const uint8_t *)user_input, strlen(user_input), ZSHELL_VAL_NONE, 0 }
    };

    zshell_options_t opts = {0};
    opts.abi_version = ZSHELL_ABI_VERSION;
    opts.timeout_ms = 5000;
    opts.flags = ZSHELL_OPT_PIPEFAIL;

    zshell_result_t res = {0};
    zshell_err_t err = zshell_ctx_exec_template(
        ctx, parts, part_lens, 2, vals, 1, &opts, &res
    );

    if (err == ZSHELL_OK) {
        printf("exit=%d out=%s", res.exit_code, res.stdout_data ? (char *)res.stdout_data : "");
        zshell_result_free(&res);
    } else {
        fprintf(stderr, "zshell error: %s\n", zshell_err_string(err));
    }

    zshell_ctx_destroy(ctx);
    return 0;
}
```

## Build, Test & Multi-Target Releases

```sh
# Run all Zig unit, builtin, glob, C-ABI, fuzz, and strict C99 smoke tests
zig build test

# Build static zero-libc library (zig-out/lib/libzshell.a + zig-out/include/zshell.h)
zig build lib -Dlinkage=static -Doptimize=ReleaseFast

# Build dynamic library (zig-out/lib/libzshell.so / zig-out/bin/zshell.dll)
zig build lib -Dlinkage=dynamic -Doptimize=ReleaseFast

# Build unified release archive (9 static zero-libc + 5 dynamic targets)
bash scripts/build-release.sh
```

Prebuilt releases (`libzshell-vX.Y.Z.tar.gz`) include:
- **9 static zero-libc targets**: `x86_64-linux-musl`, `aarch64-linux-musl`, `riscv64-linux-musl`, `aarch64-macos`, `x86_64-macos`, `x86_64-freebsd`, `aarch64-freebsd`, `x86_64-windows-gnu`, `aarch64-windows-gnu`
- **5 dynamic targets**: `x86_64-linux-gnu`, `aarch64-linux-gnu`, `riscv64-linux-gnu`, `x86_64-windows-gnu`, `aarch64-windows-gnu`

## Security Model & Non-Goals

`z-shell` is designed to eliminate shell injection and bound resource usage when running trusted or semi-trusted commands:

- **Injection prevention**: Tagged-template values (`execTemplate` / `zshell_ctx_exec_template`) are bound as atomic literal arguments unless explicitly marked `is_raw = true` (`ZSHELL_VAL_RAW`), and commands are never delegated to `/bin/sh` or `cmd.exe`.
- **Resource limits & FD isolation**: Built-in `Limits` cap input length, AST depth, argv count, glob expansion, and captured output bytes (`max_output_bytes`), while internal pipes and redirection FDs use `O_CLOEXEC` and non-following (`lstat`) symlink handling in `rm -rf` and `cp -r`.
- **Non-goal (not a full OS sandbox)**: `timeout_ms` terminates the spawned child and its process group (`kill(-pgid, SIGKILL)` on POSIX, `TerminateProcess` on Windows), which reliably stops normal command trees. It is **not** a kernel-level sandbox against adversarial binaries that deliberately call `setsid()` / `setpgid()`, fork detached daemons, or abuse filesystem/network privileges. For untrusted native binaries, combine `z-shell` with OS isolation (e.g., Linux namespaces/cgroups, seccomp, containers, or microVMs).

## License

MIT — see [LICENSE](LICENSE).
