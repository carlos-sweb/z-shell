#ifndef ZSHELL_H
#define ZSHELL_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** Symbol visibility / DLL import-export macro. Define ZSHELL_STATIC for static linking. */
#if defined(ZSHELL_STATIC)
#  define ZSHELL_API
#elif defined(_WIN32) || defined(__CYGWIN__)
#  if defined(ZSHELL_BUILDING_DLL)
#    define ZSHELL_API __declspec(dllexport)
#  else
#    define ZSHELL_API __declspec(dllimport)
#  endif
#elif defined(__GNUC__) && __GNUC__ >= 4
#  define ZSHELL_API __attribute__((visibility("default")))
#else
#  define ZSHELL_API
#endif

/** Stable C-ABI version identifier. */
#define ZSHELL_ABI_VERSION 1u

#define ZSHELL_VERSION_MAJOR 0u
#define ZSHELL_VERSION_MINOR 1u
#define ZSHELL_VERSION_PATCH 1u

/** Default per-stream output capture limit (16 MiB). */
#define ZSHELL_DEFAULT_MAX_OUTPUT_BYTES (16u * 1024u * 1024u)

/**
 * Infrastructure and engine error codes.
 *
 * Non-zero child exit codes are NOT errors; they return ZSHELL_OK with the
 * exit status recorded in zshell_result_t.exit_code (and signal in .signal).
 */
typedef enum zshell_err_t {
    ZSHELL_OK = 0,
    ZSHELL_ERR_INVALID_ARG = 1,
    ZSHELL_ERR_NOT_FOUND = 2,
    ZSHELL_ERR_ACCESS_DENIED = 3,
    ZSHELL_ERR_TIMEOUT = 4,
    ZSHELL_ERR_SYNTAX = 5,
    ZSHELL_ERR_OUTPUT_LIMIT_EXCEEDED = 6,
    ZSHELL_ERR_OOM = 7,
    ZSHELL_ERR_IO = 8,
    ZSHELL_ERR_SPAWN_FAILED = 9,
    ZSHELL_ERR_INVALID_CWD = 10
} zshell_err_t;

/** Bitmask flags for zshell_options_t.flags. */
#define ZSHELL_OPT_NONE            0u
#define ZSHELL_OPT_STDOUT_INHERIT  (1u << 0)
#define ZSHELL_OPT_STDERR_INHERIT  (1u << 1)
#define ZSHELL_OPT_STDOUT_IGNORE   (1u << 2)
#define ZSHELL_OPT_STDERR_IGNORE   (1u << 3)
#define ZSHELL_OPT_STDIN_INHERIT   (1u << 4)
#define ZSHELL_OPT_CLEAR_ENV       (1u << 5)
#define ZSHELL_OPT_TRUNCATE_OUTPUT (1u << 6)
#define ZSHELL_OPT_PIPEFAIL        (1u << 7)

/** Bitmask flags for zshell_result_t.flags. */
#define ZSHELL_RES_NONE             0u
#define ZSHELL_RES_STDOUT_TRUNCATED (1u << 0)
#define ZSHELL_RES_STDERR_TRUNCATED (1u << 1)

/** Single environment variable override. Set value to NULL to unset key. */
typedef struct zshell_env_entry_t {
    const char *key;
    const char *value;
} zshell_env_entry_t;

/**
 * Execution options for z-shell C-ABI calls.
 *
 * Zero-initializing this struct produces safe defaults:
 *   - abi_version = 0 (accepted as ZSHELL_ABI_VERSION)
 *   - stdout/stderr captured (.quiet)
 *   - stdin ignored unless stdin_data != NULL or ZSHELL_OPT_STDIN_INHERIT is set
 *     (combining ZSHELL_OPT_STDIN_INHERIT with stdin_data != NULL / stdin_len > 0
 *      returns ZSHELL_ERR_INVALID_ARG)
 *   - inherit host cwd and env
 *   - no timeout, 16 MiB max_output_bytes
 */
typedef struct zshell_options_t {
    uint32_t abi_version;
    uint32_t flags;
    const char *cwd;
    const zshell_env_entry_t *env;
    size_t env_len;
    const uint8_t *stdin_data;
    size_t stdin_len;
    uint64_t timeout_ms;
    size_t max_output_bytes;
} zshell_options_t;

/**
 * Execution result populated by zshell_exec_* functions.
 *
 * When stdout_data / stderr_data are non-NULL, they point to owned, binary-safe
 * buffers that are also guaranteed to be NUL-terminated at index *_len.
 * Always release with zshell_result_free().
 */
typedef struct zshell_result_t {
    int32_t exit_code;
    uint32_t signal;
    uint8_t *stdout_data;
    size_t stdout_len;
    uint8_t *stderr_data;
    size_t stderr_len;
    uint32_t flags;
    uint32_t _reserved;
} zshell_result_t;

/** Opaque reusable execution context holding a shared I/O thread pool. */
typedef struct zshell_ctx_t zshell_ctx_t;

/** Returns ZSHELL_ABI_VERSION compiled into the library. */
ZSHELL_API uint32_t zshell_abi_version(void);

