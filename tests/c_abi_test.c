#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "zshell.h"

int main(void) {
    assert(zshell_abi_version() == ZSHELL_ABI_VERSION);
    assert(strcmp(zshell_version_string(), "0.1.0") == 0);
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

    zshell_ctx_destroy(ctx);
    zshell_ctx_destroy(NULL);

    printf("z-shell C-ABI v%u (%s)\n", zshell_abi_version(), zshell_version_string());
    printf("z-shell C-ABI assertions OK!\n");
    return 0;
}
