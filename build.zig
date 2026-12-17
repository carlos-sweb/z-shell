const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const LibLinkage = enum { static, dynamic };
    const lib_linkage = b.option(LibLinkage, "linkage", "Library linkage: static (zero-libc, default) or dynamic") orelse .static;
    const strip_lib = optimize != .debug;

    // Public pure-Zig module: @import("zshell")
    const zshell_mod = b.addModule("zshell", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Precompiled C-ABI v1 library (`zig build lib -Dlinkage=static|dynamic`)
    // Static is zero-libc (for z-run's 9 static targets); dynamic links libc (.so/.dll).
    const lib_step = b.step("lib", "Build libzshell (static zero-libc or dynamic C-ABI v1)");
    {
        const is_dynamic = (lib_linkage == .dynamic);
        const c_api_mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
            .strip = strip_lib,
            .link_libc = is_dynamic,
        });
        const lib = b.addLibrary(.{
            .linkage = if (is_dynamic) .dynamic else .static,
            .name = "zshell",
            .root_module = c_api_mod,
        });
        lib.installHeader(b.path("include/zshell.h"), "zshell.h");
        const install_lib = b.addInstallArtifact(lib, .{});
        lib_step.dependOn(&install_lib.step);
        b.getInstallStep().dependOn(&install_lib.step);
    }

    // Unit & C-ABI tests
    const test_step = b.step("test", "Run all z-shell unit and C-ABI tests");

    // 1. Internal module tests (src/root.zig and imported files)
    const root_tests = b.addTest(.{
        .name = "zshell-unit-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(root_tests).step);

    // 2. Process execution integration & unit tests (tests/process_test.zig)
    const process_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/process_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    process_test_mod.addImport("zshell", zshell_mod);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "zshell-process-tests",
        .root_module = process_test_mod,
    })).step);

    // 3. Lexer & parser unit tests (tests/parser_test.zig)
    const parser_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/parser_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    parser_test_mod.addImport("zshell", zshell_mod);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "zshell-parser-tests",
        .root_module = parser_test_mod,
    })).step);

    // 4. Native AST evaluator, pipeline & redirection tests (tests/eval_test.zig)
    const eval_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/eval_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    eval_test_mod.addImport("zshell", zshell_mod);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "zshell-eval-tests",
        .root_module = eval_test_mod,
    })).step);

    // 5. Cross-platform pure-Zig builtins tests (tests/builtins_test.zig)
    const builtins_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/builtins_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    builtins_test_mod.addImport("zshell", zshell_mod);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "zshell-builtins-tests",
        .root_module = builtins_test_mod,
    })).step);

    // 6. Globbing & brace expansion tests (tests/glob_test.zig)
    const glob_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/glob_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    glob_test_mod.addImport("zshell", zshell_mod);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "zshell-glob-tests",
        .root_module = glob_test_mod,
    })).step);

    // 7. C-ABI v1 boundary & layout tests (tests/c_api_test.zig)
    const c_api_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const c_api_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/c_api_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_api_test_mod.addImport("zshell_c", c_api_mod);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "zshell-c-api-tests",
        .root_module = c_api_test_mod,
    })).step);

    // 8. Command substitution & deterministic fuzz/hardening tests (tests/fuzz_test.zig)
    const fuzz_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/fuzz_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    fuzz_test_mod.addImport("zshell", zshell_mod);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "zshell-fuzz-tests",
        .root_module = fuzz_test_mod,
    })).step);

    // 9. Strict C99 smoke test against static zero-libc libzshell.a + include/zshell.h
    const static_lib_for_c = b.addLibrary(.{
        .linkage = .static,
        .name = "zshell",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
        }),
    });
    const c_smoke_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_smoke_mod.addIncludePath(b.path("include"));
    c_smoke_mod.addCSourceFile(.{
        .file = b.path("tests/c_abi_test.c"),
        .flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror", "-DZSHELL_STATIC" },
    });
    c_smoke_mod.linkLibrary(static_lib_for_c);
    const c_smoke_exe = b.addExecutable(.{
        .name = "zshell_c_abi_test",
        .root_module = c_smoke_mod,
    });
    test_step.dependOn(&b.addRunArtifact(c_smoke_exe).step);
}