/** Returns a static NUL-terminated library version string (e.g. "0.1.0"). */
ZSHELL_API const char *zshell_version_string(void);

/** Returns a static NUL-terminated human-readable string for an error code. */
ZSHELL_API const char *zshell_err_string(zshell_err_t err);

/**
 * Creates a reusable execution context to avoid per-call thread pool overhead.
 * Returns NULL on allocation failure. Release with zshell_ctx_destroy().
 */
ZSHELL_API zshell_ctx_t *zshell_ctx_create(void);

/**
 * Destroys an execution context created by zshell_ctx_create().
 * Safe to call with NULL. Must not be called while commands using ctx are running.
 */
ZSHELL_API void zshell_ctx_destroy(zshell_ctx_t *ctx);

/**
 * Executes a process directly from an argument vector using a reusable context.
 *
 * @param ctx        Non-NULL context created by zshell_ctx_create().
 * @param argv       Array of NUL-terminated UTF-8 argument strings (argv[0] = program).
 * @param argc       Number of arguments in argv (must be >= 1).
 * @param options    Optional execution options (NULL uses defaults).
 * @param out_result Non-NULL pointer receiving execution output and status.
 * @return ZSHELL_OK on completed process execution (even when exit_code != 0),
 *         or a ZSHELL_ERR_* code on infrastructure/engine failure.
 */
ZSHELL_API zshell_err_t zshell_ctx_exec_argv(
    zshell_ctx_t *ctx,
    const char *const *argv,
    size_t argc,
    const zshell_options_t *options,
    zshell_result_t *out_result
);

/** Bitmask flags for zshell_template_val_t.flags. */
#define ZSHELL_VAL_NONE 0u
#define ZSHELL_VAL_RAW  (1u << 0)

/**
 * Single interpolated value in a tagged-template execution.
 *
 * When flags == ZSHELL_VAL_NONE (default), data is injected as an atomic literal
 * argument fragment and is NEVER re-tokenized or expanded (injection-proof).
 * When (flags & ZSHELL_VAL_RAW) != 0, data is tokenized as shell syntax.
 */
typedef struct zshell_template_val_t {
    const uint8_t *data;
    size_t len;
    uint32_t flags;
    uint32_t _reserved;
} zshell_template_val_t;

/**
 * Standalone convenience wrapper that executes a process from an argument vector
 * using a temporary per-call I/O runtime.
 *
 * @param argv       Array of NUL-terminated UTF-8 argument strings (argv[0] = program).
 * @param argc       Number of arguments in argv (must be >= 1).
 * @param options    Optional execution options (NULL uses defaults).
 * @param out_result Non-NULL pointer receiving execution output and status.
 * @return ZSHELL_OK on completed process execution (even when exit_code != 0),
 *         or a ZSHELL_ERR_* code on infrastructure/engine failure.
 */
ZSHELL_API zshell_err_t zshell_exec_argv(
    const char *const *argv,
    size_t argc,
    const zshell_options_t *options,
    zshell_result_t *out_result
);

/**
 * Parses and evaluates a shell script in-process using a reusable context
 * (no /bin/sh or cmd.exe delegation).
 */
ZSHELL_API zshell_err_t zshell_ctx_exec_script(
    zshell_ctx_t *ctx,
    const char *script,
    size_t script_len,
    const zshell_options_t *options,
    zshell_result_t *out_result
);

/**
 * Standalone convenience wrapper for zshell_ctx_exec_script().
 */
ZSHELL_API zshell_err_t zshell_exec_script(
    const char *script,
    size_t script_len,
    const zshell_options_t *options,
    zshell_result_t *out_result
);

/**
 * Parses and evaluates an injection-proof tagged template (parts[], vals[])
 * in-process using a reusable context.
 *
 * @param ctx        Non-NULL context created by zshell_ctx_create().
 * @param parts      Array of static template part pointers (length parts_len).
 * @param part_lens  Array of byte lengths corresponding to each part.
 * @param parts_len  Number of static template parts.
 * @param vals       Array of interpolated template values (length vals_len).
 * @param vals_len   Number of interpolated values (must be <= parts_len).
 * @param options    Optional execution options (NULL uses defaults).
 * @param out_result Non-NULL pointer receiving execution output and status.
 */
ZSHELL_API zshell_err_t zshell_ctx_exec_template(
    zshell_ctx_t *ctx,
    const char *const *parts,
    const size_t *part_lens,
    size_t parts_len,
    const zshell_template_val_t *vals,
    size_t vals_len,
    const zshell_options_t *options,
    zshell_result_t *out_result
);

/**
 * Standalone convenience wrapper for zshell_ctx_exec_template().
 */
ZSHELL_API zshell_err_t zshell_exec_template(
    const char *const *parts,
    const size_t *part_lens,
    size_t parts_len,
    const zshell_template_val_t *vals,
    size_t vals_len,
    const zshell_options_t *options,
    zshell_result_t *out_result
);

/**
 * Frees buffers owned by a zshell_result_t and zeroes the struct.
 * Safe to call with NULL or multiple times on the same struct.
 */
ZSHELL_API void zshell_result_free(zshell_result_t *result);

#ifdef __cplusplus
}
#endif

#endif /* ZSHELL_H */
