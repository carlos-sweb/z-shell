#undef NDEBUG
#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "zshell.h"

int main(void) {
    assert(zshell_abi_version() == ZSHELL_ABI_VERSION);
    assert(strcmp(zshell_version_string(), "0.1.1") == 0);
    assert(strcmp(zshell_err_string(ZSHELL_OK), "ok") == 0);

    zshell_ctx_t *ctx = zshell_ctx_create();
    assert(ctx != NULL);

    /* 1. Built-in script execution (no /bin/sh or cmd.exe) */
    const char *script = "echo hello-zshell";
    zshell_result_t res;
    memset(&res, 0, sizeof(res));
    zshell_err_t err = zshell_ctx_exec_script(ctx, script, strlen(script), NULL, &res);
    assert(err == ZSHELL_OK);
    assert(res.exit_code == 0);
    assert(res.stdout_data != NULL);
    assert(strcmp((const char *)res.stdout_data, "hello-zshell\n") == 0);
    zshell_result_free(&res);
    zshell_result_free(&res); /* idempotent */

    /* 2. Injection-proof tagged template execution */
    const char *parts[2] = { "echo ", "" };
    const size_t part_lens[2] = { 5, 0 };
    const char *hostile = "safe; echo injected";
    zshell_template_val_t vals[1];
    vals[0].data = (const uint8_t *)hostile;
    vals[0].len = strlen(hostile);
    vals[0].flags = ZSHELL_VAL_NONE;
    vals[0]._reserved = 0;

    err = zshell_ctx_exec_template(ctx, parts, part_lens, 2, vals, 1, NULL, &res);
    assert(err == ZSHELL_OK);
    assert(res.exit_code == 0);
    assert(res.stdout_data != NULL);
    assert(strcmp((const char *)res.stdout_data, "safe; echo injected\n") == 0);
    zshell_result_free(&res);

    /* 3. Multi-stage pipeline (regression test for zero-libc static libzshell.a) */
    const char *pipe_script = "echo hello-pipe | cat";
    err = zshell_ctx_exec_script(ctx, pipe_script, strlen(pipe_script), NULL, &res);
    assert(err == ZSHELL_OK);
    assert(res.exit_code == 0);
    assert(res.stdout_data != NULL);
    assert(strcmp((const char *)res.stdout_data, "hello-pipe\n") == 0);
    zshell_result_free(&res);

    /* 4. Stdin piping into builtin cat */
    const char *stdin_payload = "piped-stdin-data\n";
    zshell_options_t stdin_opts;
    memset(&stdin_opts, 0, sizeof(stdin_opts));
    stdin_opts.abi_version = ZSHELL_ABI_VERSION;
    stdin_opts.stdin_data = (const uint8_t *)stdin_payload;
    stdin_opts.stdin_len = strlen(stdin_payload);
    err = zshell_ctx_exec_script(ctx, "cat", 3, &stdin_opts, &res);
    assert(err == ZSHELL_OK);
    assert(res.exit_code == 0);
    assert(res.stdout_data != NULL);
    assert(strcmp((const char *)res.stdout_data, stdin_payload) == 0);
    zshell_result_free(&res);

#if !defined(_WIN32)
    /* 5. Direct external binary execution via argv + PATH inheritance */
    const char *argv_echo[3] = { "echo", "argv-ok", NULL };
    err = zshell_ctx_exec_argv(ctx, argv_echo, 2, NULL, &res);
    assert(err == ZSHELL_OK);
    assert(res.exit_code == 0);
    assert(res.stdout_data != NULL);
    assert(strcmp((const char *)res.stdout_data, "argv-ok\n") == 0);
    zshell_result_free(&res);

    /* 6. External binary with stdin piping via argv (/bin/cat or cat in PATH) */
    const char *argv_cat[2] = { "cat", NULL };
    err = zshell_ctx_exec_argv(ctx, argv_cat, 1, &stdin_opts, &res);
    assert(err == ZSHELL_OK);
    assert(res.exit_code == 0);
    assert(res.stdout_data != NULL);
    assert(strcmp((const char *)res.stdout_data, stdin_payload) == 0);
    zshell_result_free(&res);

    /* 7. Infinite producer + early-exit downstream (real backpressure + SIGPIPE) */
    const char *inf_pipe = "yes | head -n 1";
    zshell_options_t pipe_opts;
    memset(&pipe_opts, 0, sizeof(pipe_opts));
    pipe_opts.abi_version = ZSHELL_ABI_VERSION;
    pipe_opts.timeout_ms = 5000;
    err = zshell_ctx_exec_script(ctx, inf_pipe, strlen(inf_pipe), &pipe_opts, &res);
    assert(err == ZSHELL_OK);
    assert(res.exit_code == 0);
    assert(res.stdout_data != NULL);
    assert(strcmp((const char *)res.stdout_data, "y\n") == 0);
    zshell_result_free(&res);
#endif

    zshell_ctx_destroy(ctx);
    zshell_ctx_destroy(NULL);

    printf("z-shell C-ABI v%u (%s)\n", zshell_abi_version(), zshell_version_string());
    printf("z-shell C-ABI assertions OK!\n");
    return 0;
}
