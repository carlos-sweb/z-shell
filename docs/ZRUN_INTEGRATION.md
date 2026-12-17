# z-run Optional Shell Plugin Integration Specification

This document specifies how `z-run` embeds `z-shell` as an optional modular plugin toggled via `zrun.toml`, linked through the stable **C-ABI v1** (`libzshell.a` + `include/zshell.h`).

## 1. Plugin Toggle (`zrun.toml`)

`z-shell` is strictly optional in `z-run` and controlled by a single boolean flag in `zrun.toml`:

```toml
[plugins]
shell = true # set to false to omit shell bindings and avoid linking/initializing z-shell
```

- When `shell = false`:
  - `z-run` does not initialize a `zshell_ctx_t` runtime context and does not expose the `Shell` tagged template global or `os.shell(...)` helper (or rejects calls with a clear "shell plugin disabled in zrun.toml" error).
  - Build configurations may conditionally omit linking `libzshell.a` for minimal binary footprints.
- When `shell = true`:
  - `z-run` links `libzshell.a` statically (or loads `libzshell.so` / `.dylib` / `.dll` dynamically) and verifies `zshell_abi_version() == ZSHELL_ABI_VERSION` (`1`) during runtime startup.

## 2. Build & Linking Contract

Build `z-shell` with Zig 0.17.0:

```sh
zig build -Doptimize=ReleaseSafe
```

Artifacts produced in `zig-out/`:
- Header: `zig-out/include/zshell.h`
- Static library: `zig-out/lib/libzshell.a` (or `zshell.lib` on Windows)
- Shared library: `zig-out/lib/libzshell.so` / `libzshell.dylib` / `zshell.dll`

Link `libzshell.a` into `z-run` alongside libc (`-lc` on POSIX, standard CRT on Windows). All exported symbols use C linkage (`extern "C"`), never unwind/panic across FFI, and require no global mutable state inside `z-shell`.

## 3. Runtime Lifecycle (`zshell_ctx_t`)

To avoid spawning a new I/O thread pool per shell invocation, `z-run` MUST own one `zshell_ctx_t *` per runtime/worker isolate:

1. **Runtime startup**:
   ```c
   if (zshell_abi_version() != ZSHELL_ABI_VERSION) {
       // Refuse to load mismatched ABI
   }
   zshell_ctx_t *shell_ctx = zshell_ctx_create();
   ```
2. **Command execution** (offloaded onto `z-run`'s worker/threadpool so the JS event loop never blocks):
   - Tagged template (`Shell\`...\``) -> `zshell_ctx_exec_template(shell_ctx, ...)`
   - Raw script string (`os.shell("cmd | cmd")`) -> `zshell_ctx_exec_script(shell_ctx, ...)`
   - Direct argv array (`os.shell(["git", "status"])`) -> `zshell_ctx_exec_argv(shell_ctx, ...)`
3. **Result ownership**:
   - After copying `stdout_data[0..stdout_len]` and `stderr_data[0..stderr_len]` into JS `Uint8Array` / `Buffer` / string values, `z-run` MUST immediately call `zshell_result_free(&res)`.
4. **Runtime shutdown**:
   - Wait for all in-flight shell jobs to complete, then call `zshell_ctx_destroy(shell_ctx)`.

## 4. JavaScript API Surface (`z-run`)

### 4.1 Entry Points

1. **Tagged Template Literal (`Shell\`...\``)**:
   ```ts
   const filename = "my file; rm -rf /";
   const output = await Shell`cat ${filename} | wc -l`.text();
   ```
   - Static template strings map directly to `parts[]` / `part_lens[]`.
   - Every interpolated expression maps to a `zshell_template_val_t`:
     - Plain strings/numbers/booleans: UTF-8 encoded with `flags = ZSHELL_VAL_NONE` (atomic literal, **never re-tokenized**).
     - `Shell.raw(str)`: UTF-8 encoded with `flags = ZSHELL_VAL_RAW` (tokenized as shell syntax).
     - Arrays of values: expanded into separate atomic arguments separated by space in a synthesized template, or joined safely without shell-syntax injection.
     - `null` / `undefined`: treated as empty string with `ZSHELL_VAL_NONE`.

2. **Imperative Helper (`os.shell(...)`)**:
   ```ts
   // Script string -> zshell_ctx_exec_script
   const branch = await os.shell("git rev-parse --abbrev-ref HEAD").text();

   // Argv array -> zshell_ctx_exec_argv (zero shell parsing)
   const status = await os.shell(["git", "status", "--porcelain"]).lines();
   ```

3. **Utility Helpers on `Shell`**:
   - `Shell.raw(value: string)`: Returns a branded raw wrapper (`{ raw: String(value) }`) that instructs the template bridge to set `ZSHELL_VAL_RAW`.
   - `Shell.escape(value: string): string`: Escapes an arbitrary string for safe single-quoted display or logging (`'` -> `'\''`). Note: normal `Shell\`${val}\`` interpolation does NOT require `Shell.escape` because values bypass the lexer atomically.
   - `Shell.throws(enabled: boolean)`: Configures default throw-on-non-zero behavior for newly created commands (default `true`).
   - `Shell.cwd(path: string)`: Sets the default virtual working directory for subsequent `Shell` calls on this isolate (never calls host `chdir`).
   - `Shell.env(vars: Record<string, string | undefined>)`: Sets default virtual environment overrides for subsequent `Shell` calls on this isolate.

### 4.2 Fluent Thenable `ShellCommand`

Both `Shell\`...\`` and `os.shell(...)` return a lazy, thenable `ShellCommand` object implementing `PromiseLike<ShellOutput>`:

| Method | Behavior | C-ABI Mapping |
| --- | --- | --- |
| `.cwd(path: string)` | Sets isolated virtual working directory | `options.cwd` |
| `.env(vars: Record<string, string \| undefined>)` | Overrides/unsets virtual env vars (`undefined` unsets) | `options.env`, `options.env_len` |
| `.clearEnv()` | Starts from an empty virtual environment | `options.flags \|= ZSHELL_OPT_CLEAR_ENV` |
| `.stdin(data: string \| Uint8Array)` | Pipes bytes into command stdin | `options.stdin_data`, `options.stdin_len` |
| `.timeout(ms: number)` | Enforces wall-clock deadline across pipelines & builtins | `options.timeout_ms` |
| `.maxOutput(bytes: number)` | Overrides default 16 MiB per-stream capture cap | `options.max_output_bytes` |
| `.pipefail(enabled = true)` | Fails pipeline if any stage exits non-zero | `options.flags \|= ZSHELL_OPT_PIPEFAIL` |
| `.quiet(enabled = true)` | Captures stdout/stderr without inheriting host stdio (default) | Clears `ZSHELL_OPT_STDOUT_INHERIT` / `STDERR_INHERIT` |
| `.inherit()` | Streams stdout/stderr directly to host terminal | `ZSHELL_OPT_STDOUT_INHERIT \| ZSHELL_OPT_STDERR_INHERIT` |
| `.nothrow(enabled = true)` | Resolves `ShellOutput` even on non-zero `exitCode` | Controls JS rejection behavior |
| `.text(): Promise<string>` | Executes and decodes `stdout` as UTF-8 string | `stdout_data[0..stdout_len]` |
| `.lines(): Promise<string[]>` | Executes and splits `stdout` on `\r?\n` (omitting trailing empty line) | `stdout_data[0..stdout_len]` |
| `.json<T = unknown>(): Promise<T>` | Executes and parses `stdout` with `JSON.parse` | `stdout_data[0..stdout_len]` |
| `.bytes(): Promise<Uint8Array>` | Executes and returns raw `stdout` bytes | `stdout_data[0..stdout_len]` |

Execution starts when awaited (`then()`), or when `.text()`, `.lines()`, `.json()`, or `.bytes()` is called.

### 4.3 `ShellOutput` & `ShellError`

When execution completes with `zshell_err_t == ZSHELL_OK`:

```ts
interface ShellOutput {
  readonly exitCode: number;        // zshell_result_t.exit_code (128 + signal if signaled)
  readonly signal: number | null;   // zshell_result_t.signal (null when 0)
  readonly stdout: Uint8Array;      // owned copy of stdout_data[0..stdout_len]
  readonly stderr: Uint8Array;      // owned copy of stderr_data[0..stderr_len]
  readonly stdoutTruncated: boolean;// (flags & ZSHELL_RES_STDOUT_TRUNCATED) != 0
  readonly stderrTruncated: boolean;// (flags & ZSHELL_RES_STDERR_TRUNCATED) != 0
  text(): string;
  lines(): string[];
  json<T = unknown>(): T;
  bytes(): Uint8Array;
}
```

#### Error & Rejection Semantics

`ShellError extends Error` exposes:
```ts
class ShellError extends Error {
  readonly exitCode: number;      // child exit code, or -1 for engine/infrastructure errors
  readonly signal: number | null; // terminating POSIX signal, if any
  readonly stdout: Uint8Array;    // captured stdout (empty on engine failure)
  readonly stderr: Uint8Array;    // captured stderr (empty on engine failure)
  readonly errCode: number;       // zshell_err_t numeric code (0 for non-zero child exit)
}
```

1. **Non-zero child exit (`err == ZSHELL_OK && res.exit_code != 0`)**:
   - If `.nothrow()` is NOT active and `Shell.throws` is `true` (default): reject with `ShellError` (`errCode = ZSHELL_OK`, `exitCode = res.exit_code`, `signal = res.signal || null`, `stdout`, `stderr`).
   - If `.nothrow()` IS active (or `Shell.throws(false)`): resolve normally with `ShellOutput`.
2. **Engine / Infrastructure errors (`err != ZSHELL_OK`)**:
   - Always reject with `ShellError` (`errCode = err`, `exitCode = -1`, `message = zshell_err_string(err)`), even when `.nothrow()` is set, because the command could not be parsed, spawned, or completed within safety limits.

### 4.4 `zshell_err_t` Error Code Reference

| C Enum (`zshell_err_t`) | Value | Meaning in `z-run` |
| --- | --- | --- |
| `ZSHELL_OK` | `0` | Execution completed (check `exit_code` / `signal`) |
| `ZSHELL_ERR_INVALID_ARG` | `1` | Invalid options, conflicting flags, or invalid template arity |
| `ZSHELL_ERR_NOT_FOUND` | `2` | Executable not found on `PATH` or filesystem |
| `ZSHELL_ERR_ACCESS_DENIED` | `3` | Permission denied executing binary or opening redirect |
| `ZSHELL_ERR_TIMEOUT` | `4` | Execution exceeded `timeout_ms` (process group terminated) |
| `ZSHELL_ERR_SYNTAX` | `5` | Lexer/parser syntax error, unclosed `$(...)`, or AST/pipeline limit exceeded |
| `ZSHELL_ERR_OUTPUT_LIMIT_EXCEEDED` | `6` | Captured output exceeded `max_output_bytes` without `ZSHELL_OPT_TRUNCATE_OUTPUT` |
| `ZSHELL_ERR_OOM` | `7` | Memory allocation failure |
| `ZSHELL_ERR_IO` | `8` | Pipe, redirect, or OS I/O error |
| `ZSHELL_ERR_SPAWN_FAILED` | `9` | OS process spawn failure |
| `ZSHELL_ERR_INVALID_CWD` | `10` | Configured `cwd` does not exist or is not a directory |
